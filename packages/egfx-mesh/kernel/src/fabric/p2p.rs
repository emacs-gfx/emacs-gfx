//! Native Rust Multi-path P2P UDP hole-punching, IND-CCA2 packet cipher,
//! 64-packet SACK stream multiplexer (`UdpMuxSession`), Smart Split-Tunneling,
//! and remote dev-port discovery (100% bit-compatible with `p2p_transport.py`).

use blake2::digest::typenum::{U16, U64};
use blake2::digest::Mac as BlakeMac;
use blake2::Blake2bMac;
use flate2::read::ZlibDecoder;
use flate2::write::ZlibEncoder;
use flate2::Compression;
use hmac::Hmac;
use rand::RngCore;
use serde_json::{json, Value};
use sha2::Sha256;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, ToSocketAddrs, UdpSocket as StdUdpSocket};
use std::path::Path;
use std::process::Command as StdCommand;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpStream, UdpSocket};
use tokio::sync::{mpsc, oneshot, Mutex, Notify};

pub const PKT_MAGIC: [u8; 2] = *b"EG";
pub const PROTO_VER: u8 = 1;
pub const HDR_LEN: usize = 16; // magic(2) + ver(1) + flags(1) + tag(4) + nonce(8)
pub const MAC_LEN: usize = 16;
pub const MAX_CHUNK: usize = 1140;
pub const MAX_INFLIGHT: usize = 192;

pub const FT_PUNCH: u8 = 0x01;
pub const FT_PUNCH_ACK: u8 = 0x02;
pub const FT_PING: u8 = 0x03;
pub const FT_PONG: u8 = 0x04;
pub const FT_BYE: u8 = 0x05;

pub const FT_OPEN_TCP: u8 = 0x10;
pub const FT_OPEN_BROKER: u8 = 0x11;
pub const FT_OPEN_OK: u8 = 0x12;
pub const FT_OPEN_ERR: u8 = 0x13;

pub const FT_DATA: u8 = 0x20;
pub const FT_ACK: u8 = 0x21;
pub const FT_FIN: u8 = 0x22;
pub const FT_RST: u8 = 0x23;
pub const FT_FIN_ACK: u8 = 0x24;

pub const STUN_SERVERS: &[(&str, u16)] = &[
    ("stun.miwifi.com", 3478),
    ("stun.cloudflare.com", 3478),
    ("stun.l.google.com", 19302),
];
const STUN_MAGIC_COOKIE: u32 = 0x2112_A442;

const PRIVATE_TLD_SUFFIXES: &[&str] = &[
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
];

const PRIORITY_DEV_PORTS: &[u16] = &[
    80, 443, 3000, 3001, 3002, 4000, 4173, 4200, 4321, 5000, 5001, 5173, 5174, 5500, 6006, 7860,
    8000, 8001, 8008, 8080, 8081, 8088, 8443, 8787, 8888, 9000, 9090,
];

const IGNORED_SYSTEM_PORTS: &[u16] = &[22, 53, 68, 111, 123, 137, 138, 139, 445, 631, 5353];

// ---------------------------------------------------------------------------
// IND-CCA2 Packet Cipher (HMAC-SHA256 KDF + BLAKE2b-CTR + BLAKE2b-128-MAC)
// ---------------------------------------------------------------------------

fn derive_subkey(psk: &[u8], label: &[u8]) -> [u8; 32] {
    type HmacSha256 = Hmac<Sha256>;
    let mut mac = <HmacSha256 as BlakeMac>::new_from_slice(psk).expect("HMAC accepts any key size");
    BlakeMac::update(&mut mac, label);
    let bytes = BlakeMac::finalize(mac).into_bytes();
    let mut out = [0u8; 32];
    out.copy_from_slice(&bytes);
    out
}

fn xor_keystream_in_place(buf: &mut [u8], enc_key: &[u8; 32], nonce8: &[u8; 8]) {
    if buf.is_empty() {
        return;
    }
    let mut person = [0u8; 16];
    person[..8].copy_from_slice(b"egfx-ctr");
    let blocks = (buf.len() + 63) >> 6;
    for idx in 0..blocks {
        let mut mac =
            Blake2bMac::<U64>::new_with_salt_and_personal(enc_key, &[], &person).expect("blake2b");
        let mut ctr_in = [0u8; 12];
        ctr_in[..8].copy_from_slice(nonce8);
        ctr_in[8..12].copy_from_slice(&(idx as u32).to_be_bytes());
        BlakeMac::update(&mut mac, &ctr_in);
        let ks = BlakeMac::finalize(mac).into_bytes();
        let start = idx * 64;
        let end = (start + 64).min(buf.len());
        for i in start..end {
            buf[i] ^= ks[i - start];
        }
    }
}

fn compute_blake2b_mac16(mac_key: &[u8; 32], hdr: &[u8], ct: &[u8]) -> [u8; MAC_LEN] {
    let mut person = [0u8; 16];
    person[..8].copy_from_slice(b"egfx-mac");
    let mut mac =
        Blake2bMac::<U16>::new_with_salt_and_personal(mac_key, &[], &person).expect("blake2b-128");
    BlakeMac::update(&mut mac, hdr);
    BlakeMac::update(&mut mac, ct);
    let raw = BlakeMac::finalize(mac).into_bytes();
    let mut tag = [0u8; MAC_LEN];
    tag.copy_from_slice(&raw);
    tag
}

fn constant_time_eq16(a: &[u8], b: &[u8; MAC_LEN]) -> bool {
    if a.len() != MAC_LEN {
        return false;
    }
    let mut diff = 0u8;
    for i in 0..MAC_LEN {
        diff |= a[i] ^ b[i];
    }
    diff == 0
}

pub fn decode_hex(s: &str) -> Result<Vec<u8>, String> {
    let trimmed = s.trim();
    if trimmed.len() % 2 != 0 {
        return Err("invalid odd-length hex string".to_string());
    }
    let mut out = Vec::with_capacity(trimmed.len() / 2);
    let bytes = trimmed.as_bytes();
    for i in (0..bytes.len()).step_by(2) {
        let hi = hex_nibble(bytes[i]).ok_or("invalid hex char")?;
        let lo = hex_nibble(bytes[i + 1]).ok_or("invalid hex char")?;
        out.push((hi << 4) | lo);
    }
    Ok(out)
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Directional AEAD packet protector with 64-packet sliding anti-replay window.
pub struct PacketCipher {
    session_tag: u32,
    tx_enc: [u8; 32],
    tx_mac: [u8; 32],
    rx_enc: [u8; 32],
    rx_mac: [u8; 32],
    tx_nonce: u64,
    rx_max_nonce: u64,
    rx_bitmap: u64,
}

impl PacketCipher {
    pub fn new(psk_hex: &str, session_tag: u32, is_client: bool) -> Result<Self, String> {
        let psk = decode_hex(psk_hex)?;
        if psk.len() < 16 {
            return Err("PSK must be at least 128 bits".to_string());
        }
        let (tx_enc, tx_mac, rx_enc, rx_mac) = if is_client {
            (
                derive_subkey(&psk, b"egfx-p2p-v1-c2s-enc"),
                derive_subkey(&psk, b"egfx-p2p-v1-c2s-mac"),
                derive_subkey(&psk, b"egfx-p2p-v1-s2c-enc"),
                derive_subkey(&psk, b"egfx-p2p-v1-s2c-mac"),
            )
        } else {
            (
                derive_subkey(&psk, b"egfx-p2p-v1-s2c-enc"),
                derive_subkey(&psk, b"egfx-p2p-v1-s2c-mac"),
                derive_subkey(&psk, b"egfx-p2p-v1-c2s-enc"),
                derive_subkey(&psk, b"egfx-p2p-v1-c2s-mac"),
            )
        };
        Ok(Self {
            session_tag,
            tx_enc,
            tx_mac,
            rx_enc,
            rx_mac,
            tx_nonce: 0,
            rx_max_nonce: 0,
            rx_bitmap: 0,
        })
    }

    pub fn seal(&mut self, plaintext: &[u8], flags: u8) -> Vec<u8> {
        self.tx_nonce = self.tx_nonce.wrapping_add(1);
        let nonce = self.tx_nonce;
        let nonce_bytes = nonce.to_be_bytes();

        let mut out = Vec::with_capacity(HDR_LEN + plaintext.len() + MAC_LEN);
        out.extend_from_slice(&PKT_MAGIC);
        out.push(PROTO_VER);
        out.push(flags);
        out.extend_from_slice(&self.session_tag.to_be_bytes());
        out.extend_from_slice(&nonce_bytes);
        out.extend_from_slice(plaintext);

        xor_keystream_in_place(&mut out[HDR_LEN..], &self.tx_enc, &nonce_bytes);
        let tag = compute_blake2b_mac16(&self.tx_mac, &out[..HDR_LEN], &out[HDR_LEN..]);
        out.extend_from_slice(&tag);
        out
    }

    pub fn open(&mut self, packet: &[u8]) -> Option<(u64, Vec<u8>)> {
        if packet.len() < HDR_LEN + MAC_LEN {
            return None;
        }
        let hdr = &packet[..HDR_LEN];
        if hdr[0..2] != PKT_MAGIC || hdr[2] != PROTO_VER {
            return None;
        }
        let stag = u32::from_be_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]);
        if stag != self.session_tag {
            return None;
        }
        let mut nonce_bytes = [0u8; 8];
        nonce_bytes.copy_from_slice(&hdr[8..16]);
        let nonce = u64::from_be_bytes(nonce_bytes);
        if nonce == 0 {
            return None;
        }
        if nonce <= self.rx_max_nonce {
            let diff = self.rx_max_nonce - nonce;
            if diff >= 64 || (self.rx_bitmap & (1u64 << diff)) != 0 {
                return None;
            }
        }
        let ct_end = packet.len() - MAC_LEN;
        let ct = &packet[HDR_LEN..ct_end];
        let got_tag = &packet[ct_end..];
        let exp_tag = compute_blake2b_mac16(&self.rx_mac, hdr, ct);
        if !constant_time_eq16(got_tag, &exp_tag) {
            return None;
        }

        if nonce > self.rx_max_nonce {
            let shift = nonce - self.rx_max_nonce;
            self.rx_bitmap = if shift < 64 {
                (self.rx_bitmap << shift) | 1
            } else {
                1
            };
            self.rx_max_nonce = nonce;
        } else {
            let diff = self.rx_max_nonce - nonce;
            self.rx_bitmap |= 1u64 << diff;
        }

        let mut pt = ct.to_vec();
        xor_keystream_in_place(&mut pt, &self.rx_enc, &nonce_bytes);
        Some((nonce, pt))
    }
}

// ---------------------------------------------------------------------------
// Candidate Discovery, STUN, Split-Tunneling & Dev-Port Discovery
// ---------------------------------------------------------------------------

pub fn classify_ipv4_kind(addr: Ipv4Addr) -> Option<&'static str> {
    if addr.is_loopback() || addr.is_multicast() || addr.is_unspecified() || addr.is_link_local() {
        return None;
    }
    let oct = addr.octets();
    // Exclude SingBox / Clash TUN FakeIP 198.18.0.0/15
    if oct[0] == 198 && (oct[1] & 0xFE) == 18 {
        return None;
    }
    // Tailscale / CGNAT 100.64.0.0/10
    if oct[0] == 100 && (oct[1] & 0xC0) == 64 {
        return Some("tailnet");
    }
    if addr.is_private() {
        return Some("lan");
    }
    Some("public")
}

