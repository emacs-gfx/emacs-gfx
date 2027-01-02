#!/usr/bin/env python3
"""Official TDLib (`libtdjson`) NDJSON RPC & Streaming Worker for `egaf-telegram`.

Provides:
- Cross-platform `libtdjson` dynamic loading via stdlib `ctypes` (`macos`, `linux`,
  `windows`) with isolated database directory (`~/.emacs.d/egaf-telegram/tdlib`).
- Zero-dependency ISO/IEC 18004 QR Code PNG generator (`zlib` + `struct`) for
  Telegram Desktop-style `tg://login?token=...` QR code login.
- Full phone / verification code / 2FA cloud password authentication & SOCKS5 /
  HTTP / MTProto proxy switching.
- Real-time TDLib state mirror: Chat Folders (`updateChatFolders`), Forum Topics
  (`getForumTopics` / `getForumTopicHistory`), pinned/archived/unread chats,
  online presence & typing indicators, 5-bit voice waveform decoding, formatted
  text entities, reactions, polls, media thumbnails, and progressive downloads.
"""

from __future__ import annotations

import argparse
import base64
import concurrent.futures
import ctypes
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import struct
import sys
import threading
import time
import zlib
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple


# ---------------------------------------------------------------------------
# 1. Zero-Dependency ISO/IEC 18004 QR Code PNG Encoder (Byte Mode, ECC L)
# ---------------------------------------------------------------------------

# Version 1..9 ECC Level L parameters:
# (version, total_codewords, ec_per_block, num_blocks, alignment_centers)
_QR_VERSIONS_L: Tuple[Tuple[int, int, int, int, Tuple[int, ...]], ...] = (
    (1, 26, 7, 1, ()),
    (2, 44, 10, 1, (6, 18)),
    (3, 70, 15, 1, (6, 22)),
    (4, 100, 20, 1, (6, 26)),
    (5, 134, 26, 1, (6, 30)),
    (6, 172, 18, 2, (6, 34)),
    (7, 196, 20, 2, (6, 22, 38)),
    (8, 242, 24, 2, (6, 24, 42)),
    (9, 292, 30, 2, (6, 26, 46)),
)

_GF_EXP = [0] * 512
_GF_LOG = [0] * 256


def _init_gf256() -> None:
    x = 1
    for i in range(255):
        _GF_EXP[i] = x
        _GF_LOG[x] = i
        x <<= 1
        if x & 0x100:
            x ^= 0x11D
    for i in range(255, 512):
        _GF_EXP[i] = _GF_EXP[i - 255]


_init_gf256()


def _gf_mul(a: int, b: int) -> int:
    if a == 0 or b == 0:
        return 0
    return _GF_EXP[_GF_LOG[a] + _GF_LOG[b]]


def _rs_generator_poly(degree: int) -> List[int]:
    poly = [1]
    for i in range(degree):
        nxt = [0] * (len(poly) + 1)
        factor = _GF_EXP[i]
        for j, coeff in enumerate(poly):
            nxt[j] ^= coeff
            nxt[j + 1] ^= _gf_mul(coeff, factor)
        poly = nxt
    return poly


def _rs_encode(data: Sequence[int], ec_len: int) -> List[int]:
    gen = _rs_generator_poly(ec_len)
    rem = [0] * ec_len
    for byte in data:
        factor = byte ^ rem[0]
        rem = rem[1:] + [0]
        for j in range(ec_len):
            rem[j] ^= _gf_mul(gen[j + 1], factor)
    return rem


def _qr_bch_format(ec_indicator: int, mask: int) -> int:
    data = ((ec_indicator & 0x3) << 3) | (mask & 0x7)
    rem = data << 10
    for i in range(4, -1, -1):
        if rem & (1 << (i + 10)):
            rem ^= 0x537 << i
    return ((data << 10) | rem) ^ 0x5412


def _qr_bch_version(version: int) -> int:
    rem = version << 12
    for i in range(5, -1, -1):
        if rem & (1 << (i + 12)):
            rem ^= 0x1F25 << i
    return (version << 12) | rem


def _qr_penalty(grid: List[List[int]], size: int) -> int:
    score = 0
    for r in range(size):
        run_val = grid[r][0]
        run_len = 1
        for c in range(1, size):
            if grid[r][c] == run_val:
                run_len += 1
            else:
                if run_len >= 5:
                    score += 3 + (run_len - 5)
                run_val = grid[r][c]
                run_len = 1
        if run_len >= 5:
            score += 3 + (run_len - 5)
    for c in range(size):
        run_val = grid[0][c]
        run_len = 1
        for r in range(1, size):
            if grid[r][c] == run_val:
                run_len += 1
            else:
                if run_len >= 5:
                    score += 3 + (run_len - 5)
                run_val = grid[r][c]
                run_len = 1
        if run_len >= 5:
            score += 3 + (run_len - 5)
    for r in range(size - 1):
        for c in range(size - 1):
            v = grid[r][c]
            if v == grid[r][c + 1] == grid[r + 1][c] == grid[r + 1][c + 1]:
                score += 3
    return score


