//! Per-Device Lock-Free E2EE CRDT Sync Engine (`.egfxsync` v1) & 5 Storage Transports.
//!
//! Architectural invariants:
//!   1. Zero shared mutable files: Device `D` writes ONLY `devices/<D>.egfxsync`
//!      (atomic temp + rename or single-key HTTP `PUT`) and reads peer files
//!      `devices/*.egfxsync`.  Syncthing, iCloud, Dropbox, OneDrive, Git, WebDAV,
//!      S3/R2, and blind `egfx-meshd` relays never experience write conflicts.
//!   2. Strict isolation from `remote:*` & `scratch-*` workspaces:
//!      `scope = "remote"` sessions, `remote-*` profiles, `scratch-*` multi-Emacs
//!      leases, and ephemeral `127.0.0.1:<port>/s/<token>` mounts are hard-filtered
//!      out of personal account sync.
//!   3. Deterministic CRDT convergence across all 7 browser asset classes:
//!      - Passwords & TOTP (`vault_credentials` + `vault_never_save`)
//!      - Hierarchical Bookmarks (`bookmarks` + `sync_bookmark_tombstones`)
//!      - Site Overrides & Portable Global Prefs (`site_prefs` + `sync_site_pref_tombstones` + adblock)
//!      - UserScripts & UserStyles (`*.user.js` / `*.user.css` + tombstones)
//!      - Pinned Tabs + Per-Device Open Tabs (`Other Devices`) + `Send Tab to Device` Inbox
//!      - Browsing History (idempotent per-device counter vector + `sync_forget_tombstones`)
//!      - Opt-in Domain-Whitelisted `OriginVault` Cookies & `localStorage`

use crate::fabric::remote_gateway::{expand_tilde, ManagedRemoteGateway};
use crate::vault::cookie_http::domains_overlap;
use crate::vault::credentials::{registrable_root_domain, CredentialVault};
use crate::vault::crypto::{
    aead_open, aead_seal, hex_decode, hex_encode, MasterKey,
};
use crate::vault::schema::{local_hostname, now_sec, str_field, BrowserDb};
use flate2::read::ZlibDecoder;
use flate2::write::ZlibEncoder;
use flate2::Compression;
use hmac::digest::Mac as DigestMac;
use hmac::Hmac;
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};

pub const BUNDLE_MAGIC: &[u8; 4] = b"EGSY";
pub const BUNDLE_VERSION: u8 = 1;
pub const BUNDLE_HEADER_LEN: usize = 61;
const TOMBSTONE_RETENTION_SEC: f64 = 90.0 * 86400.0;
const HISTORY_RETENTION_SEC: f64 = 90.0 * 86400.0;
const MAX_SYNC_HISTORY_ITEMS: usize = 5000;
const MAX_USERSCRIPT_BYTES: usize = 256 * 1024;

/// Portable Tier-1 global preference keys safe to roam across macOS / Linux / Windows
/// (excludes machine-local `proxy`, `active-profile`, and local filesystem paths).
const PORTABLE_GLOBAL_PREF_KEYS: &[&str] = &[
    "color-scheme",
    "dark-reader",
    "font-override",
    "font-latin",
    "font-cjk",
    "font-mono-latin",
    "font-mono-cjk",
    "chrome-layout",
    "adblock-enabled",
    "user-agent",
];

#[derive(Debug, Clone)]
pub struct BundleHeader {
    pub version: u8,
    pub account_id: [u8; 16],
    pub device_id: [u8; 16],
    pub seq: u64,
    pub timestamp_ms: u64,
    pub flags: u64,
}

impl BundleHeader {
    pub fn to_bytes(&self) -> [u8; BUNDLE_HEADER_LEN] {
        let mut h = [0u8; BUNDLE_HEADER_LEN];
        h[0..4].copy_from_slice(BUNDLE_MAGIC);
        h[4] = self.version;
        h[5..21].copy_from_slice(&self.account_id);
        h[21..37].copy_from_slice(&self.device_id);
        h[37..45].copy_from_slice(&self.seq.to_be_bytes());
        h[45..53].copy_from_slice(&self.timestamp_ms.to_be_bytes());
        h[53..61].copy_from_slice(&self.flags.to_be_bytes());
        h
    }

    pub fn parse(raw: &[u8]) -> Result<Self, String> {
        if raw.len() < BUNDLE_HEADER_LEN {
            return Err("同步包头长度不足".to_string());
        }
        if &raw[0..4] != BUNDLE_MAGIC {
            return Err("非法的 .egfxsync 同步包魔数".to_string());
        }
        let ver = raw[4];
        if ver != BUNDLE_VERSION {
            return Err(format!("不支持的 .egfxsync 协议版本: v{ver}"));
        }
        let mut account_id = [0u8; 16];
        account_id.copy_from_slice(&raw[5..21]);
        let mut device_id = [0u8; 16];
        device_id.copy_from_slice(&raw[21..37]);
        let seq = u64::from_be_bytes(raw[37..45].try_into().unwrap());
        let timestamp_ms = u64::from_be_bytes(raw[45..53].try_into().unwrap());
        let flags = u64::from_be_bytes(raw[53..61].try_into().unwrap());
        Ok(Self {
            version: ver,
            account_id,
            device_id,
            seq,
            timestamp_ms,
            flags,
        })
    }
}

pub fn pack_encrypted_bundle(
    key: &MasterKey,
    device_id_hex: &str,
    seq: u64,
    payload: &Value,
) -> Result<Vec<u8>, String> {
    let dev_bytes = hex_decode(device_id_hex)?;
    if dev_bytes.len() != 16 {
        return Err("device_id 必须为 16 字节十六进制".to_string());
    }
    let mut device_id = [0u8; 16];
    device_id.copy_from_slice(&dev_bytes);

    let hdr = BundleHeader {
        version: BUNDLE_VERSION,
        account_id: key.account_id(),
        device_id,
        seq,
        timestamp_ms: (now_sec() * 1000.0) as u64,
        flags: 0,
    };
    let hdr_bytes = hdr.to_bytes();

    let json_bytes = serde_json::to_vec(payload).map_err(|e| e.to_string())?;
    let mut enc = ZlibEncoder::new(Vec::new(), Compression::default());
    enc.write_all(&json_bytes).map_err(|e| e.to_string())?;
    let compressed = enc.finish().map_err(|e| e.to_string())?;

    let (ke, km) = key.derive_bundle_keys();
    let sealed = aead_seal(&ke, &km, &hdr_bytes, &compressed);

    let mut out = Vec::with_capacity(BUNDLE_HEADER_LEN + sealed.len());
    out.extend_from_slice(&hdr_bytes);
    out.extend_from_slice(&sealed);
    Ok(out)
}

pub fn unpack_encrypted_bundle(key: &MasterKey, raw: &[u8]) -> Result<(BundleHeader, Value), String> {
    let hdr = BundleHeader::parse(raw)?;
    if hdr.account_id != key.account_id() {
        return Err(format!(
            "同步包账号指纹不匹配（远端 {} vs 本机 {}）",
            hex_encode(&hdr.account_id),
            key.account_id_hex()
        ));
    }
    let (ke, km) = key.derive_bundle_keys();
    let compressed = aead_open(&ke, &km, &raw[..BUNDLE_HEADER_LEN], &raw[BUNDLE_HEADER_LEN..])?;
    let mut dec = ZlibDecoder::new(&compressed[..]);
    let mut json_bytes = Vec::new();
    dec.read_to_end(&mut json_bytes)
        .map_err(|e| format!("解压同步包失败: {e}"))?;
    let val: Value =
        serde_json::from_slice(&json_bytes).map_err(|e| format!("解析同步包 JSON 失败: {e}"))?;
    Ok((hdr, val))
}

// ---------------------------------------------------------------------------
// Sync Configuration (Transport Credentials Sealed with K_local_pw)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncConfig {
    pub enabled: bool,
    pub backend: String, // "folder" | "git" | "webdav" | "s3" | "mesh"
    pub target: String,  // directory path, git URL, WebDAV URL, S3 endpoint/bucket URL, or mesh host
    #[serde(default)]
    pub device_name: String,
    #[serde(default)]
    pub sync_history: bool,
    #[serde(default)]
    pub sync_tabs: bool,
    #[serde(default)]
    pub sync_userscripts: bool,
    #[serde(default)]
    pub cookie_domains: Vec<String>,
    /// Optional auth fields for WebDAV / S3 (stored AEAD-encrypted inside `meta.sync_config_enc`!)
    #[serde(default)]
    pub auth_user: String,
    #[serde(default)]
    pub auth_secret: String,
    #[serde(default)]
    pub s3_region: String,
    #[serde(default)]
    pub git_branch: String,
}

impl Default for SyncConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            backend: "folder".to_string(),
            target: String::new(),
            device_name: local_hostname(),
            sync_history: true,
            sync_tabs: true,
            sync_userscripts: true,
            cookie_domains: Vec::new(),
            auth_user: String::new(),
            auth_secret: String::new(),
            s3_region: "auto".to_string(),
            git_branch: "main".to_string(),
        }
    }
}

impl SyncConfig {
    pub fn redacted_json(&self) -> Value {
        json!({
            "enabled": self.enabled,
            "backend": self.backend,
            "target": self.target,
            "device_name": self.device_name,
            "sync_history": self.sync_history,
            "sync_tabs": self.sync_tabs,
            "sync_userscripts": self.sync_userscripts,
            "cookie_domains": self.cookie_domains,
            "has_auth": !self.auth_secret.is_empty(),
            "auth_user": self.auth_user,
            "s3_region": self.s3_region,
            "git_branch": self.git_branch,
        })
    }
}

fn is_ephemeral_or_non_roaming_url(url: &str) -> bool {
    let u = url.trim();
    if u.is_empty()
        || u.starts_with("about:")
        || u.starts_with("data:")
        || u.starts_with("javascript:")
    {
        return true;
    }
    if (u.starts_with("http://127.0.0.1:") || u.starts_with("http://localhost:"))
        && (u.contains("/s/") || u.contains("/m/"))
    {
        return true;
    }
    false
}

fn current_platform_tag() -> &'static str {
    if cfg!(target_os = "macos") {
        "macos"
    } else if cfg!(target_os = "windows") {
        "windows"
    } else if cfg!(target_os = "linux") {
        "linux"
    } else {
        "unix"
    }
}

pub struct SyncEngine {
    db: BrowserDb,
    vault: Arc<CredentialVault>,
    sync_lock: Mutex<()>,
}

impl SyncEngine {
    pub fn new(db: BrowserDb, vault: Arc<CredentialVault>) -> Arc<Self> {
        Arc::new(Self {
            db,
            vault,
            sync_lock: Mutex::new(()),
        })
    }

    fn default_userscripts_dir(&self) -> PathBuf {
        let store = self.db.store_dir();
        if let Some(parent) = store.parent() {
            return parent.join("userscripts");
        }
        store.join("userscripts")
    }

    pub fn load_config(&self) -> Result<Option<SyncConfig>, String> {
        let Some(key) = self.vault.ensure_key(false)? else {
            return Ok(None);
        };
        let (ke, km) = key.derive_credential_keys();
        let hex_opt: Option<String> = self
            .db
            .with_conn(|conn| {
                conn.query_row(
                    "SELECT value FROM meta WHERE key = 'sync_config_enc'",
                    [],
                    |r| r.get(0),
                )
                .optional()
            })
            .map_err(|e| e.to_string())?;
        let Some(hex_blob) = hex_opt.filter(|s| !s.trim().is_empty()) else {
            return Ok(None);
        };
        let blob = hex_decode(&hex_blob)?;
        let pt = aead_open(&ke, &km, b"egfx-sync-cfg-v1", &blob)?;
        let cfg: SyncConfig = serde_json::from_slice(&pt).map_err(|e| e.to_string())?;
        Ok(Some(cfg))
    }

