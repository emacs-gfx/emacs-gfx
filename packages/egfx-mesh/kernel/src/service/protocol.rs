//! L4 NDJSON-RPC 2.0 wire framing, `EventRingBuffer`, runtime discovery (`broker.json`,
//! `remotes.json`), SHA-256 `code_fingerprint`, and structured error contracts.

use crate::vault::{now_sec, pid_alive};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, VecDeque};
use std::fs;
use std::io::Write;
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const SERVER_VERSION: &str = "2.1.0";
pub const BROKER_PROTOCOL_REV: i64 = 14;

pub const KERNEL_BASE_CAPABILITIES: &[&str] = &[
    "sessions", "tabs", "remote", "proc", "memory", "watch", "syscall", "eye", "show", "pty",
    "vfs", "inbox", "route", "vault", "sync",
];

pub fn kernel_capabilities(worker_available: bool) -> Vec<&'static str> {
    let mut caps = KERNEL_BASE_CAPABILITIES.to_vec();
    if worker_available {
        caps.push("headless-host");
    }
    caps
}

pub fn native_cache_dir() -> Option<PathBuf> {
    if let Ok(xdg) = std::env::var("XDG_CACHE_HOME") {
        let trimmed = xdg.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed).join("emacs-gfx").join("native"));
        }
    }
    let home = std::env::var("HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            std::env::var("USERPROFILE")
                .ok()
                .filter(|s| !s.trim().is_empty())
        })?;
    Some(
        PathBuf::from(home)
            .join(".cache")
            .join("emacs-gfx")
            .join("native"),
    )
}

pub const ERR_AUTH: i64 = -32000;
pub const ERR_BLOCKED: i64 = -32001;
pub const ERR_CONFLICT: i64 = -32002;
pub const ERR_NOT_FOUND: i64 = -32004;
pub const ERR_TIMEOUT: i64 = -32005;
pub const ERR_METHOD_NOT_FOUND: i64 = -32601;
pub const ERR_USAGE: i64 = -32602;
pub const ERR_INTERNAL: i64 = -32603;

#[derive(Debug, Clone)]
pub struct RpcFail {
    pub code: i64,
    pub message: String,
    pub error_tag: String,
    pub need: Option<String>,
    pub hint: Option<String>,
    pub extra: serde_json::Map<String, Value>,
}

impl RpcFail {
    pub fn new(code: i64, message: impl Into<String>, error_tag: &str) -> Self {
        Self {
            code,
            message: message.into(),
            error_tag: error_tag.to_string(),
            need: None,
            hint: None,
            extra: serde_json::Map::new(),
        }
    }

    pub fn usage(msg: impl Into<String>) -> Self {
        Self::new(ERR_USAGE, msg, "usage")
    }

    pub fn not_found(msg: impl Into<String>) -> Self {
        Self::new(ERR_NOT_FOUND, msg, "notfound")
    }

    pub fn blocked_human(msg: impl Into<String>, hint: Option<&str>) -> Self {
        let mut f = Self::new(ERR_BLOCKED, msg, "blocked");
        f.need = Some("human".to_string());
        if let Some(h) = hint {
            f.hint = Some(h.to_string());
        }
        f
    }

    pub fn internal(msg: impl Into<String>) -> Self {
        Self::new(ERR_INTERNAL, msg, "external")
    }

    pub fn timeout(msg: impl Into<String>) -> Self {
        Self::new(ERR_TIMEOUT, msg, "timeout")
    }

    pub fn to_rpc_error(&self) -> Value {
        let mut data = self.extra.clone();
        data.insert("error".to_string(), json!(self.error_tag));
        if let Some(n) = &self.need {
            data.insert("need".to_string(), json!(n));
        }
        if let Some(h) = &self.hint {
            data.insert("hint".to_string(), json!(h));
        }
        json!({
            "code": self.code,
            "message": self.message,
            "data": Value::Object(data),
        })
    }
}