fn is_virtual_iface(name: &str) -> bool {
    let low = name.to_ascii_lowercase();
    const PREFIXES: &[&str] = &[
        "lo", "utun", "tun", "tap", "docker", "br-", "lzc-", "veth", "virbr", "vmnet", "vboxnet",
        "awdl", "llw", "anpi", "bridge", "gif", "stf",
    ];
    PREFIXES.iter().any(|p| low.starts_with(p))
}

pub fn discover_local_ipv4s() -> Vec<(String, &'static str)> {
    let mut seen: BTreeMap<String, &'static str> = BTreeMap::new();

    if cfg!(target_os = "linux") {
        if let Ok(out) = StdCommand::new("ip")
            .args(["-4", "-o", "addr", "show"])
            .output()
        {
            let text = String::from_utf8_lossy(&out.stdout);
            for ln in text.lines() {
                let cols: Vec<&str> = ln.split_whitespace().collect();
                if cols.len() < 4 {
                    continue;
                }
                let ifname = cols[1].trim_end_matches(':');
                if is_virtual_iface(ifname) && !ifname.starts_with("tailscale") {
                    continue;
                }
                if let Some(pos) = cols.iter().position(|&c| c == "inet") {
                    if let Some(cidr) = cols.get(pos + 1) {
                        let ip_str = cidr.split('/').next().unwrap_or("");
                        if let Ok(ipv4) = ip_str.parse::<Ipv4Addr>() {
                            if let Some(kind) = classify_ipv4_kind(ipv4) {
                                seen.entry(ip_str.to_string()).or_insert(kind);
                            }
                        }
                    }
                }
            }
        }
    } else if let Ok(out) = StdCommand::new("ifconfig").output() {
        let text = String::from_utf8_lossy(&out.stdout);
        let mut cur_if = String::new();
        for ln in text.lines() {
            if !ln.is_empty() && !ln.starts_with(char::is_whitespace) && ln.contains(':') {
                cur_if = ln.split(':').next().unwrap_or("").trim().to_string();
            }
            let cols: Vec<&str> = ln.split_whitespace().collect();
            if let Some(pos) = cols.iter().position(|&c| c == "inet") {
                if let Some(ip_str) = cols.get(pos + 1) {
                    if let Ok(ipv4) = ip_str.parse::<Ipv4Addr>() {
                        if let Some(kind) = classify_ipv4_kind(ipv4) {
                            if is_virtual_iface(&cur_if) && kind != "tailnet" {
                                continue;
                            }
                            seen.entry((*ip_str).to_string()).or_insert(kind);
                        }
                    }
                }
            }
        }
    }

    if seen.is_empty() {
        for target in [
            "100.100.100.100:80",
            "192.168.31.1:80",
            "223.5.5.5:80",
            "8.8.8.8:80",
        ] {
            if let Ok(sk) = StdUdpSocket::bind("0.0.0.0:0") {
                if sk.connect(target).is_ok() {
                    if let Ok(SocketAddr::V4(local)) = sk.local_addr() {
                        if let Some(kind) = classify_ipv4_kind(*local.ip()) {
                            seen.entry(local.ip().to_string()).or_insert(kind);
                        }
                    }
                }
            }
        }
    }

    let mut list: Vec<(String, &'static str)> = seen.into_iter().collect();
    list.sort_by_key(|(_, k)| match *k {
        "tailnet" => 0,
        "lan" => 1,
        _ => 2,
    });
    list
}

pub fn build_stun_binding_request(tx_id: &[u8; 12]) -> [u8; 20] {
    let mut pkt = [0u8; 20];
    pkt[0..2].copy_from_slice(&0x0001u16.to_be_bytes());
    pkt[2..4].copy_from_slice(&0u16.to_be_bytes());
    pkt[4..8].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
    pkt[8..20].copy_from_slice(tx_id);
    pkt
}

pub fn parse_stun_binding_response(data: &[u8], expected_tx_id: &[u8; 12]) -> Option<(String, u16)> {
    if data.len() < 20 {
        return None;
    }
    let msg_type = u16::from_be_bytes([data[0], data[1]]);
    let msg_len = u16::from_be_bytes([data[2], data[3]]) as usize;
    let cookie = u32::from_be_bytes([data[4], data[5], data[6], data[7]]);
    if msg_type != 0x0101 || cookie != STUN_MAGIC_COOKIE || &data[8..20] != expected_tx_id {
        return None;
    }
    let mut pos = 20usize;
    let end = data.len().min(20 + msg_len);
    let mut fallback = None;
    while pos + 4 <= end {
        let attr_type = u16::from_be_bytes([data[pos], data[pos + 1]]);
        let attr_len = u16::from_be_bytes([data[pos + 2], data[pos + 3]]) as usize;
        if pos + 4 + attr_len > end {
            break;
        }
        let val = &data[pos + 4..pos + 4 + attr_len];
        pos += 4 + ((attr_len + 3) & !3);
        if val.len() < 8 || val[1] != 0x01 {
            continue;
        }
        if attr_type == 0x0020 {
            let xport = u16::from_be_bytes([val[2], val[3]]) ^ ((STUN_MAGIC_COOKIE >> 16) as u16);
            let xip = u32::from_be_bytes([val[4], val[5], val[6], val[7]]) ^ STUN_MAGIC_COOKIE;
            let ip = Ipv4Addr::from(xip);
            return Some((ip.to_string(), xport));
        } else if attr_type == 0x0001 {
            let mport = u16::from_be_bytes([val[2], val[3]]);
            let ip = Ipv4Addr::new(val[4], val[5], val[6], val[7]);
            fallback = Some((ip.to_string(), mport));
        }
    }
    fallback
}

pub fn probe_stun_nat_profile(
    sock: &StdUdpSocket,
    timeout_sec: f64,
) -> (Option<(String, u16)>, &'static str) {
    if timeout_sec <= 0.0 {
        return (None, "unknown");
    }
    let _ = sock.set_read_timeout(Some(Duration::from_millis(55)));
    let mut tx_ids: Vec<([u8; 12], String)> = Vec::new();
    for (host, port) in STUN_SERVERS {
        if let Ok(mut addrs) = (*host, *port).to_socket_addrs() {
            if let Some(addr) = addrs.find(|a| a.is_ipv4()) {
                let mut tx = [0u8; 12];
                rand::thread_rng().fill_bytes(&mut tx);
                if sock.send_to(&build_stun_binding_request(&tx), addr).is_ok() {
                    tx_ids.push((tx, format!("{host}:{port}")));
                }
            }
        }
    }
    if tx_ids.is_empty() {
        return (None, "unknown");
    }

    let mut deadline = Instant::now() + Duration::from_secs_f64(timeout_sec);
    let mut results: Vec<(String, (String, u16))> = Vec::new();
    let mut seen_srv = HashSet::new();
    let mut buf = [0u8; 2048];

    while Instant::now() < deadline {
        if results.len() == 1 {
            let cap = Instant::now() + Duration::from_millis(160);
            if cap < deadline {
                deadline = cap;
            }
        }
        let Ok((n, _)) = sock.recv_from(&mut buf) else {
            continue;
        };
        for (tx, tag) in &tx_ids {
            if seen_srv.contains(tag) {
                continue;
            }
            if let Some(mapped) = parse_stun_binding_response(&buf[..n], tx) {
                seen_srv.insert(tag.clone());
                results.push((tag.clone(), mapped));
                break;
            }
        }
        if results.len() >= 2 {
            break;
        }
    }

    if results.is_empty() {
        return (None, "unknown");
    }
    let primary = results[0].1.clone();
    let nat = if results.len() >= 2 {
        if results[0].1 .1 == results[1].1 .1 {
            "cone"
        } else {
            "symmetric"
        }
    } else {
        "unknown"
    };
    (Some(primary), nat)
}

pub fn gather_udp_candidates(sock: &StdUdpSocket, enable_stun: bool) -> Vec<Value> {
    let local_port = sock.local_addr().map(|a| a.port()).unwrap_or(0);
    let mut cands = Vec::new();
    let mut seen = HashSet::new();
    for (ip, kind) in discover_local_ipv4s() {
        if seen.insert((ip.clone(), local_port)) {
            cands.push(json!({
                "ip": ip,
                "port": local_port,
                "kind": format!("{kind}-p2p"),
            }));
        }
    }
    if enable_stun {
        let t = if cands.is_empty() { 0.85 } else { 0.32 };
        let (srflx, nat) = probe_stun_nat_profile(sock, t);
        if let Some((sip, sport)) = srflx {
            if seen.insert((sip.clone(), sport)) {
                cands.push(json!({
                    "ip": sip,
                    "port": sport,
                    "kind": "stun-p2p",
                    "nat_type": nat,
                }));
            }
        }
    }
    cands
}

pub fn harvest_custom_etc_hosts(hosts_path: &Path) -> Vec<String> {
    let ignore: HashSet<&str> = [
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
    ]
    .into_iter()
    .collect();

    let Ok(text) = std::fs::read_to_string(hosts_path) else {
        return Vec::new();
    };
    let mut found = Vec::new();
    let mut seen = HashSet::new();
    for raw_line in text.lines() {
        let line = raw_line.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() < 2 {
            continue;
        }
        for name in &parts[1..] {
            let low = name.trim_matches('.').to_ascii_lowercase();
            if low.is_empty() || ignore.contains(low.as_str()) || !seen.insert(low.clone()) {
                continue;
            }
            found.push(low);
            if found.len() >= 128 {
                return found;
            }
        }
    }
    found
}

/// Smart Split-Tunneling decision engine (`"split"` vs `"full"`).
pub fn should_route_via_remote(
    host: &str,
    egress_mode: &str,
    remote_hostname: &str,
    custom_hosts: &HashSet<String>,
) -> bool {
    if egress_mode == "full" {
        return true;
    }
    let h = host
        .trim()
        .trim_matches(|c| c == '[' || c == ']')
        .trim_end_matches('.')
        .to_ascii_lowercase();
    if h.is_empty() {
        return false;
    }
    if h.ends_with(".mgr") && !custom_hosts.contains(&h) {
        return false;
    }
    if matches!(h.as_str(), "localhost" | "127.0.0.1" | "::1") || custom_hosts.contains(&h) {
        return true;
    }
    if !remote_hostname.is_empty() && h == remote_hostname.trim_end_matches('.').to_ascii_lowercase()
    {
        return true;
    }
    if let Ok(ip) = h.parse::<IpAddr>() {
        return match ip {
            IpAddr::V4(v4) => {
                let oct = v4.octets();
                v4.is_loopback()
                    || v4.is_private()
                    || v4.is_link_local()
                    || (oct[0] == 100 && (oct[1] & 0xC0) == 64)
            }
            IpAddr::V6(v6) => {
                v6.is_loopback() || ((v6.segments()[0] & 0xFE00) == 0xFC00)
            }
        };
    }
    if !h.contains('.') {
        return true;
    }
    PRIVATE_TLD_SUFFIXES.iter().any(|sfx| h.ends_with(sfx))
}

/// Discover listening TCP web/dev ports on Linux (`/proc/net/tcp*`) or macOS/BSD (`lsof`),
/// filtering out anonymous ephemeral ports.
pub fn scan_listening_dev_ports(exclude_ports: &HashSet<u16>) -> Vec<Value> {
    let mut excl: HashSet<u16> = IGNORED_SYSTEM_PORTS.iter().copied().collect();
    excl.extend(exclude_ports.iter().copied());
    let priority: HashSet<u16> = PRIORITY_DEV_PORTS.iter().copied().collect();
    let mut by_port: BTreeMap<u16, (String, String)> = BTreeMap::new(); // port -> (bind, proc)

    if cfg!(target_os = "linux") && Path::new("/proc/net/tcp").is_file() {
        let ephem_low: u16 = std::fs::read_to_string("/proc/sys/net/ipv4/ip_local_port_range")
            .ok()
            .and_then(|s| s.split_whitespace().next()?.parse::<u16>().ok())
            .unwrap_or(32768);

        let mut inode_proc: HashMap<String, String> = HashMap::new();
        if let Ok(rd) = std::fs::read_dir("/proc") {
            for ent in rd.flatten() {
                let fname = ent.file_name();
                let Some(pid_s) = fname.to_str() else {
                    continue;
                };
                if !pid_s.chars().all(|c| c.is_ascii_digit()) {
                    continue;
                }
                let fd_dir = format!("/proc/{pid_s}/fd");
                let Ok(fds) = std::fs::read_dir(&fd_dir) else {
                    continue;
                };
                let mut comm = String::new();
                for fd in fds.flatten() {
                    if let Ok(link) = std::fs::read_link(fd.path()) {
                        let ls = link.to_string_lossy();
                        if let Some(ino) = ls.strip_prefix("socket:[").and_then(|x| x.strip_suffix(']')) {
                            if comm.is_empty() {
                                comm = std::fs::read_to_string(format!("/proc/{pid_s}/comm"))
                                    .unwrap_or_default()
                                    .trim()
                                    .to_string();
                                if comm.is_empty() {
                                    comm = "proc".to_string();
                                }
                            }
                            inode_proc.insert(ino.to_string(), comm.clone());
                        }
                    }
                }
            }
        }

        for (pfile, is_v6) in [("/proc/net/tcp", false), ("/proc/net/tcp6", true)] {
            let Ok(txt) = std::fs::read_to_string(pfile) else {
                continue;
            };
            for ln in txt.lines().skip(1) {
                let cols: Vec<&str> = ln.split_whitespace().collect();
                if cols.len() < 10 || cols[3] != "0A" {
                    continue;
                }
                let Some((addr_hex, port_hex)) = cols[1].split_once(':') else {
                    continue;
                };
                let Ok(port) = u16::from_str_radix(port_hex, 16) else {
                    continue;
                };
                if port == 0 || excl.contains(&port) {
                    continue;
                }
                let proc_name = inode_proc.get(cols[9]).cloned().unwrap_or_default();
                if port >= ephem_low && !priority.contains(&port) && proc_name.is_empty() {
                    continue;
                }
                let bind_str = if !is_v6 && addr_hex.len() == 8 {
                    if let Ok(le) = u32::from_str_radix(addr_hex, 16) {
                        Ipv4Addr::from(le.swap_bytes()).to_string()
                    } else {
                        "0.0.0.0".to_string()
                    }
                } else if is_v6
                    && addr_hex.starts_with("0000000000000000")
                    && addr_hex.ends_with("01000000")
                {
                    "::1".to_string()
                } else if is_v6 {
                    "::".to_string()
                } else {
                    "0.0.0.0".to_string()
                };

                let replace = match by_port.get(&port) {
                    None => true,
                    Some((_, prev_p)) => prev_p.is_empty() && !proc_name.is_empty(),
                };
                if replace {
                    by_port.insert(port, (bind_str, proc_name));
                }
            }
        }
    } else if let Ok(out) = StdCommand::new("lsof")
        .args(["-nP", "-iTCP", "-sTCP:LISTEN"])
        .output()
    {
        let txt = String::from_utf8_lossy(&out.stdout);
        for ln in txt.lines().skip(1) {
            let cols: Vec<&str> = ln.split_whitespace().collect();
            if cols.len() < 9 {
                continue;
            }
            let proc_name = cols[0].to_string();
            let name_col = cols[8];
            if let Some((bind_raw, port_s)) = name_col.rsplit_once(':') {
                if let Ok(port) = port_s.parse::<u16>() {
                    if port == 0 || excl.contains(&port) {
                        continue;
                    }
                    if port >= 49152 && !priority.contains(&port) {
                        continue;
                    }
                    by_port.entry(port).or_insert_with(|| {
                        (
                            bind_raw.trim_matches(|c| c == '[' || c == ']').to_string(),
                            proc_name,
                        )
                    });
                }
            }
        }
    }

    const DEV_KEYWORDS: &[&str] = &[
        "python", "node", "vite", "bun", "deno", "uvicorn", "gunicorn", "cargo", "go", "ruby",
        "java", "caddy", "nginx", "httpd", "php", "next", "nuxt", "hugo", "jekyll", "llama",
        "vllm", "sglang", "syncthing", "ollama", "gradio", "streamlit", "tensorboard",
    ];
    let mut cands: Vec<(u8, u16, String, String)> = by_port
        .into_iter()
        .filter(|(_, (_, proc_name))| {
            let lp = proc_name.to_ascii_lowercase();
            lp != "ssh"
                && !lp.starts_with("egfx-mesh")
                && !lp.starts_with("egfx-browser")
                && !lp.starts_with("sshd")
                && !lp.starts_with("postgres")
                && !lp.starts_with("redis")
                && !lp.starts_with("findersyn")
                && !lp.starts_with("ardagent")
                && !lp.starts_with("controlce")
                && !lp.starts_with("rapportd")
                && !lp.starts_with("sharingd")
                && !lp.starts_with("identitys")
                && !lp.starts_with("lzc-core")
                && !lp.starts_with("netdisk")
                && !lp.starts_with("neteasemu")
        })
        .map(|(port, (bind, proc_name))| {
            let low_p = proc_name.to_ascii_lowercase();
            let tier = if priority.contains(&port) {
                0
            } else if DEV_KEYWORDS.iter().any(|k| low_p.contains(k))
                || bind == "127.0.0.1"
                || bind == "::1"
            {
                1
            } else {
                2
            };
            (tier, port, bind, proc_name)
        })
        .collect();
    cands.sort_by_key(|(tier, port, _, _)| (*tier, *port));
    cands.truncate(24);

    // Parallel cached HTTP/1.x handshake verification (`<= 75 ms` cold, `0 ms` cached):
    // eliminates non-HTTP system/daemon sockets and extracts real HTML `<title>`.
    let verified = verify_http_candidates_cached(&cands);
    verified
        .into_iter()
        .map(|(port, bind, proc_name, status, title)| {
            json!({
                "port": port,
                "bind": bind,
                "process": proc_name,
                "http_verified": true,
                "http_status": status,
                "title": title,
                "url": format!("http://localhost:{port}"),
            })
        })
        .collect()
}

type HttpProbeCacheMap = HashMap<(u16, String), (Instant, Option<(u16, String)>)>;

fn http_probe_cache() -> &'static std::sync::Mutex<HttpProbeCacheMap> {
    static CACHE: std::sync::OnceLock<std::sync::Mutex<HttpProbeCacheMap>> =
        std::sync::OnceLock::new();
    CACHE.get_or_init(|| std::sync::Mutex::new(HashMap::new()))
}