    pub fn save_config(&self, cfg: &SyncConfig) -> Result<(), String> {
        let key = self
            .vault
            .ensure_key(true)?
            .ok_or_else(|| "主密钥未初始化".to_string())?;
        let (ke, km) = key.derive_credential_keys();
        let pt = serde_json::to_vec(cfg).map_err(|e| e.to_string())?;
        let sealed = hex_encode(&aead_seal(&ke, &km, b"egfx-sync-cfg-v1", &pt));
        self.db
            .with_conn(|conn| {
                conn.execute(
                    "INSERT OR REPLACE INTO meta (key, value) VALUES ('sync_config_enc', ?1)",
                    params![sealed],
                )?;
                Ok(())
            })
            .map_err(|e| e.to_string())
    }

    fn next_local_sync_seq(&self) -> Result<u64, String> {
        self.db
            .with_conn(|conn| {
                let cur: u64 = conn
                    .query_row(
                        "SELECT value FROM meta WHERE key = 'sync_local_seq'",
                        [],
                        |r| r.get::<_, String>(0),
                    )
                    .optional()?
                    .and_then(|s| s.parse::<u64>().ok())
                    .unwrap_or(0);
                let next = cur + 1;
                conn.execute(
                    "INSERT OR REPLACE INTO meta (key, value) VALUES ('sync_local_seq', ?1)",
                    params![next.to_string()],
                )?;
                Ok(next)
            })
            .map_err(|e| e.to_string())
    }

    pub fn status(&self) -> Result<Value, String> {
        let v_status = self.vault.status()?;
        let dev_id = self.vault.device_id()?;
        let cfg_opt = self.load_config().ok().flatten();
        let (last_sync_at, last_error, local_seq, peers, pending_inbox) = self
            .db
            .with_conn(|conn| {
                let read_meta = |k: &str| -> String {
                    conn.query_row("SELECT value FROM meta WHERE key = ?1", params![k], |r| {
                        r.get(0)
                    })
                    .optional()
                    .ok()
                    .flatten()
                    .unwrap_or_default()
                };
                let ls = read_meta("sync_last_at").parse::<f64>().unwrap_or(0.0);
                let le = read_meta("sync_last_error");
                let seq = read_meta("sync_local_seq").parse::<u64>().unwrap_or(0);

                let mut pstmt = conn.prepare(
                    "SELECT device_id, device_name, platform, last_seq, last_seen_at, open_tabs_json
                     FROM sync_peer_devices
                     ORDER BY last_seen_at DESC",
                )?;
                let prows = pstmt.query_map([], |r| {
                    let tabs_raw: String = r.get(5)?;
                    let tabs: Value = serde_json::from_str(&tabs_raw).unwrap_or_else(|_| json!([]));
                    Ok(json!({
                        "device_id": r.get::<_, String>(0)?,
                        "device_name": r.get::<_, String>(1)?,
                        "platform": r.get::<_, String>(2)?,
                        "last_seq": r.get::<_, i64>(3)?,
                        "last_seen_at": r.get::<_, f64>(4)?,
                        "open_tabs": tabs,
                    }))
                })?;
                let mut peer_list = Vec::new();
                for pr in prows {
                    peer_list.push(pr?);
                }

                let mut istmt = conn.prepare(
                    "SELECT item_id, from_device, url, title, created_at
                     FROM sync_tab_inbox
                     WHERE consumed_at <= 0.0 AND (target_device = '*' OR target_device = ?1)
                     ORDER BY created_at ASC",
                )?;
                let irows = istmt.query_map(params![dev_id], |r| {
                    Ok(json!({
                        "item_id": r.get::<_, String>(0)?,
                        "from_device": r.get::<_, String>(1)?,
                        "url": r.get::<_, String>(2)?,
                        "title": r.get::<_, String>(3)?,
                        "created_at": r.get::<_, f64>(4)?,
                    }))
                })?;
                let mut inbox = Vec::new();
                for ir in irows {
                    inbox.push(ir?);
                }

                Ok((ls, le, seq, peer_list, inbox))
            })
            .map_err(|e| e.to_string())?;

        Ok(json!({
            "ok": true,
            "configured": cfg_opt.is_some(),
            "enabled": cfg_opt.as_ref().map(|c| c.enabled).unwrap_or(false),
            "device_id": dev_id,
            "platform": current_platform_tag(),
            "account_id": v_status["account_id"],
            "vault": v_status,
            "config": cfg_opt.as_ref().map(|c| c.redacted_json()).unwrap_or(Value::Null),
            "local_seq": local_seq,
            "last_sync_at": last_sync_at,
            "last_error": last_error,
            "peer_devices": peers,
            "pending_inbox_tabs": pending_inbox,
        }))
    }

    pub fn queue_send_tab(
        &self,
        target_device: &str,
        url: &str,
        title: &str,
    ) -> Result<Value, String> {
        let u = url.trim();
        if u.is_empty() || is_ephemeral_or_non_roaming_url(u) {
            return Err(format!("不支持跨设备投递的本地/空白地址: {u}"));
        }
        let dev_id = self.vault.device_id()?;
        let cfg = self.load_config()?.unwrap_or_default();
        let from_label = if cfg.device_name.trim().is_empty() {
            local_hostname()
        } else {
            cfg.device_name.clone()
        };
        let tgt = if target_device.trim().is_empty() {
            "*"
        } else {
            target_device.trim()
        };
        let item_id = crate::vault::schema::gen_id("send");
        let now = now_sec();
        self.db
            .with_conn(|conn| {
                conn.execute(
                    "INSERT OR REPLACE INTO sync_tab_inbox
                     (item_id, target_device, from_device, url, title, created_at, consumed_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0.0)",
                    params![item_id, tgt, from_label, u, title.trim(), now],
                )?;
                Ok(())
            })
            .map_err(|e| e.to_string())?;
        Ok(json!({
            "ok": true,
            "item_id": item_id,
            "target_device": tgt,
            "from_device": dev_id,
            "url": u,
            "title": title.trim(),
        }))
    }

    pub fn consume_inbox_tabs(&self) -> Result<Vec<Value>, String> {
        let dev_id = self.vault.device_id()?;
        let cfg = self.load_config()?.unwrap_or_default();
        let dev_name = cfg.device_name.trim().to_string();
        let now = now_sec();
        self.db
            .with_conn(|conn| {
                let tx = conn.transaction()?;
                let items: Vec<(String, String, String, String, f64)> = {
                    let mut stmt = tx.prepare(
                        "SELECT item_id, from_device, url, title, created_at
                         FROM sync_tab_inbox
                         WHERE consumed_at <= 0.0
                           AND (target_device = '*' OR target_device = ?1 OR (?2 != '' AND target_device = ?2))
                           AND from_device != ?1 AND (?2 = '' OR from_device != ?2)
                         ORDER BY created_at ASC",
                    )?;
                    let rows = stmt.query_map(params![dev_id, dev_name], |r| {
                        Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
                    })?;
                    rows.collect::<rusqlite::Result<Vec<_>>>()?
                };
                let mut out = Vec::new();
                for (id, from_d, u, ttl, cat) in items {
                    tx.execute(
                        "UPDATE sync_tab_inbox SET consumed_at = ?2 WHERE item_id = ?1",
                        params![id, now],
                    )?;
                    out.push(json!({
                        "item_id": id,
                        "from_device": from_d,
                        "url": u,
                        "title": ttl,
                        "created_at": cat,
                    }));
                }
                tx.commit()?;
                Ok(out)
            })
            .map_err(|e| e.to_string())
    }

    /// Record a cross-device `Forget Site` tombstone so peer devices also purge
    /// history, site overrides, and synced cookies for `domain`.
    pub fn record_forget_domain(&self, domain: &str) -> Result<(), String> {
        let root = registrable_root_domain(domain);
        if root.is_empty() {
            return Ok(());
        }
        let dev_id = self.vault.device_id()?;
        let now = now_sec();
        self.db
            .with_conn(|conn| {
                conn.execute(
                    "INSERT OR REPLACE INTO sync_forget_tombstones (domain, deleted_at, device_id)
                     VALUES (?1, ?2, ?3)",
                    params![root, now, dev_id],
                )?;
                Ok(())
            })
            .map_err(|e| e.to_string())
    }

    // -----------------------------------------------------------------------
    // Collect Local Personal State (Hard-Excluding `remote:*` & `scratch-*`)
    // -----------------------------------------------------------------------