def encode_qr_matrix(text: str) -> List[List[int]]:
    """Encode UTF-8 TEXT into a 2D QR module matrix (`1` = dark, `0` = light)."""
    payload = text.encode("utf-8")
    chosen: Optional[Tuple[int, int, int, int, Tuple[int, ...]]] = None
    for spec in _QR_VERSIONS_L:
        ver, total_cw, ec_cw, blocks, _ = spec
        data_cw = total_cw - ec_cw * blocks
        len_bits = 8 if ver <= 9 else 16
        cap_bytes = (data_cw * 8 - 4 - len_bits) // 8
        if len(payload) <= cap_bytes:
            chosen = spec
            break
    if chosen is None:
        raise ValueError("QR payload exceeds Version 9 capacity")

    ver, total_cw, ec_cw, blocks, align_pos = chosen
    data_cw = total_cw - ec_cw * blocks
    bits: List[int] = [0, 1, 0, 0]  # Byte mode (0100)
    for shift in range(7, -1, -1):
        bits.append((len(payload) >> shift) & 1)
    for b in payload:
        for shift in range(7, -1, -1):
            bits.append((b >> shift) & 1)
    max_bits = data_cw * 8
    for _ in range(min(4, max_bits - len(bits))):
        bits.append(0)
    while len(bits) % 8 != 0:
        bits.append(0)
    codewords: List[int] = []
    for i in range(0, len(bits), 8):
        val = 0
        for bit in bits[i : i + 8]:
            val = (val << 1) | bit
        codewords.append(val)
    pads = (0xEC, 0x11)
    pad_idx = 0
    while len(codewords) < data_cw:
        codewords.append(pads[pad_idx % 2])
        pad_idx += 1

    # Split into blocks and compute Reed-Solomon ECC
    short_len = data_cw // blocks
    extra = data_cw % blocks
    data_blocks: List[List[int]] = []
    ec_blocks: List[List[int]] = []
    cursor = 0
    for b_idx in range(blocks):
        blen = short_len + (1 if b_idx >= blocks - extra else 0)
        blk = codewords[cursor : cursor + blen]
        cursor += blen
        data_blocks.append(blk)
        ec_blocks.append(_rs_encode(blk, ec_cw))

    interleaved: List[int] = []
    max_blk_len = max(len(b) for b in data_blocks)
    for col in range(max_blk_len):
        for blk in data_blocks:
            if col < len(blk):
                interleaved.append(blk[col])
    for col in range(ec_cw):
        for eblk in ec_blocks:
            interleaved.append(eblk[col])

    stream_bits: List[int] = []
    for cw in interleaved:
        for shift in range(7, -1, -1):
            stream_bits.append((cw >> shift) & 1)
    # Remainder bits (7 for V2..V6, 0 for V1/V7..V9)
    if 2 <= ver <= 6:
        stream_bits.extend([0] * 7)

    size = 17 + 4 * ver
    base = [[0] * size for _ in range(size)]
    is_func = [[False] * size for _ in range(size)]

    def set_func(r: int, c: int, dark: bool) -> None:
        if 0 <= r < size and 0 <= c < size:
            base[r][c] = 1 if dark else 0
            is_func[r][c] = True

    def place_finder(top: int, left: int) -> None:
        for dr in range(-1, 8):
            for dc in range(-1, 8):
                r, c = top + dr, left + dc
                if 0 <= r < size and 0 <= c < size:
                    in_outer = 0 <= dr <= 6 and 0 <= dc <= 6
                    border = dr in (0, 6) or dc in (0, 6)
                    core = 2 <= dr <= 4 and 2 <= dc <= 4
                    set_func(r, c, in_outer and (border or core))

    place_finder(0, 0)
    place_finder(0, size - 7)
    place_finder(size - 7, 0)

    for i in range(8, size - 8):
        set_func(6, i, i % 2 == 0)
        set_func(i, 6, i % 2 == 0)

    for ar in align_pos:
        for ac in align_pos:
            if (ar == 6 and ac == 6) or (ar == 6 and ac == size - 7) or (ar == size - 7 and ac == 6):
                continue
            for dr in range(-2, 3):
                for dc in range(-2, 3):
                    dist = max(abs(dr), abs(dc))
                    set_func(ar + dr, ac + dc, dist != 1)

    # Dark module + reserved format info slots
    set_func(4 * ver + 9, 8, True)
    for i in range(9):
        if not is_func[8][i]:
            set_func(8, i, False)
        if not is_func[i][8]:
            set_func(i, 8, False)
    for i in range(8):
        set_func(8, size - 1 - i, False)
        set_func(size - 1 - i, 8, False)

    if ver >= 7:
        vbits = _qr_bch_version(ver)
        for i in range(18):
            bit = ((vbits >> i) & 1) == 1
            r = i // 3
            c = size - 11 + (i % 3)
            set_func(r, c, bit)
            set_func(c, r, bit)

    # Zig-zag data placement
    bit_idx = 0
    upward = True
    col = size - 1
    while col > 0:
        if col == 6:
            col -= 1
        rows = range(size - 1, -1, -1) if upward else range(size)
        for r in rows:
            for dc in (0, -1):
                c = col + dc
                if not is_func[r][c]:
                    bval = stream_bits[bit_idx] if bit_idx < len(stream_bits) else 0
                    base[r][c] = bval
                    bit_idx += 1
        upward = not upward
        col -= 2

    def mask_cond(mask_id: int, r: int, c: int) -> bool:
        if mask_id == 0:
            return (r + c) % 2 == 0
        if mask_id == 1:
            return r % 2 == 0
        if mask_id == 2:
            return c % 3 == 0
        if mask_id == 3:
            return (r + c) % 3 == 0
        if mask_id == 4:
            return ((r // 2) + (c // 3)) % 2 == 0
        if mask_id == 5:
            return ((r * c) % 2 + (r * c) % 3) == 0
        if mask_id == 6:
            return (((r * c) % 2 + (r * c) % 3) % 2) == 0
        return (((r + c) % 2 + (r * c) % 3) % 2) == 0

    def apply_format_bits(grid: List[List[int]], mask_id: int) -> None:
        # ECC Level L indicator in format info is 0b01 (1)
        fbits = _qr_bch_format(1, mask_id)
        for i in range(6):
            grid[8][i] = (fbits >> (14 - i)) & 1
        grid[8][7] = (fbits >> 8) & 1
        grid[8][8] = (fbits >> 7) & 1
        grid[7][8] = (fbits >> 6) & 1
        for i in range(6):
            grid[5 - i][8] = (fbits >> (5 - i)) & 1

        for i in range(7):
            grid[size - 1 - i][8] = (fbits >> (14 - i)) & 1
        for i in range(8):
            grid[8][size - 8 + i] = (fbits >> (7 - i)) & 1

    best_grid: Optional[List[List[int]]] = None
    best_score = 1 << 30
    for m_id in range(8):
        cand = [row[:] for row in base]
        for r in range(size):
            for c in range(size):
                if not is_func[r][c] and mask_cond(m_id, r, c):
                    cand[r][c] ^= 1
        apply_format_bits(cand, m_id)
        pen = _qr_penalty(cand, size)
        if pen < best_score:
            best_score = pen
            best_grid = cand

    assert best_grid is not None
    return best_grid


def write_qr_png(text: str, out_path: Path, scale: int = 8, quiet: int = 3) -> str:
    """Render TEXT as a crisp monochrome PNG QR code at OUT_PATH and return path."""
    matrix = encode_qr_matrix(text)
    m_size = len(matrix)
    total_modules = m_size + 2 * quiet
    px_size = total_modules * scale

    dark_px = b"\x11\x18\x27"
    light_px = b"\xff\xff\xff"

    raw_rows: List[bytes] = []
    white_row = b"\x00" + (light_px * px_size)
    for _ in range(quiet * scale):
        raw_rows.append(white_row)
    for row in matrix:
        parts = [b"\x00", light_px * (quiet * scale)]
        for cell in row:
            parts.append((dark_px if cell else light_px) * scale)
        parts.append(light_px * (quiet * scale))
        scanline = b"".join(parts)
        for _ in range(scale):
            raw_rows.append(scanline)
    for _ in range(quiet * scale):
        raw_rows.append(white_row)

    def png_chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", px_size, px_size, 8, 2, 0, 0, 0)
    idat = zlib.compress(b"".join(raw_rows), 6)
    png_bytes = (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", idat)
        + png_chunk(b"IEND", b"")
    )
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = out_path.parent / (out_path.name + ".tmp")
    tmp.write_bytes(png_bytes)
    tmp.replace(out_path)
    return str(out_path)


# ---------------------------------------------------------------------------
# 2. TDLib 5-Bit Voice Waveform Decoder
# ---------------------------------------------------------------------------


def encode_tdlib_waveform(bars: Sequence[int]) -> str:
    """Pack 5-bit waveform integer bars (`0..31`) into TDLib base64 string."""
    vals = [max(0, min(31, int(v))) for v in (bars or [8] * 63)]
    total_bits = len(vals) * 5
    out = bytearray((total_bits + 7) // 8)
    for idx, v in enumerate(vals):
        bit_pos = idx * 5
        byte_idx = bit_pos // 8
        shift = bit_pos % 8
        out[byte_idx] |= (v << shift) & 0xFF
        if shift > 3 and byte_idx + 1 < len(out):
            out[byte_idx + 1] |= (v >> (8 - shift)) & 0xFF
    return base64.b64encode(bytes(out)).decode("ascii")


def extract_audio_waveform(file_path: str, num_bars: int = 63) -> Tuple[str, List[int]]:
    """Extract 5-bit waveform base64 + 36-bar UI list from audio FILE_PATH via ffmpeg."""
    import subprocess as _sp

    ffmpeg_bin = "ffmpeg"
    for cand in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"):
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            ffmpeg_bin = cand
            break
    bars_63: List[int] = []
    try:
        proc = _sp.run(
            [
                ffmpeg_bin,
                "-hide_banner",
                "-loglevel",
                "error",
                "-i",
                file_path,
                "-f",
                "s16le",
                "-ac",
                "1",
                "-ar",
                "4000",
                "-",
            ],
            stdout=_sp.PIPE,
            stderr=_sp.DEVNULL,
            timeout=4.0,
            check=False,
        )
        pcm = proc.stdout or b""
        n_samples = len(pcm) // 2
        if n_samples >= num_bars:
            samples = struct.unpack(f"<{n_samples}h", pcm[: n_samples * 2])
            peaks: List[int] = []
            for i in range(num_bars):
                s0 = int(i * n_samples / num_bars)
                s1 = max(s0 + 1, int((i + 1) * n_samples / num_bars))
                pk = max(abs(x) for x in samples[s0:s1])
                peaks.append(pk)
            max_pk = max(peaks) if peaks else 1
            if max_pk < 200:
                max_pk = 200
            bars_63 = [max(1, min(31, int(round((p / max_pk) * 31.0)))) for p in peaks]
    except Exception:
        bars_63 = []
    if not bars_63:
        bars_63 = [6, 12, 19, 14, 25, 29, 18, 11, 22, 27, 15, 9, 20] * 5
        bars_63 = bars_63[:num_bars]
    b64 = encode_tdlib_waveform(bars_63)
    return b64, decode_tdlib_waveform(b64, 36)


def decode_tdlib_waveform(b64_str: str, target_bars: int = 40) -> List[int]:
    """Decode TDLib base64 5-bit voice waveform into `target_bars` integers (2..32)."""
    if not b64_str:
        return [6, 12, 18, 10, 24, 28, 16, 11, 20, 26] * (target_bars // 10)
    try:
        raw = base64.b64decode(b64_str)
    except Exception:
        return [8, 14, 22, 12, 26, 18, 10, 20] * (target_bars // 8)
    if not raw:
        return [8] * target_bars
    total_bits = len(raw) * 8
    count = total_bits // 5
    if count <= 0:
        return [8] * target_bars
    samples: List[int] = []
    for i in range(count):
        bit_pos = i * 5
        byte_idx = bit_pos // 8
        shift = bit_pos % 8
        val = raw[byte_idx] >> shift
        if shift > 3 and byte_idx + 1 < len(raw):
            val |= raw[byte_idx + 1] << (8 - shift)
        samples.append(max(2, (val & 0x1F) + 1))
    if len(samples) == target_bars:
        return samples
    out: List[int] = []
    for i in range(target_bars):
        start = int(i * len(samples) / target_bars)
        end = max(start + 1, int((i + 1) * len(samples) / target_bars))
        chunk = samples[start:end]
        out.append(max(chunk) if chunk else 4)
    return out


# ---------------------------------------------------------------------------
# 3. `libtdjson` Discovery & Ctypes Wrapper
# ---------------------------------------------------------------------------


def discover_tdjson_library(explicit: Optional[str] = None) -> Optional[str]:
    """Locate `libtdjson` across explicit flag, env, `~/td/tdlib`, and Homebrew."""
    cands: List[str] = []
    if explicit:
        cands.append(os.path.expanduser(explicit))
    env_p = os.environ.get("TDLIB_LIBRARY_PATH") or os.environ.get("EGAF_TDJSON_LIB")
    if env_p:
        cands.append(os.path.expanduser(env_p))

    home = Path.home()
    sys_name = platform.system().lower()
    if sys_name == "darwin":
        cands.extend(
            [
                str(home / "td/tdlib/lib/libtdjson.dylib"),
                "/opt/homebrew/lib/libtdjson.dylib",
                "/usr/local/lib/libtdjson.dylib",
            ]
        )
    elif sys_name == "windows":
        cands.extend(
            [
                str(home / "td/tdlib/bin/tdjson.dll"),
                str(home / "td/tdlib/bin/libtdjson.dll"),
                str(home / "scoop/apps/tdlib/current/bin/tdjson.dll"),
                str(home / "scoop/apps/tdlib/current/bin/libtdjson.dll"),
                "C:/Program Files/tdlib/bin/tdjson.dll",
                "C:/msys64/ucrt64/bin/libtdjson.dll",
                "C:/msys64/ucrt64/bin/tdjson.dll",
                "C:/msys64/mingw64/bin/libtdjson.dll",
                "C:/msys64/mingw64/bin/tdjson.dll",
            ]
        )
        for path_dir in os.environ.get("PATH", "").split(os.pathsep):
            if path_dir:
                cands.append(os.path.join(path_dir, "tdjson.dll"))
                cands.append(os.path.join(path_dir, "libtdjson.dll"))
    else:
        cands.extend(
            [
                str(home / "td/tdlib/lib/libtdjson.so"),
                "/usr/local/lib/libtdjson.so",
                "/usr/lib/libtdjson.so",
                "/usr/lib/x86_64-linux-gnu/libtdjson.so",
                "/usr/lib/aarch64-linux-gnu/libtdjson.so",
            ]
        )

    for path in cands:
        if os.path.isfile(path):
            return path
    return None


def discover_api_credentials(state_dir: Path) -> Tuple[int, str, str]:
    """Discover Telegram `(api_id, api_hash, source)` without hardcoding user secrets."""
    cfg_file = state_dir / "api-credentials.json"
    if cfg_file.is_file():
        try:
            data = json.loads(cfg_file.read_text(encoding="utf-8"))
            aid = int(data.get("api_id") or data.get("apiId") or 0)
            ahash = str(data.get("api_hash") or data.get("apiHash") or "").strip()
            if aid > 0 and ahash:
                return aid, ahash, "egaf-telegram"
        except Exception:
            pass

    env_id = os.environ.get("TELEGRAM_API_ID", "").strip()
    env_hash = os.environ.get("TELEGRAM_API_HASH", "").strip()
    if env_id.isdigit() and int(env_id) > 0 and env_hash:
        return int(env_id), env_hash, "env"

    # Open-source Emacs telega community default fallback
    return 72239, "bbf972f94cc6f0ee5da969d8d42a6c76", "community-default"


class TdJsonBinding:
    """Thin thread-safe ctypes binding to TDLib's modern `td_create_client_id` API."""

    def __init__(self, lib_path: str) -> None:
        self.lib_path = lib_path
        self._dll_dir_handle: Any = None
        if hasattr(os, "add_dll_directory") and os.path.isabs(lib_path):
            lib_dir = os.path.dirname(lib_path)
            if os.path.isdir(lib_dir):
                try:
                    self._dll_dir_handle = os.add_dll_directory(lib_dir)
                except OSError:
                    pass
        self._lib = ctypes.CDLL(lib_path)

        self._create = self._lib.td_create_client_id
        self._create.restype = ctypes.c_int
        self._create.argtypes = []

        self._send = self._lib.td_send
        self._send.restype = None
        self._send.argtypes = [ctypes.c_int, ctypes.c_char_p]

        self._receive = self._lib.td_receive
        self._receive.restype = ctypes.c_char_p
        self._receive.argtypes = [ctypes.c_double]

        self._execute = self._lib.td_execute
        self._execute.restype = ctypes.c_char_p
        self._execute.argtypes = [ctypes.c_char_p]

        # Silence TDLib internal C++ stderr logging immediately
        self.execute({"@type": "setLogVerbosityLevel", "new_verbosity_level": 1})
        self.client_id: int = self._create()

    def execute(self, query: Dict[str, Any]) -> Optional[Dict[str, Any]]:
        raw = json.dumps(query, ensure_ascii=False).encode("utf-8")
        res = self._execute(raw)
        if not res:
            return None
        try:
            return json.loads(res.decode("utf-8", errors="replace"))
        except Exception:
            return None

    def send(self, query: Dict[str, Any]) -> None:
        raw = json.dumps(query, ensure_ascii=False).encode("utf-8")
        self._send(self.client_id, raw)

    def receive(self, timeout_sec: float = 0.25) -> Optional[Dict[str, Any]]:
        res = self._receive(timeout_sec)
        if not res:
            return None
        try:
            return json.loads(res.decode("utf-8", errors="replace"))
        except Exception:
            return None


# ---------------------------------------------------------------------------
# 4. TDLib State Mirror & Normalization Engine
# ---------------------------------------------------------------------------


class TelegramWorker:
    def __init__(self, state_dir: Path, tdjson_lib: Optional[str]) -> None:
        self.state_dir = state_dir
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.td_db_dir = self.state_dir / "tdlib" / "db"
        self.td_files_dir = self.state_dir / "tdlib" / "files"
        self.qr_dir = self.state_dir / "qr"
        self.qr_dir.mkdir(parents=True, exist_ok=True)

        self._out_lock = threading.Lock()
        self._state_lock = threading.RLock()
        self._running = True

        self.api_id, self.api_hash, self.api_source = discover_api_credentials(state_dir)
        self.auth_mode: str = "qr"  # "qr" or "phone"
        self.auth_state: str = "initializing"
        self.auth_error: str = ""
        self.qr_link: str = ""
        self.qr_path: str = ""
        self.password_hint: str = ""
        self.code_info: Dict[str, Any] = {}
        self.connection_state: str = "connecting"

        self.me: Optional[Dict[str, Any]] = None
        self.users: Dict[int, Dict[str, Any]] = {}
        self.basic_groups: Dict[int, Dict[str, Any]] = {}
        self.supergroups: Dict[int, Dict[str, Any]] = {}
        self.files: Dict[int, Dict[str, Any]] = {}
        self.chats: Dict[int, Dict[str, Any]] = {}
        self.folders: List[Dict[str, Any]] = []
        self.chat_actions: Dict[int, str] = {}
        self.chat_action_deadlines: Dict[int, float] = {}
        self.messages_by_chat: Dict[int, Dict[int, Dict[str, Any]]] = {}
        self.active_chat_id: int = 0
        self.active_list_spec: str = "main"

        self._td_seq = 0
        self._select_gen = 0
        self._td_waiters: Dict[str, Callable[[Dict[str, Any]], None]] = {}
        self._chats_dirty = False
        self._last_chats_push = 0.0
        self._last_chats_fp = ""
        self._private_chat_by_uid: Dict[int, int] = {}
        self._group_chat_by_gid: Dict[int, int] = {}
        self._sgroup_chat_by_sgid: Dict[int, int] = {}
        self._chat_by_avatar_fid: Dict[int, int] = {}
        self._patched_chats: Dict[int, bool] = {}
        self._status_patched_chats: Dict[int, bool] = {}
        self._last_patch_push = 0.0
        self._last_status_push = 0.0
        self._dirty_files: Dict[int, bool] = {}
        self._last_files_push = 0.0
        self._auto_downloaded: Dict[int, bool] = {}
        self._hydrated_albums: Dict[str, bool] = {}
        self._hydrated_replies: Dict[str, bool] = {}
        self._hydrated_admins: Dict[int, bool] = {}
        self.chat_admins: Dict[int, Dict[int, str]] = {}
        self._replaced_temp_ids: Dict[Tuple[int, int], Dict[str, Any]] = {}
        self._saved_proxies: List[Dict[str, Any]] = []
        self._reinit_after_close = False
        self._wipe_db_on_reinit = False
        self._init_done = threading.Event()
        self._closed_event = threading.Event()

        resolved_lib = discover_tdjson_library(tdjson_lib)
        self.td: Optional[TdJsonBinding] = None
        if not resolved_lib:
            self.auth_state = "missing_tdlib"
            self.auth_error = (
                "未找到 libtdjson 动态库（已搜寻 ~/td/tdlib/lib 与 /opt/homebrew/lib）"
            )
        else:
            try:
                self.td = TdJsonBinding(resolved_lib)
            except Exception as exc:
                self.auth_state = "missing_tdlib"
                self.auth_error = f"加载 libtdjson 失败: {exc}"

    # ---- NDJSON Stdout Transport ----

    def emit_json(self, obj: Dict[str, Any]) -> None:
        line = json.dumps(obj, ensure_ascii=False) + "\n"
        with self._out_lock:
            sys.stdout.write(line)
            sys.stdout.flush()

    def emit_event(self, event_name: str, data: Dict[str, Any]) -> None:
        self.emit_json({"event": event_name, "data": data})

    def reply_ok(self, req_id: int, data: Any) -> None:
        self.emit_json({"id": req_id, "ok": True, "data": data})

    def reply_err(self, req_id: int, message: str) -> None:
        self.emit_json({"id": req_id, "ok": False, "error": message})

    # ---- TDLib Async Request Helper ----

    def td_call(
        self,
        query: Dict[str, Any],
        callback: Optional[Callable[[Dict[str, Any]], None]] = None,
    ) -> None:
        if self.td is None:
            if callback:
                callback({"@type": "error", "message": self.auth_error or "TDLib unavailable"})
            return
        with self._state_lock:
            self._td_seq += 1
            extra = f"req_{self._td_seq}"
            if callback is not None:
                self._td_waiters[extra] = callback
        q = dict(query)
        q["@extra"] = extra
        self.td.send(q)

    def td_call_sync(self, query: Dict[str, Any], timeout: float = 12.0) -> Dict[str, Any]:
        done = threading.Event()
        box: List[Dict[str, Any]] = []

        def _cb(res: Dict[str, Any]) -> None:
            box.append(res)
            done.set()

        self.td_call(query, _cb)
        if not done.wait(timeout):
            return {"@type": "error", "message": f"{query.get('@type')} timed out"}
        return box[0] if box else {"@type": "error", "message": "Empty TDLib response"}

    # ---- File & Thumbnail Cache Helpers ----

    def _register_file(
        self,
        fobj: Optional[Dict[str, Any]],
        auto_dl_limit: int = 0,
        priority: int = 12,
    ) -> Optional[Dict[str, Any]]:
        if not isinstance(fobj, dict):
            return None
        fid = int(fobj.get("id") or 0)
        if fid <= 0:
            return None
        with self._state_lock:
            existing = self.files.get(fid)
            if isinstance(existing, dict):
                ex_loc = existing.get("local") or {}
                in_loc = fobj.get("local") or {}
                ex_path = str(ex_loc.get("path") or "")
                ex_valid = bool(ex_loc.get("is_downloading_completed")) and bool(ex_path) and os.path.isfile(ex_path)
                # Never clobber an already-completed (and still-present on disk!) or
                # further-progressed file record with a stale embedded dict.
                if ex_valid and not bool(in_loc.get("is_downloading_completed")):
                    fobj = existing
                elif ex_valid and int(ex_loc.get("downloaded_size") or 0) > int(
                    in_loc.get("downloaded_size") or 0
                ):
                    fobj = existing
                else:
                    self.files[fid] = fobj
            else:
                self.files[fid] = fobj
        loc = fobj.get("local") or {}
        rem = fobj.get("remote") or {}
        path = str(loc.get("path") or "")
        completed = bool(loc.get("is_downloading_completed")) and bool(path) and os.path.isfile(path)
        active = bool(loc.get("is_downloading_active"))
        uploading = bool(rem.get("is_uploading_active"))
        uploaded = int(rem.get("uploaded_size") or 0)
        size = int(fobj.get("size") or fobj.get("expected_size") or 0)
        downloaded = int(loc.get("downloaded_size") or 0)

        if (
            not completed
            and not active
            and auto_dl_limit > 0
            and (size == 0 or size <= auto_dl_limit)
            and self.td is not None
            and not self._auto_downloaded.get(fid)
        ):
            self._auto_downloaded[fid] = True
            self.td_call(
                {
                    "@type": "downloadFile",
                    "file_id": fid,
                    "priority": priority,
                    "offset": 0,
                    "limit": 0,
                    "synchronous": False,
                }
            )
        return {
            "file_id": fid,
            "path": path if completed else "",
            "size": size,
            "downloaded": downloaded if not uploading else max(downloaded, uploaded),
            "downloading": active or uploading,
            "uploading": uploading,
            "uploaded": uploaded,
            "completed": completed,
        }

    def _file_info(self, fid: int) -> Dict[str, Any]:
        with self._state_lock:
            fobj = self.files.get(fid)
        if not fobj:
            return {
                "file_id": fid,
                "path": "",
                "size": 0,
                "downloaded": 0,
                "downloading": False,
                "uploading": False,
                "uploaded": 0,
                "completed": False,
            }
        loc = fobj.get("local") or {}
        rem = fobj.get("remote") or {}
        path = str(loc.get("path") or "")
        completed = bool(loc.get("is_downloading_completed")) and bool(path) and os.path.isfile(path)
        uploading = bool(rem.get("is_uploading_active"))
        uploaded = int(rem.get("uploaded_size") or 0)
        size = int(fobj.get("size") or fobj.get("expected_size") or 0)
        downloaded = int(loc.get("downloaded_size") or 0)
        return {
            "file_id": fid,
            "path": path if completed else "",
            "size": size,
            "downloaded": downloaded if not uploading else max(downloaded, uploaded),
            "downloading": bool(loc.get("is_downloading_active")) or uploading,
            "uploading": uploading,
            "uploaded": uploaded,
            "completed": completed,
        }

    # ---- Entity & Message Normalizers ----

    def _user_display_name(self, uid: int) -> str:
        with self._state_lock:
            u = self.users.get(uid)
        if not u:
            return f"User {uid}"
        first = str(u.get("first_name") or "").strip()
        last = str(u.get("last_name") or "").strip()
        full = f"{first} {last}".strip()
        if full:
            return full
        usernames = u.get("usernames") or {}
        active = usernames.get("active_usernames") or []
        if active:
            return f"@{active[0]}"
        return f"User {uid}"

    def _user_short_name(self, uid: int) -> str:
        with self._state_lock:
            u = self.users.get(uid)
        if not u:
            return f"User {uid}"
        if (u.get("type") or {}).get("@type") == "userTypeBot":
            return self._user_display_name(uid)
        first = str(u.get("first_name") or "").strip()
        if first:
            return first
        return self._user_display_name(uid)

    def _user_username(self, u: Dict[str, Any]) -> str:
        usernames = u.get("usernames") or {}
        active = usernames.get("active_usernames") or []
        if active:
            return str(active[0])
        return str(u.get("username") or "")

    def _user_status_str(self, u: Dict[str, Any]) -> Tuple[bool, str]:
        st = u.get("status") or {}
        kind = st.get("@type", "")
        if u.get("type", {}).get("@type") == "userTypeBot":
            return False, "bot"
        if kind == "userStatusOnline":
            return True, "online"
        if kind == "userStatusRecently":
            return False, "last seen recently"
        if kind == "userStatusLastWeek":
            return False, "last seen within a week"
        if kind == "userStatusLastMonth":
            return False, "last seen within a month"
        if kind == "userStatusOffline":
            was = int(st.get("was_online") or 0)
            if was > 0:
                delta = max(0, int(time.time()) - was)
                if delta < 60:
                    return False, "last seen just now"
                if delta < 3600:
                    return False, f"last seen {delta // 60}m ago"
                if delta < 86400:
                    return False, f"last seen {delta // 3600}h ago"
                return False, time.strftime("last seen %b %d", time.localtime(was))
        return False, "offline"

    def _sender_info(
        self,
        sender: Optional[Dict[str, Any]],
        auto_media: bool = True,
    ) -> Tuple[int, str, str]:
        if not isinstance(sender, dict):
            return 0, "", ""
        dl_lim = 2097152 if auto_media else 0
        st = sender.get("@type")
        if st == "messageSenderUser":
            uid = int(sender.get("user_id") or 0)
            name = self._user_display_name(uid)
            avatar = ""
            with self._state_lock:
                u = self.users.get(uid)
            if u and isinstance(u.get("profile_photo"), dict):
                small = u["profile_photo"].get("small")
                finfo = self._register_file(small, auto_dl_limit=dl_lim, priority=20)
                if finfo:
                    avatar = finfo["path"]
            return uid, name, avatar
        if st == "messageSenderChat":
            cid = int(sender.get("chat_id") or 0)
            with self._state_lock:
                ch = self.chats.get(cid)
            title = str((ch or {}).get("title") or f"Chat {cid}")
            avatar = ""
            if ch and isinstance(ch.get("photo"), dict):
                finfo = self._register_file(ch["photo"].get("small"), auto_dl_limit=dl_lim, priority=20)
                if finfo:
                    avatar = finfo["path"]
            return cid, title, avatar
        return 0, "", ""

    def _utf16_entities_to_spans(self, fmt: Optional[Dict[str, Any]]) -> Tuple[str, List[Dict[str, Any]]]:
        if not isinstance(fmt, dict):
            return "", []
        text = str(fmt.get("text") or "")
        entities = fmt.get("entities") or []
        if not text or not entities:
            return text, []

        # Build UTF-16 code-unit offset -> Python char index table
        u16_to_py: Dict[int, int] = {0: 0}
        u16_pos = 0
        for idx, ch in enumerate(text):
            u16_pos += 2 if ord(ch) > 0xFFFF else 1
            u16_to_py[u16_pos] = idx + 1

        spans: List[Dict[str, Any]] = []
        for ent in entities:
            if not isinstance(ent, dict):
                continue
            off = int(ent.get("offset") or 0)
            ln = int(ent.get("length") or 0)
            s_idx = u16_to_py.get(off)
            e_idx = u16_to_py.get(off + ln)
            if s_idx is None or e_idx is None or e_idx <= s_idx:
                continue
            etype = ent.get("type") or {}
            tk = str(etype.get("@type") or "")
            kind = "plain"
            extra = ""
            if tk == "textEntityTypeBold":
                kind = "bold"
            elif tk == "textEntityTypeItalic":
                kind = "italic"
            elif tk == "textEntityTypeCode":
                kind = "code"
            elif tk == "textEntityTypePre":
                kind = "pre"
            elif tk == "textEntityTypePreCode":
                kind = "pre"
                extra = str(etype.get("language") or "")
            elif tk == "textEntityTypeUrl":
                kind = "url"
                extra = text[s_idx:e_idx]
            elif tk == "textEntityTypeTextUrl":
                kind = "url"
                extra = str(etype.get("url") or "")
            elif tk == "textEntityTypeMention":
                kind = "mention"
                extra = text[s_idx:e_idx]
            elif tk == "textEntityTypeTextMention":
                kind = "mention"
                extra = str(etype.get("user_id") or text[s_idx:e_idx])
            elif tk == "textEntityTypeHashtag":
                kind = "hashtag"
                extra = text[s_idx:e_idx]
            elif tk == "textEntityTypeBotCommand":
                kind = "bot_command"
                extra = text[s_idx:e_idx]
            elif tk == "textEntityTypeUnderline":
                kind = "underline"
            elif tk == "textEntityTypeSpoiler":
                kind = "spoiler"
            elif tk == "textEntityTypeStrikethrough":
                kind = "strike"
            elif tk in ("textEntityTypeBlockQuote", "textEntityTypeExpandableBlockQuote"):
                kind = "quote"
            if kind != "plain":
                spans.append(
                    {
                        "start": s_idx,
                        "end": e_idx,
                        "kind": kind,
                        "extra": extra,
                    }
                )
        spans.sort(key=lambda x: (x["start"], -x["end"]))
        return text, spans

    def _summarize_content(
        self,
        content: Optional[Dict[str, Any]],
        auto_media: bool = True,
    ) -> Tuple[str, Dict[str, Any]]:
        """Extract `(short_preview, normalized_content_dict)` from TDLib MessageContent."""
        if not isinstance(content, dict):
            return "", {"kind": "text", "text": "", "entities": []}
        ctype = str(content.get("@type") or "")

        if ctype == "messageText":
            txt, ents = self._utf16_entities_to_spans(content.get("text"))
            preview_obj = content.get("link_preview")
            lp: Optional[Dict[str, Any]] = None
            if isinstance(preview_obj, dict):
                lp_thumb = None
                lp_w = 0
                lp_h = 0
                lptype = preview_obj.get("type") or {}
                lp_photo = (
                    lptype.get("photo")
                    or preview_obj.get("photo")
                    or ((lptype.get("media") or [{}])[0].get("photo") if isinstance(lptype.get("media"), list) and lptype.get("media") else None)
                )
                if isinstance(lp_photo, dict):
                    raw_lps = lp_photo.get("sizes") or []
                    lp_sizes = [s for s in raw_lps if s.get("type") not in ("a", "b", "c", "d")] or raw_lps
                    if lp_sizes:
                        chosen_lp = lp_sizes[-1]
                        for cand in lp_sizes:
                            if int(cand.get("width") or 0) >= 480:
                                chosen_lp = cand
                                break
                        lp_w = int(chosen_lp.get("width") or 0)
                        lp_h = int(chosen_lp.get("height") or 0)
                        lp_thumb = self._register_file(
                            chosen_lp.get("photo"),
                            auto_dl_limit=1048576 if auto_media else 0,
                        )
                lp = {
                    "url": str(preview_obj.get("url") or ""),
                    "site_name": str(preview_obj.get("site_name") or ""),
                    "title": str(preview_obj.get("title") or ""),
                    "description": str((preview_obj.get("description") or {}).get("text") or ""),
                    "large_media": bool(preview_obj.get("show_large_media")),
                    "thumb_w": lp_w,
                    "thumb_h": lp_h,
                    "thumb": lp_thumb,
                }
            return txt.replace("\n", " ").strip(), {
                "kind": "text",
                "text": txt,
                "entities": ents,
                "link_preview": lp,
            }

        if ctype == "messagePhoto":
            cap, ents = self._utf16_entities_to_spans(content.get("caption"))
            photo = content.get("photo") or {}
            raw_sizes = photo.get("sizes") or []
            prop_sizes = [s for s in raw_sizes if s.get("type") not in ("a", "b", "c", "d")] or raw_sizes
            thumb_f = None
            full_f = None
            w, h = 320, 240
            if prop_sizes:
                big = prop_sizes[-1]
                mid = prop_sizes[0]
                for cand in prop_sizes:
                    cw = int(cand.get("width") or 0)
                    if 320 <= cw <= 960:
                        mid = cand
                w = int(big.get("width") or 320)
                h = int(big.get("height") or 240)
                # Auto-download only the lightweight bubble preview (`320..960px`) in the
                # active chat; full-resolution `big` downloads on demand in Media Gallery.
                thumb_f = self._register_file(
                    mid.get("photo"),
                    auto_dl_limit=2097152 if auto_media else 0,
                )
                full_f = self._register_file(big.get("photo"), auto_dl_limit=0)
            label = cap.replace("\n", " ").strip() if cap else "Photo"
            return label, {
                "kind": "photo",
                "text": cap,
                "entities": ents,
                "width": w,
                "height": h,
                "has_spoiler": bool(content.get("has_spoiler")),
                "thumb": thumb_f,
                "file": full_f or thumb_f,
            }

        if ctype == "messageSticker":
            st = content.get("sticker") or {}
            emoji = str(st.get("emoji") or "✨")
            fmt = (st.get("format") or {}).get("@type", "")
            is_static = fmt in ("stickerFormatWebp", "")
            is_webm = fmt == "stickerFormatWebm"
            sf_raw = st.get("sticker") or {}
            finfo = self._register_file(
                sf_raw if is_static else (st.get("thumbnail") or {}).get("file"),
                auto_dl_limit=524288 if auto_media else 0,
            )
            vid_f = self._register_file(sf_raw, auto_dl_limit=0) if is_webm else None
            return f"{emoji} Sticker", {
                "kind": "sticker",
                "emoji": emoji,
                "set_id": str(st.get("set_id") or ""),
                "format": fmt,
                "sticker_file_id": int(sf_raw.get("id") or 0),
                "remote_id": str((sf_raw.get("remote") or {}).get("id") or ""),
                "width": int(st.get("width") or 160),
                "height": int(st.get("height") or 160),
                "is_animated": not is_static,
                "is_video": is_webm,
                "thumb": finfo,
                "file": finfo,
                "video_file": vid_f,
            }

        if ctype == "messageVoiceNote":
            cap, ents = self._utf16_entities_to_spans(content.get("caption"))
            vn = content.get("voice_note") or {}
            dur = int(vn.get("duration") or 0)
            wf = decode_tdlib_waveform(str(vn.get("waveform") or ""), 36)
            finfo = self._register_file(vn.get("voice"), auto_dl_limit=0)
            sr = vn.get("speech_recognition_result") or {}
            sr_type = sr.get("@type", "")
            transcript = ""
            transcript_pending = False
            if sr_type == "speechRecognitionResultText":
                transcript = str(sr.get("text") or "")
            elif sr_type == "speechRecognitionResultPending":
                transcript = str(sr.get("partial_text") or "")
                transcript_pending = True
            return f"Voice message ({dur}s)", {
                "kind": "voice",
                "text": cap,
                "entities": ents,
                "duration": dur,
                "waveform": wf,
                "is_listened": bool(content.get("is_listened")),
                "transcript": transcript,
                "transcript_pending": transcript_pending,
                "file": finfo,
            }

        if ctype == "messageAudio":
            cap, ents = self._utf16_entities_to_spans(content.get("caption"))
            au = content.get("audio") or {}
            dur = int(au.get("duration") or 0)
            title = str(au.get("title") or au.get("file_name") or "Audio")
            performer = str(au.get("performer") or "")
            finfo = self._register_file(au.get("audio"), auto_dl_limit=0)
            return f"🎵 {performer + ' - ' if performer else ''}{title}", {
                "kind": "audio",
                "text": cap,
                "entities": ents,
                "title": title,
                "performer": performer,
                "duration": dur,
                "file_name": str(au.get("file_name") or ""),
                "file": finfo,
            }

        if ctype in ("messageVideo", "messageAnimation"):
            cap, ents = self._utf16_entities_to_spans(content.get("caption"))
            is_anim = ctype == "messageAnimation"
            vid = content.get("animation" if is_anim else "video") or {}
            dur = int(vid.get("duration") or 0)
            thumb_obj = vid.get("thumbnail") or {}
            thumb_f = self._register_file(
                thumb_obj.get("file"),
                auto_dl_limit=1048576 if auto_media else 0,
            )
            full_f = self._register_file(
                vid.get("animation" if is_anim else "video"),
                auto_dl_limit=0,
            )
            tag = "GIF" if is_anim else "Video"
            clean_cap = cap.replace("\n", " ").strip()
            return (clean_cap if clean_cap else tag), {
                "kind": "animation" if is_anim else "video",
                "text": cap,
                "entities": ents,
                "duration": dur,
                "width": int(vid.get("width") or 320),
                "height": int(vid.get("height") or 180),
                "file_name": str(vid.get("file_name") or ""),
                "has_spoiler": bool(content.get("has_spoiler")),
                "thumb": thumb_f,
                "file": full_f,
            }

        if ctype == "messageVideoNote":
            vn = content.get("video_note") or {}
            dur = int(vn.get("duration") or 0)
            length = int(vn.get("length") or 240)
            thumb_obj = vn.get("thumbnail") or {}
            thumb_f = self._register_file(
                thumb_obj.get("file"),
                auto_dl_limit=1048576 if auto_media else 0,
            )
            full_f = self._register_file(vn.get("video"), auto_dl_limit=0)
            return f"Video message ({dur}s)", {
                "kind": "video_note",
                "text": "",
                "entities": [],
                "duration": dur,
                "width": length,
                "height": length,
                "is_viewed": bool(content.get("is_viewed")),
                "thumb": thumb_f,
                "file": full_f,
            }

        if ctype == "messageAnimatedEmoji":
            ae = content.get("animated_emoji") or {}
            st = ae.get("sticker") or {}
            emoji = str(content.get("emoji") or st.get("emoji") or "✨")
            fmt = (st.get("format") or {}).get("@type", "")
            is_static = fmt in ("stickerFormatWebp", "")
            finfo = self._register_file(
                st.get("sticker") if is_static else (st.get("thumbnail") or {}).get("file"),
                auto_dl_limit=1048576 if auto_media else 0,
            )
            return emoji, {
                "kind": "animated_emoji",
                "emoji": emoji,
                "width": int(ae.get("sticker_width") or st.get("width") or 128),
                "height": int(ae.get("sticker_height") or st.get("height") or 128),
                "file": finfo,
            }

        if ctype == "messageContact":
            c = content.get("contact") or {}
            fn = str(c.get("first_name") or "").strip()
            ln = str(c.get("last_name") or "").strip()
            full_name = f"{fn} {ln}".strip() or "Contact"
            phone = str(c.get("phone_number") or "")
            uid = int(c.get("user_id") or 0)
            return f"👤 {full_name}", {
                "kind": "contact",
                "full_name": full_name,
                "phone_number": phone,
                "user_id": uid,
                "text": "",
                "entities": [],
            }

        if ctype in ("messageLocation", "messageVenue"):
            venue = content.get("venue") if ctype == "messageVenue" else None
            loc = (venue.get("location") if isinstance(venue, dict) else content.get("location")) or {}
            lat = float(loc.get("latitude") or 0.0)
            lon = float(loc.get("longitude") or 0.0)
            vtitle = str((venue or {}).get("title") or "")
            vaddr = str((venue or {}).get("address") or "")
            lbl = f"📍 {vtitle}" if vtitle else f"📍 Location ({lat:.4f}, {lon:.4f})"
            return lbl, {
                "kind": "location",
                "latitude": lat,
                "longitude": lon,
                "venue_title": vtitle,
                "venue_address": vaddr,
                "text": "",
                "entities": [],
            }

        if ctype == "messageDice":
            em = str(content.get("emoji") or "🎲")
            val = int(content.get("value") or 0)
            return f"{em} {val if val > 0 else ''}".strip(), {
                "kind": "dice",
                "emoji": em,
                "value": val,
                "text": "",
                "entities": [],
            }

        if ctype == "messageCall":
            dur = int(content.get("duration") or 0)
            is_vid = bool(content.get("is_video"))
            disc = str((content.get("discard_reason") or {}).get("@type") or "")
            missed = "Missed" in disc or "Declined" in disc
            lbl = ("Missed " if missed else "") + ("Video Call" if is_vid else "Voice Call")
            return f"📞 {lbl}", {
                "kind": "call",
                "duration": dur,
                "is_video": is_vid,
                "is_missed": missed,
                "text": "",
                "entities": [],
            }

        if ctype == "messageDocument":
            cap, ents = self._utf16_entities_to_spans(content.get("caption"))
            doc = content.get("document") or {}
            fname = str(doc.get("file_name") or "Document")
            mime = str(doc.get("mime_type") or "")
            finfo = self._register_file(doc.get("document"), auto_dl_limit=0)
            return (cap.replace("\n", " ").strip() if cap else fname), {
                "kind": "document",
                "text": cap,
                "entities": ents,
                "file_name": fname,
                "mime_type": mime,
                "file": finfo,
            }

        if ctype == "messagePoll":
            poll = content.get("poll") or {}
            q_txt = str((poll.get("question") or {}).get("text") or "Poll")
            total_voters = int(poll.get("total_voter_count") or 0)
            opts: List[Dict[str, Any]] = []
            for idx, opt in enumerate(poll.get("options") or []):
                opts.append(
                    {
                        "index": idx,
                        "text": str((opt.get("text") or {}).get("text") or ""),
                        "voter_count": int(opt.get("voter_count") or 0),
                        "vote_percentage": int(opt.get("vote_percentage") or 0),
                        "is_chosen": bool(opt.get("is_chosen")),
                    }
                )
            return f"📊 Poll: {q_txt}", {
                "kind": "poll",
                "question": q_txt,
                "total_voters": total_voters,
                "is_closed": bool(poll.get("is_closed")),
                "is_anonymous": bool(poll.get("is_anonymous", True)),
                "options": opts,
            }

        # Service & system messages
        service_map = {
            "messagePinMessage": "Pinned a message",
            "messageChatAddMembers": "Joined the group",
            "messageChatJoinByLink": "Joined via invite link",
            "messageChatJoinByRequest": "Was approved to join",
            "messageChatDeleteMember": "Left the group",
            "messageChatChangeTitle": f"Changed title to «{content.get('title', '')}»",
            "messageForumTopicCreated": f"Created topic «{content.get('name', '')}»",
            "messageScreenshotTaken": "Took a screenshot",
        }
        svc_text = service_map.get(ctype, ctype.replace("message", ""))
        return svc_text, {"kind": "service", "text": svc_text, "entities": []}

    def _normalize_message(
        self,
        msg: Dict[str, Any],
        chat: Optional[Dict[str, Any]] = None,
        auto_media: bool = True,
    ) -> Dict[str, Any]:
        mid = int(msg.get("id") or 0)
        cid = int(msg.get("chat_id") or 0)
        if chat is None:
            with self._state_lock:
                chat = self.chats.get(cid)
        out_p = bool(msg.get("is_outgoing"))
        read_outbox_max = int((chat or {}).get("last_read_outbox_message_id") or 0)
        sending = msg.get("sending_state")
        if isinstance(sending, dict):
            st_kind = sending.get("@type", "")
            delivery = "failed" if "Failed" in st_kind else "pending"
        elif out_p:
            delivery = "read" if mid <= read_outbox_max else "sent"
        else:
            delivery = "incoming"

        sender_id, sender_name, sender_avatar = self._sender_info(
            msg.get("sender_id"),
            auto_media=auto_media,
        )
        sender_short = sender_name
        raw_sender = msg.get("sender_id")
        if isinstance(raw_sender, dict) and raw_sender.get("@type") == "messageSenderUser":
            sender_short = self._user_short_name(int(raw_sender.get("user_id") or 0))
        sender_rank = str(msg.get("author_signature") or "").strip()
        if not sender_rank and sender_id > 0:
            with self._state_lock:
                sender_rank = (self.chat_admins.get(cid) or {}).get(sender_id, "")
        preview, norm_content = self._summarize_content(msg.get("content"), auto_media=auto_media)

        # Reply reference (with peer_id, forward source, and optional mini thumbnail)
        reply_info: Optional[Dict[str, Any]] = None
        rep = msg.get("reply_to")
        if isinstance(rep, dict) and rep.get("@type") == "messageReplyToMessage":
            rmid = int(rep.get("message_id") or 0)
            rcid = int(rep.get("chat_id") or cid)
            r_peer_id = rcid
            r_author = ""
            r_fwd = ""
            r_thumb = ""
            r_text = ""
            quote = rep.get("quote")
            if isinstance(quote, dict):
                r_text = str((quote.get("text") or {}).get("text") or "")
            with self._state_lock:
                target = (self.messages_by_chat.get(rcid) or {}).get(rmid)
            if target:
                r_peer_id, r_author, _ = self._sender_info(
                    target.get("sender_id"),
                    auto_media=False,
                )
                tfwd = target.get("forward_info")
                if isinstance(tfwd, dict):
                    torig = tfwd.get("origin") or {}
                    tot = torig.get("@type", "")
                    if tot == "messageOriginUser":
                        r_fwd = self._user_display_name(int(torig.get("sender_user_id") or 0))
                    elif tot == "messageOriginHiddenUser":
                        r_fwd = str(torig.get("sender_name") or "")
                    elif tot in ("messageOriginChat", "messageOriginChannel"):
                        ocid = int(torig.get("sender_chat_id") or torig.get("chat_id") or 0)
                        with self._state_lock:
                            och = self.chats.get(ocid)
                        r_fwd = str((och or {}).get("title") or torig.get("author_signature") or "")
                t_prev, t_norm = self._summarize_content(target.get("content"), auto_media=auto_media)
                if not r_text:
                    r_text = t_prev
                t_aid = str(target.get("media_album_id") or "")
                if t_aid and t_aid != "0" and r_text in ("", "Photo", "Video"):
                    with self._state_lock:
                        tbucket = list((self.messages_by_chat.get(rcid) or {}).values())
                    for tsm in sorted(tbucket, key=lambda x: int(x.get("id") or 0)):
                        if str(tsm.get("media_album_id") or "") == t_aid:
                            _, tscnt = self._summarize_content(tsm.get("content"), auto_media=False)
                            if tscnt.get("text"):
                                r_text = str(tscnt["text"]).replace("\n", " ").strip()
                                break
                t_f = t_norm.get("thumb") or t_norm.get("file")
                if isinstance(t_f, dict) and t_norm.get("kind") in ("photo", "video", "animation", "sticker"):
                    r_thumb = str(t_f.get("path") or "")
            elif isinstance(rep.get("content"), dict):
                t_prev, t_norm = self._summarize_content(rep.get("content"), auto_media=auto_media)
                if not r_text:
                    r_text = t_prev
                t_f = t_norm.get("thumb") or t_norm.get("file")
                if isinstance(t_f, dict) and t_norm.get("kind") in ("photo", "video", "animation", "sticker"):
                    r_thumb = str(t_f.get("path") or "")
            elif auto_media:
                self._maybe_hydrate_replied_message(cid, mid, rcid, rmid)
            reply_info = {
                "chat_id": rcid,
                "message_id": rmid,
                "peer_id": r_peer_id or rcid,
                "author": r_author or "Message",
                "forward_from": r_fwd,
                "thumb": r_thumb,
                "text": (r_text or "Original message").replace("\n", " ")[:120],
            }

        # Forward info
        fwd_from = ""
        fwd = msg.get("forward_info")
        if isinstance(fwd, dict):
            orig = fwd.get("origin") or {}
            ot = orig.get("@type", "")
            if ot == "messageOriginUser":
                fwd_from = self._user_display_name(int(orig.get("sender_user_id") or 0))
            elif ot == "messageOriginHiddenUser":
                fwd_from = str(orig.get("sender_name") or "Hidden User")
            elif ot in ("messageOriginChat", "messageOriginChannel"):
                ocid = int(orig.get("sender_chat_id") or orig.get("chat_id") or 0)
                with self._state_lock:
                    och = self.chats.get(ocid)
                fwd_from = str((och or {}).get("title") or orig.get("author_signature") or "Channel")

        # Interaction info, Thread Reply Count & Emoji Reactions
        views = 0
        reply_count = 0
        reactions: List[Dict[str, Any]] = []
        inter = msg.get("interaction_info")
        if isinstance(inter, dict):
            views = int(inter.get("view_count") or 0)
            rep_obj = inter.get("reply_info")
            if isinstance(rep_obj, dict):
                reply_count = int(rep_obj.get("reply_count") or 0)
            r_obj = inter.get("reactions")
            r_list = r_obj.get("reactions") if isinstance(r_obj, dict) else (r_obj if isinstance(r_obj, list) else [])
            for item in r_list or []:
                if not isinstance(item, dict):
                    continue
                rt = item.get("type") or {}
                if rt.get("@type") == "reactionTypeEmoji":
                    emoji = str(rt.get("emoji") or "")
                    cnt = int(item.get("total_count") or 0)
                    if emoji and cnt > 0:
                        reactions.append(
                            {
                                "emoji": emoji,
                                "count": cnt,
                                "chosen": bool(item.get("is_chosen")),
                            }
                        )

        topic_id = 0
        top = msg.get("topic_id")
        if isinstance(top, dict):
            topic_id = int(top.get("forum_topic_id") or top.get("message_thread_id") or 0)

        album_raw = msg.get("media_album_id")
        album_id = str(album_raw) if album_raw and str(album_raw) != "0" else ""

        # Inline Bot Keyboard (`replyMarkupInlineKeyboard`)
        inline_rows: List[List[Dict[str, Any]]] = []
        rm = msg.get("reply_markup")
        if isinstance(rm, dict) and rm.get("@type") == "replyMarkupInlineKeyboard":
            for raw_row in rm.get("rows") or []:
                if not isinstance(raw_row, list):
                    continue
                row_out: List[Dict[str, Any]] = []
                for btn in raw_row:
                    if not isinstance(btn, dict):
                        continue
                    btxt = str(btn.get("text") or "").strip()
                    bt = btn.get("type") or {}
                    btk = str(bt.get("@type") or "")
                    if not btxt:
                        continue
                    if btk == "inlineKeyboardButtonTypeUrl":
                        row_out.append({"text": btxt, "kind": "url", "url": str(bt.get("url") or "")})
                    elif btk == "inlineKeyboardButtonTypeWebApp":
                        row_out.append({"text": btxt, "kind": "url", "url": str(bt.get("url") or "")})
                    elif btk == "inlineKeyboardButtonTypeCallback":
                        row_out.append({"text": btxt, "kind": "callback", "data": str(bt.get("data") or "")})
                    elif btk == "inlineKeyboardButtonTypeSwitchInline":
                        row_out.append(
                            {
                                "text": btxt,
                                "kind": "switch_inline",
                                "query": str(bt.get("query") or ""),
                            }
                        )
                    else:
                        row_out.append({"text": btxt, "kind": "other"})
                if row_out:
                    inline_rows.append(row_out)

        return {
            "id": mid,
            "chat_id": cid,
            "topic_id": topic_id,
            "album_id": album_id,
            "sender_id": sender_id,
            "sender_name": sender_name,
            "sender_short": sender_short,
            "sender_rank": sender_rank,
            "sender_avatar": sender_avatar,
            "is_outgoing": out_p,
            "is_channel_post": bool(msg.get("is_channel_post")),
            "is_pinned": bool(msg.get("is_pinned")),
            "date": int(msg.get("date") or 0),
            "edited": int(msg.get("edit_date") or 0) > 0,
            "delivery": delivery,
            "views": views,
            "reply_count": reply_count,
            "forward_from": fwd_from,
            "reply_to": reply_info,
            "reactions": reactions,
            "reply_markup": inline_rows,
            "preview": preview,
            "content": norm_content,
        }

    def _group_album_messages(self, ordered: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
        """Merge consecutive messages sharing a non-empty `album_id` into one mosaic bubble."""
        if not ordered:
            return []
        grouped: List[Dict[str, Any]] = []
        for m in ordered:
            aid = str(m.get("album_id") or "")
            ck = (m.get("content") or {}).get("kind", "")
            if (
                aid
                and ck in ("photo", "video", "animation")
                and grouped
                and str(grouped[-1].get("album_id") or "") == aid
            ):
                prev = grouped[-1]
                pcnt = dict(prev["content"])
                items = list(pcnt.get("items") or [])
                if not items:
                    items.append(
                        {
                            "message_id": prev["id"],
                            "kind": pcnt.get("kind", "photo"),
                            "width": pcnt.get("width", 320),
                            "height": pcnt.get("height", 240),
                            "duration": pcnt.get("duration", 0),
                            "has_spoiler": bool(pcnt.get("has_spoiler")),
                            "thumb": pcnt.get("thumb"),
                            "file": pcnt.get("file"),
                        }
                    )
                mcnt = m.get("content") or {}
                items.append(
                    {
                        "message_id": m["id"],
                        "kind": mcnt.get("kind", "photo"),
                        "width": mcnt.get("width", 320),
                        "height": mcnt.get("height", 240),
                        "duration": mcnt.get("duration", 0),
                        "has_spoiler": bool(mcnt.get("has_spoiler")),
                        "thumb": mcnt.get("thumb"),
                        "file": mcnt.get("file"),
                    }
                )
                pcnt["kind"] = "album"
                pcnt["items"] = items
                if not pcnt.get("text") and mcnt.get("text"):
                    pcnt["text"] = mcnt["text"]
                    pcnt["entities"] = mcnt.get("entities") or []
                prev["content"] = pcnt
                if not prev.get("reactions") and m.get("reactions"):
                    prev["reactions"] = m["reactions"]
                prev["views"] = max(int(prev.get("views") or 0), int(m.get("views") or 0))
                prev["reply_count"] = max(int(prev.get("reply_count") or 0), int(m.get("reply_count") or 0))
            else:
                grouped.append(m)
        return grouped

    def _coalesce_album_in_chat(
        self,
        cid: int,
        raw_msg: Dict[str, Any],
        auto_media: bool = False,
    ) -> Tuple[List[int], Dict[str, Any]]:
        """Normalize `raw_msg`; if part of a visual `media_album_id`, return `(member_ids, grouped_msg)`."""
        aid = str(raw_msg.get("media_album_id") or "")
        if not aid or aid == "0":
            return [], self._normalize_message(raw_msg, auto_media=auto_media)
        with self._state_lock:
            bucket = self.messages_by_chat.get(cid) or {}
            ch_ref = self.chats.get(cid)
            siblings = [
                m
                for m in bucket.values()
                if str(m.get("media_album_id") or "") == aid
            ]
        if len(siblings) <= 1:
            return [], self._normalize_message(raw_msg, ch_ref, auto_media=auto_media)
        norm_sibs = sorted(
            [self._normalize_message(m, ch_ref, auto_media=auto_media) for m in siblings],
            key=lambda x: (x["date"], x["id"]),
        )
        grouped = self._group_album_messages(norm_sibs)
        for gm in grouped:
            if str(gm.get("album_id") or "") == aid and (gm.get("content") or {}).get("kind") == "album":
                member_ids = [int(x["id"]) for x in norm_sibs]
                return member_ids, gm
        return [], self._normalize_message(raw_msg, ch_ref, auto_media=auto_media)

    def _finalize_sent_message(self, cid: int, raw_msg: Dict[str, Any]) -> Dict[str, Any]:
        """Resolve `send_*` response against any fast `updateMessageSendSucceeded` that arrived first."""
        mid = int(raw_msg.get("id") or 0)
        with self._state_lock:
            replaced = self._replaced_temp_ids.pop((cid, mid), None)
            effective = replaced if isinstance(replaced, dict) else raw_msg
            eff_id = int(effective.get("id") or 0)
            if eff_id > 0:
                self.messages_by_chat.setdefault(cid, {})[eff_id] = effective
        return self._normalize_message(effective, auto_media=True)

    def _snapshot_enabled_proxies(self) -> List[Dict[str, Any]]:
        if self.td is None:
            return []
        existing = self.td_call_sync({"@type": "getProxies"}, timeout=1.8)
        saved: List[Dict[str, Any]] = []
        for p in existing.get("proxies") or []:
            if isinstance(p, dict) and p.get("is_enabled"):
                saved.append(dict(p))
        return saved

    def _restore_saved_proxies(self) -> None:
        if self.td is None or not self._saved_proxies:
            return
        proxies = list(self._saved_proxies)
        self._saved_proxies.clear()
        for p in proxies:
            inn = p.get("proxy") if isinstance(p.get("proxy"), dict) else p
            srv = str(inn.get("server") or "").strip()
            prt = int(inn.get("port") or 0)
            pt = inn.get("type")
            if srv and prt > 0 and isinstance(pt, dict):
                self.td_call(
                    {
                        "@type": "addProxy",
                        "proxy": {"@type": "proxy", "server": srv, "port": prt, "type": pt},
                        "enable": True,
                        "comment": "egaf-telegram",
                    }
                )

    def _clear_runtime_caches(self) -> None:
        with self._state_lock:
            self.me = None
            self.users.clear()
            self.basic_groups.clear()
            self.supergroups.clear()
            self.files.clear()
            self.chats.clear()
            self.folders = []
            self.chat_actions.clear()
            self.chat_action_deadlines.clear()
            self.messages_by_chat.clear()
            self.active_chat_id = 0
            self._private_chat_by_uid.clear()
            self._group_chat_by_gid.clear()
            self._sgroup_chat_by_sgid.clear()
            self._chat_by_avatar_fid.clear()
            self._patched_chats.clear()
            self._status_patched_chats.clear()
            self._dirty_files.clear()
            self._auto_downloaded.clear()
            self._hydrated_albums.clear()
            self._hydrated_replies.clear()
            self._hydrated_admins.clear()
            self.chat_admins.clear()
            self._replaced_temp_ids.clear()
            self._last_chats_fp = ""

    def _chat_is_listed(self, chat: Optional[Dict[str, Any]]) -> bool:
        """Return True iff CHAT belongs to any user chat list (main, archive, or folder)."""
        if not isinstance(chat, dict):
            return False
        for pos in chat.get("positions") or []:
            if int(pos.get("order") or 0) > 0:
                return True
        return False

    def _should_track_chat(self, cid: int, chat: Optional[Dict[str, Any]] = None) -> bool:
        """Return True iff CID is in the user's chat lists or is the currently open chat."""
        if cid == 0:
            return False
        with self._state_lock:
            if cid == self.active_chat_id:
                return True
            ch = chat if chat is not None else self.chats.get(cid)
            return self._chat_is_listed(ch)

    def _chat_position_in(self, chat: Dict[str, Any], list_spec: str) -> Tuple[int, bool]:
        for pos in chat.get("positions") or []:
            cl = pos.get("list") or {}
            ct = cl.get("@type")
            order = int(pos.get("order") or 0)
            if order <= 0:
                continue
            pinned = bool(pos.get("is_pinned"))
            if list_spec == "main" and ct == "chatListMain":
                return order, pinned
            if list_spec == "archive" and ct == "chatListArchive":
                return order, pinned
            if list_spec.startswith("folder:") and ct == "chatListFolder":
                fid = int(list_spec.split(":", 1)[1])
                if int(cl.get("chat_folder_id") or -1) == fid:
                    return order, pinned
        return 0, False

    def _normalize_chat(self, chat: Dict[str, Any], list_spec: str = "main") -> Dict[str, Any]:
        cid = int(chat.get("id") or 0)
        title = str(chat.get("title") or "Chat")
        ctype_obj = chat.get("type") or {}
        ct = str(ctype_obj.get("@type") or "")
        peer_kind = "private"
        is_verified = False
        is_forum = False
        is_online = False
        subtitle = ""
        username = ""
        member_count = 0
        my_id = int((self.me or {}).get("id") or 0)
        is_saved = False

        if ct == "chatTypePrivate":
            uid = int(ctype_obj.get("user_id") or 0)
            if my_id > 0 and uid == my_id:
                is_saved = True
                title = "Saved Messages"
                peer_kind = "saved"
                subtitle = "Cloud storage & notes"
            else:
                with self._state_lock:
                    u = self.users.get(uid) or {}
                if u.get("type", {}).get("@type") == "userTypeBot":
                    peer_kind = "bot"
                is_verified = bool((u.get("verification_status") or {}).get("is_verified") or u.get("is_verified"))
                username = self._user_username(u)
                is_online, subtitle = self._user_status_str(u)
        elif ct == "chatTypeBasicGroup":
            peer_kind = "group"
            gid = int(ctype_obj.get("basic_group_id") or 0)
            with self._state_lock:
                bg = self.basic_groups.get(gid) or {}
            member_count = int(bg.get("member_count") or 0)
            subtitle = f"{member_count} members" if member_count else "group"
        elif ct == "chatTypeSupergroup":
            sgid = int(ctype_obj.get("supergroup_id") or 0)
            is_chan = bool(ctype_obj.get("is_channel"))
            peer_kind = "channel" if is_chan else "supergroup"
            with self._state_lock:
                sg = self.supergroups.get(sgid) or {}
            is_forum = bool(sg.get("is_forum"))
            is_verified = bool((sg.get("verification_status") or {}).get("is_verified") or sg.get("is_verified"))
            username = self._user_username(sg)
            member_count = int(sg.get("member_count") or 0)
            unit = "subscribers" if is_chan else "members"
            subtitle = f"{member_count:,} {unit}" if member_count else peer_kind
        elif ct == "chatTypeSecret":
            peer_kind = "secret"
            subtitle = "secret chat"

        avatar_path = ""
        photo = chat.get("photo")
        if isinstance(photo, dict):
            av_lim = 2097152 if self._should_track_chat(cid, chat) else 0
            finfo = self._register_file(photo.get("small"), auto_dl_limit=av_lim, priority=24)
            if finfo:
                avatar_path = finfo["path"]

        order, is_pinned = self._chat_position_in(chat, "archive" if list_spec == "archive" else (list_spec if list_spec.startswith("folder:") else "main"))
        in_archive, _ = self._chat_position_in(chat, "archive")

        notif = chat.get("notification_settings") or {}
        muted = int(notif.get("mute_for") or 0) > 0

        last_msg = chat.get("last_message")
        last_preview = ""
        last_sender = ""
        last_date = 0
        last_out = False
        last_delivery = ""
        last_forwarded = False
        last_thumbs: List[str] = []
        if isinstance(last_msg, dict):
            # Sidebar 1-line summary must NEVER trigger background media downloads
            # across unopened chats; reuse already-cached local thumbnails if present.
            norm_m = self._normalize_message(last_msg, chat, auto_media=False)
            last_preview = norm_m["preview"]
            last_date = norm_m["date"]
            last_out = norm_m["is_outgoing"]
            last_delivery = norm_m["delivery"]
            last_forwarded = bool(norm_m.get("forward_from"))
            lcnt = norm_m.get("content") or {}
            lkind = lcnt.get("kind", "")
            if lkind == "text":
                lp_obj = lcnt.get("link_preview")
                if isinstance(lp_obj, dict):
                    lpt = lp_obj.get("thumb")
                    if isinstance(lpt, dict) and lpt.get("path"):
                        last_thumbs.append(str(lpt["path"]))
            elif lkind in ("photo", "video", "animation"):
                tf = lcnt.get("thumb") or lcnt.get("file")
                if isinstance(tf, dict) and tf.get("path"):
                    last_thumbs.append(str(tf["path"]))
                # Collect sibling album thumbnails cached in memory if part of an album
                aid = str(norm_m.get("album_id") or "")
                album_cap = ""
                if aid:
                    with self._state_lock:
                        bucket = list((self.messages_by_chat.get(cid) or {}).values())
                    sibs = [
                        sm
                        for sm in bucket
                        if str(sm.get("media_album_id") or "") == aid
                    ]
                    sibs.sort(key=lambda x: int(x.get("id") or 0))
                    album_thumbs: List[str] = []
                    for sm in sibs:
                        _, scnt = self._summarize_content(sm.get("content"), auto_media=False)
                        if not album_cap and scnt.get("text"):
                            album_cap = str(scnt["text"]).replace("\n", " ").strip()
                        stf = scnt.get("thumb") or scnt.get("file")
                        if isinstance(stf, dict) and stf.get("path"):
                            p_str = str(stf["path"])
                            if p_str not in album_thumbs:
                                album_thumbs.append(p_str)
                    if album_thumbs:
                        last_thumbs = album_thumbs[:3]
                raw_cap = album_cap or str(lcnt.get("text") or "").replace("\n", " ").strip()
                if lkind == "photo":
                    last_preview = raw_cap if raw_cap else "Photo"
                elif lkind == "video":
                    last_preview = raw_cap if raw_cap else "Video"
                elif lkind == "animation":
                    last_preview = raw_cap if raw_cap else "GIF"
            if peer_kind in ("group", "supergroup") and not is_saved:
                if last_forwarded and norm_m.get("forward_from") and last_out:
                    last_sender = norm_m["forward_from"]
                elif last_out:
                    last_sender = "You"
                else:
                    last_sender = str(norm_m.get("sender_short") or norm_m.get("sender_name") or "")

        draft_text = ""
        draft = chat.get("draft_message")
        if isinstance(draft, dict):
            dc = draft.get("input_message_text") or draft.get("content") or {}
            draft_text = str((dc.get("text") or {}).get("text") or "")

        perms = chat.get("permissions") or {}
        can_send = True
        if peer_kind == "channel":
            # Check admin status in supergroup
            sgid = int(ctype_obj.get("supergroup_id") or 0)
            with self._state_lock:
                sg = self.supergroups.get(sgid) or {}
            st_type = (sg.get("status") or {}).get("@type", "")
            can_send = st_type in ("chatMemberStatusCreator", "chatMemberStatusAdministrator")
        elif "can_send_basic_messages" in perms:
            can_send = bool(perms.get("can_send_basic_messages", True))

        if last_preview:
            last_preview = " ".join(str(last_preview).split())
            if len(last_preview) > 180:
                last_preview = last_preview[:180] + "…"

        return {
            "id": cid,
            "title": title,
            "kind": peer_kind,
            "username": username,
            "subtitle": subtitle,
            "avatar": avatar_path,
            "is_online": is_online,
            "is_verified": is_verified,
            "is_forum": is_forum,
            "is_saved": is_saved,
            "is_pinned": is_pinned,
            "is_archived": in_archive > 0,
            "is_muted": muted,
            "can_send": can_send,
            "member_count": member_count,
            "order": str(order),
            "is_marked_unread": bool(chat.get("is_marked_as_unread")),
            "unread_count": int(chat.get("unread_count") or 0),
            "unread_mentions": int(chat.get("unread_mention_count") or 0),
            "unread_reactions": int(chat.get("unread_reaction_count") or 0),
            "typing": self.chat_actions.get(cid, ""),
            "draft": draft_text,
            "last_preview": last_preview,
            "last_sender": last_sender,
            "last_date": last_date,
            "last_outgoing": last_out,
            "last_delivery": last_delivery,
            "last_forwarded": last_forwarded,
            "last_thumbs": last_thumbs[:3],
            "last_read_inbox_id": int(chat.get("last_read_inbox_message_id") or 0),
        }

    def snapshot_chats(self, list_spec: str = "main") -> Dict[str, Any]:
        with self._state_lock:
            all_chats = list(self.chats.values())
            folders_copy = list(self.folders)

        rows: List[Tuple[int, Dict[str, Any]]] = []
        archived_unread = 0
        archived_total = 0
        main_unread = 0
        cat_unreads = {
            "unread": 0,
            "personal": 0,
            "groups": 0,
            "channels": 0,
            "bots": 0,
        }

        for ch in all_chats:
            arch_ord, _ = self._chat_position_in(ch, "archive")
            if arch_ord > 0:
                archived_total += 1
                archived_unread += int(ch.get("unread_count") or 0)
            main_ord, _ = self._chat_position_in(ch, "main")
            u_cnt = int(ch.get("unread_count") or 0)
            is_unmuted = int((ch.get("notification_settings") or {}).get("mute_for") or 0) == 0
            if main_ord > 0:
                if is_unmuted:
                    main_unread += u_cnt
                if u_cnt > 0 or bool(ch.get("is_marked_as_unread")):
                    cat_unreads["unread"] += 1
                if u_cnt > 0 and is_unmuted:
                    ct_o = ch.get("type") or {}
                    ct_k = ct_o.get("@type", "")
                    if ct_k == "chatTypePrivate":
                        uid_c = int(ct_o.get("user_id") or 0)
                        u_c = self.users.get(uid_c) or {}
                        if (u_c.get("type") or {}).get("@type") == "userTypeBot":
                            cat_unreads["bots"] += u_cnt
                        else:
                            cat_unreads["personal"] += u_cnt
                    elif ct_k == "chatTypeBasicGroup":
                        cat_unreads["groups"] += u_cnt
                    elif ct_k == "chatTypeSupergroup":
                        if ct_o.get("is_channel"):
                            cat_unreads["channels"] += u_cnt
                        else:
                            cat_unreads["groups"] += u_cnt

            if list_spec == "unread":
                eff_ord = main_ord
                if eff_ord > 0 and (
                    int(ch.get("unread_count") or 0) > 0
                    or bool(ch.get("is_marked_as_unread"))
                ):
                    rows.append((eff_ord, self._normalize_chat(ch, "main")))
            elif list_spec in ("personal", "groups", "channels", "bots"):
                if main_ord > 0:
                    norm_c = self._normalize_chat(ch, "main")
                    ck = norm_c.get("kind", "")
                    match_cat = (
                        (list_spec == "personal" and ck in ("private", "saved"))
                        or (list_spec == "groups" and ck in ("group", "supergroup"))
                        or (list_spec == "channels" and ck == "channel")
                        or (list_spec == "bots" and ck == "bot")
                    )
                    if match_cat:
                        rows.append((main_ord, norm_c))
            else:
                ord_val, _ = self._chat_position_in(ch, list_spec)
                if ord_val > 0:
                    rows.append((ord_val, self._normalize_chat(ch, list_spec)))

        rows.sort(key=lambda pair: (1 if pair[1].get("is_pinned") else 0, pair[0]), reverse=True)

        # Compute unread counts per folder
        enriched_folders: List[Dict[str, Any]] = []
        for f in folders_copy:
            fspec = f"folder:{f['id']}"
            funread = 0
            for ch in all_chats:
                fo, _ = self._chat_position_in(ch, fspec)
                if fo > 0:
                    funread += int(ch.get("unread_count") or 0)
            fc = dict(f)
            fc["unread_count"] = funread
            enriched_folders.append(fc)

        return {
            "list_spec": list_spec,
            "chats": [r[1] for r in rows[:160]],
            "folders": enriched_folders,
            "main_unread": main_unread,
            "archived_total": archived_total,
            "archived_unread": archived_unread,
            "category_unreads": cat_unreads,
        }

    def auth_snapshot(self) -> Dict[str, Any]:
        me_norm: Optional[Dict[str, Any]] = None
        if isinstance(self.me, dict):
            uid = int(self.me.get("id") or 0)
            avatar = ""
            if isinstance(self.me.get("profile_photo"), dict):
                finfo = self._register_file(self.me["profile_photo"].get("small"), auto_dl_limit=524288)
                if finfo:
                    avatar = finfo["path"]
            me_norm = {
                "id": uid,
                "name": self._user_display_name(uid),
                "username": self._user_username(self.me),
                "phone": str(self.me.get("phone_number") or ""),
                "avatar": avatar,
            }
        return {
            "auth_state": self.auth_state,
            "auth_mode": self.auth_mode,
            "auth_error": self.auth_error,
            "qr_link": self.qr_link,
            "qr_path": self.qr_path,
            "password_hint": self.password_hint,
            "code_info": self.code_info,
            "connection_state": self.connection_state,
            "api_source": self.api_source,
            "me": me_norm,
        }

    # ---- TDLib Event Loop ----

    def _handle_auth_update(self, astate: Dict[str, Any]) -> None:
        kind = str(astate.get("@type") or "")
        self.auth_error = ""
        if kind == "authorizationStateWaitTdlibParameters":
            self.auth_state = "initializing"
            self.td_db_dir.mkdir(parents=True, exist_ok=True)
            self.td_files_dir.mkdir(parents=True, exist_ok=True)
            self.td_call(
                {
                    "@type": "setTdlibParameters",
                    "use_test_dc": False,
                    "database_directory": str(self.td_db_dir),
                    "files_directory": str(self.td_files_dir),
                    "database_encryption_key": "",
                    "use_file_database": True,
                    "use_chat_info_database": True,
                    "use_message_database": True,
                    "use_secret_chats": False,
                    "api_id": self.api_id,
                    "api_hash": self.api_hash,
                    "system_language_code": "en",
                    "device_model": f"EGAF Emacs ({platform.system()})",
                    "system_version": platform.release(),
                    "application_version": "0.1.0",
                }
            )
            return

        self._init_done.set()
        if kind in ("authorizationStateWaitPhoneNumber", "authorizationStateReady"):
            self._restore_saved_proxies()
            self._auto_heal_dead_local_proxy()

        if kind == "authorizationStateWaitPhoneNumber":
            if self.auth_mode == "qr":
                self.auth_state = "requesting_qr"
                self.td_call({"@type": "requestQrCodeAuthentication", "other_user_ids": []})
            else:
                self.auth_state = "wait_phone"
            self.emit_event("auth", self.auth_snapshot())
            return

        if kind == "authorizationStateWaitOtherDeviceConfirmation":
            link = str(astate.get("link") or "")
            self.qr_link = link
            if link:
                digest = hashlib.sha1(link.encode("utf-8")).hexdigest()[:12]
                out_png = self.qr_dir / f"tg-qr-{digest}.png"
                try:
                    self.qr_path = write_qr_png(link, out_png, scale=8, quiet=3)
                except Exception as exc:
                    self.auth_error = f"QR render error: {exc}"
            self.auth_state = "wait_qr"
            self.emit_event("auth", self.auth_snapshot())
            return

        if kind == "authorizationStateWaitCode":
            cinfo = astate.get("code_info") or {}
            self.code_info = {
                "phone": str(cinfo.get("phone_number") or ""),
                "type": str((cinfo.get("type") or {}).get("@type") or ""),
            }
            self.auth_state = "wait_code"
            self.emit_event("auth", self.auth_snapshot())
            return

        if kind == "authorizationStateWaitPassword":
            self.password_hint = str(astate.get("password_hint") or "")
            self.auth_state = "wait_password"
            self.emit_event("auth", self.auth_snapshot())
            return

        if kind == "authorizationStateReady":
            self.auth_state = "ready"
            self.qr_link = ""
            self.qr_path = ""
            for old_qr in self.qr_dir.glob("tg-qr-*.png"):
                try:
                    old_qr.unlink()
                except OSError:
                    pass

            def _on_me(res: Dict[str, Any]) -> None:
                if res.get("@type") == "user":
                    with self._state_lock:
                        self.me = res
                        self.users[int(res.get("id") or 0)] = res
                self.emit_event("auth", self.auth_snapshot())

            self.td_call({"@type": "getMe"}, _on_me)
            self.td_call({"@type": "loadChats", "chat_list": {"@type": "chatListMain"}, "limit": 80})
            self.td_call({"@type": "loadChats", "chat_list": {"@type": "chatListArchive"}, "limit": 30})
            return

        if kind in ("authorizationStateLoggingOut", "authorizationStateClosing"):
            return

        if kind == "authorizationStateClosed":
            if self._reinit_after_close and self.td is not None and self._running:
                wipe_db = self._wipe_db_on_reinit
                self._reinit_after_close = False
                self._wipe_db_on_reinit = False
                self._init_done.clear()
                self._clear_runtime_caches()
                if wipe_db:
                    shutil.rmtree(str(self.td_db_dir), ignore_errors=True)
                self.td_db_dir.mkdir(parents=True, exist_ok=True)
                self.td.client_id = self.td._create()
                self.td_call({"@type": "getOption", "name": "version"})
                return
            self.auth_state = "closed"
            self._closed_event.set()
            self.emit_event("auth", self.auth_snapshot())

    def _process_td_object(self, obj: Dict[str, Any]) -> None:
        extra = obj.get("@extra")
        if isinstance(extra, str):
            cb: Optional[Callable[[Dict[str, Any]], None]] = None
            with self._state_lock:
                cb = self._td_waiters.pop(extra, None)
            if cb is not None:
                try:
                    cb(obj)
                except Exception:
                    pass
                return

        otype = str(obj.get("@type") or "")

        if otype == "updateAuthorizationState":
            self._handle_auth_update(obj.get("authorization_state") or {})
            return

        if otype == "updateConnectionState":
            st = (obj.get("state") or {}).get("@type", "")
            cmap = {
                "connectionStateWaitingForNetwork": "offline",
                "connectionStateConnectingToProxy": "proxy",
                "connectionStateConnecting": "connecting",
                "connectionStateUpdating": "updating",
                "connectionStateReady": "ready",
            }
            self.connection_state = cmap.get(st, "connecting")
            self.emit_event("connection", {"state": self.connection_state})
            return

        if otype == "updateUser":
            u = obj.get("user") or {}
            uid = int(u.get("id") or 0)
            if uid > 0:
                with self._state_lock:
                    self.users[uid] = u
                    if self.me and int(self.me.get("id") or 0) == uid:
                        self.me = u
                    pcid = self._private_chat_by_uid.get(uid)
                    if pcid is not None and self._should_track_chat(pcid):
                        self._patched_chats[pcid] = True
            return

        if otype == "updateUserStatus":
            uid = int(obj.get("user_id") or 0)
            with self._state_lock:
                if uid in self.users:
                    self.users[uid]["status"] = obj.get("status")
                pcid = self._private_chat_by_uid.get(uid)
                if pcid is not None and self._should_track_chat(pcid):
                    self._status_patched_chats[pcid] = True
            return

        if otype == "updateBasicGroup":
            bg = obj.get("basic_group") or {}
            gid = int(bg.get("id") or 0)
            if gid > 0:
                with self._state_lock:
                    self.basic_groups[gid] = bg
                    gcid = self._group_chat_by_gid.get(gid)
                    if gcid is not None and self._should_track_chat(gcid):
                        self._patched_chats[gcid] = True
            return

        if otype == "updateSupergroup":
            sg = obj.get("supergroup") or {}
            sgid = int(sg.get("id") or 0)
            if sgid > 0:
                with self._state_lock:
                    self.supergroups[sgid] = sg
                    scid = self._sgroup_chat_by_sgid.get(sgid)
                    if scid is not None and self._should_track_chat(scid):
                        self._patched_chats[scid] = True
            return

        if otype == "updateChatFolders":
            raw_folders = obj.get("chat_folders") or []
            parsed: List[Dict[str, Any]] = []
            for item in raw_folders:
                if not isinstance(item, dict):
                    continue
                fid = int(item.get("id") or 0)
                name_obj = item.get("name") or {}
                title = str((name_obj.get("text") or {}).get("text") or item.get("title") or "Folder")
                icon_name = str((item.get("icon") or {}).get("name") or "")
                parsed.append({"id": fid, "title": title, "icon": icon_name})
            with self._state_lock:
                self.folders = parsed
            for f in parsed:
                self.td_call(
                    {
                        "@type": "loadChats",
                        "chat_list": {"@type": "chatListFolder", "chat_folder_id": f["id"]},
                        "limit": 50,
                    }
                )
            self._chats_dirty = True
            return

        if otype == "updateNewChat":
            ch = obj.get("chat") or {}
            cid = int(ch.get("id") or 0)
            if cid != 0:
                ct_obj = ch.get("type") or {}
                ct = str(ct_obj.get("@type") or "")
                listed = self._chat_is_listed(ch)
                with self._state_lock:
                    self.chats[cid] = ch
                    cph = ch.get("photo")
                    if isinstance(cph, dict):
                        afid = int((cph.get("small") or {}).get("id") or 0)
                        if afid > 0:
                            self._chat_by_avatar_fid[afid] = cid
                    if ct == "chatTypePrivate":
                        puid = int(ct_obj.get("user_id") or 0)
                        if puid > 0:
                            self._private_chat_by_uid[puid] = cid
                    elif ct == "chatTypeBasicGroup":
                        bgid = int(ct_obj.get("basic_group_id") or 0)
                        if bgid > 0:
                            self._group_chat_by_gid[bgid] = cid
                    elif ct == "chatTypeSupergroup":
                        sgid = int(ct_obj.get("supergroup_id") or 0)
                        if sgid > 0:
                            self._sgroup_chat_by_sgid[sgid] = cid
                # Unlisted chats (e.g. unsubscribed forwarded-source channels) are kept
                # only for title lookup and must NEVER hydrate albums or trigger pushes.
                if listed:
                    self._maybe_hydrate_album_preview(cid, ch.get("last_message"))
                    self._chats_dirty = True
            return

        if otype in (
            "updateChatTitle",
            "updateChatPhoto",
            "updateChatLastMessage",
            "updateChatPosition",
            "updateChatReadInbox",
            "updateChatReadOutbox",
            "updateChatDraftMessage",
            "updateChatNotificationSettings",
            "updateChatUnreadMentionCount",
            "updateChatUnreadReactionCount",
            "updateChatIsMarkedAsUnread",
            "updateChatPermissions",
        ):
            cid = int(obj.get("chat_id") or 0)
            list_changed = False
            with self._state_lock:
                ch = self.chats.get(cid)
                if ch is not None:
                    was_listed = self._chat_is_listed(ch)
                    if otype == "updateChatTitle":
                        ch["title"] = obj.get("title")
                    elif otype == "updateChatPhoto":
                        ch["photo"] = obj.get("photo")
                        cph = ch.get("photo")
                        if isinstance(cph, dict):
                            afid = int((cph.get("small") or {}).get("id") or 0)
                            if afid > 0:
                                self._chat_by_avatar_fid[afid] = cid
                    elif otype == "updateChatPermissions":
                        ch["permissions"] = obj.get("permissions")
                    elif otype == "updateChatLastMessage":
                        ch["last_message"] = obj.get("last_message")
                        pos_list = obj.get("positions")
                        if isinstance(pos_list, list):
                            ch["positions"] = pos_list
                        if self._chat_is_listed(ch):
                            self._maybe_hydrate_album_preview(cid, obj.get("last_message"))
                    elif otype == "updateChatPosition":
                        new_pos = obj.get("position") or {}
                        new_lt = (new_pos.get("list") or {})
                        cur = [
                            p
                            for p in (ch.get("positions") or [])
                            if (p.get("list") or {}) != new_lt
                        ]
                        if int(new_pos.get("order") or 0) > 0:
                            cur.append(new_pos)
                        ch["positions"] = cur
                        list_changed = True
                    elif otype == "updateChatReadInbox":
                        ch["last_read_inbox_message_id"] = obj.get("last_read_inbox_message_id")
                        ch["unread_count"] = obj.get("unread_count")
                    elif otype == "updateChatReadOutbox":
                        ch["last_read_outbox_message_id"] = obj.get("last_read_outbox_message_id")
                    elif otype == "updateChatDraftMessage":
                        ch["draft_message"] = obj.get("draft_message")
                        pos_list = obj.get("positions")
                        if isinstance(pos_list, list):
                            ch["positions"] = pos_list
                    elif otype == "updateChatNotificationSettings":
                        ch["notification_settings"] = obj.get("notification_settings")
                    elif otype == "updateChatUnreadMentionCount":
                        ch["unread_mention_count"] = obj.get("unread_mention_count")
                    elif otype == "updateChatUnreadReactionCount":
                        ch["unread_reaction_count"] = obj.get("unread_reaction_count")
                    elif otype == "updateChatIsMarkedAsUnread":
                        ch["is_marked_as_unread"] = obj.get("is_marked_as_unread")
                    now_listed = self._chat_is_listed(ch)
                    if was_listed != now_listed:
                        list_changed = True
                    if list_changed:
                        self._chats_dirty = True
                    elif now_listed or cid == self.active_chat_id:
                        self._patched_chats[cid] = True
            if otype == "updateChatReadOutbox" and self._should_track_chat(cid):
                self.emit_event(
                    "chat_read_outbox",
                    {
                        "chat_id": cid,
                        "last_read_outbox_message_id": int(obj.get("last_read_outbox_message_id") or 0),
                    },
                )
            return

        if otype == "updateChatAction":
            cid = int(obj.get("chat_id") or 0)
            if not self._should_track_chat(cid):
                return
            act = (obj.get("action") or {}).get("@type", "")
            _, sname, _ = self._sender_info(obj.get("sender_id"), auto_media=False)
            short = sname.split(" ")[0] if sname else ""
            if act == "chatActionCancel" or not act:
                with self._state_lock:
                    self.chat_actions.pop(cid, None)
                    self.chat_action_deadlines.pop(cid, None)
            else:
                verb = "typing…"
                if "Voice" in act:
                    verb = "recording voice…"
                elif "Photo" in act:
                    verb = "sending photo…"
                elif "Video" in act:
                    verb = "sending video…"
                elif "Document" in act:
                    verb = "uploading file…"
                with self._state_lock:
                    self.chat_actions[cid] = f"{short + ' is ' if short else ''}{verb}"
                    self.chat_action_deadlines[cid] = time.time() + 6.0
            with self._state_lock:
                if cid in self.chats and self._should_track_chat(cid):
                    self._patched_chats[cid] = True
            return

        if otype == "updateFile":
            fobj = obj.get("file") or {}
            fid = int(fobj.get("id") or 0)
            if fid > 0:
                with self._state_lock:
                    self.files[fid] = fobj
                finfo = self._file_info(fid)
                if finfo["completed"] or finfo["downloading"] or finfo.get("uploading"):
                    with self._state_lock:
                        self._dirty_files[fid] = True
                if finfo["completed"]:
                    with self._state_lock:
                        av_cid = self._chat_by_avatar_fid.get(fid)
                        if av_cid is not None and self._should_track_chat(av_cid, self.chats.get(av_cid)):
                            self._patched_chats[av_cid] = True
            return

        if otype == "updateNewMessage":
            msg = obj.get("message") or {}
            cid = int(msg.get("chat_id") or 0)
            mid = int(msg.get("id") or 0)
            if cid != 0 and mid != 0:
                with self._state_lock:
                    is_active = cid == self.active_chat_id
                    tracked = is_active or self._chat_is_listed(self.chats.get(cid))
                    if tracked:
                        self.messages_by_chat.setdefault(cid, {})[mid] = msg
                if tracked:
                    member_ids, out_msg = self._coalesce_album_in_chat(cid, msg, auto_media=is_active)
                    if len(member_ids) > 1:
                        self.emit_event(
                            "album_coalesced",
                            {"chat_id": cid, "member_ids": member_ids, "message": out_msg},
                        )
                    else:
                        self.emit_event("new_message", {"message": out_msg})
            return

        if otype == "updateMessageSendSucceeded":
            msg = obj.get("message") or {}
            old_id = int(obj.get("old_message_id") or 0)
            cid = int(msg.get("chat_id") or 0)
            mid = int(msg.get("id") or 0)
            with self._state_lock:
                is_active = cid == self.active_chat_id
                bucket = self.messages_by_chat.setdefault(cid, {})
                bucket.pop(old_id, None)
                bucket[mid] = msg
                if old_id > 0:
                    if len(self._replaced_temp_ids) >= 256:
                        self._replaced_temp_ids.pop(next(iter(self._replaced_temp_ids)), None)
                    self._replaced_temp_ids[(cid, old_id)] = msg
            member_ids, out_msg = self._coalesce_album_in_chat(cid, msg, auto_media=is_active)
            if len(member_ids) > 1:
                self.emit_event(
                    "album_coalesced",
                    {
                        "chat_id": cid,
                        "old_id": old_id,
                        "member_ids": member_ids,
                        "message": out_msg,
                    },
                )
            else:
                self.emit_event(
                    "message_replaced",
                    {"chat_id": cid, "old_id": old_id, "message": out_msg},
                )
            return

        if otype == "updateMessageSendFailed":
            msg = obj.get("message") or {}
            old_id = int(obj.get("old_message_id") or 0)
            cid = int(msg.get("chat_id") or 0)
            mid = int(msg.get("id") or 0)
            err_obj = obj.get("error") or {}
            err_msg = str(err_obj.get("message") or obj.get("error_message") or "Send failed")
            with self._state_lock:
                is_active = cid == self.active_chat_id
                bucket = self.messages_by_chat.setdefault(cid, {})
                if old_id > 0:
                    bucket.pop(old_id, None)
                    self._replaced_temp_ids[(cid, old_id)] = msg
                if mid > 0:
                    bucket[mid] = msg
            self.emit_event(
                "message_send_failed",
                {
                    "chat_id": cid,
                    "old_id": old_id,
                    "error": err_msg,
                    "message": self._normalize_message(msg, auto_media=is_active),
                },
            )
            return

        if otype in (
            "updateMessageContent",
            "updateMessageEdited",
            "updateMessageInteractionInfo",
            "updateMessagePinned",
        ):
            cid = int(obj.get("chat_id") or 0)
            mid = int(obj.get("message_id") or 0)
            existing_ref: Optional[Dict[str, Any]] = None
            with self._state_lock:
                is_active = cid == self.active_chat_id
                existing = (self.messages_by_chat.get(cid) or {}).get(mid)
                if existing is not None:
                    if otype == "updateMessageContent":
                        existing["content"] = obj.get("new_content")
                    elif otype == "updateMessageEdited":
                        existing["edit_date"] = obj.get("edit_date")
                    elif otype == "updateMessageInteractionInfo":
                        existing["interaction_info"] = obj.get("interaction_info")
                    elif otype == "updateMessagePinned":
                        existing["is_pinned"] = bool(obj.get("is_pinned"))
                    existing_ref = existing
            if existing_ref is not None:
                member_ids, out_msg = self._coalesce_album_in_chat(cid, existing_ref, auto_media=is_active)
                if len(member_ids) > 1:
                    self.emit_event(
                        "album_coalesced",
                        {"chat_id": cid, "member_ids": member_ids, "message": out_msg},
                    )
                else:
                    self.emit_event("message_updated", {"message": out_msg})
            return

        if otype == "updateDeleteMessages":
            if not obj.get("from_cache"):
                cid = int(obj.get("chat_id") or 0)
                mids = [int(x) for x in (obj.get("message_ids") or [])]
                with self._state_lock:
                    bucket = self.messages_by_chat.get(cid) or {}
                    for m in mids:
                        bucket.pop(m, None)
                self.emit_event("messages_deleted", {"chat_id": cid, "message_ids": mids})

    def _auto_heal_dead_local_proxy(
        self,
        desired_mode: Optional[str] = None,
        desired_cfg: Optional[Dict[str, Any]] = None,
    ) -> None:
        """Sync or heal persisted TDLib proxy (`addedProxy.proxy.{server,port}`)."""
        import socket as _socket

        def _on_proxies(res: Dict[str, Any]) -> None:
            plist = res.get("proxies") or []
            if desired_mode == "direct":
                for p in plist:
                    if p.get("is_enabled"):
                        self.td_call({"@type": "disableProxy"})
                        break
                return
            if desired_mode in ("socks5", "http", "mtproto") and isinstance(desired_cfg, dict):
                dsrv = str(desired_cfg.get("server") or "127.0.0.1").strip() or "127.0.0.1"
                dprt = int(desired_cfg.get("port") or 7890)
                dusr = str(desired_cfg.get("username") or "").strip()
                dpwd = str(desired_cfg.get("password") or "")
                dsec = str(desired_cfg.get("secret") or "").strip()
                if dsrv in ("127.0.0.1", "localhost", "::1") and dprt > 0:
                    try:
                        with _socket.create_connection((dsrv, dprt), timeout=0.15):
                            pass
                    except OSError:
                        for p in plist:
                            if p.get("is_enabled"):
                                self.td_call({"@type": "disableProxy"})
                                break
                        return
                exp_t = (
                    "proxyTypeMtproto"
                    if desired_mode == "mtproto"
                    else ("proxyTypeHttp" if desired_mode == "http" else "proxyTypeSocks5")
                )
                for p in plist:
                    if not p.get("is_enabled"):
                        continue
                    inn = p.get("proxy") or {}
                    psrv = str(inn.get("server") or p.get("server") or "")
                    pprt = int(inn.get("port") or p.get("port") or 0)
                    pt = str((inn.get("type") or {}).get("@type") or "")
                    if psrv == dsrv and pprt == dprt and pt == exp_t:
                        return
                for p in plist:
                    pid = int(p.get("id") or 0)
                    if pid > 0:
                        self.td_call({"@type": "removeProxy", "proxy_id": pid})
                if desired_mode == "mtproto":
                    ptype_obj: Dict[str, Any] = {"@type": "proxyTypeMtproto", "secret": dsec}
                elif desired_mode == "http":
                    ptype_obj = {
                        "@type": "proxyTypeHttp",
                        "username": dusr,
                        "password": dpwd,
                        "http_only": False,
                    }
                else:
                    ptype_obj = {"@type": "proxyTypeSocks5", "username": dusr, "password": dpwd}
                self.td_call(
                    {
                        "@type": "addProxy",
                        "proxy": {"@type": "proxy", "server": dsrv, "port": dprt, "type": ptype_obj},
                        "enable": True,
                        "comment": "egaf-telegram",
                    }
                )
                return
            for p in plist:
                if not p.get("is_enabled"):
                    continue
                inner = p.get("proxy") or {}
                srv = str(inner.get("server") or p.get("server") or "")
                prt = int(inner.get("port") or p.get("port") or 0)
                ptype = str((inner.get("type") or {}).get("@type") or "")
                if srv in ("127.0.0.1", "localhost", "::1") and prt > 0:
                    alive = False
                    try:
                        with _socket.create_connection((srv, prt), timeout=0.15):
                            alive = True
                    except OSError:
                        alive = False
                    if not alive:
                        self.td_call({"@type": "disableProxy"})
                    elif ptype == "proxyTypeHttp" and prt == 7890:
                        # Mixed port 7890 (SingBox/Mihomo): SOCKS5 carries raw MTProto cleanly!
                        pid = int(p.get("id") or 0)
                        if pid > 0:
                            self.td_call({"@type": "removeProxy", "proxy_id": pid})
                        self.td_call(
                            {
                                "@type": "addProxy",
                                "proxy": {
                                    "@type": "proxy",
                                    "server": srv,
                                    "port": prt,
                                    "type": {"@type": "proxyTypeSocks5", "username": "", "password": ""},
                                },
                                "enable": True,
                                "comment": "egaf-telegram",
                            }
                        )

        self.td_call({"@type": "getProxies"}, _on_proxies)

    def _maybe_hydrate_replied_message(self, cid: int, mid: int, rcid: int, rmid: int) -> None:
        """Asynchronously fetch unhydrated replied-to message via `getRepliedMessage`."""
        if self.td is None or cid == 0 or mid == 0 or rmid == 0:
            return
        key = f"{cid}:{mid}"
        with self._state_lock:
            if key in self._hydrated_replies:
                return
            self._hydrated_replies[key] = True

        def _apply_replied(res: Dict[str, Any]) -> None:
            if res.get("@type") != "message":
                return
            tcid = int(res.get("chat_id") or rcid)
            tmid = int(res.get("id") or rmid)
            norm_child: Optional[Dict[str, Any]] = None
            with self._state_lock:
                is_active = cid == self.active_chat_id
                if tcid != 0 and tmid != 0:
                    self.messages_by_chat.setdefault(tcid, {})[tmid] = res
                child_raw = (self.messages_by_chat.get(cid) or {}).get(mid)
                if child_raw is not None:
                    norm_child = self._normalize_message(child_raw, auto_media=is_active)
            if norm_child is not None:
                self.emit_event("message_updated", {"message": norm_child})

        def _on_replied(res: Dict[str, Any]) -> None:
            if res.get("@type") == "message":
                _apply_replied(res)
            elif rcid != 0 and rmid != 0:
                self.td_call(
                    {"@type": "getMessage", "chat_id": rcid, "message_id": rmid},
                    _apply_replied,
                )

        self.td_call(
            {"@type": "getRepliedMessage", "chat_id": cid, "message_id": mid},
            _on_replied,
        )

    def _hydrate_chat_admins_sync(self, cid: int, ch_raw: Optional[Dict[str, Any]]) -> bool:
        """Populate `self.chat_admins[cid]` once for group/supergroup admin badges."""
        if self.td is None or not isinstance(ch_raw, dict):
            return False
        with self._state_lock:
            if cid in self._hydrated_admins:
                return False
            self._hydrated_admins[cid] = True
        ct_obj = ch_raw.get("type") or {}
        ct = str(ct_obj.get("@type") or "")
        ranks: Dict[int, str] = {}
        if ct == "chatTypeSupergroup" and not ct_obj.get("is_channel"):
            sgid = int(ct_obj.get("supergroup_id") or 0)
            if sgid > 0:
                mres = self.td_call_sync(
                    {
                        "@type": "getSupergroupMembers",
                        "supergroup_id": sgid,
                        "filter": {"@type": "supergroupMembersFilterAdministrators"},
                        "offset": 0,
                        "limit": 50,
                    },
                    timeout=3.5,
                )
                for mem in mres.get("members") or []:
                    mid_obj = mem.get("member_id") or {}
                    if mid_obj.get("@type") == "messageSenderUser":
                        uid = int(mid_obj.get("user_id") or 0)
                        st_obj = mem.get("status") or {}
                        st_kind = str(st_obj.get("@type") or "")
                        ctitle = str(st_obj.get("custom_title") or "").strip()
                        if uid > 0:
                            if ctitle:
                                ranks[uid] = ctitle
                            elif st_kind == "chatMemberStatusCreator":
                                ranks[uid] = "owner"
                            elif st_kind == "chatMemberStatusAdministrator":
                                ranks[uid] = "admin"
        elif ct == "chatTypeBasicGroup":
            gid = int(ct_obj.get("basic_group_id") or 0)
            if gid > 0:
                fi = self.td_call_sync({"@type": "getBasicGroupFullInfo", "basic_group_id": gid}, timeout=3.5)
                for mem in fi.get("members") or []:
                    mid_obj = mem.get("member_id") or {}
                    if mid_obj.get("@type") == "messageSenderUser":
                        uid = int(mid_obj.get("user_id") or 0)
                        st_obj = mem.get("status") or {}
                        st_kind = str(st_obj.get("@type") or "")
                        ctitle = str(st_obj.get("custom_title") or "").strip()
                        if uid > 0:
                            if ctitle:
                                ranks[uid] = ctitle
                            elif st_kind == "chatMemberStatusCreator":
                                ranks[uid] = "owner"
                            elif st_kind == "chatMemberStatusAdministrator":
                                ranks[uid] = "admin"
        if ranks:
            with self._state_lock:
                self.chat_admins[cid] = ranks
            return True
        return False

    def _maybe_hydrate_album_preview(self, cid: int, last_msg: Any) -> None:
        """Hydrate local SQLite album siblings when a chat's last message is an album."""
        if not isinstance(last_msg, dict):
            return
        aid = str(last_msg.get("media_album_id") or "")
        if not aid or aid == "0":
            return
        key = f"{cid}:{aid}"
        with self._state_lock:
            if key in self._hydrated_albums:
                return
            self._hydrated_albums[key] = True

        def _on_local_hist(res: Dict[str, Any]) -> None:
            msgs = res.get("messages") or []
            if not msgs:
                return
            with self._state_lock:
                bucket = self.messages_by_chat.setdefault(cid, {})
                for sm in msgs:
                    smid = int(sm.get("id") or 0)
                    if smid > 0:
                        bucket[smid] = sm
            with self._state_lock:
                self._patched_chats[cid] = True

        self.td_call(
            {
                "@type": "getChatHistory",
                "chat_id": cid,
                "from_message_id": 0,
                "offset": 0,
                "limit": 8,
                "only_local": True,
            },
            _on_local_hist,
        )

    def _unread_counters(self) -> Tuple[int, int, int, Dict[str, int]]:
        with self._state_lock:
            all_chats = list(self.chats.values())
            users_ref = dict(self.users)
        archived_unread = 0
        archived_total = 0
        main_unread = 0
        cat_unreads = {
            "unread": 0,
            "personal": 0,
            "groups": 0,
            "channels": 0,
            "bots": 0,
        }
        for ch in all_chats:
            arch_ord, _ = self._chat_position_in(ch, "archive")
            if arch_ord > 0:
                archived_total += 1
                archived_unread += int(ch.get("unread_count") or 0)
            main_ord, _ = self._chat_position_in(ch, "main")
            u_cnt = int(ch.get("unread_count") or 0)
            is_unmuted = int((ch.get("notification_settings") or {}).get("mute_for") or 0) == 0
            if main_ord > 0:
                if is_unmuted:
                    main_unread += u_cnt
                if u_cnt > 0 or bool(ch.get("is_marked_as_unread")):
                    cat_unreads["unread"] += 1
                if u_cnt > 0 and is_unmuted:
                    ct_o = ch.get("type") or {}
                    ct_k = ct_o.get("@type", "")
                    if ct_k == "chatTypePrivate":
                        uid_c = int(ct_o.get("user_id") or 0)
                        u_c = users_ref.get(uid_c) or {}
                        if (u_c.get("type") or {}).get("@type") == "userTypeBot":
                            cat_unreads["bots"] += u_cnt
                        else:
                            cat_unreads["personal"] += u_cnt
                    elif ct_k == "chatTypeBasicGroup":
                        cat_unreads["groups"] += u_cnt
                    elif ct_k == "chatTypeSupergroup":
                        if ct_o.get("is_channel"):
                            cat_unreads["channels"] += u_cnt
                        else:
                            cat_unreads["groups"] += u_cnt
        return main_unread, archived_total, archived_unread, cat_unreads

    def receive_loop(self) -> None:
        if self.td is None:
            return
        # Kick TDLib initialization immediately
        self.td_call({"@type": "getOption", "name": "version"})
        while self._running:
            has_pending = bool(
                self._dirty_files
                or self._chats_dirty
                or self._patched_chats
                or self._status_patched_chats
                or self.chat_action_deadlines
                or self.auth_state != "ready"
            )
            wait_sec = 0.05 if not self._running else (0.10 if has_pending else 1.50)
            obj = self.td.receive(wait_sec)
            if obj is not None:
                try:
                    self._process_td_object(obj)
                except Exception:
                    pass
            now = time.time()
            if self.chat_action_deadlines:
                with self._state_lock:
                    expired_cids = [
                        acid
                        for acid, dl in list(self.chat_action_deadlines.items())
                        if now >= dl
                    ]
                    for acid in expired_cids:
                        self.chat_action_deadlines.pop(acid, None)
                        self.chat_actions.pop(acid, None)
                        if acid in self.chats and self._should_track_chat(acid):
                            self._patched_chats[acid] = True
            if self._dirty_files and (now - self._last_files_push) >= 0.14:
                with self._state_lock:
                    fids = list(self._dirty_files.keys())
                    self._dirty_files.clear()
                self._last_files_push = now
                batch_infos = [self._file_info(fid) for fid in fids]
                self.emit_event("files_batch_updated", {"files": batch_infos})
            if self.auth_state == "ready":
                if self._chats_dirty and (now - self._last_chats_push) >= 0.24:
                    with self._state_lock:
                        self._chats_dirty = False
                        self._patched_chats.clear()
                        self._status_patched_chats.clear()
                        cur_spec = self.active_list_spec or "main"
                    self._last_chats_push = now
                    snap = self.snapshot_chats(cur_spec)
                    fp = json.dumps(snap, ensure_ascii=False, sort_keys=True)
                    if fp != self._last_chats_fp:
                        self._last_chats_fp = fp
                        self.emit_event("chats_updated", snap)
                elif self._patched_chats and (now - self._last_patch_push) >= 0.12:
                    with self._state_lock:
                        cur_spec = self.active_list_spec or "main"
                        cids = list(self._patched_chats.keys())
                        self._patched_chats.clear()
                        for cid in cids:
                            self._status_patched_chats.pop(cid, None)
                        raw_list = [
                            self.chats.get(cid)
                            for cid in cids
                            if cid in self.chats and self._should_track_chat(cid)
                        ]
                    self._last_patch_push = now
                    patched = [self._normalize_chat(c, cur_spec) for c in raw_list if c is not None]
                    if patched:
                        mu, at, au, cu = self._unread_counters()
                        self.emit_event(
                            "chats_patched",
                            {
                                "chats": patched,
                                "main_unread": mu,
                                "archived_total": at,
                                "archived_unread": au,
                                "category_unreads": cu,
                            },
                        )
                elif self._status_patched_chats and (now - self._last_status_push) >= 3.0:
                    with self._state_lock:
                        cur_spec = self.active_list_spec or "main"
                        scids = list(self._status_patched_chats.keys())
                        self._status_patched_chats.clear()
                        raw_s = [
                            self.chats.get(cid)
                            for cid in scids
                            if cid in self.chats and self._should_track_chat(cid)
                        ]
                    self._last_status_push = now
                    spatched = [self._normalize_chat(c, cur_spec) for c in raw_s if c is not None]
                    if spatched:
                        mu, at, au, cu = self._unread_counters()
                        self.emit_event(
                            "chats_patched",
                            {
                                "chats": spatched,
                                "main_unread": mu,
                                "archived_total": at,
                                "archived_unread": au,
                                "category_unreads": cu,
                            },
                        )
        # Drain TDLib close events cleanly before thread exit
        while not self._closed_event.is_set():
            obj_end = self.td.receive(0.05)
            if obj_end is None:
                break
            try:
                self._process_td_object(obj_end)
            except Exception:
                break

    # ---- RPC Operations ----

    def _build_formatted_text(self, text: str, parse_markdown: bool = True) -> Dict[str, Any]:
        if parse_markdown and self.td is not None and any(ch in text for ch in ("`", "*", "_", "~", "|", "[")):
            has_snake_case = bool(re.search(r"[A-Za-z0-9]_[A-Za-z0-9]", text))
            has_explicit_md = (
                "`" in text
                or "**" in text
                or "__" in text
                or "~~" in text
                or "||" in text
                or ("](" in text and "[" in text)
            )
            if has_explicit_md or not has_snake_case:
                parsed = self.td.execute(
                    {
                        "@type": "parseTextEntities",
                        "text": text,
                        "parse_mode": {"@type": "textParseModeMarkdown", "version": 2},
                    }
                )
                if isinstance(parsed, dict) and parsed.get("@type") == "formattedText":
                    return parsed
                if not has_snake_case:
                    parsed_v1 = self.td.execute(
                        {
                            "@type": "parseTextEntities",
                            "text": text,
                            "parse_mode": {"@type": "textParseModeMarkdown", "version": 1},
                        }
                    )
                    if isinstance(parsed_v1, dict) and parsed_v1.get("@type") == "formattedText":
                        return parsed_v1
        return {"@type": "formattedText", "text": text, "entities": []}

    def _fetch_history_batch(
        self,
        chat_id: int,
        topic_id: int,
        from_msg_id: int,
        limit: int,
        only_local: bool = False,
    ) -> List[Dict[str, Any]]:
        collected: List[Dict[str, Any]] = []
        cursor = from_msg_id
        passes = 2 if only_local else 6
        target_cnt = min(limit, 48)
        for _ in range(passes):
            if topic_id > 0:
                res = self.td_call_sync(
                    {
                        "@type": "getForumTopicHistory",
                        "chat_id": chat_id,
                        "forum_topic_id": topic_id,
                        "from_message_id": cursor,
                        "offset": 0,
                        "limit": limit,
                    },
                    timeout=1.5 if only_local else 10.0,
                )
            else:
                res = self.td_call_sync(
                    {
                        "@type": "getChatHistory",
                        "chat_id": chat_id,
                        "from_message_id": cursor,
                        "offset": 0,
                        "limit": limit,
                        "only_local": only_local,
                    },
                    timeout=1.0 if only_local else 10.0,
                )
            batch = res.get("messages") or []
            if not batch:
                break
            with self._state_lock:
                bucket = self.messages_by_chat.setdefault(chat_id, {})
                for m in batch:
                    bucket[int(m.get("id") or 0)] = m
            collected.extend(batch)
            next_cursor = int(batch[-1].get("id") or 0)
            if next_cursor <= 0 or next_cursor == cursor or len(collected) >= target_cnt:
                break
            cursor = next_cursor

        # Bridge any TDLib local SQLite gap via `searchChatMessages(FilterEmpty)` on remote fetches!
        if not only_local and topic_id == 0 and len(collected) < min(target_cnt, 20):
            sc_cursor = cursor if cursor > 0 else from_msg_id
            for _ in range(2):
                sres = self.td_call_sync(
                    {
                        "@type": "searchChatMessages",
                        "chat_id": chat_id,
                        "query": "",
                        "from_message_id": sc_cursor,
                        "offset": 0,
                        "limit": limit,
                        "filter": {"@type": "searchMessagesFilterEmpty"},
                    },
                    timeout=3.0 if only_local else 8.0,
                )
                sbatch = sres.get("messages") or []
                if not sbatch:
                    break
                with self._state_lock:
                    bucket = self.messages_by_chat.setdefault(chat_id, {})
                    for m in sbatch:
                        bucket[int(m.get("id") or 0)] = m
                collected.extend(sbatch)
                nxt_sc = int(sbatch[-1].get("id") or 0)
                if nxt_sc <= 0 or nxt_sc == sc_cursor or len(collected) >= target_cnt:
                    break
                sc_cursor = nxt_sc

        # Deduplicate, order chronologically (oldest -> newest), and group albums!
        seen: Dict[int, Dict[str, Any]] = {}
        for m in collected:
            mid = int(m.get("id") or 0)
            if mid > 0 and mid not in seen:
                seen[mid] = self._normalize_message(m)
        ordered = sorted(seen.values(), key=lambda x: (x["date"], x["id"]))
        return self._group_album_messages(ordered)

    def handle_rpc(self, req_id: int, op: str, params: Dict[str, Any]) -> None:
        if self.td is not None and op not in ("bootstrap", "auth_set_api"):
            self._init_done.wait(3.0)

        if op == "bootstrap":
            spec = str(params.get("list_spec") or "main")
            with self._state_lock:
                self.active_list_spec = spec
            if self.td is not None:
                self._init_done.wait(2.5)
                pmode = str(params.get("proxy_mode") or "").strip()
                if pmode:
                    pcfg = (
                        {
                            "server": params.get("proxy_server") or "127.0.0.1",
                            "port": int(params.get("proxy_port") or 7890),
                            "username": params.get("proxy_username") or "",
                            "password": params.get("proxy_password") or "",
                            "secret": params.get("proxy_secret") or "",
                        }
                        if "proxy_server" in params or "proxy_port" in params
                        else None
                    )
                    self._auto_heal_dead_local_proxy(pmode, pcfg)
            snap = self.auth_snapshot()
            if self.auth_state == "ready":
                snap.update(self.snapshot_chats(spec))
            self.reply_ok(req_id, snap)
            return

        if op == "auth_use_qr":
            self.auth_mode = "qr"
            if self.auth_state == "wait_phone":
                self.td_call({"@type": "requestQrCodeAuthentication", "other_user_ids": []})
            self.reply_ok(req_id, self.auth_snapshot())
            return

        if op == "auth_use_phone":
            self.auth_mode = "phone"
            if self.auth_state == "wait_qr" and self.td is not None:
                self._saved_proxies = self._snapshot_enabled_proxies()
                self._reinit_after_close = True
                self._wipe_db_on_reinit = True
                self.auth_state = "wait_phone"
                self.td_call({"@type": "close"})
            self.reply_ok(req_id, self.auth_snapshot())
            return

        if op == "auth_send_phone":
            phone = str(params.get("phone") or "").strip()
            if not phone:
                self.reply_err(req_id, "请输入带国际区号的手机号（如 +8613800138000）")
                return
            self.auth_mode = "phone"
            res = self.td_call_sync(
                {
                    "@type": "setAuthenticationPhoneNumber",
                    "phone_number": phone,
                    "settings": {
                        "@type": "phoneNumberAuthenticationSettings",
                        "allow_flash_call": False,
                        "allow_missed_call": False,
                        "is_current_phone_number": False,
                    },
                }
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "发送手机号失败"))
            else:
                self.reply_ok(req_id, self.auth_snapshot())
            return

        if op == "auth_send_code":
            code = str(params.get("code") or "").strip()
            res = self.td_call_sync({"@type": "checkAuthenticationCode", "code": code})
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "验证码无效"))
            else:
                self.reply_ok(req_id, self.auth_snapshot())
            return

        if op == "auth_send_password":
            pwd = str(params.get("password") or "")
            res = self.td_call_sync({"@type": "checkAuthenticationPassword", "password": pwd})
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "两步验证密码错误"))
            else:
                self.reply_ok(req_id, self.auth_snapshot())
            return

        if op == "auth_set_api":
            aid = int(params.get("api_id") or 0)
            ahash = str(params.get("api_hash") or "").strip()
            if aid <= 0 or not ahash:
                self.reply_err(req_id, "需要有效的 api_id 与 api_hash")
                return
            cfg_file = self.state_dir / "api-credentials.json"
            cfg_file.write_text(
                json.dumps({"api_id": aid, "api_hash": ahash}, indent=2),
                encoding="utf-8",
            )
            try:
                os.chmod(str(cfg_file), 0o600)
            except Exception:
                pass
            self.api_id, self.api_hash, self.api_source = aid, ahash, "egaf-telegram"
            if self.td is not None and self.auth_state != "ready":
                self._saved_proxies = self._snapshot_enabled_proxies()
                self._reinit_after_close = True
                self._wipe_db_on_reinit = True
                self.td_call({"@type": "close"})
            self.reply_ok(req_id, self.auth_snapshot())
            return

        if op == "auth_logout":
            if self.td is not None:
                self._saved_proxies = self._snapshot_enabled_proxies()
                self._reinit_after_close = True
                self._wipe_db_on_reinit = False
                self.td_call_sync({"@type": "logOut"}, timeout=6.0)
            self.reply_ok(req_id, self.auth_snapshot())
            return

        if op == "set_proxy":
            mode = str(params.get("mode") or "direct")
            existing = self.td_call_sync({"@type": "getProxies"})
            for p in existing.get("proxies") or []:
                pid = int(p.get("id") or 0)
                if pid > 0:
                    self.td_call_sync({"@type": "removeProxy", "proxy_id": pid})
            if mode == "direct":
                self.td_call_sync({"@type": "disableProxy"})
                self.reply_ok(req_id, {"mode": "direct", "latency_ms": 0})
                return
            host = str(params.get("server") or "127.0.0.1").strip() or "127.0.0.1"
            port = int(params.get("port") or 7890)
            uname = str(params.get("username") or "").strip()
            pwd = str(params.get("password") or "")
            secret = str(params.get("secret") or "").strip()
            if mode == "mtproto":
                ptype: Dict[str, Any] = {"@type": "proxyTypeMtproto", "secret": secret}
            elif mode == "http":
                ptype = {
                    "@type": "proxyTypeHttp",
                    "username": uname,
                    "password": pwd,
                    "http_only": False,
                }
            else:
                ptype = {"@type": "proxyTypeSocks5", "username": uname, "password": pwd}
            res = self.td_call_sync(
                {
                    "@type": "addProxy",
                    "proxy": {"@type": "proxy", "server": host, "port": port, "type": ptype},
                    "enable": True,
                    "comment": "egaf-telegram",
                }
            )
            if res.get("@type") == "error":
                # Older TDLib flat addProxy fallback
                res = self.td_call_sync(
                    {
                        "@type": "addProxy",
                        "server": host,
                        "port": port,
                        "enable": True,
                        "type": ptype,
                    }
                )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "代理设置失败"))
            else:
                pid_new = int(res.get("id") or 0)
                lat_ms = -1.0
                if pid_new > 0:
                    pres = self.td_call_sync({"@type": "pingProxy", "proxy_id": pid_new}, timeout=4.0)
                    if pres.get("@type") == "seconds":
                        lat_ms = round(float(pres.get("seconds") or 0.0) * 1000.0, 1)
                self.reply_ok(
                    req_id,
                    {"mode": mode, "server": host, "port": port, "proxy_id": pid_new, "latency_ms": lat_ms},
                )
            return

        if op == "ping_proxy":
            import socket as _socket

            mode = str(params.get("mode") or "direct")
            host = str(params.get("server") or "127.0.0.1").strip() or "127.0.0.1"
            port = int(params.get("port") or 7890)
            if mode == "direct":
                pres = self.td_call_sync({"@type": "pingProxy", "proxy_id": 0}, timeout=4.0)
                if pres.get("@type") == "seconds":
                    self.reply_ok(
                        req_id,
                        {"mode": "direct", "latency_ms": round(float(pres.get("seconds") or 0.0) * 1000.0, 1)},
                    )
                    return
                self.reply_ok(req_id, {"mode": "direct", "latency_ms": 0.0})
                return
            existing = self.td_call_sync({"@type": "getProxies"}, timeout=3.0)
            target_pid = 0
            for p in existing.get("proxies") or []:
                if p.get("is_enabled"):
                    target_pid = int(p.get("id") or 0)
                    break
            if target_pid > 0:
                pres = self.td_call_sync({"@type": "pingProxy", "proxy_id": target_pid}, timeout=5.0)
                if pres.get("@type") == "seconds":
                    self.reply_ok(
                        req_id,
                        {
                            "mode": mode,
                            "server": host,
                            "port": port,
                            "latency_ms": round(float(pres.get("seconds") or 0.0) * 1000.0, 1),
                        },
                    )
                    return
            t0 = time.time()
            try:
                with _socket.create_connection((host, port), timeout=3.0):
                    dt = round((time.time() - t0) * 1000.0, 1)
                self.reply_ok(req_id, {"mode": mode, "server": host, "port": port, "latency_ms": dt})
            except OSError as exc:
                self.reply_err(req_id, f"代理不可达 ({host}:{port}): {exc}")
            return

        if op == "get_chats":
            spec = str(params.get("list_spec") or "main")
            with self._state_lock:
                self.active_list_spec = spec
            if spec == "archive":
                self.td_call({"@type": "loadChats", "chat_list": {"@type": "chatListArchive"}, "limit": 50})
            elif spec.startswith("folder:"):
                fid = int(spec.split(":", 1)[1])
                self.td_call(
                    {
                        "@type": "loadChats",
                        "chat_list": {"@type": "chatListFolder", "chat_folder_id": fid},
                        "limit": 50,
                    }
                )
            else:
                self.td_call({"@type": "loadChats", "chat_list": {"@type": "chatListMain"}, "limit": 80})
            self.reply_ok(req_id, self.snapshot_chats(spec))
            return

        if op == "load_more_chats":
            spec = str(params.get("list_spec") or self.active_list_spec or "main")
            lim = max(30, min(200, int(params.get("limit") or 80)))
            cl_obj: Dict[str, Any] = {"@type": "chatListMain"}
            if spec == "archive":
                cl_obj = {"@type": "chatListArchive"}
            elif spec.startswith("folder:"):
                cl_obj = {"@type": "chatListFolder", "chat_folder_id": int(spec.split(":", 1)[1])}
            self.td_call_sync({"@type": "loadChats", "chat_list": cl_obj, "limit": lim}, timeout=4.0)
            self.reply_ok(req_id, self.snapshot_chats(spec))
            return

        if op in ("cancel_download", "open_message_content"):
            if op == "cancel_download":
                fid = int(params.get("file_id") or 0)
                if fid > 0:
                    self._auto_downloaded.pop(fid, None)
                    self.td_call({"@type": "cancelDownloadFile", "file_id": fid, "only_if_pending": False})
                self.reply_ok(req_id, self._file_info(fid))
            else:
                cid = int(params.get("chat_id") or 0)
                mid = int(params.get("message_id") or 0)
                if cid != 0 and mid > 0:
                    self.td_call({"@type": "openMessageContent", "chat_id": cid, "message_id": mid})
                self.reply_ok(req_id, {"ok": True})
            return

        if op == "search_chats":
            q = str(params.get("query") or "").strip()
            if not q:
                self.reply_ok(req_id, self.snapshot_chats("main"))
                return
            r_local = self.td_call_sync({"@type": "searchChatsOnServer", "query": q, "limit": 25})
            r_pub = self.td_call_sync({"@type": "searchPublicChats", "query": q})
            cids: List[int] = []
            for cid in (r_local.get("chat_ids") or []) + (r_pub.get("chat_ids") or []):
                iv = int(cid)
                if iv not in cids:
                    cids.append(iv)
            found: List[Dict[str, Any]] = []
            for cid in cids:
                with self._state_lock:
                    ch = self.chats.get(cid)
                if ch is None:
                    ch_res = self.td_call_sync({"@type": "getChat", "chat_id": cid})
                    if ch_res.get("@type") == "chat":
                        with self._state_lock:
                            self.chats[cid] = ch_res
                        ch = ch_res
                if ch is not None:
                    found.append(self._normalize_chat(ch, "main"))
            self.reply_ok(req_id, {"chats": found})
            return

        if op == "select_chat":
            cid = int(params.get("chat_id") or 0)
            topic_id = int(params.get("topic_id") or 0)
            limit = int(params.get("limit") or 50)
            auto_read = bool(params.get("auto_read", True))

            with self._state_lock:
                ch_cached = self.chats.get(cid)
            if ch_cached is None:
                ch_res = self.td_call_sync({"@type": "getChat", "chat_id": cid}, timeout=4.0)
                if ch_res.get("@type") == "error":
                    self.reply_err(req_id, str(ch_res.get("message") or "无法打开会话"))
                    return
                with self._state_lock:
                    self.chats[cid] = ch_res
                ch_cached = ch_res

            # Snapshot `last_read_inbox_message_id` BEFORE `viewMessages` clears unread!
            pre_read_inbox_id = int(ch_cached.get("last_read_inbox_message_id") or 0)
            pre_unread_count = int(ch_cached.get("unread_count") or 0)

            with self._state_lock:
                prev_cid = self.active_chat_id
                self.active_chat_id = cid
                self._select_gen += 1
                my_gen = self._select_gen
                cur_spec = self.active_list_spec or "main"
                if prev_cid != 0 and prev_cid != cid:
                    prev_b = self.messages_by_chat.get(prev_cid)
                    if prev_b and len(prev_b) > 160:
                        keep_ids = sorted(prev_b.keys())[-120:]
                        self.messages_by_chat[prev_cid] = {k: prev_b[k] for k in keep_ids}
            if prev_cid != 0 and prev_cid != cid:
                self.td_call({"@type": "closeChat", "chat_id": prev_cid})
            self.td_call({"@type": "openChat", "chat_id": cid})
            # Phase 1: Strictly instant (< 3 ms) memory / local SQLite read — ZERO network stalls!
            if topic_id > 0:
                with self._state_lock:
                    cached_t = [
                        self._normalize_message(m, ch_cached)
                        for m in (self.messages_by_chat.get(cid) or {}).values()
                        if int((m.get("topic_id") or {}).get("forum_topic_id") or m.get("message_thread_id") or 0)
                        == topic_id
                    ]
                init_msgs = self._group_album_messages(
                    sorted(cached_t, key=lambda x: (x["date"], x["id"]))[-limit:]
                )
            else:
                init_msgs = self._fetch_history_batch(cid, 0, 0, limit, only_local=True)
                if not init_msgs and isinstance(ch_cached.get("last_message"), dict):
                    lm = ch_cached["last_message"]
                    with self._state_lock:
                        self.messages_by_chat.setdefault(cid, {})[int(lm.get("id") or 0)] = lm
                    init_msgs = [self._normalize_message(lm, ch_cached)]
            norm_chat = self._normalize_chat(ch_cached, cur_spec)

            self.reply_ok(
                req_id,
                {
                    "chat": norm_chat,
                    "messages": init_msgs,
                    "has_older": len(init_msgs) > 0,
                    "last_read_inbox_id": pre_read_inbox_id if pre_unread_count > 0 else 0,
                    "pinned_message": None,
                    "topics": [],
                },
            )

            # Phase 2: Non-blocking remote sync for newer messages, admin badges, pinned bar & forum topics
            def _bg_sync() -> None:
                with self._state_lock:
                    if self._select_gen != my_gen or self.active_chat_id != cid:
                        return
                self._hydrate_chat_admins_sync(cid, ch_cached)
                remote_msgs = self._fetch_history_batch(cid, topic_id, 0, limit, only_local=False)
                if not remote_msgs and init_msgs:
                    remote_msgs = init_msgs
                with self._state_lock:
                    still_current = self._select_gen == my_gen and self.active_chat_id == cid
                if not still_current:
                    return
                if auto_read and remote_msgs:
                    all_mids: List[int] = []
                    for rm in remote_msgs:
                        all_mids.append(int(rm["id"]))
                        for it in ((rm.get("content") or {}).get("items") or []):
                            all_mids.append(int(it.get("message_id") or 0))
                    self.td_call(
                        {
                            "@type": "viewMessages",
                            "chat_id": cid,
                            "message_ids": [x for x in all_mids if x > 0],
                            "force_read": True,
                        }
                    )
                pinned_msg: Optional[Dict[str, Any]] = None
                pin_res = self.td_call_sync({"@type": "getChatPinnedMessage", "chat_id": cid}, timeout=4.0)
                if pin_res.get("@type") == "message":
                    pinned_msg = self._normalize_message(pin_res, ch_cached, auto_media=False)
                topics: List[Dict[str, Any]] = []
                if norm_chat.get("is_forum"):
                    tres = self.td_call_sync(
                        {
                            "@type": "getForumTopics",
                            "chat_id": cid,
                            "query": "",
                            "offset_date": 0,
                            "offset_message_id": 0,
                            "offset_forum_topic_id": 0,
                            "limit": 30,
                        },
                        timeout=4.0,
                    )
                    for ft in tres.get("topics") or []:
                        info = ft.get("info") or {}
                        topics.append(
                            {
                                "id": int(info.get("forum_topic_id") or 0),
                                "name": str(info.get("name") or "Topic"),
                                "is_general": bool(info.get("is_general")),
                                "is_closed": bool(info.get("is_closed")),
                                "unread_count": int(ft.get("unread_count") or 0),
                                "is_pinned": bool(ft.get("is_pinned")),
                            }
                        )
                with self._state_lock:
                    if self._select_gen != my_gen or self.active_chat_id != cid:
                        return
                self.emit_event(
                    "chat_synced",
                    {
                        "chat_id": cid,
                        "topic_id": topic_id,
                        "messages": remote_msgs,
                        "has_older": len(remote_msgs) >= 5,
                        "pinned_message": pinned_msg,
                        "topics": topics,
                    },
                )

            threading.Thread(target=_bg_sync, daemon=True).start()
            return

        if op == "load_older_messages":
            cid = int(params.get("chat_id") or 0)
            topic_id = int(params.get("topic_id") or 0)
            from_id = int(params.get("from_message_id") or 0)
            limit = int(params.get("limit") or 40)
            older = self._fetch_history_batch(cid, topic_id, from_id, limit)
            older = [m for m in older if m["id"] != from_id]
            self.reply_ok(
                req_id,
                {
                    "chat_id": cid,
                    "messages": older,
                    "has_older": len(older) >= 1,
                },
            )
            return

        if op == "mark_read":
            cid = int(params.get("chat_id") or 0)
            mids = [int(x) for x in (params.get("message_ids") or []) if int(x) > 0]
            if not mids:
                with self._state_lock:
                    mids = list((self.messages_by_chat.get(cid) or {}).keys())
            if mids:
                self.td_call_sync(
                    {
                        "@type": "viewMessages",
                        "chat_id": cid,
                        "message_ids": mids,
                        "force_read": True,
                    }
                )
            with self._state_lock:
                ch = self.chats.get(cid)
                if ch is not None:
                    ch["unread_count"] = 0
                    ch["is_marked_as_unread"] = False
                    ch["unread_mention_count"] = 0
                    ch["unread_reaction_count"] = 0
            self.reply_ok(req_id, {"chat_id": cid, "marked": len(mids), **self.snapshot_chats(self.active_list_spec)})
            return

        if op == "send_text":
            cid = int(params.get("chat_id") or 0)
            text = str(params.get("text") or "").strip()
            reply_id = int(params.get("reply_to_message_id") or 0)
            topic_id = int(params.get("topic_id") or 0)
            silent = bool(params.get("disable_notification"))
            sched_date = int(params.get("schedule_date") or 0)
            if not text:
                self.reply_err(req_id, "消息内容不能为空")
                return
            fmt = self._build_formatted_text(text, bool(params.get("parse_markdown", True)))
            q: Dict[str, Any] = {
                "@type": "sendMessage",
                "chat_id": cid,
                "input_message_content": {
                    "@type": "inputMessageText",
                    "text": fmt,
                    "clear_draft": True,
                },
            }
            if silent or sched_date > 0:
                opts: Dict[str, Any] = {
                    "@type": "messageSendOptions",
                    "disable_notification": silent,
                    "from_background": False,
                }
                if sched_date > 0:
                    opts["scheduling_state"] = {
                        "@type": "messageSchedulingStateSendAtDate",
                        "send_date": sched_date,
                    }
                q["options"] = opts
            if reply_id > 0:
                q["reply_to"] = {
                    "@type": "inputMessageReplyToMessage",
                    "message_id": reply_id,
                }
            if topic_id > 0:
                q["topic_id"] = {"@type": "messageTopicForum", "forum_topic_id": topic_id}
            res = self.td_call_sync(q)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "发送失败"))
            else:
                if sched_date > 0:
                    self.reply_ok(req_id, {"message": self._normalize_message(res), "scheduled": True})
                else:
                    self.reply_ok(req_id, {"message": self._finalize_sent_message(cid, res)})
            return

        if op == "send_file":
            cid = int(params.get("chat_id") or 0)
            fpath = os.path.expanduser(str(params.get("path") or ""))
            caption = str(params.get("caption") or "")
            reply_id = int(params.get("reply_to_message_id") or 0)
            topic_id = int(params.get("topic_id") or 0)
            as_photo = bool(params.get("as_photo"))
            force_doc = bool(params.get("force_document"))
            has_spoiler = bool(params.get("has_spoiler"))
            silent = bool(params.get("disable_notification"))
            sched_date = int(params.get("schedule_date") or 0)
            if not os.path.isfile(fpath):
                self.reply_err(req_id, f"文件不存在: {fpath}")
                return
            ext = os.path.splitext(fpath)[1].lower()
            fmt_cap = self._build_formatted_text(caption, True)
            local_f = {"@type": "inputFileLocal", "path": fpath}
            if force_doc:
                content: Dict[str, Any] = {
                    "@type": "inputMessageDocument",
                    "document": {"@type": "inputDocument", "document": local_f},
                    "caption": fmt_cap,
                }
            elif as_photo or ext in (".jpg", ".jpeg", ".png", ".webp"):
                content = {
                    "@type": "inputMessagePhoto",
                    "photo": {"@type": "inputPhoto", "photo": local_f},
                    "caption": fmt_cap,
                    "has_spoiler": has_spoiler,
                }
            elif ext in (".mp4", ".mov", ".mkv", ".webm"):
                content = {
                    "@type": "inputMessageVideo",
                    "video": {"@type": "inputVideo", "video": local_f},
                    "caption": fmt_cap,
                    "has_spoiler": has_spoiler,
                }
            elif ext in (".mp3", ".m4a", ".flac", ".ogg", ".wav"):
                content = {
                    "@type": "inputMessageAudio",
                    "audio": {"@type": "inputAudio", "audio": local_f},
                    "caption": fmt_cap,
                }
            else:
                content = {
                    "@type": "inputMessageDocument",
                    "document": {"@type": "inputDocument", "document": local_f},
                    "caption": fmt_cap,
                }
            q = {"@type": "sendMessage", "chat_id": cid, "input_message_content": content}
            if silent or sched_date > 0:
                opts_f: Dict[str, Any] = {
                    "@type": "messageSendOptions",
                    "disable_notification": silent,
                    "from_background": False,
                }
                if sched_date > 0:
                    opts_f["scheduling_state"] = {
                        "@type": "messageSchedulingStateSendAtDate",
                        "send_date": sched_date,
                    }
                q["options"] = opts_f
            if reply_id > 0:
                q["reply_to"] = {"@type": "inputMessageReplyToMessage", "message_id": reply_id}
            if topic_id > 0:
                q["topic_id"] = {"@type": "messageTopicForum", "forum_topic_id": topic_id}
            res = self.td_call_sync(q)
            if res.get("@type") == "error":
                # Fallback for TDLib direct InputFile layout (non-nested inputPhoto/inputDocument)
                if force_doc or ext not in (".jpg", ".jpeg", ".png", ".webp", ".mp4", ".mov", ".mkv", ".webm"):
                    fallback_content: Dict[str, Any] = {
                        "@type": "inputMessageDocument",
                        "document": local_f,
                        "caption": fmt_cap,
                    }
                elif ext in (".mp4", ".mov", ".mkv", ".webm"):
                    fallback_content = {
                        "@type": "inputMessageVideo",
                        "video": local_f,
                        "caption": fmt_cap,
                        "has_spoiler": has_spoiler,
                    }
                else:
                    fallback_content = {
                        "@type": "inputMessagePhoto",
                        "photo": local_f,
                        "caption": fmt_cap,
                        "has_spoiler": has_spoiler,
                    }
                q["input_message_content"] = fallback_content
                res = self.td_call_sync(q)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "发送附件失败"))
            else:
                if sched_date > 0:
                    self.reply_ok(req_id, {"message": self._normalize_message(res), "scheduled": True})
                else:
                    self.reply_ok(req_id, {"message": self._finalize_sent_message(cid, res), "scheduled": False})
            return

        if op == "send_album":
            cid = int(params.get("chat_id") or 0)
            raw_paths = [
                os.path.expanduser(str(p))
                for p in (params.get("paths") or [])
                if str(p).strip()
            ]
            valid_paths = [p for p in raw_paths if os.path.isfile(p)][:10]
            if not valid_paths:
                self.reply_err(req_id, "所选附件文件不存在")
                return
            if len(valid_paths) == 1:
                single_p = dict(params)
                single_p["path"] = valid_paths[0]
                self.handle_rpc(req_id, "send_file", single_p)
                return
            caption = str(params.get("caption") or "")
            reply_id = int(params.get("reply_to_message_id") or 0)
            topic_id = int(params.get("topic_id") or 0)
            as_photo = bool(params.get("as_photo", True))
            force_doc = bool(params.get("force_document", False))
            has_spoiler = bool(params.get("has_spoiler", False))
            silent = bool(params.get("disable_notification", False))
            sched_date = int(params.get("schedule_date") or 0)
            media_exts = (".jpg", ".jpeg", ".png", ".webp", ".mp4", ".mov", ".mkv", ".webm")
            all_visual = as_photo and (not force_doc) and all(
                os.path.splitext(p)[1].lower() in media_exts for p in valid_paths
            )
            fmt_cap = self._build_formatted_text(caption, True)
            empty_cap = {"@type": "formattedText", "text": "", "entities": []}

            def _make_contents(direct_input: bool) -> List[Dict[str, Any]]:
                out_c: List[Dict[str, Any]] = []
                for idx, fp in enumerate(valid_paths):
                    lf = {"@type": "inputFileLocal", "path": fp}
                    cap_i = fmt_cap if idx == 0 else empty_cap
                    ext_i = os.path.splitext(fp)[1].lower()
                    if not all_visual:
                        out_c.append(
                            {
                                "@type": "inputMessageDocument",
                                "document": lf if direct_input else {"@type": "inputDocument", "document": lf},
                                "caption": cap_i,
                            }
                        )
                    elif ext_i in (".mp4", ".mov", ".mkv", ".webm"):
                        out_c.append(
                            {
                                "@type": "inputMessageVideo",
                                "video": lf if direct_input else {"@type": "inputVideo", "video": lf},
                                "caption": cap_i,
                                "has_spoiler": has_spoiler,
                            }
                        )
                    else:
                        out_c.append(
                            {
                                "@type": "inputMessagePhoto",
                                "photo": lf if direct_input else {"@type": "inputPhoto", "photo": lf},
                                "caption": cap_i,
                                "has_spoiler": has_spoiler,
                            }
                        )
                return out_c

            q_alb: Dict[str, Any] = {
                "@type": "sendMessageAlbum",
                "chat_id": cid,
                "input_message_contents": _make_contents(False),
            }
            if silent or sched_date > 0:
                opts_a: Dict[str, Any] = {
                    "@type": "messageSendOptions",
                    "disable_notification": silent,
                    "from_background": False,
                }
                if sched_date > 0:
                    opts_a["scheduling_state"] = {
                        "@type": "messageSchedulingStateSendAtDate",
                        "send_date": sched_date,
                    }
                q_alb["options"] = opts_a
            if reply_id > 0:
                q_alb["reply_to"] = {"@type": "inputMessageReplyToMessage", "message_id": reply_id}
            if topic_id > 0:
                q_alb["topic_id"] = {"@type": "messageTopicForum", "forum_topic_id": topic_id}
            res = self.td_call_sync(q_alb, timeout=15.0)
            if res.get("@type") == "error":
                q_alb["input_message_contents"] = _make_contents(True)
                res = self.td_call_sync(q_alb, timeout=15.0)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "发送多图相册失败"))
            else:
                raw_msgs = [m for m in (res.get("messages") or []) if isinstance(m, dict)]
                if sched_date > 0:
                    norm_list = [self._normalize_message(m) for m in raw_msgs]
                else:
                    norm_list = [self._finalize_sent_message(cid, m) for m in raw_msgs]
                self.reply_ok(
                    req_id,
                    {"messages": self._group_album_messages(norm_list), "scheduled": sched_date > 0},
                )
            return

        if op == "send_chat_action":
            cid = int(params.get("chat_id") or 0)
            tid = int(params.get("topic_id") or 0)
            act_name = str(params.get("action") or "typing")
            act_map = {
                "typing": {"@type": "chatActionTyping"},
                "record_voice": {"@type": "chatActionRecordingVoiceNote"},
                "upload_photo": {"@type": "chatActionUploadingPhoto", "progress": 50},
                "upload_document": {"@type": "chatActionUploadingDocument", "progress": 50},
                "cancel": {"@type": "chatActionCancel"},
            }
            if cid != 0 and self.td is not None:
                q_act: Dict[str, Any] = {
                    "@type": "sendChatAction",
                    "chat_id": cid,
                    "action": act_map.get(act_name, {"@type": "chatActionTyping"}),
                }
                if tid > 0:
                    q_act["topic_id"] = {"@type": "messageTopicForum", "forum_topic_id": tid}
                self.td_call(q_act)
            self.reply_ok(req_id, {"ok": True})
            return

        if op == "send_voice":
            cid = int(params.get("chat_id") or 0)
            fpath = os.path.expanduser(str(params.get("path") or ""))
            dur = max(1, int(round(float(params.get("duration") or 1))))
            caption = str(params.get("caption") or "")
            reply_id = int(params.get("reply_to_message_id") or 0)
            topic_id = int(params.get("topic_id") or 0)
            silent = bool(params.get("disable_notification"))
            if not os.path.isfile(fpath):
                self.reply_err(req_id, f"语音文件不存在: {fpath}")
                return
            wf_b64, _ = extract_audio_waveform(fpath)
            fmt_cap = self._build_formatted_text(caption, True)
            local_f = {"@type": "inputFileLocal", "path": fpath}
            q_v: Dict[str, Any] = {
                "@type": "sendMessage",
                "chat_id": cid,
                "input_message_content": {
                    "@type": "inputMessageVoiceNote",
                    "voice_note": local_f,
                    "duration": dur,
                    "waveform": wf_b64,
                    "caption": fmt_cap,
                },
            }
            if silent:
                q_v["options"] = {
                    "@type": "messageSendOptions",
                    "disable_notification": True,
                    "from_background": False,
                }
            if reply_id > 0:
                q_v["reply_to"] = {"@type": "inputMessageReplyToMessage", "message_id": reply_id}
            if topic_id > 0:
                q_v["topic_id"] = {"@type": "messageTopicForum", "forum_topic_id": topic_id}
            res = self.td_call_sync(q_v)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "发送语音失败"))
            else:
                self.reply_ok(req_id, {"message": self._finalize_sent_message(cid, res)})
            return

        if op == "edit_message":
            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            text = str(params.get("text") or "").strip()
            is_caption = bool(params.get("is_caption", False))
            with self._state_lock:
                existing_m = (self.messages_by_chat.get(cid) or {}).get(mid) or {}
            ctype = str((existing_m.get("content") or {}).get("@type") or "")
            if ctype and ctype != "messageText":
                is_caption = True
            fmt = self._build_formatted_text(text, True)
            if is_caption:
                res = self.td_call_sync(
                    {
                        "@type": "editMessageCaption",
                        "chat_id": cid,
                        "message_id": mid,
                        "caption": fmt,
                    }
                )
            else:
                res = self.td_call_sync(
                    {
                        "@type": "editMessageText",
                        "chat_id": cid,
                        "message_id": mid,
                        "input_message_content": {"@type": "inputMessageText", "text": fmt},
                    }
                )
                if res.get("@type") == "error":
                    res = self.td_call_sync(
                        {
                            "@type": "editMessageCaption",
                            "chat_id": cid,
                            "message_id": mid,
                            "caption": fmt,
                        }
                    )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "编辑消息失败"))
            else:
                with self._state_lock:
                    self.messages_by_chat.setdefault(cid, {})[mid] = res
                _, out_msg = self._coalesce_album_in_chat(cid, res, auto_media=True)
                self.reply_ok(req_id, {"message": out_msg})
            return

        if op == "delete_messages":
            cid = int(params.get("chat_id") or 0)
            mids = [int(x) for x in (params.get("message_ids") or [])]
            revoke = bool(params.get("revoke", True))
            res = self.td_call_sync(
                {
                    "@type": "deleteMessages",
                    "chat_id": cid,
                    "message_ids": mids,
                    "revoke": revoke,
                }
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "删除失败"))
            else:
                self.reply_ok(req_id, {"chat_id": cid, "deleted": mids})
            return

        if op == "forward_messages":
            to_cid = int(params.get("to_chat_id") or 0)
            from_cid = int(params.get("from_chat_id") or 0)
            mids = [int(x) for x in (params.get("message_ids") or [])]
            send_copy = bool(params.get("send_copy", False))
            rem_cap = bool(params.get("remove_caption", False))
            res = self.td_call_sync(
                {
                    "@type": "forwardMessages",
                    "chat_id": to_cid,
                    "from_chat_id": from_cid,
                    "message_ids": mids,
                    "send_copy": send_copy,
                    "remove_caption": rem_cap,
                }
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "转发失败"))
            else:
                self.reply_ok(req_id, {"to_chat_id": to_cid, "count": len(mids), "send_copy": send_copy})
            return

        if op == "toggle_reaction":
            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            emoji = str(params.get("emoji") or "👍")
            remove_p = bool(params.get("remove"))
            rtype = {"@type": "reactionTypeEmoji", "emoji": emoji}
            q = (
                {"@type": "removeMessageReaction", "chat_id": cid, "message_id": mid, "reaction_type": rtype}
                if remove_p
                else {
                    "@type": "addMessageReaction",
                    "chat_id": cid,
                    "message_id": mid,
                    "reaction_type": rtype,
                    "is_big": False,
                    "update_recent_reactions": True,
                }
            )
            res = self.td_call_sync(q)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "表情回应失败"))
            else:
                self.reply_ok(req_id, {"ok": True})
            return

        if op == "pin_message":
            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            unpin = bool(params.get("unpin"))
            q = (
                {"@type": "unpinChatMessage", "chat_id": cid, "message_id": mid}
                if unpin
                else {
                    "@type": "pinChatMessage",
                    "chat_id": cid,
                    "message_id": mid,
                    "disable_notification": bool(params.get("disable_notification", False)),
                    "only_for_self": False,
                }
            )
            res = self.td_call_sync(q)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "置顶消息失败"))
            else:
                norm_m: Optional[Dict[str, Any]] = None
                with self._state_lock:
                    m_raw = (self.messages_by_chat.get(cid) or {}).get(mid)
                    if m_raw is not None:
                        m_raw["is_pinned"] = not unpin
                        norm_m = self._normalize_message(m_raw, self.chats.get(cid), auto_media=False)
                self.reply_ok(req_id, {"ok": True, "unpin": unpin, "message": norm_m})
            return

        if op == "answer_poll":
            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            opt_idx = int(params.get("option_index") or 0)
            res = self.td_call_sync(
                {
                    "@type": "setPollAnswer",
                    "chat_id": cid,
                    "message_id": mid,
                    "option_ids": [opt_idx],
                }
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "投票失败"))
            else:
                self.reply_ok(req_id, {"ok": True})
            return

        if op == "toggle_pin_chat":
            cid = int(params.get("chat_id") or 0)
            pinned = bool(params.get("is_pinned"))
            spec = str(params.get("list_spec") or self.active_list_spec or "main")
            cl: Dict[str, Any] = {"@type": "chatListMain"}
            if spec == "archive":
                cl = {"@type": "chatListArchive"}
            elif spec.startswith("folder:"):
                cl = {"@type": "chatListFolder", "chat_folder_id": int(spec.split(":", 1)[1])}
            res = self.td_call_sync(
                {"@type": "toggleChatIsPinned", "chat_list": cl, "chat_id": cid, "is_pinned": pinned}
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "置顶会话失败"))
            else:
                with self._state_lock:
                    ch = self.chats.get(cid)
                    if ch is not None:
                        updated_pos = []
                        matched = False
                        for p in ch.get("positions") or []:
                            if (p.get("list") or {}) == cl:
                                cp = dict(p)
                                cp["is_pinned"] = pinned
                                updated_pos.append(cp)
                                matched = True
                            else:
                                updated_pos.append(p)
                        if not matched and pinned:
                            updated_pos.append(
                                {"list": cl, "order": str(int(time.time() * 1000000)), "is_pinned": True}
                            )
                        ch["positions"] = updated_pos
                self.reply_ok(req_id, self.snapshot_chats(spec))
            return

        if op == "toggle_mute_chat":
            cid = int(params.get("chat_id") or 0)
            mute_p = bool(params.get("mute"))
            res = self.td_call_sync(
                {
                    "@type": "setChatNotificationSettings",
                    "chat_id": cid,
                    "notification_settings": {
                        "@type": "chatNotificationSettings",
                        "use_default_mute_for": False,
                        "mute_for": 2147483647 if mute_p else 0,
                    },
                }
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "静音设置失败"))
            else:
                with self._state_lock:
                    ch = self.chats.get(cid)
                    if ch is not None:
                        ns = dict(ch.get("notification_settings") or {})
                        ns["use_default_mute_for"] = False
                        ns["mute_for"] = 2147483647 if mute_p else 0
                        ch["notification_settings"] = ns
                    cur_spec = self.active_list_spec or "main"
                self.reply_ok(req_id, {"chat_id": cid, "is_muted": mute_p, **self.snapshot_chats(cur_spec)})
            return

        if op == "toggle_archive_chat":
            cid = int(params.get("chat_id") or 0)
            archive_p = bool(params.get("archive"))
            spec = str(params.get("list_spec") or self.active_list_spec or "main")
            cl = {"@type": "chatListArchive"} if archive_p else {"@type": "chatListMain"}
            other_cl = {"@type": "chatListMain"} if archive_p else {"@type": "chatListArchive"}
            res = self.td_call_sync({"@type": "addChatToList", "chat_id": cid, "chat_list": cl})
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "归档操作失败"))
            else:
                with self._state_lock:
                    ch = self.chats.get(cid)
                    if ch is not None:
                        old_ord = "1"
                        kept = []
                        for p in ch.get("positions") or []:
                            if (p.get("list") or {}) == other_cl:
                                old_ord = str(p.get("order") or old_ord)
                            elif (p.get("list") or {}) != cl:
                                kept.append(p)
                        kept.append({"list": cl, "order": old_ord, "is_pinned": False})
                        ch["positions"] = kept
                self.reply_ok(req_id, self.snapshot_chats(spec))
            return

        if op == "search_chat_messages":
            cid = int(params.get("chat_id") or 0)
            query = str(params.get("query") or "")
            flt_kind = str(params.get("filter") or "empty")
            flt_map = {
                "empty": "searchMessagesFilterEmpty",
                "media": "searchMessagesFilterPhotoAndVideo",
                "files": "searchMessagesFilterDocument",
                "links": "searchMessagesFilterUrl",
                "voice": "searchMessagesFilterVoiceNote",
            }
            res = self.td_call_sync(
                {
                    "@type": "searchChatMessages",
                    "chat_id": cid,
                    "query": query,
                    "from_message_id": 0,
                    "offset": 0,
                    "limit": int(params.get("limit") or 30),
                    "filter": {"@type": flt_map.get(flt_kind, "searchMessagesFilterEmpty")},
                }
            )
            msgs = [self._normalize_message(m) for m in (res.get("messages") or [])]
            self.reply_ok(
                req_id,
                {
                    "chat_id": cid,
                    "filter": flt_kind,
                    "total_count": int(res.get("total_count") or len(msgs)),
                    "messages": msgs,
                },
            )
            return

        if op == "get_chat_info":
            cid = int(params.get("chat_id") or 0)
            with self._state_lock:
                ch = self.chats.get(cid)
            if not ch:
                self.reply_err(req_id, "未找到会话")
                return
            norm = self._normalize_chat(ch, "main")
            ct_obj = ch.get("type") or {}
            ct = ct_obj.get("@type", "")
            bio = ""
            phone = ""
            invite_link = ""
            can_manage = False
            can_invite = False
            is_blocked = False
            common_groups_count = 0
            members: List[Dict[str, Any]] = []
            folder_ids: List[int] = []
            for p_pos in ch.get("positions") or []:
                p_cl = p_pos.get("list") or {}
                if p_cl.get("@type") == "chatListFolder" and int(p_pos.get("order") or 0) > 0:
                    folder_ids.append(int(p_cl.get("chat_folder_id") or 0))
            if ct == "chatTypePrivate":
                uid = int(ct_obj.get("user_id") or 0)
                with self._state_lock:
                    u = self.users.get(uid) or {}
                phone = str(u.get("phone_number") or "")
                fi = self.td_call_sync({"@type": "getUserFullInfo", "user_id": uid}, timeout=5.0)
                bio = str((fi.get("bio") or {}).get("text") or fi.get("bio") or "")
                is_blocked = isinstance(fi.get("block_list"), dict) or bool(fi.get("is_blocked"))
                common_groups_count = int(fi.get("group_in_common_count") or 0)
            elif ct == "chatTypeSupergroup":
                sgid = int(ct_obj.get("supergroup_id") or 0)
                with self._state_lock:
                    sg_obj = self.supergroups.get(sgid) or {}
                st_t = str((sg_obj.get("status") or {}).get("@type") or "")
                can_manage = st_t in ("chatMemberStatusCreator", "chatMemberStatusAdministrator")
                can_invite = can_manage or bool((ch.get("permissions") or {}).get("can_invite_users"))
                fi = self.td_call_sync({"@type": "getSupergroupFullInfo", "supergroup_id": sgid}, timeout=5.0)
                bio = str(fi.get("description") or "")
                inv_o = fi.get("invite_link")
                if isinstance(inv_o, dict):
                    invite_link = str(inv_o.get("invite_link") or "")
                if not ct_obj.get("is_channel"):
                    mres = self.td_call_sync(
                        {
                            "@type": "getSupergroupMembers",
                            "supergroup_id": sgid,
                            "filter": {"@type": "supergroupMembersFilterRecent"},
                            "offset": 0,
                            "limit": 30,
                        },
                        timeout=5.0,
                    )
                    for mem in mres.get("members") or []:
                        sid, sname, savatar = self._sender_info(mem.get("member_id"))
                        role = str((mem.get("status") or {}).get("@type") or "").replace("chatMemberStatus", "")
                        members.append({"id": sid, "name": sname, "avatar": savatar, "role": role})
            elif ct == "chatTypeBasicGroup":
                gid = int(ct_obj.get("basic_group_id") or 0)
                with self._state_lock:
                    bg_obj = self.basic_groups.get(gid) or {}
                st_t = str((bg_obj.get("status") or {}).get("@type") or "")
                can_manage = st_t in ("chatMemberStatusCreator", "chatMemberStatusAdministrator")
                can_invite = can_manage or bool((ch.get("permissions") or {}).get("can_invite_users"))
                fi = self.td_call_sync({"@type": "getBasicGroupFullInfo", "basic_group_id": gid}, timeout=5.0)
                bio = str(fi.get("description") or "")
                inv_o = fi.get("invite_link")
                if isinstance(inv_o, dict):
                    invite_link = str(inv_o.get("invite_link") or "")
                for mem in (fi.get("members") or [])[:30]:
                    sid, sname, savatar = self._sender_info(mem.get("member_id"))
                    role = str((mem.get("status") or {}).get("@type") or "").replace("chatMemberStatus", "")
                    members.append({"id": sid, "name": sname, "avatar": savatar, "role": role})

            self.reply_ok(
                req_id,
                {
                    "chat": norm,
                    "bio": bio,
                    "phone": phone,
                    "invite_link": invite_link,
                    "can_manage": can_manage,
                    "can_invite": can_invite,
                    "is_blocked": is_blocked,
                    "common_groups_count": common_groups_count,
                    "folder_ids": folder_ids,
                    "members": members,
                },
            )
            return

        if op == "download_file":
            fid = int(params.get("file_id") or 0)
            if fid <= 0:
                self.reply_err(req_id, "无效的文件 ID")
                return
            res = self.td_call_sync(
                {
                    "@type": "downloadFile",
                    "file_id": fid,
                    "priority": 32,
                    "offset": 0,
                    "limit": 0,
                    "synchronous": False,
                }
            )
            if res.get("@type") == "file":
                with self._state_lock:
                    self.files[fid] = res
            self.reply_ok(req_id, self._file_info(fid))
            return

        if op == "save_draft":
            cid = int(params.get("chat_id") or 0)
            text = str(params.get("text") or "")
            reply_id = int(params.get("reply_to_message_id") or 0)
            if cid != 0:
                draft_obj: Optional[Dict[str, Any]] = None
                if text.strip():
                    draft_obj = {
                        "@type": "draftMessage",
                        "date": int(time.time()),
                        "content": {
                            "@type": "inputMessageText",
                            "text": {"@type": "formattedText", "text": text, "entities": []},
                            "clear_draft": False,
                        },
                    }
                    if reply_id > 0:
                        draft_obj["reply_to"] = {
                            "@type": "inputMessageReplyToMessage",
                            "message_id": reply_id,
                        }
                self.td_call({"@type": "setChatDraftMessage", "chat_id": cid, "draft_message": draft_obj})
                with self._state_lock:
                    ch = self.chats.get(cid)
                    if ch is not None:
                        ch["draft_message"] = draft_obj
                        if self._should_track_chat(cid, ch):
                            self._patched_chats[cid] = True
            self.reply_ok(req_id, {"ok": True})
            return

        if op == "get_contacts":
            res = self.td_call_sync({"@type": "getContacts"}, timeout=5.0)
            uids = [int(x) for x in (res.get("user_ids") or []) if int(x) > 0]
            contacts: List[Dict[str, Any]] = []
            for uid in uids:
                with self._state_lock:
                    u = self.users.get(uid)
                if not u:
                    ures = self.td_call_sync({"@type": "getUser", "user_id": uid}, timeout=2.0)
                    if ures.get("@type") == "user":
                        with self._state_lock:
                            self.users[uid] = ures
                        u = ures
                if not u:
                    continue
                name = self._user_display_name(uid)
                uname = self._user_username(u)
                phone = str(u.get("phone_number") or "")
                is_on, sub = self._user_status_str(u)
                av = ""
                if isinstance(u.get("profile_photo"), dict):
                    finf = self._register_file(u["profile_photo"].get("small"), auto_dl_limit=2097152, priority=22)
                    if finf:
                        av = finf["path"]
                contacts.append(
                    {
                        "id": uid,
                        "name": name,
                        "username": uname,
                        "phone": phone,
                        "avatar": av,
                        "is_online": is_on,
                        "subtitle": sub,
                    }
                )
            contacts.sort(key=lambda c: (0 if c["is_online"] else 1, c["name"].lower()))
            self.reply_ok(req_id, {"contacts": contacts})
            return

        if op == "open_private_chat":
            uid = int(params.get("user_id") or 0)
            if uid <= 0:
                self.reply_err(req_id, "无效的用户 ID")
                return
            res = self.td_call_sync({"@type": "createPrivateChat", "user_id": uid, "force": False}, timeout=5.0)
            if res.get("@type") == "chat":
                cid = int(res.get("id") or 0)
                with self._state_lock:
                    self.chats[cid] = res
                self.reply_ok(req_id, {"chat": self._normalize_chat(res, "main")})
            else:
                self.reply_err(req_id, str(res.get("message") or "无法打开私聊"))
            return

        if op == "get_calls":
            res = self.td_call_sync(
                {
                    "@type": "searchCallMessages",
                    "offset": "",
                    "limit": 40,
                    "only_missed": False,
                },
                timeout=5.0,
            )
            calls: List[Dict[str, Any]] = []
            for m in res.get("messages") or []:
                cid = int(m.get("chat_id") or 0)
                with self._state_lock:
                    ch = self.chats.get(cid)
                if ch is None and cid != 0:
                    cres = self.td_call_sync({"@type": "getChat", "chat_id": cid}, timeout=2.0)
                    if cres.get("@type") == "chat":
                        with self._state_lock:
                            self.chats[cid] = cres
                        ch = cres
                norm_c = self._normalize_chat(ch, "main") if ch else {"title": "Call", "avatar": ""}
                cnt = m.get("content") or {}
                dur = int(cnt.get("duration") or 0)
                is_vid = bool(cnt.get("is_video"))
                disc = str((cnt.get("discard_reason") or {}).get("@type") or "")
                missed = "Missed" in disc or "Declined" in disc
                calls.append(
                    {
                        "id": int(m.get("id") or 0),
                        "chat_id": cid,
                        "title": norm_c.get("title") or "Peer",
                        "avatar": norm_c.get("avatar") or "",
                        "date": int(m.get("date") or 0),
                        "duration": dur,
                        "is_outgoing": bool(m.get("is_outgoing")),
                        "is_video": is_vid,
                        "is_missed": missed,
                    }
                )
            self.reply_ok(req_id, {"calls": calls})
            return

        if op == "search_global_messages":
            q = str(params.get("query") or "").strip()
            if not q:
                self.reply_ok(req_id, {"messages": []})
                return
            res = self.td_call_sync(
                {
                    "@type": "searchMessages",
                    "chat_list": {"@type": "chatListMain"},
                    "query": q,
                    "offset": "",
                    "limit": int(params.get("limit") or 25),
                    "filter": {"@type": "searchMessagesFilterEmpty"},
                },
                timeout=6.0,
            )
            hits: List[Dict[str, Any]] = []
            for m in res.get("messages") or []:
                cid = int(m.get("chat_id") or 0)
                with self._state_lock:
                    ch = self.chats.get(cid)
                if ch is None and cid != 0:
                    cres = self.td_call_sync({"@type": "getChat", "chat_id": cid}, timeout=2.0)
                    if cres.get("@type") == "chat":
                        with self._state_lock:
                            self.chats[cid] = cres
                        ch = cres
                nm = self._normalize_message(m, ch, auto_media=False)
                nch = self._normalize_chat(ch, "main") if ch else {}
                nm["chat_title"] = str(nch.get("title") or nm.get("sender_name") or "Chat")
                nm["chat_avatar"] = str(nch.get("avatar") or nm.get("sender_avatar") or "")
                hits.append(nm)
            self.reply_ok(req_id, {"messages": hits})
            return

        if op == "get_my_profile":
            me = self.me or {}
            uid = int(me.get("id") or 0)
            bio = ""
            if uid > 0:
                fi = self.td_call_sync({"@type": "getUserFullInfo", "user_id": uid}, timeout=4.0)
                bio = str((fi.get("bio") or {}).get("text") or "")
            self.reply_ok(
                req_id,
                {
                    "id": uid,
                    "first_name": str(me.get("first_name") or ""),
                    "last_name": str(me.get("last_name") or ""),
                    "username": self._user_username(me),
                    "phone": str(me.get("phone_number") or ""),
                    "bio": bio,
                },
            )
            return

        if op == "update_my_profile":
            fn = str(params.get("first_name") or "").strip()
            ln = str(params.get("last_name") or "").strip()
            bio = str(params.get("bio") or "").strip()
            if fn:
                self.td_call_sync({"@type": "setName", "first_name": fn, "last_name": ln}, timeout=4.0)
            self.td_call_sync({"@type": "setBio", "bio": bio}, timeout=4.0)
            mres = self.td_call_sync({"@type": "getMe"}, timeout=4.0)
            if mres.get("@type") == "user":
                with self._state_lock:
                    self.me = mres
                    self.users[int(mres.get("id") or 0)] = mres
            self.reply_ok(req_id, self.auth_snapshot())
            return

        if op == "create_group":
            title = str(params.get("title") or "").strip()
            desc = str(params.get("description") or "").strip()
            is_forum = bool(params.get("is_forum", False))
            uids = [int(x) for x in (params.get("user_ids") or []) if int(x) > 0]
            if not title:
                self.reply_err(req_id, "请输入群组名称")
                return
            if is_forum:
                res = self.td_call_sync(
                    {
                        "@type": "createNewSupergroupChat",
                        "title": title,
                        "is_forum": True,
                        "is_channel": False,
                        "description": desc,
                        "message_auto_delete_time": 0,
                        "for_import": False,
                    },
                    timeout=6.0,
                )
                cid = int(res.get("id") or 0)
                if cid != 0 and uids:
                    self.td_call_sync({"@type": "addChatMembers", "chat_id": cid, "user_ids": uids}, timeout=5.0)
            else:
                res = self.td_call_sync(
                    {"@type": "createNewBasicGroupChat", "user_ids": uids, "title": title, "message_auto_delete_time": 0},
                    timeout=6.0,
                )
                cid = int(res.get("chat_id") or res.get("id") or 0)
                if cid != 0 and desc:
                    self.td_call_sync({"@type": "setChatDescription", "chat_id": cid, "description": desc}, timeout=3.0)
            if cid != 0:
                ch = self.td_call_sync({"@type": "getChat", "chat_id": cid}, timeout=3.0)
                if ch.get("@type") == "chat":
                    with self._state_lock:
                        self.chats[cid] = ch
                    self.reply_ok(req_id, {"chat": self._normalize_chat(ch, "main")})
                    return
            self.reply_err(req_id, str(res.get("message") or "创建群组失败"))
            return

        if op == "create_channel":
            title = str(params.get("title") or "").strip()
            desc = str(params.get("description") or "").strip()
            if not title:
                self.reply_err(req_id, "请输入频道名称")
                return
            res = self.td_call_sync(
                {
                    "@type": "createNewSupergroupChat",
                    "title": title,
                    "is_forum": False,
                    "is_channel": True,
                    "description": desc,
                    "message_auto_delete_time": 0,
                    "for_import": False,
                },
                timeout=6.0,
            )
            if res.get("@type") == "chat":
                cid = int(res.get("id") or 0)
                with self._state_lock:
                    self.chats[cid] = res
                self.reply_ok(req_id, {"chat": self._normalize_chat(res, "main")})
            else:
                self.reply_err(req_id, str(res.get("message") or "创建频道失败"))
            return

        if op == "callback_query":
            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            data_b64 = str(params.get("data") or "")
            res = self.td_call_sync(
                {
                    "@type": "getCallbackQueryAnswer",
                    "chat_id": cid,
                    "message_id": mid,
                    "payload": {"@type": "callbackQueryPayloadData", "data": data_b64},
                },
                timeout=8.0,
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "Bot callback failed"))
            else:
                self.reply_ok(
                    req_id,
                    {
                        "text": str(res.get("text") or ""),
                        "show_alert": bool(res.get("show_alert")),
                        "url": str(res.get("url") or ""),
                    },
                )
            return

        if op == "get_stickers_and_gifs":
            stickers_out: List[Dict[str, Any]] = []
            fres = self.td_call_sync({"@type": "getFavoriteStickers"}, timeout=3.0)
            fav_stickers = list(fres.get("stickers") or [])
            fav_ids = {
                int(((s.get("sticker") or {}).get("id") or 0))
                for s in fav_stickers
                if isinstance(s, dict)
            }
            sres = self.td_call_sync({"@type": "getRecentStickers", "is_attached": False}, timeout=4.0)
            raw_stickers = fav_stickers + list(sres.get("stickers") or [])
            if len(raw_stickers) < 12:
                sets = self.td_call_sync(
                    {
                        "@type": "getInstalledStickerSets",
                        "sticker_type": {"@type": "stickerTypeRegular"},
                    },
                    timeout=3.5,
                )
                for sinfo in (sets.get("sets") or [])[:2]:
                    sid = sinfo.get("id")
                    if sid:
                        full_set = self.td_call_sync({"@type": "getStickerSet", "set_id": sid}, timeout=3.5)
                        raw_stickers.extend((full_set.get("stickers") or [])[:16])
            seen_sids: Dict[int, bool] = {}
            for st in raw_stickers:
                if not isinstance(st, dict) or len(stickers_out) >= 36:
                    continue
                sf = st.get("sticker") or {}
                fid = int(sf.get("id") or 0)
                if fid <= 0 or fid in seen_sids:
                    continue
                seen_sids[fid] = True
                fmt = (st.get("format") or {}).get("@type", "")
                is_static = fmt in ("stickerFormatWebp", "")
                finfo = self._register_file(
                    sf if is_static else (st.get("thumbnail") or {}).get("file"),
                    auto_dl_limit=1048576,
                    priority=24,
                )
                full_sf = self._register_file(sf, auto_dl_limit=524288 if is_static else 0)
                stickers_out.append(
                    {
                        "file_id": fid,
                        "remote_id": str((sf.get("remote") or {}).get("id") or ""),
                        "set_id": str(st.get("set_id") or ""),
                        "format": fmt,
                        "emoji": str(st.get("emoji") or "✨"),
                        "width": int(st.get("width") or 128),
                        "height": int(st.get("height") or 128),
                        "is_favorite": fid in fav_ids,
                        "thumb": finfo,
                        "file": (full_sf if is_static else finfo) or finfo,
                    }
                )
            gifs_out: List[Dict[str, Any]] = []
            gres = self.td_call_sync({"@type": "getSavedAnimations"}, timeout=4.0)
            for anim in (gres.get("animations") or [])[:24]:
                if not isinstance(anim, dict):
                    continue
                af = anim.get("animation") or {}
                afid = int(af.get("id") or 0)
                if afid <= 0:
                    continue
                th = self._register_file((anim.get("thumbnail") or {}).get("file"), auto_dl_limit=1048576, priority=22)
                ff = self._register_file(af, auto_dl_limit=0)
                gifs_out.append(
                    {
                        "file_id": afid,
                        "remote_id": str((af.get("remote") or {}).get("id") or ""),
                        "width": int(anim.get("width") or 160),
                        "height": int(anim.get("height") or 120),
                        "duration": int(anim.get("duration") or 0),
                        "thumb": th,
                        "file": ff,
                    }
                )
            self.reply_ok(req_id, {"stickers": stickers_out, "gifs": gifs_out})
            return

        if op == "get_sticker_set":
            raw_sid = str(params.get("set_id") or "").strip()
            set_name = str(params.get("name") or "").strip()
            q_set: Dict[str, Any] = (
                {"@type": "searchStickerSet", "name": set_name, "ignore_cache": False}
                if (not raw_sid or raw_sid == "0") and set_name
                else {"@type": "getStickerSet", "set_id": raw_sid}
            )
            res = self.td_call_sync(q_set, timeout=6.0)
            if res.get("@type") == "error" and raw_sid.isdigit():
                res = self.td_call_sync({"@type": "getStickerSet", "set_id": int(raw_sid)}, timeout=5.0)
            if res.get("@type") != "stickerSet":
                self.reply_err(req_id, str(res.get("message") or "无法加载贴纸包"))
                return
            fres = self.td_call_sync({"@type": "getFavoriteStickers"}, timeout=2.5)
            fav_ids = {
                int(((s.get("sticker") or {}).get("id") or 0))
                for s in (fres.get("stickers") or [])
                if isinstance(s, dict)
            }
            raw_list = res.get("stickers") or []
            pack_items: List[Dict[str, Any]] = []
            for st in raw_list[:60]:
                if not isinstance(st, dict):
                    continue
                sf = st.get("sticker") or {}
                fid = int(sf.get("id") or 0)
                if fid <= 0:
                    continue
                fmt = (st.get("format") or {}).get("@type", "")
                is_static = fmt in ("stickerFormatWebp", "")
                th_f = self._register_file(
                    sf if is_static else (st.get("thumbnail") or {}).get("file"),
                    auto_dl_limit=262144,
                    priority=22,
                )
                full_sf = self._register_file(sf, auto_dl_limit=262144 if is_static else 0)
                pack_items.append(
                    {
                        "file_id": fid,
                        "remote_id": str((sf.get("remote") or {}).get("id") or ""),
                        "set_id": str(st.get("set_id") or res.get("id") or raw_sid),
                        "format": fmt,
                        "emoji": str(st.get("emoji") or "✨"),
                        "width": int(st.get("width") or 128),
                        "height": int(st.get("height") or 128),
                        "is_favorite": fid in fav_ids,
                        "thumb": th_f,
                        "file": (full_sf if is_static else th_f) or th_f,
                    }
                )
            self.reply_ok(
                req_id,
                {
                    "id": str(res.get("id") or raw_sid),
                    "title": str(res.get("title") or "Sticker Pack"),
                    "name": str(res.get("name") or ""),
                    "is_installed": bool(res.get("is_installed")),
                    "is_official": bool(res.get("is_official")),
                    "count": len(raw_list),
                    "stickers": pack_items,
                },
            )
            return

        if op == "toggle_sticker_set":
            raw_sid = str(params.get("set_id") or "").strip()
            install_p = bool(params.get("install", True))
            if not raw_sid or raw_sid == "0":
                self.reply_err(req_id, "无效的贴纸包 ID")
                return
            res = self.td_call_sync(
                {
                    "@type": "changeStickerSet",
                    "set_id": raw_sid,
                    "is_installed": install_p,
                    "is_archived": False,
                },
                timeout=5.0,
            )
            if res.get("@type") == "error" and raw_sid.isdigit():
                res = self.td_call_sync(
                    {
                        "@type": "changeStickerSet",
                        "set_id": int(raw_sid),
                        "is_installed": install_p,
                        "is_archived": False,
                    },
                    timeout=5.0,
                )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "操作贴纸包失败"))
            else:
                self.reply_ok(req_id, {"set_id": raw_sid, "is_installed": install_p})
            return

        if op == "toggle_favorite_sticker":
            fid = int(params.get("file_id") or 0)
            rem_id = str(params.get("remote_id") or "").strip()
            remove_p = bool(params.get("remove", False))
            inp_f: Dict[str, Any] = (
                {"@type": "inputFileRemote", "id": rem_id}
                if rem_id
                else {"@type": "inputFileId", "id": fid}
            )
            res = self.td_call_sync(
                {
                    "@type": "removeFavoriteSticker" if remove_p else "addFavoriteSticker",
                    "sticker": inp_f,
                },
                timeout=4.0,
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "收藏贴纸失败"))
            else:
                self.reply_ok(req_id, {"file_id": fid, "remote_id": rem_id, "is_favorite": not remove_p})
            return

        if op in ("send_sticker", "send_animation"):
            cid = int(params.get("chat_id") or 0)
            fid = int(params.get("file_id") or 0)
            rem_id = str(params.get("remote_id") or "")
            reply_id = int(params.get("reply_to_message_id") or 0)
            topic_id = int(params.get("topic_id") or 0)
            inp_file: Dict[str, Any] = (
                {"@type": "inputFileRemote", "id": rem_id}
                if rem_id
                else {"@type": "inputFileId", "id": fid}
            )
            if op == "send_sticker":
                content = {
                    "@type": "inputMessageSticker",
                    "sticker": inp_file,
                    "width": int(params.get("width") or 160),
                    "height": int(params.get("height") or 160),
                    "emoji": str(params.get("emoji") or ""),
                }
            else:
                content = {
                    "@type": "inputMessageAnimation",
                    "animation": inp_file,
                    "width": int(params.get("width") or 320),
                    "height": int(params.get("height") or 240),
                    "duration": int(params.get("duration") or 0),
                }
            q = {"@type": "sendMessage", "chat_id": cid, "input_message_content": content}
            if reply_id > 0:
                q["reply_to"] = {"@type": "inputMessageReplyToMessage", "message_id": reply_id}
            if topic_id > 0:
                q["topic_id"] = {"@type": "messageTopicForum", "forum_topic_id": topic_id}
            res = self.td_call_sync(q)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "发送失败"))
            else:
                self.reply_ok(req_id, {"message": self._finalize_sent_message(cid, res)})
            return

        if op == "send_poll":
            cid = int(params.get("chat_id") or 0)
            question = str(params.get("question") or "").strip()
            raw_opts = [str(x).strip() for x in (params.get("options") or []) if str(x).strip()]
            is_anon = bool(params.get("is_anonymous", True))
            allow_multi = bool(params.get("allow_multiple", False))
            topic_id = int(params.get("topic_id") or 0)
            if not question or len(raw_opts) < 2:
                self.reply_err(req_id, "投票需要填写问题与至少 2 个选项")
                return
            fmt_opts = [{"@type": "formattedText", "text": o, "entities": []} for o in raw_opts[:10]]
            q = {
                "@type": "sendMessage",
                "chat_id": cid,
                "input_message_content": {
                    "@type": "inputMessagePoll",
                    "question": {"@type": "formattedText", "text": question, "entities": []},
                    "options": fmt_opts,
                    "is_anonymous": is_anon,
                    "type": {"@type": "pollTypeRegular", "allow_multiple_answers": allow_multi},
                    "is_closed": False,
                },
            }
            if topic_id > 0:
                q["topic_id"] = {"@type": "messageTopicForum", "forum_topic_id": topic_id}
            res = self.td_call_sync(q)
            if res.get("@type") == "error":
                # Fallback for TDLib versions expecting plain string options array
                q["input_message_content"]["question"] = question
                q["input_message_content"]["options"] = raw_opts[:10]
                res = self.td_call_sync(q)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "发起投票失败"))
            else:
                self.reply_ok(req_id, {"message": self._finalize_sent_message(cid, res)})
            return

        if op == "send_dice":
            cid = int(params.get("chat_id") or 0)
            em = str(params.get("emoji") or "🎲")
            topic_id = int(params.get("topic_id") or 0)
            q = {
                "@type": "sendMessage",
                "chat_id": cid,
                "input_message_content": {
                    "@type": "inputMessageDice",
                    "emoji": em,
                    "clear_draft": False,
                },
            }
            if topic_id > 0:
                q["topic_id"] = {"@type": "messageTopicForum", "forum_topic_id": topic_id}
            res = self.td_call_sync(q)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "发送骰子失败"))
            else:
                self.reply_ok(req_id, {"message": self._finalize_sent_message(cid, res)})
            return

        if op == "get_message_link":
            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            res = self.td_call_sync(
                {
                    "@type": "getMessageLink",
                    "chat_id": cid,
                    "message_id": mid,
                    "media_timestamp": 0,
                    "for_album": False,
                    "in_message_thread": False,
                },
                timeout=4.0,
            )
            link = str(res.get("link") or "")
            if not link:
                link = f"tg:chat:{cid}/msg:{mid}"
            self.reply_ok(req_id, {"link": link})
            return

        if op == "get_message_thread":
            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            res = self.td_call_sync(
                {
                    "@type": "getMessageThreadHistory",
                    "chat_id": cid,
                    "message_id": mid,
                    "from_message_id": 0,
                    "offset": 0,
                    "limit": 50,
                },
                timeout=5.0,
            )
            raw_msgs = res.get("messages") or []
            if not raw_msgs:
                with self._state_lock:
                    bucket = list((self.messages_by_chat.get(cid) or {}).values())
                for m in bucket:
                    rep = m.get("reply_to")
                    if isinstance(rep, dict) and int(rep.get("message_id") or 0) == mid:
                        raw_msgs.append(m)
            norm = sorted(
                [self._normalize_message(m) for m in raw_msgs],
                key=lambda x: (x["date"], x["id"]),
            )
            self.reply_ok(req_id, {"chat_id": cid, "root_id": mid, "messages": norm})
            return

        if op == "get_chat_media":
            cid = int(params.get("chat_id") or 0)
            lim = int(params.get("limit") or 60)
            res = self.td_call_sync(
                {
                    "@type": "searchChatMessages",
                    "chat_id": cid,
                    "query": "",
                    "from_message_id": 0,
                    "offset": 0,
                    "limit": lim,
                    "filter": {"@type": "searchMessagesFilterPhotoAndVideo"},
                },
                timeout=5.0,
            )
            raw_list = list(res.get("messages") or [])
            with self._state_lock:
                bucket = self.messages_by_chat.setdefault(cid, {})
                for rm in raw_list:
                    rmid = int(rm.get("id") or 0)
                    if rmid > 0:
                        bucket[rmid] = rm
            norm = sorted(
                [self._normalize_message(m) for m in raw_list],
                key=lambda x: (x["date"], x["id"]),
            )
            self.reply_ok(req_id, {"chat_id": cid, "messages": norm})
            return

        if op == "toggle_chat_unread":
            cid = int(params.get("chat_id") or 0)
            unread_p = bool(params.get("is_marked_unread", True))
            res = self.td_call_sync(
                {
                    "@type": "toggleChatIsMarkedAsUnread",
                    "chat_id": cid,
                    "is_marked_as_unread": unread_p,
                },
                timeout=4.0,
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "操作失败"))
            else:
                with self._state_lock:
                    ch = self.chats.get(cid)
                    if ch is not None:
                        ch["is_marked_as_unread"] = unread_p
                    cur_spec = self.active_list_spec or "main"
                self.reply_ok(
                    req_id,
                    {"chat_id": cid, "is_marked_unread": unread_p, **self.snapshot_chats(cur_spec)},
                )
            return

        if op == "join_chat":
            target = str(params.get("target") or "").strip()
            if not target:
                self.reply_err(req_id, "请输入邀请链接或 @username")
                return
            if "t.me/+" in target or "joinchat/" in target:
                res = self.td_call_sync({"@type": "joinChatByInviteLink", "invite_link": target}, timeout=6.0)
                if res.get("@type") == "chat":
                    cid = int(res.get("id") or 0)
                    with self._state_lock:
                        self.chats[cid] = res
                    self.reply_ok(req_id, {"chat": self._normalize_chat(res, "main")})
                    return
                self.reply_err(req_id, str(res.get("message") or "加入失败"))
                return
            uname = target
            if "t.me/" in uname:
                uname = uname.split("t.me/", 1)[1].split("/", 1)[0].split("?", 1)[0]
            uname = uname.lstrip("@").strip()
            pres = self.td_call_sync({"@type": "searchPublicChat", "username": uname}, timeout=6.0)
            if pres.get("@type") == "chat":
                cid = int(pres.get("id") or 0)
                with self._state_lock:
                    self.chats[cid] = pres
                self.td_call_sync({"@type": "joinChat", "chat_id": cid}, timeout=5.0)
                self.reply_ok(req_id, {"chat": self._normalize_chat(pres, "main")})
            else:
                self.reply_err(req_id, str(pres.get("message") or f"未找到 @{uname}"))
            return

        if op == "leave_chat":
            cid = int(params.get("chat_id") or 0)
            res = self.td_call_sync({"@type": "leaveChat", "chat_id": cid}, timeout=5.0)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "退出失败"))
            else:
                with self._state_lock:
                    ch = self.chats.get(cid)
                    if ch is not None:
                        ch["positions"] = []
                    cur_spec = self.active_list_spec or "main"
                self._chats_dirty = True
                self.reply_ok(req_id, {"chat_id": cid, **self.snapshot_chats(cur_spec)})
            return

        if op == "delete_chat":
            cid = int(params.get("chat_id") or 0)
            revoke = bool(params.get("revoke", False))
            res = self.td_call_sync(
                {
                    "@type": "deleteChatHistory",
                    "chat_id": cid,
                    "remove_from_chat_list": True,
                    "revoke": revoke,
                },
                timeout=6.0,
            )
            if res.get("@type") == "error":
                res = self.td_call_sync({"@type": "deleteChat", "chat_id": cid}, timeout=5.0)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "删除会话失败"))
            else:
                with self._state_lock:
                    self.messages_by_chat.pop(cid, None)
                    ch = self.chats.get(cid)
                    if ch is not None:
                        ch["positions"] = []
                    cur_spec = self.active_list_spec or "main"
                self._chats_dirty = True
                self.reply_ok(req_id, {"chat_id": cid, **self.snapshot_chats(cur_spec)})
            return

        if op == "clear_history":
            cid = int(params.get("chat_id") or 0)
            res = self.td_call_sync(
                {
                    "@type": "deleteChatHistory",
                    "chat_id": cid,
                    "remove_from_chat_list": False,
                    "revoke": False,
                },
                timeout=6.0,
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "清空历史失败"))
            else:
                with self._state_lock:
                    self.messages_by_chat.pop(cid, None)
                self.reply_ok(req_id, {"chat_id": cid})
            return

        if op == "load_around_message":
            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            lim = int(params.get("limit") or 45)
            if cid == 0 or mid <= 0:
                self.reply_err(req_id, "无效的消息定位参数")
                return
            raw_list: List[Dict[str, Any]] = []
            exact = self.td_call_sync({"@type": "getMessage", "chat_id": cid, "message_id": mid}, timeout=5.0)
            if exact.get("@type") == "message":
                raw_list.append(exact)
            around = self.td_call_sync(
                {
                    "@type": "getChatHistory",
                    "chat_id": cid,
                    "from_message_id": mid,
                    "offset": -20,
                    "limit": lim,
                    "only_local": False,
                },
                timeout=8.0,
            )
            raw_list.extend(around.get("messages") or [])
            if len(raw_list) <= 1:
                older_b = self.td_call_sync(
                    {
                        "@type": "getChatHistory",
                        "chat_id": cid,
                        "from_message_id": mid,
                        "offset": 0,
                        "limit": 24,
                        "only_local": False,
                    },
                    timeout=6.0,
                )
                raw_list.extend(older_b.get("messages") or [])
            seen_m: Dict[int, Dict[str, Any]] = {}
            with self._state_lock:
                bucket = self.messages_by_chat.setdefault(cid, {})
                ch_ref = self.chats.get(cid)
                for rm in raw_list:
                    rmid = int(rm.get("id") or 0)
                    if rmid > 0:
                        bucket[rmid] = rm
                        if rmid not in seen_m:
                            seen_m[rmid] = self._normalize_message(rm, ch_ref)
            ordered = sorted(seen_m.values(), key=lambda x: (x["date"], x["id"]))
            grouped = self._group_album_messages(ordered)
            resolved_id = mid
            for gm in grouped:
                if gm["id"] == mid:
                    resolved_id = gm["id"]
                    break
                for it in ((gm.get("content") or {}).get("items") or []):
                    if int(it.get("message_id") or 0) == mid:
                        resolved_id = gm["id"]
                        break
            self.reply_ok(
                req_id,
                {
                    "chat_id": cid,
                    "target_id": resolved_id,
                    "messages": grouped,
                    "has_older": len(grouped) >= 2,
                },
            )
            return

        if op == "get_pinned_messages":
            cid = int(params.get("chat_id") or 0)
            res = self.td_call_sync(
                {
                    "@type": "searchChatMessages",
                    "chat_id": cid,
                    "query": "",
                    "from_message_id": 0,
                    "offset": 0,
                    "limit": int(params.get("limit") or 50),
                    "filter": {"@type": "searchMessagesFilterPinned"},
                },
                timeout=6.0,
            )
            with self._state_lock:
                ch_ref = self.chats.get(cid)
            msgs = [self._normalize_message(m, ch_ref, auto_media=False) for m in (res.get("messages") or [])]
            self.reply_ok(req_id, {"chat_id": cid, "messages": msgs})
            return

        if op == "jump_to_date":
            cid = int(params.get("chat_id") or 0)
            ts = int(params.get("timestamp") or 0)
            res = self.td_call_sync({"@type": "getChatMessageByDate", "chat_id": cid, "date": ts}, timeout=6.0)
            if res.get("@type") != "message":
                # Fallback to earliest/latest boundary near date
                hres = self.td_call_sync(
                    {
                        "@type": "getChatHistory",
                        "chat_id": cid,
                        "from_message_id": 0,
                        "offset": 0,
                        "limit": 30,
                        "only_local": False,
                    },
                    timeout=5.0,
                )
                cand_list = hres.get("messages") or []
                if not cand_list:
                    self.reply_err(req_id, "该日期附近未找到消息")
                    return
                res = cand_list[-1]
            mid = int(res.get("id") or 0)
            self.handle_rpc(req_id, "load_around_message", {"chat_id": cid, "message_id": mid, "limit": 45})
            return

        if op in ("next_unread_mention", "next_unread_reaction"):
            cid = int(params.get("chat_id") or 0)
            is_mention = op == "next_unread_mention"
            flt_t = "searchMessagesFilterUnreadMention" if is_mention else "searchMessagesFilterUnreadReaction"
            cnt_key = "unread_mention_count" if is_mention else "unread_reaction_count"
            clear_op = "readAllChatMentions" if is_mention else "readAllChatReactions"
            res = self.td_call_sync(
                {
                    "@type": "searchChatMessages",
                    "chat_id": cid,
                    "query": "",
                    "from_message_id": 0,
                    "offset": 0,
                    "limit": 5,
                    "filter": {"@type": flt_t},
                },
                timeout=5.0,
            )
            hits = res.get("messages") or []
            if not hits:
                self.td_call({"@type": clear_op, "chat_id": cid})
                with self._state_lock:
                    ch_u = self.chats.get(cid)
                    if ch_u is not None:
                        ch_u[cnt_key] = 0
                        self._patched_chats[cid] = True
                self.reply_ok(req_id, {"chat_id": cid, "target_id": 0, "remaining": 0, "messages": []})
                return
            target_m = hits[0]
            tmid = int(target_m.get("id") or 0)
            self.td_call_sync(
                {
                    "@type": "viewMessages",
                    "chat_id": cid,
                    "message_ids": [tmid],
                    "force_read": True,
                },
                timeout=3.0,
            )
            if len(hits) <= 1:
                self.td_call({"@type": clear_op, "chat_id": cid})
            with self._state_lock:
                ch_u = self.chats.get(cid)
                rem = 0
                if ch_u is not None:
                    rem = max(0, int(ch_u.get(cnt_key) or 1) - 1)
                    if len(hits) <= 1:
                        rem = 0
                    ch_u[cnt_key] = rem
                    self._patched_chats[cid] = True
            self.handle_rpc(req_id, "load_around_message", {"chat_id": cid, "message_id": tmid, "limit": 45})
            return

        if op == "get_chat_completions":
            cid = int(params.get("chat_id") or 0)
            kind = str(params.get("kind") or "mentions")
            q = str(params.get("query") or "").strip().lower()
            with self._state_lock:
                ch = self.chats.get(cid)
            if not ch:
                self.reply_ok(req_id, {"items": []})
                return
            ct_obj = ch.get("type") or {}
            ct = ct_obj.get("@type", "")
            items: List[Dict[str, Any]] = []
            if kind == "mentions":
                seen_u: Dict[int, bool] = {}
                my_uid = int((self.me or {}).get("id") or 0)

                def _push_uid(uid: int) -> None:
                    if uid <= 0 or uid == my_uid or uid in seen_u:
                        return
                    with self._state_lock:
                        u = self.users.get(uid) or {}
                    nm = self._user_display_name(uid)
                    un = self._user_username(u)
                    if q and (q not in nm.lower() and q not in un.lower()):
                        return
                    seen_u[uid] = True
                    av = ""
                    if isinstance(u.get("profile_photo"), dict):
                        finf = self._register_file(u["profile_photo"].get("small"), auto_dl_limit=0)
                        if finf:
                            av = finf["path"]
                    items.append(
                        {
                            "user_id": uid,
                            "name": nm,
                            "username": un,
                            "avatar": av,
                            "insert": f"@{un} " if un else f"{nm} ",
                        }
                    )

                if ct in ("chatTypeSupergroup", "chatTypeBasicGroup"):
                    sres = self.td_call_sync(
                        {
                            "@type": "searchChatMembers",
                            "chat_id": cid,
                            "query": q,
                            "limit": 16,
                        },
                        timeout=3.5,
                    )
                    for mem in sres.get("members") or []:
                        mid_o = mem.get("member_id") or {}
                        if mid_o.get("@type") == "messageSenderUser":
                            _push_uid(int(mid_o.get("user_id") or 0))
                with self._state_lock:
                    recent_msgs = sorted(
                        (self.messages_by_chat.get(cid) or {}).values(),
                        key=lambda m: int(m.get("id") or 0),
                        reverse=True,
                    )[:40]
                for rm in recent_msgs:
                    s_o = rm.get("sender_id") or {}
                    if s_o.get("@type") == "messageSenderUser":
                        _push_uid(int(s_o.get("user_id") or 0))
                        if len(items) >= 16:
                            break
                self.reply_ok(req_id, {"kind": "mentions", "items": items[:16]})
                return

            # kind == "commands"
            bot_uids: List[int] = []
            if ct == "chatTypePrivate":
                puid = int(ct_obj.get("user_id") or 0)
                with self._state_lock:
                    pu = self.users.get(puid) or {}
                if (pu.get("type") or {}).get("@type") == "userTypeBot":
                    bot_uids.append(puid)
            elif ct in ("chatTypeSupergroup", "chatTypeBasicGroup"):
                bres = self.td_call_sync(
                    {
                        "@type": "searchChatMembers",
                        "chat_id": cid,
                        "query": "",
                        "limit": 8,
                        "filter": {"@type": "chatMembersFilterBots"},
                    },
                    timeout=3.5,
                )
                for mem in bres.get("members") or []:
                    mid_o = mem.get("member_id") or {}
                    if mid_o.get("@type") == "messageSenderUser":
                        bot_uids.append(int(mid_o.get("user_id") or 0))
            multi_bot = len(bot_uids) > 1 or ct != "chatTypePrivate"
            for buid in bot_uids[:6]:
                with self._state_lock:
                    bu = self.users.get(buid) or {}
                buname = self._user_username(bu)
                bfi = self.td_call_sync({"@type": "getUserFullInfo", "user_id": buid}, timeout=3.0)
                binfo = bfi.get("bot_info") or {}
                for cmd_o in binfo.get("commands") or []:
                    raw_c = str(cmd_o.get("command") or "").lstrip("/").strip()
                    desc = str(cmd_o.get("description") or "").strip()
                    if not raw_c:
                        continue
                    full_c = f"/{raw_c}@{buname}" if (multi_bot and buname) else f"/{raw_c}"
                    if q and (q not in raw_c.lower() and q not in desc.lower()):
                        continue
                    items.append(
                        {
                            "command": f"/{raw_c}",
                            "bot": buname,
                            "description": desc,
                            "insert": f"{full_c} ",
                        }
                    )
            self.reply_ok(req_id, {"kind": "commands", "items": items[:24]})
            return

        if op == "get_scheduled_messages":
            cid = int(params.get("chat_id") or 0)
            res = self.td_call_sync({"@type": "getChatScheduledMessages", "chat_id": cid}, timeout=5.0)
            with self._state_lock:
                ch_ref = self.chats.get(cid)
            out_s: List[Dict[str, Any]] = []
            for m in res.get("messages") or []:
                nm = self._normalize_message(m, ch_ref, auto_media=False)
                st_s = (m.get("scheduling_state") or {})
                nm["send_date"] = int(st_s.get("send_date") or m.get("date") or 0)
                out_s.append(nm)
            out_s.sort(key=lambda x: x.get("send_date") or 0)
            self.reply_ok(req_id, {"chat_id": cid, "messages": out_s})
            return

        if op == "send_scheduled_now":
            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            res = self.td_call_sync(
                {
                    "@type": "editMessageSchedulingState",
                    "chat_id": cid,
                    "message_id": mid,
                    "scheduling_state": None,
                },
                timeout=5.0,
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "立即发送失败"))
            else:
                self.reply_ok(req_id, {"ok": True})
            return

        if op == "delete_scheduled_messages":
            cid = int(params.get("chat_id") or 0)
            mids = [int(x) for x in (params.get("message_ids") or []) if int(x) > 0]
            res = self.td_call_sync(
                {"@type": "deleteMessages", "chat_id": cid, "message_ids": mids, "revoke": True},
                timeout=5.0,
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "取消定时消息失败"))
            else:
                self.reply_ok(req_id, {"deleted": mids})
            return

        if op == "translate_text":
            import urllib.parse as _uparse
            import urllib.request as _ureq

            raw_text = str(params.get("text") or "").strip()
            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            if not raw_text:
                self.reply_err(req_id, "没有可翻译的文本")
                return
            cjk_cnt = sum(1 for ch in raw_text if "\u4e00" <= ch <= "\u9fff")
            auto_to = "en" if (cjk_cnt > max(2, len(raw_text) // 5)) else "zh"
            to_lang = str(params.get("to_lang") or auto_to)

            # 1. Try native TDLib `translateText` / `translateMessageText`
            td_tr = self.td_call_sync(
                {
                    "@type": "translateText",
                    "text": {"@type": "formattedText", "text": raw_text, "entities": []},
                    "to_language_code": to_lang,
                },
                timeout=5.0,
            )
            if td_tr.get("@type") == "formattedText" and str(td_tr.get("text") or "").strip():
                self.reply_ok(
                    req_id,
                    {
                        "chat_id": cid,
                        "message_id": mid,
                        "text": str(td_tr.get("text")).strip(),
                        "to_lang": to_lang,
                        "provider": "Telegram",
                    },
                )
                return
            if cid != 0 and mid != 0:
                td_mtr = self.td_call_sync(
                    {
                        "@type": "translateMessageText",
                        "chat_id": cid,
                        "message_id": mid,
                        "to_language_code": to_lang,
                    },
                    timeout=5.0,
                )
                if td_mtr.get("@type") == "formattedText" and str(td_mtr.get("text") or "").strip():
                    self.reply_ok(
                        req_id,
                        {
                            "chat_id": cid,
                            "message_id": mid,
                            "text": str(td_mtr.get("text")).strip(),
                            "to_lang": to_lang,
                            "provider": "Telegram",
                        },
                    )
                    return

            # 2. Optional HTTPS fallback (strictly opt-in to protect message privacy)
            if not bool(params.get("allow_external_fallback", False)):
                td_err = str(td_tr.get("message") or "当前账号不支持原生 Telegram 翻译")
                self.reply_err(req_id, f"Telegram 原生翻译不可用: {td_err}")
                return
            tl_code = "zh-CN" if to_lang == "zh" else to_lang
            url = (
                "https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto"
                f"&tl={_uparse.quote(tl_code)}&dt=t&q={_uparse.quote(raw_text)}"
            )
            try:
                handlers = []
                p_list = (self.td_call_sync({"@type": "getProxies"}, timeout=2.0).get("proxies") or [])
                for p in p_list:
                    if p.get("is_enabled"):
                        inn = p.get("proxy") or p
                        psrv = str(inn.get("server") or "")
                        pprt = int(inn.get("port") or 0)
                        if psrv and pprt > 0:
                            handlers.append(
                                _ureq.ProxyHandler(
                                    {"http": f"http://{psrv}:{pprt}", "https": f"http://{psrv}:{pprt}"}
                                )
                            )
                        break
                opener = _ureq.build_opener(*handlers)
                req = _ureq.Request(url, headers={"User-Agent": "Mozilla/5.0"})
                with opener.open(req, timeout=6.0) as resp:
                    arr = json.loads(resp.read().decode("utf-8", errors="replace"))
                segs = arr[0] if isinstance(arr, list) and arr else []
                tr_out = "".join(str(seg[0]) for seg in (segs or []) if isinstance(seg, list) and seg and seg[0])
                if tr_out.strip():
                    self.reply_ok(
                        req_id,
                        {
                            "chat_id": cid,
                            "message_id": mid,
                            "text": tr_out.strip(),
                            "to_lang": to_lang,
                            "provider": "Translate",
                        },
                    )
                    return
            except Exception as exc:
                self.reply_err(req_id, f"翻译失败: {exc}")
                return
            self.reply_err(req_id, "翻译服务未返回结果")
            return

        if op == "transcribe_voice":
            import subprocess as _sp
            import tempfile as _tf

            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            msg_res = self.td_call_sync({"@type": "getMessage", "chat_id": cid, "message_id": mid}, timeout=5.0)
            if msg_res.get("@type") != "message":
                self.reply_err(req_id, "未找到语音消息")
                return
            cnt = msg_res.get("content") or {}
            vn = cnt.get("voice_note") or cnt.get("video_note") or cnt.get("audio") or {}
            sr = vn.get("speech_recognition_result") or {}
            if sr.get("@type") == "speechRecognitionResultText" and sr.get("text"):
                self.reply_ok(
                    req_id,
                    {"chat_id": cid, "message_id": mid, "text": str(sr["text"]), "provider": "TDLib"},
                )
                return

            # 1. Try native TDLib `recognizeSpeech`
            rec_res = self.td_call_sync(
                {"@type": "recognizeSpeech", "chat_id": cid, "message_id": mid},
                timeout=5.0,
            )
            if rec_res.get("@type") != "error":
                for _ in range(16):
                    time.sleep(0.3)
                    poll_m = self.td_call_sync(
                        {"@type": "getMessage", "chat_id": cid, "message_id": mid},
                        timeout=3.0,
                    )
                    p_vn = ((poll_m.get("content") or {}).get("voice_note") or (poll_m.get("content") or {}).get("video_note") or {})
                    p_sr = p_vn.get("speech_recognition_result") or {}
                    if p_sr.get("@type") == "speechRecognitionResultText":
                        self.reply_ok(
                            req_id,
                            {
                                "chat_id": cid,
                                "message_id": mid,
                                "text": str(p_sr.get("text") or ""),
                                "provider": "TDLib",
                            },
                        )
                        return
                    if p_sr.get("@type") == "speechRecognitionResultError":
                        break

            # 2. Local audio download + macOS SFSpeechRecognizer / Whisper fallback!
            f_raw = vn.get("voice") or vn.get("video") or vn.get("audio") or {}
            fid = int(f_raw.get("id") or 0)
            fpath = str((f_raw.get("local") or {}).get("path") or "")
            if (not fpath or not os.path.isfile(fpath)) and fid > 0:
                dl_r = self.td_call_sync(
                    {
                        "@type": "downloadFile",
                        "file_id": fid,
                        "priority": 32,
                        "offset": 0,
                        "limit": 0,
                        "synchronous": True,
                    },
                    timeout=15.0,
                )
                fpath = str((dl_r.get("local") or {}).get("path") or "")
            if not fpath or not os.path.isfile(fpath):
                self.reply_err(req_id, str(rec_res.get("message") or "语音文件尚未下载完成"))
                return

            if platform.system().lower() == "darwin" and os.path.isfile("/usr/bin/swift"):
                ffmpeg_bin = "ffmpeg"
                for cand in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"):
                    if os.path.isfile(cand):
                        ffmpeg_bin = cand
                        break
                with _tf.TemporaryDirectory(prefix="egaf-tg-stt-") as tmpd:
                    wav_p = os.path.join(tmpd, "speech.wav")
                    _sp.run(
                        [ffmpeg_bin, "-hide_banner", "-loglevel", "error", "-y", "-i", fpath, "-ar", "16000", "-ac", "1", wav_p],
                        timeout=10.0,
                        check=False,
                    )
                    if os.path.isfile(wav_p):
                        swift_code = (
                            "import Foundation\nimport Speech\n"
                            "let url = URL(fileURLWithPath: CommandLine.arguments[1])\n"
                            "for locId in [\"zh-CN\", \"en-US\"] {\n"
                            "  guard let rec = SFSpeechRecognizer(locale: Locale(identifier: locId)), rec.isAvailable else { continue }\n"
                            "  let req = SFSpeechURLRecognitionRequest(url: url)\n"
                            "  let sem = DispatchSemaphore(value: 0)\n"
                            "  var best = \"\"\n"
                            "  rec.recognitionTask(with: req) { res, err in\n"
                            "    if let r = res { best = r.bestTranscription.formattedString; if r.isFinal { sem.signal() } }\n"
                            "    else if err != nil { sem.signal() }\n"
                            "  }\n"
                            "  _ = sem.wait(timeout: .now() + 12.0)\n"
                            "  if !best.isEmpty { print(best); exit(0) }\n"
                            "}\nexit(1)\n"
                        )
                        try:
                            sr_p = _sp.run(
                                ["/usr/bin/swift", "-e", swift_code, wav_p],
                                stdout=_sp.PIPE,
                                stderr=_sp.DEVNULL,
                                timeout=16.0,
                                check=False,
                            )
                            out_txt = (sr_p.stdout or b"").decode("utf-8", errors="replace").strip()
                            if sr_p.returncode == 0 and out_txt:
                                self.reply_ok(
                                    req_id,
                                    {
                                        "chat_id": cid,
                                        "message_id": mid,
                                        "text": out_txt,
                                        "provider": "Apple Speech",
                                    },
                                )
                                return
                        except Exception:
                            pass
            self.reply_err(
                req_id,
                str(rec_res.get("message") or "语音转文字需要 Telegram Premium 或开启系统听写权限"),
            )
            return

        if op == "get_message_reactions":
            cid = int(params.get("chat_id") or 0)
            mid = int(params.get("message_id") or 0)
            res = self.td_call_sync(
                {
                    "@type": "getMessageAddedReactions",
                    "chat_id": cid,
                    "message_id": mid,
                    "offset": "",
                    "limit": 40,
                },
                timeout=5.0,
            )
            out_r: List[Dict[str, Any]] = []
            for ar in res.get("reactions") or []:
                rt = ar.get("type") or {}
                em = str(rt.get("emoji") or "👍")
                sid, sname, sav = self._sender_info(ar.get("sender_id"), auto_media=False)
                out_r.append(
                    {
                        "user_id": sid,
                        "name": sname or "User",
                        "avatar": sav,
                        "emoji": em,
                        "date": int(ar.get("date") or 0),
                    }
                )
            self.reply_ok(req_id, {"chat_id": cid, "message_id": mid, "reactions": out_r})
            return

        if op == "get_folder_info":
            fid = int(params.get("folder_id") or 0)
            res = self.td_call_sync({"@type": "getChatFolder", "chat_folder_id": fid}, timeout=4.0)
            if res.get("@type") != "chatFolder":
                self.reply_err(req_id, str(res.get("message") or "读取文件夹失败"))
                return
            nm_obj = res.get("name") or {}
            title = str((nm_obj.get("text") or {}).get("text") or res.get("title") or "")
            self.reply_ok(
                req_id,
                {
                    "id": fid,
                    "title": title,
                    "included_chat_ids": [int(x) for x in (res.get("included_chat_ids") or [])],
                    "include_contacts": bool(res.get("include_contacts")),
                    "include_non_contacts": bool(res.get("include_non_contacts")),
                    "include_bots": bool(res.get("include_bots")),
                    "include_groups": bool(res.get("include_groups")),
                    "include_channels": bool(res.get("include_channels")),
                    "exclude_muted": bool(res.get("exclude_muted")),
                    "exclude_read": bool(res.get("exclude_read")),
                },
            )
            return

        if op == "save_folder":
            fid = int(params.get("folder_id") or 0)
            title = str(params.get("title") or "").strip()[:12]
            if not title:
                self.reply_err(req_id, "文件夹名称不能为空（最多 12 字符）")
                return
            inc_cids = [int(x) for x in (params.get("included_chat_ids") or []) if int(x) != 0]
            inc_contacts = bool(params.get("include_contacts", False))
            inc_non_contacts = bool(params.get("include_non_contacts", False))
            inc_bots = bool(params.get("include_bots", False))
            inc_groups = bool(params.get("include_groups", False))
            inc_channels = bool(params.get("include_channels", False))
            exc_muted = bool(params.get("exclude_muted", False))
            exc_read = bool(params.get("exclude_read", False))
            if not (inc_cids or inc_contacts or inc_non_contacts or inc_bots or inc_groups or inc_channels):
                inc_groups = True
            folder_obj: Dict[str, Any] = {
                "@type": "chatFolder",
                "name": {
                    "@type": "chatFolderName",
                    "text": {"@type": "formattedText", "text": title, "entities": []},
                    "animate_custom_emoji": True,
                },
                "pinned_chat_ids": [],
                "included_chat_ids": inc_cids,
                "excluded_chat_ids": [],
                "exclude_muted": exc_muted,
                "exclude_read": exc_read,
                "exclude_archived": True,
                "include_contacts": inc_contacts,
                "include_non_contacts": inc_non_contacts,
                "include_bots": inc_bots,
                "include_groups": inc_groups,
                "include_channels": inc_channels,
            }
            q_f = (
                {"@type": "editChatFolder", "chat_folder_id": fid, "folder": folder_obj}
                if fid > 0
                else {"@type": "createChatFolder", "folder": folder_obj}
            )
            res = self.td_call_sync(q_f, timeout=5.0)
            if res.get("@type") == "error":
                # Fallback for older TDLib string `title` field on chatFolder
                folder_obj.pop("name", None)
                folder_obj["title"] = title
                res = self.td_call_sync(q_f, timeout=5.0)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "保存文件夹失败"))
            else:
                new_fid = int(res.get("id") or fid or 0)
                time.sleep(0.15)
                self.reply_ok(req_id, {"folder_id": new_fid, **self.snapshot_chats(self.active_list_spec or "main")})
            return

        if op == "delete_folder":
            fid = int(params.get("folder_id") or 0)
            res = self.td_call_sync(
                {"@type": "deleteChatFolder", "chat_folder_id": fid, "leave_chat_ids": []},
                timeout=5.0,
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "删除文件夹失败"))
            else:
                with self._state_lock:
                    self.folders = [f for f in self.folders if int(f.get("id") or 0) != fid]
                    if self.active_list_spec == f"folder:{fid}":
                        self.active_list_spec = "main"
                self.reply_ok(req_id, self.snapshot_chats("main"))
            return

        if op == "add_chat_to_folder":
            cid = int(params.get("chat_id") or 0)
            fid = int(params.get("folder_id") or 0)
            res = self.td_call_sync(
                {
                    "@type": "addChatToList",
                    "chat_id": cid,
                    "chat_list": {"@type": "chatListFolder", "chat_folder_id": fid},
                },
                timeout=5.0,
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "加入文件夹失败"))
            else:
                self.reply_ok(req_id, self.snapshot_chats(self.active_list_spec or "main"))
            return

        if op == "set_chat_title_and_desc":
            cid = int(params.get("chat_id") or 0)
            title = str(params.get("title") or "").strip()
            desc = str(params.get("description") or "").strip()
            if title:
                r1 = self.td_call_sync({"@type": "setChatTitle", "chat_id": cid, "title": title}, timeout=5.0)
                if r1.get("@type") == "error":
                    self.reply_err(req_id, str(r1.get("message") or "修改名称失败"))
                    return
                with self._state_lock:
                    if cid in self.chats:
                        self.chats[cid]["title"] = title
            if "description" in params:
                r2 = self.td_call_sync(
                    {"@type": "setChatDescription", "chat_id": cid, "description": desc},
                    timeout=5.0,
                )
                if r2.get("@type") == "error":
                    self.reply_err(req_id, str(r2.get("message") or "修改简介失败"))
                    return
            self.handle_rpc(req_id, "get_chat_info", {"chat_id": cid})
            return

        if op == "create_invite_link":
            cid = int(params.get("chat_id") or 0)
            res = self.td_call_sync(
                {
                    "@type": "createChatInviteLink",
                    "chat_id": cid,
                    "name": "EGAF Invite",
                    "expiration_date": 0,
                    "member_limit": 0,
                    "creates_join_request": False,
                },
                timeout=5.0,
            )
            if res.get("@type") == "chatInviteLink":
                self.reply_ok(req_id, {"invite_link": str(res.get("invite_link") or "")})
            else:
                self.reply_err(req_id, str(res.get("message") or "生成邀请链接失败"))
            return

        if op == "add_chat_members":
            cid = int(params.get("chat_id") or 0)
            uids = [int(x) for x in (params.get("user_ids") or []) if int(x) > 0]
            if not uids:
                self.reply_err(req_id, "请选择要邀请的联系人")
                return
            res = self.td_call_sync({"@type": "addChatMembers", "chat_id": cid, "user_ids": uids}, timeout=6.0)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "邀请成员失败"))
            else:
                self.handle_rpc(req_id, "get_chat_info", {"chat_id": cid})
            return

        if op == "create_forum_topic":
            cid = int(params.get("chat_id") or 0)
            name = str(params.get("name") or "").strip()
            if not name:
                self.reply_err(req_id, "请输入话题名称")
                return
            res = self.td_call_sync(
                {
                    "@type": "createForumTopic",
                    "chat_id": cid,
                    "name": name,
                    "icon": {"@type": "forumTopicIcon", "color": 7322096, "custom_emoji_id": 0},
                },
                timeout=5.0,
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "创建话题失败"))
            else:
                info = res.get("info") or {}
                tid = int(info.get("forum_topic_id") or 0)
                self.reply_ok(req_id, {"topic_id": tid, "name": str(info.get("name") or name)})
            return

        if op == "toggle_block_sender":
            cid = int(params.get("chat_id") or 0)
            block_p = bool(params.get("block", True))
            with self._state_lock:
                ch = self.chats.get(cid) or {}
            ct_o = ch.get("type") or {}
            uid = int(ct_o.get("user_id") or params.get("user_id") or 0)
            sender = (
                {"@type": "messageSenderUser", "user_id": uid}
                if uid > 0
                else {"@type": "messageSenderChat", "chat_id": cid}
            )
            res = self.td_call_sync(
                {
                    "@type": "setMessageSenderBlockList",
                    "sender_id": sender,
                    "block_list": {"@type": "blockListMain"} if block_p else None,
                },
                timeout=5.0,
            )
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "操作失败"))
            else:
                self.reply_ok(req_id, {"chat_id": cid, "is_blocked": block_p})
            return

        if op == "get_common_groups":
            cid = int(params.get("chat_id") or 0)
            with self._state_lock:
                ch = self.chats.get(cid) or {}
            uid = int((ch.get("type") or {}).get("user_id") or params.get("user_id") or 0)
            if uid <= 0:
                self.reply_ok(req_id, {"chats": []})
                return
            res = self.td_call_sync(
                {"@type": "getGroupsInCommon", "user_id": uid, "offset_chat_id": 0, "limit": 30},
                timeout=5.0,
            )
            out_g: List[Dict[str, Any]] = []
            for gcid in res.get("chat_ids") or []:
                iv = int(gcid)
                with self._state_lock:
                    gch = self.chats.get(iv)
                if gch is None:
                    gres = self.td_call_sync({"@type": "getChat", "chat_id": iv}, timeout=2.0)
                    if gres.get("@type") == "chat":
                        with self._state_lock:
                            self.chats[iv] = gres
                        gch = gres
                if gch is not None:
                    out_g.append(self._normalize_chat(gch, "main"))
            self.reply_ok(req_id, {"chats": out_g})
            return

        if op == "get_storage_stats":
            res = self.td_call_sync({"@type": "getStorageStatisticsFast"}, timeout=4.0)
            if res.get("@type") == "error":
                res = self.td_call_sync({"@type": "getStorageStatistics", "chat_limit": 5}, timeout=5.0)
            self.reply_ok(
                req_id,
                {
                    "files_size": int(res.get("files_size") or res.get("size") or 0),
                    "file_count": int(res.get("file_count") or res.get("count") or 0),
                    "database_size": int(res.get("database_size") or 0),
                },
            )
            return

        if op == "optimize_storage":
            res = self.td_call_sync(
                {
                    "@type": "optimizeStorage",
                    "size": 0,
                    "ttl": 0,
                    "count": 0,
                    "immunity_delay": 0,
                    "file_types": [
                        {"@type": "fileTypePhoto"},
                        {"@type": "fileTypeVideo"},
                        {"@type": "fileTypeAnimation"},
                        {"@type": "fileTypeDocument"},
                        {"@type": "fileTypeAudio"},
                        {"@type": "fileTypeVoiceNote"},
                        {"@type": "fileTypeVideoNote"},
                    ],
                    "chat_ids": [],
                    "exclude_chat_ids": [],
                    "return_deleted_file_statistics": False,
                    "chat_limit": 5,
                },
                timeout=12.0,
            )
            fast = self.td_call_sync({"@type": "getStorageStatisticsFast"}, timeout=4.0)
            with self._state_lock:
                self._auto_downloaded.clear()
                evicted_fids: List[int] = []
                for fid, fobj in list(self.files.items()):
                    loc = fobj.get("local")
                    if isinstance(loc, dict):
                        fpath = str(loc.get("path") or "")
                        if fpath and not os.path.isfile(fpath):
                            loc = dict(loc)
                            loc["path"] = ""
                            loc["is_downloading_completed"] = False
                            loc["downloaded_size"] = 0
                            updated_f = dict(fobj)
                            updated_f["local"] = loc
                            self.files[fid] = updated_f
                            evicted_fids.append(fid)
            self.reply_ok(
                req_id,
                {
                    "freed_size": int(res.get("size") or 0),
                    "files_size": int(fast.get("files_size") or fast.get("size") or 0),
                    "file_count": int(fast.get("file_count") or fast.get("count") or 0),
                    "database_size": int(fast.get("database_size") or 0),
                    "evicted_file_ids": evicted_fids,
                },
            )
            return

        if op == "get_active_sessions":
            res = self.td_call_sync({"@type": "getActiveSessions"}, timeout=5.0)
            sessions: List[Dict[str, Any]] = []
            for s in res.get("sessions") or []:
                sessions.append(
                    {
                        "id": str(s.get("id") or ""),
                        "is_current": bool(s.get("is_current")),
                        "application_name": str(s.get("application_name") or "Telegram"),
                        "application_version": str(s.get("application_version") or ""),
                        "device_model": str(s.get("device_model") or "Device"),
                        "platform": str(s.get("platform") or ""),
                        "system_version": str(s.get("system_version") or ""),
                        "ip": str(s.get("ip_address") or s.get("ip") or ""),
                        "location": str(s.get("location") or s.get("country") or ""),
                        "last_active_date": int(s.get("last_active_date") or 0),
                    }
                )
            self.reply_ok(req_id, {"sessions": sessions})
            return

        if op == "terminate_session":
            sid_str = str(params.get("session_id") or "").strip()
            if not sid_str:
                self.reply_err(req_id, "无效的设备会话 ID")
                return
            res = self.td_call_sync({"@type": "terminateSession", "session_id": sid_str}, timeout=5.0)
            if res.get("@type") == "error":
                self.reply_err(req_id, str(res.get("message") or "注销设备失败"))
            else:
                self.handle_rpc(req_id, "get_active_sessions", {})
            return

        self.reply_err(req_id, f"Unknown worker op: {op}")