pub fn invalidate_http_probe_cache() {
    if let Ok(mut map) = http_probe_cache().lock() {
        map.clear();
    }
}

fn verify_http_candidates_cached(
    cands: &[(u8, u16, String, String)],
) -> Vec<(u16, String, String, u16, String)> {
    let now = Instant::now();
    let ttl = Duration::from_secs(20);
    let mut results: HashMap<u16, Option<(u16, String)>> = HashMap::new();
    let mut to_probe: Vec<(u16, String, String)> = Vec::new();

    if let Ok(cache) = http_probe_cache().lock() {
        for (_, port, bind, proc_name) in cands {
            let key = (*port, proc_name.clone());
            if let Some((ts, cached)) = cache.get(&key) {
                if now.duration_since(*ts) < ttl {
                    results.insert(*port, cached.clone());
                    continue;
                }
            }
            to_probe.push((*port, bind.clone(), proc_name.clone()));
        }
    }

    if !to_probe.is_empty() {
        let freshly_probed: Vec<(u16, String, Option<(u16, String)>)> = std::thread::scope(|s| {
            let handles: Vec<_> = to_probe
                .iter()
                .map(|(port, bind, proc_name)| {
                    let p = *port;
                    let b = bind.clone();
                    let pr = proc_name.clone();
                    s.spawn(move || (p, pr.clone(), probe_single_http_port(p, &b, &pr)))
                })
                .collect();
            handles
                .into_iter()
                .filter_map(|h| h.join().ok())
                .collect()
        });

        if let Ok(mut cache) = http_probe_cache().lock() {
            let stamp = Instant::now();
            for (p, pr, res) in freshly_probed {
                results.insert(p, res.clone());
                cache.insert((p, pr), (stamp, res));
            }
            if cache.len() > 256 {
                cache.retain(|_, (ts, _)| stamp.duration_since(*ts) < Duration::from_secs(120));
            }
        }
    }

    let mut out = Vec::new();
    for (_, port, bind, proc_name) in cands {
        if let Some(Some((status, title))) = results.remove(port) {
            out.push((*port, bind.clone(), proc_name.clone(), status, title));
        }
    }
    out
}

fn probe_single_http_port(port: u16, bind: &str, proc_name: &str) -> Option<(u16, String)> {
    let raw1 = send_fast_http_get(port, bind, "/")?;
    let (status1, headers1, body1) = parse_http_head_and_body(&raw1)?;
    let mut final_status = status1;
    let mut final_headers = headers1;
    let mut final_body = body1;

    if matches!(status1, 301 | 302 | 303 | 307 | 308) && extract_html_title(&final_body).is_none() {
        if let Some(loc) = extract_header_value(&final_headers, "location") {
            let next_path = if loc.starts_with('/') {
                Some(loc)
            } else if let Some(rest) = loc
                .strip_prefix(&format!("http://localhost:{port}"))
                .or_else(|| loc.strip_prefix(&format!("http://127.0.0.1:{port}")))
            {
                Some(if rest.is_empty() {
                    "/".to_string()
                } else {
                    rest.to_string()
                })
            } else {
                None
            };
            if let Some(p2) = next_path {
                if let Some(raw2) = send_fast_http_get(port, bind, &p2) {
                    if let Some((st2, h2, b2)) = parse_http_head_and_body(&raw2) {
                        final_status = st2;
                        final_headers = h2;
                        final_body = b2;
                    }
                }
            }
        }
    }

    let real_title = extract_html_title(&final_body).filter(|t| !is_generic_http_error_title(t));
    let is_json = extract_header_value(&final_headers, "content-type")
        .is_some_and(|ct| ct.to_ascii_lowercase().contains("json"));

    if final_status >= 400
        && final_status != 401
        && real_title.is_none()
        && !(is_json && matches!(final_status, 403 | 404 | 405))
    {
        return None;
    }

    let title = if let Some(t) = real_title {
        t
    } else if is_json {
        if proc_name.trim().is_empty() {
            format!("HTTP API :{port}")
        } else {
            format!("{} API", proc_name.trim())
        }
    } else if let Some(srv) = extract_header_value(&final_headers, "server") {
        let clean_srv = srv.split('/').next().unwrap_or(&srv).trim();
        if !clean_srv.is_empty() && proc_name.trim().is_empty() {
            clean_srv.to_string()
        } else if !proc_name.trim().is_empty() {
            proc_name.trim().to_string()
        } else {
            format!("Web :{port}")
        }
    } else if !proc_name.trim().is_empty() {
        proc_name.trim().to_string()
    } else {
        format!("Web :{port}")
    };

    Some((final_status, title))
}