    pub fn collect_local_bundle_payload(
        &self,
        key: &MasterKey,
        cfg: &SyncConfig,
        userscripts_dir: Option<&Path>,
    ) -> Result<Value, String> {
        let dev_id = self.vault.device_id()?;
        let now = now_sec();
        let min_tombstone_ts = now - TOMBSTONE_RETENTION_SEC;
        let min_history_ts = now - HISTORY_RETENTION_SEC;

        let (creds, nevers) = self.vault.export_records_for_sync(key)?;

        let us_dir = userscripts_dir
            .map(Path::to_path_buf)
            .unwrap_or_else(|| self.default_userscripts_dir());

        let mut userscripts_out = Vec::new();
        if cfg.sync_userscripts && us_dir.is_dir() {
            if let Ok(entries) = fs::read_dir(&us_dir) {
                for ent in entries.flatten() {
                    let path = ent.path();
                    let fname = ent.file_name().to_string_lossy().into_owned();
                    if !(fname.ends_with(".user.js") || fname.ends_with(".user.css")) {
                        continue;
                    }
                    if let Ok(meta) = fs::metadata(&path) {
                        if meta.is_file() && meta.len() <= MAX_USERSCRIPT_BYTES as u64 {
                            if let Ok(content) = fs::read_to_string(&path) {
                                let mtime = meta
                                    .modified()
                                    .ok()
                                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                                    .map(|d| d.as_secs_f64())
                                    .unwrap_or(now);
                                userscripts_out.push(json!({
                                    "name": fname,
                                    "content": content,
                                    "updated_at": mtime,
                                    "deleted_at": 0.0,
                                }));
                            }
                        }
                    }
                }
            }
        }

        let db_part = self
            .db
            .with_conn(|conn| {
                // 1. Bookmarks + Bookmark Tombstones
                let mut bookmarks = Vec::new();
                {
                    let mut stmt = conn.prepare(
                        "SELECT url, title, folder, tags, notes, created_at, updated_at FROM bookmarks",
                    )?;
                    let rows = stmt.query_map([], |r| {
                        Ok(json!({
                            "url": r.get::<_, String>(0)?,
                            "title": r.get::<_, String>(1)?,
                            "folder": r.get::<_, String>(2)?,
                            "tags": r.get::<_, String>(3)?,
                            "notes": r.get::<_, String>(4)?,
                            "created_at": r.get::<_, f64>(5)?,
                            "updated_at": r.get::<_, f64>(6)?,
                        }))
                    })?;
                    for r in rows {
                        bookmarks.push(r?);
                    }
                }
                let mut bm_tombstones = Vec::new();
                {
                    let mut stmt = conn.prepare(
                        "SELECT url, deleted_at FROM sync_bookmark_tombstones WHERE deleted_at >= ?1",
                    )?;
                    let rows = stmt.query_map(params![min_tombstone_ts], |r| {
                        Ok(json!({
                            "url": r.get::<_, String>(0)?,
                            "deleted_at": r.get::<_, f64>(1)?,
                        }))
                    })?;
                    for r in rows {
                        bm_tombstones.push(r?);
                    }
                }

                // 2. Site Overrides + Tombstones + Portable Global Prefs + Adblock
                let mut site_prefs = Vec::new();
                {
                    let mut stmt = conn.prepare(
                        "SELECT origin, zoom, prefs_json, updated_at FROM site_prefs",
                    )?;
                    let rows = stmt.query_map([], |r| {
                        let z: Option<f64> = r.get(1)?;
                        let pj: String = r.get(2)?;
                        let parsed_p: Value =
                            serde_json::from_str(&pj).unwrap_or_else(|_| json!({}));
                        Ok(json!({
                            "origin": r.get::<_, String>(0)?,
                            "zoom": z,
                            "prefs": parsed_p,
                            "updated_at": r.get::<_, f64>(3)?,
                        }))
                    })?;
                    for r in rows {
                        site_prefs.push(r?);
                    }
                }
                let mut sp_tombstones = Vec::new();
                {
                    let mut stmt = conn.prepare(
                        "SELECT origin, deleted_at FROM sync_site_pref_tombstones WHERE deleted_at >= ?1",
                    )?;
                    let rows = stmt.query_map(params![min_tombstone_ts], |r| {
                        Ok(json!({
                            "origin": r.get::<_, String>(0)?,
                            "deleted_at": r.get::<_, f64>(1)?,
                        }))
                    })?;
                    for r in rows {
                        sp_tombstones.push(r?);
                    }
                }

                let read_meta_opt = |k: &str| -> rusqlite::Result<Option<String>> {
                    conn.query_row("SELECT value FROM meta WHERE key = ?1", params![k], |r| {
                        r.get(0)
                    })
                    .optional()
                };

                let portable_global_prefs = if let Some(raw_gp) = read_meta_opt("global_prefs")? {
                    if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&raw_gp) {
                        let mut filtered = serde_json::Map::new();
                        for (k, v) in map {
                            if PORTABLE_GLOBAL_PREF_KEYS.contains(&k.as_str()) {
                                filtered.insert(k, v);
                            }
                        }
                        let ts = read_meta_opt("global_prefs_updated_at")?
                            .and_then(|s| s.parse::<f64>().ok())
                            .unwrap_or(0.0);
                        json!({ "updated_at": ts, "values": Value::Object(filtered) })
                    } else {
                        Value::Null
                    }
                } else {
                    Value::Null
                };

                let adblock_allowlist = read_meta_opt("adblock_allowlist")?
                    .and_then(|s| serde_json::from_str::<Value>(&s).ok())
                    .unwrap_or(Value::Null);

                // 3. Forget-Site Tombstones & Idempotent Per-Device History Vectors
                let mut forget_tombstones = Vec::new();
                {
                    let mut stmt = conn.prepare(
                        "SELECT domain, deleted_at, device_id FROM sync_forget_tombstones WHERE deleted_at >= ?1",
                    )?;
                    let rows = stmt.query_map(params![min_tombstone_ts], |r| {
                        Ok(json!({
                            "domain": r.get::<_, String>(0)?,
                            "deleted_at": r.get::<_, f64>(1)?,
                            "device_id": r.get::<_, String>(2)?,
                        }))
                    })?;
                    for r in rows {
                        forget_tombstones.push(r?);
                    }
                }

                let mut history_items = Vec::new();
                if cfg.sync_history {
                    let mut hstmt = conn.prepare(
                        "SELECT h.url, h.title, h.visit_count, h.typed_count, h.last_visited,
                                COALESCE(v.vector_json, '{}')
                         FROM history h
                         LEFT JOIN sync_history_vectors v ON v.url = h.url
                         WHERE h.last_visited >= ?1
                         ORDER BY h.last_visited DESC
                         LIMIT ?2",
                    )?;
                    let hrows = hstmt.query_map(
                        params![min_history_ts, MAX_SYNC_HISTORY_ITEMS as i64],
                        |r| {
                            Ok((
                                r.get::<_, String>(0)?,
                                r.get::<_, String>(1)?,
                                r.get::<_, i64>(2)?,
                                r.get::<_, i64>(3)?,
                                r.get::<_, f64>(4)?,
                                r.get::<_, String>(5)?,
                            ))
                        },
                    )?;
                    for hr in hrows {
                        let (u, ttl, vc, tc, lv, vec_raw) = hr?;
                        if is_ephemeral_or_non_roaming_url(&u) {
                            continue;
                        }
                        let mut vec_map: BTreeMap<String, [i64; 2]> =
                            serde_json::from_str(&vec_raw).unwrap_or_default();
                        let other_sum: (i64, i64) = vec_map
                            .iter()
                            .filter(|(k, _)| k.as_str() != dev_id.as_str())
                            .fold((0, 0), |acc, (_, pair)| (acc.0 + pair[0], acc.1 + pair[1]));
                        let my_vc = (vc - other_sum.0).max(0);
                        let my_tc = (tc - other_sum.1).max(0);
                        let prev_my = vec_map.get(&dev_id).copied().unwrap_or([0, 0]);
                        let updated_my = [prev_my[0].max(my_vc), prev_my[1].max(my_tc)];
                        vec_map.insert(dev_id.clone(), updated_my);
                        if serde_json::to_string(&vec_map).ok().as_deref() != Some(vec_raw.as_str())
                        {
                            let _ = conn.execute(
                                "INSERT OR REPLACE INTO sync_history_vectors (url, vector_json) VALUES (?1, ?2)",
                                params![u, serde_json::to_string(&vec_map).unwrap_or_else(|_| "{}".into())],
                            );
                        }
                        history_items.push(json!({
                            "url": u,
                            "title": ttl,
                            "last_visited": lv,
                            "vectors": vec_map,
                        }));
                    }
                }

                // 4. Personal Tabs ONLY (`session_id = 'default'`, strictly excluding
                //    `remote:*`, `scratch-*`, and `remote-*` profiles!)
                let mut pinned_tabs = Vec::new();
                let mut open_tabs = Vec::new();
                if cfg.sync_tabs {
                    let mut tstmt = conn.prepare(
                        "SELECT tab_id, position, url, title, profile, pinned, updated_at
                         FROM session_tabs
                         WHERE session_id = 'default'
                         ORDER BY position ASC",
                    )?;
                    let trows = tstmt.query_map([], |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, i64>(1)?,
                            r.get::<_, String>(2)?,
                            r.get::<_, String>(3)?,
                            r.get::<_, String>(4)?,
                            r.get::<_, i64>(5)? != 0,
                            r.get::<_, f64>(6)?,
                        ))
                    })?;
                    for tr in trows {
                        let (tid, pos, u, ttl, prof, pinned, uat) = tr?;
                        if prof.starts_with("remote-") || is_ephemeral_or_non_roaming_url(&u) {
                            continue;
                        }
                        let obj = json!({
                            "tab_id": tid,
                            "position": pos,
                            "url": u,
                            "title": ttl,
                            "profile": prof,
                            "pinned": pinned,
                            "updated_at": uat,
                        });
                        if pinned {
                            pinned_tabs.push(obj.clone());
                        }
                        open_tabs.push(obj);
                    }
                }

                // 5. Cross-Device Send-Tab Outbox / Ack Table
                let mut tab_inbox = Vec::new();
                {
                    let mut istmt = conn.prepare(
                        "SELECT item_id, target_device, from_device, url, title, created_at, consumed_at
                         FROM sync_tab_inbox
                         WHERE created_at >= ?1",
                    )?;
                    let irows = istmt.query_map(params![now - 14.0 * 86400.0], |r| {
                        Ok(json!({
                            "item_id": r.get::<_, String>(0)?,
                            "target_device": r.get::<_, String>(1)?,
                            "from_device": r.get::<_, String>(2)?,
                            "url": r.get::<_, String>(3)?,
                            "title": r.get::<_, String>(4)?,
                            "created_at": r.get::<_, f64>(5)?,
                            "consumed_at": r.get::<_, f64>(6)?,
                        }))
                    })?;
                    for ir in irows {
                        tab_inbox.push(ir?);
                    }
                }

                Ok((
                    bookmarks,
                    bm_tombstones,
                    site_prefs,
                    sp_tombstones,
                    portable_global_prefs,
                    adblock_allowlist,
                    forget_tombstones,
                    history_items,
                    pinned_tabs,
                    open_tabs,
                    tab_inbox,
                ))
            })
            .map_err(|e| e.to_string())?;

        // 6. Opt-in Domain-Whitelisted Cookies & Storage from `"default"` ONLY
        let mut whitelisted_cookies = Vec::new();
        let mut whitelisted_tombstones = Vec::new();
        if !cfg.cookie_domains.is_empty() {
            let all_cks = self.db.load_cookies_json("default").unwrap_or_default();
            for ck in all_cks {
                let dom = str_field(&ck, "domain", "");
                if cfg
                    .cookie_domains
                    .iter()
                    .any(|flt| !flt.trim().is_empty() && domains_overlap(&dom, flt))
                {
                    whitelisted_cookies.push(ck);
                }
            }
            let _ = self.db.with_conn(|conn| {
                let mut stmt = conn.prepare(
                    "SELECT domain_key, path, name, deleted_at
                     FROM vault_tombstones
                     WHERE session_id = 'default' AND deleted_at >= ?1",
                )?;
                let rows = stmt.query_map(params![min_tombstone_ts], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, f64>(3)?,
                    ))
                })?;
                for row in rows {
                    let (dk, p, n, dat) = row?;
                    if cfg
                        .cookie_domains
                        .iter()
                        .any(|flt| !flt.trim().is_empty() && domains_overlap(&dk, flt))
                    {
                        whitelisted_tombstones.push(json!({
                            "domain_key": dk,
                            "path": p,
                            "name": n,
                            "deleted_at": dat,
                        }));
                    }
                }
                Ok(())
            });
        }

        let dev_name = if cfg.device_name.trim().is_empty() {
            local_hostname()
        } else {
            cfg.device_name.clone()
        };

        Ok(json!({
            "schema": 1,
            "device": {
                "device_id": dev_id,
                "device_name": dev_name,
                "platform": current_platform_tag(),
                "exported_at": now,
            },
            "credentials": creds,
            "never_save": nevers,
            "bookmarks": db_part.0,
            "bookmark_tombstones": db_part.1,
            "site_prefs": db_part.2,
            "site_pref_tombstones": db_part.3,
            "global_prefs": db_part.4,
            "adblock_allowlist": db_part.5,
            "forget_tombstones": db_part.6,
            "history": db_part.7,
            "userscripts": userscripts_out,
            "pinned_tabs": db_part.8,
            "open_tabs": db_part.9,
            "tab_inbox": db_part.10,
            "cookie_vault": {
                "cookies": whitelisted_cookies,
                "tombstones": whitelisted_tombstones,
            }
        }))
    }

    // -----------------------------------------------------------------------
    // Deterministic Atomic CRDT Merge of Peer Bundle
    // -----------------------------------------------------------------------

    pub fn merge_peer_bundle(
        &self,
        key: &MasterKey,
        cfg: &SyncConfig,
        hdr: &BundleHeader,
        payload: &Value,
        userscripts_dir: Option<&Path>,
    ) -> Result<Value, String> {
        let my_dev_id = self.vault.device_id()?;
        let peer_dev_id = hex_encode(&hdr.device_id);
        if peer_dev_id == my_dev_id {
            return Ok(json!({ "skipped_self": true }));
        }

        let dev_obj = payload.get("device").cloned().unwrap_or_else(|| json!({}));
        let peer_name = str_field(&dev_obj, "device_name", &peer_dev_id[..8]);
        let peer_plat = str_field(&dev_obj, "platform", "unknown");
        let peer_exported_at = dev_obj
            .get("exported_at")
            .and_then(Value::as_f64)
            .unwrap_or_else(now_sec);

        let creds = payload
            .get("credentials")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let nevers = payload
            .get("never_save")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let bookmarks = payload
            .get("bookmarks")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let bm_tombs = payload
            .get("bookmark_tombstones")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let site_prefs = payload
            .get("site_prefs")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let sp_tombs = payload
            .get("site_pref_tombstones")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let forget_tombs = payload
            .get("forget_tombstones")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let hist_items = payload
            .get("history")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let peer_open_tabs = payload
            .get("open_tabs")
            .cloned()
            .unwrap_or_else(|| json!([]));
        let peer_inbox = payload
            .get("tab_inbox")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[]);

        let summary = self
            .db
            .with_conn(|conn| {
                let tx = conn.transaction()?;

                // Fast monotonic seq skip if already applied this exact peer sequence
                let prev_seq: i64 = tx
                    .query_row(
                        "SELECT last_seq FROM sync_peer_devices WHERE device_id = ?1",
                        params![peer_dev_id],
                        |r| r.get(0),
                    )
                    .optional()?
                    .unwrap_or(0);
                if (hdr.seq as i64) <= prev_seq {
                    return Ok(json!({
                        "peer_device_id": peer_dev_id,
                        "already_up_to_date": true,
                        "seq": hdr.seq,
                    }));
                }

                // 1. Credentials & Never-Save
                let creds_changed = self
                    .vault
                    .merge_records_from_sync(&tx, key, creds, nevers)?;

                // 2. Forget-Site Domain Tombstones (must run BEFORE history/prefs so forgotten
                //    domains stay forgotten and wipe older local entries!)
                let mut forgotten_map: HashMap<String, f64> = HashMap::new();
                {
                    let mut fstmt =
                        tx.prepare("SELECT domain, deleted_at FROM sync_forget_tombstones")?;
                    let rows = fstmt
                        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, f64>(1)?)))?;
                    for r in rows {
                        let (d, ts) = r?;
                        forgotten_map.insert(d, ts);
                    }
                }
                let mut forgets_applied = 0usize;
                for ft in forget_tombs {
                    let dom = registrable_root_domain(
                        ft.get("domain").and_then(Value::as_str).unwrap_or(""),
                    );
                    let d_at = ft.get("deleted_at").and_then(Value::as_f64).unwrap_or(0.0);
                    let f_dev = ft.get("device_id").and_then(Value::as_str).unwrap_or("");
                    if dom.is_empty() || d_at <= 0.0 {
                        continue;
                    }
                    let prev_ts = forgotten_map.get(&dom).copied().unwrap_or(0.0);
                    if d_at > prev_ts {
                        tx.execute(
                            "INSERT OR REPLACE INTO sync_forget_tombstones (domain, deleted_at, device_id)
                             VALUES (?1, ?2, ?3)",
                            params![dom, d_at, f_dev],
                        )?;
                        forgotten_map.insert(dom.clone(), d_at);
                        // Purge older local history & site_prefs belonging to forgotten domain
                        let mut hdel = tx.prepare("SELECT url FROM history WHERE last_visited <= ?1")?;
                        let urls: Vec<String> = hdel
                            .query_map(params![d_at], |r| r.get(0))?
                            .collect::<rusqlite::Result<Vec<_>>>()?;
                        for u in urls {
                            if let Some(parts) = crate::vault::cookie_http::extract_url_parts(&u) {
                                if registrable_root_domain(&parts.host) == dom {
                                    tx.execute("DELETE FROM history WHERE url = ?1", params![u])?;
                                    tx.execute(
                                        "DELETE FROM sync_history_vectors WHERE url = ?1",
                                        params![u],
                                    )?;
                                }
                            }
                        }
                        forgets_applied += 1;
                    }
                }

                // 3. Bookmarks + Bookmark Tombstones
                let mut bm_changed = 0usize;
                let mut local_bm_tombs: HashMap<String, f64> = HashMap::new();
                {
                    let mut stmt =
                        tx.prepare("SELECT url, deleted_at FROM sync_bookmark_tombstones")?;
                    for r in stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, f64>(1)?)))? {
                        let (u, dt) = r?;
                        local_bm_tombs.insert(u, dt);
                    }
                }
                for bt in bm_tombs {
                    let u = str_field(bt, "url", "");
                    let dt = bt.get("deleted_at").and_then(Value::as_f64).unwrap_or(0.0);
                    if u.is_empty() || dt <= 0.0 {
                        continue;
                    }
                    if dt > local_bm_tombs.get(&u).copied().unwrap_or(0.0) {
                        local_bm_tombs.insert(u.clone(), dt);
                    }
                    let loc_u: Option<f64> = tx
                        .query_row(
                            "SELECT updated_at FROM bookmarks WHERE url = ?1",
                            params![u],
                            |r| r.get(0),
                        )
                        .optional()?;
                    if let Some(lu) = loc_u {
                        if dt >= lu {
                            tx.execute("DELETE FROM bookmarks WHERE url = ?1", params![u])?;
                            bm_changed += 1;
                        }
                    }
                    tx.execute(
                        "INSERT OR REPLACE INTO sync_bookmark_tombstones (url, deleted_at)
                         VALUES (?1, MAX(?2, COALESCE((SELECT deleted_at FROM sync_bookmark_tombstones WHERE url = ?1), 0.0)))",
                        params![u, dt],
                    )?;
                }
                for bm in bookmarks {
                    let u = str_field(bm, "url", "");
                    if u.is_empty() {
                        continue;
                    }
                    let inc_u = bm.get("updated_at").and_then(Value::as_f64).unwrap_or(0.0);
                    if local_bm_tombs.get(&u).copied().unwrap_or(0.0) >= inc_u {
                        continue;
                    }
                    let loc_u: Option<f64> = tx
                        .query_row(
                            "SELECT updated_at FROM bookmarks WHERE url = ?1",
                            params![u],
                            |r| r.get(0),
                        )
                        .optional()?;
                    if loc_u.map(|lu| inc_u > lu + 1e-6).unwrap_or(true) {
                        let ttl = str_field(bm, "title", "");
                        let fld = str_field(bm, "folder", "");
                        let tags = str_field(bm, "tags", "");
                        let notes = str_field(bm, "notes", "");
                        let cat = bm.get("created_at").and_then(Value::as_f64).unwrap_or(inc_u);
                        tx.execute(
                            "INSERT OR REPLACE INTO bookmarks (url, title, folder, tags, notes, created_at, updated_at)
                             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                            params![u, ttl, fld, tags, notes, cat, inc_u],
                        )?;
                        tx.execute(
                            "DELETE FROM sync_bookmark_tombstones WHERE url = ?1",
                            params![u],
                        )?;
                        bm_changed += 1;
                    }
                }

                // 4. Site Overrides + Tombstones + Portable Global Prefs
                let mut sp_changed = 0usize;
                let mut local_sp_tombs: HashMap<String, f64> = HashMap::new();
                {
                    let mut stmt =
                        tx.prepare("SELECT origin, deleted_at FROM sync_site_pref_tombstones")?;
                    for r in stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, f64>(1)?)))? {
                        let (o, dt) = r?;
                        local_sp_tombs.insert(o, dt);
                    }
                }
                for st in sp_tombs {
                    let o = str_field(st, "origin", "");
                    let dt = st.get("deleted_at").and_then(Value::as_f64).unwrap_or(0.0);
                    if o.is_empty() || dt <= 0.0 {
                        continue;
                    }
                    local_sp_tombs.insert(o.clone(), local_sp_tombs.get(&o).copied().unwrap_or(0.0).max(dt));
                    let loc_u: Option<f64> = tx
                        .query_row(
                            "SELECT updated_at FROM site_prefs WHERE origin = ?1",
                            params![o],
                            |r| r.get(0),
                        )
                        .optional()?;
                    if loc_u.is_some_and(|lu| dt >= lu) {
                        tx.execute("DELETE FROM site_prefs WHERE origin = ?1", params![o])?;
                        sp_changed += 1;
                    }
                    tx.execute(
                        "INSERT OR REPLACE INTO sync_site_pref_tombstones (origin, deleted_at)
                         VALUES (?1, ?2)",
                        params![o, local_sp_tombs[&o]],
                    )?;
                }
                for sp in site_prefs {
                    let orig = str_field(sp, "origin", "");
                    if orig.is_empty() {
                        continue;
                    }
                    let inc_u = sp.get("updated_at").and_then(Value::as_f64).unwrap_or(0.0);
                    if local_sp_tombs.get(&orig).copied().unwrap_or(0.0) >= inc_u {
                        continue;
                    }
                    if let Some(parts) = crate::vault::cookie_http::extract_url_parts(&orig) {
                        let root = registrable_root_domain(&parts.host);
                        if forgotten_map.get(&root).copied().unwrap_or(0.0) >= inc_u {
                            continue;
                        }
                    }
                    let loc_u: Option<f64> = tx
                        .query_row(
                            "SELECT updated_at FROM site_prefs WHERE origin = ?1",
                            params![orig],
                            |r| r.get(0),
                        )
                        .optional()?;
                    if loc_u.map(|lu| inc_u > lu + 1e-6).unwrap_or(true) {
                        let zoom = sp.get("zoom").and_then(Value::as_f64);
                        let pjson = serde_json::to_string(
                            sp.get("prefs").unwrap_or(&json!({})),
                        )
                        .unwrap_or_else(|_| "{}".to_string());
                        tx.execute(
                            "INSERT OR REPLACE INTO site_prefs (origin, zoom, prefs_json, updated_at)
                             VALUES (?1, ?2, ?3, ?4)",
                            params![orig, zoom, pjson, inc_u],
                        )?;
                        tx.execute(
                            "DELETE FROM sync_site_pref_tombstones WHERE origin = ?1",
                            params![orig],
                        )?;
                        sp_changed += 1;
                    }
                }

                if let Some(gp) = payload.get("global_prefs").filter(|v| v.is_object()) {
                    let inc_ts = gp.get("updated_at").and_then(Value::as_f64).unwrap_or(0.0);
                    let loc_ts: f64 = tx
                        .query_row(
                            "SELECT value FROM meta WHERE key = 'global_prefs_updated_at'",
                            [],
                            |r| r.get::<_, String>(0),
                        )
                        .optional()?
                        .and_then(|s| s.parse::<f64>().ok())
                        .unwrap_or(0.0);
                    if inc_ts > loc_ts + 1e-6 {
                        if let Some(Value::Object(inc_vals)) = gp.get("values") {
                            let cur_raw: String = tx
                                .query_row(
                                    "SELECT value FROM meta WHERE key = 'global_prefs'",
                                    [],
                                    |r| r.get(0),
                                )
                                .optional()?
                                .unwrap_or_else(|| "{}".to_string());
                            let mut cur_obj = match serde_json::from_str::<Value>(&cur_raw) {
                                Ok(Value::Object(m)) => m,
                                _ => serde_json::Map::new(),
                            };
                            for (k, v) in inc_vals {
                                if PORTABLE_GLOBAL_PREF_KEYS.contains(&k.as_str()) {
                                    cur_obj.insert(k.clone(), v.clone());
                                }
                            }
                            tx.execute(
                                "INSERT OR REPLACE INTO meta (key, value) VALUES ('global_prefs', ?1)",
                                params![serde_json::to_string(&Value::Object(cur_obj)).unwrap_or_else(|_| "{}".into())],
                            )?;
                            tx.execute(
                                "INSERT OR REPLACE INTO meta (key, value) VALUES ('global_prefs_updated_at', ?1)",
                                params![inc_ts.to_string()],
                            )?;
                            sp_changed += 1;
                        }
                    }
                }

                // 5. History (Idempotent Per-Device Counter Vector Merge)
                let mut hist_changed = 0usize;
                if cfg.sync_history {
                    for h in hist_items {
                        let u = str_field(h, "url", "");
                        if u.is_empty() || is_ephemeral_or_non_roaming_url(&u) {
                            continue;
                        }
                        let inc_lv = h.get("last_visited").and_then(Value::as_f64).unwrap_or(0.0);
                        if let Some(parts) = crate::vault::cookie_http::extract_url_parts(&u) {
                            let root = registrable_root_domain(&parts.host);
                            if forgotten_map.get(&root).copied().unwrap_or(0.0) >= inc_lv {
                                continue;
                            }
                        }
                        let inc_vecs: BTreeMap<String, [i64; 2]> = h
                            .get("vectors")
                            .cloned()
                            .and_then(|v| serde_json::from_value(v).ok())
                            .unwrap_or_default();
                        if inc_vecs.is_empty() {
                            continue;
                        }

                        let loc_row: Option<(String, i64, i64, f64, String)> = tx
                            .query_row(
                                "SELECT h.title, h.visit_count, h.typed_count, h.last_visited,
                                        COALESCE(v.vector_json, '{}')
                                 FROM history h
                                 LEFT JOIN sync_history_vectors v ON v.url = h.url
                                 WHERE h.url = ?1",
                                params![u],
                                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
                            )
                            .optional()?;

                        let mut merged_vec: BTreeMap<String, [i64; 2]> = loc_row
                            .as_ref()
                            .and_then(|(_, _, _, _, vr)| serde_json::from_str(vr).ok())
                            .unwrap_or_default();

                        if let Some((_, lvc, ltc, _, _)) = &loc_row {
                            let other_sum: (i64, i64) = merged_vec
                                .iter()
                                .filter(|(k, _)| k.as_str() != my_dev_id.as_str())
                                .fold((0, 0), |acc, (_, p)| (acc.0 + p[0], acc.1 + p[1]));
                            let my_cur = merged_vec.get(&my_dev_id).copied().unwrap_or([0, 0]);
                            merged_vec.insert(
                                my_dev_id.clone(),
                                [my_cur[0].max(*lvc - other_sum.0), my_cur[1].max(*ltc - other_sum.1)],
                            );
                        }

                        let mut vec_updated = loc_row.is_none();
                        for (d, pair) in inc_vecs {
                            let cur = merged_vec.get(&d).copied().unwrap_or([0, 0]);
                            let nxt = [cur[0].max(pair[0]), cur[1].max(pair[1])];
                            if nxt != cur || !merged_vec.contains_key(&d) {
                                merged_vec.insert(d, nxt);
                                vec_updated = true;
                            }
                        }

                        let total_vc: i64 = merged_vec.values().map(|p| p[0]).sum::<i64>().max(1);
                        let total_tc: i64 = merged_vec.values().map(|p| p[1]).sum::<i64>().max(0);
                        let inc_title = str_field(h, "title", "");
                        let (final_title, final_lv) = match &loc_row {
                            Some((lt, _, _, llv, _)) => {
                                let t = if inc_lv >= *llv && !inc_title.is_empty() {
                                    inc_title
                                } else if !lt.is_empty() {
                                    lt.clone()
                                } else {
                                    inc_title
                                };
                                (t, llv.max(inc_lv))
                            }
                            None => (inc_title, inc_lv),
                        };

                        if vec_updated
                            || loc_row
                                .as_ref()
                                .is_some_and(|(_, lvc, _, llv, _)| *lvc != total_vc || final_lv > *llv)
                        {
                            tx.execute(
                                "INSERT OR REPLACE INTO history (url, title, visit_count, typed_count, last_visited)
                                 VALUES (?1, ?2, ?3, ?4, ?5)",
                                params![u, final_title, total_vc, total_tc, final_lv],
                            )?;
                            tx.execute(
                                "INSERT OR REPLACE INTO sync_history_vectors (url, vector_json)
                                 VALUES (?1, ?2)",
                                params![u, serde_json::to_string(&merged_vec).unwrap_or_else(|_| "{}".into())],
                            )?;
                            hist_changed += 1;
                        }
                    }
                }

                // 6. Peer Device Open Tabs & Send-Tab Inbox
                let clean_peer_tabs: Vec<Value> = peer_open_tabs
                    .as_array()
                    .map(|arr| {
                        arr.iter()
                            .filter(|t| {
                                let prof = str_field(t, "profile", "default");
                                let u = str_field(t, "url", "");
                                !prof.starts_with("remote-") && !is_ephemeral_or_non_roaming_url(&u)
                            })
                            .cloned()
                            .collect()
                    })
                    .unwrap_or_default();

                tx.execute(
                    "INSERT OR REPLACE INTO sync_peer_devices
                     (device_id, device_name, platform, last_seq, last_seen_at, open_tabs_json)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    params![
                        peer_dev_id,
                        peer_name,
                        peer_plat,
                        hdr.seq as i64,
                        peer_exported_at,
                        serde_json::to_string(&clean_peer_tabs).unwrap_or_else(|_| "[]".into()),
                    ],
                )?;

                let mut inbox_received = 0usize;
                for item in peer_inbox {
                    let id = str_field(item, "item_id", "");
                    let u = str_field(item, "url", "");
                    if id.is_empty() || u.is_empty() || is_ephemeral_or_non_roaming_url(&u) {
                        continue;
                    }
                    let tgt = str_field(item, "target_device", "*");
                    let from_d = str_field(item, "from_device", &peer_name);
                    let ttl = str_field(item, "title", "");
                    let cat = item.get("created_at").and_then(Value::as_f64).unwrap_or(peer_exported_at);
                    let inc_consumed = item.get("consumed_at").and_then(Value::as_f64).unwrap_or(0.0);

                    let loc_consumed: Option<f64> = tx
                        .query_row(
                            "SELECT consumed_at FROM sync_tab_inbox WHERE item_id = ?1",
                            params![id],
                            |r| r.get(0),
                        )
                        .optional()?;
                    let final_consumed = loc_consumed.unwrap_or(0.0).max(inc_consumed);
                    if loc_consumed.is_none() && final_consumed <= 0.0 {
                        if tgt == "*" || tgt == my_dev_id || (!cfg.device_name.is_empty() && tgt == cfg.device_name) {
                            inbox_received += 1;
                        }
                    }
                    tx.execute(
                        "INSERT OR REPLACE INTO sync_tab_inbox
                         (item_id, target_device, from_device, url, title, created_at, consumed_at)
                         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                        params![id, tgt, from_d, u, ttl, cat, final_consumed],
                    )?;
                }

                tx.commit()?;
                Ok(json!({
                    "peer_device_id": peer_dev_id,
                    "peer_device_name": peer_name,
                    "seq": hdr.seq,
                    "credentials_merged": creds_changed,
                    "bookmarks_merged": bm_changed,
                    "site_prefs_merged": sp_changed,
                    "history_merged": hist_changed,
                    "forgets_applied": forgets_applied,
                    "inbox_tabs_received": inbox_received,
                }))
            })
            .map_err(|e| e.to_string())?;

        // 7. UserScripts / UserStyles on disk
        let mut us_merged = 0usize;
        if cfg.sync_userscripts {
            if let Some(us_arr) = payload.get("userscripts").and_then(Value::as_array) {
                let us_dir = userscripts_dir
                    .map(Path::to_path_buf)
                    .unwrap_or_else(|| self.default_userscripts_dir());
                for item in us_arr {
                    let raw_name = str_field(item, "name", "");
                    // Strict path-traversal sanitization: bare basename ending in `.user.js`/`.user.css` only!
                    if raw_name.contains('/')
                        || raw_name.contains('\\')
                        || raw_name.contains("..")
                        || !(raw_name.ends_with(".user.js") || raw_name.ends_with(".user.css"))
                    {
                        continue;
                    }
                    let content = str_field(item, "content", "");
                    if content.len() > MAX_USERSCRIPT_BYTES {
                        continue;
                    }
                    let inc_u = item.get("updated_at").and_then(Value::as_f64).unwrap_or(0.0);
                    let dst = us_dir.join(&raw_name);
                    let local_mtime = fs::metadata(&dst)
                        .ok()
                        .and_then(|m| m.modified().ok())
                        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                        .map(|d| d.as_secs_f64())
                        .unwrap_or(0.0);
                    if inc_u > local_mtime + 0.5 {
                        let _ = fs::create_dir_all(&us_dir);
                        if fs::write(&dst, content.as_bytes()).is_ok() {
                            us_merged += 1;
                        }
                    }
                }
            }
        }

        // 8. Opt-in Whitelisted Cookie Vault (`"default"` session only, NEVER `remote:*`)
        let mut ck_merged = 0usize;
        if !cfg.cookie_domains.is_empty() {
            if let Some(cks) = payload
                .get("cookie_vault")
                .and_then(|cv| cv.get("cookies"))
                .and_then(Value::as_array)
            {
                let allowed: Vec<Value> = cks
                    .iter()
                    .filter(|ck| {
                        let dom = str_field(ck, "domain", "");
                        cfg.cookie_domains
                            .iter()
                            .any(|flt| !flt.trim().is_empty() && domains_overlap(&dom, flt))
                    })
                    .cloned()
                    .collect();
                if !allowed.is_empty() {
                    if let Ok(res) = self.db.commit_cookies_json("default", &allowed, None, false) {
                        ck_merged = res.changed;
                    }
                }
            }
        }

        let mut out = summary;
        if let Some(obj) = out.as_object_mut() {
            obj.insert("userscripts_merged".into(), json!(us_merged));
            obj.insert("cookies_merged".into(), json!(ck_merged));
        }
        Ok(out)
    }

    // -----------------------------------------------------------------------
    // Full Pull-Merge-Push Roundtrip Across All 5 Transports
    // -----------------------------------------------------------------------

    pub async fn sync_now(
        &self,
        mesh_gateways: Option<Vec<Arc<ManagedRemoteGateway>>>,
        userscripts_dir: Option<&Path>,
    ) -> Result<Value, String> {
        let cfg = self
            .load_config()?
            .ok_or_else(|| "尚未配置跨设备同步 (请先运行 sync.setup 或 sync.join)".to_string())?;
        if !cfg.enabled {
            return Err("跨设备同步当前已暂停 (enabled=false)".to_string());
        }
        let key = self
            .vault
            .ensure_key(false)?
            .ok_or_else(|| "密码库已锁定或未初始化".to_string())?;
        let my_dev_id = self.vault.device_id()?;
        let acct_hex = key.account_id_hex();

        let result = self
            .execute_transport_roundtrip(&key, &cfg, &my_dev_id, &acct_hex, mesh_gateways, userscripts_dir)
            .await;

        let now = now_sec();
        match &result {
            Ok(_) => {
                let _ = self.db.with_conn(|conn| {
                    conn.execute(
                        "INSERT OR REPLACE INTO meta (key, value) VALUES ('sync_last_at', ?1)",
                        params![now.to_string()],
                    )?;
                    conn.execute(
                        "INSERT OR REPLACE INTO meta (key, value) VALUES ('sync_last_error', '')",
                        [],
                    )?;
                    Ok(())
                });
            }
            Err(err) => {
                let _ = self.db.with_conn(|conn| {
                    conn.execute(
                        "INSERT OR REPLACE INTO meta (key, value) VALUES ('sync_last_error', ?1)",
                        params![err],
                    )?;
                    Ok(())
                });
            }
        }
        result
    }

    async fn execute_transport_roundtrip(
        &self,
        key: &MasterKey,
        cfg: &SyncConfig,
        my_dev_id: &str,
        acct_hex: &str,
        mesh_gateways: Option<Vec<Arc<ManagedRemoteGateway>>>,
        userscripts_dir: Option<&Path>,
    ) -> Result<Value, String> {
        // 1. Pull peer encrypted bundles first
        let peer_blobs: Vec<(String, Vec<u8>)> = match cfg.backend.as_str() {
            "folder" => {
                let _g = self.sync_lock.lock().unwrap();
                folder_pull_peers(&cfg.target, my_dev_id)?
            }
            "git" => {
                let _g = self.sync_lock.lock().unwrap();
                let git_dir = self.db.store_dir().join("sync-git-repo");
                git_prepare_and_pull(&git_dir, &cfg.target, &cfg.git_branch, my_dev_id)?
            }
            "webdav" => webdav_pull_peers(cfg, my_dev_id)?,
            "s3" => s3_pull_peers(cfg, my_dev_id)?,
            "mesh" => mesh_pull_peers(&cfg.target, acct_hex, my_dev_id, mesh_gateways.as_deref()).await?,
            other => return Err(format!("不支持的同步后端类型: {other}")),
        };

        // 2. Decrypt & merge every newer peer bundle
        let mut peer_summaries = Vec::new();
        for (name, raw) in peer_blobs {
            if let Ok(hdr) = BundleHeader::parse(&raw) {
                if hdr.account_id != key.account_id() {
                    return Err(format!(
                        "远端同步包 `{name}` 的账号指纹与当前 Sync Key 不一致"
                    ));
                }
            }
            let (hdr, payload) = unpack_encrypted_bundle(key, &raw)?;
            let merged = self.merge_peer_bundle(key, cfg, &hdr, &payload, userscripts_dir)?;
            peer_summaries.push(merged);
        }

        // 3. Collect merged local state, encrypt, and push our own `devices/<my_dev_id>.egfxsync`
        let seq = self.next_local_sync_seq()?;
        let local_payload = self.collect_local_bundle_payload(key, cfg, userscripts_dir)?;
        let my_bundle = pack_encrypted_bundle(key, my_dev_id, seq, &local_payload)?;

        match cfg.backend.as_str() {
            "folder" => {
                let _g = self.sync_lock.lock().unwrap();
                folder_push_self(&cfg.target, acct_hex, my_dev_id, &my_bundle)?;
            }
            "git" => {
                let _g = self.sync_lock.lock().unwrap();
                let git_dir = self.db.store_dir().join("sync-git-repo");
                git_push_self(&git_dir, &cfg.target, &cfg.git_branch, acct_hex, my_dev_id, &my_bundle)?;
            }
            "webdav" => webdav_push_self(cfg, acct_hex, my_dev_id, &my_bundle)?,
            "s3" => s3_push_self(cfg, acct_hex, my_dev_id, &my_bundle)?,
            "mesh" => {
                mesh_push_self(
                    &cfg.target,
                    acct_hex,
                    my_dev_id,
                    &my_bundle,
                    mesh_gateways.as_deref(),
                )
                .await?;
            }
            _ => unreachable!(),
        }

        let arrived_tabs = self.consume_inbox_tabs().unwrap_or_default();

        Ok(json!({
            "ok": true,
            "backend": cfg.backend,
            "account_id": acct_hex,
            "device_id": my_dev_id,
            "pushed_seq": seq,
            "pushed_bytes": my_bundle.len(),
            "peers_processed": peer_summaries,
            "arrived_inbox_tabs": arrived_tabs,
        }))
    }
}

