"""Multi-path P2P UDP hole-punching, reliable stream mux, and split-tunneling.

Self-contained Python 3.8+ standard-library module (zero third-party dependencies)
that runs both locally inside `egfx_browserd` and remotely as an ephemeral
user-space P2P peer agent (`python3 - --remote-agent`):

  1. Candidate discovery: gathers Tailnet (`100.64.0.0/10`), LAN (RFC1918),
     and RFC 5389 STUN Server-Reflexive (`srflx`) UDP endpoints on a single
     bound socket (preserving Cone NAT port mappings).
  2. Encrypted UDP hole-punching: simultaneous multi-candidate UDP probing
     protected by IND-CCA2 Encrypt-then-MAC (`BLAKE2b-CTR + BLAKE2b-128-MAC`
     derived via HKDF-SHA256 from a 256-bit ephemeral session key) with a
     64-packet sliding anti-replay window and seamless IP/port roaming.
  3. Multiplexed reliable streams (`UdpMuxSession`): independent per-stream
     sequence numbers, 64-packet Selective-ACK (`SACK`) bitmaps, ordered
     `final_seq` half-close, and zero TCP-over-TCP head-of-line blocking.
  4. Smart Split-Tunneling (`should_route_via_remote`): routes remote loopback,
     RFC1918/Tailnet IPs, single-label hosts, private TLDs, and remote
     `/etc/hosts` custom domains through the encrypted tunnel while sending
     public CDN and web traffic directly out of the local machine.
  5. Remote dev-port discovery (`scan_listening_dev_ports`): zero-dependency
     `/proc/net/tcp*` (Linux) and `lsof` (macOS/BSD) listening port scanner.
"""

from __future__ import annotations

import asyncio
import collections
import errno
import functools
import hashlib
import hmac
import ipaddress
import json
import os
import random
import re
import secrets
import select
import signal
import socket
import struct
import subprocess
import sys
import time
import urllib.parse
import urllib.request
import zlib
from pathlib import Path
from typing import Any, Callable

# ---------------------------------------------------------------------------
# Wire Constants
# ---------------------------------------------------------------------------

PKT_MAGIC = b"EG"
HDR_STRUCT = struct.Struct("!2sBBIQ")  # magic(2), ver(1), flags(1), tag(4), nonce(8) = 16B
PROTO_VER = 1
MAC_LEN = 16
MAX_CHUNK = 1140  # 16B hdr + 9B frame hdr + 1140B data + 16B tag = 1181B (< 1280 MTU)
MAX_INFLIGHT = 192


async def to_thread_compat(
    func: Callable[..., Any], *args: Any, **kwargs: Any
) -> Any:
    """Python 3.8+ replacement for `asyncio.to_thread` (added in Python 3.9)."""
    loop = asyncio.get_running_loop()
    return await loop.run_in_executor(None, functools.partial(func, *args, **kwargs))

FT_PUNCH = 0x01
FT_PUNCH_ACK = 0x02
FT_PING = 0x03
FT_PONG = 0x04
FT_BYE = 0x05

FT_OPEN_TCP = 0x10
FT_OPEN_BROKER = 0x11
FT_OPEN_OK = 0x12
FT_OPEN_ERR = 0x13

FT_DATA = 0x20
FT_ACK = 0x21
FT_FIN = 0x22
FT_RST = 0x23
FT_FIN_ACK = 0x24

STUN_SERVERS: tuple[tuple[str, int], ...] = (
    ("stun.miwifi.com", 3478),
    ("stun.cloudflare.com", 3478),
    ("stun.l.google.com", 19302),
)
_STUN_MAGIC_COOKIE = 0x2112A442

_PRIVATE_TLD_SUFFIXES = (
    ".local",
    ".localhost",
    ".internal",
    ".lan",
    ".corp",
    ".home",
    ".home.arpa",
    ".intranet",
    ".private",
    ".test",
)

_PRIORITY_DEV_PORTS = {
    80,
    443,
    3000,
    3001,
    3002,
    4000,
    4173,
    4200,
    4321,
    5000,
    5001,
    5173,
    5174,
    5500,
    6006,
    7860,
    8000,
    8001,
    8008,
    8080,
    8081,
    8088,
    8443,
    8787,
    8888,
    9000,
    9090,
}

_IGNORED_SYSTEM_PORTS = {22, 53, 68, 111, 123, 137, 138, 139, 445, 631, 5353}


# ---------------------------------------------------------------------------
# IND-CCA2 Packet Cipher (HKDF-SHA256 + BLAKE2b-CTR + BLAKE2b-128-MAC)
# ---------------------------------------------------------------------------


def _hkdf_derive(psk: bytes, label: bytes) -> bytes:
    return hmac.new(psk, label, hashlib.sha256).digest()


def _xor_keystream(data: bytes, enc_key: bytes, nonce8: bytes) -> bytes:
    n = len(data)
    if n == 0:
        return b""
    blocks = (n + 63) >> 6
    ks = b"".join(
        hashlib.blake2b(
            nonce8 + struct.pack("!I", idx),
            key=enc_key,
            digest_size=64,
            person=b"egfx-ctr",
        ).digest()
        for idx in range(blocks)
    )
    a = int.from_bytes(data, "little")
    b = int.from_bytes(ks[:n], "little")
    return (a ^ b).to_bytes(n, "little")


class PacketCipher:
    """Directional AEAD packet protector with 64-packet anti-replay window."""

    def __init__(self, psk_hex: str, session_tag: int, *, is_client: bool) -> None:
        psk = bytes.fromhex(psk_hex)
        if len(psk) < 16:
            raise ValueError("PSK must be at least 128 bits")
        self.session_tag = session_tag & 0xFFFFFFFF
        if is_client:
            self._tx_enc = _hkdf_derive(psk, b"egfx-p2p-v1-c2s-enc")
            self._tx_mac = _hkdf_derive(psk, b"egfx-p2p-v1-c2s-mac")
            self._rx_enc = _hkdf_derive(psk, b"egfx-p2p-v1-s2c-enc")
            self._rx_mac = _hkdf_derive(psk, b"egfx-p2p-v1-s2c-mac")
        else:
            self._tx_enc = _hkdf_derive(psk, b"egfx-p2p-v1-s2c-enc")
            self._tx_mac = _hkdf_derive(psk, b"egfx-p2p-v1-s2c-mac")
            self._rx_enc = _hkdf_derive(psk, b"egfx-p2p-v1-c2s-enc")
            self._rx_mac = _hkdf_derive(psk, b"egfx-p2p-v1-c2s-mac")
        self._tx_nonce = 0
        self._rx_max_nonce = 0
        self._rx_bitmap = 0

    def seal(self, plaintext: bytes, flags: int = 0) -> bytes:
        self._tx_nonce += 1
        nonce = self._tx_nonce
        hdr = HDR_STRUCT.pack(PKT_MAGIC, PROTO_VER, flags & 0xFF, self.session_tag, nonce)
        nonce8 = hdr[8:16]
        ct = _xor_keystream(plaintext, self._tx_enc, nonce8)
        tag = hashlib.blake2b(
            hdr + ct, key=self._tx_mac, digest_size=MAC_LEN, person=b"egfx-mac"
        ).digest()
        return hdr + ct + tag

    def open(self, packet: bytes) -> tuple[int, bytes] | None:
        if len(packet) < HDR_STRUCT.size + MAC_LEN:
            return None
        hdr = packet[: HDR_STRUCT.size]
        magic, ver, _flags, stag, nonce = HDR_STRUCT.unpack(hdr)
        if magic != PKT_MAGIC or ver != PROTO_VER or stag != self.session_tag or nonce == 0:
            return None
        if nonce <= self._rx_max_nonce:
            diff = self._rx_max_nonce - nonce
            if diff >= 64 or (self._rx_bitmap & (1 << diff)):
                return None
        ct = packet[HDR_STRUCT.size : -MAC_LEN]
        got_tag = packet[-MAC_LEN:]
        exp_tag = hashlib.blake2b(
            hdr + ct, key=self._rx_mac, digest_size=MAC_LEN, person=b"egfx-mac"
        ).digest()
        if not hmac.compare_digest(got_tag, exp_tag):
            return None
        if nonce > self._rx_max_nonce:
            shift = nonce - self._rx_max_nonce
            self._rx_bitmap = ((self._rx_bitmap << shift) | 1) & ((1 << 64) - 1) if shift < 64 else 1
            self._rx_max_nonce = nonce
        else:
            diff = self._rx_max_nonce - nonce
            self._rx_bitmap |= 1 << diff
        pt = _xor_keystream(ct, self._rx_enc, hdr[8:16])
        return nonce, pt


