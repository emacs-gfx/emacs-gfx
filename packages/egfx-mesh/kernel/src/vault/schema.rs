//! SQLite WAL persistence (`browser.sqlite`) unifying Schema v4 session/tab/lease
//! tables (shared with Emacs `egfx-browser-store.el`) with Schema v5 L0 `OriginVault`
//! tables (`vault_cookies`, `vault_tombstones`, `vault_storage`).

use crate::vault::cookie_http::{
    build_storage_hydration_js, domains_overlap, extract_url_parts, filter_cookies_for_url,
    normalize_cookie_domain_key, parse_set_cookie_headers, synthesize_cookie_header, CookieKey,
    VaultCookie, SESSION_STORAGE_KEY_PREFIX,
};
use rand::RngCore;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

pub const STORE_SCHEMA_VERSION: &str = "4";
pub const KERNEL_SCHEMA_VERSION: &str = "5";

pub fn now_sec() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

pub fn gen_id(prefix: &str) -> String {
    let mut bytes = [0u8; 8];
    rand::thread_rng().fill_bytes(&mut bytes);
    let mut hex = String::with_capacity(prefix.len() + 1 + 16);
    hex.push_str(prefix);
    hex.push('_');
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

pub fn generate_token() -> String {
    let mut bytes = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut bytes);
    let mut hex = String::with_capacity(64);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

pub fn clean_canonicalize(p: &Path) -> std::io::Result<PathBuf> {
    let canon = fs::canonicalize(p)?;
    #[cfg(windows)]
    {
        if let Some(s) = canon.to_str() {
            if let Some(unc) = s.strip_prefix(r"\\?\UNC\") {
                return Ok(PathBuf::from(format!(r"\\{unc}")));
            }
            if let Some(stripped) = s.strip_prefix(r"\\?\") {
                return Ok(PathBuf::from(stripped));
            }
        }
    }
    Ok(canon)
}

pub fn pid_alive(pid: i64) -> bool {
    if pid <= 0 {
        return false;
    }
    #[cfg(unix)]
    {
        let rc = unsafe { libc::kill(pid as libc::pid_t, 0) };
        if rc == 0 {
            return true;
        }
        let err = std::io::Error::last_os_error().raw_os_error().unwrap_or(0);
        err == libc::EPERM
    }
    #[cfg(windows)]
    {
        #[link(name = "kernel32")]
        extern "system" {
            fn OpenProcess(desired_access: u32, inherit_handle: i32, process_id: u32) -> isize;
            fn GetExitCodeProcess(process: isize, exit_code: *mut u32) -> i32;
            fn CloseHandle(object: isize) -> i32;
        }
        const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
        const STILL_ACTIVE: u32 = 259;
        unsafe {
            let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid as u32);
            if h == 0 {
                return false;
            }
            let mut code: u32 = 0;
            let ok = GetExitCodeProcess(h, &mut code);
            CloseHandle(h);
            ok != 0 && code == STILL_ACTIVE
        }
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = pid;
        true
    }
}

pub fn local_hostname() -> String {
    #[cfg(unix)]
    {
        let mut buf = [0u8; 256];
        let rc = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len()) };
        if rc == 0 {
            let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
            if let Ok(s) = std::str::from_utf8(&buf[..end]) {
                if !s.trim().is_empty() {
                    return s.trim().to_string();
                }
            }
        }
    }
    std::env::var("HOSTNAME")
        .or_else(|_| std::env::var("COMPUTERNAME"))
        .unwrap_or_else(|_| "localhost".to_string())
}

/// Complete location-transparent identity bundle checked out for a target URL.
#[derive(Debug, Clone)]
pub struct OriginBundle {
    pub session_id: String,
    pub url: String,
    pub origin: Option<String>,
    pub cookies: Vec<VaultCookie>,
    pub cookie_header: Option<String>,
    pub storage_kv: BTreeMap<String, String>,
    pub document_start_js: Option<String>,
    pub vault_seq: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultCommitSummary {
    pub vault_seq: i64,
    pub changed: usize,
    pub total: usize,
}

#[derive(Debug, Clone, Default)]
pub struct TabUpdateFields {
    pub url: Option<String>,
    pub title: Option<String>,
    pub profile: Option<String>,
    pub pinned: Option<bool>,
    pub zoom: Option<f64>,
    pub scroll_x: Option<i64>,
    pub scroll_y: Option<i64>,
    pub scroll_ratio: Option<f64>,
    pub muted: Option<bool>,
    pub host_mode: Option<String>,
    pub owner_client: Option<String>,
    pub act_state: Option<String>,
    pub act_kind: Option<String>,
    pub act_msg: Option<String>,
    pub need_human: Option<bool>,
    pub history_json: Option<String>,
    pub drafts_json: Option<String>,
    pub media_time: Option<f64>,
    pub anchor_json: Option<String>,
    pub active: Option<bool>,
}

/// Thread-safe SQLite WAL database backing L0 OriginVault, L1 WebProcess sessions,
/// and L3 Memory/Watch/Syscall persistence.
#[derive(Clone)]
pub struct BrowserDb {
    inner: Arc<Mutex<DbInner>>,
}

struct DbInner {
    store_dir: PathBuf,
    db_path: PathBuf,
    conn: Connection,
}

impl BrowserDb {
    pub fn open(store_dir: impl AsRef<Path>) -> rusqlite::Result<Self> {
        let dir = store_dir.as_ref().to_path_buf();
        let _ = fs::create_dir_all(&dir);
        let db_path = dir.join("browser.sqlite");
        let conn = Connection::open(&db_path)?;
        init_connection_schema(&conn)?;
        Ok(Self {
            inner: Arc::new(Mutex::new(DbInner {
                store_dir: dir,
                db_path,
                conn,
            })),
        })
    }

    pub fn open_in_memory() -> rusqlite::Result<Self> {
        let conn = Connection::open_in_memory()?;
        init_connection_schema(&conn)?;
        Ok(Self {
            inner: Arc::new(Mutex::new(DbInner {
                store_dir: PathBuf::from(":memory:"),
                db_path: PathBuf::from(":memory:"),
                conn,
            })),
        })
    }

    pub fn store_dir(&self) -> PathBuf {
        self.inner.lock().unwrap().store_dir.clone()
    }

    pub fn db_path(&self) -> PathBuf {
        self.inner.lock().unwrap().db_path.clone()
    }

    pub fn switch_dir(&self, new_dir: impl AsRef<Path>) -> rusqlite::Result<()> {
        let target = new_dir.as_ref().to_path_buf();
        let mut guard = self.inner.lock().unwrap();
        if guard.store_dir == target {
            return Ok(());
        }
        let _ = fs::create_dir_all(&target);
        let db_path = target.join("browser.sqlite");
        let conn = Connection::open(&db_path)?;
        init_connection_schema(&conn)?;
        guard.store_dir = target;
        guard.db_path = db_path;
        guard.conn = conn;
        Ok(())
    }

    /// Execute an arbitrary closure with exclusive access to the SQLite WAL connection
    /// (used by upper layers L2/L3 to run transactional FTS5 / watcher / syscall SQL).
    pub fn with_conn<T, F>(&self, f: F) -> rusqlite::Result<T>
    where
        F: FnOnce(&mut Connection) -> rusqlite::Result<T>,
    {
        let mut guard = self.inner.lock().unwrap();
        f(&mut guard.conn)
    }

    /// Verify bundled SQLite compile capabilities (FTS5 + trigram CJK tokenizer).
    pub fn verify_fts5_trigram_capable(&self) -> rusqlite::Result<bool> {
        self.with_conn(|conn| {
            conn.execute_batch(
                "CREATE VIRTUAL TABLE IF NOT EXISTS temp._egfx_fts_probe USING fts5(body, tokenize='trigram');
                 DROP TABLE temp._egfx_fts_probe;",
            )?;
            Ok(true)
        })
    }

    // -----------------------------------------------------------------------
    // L0 OriginVault: Monotonic Sequence & Legacy Migration
    // -----------------------------------------------------------------------

    pub fn current_vault_seq(&self) -> rusqlite::Result<i64> {
        self.with_conn(|conn| read_vault_seq(conn))
    }

    /// One-time zero-loss import of legacy `<runtime_dir>/cookies-*.json` and `storage-*.json`.
    pub fn import_legacy_runtime_vaults(&self, runtime_dir: &Path) -> rusqlite::Result<usize> {
        let Ok(entries) = fs::read_dir(runtime_dir) else {
            return Ok(0);
        };
        let mut imported = 0usize;
        for entry in entries.flatten() {
            let path = entry.path();
            let Some(fname) = path.file_name().and_then(|s| s.to_str()) else {
                continue;
            };
            if let Some(sid) = fname
                .strip_prefix("cookies-")
                .and_then(|s| s.strip_suffix(".json"))
            {
                let already_key = format!("legacy_imported_cookies:{sid}");
                let done: Option<String> = self.with_conn(|c| {
                    c.query_row(
                        "SELECT value FROM meta WHERE key = ?1",
                        params![already_key],
                        |r| r.get(0),
                    )
                    .optional()
                })?;
                if done.is_some() {
                    continue;
                }
                if let Ok(raw) = fs::read_to_string(&path) {
                    if let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(&raw) {
                        let summary = self.commit_cookies_json(sid, &arr, None, false)?;
                        imported += summary.changed;
                    }
                }
                self.with_conn(|c| {
                    c.execute(
                        "INSERT OR REPLACE INTO meta (key, value) VALUES (?1, '1')",
                        params![already_key],
                    )?;
                    Ok(())
                })?;
            } else if let Some(sid) = fname
                .strip_prefix("storage-")
                .and_then(|s| s.strip_suffix(".json"))
            {
                let already_key = format!("legacy_imported_storage:{sid}");
                let done: Option<String> = self.with_conn(|c| {
                    c.query_row(
                        "SELECT value FROM meta WHERE key = ?1",
                        params![already_key],
                        |r| r.get(0),
                    )
                    .optional()
                })?;
                if done.is_some() {
                    continue;
                }
                if let Ok(raw) = fs::read_to_string(&path) {
                    if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&raw) {
                        let val = Value::Object(map);
                        let summary = self.commit_storage_json(sid, &val, false, false)?;
                        imported += summary.changed;
                    }
                }
                self.with_conn(|c| {
                    c.execute(
                        "INSERT OR REPLACE INTO meta (key, value) VALUES (?1, '1')",
                        params![already_key],
                    )?;
                    Ok(())
                })?;
            }
        }
        Ok(imported)
    }