/// Monotonic sequence ring buffer supporting `since_seq` catch-up and gap detection.
pub struct EventRingBuffer {
    capacity: usize,
    pub seq: i64,
    buf: VecDeque<Value>,
}

impl EventRingBuffer {
    pub fn new(capacity: usize) -> Self {
        let cap = capacity.max(16);
        Self {
            capacity: cap,
            seq: 0,
            buf: VecDeque::with_capacity(cap),
        }
    }

    pub fn publish(&mut self, topic: &str, data: Value) -> Value {
        self.seq += 1;
        let ev = json!({
            "seq": self.seq,
            "topic": topic,
            "ts": (now_sec() * 10000.0).round() / 10000.0,
            "data": data,
        });
        if self.buf.len() == self.capacity {
            self.buf.pop_front();
        }
        self.buf.push_back(ev.clone());
        ev
    }

    pub fn replay_since(&self, since_seq: i64) -> (bool, Vec<Value>) {
        if since_seq <= 0 || self.buf.is_empty() {
            let items = if since_seq == 0 {
                self.buf.iter().cloned().collect()
            } else {
                Vec::new()
            };
            return (false, items);
        }
        let oldest = self
            .buf
            .front()
            .and_then(|e| e.get("seq").and_then(|s| s.as_i64()))
            .unwrap_or(1);
        let gap = since_seq < (oldest - 1);
        let items = self
            .buf
            .iter()
            .filter(|e| {
                e.get("seq")
                    .and_then(|s| s.as_i64())
                    .is_some_and(|s| s > since_seq)
            })
            .cloned()
            .collect();
        (gap, items)
    }
}

pub fn resolve_runtime_dir(explicit: Option<&str>) -> PathBuf {
    let raw = explicit
        .map(String::from)
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            std::env::var("EGFX_BROWSER_RUNTIME_DIR")
                .ok()
                .filter(|s| !s.trim().is_empty())
        });

    let p = if let Some(r) = raw {
        crate::fabric::remote_gateway::expand_tilde(&r)
    } else if cfg!(windows) {
        let base = std::env::var("LOCALAPPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(|_| std::env::temp_dir());
        base.join("egfx-browser")
    } else {
        let home = std::env::var("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|_| std::env::temp_dir());
        let xdg = std::env::var("XDG_RUNTIME_DIR")
            .ok()
            .map(PathBuf::from)
            .filter(|d| d.is_dir());
        let cand = match xdg {
            Some(x) => x.join("egfx-browser"),
            None => home.join(".cache").join("egfx-browser"),
        };
        let sock_str = cand.join("broker.sock").to_string_lossy().to_string();
        if sock_str.len() >= 96 {
            #[cfg(unix)]
            let uid = unsafe { libc::getuid() };
            #[cfg(not(unix))]
            let uid = 0;
            std::env::temp_dir().join(format!("egfx-browser-{uid}"))
        } else {
            cand
        }
    };

    let _ = fs::create_dir_all(&p);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o700));
    }
    p
}

pub fn resolve_default_store_dir(explicit: Option<&str>) -> PathBuf {
    let raw = explicit
        .map(String::from)
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            std::env::var("EGFX_BROWSER_STORE_DIR")
                .ok()
                .filter(|s| !s.trim().is_empty())
        });
    let p = if let Some(r) = raw {
        crate::fabric::remote_gateway::expand_tilde(&r)
    } else {
        let home = std::env::var("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|_| std::env::temp_dir());
        home.join(".emacs.d").join("egfx-browser").join("profile")
    };
    let _ = fs::create_dir_all(&p);
    crate::vault::clean_canonicalize(&p).unwrap_or(p)
}

