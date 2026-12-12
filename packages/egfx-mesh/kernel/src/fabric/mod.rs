//! Multi-Node P2P Mesh Fabric, Smart Capability Router & Host Telemetry (`fabric`).
//!
//! Coordinates concurrent encrypted links (`UDP P2P` + `SSH` fallback) to multiple
//! remote nodes (`lightos`, `windows`, cloud servers), dispatches outbound traffic
//! per-domain/CIDR/port across nodes simultaneously via a unified smart SOCKS5
//! router, and collects lightweight host telemetry for the 120 FPS EGAF cockpit.

pub mod p2p;
pub mod remote_gateway;

use crate::fabric::remote_gateway::ManagedRemoteGateway;
use crate::vault::{gen_id, now_sec};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::net::Ipv4Addr;
use std::sync::{Arc, RwLock};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RouteRule {
    pub rule_id: String,
    /// Domain wildcard (`*.internal`), exact host (`dmp.corp`), CIDR (`10.0.0.0/8`),
    /// or `:port` (`:5173`).
    pub pattern: String,
    /// Target node slug (`windows`, `lightos`, or `local`).
    pub target_node: String,
    pub note: String,
    pub created_at: f64,
}

pub struct RouteTable {
    rules: RwLock<Vec<RouteRule>>,
}

impl Default for RouteTable {
    fn default() -> Self {
        Self::new()
    }
}

impl RouteTable {
    pub fn new() -> Self {
        Self {
            rules: RwLock::new(Vec::new()),
        }
    }

    pub fn load_rules(&self, initial: Vec<RouteRule>) {
        if let Ok(mut w) = self.rules.write() {
            *w = initial;
        }
    }

    pub fn list(&self) -> Vec<RouteRule> {
        self.rules.read().map(|r| r.clone()).unwrap_or_default()
    }

    pub fn add_or_update(&self, pattern: &str, target_node: &str, note: &str) -> Result<RouteRule, String> {
        let pat = pattern.trim().to_ascii_lowercase();
        let node = target_node.trim().to_string();
        if pat.is_empty() || node.is_empty() {
            return Err("路由规则 pattern 与 target_node 不能为空".into());
        }
        let mut w = self.rules.write().map_err(|_| "RouteTable poisoned")?;
        if let Some(existing) = w.iter_mut().find(|r| r.pattern == pat) {
            existing.target_node = node;
            if !note.trim().is_empty() {
                existing.note = note.trim().to_string();
            }
            return Ok(existing.clone());
        }
        let rule = RouteRule {
            rule_id: gen_id("rt"),
            pattern: pat,
            target_node: node,
            note: note.trim().to_string(),
            created_at: now_sec(),
        };
        w.push(rule.clone());
        Ok(rule)
    }

    pub fn remove(&self, id_or_pattern: &str) -> bool {
        let key = id_or_pattern.trim().to_ascii_lowercase();
        let Ok(mut w) = self.rules.write() else {
            return false;
        };
        let before = w.len();
        w.retain(|r| r.rule_id.to_ascii_lowercase() != key && r.pattern != key);
        w.len() < before
    }

    /// Resolve which node (`None` = direct local egress, `Some(slug)` = peer gateway)
    /// should handle a TCP connection to `(host, port)`.
    pub fn resolve_target(&self, host: &str, port: u16) -> Option<String> {
        let h = host.trim().trim_end_matches('.').to_ascii_lowercase();
        if let Some(node_prefix) = h.strip_suffix(".mesh") {
            if !node_prefix.is_empty() {
                return Some(node_prefix.to_string());
            }
        }
        let rules = self.list();
        for r in &rules {
            if pattern_matches(&r.pattern, &h, port) {
                if r.target_node == "local" || r.target_node == "direct" {
                    return None;
                }
                return Some(r.target_node.clone());
            }
        }
        None
    }
}

pub fn pattern_matches(pattern: &str, host_low: &str, port: u16) -> bool {
    let pat = pattern.trim().to_ascii_lowercase();
    if pat.is_empty() {
        return false;
    }
    if pat == "*" || pat == "all" {
        return true;
    }
    if let Some(p_str) = pat.strip_prefix(':') {
        return p_str.parse::<u16>().ok() == Some(port);
    }
    if let Some((ip_s, mask_s)) = pat.split_once('/') {
        if let (Ok(net_ip), Ok(bits), Ok(target_ip)) = (
            ip_s.parse::<Ipv4Addr>(),
            mask_s.parse::<u32>(),
            host_low.parse::<Ipv4Addr>(),
        ) {
            if bits == 0 {
                return true;
            }
            if bits <= 32 {
                let mask = u32::MAX << (32 - bits);
                return (u32::from(net_ip) & mask) == (u32::from(target_ip) & mask);
            }
        }
        return false;
    }
    if let Some(sfx) = pat.strip_prefix("*.") {
        return host_low == sfx || host_low.ends_with(&format!(".{sfx}"));
    }
    host_low == pat
}

