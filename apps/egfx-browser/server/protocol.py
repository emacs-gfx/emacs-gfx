"""NDJSON-RPC 2.0 wire framing, runtime discovery, auth, and event ring buffer."""

from __future__ import annotations

import collections
import errno
import hashlib
import json
import os
import secrets
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

SERVER_VERSION = "2.1.0"
BROKER_PROTOCOL_REV = 13
FALLBACK_ENGINE = "python-fallback"
FALLBACK_BASE_CAPABILITIES: tuple[str, ...] = ("sessions", "tabs", "remote")
RUST_KERNEL_ONLY_RPC_PREFIXES: tuple[str, ...] = (
    "proc.",
    "memory.",
    "watch.",
    "syscall.",
    "eye.",
    "show.",
    "pty.",
    "vfs.",
    "inbox.",
    "route.",
    "telemetry.",
    "node.",
    "vault.",
    "sync.",
)
RUST_KERNEL_INSTALL_HINT = (
    "Install the prebuilt Rust kernel via `M-x egfx-install-native RET egfx-mesh` "
    "(or `M-x egfx-install-update`), or build `packages/egfx-mesh/kernel`."
)

_DEFAULT_MANIFEST_PATH = Path(__file__).resolve().parent.parent / "assets" / "manifest.json"
_DEFAULT_FINGERPRINT_FILES = (
    "assets/manifest.json",
    "assets/egfx-clip-engine.js",
    "assets/egfx-io-bus.js",
    "assets/egfx-caret-engine.js",
    "assets/egfx-autofill.js",
)


def load_asset_manifest(app_root: Path | None = None) -> dict[str, Any]:
    """Load single-source JS asset metadata from `assets/manifest.json`."""
    candidates = []
    if app_root is not None:
        candidates.append(app_root / "assets" / "manifest.json")
    candidates.append(_DEFAULT_MANIFEST_PATH)
    for cand in candidates:
        if cand.is_file():
            try:
                data = json.loads(cand.read_text(encoding="utf-8"))
                if isinstance(data, dict):
                    return data
            except Exception:
                continue
    return {"schema": 1, "fingerprint_files": list(_DEFAULT_FINGERPRINT_FILES), "scripts": {}}

ERR_AUTH = -32000
ERR_BLOCKED = -32001
ERR_CONFLICT = -32002
ERR_NOT_FOUND = -32004
ERR_TIMEOUT = -32005
ERR_METHOD_NOT_FOUND = -32601
ERR_USAGE = -32602
ERR_INTERNAL = -32603


def fallback_capabilities(worker_available: bool = False) -> list[str]:
    """Return advertised capability list for the Python fallback broker."""
    caps = list(FALLBACK_BASE_CAPABILITIES)
    if worker_available:
        caps.append("headless-host")
    return caps


def native_cache_dirs() -> list[Path]:
    """Return candidate prebuilt native cache roots matching `egfx-native-cache-dir`."""
    dirs: list[Path] = []
    xdg = os.environ.get("XDG_CACHE_HOME", "").strip()
    if xdg:
        dirs.append(Path(xdg).expanduser() / "emacs-gfx" / "native")
    for env_key in ("HOME", "USERPROFILE"):
        raw = os.environ.get(env_key, "").strip()
        if raw:
            p = Path(raw).expanduser() / ".cache" / "emacs-gfx" / "native"
            if p not in dirs:
                dirs.append(p)
    home_p = Path.home() / ".cache" / "emacs-gfx" / "native"
    if home_p not in dirs:
        dirs.append(home_p)
    return dirs


class RpcFail(Exception):
    """Structured JSON-RPC error aligned with rex-ctl / pi-skill contracts."""

    def __init__(
        self,
        code: int,
        message: str,
        error_tag: str = "external",
        *,
        hint: str | None = None,
        need: str | None = None,
        extra: dict[str, Any] | None = None,
    ) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.error_tag = error_tag
        self.hint = hint
        self.need = need
        self.extra = extra or {}

    def to_rpc_error(self) -> dict[str, Any]:
        data: dict[str, Any] = {"error": self.error_tag, **self.extra}
        if self.need:
            data["need"] = self.need
        if self.hint:
            data["hint"] = self.hint
        return {"code": self.code, "message": self.message, "data": data}