fn find_installed_browser_root() -> Option<PathBuf> {
    let mut elpa_dirs: Vec<PathBuf> = Vec::new();
    let mut direct_dirs: Vec<PathBuf> = Vec::new();
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        let trimmed = xdg.trim();
        if !trimmed.is_empty() {
            let base = PathBuf::from(trimmed).join("emacs");
            elpa_dirs.push(base.join("elpa"));
            direct_dirs.push(base.join("straight/repos/egfx-browser"));
            direct_dirs.push(base.join("straight/build/egfx-browser"));
        }
    }
    for env_key in ["HOME", "USERPROFILE"] {
        if let Ok(home) = std::env::var(env_key) {
            let trimmed = home.trim();
            if trimmed.is_empty() {
                continue;
            }
            let h = PathBuf::from(trimmed);
            for base in [h.join(".emacs.d"), h.join(".config/emacs")] {
                elpa_dirs.push(base.join("elpa"));
                direct_dirs.push(base.join("straight/repos/egfx-browser"));
                direct_dirs.push(base.join("straight/build/egfx-browser"));
            }
        }
    }
    for d in direct_dirs {
        if d.join("assets/egfx-io-bus.js").is_file() {
            return Some(d);
        }
    }
    let mut best: Option<(String, PathBuf)> = None;
    for elpa in elpa_dirs {
        if let Ok(rd) = fs::read_dir(&elpa) {
            for ent in rd.flatten() {
                let p = ent.path();
                if let Some(name) = p.file_name().and_then(|s| s.to_str()) {
                    if name.starts_with("egfx-browser")
                        && p.join("assets/egfx-io-bus.js").is_file()
                    {
                        let replace = best
                            .as_ref()
                            .is_none_or(|(prev, _)| name > prev.as_str());
                        if replace {
                            best = Some((name.to_string(), p));
                        }
                    }
                }
            }
        }
    }
    best.map(|(_, p)| p)
}