// ---------------------------------------------------------------------------
// Transport 1: Local Synced Folder (Syncthing / iCloud / Dropbox / 坚果云)
// ---------------------------------------------------------------------------

fn write_manifest_if_needed(root: &Path, acct_hex: &str) -> Result<(), String> {
    let mf = root.join("manifest.json");
    if mf.is_file() {
        if let Ok(raw) = fs::read_to_string(&mf) {
            if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                let existing = str_field(&v, "account_id", "");
                if !existing.is_empty() && existing != acct_hex {
                    return Err(format!(
                        "目标同步目录属于另一个 Sync Key (指纹 {existing} != {acct_hex})"
                    ));
                }
                return Ok(());
            }
        }
    }
    let body = serde_json::to_vec_pretty(&json!({
        "format": "egfx-browser-sync",
        "version": 1,
        "account_id": acct_hex,
    }))
    .map_err(|e| e.to_string())?;
    fs::write(&mf, body).map_err(|e| e.to_string())
}

fn folder_pull_peers(target_dir: &str, my_dev_id: &str) -> Result<Vec<(String, Vec<u8>)>, String> {
    let root = expand_tilde(target_dir);
    let dev_dir = root.join("devices");
    if !dev_dir.is_dir() {
        return Ok(Vec::new());
    }
    let my_fname = format!("{my_dev_id}.egfxsync");
    let mut out = Vec::new();
    for ent in fs::read_dir(&dev_dir).map_err(|e| e.to_string())?.flatten() {
        let fname = ent.file_name().to_string_lossy().into_owned();
        if !fname.ends_with(".egfxsync") || fname == my_fname {
            continue;
        }
        if let Ok(bytes) = fs::read(ent.path()) {
            out.push((fname, bytes));
        }
    }
    Ok(out)
}

