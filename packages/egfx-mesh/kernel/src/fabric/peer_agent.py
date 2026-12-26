#!/usr/bin/env python3
"""Zero-preinstall persistent Mesh RPC peer agent (`peer_agent.py`).

Automatically staged to `~/.cache/egfx-mesh/peer_agent.py` over SSH whenever a
remote host (such as `dgx` or a fresh cloud VM) does not have a pre-compiled
native `egfx-meshd` binary installed. Uses only the Python 3 standard library.
"""

from __future__ import annotations

import argparse
import base64
import collections
import errno
import fcntl
import glob
import hashlib
import html
import http.server
import json
import mimetypes
import os
import platform
import pty
import re
import secrets
import select
import signal
import socket
import socketserver
import struct
import subprocess
import sys
import termios
import threading
import time
import unicodedata
import urllib.parse
from concurrent.futures import ThreadPoolExecutor
from html import unescape as html_unescape
from pathlib import Path

PEER_VERSION = "peer-2.4.0"
PROTOCOL_REV = 13
MAX_VFS_BYTES = 16 * 1024 * 1024

OAUTH_RE = re.compile(
    r"https?://[^\s<>\"')]+(?:oauth|authorize|device|login|auth|token|callback)[^\s<>\"')]*",
    re.IGNORECASE,
)
APPROVAL_PATTERNS = [
    re.compile(r"\[y/n\]|\(y/n\)|\[Y/n\]|\[y/N\]"),
    re.compile(r"(?:allow|approve|proceed|confirm|continue)\b.*\?", re.IGNORECASE),
    re.compile(r"Do you want to (?:proceed|continue|run|allow|edit)", re.IGNORECASE),
    re.compile(r"Press Enter to continue", re.IGNORECASE),
]


def runtime_dir() -> Path:
    d = Path.home() / ".cache" / "egfx-mesh" / "peer"
    d.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(d, 0o700)
    except OSError:
        pass
    return d


def store_dir() -> Path:
    d = Path.home() / ".cache" / "egfx-mesh" / "peer-store"
    d.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(d, 0o700)
    except OSError:
        pass
    return d


def write_atomic_0600(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{secrets.token_hex(4)}")
    raw = json.dumps(data, ensure_ascii=False).encode("utf-8")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, raw)
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(str(tmp), str(path))


def blake2b_hex16(data: bytes) -> str:
    # Matches `Blake2b512` (64-byte digest) truncated to first 16 bytes (32 hex chars) in `vfs/mod.rs`.
    return hashlib.blake2b(data, digest_size=64).hexdigest()[:32]


def expand_path(raw: str) -> Path:
    if not raw or raw == "~":
        return Path.home()
    if raw.startswith("~/"):
        return Path.home() / raw[2:]
    return Path(os.path.expanduser(raw)).resolve(strict=False)


def char_width(ch: str) -> int:
    o = ord(ch)
    if o < 0x20 or (0x7F <= o < 0xA0):
        return 0
    if unicodedata.combining(ch):
        return 0
    eaw = unicodedata.east_asian_width(ch)
    return 2 if eaw in ("W", "F") else 1


# ---------------------------------------------------------------------------
# Compact VT100 / ANSI Terminal Grid (1:1 wire match with `vt_grid.rs`)
# ---------------------------------------------------------------------------


