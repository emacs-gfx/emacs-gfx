//! Auto-healing P2P UDP + SSH Remote Gateway, Smart Split-Tunneling SOCKS5 proxy,
//! Remote RPC Multiplexer, and Token-Scoped Read-Only `StaticMountServer`.

use crate::fabric::p2p::{
    bridge_async_io, gather_udp_candidates, should_route_via_remote, PacketCipher, UdpMuxSession,
};
use rand::RngCore;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::net::{SocketAddr, TcpListener as StdTcpListener, UdpSocket as StdUdpSocket};
use std::path::{Component, Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream, UdpSocket};
use tokio::process::{Child, Command};
use tokio::sync::Mutex;
use tokio::time::{timeout, Duration};

// ---------------------------------------------------------------------------
// Token-Scoped Read-Only Loopback StaticMountServer (Ports 52000..64900)
// ---------------------------------------------------------------------------

struct MountEntry {
    token: String,
    root_dir: PathBuf,
    default_rel: String,
}

/// Ephemeral high-port read-only HTTP server supporting HTTP 206 `Range`,
/// sibling CSS/JS/image assets, directory listings, and Markdown typography preview.
pub struct StaticMountServer {
    port: Mutex<u16>,
    mounts: Arc<Mutex<HashMap<String, MountEntry>>>,
}

impl StaticMountServer {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            port: Mutex::new(0),
            mounts: Arc::new(Mutex::new(HashMap::new())),
        })
    }

    pub async fn port(&self) -> u16 {
        *self.port.lock().await
    }

    async fn ensure_listening(self: &Arc<Self>) -> Result<u16, String> {
        let mut guard = self.port.lock().await;
        if *guard > 0 {
            return Ok(*guard);
        }
        let mut bound = None;
        for candidate in (52000u16..=64880).step_by(17) {
            if let Ok(std_l) = StdTcpListener::bind(("127.0.0.1", candidate)) {
                let _ = std_l.set_nonblocking(true);
                if let Ok(tl) = TcpListener::from_std(std_l) {
                    bound = Some((candidate, tl));
                    break;
                }
            }
        }
        let (port, listener) = match bound {
            Some(pair) => pair,
            None => {
                let tl = TcpListener::bind("127.0.0.1:0")
                    .await
                    .map_err(|e| e.to_string())?;
                let p = tl.local_addr().map_err(|e| e.to_string())?.port();
                (p, tl)
            }
        };
        *guard = port;
        let mounts = Arc::clone(&self.mounts);
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let m = Arc::clone(&mounts);
                tokio::spawn(async move {
                    let _ = handle_static_http_conn(stream, m).await;
                });
            }
        });
        Ok(port)
    }

    pub async fn mount_path(self: &Arc<Self>, raw_path: &str) -> Result<Value, String> {
        let expanded = expand_tilde(raw_path);
        let canon = crate::vault::clean_canonicalize(&expanded)
            .map_err(|e| format!("路径不存在或不可读 ({raw_path}): {e}"))?;
        let (root_dir, default_rel, is_dir) = if canon.is_dir() {
            let def = if canon.join("index.html").is_file() {
                "index.html".to_string()
            } else if canon.join("README.md").is_file() {
                "README.md".to_string()
            } else {
                String::new()
            };
            (canon, def, true)
        } else {
            let parent = canon
                .parent()
                .ok_or_else(|| "无法解析文件父目录".to_string())?
                .to_path_buf();
            let fname = canon
                .file_name()
                .and_then(|s| s.to_str())
                .ok_or_else(|| "无效文件名".to_string())?
                .to_string();
            (parent, fname, false)
        };

        let port = self.ensure_listening().await?;

        // Reuse existing mount for same root_dir if already registered.
        let mut mounts = self.mounts.lock().await;
        let token = if let Some((_, existing)) =
            mounts.iter().find(|(_, m)| m.root_dir == root_dir)
        {
            existing.token.clone()
        } else {
            let mut tb = [0u8; 12];
            rand::thread_rng().fill_bytes(&mut tb);
            let tok: String = tb.iter().map(|b| format!("{b:02x}")).collect();
            mounts.insert(
                tok.clone(),
                MountEntry {
                    token: tok.clone(),
                    root_dir: root_dir.clone(),
                    default_rel: default_rel.clone(),
                },
            );
            tok
        };

        let encoded_rel = percent_encode_path(&default_rel);
        let url = if encoded_rel.is_empty() {
            format!("http://127.0.0.1:{port}/s/{token}/")
        } else {
            format!("http://127.0.0.1:{port}/s/{token}/{encoded_rel}")
        };
        Ok(json!({
            "ok": true,
            "url": url,
            "port": port,
            "token": token,
            "is_dir": is_dir,
            "root_dir": root_dir.to_string_lossy(),
            "entry": default_rel,
        }))
    }
}

async fn handle_static_http_conn(
    mut stream: TcpStream,
    mounts: Arc<Mutex<HashMap<String, MountEntry>>>,
) -> Result<(), std::io::Error> {
    let mut reader = BufReader::new(&mut stream);
    let mut req_line = String::new();
    if reader.read_line(&mut req_line).await? == 0 {
        return Ok(());
    }
    let parts: Vec<&str> = req_line.trim().split_whitespace().collect();
    if parts.len() < 2 {
        return Ok(());
    }
    let method = parts[0];
    let raw_target = parts[1];
    if method != "GET" && method != "HEAD" {
        return write_http_simple(&mut stream, 405, "Method Not Allowed", "text/plain", b"Method Not Allowed").await;
    }

    let mut range_hdr: Option<String> = None;
    loop {
        let mut hline = String::new();
        if reader.read_line(&mut hline).await? == 0 || hline == "\r\n" || hline == "\n" {
            break;
        }
        if let Some((k, v)) = hline.split_once(':') {
            if k.trim().eq_ignore_ascii_case("range") {
                range_hdr = Some(v.trim().to_string());
            }
        }
    }

    let path_only = raw_target.split(['?', '#']).next().unwrap_or("/");
    let after_prefix = path_only
        .strip_prefix("/s/")
        .or_else(|| path_only.strip_prefix("/m/"));
    let Some(after_m) = after_prefix else {
        return write_http_simple(&mut stream, 404, "Not Found", "text/plain", b"Not Found").await;
    };
    let (token, rel_encoded) = match after_m.split_once('/') {
        Some((t, r)) => (t, r),
        None => (after_m, ""),
    };

    let root_and_def = {
        let m = mounts.lock().await;
        m.get(token)
            .map(|e| (e.root_dir.clone(), e.default_rel.clone()))
    };
    let Some((root_dir, default_rel)) = root_and_def else {
        return write_http_simple(&mut stream, 403, "Forbidden", "text/plain", b"Invalid mount token").await;
    };

    let decoded_rel = percent_decode_path(rel_encoded);
    if has_parent_traversal(&decoded_rel) {
        return write_http_simple(&mut stream, 403, "Forbidden", "text/plain", b"Path traversal blocked").await;
    }

    let candidate = if decoded_rel.is_empty() && !default_rel.is_empty() {
        root_dir.join(&default_rel)
    } else {
        root_dir.join(decoded_rel.trim_start_matches('/'))
    };

    let Ok(canon) = crate::vault::clean_canonicalize(&candidate) else {
        return write_http_simple(&mut stream, 404, "Not Found", "text/plain", b"File not found").await;
    };
    if !canon.starts_with(&root_dir) {
        return write_http_simple(&mut stream, 403, "Forbidden", "text/plain", b"Outside mount root").await;
    }

    if canon.is_dir() {
        if canon.join("index.html").is_file() {
            return serve_regular_file(&mut stream, &canon.join("index.html"), method == "HEAD", range_hdr.as_deref()).await;
        }
        let html = render_directory_html(&root_dir, &canon, token);
        return write_http_simple(
            &mut stream,
            200,
            "OK",
            "text/html; charset=utf-8",
            if method == "HEAD" { &[] } else { html.as_bytes() },
        )
        .await;
    }

    let ext = canon
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if matches!(ext.as_str(), "md" | "markdown" | "org") && !raw_target.contains("raw=1") {
        let raw_txt = std::fs::read_to_string(&canon).unwrap_or_default();
        let title = canon.file_name().and_then(|s| s.to_str()).unwrap_or("Document");
        let html = render_markdown_preview_html(title, &raw_txt);
        return write_http_simple(
            &mut stream,
            200,
            "OK",
            "text/html; charset=utf-8",
            if method == "HEAD" { &[] } else { html.as_bytes() },
        )
        .await;
    }

    serve_regular_file(&mut stream, &canon, method == "HEAD", range_hdr.as_deref()).await
}

async fn serve_regular_file(
    stream: &mut TcpStream,
    path: &Path,
    head_only: bool,
    range_hdr: Option<&str>,
) -> Result<(), std::io::Error> {
    let mut file = tokio::fs::File::open(path).await?;
    let total = file.metadata().await?.len();
    let mime = guess_mime_type(path);

    if let Some(rh) = range_hdr {
        if let Some(spec) = rh.strip_prefix("bytes=") {
            if let Some((s_str, e_str)) = spec.split(',').next().unwrap_or("").split_once('-') {
                let start_opt = if s_str.is_empty() {
                    None
                } else {
                    s_str.parse::<u64>().ok()
                };
                let end_opt = if e_str.is_empty() {
                    None
                } else {
                    e_str.parse::<u64>().ok()
                };
                let range_pair = match (start_opt, end_opt) {
                    (Some(s), Some(e)) if s <= e && s < total => Some((s, e.min(total - 1))),
                    (Some(s), None) if s < total => Some((s, total - 1)),
                    (None, Some(sfx)) if sfx > 0 && total > 0 => {
                        Some((total.saturating_sub(sfx), total - 1))
                    }
                    _ => None,
                };
                if let Some((start, end)) = range_pair {
                    let len = end - start + 1;
                    let hdr = format!(
                        "HTTP/1.1 206 Partial Content\r\nContent-Type: {mime}\r\nAccept-Ranges: bytes\r\nContent-Range: bytes {start}-{end}/{total}\r\nContent-Length: {len}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
                    );
                    stream.write_all(hdr.as_bytes()).await?;
                    if !head_only {
                        use tokio::io::AsyncSeekExt;
                        file.seek(std::io::SeekFrom::Start(start)).await?;
                        let mut take = file.take(len);
                        tokio::io::copy(&mut take, stream).await?;
                    }
                    return Ok(());
                }
            }
        }
    }

    let hdr = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: {mime}\r\nAccept-Ranges: bytes\r\nContent-Length: {total}\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
    );
    stream.write_all(hdr.as_bytes()).await?;
    if !head_only {
        tokio::io::copy(&mut file, stream).await?;
    }
    Ok(())
}