def resolve_runtime_dir(explicit: str | None = None) -> Path:
    """Return secure per-user runtime directory for broker socket & metadata."""
    raw = explicit or os.environ.get("EGFX_BROWSER_RUNTIME_DIR")
    if raw:
        p = Path(raw).expanduser()
    elif sys.platform == "win32":
        base = os.environ.get("LOCALAPPDATA") or tempfile.gettempdir()
        p = Path(base) / "egfx-browser"
    else:
        xdg = os.environ.get("XDG_RUNTIME_DIR")
        if xdg and os.path.isdir(xdg):
            p = Path(xdg) / "egfx-browser"
        else:
            p = Path.home() / ".cache" / "egfx-browser"
        # Unix domain sockets have ~104-byte path ceiling on macOS; fall back
        # to /tmp/egfx-browser-<uid> if home/XDG path would overflow sun_path.
        sock_candidate = str(p / "broker.sock")
        if len(sock_candidate.encode("utf-8")) >= 96:
            p = Path(tempfile.gettempdir()) / f"egfx-browser-{os.getuid()}"
    p.mkdir(parents=True, exist_ok=True)
    if sys.platform != "win32":
        try:
            os.chmod(p, 0o700)
        except OSError:
            pass
    return p


def resolve_default_store_dir(explicit: str | None = None) -> Path:
    """Return default profile directory housing `browser.sqlite`."""
    raw = explicit or os.environ.get("EGFX_BROWSER_STORE_DIR")
    if raw:
        return Path(raw).expanduser().resolve()
    return (Path.home() / ".emacs.d" / "egfx-browser" / "profile").resolve()


def pid_alive(pid: int) -> bool:
    """Return True if local OS process PID exists."""
    if not isinstance(pid, int) or pid <= 0:
        return False
    if sys.platform == "win32":
        try:
            import ctypes

            PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
            STILL_ACTIVE = 259
            kernel32 = ctypes.windll.kernel32  # type: ignore[attr-defined]
            handle = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
            if not handle:
                return False
            code = ctypes.c_ulong(0)
            ok = kernel32.GetExitCodeProcess(handle, ctypes.byref(code))
            kernel32.CloseHandle(handle)
            return bool(ok and code.value == STILL_ACTIVE)
        except Exception:
            return False
    try:
        os.kill(pid, 0)
        return True
    except OSError as exc:
        return exc.errno == errno.EPERM


def write_broker_info(runtime_dir: Path, info: dict[str, Any]) -> Path:
    """Atomically write `broker.json` with 0600 permissions."""
    target = runtime_dir / "broker.json"
    tmp = runtime_dir / f".broker.json.tmp.{os.getpid()}"
    payload = json.dumps(info, ensure_ascii=False, indent=2) + "\n"
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, payload.encode("utf-8"))
    finally:
        os.close(fd)
    if sys.platform != "win32":
        try:
            os.chmod(tmp, 0o600)
        except OSError:
            pass
    os.replace(str(tmp), str(target))
    return target


def read_broker_info(runtime_dir: Path) -> dict[str, Any] | None:
    """Read `broker.json` if present and backed by a live broker PID."""
    target = runtime_dir / "broker.json"
    if not target.is_file():
        return None
    try:
        data = json.loads(target.read_text(encoding="utf-8"))
    except Exception:
        return None
    pid = data.get("pid")
    if not isinstance(pid, int) or not pid_alive(pid):
        return None
    return data