pub fn resolve_app_root() -> PathBuf {
    let pick_browser_or_self = |base: &Path| -> PathBuf {
        if base.join("assets/egfx-io-bus.js").is_file() {
            return base.to_path_buf();
        }
        // Running from `packages/egfx-mesh`: locate sibling `apps/egfx-browser` in monorepo or ELPA!
        if let Some(mono_root) = base.parent().and_then(|p| p.parent()) {
            let cand = mono_root.join("apps/egfx-browser");
            if cand.join("assets/egfx-io-bus.js").is_file() {
                return cand;
            }
        }
        if let Some(elpa_dir) = base.parent() {
            if let Ok(rd) = fs::read_dir(elpa_dir) {
                let mut best: Option<(String, PathBuf)> = None;
                for ent in rd.flatten() {
                    let p = ent.path();
                    if let Some(name) = p.file_name().and_then(|s| s.to_str()) {
                        if name.starts_with("egfx-browser")
                            && p.join("assets/egfx-io-bus.js").is_file()
                        {
                            let replace = best
                                .as_ref()
                                .is_none_or(|(prev, _)| name > prev.as_str());
                            if replace {
                                best = Some((name.to_string(), p));
                            }
                        }
                    }
                }
                if let Some((_, p)) = best {
                    return p;
                }
            }
        }
        base.to_path_buf()
    };

    if let Ok(explicit) = std::env::var("EGFX_BROWSER_APP_ROOT") {
        let trimmed = explicit.trim();
        if !trimmed.is_empty() {
            let cand = crate::fabric::remote_gateway::expand_tilde(trimmed);
            if cand.is_dir() {
                let picked = pick_browser_or_self(&cand);
                if picked.join("assets/egfx-io-bus.js").is_file() || cand.is_dir() {
                    return picked;
                }
            }
        }
    }

    if let Ok(exe) = std::env::current_exe() {
        let real = crate::vault::clean_canonicalize(&exe).unwrap_or(exe);
        if let Some(parent) = real.parent() {
            if parent.file_name().and_then(|s| s.to_str()) == Some("native") {
                if let Some(root) = parent.parent() {
                    let picked = pick_browser_or_self(root);
                    if picked.join("assets/egfx-io-bus.js").is_file() {
                        return picked;
                    }
                }
            }
            for anc in real.ancestors() {
                if anc.join("egfx-browser.el").is_file() || anc.join("egfx-mesh.el").is_file() {
                    let picked = pick_browser_or_self(anc);
                    if picked.join("assets/egfx-io-bus.js").is_file() {
                        return picked;
                    }
                }
            }
        }
    }

    if let Ok(cwd) = std::env::current_dir() {
        let picked = pick_browser_or_self(&cwd);
        if picked.join("assets/egfx-io-bus.js").is_file() {
            return picked;
        }
    }

    if let Some(installed) = find_installed_browser_root() {
        return installed;
    }

    pick_browser_or_self(&std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")))
}

/// Compute deterministic 16-hex SHA-256 `code_fingerprint` across JS probe assets
/// declared in `assets/manifest.json` (1:1 reproducible by Emacs Lisp and Python!).
pub fn compute_code_fingerprint(app_root: &Path) -> String {
    let manifest = crate::bridge::AssetManifest::load(app_root);
    let rel_files: &[String] = if manifest.fingerprint_files.is_empty() {
        &crate::bridge::AssetManifest::embedded().fingerprint_files
    } else {
        &manifest.fingerprint_files
    };
    let mut h = Sha256::new();
    for rel in rel_files {
        h.update(rel.as_bytes());
        h.update([0u8]);
        match fs::read(app_root.join(rel)) {
            Ok(bytes) => h.update(&bytes),
            Err(_) => h.update(b"<missing>"),
        }
        h.update([0u8]);
    }
    let digest = h.finalize();
    digest[..8].iter().map(|b| format!("{b:02x}")).collect()
}

/// Compute deterministic 16-hex SHA-256 `binary_fingerprint` of the running
/// `egfx-meshd` executable so binary upgrades hot-restart stale daemons even
/// when `protocol_rev`, `code_fingerprint`, or archive file mtimes match.
pub fn compute_binary_fingerprint() -> String {
    let Ok(exe) = std::env::current_exe() else {
        return String::new();
    };
    let Ok(bytes) = fs::read(exe) else {
        return String::new();
    };
    let digest = Sha256::digest(&bytes);
    digest[..8].iter().map(|b| format!("{b:02x}")).collect()
}

pub fn broker_is_stale(info: &Value, app_root: &Path) -> bool {
    let engine = info.get("engine").and_then(|v| v.as_str()).unwrap_or("");
    if engine != "rust-kernel" {
        return true;
    }
    let rev = info
        .get("protocol_rev")
        .and_then(|v| v.as_i64())
        .unwrap_or(0);
    if rev < BROKER_PROTOCOL_REV {
        return true;
    }
    let fp = info
        .get("code_fingerprint")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    if fp.is_empty() || fp != compute_code_fingerprint(app_root) {
        return true;
    }
    if let Some(bfp) = info.get("binary_fingerprint").and_then(|v| v.as_str()) {
        if !bfp.is_empty() {
            let cur_bfp = compute_binary_fingerprint();
            if !cur_bfp.is_empty() && bfp != cur_bfp {
                return true;
            }
        }
    }
    let started = info
        .get("started_at")
        .and_then(|v| v.as_f64())
        .unwrap_or(0.0);
    if started > 0.0 {
        let mut bins: Vec<PathBuf> = [
            if cfg!(windows) {
                "egfx-browser-host.exe"
            } else {
                "egfx-browser-host"
            },
            if cfg!(windows) {
                "egfx-browserd.exe"
            } else {
                "egfx-browserd"
            },
            if cfg!(windows) {
                "egfx-meshd.exe"
            } else {
                "egfx-meshd"
            },
        ]
        .into_iter()
        .map(|exe_name| app_root.join("native").join(exe_name))
        .collect();
        if let Ok(cur) = std::env::current_exe() {
            bins.push(cur);
        }
        for bin in bins {
            if let Ok(meta) = fs::metadata(&bin) {
                if let Ok(mt) = meta.modified() {
                    if let Ok(dur) = mt.duration_since(std::time::UNIX_EPOCH) {
                        if dur.as_secs_f64() > started + 0.5 {
                            return true;
                        }
                    }
                }
            }
        }
    }
    false
}

pub fn write_atomic_0600(target: &Path, json_val: &Value) -> std::io::Result<()> {
    let parent = target.parent().unwrap_or_else(|| Path::new("."));
    let _ = fs::create_dir_all(parent);
    let fname = target
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("state.json");
    let tmp = parent.join(format!(".{fname}.tmp.{}", std::process::id()));
    let mut payload = serde_json::to_string_pretty(json_val).unwrap_or_else(|_| "{}".into());
    payload.push('\n');

    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let mut f = fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)?;
        f.write_all(payload.as_bytes())?;
    }
    #[cfg(not(unix))]
    {
        fs::write(&tmp, payload.as_bytes())?;
    }
    fs::rename(&tmp, target)
}