/// Multi-Node Smart SOCKS5 Dispatcher: accepts SOCKS5 `CONNECT` from `egfx-browser`
/// or CLI clients and routes each connection dynamically to the matched node's
/// gateway tunnel (or directly to the local network when unmatched).
pub struct MultiNodeRouterProxy {
    pub listen_port: u16,
    abort_handle: tokio::task::AbortHandle,
}

impl MultiNodeRouterProxy {
    pub async fn start(
        routes: Arc<RouteTable>,
        gateways: Arc<tokio::sync::Mutex<HashMap<String, Arc<ManagedRemoteGateway>>>>,
    ) -> Result<Self, String> {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|e| format!("绑定多节点智能 SOCKS5 网关失败: {e}"))?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();

        let jh = tokio::spawn(async move {
            loop {
                let Ok((client, _)) = listener.accept().await else {
                    break;
                };
                let rt = Arc::clone(&routes);
                let gws = Arc::clone(&gateways);
                tokio::spawn(async move {
                    let _ = handle_router_socks_client(client, rt, gws).await;
                });
            }
        });

        Ok(Self {
            listen_port: port,
            abort_handle: jh.abort_handle(),
        })
    }

    pub fn proxy_url(&self) -> String {
        format!("socks5h://127.0.0.1:{}", self.listen_port)
    }
}

impl Drop for MultiNodeRouterProxy {
    fn drop(&mut self) {
        self.abort_handle.abort();
    }
}