class VtGrid:
    def __init__(self, rows: int = 28, cols: int = 100) -> None:
        self.rows = max(4, min(300, int(rows)))
        self.cols = max(16, min(600, int(cols)))
        self.gen = 1
        self.use_alt = False
        self.primary = self._make_buf(self.rows, self.cols)
        self.alt = self._make_buf(self.rows, self.cols)
        self.fg = 0
        self.bg = 0
        self.flags = 0
        self.cursor_visible = True
        self.scrollback: collections.deque[str] = collections.deque(maxlen=5000)
        self.scrollback_seq = 0
        self.title = ""
        self.cwd = ""
        self.last_exit_code = None
        self._state = "ground"
        self._csi = ""
        self._osc = ""
        self._utf8 = bytearray()

    def _make_buf(self, rows: int, cols: int) -> dict:
        return {
            "rows": rows,
            "cols": cols,
            "cr": 0,
            "cc": 0,
            "st": 0,
            "sb": rows - 1,
            "saved": (0, 0),
            "cells": [[[" ", 0, 0, 0, 1] for _ in range(cols)] for _ in range(rows)],
            "rgen": [self.gen for _ in range(rows)],
        }

    def _buf(self) -> dict:
        return self.alt if self.use_alt else self.primary

    def resize(self, rows: int, cols: int) -> None:
        nr = max(4, min(300, int(rows)))
        nc = max(16, min(600, int(cols)))
        if nr == self.rows and nc == self.cols:
            return
        self.gen += 1
        self.rows, self.cols = nr, nc
        for b in (self.primary, self.alt):
            old_cells = b["cells"]
            new_cells = [[[" ", 0, 0, 0, 1] for _ in range(nc)] for _ in range(nr)]
            for r in range(min(nr, len(old_cells))):
                row_src = old_cells[r]
                for c in range(min(nc, len(row_src))):
                    new_cells[r][c] = row_src[c][:]
            b["rows"] = nr
            b["cols"] = nc
            b["cells"] = new_cells
            b["cr"] = min(b["cr"], nr - 1)
            b["cc"] = min(b["cc"], nc - 1)
            b["st"] = 0
            b["sb"] = nr - 1
            b["rgen"] = [self.gen for _ in range(nr)]

    def _touch(self, b: dict, r: int) -> None:
        if 0 <= r < b["rows"]:
            b["rgen"][r] = self.gen

    def _row_plain(self, row: list) -> str:
        return "".join(c[0] for c in row if c[4] > 0).rstrip(" ")

    def _scroll_up(self, b: dict, top: int, bot: int, count: int, push_sb: bool) -> None:
        top = max(0, min(b["rows"] - 1, top))
        bot = max(top, min(b["rows"] - 1, bot))
        for _ in range(max(1, count)):
            if push_sb and not self.use_alt and top == 0:
                self.scrollback.append(self._row_plain(b["cells"][0]))
                self.scrollback_seq += 1
            for r in range(top, bot):
                b["cells"][r] = b["cells"][r + 1]
                b["rgen"][r] = self.gen
            b["cells"][bot] = [[" ", 0, 0, 0, 1] for _ in range(b["cols"])]
            b["rgen"][bot] = self.gen

    def _scroll_down(self, b: dict, top: int, bot: int, count: int) -> None:
        top = max(0, min(b["rows"] - 1, top))
        bot = max(top, min(b["rows"] - 1, bot))
        for _ in range(max(1, count)):
            for r in range(bot, top, -1):
                b["cells"][r] = b["cells"][r - 1]
                b["rgen"][r] = self.gen
            b["cells"][top] = [[" ", 0, 0, 0, 1] for _ in range(b["cols"])]
            b["rgen"][top] = self.gen

    def _newline(self, b: dict) -> None:
        if b["cr"] == b["sb"]:
            self._scroll_up(b, b["st"], b["sb"], 1, True)
        elif b["cr"] + 1 < b["rows"]:
            b["cr"] += 1

    def _put_char(self, ch: str) -> None:
        w = char_width(ch)
        if w == 0:
            return
        b = self._buf()
        if b["cc"] + w > b["cols"]:
            b["cc"] = 0
            self._newline(b)
        r, c = b["cr"], b["cc"]
        row = b["cells"][r]
        if row[c][4] == 0 and c > 0:
            row[c - 1] = [" ", 0, 0, 0, 1]
        if row[c][4] == 2 and c + 1 < b["cols"]:
            row[c + 1] = [" ", 0, 0, 0, 1]
        row[c] = [ch, self.fg, self.bg, self.flags, w]
        if w == 2 and c + 1 < b["cols"]:
            if row[c + 1][4] == 2 and c + 2 < b["cols"]:
                row[c + 2] = [" ", 0, 0, 0, 1]
            row[c + 1] = ["", self.fg, self.bg, self.flags, 0]
        self._touch(b, r)
        b["cc"] = min(b["cols"], c + w)

    def feed(self, data: bytes) -> None:
        if not data:
            return
        self.gen += 1
        text = (bytes(self._utf8) + data).decode("utf-8", errors="replace")
        self._utf8.clear()
        b = self._buf()
        for ch in text:
            st = self._state
            if st == "ground":
                if ch == "\x1b":
                    self._state = "esc"
                elif ch == "\r":
                    b["cc"] = 0
                elif ch in ("\n", "\x0b", "\x0c"):
                    self._newline(b)
                elif ch == "\x08":
                    if b["cc"] > 0:
                        b["cc"] -= 1
                elif ch == "\t":
                    b["cc"] = min(b["cols"] - 1, ((b["cc"] // 8) + 1) * 8)
                elif ch == "\x07":
                    pass
                elif ord(ch) >= 0x20:
                    self._put_char(ch)
            elif st == "esc":
                if ch == "[":
                    self._csi = ""
                    self._state = "csi"
                elif ch == "]":
                    self._osc = ""
                    self._state = "osc"
                elif ch in ("(", ")", "*", "+"):
                    self._state = "esc_inter"
                elif ch == "7":
                    b["saved"] = (b["cr"], b["cc"])
                    self._state = "ground"
                elif ch == "8":
                    b["cr"], b["cc"] = b["saved"]
                    self._state = "ground"
                elif ch == "M":
                    if b["cr"] == b["st"]:
                        self._scroll_down(b, b["st"], b["sb"], 1)
                    elif b["cr"] > 0:
                        b["cr"] -= 1
                    self._state = "ground"
                elif ch == "c":
                    self.fg = self.bg = self.flags = 0
                    self.primary = self._make_buf(self.rows, self.cols)
                    self.alt = self._make_buf(self.rows, self.cols)
                    b = self._buf()
                    self._state = "ground"
                else:
                    self._state = "ground"
            elif st == "esc_inter":
                self._state = "ground"
            elif st == "csi":
                if "\x40" <= ch <= "\x7e":
                    self._handle_csi(ch, self._csi)
                    b = self._buf()
                    self._state = "ground"
                else:
                    if len(self._csi) < 96:
                        self._csi += ch
                    else:
                        self._state = "ground"
            elif st == "osc":
                if ch == "\x07":
                    self._finish_osc()
                    self._state = "ground"
                elif ch == "\x1b":
                    self._state = "osc_esc"
                elif len(self._osc) < 512:
                    self._osc += ch
            elif st == "osc_esc":
                if ch == "\\":
                    self._finish_osc()
                self._state = "ground"

    def _parse_nums(self, raw: str, default: int = 0) -> list[int]:
        clean = raw.lstrip("?>=")
        if not clean:
            return []
        out = []
        for part in clean.split(";"):
            part = part.split(":")[0]
            try:
                out.append(int(part) if part else default)
            except ValueError:
                out.append(default)
        return out

    def _handle_csi(self, final: str, raw: str) -> None:
        priv = raw.startswith("?")
        nums = self._parse_nums(raw, 0)
        n1 = max(1, nums[0]) if nums and nums[0] > 0 else 1
        b = self._buf()
        if priv and final in ("h", "l"):
            set_on = final == "h"
            for code in nums:
                if code in (1049, 1047, 47):
                    if set_on and not self.use_alt:
                        self.primary["saved"] = (self.primary["cr"], self.primary["cc"])
                        self.use_alt = True
                        self.alt = self._make_buf(self.rows, self.cols)
                    elif not set_on and self.use_alt:
                        self.use_alt = False
                        self.primary["cr"], self.primary["cc"] = self.primary["saved"]
                        for r in range(self.primary["rows"]):
                            self.primary["rgen"][r] = self.gen
                elif code == 25:
                    self.cursor_visible = set_on
            return

        if final == "A":
            b["cr"] = max(0, b["cr"] - n1)
        elif final == "B":
            b["cr"] = min(b["rows"] - 1, b["cr"] + n1)
        elif final == "C":
            b["cc"] = min(b["cols"] - 1, b["cc"] + n1)
        elif final == "D":
            b["cc"] = max(0, b["cc"] - n1)
        elif final in ("E", "F"):
            b["cr"] = (
                min(b["rows"] - 1, b["cr"] + n1)
                if final == "E"
                else max(0, b["cr"] - n1)
            )
            b["cc"] = 0
        elif final in ("G", "`"):
            b["cc"] = max(0, min(b["cols"] - 1, n1 - 1))
        elif final == "d":
            b["cr"] = max(0, min(b["rows"] - 1, n1 - 1))
        elif final in ("H", "f"):
            r = (nums[0] if len(nums) >= 1 and nums[0] > 0 else 1) - 1
            c = (nums[1] if len(nums) >= 2 and nums[1] > 0 else 1) - 1
            b["cr"] = max(0, min(b["rows"] - 1, r))
            b["cc"] = max(0, min(b["cols"] - 1, c))
        elif final == "J":
            mode = nums[0] if nums else 0
            if mode in (2, 3):
                for r in range(b["rows"]):
                    b["cells"][r] = [[" ", 0, 0, 0, 1] for _ in range(b["cols"])]
                    self._touch(b, r)
            elif mode == 0:
                cr, cc = b["cr"], min(b["cc"], b["cols"])
                for c in range(cc, b["cols"]):
                    b["cells"][cr][c] = [" ", 0, 0, 0, 1]
                self._touch(b, cr)
                for r in range(cr + 1, b["rows"]):
                    b["cells"][r] = [[" ", 0, 0, 0, 1] for _ in range(b["cols"])]
                    self._touch(b, r)
            elif mode == 1:
                cr, cc = b["cr"], min(b["cc"], b["cols"] - 1)
                for r in range(0, cr):
                    b["cells"][r] = [[" ", 0, 0, 0, 1] for _ in range(b["cols"])]
                    self._touch(b, r)
                for c in range(0, cc + 1):
                    b["cells"][cr][c] = [" ", 0, 0, 0, 1]
                self._touch(b, cr)
        elif final == "K":
            mode = nums[0] if nums else 0
            cr = b["cr"]
            cc = min(b["cc"], b["cols"] - 1)
            if mode == 0:
                for c in range(cc, b["cols"]):
                    b["cells"][cr][c] = [" ", 0, 0, 0, 1]
            elif mode == 1:
                for c in range(0, cc + 1):
                    b["cells"][cr][c] = [" ", 0, 0, 0, 1]
            elif mode == 2:
                b["cells"][cr] = [[" ", 0, 0, 0, 1] for _ in range(b["cols"])]
            self._touch(b, cr)
        elif final == "L":
            self._scroll_down(b, b["cr"], b["sb"], n1)
        elif final == "M":
            self._scroll_up(b, b["cr"], b["sb"], n1, False)
        elif final == "P":
            cr, cc = b["cr"], min(b["cc"], b["cols"] - 1)
            del b["cells"][cr][cc : min(b["cols"], cc + n1)]
            while len(b["cells"][cr]) < b["cols"]:
                b["cells"][cr].append([" ", 0, 0, 0, 1])
            self._touch(b, cr)
        elif final == "@":
            cr, cc = b["cr"], min(b["cc"], b["cols"] - 1)
            ins = [[" ", 0, 0, 0, 1] for _ in range(n1)]
            b["cells"][cr] = (b["cells"][cr][:cc] + ins + b["cells"][cr][cc:])[: b["cols"]]
            self._touch(b, cr)
        elif final == "X":
            cr, cc = b["cr"], min(b["cc"], b["cols"] - 1)
            for c in range(cc, min(b["cols"], cc + n1)):
                b["cells"][cr][c] = [" ", 0, 0, 0, 1]
            self._touch(b, cr)
        elif final == "S":
            self._scroll_up(b, b["st"], b["sb"], n1, False)
        elif final == "T":
            self._scroll_down(b, b["st"], b["sb"], n1)
        elif final == "r":
            top = (nums[0] if len(nums) >= 1 and nums[0] > 0 else 1) - 1
            bot = (nums[1] if len(nums) >= 2 and nums[1] > 0 else b["rows"]) - 1
            if 0 <= top < bot < b["rows"]:
                b["st"], b["sb"] = top, bot
                b["cr"], b["cc"] = 0, 0
        elif final == "m":
            self._handle_sgr(nums if nums else [0])

    def _handle_sgr(self, nums: list[int]) -> None:
        i = 0
        n = len(nums)
        while i < n:
            p = nums[i]
            if p == 0:
                self.fg = self.bg = self.flags = 0
            elif p == 1:
                self.flags |= 1
            elif p == 2:
                self.flags |= 2
            elif p == 3:
                self.flags |= 4
            elif p == 4:
                self.flags |= 8
            elif p == 7:
                self.flags |= 16
            elif p == 22:
                self.flags &= ~(1 | 2)
            elif p == 23:
                self.flags &= ~4
            elif p == 24:
                self.flags &= ~8
            elif p == 27:
                self.flags &= ~16
            elif 30 <= p <= 37:
                self.fg = (p - 30) + 1
            elif p == 39:
                self.fg = 0
            elif 40 <= p <= 47:
                self.bg = (p - 40) + 1
            elif p == 49:
                self.bg = 0
            elif 90 <= p <= 97:
                self.fg = (p - 90) + 9
            elif 100 <= p <= 107:
                self.bg = (p - 100) + 9
            elif p in (38, 48):
                is_fg = p == 38
                if i + 2 < n and nums[i + 1] == 5:
                    enc = 17 + (nums[i + 2] & 0xFF)
                    if is_fg:
                        self.fg = enc
                    else:
                        self.bg = enc
                    i += 2
                elif i + 4 < n and nums[i + 1] == 2:
                    rr = nums[i + 2] & 0xFF
                    gg = nums[i + 3] & 0xFF
                    bb = nums[i + 4] & 0xFF
                    enc = 0x01000000 | (rr << 16) | (gg << 8) | bb
                    if is_fg:
                        self.fg = enc
                    else:
                        self.bg = enc
                    i += 4
            i += 1

    def _finish_osc(self) -> None:
        if ";" not in self._osc:
            return
        code_s, payload = self._osc.split(";", 1)
        try:
            code = int(code_s.strip())
        except ValueError:
            return
        if code in (0, 2):
            self.title = payload.strip()
        elif code == 7:
            p = payload.strip()
            if p.startswith("file://"):
                idx = p.find("/", 7)
                p = p[idx:] if idx >= 0 else p
            self.cwd = p

    def serialize_row(self, r: int, cells: list) -> dict:
        chars = []
        spans = []
        pos = 0
        act_start = 0
        act_style = (0, 0, 0)
        for ch, fg, bg, fl, w in cells:
            if w == 0:
                continue
            chars.append(ch)
            st = (fg, bg, fl)
            if st != act_style:
                if act_style != (0, 0, 0) and act_start < pos:
                    spans.append([act_start, pos, act_style[0], act_style[1], act_style[2]])
                act_start = pos
                act_style = st
            pos += 1
        if act_style != (0, 0, 0) and act_start < pos:
            spans.append([act_start, pos, act_style[0], act_style[1], act_style[2]])
        txt = "".join(chars).rstrip(" ")
        tlen = len(txt)
        clean_spans = []
        for s, e, fg, bg, fl in spans:
            if s < tlen:
                clean_spans.append([s, min(e, tlen), fg, bg, fl])
        return {"r": r, "t": txt, "s": clean_spans}

    def visible_lines(self) -> list[str]:
        b = self._buf()
        return [self._row_plain(row) for row in b["cells"]]

    def snapshot(
        self,
        since_gen: int = 0,
        scrollback_limit: int = 0,
        since_scrollback_seq: int | None = None,
    ) -> dict:
        b = self._buf()
        full = since_gen == 0
        dirty = []
        for r in range(b["rows"]):
            if full or b["rgen"][r] > since_gen:
                dirty.append(self.serialize_row(r, b["cells"][r]))
        sb = []
        if scrollback_limit > 0 and not self.use_alt:
            sb = list(self.scrollback)[-scrollback_limit:]
        sb_delta = []
        if not full and not self.use_alt and since_scrollback_seq is not None:
            if self.scrollback_seq > since_scrollback_seq:
                added = min(len(self.scrollback), int(self.scrollback_seq - since_scrollback_seq))
                if added > 0:
                    sb_delta = list(self.scrollback)[-added:]
        return {
            "gen": self.gen,
            "full": full,
            "rows": b["rows"],
            "cols": b["cols"],
            "alt_screen": self.use_alt,
            "cursor": {
                "row": min(b["cr"], b["rows"] - 1),
                "col": min(b["cc"], max(0, b["cols"] - 1)),
                "visible": self.cursor_visible,
            },
            "title": self.title,
            "cwd": self.cwd,
            "last_exit_code": self.last_exit_code,
            "scrollback_seq": self.scrollback_seq,
            "scrollback": sb,
            "scrollback_delta": sb_delta,
            "dirty_rows": dirty,
        }


# ---------------------------------------------------------------------------
# Persistent PTY Pool Supervisor
# ---------------------------------------------------------------------------


class PtySession:
    def __init__(
        self,
        pty_id: str,
        label: str,
        command: str,
        cwd: str,
        rows: int,
        cols: int,
        is_agent: bool,
        extra_env: dict,
    ) -> None:
        self.lock = threading.Lock()
        self.pty_id = pty_id
        self.label = label or pty_id
        self.command = command
        self.initial_cwd = cwd
        self.is_agent = bool(is_agent)
        self.grid = VtGrid(rows, cols)
        self.started_at = time.time()
        self.last_active_at = self.started_at
        self.alive = True
        self.exit_code = None
        self.oauth_url = None
        self.detected_ports: list[int] = []
        self.attention = {
            "need_human": False,
            "kind": "",
            "summary": "",
            "updated_at": 0.0,
        }
        master_fd, slave_fd = pty.openpty()
        self.master_fd = master_fd
        self._set_winsize(rows, cols)
        env = dict(os.environ)
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env.update({str(k): str(v) for k, v in (extra_env or {}).items()})
        default_sh = env.get("SHELL") or (
            "/bin/zsh" if os.path.exists("/bin/zsh") else "/bin/bash"
        )
        argv = [default_sh, "-l"] if not command else [default_sh, "-lc", command]
        work_dir = str(expand_path(cwd)) if cwd else str(Path.home())
        if not os.path.isdir(work_dir):
            work_dir = str(Path.home())
        self.initial_cwd = work_dir
        self.proc = subprocess.Popen(
            argv,
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            cwd=work_dir,
            env=env,
            start_new_session=True,
            close_fds=True,
        )
        os.close(slave_fd)
        self.pid = self.proc.pid
        t = threading.Thread(target=self._reader_loop, daemon=True)
        t.start()

    def _set_winsize(self, rows: int, cols: int) -> None:
        try:
            winsz = struct.pack("HHHH", max(4, rows), max(16, cols), 0, 0)
            fcntl.ioctl(self.master_fd, termios.TIOCSWINSZ, winsz)
        except OSError:
            pass

    def _reader_loop(self) -> None:
        while True:
            try:
                r, _, _ = select.select([self.master_fd], [], [], 0.5)
                if not r:
                    if self.proc.poll() is not None:
                        break
                    continue
                chunk = os.read(self.master_fd, 16384)
                if not chunk:
                    break
                with self.lock:
                    self.last_active_at = time.time()
                    self.grid.feed(chunk)
                    self._tap_semantic(chunk)
            except OSError:
                break
        rc = self.proc.poll()
        with self.lock:
            self.alive = False
            self.exit_code = rc if rc is not None else 0

    def _tap_semantic(self, chunk: bytes) -> None:
        s = chunk.decode("utf-8", errors="ignore")
        for pm in re.finditer(r"(?:localhost|127\.0\.0\.1|0\.0\.0\.0):(\d{2,5})", s):
            try:
                pnum = int(pm.group(1))
                if 80 <= pnum <= 65535 and pnum not in self.detected_ports:
                    self.detected_ports.append(pnum)
                    _PORT_CACHE["ts"] = 0.0
            except ValueError:
                pass
        m = OAUTH_RE.search(s)
        if m:
            self.oauth_url = m.group(0)
            self.attention = {
                "need_human": True,
                "kind": "oauth",
                "summary": f"Login URL ready: {self.oauth_url}",
                "updated_at": time.time(),
            }
            return
        tail = "\n".join(line for line in self.grid.visible_lines() if line.strip())[-400:]
        for pat in APPROVAL_PATTERNS:
            if pat.search(tail):
                last_ln = tail.splitlines()[-1] if tail else "Waiting for confirmation"
                self.attention = {
                    "need_human": True,
                    "kind": "approval",
                    "summary": last_ln[:140],
                    "updated_at": time.time(),
                }
                break

    def refresh_status(self) -> None:
        if self.alive:
            rc = self.proc.poll()
            if rc is not None:
                self.alive = False
                self.exit_code = rc

    def resize(self, rows: int, cols: int) -> None:
        with self.lock:
            self._set_winsize(rows, cols)
            self.grid.resize(rows, cols)
            if self.alive:
                try:
                    os.killpg(os.getpgid(self.pid), signal.SIGWINCH)
                except OSError:
                    pass

    def write_input(self, raw: bytes) -> None:
        with self.lock:
            self.refresh_status()
            if not self.alive:
                raise RuntimeError(f"PTY {self.pty_id} has already exited")
            if b"\r" in raw or b"\n" in raw:
                self.attention["need_human"] = False
            os.write(self.master_fd, raw)
            self.last_active_at = time.time()

    def kill(self) -> None:
        with self.lock:
            self.alive = False
            try:
                os.killpg(os.getpgid(self.pid), signal.SIGTERM)
            except OSError:
                try:
                    self.proc.terminate()
                except OSError:
                    pass
            try:
                os.close(self.master_fd)
            except OSError:
                pass

    def summary(self, host: str) -> dict:
        self.refresh_status()
        cwd = self.grid.cwd or self.initial_cwd
        return {
            "pty_id": self.pty_id,
            "node": host,
            "label": self.label,
            "command": self.command,
            "cwd": cwd,
            "title": self.grid.title,
            "is_agent": self.is_agent,
            "pid": self.pid,
            "alive": self.alive,
            "exit_code": self.exit_code,
            "rows": self.grid.rows,
            "cols": self.grid.cols,
            "alt_screen": self.grid.use_alt,
            "gen": self.grid.gen,
            "started_at": self.started_at,
            "last_active_at": self.last_active_at,
            "attention": self.attention,
            "oauth_url": self.oauth_url,
            "oauth_callback_port": None,
            "detected_ports": list(self.detected_ports),
        }


class PtyPool:
    def __init__(self, host_name: str) -> None:
        self.host_name = host_name
        self.lock = threading.Lock()
        self.sessions: dict[str, PtySession] = {}

    def open_or_attach(self, p: dict) -> dict:
        req_id = str(p.get("pty_id") or "").strip()
        label = str(p.get("label") or "").strip()
        cmd = str(p.get("command") or "").strip()
        cwd = str(p.get("cwd") or "").strip()
        rows = int(p.get("rows") or 28)
        cols = int(p.get("cols") or 100)
        is_agent = bool(p.get("is_agent"))
        env = p.get("env") if isinstance(p.get("env"), dict) else {}

        with self.lock:
            if req_id and req_id in self.sessions:
                existing = self.sessions[req_id]
                with existing.lock:
                    existing.refresh_status()
                    if existing.alive:
                        existing._set_winsize(rows, cols)
                        existing.grid.resize(rows, cols)
                        return {
                            "ok": True,
                            "reattached": True,
                            "session": existing.summary(self.host_name),
                            "screen": existing.grid.snapshot(0, 1500),
                        }
            pty_id = req_id or f"pty_{secrets.token_hex(4)}"
            sess = PtySession(pty_id, label or pty_id, cmd, cwd, rows, cols, is_agent, env)
            self.sessions[pty_id] = sess

        # Give shell prompt up to 40 ms to emit initial line for instant first frame
        time.sleep(0.035)
        with sess.lock:
            return {
                "ok": True,
                "reattached": False,
                "session": sess.summary(self.host_name),
                "screen": sess.grid.snapshot(0, 1500),
            }

    def list_all(self) -> list[dict]:
        with self.lock:
            items = list(self.sessions.values())
        out = []
        for s in items:
            with s.lock:
                out.append(s.summary(self.host_name))
        return out

    def get(self, pty_id: str) -> PtySession:
        with self.lock:
            s = self.sessions.get(pty_id)
        if not s:
            raise KeyError(f"Unknown remote PTY: {pty_id}")
        return s

    def kill(self, pty_id: str, remove: bool = True) -> dict:
        with self.lock:
            s = self.sessions.get(pty_id)
            if remove and pty_id in self.sessions:
                del self.sessions[pty_id]
        if s:
            s.kill()
        return {"ok": True, "pty_id": pty_id}


# ---------------------------------------------------------------------------
# Host Telemetry & Listening Dev Port Scanner
# ---------------------------------------------------------------------------

_PORT_CACHE = {"ts": 0.0, "ports": []}
_HTTP_PROBE_CACHE: dict[tuple[int, str], tuple[float, tuple[int, str] | None]] = {}
_TITLE_RE = re.compile(r"<title[^>]*>(.*?)</title>", re.IGNORECASE | re.DOTALL)


def _fast_http_get(port: int, path: str = "/") -> bytes | None:
    for host in ("127.0.0.1", "::1"):
        try:
            with socket.create_connection((host, port), timeout=0.065) as sk:
                sk.settimeout(0.075)
                req = (
                    f"GET {path} HTTP/1.0\r\n"
                    f"Host: localhost:{port}\r\n"
                    f"User-Agent: egfx-mesh/1.0\r\n"
                    f"Accept: text/html,application/json,*/*\r\n"
                    f"Connection: close\r\n\r\n"
                ).encode("ascii", errors="ignore")
                sk.sendall(req)
                buf = bytearray()
                deadline = time.time() + 0.085
                while len(buf) < 8192 and time.time() < deadline:
                    try:
                        chunk = sk.recv(2048)
                    except OSError:
                        break
                    if not chunk:
                        break
                    buf.extend(chunk)
                if buf.startswith((b"HTTP/1.", b"HTTP/2")):
                    return bytes(buf)
        except OSError:
            continue
    return None


def _probe_single_http_port(port: int, proc_name: str) -> tuple[int, str] | None:
    raw = _fast_http_get(port, "/")
    if not raw:
        return None
    txt = raw.decode("utf-8", errors="replace")
    sep = "\r\n\r\n" if "\r\n\r\n" in txt else ("\n\n" if "\n\n" in txt else None)
    head, body = txt.split(sep, 1) if sep else (txt, "")
    lines = head.splitlines()
    status = 200
    if lines:
        parts = lines[0].split()
        if len(parts) >= 2 and parts[1].isdigit():
            status = int(parts[1])
    hdrs: dict[str, str] = {}
    for ln in lines[1:]:
        if ":" in ln:
            k, v = ln.split(":", 1)
            hdrs[k.strip().lower()] = v.strip()

    if status in (301, 302, 303, 307, 308) and not _TITLE_RE.search(body):
        loc = hdrs.get("location", "")
        next_p = None
        if loc.startswith("/"):
            next_p = loc
        else:
            for pfx in (f"http://localhost:{port}", f"http://127.0.0.1:{port}"):
                if loc.startswith(pfx):
                    next_p = loc[len(pfx) :] or "/"
                    break
        if next_p:
            raw2 = _fast_http_get(port, next_p)
            if raw2:
                txt2 = raw2.decode("utf-8", errors="replace")
                sep2 = "\r\n\r\n" if "\r\n\r\n" in txt2 else ("\n\n" if "\n\n" in txt2 else None)
                head2, body2 = txt2.split(sep2, 1) if sep2 else (txt2, "")
                body = body2
                for ln in head2.splitlines()[1:]:
                    if ":" in ln:
                        k, v = ln.split(":", 1)
                        hdrs[k.strip().lower()] = v.strip()

    tm = _TITLE_RE.search(body)
    real_title = ""
    if tm:
        cand_t = " ".join(html_unescape(tm.group(1)).split()).strip()
        low_t = cand_t.lower()
        if cand_t and not (
            low_t.startswith(("400 ", "403 ", "404 ", "405 ", "500 ", "502 ", "503 "))
            or low_t in ("error", "error response", "not found", "forbidden", "bad request")
            or "plain http request was sent to https port" in low_t
        ):
            real_title = cand_t[:65] + "..." if len(cand_t) > 68 else cand_t
    is_json = "json" in hdrs.get("content-type", "").lower()
    if status >= 400 and status != 401 and not real_title and not (is_json and status in (403, 404, 405)):
        return None
    if real_title:
        return (status, real_title)
    if is_json:
        return (status, f"{proc_name} API" if proc_name else f"HTTP API :{port}")
    return (status, proc_name or f"Web :{port}")


def _verify_http_ports(cands: list[dict]) -> list[dict]:
    now = time.time()
    ttl = 20.0
    hits: dict[int, tuple[int, str] | None] = {}
    missing: list[tuple[int, str]] = []
    for c in cands[:24]:
        key = (c["port"], c["process"])
        cached = _HTTP_PROBE_CACHE.get(key)
        if cached and (now - cached[0]) < ttl:
            hits[c["port"]] = cached[1]
        else:
            missing.append(key)
    if missing:
        with ThreadPoolExecutor(max_workers=min(8, len(missing))) as pool:
            futs = {pool.submit(_probe_single_http_port, p, pr): (p, pr) for p, pr in missing}
            stamp = time.time()
            for fut, (p, pr) in futs.items():
                try:
                    res = fut.result(timeout=0.25)
                except Exception:
                    res = None
                _HTTP_PROBE_CACHE[(p, pr)] = (stamp, res)
                hits[p] = res
    out = []
    for c in cands[:24]:
        info = hits.get(c["port"])
        if info is not None:
            st_code, title = info
            item = dict(c)
            item["http_verified"] = True
            item["http_status"] = st_code
            item["title"] = title
            out.append(item)
    return out


def scan_listening_ports() -> list[dict]:
    now = time.time()
    if now - _PORT_CACHE["ts"] < 5.0:
        return _PORT_CACHE["ports"]

    self_pid = str(os.getpid())
    inode_proc: dict[str, str] = {}
    if sys.platform.startswith("linux"):
        for fd_dir in glob.glob("/proc/[0-9]*/fd"):
            pid_s = fd_dir.split("/")[2]
            if pid_s == self_pid:
                continue
            comm = ""
            try:
                for entry in os.listdir(fd_dir):
                    try:
                        target = os.readlink(f"{fd_dir}/{entry}")
                    except OSError:
                        continue
                    if target.startswith("socket:[") and target.endswith("]"):
                        ino = target[8:-1]
                        if not comm:
                            try:
                                comm = Path(f"/proc/{pid_s}/comm").read_text().strip()
                            except OSError:
                                comm = "proc"
                        inode_proc[ino] = comm
            except OSError:
                continue

        ignored = {22, 25, 53, 111, 445, 631, 5355, 5432, 6379, 22000}
        seen: dict[int, dict] = {}
        for net_file in ("/proc/net/tcp", "/proc/net/tcp6"):
            try:
                lines = Path(net_file).read_text().splitlines()[1:]
            except OSError:
                continue
            for ln in lines:
                cols = ln.split()
                if len(cols) < 10 or cols[3] != "0A":
                    continue
                local_addr = cols[1]
                if ":" not in local_addr:
                    continue
                ip_hex, port_hex = local_addr.rsplit(":", 1)
                try:
                    port = int(port_hex, 16)
                except ValueError:
                    continue
                if port <= 0 or port in ignored:
                    continue
                ino = cols[9]
                proc_name = inode_proc.get(ino, "")
                low_proc = proc_name.lower()
                if low_proc == "ssh" or low_proc.startswith(
                    ("egfx-mesh", "egfx-browser", "sshd", "postgres", "redis", "lzc-core")
                ):
                    continue
                if port >= 32768 and not proc_name:
                    continue
                bind = "127.0.0.1" if ip_hex in ("0100007F", "00000000000000000000000001000000") else "0.0.0.0"
                if port not in seen or (not seen[port]["process"] and proc_name):
                    seen[port] = {
                        "port": port,
                        "bind": bind,
                        "process": proc_name,
                        "url": f"http://localhost:{port}",
                    }
        cands = sorted(seen.values(), key=lambda x: x["port"])
        ports = _verify_http_ports(cands)
        _PORT_CACHE["ts"] = now
        _PORT_CACHE["ports"] = ports
        return ports

    _PORT_CACHE["ts"] = now
    _PORT_CACHE["ports"] = []
    return []


def collect_telemetry(host_name: str, ptys: list[dict]) -> dict:
    cores = os.cpu_count() or 1
    try:
        l1, l5, l15 = os.getloadavg()
    except OSError:
        l1 = l5 = l15 = 0.0
    cpu_pct = max(0.0, min(100.0, (l1 / max(1, cores)) * 100.0))

    mem_used_mb = 0
    mem_total_mb = 0
    if sys.platform.startswith("linux"):
        try:
            total_kb = avail_kb = 0
            for ln in Path("/proc/meminfo").read_text().splitlines():
                if ln.startswith("MemTotal:"):
                    total_kb = int(ln.split()[1])
                elif ln.startswith("MemAvailable:"):
                    avail_kb = int(ln.split()[1])
            mem_total_mb = total_kb // 1024
            mem_used_mb = max(0, total_kb - avail_kb) // 1024
        except Exception:
            pass

    disk_free_gb = disk_total_gb = 0.0
    try:
        st = os.statvfs("/")
        fr = st.f_frsize or st.f_bsize
        disk_total_gb = round((st.f_blocks * fr) / 1_073_741_824.0, 1)
        disk_free_gb = round((st.f_bavail * fr) / 1_073_741_824.0, 1)
    except OSError:
        pass

    os_name = "macos" if sys.platform == "darwin" else ("linux" if sys.platform.startswith("linux") else sys.platform)
    arch = platform.machine().lower()
    if arch == "arm64":
        arch = "aarch64"
    elif arch == "amd64":
        arch = "x86_64"

    agents = sum(1 for p in ptys if p.get("is_agent") and p.get("alive"))
    return {
        "node": host_name,
        "os": os_name,
        "arch": arch,
        "cores": cores,
        "cpu_pct": round(cpu_pct, 1),
        "load_1m": round(l1, 2),
        "load_5m": round(l5, 2),
        "load_15m": round(l15, 2),
        "mem_used_mb": mem_used_mb,
        "mem_total_mb": mem_total_mb,
        "mem_pct": round((mem_used_mb / mem_total_mb) * 100.0, 1) if mem_total_mb > 0 else 0.0,
        "disk_free_gb": disk_free_gb,
        "disk_total_gb": disk_total_gb,
        "pty_count": len(ptys),
        "agent_count": agents,
        "keep_alive_web_count": 0,
        "dev_ports": scan_listening_ports(),
        "sampled_at": time.time(),
    }


# ---------------------------------------------------------------------------
# Anti-TRAMP Zero-Freeze VFS & Persistent Session Vault
# ---------------------------------------------------------------------------


def vfs_read(raw_path: str, known_hash: str = "") -> dict:
    p = expand_path(raw_path)
    abs_s = str(p)
    if not p.exists():
        return {"ok": True, "exists": False, "path": abs_s, "hash": "", "size": 0, "mtime": 0.0}
    if p.is_dir():
        raise RuntimeError(f"Path is a directory, not a file: {abs_s}")
    st = p.stat()
    if st.st_size > MAX_VFS_BYTES:
        raise RuntimeError(f"File size exceeds 16 MiB live-edit limit: {abs_s}")
    data = p.read_bytes()
    h = blake2b_hex16(data)
    mtime = round(st.st_mtime, 3)
    mode = st.st_mode & 0o7777
    if known_hash and known_hash == h:
        return {
            "ok": True,
            "exists": True,
            "not_modified": True,
            "path": abs_s,
            "hash": h,
            "size": len(data),
            "mtime": mtime,
            "mode": mode,
        }
    try:
        txt = data.decode("utf-8")
        return {
            "ok": True,
            "exists": True,
            "not_modified": False,
            "path": abs_s,
            "hash": h,
            "size": len(data),
            "mtime": mtime,
            "mode": mode,
            "encoding": "utf-8",
            "text": txt,
        }
    except UnicodeDecodeError:
        return {
            "ok": True,
            "exists": True,
            "not_modified": False,
            "path": abs_s,
            "hash": h,
            "size": len(data),
            "mtime": mtime,
            "mode": mode,
            "encoding": "base64",
            "content_b64": base64.b64encode(data).decode("ascii"),
        }


def vfs_write_atomic(raw_path: str, payload: str, is_b64: bool, exp_hash: str | None, force: bool) -> dict:
    p = expand_path(raw_path)
    abs_s = str(p)
    old_mode = None
    if p.exists():
        old_mode = p.stat().st_mode & 0o7777
        if not force and exp_hash is not None:
            disk = p.read_bytes()
            dh = blake2b_hex16(disk)
            if not exp_hash.strip() or dh != exp_hash.strip():
                return {
                    "ok": False,
                    "conflict": True,
                    "path": abs_s,
                    "expected_hash": exp_hash,
                    "remote_hash": dh,
                    "remote_text": disk.decode("utf-8", errors="replace"),
                }
    data = base64.b64decode(payload) if is_b64 else payload.encode("utf-8")
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_name(f".{p.name}.msh_{secrets.token_hex(4)}")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, old_mode or 0o644)
    try:
        os.write(fd, data)
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(str(tmp), str(p))
    st = p.stat()
    return {
        "ok": True,
        "conflict": False,
        "path": abs_s,
        "hash": blake2b_hex16(data),
        "size": len(data),
        "mtime": round(st.st_mtime, 3),
        "mode": st.st_mode & 0o7777,
    }


def vfs_list_dir(raw_path: str) -> dict:
    p = expand_path(raw_path or "~")
    abs_s = str(p)
    entries = []
    for ent in os.scandir(p):
        try:
            is_sym = ent.is_symlink()
            is_dir = ent.is_dir(follow_symlinks=True)
            st = ent.stat(follow_symlinks=not is_sym)
            kind = "dir" if is_dir else ("symlink" if is_sym else "file")
            entries.append(
                {
                    "name": ent.name,
                    "kind": kind,
                    "size": st.st_size,
                    "mtime": round(st.st_mtime, 3),
                }
            )
        except OSError:
            continue
    entries.sort(key=lambda e: (0 if e["kind"] == "dir" else 1, e["name"]))
    return {"ok": True, "path": abs_s, "count": len(entries), "entries": entries}


def vfs_search(raw_root: str, query: str, glob_flt: str = "", limit: int = 100) -> dict:
    q = (query or "").strip()
    if not q:
        raise ValueError("Search query cannot be empty")
    root = expand_path(raw_root or "~")
    if not root.is_dir():
        raise RuntimeError(f"Search directory does not exist: {root}")
    cap = max(1, min(500, int(limit or 100)))

    try:
        cmd = [
            "rg",
            "--no-config",
            "--no-heading",
            "--with-filename",
            "--line-number",
            "--column",
            "--color=never",
            "--smart-case",
            "--max-columns=240",
            "--max-columns-preview",
        ]
        if glob_flt.strip():
            cmd.extend(["--glob", glob_flt.strip()])
        cmd.extend(["--", q, str(root)])
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
        if proc.returncode in (0, 1):
            hits = []
            for ln in proc.stdout.splitlines():
                parts = ln.split(":", 3)
                if len(parts) == 4:
                    f, l_s, c_s, txt = parts
                    try:
                        rel = os.path.relpath(f, str(root))
                    except ValueError:
                        rel = f
                    hits.append(
                        {
                            "path": f,
                            "rel_path": rel,
                            "line": int(l_s),
                            "col": int(c_s),
                            "text": txt.rstrip(),
                        }
                    )
                    if len(hits) >= cap:
                        break
            return {"ok": True, "engine": "ripgrep", "root": str(root), "query": q, "count": len(hits), "hits": hits}
    except (FileNotFoundError, subprocess.SubprocessError):
        pass

    q_low = q.lower()
    skip_dirs = {".git", ".jj", "node_modules", "target", "__pycache__", ".venv", "venv"}
    hits = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in skip_dirs]
        for fn in filenames:
            fp = Path(dirpath) / fn
            try:
                if fp.stat().st_size > 2 * 1024 * 1024:
                    continue
                txt = fp.read_text(encoding="utf-8")
            except (OSError, UnicodeDecodeError):
                continue
            for idx, line in enumerate(txt.splitlines(), 1):
                col_idx = line.lower().find(q_low)
                if col_idx >= 0:
                    hits.append(
                        {
                            "path": str(fp),
                            "rel_path": os.path.relpath(str(fp), str(root)),
                            "line": idx,
                            "col": col_idx + 1,
                            "text": line[:240].rstrip(),
                        }
                    )
                    if len(hits) >= cap:
                        return {"ok": True, "engine": "python-scan", "root": str(root), "query": q, "count": len(hits), "hits": hits}
    return {"ok": True, "engine": "python-scan", "root": str(root), "query": q, "count": len(hits), "hits": hits}


class PeerVault:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.lock = threading.Lock()
        self.data = {"sessions": {}, "cookies": {}, "storage": {}, "memory": [], "syscalls": {}}
        if path.is_file():
            try:
                self.data.update(json.loads(path.read_text()))
            except Exception:
                pass

    def _save(self) -> None:
        write_atomic_0600(self.path, self.data)

    def get_session(self, sid: str) -> dict:
        with self.lock:
            s = self.data["sessions"].get(sid) or {"tabs": [], "active_tab_id": ""}
            return {"ok": True, "session_id": sid, "tabs": s.get("tabs", []), "active_tab_id": s.get("active_tab_id", "")}

    def mirror_tabs(self, sid: str, tabs: list, active_id: str) -> dict:
        with self.lock:
            self.data["sessions"][sid] = {"tabs": tabs or [], "active_tab_id": active_id or ""}
            self._save()
            return {"ok": True, "count": len(tabs or [])}

    def sync_cookies(self, sid: str, direction: str, cookies: list) -> dict:
        with self.lock:
            if direction == "push":
                self.data["cookies"][sid] = cookies or []
                self._save()
            cur = self.data["cookies"].get(sid) or []
            return {"ok": True, "cookies": cur, "count": len(cur)}

    def sync_storage(self, sid: str, direction: str, origins: dict) -> dict:
        with self.lock:
            if direction == "push" and isinstance(origins, dict):
                self.data["storage"][sid] = origins
                self._save()
            cur = self.data["storage"].get(sid) or {}
            return {"ok": True, "origins": cur}


# ---------------------------------------------------------------------------
# Threaded NDJSON-RPC 2.0 Loopback Server
# ---------------------------------------------------------------------------


class ThreadedHttpServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def _render_md_preview_bytes(title: str, text: str) -> bytes:
    et = html.escape(title)
    eb = html.escape(text)
    doc = (
        "<!doctype html><html><head><meta charset='utf-8'>"
        f"<title>{et}</title>"
        "<style>:root{color-scheme:dark light;--bg:#11161d;--fg:#e6edf3;--card:#161b22;--bd:#30363d;--acc:#58a6ff}"
        "@media(prefers-color-scheme:light){:root{--bg:#ffffff;--fg:#1f2328;--card:#f6f8fa;--bd:#d0d7de;--acc:#0969da}}"
        "body{margin:0;padding:32px 24px;background:var(--bg);color:var(--fg);font:16px/1.7 sans-serif}"
        ".wrap{max-width:860px;margin:0 auto}"
        "pre{padding:16px;border-radius:10px;background:var(--card);border:1px solid var(--bd);"
        "overflow-x:auto;line-height:1.55;white-space:pre-wrap;word-break:break-word;font-family:ui-monospace,monospace}"
        "a{color:var(--acc);text-decoration:none}</style></head><body><div class='wrap'>"
        f"<div style='display:flex;justify-content:space-between;margin-bottom:16px'><strong>{et}</strong>"
        "<a href='?raw=1'>Raw Text</a></div>"
        f"<pre>{eb}</pre></div></body></html>"
    )
    return doc.encode("utf-8")


class StaticMountPool:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.mounts = {}  # token -> Path
        self.tokens_by_root = {}  # str(root_dir) -> token
        self._server = None
        self._port = 0

    def _ensure_server(self) -> int:
        with self.lock:
            if self._server is not None and self._port > 0:
                return self._port
            pool = self

            class Handler(http.server.BaseHTTPRequestHandler):
                def log_message(self, fmt: str, *args) -> None:
                    return

                def do_HEAD(self) -> None:
                    self._serve(head_only=True)

                def do_GET(self) -> None:
                    self._serve(head_only=False)

                def _send_bytes(self, code: int, ctype: str, body: bytes, extra_headers=None) -> None:
                    self.send_response(code)
                    self.send_header("Content-Type", ctype)
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Cache-Control", "no-cache")
                    if extra_headers:
                        for hk, hv in extra_headers.items():
                            self.send_header(hk, hv)
                    self.end_headers()
                    self.wfile.write(body)

                def _serve(self, head_only: bool) -> None:
                    parsed = urllib.parse.urlsplit(self.path)
                    raw_path = parsed.path or "/"
                    if not raw_path.startswith("/s/"):
                        self._send_bytes(404, "text/plain; charset=utf-8", b"" if head_only else b"Not Found")
                        return
                    rest = raw_path[3:]
                    if "/" in rest:
                        tok, rel_enc = rest.split("/", 1)
                    else:
                        tok, rel_enc = rest, ""
                    with pool.lock:
                        root_dir = pool.mounts.get(tok)
                    if root_dir is None:
                        self._send_bytes(404, "text/plain; charset=utf-8", b"" if head_only else b"Unknown mount token")
                        return
                    rel_clean = urllib.parse.unquote(rel_enc).lstrip("/")
                    if "\x00" in rel_clean:
                        self._send_bytes(403, "text/plain; charset=utf-8", b"" if head_only else b"Forbidden")
                        return
                    try:
                        root_real = root_dir.resolve()
                        cand = (root_real / rel_clean).resolve() if rel_clean else root_real
                    except OSError:
                        self._send_bytes(404, "text/plain; charset=utf-8", b"" if head_only else b"Not Found")
                        return
                    if cand != root_real and root_real not in cand.parents:
                        self._send_bytes(403, "text/plain; charset=utf-8", b"" if head_only else b"Forbidden")
                        return
                    if not cand.exists():
                        self._send_bytes(404, "text/plain; charset=utf-8", b"" if head_only else b"Not Found")
                        return
                    if cand.is_dir():
                        if not raw_path.endswith("/"):
                            loc = raw_path + "/" + (("?" + parsed.query) if parsed.query else "")
                            self.send_response(302)
                            self.send_header("Location", loc)
                            self.send_header("Content-Length", "0")
                            self.end_headers()
                            return
                        idx = cand / "index.html"
                        if idx.is_file():
                            cand = idx
                        else:
                            items = []
                            try:
                                for ent in sorted(cand.iterdir(), key=lambda p: (not p.is_dir(), p.name.lower())):
                                    nm = ent.name + ("/" if ent.is_dir() else "")
                                    href = urllib.parse.quote(ent.name) + ("/" if ent.is_dir() else "")
                                    items.append(f"<li><a href='{href}'>{html.escape(nm)}</a></li>")
                            except OSError:
                                pass
                            listing = (
                                "<!doctype html><html><head><meta charset='utf-8'>"
                                f"<title>Index of {html.escape(cand.name or '/')}</title></head>"
                                f"<body><h2>Index of {html.escape(str(cand))}</h2><ul>"
                                + "".join(items)
                                + "</ul></body></html>"
                            ).encode("utf-8")
                            self.send_response(200)
                            self.send_header("Content-Type", "text/html; charset=utf-8")
                            self.send_header("Content-Length", str(len(listing)))
                            self.end_headers()
                            if not head_only:
                                self.wfile.write(listing)
                            return

                    qparams = urllib.parse.parse_qs(parsed.query)
                    raw_mode = "1" in (qparams.get("raw") or [])
                    suf = cand.suffix.lower()
                    if suf in (".md", ".markdown", ".org") and not raw_mode:
                        try:
                            body = _render_md_preview_bytes(cand.name, cand.read_text(encoding="utf-8", errors="replace"))
                        except OSError:
                            self._send_bytes(500, "text/plain; charset=utf-8", b"" if head_only else b"Read error")
                            return
                        self.send_response(200)
                        self.send_header("Content-Type", "text/html; charset=utf-8")
                        self.send_header("Content-Length", str(len(body)))
                        self.send_header("Cache-Control", "no-cache")
                        self.end_headers()
                        if not head_only:
                            self.wfile.write(body)
                        return

                    ctype, _ = mimetypes.guess_type(str(cand))
                    if not ctype:
                        if suf in (".html", ".htm"):
                            ctype = "text/html; charset=utf-8"
                        elif suf == ".css":
                            ctype = "text/css; charset=utf-8"
                        elif suf in (".js", ".mjs"):
                            ctype = "application/javascript; charset=utf-8"
                        elif suf == ".svg":
                            ctype = "image/svg+xml"
                        elif suf == ".json":
                            ctype = "application/json; charset=utf-8"
                        elif suf == ".wasm":
                            ctype = "application/wasm"
                        else:
                            ctype = "text/plain; charset=utf-8" if raw_mode else "application/octet-stream"
                    try:
                        total = cand.stat().st_size
                        rng = self.headers.get("Range") or ""
                        start, end, status_code = 0, max(0, total - 1), 200
                        if rng.startswith("bytes=") and total > 0:
                            spec = rng[6:].split(",", 1)[0].strip()
                            if "-" in spec:
                                s_str, e_str = spec.split("-", 1)
                                if s_str:
                                    start = max(0, min(total - 1, int(s_str)))
                                    end = max(start, min(total - 1, int(e_str))) if e_str else total - 1
                                elif e_str:
                                    tail = max(1, int(e_str))
                                    start = max(0, total - tail)
                                    end = total - 1
                                status_code = 206
                        length = (end - start + 1) if total > 0 else 0
                        self.send_response(status_code)
                        self.send_header("Content-Type", ctype)
                        self.send_header("Accept-Ranges", "bytes")
                        self.send_header("Content-Length", str(length))
                        self.send_header("Cache-Control", "no-cache")
                        if status_code == 206:
                            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
                        self.end_headers()
                        if not head_only and length > 0:
                            with cand.open("rb") as fp:
                                fp.seek(start)
                                rem = length
                                while rem > 0:
                                    chunk = fp.read(min(65536, rem))
                                    if not chunk:
                                        break
                                    self.wfile.write(chunk)
                                    rem -= len(chunk)
                    except (OSError, ValueError):
                        return

            srv = ThreadedHttpServer(("127.0.0.1", 0), Handler)
            self._server = srv
            self._port = int(srv.server_address[1])
            t = threading.Thread(target=srv.serve_forever, name="peer-static-http", daemon=True)
            t.start()
            return self._port

    def mount(self, raw_path: str) -> dict:
        target = expand_path(raw_path).resolve()
        if not target.exists():
            raise FileNotFoundError(f"Remote file or directory does not exist: {raw_path}")
        port = self._ensure_server()
        is_dir = target.is_dir()
        if is_dir:
            root_dir = target
            if (target / "index.html").is_file():
                entry = "index.html"
            elif (target / "README.md").is_file():
                entry = "README.md"
            else:
                entry = ""
        else:
            root_dir = target.parent
            entry = target.name
        rkey = str(root_dir)
        with self.lock:
            tok = self.tokens_by_root.get(rkey)
            if not tok:
                tok = secrets.token_hex(12)
                self.tokens_by_root[rkey] = tok
                self.mounts[tok] = root_dir
        enc_entry = "/".join(urllib.parse.quote(seg) for seg in entry.split("/") if seg)
        url = f"http://127.0.0.1:{port}/s/{tok}/" + enc_entry
        return {
            "ok": True,
            "url": url,
            "port": port,
            "token": tok,
            "path": str(target),
            "name": target.name or str(target),
            "root_dir": str(root_dir),
            "entry": entry,
            "is_dir": is_dir,
        }


class ThreadedTcpServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True


class PeerDaemon:
    def __init__(self, token: str) -> None:
        self.token = token
        self.host_name = socket.gethostname()
        self.ptys = PtyPool(self.host_name)
        self.vault = PeerVault(store_dir() / "vault.json")
        self.static_mounts = StaticMountPool()

    def dispatch(self, method: str, p: dict) -> dict:
        if method == "broker.ping":
            return {"ok": True, "version": PEER_VERSION, "protocol_rev": PROTOCOL_REV, "ts": time.time()}
        if method == "mesh.telemetry":
            ptys = self.ptys.list_all()
            return {"ok": True, "node": collect_telemetry(self.host_name, ptys), "ptys": ptys}
        if method == "pty.open":
            return self.ptys.open_or_attach(p)
        if method == "pty.list":
            all_p = self.ptys.list_all()
            return {"ok": True, "count": len(all_p), "sessions": all_p}
        if method == "pty.input":
            s = self.ptys.get(str(p.get("pty_id") or ""))
            if "data_b64" in p and isinstance(p["data_b64"], str):
                raw = base64.b64decode(p["data_b64"])
            else:
                raw = str(p.get("data") or "").encode("utf-8")
            s.write_input(raw)
            return {"ok": True}
        if method == "pty.resize":
            s = self.ptys.get(str(p.get("pty_id") or ""))
            s.resize(int(p.get("rows") or 24), int(p.get("cols") or 80))
            return {"ok": True}
        if method == "pty.screen":
            s = self.ptys.get(str(p.get("pty_id") or ""))
            since = int(p.get("since_gen") or 0)
            sb = int(p.get("scrollback_lines") or 0)
            raw_sb_seq = p.get("since_scrollback_seq")
            since_sb = int(raw_sb_seq) if isinstance(raw_sb_seq, (int, float)) else None
            with s.lock:
                s.refresh_status()
                return {
                    "ok": True,
                    "pty_id": s.pty_id,
                    "alive": s.alive,
                    "oauth_url": s.oauth_url,
                    "attention": s.attention,
                    "detected_ports": list(s.detected_ports),
                    "screen": s.grid.snapshot(since, sb, since_sb),
                }
        if method == "pty.kill":
            return self.ptys.kill(str(p.get("pty_id") or ""), bool(p.get("remove", True)))
        if method == "static.mount":
            raw_p = str(p.get("path") or "").strip()
            if not raw_p:
                raise ValueError("static.mount requires non-empty path")
            return self.static_mounts.mount(raw_p)
        if method == "vfs.read":
            return vfs_read(str(p.get("path") or ""), str(p.get("known_hash") or ""))
        if method == "vfs.write_atomic":
            is_b64 = "content_b64" in p
            payload = str(p.get("content_b64" if is_b64 else "text") or "")
            exp = p.get("expected_hash") if isinstance(p.get("expected_hash"), str) else None
            return vfs_write_atomic(str(p.get("path") or ""), payload, is_b64, exp, bool(p.get("force")))
        if method in ("vfs.list_dir", "fs.list"):
            return vfs_list_dir(str(p.get("path") or "~"))
        if method == "fs.read_chunk":
            fp = expand_path(str(p.get("path") or ""))
            total = fp.stat().st_size
            off = max(0, int(p.get("offset") or 0))
            ln = max(1, min(1048576, int(p.get("length") or 262144)))
            with fp.open("rb") as f:
                f.seek(off)
                chunk = f.read(ln)
            return {
                "ok": True,
                "offset": off,
                "read": len(chunk),
                "total": total,
                "data_b64": base64.b64encode(chunk).decode("ascii"),
                "eof": (off + len(chunk) >= total) or len(chunk) == 0,
            }
        if method == "fs.write_chunk":
            fp = expand_path(str(p.get("path") or ""))
            if fp.is_dir():
                src_name = str(p.get("file_name") or "transfer.bin")
                fp = fp / Path(src_name).name
            fp.parent.mkdir(parents=True, exist_ok=True)
            off = max(0, int(p.get("offset") or 0))
            trunc = bool(p.get("truncate")) or off == 0
            raw = base64.b64decode(str(p.get("data_b64") or ""))
            mode_str = "wb" if trunc else "r+b"
            if not trunc and not fp.exists():
                mode_str = "wb"
            with fp.open(mode_str) as f:
                f.seek(off)
                f.write(raw)
                f.flush()
            out_res = {"ok": True, "path": str(fp), "written": len(raw), "offset": off}
            if p.get("finalize"):
                st = fp.stat()
                out_res["size"] = st.st_size
                if st.st_size <= 64 * 1024 * 1024:
                    out_res["hash"] = blake2b_hex16(fp.read_bytes())
            return out_res
        if method == "exec.once":
            cmd = str(p.get("command") or "").strip()
            if not cmd:
                raise ValueError("exec.once requires non-empty command")
            cwd_s = str(p.get("cwd") or "~")
            work_d = expand_path(cwd_s)
            if not work_d.is_dir():
                work_d = Path.home()
            t_sec = max(0.5, min(60.0, float(p.get("timeout_sec") or 12.0)))
            t0 = time.time()
            sh = os.environ.get("SHELL") or ("/bin/zsh" if os.path.exists("/bin/zsh") else "/bin/bash")
            try:
                pr = subprocess.run(
                    [sh, "-lc", cmd],
                    cwd=str(work_d),
                    capture_output=True,
                    text=True,
                    timeout=t_sec,
                )
                return {
                    "ok": pr.returncode == 0,
                    "node": self.host_name,
                    "exit_code": pr.returncode,
                    "duration_ms": round((time.time() - t0) * 1000.0, 1),
                    "stdout": pr.stdout[:32768],
                    "stderr": pr.stderr[:16384],
                }
            except subprocess.TimeoutExpired as te:
                return {
                    "ok": False,
                    "node": self.host_name,
                    "exit_code": -1,
                    "duration_ms": round((time.time() - t0) * 1000.0, 1),
                    "stdout": (te.stdout or "")[:16384] if isinstance(te.stdout, str) else "",
                    "stderr": f"Command timed out after {t_sec}s",
                }
        if method == "vfs.stat_batch":
            items = []
            for rp in p.get("paths") or []:
                fp = expand_path(str(rp))
                if fp.exists():
                    st = fp.stat()
                    h = blake2b_hex16(fp.read_bytes()) if fp.is_file() and st.st_size <= MAX_VFS_BYTES else ""
                    items.append({"path": str(fp), "exists": True, "is_dir": fp.is_dir(), "size": st.st_size, "mtime": round(st.st_mtime, 3), "hash": h})
                else:
                    items.append({"path": str(fp), "exists": False})
            return {"ok": True, "items": items}
        if method == "vfs.search":
            return vfs_search(str(p.get("root") or "."), str(p.get("query") or ""), str(p.get("glob") or ""), int(p.get("limit") or 100))
        if method == "vfs.git_status":
            root = str(expand_path(str(p.get("root") or ".")))
            git_env = dict(os.environ, GIT_OPTIONAL_LOCKS="0")
            pr = subprocess.run(
                ["git", "--no-pager", "-c", "color.ui=false", "-C", root, "status", "--porcelain=v1", "-b"],
                env=git_env,
                capture_output=True,
                text=True,
                timeout=6,
            )
            return {"ok": pr.returncode == 0, "root": root, "raw": pr.stdout}
        if method == "session.get":
            return self.vault.get_session(str(p.get("session_id") or "default"))
        if method == "session.mirror_tabs":
            return self.vault.mirror_tabs(str(p.get("session_id") or "default"), p.get("tabs") or [], str(p.get("active_tab_id") or ""))
        if method == "cookies.sync":
            return self.vault.sync_cookies(str(p.get("session_id") or "default"), str(p.get("direction") or "pull"), p.get("cookies") or [])
        if method == "storage.sync":
            return self.vault.sync_storage(str(p.get("session_id") or "default"), str(p.get("direction") or "pull"), p.get("origins") or {})
        if method == "proc.ps":
            return {"ok": True, "host": self.host_name, "processes": []}
        if method in ("watch.list", "watch.events", "syscall.list", "memory.search"):
            return {"ok": True, "count": 0, "watchers": [], "events": [], "syscalls": [], "hits": []}
        if method in ("memory.ingest", "syscall.save_raw", "syscall.remove", "watch.remove"):
            return {"ok": True}
        raise KeyError(f"Unsupported remote peer RPC method: {method}")


def make_handler(daemon: PeerDaemon):
    class RpcHandler(socketserver.StreamRequestHandler):
        def handle(self) -> None:
            authed = False
            while True:
                line = self.rfile.readline()
                if not line:
                    break
                s = line.decode("utf-8", errors="replace").strip()
                if not s:
                    continue
                try:
                    msg = json.loads(s)
                except ValueError:
                    continue
                req_id = msg.get("id")
                method = str(msg.get("method") or "")
                params = msg.get("params") if isinstance(msg.get("params"), dict) else {}
                if method == "client.hello":
                    if params.get("token") == daemon.token:
                        authed = True
                        resp = {
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "result": {
                                "ok": True,
                                "version": PEER_VERSION,
                                "protocol_rev": PROTOCOL_REV,
                                "host": daemon.host_name,
                            },
                        }
                    else:
                        resp = {
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "error": {"code": -32001, "message": "Invalid peer broker token"},
                        }
                elif not authed:
                    resp = {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "error": {"code": -32001, "message": "client.hello authentication required"},
                    }
                else:
                    try:
                        res = daemon.dispatch(method, params)
                        resp = {"jsonrpc": "2.0", "id": req_id, "result": res}
                    except Exception as exc:
                        resp = {
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "error": {"code": -32000, "message": str(exc)},
                        }
                if req_id is not None:
                    out = (json.dumps(resp, ensure_ascii=False) + "\n").encode("utf-8")
                    try:
                        self.wfile.write(out)
                        self.wfile.flush()
                    except OSError:
                        break

    return RpcHandler


def ping_broker(info: dict) -> bool:
    if info.get("version") != PEER_VERSION:
        return False
    addr = str(info.get("address") or "")
    tok = str(info.get("token") or "")
    if ":" not in addr or not tok:
        return False
    host, port_s = addr.rsplit(":", 1)
    try:
        with socket.create_connection((host, int(port_s)), timeout=0.6) as sock:
            sock.settimeout(0.8)
            batch = (
                json.dumps({"jsonrpc": "2.0", "id": 1, "method": "client.hello", "params": {"token": tok}})
                + "\n"
                + json.dumps({"jsonrpc": "2.0", "id": 2, "method": "broker.ping", "params": {}})
                + "\n"
            ).encode("utf-8")
            sock.sendall(batch)
            f = sock.makefile("r", encoding="utf-8")
            for _ in range(2):
                ln = f.readline()
                if not ln:
                    return False
                obj = json.loads(ln)
                if obj.get("id") == 2:
                    return bool(obj.get("result", {}).get("ok"))
    except Exception:
        return False
    return False


def run_daemon() -> None:
    bfile = runtime_dir() / "peer_broker.json"
    tok = secrets.token_hex(32)
    daemon = PeerDaemon(tok)
    srv = ThreadedTcpServer(("127.0.0.1", 0), make_handler(daemon))
    port = srv.server_address[1]
    info = {
        "pid": os.getpid(),
        "version": PEER_VERSION,
        "protocol_rev": PROTOCOL_REV,
        "transport": "tcp",
        "address": f"127.0.0.1:{port}",
        "token": tok,
        "started_at": time.time(),
    }
    write_atomic_0600(bfile, info)

    def _cleanup(*_a) -> None:
        try:
            if bfile.is_file():
                bfile.unlink()
        except OSError:
            pass
        os._exit(0)

    signal.signal(signal.SIGTERM, _cleanup)
    signal.signal(signal.SIGINT, _cleanup)
    srv.serve_forever()


def ensure_running(remote_session: str) -> dict:
    bfile = runtime_dir() / "peer_broker.json"
    info = None
    if bfile.is_file():
        try:
            cand = json.loads(bfile.read_text())
            if ping_broker(cand):
                info = cand
            else:
                old_pid = int(cand.get("pid") or 0)
                if old_pid > 1:
                    try:
                        os.kill(old_pid, signal.SIGTERM)
                        time.sleep(0.08)
                    except OSError:
                        pass
        except Exception:
            pass

    if info is None:
        subprocess.Popen(
            [sys.executable, str(Path(__file__).resolve()), "--daemon"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            close_fds=True,
        )
        deadline = time.time() + 3.0
        while time.time() < deadline:
            time.sleep(0.05)
            if bfile.is_file():
                try:
                    cand = json.loads(bfile.read_text())
                    if ping_broker(cand):
                        info = cand
                        break
                except Exception:
                    pass

    if info is None:
        raise RuntimeError("Failed to bootstrap remote peer_agent.py daemon")

    vault = PeerVault(store_dir() / "vault.json")
    sess = vault.get_session(remote_session or "default")
    cks = vault.sync_cookies(remote_session or "default", "pull", [])
    stg = vault.sync_storage(remote_session or "default", "pull", {})
    return {
        "ok": True,
        "hostname": socket.gethostname(),
        "has_broker": True,
        "has_worker": False,
        "peer_kind": "python-stdlib",
        "broker_transport": info["transport"],
        "broker_address": info["address"],
        "broker_token": info["token"],
        "tabs": sess.get("tabs") or [],
        "cookie_vault": cks.get("cookies") or [],
        "storage_vault": stg.get("origins") or {},
        "dev_ports": scan_listening_ports(),
        "custom_hosts": [],
    }


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--daemon", action="store_true")
    ap.add_argument("--ensure", action="store_true")
    ap.add_argument("--session", default="default")
    args = ap.parse_args()
    if args.daemon:
        run_daemon()
    else:
        print(json.dumps(ensure_running(args.session), ensure_ascii=False))


if __name__ == "__main__":
    main()