fn folder_push_self(
    target_dir: &str,
    acct_hex: &str,
    my_dev_id: &str,
    bundle: &[u8],
) -> Result<(), String> {
    let root = expand_tilde(target_dir);
    let dev_dir = root.join("devices");
    fs::create_dir_all(&dev_dir).map_err(|e| format!("创建同步目录失败: {e}"))?;
    write_manifest_if_needed(&root, acct_hex)?;
    let dst = dev_dir.join(format!("{my_dev_id}.egfxsync"));
    let tmp = dev_dir.join(format!(".{my_dev_id}.egfxsync.tmp"));
    {
        let mut f = fs::File::create(&tmp).map_err(|e| e.to_string())?;
        f.write_all(bundle).map_err(|e| e.to_string())?;
        f.sync_all().map_err(|e| e.to_string())?;
    }
    fs::rename(&tmp, &dst).map_err(|e| e.to_string())
}

// ---------------------------------------------------------------------------
// Transport 2: Hermetic Git Repository (Zero-Conflict Per-Device Files)
// ---------------------------------------------------------------------------

fn run_hermetic_git(cwd: &Path, args: &[&str], write_op: bool) -> Result<String, String> {
    let mut cmd = Command::new("git");
    cmd.current_dir(cwd)
        .arg("--no-pager")
        .args(["-c", "color.ui=false"])
        .args(args)
        .env("GIT_TERMINAL_PROMPT", "0");
    if !write_op {
        cmd.env("GIT_OPTIONAL_LOCKS", "0");
    }
    let out = cmd.output().map_err(|e| format!("执行 git 失败: {e}"))?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).into_owned())
    } else {
        Err(format!(
            "git {:?} 失败: {}",
            args,
            String::from_utf8_lossy(&out.stderr).trim()
        ))
    }
}