    // -----------------------------------------------------------------------
    // L0 OriginVault: Cookies, Tombstones, Web Storage & Unified Checkout
    // -----------------------------------------------------------------------

    pub fn load_cookies(&self, session_id: &str) -> rusqlite::Result<Vec<VaultCookie>> {
        let sid = normalize_session_id(session_id);
        let now = now_sec();
        self.with_conn(|conn| {
            // Prune naturally expired persistent cookies into tombstones.
            conn.execute(
                "DELETE FROM vault_cookies WHERE session_id = ?1 AND is_session = 0 AND expires > 0.0 AND expires <= ?2",
                params![sid, now],
            )?;
            let mut stmt = conn.prepare(
                "SELECT name, value, domain, path, expires, secure, http_only, same_site, is_session, updated_at, vault_seq
                 FROM vault_cookies
                 WHERE session_id = ?1
                 ORDER BY updated_at ASC",
            )?;
            let rows = stmt.query_map(params![sid], |r| {
                Ok(VaultCookie {
                    name: r.get(0)?,
                    value: r.get(1)?,
                    domain: r.get(2)?,
                    path: r.get(3)?,
                    expires: r.get(4)?,
                    secure: r.get::<_, i64>(5)? != 0,
                    http_only: r.get::<_, i64>(6)? != 0,
                    same_site: r.get(7)?,
                    session: r.get::<_, i64>(8)? != 0,
                    updated_at: r.get(9)?,
                    vault_seq: r.get(10)?,
                })
            })?;
            let mut out = Vec::new();
            for row in rows {
                let ck = row?;
                if !ck.is_expired(now) {
                    out.push(ck);
                }
            }
            Ok(out)
        })
    }

    pub fn load_cookies_json(&self, session_id: &str) -> rusqlite::Result<Vec<Value>> {
        Ok(self
            .load_cookies(session_id)?
            .into_iter()
            .map(|c| c.to_json_value())
            .collect())
    }

    /// Commit an incoming cookie snapshot/delta into `OriginVault`.
    ///
    /// - Rejects mutations when `ephemeral` is true (incognito isolation wall).
    /// - When `active_domains` is provided, replaces cookies matching those domains
    ///   (recording tombstones for cookies removed on that active domain so stale peers
    ///   cannot resurrect logged-out credentials).
    /// - Respects existing tombstones if an incoming cookie has an older `updated_at`
    ///   than `deleted_at`.
    pub fn commit_cookies_json(
        &self,
        session_id: &str,
        incoming: &[Value],
        active_domains: Option<&[String]>,
        ephemeral: bool,
    ) -> rusqlite::Result<VaultCommitSummary> {
        let sid = normalize_session_id(session_id);
        if ephemeral {
            let seq = self.current_vault_seq()?;
            let total = self.load_cookies(&sid)?.len();
            return Ok(VaultCommitSummary {
                vault_seq: seq,
                changed: 0,
                total,
            });
        }
        let now = now_sec();
        let norm_domains: Vec<String> = active_domains
            .unwrap_or(&[])
            .iter()
            .map(|d| normalize_cookie_domain_key(d))
            .filter(|d| !d.is_empty())
            .collect();

        let mut parsed_upserts = Vec::new();
        let mut explicit_deletes = Vec::new();
        for item in incoming {
            if let Some(ck) = VaultCookie::from_json_value(item, "", now) {
                if ck.is_expired(now) {
                    explicit_deletes.push(ck.key());
                } else {
                    parsed_upserts.push(ck);
                }
            }
        }

        self.with_conn(|conn| {
            let tx = conn.transaction()?;
            let mut seq = read_vault_seq(&tx)?;
            let mut changed = 0usize;

            let incoming_keys: std::collections::HashSet<CookieKey> =
                parsed_upserts.iter().map(|c| c.key()).collect();

            if !norm_domains.is_empty() {
                let existing: Vec<(String, String, String, String)> = {
                    let mut st = tx.prepare(
                        "SELECT domain_key, domain, path, name FROM vault_cookies WHERE session_id = ?1",
                    )?;
                    let mapped = st.query_map(params![sid], |r| {
                        Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
                    })?;
                    mapped.collect::<rusqlite::Result<Vec<_>>>()?
                };
                for (dom_key, raw_dom, path, name) in existing {
                    if norm_domains.iter().any(|d| domains_overlap(&raw_dom, d)) {
                        let ck_key = CookieKey {
                            domain: dom_key.clone(),
                            path: path.clone(),
                            name: name.clone(),
                        };
                        if !incoming_keys.contains(&ck_key) {
                            seq += 1;
                            tx.execute(
                                "DELETE FROM vault_cookies WHERE session_id = ?1 AND domain_key = ?2 AND path = ?3 AND name = ?4",
                                params![sid, dom_key, path, name],
                            )?;
                            tx.execute(
                                "INSERT OR REPLACE INTO vault_tombstones (session_id, domain_key, path, name, deleted_at, vault_seq)
                                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                                params![sid, dom_key, path, name, now, seq],
                            )?;
                            changed += 1;
                        }
                    }
                }
            }

            for del in explicit_deletes {
                seq += 1;
                let removed = tx.execute(
                    "DELETE FROM vault_cookies WHERE session_id = ?1 AND domain_key = ?2 AND path = ?3 AND name = ?4",
                    params![sid, del.domain, del.path, del.name],
                )?;
                tx.execute(
                    "INSERT OR REPLACE INTO vault_tombstones (session_id, domain_key, path, name, deleted_at, vault_seq)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    params![sid, del.domain, del.path, del.name, now, seq],
                )?;
                if removed > 0 {
                    changed += 1;
                }
            }

            for ck in parsed_upserts {
                let k = ck.key();
                // Tombstone check: drop stale resurrection if incoming has explicit older timestamp.
                let tomb_ts: Option<f64> = tx
                    .query_row(
                        "SELECT deleted_at FROM vault_tombstones
                         WHERE session_id = ?1 AND domain_key = ?2 AND path = ?3 AND name = ?4",
                        params![sid, k.domain, k.path, k.name],
                        |r| r.get(0),
                    )
                    .optional()?;
                if let Some(del_at) = tomb_ts {
                    if ck.updated_at + 0.001 < del_at {
                        continue;
                    }
                    tx.execute(
                        "DELETE FROM vault_tombstones
                         WHERE session_id = ?1 AND domain_key = ?2 AND path = ?3 AND name = ?4",
                        params![sid, k.domain, k.path, k.name],
                    )?;
                }

                // Check whether value/attributes actually changed before bumping `vault_seq`.
                let prev: Option<(String, f64, i64, i64, String, i64)> = tx
                    .query_row(
                        "SELECT value, expires, secure, http_only, same_site, is_session
                         FROM vault_cookies
                         WHERE session_id = ?1 AND domain_key = ?2 AND path = ?3 AND name = ?4",
                        params![sid, k.domain, k.path, k.name],
                        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?)),
                    )
                    .optional()?;

                let is_same = prev.as_ref().is_some_and(|p| {
                    p.0 == ck.value
                        && (p.1 - ck.expires).abs() < 1.0
                        && (p.2 != 0) == ck.secure
                        && (p.3 != 0) == ck.http_only
                        && p.4 == ck.same_site
                        && (p.5 != 0) == ck.session
                });

                if !is_same {
                    seq += 1;
                    changed += 1;
                    tx.execute(
                        "INSERT OR REPLACE INTO vault_cookies
                         (session_id, domain_key, domain, path, name, value, expires, secure, http_only, same_site, is_session, updated_at, vault_seq)
                         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)",
                        params![
                            sid,
                            k.domain,
                            ck.domain,
                            k.path,
                            k.name,
                            ck.value,
                            ck.expires,
                            if ck.secure { 1 } else { 0 },
                            if ck.http_only { 1 } else { 0 },
                            ck.same_site,
                            if ck.session { 1 } else { 0 },
                            ck.updated_at.max(now),
                            seq,
                        ],
                    )?;
                }
            }

            // Cap per-session cookie count to 1000 most recent entries.
            tx.execute(
                "DELETE FROM vault_cookies
                 WHERE session_id = ?1
                   AND rowid NOT IN (
                     SELECT rowid FROM vault_cookies WHERE session_id = ?1 ORDER BY updated_at DESC LIMIT 1000
                   )",
                params![sid],
            )?;