async fn handle_router_socks_client(
    mut client: TcpStream,
    routes: Arc<RouteTable>,
    gateways: Arc<tokio::sync::Mutex<HashMap<String, Arc<ManagedRemoteGateway>>>>,
) -> Result<(), String> {
    let mut greet = [0u8; 2];
    client
        .read_exact(&mut greet)
        .await
        .map_err(|e| e.to_string())?;
    if greet[0] != 0x05 {
        return Err("非 SOCKS5 协议".into());
    }
    let mut methods = vec![0u8; greet[1] as usize];
    client
        .read_exact(&mut methods)
        .await
        .map_err(|e| e.to_string())?;
    client
        .write_all(&[0x05, 0x00])
        .await
        .map_err(|e| e.to_string())?;

    let mut hdr = [0u8; 4];
    client
        .read_exact(&mut hdr)
        .await
        .map_err(|e| e.to_string())?;
    if hdr[0] != 0x05 || hdr[1] != 0x01 {
        let _ = client
            .write_all(&[0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            .await;
        return Err("仅支持 CONNECT".into());
    }

    let mut raw_target_bytes = Vec::with_capacity(64);
    raw_target_bytes.extend_from_slice(&hdr);

    let host = match hdr[3] {
        0x01 => {
            let mut ip = [0u8; 4];
            client
                .read_exact(&mut ip)
                .await
                .map_err(|e| e.to_string())?;
            raw_target_bytes.extend_from_slice(&ip);
            Ipv4Addr::from(ip).to_string()
        }
        0x03 => {
            let mut l = [0u8; 1];
            client.read_exact(&mut l).await.map_err(|e| e.to_string())?;
            raw_target_bytes.push(l[0]);
            let mut dom = vec![0u8; l[0] as usize];
            client
                .read_exact(&mut dom)
                .await
                .map_err(|e| e.to_string())?;
            raw_target_bytes.extend_from_slice(&dom);
            String::from_utf8_lossy(&dom).to_string()
        }
        0x04 => {
            let mut ip6 = [0u8; 16];
            client
                .read_exact(&mut ip6)
                .await
                .map_err(|e| e.to_string())?;
            raw_target_bytes.extend_from_slice(&ip6);
            std::net::Ipv6Addr::from(ip6).to_string()
        }
        _ => return Err("不支持的地址类型".into()),
    };
    let mut pb = [0u8; 2];
    client
        .read_exact(&mut pb)
        .await
        .map_err(|e| e.to_string())?;
    raw_target_bytes.extend_from_slice(&pb);
    let port = u16::from_be_bytes(pb);

    let chosen_node = routes.resolve_target(&host, port);
    let gw_socks_opt = if let Some(ref node_key) = chosen_node {
        let map = gateways.lock().await;
        map.iter()
            .find(|(slug, gw)| {
                *slug == node_key
                    || gw.host.eq_ignore_ascii_case(node_key)
                    || slug.starts_with(node_key)
            })
            .map(|(_, gw)| gw.socks_port)
    } else {
        None
    };

    if let Some(gw_socks) = gw_socks_opt {
        // Chain through the matched node's dedicated gateway SOCKS5 port!
        let mut upstream = TcpStream::connect(("127.0.0.1", gw_socks))
            .await
            .map_err(|e| e.to_string())?;
        upstream
            .write_all(&[0x05, 0x01, 0x00])
            .await
            .map_err(|e| e.to_string())?;
        let mut ug = [0u8; 2];
        upstream
            .read_exact(&mut ug)
            .await
            .map_err(|e| e.to_string())?;
        // Rewrite `<node>.mesh` to `127.0.0.1` on that remote node!
        if host.to_ascii_lowercase().ends_with(".mesh") {
            let mut req = vec![0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1];
            req.extend_from_slice(&pb);
            upstream.write_all(&req).await.map_err(|e| e.to_string())?;
        } else {
            upstream
                .write_all(&raw_target_bytes)
                .await
                .map_err(|e| e.to_string())?;
        }
        let mut urep = [0u8; 10];
        upstream
            .read_exact(&mut urep)
            .await
            .map_err(|e| e.to_string())?;
        client.write_all(&urep).await.map_err(|e| e.to_string())?;
        if urep[1] == 0x00 {
            let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
        }
        return Ok(());
    }

    // Direct local egress
    match TcpStream::connect((host.as_str(), port)).await {
        Ok(mut direct) => {
            client
                .write_all(&[0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                .await
                .map_err(|e| e.to_string())?;
            let _ = tokio::io::copy_bidirectional(&mut client, &mut direct).await;
            Ok(())
        }
        Err(e) => {
            let _ = client
                .write_all(&[0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                .await;
            Err(e.to_string())
        }
    }
}

/// Sample lightweight host resource metrics (`< 1 ms`) for `M-x egaf-mesh`.
pub fn collect_local_telemetry(host_name: &str, pty_count: usize, agent_count: usize, web_live_count: usize) -> Value {
    let cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1);
    let (load1, load5, load15) = sample_loadavg();
    let cpu_pct = ((load1 / (cores as f64)) * 100.0).clamp(0.0, 100.0);
    let (mem_used_mb, mem_total_mb) = sample_memory_mb();
    let (disk_free_gb, disk_total_gb) = sample_disk_gb("/");
    let dev_ports =
        crate::fabric::p2p::scan_listening_dev_ports(&std::collections::HashSet::new());

    json!({
        "node": host_name,
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "cores": cores,
        "cpu_pct": (cpu_pct * 10.0).round() / 10.0,
        "load_1m": (load1 * 100.0).round() / 100.0,
        "load_5m": (load5 * 100.0).round() / 100.0,
        "load_15m": (load15 * 100.0).round() / 100.0,
        "mem_used_mb": mem_used_mb,
        "mem_total_mb": mem_total_mb,
        "mem_pct": if mem_total_mb > 0 {
            ((mem_used_mb as f64 / mem_total_mb as f64) * 1000.0).round() / 10.0
        } else {
            0.0
        },
        "disk_free_gb": disk_free_gb,
        "disk_total_gb": disk_total_gb,
        "pty_count": pty_count,
        "agent_count": agent_count,
        "keep_alive_web_count": web_live_count,
        "dev_ports": dev_ports,
        "sampled_at": now_sec(),
    })
}

#[cfg(unix)]
fn sample_loadavg() -> (f64, f64, f64) {
    let mut avg = [0.0f64; 3];
    let n = unsafe { libc::getloadavg(avg.as_mut_ptr(), 3) };
    if n == 3 {
        (avg[0], avg[1], avg[2])
    } else {
        (0.0, 0.0, 0.0)
    }
}

#[cfg(not(unix))]
fn sample_loadavg() -> (f64, f64, f64) {
    (0.0, 0.0, 0.0)
}

#[cfg(target_os = "linux")]
fn sample_memory_mb() -> (u64, u64) {
    let Ok(txt) = std::fs::read_to_string("/proc/meminfo") else {
        return (0, 0);
    };
    let mut total_kb = 0u64;
    let mut avail_kb = 0u64;
    for line in txt.lines() {
        if let Some(rest) = line.strip_prefix("MemTotal:") {
            total_kb = rest
                .split_whitespace()
                .next()
                .and_then(|s| s.parse().ok())
                .unwrap_or(0);
        } else if let Some(rest) = line.strip_prefix("MemAvailable:") {
            avail_kb = rest
                .split_whitespace()
                .next()
                .and_then(|s| s.parse().ok())
                .unwrap_or(0);
        }
    }
    let total_mb = total_kb / 1024;
    let used_mb = total_kb.saturating_sub(avail_kb) / 1024;
    (used_mb, total_mb)
}

#[cfg(target_os = "macos")]
fn sample_memory_mb() -> (u64, u64) {
    use std::mem::size_of;
    let mut total_bytes: u64 = 0;
    let mut len = size_of::<u64>();
    let name = b"hw.memsize\0";
    let rc = unsafe {
        libc::sysctlbyname(
            name.as_ptr() as *const libc::c_char,
            &mut total_bytes as *mut u64 as *mut libc::c_void,
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    };
    let total_mb = if rc == 0 {
        total_bytes / (1024 * 1024)
    } else {
        0
    };
    // Approximate active/wired pages via `vm_stat` only on demand or fallback cleanly
    if let Ok(out) = std::process::Command::new("vm_stat").output() {
        let txt = String::from_utf8_lossy(&out.stdout);
        let page_sz: u64 = if txt.contains("page size of 16384 bytes") {
            16384
        } else {
            4096
        };
        let mut active = 0u64;
        let mut wired = 0u64;
        let mut comp = 0u64;
        for line in txt.lines() {
            let num = || {
                line.split(':')
                    .nth(1)
                    .map(|s| s.trim().trim_end_matches('.'))
                    .and_then(|s| s.parse::<u64>().ok())
                    .unwrap_or(0)
            };
            if line.starts_with("Pages active:") {
                active = num();
            } else if line.starts_with("Pages wired down:") {
                wired = num();
            } else if line.starts_with("Pages occupied by compressor:") {
                comp = num();
            }
        }
        let used_mb = ((active + wired + comp) * page_sz) / (1024 * 1024);
        return (used_mb.min(total_mb), total_mb);
    }
    (0, total_mb)
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn sample_memory_mb() -> (u64, u64) {
    (0, 0)
}

#[cfg(unix)]
fn sample_disk_gb(path: &str) -> (f64, f64) {
    use std::ffi::CString;
    let Ok(cpath) = CString::new(path) else {
        return (0.0, 0.0);
    };
    let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::statvfs(cpath.as_ptr(), &mut st) };
    if rc != 0 {
        return (0.0, 0.0);
    }
    let frsize = if st.f_frsize > 0 {
        st.f_frsize as f64
    } else {
        st.f_bsize as f64
    };
    let total = (st.f_blocks as f64 * frsize) / 1_073_741_824.0;
    let free = (st.f_bavail as f64 * frsize) / 1_073_741_824.0;
    ((free * 10.0).round() / 10.0, (total * 10.0).round() / 10.0)
}

#[cfg(not(unix))]
fn sample_disk_gb(_path: &str) -> (f64, f64) {
    (0.0, 0.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_multi_node_route_table_cidr_wildcard_and_mesh_domains() {
        let rt = RouteTable::new();
        rt.add_or_update("10.0.0.0/8", "windows", "Company SDP intranet")
            .unwrap();
        rt.add_or_update("*.corp.internal", "windows", "Internal SSO")
            .unwrap();
        rt.add_or_update(":5173", "lightos", "Vite preview")
            .unwrap();

        assert_eq!(rt.resolve_target("10.19.32.136", 8080), Some("windows".into()));
        assert_eq!(
            rt.resolve_target("dmp.corp.internal", 443),
            Some("windows".into())
        );
        assert_eq!(
            rt.resolve_target("localhost", 5173),
            Some("lightos".into())
        );
        assert_eq!(
            rt.resolve_target("lightos.mesh", 8000),
            Some("lightos".into())
        );
        assert_eq!(rt.resolve_target("github.com", 443), None);

        let tel = collect_local_telemetry("local", 2, 1, 0);
        assert_eq!(tel["node"].as_str(), Some("local"));
        assert!(tel["cores"].as_u64().unwrap_or(0) >= 1);

        let ep1 = crate::fabric::remote_gateway::parse_ssh_endpoint("dgx", None);
        assert_eq!(ep1.display_host, "dgx");
        assert_eq!(ep1.ssh_target, "dgx");
        assert_eq!(ep1.ssh_port, None);

        let ep2 = crate::fabric::remote_gateway::parse_ssh_endpoint(
            "ssh://ubuntu@192.168.31.99:2222/",
            None,
        );
        assert_eq!(ep2.display_host, "ubuntu@192.168.31.99:2222");
        assert_eq!(ep2.ssh_target, "ubuntu@192.168.31.99");
        assert_eq!(ep2.host_only, "192.168.31.99");
        assert_eq!(ep2.ssh_port, Some(2222));

        let ep3 =
            crate::fabric::remote_gateway::parse_ssh_endpoint("root@[2001:db8::1]:2200", None);
        assert_eq!(ep3.ssh_target, "root@[2001:db8::1]");
        assert_eq!(ep3.ssh_port, Some(2200));
    }
}