async fn write_http_simple(
    stream: &mut TcpStream,
    code: u16,
    reason: &str,
    ctype: &str,
    body: &[u8],
) -> Result<(), std::io::Error> {
    let hdr = format!(
        "HTTP/1.1 {code} {reason}\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(hdr.as_bytes()).await?;
    if !body.is_empty() {
        stream.write_all(body).await?;
    }
    Ok(())
}

fn render_directory_html(root: &Path, dir: &Path, token: &str) -> String {
    let rel = dir.strip_prefix(root).unwrap_or(Path::new(""));
    let rel_str = rel.to_string_lossy();
    let mut rows = String::new();
    if let Ok(rd) = std::fs::read_dir(dir) {
        let mut entries: Vec<_> = rd.flatten().collect();
        entries.sort_by_key(|e| {
            let is_d = e.path().is_dir();
            (!is_d, e.file_name())
        });
        for ent in entries {
            let name = ent.file_name().to_string_lossy().to_string();
            let sub_rel = if rel_str.is_empty() {
                name.clone()
            } else {
                format!("{rel_str}/{name}")
            };
            let suffix = if ent.path().is_dir() { "/" } else { "" };
            let href = format!("/s/{token}/{}{suffix}", percent_encode_path(&sub_rel));
            let esc = html_escape(&name);
            rows.push_str(&format!("<li><a href=\"{href}\">{esc}{suffix}</a></li>\n"));
        }
    }
    format!(
        "<!doctype html><html><head><meta charset=\"utf-8\"><title>Index of /{}</title>\
         <style>body{{background:#14161b;color:#e4e8ef;font:16px/1.65 \"PragmataPro\",\"LXGW WenKai\",\"霞鹜文楷\",\"PingFang SC\",sans-serif;max-width:860px;margin:2.2rem auto;padding:0 1.5rem}}\
         a{{color:#7aa2f7;text-decoration:none}}a:hover{{text-decoration:underline}}li{{margin:.3rem 0}}</style></head>\
         <body><h2>/{}</h2><ul>{rows}</ul></body></html>",
        html_escape(&rel_str),
        html_escape(&rel_str)
    )
}

fn render_markdown_preview_html(title: &str, raw: &str) -> String {
    format!(
        "<!doctype html><html><head><meta charset=\"utf-8\"><title>{}</title>\
         <style>body{{background:#14161b;color:#e4e8ef;font:16px/1.75 \"PragmataPro\",\"LXGW WenKai\",\"霞鹜文楷\",\"PingFang SC\",sans-serif;max-width:880px;margin:2.2rem auto;padding:0 1.5rem}}\
         pre{{white-space:pre-wrap;word-break:break-word;font:15px/1.65 \"PragmataPro\",\"LXGW WenKai Mono\",\"霞鹜文楷等宽\",ui-monospace,monospace;background:#1b1e26;padding:1.25rem;border-radius:8px;border:1px solid #2a2f3d}}</style></head>\
         <body><h2>{}</h2><pre>{}</pre></body></html>",
        html_escape(title),
        html_escape(title),
        html_escape(raw)
    )
}

fn html_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

fn has_parent_traversal(rel: &str) -> bool {
    Path::new(rel)
        .components()
        .any(|c| matches!(c, Component::ParentDir))
}

fn percent_encode_path(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~' | b'/') {
            out.push(b as char);
        } else {
            use std::fmt::Write;
            let _ = write!(&mut out, "%{b:02X}");
        }
    }
    out
}

fn percent_decode_path(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex_s) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(v) = u8::from_str_radix(hex_s, 16) {
                    out.push(v);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).to_string()
}

fn guess_mime_type(path: &Path) -> &'static str {
    match path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase()
        .as_str()
    {
        "html" | "htm" => "text/html; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "js" | "mjs" => "application/javascript; charset=utf-8",
        "json" => "application/json; charset=utf-8",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "pdf" => "application/pdf",
        "mp4" => "video/mp4",
        "webm" => "video/webm",
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "wasm" => "application/wasm",
        _ => "text/plain; charset=utf-8",
    }
}

pub fn expand_tilde(raw: &str) -> PathBuf {
    let s = raw.trim();
    if s == "~" {
        if let Ok(h) = std::env::var("HOME") {
            return PathBuf::from(h);
        }
    } else if let Some(rest) = s.strip_prefix("~/") {
        if let Ok(h) = std::env::var("HOME") {
            return PathBuf::from(h).join(rest);
        }
    }
    PathBuf::from(s)
}

// ---------------------------------------------------------------------------
// ManagedRemoteGateway (P2P UDP + Auto-Healing SSH + Split-Tunnel SOCKS5 + RPC)
// ---------------------------------------------------------------------------

const EMBEDDED_PEER_AGENT_PY: &str = include_str!("peer_agent.py");

pub struct ManagedRemoteGateway {
    pub slug: String,
    pub host: String,
    pub ssh_target: String,
    pub ssh_port: Option<u16>,
    pub profile: String,
    pub session_id: String,
    pub remote_session: String,
    pub socks_port: u16,
    req_seq: AtomicI64,
    ssh_rpc_pool: Mutex<Option<BufReader<TcpStream>>>,
    inner: Mutex<GatewayState>,
}

struct GatewayState {
    egress_mode: String,
    transport_pref: String,
    active_transport: String, // "p2p" | "ssh" | "offline"
    active_path: String,
    rtt_ms: f64,
    link_state: String,
    last_error: String,
    peer_kind: String,
    remote_hostname: String,
    remote_token: String,
    remote_broker_transport: String,
    remote_broker_addr: String,
    has_broker: bool,
    has_worker: bool,
    dev_ports: Vec<Value>,
    custom_hosts: HashSet<String>,
    p2p_mux: Option<Arc<UdpMuxSession>>,
    ssh_child: Option<Child>,
    ssh_socks_port: u16,
    ssh_rpc_port: u16,
    loopback_forwards: HashMap<u16, (u16, Vec<tokio::task::AbortHandle>)>,
    closed: bool,
}

impl ManagedRemoteGateway {
    #[allow(clippy::too_many_arguments)]
    pub async fn connect(
        slug: String,
        host: String,
        ssh_port_override: Option<u16>,
        ssh_password: Option<String>,
        profile: String,
        session_id: String,
        remote_session: String,
        egress_mode: String,
        transport_pref: String,
        on_ports_change: Arc<dyn Fn(String, Vec<Value>, Vec<Value>) + Send + Sync>,
    ) -> Result<(Arc<Self>, Value), String> {
        let ep = parse_ssh_endpoint(&host, ssh_port_override);
        let socks_listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|e| format!("绑定本地 SOCKS5 失败: {e}"))?;
        let socks_port = socks_listener
            .local_addr()
            .map_err(|e| e.to_string())?
            .port();

        let gw = Arc::new(Self {
            slug: slug.clone(),
            host: ep.display_host.clone(),
            ssh_target: ep.ssh_target,
            ssh_port: ep.ssh_port,
            profile,
            session_id,
            remote_session: remote_session.clone(),
            socks_port,
            req_seq: AtomicI64::new(1),
            ssh_rpc_pool: Mutex::new(None),
            inner: Mutex::new(GatewayState {
                egress_mode: if egress_mode == "full" {
                    "full".into()
                } else {
                    "split".into()
                },
                transport_pref: transport_pref.clone(),
                active_transport: "offline".into(),
                active_path: "connecting".into(),
                rtt_ms: 0.0,
                link_state: "connecting".into(),
                last_error: String::new(),
                peer_kind: "native".into(),
                remote_hostname: ep.host_only,
                remote_token: String::new(),
                remote_broker_transport: "unix".into(),
                remote_broker_addr: String::new(),
                has_broker: false,
                has_worker: false,
                dev_ports: Vec::new(),
                custom_hosts: HashSet::new(),
                p2p_mux: None,
                ssh_child: None,
                ssh_socks_port: 0,
                ssh_rpc_port: 0,
                loopback_forwards: HashMap::new(),
                closed: false,
            }),
        });

        let initial_probe = gw
            .establish_link(ssh_password.as_deref(), Arc::clone(&on_ports_change))
            .await?;

        // Spawn constant local SOCKS5 split-tunneling server.
        let socks_gw = Arc::clone(&gw);
        tokio::spawn(async move {
            while let Ok((client, _)) = socks_listener.accept().await {
                if socks_gw.inner.lock().await.closed {
                    break;
                }
                let g = Arc::clone(&socks_gw);
                tokio::spawn(async move {
                    let _ = g.serve_socks5_client(client).await;
                });
            }
        });