def _pid_is_tdlib_worker(pid: int) -> bool:
    """Verify `pid` is actually a `tdlib-worker.py` process before signaling it."""
    if pid <= 0 or pid == os.getpid():
        return False
    if platform.system().lower() == "windows":
        try:
            proc = subprocess.run(
                ["tasklist", "/FI", f"PID eq {pid}", "/FO", "CSV", "/NH"],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                timeout=1.5,
                check=False,
            )
            out = proc.stdout.decode("utf-8", errors="replace").lower()
            return "python" in out
        except Exception:
            return False
    proc_cmd = Path(f"/proc/{pid}/cmdline")
    if proc_cmd.is_file():
        try:
            raw = proc_cmd.read_bytes().decode("utf-8", errors="replace")
            return "tdlib-worker.py" in raw
        except Exception:
            pass
    try:
        proc = subprocess.run(
            ["ps", "-p", str(pid), "-o", "command="],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=1.5,
            check=False,
        )
        cmd_str = proc.stdout.decode("utf-8", errors="replace")
        return "tdlib-worker.py" in cmd_str
    except Exception:
        return False


def _cleanup_stale_worker_pid(pid_file: Path) -> None:
    """Terminate any orphaned previous `tdlib-worker.py` holding the same `state_dir`."""
    if not pid_file.is_file():
        return
    try:
        old_pid = int(pid_file.read_text(encoding="utf-8").strip())
    except Exception:
        return
    if not _pid_is_tdlib_worker(old_pid):
        return
    try:
        import signal as _signal

        os.kill(old_pid, _signal.SIGTERM)
        for _ in range(30):
            time.sleep(0.05)
            os.kill(old_pid, 0)
        if _pid_is_tdlib_worker(old_pid):
            os.kill(old_pid, _signal.SIGKILL)
    except OSError:
        pass