fn is_generic_http_error_title(title: &str) -> bool {
    let low = title.trim().to_ascii_lowercase();
    low.is_empty()
        || low.starts_with("400 ")
        || low.starts_with("403 ")
        || low.starts_with("404 ")
        || low.starts_with("405 ")
        || low.starts_with("500 ")
        || low.starts_with("502 ")
        || low.starts_with("503 ")
        || low == "error"
        || low == "error response"
        || low == "not found"
        || low == "forbidden"
        || low == "bad request"
        || low.contains("plain http request was sent to https port")
}

fn send_fast_http_get(port: u16, bind: &str, path: &str) -> Option<Vec<u8>> {
    let v4 = SocketAddr::from(([127, 0, 0, 1], port));
    let v6 = SocketAddr::from(([0, 0, 0, 0, 0, 0, 0, 1], port));
    let addrs: [SocketAddr; 2] = if bind == "::1" { [v6, v4] } else { [v4, v6] };
    let mut stream = None;
    for sa in addrs {
        if let Ok(s) = std::net::TcpStream::connect_timeout(&sa, Duration::from_millis(65)) {
            stream = Some(s);
            break;
        }
    }
    let mut s = stream?;
    let _ = s.set_write_timeout(Some(Duration::from_millis(65)));
    let _ = s.set_read_timeout(Some(Duration::from_millis(75)));
    let req = format!(
        "GET {path} HTTP/1.0\r\nHost: localhost:{port}\r\nUser-Agent: egfx-mesh/1.0\r\nAccept: text/html,application/json,*/*\r\nConnection: close\r\n\r\n"
    );
    s.write_all(req.as_bytes()).ok()?;
    let mut out = Vec::with_capacity(4096);
    let mut chunk = [0u8; 2048];
    let deadline = Instant::now() + Duration::from_millis(85);
    while out.len() < 8192 && Instant::now() < deadline {
        match s.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => out.extend_from_slice(&chunk[..n]),
            Err(_) => break,
        }
    }
    if out.starts_with(b"HTTP/1.") || out.starts_with(b"HTTP/2") {
        Some(out)
    } else {
        None
    }
}

fn parse_http_head_and_body(raw: &[u8]) -> Option<(u16, String, String)> {
    let txt = String::from_utf8_lossy(raw);
    if !txt.starts_with("HTTP/1.") && !txt.starts_with("HTTP/2") {
        return None;
    }
    let (head, body) = txt
        .split_once("\r\n\r\n")
        .or_else(|| txt.split_once("\n\n"))
        .unwrap_or((&txt, ""));
    let first_line = head.lines().next()?;
    let status = first_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(200);
    Some((status, head.to_string(), body.to_string()))
}

fn extract_header_value(headers: &str, name_low: &str) -> Option<String> {
    for line in headers.lines().skip(1) {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case(name_low) {
                let val = v.trim();
                if !val.is_empty() {
                    return Some(val.to_string());
                }
            }
        }
    }
    None
}

fn extract_html_title(body: &str) -> Option<String> {
    let low = body.to_ascii_lowercase();
    let t_open = low.find("<title")?;
    let gt = body[t_open..].find('>')? + t_open + 1;
    let t_close = low[gt..].find("</title>")? + gt;
    let raw = &body[gt..t_close];
    let decoded = raw
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&apos;", "'")
        .replace("&nbsp;", " ")
        .replace("&mdash;", " - ")
        .replace("&ndash;", " - ");
    let collapsed = decoded.split_whitespace().collect::<Vec<_>>().join(" ");
    let clean = collapsed.trim();
    if clean.is_empty() {
        return None;
    }
    let chars: Vec<char> = clean.chars().collect();
    if chars.len() > 68 {
        Some(chars[..65].iter().collect::<String>() + "...")
    } else {
        Some(clean.to_string())
    }
}

pub fn compress_pong_ports(ports: &[Value]) -> Vec<u8> {
    if ports.is_empty() {
        return Vec::new();
    }
    let mut limit = ports.len();
    while limit > 0 {
        if let Ok(raw) = serde_json::to_vec(&ports[..limit]) {
            let mut enc = ZlibEncoder::new(Vec::new(), Compression::default());
            if enc.write_all(&raw).is_ok() {
                if let Ok(comp) = enc.finish() {
                    if comp.len() + 1 <= 1050 {
                        let mut out = Vec::with_capacity(1 + comp.len());
                        out.push(b'Z');
                        out.extend_from_slice(&comp);
                        return out;
                    }
                }
            }
        }
        limit = if limit > 8 {
            limit / 2
        } else {
            limit.saturating_sub(2)
        };
    }
    Vec::new()
}

pub fn decompress_pong_ports(extra: &[u8]) -> Option<Vec<Value>> {
    if extra.is_empty() {
        return None;
    }
    let raw = if extra.first() == Some(&b'Z') {
        let mut dec = ZlibDecoder::new(&extra[1..]);
        let mut out = Vec::new();
        dec.read_to_end(&mut out).ok()?;
        out
    } else {
        extra.to_vec()
    };
    serde_json::from_slice::<Vec<Value>>(&raw).ok()
}

// ---------------------------------------------------------------------------
// Multiplexed Reliable Stream Engine (`UdpMuxSession` & `MuxStreamHandle`)
// ---------------------------------------------------------------------------

struct UnackedChunk {
    payload: Vec<u8>,
    sent_at: Instant,
    retries: u32,
}

struct StreamEntry {
    open_tx: Option<oneshot::Sender<Result<(), String>>>,
    tx_seq: u32,
    tx_unacked: BTreeMap<u32, UnackedChunk>,
    tx_window_notify: Arc<Notify>,
    tx_fin_sent: bool,
    tx_fin_seq: u32,
    tx_fin_acked: bool,
    tx_fin_at: Instant,
    rx_cum_ack: u32,
    rx_ooo: BTreeMap<u32, Vec<u8>>,
    rx_tx: mpsc::UnboundedSender<Vec<u8>>,
    rx_peer_fin_seq: Option<u32>,
    rx_eof_delivered: bool,
    closed: bool,
}

pub struct MuxStreamHandle {
    pub stream_id: u32,
    mux: Arc<UdpMuxSession>,
    rx: mpsc::UnboundedReceiver<Vec<u8>>,
    window_notify: Arc<Notify>,
}

impl MuxStreamHandle {
    pub async fn write_all(&self, data: &[u8]) -> Result<(), String> {
        if data.is_empty() {
            return Ok(());
        }
        let mut pos = 0usize;
        while pos < data.len() {
            loop {
                let can_send = {
                    let st = self.mux.inner.lock().await;
                    if st.closed {
                        return Err("UDP mux closed".into());
                    }
                    let Some(entry) = st.streams.get(&self.stream_id) else {
                        return Err("UDP mux stream closed".into());
                    };
                    if entry.closed || entry.tx_fin_sent {
                        return Err("UDP mux stream closed".into());
                    }
                    entry.tx_unacked.len() < MAX_INFLIGHT
                };
                if can_send {
                    break;
                }
                self.window_notify.notified().await;
            }
            let end = (pos + MAX_CHUNK).min(data.len());
            let chunk = data[pos..end].to_vec();
            pos = end;
            self.mux.send_stream_chunk(self.stream_id, chunk).await?;
        }
        Ok(())
    }

    pub async fn read_chunk(&mut self) -> Option<Vec<u8>> {
        match self.rx.recv().await {
            Some(buf) if buf.is_empty() => None,
            other => other,
        }
    }

    pub async fn send_fin(&self) {
        self.mux.finish_stream(self.stream_id).await;
    }

    pub async fn abort(&self) {
        self.mux.abort_stream(self.stream_id, true).await;
    }
}

struct PendingOpen {
    raw_frame: Vec<u8>,
    sent_at: Instant,
    retries: u32,
}

struct MuxInner {
    cipher: PacketCipher,
    peer_addr: Option<SocketAddr>,
    active_path_kind: String,
    srtt_ms: f64,
    last_rx: Instant,
    last_ping: Instant,
    last_port_scan: Instant,
    cached_ports: Vec<Value>,
    next_stream_id: u32,
    streams: HashMap<u32, StreamEntry>,
    pending_opens: HashMap<u32, PendingOpen>,
    punch_waiters: Vec<oneshot::Sender<(String, f64)>>,
    roam_count: u64,
    closed: bool,
}

pub struct UdpMuxSession {
    sock: tokio::sync::RwLock<Arc<UdpSocket>>,
    is_client: bool,
    broker_target: Option<(String, String)>,
    idle_exit_sec: f64,
    start_instant: Instant,
    on_ports_update: Option<Arc<dyn Fn(Vec<Value>) + Send + Sync>>,
    on_dead: Option<Arc<dyn Fn() + Send + Sync>>,
    inner: Mutex<MuxInner>,
}

