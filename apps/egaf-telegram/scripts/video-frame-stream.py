#!/usr/bin/env python3
"""Real-time 24/30 FPS MJPEG frame streamer for `egaf-telegram` GPU video player.

Decodes local video / GIF / round video-note files via `ffmpeg` into a tiny
sliding ring of numbered JPEG files (`f-<seq>.jpg`, keeping <= 10 files on disk)
so EGFX's 2D GPU texture cache uploads fresh frames with zero stale-path hits,
paced accurately to wall-clock PTS alongside `mpv` / `ffplay` audio.

Python 3.8+ standard library only; cross-platform (macOS, Linux, Windows).
"""

from __future__ import annotations

import argparse
import os
import platform
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import List, Optional, Tuple


_ACTIVE_PROC_LOCK = threading.Lock()
_ACTIVE_PROC: Optional[subprocess.Popen] = None


def _terminate_active_proc_and_exit(*_args: object) -> None:
    with _ACTIVE_PROC_LOCK:
        proc = _ACTIVE_PROC
    if proc is not None:
        try:
            proc.kill()
        except Exception:
            pass
    os._exit(0)


def _start_parent_watchdog() -> None:
    """Exit and reap child `ffmpeg` immediately if parent closes stdin pipe or dies."""
    initial_ppid = os.getppid() if hasattr(os, "getppid") else None
    stdin_is_pipe = False
    try:
        st_mode = os.fstat(sys.stdin.fileno()).st_mode
        stdin_is_pipe = stat.S_ISFIFO(st_mode) or stat.S_ISSOCK(st_mode)
    except Exception:
        stdin_is_pipe = False

    if stdin_is_pipe:
        def _watch_stdin() -> None:
            try:
                while True:
                    data = sys.stdin.buffer.read(4096)
                    if not data:
                        break
            except Exception:
                pass
            _terminate_active_proc_and_exit()

        threading.Thread(target=_watch_stdin, daemon=True).start()

    if initial_ppid is not None and platform.system().lower() != "windows":
        def _watch_ppid() -> None:
            while True:
                time.sleep(1.0)
                try:
                    cur = os.getppid()
                    if cur == 1 or cur != initial_ppid:
                        _terminate_active_proc_and_exit()
                except Exception:
                    return

        threading.Thread(target=_watch_ppid, daemon=True).start()


