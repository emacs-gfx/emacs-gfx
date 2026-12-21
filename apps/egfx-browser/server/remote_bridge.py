"""Multi-path P2P UDP + SSH remote gateway, smart split-tunneling, and session bridge.

Decouples local 120 FPS native `WKWebView` / `WebKitGTK` / `WebView2` rendering
from remote network egress and remote `egfx-browserd` sessions:

  1. Multi-path racing & P2P UDP hole-punching (`ManagedRemoteGateway`):
     Bootstraps an ephemeral user-space P2P peer agent over a single fast SSH
     handshake, races encrypted UDP hole-punching across Tailnet (`100.64.0.0/10`),
     LAN (RFC1918), and RFC 5389 STUN Server-Reflexive (`srflx`) candidates,
     and falls back seamlessly to an auto-healing `ssh -N -D` tunnel when UDP
     is blocked or `python3` is unavailable on the remote host.
  2. Constant local endpoints & roam-safe auto-healing:
     Keeps `127.0.0.1:<socks_port>` and `127.0.0.1:<rpc_port>` permanently
     bound across Wi-Fi switches, laptop sleep/wake, IP roaming, and P2P <-> SSH
     failover so open WebViews and RPC links never break.
  3. Smart Split-Tunneling (`egress_mode`: `"split"` vs `"full"`):
     Routes remote loopback, RFC1918/Tailnet IPs, single-label intranet hosts,
     private TLDs, and remote `/etc/hosts` custom domains through the remote
     tunnel while sending public CDN and web traffic directly out locally.
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import secrets
import shutil
import signal
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Callable

from .p2p_transport import (
    MuxStream,
    PacketCipher,
    UdpMuxSession,
    create_bound_udp_socket,
    gather_udp_candidates,
    open_local_direct_connection,
    should_route_via_remote,
    to_thread_compat,
)
from .protocol import (
    ERR_INTERNAL,
    ERR_NOT_FOUND,
    ERR_TIMEOUT,
    ERR_USAGE,
    RpcFail,
    decode_frame,
    encode_frame,
    gen_id,
    pid_alive,
)

_P2P_SOURCE_PATH = Path(__file__).with_name("p2p_transport.py")

_REMOTE_BOOTSTRAP_DRIVER = r"""
import glob, json, os, re, shutil, subprocess, sys, time
from pathlib import Path

cfg = json.loads(os.environ.get("EGFX_REMOTE_PROBE_CFG", "{}"))
hostname = os.uname().nodename if hasattr(os, "uname") else "remote"

candidates = []
if cfg.get("remote_dir"):
    candidates.append(Path(cfg["remote_dir"]).expanduser())
env_dir = os.environ.get("EGFX_BROWSER_REMOTE_DIR")
if env_dir:
    candidates.append(Path(env_dir).expanduser())
which_ctl = shutil.which("egfx-browser-ctl")
if which_ctl:
    candidates.append(Path(which_ctl).resolve().parent.parent)
home = Path.home()
candidates.append(home / "src" / "emacs-gfx" / "apps" / "egfx-browser")
for p in sorted(glob.glob(str(home / ".emacs.d" / "elpa" / "egfx-browser*")), reverse=True):
    candidates.append(Path(p))
candidates.append(home / ".emacs.d" / "straight" / "repos" / "egfx-browser")

app_root = None
ctl_bin = None
for c in candidates:
    cb = c / "bin" / "egfx-browser-ctl"
    if cb.is_file():
        app_root = c
        ctl_bin = cb
        break

has_broker = False
has_worker = bool(
    app_root
    and (
        (app_root / "native" / "egfx-browser-host").is_file()
        or (app_root / "native" / "egfx-browser-host.exe").is_file()
        or (app_root / "native" / "build" / "egfx-browser-host").is_file()
    )
)
broker_transport = "unix"
broker_address = ""
broker_token = ""
rsid = cfg.get("remote_session") or "default"
tabs = []
cookies_by_tab = {}
cookie_vault = []
storage_vault = {}

if ctl_bin:
    base_cmd = [sys.executable, str(ctl_bin)]
    if cfg.get("remote_runtime_dir"):
        base_cmd += ["--runtime-dir", str(Path(cfg["remote_runtime_dir"]).expanduser())]
    if cfg.get("remote_store_dir"):
        base_cmd += ["--store-dir", str(Path(cfg["remote_store_dir"]).expanduser())]

    def run_json(*extra, timeout=8.0):
        p = subprocess.run([*base_cmd, "--session", rsid, "--json", *extra],
                           capture_output=True, text=True, timeout=timeout)
        raw = p.stdout.strip()
        return p.returncode, (json.loads(raw) if raw else {})

    try:
        rc, chk = run_json("check", timeout=8.0)
    except Exception:
        rc, chk = 1, {}
    if rc == 0 and chk.get("ok"):
        addr = chk.get("address") or ""
        rdir = Path(addr).parent if addr and not addr.startswith("127.") else (
            Path(cfg["remote_runtime_dir"]).expanduser()
            if cfg.get("remote_runtime_dir")
            else (home / ".cache" / "egfx-browser")
        )
        binfo = {}
        bf = rdir / "broker.json"
        if bf.is_file():
            try:
                binfo = json.loads(bf.read_text(encoding="utf-8"))
            except Exception:
                binfo = {}
        has_broker = bool(binfo.get("address") and binfo.get("token"))
        broker_transport = binfo.get("transport") or "unix"
        broker_address = binfo.get("address") or addr
        broker_token = binfo.get("token") or ""
        if cfg.get("fetch_snapshot", True):
            try:
                _, tabs_res = run_json("tabs", timeout=5.0)
                tabs = tabs_res.get("tabs") or []
            except Exception:
                tabs = []
            raw_sid = rsid.replace(":", "-").strip()
            safe_sid = re.sub(r"[^A-Za-z0-9_-]+", "-", raw_sid).strip("-_")
            if not safe_sid or not safe_sid[0].isalnum():
                safe_sid = f"h-{safe_sid}" if safe_sid else "ssh"
            safe_sid = safe_sid[:48]
            ck_file = rdir / f"cookies-{safe_sid}.json"
            if ck_file.is_file():
                try:
                    raw_cks = json.loads(ck_file.read_text(encoding="utf-8"))
                    if isinstance(raw_cks, list):
                        now_ts = time.time()
                        cookie_vault = [
                            ck for ck in raw_cks
                            if isinstance(ck, dict)
                            and ck.get("name")
                            and not (0.0 < float(ck.get("expires") or 0.0) <= now_ts)
                        ]
                except Exception:
                    cookie_vault = []
            st_file = rdir / f"storage-{safe_sid}.json"
            if st_file.is_file():
                try:
                    raw_st = json.loads(st_file.read_text(encoding="utf-8"))
                    if isinstance(raw_st, dict):
                        storage_vault = raw_st
                except Exception:
                    storage_vault = {}