impl UdpMuxSession {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        sock: UdpSocket,
        cipher: PacketCipher,
        is_client: bool,
        broker_target: Option<(String, String)>,
        idle_exit_sec: f64,
        on_ports_update: Option<Arc<dyn Fn(Vec<Value>) + Send + Sync>>,
        on_dead: Option<Arc<dyn Fn() + Send + Sync>>,
    ) -> Arc<Self> {
        let now = Instant::now();
        Arc::new(Self {
            sock: tokio::sync::RwLock::new(Arc::new(sock)),
            is_client,
            broker_target,
            idle_exit_sec,
            start_instant: now,
            on_ports_update,
            on_dead,
            inner: Mutex::new(MuxInner {
                cipher,
                peer_addr: None,
                active_path_kind: "p2p-udp".to_string(),
                srtt_ms: 12.0,
                last_rx: now,
                last_ping: now,
                last_port_scan: now - Duration::from_secs(10),
                cached_ports: Vec::new(),
                next_stream_id: if is_client { 1 } else { 2 },
                streams: HashMap::new(),
                pending_opens: HashMap::new(),
                punch_waiters: Vec::new(),
                roam_count: 0,
                closed: false,
            }),
        })
    }

    fn mono_us(&self) -> u64 {
        self.start_instant.elapsed().as_micros() as u64
    }

    pub async fn stats(&self) -> (Option<SocketAddr>, String, f64, u64, bool) {
        let st = self.inner.lock().await;
        (
            st.peer_addr,
            st.active_path_kind.clone(),
            st.srtt_ms,
            st.roam_count,
            st.closed,
        )
    }

    pub fn spawn_loops(self: &Arc<Self>) {
        let rx_self = Arc::clone(self);
        tokio::spawn(async move {
            let mut buf = [0u8; 2048];
            loop {
                let sk = rx_self.sock.read().await.clone();
                match tokio::time::timeout(Duration::from_millis(200), sk.recv_from(&mut buf)).await
                {
                    Ok(Ok((n, addr))) => {
                        rx_self.on_datagram(&buf[..n], addr).await;
                    }
                    Ok(Err(_)) => {
                        if rx_self.inner.lock().await.closed {
                            break;
                        }
                        tokio::time::sleep(Duration::from_millis(15)).await;
                    }
                    Err(_) => {
                        if rx_self.inner.lock().await.closed {
                            break;
                        }
                    }
                }
            }
        });

        let tick_self = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_millis(25)).await;
                if !tick_self.maintenance_tick().await {
                    break;
                }
            }
        });
    }

    pub async fn rebind_local_socket(&self) -> Result<u16, String> {
        let std_sk = StdUdpSocket::bind("0.0.0.0:0").map_err(|e| e.to_string())?;
        let _ = std_sk.set_nonblocking(true);
        let port = std_sk.local_addr().map(|a| a.port()).unwrap_or(0);
        let new_sk = UdpSocket::from_std(std_sk).map_err(|e| e.to_string())?;
        *self.sock.write().await = Arc::new(new_sk);
        let pkt_and_peer = {
            let mut st = self.inner.lock().await;
            st.roam_count += 1;
            if let Some(peer) = st.peer_addr {
                let mut body = Vec::with_capacity(9);
                body.push(FT_PING);
                body.extend_from_slice(&self.mono_us().to_be_bytes());
                Some((st.cipher.seal(&body, 0), peer))
            } else {
                None
            }
        };
        if let Some((pkt, peer)) = pkt_and_peer {
            let sk = self.sock.read().await.clone();
            let _ = sk.send_to(&pkt, peer).await;
        }
        Ok(port)
    }

    pub async fn hole_punch(
        &self,
        candidates: &[Value],
        timeout_sec: f64,
    ) -> Option<(String, f64)> {
        let mut parsed = Vec::new();
        for c in candidates {
            let ip = c.get("ip").and_then(|v| v.as_str()).unwrap_or("").trim();
            let port = c.get("port").and_then(|v| v.as_u64()).unwrap_or(0) as u16;
            let kind = c
                .get("kind")
                .and_then(|v| v.as_str())
                .unwrap_or("stun-p2p")
                .to_string();
            if !ip.is_empty() && port > 0 {
                if let Ok(sa) = format!("{ip}:{port}").parse::<SocketAddr>() {
                    parsed.push((sa, kind));
                }
            }
        }
        if parsed.is_empty() {
            return None;
        }

        let (tx, mut rx) = oneshot::channel();
        self.inner.lock().await.punch_waiters.push(tx);
        let deadline = Instant::now() + Duration::from_secs_f64(timeout_sec);

        while Instant::now() < deadline {
            let sk = self.sock.read().await.clone();
            let now_us = self.mono_us();
            for (sa, kind) in &parsed {
                let mut body = Vec::with_capacity(9 + kind.len());
                body.push(FT_PUNCH);
                body.extend_from_slice(&now_us.to_be_bytes());
                body.extend_from_slice(kind.as_bytes());
                let pkt = self.inner.lock().await.cipher.seal(&body, 0);
                let _ = sk.send_to(&pkt, sa).await;
            }
            if let Ok(Ok(winner)) =
                tokio::time::timeout(Duration::from_millis(130), &mut rx).await
            {
                return Some(winner);
            }
        }
        None
    }

    pub async fn send_reverse_punch_burst(&self, candidates: &[Value]) {
        let sk = self.sock.read().await.clone();
        for _ in 0..3 {
            if self.inner.lock().await.peer_addr.is_some() {
                break;
            }
            let now_us = self.mono_us();
            for c in candidates {
                let ip = c.get("ip").and_then(|v| v.as_str()).unwrap_or("").trim();
                let port = c.get("port").and_then(|v| v.as_u64()).unwrap_or(0) as u16;
                let kind = c.get("kind").and_then(|v| v.as_str()).unwrap_or("stun-p2p");
                if let Ok(sa) = format!("{ip}:{port}").parse::<SocketAddr>() {
                    let mut body = Vec::with_capacity(9 + kind.len());
                    body.push(FT_PUNCH);
                    body.extend_from_slice(&now_us.to_be_bytes());
                    body.extend_from_slice(kind.as_bytes());
                    let pkt = self.inner.lock().await.cipher.seal(&body, 0);
                    let _ = sk.send_to(&pkt, sa).await;
                }
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    }

    pub async fn open_tcp_stream(
        self: &Arc<Self>,
        host: &str,
        port: u16,
        timeout_sec: f64,
    ) -> Result<MuxStreamHandle, String> {
        let mut payload = Vec::with_capacity(6 + host.len());
        let (sid, rx, win_notify, open_rx, pkt_and_peer) = {
            let mut st = self.inner.lock().await;
            if st.closed {
                return Err("UDP P2P session closed".into());
            }
            let peer = st.peer_addr.ok_or("UDP P2P peer not established")?;
            let sid = st.next_stream_id;
            st.next_stream_id += 2;
            payload.extend_from_slice(&sid.to_be_bytes());
            payload.extend_from_slice(&port.to_be_bytes());
            payload.extend_from_slice(host.as_bytes());

            let (rx_tx, rx_rx) = mpsc::unbounded_channel();
            let (open_tx, open_rx) = oneshot::channel();
            let win_notify = Arc::new(Notify::new());
            st.streams.insert(
                sid,
                StreamEntry {
                    open_tx: Some(open_tx),
                    tx_seq: 0,
                    tx_unacked: BTreeMap::new(),
                    tx_window_notify: Arc::clone(&win_notify),
                    tx_fin_sent: false,
                    tx_fin_seq: 0,
                    tx_fin_acked: false,
                    tx_fin_at: Instant::now(),
                    rx_cum_ack: 0,
                    rx_ooo: BTreeMap::new(),
                    rx_tx,
                    rx_peer_fin_seq: None,
                    rx_eof_delivered: false,
                    closed: false,
                },
            );
            let mut raw_frame = Vec::with_capacity(1 + payload.len());
            raw_frame.push(FT_OPEN_TCP);
            raw_frame.extend_from_slice(&payload);
            let pkt = st.cipher.seal(&raw_frame, 0);
            st.pending_opens.insert(
                sid,
                PendingOpen {
                    raw_frame,
                    sent_at: Instant::now(),
                    retries: 0,
                },
            );
            (sid, rx_rx, win_notify, open_rx, (pkt, peer))
        };

        let sk = self.sock.read().await.clone();
        let _ = sk.send_to(&pkt_and_peer.0, pkt_and_peer.1).await;

        match tokio::time::timeout(Duration::from_secs_f64(timeout_sec), open_rx).await {
            Ok(Ok(Ok(()))) => Ok(MuxStreamHandle {
                stream_id: sid,
                mux: Arc::clone(self),
                rx,
                window_notify: win_notify,
            }),
            Ok(Ok(Err(e))) => {
                let mut st = self.inner.lock().await;
                st.pending_opens.remove(&sid);
                st.streams.remove(&sid);
                Err(e)
            }
            _ => {
                let mut st = self.inner.lock().await;
                st.pending_opens.remove(&sid);
                st.streams.remove(&sid);
                Err("UDP stream open timed out".into())
            }
        }
    }

    pub async fn open_broker_stream(
        self: &Arc<Self>,
        timeout_sec: f64,
    ) -> Result<MuxStreamHandle, String> {
        let (sid, rx, win_notify, open_rx, pkt_and_peer) = {
            let mut st = self.inner.lock().await;
            if st.closed {
                return Err("UDP P2P session closed".into());
            }
            let peer = st.peer_addr.ok_or("UDP P2P peer not established")?;
            let sid = st.next_stream_id;
            st.next_stream_id += 2;
            let (rx_tx, rx_rx) = mpsc::unbounded_channel();
            let (open_tx, open_rx) = oneshot::channel();
            let win_notify = Arc::new(Notify::new());
            st.streams.insert(
                sid,
                StreamEntry {
                    open_tx: Some(open_tx),
                    tx_seq: 0,
                    tx_unacked: BTreeMap::new(),
                    tx_window_notify: Arc::clone(&win_notify),
                    tx_fin_sent: false,
                    tx_fin_seq: 0,
                    tx_fin_acked: false,
                    tx_fin_at: Instant::now(),
                    rx_cum_ack: 0,
                    rx_ooo: BTreeMap::new(),
                    rx_tx,
                    rx_peer_fin_seq: None,
                    rx_eof_delivered: false,
                    closed: false,
                },
            );
            let mut raw_frame = Vec::with_capacity(5);
            raw_frame.push(FT_OPEN_BROKER);
            raw_frame.extend_from_slice(&sid.to_be_bytes());
            let pkt = st.cipher.seal(&raw_frame, 0);
            st.pending_opens.insert(
                sid,
                PendingOpen {
                    raw_frame,
                    sent_at: Instant::now(),
                    retries: 0,
                },
            );
            (sid, rx_rx, win_notify, open_rx, (pkt, peer))
        };

        let sk = self.sock.read().await.clone();
        let _ = sk.send_to(&pkt_and_peer.0, pkt_and_peer.1).await;

        match tokio::time::timeout(Duration::from_secs_f64(timeout_sec), open_rx).await {
            Ok(Ok(Ok(()))) => Ok(MuxStreamHandle {
                stream_id: sid,
                mux: Arc::clone(self),
                rx,
                window_notify: win_notify,
            }),
            Ok(Ok(Err(e))) => {
                let mut st = self.inner.lock().await;
                st.pending_opens.remove(&sid);
                st.streams.remove(&sid);
                Err(e)
            }
            _ => {
                let mut st = self.inner.lock().await;
                st.pending_opens.remove(&sid);
                st.streams.remove(&sid);
                Err("UDP broker stream open timed out".into())
            }
        }
    }

    async fn send_stream_chunk(&self, stream_id: u32, chunk: Vec<u8>) -> Result<(), String> {
        let pkt_and_peer = {
            let mut st = self.inner.lock().await;
            let peer = st.peer_addr.ok_or("no peer")?;
            let entry = st.streams.get_mut(&stream_id).ok_or("stream closed")?;
            entry.tx_seq += 1;
            let seq = entry.tx_seq;
            let mut raw = Vec::with_capacity(9 + chunk.len());
            raw.push(FT_DATA);
            raw.extend_from_slice(&stream_id.to_be_bytes());
            raw.extend_from_slice(&seq.to_be_bytes());
            raw.extend_from_slice(&chunk);
            entry.tx_unacked.insert(
                seq,
                UnackedChunk {
                    payload: chunk,
                    sent_at: Instant::now(),
                    retries: 0,
                },
            );
            (st.cipher.seal(&raw, 0), peer)
        };
        let sk = self.sock.read().await.clone();
        let _ = sk.send_to(&pkt_and_peer.0, pkt_and_peer.1).await;
        Ok(())
    }

    async fn finish_stream(&self, stream_id: u32) {
        let pkt_and_peer = {
            let mut st = self.inner.lock().await;
            let Some(peer) = st.peer_addr else {
                return;
            };
            let Some(entry) = st.streams.get_mut(&stream_id) else {
                return;
            };
            if entry.tx_fin_sent || entry.closed {
                return;
            }
            entry.tx_fin_sent = true;
            entry.tx_fin_seq = entry.tx_seq;
            entry.tx_fin_at = Instant::now();
            let mut raw = [0u8; 9];
            raw[0] = FT_FIN;
            raw[1..5].copy_from_slice(&stream_id.to_be_bytes());
            raw[5..9].copy_from_slice(&entry.tx_fin_seq.to_be_bytes());
            (st.cipher.seal(&raw, 0), peer)
        };
        let sk = self.sock.read().await.clone();
        let _ = sk.send_to(&pkt_and_peer.0, pkt_and_peer.1).await;
    }

    async fn abort_stream(&self, stream_id: u32, send_rst: bool) {
        let pkt_and_peer = {
            let mut st = self.inner.lock().await;
            st.pending_opens.remove(&stream_id);
            if let Some(mut entry) = st.streams.remove(&stream_id) {
                entry.closed = true;
                entry.tx_window_notify.notify_waiters();
                if !entry.rx_eof_delivered {
                    let _ = entry.rx_tx.send(Vec::new());
                }
            }
            if send_rst && !st.closed {
                if let Some(peer) = st.peer_addr {
                    let mut raw = [0u8; 5];
                    raw[0] = FT_RST;
                    raw[1..5].copy_from_slice(&stream_id.to_be_bytes());
                    Some((st.cipher.seal(&raw, 0), peer))
                } else {
                    None
                }
            } else {
                None
            }
        };
        if let Some((pkt, peer)) = pkt_and_peer {
            let sk = self.sock.read().await.clone();
            let _ = sk.send_to(&pkt, peer).await;
        }
    }

    pub async fn close(&self, send_bye: bool) {
        let bye = {
            let mut st = self.inner.lock().await;
            if st.closed {
                return;
            }
            st.closed = true;
            for (_, mut entry) in st.streams.drain() {
                entry.closed = true;
                entry.tx_window_notify.notify_waiters();
                if !entry.rx_eof_delivered {
                    let _ = entry.rx_tx.send(Vec::new());
                }
            }
            st.pending_opens.clear();
            if send_bye {
                st.peer_addr.map(|p| (st.cipher.seal(&[FT_BYE], 0), p))
            } else {
                None
            }
        };
        if let Some((pkt, peer)) = bye {
            let sk = self.sock.read().await.clone();
            let _ = sk.send_to(&pkt, peer).await;
        }
    }

    async fn on_datagram(self: &Arc<Self>, data: &[u8], addr: SocketAddr) {
        let mut outbound: Vec<(Vec<u8>, SocketAddr)> = Vec::new();
        let mut ports_cb_payload: Option<Vec<Value>> = None;
        let mut trigger_port_scan = false;
        let mut trigger_dead = false;
        let mut spawn_tcp: Option<(u32, String, u16, MuxStreamHandle)> = None;
        let mut spawn_broker: Option<(u32, MuxStreamHandle)> = None;

        {
            let mut st = self.inner.lock().await;
            if st.closed {
                return;
            }
            let Some((_nonce, body)) = st.cipher.open(data) else {
                return;
            };
            if body.is_empty() {
                return;
            }
            st.last_rx = Instant::now();
            let ftype = body[0];
            let pl = &body[1..];

            if self.is_client
                && st.peer_addr.is_some()
                && matches!(ftype, FT_PUNCH | FT_PUNCH_ACK)
                && st.punch_waiters.is_empty()
            {
                return;
            }
            if st.peer_addr != Some(addr) {
                if st.peer_addr.is_some() && !matches!(ftype, FT_PUNCH | FT_PUNCH_ACK) {
                    st.roam_count += 1;
                }
                if st.peer_addr.is_none()
                    || !self.is_client
                    || !matches!(ftype, FT_PUNCH | FT_PUNCH_ACK)
                {
                    st.peer_addr = Some(addr);
                }
            }

            match ftype {
                FT_PUNCH if pl.len() >= 8 => {
                    let mut ack = Vec::with_capacity(1 + pl.len());
                    ack.push(FT_PUNCH_ACK);
                    ack.extend_from_slice(pl);
                    outbound.push((st.cipher.seal(&ack, 0), addr));
                }
                FT_PUNCH_ACK if pl.len() >= 8 => {
                    let mut ts_b = [0u8; 8];
                    ts_b.copy_from_slice(&pl[..8]);
                    let sent_us = u64::from_be_bytes(ts_b);
                    let now_us = self.mono_us();
                    let rtt = ((now_us.saturating_sub(sent_us)) as f64 / 1000.0).max(0.1);
                    let kind = String::from_utf8_lossy(&pl[8..]).to_string();
                    let kind = if kind.is_empty() {
                        "stun-p2p".to_string()
                    } else {
                        kind
                    };
                    st.peer_addr = Some(addr);
                    st.active_path_kind = kind.clone();
                    st.srtt_ms = rtt;
                    for w in st.punch_waiters.drain(..) {
                        let _ = w.send((kind.clone(), (rtt * 100.0).round() / 100.0));
                    }
                }
                FT_PING if pl.len() >= 8 => {
                    let extra = if !self.is_client {
                        if st.last_port_scan.elapsed() > Duration::from_secs(3) {
                            st.last_port_scan = Instant::now();
                            trigger_port_scan = true;
                        }
                        compress_pong_ports(&st.cached_ports)
                    } else {
                        Vec::new()
                    };
                    let mut pong = Vec::with_capacity(9 + extra.len());
                    pong.push(FT_PONG);
                    pong.extend_from_slice(&pl[..8]);
                    pong.extend_from_slice(&extra);
                    outbound.push((st.cipher.seal(&pong, 0), addr));
                }
                FT_PONG if pl.len() >= 8 => {
                    let mut ts_b = [0u8; 8];
                    ts_b.copy_from_slice(&pl[..8]);
                    let sent_us = u64::from_be_bytes(ts_b);
                    let sample = ((self.mono_us().saturating_sub(sent_us)) as f64 / 1000.0).max(0.1);
                    if (0.05..=10_000.0).contains(&sample) {
                        st.srtt_ms = 0.75 * st.srtt_ms + 0.25 * sample;
                    }
                    if pl.len() > 8 {
                        ports_cb_payload = decompress_pong_ports(&pl[8..]);
                    }
                }
                FT_BYE => {
                    st.closed = true;
                    trigger_dead = true;
                }
                FT_OPEN_TCP if pl.len() >= 6 && !self.is_client => {
                    let sid = u32::from_be_bytes([pl[0], pl[1], pl[2], pl[3]]);
                    let port = u16::from_be_bytes([pl[4], pl[5]]);
                    let host = String::from_utf8_lossy(&pl[6..]).to_string();
                    if st.streams.contains_key(&sid) {
                        let mut ok = [0u8; 5];
                        ok[0] = FT_OPEN_OK;
                        ok[1..5].copy_from_slice(&sid.to_be_bytes());
                        outbound.push((st.cipher.seal(&ok, 0), addr));
                    } else {
                        let (rx_tx, rx_rx) = mpsc::unbounded_channel();
                        let win_notify = Arc::new(Notify::new());
                        st.streams.insert(
                            sid,
                            StreamEntry {
                                open_tx: None,
                                tx_seq: 0,
                                tx_unacked: BTreeMap::new(),
                                tx_window_notify: Arc::clone(&win_notify),
                                tx_fin_sent: false,
                                tx_fin_seq: 0,
                                tx_fin_acked: false,
                                tx_fin_at: Instant::now(),
                                rx_cum_ack: 0,
                                rx_ooo: BTreeMap::new(),
                                rx_tx,
                                rx_peer_fin_seq: None,
                                rx_eof_delivered: false,
                                closed: false,
                            },
                        );
                        spawn_tcp = Some((
                            sid,
                            host,
                            port,
                            MuxStreamHandle {
                                stream_id: sid,
                                mux: Arc::clone(self),
                                rx: rx_rx,
                                window_notify: win_notify,
                            },
                        ));
                    }
                }
                FT_OPEN_BROKER if pl.len() >= 4 && !self.is_client => {
                    let sid = u32::from_be_bytes([pl[0], pl[1], pl[2], pl[3]]);
                    if st.streams.contains_key(&sid) {
                        let mut ok = [0u8; 5];
                        ok[0] = FT_OPEN_OK;
                        ok[1..5].copy_from_slice(&sid.to_be_bytes());
                        outbound.push((st.cipher.seal(&ok, 0), addr));
                    } else {
                        let (rx_tx, rx_rx) = mpsc::unbounded_channel();
                        let win_notify = Arc::new(Notify::new());
                        st.streams.insert(
                            sid,
                            StreamEntry {
                                open_tx: None,
                                tx_seq: 0,
                                tx_unacked: BTreeMap::new(),
                                tx_window_notify: Arc::clone(&win_notify),
                                tx_fin_sent: false,
                                tx_fin_seq: 0,
                                tx_fin_acked: false,
                                tx_fin_at: Instant::now(),
                                rx_cum_ack: 0,
                                rx_ooo: BTreeMap::new(),
                                rx_tx,
                                rx_peer_fin_seq: None,
                                rx_eof_delivered: false,
                                closed: false,
                            },
                        );
                        spawn_broker = Some((
                            sid,
                            MuxStreamHandle {
                                stream_id: sid,
                                mux: Arc::clone(self),
                                rx: rx_rx,
                                window_notify: win_notify,
                            },
                        ));
                    }
                }
                FT_OPEN_OK if pl.len() >= 4 => {
                    let sid = u32::from_be_bytes([pl[0], pl[1], pl[2], pl[3]]);
                    st.pending_opens.remove(&sid);
                    if let Some(entry) = st.streams.get_mut(&sid) {
                        if let Some(tx) = entry.open_tx.take() {
                            let _ = tx.send(Ok(()));
                        }
                    }
                }
                FT_OPEN_ERR if pl.len() >= 4 => {
                    let sid = u32::from_be_bytes([pl[0], pl[1], pl[2], pl[3]]);
                    let msg = String::from_utf8_lossy(&pl[4..]).to_string();
                    st.pending_opens.remove(&sid);
                    if let Some(mut entry) = st.streams.remove(&sid) {
                        if let Some(tx) = entry.open_tx.take() {
                            let _ = tx.send(Err(if msg.is_empty() {
                                "Remote connect failed".into()
                            } else {
                                msg
                            }));
                        }
                    }
                }
                FT_DATA if pl.len() >= 8 => {
                    let sid = u32::from_be_bytes([pl[0], pl[1], pl[2], pl[3]]);
                    let seq = u32::from_be_bytes([pl[4], pl[5], pl[6], pl[7]]);
                    let chunk = &pl[8..];
                    if let Some(entry) = st.streams.get_mut(&sid) {
                        if !entry.closed && !entry.rx_eof_delivered && seq > entry.rx_cum_ack {
                            if seq == entry.rx_cum_ack + 1 {
                                entry.rx_cum_ack = seq;
                                let _ = entry.rx_tx.send(chunk.to_vec());
                                while let Some(next_buf) = entry.rx_ooo.remove(&(entry.rx_cum_ack + 1))
                                {
                                    entry.rx_cum_ack += 1;
                                    let _ = entry.rx_tx.send(next_buf);
                                }
                            } else if (seq as usize) <= (entry.rx_cum_ack as usize) + MAX_INFLIGHT * 2
                            {
                                entry.rx_ooo.insert(seq, chunk.to_vec());
                            }
                            if let Some(fin_seq) = entry.rx_peer_fin_seq {
                                if !entry.rx_eof_delivered && entry.rx_cum_ack >= fin_seq {
                                    entry.rx_eof_delivered = true;
                                    let _ = entry.rx_tx.send(Vec::new());
                                }
                            }
                        }
                        let ack_raw = build_ack_frame(sid, entry.rx_cum_ack, &entry.rx_ooo);
                        outbound.push((st.cipher.seal(&ack_raw, 0), addr));
                    } else {
                        let mut rst = [0u8; 5];
                        rst[0] = FT_RST;
                        rst[1..5].copy_from_slice(&sid.to_be_bytes());
                        outbound.push((st.cipher.seal(&rst, 0), addr));
                    }
                }
                FT_ACK if pl.len() >= 16 => {
                    let sid = u32::from_be_bytes([pl[0], pl[1], pl[2], pl[3]]);
                    let cum = u32::from_be_bytes([pl[4], pl[5], pl[6], pl[7]]);
                    let bits = u64::from_be_bytes([
                        pl[8], pl[9], pl[10], pl[11], pl[12], pl[13], pl[14], pl[15],
                    ]);
                    let mut rtt_sample = None;
                    let mut gc_sid = false;
                    if let Some(entry) = st.streams.get_mut(&sid) {
                        let keys: Vec<u32> = entry.tx_unacked.keys().copied().collect();
                        let mut removed = false;
                        for k in keys {
                            if k <= cum {
                                if let Some(u) = entry.tx_unacked.remove(&k) {
                                    if u.retries == 0 {
                                        rtt_sample = Some(u.sent_at.elapsed().as_secs_f64() * 1000.0);
                                    }
                                    removed = true;
                                }
                            } else {
                                let idx = k.saturating_sub(cum).saturating_sub(2);
                                if idx < 64 && (bits & (1u64 << idx)) != 0 {
                                    entry.tx_unacked.remove(&k);
                                    removed = true;
                                }
                            }
                        }
                        if removed && entry.tx_unacked.len() < MAX_INFLIGHT {
                            entry.tx_window_notify.notify_waiters();
                        }
                        if entry.tx_fin_sent
                            && entry.tx_fin_acked
                            && entry.tx_unacked.is_empty()
                            && entry.rx_eof_delivered
                        {
                            gc_sid = true;
                        }
                    }
                    if let Some(s) = rtt_sample {
                        if (0.05..=10_000.0).contains(&s) {
                            st.srtt_ms = 0.75 * st.srtt_ms + 0.25 * s;
                        }
                    }
                    if gc_sid {
                        st.streams.remove(&sid);
                    }
                }
                FT_FIN if pl.len() >= 8 => {
                    let sid = u32::from_be_bytes([pl[0], pl[1], pl[2], pl[3]]);
                    let fseq = u32::from_be_bytes([pl[4], pl[5], pl[6], pl[7]]);
                    let mut gc_sid = false;
                    if let Some(entry) = st.streams.get_mut(&sid) {
                        entry.rx_peer_fin_seq = Some(fseq);
                        if !entry.rx_eof_delivered && entry.rx_cum_ack >= fseq {
                            entry.rx_eof_delivered = true;
                            let _ = entry.rx_tx.send(Vec::new());
                        }
                        if entry.tx_fin_sent
                            && entry.tx_fin_acked
                            && entry.tx_unacked.is_empty()
                            && entry.rx_eof_delivered
                        {
                            gc_sid = true;
                        }
                    }
                    if gc_sid {
                        st.streams.remove(&sid);
                    }
                    let mut fack = [0u8; 5];
                    fack[0] = FT_FIN_ACK;
                    fack[1..5].copy_from_slice(&sid.to_be_bytes());
                    outbound.push((st.cipher.seal(&fack, 0), addr));
                }
                FT_FIN_ACK if pl.len() >= 4 => {
                    let sid = u32::from_be_bytes([pl[0], pl[1], pl[2], pl[3]]);
                    let mut gc_sid = false;
                    if let Some(entry) = st.streams.get_mut(&sid) {
                        entry.tx_fin_acked = true;
                        if entry.tx_fin_sent
                            && entry.tx_unacked.is_empty()
                            && entry.rx_eof_delivered
                        {
                            gc_sid = true;
                        }
                    }
                    if gc_sid {
                        st.streams.remove(&sid);
                    }
                }
                FT_RST if pl.len() >= 4 => {
                    let sid = u32::from_be_bytes([pl[0], pl[1], pl[2], pl[3]]);
                    st.pending_opens.remove(&sid);
                    if let Some(mut entry) = st.streams.remove(&sid) {
                        entry.closed = true;
                        entry.tx_window_notify.notify_waiters();
                        if !entry.rx_eof_delivered {
                            let _ = entry.rx_tx.send(Vec::new());
                        }
                    }
                }
                _ => {}
            }
        }

        if !outbound.is_empty() {
            let sk = self.sock.read().await.clone();
            for (pkt, dst) in outbound {
                let _ = sk.send_to(&pkt, dst).await;
            }
        }

        if let Some(ports) = ports_cb_payload {
            if let Some(cb) = &self.on_ports_update {
                cb(ports);
            }
        }

        if trigger_port_scan {
            let this = Arc::clone(self);
            tokio::task::spawn_blocking(move || scan_listening_dev_ports(&HashSet::new()));
            let this2 = Arc::clone(self);
            tokio::spawn(async move {
                if let Ok(ports) =
                    tokio::task::spawn_blocking(|| scan_listening_dev_ports(&HashSet::new())).await
                {
                    this2.inner.lock().await.cached_ports = ports;
                }
            });
            let _ = this;
        }

        if let Some((sid, host, port, handle)) = spawn_tcp {
            let this = Arc::clone(self);
            tokio::spawn(async move {
                this.remote_serve_tcp(sid, &host, port, handle, addr).await;
            });
        }
        if let Some((sid, handle)) = spawn_broker {
            let this = Arc::clone(self);
            tokio::spawn(async move {
                this.remote_serve_broker(sid, handle, addr).await;
            });
        }
        if trigger_dead {
            if let Some(cb) = &self.on_dead {
                cb();
            }
        }
    }

    async fn remote_serve_tcp(&self, sid: u32, host: &str, port: u16, handle: MuxStreamHandle, peer: SocketAddr) {
        match tokio::time::timeout(Duration::from_secs(7), TcpStream::connect((host, port))).await {
            Ok(Ok(tcp)) => {
                let pkt = {
                    let mut ok = [0u8; 5];
                    ok[0] = FT_OPEN_OK;
                    ok[1..5].copy_from_slice(&sid.to_be_bytes());
                    self.inner.lock().await.cipher.seal(&ok, 0)
                };
                let _ = self.sock.read().await.send_to(&pkt, peer).await;
                let (r, w) = tcp.into_split();
                bridge_async_io(handle, r, w).await;
            }
            _ => {
                self.inner.lock().await.streams.remove(&sid);
                let pkt = {
                    let msg = b"connect failed";
                    let mut raw = Vec::with_capacity(5 + msg.len());
                    raw.push(FT_OPEN_ERR);
                    raw.extend_from_slice(&sid.to_be_bytes());
                    raw.extend_from_slice(msg);
                    self.inner.lock().await.cipher.seal(&raw, 0)
                };
                let _ = self.sock.read().await.send_to(&pkt, peer).await;
            }
        }
    }

    async fn remote_serve_broker(&self, sid: u32, handle: MuxStreamHandle, peer: SocketAddr) {
        let Some((bkind, baddr)) = self.broker_target.clone() else {
            self.inner.lock().await.streams.remove(&sid);
            let pkt = {
                let mut raw = Vec::new();
                raw.push(FT_OPEN_ERR);
                raw.extend_from_slice(&sid.to_be_bytes());
                raw.extend_from_slice(b"No remote broker");
                self.inner.lock().await.cipher.seal(&raw, 0)
            };
            let _ = self.sock.read().await.send_to(&pkt, peer).await;
            return;
        };

        #[cfg(unix)]
        if bkind != "tcp" && !baddr.starts_with("127.") {
            if let Ok(Ok(ux)) = tokio::time::timeout(
                Duration::from_secs(5),
                tokio::net::UnixStream::connect(&baddr),
            )
            .await
            {
                let pkt = {
                    let mut ok = [0u8; 5];
                    ok[0] = FT_OPEN_OK;
                    ok[1..5].copy_from_slice(&sid.to_be_bytes());
                    self.inner.lock().await.cipher.seal(&ok, 0)
                };
                let _ = self.sock.read().await.send_to(&pkt, peer).await;
                let (r, w) = ux.into_split();
                bridge_async_io(handle, r, w).await;
                return;
            }
        }

        if let Ok(Ok(tcp)) =
            tokio::time::timeout(Duration::from_secs(5), TcpStream::connect(&baddr)).await
        {
            let pkt = {
                let mut ok = [0u8; 5];
                ok[0] = FT_OPEN_OK;
                ok[1..5].copy_from_slice(&sid.to_be_bytes());
                self.inner.lock().await.cipher.seal(&ok, 0)
            };
            let _ = self.sock.read().await.send_to(&pkt, peer).await;
            let (r, w) = tcp.into_split();
            bridge_async_io(handle, r, w).await;
            return;
        }

        self.inner.lock().await.streams.remove(&sid);
        let pkt = {
            let mut raw = Vec::new();
            raw.push(FT_OPEN_ERR);
            raw.extend_from_slice(&sid.to_be_bytes());
            raw.extend_from_slice(b"Remote broker unreachable");
            self.inner.lock().await.cipher.seal(&raw, 0)
        };
        let _ = self.sock.read().await.send_to(&pkt, peer).await;
    }

    async fn maintenance_tick(&self) -> bool {
        let mut outbound: Vec<(Vec<u8>, SocketAddr)> = Vec::new();
        let mut trigger_dead = false;
        {
            let mut st = self.inner.lock().await;
            if st.closed {
                return false;
            }
            if self.idle_exit_sec > 0.0
                && st.last_rx.elapsed().as_secs_f64() > self.idle_exit_sec
            {
                st.closed = true;
                trigger_dead = true;
            } else if self.is_client
                && st.peer_addr.is_some()
                && st.last_rx.elapsed() > Duration::from_secs(22)
            {
                st.closed = true;
                trigger_dead = true;
            }

            if !st.closed {
                if let Some(peer) = st.peer_addr {
                    if self.is_client && st.last_ping.elapsed() >= Duration::from_secs(3) {
                        st.last_ping = Instant::now();
                        let mut ping = [0u8; 9];
                        ping[0] = FT_PING;
                        ping[1..9].copy_from_slice(&self.mono_us().to_be_bytes());
                        outbound.push((st.cipher.seal(&ping, 0), peer));
                    }

                    let base_rto = ((st.srtt_ms / 1000.0) * 2.4).clamp(0.030, 0.800);

                    let open_sids: Vec<u32> = st.pending_opens.keys().copied().collect();
                    for sid in open_sids {
                        let mut timed_out = false;
                        let mut resend_frame = None;
                        if let Some(po) = st.pending_opens.get_mut(&sid) {
                            let thresh = base_rto * 1.4f64.powi(po.retries.min(6) as i32);
                            if po.sent_at.elapsed().as_secs_f64() >= thresh {
                                if po.retries >= 16 {
                                    timed_out = true;
                                } else {
                                    po.retries += 1;
                                    po.sent_at = Instant::now();
                                    resend_frame = Some(po.raw_frame.clone());
                                }
                            }
                        }
                        if timed_out {
                            st.pending_opens.remove(&sid);
                            if let Some(mut entry) = st.streams.remove(&sid) {
                                if let Some(tx) = entry.open_tx.take() {
                                    let _ = tx.send(Err("Stream open timed out".into()));
                                }
                            }
                        } else if let Some(raw) = resend_frame {
                            outbound.push((st.cipher.seal(&raw, 0), peer));
                        }
                    }

                    let mut frames_to_seal: Vec<Vec<u8>> = Vec::new();
                    for (&sid, entry) in st.streams.iter_mut() {
                        if entry.closed {
                            continue;
                        }
                        let mut retrans = 0usize;
                        for (&seq, u) in entry.tx_unacked.iter_mut() {
                            let rto = base_rto * 1.35f64.powi(u.retries.min(5) as i32);
                            if u.sent_at.elapsed().as_secs_f64() >= rto {
                                u.sent_at = Instant::now();
                                u.retries += 1;
                                let mut raw = Vec::with_capacity(9 + u.payload.len());
                                raw.push(FT_DATA);
                                raw.extend_from_slice(&sid.to_be_bytes());
                                raw.extend_from_slice(&seq.to_be_bytes());
                                raw.extend_from_slice(&u.payload);
                                frames_to_seal.push(raw);
                                retrans += 1;
                                if retrans >= 24 {
                                    break;
                                }
                            }
                        }
                        if entry.tx_fin_sent
                            && !entry.tx_fin_acked
                            && entry.tx_fin_at.elapsed().as_secs_f64() >= (base_rto * 1.5).max(0.06)
                        {
                            entry.tx_fin_at = Instant::now();
                            let mut fin = [0u8; 9];
                            fin[0] = FT_FIN;
                            fin[1..5].copy_from_slice(&sid.to_be_bytes());
                            fin[5..9].copy_from_slice(&entry.tx_fin_seq.to_be_bytes());
                            frames_to_seal.push(fin.to_vec());
                        }
                    }
                    for raw in frames_to_seal {
                        outbound.push((st.cipher.seal(&raw, 0), peer));
                    }
                }
            }
        }

        if !outbound.is_empty() {
            let sk = self.sock.read().await.clone();
            for (pkt, dst) in outbound {
                let _ = sk.send_to(&pkt, dst).await;
            }
        }

        if trigger_dead {
            if let Some(cb) = &self.on_dead {
                cb();
            }
            return false;
        }
        true
    }
}

fn build_ack_frame(sid: u32, cum: u32, ooo: &BTreeMap<u32, Vec<u8>>) -> [u8; 17] {
    let mut bits = 0u64;
    for &oseq in ooo.keys() {
        if oseq >= cum + 2 {
            let idx = oseq - cum - 2;
            if idx < 64 {
                bits |= 1u64 << idx;
            }
        }
    }
    let mut raw = [0u8; 17];
    raw[0] = FT_ACK;
    raw[1..5].copy_from_slice(&sid.to_be_bytes());
    raw[5..9].copy_from_slice(&cum.to_be_bytes());
    raw[9..17].copy_from_slice(&bits.to_be_bytes());
    raw
}

pub async fn bridge_async_io<R, W>(mut mux_handle: MuxStreamHandle, mut reader: R, mut writer: W)
where
    R: tokio::io::AsyncRead + Unpin + Send + 'static,
    W: tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let mux_tx = Arc::clone(&mux_handle.mux);
    let sid = mux_handle.stream_id;
    let win_notify = Arc::clone(&mux_handle.window_notify);

    let reader_task = tokio::spawn(async move {
        let mut buf = vec![0u8; 32768];
        let writer_handle = MuxStreamHandle {
            stream_id: sid,
            mux: mux_tx,
            rx: mpsc::unbounded_channel().1,
            window_notify: win_notify,
        };
        loop {
            match reader.read(&mut buf).await {
                Ok(0) => {
                    writer_handle.send_fin().await;
                    break;
                }
                Ok(n) => {
                    if writer_handle.write_all(&buf[..n]).await.is_err() {
                        writer_handle.abort().await;
                        break;
                    }
                }
                Err(_) => {
                    writer_handle.abort().await;
                    break;
                }
            }
        }
    });

    while let Some(chunk) = mux_handle.read_chunk().await {
        if writer.write_all(&chunk).await.is_err() {
            mux_handle.abort().await;
            break;
        }
        let _ = writer.flush().await;
    }
    let _ = writer.shutdown().await;
    let _ = reader_task.await;
}