pub fn read_broker_info(runtime_dir: &Path) -> Option<Value> {
    let p = runtime_dir.join("broker.json");
    let raw = fs::read_to_string(p).ok()?;
    let val: Value = serde_json::from_str(&raw).ok()?;
    let pid = val.get("pid").and_then(|v| v.as_i64())?;
    if !pid_alive(pid) {
        return None;
    }
    Some(val)
}

pub fn sanitize_remote_slug(host: &str, ssh_port: Option<u16>) -> String {
    let mut slug = String::new();
    for ch in host.trim().chars() {
        if ch.is_ascii_alphanumeric() {
            slug.push(ch.to_ascii_lowercase());
        } else if !slug.ends_with('-') && !slug.is_empty() {
            slug.push('-');
        }
    }
    let clean = slug.trim_matches('-').to_string();
    let base = if clean.is_empty() {
        "remote".to_string()
    } else {
        clean
    };
    match ssh_port {
        Some(p) if p > 0 && p != 22 => format!("{base}-{p}"),
        _ => base,
    }
}

pub fn socks5_handshake_ok(port: u16, timeout_ms: u64) -> bool {
    if port == 0 {
        return false;
    }
    let addr: std::net::SocketAddr = ([127, 0, 0, 1], port).into();
    let Ok(mut sk) = TcpStream::connect_timeout(&addr, Duration::from_millis(timeout_ms)) else {
        return false;
    };
    let _ = sk.set_read_timeout(Some(Duration::from_millis(timeout_ms)));
    let _ = sk.set_write_timeout(Some(Duration::from_millis(timeout_ms)));
    if sk.write_all(&[0x05, 0x01, 0x00]).is_err() {
        return false;
    }
    let mut rep = [0u8; 2];
    std::io::Read::read_exact(&mut sk, &mut rep).is_ok() && rep[0] == 0x05
}

pub fn load_live_remotes_file(runtime_dir: &Path) -> BTreeMap<String, Value> {
    let p = runtime_dir.join("remotes.json");
    let Ok(raw) = fs::read_to_string(&p) else {
        return BTreeMap::new();
    };
    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
        return BTreeMap::new();
    };
    let Some(rems) = val.get("remotes").and_then(|v| v.as_object()) else {
        return BTreeMap::new();
    };
    let mut live = BTreeMap::new();
    let mut dirty = false;
    for (slug, item) in rems {
        let pid = item
            .get("gateway_pid")
            .or_else(|| item.get("ssh_pid"))
            .and_then(|v| v.as_i64())
            .unwrap_or(0);
        let sport = item
            .get("socks_port")
            .and_then(|v| v.as_u64())
            .unwrap_or(0) as u16;
        if pid > 0 && pid_alive(pid) && (sport == 0 || socks5_handshake_ok(sport, 250)) {
            live.insert(slug.clone(), item.clone());
        } else {
            dirty = true;
        }
    }
    if dirty {
        let _ = write_atomic_0600(&p, &json!({ "remotes": live }));
    }
    live
}