p2p_info = {}
p2p_src = cfg.get("p2p_source") or ""
if p2p_src and cfg.get("spawn_p2p", True):
    cache_dir = home / ".cache" / "egfx-browser"
    cache_dir.mkdir(parents=True, exist_ok=True)
    agent_file = cache_dir / f".p2p_agent_{os.getuid()}.py"
    fd = os.open(str(agent_file), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, p2p_src.encode("utf-8"))
    finally:
        os.close(fd)
    agent_env = dict(os.environ)
    agent_env["EGFX_P2P_AGENT_CFG"] = json.dumps({
        "psk": cfg["psk"],
        "session_tag": cfg["session_tag"],
        "enable_stun": bool(cfg.get("enable_stun", True)),
        "idle_timeout": float(cfg.get("idle_timeout", 75.0)),
        "client_candidates": cfg.get("client_candidates") or [],
        "broker_transport": broker_transport if has_broker else "",
        "broker_address": broker_address if has_broker else "",
    })
    ap = subprocess.run(
        [sys.executable, str(agent_file), "--remote-agent"],
        env=agent_env,
        capture_output=True,
        text=True,
        timeout=5.0,
    )
    if ap.returncode == 0 and ap.stdout.strip():
        try:
            p2p_info = json.loads(ap.stdout.strip().splitlines()[-1])
        except Exception:
            p2p_info = {}