def _find_tool(name: str) -> Optional[str]:
    found = shutil.which(name)
    if found:
        return found
    ext = ".exe" if platform.system().lower() == "windows" else ""
    extra_dirs = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        str(Path.home() / ".local/bin"),
        "C:/msys64/ucrt64/bin",
        "C:/msys64/mingw64/bin",
    ]
    for d in extra_dirs:
        cand = os.path.join(d, name + ext)
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def _probe_video(ffmpeg_bin: str, ffprobe_bin: Optional[str], path: str) -> Tuple[float, int, int]:
    """Return `(duration_sec, width, height)` for media file `path`."""
    dur = 0.0
    w = 640
    h = 360
    if ffprobe_bin:
        try:
            proc = subprocess.run(
                [
                    ffprobe_bin,
                    "-v",
                    "error",
                    "-select_streams",
                    "v:0",
                    "-show_entries",
                    "stream=width,height,duration:format=duration",
                    "-of",
                    "default=noprint_wrappers=1",
                    path,
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=3.0,
                check=False,
            )
            out = proc.stdout.decode("utf-8", errors="replace")
            for line in out.splitlines():
                if "=" not in line:
                    continue
                k, v = line.strip().split("=", 1)
                if k == "width" and v.isdigit():
                    w = max(16, int(v))
                elif k == "height" and v.isdigit():
                    h = max(16, int(v))
                elif k == "duration":
                    try:
                        dv = float(v)
                        if dv > dur:
                            dur = dv
                    except ValueError:
                        pass
            if dur > 0:
                return dur, w, h
        except Exception:
            pass

    try:
        proc = subprocess.run(
            [ffmpeg_bin, "-hide_banner", "-i", path],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=3.0,
            check=False,
        )
        err = proc.stderr.decode("utf-8", errors="replace")
        m_dur = re.search(r"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)", err)
        if m_dur:
            dur = (
                int(m_dur.group(1)) * 3600.0
                + int(m_dur.group(2)) * 60.0
                + float(m_dur.group(3))
            )
        m_dim = re.search(r"Video:.*?,\s*(\d{2,5})x(\d{2,5})\b", err)
        if m_dim:
            w = max(16, int(m_dim.group(1)))
            h = max(16, int(m_dim.group(2)))
    except Exception:
        pass
    return dur, w, h


def _jpeg_dimensions(data: bytes, fallback_w: int, fallback_h: int) -> Tuple[int, int]:
    """Extract `(width, height)` from a JPEG byte buffer via SOF markers."""
    n = len(data)
    i = 2
    while i + 9 < n:
        if data[i] != 0xFF:
            i += 1
            continue
        while i < n and data[i] == 0xFF:
            i += 1
        if i >= n:
            break
        marker = data[i]
        i += 1
        if marker in (0xD8, 0xD9) or (0xD0 <= marker <= 0xD7):
            continue
        if i + 2 > n:
            break
        seg_len = struct.unpack(">H", data[i : i + 2])[0]
        if seg_len < 2:
            break
        if marker in (0xC0, 0xC1, 0xC2, 0xC3) and i + 7 <= n:
            h, w = struct.unpack(">HH", data[i + 3 : i + 7])
            if w > 0 and h > 0:
                return int(w), int(h)
        i += seg_len
    return fallback_w, fallback_h


def _emit(line: str) -> None:
    try:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()
    except BrokenPipeError:
        sys.exit(0)


def stream_once(
    ffmpeg_bin: str,
    input_path: str,
    out_dir: Path,
    start_sec: float,
    speed: float,
    fps: float,
    max_w: int,
    seq_start: int,
    orig_w: int,
    orig_h: int,
    ring_keep: int = 10,
) -> Tuple[int, bool]:
    """Run one playback pass from `start_sec`; return `(next_seq, produced_any)`."""
    global _ACTIVE_PROC
    vf = "setpts=(PTS-STARTPTS)/{spd:.4f},fps={fps:.2f},scale='min({mw},iw)':-2".format(
        spd=max(0.25, min(4.0, speed)),
        fps=max(6.0, min(30.0, fps)),
        mw=max(160, max_w),
    )
    cmd: List[str] = [
        ffmpeg_bin,
        "-hide_banner",
        "-loglevel",
        "error",
    ]
    if start_sec > 0.02:
        cmd.extend(["-ss", "{:.3f}".format(start_sec)])
    cmd.extend(
        [
            "-i",
            input_path,
            "-an",
            "-sn",
            "-vf",
            vf,
            "-q:v",
            "4",
            "-f",
            "image2pipe",
            "-vcodec",
            "mjpeg",
            "-",
        ]
    )

    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        bufsize=0,
    )
    with _ACTIVE_PROC_LOCK:
        _ACTIVE_PROC = proc

    signal.signal(signal.SIGTERM, _terminate_active_proc_and_exit)
    signal.signal(signal.SIGINT, _terminate_active_proc_and_exit)
    if hasattr(signal, "SIGHUP"):
        signal.signal(signal.SIGHUP, _terminate_active_proc_and_exit)

    buf = bytearray()
    seq = seq_start
    local_idx = 0
    t0: Optional[float] = None
    frame_w, frame_h = orig_w, orig_h
    produced = False
    stdout = proc.stdout
    assert stdout is not None

    try:
        while True:
            chunk = stdout.read(65536)
            if not chunk:
                break
            buf.extend(chunk)
            while True:
                soi = buf.find(b"\xff\xd8")
                if soi < 0:
                    buf.clear()
                    break
                if soi > 0:
                    del buf[:soi]
                eoi = buf.find(b"\xff\xd9", 2)
                if eoi < 0:
                    break
                jpg = bytes(buf[: eoi + 2])
                del buf[: eoi + 2]

                if not produced:
                    frame_w, frame_h = _jpeg_dimensions(jpg, orig_w, orig_h)
                    t0 = time.monotonic()
                    produced = True

                seq += 1
                out_file = out_dir / "f-{}.jpg".format(seq)
                tmp_file = out_dir / ".tmp-{}.jpg".format(seq)
                tmp_file.write_bytes(jpg)
                tmp_file.replace(out_file)

                old_seq = seq - ring_keep
                if old_seq > 0:
                    old_file = out_dir / "f-{}.jpg".format(old_seq)
                    try:
                        if old_file.exists():
                            old_file.unlink()
                    except OSError:
                        pass

                assert t0 is not None
                target_wall = t0 + (local_idx / fps)
                now = time.monotonic()
                if target_wall > now:
                    time.sleep(target_wall - now)

                media_pos = start_sec + (local_idx / fps) * speed
                local_idx += 1
                _emit(
                    "FRAME {:.3f} {} {} {}".format(
                        media_pos, frame_w, frame_h, str(out_file)
                    )
                )
    finally:
        with _ACTIVE_PROC_LOCK:
            if _ACTIVE_PROC is proc:
                _ACTIVE_PROC = None
        try:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=1.0)
        except Exception:
            pass

    return seq, produced


def main() -> int:
    parser = argparse.ArgumentParser(description="EGAF Telegram MJPEG GPU frame streamer")
    parser.add_argument("--input", required=True, help="Local video or GIF file path")
    parser.add_argument("--out-dir", required=True, help="Temporary frame ring directory")
    parser.add_argument("--start", type=float, default=0.0, help="Start timestamp (sec)")
    parser.add_argument("--speed", type=float, default=1.0, help="Playback speed multiplier")
    parser.add_argument("--fps", type=float, default=24.0, help="Target frame rate")
    parser.add_argument("--max-w", type=int, default=1280, help="Max decoded width in px")
    parser.add_argument("--loop", action="store_true", help="Loop continuously until killed")
    args = parser.parse_args()

    ffmpeg_bin = _find_tool("ffmpeg")
    if not ffmpeg_bin:
        _emit("ERR ffmpeg not found on PATH")
        return 1
    if not os.path.isfile(args.input):
        _emit("ERR video file does not exist: {}".format(args.input))
        return 1

    ffprobe_bin = _find_tool("ffprobe")
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    _start_parent_watchdog()

    dur, orig_w, orig_h = _probe_video(ffmpeg_bin, ffprobe_bin, args.input)
    _emit("META {:.3f} {} {}".format(dur, orig_w, orig_h))

    seq = 0
    cur_start = max(0.0, args.start)
    while True:
        seq, ok = stream_once(
            ffmpeg_bin=ffmpeg_bin,
            input_path=args.input,
            out_dir=out_dir,
            start_sec=cur_start,
            speed=max(0.25, args.speed),
            fps=max(8.0, min(30.0, args.fps)),
            max_w=max(200, args.max_w),
            seq_start=seq,
            orig_w=orig_w,
            orig_h=orig_h,
        )
        if not args.loop or not ok:
            break
        cur_start = 0.0

    _emit("EOF")
    return 0


if __name__ == "__main__":
    sys.exit(main())