# ---------------------------------------------------------------------------
# Candidate Discovery & RFC 5389 STUN Binding Probe
# ---------------------------------------------------------------------------


def classify_ip_kind(ip_str: str) -> str | None:
    """Classify a candidate IPv4 address into `'tailnet'`, `'lan'`, or `'public'`."""
    try:
        addr = ipaddress.ip_address(ip_str)
    except ValueError:
        return None
    if not isinstance(addr, ipaddress.IPv4Address):
        return None
    if addr.is_loopback or addr.is_multicast or addr.is_unspecified or addr.is_link_local:
        return None
    # Exclude SingBox / Clash TUN FakeIP block `198.18.0.0/15`
    if addr in ipaddress.IPv4Network("198.18.0.0/15"):
        return None
    # Tailscale / CGNAT 100.64.0.0/10
    if addr in ipaddress.IPv4Network("100.64.0.0/10"):
        return "tailnet"
    if addr.is_private:
        return "lan"
    return "public"


_VIRTUAL_IFACE_RE = re.compile(
    r"^(?:lo|utun|tun|tap|docker|br-|lzc-|veth|virbr|vmnet|vboxnet|awdl|llw|anpi|bridge|gif|stf)",
    re.IGNORECASE,
)


def discover_local_ipv4s() -> list[tuple[str, str]]:
    """Return ordered `(ip, kind)` pairs across physical & Tailscale interfaces."""
    seen: dict[str, str] = {}

    # 1. Parse `ip -4 -o addr` (Linux) or `ifconfig` (macOS/BSD) skipping virtual TUN/Docker bridges
    if sys.platform.startswith("linux"):
        try:
            out = subprocess.run(
                ["ip", "-4", "-o", "addr", "show"],
                capture_output=True,
                text=True,
                timeout=0.8,
            ).stdout
            for ln in out.splitlines():
                cols = ln.split()
                if len(cols) < 4:
                    continue
                ifname = cols[1].rstrip(":")
                if _VIRTUAL_IFACE_RE.match(ifname) and not ifname.startswith("tailscale"):
                    continue
                m = re.search(r"\binet\s+(\d+\.\d+\.\d+\.\d+)", ln)
                if m:
                    ip = m.group(1)
                    kind = classify_ip_kind(ip)
                    if kind and ip not in seen:
                        seen[ip] = kind
        except Exception:
            pass
    else:
        try:
            out = subprocess.run(
                ["ifconfig"], capture_output=True, text=True, timeout=0.8
            ).stdout
            cur_if = ""
            for ln in out.splitlines():
                if ln and not ln[0].isspace() and ":" in ln:
                    cur_if = ln.split(":", 1)[0].strip()
                m = re.search(r"\binet\s+(\d+\.\d+\.\d+\.\d+)", ln)
                if m:
                    ip = m.group(1)
                    kind = classify_ip_kind(ip)
                    if not kind:
                        continue
                    # Allow Tailscale utun (`100.64.0.0/10`), skip SingBox/VPN private utun (`172.18.0.1`)
                    if _VIRTUAL_IFACE_RE.match(cur_if) and kind != "tailnet":
                        continue
                    if ip not in seen:
                        seen[ip] = kind
        except Exception:
            pass

    # 2. Routing-table fallback only if interface enumeration found nothing
    if not seen:
        for probe_target in ("100.100.100.100", "192.168.31.1", "223.5.5.5", "8.8.8.8"):
            try:
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                    s.connect((probe_target, 80))
                    ip = s.getsockname()[0]
                    kind = classify_ip_kind(ip)
                    if kind and ip not in seen:
                        seen[ip] = kind
            except OSError:
                pass

    rank = {"tailnet": 0, "lan": 1, "public": 2}
    return sorted(seen.items(), key=lambda kv: rank.get(kv[1], 9))


def build_stun_binding_request(tx_id: bytes) -> bytes:
    """Build a 20-byte RFC 5389 STUN Binding Request."""
    return struct.pack("!HHI12s", 0x0001, 0, _STUN_MAGIC_COOKIE, tx_id)


def parse_stun_binding_response(data: bytes, expected_tx_id: bytes) -> tuple[str, int] | None:
    """Extract `(mapped_ipv4, mapped_port)` from an RFC 5389 STUN Binding Response."""
    if len(data) < 20:
        return None
    msg_type, msg_len, cookie, tx_id = struct.unpack("!HHI12s", data[:20])
    if msg_type != 0x0101 or cookie != _STUN_MAGIC_COOKIE or tx_id != expected_tx_id:
        return None
    pos = 20
    end = min(len(data), 20 + msg_len)
    fallback: tuple[str, int] | None = None
    while pos + 4 <= end:
        attr_type, attr_len = struct.unpack("!HH", data[pos : pos + 4])
        val = data[pos + 4 : pos + 4 + attr_len]
        pos += 4 + ((attr_len + 3) & ~3)
        if len(val) < 8:
            continue
        family = val[1]
        if family != 0x01:  # IPv4
            continue
        if attr_type == 0x0020:  # XOR-MAPPED-ADDRESS
            xport = struct.unpack("!H", val[2:4])[0] ^ (_STUN_MAGIC_COOKIE >> 16)
            xip_int = struct.unpack("!I", val[4:8])[0] ^ _STUN_MAGIC_COOKIE
            ip_str = socket.inet_ntoa(struct.pack("!I", xip_int))
            return ip_str, xport
        if attr_type == 0x0001:  # MAPPED-ADDRESS
            mport = struct.unpack("!H", val[2:4])[0]
            ip_str = socket.inet_ntoa(val[4:8])
            fallback = (ip_str, mport)
    return fallback