        Ok((gw, initial_probe))
    }

    async fn establish_link(
        self: &Arc<Self>,
        ssh_password: Option<&str>,
        on_ports_change: Arc<dyn Fn(String, Vec<Value>, Vec<Value>) + Send + Sync>,
    ) -> Result<Value, String> {
        let std_udp = StdUdpSocket::bind("0.0.0.0:0").map_err(|e| e.to_string())?;
        let want_p2p = {
            let st = self.inner.lock().await;
            st.transport_pref != "ssh"
        };
        let client_cands = if want_p2p {
            gather_udp_candidates(&std_udp, true)
        } else {
            Vec::new()
        };

        let mut psk_bytes = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut psk_bytes);
        let psk_hex: String = psk_bytes.iter().map(|b| format!("{b:02x}")).collect();
        let session_tag = rand::thread_rng().next_u32();

        let probe_info = bootstrap_remote_over_ssh(
            &self.ssh_target,
            self.ssh_port,
            ssh_password,
            &self.remote_session,
            want_p2p,
            &psk_hex,
            session_tag,
            &client_cands,
        )
        .await?;

        let r_hostname = probe_info
            .get("hostname")
            .and_then(|v| v.as_str())
            .unwrap_or(&self.host)
            .to_string();
        let r_tok = probe_info
            .get("broker_token")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let r_btrans = probe_info
            .get("broker_transport")
            .and_then(|v| v.as_str())
            .unwrap_or("unix")
            .to_string();
        let r_baddr = probe_info
            .get("broker_address")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let has_broker = probe_info
            .get("has_broker")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let has_worker = probe_info
            .get("has_worker")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let peer_kind = probe_info
            .get("peer_kind")
            .and_then(|v| v.as_str())
            .unwrap_or("native")
            .to_string();
        let dev_ports = probe_info
            .get("dev_ports")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let custom_hosts: HashSet<String> = probe_info
            .get("custom_hosts")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|x| x.as_str().map(|s| s.to_ascii_lowercase()))
                    .collect()
            })
            .unwrap_or_default();

        {
            let mut st = self.inner.lock().await;
            st.remote_hostname = r_hostname;
            st.remote_token = r_tok;
            st.remote_broker_transport = r_btrans;
            st.remote_broker_addr = r_baddr.clone();
            st.has_broker = has_broker;
            st.has_worker = has_worker;
            st.peer_kind = peer_kind;
            st.dev_ports = dev_ports;
            st.custom_hosts = custom_hosts;
        }

        // 1. Try P2P UDP hole-punching if remote agent returned candidates.
        if want_p2p {
            if let Some(p2p_obj) = probe_info.get("p2p") {
                if let Some(rcands) = p2p_obj.get("candidates").and_then(|v| v.as_array()) {
                    if !rcands.is_empty() {
                        let _ = std_udp.set_nonblocking(true);
                        if let Ok(async_udp) = UdpSocket::from_std(std_udp) {
                            if let Ok(cipher) = PacketCipher::new(&psk_hex, session_tag, true) {
                                let gw_weak = Arc::downgrade(self);
                                let ports_cb_fn = Arc::clone(&on_ports_change);
                                let slug_cp = self.slug.clone();
                                let mux = UdpMuxSession::new(
                                    async_udp,
                                    cipher,
                                    true,
                                    None,
                                    0.0,
                                    Some(Arc::new(move |new_ports| {
                                        if let Some(gw_strong) = gw_weak.upgrade() {
                                            let cb = Arc::clone(&ports_cb_fn);
                                            let sl = slug_cp.clone();
                                            tokio::spawn(async move {
                                                gw_strong.update_dev_ports(new_ports, &cb, &sl).await;
                                            });
                                        }
                                    })),
                                    None,
                                );
                                mux.spawn_loops();
                                if let Some((win_kind, rtt)) = mux.hole_punch(rcands, 2.2).await {
                                    {
                                        let mut st = self.inner.lock().await;
                                        st.active_transport = "p2p".into();
                                        st.active_path = win_kind;
                                        st.rtt_ms = (rtt * 10.0).round() / 10.0;
                                        st.link_state = "connected".into();
                                        st.last_error.clear();
                                        st.p2p_mux = Some(mux);
                                    }
                                    self.verify_broker_ping().await;
                                    return Ok(probe_info);
                                }
                                mux.close(false).await;
                            }
                        }
                    }
                }
            }
        }

        if self.inner.lock().await.transport_pref == "p2p" {
            return Err("P2P UDP 打洞超时且当前指定了 --transport p2p".into());
        }

        // 2. Fallback to auto-managed SSH dynamic + Unix/TCP forward tunnel.
        self.start_ssh_tunnel_fallback(&r_baddr).await?;
        self.verify_broker_ping().await;
        Ok(probe_info)
    }

    async fn verify_broker_ping(&self) {
        let has_b = self.inner.lock().await.has_broker;
        if !has_b {
            let mut st = self.inner.lock().await;
            st.link_state = "degraded".into();
            st.last_error = "Remote Mesh peer agent failed to start".into();
            return;
        }
        let t0 = std::time::Instant::now();
        match self.remote_rpc("broker.ping", json!({}), 4.0).await {
            Ok(_) => {
                let ms = (t0.elapsed().as_secs_f64() * 1000.0 * 10.0).round() / 10.0;
                let mut st = self.inner.lock().await;
                st.link_state = "connected".into();
                st.last_error.clear();
                if st.active_transport == "ssh" || st.rtt_ms <= 0.05 {
                    st.rtt_ms = ms.max(0.2);
                }
            }
            Err(err) => {
                let mut st = self.inner.lock().await;
                st.link_state = "degraded".into();
                st.last_error = err;
            }
        }
    }

    async fn start_ssh_tunnel_fallback(&self, remote_broker_addr: &str) -> Result<(), String> {
        let ssh_socks = pick_free_local_port()?;
        let ssh_rpc = if !remote_broker_addr.is_empty() {
            pick_free_local_port()?
        } else {
            0
        };
        let mut cmd = Command::new("ssh");
        cmd.args(build_ssh_tunnel_args(
            &self.ssh_target,
            self.ssh_port,
            ssh_socks,
            ssh_rpc,
            remote_broker_addr,
        ))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true);

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("启动 SSH 隧道失败: {e}"))?;

        // Wait up to 4s for local SSH SOCKS port to accept connections.
        let deadline = std::time::Instant::now() + Duration::from_secs(4);
        let mut ready = false;
        while std::time::Instant::now() < deadline {
            if let Ok(Some(exit_st)) = child.try_wait() {
                return Err(format!("SSH 隧道启动即退出 ({exit_st})"));
            }
            if TcpStream::connect(("127.0.0.1", ssh_socks)).await.is_ok() {
                ready = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
        if !ready {
            return Err(format!("SSH 隧道连接 {} 超时", self.host));
        }

        let mut st = self.inner.lock().await;
        st.active_transport = "ssh".into();
        st.active_path = "ssh-mux".into();
        st.link_state = "connected".into();
        st.ssh_socks_port = ssh_socks;
        st.ssh_rpc_port = ssh_rpc;
        st.ssh_child = Some(child);
        Ok(())
    }

    async fn update_dev_ports(
        &self,
        new_ports: Vec<Value>,
        cb: &Arc<dyn Fn(String, Vec<Value>, Vec<Value>) + Send + Sync>,
        slug: &str,
    ) {
        let added = {
            let mut st = self.inner.lock().await;
            let old_set: HashSet<i64> = st
                .dev_ports
                .iter()
                .filter_map(|p| p.get("port").and_then(|v| v.as_i64()))
                .collect();
            let diff: Vec<Value> = new_ports
                .iter()
                .filter(|p| {
                    p.get("port")
                        .and_then(|v| v.as_i64())
                        .is_some_and(|n| !old_set.contains(&n))
                })
                .cloned()
                .collect();
            if diff.is_empty() && st.dev_ports.len() == new_ports.len() {
                return;
            }
            st.dev_ports = new_ports.clone();
            diff
        };
        cb(slug.to_string(), new_ports, added);
    }

    /// Execute a JSON-RPC 2.0 call directly against the remote Mesh peer daemon!
    pub async fn remote_rpc(&self, method: &str, params: Value, timeout_sec: f64) -> Result<Value, String> {
        let (p2p_mux, ssh_rpc_port, token, rsid) = {
            let mut st = self.inner.lock().await;
            if st.p2p_mux.is_none() {
                if let Some(child) = st.ssh_child.as_mut() {
                    if let Ok(Some(exit_st)) = child.try_wait() {
                        st.link_state = "offline".into();
                        st.last_error = format!("SSH tunnel disconnected ({exit_st})");
                        return Err(st.last_error.clone());
                    }
                }
            }
            if !st.has_broker {
                st.link_state = "degraded".into();
                st.last_error = "Remote Mesh peer agent is not running".into();
                return Err(st.last_error.clone());
            }
            (
                st.p2p_mux.clone(),
                st.ssh_rpc_port,
                st.remote_token.clone(),
                self.remote_session.clone(),
            )
        };
        let t0 = std::time::Instant::now();
        let req_id = self.req_seq.fetch_add(1, Ordering::Relaxed) + 100;
        let hello = serde_json::to_vec(&json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "client.hello",
            "params": {
                "token": token,
                "client_id": format!("peer_{}", self.slug),
                "label": "remote-peer-link",
                "kind": "peer",
                "pid": std::process::id(),
                "session_id": rsid,
            }
        }))
        .unwrap();
        let call_frame = serde_json::to_vec(&json!({
            "jsonrpc": "2.0",
            "id": req_id,
            "method": method,
            "params": params,
        }))
        .unwrap();

        let raw_reply: Result<Value, String> = if let Some(mux) = p2p_mux {
            match mux.open_broker_stream(timeout_sec.min(6.0)).await {
                Ok(mut st) => {
                    let mut batch = hello.clone();
                    batch.push(b'\n');
                    batch.extend_from_slice(&call_frame);
                    batch.push(b'\n');
                    if let Err(e) = st.write_all(&batch).await {
                        Err(e)
                    } else {
                        let mut acc = Vec::new();
                        let fut = async {
                            while let Some(ch) = st.read_chunk().await {
                                acc.extend_from_slice(&ch);
                                for line in acc.split(|&b| b == b'\n') {
                                    if line.is_empty() {
                                        continue;
                                    }
                                    if let Ok(v) = serde_json::from_slice::<Value>(line) {
                                        if v.get("id").and_then(|i| i.as_i64()) == Some(req_id) {
                                            st.send_fin().await;
                                            return Ok(v);
                                        }
                                    }
                                }
                            }
                            Err("Remote P2P RPC stream closed unexpectedly".to_string())
                        };
                        timeout(Duration::from_secs_f64(timeout_sec), fut)
                            .await
                            .unwrap_or_else(|_| Err(format!("Remote RPC {method} timed out")))
                    }
                }
                Err(e) => Err(e),
            }
        } else if ssh_rpc_port > 0 {
            self.call_pooled_ssh_rpc(ssh_rpc_port, &hello, &call_frame, req_id, method, timeout_sec)
                .await
        } else {
            Err("No RPC channel available on remote gateway".into())
        };

        match raw_reply {
            Ok(frame) => {
                let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
                {
                    let mut st = self.inner.lock().await;
                    st.link_state = "connected".into();
                    st.last_error.clear();
                    if st.active_transport == "ssh"
                        && (method == "broker.ping" || st.rtt_ms <= 0.05 || elapsed_ms < st.rtt_ms)
                    {
                        let smoothed = if st.rtt_ms <= 0.05 || method == "broker.ping" {
                            elapsed_ms
                        } else {
                            st.rtt_ms * 0.65 + elapsed_ms * 0.35
                        };
                        st.rtt_ms = (smoothed.max(0.2) * 10.0).round() / 10.0;
                    }
                }
                parse_rpc_reply(frame)
            }
            Err(transport_err) => {
                let mut st = self.inner.lock().await;
                st.link_state = "offline".into();
                st.last_error = transport_err.clone();
                Err(transport_err)
            }
        }
    }

    async fn call_pooled_ssh_rpc(
        &self,
        ssh_rpc_port: u16,
        hello: &[u8],
        call_frame: &[u8],
        req_id: i64,
        method: &str,
        timeout_sec: f64,
    ) -> Result<Value, String> {
        let mut pool = self.ssh_rpc_pool.lock().await;
        for attempt in 0..2 {
            if pool.is_none() {
                let tcp = timeout(
                    Duration::from_secs(4),
                    TcpStream::connect(("127.0.0.1", ssh_rpc_port)),
                )
                .await
                .map_err(|_| "Connecting to SSH RPC tunnel timed out".to_string())?
                .map_err(|e| format!("SSH RPC tunnel refused connection: {e}"))?;
                let _ = tcp.set_nodelay(true);
                let mut reader = BufReader::new(tcp);
                let mut greet = Vec::with_capacity(hello.len() + 1);
                greet.extend_from_slice(hello);
                greet.push(b'\n');
                if let Err(e) = reader.get_mut().write_all(&greet).await {
                    if attempt == 0 {
                        continue;
                    }
                    return Err(e.to_string());
                }
                let mut gline = String::new();
                match timeout(Duration::from_secs(4), reader.read_line(&mut gline)).await {
                    Ok(Ok(n)) if n > 0 => {
                        *pool = Some(reader);
                    }
                    _ => {
                        if attempt == 0 {
                            continue;
                        }
                        return Err("SSH RPC handshake closed unexpectedly".to_string());
                    }
                }
            }

            if let Some(reader) = pool.as_mut() {
                let mut payload = Vec::with_capacity(call_frame.len() + 1);
                payload.extend_from_slice(call_frame);
                payload.push(b'\n');
                if reader.get_mut().write_all(&payload).await.is_err() {
                    *pool = None;
                    if attempt == 0 {
                        continue;
                    }
                    return Err("SSH RPC write failed".to_string());
                }
                let fut = async {
                    loop {
                        let mut line = String::new();
                        match reader.read_line(&mut line).await {
                            Ok(0) | Err(_) => return Err("EOF"),
                            Ok(_) => {
                                if let Ok(v) = serde_json::from_str::<Value>(line.trim()) {
                                    if v.get("id").and_then(|i| i.as_i64()) == Some(req_id) {
                                        return Ok(v);
                                    }
                                }
                            }
                        }
                    }
                };
                match timeout(Duration::from_secs_f64(timeout_sec), fut).await {
                    Ok(Ok(v)) => return Ok(v),
                    Ok(Err(_)) => {
                        *pool = None;
                        if attempt == 0 {
                            continue;
                        }
                        return Err("Remote SSH RPC tunnel closed".to_string());
                    }
                    Err(_) => {
                        *pool = None;
                        return Err(format!("Remote RPC {method} timed out"));
                    }
                }
            }
        }
        Err("Remote SSH RPC failed".to_string())
    }

    async fn serve_socks5_client(&self, mut client: TcpStream) -> Result<(), std::io::Error> {
        let mut hdr = [0u8; 2];
        client.read_exact(&mut hdr).await?;
        if hdr[0] != 0x05 {
            return Ok(());
        }
        let nmethods = hdr[1] as usize;
        let mut methods = vec![0u8; nmethods];
        client.read_exact(&mut methods).await?;
        client.write_all(&[0x05, 0x00]).await?;

        let mut req = [0u8; 4];
        client.read_exact(&mut req).await?;
        if req[0] != 0x05 || req[1] != 0x01 {
            let _ = client
                .write_all(&[0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                .await;
            return Ok(());
        }
        let target_host = match req[3] {
            0x01 => {
                let mut ip = [0u8; 4];
                client.read_exact(&mut ip).await?;
                std::net::Ipv4Addr::from(ip).to_string()
            }
            0x03 => {
                let mut len = [0u8; 1];
                client.read_exact(&mut len).await?;
                let mut dom = vec![0u8; len[0] as usize];
                client.read_exact(&mut dom).await?;
                String::from_utf8_lossy(&dom).to_string()
            }
            0x04 => {
                let mut ip6 = [0u8; 16];
                client.read_exact(&mut ip6).await?;
                std::net::Ipv6Addr::from(ip6).to_string()
            }
            _ => return Ok(()),
        };
        let mut port_b = [0u8; 2];
        client.read_exact(&mut port_b).await?;
        let target_port = u16::from_be_bytes(port_b);

        let (route_remote, p2p_mux, ssh_socks) = {
            let st = self.inner.lock().await;
            let via_rem = should_route_via_remote(
                &target_host,
                &st.egress_mode,
                &st.remote_hostname,
                &st.custom_hosts,
            );
            (via_rem, st.p2p_mux.clone(), st.ssh_socks_port)
        };

        if route_remote {
            if let Some(mux) = p2p_mux {
                match mux.open_tcp_stream(&target_host, target_port, 8.0).await {
                    Ok(mux_st) => {
                        client
                            .write_all(&[0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                            .await?;
                        let (r, w) = client.into_split();
                        bridge_async_io(mux_st, r, w).await;
                        return Ok(());
                    }
                    Err(_) => {
                        let _ = client
                            .write_all(&[0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                            .await;
                        return Ok(());
                    }
                }
            } else if ssh_socks > 0 {
                if let Ok(mut upstream) = TcpStream::connect(("127.0.0.1", ssh_socks)).await {
                    upstream.write_all(&[0x05, 0x01, 0x00]).await?;
                    let mut gr = [0u8; 2];
                    upstream.read_exact(&mut gr).await?;
                    let hb = target_host.as_bytes();
                    let mut sreq = Vec::with_capacity(7 + hb.len());
                    sreq.extend_from_slice(&[0x05, 0x01, 0x00, 0x03, hb.len() as u8]);
                    sreq.extend_from_slice(hb);
                    sreq.extend_from_slice(&target_port.to_be_bytes());
                    upstream.write_all(&sreq).await?;
                    let mut rep = [0u8; 10];
                    if upstream.read_exact(&mut rep).await.is_ok() && rep[1] == 0x00 {
                        client
                            .write_all(&[0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                            .await?;
                        let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
                        return Ok(());
                    }
                }
                let _ = client
                    .write_all(&[0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                    .await;
                return Ok(());
            }
        }

        // Direct local egress (honoring local SingBox HTTP/SOCKS5 system proxy if configured).
        match connect_local_direct_or_env_proxy(&target_host, target_port).await {
            Ok(mut direct) => {
                client
                    .write_all(&[0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                    .await?;
                let _ = tokio::io::copy_bidirectional(&mut client, &mut direct).await;
            }
            Err(_) => {
                let _ = client
                    .write_all(&[0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                    .await;
            }
        }
        Ok(())
    }

    pub async fn set_egress_mode(&self, mode: &str) {
        let mut st = self.inner.lock().await;
        st.egress_mode = if mode == "full" {
            "full".into()
        } else {
            "split".into()
        };
    }

    async fn forward_loopback_conn(&self, mut client: TcpStream, rport: u16) -> Result<(), std::io::Error> {
        let (p2p_mux, ssh_socks) = {
            let st = self.inner.lock().await;
            (st.p2p_mux.clone(), st.ssh_socks_port)
        };
        if let Some(mux) = p2p_mux {
            if let Ok(mux_st) = mux.open_tcp_stream("127.0.0.1", rport, 8.0).await {
                let (r, w) = client.into_split();
                bridge_async_io(mux_st, r, w).await;
                return Ok(());
            }
        }
        if ssh_socks > 0 {
            if let Ok(mut upstream) = TcpStream::connect(("127.0.0.1", ssh_socks)).await {
                upstream.write_all(&[0x05, 0x01, 0x00]).await?;
                let mut gr = [0u8; 2];
                upstream.read_exact(&mut gr).await?;
                let hb = b"127.0.0.1";
                let mut sreq = Vec::with_capacity(7 + hb.len());
                sreq.extend_from_slice(&[0x05, 0x01, 0x00, 0x03, hb.len() as u8]);
                sreq.extend_from_slice(hb);
                sreq.extend_from_slice(&rport.to_be_bytes());
                upstream.write_all(&sreq).await?;
                let mut rep = [0u8; 10];
                if upstream.read_exact(&mut rep).await.is_ok() && rep[1] == 0x00 {
                    let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
                }
            }
        }
        Ok(())
    }

    /// Ensure a local loopback TCP forwarder (`127.0.0.1:<lport>` / `[::1]:<lport>`) tunnels
    /// straight to `127.0.0.1:<rport>` on the remote host (defeating macOS `WKWebView`
    /// `nw_proxy_config` SOCKS5 bypass on loopback addresses while preserving origin when `lport == rport`).
    pub async fn ensure_loopback_forward(self: &Arc<Self>, raw_url: &str) -> String {
        let Some(parts) = crate::vault::extract_url_parts(raw_url) else {
            return raw_url.to_string();
        };
        let host = parts.host.to_ascii_lowercase();
        if !matches!(host.as_str(), "127.0.0.1" | "localhost" | "::1") {
            return raw_url.to_string();
        }
        let rport = parts
            .port
            .unwrap_or(if parts.scheme == "https" { 443 } else { 80 });
        if rport == 0 {
            return raw_url.to_string();
        }

        let lport = {
            let st = self.inner.lock().await;
            if let Some((existing_lp, handles)) = st.loopback_forwards.get(&rport) {
                if handles.iter().any(|h| !h.is_finished()) {
                    *existing_lp
                } else {
                    0
                }
            } else {
                0
            }
        };

        let final_lport = if lport > 0 {
            lport
        } else {
            let mut listeners: Vec<TcpListener> = Vec::new();
            let chosen_lp;
            let try_same = match TcpListener::bind(("127.0.0.1", rport)).await {
                Ok(l4) => match TcpListener::bind(("::1", rport)).await {
                    Ok(l6) => {
                        listeners.push(l4);
                        listeners.push(l6);
                        Some(rport)
                    }
                    Err(_) if host != "localhost" => {
                        listeners.push(l4);
                        Some(rport)
                    }
                    Err(_) => None,
                },
                Err(_) => None,
            };
            if let Some(lp) = try_same {
                chosen_lp = lp;
            } else if let Ok(l4) = TcpListener::bind(("127.0.0.1", 0)).await {
                let lp = l4.local_addr().map(|a| a.port()).unwrap_or(0);
                listeners.push(l4);
                if lp > 0 {
                    if let Ok(l6) = TcpListener::bind(("::1", lp)).await {
                        listeners.push(l6);
                    }
                }
                chosen_lp = lp;
            } else {
                return raw_url.to_string();
            }

            let mut handles = Vec::new();
            for lst in listeners {
                let g = Arc::clone(self);
                let jh = tokio::spawn(async move {
                    while let Ok((cli, _)) = lst.accept().await {
                        let g2 = Arc::clone(&g);
                        tokio::spawn(async move {
                            let _ = g2.forward_loopback_conn(cli, rport).await;
                        });
                    }
                });
                handles.push(jh.abort_handle());
            }
            self.inner
                .lock()
                .await
                .loopback_forwards
                .insert(rport, (chosen_lp, handles));
            chosen_lp
        };

        if final_lport == rport && matches!(host.as_str(), "127.0.0.1" | "localhost") {
            return raw_url.to_string();
        }
        let out_host = if host == "localhost" {
            "localhost"
        } else {
            "127.0.0.1"
        };
        let suffix = raw_url
            .find("://")
            .and_then(|i| {
                let after_scheme = &raw_url[i + 3..];
                after_scheme.find('/').map(|j| &after_scheme[j..])
            })
            .unwrap_or("");
        format!("{}://{}:{}{}", parts.scheme, out_host, final_lport, suffix)
    }

    /// Mount remote `127.0.0.1:<remote_port>` persistently onto local `127.0.0.1:<local_port>`
    /// so any local macOS/Linux CLI, IDE, or browser can invoke the remote service natively.
    pub async fn mount_port(
        self: &Arc<Self>,
        remote_port: u16,
        requested_local_port: Option<u16>,
    ) -> Result<u16, String> {
        if remote_port == 0 {
            return Err("远端端口号不能为 0".into());
        }
        {
            let mut st = self.inner.lock().await;
            if let Some((existing_lp, handles)) = st.loopback_forwards.get(&remote_port) {
                let alive = handles.iter().any(|h| !h.is_finished());
                if alive && requested_local_port.is_none_or(|req| req == *existing_lp) {
                    return Ok(*existing_lp);
                }
                if let Some((_, old_hs)) = st.loopback_forwards.remove(&remote_port) {
                    for h in old_hs {
                        h.abort();
                    }
                }
            }
        }

        let target_lp = requested_local_port.unwrap_or(remote_port);
        let mut listeners: Vec<TcpListener> = Vec::new();
        let chosen_lp = match TcpListener::bind(("127.0.0.1", target_lp)).await {
            Ok(l4) => {
                let lp = l4.local_addr().map(|a| a.port()).unwrap_or(target_lp);
                listeners.push(l4);
                if let Ok(l6) = TcpListener::bind(("::1", lp)).await {
                    listeners.push(l6);
                }
                lp
            }
            Err(e) => {
                if requested_local_port.is_some() {
                    return Err(format!("本机端口 127.0.0.1:{target_lp} 已被占用: {e}"));
                }
                let l4 = TcpListener::bind(("127.0.0.1", 0))
                    .await
                    .map_err(|e2| format!("绑定本机挂载端口失败: {e2}"))?;
                let lp = l4.local_addr().map(|a| a.port()).unwrap_or(0);
                listeners.push(l4);
                if lp > 0 {
                    if let Ok(l6) = TcpListener::bind(("::1", lp)).await {
                        listeners.push(l6);
                    }
                }
                lp
            }
        };

        let mut handles = Vec::new();
        for lst in listeners {
            let g = Arc::clone(self);
            let jh = tokio::spawn(async move {
                while let Ok((cli, _)) = lst.accept().await {
                    let g2 = Arc::clone(&g);
                    tokio::spawn(async move {
                        let _ = g2.forward_loopback_conn(cli, remote_port).await;
                    });
                }
            });
            handles.push(jh.abort_handle());
        }
        self.inner
            .lock()
            .await
            .loopback_forwards
            .insert(remote_port, (chosen_lp, handles));
        Ok(chosen_lp)
    }

    /// Unmount a previously mounted local loopback forward for `remote_port`.
    pub async fn unmount_port(&self, remote_port: u16) -> Option<u16> {
        let mut st = self.inner.lock().await;
        if let Some((lp, handles)) = st.loopback_forwards.remove(&remote_port) {
            for h in handles {
                h.abort();
            }
            Some(lp)
        } else {
            None
        }
    }

    /// List active local P2P port mounts for this remote gateway.
    pub async fn list_mounted_ports(&self) -> Vec<Value> {
        let mut st = self.inner.lock().await;
        st.loopback_forwards
            .retain(|_, (_, hs)| hs.iter().any(|h| !h.is_finished()));
        let mut items: Vec<(u16, u16)> = st
            .loopback_forwards
            .iter()
            .map(|(rp, (lp, _))| (*rp, *lp))
            .collect();
        items.sort_by_key(|(rp, _)| *rp);
        items
            .into_iter()
            .map(|(rp, lp)| {
                json!({
                    "host": self.host,
                    "slug": self.slug,
                    "remote_port": rp,
                    "local_port": lp,
                    "local_url": format!("http://127.0.0.1:{lp}"),
                    "mesh_url": format!("http://{}.mesh:{rp}", self.slug),
                })
            })
            .collect()
    }

    pub async fn rebind_p2p(&self) -> Result<u16, String> {
        let mux = self
            .inner
            .lock()
            .await
            .p2p_mux
            .clone()
            .ok_or_else(|| "当前连接非 P2P UDP 模式".to_string())?;
        mux.rebind_local_socket().await
    }

    pub async fn status_json(&self) -> Value {
        let mut st = self.inner.lock().await;
        st.loopback_forwards
            .retain(|_, (_, hs)| hs.iter().any(|h| !h.is_finished()));
        let mounted: Vec<Value> = st
            .loopback_forwards
            .iter()
            .map(|(rp, (lp, _))| {
                json!({
                    "host": self.host,
                    "slug": self.slug,
                    "remote_port": *rp,
                    "local_port": *lp,
                    "local_url": format!("http://127.0.0.1:{lp}"),
                })
            })
            .collect();
        if let Some(mux) = &st.p2p_mux {
            let (_peer, path_kind, srtt, roams, closed) = mux.stats().await;
            st.active_path = path_kind;
            st.rtt_ms = (srtt * 10.0).round() / 10.0;
            if closed {
                st.link_state = "offline".into();
                if st.last_error.is_empty() {
                    st.last_error = "P2P UDP session closed".into();
                }
            }
            return json!({
                "slug": self.slug,
                "host": self.host,
                "profile": self.profile,
                "session_id": self.session_id,
                "remote_session": self.remote_session,
                "proxy": format!("socks5h://127.0.0.1:{}", self.socks_port),
                "socks_port": self.socks_port,
                "egress_mode": st.egress_mode,
                "transport": st.active_transport,
                "active_path": st.active_path,
                "rtt_ms": st.rtt_ms,
                "roam_count": roams,
                "link_state": st.link_state,
                "last_error": st.last_error,
                "peer_kind": st.peer_kind,
                "gateway_pid": std::process::id(),
                "has_broker": st.has_broker,
                "has_worker": st.has_worker,
                "dev_ports": st.dev_ports,
                "mounted_ports": mounted,
                "custom_hosts": st.custom_hosts.iter().cloned().collect::<Vec<_>>(),
            });
        }
        if let Some(child) = st.ssh_child.as_mut() {
            if let Ok(Some(exit_st)) = child.try_wait() {
                st.link_state = "offline".into();
                st.last_error = format!("SSH tunnel exited ({exit_st})");
            }
        }
        json!({
            "slug": self.slug,
            "host": self.host,
            "profile": self.profile,
            "session_id": self.session_id,
            "remote_session": self.remote_session,
            "proxy": format!("socks5h://127.0.0.1:{}", self.socks_port),
            "socks_port": self.socks_port,
            "egress_mode": st.egress_mode,
            "transport": st.active_transport,
            "active_path": st.active_path,
            "rtt_ms": st.rtt_ms,
            "link_state": st.link_state,
            "last_error": st.last_error,
            "peer_kind": st.peer_kind,
            "gateway_pid": std::process::id(),
            "has_broker": st.has_broker,
            "has_worker": st.has_worker,
            "dev_ports": st.dev_ports,
            "mounted_ports": mounted,
            "custom_hosts": st.custom_hosts.iter().cloned().collect::<Vec<_>>(),
        })
    }

    pub async fn close(&self) {
        *self.ssh_rpc_pool.lock().await = None;
        let (mux_opt, mut ssh_opt, fwds) = {
            let mut st = self.inner.lock().await;
            st.closed = true;
            st.link_state = "offline".into();
            let fwds: Vec<_> = st
                .loopback_forwards
                .drain()
                .flat_map(|(_, (_, hs))| hs)
                .collect();
            (st.p2p_mux.take(), st.ssh_child.take(), fwds)
        };
        for h in fwds {
            h.abort();
        }
        if let Some(mux) = mux_opt {
            mux.close(true).await;
        }
        if let Some(child) = ssh_opt.as_mut() {
            let _ = child.kill().await;
            let _ = child.wait().await;
        }
    }
}

fn parse_rpc_reply(v: Value) -> Result<Value, String> {
    if let Some(err) = v.get("error") {
        let msg = err
            .get("message")
            .and_then(|m| m.as_str())
            .unwrap_or("Remote RPC failed");
        return Err(msg.to_string());
    }
    Ok(v.get("result").cloned().unwrap_or(Value::Null))
}

fn pick_free_local_port() -> Result<u16, String> {
    let l = StdTcpListener::bind("127.0.0.1:0").map_err(|e| e.to_string())?;
    Ok(l.local_addr().map_err(|e| e.to_string())?.port())
}

async fn connect_local_direct_or_env_proxy(host: &str, port: u16) -> Result<TcpStream, String> {
    let env_px = std::env::var("HTTPS_PROXY")
        .or_else(|_| std::env::var("https_proxy"))
        .or_else(|_| std::env::var("HTTP_PROXY"))
        .or_else(|_| std::env::var("http_proxy"))
        .or_else(|_| std::env::var("ALL_PROXY"))
        .unwrap_or_default();
    if !env_px.is_empty() && !matches!(host, "localhost" | "127.0.0.1" | "::1") {
        if let Some(parts) = crate::vault::extract_url_parts(&env_px) {
            let pport = parts.port.unwrap_or(7890);
            if let Ok(Ok(mut px_tcp)) = timeout(
                Duration::from_millis(1800),
                TcpStream::connect((parts.host.as_str(), pport)),
            )
            .await
            {
                let req = format!("CONNECT {host}:{port} HTTP/1.1\r\nHost: {host}:{port}\r\n\r\n");
                if px_tcp.write_all(req.as_bytes()).await.is_ok() {
                    let mut r = BufReader::new(px_tcp);
                    let mut status = String::new();
                    if r.read_line(&mut status).await.is_ok() && status.contains(" 200 ") {
                        loop {
                            let mut hl = String::new();
                            if r.read_line(&mut hl).await.unwrap_or(0) == 0
                                || hl == "\r\n"
                                || hl == "\n"
                            {
                                break;
                            }
                        }
                        return Ok(r.into_inner());
                    }
                }
            }
        }
    }

    timeout(Duration::from_secs(7), TcpStream::connect((host, port)))
        .await
        .map_err(|_| "connect timeout".to_string())?
        .map_err(|e| e.to_string())
}

pub struct SshEndpoint {
    pub display_host: String,
    pub ssh_target: String,
    pub host_only: String,
    pub ssh_port: Option<u16>,
}

/// Parse flexible user input (`alias`, `1.2.3.4`, `user@host`, `user@host:2222`,
/// `ssh://user@host:2222`, `user@[::1]:2222`) into clean OpenSSH arguments.
pub fn parse_ssh_endpoint(raw: &str, explicit_port: Option<u16>) -> SshEndpoint {
    let trimmed = raw.trim();
    let without_scheme = trimmed
        .strip_prefix("ssh://")
        .unwrap_or(trimmed)
        .trim_end_matches('/');
    let (user_part, host_port) = match without_scheme.rsplit_once('@') {
        Some((u, hp)) if !u.is_empty() && !hp.is_empty() => (Some(u.trim()), hp.trim()),
        _ => (None, without_scheme),
    };

    let (host_only, parsed_port) = if let Some(rest) = host_port.strip_prefix('[') {
        match rest.split_once(']') {
            Some((ipv6, tail)) => {
                let p = tail
                    .strip_prefix(':')
                    .and_then(|ps| ps.parse::<u16>().ok())
                    .filter(|&n| n > 0);
                (format!("[{ipv6}]"), p)
            }
            None => (host_port.to_string(), None),
        }
    } else if host_port.matches(':').count() == 1 {
        match host_port.rsplit_once(':') {
            Some((h, ps)) if !h.is_empty() => match ps.parse::<u16>() {
                Ok(p) if p > 0 => (h.to_string(), Some(p)),
                _ => (host_port.to_string(), None),
            },
            _ => (host_port.to_string(), None),
        }
    } else {
        (host_port.to_string(), None)
    };

    let eff_port = explicit_port.filter(|&p| p > 0).or(parsed_port);
    let ssh_target = match user_part {
        Some(u) => format!("{u}@{host_only}"),
        None => host_only.clone(),
    };
    let display_host = match eff_port {
        Some(p) if p != 22 => format!("{ssh_target}:{p}"),
        _ => ssh_target.clone(),
    };
    SshEndpoint {
        display_host,
        ssh_target,
        host_only: host_only.trim_matches(|c| c == '[' || c == ']').to_string(),
        ssh_port: eff_port,
    }
}

struct AskpassGuard(PathBuf);

impl Drop for AskpassGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

fn create_askpass_helper() -> Result<AskpassGuard, String> {
    let mut rnd = [0u8; 8];
    rand::thread_rng().fill_bytes(&mut rnd);
    let tag: String = rnd.iter().map(|b| format!("{b:02x}")).collect();
    let p = std::env::temp_dir().join(format!("egfx-askpass-{tag}.sh"));
    std::fs::write(&p, "#!/bin/sh\nprintf '%s\\n' \"$EGFX_SSH_PASS\"\n")
        .map_err(|e| format!("Failed to create SSH askpass helper: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o700));
    }
    Ok(AskpassGuard(p))
}

fn ensure_local_ssh_pubkey() -> Option<String> {
    let ssh_dir = expand_tilde("~/.ssh");
    let _ = std::fs::create_dir_all(&ssh_dir);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&ssh_dir, std::fs::Permissions::from_mode(0o700));
    }
    for name in ["id_ed25519.pub", "id_ecdsa.pub", "id_rsa.pub"] {
        let p = ssh_dir.join(name);
        if let Ok(txt) = std::fs::read_to_string(&p) {
            let line = txt.lines().next().unwrap_or("").trim().to_string();
            if line.starts_with("ssh-") || line.starts_with("ecdsa-") {
                return Some(line);
            }
        }
    }
    let key_file = ssh_dir.join("id_ed25519");
    let status = std::process::Command::new("ssh-keygen")
        .args(["-t", "ed25519", "-q", "-N", "", "-f"])
        .arg(&key_file)
        .status()
        .ok()?;
    if status.success() {
        let txt = std::fs::read_to_string(ssh_dir.join("id_ed25519.pub")).ok()?;
        let line = txt.lines().next().unwrap_or("").trim().to_string();
        if !line.is_empty() {
            return Some(line);
        }
    }
    None
}

/// Bootstrap remote Mesh peer (`egfx-meshd` native binary or zero-preinstall `peer_agent.py`)
/// and optionally install local SSH public key in a single SSH roundtrip.
#[allow(clippy::too_many_arguments)]
async fn bootstrap_remote_over_ssh(
    ssh_target: &str,
    ssh_port: Option<u16>,
    ssh_password: Option<&str>,
    remote_session: &str,
    want_p2p: bool,
    psk_hex: &str,
    session_tag: u32,
    client_candidates: &[Value],
) -> Result<Value, String> {
    let has_pw = ssh_password.is_some_and(|s| !s.is_empty());
    let install_pubkey = if has_pw {
        ensure_local_ssh_pubkey().unwrap_or_default()
    } else {
        String::new()
    };

    let cfg = json!({
        "remote_session": remote_session,
        "want_p2p": want_p2p,
        "psk": psk_hex,
        "session_tag": session_tag,
        "client_candidates": client_candidates,
        "peer_agent_py": EMBEDDED_PEER_AGENT_PY,
        "install_pubkey": install_pubkey,
    });
    let cfg_str = serde_json::to_string(&cfg).unwrap();

    // Zero-touch single-roundtrip SSH bootstrap:
    //   0. If `install_pubkey` is supplied (one-time password pairing), install it into
    //      `~/.ssh/authorized_keys` (`0700` / `0600`) so all subsequent tunnels are passwordless!
    //   1. Prefer native `egfx-meshd` (`~/.cache/egfx-mesh/bin/egfx-meshd` or repo/ELPA) + `p2p-agent`.
    //   2. Otherwise auto-stage zero-preinstall `peer_agent.py` to `~/.cache/egfx-mesh/peer_agent.py`!
    let remote_sh = r#"python3 -c '
import glob, json, os, subprocess, sys
from pathlib import Path
cfg = json.loads(sys.stdin.read())
rsid = cfg.get("remote_session") or "default"
home = Path.home()
pub = (cfg.get("install_pubkey") or "").strip()
if pub:
    sdir = home / ".ssh"
    sdir.mkdir(parents=True, exist_ok=True)
    try: os.chmod(sdir, 0o700)
    except OSError: pass
    ak = sdir / "authorized_keys"
    existing = ak.read_text(encoding="utf-8", errors="ignore").splitlines() if ak.is_file() else []
    if pub not in [ln.strip() for ln in existing]:
        with ak.open("a", encoding="utf-8") as f:
            if existing and existing[-1] != "":
                f.write("\n")
            f.write(pub + "\n")
    try: os.chmod(ak, 0o600)
    except OSError: pass
cached_native = home / ".cache/egfx-mesh/bin/egfx-meshd"
mesh_roots = [home / "src/emacs-gfx/packages/egfx-mesh"] + [Path(p) for p in sorted(glob.glob(str(home / ".emacs.d/elpa/egfx-mesh*")), reverse=True)]
roots = [home / "src/emacs-gfx/apps/egfx-browser"] + [Path(p) for p in sorted(glob.glob(str(home / ".emacs.d/elpa/egfx-browser*")), reverse=True)]
mesh_bin = cached_native if (cached_native.is_file() and os.access(str(cached_native), os.X_OK)) else next((r / "native/egfx-meshd" for r in mesh_roots if (r / "native/egfx-meshd").is_file()), None)
app_root = next((r for r in roots if (r / "bin/egfx-browser-ctl").is_file() or (r / "native/egfx-browserd").is_file()), None)
out = {"ok": True, "hostname": os.uname().nodename, "has_broker": False, "has_worker": False, "peer_kind": "native", "ssh_key_installed": bool(pub), "tabs": [], "cookie_vault": [], "storage_vault": {}, "dev_ports": [], "custom_hosts": []}
if mesh_bin or app_root:
    rust_bin = mesh_bin if (mesh_bin and mesh_bin.is_file()) else (app_root / "native/egfx-browserd" if app_root else Path("/nonexistent"))
    ctl_bin = (app_root / "bin/egfx-browser-ctl") if app_root else Path("/nonexistent")
    out["has_worker"] = bool(app_root and (app_root / "native/egfx-browser-host").is_file())
    cmd_base = [str(rust_bin), "ctl"] if rust_bin.is_file() and os.access(str(rust_bin), os.X_OK) else [sys.executable, str(ctl_bin)]
    def rctl(*a):
        p = subprocess.run([*cmd_base, "--session", rsid, "--json", *a], capture_output=True, text=True, timeout=8)
        return json.loads(p.stdout) if p.returncode == 0 and p.stdout.strip() else {}
    chk = rctl("check")
    rdir = Path(chk.get("runtime_dir") or (os.environ.get("XDG_RUNTIME_DIR") and Path(os.environ["XDG_RUNTIME_DIR"]) / "egfx-browser") or (home / ".cache/egfx-browser"))
    bjson = rdir / "broker.json"
    if bjson.is_file():
        bi = json.loads(bjson.read_text())
        out["has_broker"] = True
        out["broker_transport"] = bi.get("transport", "unix")
        out["broker_address"] = bi.get("address", "")
        out["broker_token"] = bi.get("token", "")
    ts = rctl("tabs")
    out["tabs"] = ts.get("tabs") or []
    if cfg.get("want_p2p"):
        acfg = json.dumps({"psk": cfg["psk"], "session_tag": cfg["session_tag"], "client_candidates": cfg.get("client_candidates") or [], "broker_transport": out.get("broker_transport", ""), "broker_address": out.get("broker_address", ""), "idle_timeout": 75.0})
        env = dict(os.environ, EGFX_P2P_AGENT_CFG=acfg)
        if rust_bin.is_file() and os.access(str(rust_bin), os.X_OK):
            ap = subprocess.run([str(rust_bin), "p2p-agent"], capture_output=True, text=True, env=env, timeout=6)
        else:
            ap = subprocess.run([sys.executable, str(app_root / "server/p2p_transport.py"), "--remote-agent"], capture_output=True, text=True, env=env, timeout=6)
        if ap.returncode == 0 and ap.stdout.strip():
            p2p = json.loads(ap.stdout.strip().splitlines()[-1])
            out["p2p"] = p2p
            out["dev_ports"] = p2p.get("dev_ports") or []
            out["custom_hosts"] = p2p.get("custom_hosts") or []
else:
    peer_src = cfg.get("peer_agent_py") or ""
    if peer_src:
        pdir = home / ".cache/egfx-mesh"
        pdir.mkdir(parents=True, exist_ok=True)
        py_path = pdir / "peer_agent.py"
        if not py_path.is_file() or py_path.read_text(encoding="utf-8", errors="ignore") != peer_src:
            tmp_p = pdir / f".peer_agent.py.{os.getpid()}"
            tmp_p.write_text(peer_src, encoding="utf-8")
            os.chmod(tmp_p, 0o700)
            os.replace(tmp_p, py_path)
        ep = subprocess.run([sys.executable, str(py_path), "--ensure", "--session", rsid], capture_output=True, text=True, timeout=8)
        if ep.returncode == 0 and ep.stdout.strip():
            out = json.loads(ep.stdout.strip().splitlines()[-1])
            out["ssh_key_installed"] = bool(pub)
        else:
            raise SystemExit(f"peer_agent bootstrap failed: {ep.stderr.strip() or ep.stdout.strip()}")
print(json.dumps(out))
'"#;

    if ssh_target.trim().starts_with('-') {
        return Err(format!("非法 SSH 目标主机名: {ssh_target}"));
    }

    let _askpass_guard = if has_pw {
        Some(create_askpass_helper()?)
    } else {
        None
    };

    let mut cmd = Command::new("ssh");
    cmd.args(build_ssh_bootstrap_args(
        ssh_target,
        ssh_port,
        _askpass_guard.is_some(),
        remote_sh,
    ));
    if let Some(ref guard) = _askpass_guard {
        cmd.env("SSH_ASKPASS", &guard.0)
            .env("SSH_ASKPASS_REQUIRE", "force")
            .env("DISPLAY", "egfx:0")
            .env("EGFX_SSH_PASS", ssh_password.unwrap_or(""));
    }

    let mut child = cmd
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("SSH 启动失败: {e}"))?;

    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(cfg_str.as_bytes()).await;
        let _ = stdin.shutdown().await;
    }

    let output = timeout(Duration::from_secs(15), child.wait_with_output())
        .await
        .map_err(|_| format!("SSH 握手连接 {ssh_target} 超时"))?
        .map_err(|e| format!("SSH 执行失败: {e}"))?;

    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr).trim().to_string();
        let low = err.to_ascii_lowercase();
        if !has_pw && (low.contains("permission denied") || low.contains("authentication failed")) {
            return Err(format!("AUTH_REQUIRED: {err}"));
        }
        if low.contains("python3: command not found") || low.contains("python3: not found") {
            return Err(format!(
                "Remote host {ssh_target} does not have python3 installed ({err})"
            ));
        }
        return Err(format!("SSH 连接 {ssh_target} 失败: {err}"));
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    let last_line = stdout
        .lines()
        .rev()
        .find(|l| l.trim().starts_with('{'))
        .ok_or_else(|| "远端引导未返回有效 JSON".to_string())?;
    let _: Option<SocketAddr> = None;
    serde_json::from_str::<Value>(last_line).map_err(|e| format!("解析远端引导 JSON 失败: {e}"))
}

fn append_hermetic_ssh_base_args(args: &mut Vec<String>, clear_forwardings: bool) {
    // Isolate managed OpenSSH calls from ambient `~/.ssh/config` directives:
    // - `ControlMaster auto` + `ControlPersist` would mux onto an existing
    //   socket and exit 0 immediately (breaking tunnel supervision or leaving
    //   orphan background mux masters after bootstrap);
    // - `RequestTTY force` or `PermitLocalCommand yes` (`LocalCommand ...`)
    //   would corrupt JSON stdout or echo stdin secrets;
    // - `ForwardAgent yes` / `ForwardX11 yes` would expose local credentials;
    // - `ClearAllForwardings=yes` on non-tunnel bootstrap calls prevents port
    //   bind collisions when `~/.ssh/config` declares `LocalForward` or
    //   `DynamicForward` for the target host.
    args.extend(
        [
            "-T",
            "-x",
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
        ]
        .into_iter()
        .map(str::to_string),
    );
    if clear_forwardings {
        args.push("-o".to_string());
        args.push("ClearAllForwardings=yes".to_string());
    }
}

fn build_ssh_bootstrap_args(
    ssh_target: &str,
    ssh_port: Option<u16>,
    use_askpass: bool,
    remote_sh: &str,
) -> Vec<String> {
    let mut args = Vec::with_capacity(28);
    append_hermetic_ssh_base_args(&mut args, true);
    args.push("-o".to_string());
    args.push("ConnectTimeout=7".to_string());
    if use_askpass {
        args.extend(
            [
                "-o",
                "BatchMode=no",
                "-o",
                "NumberOfPasswordPrompts=1",
                "-o",
                "PreferredAuthentications=publickey,keyboard-interactive,password",
            ]
            .into_iter()
            .map(str::to_string),
        );
    } else {
        args.push("-o".to_string());
        args.push("BatchMode=yes".to_string());
    }
    if let Some(p) = ssh_port {
        args.push("-p".to_string());
        args.push(p.to_string());
    }
    args.push(ssh_target.to_string());
    args.push(remote_sh.to_string());
    args
}

fn build_ssh_tunnel_args(
    ssh_target: &str,
    ssh_port: Option<u16>,
    ssh_socks: u16,
    ssh_rpc: u16,
    remote_broker_addr: &str,
) -> Vec<String> {
    let mut args = vec!["-N".to_string()];
    append_hermetic_ssh_base_args(&mut args, false);
    args.extend(
        [
            "-o",
            "BatchMode=yes",
            "-o",
            "ExitOnForwardFailure=yes",
            "-o",
            "ServerAliveInterval=10",
            "-o",
            "ServerAliveCountMax=3",
            "-D",
        ]
        .into_iter()
        .map(str::to_string),
    );
    args.push(format!("127.0.0.1:{ssh_socks}"));
    if let Some(p) = ssh_port {
        args.push("-p".to_string());
        args.push(p.to_string());
    }
    if ssh_rpc > 0 && !remote_broker_addr.is_empty() {
        args.push("-L".to_string());
        args.push(format!("127.0.0.1:{ssh_rpc}:{remote_broker_addr}"));
    }
    args.push(ssh_target.to_string());
    args
}

#[cfg(test)]
mod tests {
    use super::{build_ssh_bootstrap_args, build_ssh_tunnel_args, EMBEDDED_PEER_AGENT_PY};

    #[test]
    fn ssh_tunnel_and_bootstrap_args_enforce_hermetic_flags() {
        let args = build_ssh_tunnel_args(
            "user@example.com",
            Some(2222),
            63901,
            63902,
            "127.0.0.1:58170",
        );
        assert_eq!(args.first().map(String::as_str), Some("-N"));
        assert_eq!(args.last().map(String::as_str), Some("user@example.com"));
        for flag in ["-T", "-x"] {
            assert!(args.iter().any(|a| a == flag), "missing {flag} in {args:?}");
        }
        for pair in [
            ["-o", "BatchMode=yes"],
            ["-o", "StrictHostKeyChecking=accept-new"],
            ["-o", "PermitLocalCommand=no"],
            ["-o", "ForwardAgent=no"],
            ["-o", "ExitOnForwardFailure=yes"],
            ["-o", "ControlMaster=no"],
            ["-o", "ControlPath=none"],
            ["-o", "ControlPersist=no"],
            ["-D", "127.0.0.1:63901"],
            ["-p", "2222"],
            ["-L", "127.0.0.1:63902:127.0.0.1:58170"],
        ] {
            assert!(
                args.windows(2).any(|w| w[0] == pair[0] && w[1] == pair[1]),
                "missing {:?} in {:?}",
                pair,
                args
            );
        }

        let boot = build_ssh_bootstrap_args("user@example.com", Some(2222), false, "echo '{}'");
        for flag in ["-T", "-x"] {
            assert!(boot.iter().any(|a| a == flag), "missing {flag} in {boot:?}");
        }
        for pair in [
            ["-o", "ClearAllForwardings=yes"],
            ["-o", "PermitLocalCommand=no"],
            ["-o", "ForwardAgent=no"],
            ["-o", "ControlMaster=no"],
            ["-o", "ControlPath=none"],
            ["-o", "ControlPersist=no"],
            ["-o", "BatchMode=yes"],
        ] {
            assert!(
                boot.windows(2).any(|w| w[0] == pair[0] && w[1] == pair[1]),
                "missing {:?} in {:?}",
                pair,
                boot
            );
        }
    }

    #[test]
    fn ssh_args_override_hostile_user_ssh_config_in_openssh() {
        let tmp_cfg = std::env::temp_dir().join(format!(
            "egfx-mesh-ssh-mux-test-{}.cfg",
            std::process::id()
        ));
        let cfg_body = concat!(
            "Host *\n",
            "  ControlMaster auto\n",
            "  ControlPath /tmp/egfx-mesh-test-mux-%r@%h-%p\n",
            "  ControlPersist 600\n",
            "  RequestTTY force\n",
            "  ForwardX11 yes\n",
            "  ForwardAgent yes\n",
            "  PermitLocalCommand yes\n",
            "  LocalCommand echo POLLUTED\n",
            "  LocalForward 127.0.0.1:59123 127.0.0.1:80\n",
            "  DynamicForward 127.0.0.1:59124\n",
        );
        std::fs::write(&tmp_cfg, cfg_body).expect("write temp ssh config");
        let tunnel_args = build_ssh_tunnel_args(
            "example.com",
            Some(2222),
            63901,
            63902,
            "127.0.0.1:58170",
        );
        let boot_args = build_ssh_bootstrap_args("example.com", Some(2222), false, "true");
        let tunnel_out = std::process::Command::new("ssh")
            .arg("-F")
            .arg(&tmp_cfg)
            .arg("-G")
            .args(&tunnel_args)
            .output();
        let boot_out = std::process::Command::new("ssh")
            .arg("-F")
            .arg(&tmp_cfg)
            .arg("-G")
            .args(&boot_args)
            .output();
        let _ = std::fs::remove_file(&tmp_cfg);
        let (Ok(tout), Ok(bout)) = (tunnel_out, boot_out) else {
            return;
        };
        for (label, out) in [("tunnel", &tout), ("bootstrap", &bout)] {
            assert!(
                out.status.success(),
                "ssh -G ({label}) failed: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            let stdout = String::from_utf8_lossy(&out.stdout);
            assert!(
                stdout
                    .lines()
                    .any(|l| matches!(l.trim(), "controlmaster false" | "controlmaster no")),
                "{label}: expected disabled controlmaster in ssh -G output, got:\n{stdout}"
            );
            assert!(
                !stdout.lines().any(|l| {
                    let t = l.trim();
                    t.starts_with("controlpath ") && t != "controlpath none"
                }),
                "{label}: expected controlpath disabled in ssh -G output, got:\n{stdout}"
            );
            assert!(
                stdout
                    .lines()
                    .any(|l| matches!(l.trim(), "controlpersist no" | "controlpersist false")),
                "{label}: expected disabled controlpersist in ssh -G output, got:\n{stdout}"
            );
            assert!(
                stdout
                    .lines()
                    .any(|l| matches!(l.trim(), "requesttty no" | "requesttty false")),
                "{label}: expected disabled requesttty in ssh -G output, got:\n{stdout}"
            );
            assert!(
                stdout
                    .lines()
                    .any(|l| matches!(l.trim(), "forwardx11 no" | "forwardx11 false")),
                "{label}: expected disabled forwardx11 in ssh -G output, got:\n{stdout}"
            );
            assert!(
                stdout
                    .lines()
                    .any(|l| matches!(l.trim(), "forwardagent no" | "forwardagent false")),
                "{label}: expected disabled forwardagent in ssh -G output, got:\n{stdout}"
            );
            assert!(
                stdout.lines().any(|l| matches!(
                    l.trim(),
                    "permitlocalcommand no" | "permitlocalcommand false"
                )),
                "{label}: expected disabled permitlocalcommand in ssh -G output, got:\n{stdout}"
            );
        }

        let t_stdout = String::from_utf8_lossy(&tout.stdout);
        assert!(
            t_stdout.lines().any(|l| matches!(
                l.trim(),
                "dynamicforward 127.0.0.1:63901" | "dynamicforward [127.0.0.1]:63901"
            )),
            "tunnel: expected CLI -D forward preserved, got:\n{t_stdout}"
        );
        assert!(
            t_stdout.lines().any(|l| matches!(
                l.trim(),
                "localforward 127.0.0.1:63902 127.0.0.1:58170"
                    | "localforward [127.0.0.1]:63902 [127.0.0.1]:58170"
            )),
            "tunnel: expected CLI -L forward preserved, got:\n{t_stdout}"
        );

        let b_stdout = String::from_utf8_lossy(&bout.stdout);
        assert!(
            b_stdout
                .lines()
                .any(|l| matches!(l.trim(), "clearallforwardings yes" | "clearallforwardings true")),
            "bootstrap: expected clearallforwardings enabled, got:\n{b_stdout}"
        );
        assert!(
            !b_stdout.lines().any(|l| {
                let t = l.trim();
                t.starts_with("localforward ") || t.starts_with("dynamicforward ")
            }),
            "bootstrap: expected hostile ssh_config forwards cleared, got:\n{b_stdout}"
        );
    }

    #[test]
    fn peer_agent_py_declares_future_annotations_for_python38() {
        let mut lines = EMBEDDED_PEER_AGENT_PY
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty() && !l.starts_with('#'));
        // Skip module triple-quoted docstring if present.
        let first = lines.next().expect("peer_agent.py must not be empty");
        let stmt = if first.starts_with("\"\"\"") {
            if first.len() >= 6 && first[3..].contains("\"\"\"") {
                lines.next()
            } else {
                for l in lines.by_ref() {
                    if l.contains("\"\"\"") {
                        break;
                    }
                }
                lines.next()
            }
        } else {
            Some(first)
        };
        assert_eq!(
            stmt,
            Some("from __future__ import annotations"),
            "peer_agent.py must start with `from __future__ import annotations` for Python 3.8 compatibility"
        );
    }

    #[test]
    fn peer_agent_py_parses_as_python38_and_has_no_runtime_pep585() {
        let script = r#"
import ast, sys
src = sys.stdin.read()
tree = ast.parse(src, filename="peer_agent.py", feature_version=(3, 8))
compile(tree, "peer_agent.py", "exec")
hazards = []
banned_attrs = {
    "to_thread", "removeprefix", "removesuffix", "is_relative_to",
    "with_stem", "randbytes", "BooleanOptionalAction", "orig_argv",
    "bit_count", "pairwise",
}
class NonAnnChecker(ast.NodeVisitor):
    def visit_FunctionDef(self, n):
        for s in n.body: self.visit(s)
        for d in n.args.defaults + [x for x in n.args.kw_defaults if x]: self.visit(d)
    visit_AsyncFunctionDef = visit_FunctionDef
    def visit_AnnAssign(self, n):
        if n.value: self.visit(n.value)
    def visit_Subscript(self, n):
        if isinstance(n.value, ast.Name) and n.value.id in ("list", "dict", "tuple", "set", "frozenset", "type"):
            hazards.append((n.lineno, f"runtime {n.value.id}[...]"))
        self.generic_visit(n)
    def visit_Attribute(self, n):
        if n.attr in banned_attrs:
            hazards.append((n.lineno, f"py3.9+ attr .{n.attr}"))
        elif n.attr == "readlink" and not (isinstance(n.value, ast.Name) and n.value.id == "os"):
            hazards.append((n.lineno, "py3.9+ Path.readlink"))
        self.generic_visit(n)
NonAnnChecker().visit(tree)
if hazards:
    raise SystemExit(f"Python 3.8 runtime hazards: {hazards}")
"#;
        let py_bin = ["python3", "python"].into_iter().find(|cand| {
            std::process::Command::new(cand)
                .args(["-c", "import sys; raise SystemExit(0 if sys.version_info >= (3, 8) else 1)"])
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status()
                .map(|s| s.success())
                .unwrap_or(false)
        });
        let Some(py_bin) = py_bin else {
            return;
        };
        let mut child = match std::process::Command::new(py_bin)
            .args(["-c", script])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
        {
            Ok(c) => c,
            Err(_) => return,
        };
        use std::io::Write;
        if let Some(mut stdin) = child.stdin.take() {
            stdin
                .write_all(EMBEDDED_PEER_AGENT_PY.as_bytes())
                .expect("write peer_agent.py to python3 stdin");
        }
        let out = child.wait_with_output().expect("wait python3");
        assert!(
            out.status.success(),
            "peer_agent.py failed Python 3.8 AST check:\n{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }
}