/// Entrypoint for `egfx-browserd p2p-agent` (native Rust remote P2P UDP responder).
pub fn run_p2p_remote_agent_cli() -> i32 {
    let raw_cfg = std::env::var("EGFX_P2P_AGENT_CFG").unwrap_or_else(|_| "{}".to_string());
    let Ok(cfg) = serde_json::from_str::<Value>(&raw_cfg) else {
        return 2;
    };
    let Some(psk_hex) = cfg.get("psk").and_then(|v| v.as_str()) else {
        return 2;
    };
    let session_tag = cfg.get("session_tag").and_then(|v| v.as_u64()).unwrap_or(0) as u32;
    let enable_stun = cfg
        .get("enable_stun")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);
    let idle_sec = cfg
        .get("idle_timeout")
        .and_then(|v| v.as_f64())
        .unwrap_or(75.0);
    let client_cands = cfg
        .get("client_candidates")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let btrans = cfg
        .get("broker_transport")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let baddr = cfg
        .get("broker_address")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let btarget = if baddr.is_empty() {
        None
    } else {
        Some((btrans, baddr))
    };

    let Ok(std_sock) = StdUdpSocket::bind("0.0.0.0:0") else {
        return 1;
    };
    let cands = gather_udp_candidates(&std_sock, enable_stun);
    let remote_nat = cands
        .iter()
        .find(|c| c.get("kind").and_then(|k| k.as_str()) == Some("stun-p2p"))
        .and_then(|c| c.get("nat_type").and_then(|n| n.as_str()))
        .unwrap_or("unknown")
        .to_string();
    let dev_ports = scan_listening_dev_ports(&HashSet::new());
    let custom_hosts = harvest_custom_etc_hosts(Path::new("/etc/hosts"));

    let foreground = cfg
        .get("foreground")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    #[cfg(unix)]
    if !foreground {
        let pid = unsafe { libc::fork() };
        if pid > 0 {
            let handshake = json!({
                "ok": true,
                "agent_pid": pid,
                "nat_type": remote_nat,
                "candidates": cands,
                "dev_ports": dev_ports,
                "custom_hosts": custom_hosts,
            });
            println!("{handshake}");
            return 0;
        }
        if pid == 0 {
            unsafe {
                libc::setsid();
                let devnull = libc::open(b"/dev/null\0".as_ptr() as *const libc::c_char, libc::O_RDWR);
                if devnull >= 0 {
                    libc::dup2(devnull, 0);
                    libc::dup2(devnull, 1);
                    libc::dup2(devnull, 2);
                    if devnull > 2 {
                        libc::close(devnull);
                    }
                }
            }
        }
    }

    #[cfg(not(unix))]
    let _ = foreground;

    if foreground || cfg!(not(unix)) {
        let handshake = json!({
            "ok": true,
            "agent_pid": std::process::id(),
            "nat_type": remote_nat,
            "candidates": cands,
            "dev_ports": dev_ports,
            "custom_hosts": custom_hosts,
        });
        println!("{handshake}");
    }

    let _ = std_sock.set_nonblocking(true);
    let Ok(cipher) = PacketCipher::new(psk_hex, session_tag, false) else {
        return 1;
    };
    let Ok(rt) = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
    else {
        return 1;
    };

    rt.block_on(async move {
        let Ok(async_sock) = UdpSocket::from_std(std_sock) else {
            return;
        };
        let done = Arc::new(Notify::new());
        let done_cb = Arc::clone(&done);
        let mux = UdpMuxSession::new(
            async_sock,
            cipher,
            false,
            btarget,
            idle_sec,
            None,
            Some(Arc::new(move || done_cb.notify_waiters())),
        );
        mux.spawn_loops();
        mux.send_reverse_punch_burst(&client_cands).await;
        done.notified().await;
        mux.close(false).await;
    });
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_packet_cipher_bit_identical_with_python_reference_vector() {
        let psk = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        let mut client = PacketCipher::new(psk, 0xCAFE_BABE, true).unwrap();
        let pkt = client.seal(b"hello-egfx-p2p", 3);
        let hex_out: String = pkt.iter().map(|b| format!("{b:02x}")).collect();
        // Exact 46-byte vector verified against `server/p2p_transport.py`:
        assert_eq!(
            hex_out,
            "45470103cafebabe00000000000000012aeaf2adaefabc17e4b520215038ad1aff9f80e1587b0af8c96232fd5f91"
        );

        let mut server = PacketCipher::new(psk, 0xCAFE_BABE, false).unwrap();
        let (nonce, pt) = server.open(&pkt).expect("decrypt ok");
        assert_eq!(nonce, 1);
        assert_eq!(pt, b"hello-egfx-p2p");
        // Replay of the same packet must be rejected by the 64-packet sliding window:
        assert!(server.open(&pkt).is_none());
    }

    #[test]
    fn test_split_tunneling_and_zlib_pong_ports() {
        let mut custom = HashSet::new();
        custom.insert("api.staging.mgr".to_string());
        assert!(should_route_via_remote("localhost", "split", "lightos", &custom));
        assert!(should_route_via_remote("100.88.1.2", "split", "lightos", &custom));
        assert!(should_route_via_remote("devbox", "split", "lightos", &custom));
        assert!(should_route_via_remote("api.staging.mgr", "split", "lightos", &custom));
        // Local macOS `.mgr` not on remote stays local!
        assert!(!should_route_via_remote("devhub.mgr", "split", "lightos", &custom));
        // Public Internet stays direct in split mode!
        assert!(!should_route_via_remote("www.bilibili.com", "split", "lightos", &custom));
        assert!(should_route_via_remote("www.bilibili.com", "full", "lightos", &custom));

        let ports: Vec<Value> = (3000..3075)
            .map(|p| json!({"port": p, "bind": "127.0.0.1", "process": "vite", "url": format!("http://localhost:{p}")}))
            .collect();
        let comp = compress_pong_ports(&ports);
        assert!(comp.len() <= 1051);
        assert_eq!(comp[0], b'Z');
        let roundtrip = decompress_pong_ports(&comp).expect("decompress");
        assert_eq!(roundtrip.len(), 75);
    }

    #[tokio::test]
    async fn test_udp_mux_session_loopback_hole_punch_and_stream_transfer() {
        let psk = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210";
        let tag = 0x1357_2468;

        // Echo TCP target
        let echo_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let echo_port = echo_listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            if let Ok((mut sk, _)) = echo_listener.accept().await {
                let mut buf = [0u8; 4096];
                while let Ok(n) = sk.read(&mut buf).await {
                    if n == 0 {
                        break;
                    }
                    let _ = sk.write_all(&buf[..n]).await;
                }
            }
        });

        let srv_udp = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let srv_port = srv_udp.local_addr().unwrap().port();
        let cli_udp = UdpSocket::bind("127.0.0.1:0").await.unwrap();

        let srv_mux = UdpMuxSession::new(
            srv_udp,
            PacketCipher::new(psk, tag, false).unwrap(),
            false,
            None,
            0.0,
            None,
            None,
        );
        srv_mux.spawn_loops();

        let cli_mux = UdpMuxSession::new(
            cli_udp,
            PacketCipher::new(psk, tag, true).unwrap(),
            true,
            None,
            0.0,
            None,
            None,
        );
        cli_mux.spawn_loops();

        let win = cli_mux
            .hole_punch(&[json!({"ip": "127.0.0.1", "port": srv_port, "kind": "lan-p2p"})], 1.5)
            .await
            .expect("hole punch succeeded");
        assert_eq!(win.0, "lan-p2p");

        let mut stream = cli_mux
            .open_tcp_stream("127.0.0.1", echo_port, 3.0)
            .await
            .expect("open tcp stream");
        let payload = b"rust-kernel-sack-multiplexed-payload-1234567890".repeat(80);
        stream.write_all(&payload).await.unwrap();
        stream.send_fin().await;

        let mut received = Vec::new();
        while let Some(ch) = stream.read_chunk().await {
            received.extend_from_slice(&ch);
        }
        assert_eq!(received, payload);

        cli_mux.close(true).await;
        srv_mux.close(false).await;
    }
}