print(json.dumps({
    "ok": True,
    "has_python": True,
    "has_broker": has_broker,
    "has_worker": has_worker,
    "remote_hostname": hostname,
    "remote_app_root": str(app_root) if app_root else "",
    "remote_session_id": rsid,
    "broker_transport": broker_transport,
    "broker_address": broker_address,
    "broker_token": broker_token,
    "tabs": tabs,
    "cookies_by_tab": cookies_by_tab,
    "cookie_vault": cookie_vault,
    "storage_vault": storage_vault,
    "p2p": p2p_info,
}))
"""


def sanitize_remote_slug(host: str, ssh_port: int | None = None) -> str:
    """Turn an SSH host specification into a profile-safe `[A-Za-z0-9_-]+` slug."""
    raw = host.strip()
    if ssh_port and ssh_port != 22:
        raw = f"{raw}-{ssh_port}"
    slug = re.sub(r"[^A-Za-z0-9_-]+", "-", raw).strip("-_")
    if not slug or not slug[0].isalnum():
        slug = f"h-{slug}" if slug else "ssh"
    return slug[:48]


def hermetic_ssh_base_args(*, for_tunnel: bool, connect_timeout: int) -> list[str]:
    """Return OpenSSH flags isolated from ambient `~/.ssh/config` side effects."""
    base = [
        "-T",
        "-x",
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=accept-new",
        "-o",
        "PermitLocalCommand=no",
        "-o",
        "ForwardAgent=no",
        "-o",
        "ControlMaster=no",
        "-o",
        "ControlPath=none",
        "-o",
        "ControlPersist=no",
        "-o",
        f"ConnectTimeout={int(connect_timeout)}",
    ]
    if for_tunnel:
        return [
            "-N",
            *base,
            "-o",
            "ExitOnForwardFailure=yes",
            "-o",
            "ServerAliveInterval=12",
            "-o",
            "ServerAliveCountMax=2",
        ]
    return [*base, "-o", "ClearAllForwardings=yes"]


def _allocate_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _socks5_handshake_ok(port: int, timeout: float = 0.6) -> bool:
    """Verify local SOCKS5 gateway listener is live and responsive."""
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=timeout) as s:
            s.settimeout(timeout)
            s.sendall(b"\x05\x01\x00")
            reply = s.recv(2)
            return reply == b"\x05\x00"
    except OSError:
        return False


def _remotes_path(runtime_dir: Path) -> Path:
    return runtime_dir / "remotes.json"


def _write_remotes_atomic(runtime_dir: Path, remotes: dict[str, dict[str, Any]]) -> None:
    runtime_dir.mkdir(parents=True, exist_ok=True)
    target = _remotes_path(runtime_dir)
    tmp = runtime_dir / f".remotes.json.tmp.{os.getpid()}"
    payload = json.dumps({"version": 2, "remotes": remotes}, ensure_ascii=False, indent=2) + "\n"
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


def load_live_remotes(runtime_dir: Path) -> dict[str, dict[str, Any]]:
    """Load active remote gateways, pruning dead daemon/tunnel PIDs automatically."""
    target = _remotes_path(runtime_dir)
    if not target.is_file():
        return {}
    try:
        data = json.loads(target.read_text(encoding="utf-8"))
    except Exception:
        return {}
    raw = data.get("remotes") if isinstance(data, dict) else None
    if not isinstance(raw, dict):
        return {}
    live: dict[str, dict[str, Any]] = {}
    dirty = False
    my_pid = os.getpid()
    for slug, item in raw.items():
        if not isinstance(item, dict):
            dirty = True
            continue
        gpid = int(item.get("gateway_pid") or item.get("ssh_pid") or 0)
        sport = int(item.get("socks_port") or 0)
        # Avoid blocking self-probe when `egfx_browserd` itself owns the gateway
        ok_sock = True if gpid == my_pid else _socks5_handshake_ok(sport, 0.35)
        if gpid > 0 and sport > 0 and pid_alive(gpid) and ok_sock:
            live[slug] = item
        else:
            dirty = True
    if dirty:
        try:
            _write_remotes_atomic(runtime_dir, live)
        except OSError:
            pass
    return live


def save_remote_entry(runtime_dir: Path, slug: str, entry: dict[str, Any]) -> None:
    """Persist or update a single remote entry in `remotes.json`."""
    remotes = load_live_remotes(runtime_dir)
    remotes[slug] = entry
    _write_remotes_atomic(runtime_dir, remotes)


def remove_remote_entry(runtime_dir: Path, slug: str) -> None:
    """Remove `slug` from `remotes.json`."""
    remotes = load_live_remotes(runtime_dir)
    if slug in remotes:
        remotes.pop(slug, None)
        _write_remotes_atomic(runtime_dir, remotes)


def public_remote_view(entry: dict[str, Any]) -> dict[str, Any]:
    """Strip secret remote broker token/PSK before returning status to clients/CLI."""
    hidden = {"remote_token", "p2p_psk"}
    return {k: v for k, v in entry.items() if k not in hidden}


def effective_proxy_for(
    runtime_dir: Path,
    *,
    session_id: str | None = None,
    profile: str | None = None,
) -> str | None:
    """Return active `socks5h://127.0.0.1:<port>` proxy if session/profile is remote."""
    if not session_id and not profile:
        return None
    remotes = load_live_remotes(runtime_dir)
    for item in remotes.values():
        if profile and item.get("profile") == profile:
            return str(item.get("proxy") or "") or None
        if session_id and item.get("session_id") == session_id:
            return str(item.get("proxy") or "") or None
    return None


def _terminate_pid(pid: int) -> None:
    if pid <= 0 or pid == os.getpid() or not pid_alive(pid):
        return
    try:
        if sys.platform == "win32":
            subprocess.run(
                ["taskkill", "/PID", str(pid), "/T", "/F"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=3.0,
            )
            return
        os.kill(pid, signal.SIGTERM)
    except OSError:
        return
    deadline = time.time() + 1.0
    while time.time() < deadline and pid_alive(pid):
        time.sleep(0.04)
    if pid_alive(pid):
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass


def _sh_single_quote(s: str) -> str:
    return "'" + s.replace("'", "'\"'\"'") + "'"


def resolve_ssh_host_candidates(host: str, ssh_port: int | None = None) -> list[str]:
    """Return ordered `[host, <host>-direct, <host>-ts, ...]` aliases defined in `~/.ssh/config`."""
    base = host.strip()
    if not base or "@" in base or ssh_port:
        return [base]
    cfg_path = Path.home() / ".ssh" / "config"
    if not cfg_path.is_file():
        return [base]
    defined: set[str] = set()
    try:
        for raw_ln in cfg_path.read_text(encoding="utf-8", errors="replace").splitlines():
            ln = raw_ln.split("#", 1)[0].strip()
            if ln.lower().startswith("host "):
                for tok in ln.split()[1:]:
                    if "*" not in tok and "?" not in tok:
                        defined.add(tok)
    except OSError:
        return [base]
    out = [base]
    for suffix in ("-direct", "-ts", "-wan", "-public"):
        cand = f"{base}{suffix}"
        if cand in defined and cand not in out:
            out.append(cand)
    return out


def probe_remote_host(
    host: str,
    *,
    ssh_port: int | None = None,
    remote_session: str = "default",
    remote_dir: str | None = None,
    remote_runtime_dir: str | None = None,
    remote_store_dir: str | None = None,
    spawn_p2p: bool = False,
    psk_hex: str = "",
    session_tag: int = 0,
    client_candidates: list[dict[str, Any]] | None = None,
    enable_stun: bool = True,
    fetch_snapshot: bool = True,
    timeout: float = 16.0,
) -> dict[str, Any]:
    """Probe SSH connectivity (with automatic `<host>-direct` failover) and bootstrap P2P agent."""
    ssh_bin = shutil.which("ssh")
    if not ssh_bin:
        raise RpcFail(ERR_NOT_FOUND, "本机未找到 ssh 客户端", "notfound")

    p2p_src = ""
    if spawn_p2p and _P2P_SOURCE_PATH.is_file():
        p2p_src = _P2P_SOURCE_PATH.read_text(encoding="utf-8")

    payload_json = json.dumps(
        {
            "remote_session": remote_session,
            "remote_dir": remote_dir or "",
            "remote_runtime_dir": remote_runtime_dir or "",
            "remote_store_dir": remote_store_dir or "",
            "spawn_p2p": bool(spawn_p2p and p2p_src),
            "p2p_source": p2p_src,
            "psk": psk_hex,
            "session_tag": session_tag,
            "client_candidates": client_candidates or [],
            "enable_stun": enable_stun,
            "fetch_snapshot": fetch_snapshot,
        },
        ensure_ascii=False,
    )
    stdin_bundle = (
        f"import os\nos.environ['EGFX_REMOTE_PROBE_CFG'] = {payload_json!r}\n"
        + _REMOTE_BOOTSTRAP_DRIVER
    )
    remote_sh = (
        "for py in python3 /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do "
        'if command -v "$py" >/dev/null 2>&1; then exec "$py" -; fi; '
        "done; "
        "cat >/dev/null; "
        'printf \'{"ok":true,"has_python":false,"has_broker":false,"remote_hostname":"%s"}\\n\' '
        '"$(hostname 2>/dev/null || uname -n 2>/dev/null || echo remote)"'
    )

    if host.strip().startswith("-"):
        raise RpcFail(ERR_USAGE, f"非法 SSH 目标主机名: {host!r}", "usage")
    ssh_candidates = resolve_ssh_host_candidates(host, ssh_port)
    last_err: Exception | None = None
    last_detail = ""

    for idx, cand_host in enumerate(ssh_candidates):
        if cand_host.strip().startswith("-"):
            continue
        has_more = idx + 1 < len(ssh_candidates)
        conn_to = 4 if has_more else 8
        proc_to = min(timeout, 6.5) if has_more else timeout
        cmd = [ssh_bin, *hermetic_ssh_base_args(for_tunnel=False, connect_timeout=conn_to)]
        if ssh_port:
            cmd += ["-p", str(ssh_port)]
        cmd += [cand_host, remote_sh]
        try:
            proc = subprocess.run(
                cmd,
                input=stdin_bundle,
                capture_output=True,
                text=True,
                timeout=proc_to,
            )
        except subprocess.TimeoutExpired as exc:
            last_err = exc
            last_detail = f"连接 {cand_host} 超时 ({proc_to}s)"
            continue

        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip().splitlines()
            last_detail = err[-1] if err else f"exit code {proc.returncode}"
            continue

        lines = [ln.strip() for ln in (proc.stdout or "").splitlines() if ln.strip().startswith("{")]
        parsed: dict[str, Any] = {"ok": True, "has_python": False, "has_broker": False, "remote_hostname": host}
        if lines:
            try:
                parsed = json.loads(lines[-1])
            except Exception:
                pass
        parsed["effective_ssh_host"] = cand_host
        return parsed

    if last_err is not None and not last_detail:
        raise RpcFail(
            ERR_TIMEOUT,
            f"SSH 连接远端主机 {host!r} 超时 ({timeout}s)",
            "timeout",
            hint=f"请先在终端验证 `ssh {host}` 可正常免密登录",
        ) from last_err
    raise RpcFail(
        ERR_INTERNAL,
        f"无法通过 SSH 连接 {host!r} (已尝试 {', '.join(ssh_candidates)}): {last_detail}",
        "external",
        hint=f"检查主机名、网络或 SSH 密钥（`ssh {ssh_candidates[-1]}`）",
    )


def call_forwarded_remote_broker(
    rpc_port: int,
    token: str,
    remote_session_id: str,
    method: str,
    params: dict[str, Any] | None = None,
    timeout: float = 6.0,
) -> Any:
    """Issue an authenticated NDJSON-RPC call over local `127.0.0.1:<rpc_port>`."""
    with socket.create_connection(("127.0.0.1", rpc_port), timeout=timeout) as s:
        s.settimeout(timeout)
        rf = s.makefile("rb")
        s.sendall(
            encode_frame(
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "client.hello",
                    "params": {
                        "token": token,
                        "client_id": gen_id("rbridge"),
                        "label": f"remote-bridge-{os.getpid()}",
                        "kind": "cli",
                        "pid": os.getpid(),
                        "session_id": remote_session_id,
                        "remote_control": False,
                    },
                }
            )
        )
        hello_line = rf.readline()
        if not hello_line:
            raise RpcFail(ERR_INTERNAL, "远端 broker 转发通道未返回握手响应", "external")
        hello_msg = decode_frame(hello_line)
        if hello_msg.get("error"):
            raise RpcFail(ERR_INTERNAL, f"远端 broker 握手失败: {hello_msg['error']}", "auth")

        s.sendall(
            encode_frame(
                {
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": method,
                    "params": params or {},
                }
            )
        )
        while True:
            line = rf.readline()
            if not line:
                raise RpcFail(ERR_INTERNAL, "远端 broker 转发连接中断", "external")
            msg = decode_frame(line)
            if msg.get("id") == 2:
                if msg.get("error"):
                    err = msg["error"]
                    raise RpcFail(
                        int(err.get("code", ERR_INTERNAL)),
                        str(err.get("message", "remote RPC error")),
                        "external",
                    )
                return msg.get("result")


def fetch_remote_tabs_and_cookies_via_tunnel(
    entry: dict[str, Any],
) -> tuple[list[dict[str, Any]], dict[str, list[Any]]]:
    """Pull latest remote tabs & cookie vault directly over `127.0.0.1:<rpc_port>`."""
    rpc_port = int(entry.get("rpc_port") or 0)
    tok = str(entry.get("remote_token") or "")
    rsid = str(entry.get("remote_session_id") or "default")
    if not entry.get("has_remote_broker") or rpc_port <= 0 or not tok:
        return [], {}
    res = call_forwarded_remote_broker(
        rpc_port, tok, rsid, "tab.list", {"session_id": rsid}, timeout=4.5
    )
    tabs = res.get("tabs") if isinstance(res, dict) else []
    tabs = tabs if isinstance(tabs, list) else []
    cookies_by_tab: dict[str, list[Any]] = {}
    try:
        ck_res = call_forwarded_remote_broker(
            rpc_port,
            tok,
            rsid,
            "cookies.sync",
            {"session_id": rsid, "direction": "pull"},
            timeout=3.5,
        )
        if isinstance(ck_res, dict) and isinstance(ck_res.get("cookies"), list) and ck_res["cookies"]:
            cookies_by_tab["__vault__"] = ck_res["cookies"]
    except Exception:
        pass
    return tabs, cookies_by_tab


# ---------------------------------------------------------------------------
# Persistent Roam-Safe Multi-Path Local Gateway (`ManagedRemoteGateway`)
# ---------------------------------------------------------------------------


class ManagedRemoteGateway:
    """Persistent local SOCKS5 + RPC gateway backed by P2P UDP or auto-healing SSH."""

    def __init__(
        self,
        runtime_dir: Path,
        host: str,
        *,
        ssh_port: int | None = None,
        local_session_id: str | None = None,
        remote_session: str = "default",
        remote_dir: str | None = None,
        remote_runtime_dir: str | None = None,
        remote_store_dir: str | None = None,
        egress_mode: str = "split",
        transport_pref: str = "auto",
        on_state_change: Callable[[dict[str, Any]], None] | None = None,
        on_ports_change: Callable[[dict[str, Any], list[dict[str, Any]]], None] | None = None,
    ) -> None:
        self.runtime_dir = runtime_dir
        self.host = host.strip()
        self.ssh_port = ssh_port
        self.slug = sanitize_remote_slug(self.host, ssh_port)
        self.session_id = local_session_id or f"remote:{self.slug}"
        self.profile = f"remote-{self.slug}"
        self.remote_session_id = remote_session
        self.remote_dir = remote_dir
        self.remote_runtime_dir = remote_runtime_dir
        self.remote_store_dir = remote_store_dir
        self.egress_mode = egress_mode if egress_mode in ("split", "full") else "split"
        self.transport_pref = (
            transport_pref if transport_pref in ("auto", "p2p", "ssh") else "auto"
        )
        self.on_state_change = on_state_change
        self.on_ports_change = on_ports_change

        self.remote_hostname = self.host
        self.effective_ssh_host = self.host
        self.has_remote_broker = False
        self.has_remote_worker = False
        self.remote_broker_transport = "unix"
        self.remote_broker_addr = ""
        self.remote_token = ""

        self.socks_server: asyncio.AbstractServer | None = None
        self.rpc_server: asyncio.AbstractServer | None = None
        self.socks_port = 0
        self.rpc_port = 0

        # Active upstream state (P2P UDP Mux OR fallback SSH subprocess)
        self.mux: UdpMuxSession | None = None
        self._ssh_proc: subprocess.Popen[bytes] | None = None
        self._ssh_up_socks_port = 0
        self._ssh_up_rpc_port = 0
        self.transport_mode = "connecting"
        self.link_state = "connecting"
        self.rtt_ms = 0.0

        self.dev_ports: list[dict[str, Any]] = []
        self._known_port_nums: set[int] = set()
        self._ports_seeded = False
        self.custom_hosts: set[str] = set()
        self.initial_storage_vault: dict[str, Any] = {}
        self.initial_probe_fetched = False
        self.remote_conns = 0
        self.direct_conns = 0
        self.started_at = round(time.time(), 3)

        self._ready_event = asyncio.Event()
        self._heal_event = asyncio.Event()
        self._watchdog_task: asyncio.Task[None] | None = None
        self.closed = False

    async def start(
        self, *, allow_offline: bool = False
    ) -> tuple[dict[str, Any], list[dict[str, Any]], dict[str, list[Any]]]:
        """Bind permanent local SOCKS5/RPC listeners and establish initial P2P or SSH link."""
        self.socks_server = await asyncio.start_server(
            self._handle_socks5_client, host="127.0.0.1", port=0
        )
        self.socks_port = int(self.socks_server.sockets[0].getsockname()[1])

        self.rpc_server = await asyncio.start_server(
            self._handle_rpc_forward_client, host="127.0.0.1", port=0
        )
        self.rpc_port = int(self.rpc_server.sockets[0].getsockname()[1])

        try:
            tabs, cks = await self._establish_upstream(initial=True)
        except Exception:
            if not allow_offline:
                for srv in (self.socks_server, self.rpc_server):
                    if srv is not None:
                        srv.close()
                raise
            self._teardown_upstream()
            self.transport_mode = "offline"
            self.link_state = "offline"
            self.rtt_ms = 0.0
            self._ready_event.clear()
            tabs, cks = [], {}

        self._watchdog_task = asyncio.create_task(self._watchdog_loop())
        entry = self.to_entry()
        save_remote_entry(self.runtime_dir, self.slug, entry)
        return entry, tabs, cks

    def set_egress_mode(self, mode: str) -> dict[str, Any]:
        """Switch live between `'split'` (smart split-tunneling) and `'full'` (global remote egress)."""
        if mode not in ("split", "full"):
            raise RpcFail(ERR_USAGE, f"非法分流模式 {mode!r}（仅支持 split 或 full）", "usage")
        self.egress_mode = mode
        entry = self.to_entry()
        save_remote_entry(self.runtime_dir, self.slug, entry)
        if self.on_state_change:
            self.on_state_change(entry)
        return entry

    async def refresh_ports(self) -> list[dict[str, Any]]:
        """Actively refresh remote listening dev ports over P2P PING or quick SSH scan."""
        if self.mux and not self.mux.closed and self.mux.peer_addr:
            now_us = int(time.monotonic() * 1_000_000)
            from .p2p_transport import FT_PING

            self.mux._send_frame(FT_PING, struct.pack("!Q", now_us))
            await asyncio.sleep(0.08)
            return list(self.dev_ports)
        # Fallback over SSH when running in pure SSH mode
        try:
            probe = await to_thread_compat(
                probe_remote_host,
                self.host,
                ssh_port=self.ssh_port,
                remote_session=self.remote_session_id,
                spawn_p2p=True,
                psk_hex=secrets.token_hex(32),
                session_tag=1,
                enable_stun=False,
                fetch_snapshot=False,
                timeout=6.0,
            )
            p2p_info = probe.get("p2p") or {}
            if isinstance(p2p_info.get("dev_ports"), list):
                self._on_ports_updated(p2p_info["dev_ports"])
        except Exception:
            pass
        return list(self.dev_ports)

    async def open_broker_stream(
        self, timeout: float = 6.0
    ) -> tuple[asyncio.StreamReader, asyncio.StreamWriter] | MuxStream:
        """Open a direct stream to the remote `egfx-browserd` for `RemotePeerSessionLink`."""
        if not self._ready_event.is_set():
            if self.link_state == "offline":
                raise ConnectionError("Remote upstream is offline")
            await asyncio.wait_for(self._ready_event.wait(), timeout=timeout)
        if not self.has_remote_broker:
            raise RpcFail(ERR_NOT_FOUND, "远端主机未运行 egfx-browserd", "notfound")
        if self.mux and not self.mux.closed and self.mux.peer_addr:
            return await self.mux.open_broker_stream(timeout=timeout)
        if self._ssh_up_rpc_port > 0:
            return await asyncio.wait_for(
                asyncio.open_connection("127.0.0.1", self._ssh_up_rpc_port),
                timeout=timeout,
            )
        raise ConnectionError("No remote broker upstream active")

    async def open_remote_tcp(
        self, target_host: str, target_port: int, timeout: float = 8.0
    ) -> tuple[asyncio.StreamReader, asyncio.StreamWriter] | MuxStream:
        """Open an outbound TCP connection on the remote machine via P2P UDP or SSH SOCKS5."""
        if not self._ready_event.is_set():
            if self.link_state == "offline":
                raise ConnectionError("Remote upstream is offline")
            await asyncio.wait_for(self._ready_event.wait(), timeout=min(4.5, timeout))
        norm_host = "127.0.0.1" if target_host.lower() == "localhost" else target_host
        if self.mux and not self.mux.closed and self.mux.peer_addr:
            return await self.mux.open_tcp_stream(norm_host, target_port, timeout=timeout)
        if self._ssh_up_socks_port <= 0:
            raise ConnectionError("Remote upstream tunnel is offline")
        r, w = await asyncio.wait_for(
            asyncio.open_connection("127.0.0.1", self._ssh_up_socks_port),
            timeout=timeout,
        )
        w.write(b"\x05\x01\x00")
        await w.drain()
        if await asyncio.wait_for(r.readexactly(2), timeout=3.0) != b"\x05\x00":
            w.close()
            raise ConnectionError("Upstream SSH SOCKS5 greeting failed")
        hbytes = norm_host.encode("idna")
        w.write(
            b"\x05\x01\x00\x03"
            + bytes([len(hbytes)])
            + hbytes
            + struct.pack("!H", target_port)
        )
        await w.drain()
        hdr = await asyncio.wait_for(r.readexactly(4), timeout=timeout)
        if hdr[1] != 0x00:
            w.close()
            raise ConnectionRefusedError(f"Remote SOCKS5 connect error {hdr[1]}")
        atyp = hdr[3]
        if atyp == 1:
            await r.readexactly(6)
        elif atyp == 4:
            await r.readexactly(18)
        elif atyp == 3:
            dlen = (await r.readexactly(1))[0]
            await r.readexactly(dlen + 2)
        return r, w

    def to_entry(self) -> dict[str, Any]:
        if self.mux and not self.mux.closed:
            self.rtt_ms = round(self.mux.srtt_ms, 1)
        has_rpc = bool(self.has_remote_broker and self.rpc_port > 0)
        return {
            "host": self.host,
            "slug": self.slug,
            "ssh_port": self.ssh_port,
            "gateway_pid": os.getpid(),
            "ssh_pid": (self._ssh_proc.pid if self._ssh_proc and self._ssh_proc.poll() is None else os.getpid()),
            "socks_port": self.socks_port,
            "proxy": f"socks5h://127.0.0.1:{self.socks_port}",
            "session_id": self.session_id,
            "profile": self.profile,
            "remote_hostname": self.remote_hostname,
            "has_remote_broker": has_rpc,
            "has_remote_worker": bool(has_rpc and self.has_remote_worker),
            "rpc_port": self.rpc_port if has_rpc else None,
            "remote_token": self.remote_token if has_rpc else "",
            "remote_session_id": self.remote_session_id,
            "transport": self.transport_mode,
            "link_state": self.link_state,
            "rtt_ms": round(self.rtt_ms, 1),
            "egress_mode": self.egress_mode,
            "roam_count": self.mux.roam_count if self.mux else 0,
            "remote_conns": self.remote_conns,
            "direct_conns": self.direct_conns,
            "dev_ports": list(self.dev_ports),
            "custom_hosts": sorted(self.custom_hosts),
            "started_at": self.started_at,
        }

    async def stop(self) -> dict[str, Any]:
        self.closed = True
        snap = public_remote_view(self.to_entry())
        if self._watchdog_task and not self._watchdog_task.done():
            self._watchdog_task.cancel()
        self._teardown_upstream()
        for srv in (self.socks_server, self.rpc_server):
            if srv is not None:
                srv.close()
                try:
                    await asyncio.wait_for(srv.wait_closed(), timeout=0.4)
                except Exception:
                    pass
        remove_remote_entry(self.runtime_dir, self.slug)
        return snap

    # ------------------------------------------------------------------
    # Upstream Establishment (P2P UDP Race -> SSH Fallback) & Auto-Heal
    # ------------------------------------------------------------------

    def _teardown_upstream(self) -> None:
        if self.mux is not None:
            try:
                self.mux.close(send_bye=True)
            except Exception:
                pass
            self.mux = None
        if self._ssh_proc is not None:
            _terminate_pid(self._ssh_proc.pid)
            self._ssh_proc = None
        self._ssh_up_socks_port = 0
        self._ssh_up_rpc_port = 0

    def _on_ports_updated(self, ports: list[dict[str, Any]]) -> None:
        cur_nums = {
            int(x.get("port") or 0)
            for x in ports
            if isinstance(x, dict) and int(x.get("port") or 0) > 0
        }
        added = (
            [
                x
                for x in ports
                if isinstance(x, dict)
                and int(x.get("port") or 0) > 0
                and int(x.get("port") or 0) not in self._known_port_nums
            ]
            if self._ports_seeded
            else []
        )
        self._known_port_nums = cur_nums
        self._ports_seeded = True
        if ports != self.dev_ports:
            self.dev_ports = ports
            entry = self.to_entry()
            save_remote_entry(self.runtime_dir, self.slug, entry)
            if self.on_state_change:
                self.on_state_change(entry)
            if added and self.on_ports_change:
                self.on_ports_change(entry, added)

    def _trigger_heal(self) -> None:
        if not self.closed:
            self._heal_event.set()

    async def _establish_upstream(
        self, *, initial: bool = False
    ) -> tuple[list[dict[str, Any]], dict[str, list[Any]]]:
        self._teardown_upstream()
        loop = asyncio.get_running_loop()
        want_p2p = self.transport_pref in ("auto", "p2p")

        local_udp_sock: socket.socket | None = None
        local_cands: list[dict[str, Any]] = []
        psk_hex = secrets.token_hex(32)
        session_tag = secrets.randbits(31) | 1

        if want_p2p:
            local_udp_sock = create_bound_udp_socket("0.0.0.0", 0)
            local_cands = await to_thread_compat(
                gather_udp_candidates, local_udp_sock, enable_stun=True, stun_timeout=0.95
            )
        client_nat = "unknown"
        for lc in local_cands:
            if lc.get("kind") == "stun-p2p" and lc.get("nat_type"):
                client_nat = str(lc["nat_type"])
                break

        try:
            probe = await to_thread_compat(
                probe_remote_host,
                self.host,
                ssh_port=self.ssh_port,
                remote_session=self.remote_session_id,
                remote_dir=self.remote_dir,
                remote_runtime_dir=self.remote_runtime_dir,
                remote_store_dir=self.remote_store_dir,
                spawn_p2p=want_p2p,
                psk_hex=psk_hex,
                session_tag=session_tag,
                client_candidates=local_cands,
                enable_stun=True,
                fetch_snapshot=initial,
            )
        except Exception:
            if local_udp_sock is not None:
                local_udp_sock.close()
            raise

        self.effective_ssh_host = str(probe.get("effective_ssh_host") or self.host)
        self.remote_hostname = str(probe.get("remote_hostname") or self.host)
        self.has_remote_broker = bool(probe.get("has_broker"))
        self.has_remote_worker = bool(probe.get("has_worker"))
        self.remote_broker_transport = str(probe.get("broker_transport") or "unix")
        self.remote_broker_addr = str(probe.get("broker_address") or "")
        self.remote_token = str(probe.get("broker_token") or "") if self.has_remote_broker else ""

        p2p_info = probe.get("p2p") if isinstance(probe.get("p2p"), dict) else {}
        remote_nat = str(p2p_info.get("nat_type") or "unknown")
        if isinstance(p2p_info.get("dev_ports"), list):
            self.dev_ports = p2p_info["dev_ports"]
            self._known_port_nums = {
                int(x.get("port") or 0)
                for x in self.dev_ports
                if isinstance(x, dict) and int(x.get("port") or 0) > 0
            }
            self._ports_seeded = True
        if isinstance(p2p_info.get("custom_hosts"), list):
            self.custom_hosts = {str(h).lower() for h in p2p_info["custom_hosts"] if h}

        tabs = probe.get("tabs") if isinstance(probe.get("tabs"), list) else []
        cks: dict[str, list[Any]] = (
            dict(probe["cookies_by_tab"])
            if isinstance(probe.get("cookies_by_tab"), dict)
            else {}
        )
        if isinstance(probe.get("cookie_vault"), list) and probe["cookie_vault"]:
            cks["__vault__"] = probe["cookie_vault"]
        if isinstance(probe.get("storage_vault"), dict):
            self.initial_storage_vault = probe["storage_vault"]
        if initial and self.has_remote_broker:
            self.initial_probe_fetched = True

        # 1. Try P2P UDP Hole-Punching across [tailnet, lan, srflx + Birthday-Paradox Symmetric<->Cone]
        remote_cands = p2p_info.get("candidates") if isinstance(p2p_info.get("candidates"), list) else []
        if want_p2p and local_udp_sock is not None and remote_cands:
            cipher = PacketCipher(psk_hex, session_tag, is_client=True)
            mux = UdpMuxSession(
                loop,
                local_udp_sock,
                cipher,
                is_client=True,
                on_ports_update=self._on_ports_updated,
                on_dead=self._trigger_heal,
            )
            await mux.start()
            punched = await mux.hole_punch(
                remote_cands,
                timeout=2.5,
                client_nat=client_nat,
                remote_nat=remote_nat,
            )
            if punched is not None:
                path_kind, rtt_ms = punched
                self.mux = mux
                self.transport_mode = path_kind
                self.rtt_ms = rtt_ms
                self.link_state = "connected"
                self._ready_event.set()
                return tabs, cks
            mux.close(send_bye=False)
            local_udp_sock = None
        elif local_udp_sock is not None:
            local_udp_sock.close()

        if self.transport_pref == "p2p":
            raise RpcFail(
                ERR_INTERNAL,
                f"无法与 {self.host} 建立 UDP P2P 打洞连接（UDP 被防火墙或对称 NAT 阻断）",
                "external",
                hint="改用默认 --transport auto 允许自动回退到自愈 SSH 隧道",
            )

        # 2. Seamless Fallback: Managed Auto-Healing SSH Tunnel (`ssh -N -D [-L]`)
        await self._start_ssh_upstream()
        self.transport_mode = "ssh"
        self.link_state = "connected"
        self._ready_event.set()
        return tabs, cks

    async def _start_ssh_upstream(self) -> None:
        ssh_bin = shutil.which("ssh")
        if not ssh_bin:
            raise RpcFail(ERR_NOT_FOUND, "本机未找到 ssh 客户端", "notfound")
        up_socks = _allocate_free_port()
        up_rpc = _allocate_free_port() if (self.has_remote_broker and self.remote_broker_addr) else 0
        while up_rpc and up_rpc == up_socks:
            up_rpc = _allocate_free_port()

        log_dir = self.runtime_dir / "tunnels"
        log_dir.mkdir(parents=True, exist_ok=True)
        err_log = log_dir / f"ssh-{self.slug}.log"
        err_fd = os.open(str(err_log), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)

        if self.effective_ssh_host.strip().startswith("-"):
            raise RpcFail(ERR_USAGE, f"非法 SSH 目标主机名: {self.effective_ssh_host!r}", "usage")
        ssh_cmd = [
            ssh_bin,
            *hermetic_ssh_base_args(for_tunnel=True, connect_timeout=8),
        ]
        if self.ssh_port:
            ssh_cmd += ["-p", str(self.ssh_port)]
        ssh_cmd += ["-D", f"127.0.0.1:{up_socks}"]
        if up_rpc and self.remote_broker_addr:
            ssh_cmd += ["-L", f"127.0.0.1:{up_rpc}:{self.remote_broker_addr}"]
        ssh_cmd.append(self.effective_ssh_host)

        popen_kw: dict[str, Any] = {
            "stdin": subprocess.DEVNULL,
            "stdout": subprocess.DEVNULL,
            "stderr": err_fd,
        }
        if sys.platform == "win32":
            popen_kw["creationflags"] = getattr(
                subprocess, "CREATE_NEW_PROCESS_GROUP", 0
            ) | getattr(subprocess, "DETACHED_PROCESS", 0)
        else:
            popen_kw["start_new_session"] = True

        try:
            proc = subprocess.Popen(ssh_cmd, **popen_kw)
        finally:
            os.close(err_fd)

        t0 = time.monotonic()
        deadline = t0 + 8.5
        ready = False
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                break
            if await to_thread_compat(_socks5_handshake_ok, up_socks, 0.3):
                ready = True
                break
            await asyncio.sleep(0.05)

        if not ready:
            _terminate_pid(proc.pid)
            detail = ""
            try:
                detail = err_log.read_text(encoding="utf-8", errors="replace").strip()
            except OSError:
                pass
            last_line = detail.splitlines()[-1] if detail else "SSH 隧道未就绪"
            raise RpcFail(
                ERR_INTERNAL,
                f"建立 SSH 隧道失败 ({self.host}): {last_line}",
                "external",
                hint="检查远端 sshd 配置 AllowTcpForwarding yes",
            )

        self._ssh_proc = proc
        self._ssh_up_socks_port = up_socks
        self._ssh_up_rpc_port = up_rpc
        self.rtt_ms = round((time.monotonic() - t0) * 25.0 + 4.0, 1)

        if up_rpc and self.remote_token:
            try:
                t_ping = time.monotonic()
                await to_thread_compat(
                    call_forwarded_remote_broker,
                    up_rpc,
                    self.remote_token,
                    self.remote_session_id,
                    "server.ping",
                    {},
                    2.5,
                )
                self.rtt_ms = round((time.monotonic() - t_ping) * 1000.0, 1)
            except Exception:
                self.has_remote_broker = False
                self._ssh_up_rpc_port = 0
                self.remote_token = ""

    async def _watchdog_loop(self) -> None:
        """Monitor P2P/SSH health and silently heal across sleep/wake & Wi-Fi switches."""
        try:
            while not self.closed:
                try:
                    await asyncio.wait_for(self._heal_event.wait(), timeout=4.0)
                except asyncio.TimeoutError:
                    pass
                self._heal_event.clear()
                if self.closed:
                    return

                healthy = False
                if self.mux is not None and not self.mux.closed and self.mux.peer_addr:
                    healthy = True
                elif self._ssh_proc is not None and self._ssh_proc.poll() is None:
                    healthy = await to_thread_compat(
                        _socks5_handshake_ok, self._ssh_up_socks_port, 0.4
                    )

                if healthy:
                    if (
                        self.mux is None
                        and self.has_remote_broker
                        and self.rpc_port > 0
                        and self.remote_token
                    ):
                        try:
                            pres = await to_thread_compat(
                                call_forwarded_remote_broker,
                                self.rpc_port,
                                self.remote_token,
                                self.remote_session_id,
                                "server.dev_ports",
                                {},
                                2.0,
                            )
                            if isinstance(pres, dict) and isinstance(pres.get("ports"), list):
                                self._on_ports_updated(pres["ports"])
                        except Exception:
                            pass
                    entry = self.to_entry()
                    save_remote_entry(self.runtime_dir, self.slug, entry)
                    continue

                # Link dropped -> enter seamless reconnecting/offline state (keep local ports alive!)
                was_offline = self.link_state == "offline"
                self._ready_event.clear()
                if not was_offline:
                    self.link_state = "reconnecting"
                    entry = self.to_entry()
                    save_remote_entry(self.runtime_dir, self.slug, entry)
                    if self.on_state_change:
                        self.on_state_change(entry)

                backoff = 1.5 if was_offline else 0.4
                while not self.closed:
                    try:
                        await self._establish_upstream(initial=False)
                        healed = self.to_entry()
                        save_remote_entry(self.runtime_dir, self.slug, healed)
                        if self.on_state_change:
                            self.on_state_change(healed)
                        break
                    except Exception:
                        await asyncio.sleep(backoff)
                        backoff = min(8.0 if was_offline else 5.0, backoff * 1.7)
        except asyncio.CancelledError:
            return

    # ------------------------------------------------------------------
    # Local Smart Split-Tunneling SOCKS5 & Broker RPC Listeners
    # ------------------------------------------------------------------

    async def _pipe_tcp_pair(
        self,
        r1: asyncio.StreamReader,
        w1: asyncio.StreamWriter,
        r2: asyncio.StreamReader,
        w2: asyncio.StreamWriter,
    ) -> None:
        async def _copy(src: asyncio.StreamReader, dst: asyncio.StreamWriter) -> None:
            try:
                while True:
                    buf = await src.read(65536)
                    if not buf:
                        try:
                            if dst.can_write_eof():
                                dst.write_eof()
                        except Exception:
                            pass
                        break
                    dst.write(buf)
                    await dst.drain()
            except Exception:
                pass

        try:
            await asyncio.gather(_copy(r1, w2), _copy(r2, w1), return_exceptions=True)
        finally:
            for w in (w1, w2):
                try:
                    w.close()
                except Exception:
                    pass

    async def _handle_socks5_client(
        self, client_r: asyncio.StreamReader, client_w: asyncio.StreamWriter
    ) -> None:
        try:
            greet = await asyncio.wait_for(client_r.readexactly(2), timeout=5.0)
            if greet[0] != 0x05:
                client_w.close()
                return
            nmethods = greet[1]
            await asyncio.wait_for(client_r.readexactly(nmethods), timeout=3.0)
            client_w.write(b"\x05\x00")
            await client_w.drain()

            req_hdr = await asyncio.wait_for(client_r.readexactly(4), timeout=8.0)
            if req_hdr[0] != 0x05 or req_hdr[1] != 0x01:  # Only CONNECT (0x01)
                client_w.write(b"\x05\x07\x00\x01\x00\x00\x00\x00\x00\x00")
                await client_w.drain()
                client_w.close()
                return

            atyp = req_hdr[3]
            if atyp == 0x01:  # IPv4
                raw_ip = await asyncio.wait_for(client_r.readexactly(4), timeout=3.0)
                target_host = socket.inet_ntoa(raw_ip)
            elif atyp == 0x03:  # Domain
                dlen = (await asyncio.wait_for(client_r.readexactly(1), timeout=3.0))[0]
                target_host = (
                    await asyncio.wait_for(client_r.readexactly(dlen), timeout=3.0)
                ).decode("utf-8", errors="replace")
            elif atyp == 0x04:  # IPv6
                raw_ip6 = await asyncio.wait_for(client_r.readexactly(16), timeout=3.0)
                target_host = socket.inet_ntop(socket.AF_INET6, raw_ip6)
            else:
                client_w.write(b"\x05\x08\x00\x01\x00\x00\x00\x00\x00\x00")
                await client_w.drain()
                client_w.close()
                return

            target_port = struct.unpack(
                "!H", await asyncio.wait_for(client_r.readexactly(2), timeout=3.0)
            )[0]

            via_remote = should_route_via_remote(
                target_host,
                egress_mode=self.egress_mode,
                remote_hostname=self.remote_hostname,
                custom_hosts=self.custom_hosts,
            )
            if (
                via_remote
                and not self._ready_event.is_set()
                and self.link_state == "offline"
                and not should_route_via_remote(
                    target_host,
                    egress_mode="split",
                    remote_hostname=self.remote_hostname,
                    custom_hosts=self.custom_hosts,
                )
            ):
                # In offline cache mode, let public Internet requests go out directly
                # even if `egress_mode == "full"` was previously toggled.
                via_remote = False

            if via_remote:
                self.remote_conns += 1
                try:
                    up = await self.open_remote_tcp(target_host, target_port, timeout=9.0)
                except Exception:
                    client_w.write(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00")
                    await client_w.drain()
                    client_w.close()
                    return
                client_w.write(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00")
                await client_w.drain()
                if isinstance(up, MuxStream):
                    assert self.mux is not None
                    await self.mux.bridge_asyncio_streams(up, client_r, client_w)
                else:
                    up_r, up_w = up
                    await self._pipe_tcp_pair(client_r, client_w, up_r, up_w)
            else:
                self.direct_conns += 1
                try:
                    up_r, up_w = await open_local_direct_connection(
                        target_host, target_port, timeout=9.0
                    )
                except Exception:
                    client_w.write(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00")
                    await client_w.drain()
                    client_w.close()
                    return
                client_w.write(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00")
                await client_w.drain()
                await self._pipe_tcp_pair(client_r, client_w, up_r, up_w)
        except Exception:
            try:
                client_w.close()
            except Exception:
                pass

    async def _handle_rpc_forward_client(
        self, client_r: asyncio.StreamReader, client_w: asyncio.StreamWriter
    ) -> None:
        try:
            up = await self.open_broker_stream(timeout=6.0)
            if isinstance(up, MuxStream):
                assert self.mux is not None
                await self.mux.bridge_asyncio_streams(up, client_r, client_w)
            else:
                up_r, up_w = up
                await self._pipe_tcp_pair(client_r, client_w, up_r, up_w)
        except Exception:
            try:
                client_w.close()
            except Exception:
                pass


def disconnect_remote_tunnels(
    runtime_dir: Path, target: str | None = None
) -> list[dict[str, Any]]:
    """Clean up stale/external tunnel entries from `remotes.json`."""
    remotes = load_live_remotes(runtime_dir)
    if not remotes:
        return []
    stopped: list[dict[str, Any]] = []
    if not target or target == "all":
        keys = list(remotes.keys())
    else:
        cand_slug = sanitize_remote_slug(target)
        keys = [
            k
            for k, v in remotes.items()
            if k == target
            or k == cand_slug
            or v.get("host") == target
            or v.get("session_id") == target
            or v.get("profile") == target
        ]
        if not keys:
            raise RpcFail(
                ERR_NOT_FOUND,
                f"没有匹配 {target!r} 的活动远端连接",
                "notfound",
                hint="执行 egfx-browser-ctl remote status 查看活动远端连接",
            )
    for k in keys:
        item = remotes.pop(k)
        spid = int(item.get("ssh_pid") or 0)
        gpid = int(item.get("gateway_pid") or 0)
        if spid > 0 and spid != gpid:
            _terminate_pid(spid)
        stopped.append(public_remote_view(item))
    _write_remotes_atomic(runtime_dir, remotes)
    return stopped