def main(argv: Optional[Sequence[str]] = None) -> int:
    import signal as _signal

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state-dir", required=True, help="Isolated egaf-telegram state directory.")
    parser.add_argument("--tdjson-lib", default=None, help="Optional explicit path to libtdjson.")
    parser.add_argument("--test-qr", default=None, help="Self-test QR PNG generation to path and exit.")
    args = parser.parse_args(argv)

    if args.test_qr:
        payload = "tg://login?token=AQNh8_egaf_telegram_qr_self_test_2026"
        out = write_qr_png(payload, Path(args.test_qr), scale=8, quiet=3)
        print(json.dumps({"ok": True, "path": out, "payload": payload}))
        return 0

    st_dir = Path(os.path.expanduser(args.state_dir))
    st_dir.mkdir(parents=True, exist_ok=True)
    pid_file = st_dir / "worker.pid"
    lock_file = st_dir / "worker.lock"
    lock_fh = None
    try:
        lock_fh = open(lock_file, "a+", encoding="utf-8")
        if platform.system().lower() != "windows":
            import fcntl as _fcntl

            try:
                _fcntl.flock(lock_fh.fileno(), _fcntl.LOCK_EX | _fcntl.LOCK_NB)
            except OSError:
                _cleanup_stale_worker_pid(pid_file)
                _fcntl.flock(lock_fh.fileno(), _fcntl.LOCK_EX)
        else:
            _cleanup_stale_worker_pid(pid_file)
    except Exception:
        _cleanup_stale_worker_pid(pid_file)
    try:
        pid_file.write_text(str(os.getpid()), encoding="utf-8")
    except Exception:
        pass

    worker = TelegramWorker(st_dir, args.tdjson_lib)
    rpc_pool = concurrent.futures.ThreadPoolExecutor(max_workers=6, thread_name_prefix="td-rpc")
    shutting_down = threading.Lock()

    def _hard_shutdown(*_sig_args: Any) -> None:
        if not shutting_down.acquire(blocking=False):
            return
        try:
            if worker.td is not None and worker.auth_state != "closed":
                worker.td.send({"@type": "close"})
                worker._closed_event.wait(1.5)
        except Exception:
            pass
        worker._running = False
        try:
            rpc_pool.shutdown(wait=False, cancel_futures=True)
        except Exception:
            pass
        try:
            if pid_file.is_file() and pid_file.read_text(encoding="utf-8").strip() == str(os.getpid()):
                pid_file.unlink()
        except Exception:
            pass
        try:
            if lock_fh is not None:
                lock_fh.close()
        except Exception:
            pass
        os._exit(0)

    for sig in (_signal.SIGTERM, _signal.SIGINT, getattr(_signal, "SIGHUP", _signal.SIGTERM)):
        try:
            _signal.signal(sig, _hard_shutdown)
        except Exception:
            pass

    rx_thread = threading.Thread(target=worker.receive_loop, name="tdlib-rx", daemon=True)
    rx_thread.start()

    try:
        for raw_line in sys.stdin:
            line = raw_line.strip()
            if not line:
                continue
            try:
                req = json.loads(line)
            except Exception:
                continue
            req_id = int(req.get("id") or 0)
            op = str(req.get("op") or "")
            params = req.get("params") if isinstance(req.get("params"), dict) else {}
            rpc_pool.submit(worker.handle_rpc, req_id, op, params)
    except (EOFError, OSError, KeyboardInterrupt):
        pass

    _hard_shutdown()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