fn git_prepare_and_pull(
    local_clone: &Path,
    remote_url: &str,
    branch: &str,
    my_dev_id: &str,
) -> Result<Vec<(String, Vec<u8>)>, String> {
    let br = if branch.trim().is_empty() {
        "main"
    } else {
        branch.trim()
    };
    if !local_clone.join(".git").exists() {
        fs::create_dir_all(local_clone).map_err(|e| e.to_string())?;
        run_hermetic_git(local_clone, &["init", "-b", br], true)
            .or_else(|_| {
                run_hermetic_git(local_clone, &["init"], true)?;
                run_hermetic_git(local_clone, &["checkout", "-B", br], true)
            })?;
        let _ = run_hermetic_git(local_clone, &["config", "user.name", "egfx-browser-sync"], true);
        let _ = run_hermetic_git(
            local_clone,
            &["config", "user.email", "sync@egfx-browser.local"],
            true,
        );
        run_hermetic_git(local_clone, &["remote", "add", "origin", remote_url], true)?;
    } else {
        let _ = run_hermetic_git(
            local_clone,
            &["remote", "set-url", "origin", remote_url],
            true,
        );
    }

    // Fetch remote branch if it already exists on origin
    if run_hermetic_git(local_clone, &["fetch", "origin", br], true).is_ok() {
        let has_head = run_hermetic_git(local_clone, &["rev-parse", "--verify", "HEAD"], false).is_ok();
        if has_head {
            let _ = run_hermetic_git(
                local_clone,
                &["rebase", &format!("origin/{br}")],
                true,
            );
        } else {
            let _ = run_hermetic_git(
                local_clone,
                &["checkout", "-B", br, &format!("origin/{br}")],
                true,
            );
        }
    }

    folder_pull_peers(&local_clone.to_string_lossy(), my_dev_id)
}