def server_code_fingerprint(app_root: Path) -> str:
    """Return a deterministic short SHA-256 digest across `assets/manifest.json`."""
    manifest = load_asset_manifest(app_root)
    rel_files = manifest.get("fingerprint_files")
    if not isinstance(rel_files, list) or not rel_files:
        rel_files = list(_DEFAULT_FINGERPRINT_FILES)
    h = hashlib.sha256()
    for rel in rel_files:
        rel_s = str(rel)
        p = app_root / rel_s
        h.update(rel_s.encode("utf-8"))
        h.update(b"\0")
        try:
            h.update(p.read_bytes())
        except OSError:
            h.update(b"<missing>")
        h.update(b"\0")
    return h.hexdigest()[:16]


def broker_is_stale(info: dict[str, Any], app_root: Path) -> bool:
    """Return True if running broker INFO predates current protocol or binaries."""
    try:
        rev = int(info.get("protocol_rev") or 0)
    except (TypeError, ValueError):
        rev = 0
    if rev < BROKER_PROTOCOL_REV:
        return True
    fp = info.get("code_fingerprint")
    if not isinstance(fp, str) or not fp:
        return True
    if fp != server_code_fingerprint(app_root):
        return True
    started = float(info.get("started_at") or 0.0)
    if started > 0:
        host_exe = "egfx-browser-host.exe" if sys.platform == "win32" else "egfx-browser-host"
        host_bin = app_root / "native" / host_exe
        try:
            if host_bin.is_file() and host_bin.stat().st_mtime > started + 0.5:
                return True
        except OSError:
            pass
    return False


def has_local_desktop_gui(
    app_root: Path, env: dict[str, str] | None = None
) -> bool:
    """Return True when running on a local graphical desktop with `egfx-browser-host`."""
    e = os.environ if env is None else env
    if e.get("SSH_CONNECTION") or e.get("SSH_CLIENT") or e.get("SSH_TTY"):
        return False
    exe = "egfx-browser-host.exe" if sys.platform == "win32" else "egfx-browser-host"
    candidates = [
        app_root / "native" / exe,
        app_root / "native" / "build" / exe,
        *(d / "egfx-browser-host" / "2" / exe for d in native_cache_dirs()),
        *(d / "egfx-browser" / "2" / exe for d in native_cache_dirs()),
    ]
    env_bin = e.get("EGFX_BROWSER_HOST_BIN")
    if env_bin:
        candidates.insert(0, Path(env_bin).expanduser())
    if not any(c.is_file() and os.access(str(c), os.X_OK) for c in candidates):
        return False
    if sys.platform in ("darwin", "win32"):
        return True
    return bool(e.get("DISPLAY") or e.get("WAYLAND_DISPLAY"))


def generate_token() -> str:
    return secrets.token_hex(32)


def gen_id(prefix: str) -> str:
    return f"{prefix}_{secrets.token_hex(8)}"


def encode_frame(obj: dict[str, Any]) -> bytes:
    return (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode(
        "utf-8"
    )


def decode_frame(line: bytes | str) -> dict[str, Any]:
    text = line.decode("utf-8", errors="replace") if isinstance(line, bytes) else line
    data = json.loads(text.strip())
    if not isinstance(data, dict):
        raise ValueError("JSON-RPC frame must be an object")
    return data


class EventRingBuffer:
    """Monotonic sequence ring buffer supporting `since_seq` catch-up."""

    def __init__(self, capacity: int = 1024) -> None:
        self.capacity = max(16, capacity)
        self.seq = 0
        self._buf: collections.deque[dict[str, Any]] = collections.deque(
            maxlen=self.capacity
        )

    def publish(self, topic: str, data: dict[str, Any]) -> dict[str, Any]:
        self.seq += 1
        ev = {
            "seq": self.seq,
            "topic": topic,
            "ts": round(time.time(), 4),
            "data": data,
        }
        self._buf.append(ev)
        return ev

    def replay_since(self, since_seq: int) -> tuple[bool, list[dict[str, Any]]]:
        """Return `(gap_detected, events_after_since_seq)`."""
        if since_seq <= 0 or not self._buf:
            return (False, list(self._buf) if since_seq == 0 else [])
        oldest = self._buf[0]["seq"]
        gap = since_seq < (oldest - 1)
        items = [e for e in self._buf if e["seq"] > since_seq]
        return (gap, items)