def create_bound_udp_socket(bind_host: str = "0.0.0.0", bind_port: int = 0) -> socket.socket:
    """Create a non-blocking UDP socket with enlarged 2 MiB kernel buffers."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    for opt in (socket.SO_RCVBUF, socket.SO_SNDBUF):
        for sz in (2 * 1024 * 1024, 512 * 1024):
            try:
                sock.setsockopt(socket.SOL_SOCKET, opt, sz)
                break
            except OSError:
                pass
    sock.bind((bind_host, bind_port))
    sock.setblocking(False)
    return sock


def probe_stun_nat_profile(
    sock: socket.socket,
    stun_servers: tuple[tuple[str, int], ...] = STUN_SERVERS,
    timeout: float = 0.95,
) -> tuple[tuple[str, int] | None, str]:
    """Discover STUN `(public_ip, public_port)` AND classify `'cone'` vs `'symmetric'` NAT."""
    if not stun_servers or timeout <= 0:
        return None, "unknown"
    tx_map: dict[bytes, str] = {}
    was_nonblocking = sock.gettimeout() == 0.0
    results: list[tuple[str, tuple[str, int]]] = []
    seen_servers: set[str] = set()
    try:
        sock.settimeout(0.06)
        for host, port in stun_servers:
            try:
                infos = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_DGRAM)
                if not infos:
                    continue
                addr = infos[0][4]
                tx_id = secrets.token_bytes(12)
                tx_map[tx_id] = f"{host}:{port}"
                sock.sendto(build_stun_binding_request(tx_id), addr)
            except OSError:
                continue
        if not tx_map:
            return None, "unknown"
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            # Once 1 reply arrives, wait at most 180 ms more for a 2nd reply to classify NAT
            if len(results) == 1:
                deadline = min(deadline, time.monotonic() + 0.18)
            try:
                pkt, _src = sock.recvfrom(2048)
            except (socket.timeout, BlockingIOError):
                continue
            except OSError:
                break
            for tx_id, srv_tag in tx_map.items():
                if srv_tag in seen_servers:
                    continue
                res = parse_stun_binding_response(pkt, tx_id)
                if res:
                    seen_servers.add(srv_tag)
                    results.append((srv_tag, res))
                    break
            if len(results) >= 2:
                break
    finally:
        if was_nonblocking:
            sock.setblocking(False)
    if not results:
        return None, "unknown"
    primary = results[0][1]
    if len(results) >= 2:
        p1 = results[0][1][1]
        p2 = results[1][1][1]
        return primary, ("cone" if p1 == p2 else "symmetric")
    return primary, "unknown"


def probe_stun_on_socket(
    sock: socket.socket,
    stun_servers: tuple[tuple[str, int], ...] = STUN_SERVERS,
    timeout: float = 0.85,
) -> tuple[str, int] | None:
    """Discover Server-Reflexive `(public_ip, public_port)` on `sock` before mux starts."""
    srflx, _nat = probe_stun_nat_profile(sock, stun_servers, timeout=timeout)
    return srflx


def gather_udp_candidates(
    sock: socket.socket, *, enable_stun: bool = True, stun_timeout: float = 0.90
) -> list[dict[str, Any]]:
    """Gather `[tailnet, lan, srflx]` UDP candidates (tagging `nat_type` on `stun-p2p`)."""
    local_port = int(sock.getsockname()[1])
    cands: list[dict[str, Any]] = []
    seen: set[tuple[str, int]] = set()
    for ip, kind in discover_local_ipv4s():
        if (ip, local_port) not in seen:
            seen.add((ip, local_port))
            cands.append({"ip": ip, "port": local_port, "kind": f"{kind}-p2p"})
    if enable_stun:
        eff_timeout = min(stun_timeout, 0.35) if cands else stun_timeout
        srflx, nat_type = probe_stun_nat_profile(sock, timeout=eff_timeout)
        if srflx and srflx not in seen:
            seen.add(srflx)
            cands.append(
                {
                    "ip": srflx[0],
                    "port": srflx[1],
                    "kind": "stun-p2p",
                    "nat_type": nat_type,
                }
            )
    return cands


# ---------------------------------------------------------------------------
# Smart Split-Tunneling Rule Engine & Remote Port / Hosts Discovery
# ---------------------------------------------------------------------------


def harvest_custom_etc_hosts(hosts_path: str = "/etc/hosts") -> list[str]:
    """Extract custom non-boilerplate hostnames from `/etc/hosts`."""
    ignore = {
        "localhost",
        "localhost.localdomain",
        "local",
        "broadcasthost",
        "ip6-localhost",
        "ip6-loopback",
        "ip6-localnet",
        "ip6-mcastprefix",
        "ip6-allnodes",
        "ip6-allrouters",
        "ip6-allhosts",
    }
    found: list[str] = []
    seen: set[str] = set()
    try:
        text = Path(hosts_path).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    for raw_line in text.splitlines():
        line = raw_line.split("#", 1)[0].strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) < 2:
            continue
        for name in parts[1:]:
            low = name.lower().strip(".")
            if not low or low in ignore or low in seen:
                continue
            seen.add(low)
            found.append(low)
            if len(found) >= 128:
                return found
    return found


def should_route_via_remote(
    host: str,
    *,
    egress_mode: str = "split",
    remote_hostname: str = "",
    custom_hosts: set[str] | frozenset[str] = frozenset(),
) -> bool:
    """Decide whether `host` should route over the remote tunnel or direct local egress."""
    if egress_mode == "full":
        return True
    h = host.strip().strip("[]").lower().rstrip(".")
    if not h:
        return False
    # Keep local macOS Caddy `*.mgr` sites local unless explicitly defined on remote
    if h.endswith(".mgr") and h not in custom_hosts:
        return False
    if h in ("localhost", "127.0.0.1", "::1") or h in custom_hosts:
        return True
    if remote_hostname and h == remote_hostname.lower().rstrip("."):
        return True
    try:
        ip = ipaddress.ip_address(h)
        if (
            ip.is_loopback
            or ip.is_private
            or ip.is_link_local
            or (isinstance(ip, ipaddress.IPv4Address) and ip in ipaddress.IPv4Network("100.64.0.0/10"))
        ):
            return True
        return False
    except ValueError:
        pass
    # Single-label intranet hostnames (e.g. `http://lightos:8080`, `http://devbox:3000`)
    if "." not in h:
        return True
    if any(h.endswith(sfx) for sfx in _PRIVATE_TLD_SUFFIXES):
        return True
    return False


def scan_listening_dev_ports(exclude_ports: set[int] | None = None) -> list[dict[str, Any]]:
    """Discover listening TCP web/dev ports on the current machine."""
    excl = set(_IGNORED_SYSTEM_PORTS)
    if exclude_ports:
        excl.update(exclude_ports)
    by_port: dict[int, dict[str, Any]] = {}

    ephem_low = 49152
    if sys.platform.startswith("linux"):
        ephem_low = 32768
        try:
            rng_txt = Path("/proc/sys/net/ipv4/ip_local_port_range").read_text(encoding="utf-8").split()
            if rng_txt and rng_txt[0].isdigit():
                ephem_low = int(rng_txt[0])
        except OSError:
            pass

    if sys.platform.startswith("linux") and Path("/proc/net/tcp").is_file():
        inode_proc: dict[str, str] = {}
        try:
            for pid_dir in os.listdir("/proc"):
                if not pid_dir.isdigit():
                    continue
                fd_dir = f"/proc/{pid_dir}/fd"
                try:
                    fds = os.listdir(fd_dir)
                except OSError:
                    continue
                comm = ""
                for fd in fds:
                    try:
                        target = os.readlink(f"{fd_dir}/{fd}")
                    except OSError:
                        continue
                    if target.startswith("socket:[") and target.endswith("]"):
                        ino = target[8:-1]
                        if not comm:
                            try:
                                comm = (
                                    Path(f"/proc/{pid_dir}/comm")
                                    .read_text(encoding="utf-8", errors="replace")
                                    .strip()
                                )
                            except OSError:
                                comm = "proc"
                        inode_proc[ino] = comm
        except OSError:
            pass

        for proc_file, is_v6 in (("/proc/net/tcp", False), ("/proc/net/tcp6", True)):
            try:
                lines = Path(proc_file).read_text(encoding="utf-8", errors="replace").splitlines()[1:]
            except OSError:
                continue
            for ln in lines:
                cols = ln.split()
                if len(cols) < 10 or cols[3] != "0A":  # 0A = TCP_LISTEN
                    continue
                local_hex = cols[1]
                if ":" not in local_hex:
                    continue
                addr_hex, port_hex = local_hex.split(":", 1)
                port = int(port_hex, 16)
                if port <= 0 or port in excl:
                    continue
                proc_name = inode_proc.get(cols[9], "")
                if port >= ephem_low and port not in _PRIORITY_DEV_PORTS and not proc_name:
                    continue
                bind_str = "::" if is_v6 else "0.0.0.0"
                if not is_v6 and len(addr_hex) == 8:
                    raw_ip = struct.pack("<I", int(addr_hex, 16))
                    bind_str = socket.inet_ntoa(raw_ip)
                elif is_v6 and addr_hex.endswith("01000000") and addr_hex.startswith("0000000000000000"):
                    bind_str = "::1"
                prev = by_port.get(port)
                if not prev or (not prev["process"] and proc_name):
                    by_port[port] = {
                        "port": port,
                        "bind": bind_str,
                        "process": proc_name,
                        "url": f"http://localhost:{port}",
                    }
    else:
        try:
            out = subprocess.run(
                ["lsof", "-nP", "-iTCP", "-sTCP:LISTEN"],
                capture_output=True,
                text=True,
                timeout=1.5,
            ).stdout
            for ln in out.splitlines()[1:]:
                cols = ln.split()
                if len(cols) < 9:
                    continue
                proc_name = cols[0]
                name_col = cols[8]
                m = re.search(r"(.+):(\d+)$", name_col)
                if not m:
                    continue
                bind_str, port_s = m.group(1), m.group(2)
                port = int(port_s)
                if port <= 0 or port in excl:
                    continue
                if port >= 49152 and port not in _PRIORITY_DEV_PORTS:
                    continue
                if port not in by_port:
                    by_port[port] = {
                        "port": port,
                        "bind": bind_str.strip("[]"),
                        "process": proc_name,
                        "url": f"http://localhost:{port}",
                    }
        except Exception:
            pass

    _DEV_PROC_RE = re.compile(
        r"(?:python|node|vite|bun|deno|uvicorn|gunicorn|cargo|go|ruby|java|caddy|nginx|httpd|php|next|nuxt|hugo|jekyll)",
        re.IGNORECASE,
    )

    def _sort_key(item: dict[str, Any]) -> tuple[int, int]:
        p = int(item["port"])
        proc = str(item.get("process") or "")
        bind = str(item.get("bind") or "")
        if p in _PRIORITY_DEV_PORTS:
            tier = 0
        elif _DEV_PROC_RE.search(proc) or bind in ("127.0.0.1", "::1"):
            tier = 1
        else:
            tier = 2
        return (tier, p)

    return sorted(by_port.values(), key=_sort_key)[:80]


def resolve_local_direct_proxy(target_host: str) -> tuple[str, str, int] | None:
    """Inspect local HTTP/SOCKS environment or macOS proxy for public direct egress."""
    proxies = urllib.request.getproxies()
    if urllib.request.proxy_bypass(target_host):
        return None
    raw = (
        proxies.get("https")
        or proxies.get("http")
        or proxies.get("all")
        or os.environ.get("ALL_PROXY")
        or ""
    ).strip()
    if not raw:
        return None
    if "://" not in raw:
        raw = "http://" + raw
    parsed = urllib.parse.urlparse(raw)
    phost = parsed.hostname
    pport = parsed.port
    if not phost or not pport:
        return None
    scheme = (parsed.scheme or "http").lower()
    if scheme.startswith("socks5"):
        return ("socks5", phost, int(pport))
    if scheme in ("http", "https"):
        return ("http", phost, int(pport))
    return None


async def open_local_direct_connection(
    host: str, port: int, timeout: float = 8.0
) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
    """Connect directly from the local machine (honoring local SingBox/system proxy with direct fallback)."""
    px = resolve_local_direct_proxy(host)
    if px:
        kind, phost, pport = px
        try:
            r, w = await asyncio.wait_for(
                asyncio.open_connection(phost, pport), timeout=min(2.5, timeout)
            )
            if kind == "socks5":
                hbytes = host.encode("idna")
                w.write(b"\x05\x01\x00")
                await w.drain()
                if await asyncio.wait_for(r.readexactly(2), timeout=2.0) == b"\x05\x00":
                    w.write(
                        b"\x05\x01\x00\x03"
                        + bytes([len(hbytes)])
                        + hbytes
                        + struct.pack("!H", port)
                    )
                    await w.drain()
                    hdr = await asyncio.wait_for(r.readexactly(4), timeout=timeout)
                    if hdr[1] == 0x00:
                        atyp = hdr[3]
                        if atyp == 1:
                            await r.readexactly(6)
                        elif atyp == 4:
                            await r.readexactly(18)
                        elif atyp == 3:
                            dlen = (await r.readexactly(1))[0]
                            await r.readexactly(dlen + 2)
                        return r, w
            else:
                req = f"CONNECT {host}:{port} HTTP/1.1\r\nHost: {host}:{port}\r\n\r\n".encode("ascii")
                w.write(req)
                await w.drain()
                status_line = await asyncio.wait_for(r.readline(), timeout=timeout)
                while True:
                    hline = await asyncio.wait_for(r.readline(), timeout=2.0)
                    if hline in (b"\r\n", b"\n", b""):
                        break
                if b" 200 " in status_line:
                    return r, w
            w.close()
        except Exception:
            pass
    return await asyncio.wait_for(asyncio.open_connection(host, port), timeout=timeout)


# ---------------------------------------------------------------------------
# Multiplexed Reliable Stream Engine over Encrypted UDP (`UdpMuxSession`)
# ---------------------------------------------------------------------------


class MuxStream:
    """A single reliable ordered bidirectional byte stream inside `UdpMuxSession`."""

    def __init__(self, mux: UdpMuxSession, stream_id: int) -> None:
        self.mux = mux
        self.stream_id = stream_id
        self.open_fut: asyncio.Future[bool] = mux.loop.create_future()

        # Send state
        self.tx_seq = 0
        self.tx_unacked: dict[int, list[Any]] = {}  # seq -> [payload_bytes, sent_ts, retries]
        self.tx_window_ev = asyncio.Event()
        self.tx_window_ev.set()
        self.tx_fin_sent = False
        self.tx_fin_seq = 0
        self.tx_fin_acked = False
        self.tx_fin_ts = 0.0

        # Receive state
        self.rx_cum_ack = 0
        self.rx_ooo: dict[int, bytes] = {}
        self.rx_queue: asyncio.Queue[bytes] = asyncio.Queue()
        self.rx_peer_fin_seq: int | None = None
        self.rx_eof_delivered = False
        self.closed = False

    async def write(self, data: bytes) -> None:
        if self.closed or self.tx_fin_sent or not data:
            return
        mv = memoryview(data)
        pos = 0
        n = len(data)
        while pos < n:
            while len(self.tx_unacked) >= MAX_INFLIGHT and not self.closed and not self.mux.closed:
                self.tx_window_ev.clear()
                await self.tx_window_ev.wait()
            if self.closed or self.mux.closed:
                raise ConnectionResetError("UDP mux stream closed")
            chunk = bytes(mv[pos : pos + MAX_CHUNK])
            pos += len(chunk)
            self.tx_seq += 1
            seq = self.tx_seq
            now = time.monotonic()
            self.tx_unacked[seq] = [chunk, now, 0]
            self.mux._send_data_frame(self.stream_id, seq, chunk)
            if len(self.tx_unacked) >= MAX_INFLIGHT:
                self.tx_window_ev.clear()

    async def read(self) -> bytes:
        if self.rx_eof_delivered and self.rx_queue.empty():
            return b""
        chunk = await self.rx_queue.get()
        return chunk

    def send_fin(self) -> None:
        if self.tx_fin_sent or self.closed:
            return
        self.tx_fin_sent = True
        self.tx_fin_seq = self.tx_seq
        self.tx_fin_ts = time.monotonic()
        self.mux._send_frame(FT_FIN, struct.pack("!II", self.stream_id, self.tx_fin_seq))

    def abort(self, send_rst: bool = True) -> None:
        if self.closed:
            return
        self.closed = True
        self.tx_unacked.clear()
        self.rx_ooo.clear()
        self.tx_window_ev.set()
        if not self.rx_eof_delivered:
            self.rx_eof_delivered = True
            self.rx_queue.put_nowait(b"")
        if not self.open_fut.done():
            self.open_fut.cancel()
        if send_rst and not self.mux.closed:
            self.mux._send_frame(FT_RST, struct.pack("!I", self.stream_id))

    def on_data(self, seq: int, payload: bytes) -> None:
        if self.closed or self.rx_eof_delivered:
            self.mux._send_ack_for(self)
            return
        if seq <= self.rx_cum_ack:
            self.mux._send_ack_for(self)
            return
        if seq == self.rx_cum_ack + 1:
            self.rx_cum_ack = seq
            self.rx_queue.put_nowait(payload)
            while (self.rx_cum_ack + 1) in self.rx_ooo:
                self.rx_cum_ack += 1
                self.rx_queue.put_nowait(self.rx_ooo.pop(self.rx_cum_ack))
        elif seq <= self.rx_cum_ack + MAX_INFLIGHT * 2:
            self.rx_ooo[seq] = payload
        self.mux._send_ack_for(self)
        self._check_deliver_eof()

    def on_fin(self, final_seq: int) -> None:
        self.rx_peer_fin_seq = final_seq
        self.mux._send_frame(FT_FIN_ACK, struct.pack("!I", self.stream_id))
        self._check_deliver_eof()

    def _check_deliver_eof(self) -> None:
        if (
            not self.rx_eof_delivered
            and self.rx_peer_fin_seq is not None
            and self.rx_cum_ack >= self.rx_peer_fin_seq
        ):
            self.rx_eof_delivered = True
            self.rx_queue.put_nowait(b"")
            self._maybe_gc()

    def on_ack(self, cum_ack: int, sack_bits: int) -> None:
        if not self.tx_unacked:
            return
        now = time.monotonic()
        removed = False
        for seq in list(self.tx_unacked.keys()):
            if seq <= cum_ack:
                entry = self.tx_unacked.pop(seq)
                if entry[2] == 0:
                    self.mux._update_rtt((now - entry[1]) * 1000.0)
                removed = True
            else:
                bit_idx = seq - cum_ack - 2
                if 0 <= bit_idx < 64 and (sack_bits & (1 << bit_idx)):
                    self.tx_unacked.pop(seq)
                    removed = True
        if removed and len(self.tx_unacked) < MAX_INFLIGHT:
            self.tx_window_ev.set()
        self._maybe_gc()

    def on_fin_ack(self) -> None:
        self.tx_fin_acked = True
        self._maybe_gc()

    def _maybe_gc(self) -> None:
        if (
            self.tx_fin_sent
            and self.tx_fin_acked
            and not self.tx_unacked
            and self.rx_eof_delivered
        ):
            self.closed = True
            self.mux.streams.pop(self.stream_id, None)


class _UdpProtocol(asyncio.DatagramProtocol):
    def __init__(self, mux: UdpMuxSession) -> None:
        self.mux = mux

    def datagram_received(self, data: bytes, addr: tuple[str, int]) -> None:
        self.mux._on_datagram(data, addr)

    def error_received(self, exc: Exception) -> None:
        pass


class UdpMuxSession:
    """Encrypted roam-safe UDP multiplexed stream session between two peers."""

    def __init__(
        self,
        loop: asyncio.AbstractEventLoop,
        sock: socket.socket,
        cipher: PacketCipher,
        *,
        is_client: bool,
        broker_target: tuple[str, str] | None = None,
        on_ports_update: Callable[[list[dict[str, Any]]], None] | None = None,
        on_dead: Callable[[], None] | None = None,
        idle_exit_sec: float = 0.0,
    ) -> None:
        self.loop = loop
        self.sock = sock
        self.cipher = cipher
        self.is_client = is_client
        self.broker_target = broker_target  # ("unix"|"tcp", addr_str) on remote agent
        self.on_ports_update = on_ports_update
        self.on_dead = on_dead
        self.idle_exit_sec = idle_exit_sec

        self.transport: asyncio.DatagramTransport | None = None
        self.peer_addr: tuple[str, int] | None = None
        self.active_path_kind = "p2p-udp"
        self.srtt_ms = 12.0
        self.last_rx_mono = time.monotonic()
        self.last_ping_mono = 0.0
        self.last_port_scan_mono = 0.0
        self._cached_ports: list[dict[str, Any]] = []

        self._next_stream_id = 1 if is_client else 2
        self.streams: dict[int, MuxStream] = {}
        self._pending_opens: dict[int, tuple[bytes, float, int]] = {}  # sid -> (frame_payload, ts, retries)
        self._punch_waiters: list[asyncio.Future[tuple[str, float]]] = []
        self._ticker_task: asyncio.Task[None] | None = None
        self.closed = False
        self.roam_count = 0

    async def start(self) -> None:
        transport, _ = await self.loop.create_datagram_endpoint(
            lambda: _UdpProtocol(self), sock=self.sock
        )
        self.transport = transport
        self._ticker_task = self.loop.create_task(self._maintenance_loop())

    async def rebind_local_socket(self, bind_host: str = "0.0.0.0") -> int:
        """Rebind onto a fresh local UDP port to survive interface switches (and verify roaming)."""
        new_sock = create_bound_udp_socket(bind_host, 0)
        new_port = int(new_sock.getsockname()[1])
        old_transport = self.transport
        new_transport, _ = await self.loop.create_datagram_endpoint(
            lambda: _UdpProtocol(self), sock=new_sock
        )
        self.sock = new_sock
        self.transport = new_transport
        self.roam_count += 1
        if old_transport is not None:
            try:
                old_transport.close()
            except Exception:
                pass
        if self.peer_addr:
            ts_us = int(time.monotonic() * 1_000_000)
            self._send_frame(FT_PING, struct.pack("!Q", ts_us))
        return new_port

    async def _adopt_winning_socket(self, new_sock: socket.socket) -> None:
        """Swap an already-punched temporary Birthday-Paradox UDP socket into `self`."""
        old_transport = self.transport
        new_transport, _ = await self.loop.create_datagram_endpoint(
            lambda: _UdpProtocol(self), sock=new_sock
        )
        self.sock = new_sock
        self.transport = new_transport
        if old_transport is not None:
            try:
                old_transport.close()
            except Exception:
                pass

    async def hole_punch(
        self,
        candidates: list[dict[str, Any]],
        timeout: float = 2.4,
        *,
        client_nat: str = "unknown",
        remote_nat: str = "unknown",
    ) -> tuple[str, float] | None:
        """Simultaneously probe remote UDP candidates, escalating to Birthday-Paradox on Symmetric<->Cone WAN."""
        if not candidates:
            return None
        parsed_cands: list[tuple[str, int, str]] = []
        stun_cand: tuple[str, int] | None = None
        for c in candidates:
            ip = str(c.get("ip") or "").strip()
            port = int(c.get("port") or 0)
            kind = str(c.get("kind") or "stun-p2p")
            if ip and 0 < port <= 65535:
                parsed_cands.append((ip, port, kind))
                if kind == "stun-p2p" and stun_cand is None:
                    stun_cand = (ip, port)
                    if remote_nat == "unknown" and c.get("nat_type"):
                        remote_nat = str(c["nat_type"])
        if not parsed_cands:
            return None

        waiter: asyncio.Future[tuple[str, float]] = self.loop.create_future()
        self._punch_waiters.append(waiter)
        deadline = time.monotonic() + timeout
        want_birthday = (
            stun_cand is not None
            and client_nat in ("symmetric", "unknown")
            and remote_nat in ("cone", "unknown")
        )
        phase1_end = min(deadline, time.monotonic() + (0.28 if want_birthday else timeout))
        try:
            # Phase 1: Fast direct single-socket race (wins in 1-15 ms on LAN, Tailnet, or Cone<->Cone WAN)
            while time.monotonic() < phase1_end and not waiter.done():
                now_us = int(time.monotonic() * 1_000_000)
                for ip, port, kind in parsed_cands:
                    body = bytes([FT_PUNCH]) + struct.pack("!Q", now_us) + kind.encode("utf-8")
                    self._sendto_encrypted(body, (ip, port))
                try:
                    return await asyncio.wait_for(asyncio.shield(waiter), timeout=0.14)
                except asyncio.TimeoutError:
                    continue

            if waiter.done():
                return waiter.result()

            # Phase 2: Birthday-Paradox multi-socket traversal (5G Symmetric CGNAT <-> Home Cone NAT)
            if want_birthday and stun_cand is not None:
                srv_ip, srv_port = stun_cand
                for _round in range(2):
                    if time.monotonic() >= deadline or waiter.done():
                        break
                    bday_socks: list[socket.socket] = []
                    adopted: socket.socket | None = None
                    try:
                        for _ in range(224):
                            sk = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                            sk.bind(("0.0.0.0", 0))
                            sk.setblocking(False)
                            bday_socks.append(sk)

                        round_end = min(deadline, time.monotonic() + 0.95)
                        while time.monotonic() < round_end and not waiter.done():
                            now_us = int(time.monotonic() * 1_000_000)
                            body = bytes([FT_PUNCH]) + struct.pack("!Q", now_us) + b"stun-p2p"
                            for sk in bday_socks:
                                try:
                                    sk.sendto(self.cipher.seal(body), (srv_ip, srv_port))
                                except OSError:
                                    pass
                            # Poll across all 224 candidate sockets in 45ms slices without blocking event loop
                            for _tick in range(4):
                                if waiter.done():
                                    break
                                rlist, _, _ = await to_thread_compat(
                                    select.select, bday_socks, [], [], 0.045
                                )
                                for rsk in rlist:
                                    try:
                                        pkt, raddr = rsk.recvfrom(2048)
                                    except OSError:
                                        continue
                                    opened = self.cipher.open(pkt)
                                    if opened is None or not opened[1]:
                                        continue
                                    rbody = opened[1]
                                    rf = rbody[0]
                                    if rf in (FT_PUNCH_ACK, FT_PUNCH) and len(rbody) >= 9:
                                        if rf == FT_PUNCH_ACK:
                                            sent_us = struct.unpack("!Q", rbody[1:9])[0]
                                            rtt_ms = max(
                                                0.5,
                                                (int(time.monotonic() * 1_000_000) - sent_us) / 1000.0,
                                            )
                                        else:
                                            rtt_ms = 35.0
                                            ack_b = bytes([FT_PUNCH_ACK]) + rbody[1:]
                                            try:
                                                rsk.sendto(self.cipher.seal(ack_b), raddr)
                                            except OSError:
                                                pass
                                        adopted = rsk
                                        bday_socks.remove(rsk)
                                        # Enlarge adopted socket buffers to 2 MiB for high-speed streaming
                                        for opt in (socket.SO_RCVBUF, socket.SO_SNDBUF):
                                            try:
                                                adopted.setsockopt(socket.SOL_SOCKET, opt, 2 * 1024 * 1024)
                                            except OSError:
                                                pass
                                        await self._adopt_winning_socket(adopted)
                                        self.peer_addr = raddr
                                        self.active_path_kind = "stun-p2p"
                                        self.srtt_ms = rtt_ms
                                        self.last_rx_mono = time.monotonic()
                                        # Confirm link lock immediately so remote Cone server records our port
                                        self._send_frame(
                                            FT_PING, struct.pack("!Q", int(time.monotonic() * 1_000_000))
                                        )
                                        return ("stun-p2p", round(rtt_ms, 2))
                    finally:
                        for sk in bday_socks:
                            try:
                                sk.close()
                            except OSError:
                                pass

            return waiter.result() if waiter.done() else None
        finally:
            if waiter in self._punch_waiters:
                self._punch_waiters.remove(waiter)

    async def open_tcp_stream(self, host: str, port: int, timeout: float = 8.0) -> MuxStream:
        """Open a multiplexed TCP stream on the remote host to `host:port`."""
        if self.closed or not self.peer_addr:
            raise ConnectionError("UDP P2P session not connected")
        sid = self._next_stream_id
        self._next_stream_id += 2
        st = MuxStream(self, sid)
        self.streams[sid] = st
        payload = struct.pack("!IH", sid, port) + host.encode("utf-8")
        self._pending_opens[sid] = (bytes([FT_OPEN_TCP]) + payload, time.monotonic(), 0)
        self._send_frame(FT_OPEN_TCP, payload)
        try:
            await asyncio.wait_for(st.open_fut, timeout=timeout)
            return st
        except Exception:
            self._pending_opens.pop(sid, None)
            self.streams.pop(sid, None)
            raise

    async def open_broker_stream(self, timeout: float = 6.0) -> MuxStream:
        """Open a multiplexed stream directly to the remote `egfx-browserd` socket."""
        if self.closed or not self.peer_addr:
            raise ConnectionError("UDP P2P session not connected")
        sid = self._next_stream_id
        self._next_stream_id += 2
        st = MuxStream(self, sid)
        self.streams[sid] = st
        payload = struct.pack("!I", sid)
        self._pending_opens[sid] = (bytes([FT_OPEN_BROKER]) + payload, time.monotonic(), 0)
        self._send_frame(FT_OPEN_BROKER, payload)
        try:
            await asyncio.wait_for(st.open_fut, timeout=timeout)
            return st
        except Exception:
            self._pending_opens.pop(sid, None)
            self.streams.pop(sid, None)
            raise

    async def bridge_asyncio_streams(
        self,
        mux_stream: MuxStream,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
    ) -> None:
        """Pipe bidirectional bytes between an `asyncio` TCP/Unix stream and a `MuxStream`."""

        async def _tcp_to_mux() -> None:
            try:
                while not self.closed and not mux_stream.tx_fin_sent:
                    chunk = await reader.read(32768)
                    if not chunk:
                        mux_stream.send_fin()
                        break
                    await mux_stream.write(chunk)
            except Exception:
                mux_stream.abort(send_rst=True)

        async def _mux_to_tcp() -> None:
            try:
                while not self.closed:
                    chunk = await mux_stream.read()
                    if not chunk:
                        try:
                            if writer.can_write_eof():
                                writer.write_eof()
                        except Exception:
                            pass
                        break
                    writer.write(chunk)
                    await writer.drain()
            except Exception:
                mux_stream.abort(send_rst=True)

        try:
            await asyncio.gather(_tcp_to_mux(), _mux_to_tcp(), return_exceptions=True)
        finally:
            try:
                writer.close()
            except Exception:
                pass

    def close(self, send_bye: bool = True) -> None:
        if self.closed:
            return
        if send_bye and self.peer_addr and self.transport:
            try:
                self._send_frame(FT_BYE, b"")
            except Exception:
                pass
        self.closed = True
        if self._ticker_task and not self._ticker_task.done():
            self._ticker_task.cancel()
        for st in list(self.streams.values()):
            st.abort(send_rst=False)
        self.streams.clear()
        self._pending_opens.clear()
        if self.transport:
            try:
                self.transport.close()
            except Exception:
                pass

    # ------------------------------------------------------------------
    # Internal framing, SACK, roaming & retransmission loop
    # ------------------------------------------------------------------

    def _refresh_cached_ports_bg(self) -> None:
        try:
            self._cached_ports = scan_listening_dev_ports()
        except Exception:
            pass

    def _update_rtt(self, sample_ms: float) -> None:
        if 0.05 <= sample_ms <= 10_000.0:
            self.srtt_ms = 0.75 * self.srtt_ms + 0.25 * sample_ms

    def _sendto_encrypted(self, body: bytes, addr: tuple[str, int]) -> None:
        if self.closed or not self.transport:
            return
        try:
            pkt = self.cipher.seal(body)
            self.transport.sendto(pkt, addr)
        except Exception:
            pass

    def _send_frame(self, ftype: int, payload: bytes) -> None:
        if self.peer_addr:
            self._sendto_encrypted(bytes([ftype]) + payload, self.peer_addr)

    def _send_data_frame(self, stream_id: int, seq: int, chunk: bytes) -> None:
        self._send_frame(FT_DATA, struct.pack("!II", stream_id, seq) + chunk)

    def _send_ack_for(self, st: MuxStream) -> None:
        cum = st.rx_cum_ack
        bits = 0
        if st.rx_ooo:
            for oseq in st.rx_ooo:
                idx = oseq - cum - 2
                if 0 <= idx < 64:
                    bits |= 1 << idx
        self._send_frame(FT_ACK, struct.pack("!IIQ", st.stream_id, cum, bits))

    def _on_datagram(self, data: bytes, addr: tuple[str, int]) -> None:
        if self.closed:
            return
        opened = self.cipher.open(data)
        if opened is None:
            return
        _nonce, body = opened
        if not body:
            return
        self.last_rx_mono = time.monotonic()

        # Roam-safe peer mobility:
        # - Remote server (`not is_client`) follows client NAT/Wi-Fi port changes immediately.
        # - Client (`is_client`) locks onto the fastest `hole_punch` winner and ignores
        #   late `FT_PUNCH`/`FT_PUNCH_ACK` packets arriving later from slower STUN hairpin paths.
        ftype = body[0]
        pl = body[1:]
        if self.is_client and self.peer_addr is not None and ftype in (FT_PUNCH, FT_PUNCH_ACK):
            if not any(not w.done() for w in self._punch_waiters):
                return
        if self.peer_addr != addr:
            if self.peer_addr is not None and ftype not in (FT_PUNCH, FT_PUNCH_ACK):
                self.roam_count += 1
            if self.peer_addr is None or not self.is_client or ftype not in (FT_PUNCH, FT_PUNCH_ACK):
                self.peer_addr = addr

        if ftype == FT_PUNCH and len(pl) >= 8:
            echo_ts = pl[:8]
            kind_bytes = pl[8:]
            self._sendto_encrypted(bytes([FT_PUNCH_ACK]) + echo_ts + kind_bytes, addr)
            return

        if ftype == FT_PUNCH_ACK and len(pl) >= 8:
            sent_us = struct.unpack("!Q", pl[:8])[0]
            rtt_ms = max(0.1, (int(time.monotonic() * 1_000_000) - sent_us) / 1000.0)
            kind = pl[8:].decode("utf-8", errors="replace") or "stun-p2p"
            self.peer_addr = addr
            self.active_path_kind = kind
            self.srtt_ms = rtt_ms
            for w in list(self._punch_waiters):
                if not w.done():
                    w.set_result((kind, round(rtt_ms, 2)))
            return

        if ftype == FT_PING and len(pl) >= 8:
            extra = b""
            if not self.is_client:
                if self._cached_ports:
                    limit = len(self._cached_ports)
                    while limit > 0:
                        raw_p = json.dumps(
                            self._cached_ports[:limit], separators=(",", ":")
                        ).encode("utf-8")
                        comp = b"Z" + zlib.compress(raw_p, level=6)
                        if len(comp) <= 1050:
                            extra = comp
                            break
                        limit = max(0, limit // 2) if limit > 8 else (limit - 2)
                now = time.monotonic()
                if now - self.last_port_scan_mono > 3.0:
                    self.last_port_scan_mono = now
                    self.loop.run_in_executor(None, self._refresh_cached_ports_bg)
            self._sendto_encrypted(bytes([FT_PONG]) + pl[:8] + extra, addr)
            return

        if ftype == FT_PONG and len(pl) >= 8:
            sent_us = struct.unpack("!Q", pl[:8])[0]
            rtt_ms = max(0.1, (int(time.monotonic() * 1_000_000) - sent_us) / 1000.0)
            self._update_rtt(rtt_ms)
            if len(pl) > 8 and self.on_ports_update:
                try:
                    raw_pl = (
                        zlib.decompress(pl[9:])
                        if pl[8:9] == b"Z"
                        else pl[8:]
                    )
                    ports = json.loads(raw_pl.decode("utf-8"))
                    if isinstance(ports, list):
                        self.on_ports_update(ports)
                except Exception:
                    pass
            return

        if ftype == FT_BYE:
            self.close(send_bye=False)
            if self.on_dead:
                self.on_dead()
            return

        if ftype == FT_OPEN_TCP and len(pl) >= 6 and not self.is_client:
            sid, port = struct.unpack("!IH", pl[:6])
            host = pl[6:].decode("utf-8", errors="replace")
            if sid in self.streams:
                self._send_frame(FT_OPEN_OK, struct.pack("!I", sid))
                return
            st = MuxStream(self, sid)
            self.streams[sid] = st
            self.loop.create_task(self._remote_handle_open_tcp(st, host, port))
            return

        if ftype == FT_OPEN_BROKER and len(pl) >= 4 and not self.is_client:
            sid = struct.unpack("!I", pl[:4])[0]
            if sid in self.streams:
                self._send_frame(FT_OPEN_OK, struct.pack("!I", sid))
                return
            st = MuxStream(self, sid)
            self.streams[sid] = st
            self.loop.create_task(self._remote_handle_open_broker(st))
            return

        if ftype == FT_OPEN_OK and len(pl) >= 4:
            sid = struct.unpack("!I", pl[:4])[0]
            self._pending_opens.pop(sid, None)
            st = self.streams.get(sid)
            if st and not st.open_fut.done():
                st.open_fut.set_result(True)
            return

        if ftype == FT_OPEN_ERR and len(pl) >= 4:
            sid = struct.unpack("!I", pl[:4])[0]
            msg = pl[4:].decode("utf-8", errors="replace") or "Remote connect failed"
            self._pending_opens.pop(sid, None)
            st = self.streams.pop(sid, None)
            if st and not st.open_fut.done():
                st.open_fut.set_exception(ConnectionRefusedError(msg))
            return

        if ftype == FT_DATA and len(pl) >= 8:
            sid, seq = struct.unpack("!II", pl[:8])
            st = self.streams.get(sid)
            if st:
                st.on_data(seq, pl[8:])
            else:
                self._send_frame(FT_RST, struct.pack("!I", sid))
            return

        if ftype == FT_ACK and len(pl) >= 16:
            sid, cum, bits = struct.unpack("!IIQ", pl[:16])
            st = self.streams.get(sid)
            if st:
                st.on_ack(cum, bits)
            return

        if ftype == FT_FIN and len(pl) >= 8:
            sid, fseq = struct.unpack("!II", pl[:8])
            st = self.streams.get(sid)
            if st:
                st.on_fin(fseq)
            else:
                self._send_frame(FT_FIN_ACK, struct.pack("!I", sid))
            return

        if ftype == FT_FIN_ACK and len(pl) >= 4:
            sid = struct.unpack("!I", pl[:4])[0]
            st = self.streams.get(sid)
            if st:
                st.on_fin_ack()
            return

        if ftype == FT_RST and len(pl) >= 4:
            sid = struct.unpack("!I", pl[:4])[0]
            self._pending_opens.pop(sid, None)
            st = self.streams.pop(sid, None)
            if st:
                st.abort(send_rst=False)
            return

    async def _remote_handle_open_tcp(self, st: MuxStream, host: str, port: int) -> None:
        try:
            r, w = await asyncio.wait_for(asyncio.open_connection(host, port), timeout=7.0)
        except Exception as exc:
            self.streams.pop(st.stream_id, None)
            err_b = str(exc).encode("utf-8")[:200]
            self._send_frame(FT_OPEN_ERR, struct.pack("!I", st.stream_id) + err_b)
            return
        self._send_frame(FT_OPEN_OK, struct.pack("!I", st.stream_id))
        await self.bridge_asyncio_streams(st, r, w)

    async def _remote_handle_open_broker(self, st: MuxStream) -> None:
        if not self.broker_target:
            self.streams.pop(st.stream_id, None)
            self._send_frame(FT_OPEN_ERR, struct.pack("!I", st.stream_id) + b"No remote broker")
            return
        bkind, baddr = self.broker_target
        try:
            if bkind == "tcp" or ":" in baddr and baddr.startswith("127."):
                hp = baddr.split(":", 1)
                r, w = await asyncio.wait_for(
                    asyncio.open_connection(hp[0], int(hp[1])), timeout=5.0
                )
            else:
                r, w = await asyncio.wait_for(
                    asyncio.open_unix_connection(baddr), timeout=5.0
                )
        except Exception as exc:
            self.streams.pop(st.stream_id, None)
            err_b = str(exc).encode("utf-8")[:200]
            self._send_frame(FT_OPEN_ERR, struct.pack("!I", st.stream_id) + err_b)
            return
        self._send_frame(FT_OPEN_OK, struct.pack("!I", st.stream_id))
        await self.bridge_asyncio_streams(st, r, w)

    async def _maintenance_loop(self) -> None:
        try:
            while not self.closed:
                await asyncio.sleep(0.025)
                now = time.monotonic()
                if self.idle_exit_sec > 0 and (now - self.last_rx_mono) > self.idle_exit_sec:
                    self.close(send_bye=False)
                    if self.on_dead:
                        self.on_dead()
                    return
                if self.is_client and self.peer_addr and (now - self.last_rx_mono) > 22.0:
                    self.close(send_bye=False)
                    if self.on_dead:
                        self.on_dead()
                    return

                if self.is_client and self.peer_addr and (now - self.last_ping_mono) >= 3.0:
                    self.last_ping_mono = now
                    self._send_frame(FT_PING, struct.pack("!Q", int(now * 1_000_000)))

                base_rto = max(0.030, min(0.800, (self.srtt_ms / 1000.0) * 2.4))

                # Retransmit pending stream opens
                for sid, (raw_body, ts, retries) in list(self._pending_opens.items()):
                    if now - ts >= base_rto * (1.4 ** min(retries, 6)):
                        if retries >= 16:
                            self._pending_opens.pop(sid, None)
                            st = self.streams.pop(sid, None)
                            if st and not st.open_fut.done():
                                st.open_fut.set_exception(TimeoutError("Stream open timed out"))
                        else:
                            self._pending_opens[sid] = (raw_body, now, retries + 1)
                            if self.peer_addr:
                                self._sendto_encrypted(raw_body, self.peer_addr)

                # Retransmit unacked stream data & FIN frames
                for st in list(self.streams.values()):
                    if st.closed:
                        continue
                    retransmitted = 0
                    for seq, entry in list(st.tx_unacked.items()):
                        rto = base_rto * (1.35 ** min(entry[2], 5))
                        if now - entry[1] >= rto:
                            entry[1] = now
                            entry[2] += 1
                            self._send_data_frame(st.stream_id, seq, entry[0])
                            retransmitted += 1
                            if retransmitted >= 24:
                                break
                    if (
                        st.tx_fin_sent
                        and not st.tx_fin_acked
                        and (now - st.tx_fin_ts) >= max(0.06, base_rto * 1.5)
                    ):
                        st.tx_fin_ts = now
                        self._send_frame(FT_FIN, struct.pack("!II", st.stream_id, st.tx_fin_seq))
        except asyncio.CancelledError:
            return


# ---------------------------------------------------------------------------
# Remote Ephemeral P2P Agent Entrypoint (`python3 - --remote-agent`)
# ---------------------------------------------------------------------------


def _run_remote_agent_cli() -> int:
    raw_cfg = os.environ.get("EGFX_P2P_AGENT_CFG") or "{}"
    cfg = json.loads(raw_cfg)
    psk_hex = str(cfg["psk"])
    session_tag = int(cfg["session_tag"])
    enable_stun = bool(cfg.get("enable_stun", True))
    idle_sec = float(cfg.get("idle_timeout", 75.0))
    client_cands = cfg.get("client_candidates") or []
    broker_transport = str(cfg.get("broker_transport") or "")
    broker_addr = str(cfg.get("broker_address") or "")
    btarget = (broker_transport, broker_addr) if broker_addr else None

    sock = create_bound_udp_socket("0.0.0.0", 0)
    cands = gather_udp_candidates(sock, enable_stun=enable_stun, stun_timeout=0.95)
    remote_nat = "unknown"
    for rc in cands:
        if rc.get("kind") == "stun-p2p" and rc.get("nat_type"):
            remote_nat = str(rc["nat_type"])
            break
    dev_ports = scan_listening_dev_ports()
    custom_hosts = harvest_custom_etc_hosts()

    handshake_payload = {
        "ok": True,
        "agent_pid": os.getpid(),
        "nat_type": remote_nat,
        "candidates": cands,
        "dev_ports": dev_ports,
        "custom_hosts": custom_hosts,
    }

    # Fork into background on POSIX so the bootstrap SSH command returns immediately
    if hasattr(os, "fork") and not cfg.get("foreground"):
        pid = os.fork()
        if pid > 0:
            sock.close()
            handshake_payload["agent_pid"] = pid
            sys.stdout.write(json.dumps(handshake_payload) + "\n")
            sys.stdout.flush()
            return 0
        os.setsid()
        devnull = os.open(os.devnull, os.O_RDWR)
        for fd in (0, 1, 2):
            try:
                os.dup2(devnull, fd)
            except OSError:
                pass
        if devnull > 2:
            os.close(devnull)
    else:
        sys.stdout.write(json.dumps(handshake_payload) + "\n")
        sys.stdout.flush()

    async def _serve() -> None:
        loop = asyncio.get_running_loop()
        stop_ev = asyncio.Event()
        cipher = PacketCipher(psk_hex, session_tag, is_client=False)
        mux = UdpMuxSession(
            loop,
            sock,
            cipher,
            is_client=False,
            broker_target=btarget,
            on_dead=stop_ev.set,
            idle_exit_sec=idle_sec,
        )
        await mux.start()
        client_stun_ip = ""
        client_nat = str(cfg.get("client_nat") or "unknown")
        for c in client_cands:
            if c.get("kind") == "stun-p2p" and c.get("ip"):
                client_stun_ip = str(c["ip"])
                if client_nat == "unknown" and c.get("nat_type"):
                    client_nat = str(c["nat_type"])
                break

        # 1. Standard direct reverse hole-punch bursts toward reported client candidates
        for _ in range(3):
            if mux.peer_addr is not None:
                break
            now_us = int(time.monotonic() * 1_000_000)
            for c in client_cands:
                cip = str(c.get("ip") or "")
                cport = int(c.get("port") or 0)
                ckind = str(c.get("kind") or "stun-p2p")
                if cip and cport > 0:
                    mux._sendto_encrypted(
                        bytes([FT_PUNCH]) + struct.pack("!Q", now_us) + ckind.encode("utf-8"),
                        (cip, cport),
                    )
            await asyncio.sleep(0.04)

        # 2. Birthday-Paradox Cone pinhole spray when client is behind Symmetric CGNAT (e.g. 5G hotspot)
        if (
            mux.peer_addr is None
            and client_stun_ip
            and remote_nat in ("cone", "unknown")
            and client_nat in ("symmetric", "unknown")
        ):
            rng = random.Random()
            for _wave in range(2):
                if mux.peer_addr is not None:
                    break
                spray_ports = rng.sample(range(1024, 65535), 720)
                now_us = int(time.monotonic() * 1_000_000)
                pbody = bytes([FT_PUNCH]) + struct.pack("!Q", now_us) + b"stun-p2p"
                for idx, sp in enumerate(spray_ports):
                    if mux.peer_addr is not None:
                        break
                    mux._sendto_encrypted(pbody, (client_stun_ip, sp))
                    if idx % 64 == 63:
                        await asyncio.sleep(0.006)
                await asyncio.sleep(0.35)

        await stop_ev.wait()
        mux.close(send_bye=False)

    try:
        asyncio.run(_serve())
    except Exception:
        pass
    return 0


if __name__ == "__main__":
    if "--remote-agent" in sys.argv:
        raise SystemExit(_run_remote_agent_cli())