fn git_push_self(
    local_clone: &Path,
    _remote_url: &str,
    branch: &str,
    acct_hex: &str,
    my_dev_id: &str,
    bundle: &[u8],
) -> Result<(), String> {
    let br = if branch.trim().is_empty() {
        "main"
    } else {
        branch.trim()
    };
    folder_push_self(&local_clone.to_string_lossy(), acct_hex, my_dev_id, bundle)?;
    let rel_dev = format!("devices/{my_dev_id}.egfxsync");
    run_hermetic_git(local_clone, &["add", "manifest.json", &rel_dev], true)?;
    let st = run_hermetic_git(local_clone, &["status", "--porcelain"], false)?;
    if !st.trim().is_empty() {
        run_hermetic_git(
            local_clone,
            &["commit", "-m", &format!("sync({}): update bundle", &my_dev_id[..8])],
            true,
        )?;
    }
    if run_hermetic_git(local_clone, &["push", "-u", "origin", br], true).is_err() {
        let _ = run_hermetic_git(local_clone, &["pull", "--rebase", "origin", br], true);
        run_hermetic_git(local_clone, &["push", "-u", "origin", br], true)?;
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Transport 3: WebDAV (坚果云 / Nextcloud / OwnCloud / HTTP PUT+PROPFIND)
// ---------------------------------------------------------------------------

fn webdav_auth_header(cfg: &SyncConfig) -> Option<String> {
    if cfg.auth_user.is_empty() && cfg.auth_secret.is_empty() {
        return None;
    }
    let raw = format!("{}:{}", cfg.auth_user, cfg.auth_secret);
    Some(format!("Basic {}", base64_encode(raw.as_bytes())))
}

fn base64_encode(input: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity((input.len() + 2) / 3 * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(T[((n >> 18) & 63) as usize] as char);
        out.push(T[((n >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 {
            T[((n >> 6) & 63) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            T[(n & 63) as usize] as char
        } else {
            '='
        });
    }
    out
}

fn extract_egfxsync_filenames(body: &str) -> HashSet<String> {
    let mut names = HashSet::new();
    let mut rest = body;
    while let Some(pos) = rest.find(".egfxsync") {
        let end = pos + ".egfxsync".len();
        let prefix = &rest[..pos];
        let start = prefix
            .rfind(|c: char| !c.is_ascii_hexdigit())
            .map(|i| i + 1)
            .unwrap_or(0);
        let cand = &rest[start..end];
        if cand.len() == 32 + ".egfxsync".len() {
            names.insert(cand.to_ascii_lowercase());
        }
        rest = &rest[end..];
    }
    names
}

fn webdav_pull_peers(cfg: &SyncConfig, my_dev_id: &str) -> Result<Vec<(String, Vec<u8>)>, String> {
    let base = cfg.target.trim_end_matches('/');
    let dev_url = format!("{base}/devices/");
    let auth = webdav_auth_header(cfg);

    let mut req = ureq::request("PROPFIND", &dev_url).set("Depth", "1");
    if let Some(a) = &auth {
        req = req.set("Authorization", a);
    }
    let mut names = HashSet::new();
    match req.call() {
        Ok(resp) => {
            if let Ok(xml) = resp.into_string() {
                names.extend(extract_egfxsync_filenames(&xml));
            }
        }
        Err(ureq::Error::Status(404, _)) => return Ok(Vec::new()),
        Err(ureq::Error::Status(405, _)) => {
            // Plain HTTP fallback without PROPFIND: try GET on directory listing
            let mut greq = ureq::get(&dev_url);
            if let Some(a) = &auth {
                greq = greq.set("Authorization", a);
            }
            if let Ok(resp) = greq.call() {
                if let Ok(txt) = resp.into_string() {
                    names.extend(extract_egfxsync_filenames(&txt));
                }
            }
        }
        Err(e) => return Err(format!("WebDAV 列目录失败: {e}")),
    }

    let my_fname = format!("{my_dev_id}.egfxsync");
    let mut out = Vec::new();
    for fname in names {
        if fname == my_fname {
            continue;
        }
        let item_url = format!("{base}/devices/{fname}");
        let mut greq = ureq::get(&item_url);
        if let Some(a) = &auth {
            greq = greq.set("Authorization", a);
        }
        if let Ok(resp) = greq.call() {
            let mut bytes = Vec::new();
            if resp.into_reader().read_to_end(&mut bytes).is_ok() && !bytes.is_empty() {
                out.push((fname, bytes));
            }
        }
    }
    Ok(out)
}

fn webdav_push_self(
    cfg: &SyncConfig,
    acct_hex: &str,
    my_dev_id: &str,
    bundle: &[u8],
) -> Result<(), String> {
    let base = cfg.target.trim_end_matches('/');
    let auth = webdav_auth_header(cfg);

    for dir_url in [format!("{base}/"), format!("{base}/devices/")] {
        let mut mk = ureq::request("MKCOL", &dir_url);
        if let Some(a) = &auth {
            mk = mk.set("Authorization", a);
        }
        let _ = mk.call();
    }

    let mf_url = format!("{base}/manifest.json");
    let mf_body = serde_json::to_vec(&json!({
        "format": "egfx-browser-sync",
        "version": 1,
        "account_id": acct_hex,
    }))
    .unwrap_or_default();
    let mut mput = ureq::put(&mf_url).set("Content-Type", "application/json");
    if let Some(a) = &auth {
        mput = mput.set("Authorization", a);
    }
    let _ = mput.send_bytes(&mf_body);

    let item_url = format!("{base}/devices/{my_dev_id}.egfxsync");
    let mut put = ureq::put(&item_url).set("Content-Type", "application/octet-stream");
    if let Some(a) = &auth {
        put = put.set("Authorization", a);
    }
    put.send_bytes(bundle)
        .map(|_| ())
        .map_err(|e| format!("WebDAV 上传同步包失败: {e}"))
}

// ---------------------------------------------------------------------------
// Transport 4: S3 / Cloudflare R2 (Pure-Rust AWS Signature Version 4)
// ---------------------------------------------------------------------------

fn sha256_hex(data: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(data);
    hex_encode(&h.finalize())
}

fn hmac_sha256_bytes(key: &[u8], msg: &[u8]) -> [u8; 32] {
    type H256 = Hmac<Sha256>;
    let mut m = <H256 as DigestMac>::new_from_slice(key).expect("HMAC key");
    DigestMac::update(&mut m, msg);
    let raw = DigestMac::finalize(m).into_bytes();
    let mut out = [0u8; 32];
    out.copy_from_slice(&raw);
    out
}

fn format_amz_date(unix_sec: u64) -> (String, String) {
    // Civil UTC date conversion (Howard Hinnant's algorithm, zero external chrono crate)
    let days = (unix_sec / 86400) as i64;
    let sod = unix_sec % 86400;
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    let hh = sod / 3600;
    let mm = (sod % 3600) / 60;
    let ss = sod % 60;
    let date_short = format!("{year:04}{m:02}{d:02}");
    let amz_dt = format!("{date_short}T{hh:02}{mm:02}{ss:02}Z");
    (date_short, amz_dt)
}

fn s3_signed_request(
    method: &str,
    full_url: &str,
    query_canonical: &str,
    payload: &[u8],
    cfg: &SyncConfig,
) -> Result<ureq::Request, String> {
    let parts = crate::vault::cookie_http::extract_url_parts(full_url)
        .ok_or_else(|| format!("无效的 S3 URL: {full_url}"))?;
    let host_hdr = parts
        .origin
        .strip_prefix("https://")
        .or_else(|| parts.origin.strip_prefix("http://"))
        .unwrap_or(&parts.host);
    let path_only = full_url[parts.origin.len()..]
        .split('?')
        .next()
        .unwrap_or("/");
    let canon_uri = if path_only.is_empty() { "/" } else { path_only };

    let (date_short, amz_date) = format_amz_date(now_sec() as u64);
    let region = if cfg.s3_region.trim().is_empty() {
        "auto"
    } else {
        cfg.s3_region.trim()
    };
    let payload_hash = sha256_hex(payload);

    let canonical_headers =
        format!("host:{host_hdr}\nx-amz-content-sha256:{payload_hash}\nx-amz-date:{amz_date}\n");
    let signed_headers = "host;x-amz-content-sha256;x-amz-date";
    let canonical_req = format!(
        "{method}\n{canon_uri}\n{query_canonical}\n{canonical_headers}\n{signed_headers}\n{payload_hash}"
    );

    let scope = format!("{date_short}/{region}/s3/aws4_request");
    let string_to_sign = format!(
        "AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n{}",
        sha256_hex(canonical_req.as_bytes())
    );

    let k_date = hmac_sha256_bytes(
        format!("AWS4{}", cfg.auth_secret).as_bytes(),
        date_short.as_bytes(),
    );
    let k_region = hmac_sha256_bytes(&k_date, region.as_bytes());
    let k_service = hmac_sha256_bytes(&k_region, b"s3");
    let k_signing = hmac_sha256_bytes(&k_service, b"aws4_request");
    let signature = hex_encode(&hmac_sha256_bytes(&k_signing, string_to_sign.as_bytes()));

    let auth_val = format!(
        "AWS4-HMAC-SHA256 Credential={}/{scope}, SignedHeaders={signed_headers}, Signature={signature}",
        cfg.auth_user
    );

    let target_with_q = if query_canonical.is_empty() {
        format!("{}{canon_uri}", parts.origin)
    } else {
        format!("{}{canon_uri}?{query_canonical}", parts.origin)
    };

    Ok(ureq::request(method, &target_with_q)
        .set("Host", host_hdr)
        .set("x-amz-date", &amz_date)
        .set("x-amz-content-sha256", &payload_hash)
        .set("Authorization", &auth_val))
}

fn s3_pull_peers(cfg: &SyncConfig, my_dev_id: &str) -> Result<Vec<(String, Vec<u8>)>, String> {
    let base = cfg.target.trim_end_matches('/');
    let parts = crate::vault::cookie_http::extract_url_parts(base)
        .ok_or_else(|| format!("无效的 S3 URL: {base}"))?;
    let rel_prefix = base[parts.origin.len()..].trim_matches('/');
    // Split `<bucket>[/<optional_prefix>]` in path-style or virtual-hosted URLs
    let (bucket_url, key_prefix) = if let Some((bkt, sub)) = rel_prefix.split_once('/') {
        (format!("{}/{bkt}", parts.origin), format!("{sub}/devices/"))
    } else if !rel_prefix.is_empty() {
        (format!("{}/{rel_prefix}", parts.origin), "devices/".to_string())
    } else {
        (parts.origin.clone(), "devices/".to_string())
    };

    let encoded_prefix = key_prefix.replace('/', "%2F");
    let query = format!("list-type=2&prefix={encoded_prefix}");
    let req = s3_signed_request("GET", &format!("{bucket_url}/"), &query, b"", cfg)?;
    let xml = req
        .call()
        .map_err(|e| format!("S3 ListObjectsV2 失败: {e}"))?
        .into_string()
        .map_err(|e| e.to_string())?;

    let names = extract_egfxsync_filenames(&xml);
    let my_fname = format!("{my_dev_id}.egfxsync");
    let mut out = Vec::new();
    for fname in names {
        if fname == my_fname {
            continue;
        }
        let obj_url = format!("{base}/devices/{fname}");
        let greq = s3_signed_request("GET", &obj_url, "", b"", cfg)?;
        if let Ok(resp) = greq.call() {
            let mut bytes = Vec::new();
            if resp.into_reader().read_to_end(&mut bytes).is_ok() && !bytes.is_empty() {
                out.push((fname, bytes));
            }
        }
    }
    Ok(out)
}

fn s3_push_self(
    cfg: &SyncConfig,
    _acct_hex: &str,
    my_dev_id: &str,
    bundle: &[u8],
) -> Result<(), String> {
    let base = cfg.target.trim_end_matches('/');
    let obj_url = format!("{base}/devices/{my_dev_id}.egfxsync");
    let req = s3_signed_request("PUT", &obj_url, "", bundle, cfg)?
        .set("Content-Type", "application/octet-stream");
    req.send_bytes(bundle)
        .map(|_| ())
        .map_err(|e| format!("S3 PutObject 失败: {e}"))
}

// ---------------------------------------------------------------------------
// Transport 5: Blind Zero-Knowledge `egfx-meshd` Peer Relay
// ---------------------------------------------------------------------------

fn select_mesh_gateway(
    target_host: &str,
    gateways: Option<&[Arc<ManagedRemoteGateway>]>,
) -> Result<Arc<ManagedRemoteGateway>, String> {
    let gws = gateways.unwrap_or(&[]);
    if gws.is_empty() {
        return Err("当前未连接任何 egfx-meshd 远端节点，无法执行 mesh 同步".to_string());
    }
    let t = target_host.trim();
    if t.is_empty() || t == "auto" {
        return Ok(Arc::clone(&gws[0]));
    }
    for gw in gws {
        if gw.host.eq_ignore_ascii_case(t) || gw.slug.eq_ignore_ascii_case(t) {
            return Ok(Arc::clone(gw));
        }
    }
    Err(format!("未找到已连接的远端节点 `{t}`"))
}

async fn mesh_pull_peers(
    target_host: &str,
    acct_hex: &str,
    my_dev_id: &str,
    gateways: Option<&[Arc<ManagedRemoteGateway>]>,
) -> Result<Vec<(String, Vec<u8>)>, String> {
    let gw = select_mesh_gateway(target_host, gateways)?;
    let list_res = gw
        .remote_rpc(
            "sync.relay_list",
            json!({ "account_id": acct_hex }),
            8.0,
        )
        .await?;
    let devs = list_res
        .get("devices")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let mut out = Vec::new();
    for d in devs {
        let peer_id = d.as_str().unwrap_or("");
        if peer_id.is_empty() || peer_id == my_dev_id {
            continue;
        }
        let got = gw
            .remote_rpc(
                "sync.relay_get",
                json!({ "account_id": acct_hex, "device_id": peer_id }),
                12.0,
            )
            .await?;
        let hex_blob = str_field(&got, "bundle_hex", "");
        if !hex_blob.is_empty() {
            if let Ok(bytes) = hex_decode(&hex_blob) {
                out.push((format!("{peer_id}.egfxsync"), bytes));
            }
        }
    }
    Ok(out)
}

async fn mesh_push_self(
    target_host: &str,
    acct_hex: &str,
    my_dev_id: &str,
    bundle: &[u8],
    gateways: Option<&[Arc<ManagedRemoteGateway>]>,
) -> Result<(), String> {
    let gw = select_mesh_gateway(target_host, gateways)?;
    let _ = gw
        .remote_rpc(
            "sync.relay_put",
            json!({
                "account_id": acct_hex,
                "device_id": my_dev_id,
                "bundle_hex": hex_encode(bundle),
            }),
            15.0,
        )
        .await?;
    Ok(())
}

/// Handle blind ciphertext relay storage on a 24/7 `egfx-meshd` node.
/// The relay server stores opaque AEAD ciphertext under
/// `<store_dir>/sync-relay/<account_id>/<device_id>.egfxsync` and NEVER knows `K_master`.
pub fn handle_blind_relay_put(
    store_dir: &Path,
    account_id: &str,
    device_id: &str,
    bundle_hex: &str,
) -> Result<Value, String> {
    if account_id.len() != 32 || !account_id.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err("非法 account_id".to_string());
    }
    if device_id.len() != 32 || !device_id.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err("非法 device_id".to_string());
    }
    let bytes = hex_decode(bundle_hex)?;
    let hdr = BundleHeader::parse(&bytes)?;
    if hex_encode(&hdr.account_id) != account_id.to_ascii_lowercase()
        || hex_encode(&hdr.device_id) != device_id.to_ascii_lowercase()
    {
        return Err("同步包头指纹与请求参数不一致".to_string());
    }
    let dir = store_dir.join("sync-relay").join(account_id.to_ascii_lowercase());
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let dst = dir.join(format!("{}.egfxsync", device_id.to_ascii_lowercase()));
    let tmp = dir.join(format!(".{}.egfxsync.tmp", device_id.to_ascii_lowercase()));
    fs::write(&tmp, &bytes).map_err(|e| e.to_string())?;
    fs::rename(&tmp, &dst).map_err(|e| e.to_string())?;
    Ok(json!({ "ok": true, "bytes": bytes.len(), "seq": hdr.seq }))
}

pub fn handle_blind_relay_list(store_dir: &Path, account_id: &str) -> Result<Value, String> {
    if account_id.len() != 32 || !account_id.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err("非法 account_id".to_string());
    }
    let dir = store_dir.join("sync-relay").join(account_id.to_ascii_lowercase());
    let mut devs = Vec::new();
    if dir.is_dir() {
        for ent in fs::read_dir(&dir).map_err(|e| e.to_string())?.flatten() {
            let fname = ent.file_name().to_string_lossy().into_owned();
            if let Some(id) = fname.strip_suffix(".egfxsync") {
                if id.len() == 32 && id.chars().all(|c| c.is_ascii_hexdigit()) {
                    devs.push(id.to_string());
                }
            }
        }
    }
    Ok(json!({ "ok": true, "devices": devs }))
}

pub fn handle_blind_relay_get(
    store_dir: &Path,
    account_id: &str,
    device_id: &str,
) -> Result<Value, String> {
    if account_id.len() != 32 || !account_id.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err("非法 account_id".to_string());
    }
    if device_id.len() != 32 || !device_id.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err("非法 device_id".to_string());
    }
    let path = store_dir
        .join("sync-relay")
        .join(account_id.to_ascii_lowercase())
        .join(format!("{}.egfxsync", device_id.to_ascii_lowercase()));
    if !path.is_file() {
        return Err("未找到指定设备的同步包".to_string());
    }
    let bytes = fs::read(&path).map_err(|e| e.to_string())?;
    Ok(json!({ "ok": true, "bundle_hex": hex_encode(&bytes) }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn test_two_device_e2ee_sync_crdt_and_remote_session_isolation() {
        let tmp = std::env::temp_dir().join(format!("egfx-sync-test-{}", crate::vault::schema::gen_id("t")));
        let sync_folder = tmp.join("shared-cloud");
        let dir_a = tmp.join("macbook-a");
        let dir_b = tmp.join("win11-b");
        let _ = fs::create_dir_all(&sync_folder);

        std::env::set_var("EGFX_BROWSER_KEYRING_BACKEND", "file");

        let db_a = BrowserDb::open(&dir_a).unwrap();
        let vault_a = CredentialVault::new(db_a.clone());
        let eng_a = SyncEngine::new(db_a.clone(), Arc::clone(&vault_a));

        // 1. Device A creates Sync Key, saves password, bookmark, site_pref, history,
        //    personal tab, AND an isolated `remote:lightos` tab that MUST NOT leak!
        let sync_key = vault_a.export_sync_key_string().unwrap();
        vault_a
            .save_credential("https://emacs-china.org/login", "maple", "secret-123", None, None)
            .unwrap();
        let now = now_sec();
        db_a.with_conn(|conn| {
            conn.execute(
                "INSERT INTO bookmarks (url, title, folder, tags, notes, created_at, updated_at)
                 VALUES ('https://emacs-china.org', 'Emacs China', 'Community', 'emacs', '', ?1, ?1)",
                params![now],
            )?;
            conn.execute(
                "INSERT INTO site_prefs (origin, zoom, prefs_json, updated_at)
                 VALUES ('https://emacs-china.org', 1.25, '{\"dark-mode\":\"dark\"}', ?1)",
                params![now],
            )?;
            conn.execute(
                "INSERT INTO history (url, title, visit_count, typed_count, last_visited)
                 VALUES ('https://emacs-china.org/t/32244', 'egfx-browser thread', 3, 1, ?1)",
                params![now],
            )?;
            // Personal `"default"` tab
            conn.execute(
                "INSERT INTO session_tabs (tab_id, session_id, position, url, title, profile, pinned, updated_at)
                 VALUES ('tab_mac_1', 'default', 0, 'https://emacs-china.org/t/32244', 'Thread', 'default', 1, ?1)",
                params![now],
            )?;
            // Isolated `remote:lightos` tab (MUST NEVER leak into personal sync!)
            conn.execute(
                "INSERT INTO session_tabs (tab_id, session_id, position, url, title, profile, pinned, updated_at)
                 VALUES ('tab_rem_1', 'remote:lightos', 0, 'http://localhost:3000/admin', 'Internal', 'remote-lightos', 0, ?1)",
                params![now],
            )?;
            Ok(())
        })
        .unwrap();

        let cfg_a = SyncConfig {
            enabled: true,
            backend: "folder".to_string(),
            target: sync_folder.to_string_lossy().into_owned(),
            device_name: "MacBook-Pro".to_string(),
            ..SyncConfig::default()
        };
        eng_a.save_config(&cfg_a).unwrap();
        eng_a.sync_now(None, None).await.unwrap();

        // 2. Device B joins using the same Sync Key + adds its own local bookmark first!
        let db_b = BrowserDb::open(&dir_b).unwrap();
        let vault_b = CredentialVault::new(db_b.clone());
        let eng_b = SyncEngine::new(db_b.clone(), Arc::clone(&vault_b));
        vault_b
            .save_credential("https://github.com/login", "maple-gh", "gh-pre-sync", None, None)
            .unwrap();
        vault_b.unlock(Some(&sync_key)).unwrap();

        let cfg_b = SyncConfig {
            enabled: true,
            backend: "folder".to_string(),
            target: sync_folder.to_string_lossy().into_owned(),
            device_name: "Windows-R9000P".to_string(),
            ..SyncConfig::default()
        };
        eng_b.save_config(&cfg_b).unwrap();
        eng_b.queue_send_tab("MacBook-Pro", "https://rust-lang.org", "Rust").unwrap();
        eng_b.sync_now(None, None).await.unwrap();

        // Verify Device B received Device A's password, bookmark, site_pref, history, and peer tab,
        // kept its own pre-existing GitHub password, and NEVER received `remote:lightos`!
        let b_creds = vault_b.list_credentials(None).unwrap();
        assert_eq!(b_creds.len(), 2);
        let ec_matches = vault_b.match_for_url("https://emacs-china.org/login", false).unwrap();
        assert_eq!(ec_matches.len(), 1);
        let rev = vault_b
            .reveal_secret(&ec_matches[0].cred_id, Some("https://emacs-china.org"), None, false)
            .unwrap();
        assert_eq!(rev["password"], "secret-123");

        let st_b = eng_b.status().unwrap();
        let peers_b = st_b["peer_devices"].as_array().unwrap();
        assert_eq!(peers_b.len(), 1);
        assert_eq!(peers_b[0]["device_name"], "MacBook-Pro");
        let peer_tabs = peers_b[0]["open_tabs"].as_array().unwrap();
        assert_eq!(peer_tabs.len(), 1);
        assert_eq!(peer_tabs[0]["url"], "https://emacs-china.org/t/32244");

        // 3. Device B deletes Bookmark & runs sync; Device A syncs -> Bookmark deleted via tombstone,
        //    Device A receives Send-Tab-To-Device `https://rust-lang.org`, AND history visit_count stays 3 (idempotent)!
        db_b.with_conn(|conn| {
            conn.execute("DELETE FROM bookmarks WHERE url = 'https://emacs-china.org'", [])?;
            Ok(())
        })
        .unwrap();
        eng_b.sync_now(None, None).await.unwrap();
        let res_a2 = eng_a.sync_now(None, None).await.unwrap();
        assert_eq!(res_a2["arrived_inbox_tabs"].as_array().unwrap().len(), 1);
        assert_eq!(res_a2["arrived_inbox_tabs"][0]["url"], "https://rust-lang.org");

        db_a.with_conn(|conn| {
            let bm_cnt: i64 = conn.query_row("SELECT COUNT(*) FROM bookmarks", [], |r| r.get(0))?;
            assert_eq!(bm_cnt, 0, "Bookmark deletion tombstone must propagate to Device A");
            let vc: i64 = conn.query_row(
                "SELECT visit_count FROM history WHERE url = 'https://emacs-china.org/t/32244'",
                [],
                |r| r.get(0),
            )?;
            assert_eq!(vc, 3, "History visit_count must stay strictly idempotent across sync loops");
            Ok(())
        })
        .unwrap();

        let _ = fs::remove_dir_all(&tmp);
    }
}