            write_vault_seq(&tx, seq)?;
            let total: i64 = tx.query_row(
                "SELECT COUNT(*) FROM vault_cookies WHERE session_id = ?1",
                params![sid],
                |r| r.get(0),
            )?;
            tx.commit()?;
            Ok(VaultCommitSummary {
                vault_seq: seq,
                changed,
                total: total as usize,
            })
        })
    }

    /// Ingest HTTP `Set-Cookie` headers received by the fast-HTTP executor or remote downloader
    /// directly back into `OriginVault`.
    pub fn commit_http_set_cookies(
        &self,
        session_id: &str,
        request_url: &str,
        set_cookie_headers: &[String],
    ) -> rusqlite::Result<VaultCommitSummary> {
        let now = now_sec();
        let (upserts, deletes) = parse_set_cookie_headers(set_cookie_headers, request_url, now);
        let mut payloads: Vec<Value> = upserts.into_iter().map(|c| c.to_json_value()).collect();
        for del in deletes {
            payloads.push(json!({
                "name": del.name,
                "value": "",
                "domain": del.domain,
                "path": del.path,
                "expires": 1.0,
                "session": false,
            }));
        }
        if payloads.is_empty() {
            let seq = self.current_vault_seq()?;
            let total = self.load_cookies(session_id)?.len();
            return Ok(VaultCommitSummary {
                vault_seq: seq,
                changed: 0,
                total,
            });
        }
        self.commit_cookies_json(session_id, &payloads, None, false)
    }

    pub fn load_storage(
        &self,
        session_id: &str,
    ) -> rusqlite::Result<BTreeMap<String, BTreeMap<String, String>>> {
        let sid = normalize_session_id(session_id);
        self.with_conn(|conn| {
            let mut stmt = conn.prepare(
                "SELECT origin, key, value FROM vault_storage
                 WHERE session_id = ?1
                 ORDER BY updated_at ASC",
            )?;
            let rows = stmt.query_map(params![sid], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                ))
            })?;
            let mut map: BTreeMap<String, BTreeMap<String, String>> = BTreeMap::new();
            for row in rows {
                let (orig, k, v) = row?;
                map.entry(orig).or_default().insert(k, v);
            }
            Ok(map)
        })
    }

    pub fn load_storage_json(&self, session_id: &str) -> rusqlite::Result<Value> {
        let map = self.load_storage(session_id)?;
        Ok(serde_json::to_value(map).unwrap_or_else(|_| json!({})))
    }

    /// Commit `localStorage` + `sessionStorage` (`__egfx_ss__:*`) origin map into `OriginVault`.
    pub fn commit_storage_json(
        &self,
        session_id: &str,
        incoming_origins: &Value,
        allow_empty: bool,
        ephemeral: bool,
    ) -> rusqlite::Result<VaultCommitSummary> {
        let sid = normalize_session_id(session_id);
        if ephemeral {
            let seq = self.current_vault_seq()?;
            let total = self.load_storage(&sid)?.len();
            return Ok(VaultCommitSummary {
                vault_seq: seq,
                changed: 0,
                total,
            });
        }
        let Some(origins_obj) = incoming_origins.as_object() else {
            let seq = self.current_vault_seq()?;
            let total = self.load_storage(&sid)?.len();
            return Ok(VaultCommitSummary {
                vault_seq: seq,
                changed: 0,
                total,
            });
        };

        let now = now_sec();
        self.with_conn(|conn| {
            let tx = conn.transaction()?;
            let mut seq = read_vault_seq(&tx)?;
            let mut changed = 0usize;

            for (raw_orig, raw_kv) in origins_obj {
                let orig = raw_orig.trim().trim_end_matches('/').to_string();
                if !orig.starts_with("http://") && !orig.starts_with("https://") {
                    continue;
                }
                let Some(kv_obj) = raw_kv.as_object() else {
                    continue;
                };

                let mut clean: BTreeMap<String, String> = BTreeMap::new();
                for (k, v) in kv_obj.iter().take(128) {
                    if let Some(vs) = v.as_str() {
                        if vs.len() <= 32768 {
                            clean.insert(k.clone(), vs.to_string());
                        }
                    }
                }

                if clean.is_empty() {
                    if allow_empty {
                        let deleted = tx.execute(
                            "DELETE FROM vault_storage WHERE session_id = ?1 AND origin = ?2",
                            params![sid, orig],
                        )?;
                        if deleted > 0 {
                            seq += 1;
                            changed += deleted;
                        }
                    }
                    continue;
                }

                // Preserve existing `__egfx_ss__:*` sessionStorage entries when `!allow_empty`
                // and caller only exported `localStorage`.
                let prev_entries: Vec<(String, String)> = {
                    let mut st = tx.prepare(
                        "SELECT key, value FROM vault_storage WHERE session_id = ?1 AND origin = ?2",
                    )?;
                    let rows = st.query_map(params![sid, orig], |r| Ok((r.get(0)?, r.get(1)?)))?;
                    rows.collect::<rusqlite::Result<Vec<_>>>()?
                };
                if !allow_empty {
                    for (pk, pv) in &prev_entries {
                        if pk.starts_with(SESSION_STORAGE_KEY_PREFIX)
                            && !pk.starts_with("__egfx_ss__:__egfx_")
                            && !clean.contains_key(pk)
                            && clean.len() < 128
                        {
                            clean.insert(pk.clone(), pv.clone());
                        }
                    }
                }

                let prev_map: BTreeMap<String, String> = prev_entries.into_iter().collect();
                if prev_map != clean {
                    seq += 1;
                    changed += 1;
                    tx.execute(
                        "DELETE FROM vault_storage WHERE session_id = ?1 AND origin = ?2",
                        params![sid, orig],
                    )?;
                    for (k, v) in clean {
                        tx.execute(
                            "INSERT INTO vault_storage (session_id, origin, key, value, updated_at, vault_seq)
                             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                            params![sid, orig, k, v, now, seq],
                        )?;
                    }
                }
            }

            write_vault_seq(&tx, seq)?;
            let total_origins: i64 = tx.query_row(
                "SELECT COUNT(DISTINCT origin) FROM vault_storage WHERE session_id = ?1",
                params![sid],
                |r| r.get(0),
            )?;
            tx.commit()?;
            Ok(VaultCommitSummary {
                vault_seq: seq,
                changed,
                total: total_origins as usize,
            })
        })
    }

    /// Checkout the complete live identity state (`HttpOnly` cookies, HTTP `Cookie:` header,
    /// `localStorage` + `sessionStorage` map, and `document-start` hydration JS) for `url`.
    pub fn checkout_origin(&self, session_id: &str, url: &str) -> rusqlite::Result<OriginBundle> {
        let sid = normalize_session_id(session_id);
        let now = now_sec();
        let all_cookies = self.load_cookies(&sid)?;
        let storage_map = self.load_storage(&sid)?;
        let seq = self.current_vault_seq()?;

        let parts = extract_url_parts(url);
        let cookies = filter_cookies_for_url(&all_cookies, url, now);
        let cookie_header = synthesize_cookie_header(&all_cookies, url, now);
        let origin = parts.map(|p| p.origin);
        let storage_kv = origin
            .as_ref()
            .and_then(|o| storage_map.get(o))
            .cloned()
            .unwrap_or_default();
        let document_start_js = build_storage_hydration_js(&storage_map, url);

        Ok(OriginBundle {
            session_id: sid,
            url: url.to_string(),
            origin,
            cookies,
            cookie_header,
            storage_kv,
            document_start_js,
            vault_seq: seq,
        })
    }

    // -----------------------------------------------------------------------
    // Schema v4 Session / Tab / Checkpoint / Lease Store (100% Elisp Parity)
    // -----------------------------------------------------------------------

    pub fn reset_orphaned_worker_tabs(&self) -> rusqlite::Result<usize> {
        self.with_conn(|conn| {
            let sids: Vec<String> = {
                let mut st = conn.prepare(
                    "SELECT DISTINCT session_id FROM session_tabs
                     WHERE owner_client = 'worker' OR host_mode != 'embedded'",
                )?;
                let rows = st.query_map([], |r| r.get(0))?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };
            if sids.is_empty() {
                return Ok(0);
            }
            let now = now_sec();
            let tx = conn.transaction()?;
            let count = tx.execute(
                "UPDATE session_tabs SET host_mode = 'embedded', owner_client = '', updated_at = ?1
                 WHERE owner_client = 'worker' OR host_mode != 'embedded'",
                params![now],
            )?;
            for sid in &sids {
                mirror_v3_session(&tx, sid)?;
            }
            tx.commit()?;
            Ok(count)
        })
    }

    pub fn ensure_session(
        &self,
        session_id: &str,
        label: Option<&str>,
        scope: Option<&str>,
        project_root: &str,
        parent_id: &str,
    ) -> rusqlite::Result<Value> {
        let sid = normalize_session_id(session_id);
        self.with_conn(|conn| ensure_session_conn(conn, &sid, label, scope, project_root, parent_id))
    }

    pub fn list_sessions(&self) -> rusqlite::Result<Vec<Value>> {
        self.with_conn(|conn| {
            let _ = ensure_session_conn(conn, "default", None, None, "", "")?;
            let mut st = conn.prepare(
                "SELECT s.session_id, s.label, s.scope, s.project_root, s.active_tab_id, s.parent_id,
                        s.created_at, s.updated_at,
                        (SELECT COUNT(*) FROM session_tabs t WHERE t.session_id = s.session_id) AS tab_count,
                        (SELECT COUNT(*) FROM session_tabs t WHERE t.session_id = s.session_id AND t.need_human = 1) AS blocked_count
                 FROM workspace_sessions s
                 ORDER BY CASE WHEN s.session_id = 'default' THEN 0 ELSE 1 END, s.updated_at DESC",
            )?;
            let rows = st.query_map([], |r| {
                Ok(json!({
                    "session_id": r.get::<_, String>(0)?,
                    "label": r.get::<_, String>(1)?,
                    "scope": r.get::<_, String>(2)?,
                    "project_root": r.get::<_, String>(3)?,
                    "active_tab_id": r.get::<_, String>(4)?,
                    "parent_id": r.get::<_, String>(5)?,
                    "created_at": r.get::<_, f64>(6)?,
                    "updated_at": r.get::<_, f64>(7)?,
                    "tab_count": r.get::<_, i64>(8)?,
                    "blocked_count": r.get::<_, i64>(9)?,
                }))
            })?;
            rows.collect()
        })
    }

    pub fn get_session(&self, session_id: &str) -> rusqlite::Result<Value> {
        let sid = normalize_session_id(session_id);
        self.with_conn(|conn| get_session_conn(conn, &sid))
    }

    pub fn list_tabs(&self, session_id: Option<&str>) -> rusqlite::Result<Vec<Value>> {
        if let Some(sid) = session_id {
            let sess = self.get_session(sid)?;
            return Ok(sess
                .get("tabs")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default());
        }
        self.with_conn(|conn| {
            let mut act_map = std::collections::HashMap::new();
            {
                let mut st =
                    conn.prepare("SELECT session_id, active_tab_id FROM workspace_sessions")?;
                let rows = st.query_map([], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
                })?;
                for row in rows {
                    let (k, v) = row?;
                    act_map.insert(k, v);
                }
            }
            let mut st = conn.prepare(
                "SELECT tab_id, session_id, position, url, title, profile, pinned, zoom,
                        scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                        act_state, act_kind, act_msg, need_human, updated_at
                 FROM session_tabs ORDER BY session_id ASC, position ASC",
            )?;
            let raw_rows: Vec<RawTabRow> = st
                .query_map([], RawTabRow::from_sql)?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            let mut out = Vec::with_capacity(raw_rows.len());
            for r in raw_rows {
                let act = act_map
                    .get(&r.session_id)
                    .map(|s| s.as_str())
                    .unwrap_or("");
                out.push(hydrate_tab_row(conn, r, act)?);
            }
            Ok(out)
        })
    }

    pub fn get_tab(&self, tab_id: &str) -> rusqlite::Result<Option<Value>> {
        self.with_conn(|conn| get_tab_conn(conn, tab_id))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn open_or_append_tab(
        &self,
        session_id: &str,
        url: &str,
        tab_id: Option<&str>,
        title: &str,
        profile: &str,
        pinned: bool,
        active: bool,
        host_mode: &str,
        owner_client: &str,
    ) -> rusqlite::Result<Value> {
        let sid = normalize_session_id(session_id);
        let tid = tab_id
            .filter(|s| !s.trim().is_empty())
            .map(|s| s.to_string())
            .unwrap_or_else(|| gen_id("tab"));
        let prof = if profile.trim().is_empty() {
            "default"
        } else {
            profile.trim()
        };
        let hmode = if host_mode.trim().is_empty() {
            "embedded"
        } else {
            host_mode.trim()
        };

        self.with_conn(|conn| {
            let meta = ensure_session_conn(conn, &sid, None, None, "", "")?;
            let cur_active = meta
                .get("active_tab_id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let now = now_sec();
            let tx = conn.transaction()?;
            let max_pos: i64 = tx.query_row(
                "SELECT COALESCE(MAX(position), -1) FROM session_tabs WHERE session_id = ?1",
                params![sid],
                |r| r.get(0),
            )?;
            let pos = max_pos + 1;
            tx.execute(
                "INSERT OR REPLACE INTO session_tabs
                   (tab_id, session_id, position, url, title, profile, pinned, zoom,
                    scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                    act_state, act_kind, act_msg, need_human, updated_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1.0, 0, 0, 0.0, 0, ?8, ?9, 'idle', '', '', 0, ?10)",
                params![
                    tid,
                    sid,
                    pos,
                    url,
                    title,
                    prof,
                    if pinned { 1 } else { 0 },
                    hmode,
                    owner_client,
                    now,
                ],
            )?;
            if active || cur_active.is_empty() {
                tx.execute(
                    "UPDATE workspace_sessions SET active_tab_id = ?1, updated_at = ?2 WHERE session_id = ?3",
                    params![tid, now, sid],
                )?;
            } else {
                tx.execute(
                    "UPDATE workspace_sessions SET updated_at = ?1 WHERE session_id = ?2",
                    params![now, sid],
                )?;
            }
            mirror_v3_session(&tx, &sid)?;
            tx.commit()?;
            Ok(get_tab_conn(conn, &tid)?.unwrap_or_else(|| json!({"tab_id": tid, "session_id": sid, "url": url})))
        })
    }

    pub fn update_tab(&self, tab_id: &str, f: &TabUpdateFields) -> rusqlite::Result<Option<Value>> {
        self.with_conn(|conn| {
            let Some(cur) = get_tab_conn(conn, tab_id)? else {
                return Ok(None);
            };
            let sid = cur
                .get("session_id")
                .and_then(|v| v.as_str())
                .unwrap_or("default")
                .to_string();
            let now = now_sec();
            let tx = conn.transaction()?;

            let url = f
                .url
                .clone()
                .unwrap_or_else(|| str_field(&cur, "url", ""));
            let title = f
                .title
                .clone()
                .unwrap_or_else(|| str_field(&cur, "title", ""));
            let profile = f
                .profile
                .clone()
                .unwrap_or_else(|| str_field(&cur, "profile", "default"));
            let pinned = f.pinned.unwrap_or_else(|| bool_field(&cur, "pinned"));
            let zoom = f.zoom.unwrap_or_else(|| f64_field(&cur, "zoom", 1.0));
            let scroll_x = f.scroll_x.unwrap_or_else(|| i64_field(&cur, "scroll_x", 0));
            let scroll_y = f.scroll_y.unwrap_or_else(|| i64_field(&cur, "scroll_y", 0));
            let scroll_ratio = f
                .scroll_ratio
                .unwrap_or_else(|| f64_field(&cur, "scroll_ratio", 0.0));
            let muted = f.muted.unwrap_or_else(|| bool_field(&cur, "muted"));
            let host_mode = f
                .host_mode
                .clone()
                .unwrap_or_else(|| str_field(&cur, "host_mode", "embedded"));
            let owner_client = f
                .owner_client
                .clone()
                .unwrap_or_else(|| str_field(&cur, "owner_client", ""));
            let act_state = f
                .act_state
                .clone()
                .unwrap_or_else(|| str_field(&cur, "act_state", "idle"));
            let act_kind = f
                .act_kind
                .clone()
                .unwrap_or_else(|| str_field(&cur, "act_kind", ""));
            let act_msg = f
                .act_msg
                .clone()
                .unwrap_or_else(|| str_field(&cur, "act_msg", ""));
            let need_human = f
                .need_human
                .unwrap_or_else(|| bool_field(&cur, "need_human"));

            tx.execute(
                "UPDATE session_tabs
                 SET url = ?1, title = ?2, profile = ?3, pinned = ?4, zoom = ?5,
                     scroll_x = ?6, scroll_y = ?7, scroll_ratio = ?8, muted = ?9,
                     host_mode = ?10, owner_client = ?11, act_state = ?12, act_kind = ?13,
                     act_msg = ?14, need_human = ?15, updated_at = ?16
                 WHERE tab_id = ?17",
                params![
                    url,
                    title,
                    profile,
                    if pinned { 1 } else { 0 },
                    zoom,
                    scroll_x,
                    scroll_y,
                    scroll_ratio,
                    if muted { 1 } else { 0 },
                    host_mode,
                    owner_client,
                    act_state,
                    act_kind,
                    act_msg,
                    if need_human { 1 } else { 0 },
                    now,
                    tab_id,
                ],
            )?;

            if f.history_json.is_some()
                || f.drafts_json.is_some()
                || f.media_time.is_some()
                || f.anchor_json.is_some()
            {
                let h_json = f
                    .history_json
                    .clone()
                    .unwrap_or_else(|| str_field(&cur, "history_json", "[]"));
                let d_json = f
                    .drafts_json
                    .clone()
                    .unwrap_or_else(|| str_field(&cur, "drafts_json", "{}"));
                let m_time = f
                    .media_time
                    .unwrap_or_else(|| f64_field(&cur, "media_time", 0.0));
                let a_json = f
                    .anchor_json
                    .clone()
                    .unwrap_or_else(|| str_field(&cur, "anchor_json", "{}"));
                tx.execute(
                    "INSERT OR REPLACE INTO tab_checkpoints
                       (tab_id, history_json, drafts_json, media_time, anchor_json, updated_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    params![tab_id, h_json, d_json, m_time, a_json, now],
                )?;
            }

            if f.active == Some(true) {
                tx.execute(
                    "UPDATE workspace_sessions SET active_tab_id = ?1, updated_at = ?2 WHERE session_id = ?3",
                    params![tab_id, now, sid],
                )?;
            }
            mirror_v3_session(&tx, &sid)?;
            tx.commit()?;
            get_tab_conn(conn, tab_id)
        })
    }

    pub fn close_tab(&self, tab_id: &str) -> rusqlite::Result<Option<Value>> {
        self.with_conn(|conn| {
            let Some(cur) = get_tab_conn(conn, tab_id)? else {
                return Ok(None);
            };
            let sid = str_field(&cur, "session_id", "default");
            let now = now_sec();
            let tx = conn.transaction()?;
            tx.execute("DELETE FROM session_tabs WHERE tab_id = ?1", params![tab_id])?;
            tx.execute(
                "DELETE FROM tab_checkpoints WHERE tab_id = ?1",
                params![tab_id],
            )?;
            let rem: Vec<String> = {
                let mut st = tx.prepare(
                    "SELECT tab_id FROM session_tabs WHERE session_id = ?1 ORDER BY position ASC",
                )?;
                let rows = st.query_map(params![sid], |r| r.get(0))?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };
            for (idx, rtid) in rem.iter().enumerate() {
                tx.execute(
                    "UPDATE session_tabs SET position = ?1 WHERE tab_id = ?2",
                    params![idx as i64, rtid],
                )?;
            }
            let new_act = rem.last().cloned().unwrap_or_default();
            tx.execute(
                "UPDATE workspace_sessions
                 SET active_tab_id = CASE WHEN active_tab_id = ?1 THEN ?2 ELSE active_tab_id END,
                     updated_at = ?3
                 WHERE session_id = ?4",
                params![tab_id, new_act, now, sid],
            )?;
            mirror_v3_session(&tx, &sid)?;
            tx.commit()?;
            Ok(Some(cur))
        })
    }

    pub fn mirror_session_tabs(
        &self,
        session_id: &str,
        tabs: &[Value],
        active_tab_id: &str,
        owner_client: &str,
        preserve_worker_tabs: bool,
    ) -> rusqlite::Result<Vec<Value>> {
        let sid = normalize_session_id(session_id);
        self.with_conn(|conn| {
            let _ = ensure_session_conn(conn, &sid, None, None, "", "")?;
            let now = now_sec();
            let incoming_ids: std::collections::HashSet<String> = tabs
                .iter()
                .filter_map(|t| t.get("tab_id").and_then(|v| v.as_str()))
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();

            let tx = conn.transaction()?;
            let existing: Vec<RawTabRow> = {
                let mut st = tx.prepare(
                    "SELECT tab_id, session_id, position, url, title, profile, pinned, zoom,
                            scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                            act_state, act_kind, act_msg, need_human, updated_at
                     FROM session_tabs WHERE session_id = ?1 ORDER BY position ASC",
                )?;
                let rows = st.query_map(params![sid], RawTabRow::from_sql)?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            let mut kept_worker_ids = Vec::new();
            for r in &existing {
                let keep_worker = preserve_worker_tabs
                    && (r.owner_client == "worker" || r.host_mode == "server-live")
                    && !incoming_ids.contains(&r.tab_id);
                if keep_worker {
                    kept_worker_ids.push(r.tab_id.clone());
                } else if !incoming_ids.contains(&r.tab_id) {
                    tx.execute(
                        "DELETE FROM session_tabs WHERE tab_id = ?1",
                        params![r.tab_id],
                    )?;
                    tx.execute(
                        "DELETE FROM tab_checkpoints WHERE tab_id = ?1",
                        params![r.tab_id],
                    )?;
                }
            }

            let mut pos = 0i64;
            let mut chosen_active = active_tab_id.trim().to_string();
            for item in tabs {
                if !item.is_object() {
                    continue;
                }
                let url = str_field(item, "url", "").trim().to_string();
                if url.is_empty() || url == "about:blank" {
                    continue;
                }
                let raw_tid = str_field(item, "tab_id", "").trim().to_string();
                let tid = if raw_tid.is_empty() {
                    gen_id("tab")
                } else {
                    raw_tid
                };

                let prev: Option<(String, String, String, String, String, i64)> = tx
                    .query_row(
                        "SELECT owner_client, host_mode, act_state, act_kind, act_msg, need_human
                         FROM session_tabs WHERE tab_id = ?1",
                        params![tid],
                        |r| {
                            Ok((
                                r.get(0)?,
                                r.get(1)?,
                                r.get(2)?,
                                r.get(3)?,
                                r.get(4)?,
                                r.get(5)?,
                            ))
                        },
                    )
                    .optional()?;

                let (hmode, oclient) = match &prev {
                    Some(p)
                        if preserve_worker_tabs
                            && (p.0 == "worker" || p.1 == "server-live") =>
                    {
                        (p.1.clone(), p.0.clone())
                    }
                    _ => {
                        let hm = str_field(item, "host_mode", "embedded");
                        let oc = if !owner_client.is_empty() {
                            owner_client.to_string()
                        } else {
                            str_field(item, "owner_client", "")
                        };
                        (if hm.is_empty() { "embedded".into() } else { hm }, oc)
                    }
                };

                let (act_state, act_kind, act_msg, need_human) = match &prev {
                    Some(p) => (p.2.clone(), p.3.clone(), p.4.clone(), p.5),
                    None => (
                        str_field(item, "act_state", "idle"),
                        str_field(item, "act_kind", ""),
                        str_field(item, "act_msg", ""),
                        if bool_field(item, "need_human") { 1 } else { 0 },
                    ),
                };

                tx.execute(
                    "INSERT OR REPLACE INTO session_tabs
                       (tab_id, session_id, position, url, title, profile, pinned, zoom,
                        scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                        act_state, act_kind, act_msg, need_human, updated_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19)",
                    params![
                        tid,
                        sid,
                        pos,
                        url,
                        str_field(item, "title", ""),
                        {
                            let p = str_field(item, "profile", "default");
                            if p.is_empty() { "default".into() } else { p }
                        },
                        if bool_field(item, "pinned") { 1 } else { 0 },
                        f64_field(item, "zoom", 1.0),
                        i64_field(item, "scroll_x", 0),
                        i64_field(item, "scroll_y", 0),
                        f64_field(item, "scroll_ratio", 0.0),
                        if bool_field(item, "muted") { 1 } else { 0 },
                        hmode,
                        oclient,
                        act_state,
                        act_kind,
                        act_msg,
                        need_human,
                        now,
                    ],
                )?;
                tx.execute(
                    "INSERT OR REPLACE INTO tab_checkpoints
                       (tab_id, history_json, drafts_json, media_time, anchor_json, updated_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    params![
                        tid,
                        {
                            let h = str_field(item, "history_json", "[]");
                            if h.is_empty() { "[]".into() } else { h }
                        },
                        {
                            let d = str_field(item, "drafts_json", "{}");
                            if d.is_empty() { "{}".into() } else { d }
                        },
                        f64_field(item, "media_time", 0.0),
                        {
                            let a = str_field(item, "anchor_json", "{}");
                            if a.is_empty() { "{}".into() } else { a }
                        },
                        now,
                    ],
                )?;
                if bool_field(item, "active") && chosen_active.is_empty() {
                    chosen_active = tid;
                }
                pos += 1;
            }

            for wid in kept_worker_ids {
                tx.execute(
                    "UPDATE session_tabs SET position = ?1 WHERE tab_id = ?2",
                    params![pos, wid],
                )?;
                pos += 1;
            }

            if chosen_active.is_empty() {
                chosen_active = tx
                    .query_row(
                        "SELECT tab_id FROM session_tabs WHERE session_id = ?1 ORDER BY position DESC LIMIT 1",
                        params![sid],
                        |r| r.get(0),
                    )
                    .optional()?
                    .unwrap_or_default();
            }

            tx.execute(
                "UPDATE workspace_sessions SET active_tab_id = ?1, updated_at = ?2 WHERE session_id = ?3",
                params![chosen_active, now, sid],
            )?;
            mirror_v3_session(&tx, &sid)?;
            tx.commit()?;
            let sess = get_session_conn(conn, &sid)?;
            Ok(sess
                .get("tabs")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default())
        })
    }

    pub fn fork_session(
        &self,
        source_id: &str,
        new_id: &str,
        label: Option<&str>,
    ) -> rusqlite::Result<Value> {
        let src_sid = normalize_session_id(source_id);
        let dst_id = new_id.trim().to_string();
        let lbl = label
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .unwrap_or(&dst_id)
            .to_string();

        self.with_conn(|conn| {
            let src = get_session_conn(conn, &src_sid)?;
            let tabs = src
                .get("tabs")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let now = now_sec();
            let tx = conn.transaction()?;
            tx.execute(
                "DELETE FROM tab_checkpoints WHERE tab_id IN (SELECT tab_id FROM session_tabs WHERE session_id = ?1)",
                params![dst_id],
            )?;
            tx.execute(
                "DELETE FROM session_tabs WHERE session_id = ?1",
                params![dst_id],
            )?;
            let mut new_act = String::new();
            for (idx, t) in tabs.iter().enumerate() {
                let ntid = gen_id("tab");
                if bool_field(t, "active") || new_act.is_empty() {
                    new_act = ntid.clone();
                }
                tx.execute(
                    "INSERT INTO session_tabs
                       (tab_id, session_id, position, url, title, profile, pinned, zoom,
                        scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                        act_state, act_kind, act_msg, need_human, updated_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, 'embedded', '', 'idle', '', '', 0, ?13)",
                    params![
                        ntid,
                        dst_id,
                        idx as i64,
                        str_field(t, "url", ""),
                        str_field(t, "title", ""),
                        str_field(t, "profile", "default"),
                        if bool_field(t, "pinned") { 1 } else { 0 },
                        f64_field(t, "zoom", 1.0),
                        i64_field(t, "scroll_x", 0),
                        i64_field(t, "scroll_y", 0),
                        f64_field(t, "scroll_ratio", 0.0),
                        if bool_field(t, "muted") { 1 } else { 0 },
                        now,
                    ],
                )?;
                tx.execute(
                    "INSERT OR REPLACE INTO tab_checkpoints
                       (tab_id, history_json, drafts_json, media_time, anchor_json, updated_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    params![
                        ntid,
                        str_field(t, "history_json", "[]"),
                        str_field(t, "drafts_json", "{}"),
                        f64_field(t, "media_time", 0.0),
                        str_field(t, "anchor_json", "{}"),
                        now,
                    ],
                )?;
            }
            tx.execute(
                "INSERT OR REPLACE INTO workspace_sessions
                   (session_id, label, scope, project_root, active_tab_id, parent_id, created_at, updated_at)
                 VALUES (?1, ?2, 'named', '', ?3, ?4, ?5, ?6)",
                params![dst_id, lbl, new_act, src_sid, now, now],
            )?;
            mirror_v3_session(&tx, &dst_id)?;
            tx.commit()?;
            get_session_conn(conn, &dst_id)
        })
    }

    pub fn delete_session(&self, session_id: &str) -> rusqlite::Result<bool> {
        let sid = session_id.trim();
        self.with_conn(|conn| {
            let tx = conn.transaction()?;
            tx.execute(
                "DELETE FROM tab_checkpoints WHERE tab_id IN (SELECT tab_id FROM session_tabs WHERE session_id = ?1)",
                params![sid],
            )?;
            tx.execute("DELETE FROM session_tabs WHERE session_id = ?1", params![sid])?;
            tx.execute(
                "DELETE FROM workspace_sessions WHERE session_id = ?1",
                params![sid],
            )?;
            tx.execute("DELETE FROM pending_queue WHERE session_id = ?1", params![sid])?;
            tx.execute("DELETE FROM sessions WHERE name = ?1", params![sid])?;
            tx.execute("DELETE FROM vault_cookies WHERE session_id = ?1", params![sid])?;
            tx.execute(
                "DELETE FROM vault_tombstones WHERE session_id = ?1",
                params![sid],
            )?;
            tx.execute("DELETE FROM vault_storage WHERE session_id = ?1", params![sid])?;
            tx.commit()?;
            Ok(true)
        })
    }

    pub fn enqueue_pending(
        &self,
        session_id: &str,
        action: &str,
        payload: &Value,
    ) -> rusqlite::Result<i64> {
        let sid = normalize_session_id(session_id);
        let payload_str = serde_json::to_string(payload).unwrap_or_else(|_| "{}".to_string());
        self.with_conn(|conn| {
            conn.execute(
                "INSERT INTO pending_queue (session_id, action, payload_json, created_at)
                 VALUES (?1, ?2, ?3, ?4)",
                params![sid, action, payload_str, now_sec()],
            )?;
            Ok(conn.last_insert_rowid())
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn upsert_lease(
        &self,
        client_id: &str,
        label: &str,
        kind: &str,
        host: &str,
        pid: i64,
        session_id: &str,
        remote_control: bool,
    ) -> rusqlite::Result<()> {
        let h = if host.trim().is_empty() {
            local_hostname()
        } else {
            host.trim().to_string()
        };
        let sid = normalize_session_id(session_id);
        self.with_conn(|conn| {
            conn.execute(
                "INSERT OR REPLACE INTO client_leases
                   (client_id, label, kind, host, pid, session_id, remote_control, heartbeat_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                params![
                    client_id,
                    label,
                    kind,
                    h,
                    pid,
                    sid,
                    if remote_control { 1 } else { 0 },
                    now_sec(),
                ],
            )?;
            Ok(())
        })
    }

    pub fn remove_lease(&self, client_id: &str) -> rusqlite::Result<()> {
        self.with_conn(|conn| {
            conn.execute(
                "DELETE FROM client_leases WHERE client_id = ?1",
                params![client_id],
            )?;
            conn.execute(
                "UPDATE session_tabs SET owner_client = '' WHERE owner_client = ?1",
                params![client_id],
            )?;
            Ok(())
        })
    }

    pub fn list_leases(&self, ttl_sec: f64) -> rusqlite::Result<Vec<Value>> {
        let cutoff = now_sec() - ttl_sec;
        let loc = local_hostname();
        let loc_short = loc.split('.').next().unwrap_or(&loc);

        self.with_conn(|conn| {
            let raw: Vec<(String, String, String, String, i64, String, i64, f64)> = {
                let mut st = conn.prepare(
                    "SELECT client_id, label, kind, host, pid, session_id, remote_control, heartbeat_at
                     FROM client_leases ORDER BY heartbeat_at DESC",
                )?;
                let rows = st.query_map([], |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                        r.get(7)?,
                    ))
                })?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };

            let mut live = Vec::new();
            for (cid, label, kind, host, pid, sid, rc, hb) in raw {
                let host_short = host.split('.').next().unwrap_or(&host);
                let same_host = host == loc || host == loc_short || host_short == loc_short;
                if hb >= cutoff && (!same_host || pid_alive(pid)) {
                    live.push(json!({
                        "client_id": cid,
                        "label": label,
                        "kind": kind,
                        "host": host,
                        "pid": pid,
                        "session_id": sid,
                        "remote_control": rc != 0,
                        "heartbeat_at": hb,
                    }));
                } else {
                    let _ = conn.execute(
                        "DELETE FROM client_leases WHERE client_id = ?1",
                        params![cid],
                    );
                    let _ = conn.execute(
                        "UPDATE session_tabs SET owner_client = '' WHERE owner_client = ?1",
                        params![cid],
                    );
                }
            }
            Ok(live)
        })
    }
}

pub fn normalize_session_id(session_id: &str) -> String {
    let s = session_id.trim();
    if s.is_empty() {
        "default".to_string()
    } else {
        s.to_string()
    }
}

fn init_connection_schema(conn: &Connection) -> rusqlite::Result<()> {
    conn.execute_batch(
        "PRAGMA journal_mode=WAL;
         PRAGMA synchronous=NORMAL;
         PRAGMA busy_timeout=5000;

         CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
         CREATE TABLE IF NOT EXISTS history (
           url TEXT PRIMARY KEY,
           title TEXT NOT NULL DEFAULT '',
           visit_count INTEGER NOT NULL DEFAULT 1,
           typed_count INTEGER NOT NULL DEFAULT 0,
           last_visited REAL NOT NULL
         );
         CREATE TABLE IF NOT EXISTS bookmarks (
           url TEXT PRIMARY KEY,
           title TEXT NOT NULL DEFAULT '',
           folder TEXT NOT NULL DEFAULT '',
           tags TEXT NOT NULL DEFAULT '',
           notes TEXT NOT NULL DEFAULT '',
           created_at REAL NOT NULL,
           updated_at REAL NOT NULL
         );
         CREATE TABLE IF NOT EXISTS site_prefs (
           origin TEXT PRIMARY KEY,
           zoom REAL,
           prefs_json TEXT NOT NULL DEFAULT '{}',
           updated_at REAL NOT NULL
         );
         CREATE TABLE IF NOT EXISTS downloads (
           id INTEGER PRIMARY KEY AUTOINCREMENT,
           url TEXT NOT NULL DEFAULT '',
           filename TEXT NOT NULL DEFAULT '',
           path TEXT NOT NULL DEFAULT '',
           received INTEGER NOT NULL DEFAULT 0,
           total INTEGER NOT NULL DEFAULT -1,
           state TEXT NOT NULL DEFAULT 'completed',
           error TEXT NOT NULL DEFAULT '',
           started_at REAL NOT NULL DEFAULT 0,
           updated_at REAL NOT NULL DEFAULT 0
         );
         CREATE TABLE IF NOT EXISTS sessions (
           name TEXT NOT NULL,
           position INTEGER NOT NULL,
           url TEXT NOT NULL,
           title TEXT NOT NULL DEFAULT '',
           zoom REAL NOT NULL DEFAULT 1.0,
           pinned INTEGER NOT NULL DEFAULT 0,
           scroll_x INTEGER NOT NULL DEFAULT 0,
           scroll_y INTEGER NOT NULL DEFAULT 0,
           active INTEGER NOT NULL DEFAULT 0,
           profile TEXT NOT NULL DEFAULT 'default',
           saved_at REAL NOT NULL,
           PRIMARY KEY (name, position)
         );
         CREATE TABLE IF NOT EXISTS workspace_sessions (
           session_id TEXT PRIMARY KEY,
           label TEXT NOT NULL,
           scope TEXT NOT NULL DEFAULT 'global',
           project_root TEXT NOT NULL DEFAULT '',
           active_tab_id TEXT NOT NULL DEFAULT '',
           parent_id TEXT NOT NULL DEFAULT '',
           created_at REAL NOT NULL,
           updated_at REAL NOT NULL
         );
         CREATE TABLE IF NOT EXISTS session_tabs (
           tab_id TEXT PRIMARY KEY,
           session_id TEXT NOT NULL,
           position INTEGER NOT NULL,
           url TEXT NOT NULL,
           title TEXT NOT NULL DEFAULT '',
           profile TEXT NOT NULL DEFAULT 'default',
           pinned INTEGER NOT NULL DEFAULT 0,
           zoom REAL NOT NULL DEFAULT 1.0,
           scroll_x INTEGER NOT NULL DEFAULT 0,
           scroll_y INTEGER NOT NULL DEFAULT 0,
           scroll_ratio REAL NOT NULL DEFAULT 0.0,
           muted INTEGER NOT NULL DEFAULT 0,
           host_mode TEXT NOT NULL DEFAULT 'embedded',
           owner_client TEXT NOT NULL DEFAULT '',
           act_state TEXT NOT NULL DEFAULT 'idle',
           act_kind TEXT NOT NULL DEFAULT '',
           act_msg TEXT NOT NULL DEFAULT '',
           need_human INTEGER NOT NULL DEFAULT 0,
           updated_at REAL NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_session_tabs_sid_pos
           ON session_tabs(session_id, position);
         CREATE TABLE IF NOT EXISTS tab_checkpoints (
           tab_id TEXT PRIMARY KEY,
           history_json TEXT NOT NULL DEFAULT '[]',
           drafts_json TEXT NOT NULL DEFAULT '{}',
           media_time REAL NOT NULL DEFAULT 0.0,
           anchor_json TEXT NOT NULL DEFAULT '{}',
           updated_at REAL NOT NULL
         );
         CREATE TABLE IF NOT EXISTS client_leases (
           client_id TEXT PRIMARY KEY,
           label TEXT NOT NULL,
           kind TEXT NOT NULL DEFAULT 'emacs-gui',
           host TEXT NOT NULL,
           pid INTEGER NOT NULL,
           session_id TEXT NOT NULL,
           remote_control INTEGER NOT NULL DEFAULT 0,
           heartbeat_at REAL NOT NULL
         );
         CREATE TABLE IF NOT EXISTS pending_queue (
           seq INTEGER PRIMARY KEY AUTOINCREMENT,
           session_id TEXT NOT NULL,
           action TEXT NOT NULL,
           payload_json TEXT NOT NULL,
           created_at REAL NOT NULL
         );

         -- L0 OriginVault Tables (Schema v5)
         CREATE TABLE IF NOT EXISTS vault_cookies (
           session_id TEXT NOT NULL,
           domain_key TEXT NOT NULL,
           domain TEXT NOT NULL,
           path TEXT NOT NULL,
           name TEXT NOT NULL,
           value TEXT NOT NULL DEFAULT '',
           expires REAL NOT NULL DEFAULT 0.0,
           secure INTEGER NOT NULL DEFAULT 0,
           http_only INTEGER NOT NULL DEFAULT 0,
           same_site TEXT NOT NULL DEFAULT '',
           is_session INTEGER NOT NULL DEFAULT 1,
           updated_at REAL NOT NULL,
           vault_seq INTEGER NOT NULL DEFAULT 0,
           PRIMARY KEY (session_id, domain_key, path, name)
         );
         CREATE INDEX IF NOT EXISTS idx_vault_cookies_sid_dom
           ON vault_cookies(session_id, domain_key);

         CREATE TABLE IF NOT EXISTS vault_tombstones (
           session_id TEXT NOT NULL,
           domain_key TEXT NOT NULL,
           path TEXT NOT NULL,
           name TEXT NOT NULL,
           deleted_at REAL NOT NULL,
           vault_seq INTEGER NOT NULL DEFAULT 0,
           PRIMARY KEY (session_id, domain_key, path, name)
         );

         CREATE TABLE IF NOT EXISTS vault_storage (
           session_id TEXT NOT NULL,
           origin TEXT NOT NULL,
           key TEXT NOT NULL,
           value TEXT NOT NULL DEFAULT '',
           updated_at REAL NOT NULL,
           vault_seq INTEGER NOT NULL DEFAULT 0,
           PRIMARY KEY (session_id, origin, key)
         );
         CREATE INDEX IF NOT EXISTS idx_vault_storage_sid_orig
           ON vault_storage(session_id, origin);

         -- L0 AEAD Credential Vault & Per-Device Lock-Free Sync Tables
         CREATE TABLE IF NOT EXISTS vault_credentials (
           cred_id TEXT PRIMARY KEY,
           origin TEXT NOT NULL,
           host TEXT NOT NULL,
           username TEXT NOT NULL DEFAULT '',
           secret_blob BLOB NOT NULL,
           has_totp INTEGER NOT NULL DEFAULT 0,
           created_at REAL NOT NULL,
           updated_at REAL NOT NULL,
           last_used_at REAL NOT NULL DEFAULT 0.0,
           deleted_at REAL NOT NULL DEFAULT 0.0,
           device_id TEXT NOT NULL DEFAULT ''
         );
         CREATE INDEX IF NOT EXISTS idx_vault_creds_origin
           ON vault_credentials(origin);
         CREATE INDEX IF NOT EXISTS idx_vault_creds_host
           ON vault_credentials(host);

         CREATE TABLE IF NOT EXISTS vault_never_save (
           origin TEXT PRIMARY KEY,
           updated_at REAL NOT NULL,
           deleted_at REAL NOT NULL DEFAULT 0.0,
           device_id TEXT NOT NULL DEFAULT ''
         );

         CREATE TABLE IF NOT EXISTS sync_bookmark_tombstones (
           url TEXT PRIMARY KEY,
           deleted_at REAL NOT NULL
         );
         CREATE TRIGGER IF NOT EXISTS trg_bookmarks_after_delete
         AFTER DELETE ON bookmarks
         BEGIN
           INSERT OR REPLACE INTO sync_bookmark_tombstones (url, deleted_at)
           VALUES (OLD.url, CAST((julianday('now') - 2440587.5) * 86400.0 AS REAL));
         END;
         CREATE TRIGGER IF NOT EXISTS trg_bookmarks_after_insert
         AFTER INSERT ON bookmarks
         BEGIN
           DELETE FROM sync_bookmark_tombstones WHERE url = NEW.url;
         END;

         CREATE TABLE IF NOT EXISTS sync_site_pref_tombstones (
           origin TEXT PRIMARY KEY,
           deleted_at REAL NOT NULL
         );
         CREATE TRIGGER IF NOT EXISTS trg_site_prefs_after_delete
         AFTER DELETE ON site_prefs
         BEGIN
           INSERT OR REPLACE INTO sync_site_pref_tombstones (origin, deleted_at)
           VALUES (OLD.origin, CAST((julianday('now') - 2440587.5) * 86400.0 AS REAL));
         END;
         CREATE TRIGGER IF NOT EXISTS trg_site_prefs_after_insert
         AFTER INSERT ON site_prefs
         BEGIN
           DELETE FROM sync_site_pref_tombstones WHERE origin = NEW.origin;
         END;

         CREATE TABLE IF NOT EXISTS sync_forget_tombstones (
           domain TEXT PRIMARY KEY,
           deleted_at REAL NOT NULL,
           device_id TEXT NOT NULL DEFAULT ''
         );

         CREATE TABLE IF NOT EXISTS sync_history_vectors (
           url TEXT PRIMARY KEY,
           vector_json TEXT NOT NULL DEFAULT '{}'
         );

         CREATE TABLE IF NOT EXISTS sync_peer_devices (
           device_id TEXT PRIMARY KEY,
           device_name TEXT NOT NULL DEFAULT '',
           platform TEXT NOT NULL DEFAULT '',
           last_seq INTEGER NOT NULL DEFAULT 0,
           last_seen_at REAL NOT NULL DEFAULT 0.0,
           open_tabs_json TEXT NOT NULL DEFAULT '[]'
         );

         CREATE TABLE IF NOT EXISTS sync_tab_inbox (
           item_id TEXT PRIMARY KEY,
           target_device TEXT NOT NULL DEFAULT '*',
           from_device TEXT NOT NULL DEFAULT '',
           url TEXT NOT NULL,
           title TEXT NOT NULL DEFAULT '',
           created_at REAL NOT NULL,
           consumed_at REAL NOT NULL DEFAULT 0.0
         );",
    )?;
    conn.execute(
        "INSERT OR REPLACE INTO meta (key, value) VALUES ('schema_version', ?1)",
        params![STORE_SCHEMA_VERSION],
    )?;
    conn.execute(
        "INSERT OR REPLACE INTO meta (key, value) VALUES ('kernel_schema_version', ?1)",
        params![KERNEL_SCHEMA_VERSION],
    )?;
    conn.execute(
        "INSERT OR IGNORE INTO meta (key, value) VALUES ('vault_seq', '0')",
        [],
    )?;
    Ok(())
}

fn read_vault_seq(conn: &Connection) -> rusqlite::Result<i64> {
    let raw: Option<String> = conn
        .query_row(
            "SELECT value FROM meta WHERE key = 'vault_seq'",
            [],
            |r| r.get(0),
        )
        .optional()?;
    Ok(raw.and_then(|s| s.parse::<i64>().ok()).unwrap_or(0))
}

fn write_vault_seq(conn: &Connection, seq: i64) -> rusqlite::Result<()> {
    conn.execute(
        "INSERT OR REPLACE INTO meta (key, value) VALUES ('vault_seq', ?1)",
        params![seq.to_string()],
    )?;
    Ok(())
}

struct RawTabRow {
    tab_id: String,
    session_id: String,
    position: i64,
    url: String,
    title: String,
    profile: String,
    pinned: i64,
    zoom: f64,
    scroll_x: i64,
    scroll_y: i64,
    scroll_ratio: f64,
    muted: i64,
    host_mode: String,
    owner_client: String,
    act_state: String,
    act_kind: String,
    act_msg: String,
    need_human: i64,
    updated_at: f64,
}

impl RawTabRow {
    fn from_sql(r: &rusqlite::Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            tab_id: r.get(0)?,
            session_id: r.get(1)?,
            position: r.get(2)?,
            url: r.get(3)?,
            title: r.get(4)?,
            profile: r.get(5)?,
            pinned: r.get(6)?,
            zoom: r.get(7)?,
            scroll_x: r.get(8)?,
            scroll_y: r.get(9)?,
            scroll_ratio: r.get(10)?,
            muted: r.get(11)?,
            host_mode: r.get(12)?,
            owner_client: r.get(13)?,
            act_state: r.get(14)?,
            act_kind: r.get(15)?,
            act_msg: r.get(16)?,
            need_human: r.get(17)?,
            updated_at: r.get(18)?,
        })
    }
}

fn hydrate_tab_row(conn: &Connection, r: RawTabRow, active_tab_id: &str) -> rusqlite::Result<Value> {
    let ckpt: Option<(String, String, f64, String)> = conn
        .query_row(
            "SELECT history_json, drafts_json, media_time, anchor_json
             FROM tab_checkpoints WHERE tab_id = ?1",
            params![r.tab_id],
            |cr| Ok((cr.get(0)?, cr.get(1)?, cr.get(2)?, cr.get(3)?)),
        )
        .optional()?;
    let (history_json, drafts_json, media_time, anchor_json) =
        ckpt.unwrap_or_else(|| ("[]".into(), "{}".into(), 0.0, "{}".into()));
    let active = !active_tab_id.is_empty() && r.tab_id == active_tab_id;
    Ok(json!({
        "tab_id": r.tab_id,
        "session_id": r.session_id,
        "position": r.position,
        "url": r.url,
        "title": r.title,
        "profile": r.profile,
        "pinned": r.pinned != 0,
        "zoom": r.zoom,
        "scroll_x": r.scroll_x,
        "scroll_y": r.scroll_y,
        "scroll_ratio": r.scroll_ratio,
        "muted": r.muted != 0,
        "host_mode": r.host_mode,
        "owner_client": r.owner_client,
        "act_state": r.act_state,
        "act_kind": r.act_kind,
        "act_msg": r.act_msg,
        "need_human": r.need_human != 0,
        "updated_at": r.updated_at,
        "active": active,
        "history_json": history_json,
        "drafts_json": drafts_json,
        "media_time": media_time,
        "anchor_json": anchor_json,
    }))
}

fn ensure_session_conn(
    conn: &Connection,
    sid: &str,
    label: Option<&str>,
    scope: Option<&str>,
    project_root: &str,
    parent_id: &str,
) -> rusqlite::Result<Value> {
    let existing: Option<Value> = conn
        .query_row(
            "SELECT session_id, label, scope, project_root, active_tab_id, parent_id, created_at, updated_at
             FROM workspace_sessions WHERE session_id = ?1",
            params![sid],
            |r| {
                Ok(json!({
                    "session_id": r.get::<_, String>(0)?,
                    "label": r.get::<_, String>(1)?,
                    "scope": r.get::<_, String>(2)?,
                    "project_root": r.get::<_, String>(3)?,
                    "active_tab_id": r.get::<_, String>(4)?,
                    "parent_id": r.get::<_, String>(5)?,
                    "created_at": r.get::<_, f64>(6)?,
                    "updated_at": r.get::<_, f64>(7)?,
                }))
            },
        )
        .optional()?;
    if let Some(v) = existing {
        return Ok(v);
    }
    let now = now_sec();
    let lbl = label
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or(sid);
    let sc = scope.unwrap_or(if sid == "default" { "global" } else { "named" });
    conn.execute(
        "INSERT OR REPLACE INTO workspace_sessions
           (session_id, label, scope, project_root, active_tab_id, parent_id, created_at, updated_at)
         VALUES (?1, ?2, ?3, ?4, '', ?5, ?6, ?7)",
        params![sid, lbl, sc, project_root, parent_id, now, now],
    )?;
    Ok(json!({
        "session_id": sid,
        "label": lbl,
        "scope": sc,
        "project_root": project_root,
        "active_tab_id": "",
        "parent_id": parent_id,
        "created_at": now,
        "updated_at": now,
    }))
}

fn get_session_conn(conn: &Connection, sid: &str) -> rusqlite::Result<Value> {
    let mut meta = ensure_session_conn(conn, sid, None, None, "", "")?;
    let act = str_field(&meta, "active_tab_id", "");
    let raw_rows: Vec<RawTabRow> = {
        let mut st = conn.prepare(
            "SELECT tab_id, session_id, position, url, title, profile, pinned, zoom,
                    scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                    act_state, act_kind, act_msg, need_human, updated_at
             FROM session_tabs WHERE session_id = ?1 ORDER BY position ASC",
        )?;
        let rows = st.query_map(params![sid], RawTabRow::from_sql)?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };
    let mut tabs = Vec::with_capacity(raw_rows.len());
    for r in raw_rows {
        tabs.push(hydrate_tab_row(conn, r, &act)?);
    }
    if let Some(obj) = meta.as_object_mut() {
        obj.insert("tabs".to_string(), Value::Array(tabs));
    }
    Ok(meta)
}

fn get_tab_conn(conn: &Connection, tab_id: &str) -> rusqlite::Result<Option<Value>> {
    let row: Option<RawTabRow> = conn
        .query_row(
            "SELECT tab_id, session_id, position, url, title, profile, pinned, zoom,
                    scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                    act_state, act_kind, act_msg, need_human, updated_at
             FROM session_tabs WHERE tab_id = ?1",
            params![tab_id],
            RawTabRow::from_sql,
        )
        .optional()?;
    let Some(r) = row else {
        return Ok(None);
    };
    let act: String = conn
        .query_row(
            "SELECT active_tab_id FROM workspace_sessions WHERE session_id = ?1",
            params![r.session_id],
            |sr| sr.get(0),
        )
        .optional()?
        .unwrap_or_default();
    Ok(Some(hydrate_tab_row(conn, r, &act)?))
}

fn mirror_v3_session(conn: &Connection, sid: &str) -> rusqlite::Result<()> {
    let act: String = conn
        .query_row(
            "SELECT active_tab_id FROM workspace_sessions WHERE session_id = ?1",
            params![sid],
            |r| r.get(0),
        )
        .optional()?
        .unwrap_or_default();
    let rows: Vec<(String, String, String, f64, i64, i64, i64, String)> = {
        let mut st = conn.prepare(
            "SELECT tab_id, url, title, zoom, pinned, scroll_x, scroll_y, profile
             FROM session_tabs WHERE session_id = ?1 ORDER BY position ASC",
        )?;
        let mapped = st.query_map(params![sid], |r| {
            Ok((
                r.get(0)?,
                r.get(1)?,
                r.get(2)?,
                r.get(3)?,
                r.get(4)?,
                r.get(5)?,
                r.get(6)?,
                r.get(7)?,
            ))
        })?;
        mapped.collect::<rusqlite::Result<Vec<_>>>()?
    };
    let now = now_sec();
    conn.execute("DELETE FROM sessions WHERE name = ?1", params![sid])?;
    for (idx, (tid, url, title, zoom, pinned, sx, sy, prof)) in rows.into_iter().enumerate() {
        conn.execute(
            "INSERT INTO sessions
               (name, position, url, title, zoom, pinned, scroll_x, scroll_y, active, profile, saved_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
            params![
                sid,
                idx as i64,
                url,
                title,
                zoom,
                pinned,
                sx,
                sy,
                if !act.is_empty() && tid == act { 1 } else { 0 },
                prof,
                now,
            ],
        )?;
    }
    Ok(())
}

pub fn str_field(v: &Value, key: &str, default: &str) -> String {
    v.get(key)
        .and_then(|x| x.as_str())
        .unwrap_or(default)
        .to_string()
}

pub fn bool_field(v: &Value, key: &str) -> bool {
    match v.get(key) {
        Some(Value::Bool(b)) => *b,
        Some(Value::Number(n)) => n.as_i64().unwrap_or(0) != 0,
        _ => false,
    }
}

pub fn i64_field(v: &Value, key: &str, default: i64) -> i64 {
    v.get(key)
        .and_then(|x| x.as_i64().or_else(|| x.as_f64().map(|f| f as i64)))
        .unwrap_or(default)
}

pub fn f64_field(v: &Value, key: &str, default: f64) -> f64 {
    v.get(key)
        .and_then(|x| x.as_f64().or_else(|| x.as_i64().map(|i| i as f64)))
        .unwrap_or(default)
}