pub fn has_local_desktop_gui(app_root: &Path) -> bool {
    if std::env::var("SSH_CONNECTION").is_ok()
        || std::env::var("SSH_CLIENT").is_ok()
        || std::env::var("SSH_TTY").is_ok()
    {
        return false;
    }
    let exe = if cfg!(windows) {
        "egfx-browser-host.exe"
    } else {
        "egfx-browser-host"
    };
    let mut has_bin = app_root.join("native").join(exe).is_file()
        || app_root.join("native").join("build").join(exe).is_file();
    if !has_bin {
        if let Ok(env_bin) = std::env::var("EGFX_BROWSER_HOST_BIN") {
            if !env_bin.trim().is_empty() && PathBuf::from(env_bin).is_file() {
                has_bin = true;
            }
        }
    }
    if !has_bin {
        if let Some(cache) = native_cache_dir() {
            if cache.join("egfx-browser-host").join("2").join(exe).is_file()
                || cache.join("egfx-browser").join("2").join(exe).is_file()
            {
                has_bin = true;
            }
        }
    }
    if !has_bin {
        return false;
    }
    if cfg!(target_os = "macos") || cfg!(windows) {
        return true;
    }
    !std::env::var("DISPLAY").unwrap_or_default().is_empty()
        || !std::env::var("WAYLAND_DISPLAY").unwrap_or_default().is_empty()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kernel_capabilities_include_syscall_and_optional_headless_host() {
        let without_host = kernel_capabilities(false);
        assert!(without_host.contains(&"syscall"));
        assert!(without_host.contains(&"memory"));
        assert!(without_host.contains(&"watch"));
        assert!(without_host.contains(&"proc"));
        assert!(!without_host.contains(&"headless-host"));

        let with_host = kernel_capabilities(true);
        assert!(with_host.contains(&"headless-host"));
    }

    #[test]
    fn broker_is_stale_upgrades_python_fallback_to_rust_kernel() {
        let tmp = std::env::temp_dir().join(format!(
            "egfx_proto_test_{}_{}",
            std::process::id(),
            (now_sec() * 1000.0) as u64
        ));
        let assets = tmp.join("assets");
        fs::create_dir_all(&assets).unwrap();
        fs::write(assets.join("egfx-clip-engine.js"), b"// clip").unwrap();
        fs::write(assets.join("egfx-io-bus.js"), b"// bus").unwrap();

        let fp = compute_code_fingerprint(&tmp);
        let py_info = json!({
            "version": 1,
            "engine": "python-fallback",
            "protocol_rev": 13,
            "code_fingerprint": fp,
            "started_at": now_sec() + 60.0,
        });
        assert!(broker_is_stale(&py_info, &tmp));

        let rust_info = json!({
            "version": SERVER_VERSION,
            "engine": "rust-kernel",
            "protocol_rev": BROKER_PROTOCOL_REV,
            "code_fingerprint": fp,
            "started_at": now_sec() + 60.0,
        });
        assert!(!broker_is_stale(&rust_info, &tmp));

        let mismatch_bfp_info = json!({
            "version": SERVER_VERSION,
            "engine": "rust-kernel",
            "protocol_rev": BROKER_PROTOCOL_REV,
            "code_fingerprint": fp,
            "binary_fingerprint": "0000000000000000",
            "started_at": now_sec() + 60.0,
        });
        assert!(broker_is_stale(&mismatch_bfp_info, &tmp));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn resolve_app_root_honors_env_override() {
        let tmp = std::env::temp_dir().join(format!(
            "egfx_approot_test_{}_{}",
            std::process::id(),
            (now_sec() * 1000.0) as u64
        ));
        let assets = tmp.join("assets");
        fs::create_dir_all(&assets).unwrap();
        fs::write(assets.join("egfx-io-bus.js"), b"// bus").unwrap();

        let prev = std::env::var("EGFX_BROWSER_APP_ROOT").ok();
        std::env::set_var("EGFX_BROWSER_APP_ROOT", &tmp);
        let resolved = resolve_app_root();
        match prev {
            Some(v) => std::env::set_var("EGFX_BROWSER_APP_ROOT", v),
            None => std::env::remove_var("EGFX_BROWSER_APP_ROOT"),
        }
        assert_eq!(resolved, tmp);
        let _ = fs::remove_dir_all(&tmp);
    }
}
