//! L0 AEAD-Encrypted Credential Vault (`vault_credentials` & `vault_never_save`).
//!
//! Security contracts:
//!   1. `password`, `totp`, `notes`, and `history` (last 3 passwords) are never
//!      stored in cleartext inside `browser.sqlite`; every row's `secret_blob` is
//!      sealed with `K_local_pw` (`aead_seal`) and bound via AAD to
//!      `cred_id || "\0" || origin || "\0" || username`.
//!   2. Metadata (`cred_id`, `origin`, `host`, `username`, `has_totp`, timestamps)
//!      stays queryable in `< 1 ms` so `egfx-browser` can light up the `🔑` badge
//!      without decrypting secrets until explicit user-triggered autofill.
//!   3. Strict anti-phishing origin checks:
//!      - Credentials saved on `https://` NEVER match or reveal on `http://`
//!        (hard downgrade block).
//!      - Cross-origin `<iframe>` autofill (`frame_origin != top_origin`) is
//!        hard-blocked.
//!   4. Joining an existing Sync Key (`adopt_master_key`) atomically re-encrypts
//!      all pre-existing local credentials under the new MasterKey inside one
//!      SQLite transaction so zero local passwords are lost on sync onboarding.

use crate::vault::cookie_http::extract_url_parts;
use crate::vault::crypto::{
    aead_open, aead_seal, generate_totp, hkdf_sha256, hex_encode, load_persisted_master_key,
    persist_master_key, MasterKey,
};
use crate::vault::schema::{now_sec, BrowserDb};
use rand::RngCore;
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::{Arc, RwLock};

const MULTIPART_TLDS: &[&str] = &[
    "co.uk", "org.uk", "ac.uk", "gov.uk", "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn",
    "com.hk", "org.hk", "edu.hk", "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp", "com.tw",
    "org.tw", "edu.tw", "com.au", "net.au", "org.au", "edu.au", "co.kr", "or.kr", "go.kr",
    "com.sg", "com.br", "co.in", "co.nz",
];

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct CredentialSecretPayload {
    pub password: String,
    #[serde(default)]
    pub totp: String,
    #[serde(default)]
    pub notes: String,
    #[serde(default)]
    pub history: Vec<PasswordHistoryItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PasswordHistoryItem {
    pub password: String,
    pub replaced_at: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CredentialMeta {
    pub cred_id: String,
    pub origin: String,
    pub host: String,
    pub username: String,
    pub has_totp: bool,
    pub created_at: f64,
    pub updated_at: f64,
    pub last_used_at: f64,
    pub exact_origin: bool,
}

/// Normalize `url` into `(origin, host, is_https_or_loopback)`.
/// Rejects non-HTTP(S) schemes (`javascript:`, `data:`, `about:`, `file:`).
pub fn normalize_credential_origin(url: &str) -> Option<(String, String, bool)> {
    let parts = extract_url_parts(url)?;
    if parts.scheme != "https" && parts.scheme != "http" {
        return None;
    }
    let is_loopback = parts.host == "localhost"
        || parts.host == "127.0.0.1"
        || parts.host == "::1"
        || parts.host == "[::1]";
    let is_secure = parts.scheme == "https" || is_loopback;
    Some((parts.origin, parts.host, is_secure))
}

pub fn registrable_root_domain(host: &str) -> String {
    let h = host.trim().trim_start_matches('.').to_ascii_lowercase();
    if h.is_empty()
        || h == "localhost"
        || h.contains(':')
        || h.chars().all(|c| c.is_ascii_digit() || c == '.')
    {
        return h;
    }
    let parts: Vec<&str> = h.split('.').filter(|s| !s.is_empty()).collect();
    let n = parts.len();
    if n <= 2 {
        return h;
    }
    let tail2 = format!("{}.{}", parts[n - 2], parts[n - 1]);
    if MULTIPART_TLDS.contains(&tail2.as_str()) {
        format!("{}.{}.{}", parts[n - 3], parts[n - 2], parts[n - 1])
    } else {
        tail2
    }
}

pub fn deterministic_cred_id(origin: &str, username: &str) -> String {
    let mut input = Vec::with_capacity(origin.len() + username.len() + 1);
    input.extend_from_slice(origin.as_bytes());
    input.push(0);
    input.extend_from_slice(username.as_bytes());
    let digest = hkdf_sha256(&input, b"egfx-cred-id-v1", b"cred-id", 16);
    format!("cred_{}", hex_encode(&digest))
}

fn cred_aad(cred_id: &str, origin: &str, username: &str) -> Vec<u8> {
    let mut aad = Vec::with_capacity(cred_id.len() + origin.len() + username.len() + 16);
    aad.extend_from_slice(b"egfx-cred-v1\0");
    aad.extend_from_slice(cred_id.as_bytes());
    aad.push(0);
    aad.extend_from_slice(origin.as_bytes());
    aad.push(0);
    aad.extend_from_slice(username.as_bytes());
    aad
}

pub struct CredentialVault {
    db: BrowserDb,
    state: RwLock<VaultKeyState>,
}

struct VaultKeyState {
    key: Option<MasterKey>,
    backend: &'static str,
    locked_explicitly: bool,
}

impl CredentialVault {
    pub fn new(db: BrowserDb) -> Arc<Self> {
        Arc::new(Self {
            db,
            state: RwLock::new(VaultKeyState {
                key: None,
                backend: "uninitialized",
                locked_explicitly: false,
            }),
        })
    }

    pub fn db(&self) -> &BrowserDb {
        &self.db
    }

    /// Ensure the MasterKey is loaded (or auto-initialized on first write/read).
    pub fn ensure_key(&self, create_if_missing: bool) -> Result<Option<MasterKey>, String> {
        {
            let guard = self.state.read().unwrap();
            if guard.locked_explicitly {
                return Err("密码库已锁定，请先执行解锁 (vault.unlock)".to_string());
            }
            if let Some(k) = &guard.key {
                return Ok(Some(k.clone()));
            }
        }
        let store_dir = self.db.store_dir();
        if store_dir == std::path::Path::new(":memory:") {
            if !create_if_missing {
                return Ok(None);
            }
            let mut guard = self.state.write().unwrap();
            if let Some(k) = &guard.key {
                return Ok(Some(k.clone()));
            }
            let k = MasterKey::generate();
            guard.backend = "memory";
            guard.key = Some(k.clone());
            return Ok(Some(k));
        }

        if let Some((k, backend)) = load_persisted_master_key(&store_dir)? {
            let mut guard = self.state.write().unwrap();
            guard.key = Some(k.clone());
            guard.backend = backend;
            return Ok(Some(k));
        }

        if !create_if_missing {
            return Ok(None);
        }

        let mut guard = self.state.write().unwrap();
        if let Some(k) = &guard.key {
            return Ok(Some(k.clone()));
        }
        let k = MasterKey::generate();
        let backend = persist_master_key(&store_dir, &k)?;
        guard.key = Some(k.clone());
        guard.backend = backend;
        Ok(Some(k))
    }

    pub fn lock(&self) {
        let mut guard = self.state.write().unwrap();
        guard.key = None;
        guard.locked_explicitly = true;
    }

    pub fn unlock(&self, explicit_sync_key: Option<&str>) -> Result<Value, String> {
        if let Some(raw) = explicit_sync_key.filter(|s| !s.trim().is_empty()) {
            let k = MasterKey::decode(raw)?;
            self.adopt_master_key(&k)?;
        } else {
            {
                let mut guard = self.state.write().unwrap();
                guard.locked_explicitly = false;
            }
            let _ = self.ensure_key(true)?;
        }
        self.status()
    }

    /// Atomically adopt a new `MasterKey` (e.g. when joining an existing Sync account),
    /// re-encrypting any already-stored local credentials so zero local secrets break.
    pub fn adopt_master_key(&self, new_key: &MasterKey) -> Result<(), String> {
        {
            let mut guard = self.state.write().unwrap();
            guard.locked_explicitly = false;
        }
        let existing_opt = self.ensure_key(false).ok().flatten();
        if let Some(old_key) = existing_opt {
            if old_key.as_bytes() != new_key.as_bytes() {
                let (old_ke, old_km) = old_key.derive_credential_keys();
                let (new_ke, new_km) = new_key.derive_credential_keys();
                self.db
                    .with_conn(|conn| {
                        let tx = conn.transaction()?;
                        let rows: Vec<(String, String, String, Vec<u8>)> = {
                            let mut stmt = tx.prepare(
                                "SELECT cred_id, origin, username, secret_blob
                                 FROM vault_credentials
                                 WHERE deleted_at <= 0.0 AND length(secret_blob) > 0",
                            )?;
                            let mapped = stmt.query_map([], |r| {
                                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
                            })?;
                            mapped.collect::<rusqlite::Result<Vec<_>>>()?
                        };
                        for (cid, orig, user, blob) in rows {
                            let aad = cred_aad(&cid, &orig, &user);
                            if let Ok(pt) = aead_open(&old_ke, &old_km, &aad, &blob) {
                                let resealed = aead_seal(&new_ke, &new_km, &aad, &pt);
                                tx.execute(
                                    "UPDATE vault_credentials SET secret_blob = ?1 WHERE cred_id = ?2",
                                    params![resealed, cid],
                                )?;
                            }
                        }
                        tx.commit()
                    })
                    .map_err(|e| format!("重加密本地密码库失败: {e}"))?;
            }
        }

        let store_dir = self.db.store_dir();
        let backend = if store_dir == std::path::Path::new(":memory:") {
            "memory"
        } else {
            persist_master_key(&store_dir, new_key)?
        };
        let mut guard = self.state.write().unwrap();
        guard.key = Some(new_key.clone());
        guard.backend = backend;
        guard.locked_explicitly = false;
        Ok(())
    }

    pub fn export_sync_key_string(&self) -> Result<String, String> {
        let k = self
            .ensure_key(true)?
            .ok_or_else(|| "主密钥未初始化".to_string())?;
        Ok(k.encode())
    }

    pub fn status(&self) -> Result<Value, String> {
        let (locked, has_mem_key, backend) = {
            let g = self.state.read().unwrap();
            (g.locked_explicitly, g.key.is_some(), g.backend)
        };
        let key_opt = if locked {
            None
        } else if has_mem_key {
            self.state.read().unwrap().key.clone()
        } else {
            self.ensure_key(false).ok().flatten()
        };
        let backend_now = self.state.read().unwrap().backend;
        let (cred_count, never_count) = self
            .db
            .with_conn(|conn| {
                let c: i64 = conn.query_row(
                    "SELECT COUNT(*) FROM vault_credentials WHERE deleted_at <= 0.0",
                    [],
                    |r| r.get(0),
                )?;
                let n: i64 = conn.query_row(
                    "SELECT COUNT(*) FROM vault_never_save WHERE deleted_at <= 0.0",
                    [],
                    |r| r.get(0),
                )?;
                Ok((c, n))
            })
            .map_err(|e| e.to_string())?;

        Ok(json!({
            "ok": true,
            "locked": locked,
            "initialized": key_opt.is_some(),
            "keyring_backend": if backend_now == "uninitialized" { backend } else { backend_now },
            "account_id": key_opt.as_ref().map(|k| k.account_id_hex()).unwrap_or_default(),
            "credential_count": cred_count,
            "never_save_count": never_count,
        }))
    }

    pub fn device_id(&self) -> Result<String, String> {
        self.db
            .with_conn(|conn| {
                if let Some(existing) = conn
                    .query_row(
                        "SELECT value FROM meta WHERE key = 'sync_device_id'",
                        [],
                        |r| r.get::<_, String>(0),
                    )
                    .optional()?
                {
                    if existing.len() == 32 && existing.chars().all(|c| c.is_ascii_hexdigit()) {
                        return Ok(existing);
                    }
                }
                let mut raw = [0u8; 16];
                rand::rngs::OsRng.fill_bytes(&mut raw);
                let hex = hex_encode(&raw);
                conn.execute(
                    "INSERT OR REPLACE INTO meta (key, value) VALUES ('sync_device_id', ?1)",
                    params![hex],
                )?;
                Ok(hex)
            })
            .map_err(|e| e.to_string())
    }

    pub fn save_credential(
        &self,
        url_or_origin: &str,
        username: &str,
        password: &str,
        totp: Option<&str>,
        notes: Option<&str>,
    ) -> Result<CredentialMeta, String> {
        let (origin, host, _) = normalize_credential_origin(url_or_origin)
            .ok_or_else(|| format!("不支持保存凭据的 URL: {url_or_origin}"))?;
        let user = username.trim();
        if password.is_empty() {
            return Err("密码不能为空".to_string());
        }
        let totp_clean = totp.unwrap_or("").trim().to_string();
        if !totp_clean.is_empty() {
            // Validate TOTP syntax up front so broken secrets never silently save.
            let _ = generate_totp(&totp_clean, now_sec() as u64)?;
        }

        let key = self
            .ensure_key(true)?
            .ok_or_else(|| "无法初始化密码库主密钥".to_string())?;
        let (ke, km) = key.derive_credential_keys();
        let dev_id = self.device_id()?;
        let cid = deterministic_cred_id(&origin, user);
        let aad = cred_aad(&cid, &origin, user);
        let now = now_sec();

        self.db
            .with_conn(|conn| {
                let tx = conn.transaction()?;
                let existing: Option<(Vec<u8>, f64, f64)> = tx
                    .query_row(
                        "SELECT secret_blob, created_at, deleted_at
                         FROM vault_credentials WHERE cred_id = ?1",
                        params![cid],
                        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                    )
                    .optional()?;

                let (mut payload, created_at) = if let Some((blob, c_at, d_at)) = existing {
                    let prev = if d_at <= 0.0 && !blob.is_empty() {
                        aead_open(&ke, &km, &aad, &blob)
                            .ok()
                            .and_then(|pt| serde_json::from_slice::<CredentialSecretPayload>(&pt).ok())
                    } else {
                        None
                    };
                    (prev.unwrap_or_default(), if c_at > 0.0 { c_at } else { now })
                } else {
                    (CredentialSecretPayload::default(), now)
                };

                if !payload.password.is_empty() && payload.password != password {
                    payload.history.insert(
                        0,
                        PasswordHistoryItem {
                            password: payload.password.clone(),
                            replaced_at: now,
                        },
                    );
                    payload.history.truncate(3);
                }
                payload.password = password.to_string();
                if totp.is_some() {
                    payload.totp = totp_clean.clone();
                }
                if let Some(n) = notes {
                    payload.notes = n.to_string();
                }

                let has_totp = !payload.totp.is_empty();
                let pt = serde_json::to_vec(&payload)
                    .map_err(|e| rusqlite::Error::ToSqlConversionFailure(Box::new(e)))?;
                let sealed = aead_seal(&ke, &km, &aad, &pt);

                tx.execute(
                    "INSERT OR REPLACE INTO vault_credentials
                     (cred_id, origin, host, username, secret_blob, has_totp,
                      created_at, updated_at, last_used_at, deleted_at, device_id)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 0.0, ?10)",
                    params![
                        cid,
                        origin,
                        host,
                        user,
                        sealed,
                        if has_totp { 1 } else { 0 },
                        created_at,
                        now,
                        now,
                        dev_id,
                    ],
                )?;
                // Saving explicitly removes any prior `never_save` block for this origin.
                tx.execute(
                    "UPDATE vault_never_save SET deleted_at = ?2, updated_at = ?2, device_id = ?3
                     WHERE origin = ?1 AND deleted_at <= 0.0",
                    params![origin, now, dev_id],
                )?;
                tx.commit()?;
                Ok(CredentialMeta {
                    cred_id: cid,
                    origin,
                    host,
                    username: user.to_string(),
                    has_totp,
                    created_at,
                    updated_at: now,
                    last_used_at: now,
                    exact_origin: true,
                })
            })
            .map_err(|e| e.to_string())
    }

    pub fn delete_credential(&self, cred_id: &str) -> Result<bool, String> {
        let dev_id = self.device_id()?;
        let now = now_sec();
        self.db
            .with_conn(|conn| {
                let changed = conn.execute(
                    "UPDATE vault_credentials
                     SET secret_blob = X'', has_totp = 0, deleted_at = ?2, updated_at = ?2, device_id = ?3
                     WHERE cred_id = ?1 AND deleted_at <= 0.0",
                    params![cred_id, now, dev_id],
                )?;
                Ok(changed > 0)
            })
            .map_err(|e| e.to_string())
    }

    pub fn set_never_save(&self, url_or_origin: &str, never: bool) -> Result<String, String> {
        let (origin, _, _) = normalize_credential_origin(url_or_origin)
            .ok_or_else(|| format!("不支持的站点地址: {url_or_origin}"))?;
        let dev_id = self.device_id()?;
        let now = now_sec();
        self.db
            .with_conn(|conn| {
                if never {
                    conn.execute(
                        "INSERT OR REPLACE INTO vault_never_save (origin, updated_at, deleted_at, device_id)
                         VALUES (?1, ?2, 0.0, ?3)",
                        params![origin, now, dev_id],
                    )?;
                } else {
                    conn.execute(
                        "UPDATE vault_never_save SET deleted_at = ?2, updated_at = ?2, device_id = ?3
                         WHERE origin = ?1",
                        params![origin, now, dev_id],
                    )?;
                }
                Ok(origin)
            })
            .map_err(|e| e.to_string())
    }

    pub fn is_never_save(&self, url_or_origin: &str) -> bool {
        let Some((origin, _, _)) = normalize_credential_origin(url_or_origin) else {
            return false;
        };
        self.db
            .with_conn(|conn| {
                let hit: Option<i64> = conn
                    .query_row(
                        "SELECT 1 FROM vault_never_save WHERE origin = ?1 AND deleted_at <= 0.0",
                        params![origin],
                        |r| r.get(0),
                    )
                    .optional()?;
                Ok(hit.is_some())
            })
            .unwrap_or(false)
    }

    /// List all non-deleted credentials (metadata only, zero plaintext passwords),
    /// optionally filtered by substring query across `origin` / `username`.
    pub fn list_credentials(&self, query: Option<&str>) -> Result<Vec<CredentialMeta>, String> {
        let q = query.unwrap_or("").trim().to_ascii_lowercase();
        self.db
            .with_conn(|conn| {
                let mut stmt = conn.prepare(
                    "SELECT cred_id, origin, host, username, has_totp, created_at, updated_at, last_used_at
                     FROM vault_credentials
                     WHERE deleted_at <= 0.0
                     ORDER BY last_used_at DESC, updated_at DESC, origin ASC",
                )?;
                let rows = stmt.query_map([], |r| {
                    Ok(CredentialMeta {
                        cred_id: r.get(0)?,
                        origin: r.get(1)?,
                        host: r.get(2)?,
                        username: r.get(3)?,
                        has_totp: r.get::<_, i64>(4)? != 0,
                        created_at: r.get(5)?,
                        updated_at: r.get(6)?,
                        last_used_at: r.get(7)?,
                        exact_origin: true,
                    })
                })?;
                let mut out = Vec::new();
                for r in rows {
                    let item = r?;
                    if q.is_empty()
                        || item.origin.to_ascii_lowercase().contains(&q)
                        || item.username.to_ascii_lowercase().contains(&q)
                    {
                        out.push(item);
                    }
                }
                Ok(out)
            })
            .map_err(|e| e.to_string())
    }

    /// Match candidate credentials for `url` without decrypting secrets.
    /// Enforces protocol anti-downgrade (`https://` credentials never match `http://`).
    pub fn match_for_url(
        &self,
        url: &str,
        include_subdomain_matches: bool,
    ) -> Result<Vec<CredentialMeta>, String> {
        let Some((target_origin, target_host, _)) = normalize_credential_origin(url) else {
            return Ok(Vec::new());
        };
        let target_is_https = target_origin.starts_with("https://");
        let target_root = registrable_root_domain(&target_host);

        let all = self.list_credentials(None)?;
        let mut exact = Vec::new();
        let mut sibling = Vec::new();
        for mut item in all {
            let cred_is_https = item.origin.starts_with("https://");
            // Hard anti-downgrade gate: HTTPS credential NEVER matches plain HTTP!
            if cred_is_https && !target_is_https {
                continue;
            }
            if item.origin == target_origin {
                item.exact_origin = true;
                exact.push(item);
            } else if include_subdomain_matches
                && target_is_https
                && cred_is_https
                && !target_root.is_empty()
                && registrable_root_domain(&item.host) == target_root
            {
                item.exact_origin = false;
                sibling.push(item);
            }
        }
        exact.extend(sibling);
        Ok(exact)
    }

    /// Decrypt and return secret payload for explicit user-approved autofill or copy.
    /// Enforces top-frame origin & cross-origin `<iframe>` anti-phishing checks.
    pub fn reveal_secret(
        &self,
        cred_id: &str,
        top_frame_url: Option<&str>,
        frame_origin: Option<&str>,
        allow_subdomain: bool,
    ) -> Result<Value, String> {
        let key = self
            .ensure_key(false)?
            .ok_or_else(|| "密码库尚未初始化或已锁定".to_string())?;
        let (ke, km) = key.derive_credential_keys();

        let (origin, host, username, blob): (String, String, String, Vec<u8>) = self
            .db
            .with_conn(|conn| {
                conn.query_row(
                    "SELECT origin, host, username, secret_blob
                     FROM vault_credentials
                     WHERE cred_id = ?1 AND deleted_at <= 0.0",
                    params![cred_id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .optional()
            })
            .map_err(|e| e.to_string())?
            .ok_or_else(|| format!("未找到凭据 `{cred_id}`"))?;

        // When invoked for WebView autofill (`top_frame_url` provided), enforce
        // authoritative origin, anti-downgrade, and cross-origin iframe checks!
        if let Some(top_url) = top_frame_url.filter(|s| !s.trim().is_empty()) {
            let (top_origin, top_host, _) = normalize_credential_origin(top_url)
                .ok_or_else(|| format!("当前页面不支持自动填充: {top_url}"))?;

            if let Some(fo) = frame_origin.filter(|s| !s.trim().is_empty()) {
                let (norm_fo, _, _) = normalize_credential_origin(fo)
                    .ok_or_else(|| "拒绝在非标准子框架内填充密码".to_string())?;
                if norm_fo != top_origin {
                    return Err(format!(
                        "已拦截跨源 iframe 密码填充（顶层 {top_origin} vs 子框架 {norm_fo}）"
                    ));
                }
            }

            if origin.starts_with("https://") && !top_origin.starts_with("https://") {
                return Err(format!(
                    "已拦截协议降级填充（凭据要求 {origin}，当前页面为 {top_origin}）"
                ));
            }

            if origin != top_origin {
                let same_root = allow_subdomain
                    && origin.starts_with("https://")
                    && top_origin.starts_with("https://")
                    && registrable_root_domain(&host) == registrable_root_domain(&top_host);
                if !same_root {
                    return Err(format!(
                        "已拦截跨域名密码填充（凭据归属 {origin}，当前页面为 {top_origin}）"
                    ));
                }
            }
        }

        let aad = cred_aad(cred_id, &origin, &username);
        let pt = aead_open(&ke, &km, &aad, &blob)?;
        let secret: CredentialSecretPayload =
            serde_json::from_slice(&pt).map_err(|e| format!("解析密码密文载荷失败: {e}"))?;

        let now = now_sec();
        let _ = self.db.with_conn(|conn| {
            conn.execute(
                "UPDATE vault_credentials SET last_used_at = ?2 WHERE cred_id = ?1",
                params![cred_id, now],
            )
        });

        let totp_info = if !secret.totp.is_empty() {
            generate_totp(&secret.totp, now as u64).ok()
        } else {
            None
        };

        Ok(json!({
            "ok": true,
            "cred_id": cred_id,
            "origin": origin,
            "username": username,
            "password": secret.password,
            "has_totp": !secret.totp.is_empty(),
            "totp_code": totp_info.as_ref().map(|t| t.code.clone()).unwrap_or_default(),
            "totp_remaining": totp_info.as_ref().map(|t| t.remaining_sec).unwrap_or(0),
            "notes": secret.notes,
            "history_count": secret.history.len(),
        }))
    }

    /// Import credentials from Chrome / Edge / Firefox / Safari / Bitwarden / 1Password CSV.
    pub fn import_csv(&self, csv_text: &str) -> Result<Value, String> {
        let rows = parse_rfc4180_csv(csv_text);
        if rows.len() < 2 {
            return Err("CSV 内容为空或缺少数据行".to_string());
        }
        let header: Vec<String> = rows[0]
            .iter()
            .map(|h| h.trim().trim_start_matches('\u{feff}').to_ascii_lowercase())
            .collect();

        let find_col = |candidates: &[&str]| -> Option<usize> {
            for &cand in candidates {
                if let Some(idx) = header.iter().position(|h| h == cand) {
                    return Some(idx);
                }
            }
            None
        };

        let url_col = find_col(&["url", "login_uri", "website", "origin", "hostname"])
            .ok_or_else(|| "CSV 表头未找到 URL 列 (支持 url / login_uri / website)".to_string())?;
        let user_col = find_col(&["username", "login_username", "user", "account", "login"]);
        let pass_col = find_col(&["password", "login_password", "pass"])
            .ok_or_else(|| "CSV 表头未找到 Password 列".to_string())?;
        let totp_col = find_col(&["otpauth", "login_totp", "totp", "otp"]);
        let note_col = find_col(&["note", "notes", "extra"]);

        let mut imported = 0usize;
        let mut skipped = 0usize;
        for row in &rows[1..] {
            let get = |idx_opt: Option<usize>| -> &str {
                idx_opt
                    .and_then(|i| row.get(i))
                    .map(|s| s.as_str())
                    .unwrap_or("")
            };
            let raw_url = get(Some(url_col)).trim();
            let raw_pass = get(Some(pass_col));
            if raw_url.is_empty() || raw_pass.is_empty() {
                skipped += 1;
                continue;
            }
            let raw_user = get(user_col).trim();
            let raw_totp = get(totp_col).trim();
            let raw_note = get(note_col).trim();
            let totp_opt = if raw_totp.is_empty() {
                None
            } else {
                Some(raw_totp)
            };
            let note_opt = if raw_note.is_empty() {
                None
            } else {
                Some(raw_note)
            };

            match self.save_credential(raw_url, raw_user, raw_pass, totp_opt, note_opt) {
                Ok(_) => imported += 1,
                Err(_) => skipped += 1,
            }
        }

        Ok(json!({
            "ok": true,
            "imported": imported,
            "skipped": skipped,
        }))
    }

    // -----------------------------------------------------------------------
    // Internal Sync Export & Merge Helpers (decrypted in RAM only inside bundle)
    // -----------------------------------------------------------------------

    pub(crate) fn export_records_for_sync(&self, key: &MasterKey) -> Result<(Vec<Value>, Vec<Value>), String> {
        let (ke, km) = key.derive_credential_keys();
        self.db
            .with_conn(|conn| {
                let mut creds = Vec::new();
                let mut stmt = conn.prepare(
                    "SELECT cred_id, origin, host, username, secret_blob, created_at, updated_at, last_used_at, deleted_at, device_id
                     FROM vault_credentials",
                )?;
                let rows = stmt.query_map([], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, Vec<u8>>(4)?,
                        r.get::<_, f64>(5)?,
                        r.get::<_, f64>(6)?,
                        r.get::<_, f64>(7)?,
                        r.get::<_, f64>(8)?,
                        r.get::<_, String>(9)?,
                    ))
                })?;
                for row in rows {
                    let (cid, orig, host, user, blob, c_at, u_at, lu_at, d_at, dev) = row?;
                    if d_at > 0.0 {
                        creds.push(json!({
                            "cred_id": cid,
                            "origin": orig,
                            "host": host,
                            "username": user,
                            "created_at": c_at,
                            "updated_at": u_at,
                            "last_used_at": lu_at,
                            "deleted_at": d_at,
                            "device_id": dev,
                        }));
                    } else if !blob.is_empty() {
                        let aad = cred_aad(&cid, &orig, &user);
                        if let Ok(pt) = aead_open(&ke, &km, &aad, &blob) {
                            if let Ok(sec) = serde_json::from_slice::<CredentialSecretPayload>(&pt) {
                                creds.push(json!({
                                    "cred_id": cid,
                                    "origin": orig,
                                    "host": host,
                                    "username": user,
                                    "secret": sec,
                                    "created_at": c_at,
                                    "updated_at": u_at,
                                    "last_used_at": lu_at,
                                    "deleted_at": 0.0,
                                    "device_id": dev,
                                }));
                            }
                        }
                    }
                }

                let mut nevers = Vec::new();
                let mut nstmt = conn.prepare(
                    "SELECT origin, updated_at, deleted_at, device_id FROM vault_never_save",
                )?;
                let nrows = nstmt.query_map([], |r| {
                    Ok(json!({
                        "origin": r.get::<_, String>(0)?,
                        "updated_at": r.get::<_, f64>(1)?,
                        "deleted_at": r.get::<_, f64>(2)?,
                        "device_id": r.get::<_, String>(3)?,
                    }))
                })?;
                for nr in nrows {
                    nevers.push(nr?);
                }
                Ok((creds, nevers))
            })
            .map_err(|e| e.to_string())
    }

    pub(crate) fn merge_records_from_sync(
        &self,
        tx: &rusqlite::Transaction<'_>,
        key: &MasterKey,
        creds: &[Value],
        nevers: &[Value],
    ) -> rusqlite::Result<usize> {
        let (ke, km) = key.derive_credential_keys();
        let mut changed = 0usize;

        for item in creds {
            let orig = item.get("origin").and_then(Value::as_str).unwrap_or("");
            let user = item.get("username").and_then(Value::as_str).unwrap_or("");
            if orig.is_empty() {
                continue;
            }
            let cid = item
                .get("cred_id")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| deterministic_cred_id(orig, user));
            let host = item
                .get("host")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .or_else(|| normalize_credential_origin(orig).map(|(_, h, _)| h))
                .unwrap_or_default();
            let inc_u = item.get("updated_at").and_then(Value::as_f64).unwrap_or(0.0);
            let inc_d = item.get("deleted_at").and_then(Value::as_f64).unwrap_or(0.0);
            let inc_c = item.get("created_at").and_then(Value::as_f64).unwrap_or(inc_u);
            let inc_lu = item.get("last_used_at").and_then(Value::as_f64).unwrap_or(0.0);
            let inc_dev = item.get("device_id").and_then(Value::as_str).unwrap_or("");

            let local: Option<(f64, String, f64)> = tx
                .query_row(
                    "SELECT updated_at, device_id, last_used_at FROM vault_credentials WHERE cred_id = ?1",
                    params![cid],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()?;

            let wins = match &local {
                None => true,
                Some((loc_u, loc_dev, _)) => {
                    (inc_u > *loc_u + 1e-6)
                        || ((inc_u - *loc_u).abs() <= 1e-6 && inc_dev > loc_dev.as_str())
                }
            };
            if !wins {
                continue;
            }

            let merged_lu = local.map(|(_, _, lu)| lu.max(inc_lu)).unwrap_or(inc_lu);
            if inc_d > 0.0 {
                tx.execute(
                    "INSERT OR REPLACE INTO vault_credentials
                     (cred_id, origin, host, username, secret_blob, has_totp,
                      created_at, updated_at, last_used_at, deleted_at, device_id)
                     VALUES (?1, ?2, ?3, ?4, X'', 0, ?5, ?6, ?7, ?8, ?9)",
                    params![cid, orig, host, user, inc_c, inc_u, merged_lu, inc_d, inc_dev],
                )?;
                changed += 1;
            } else if let Some(sec_val) = item.get("secret") {
                if let Ok(sec) = serde_json::from_value::<CredentialSecretPayload>(sec_val.clone()) {
                    let has_totp = !sec.totp.is_empty();
                    let aad = cred_aad(&cid, orig, user);
                    let pt = serde_json::to_vec(&sec).unwrap_or_default();
                    let sealed = aead_seal(&ke, &km, &aad, &pt);
                    tx.execute(
                        "INSERT OR REPLACE INTO vault_credentials
                         (cred_id, origin, host, username, secret_blob, has_totp,
                          created_at, updated_at, last_used_at, deleted_at, device_id)
                         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 0.0, ?10)",
                        params![
                            cid,
                            orig,
                            host,
                            user,
                            sealed,
                            if has_totp { 1 } else { 0 },
                            inc_c,
                            inc_u,
                            merged_lu,
                            inc_dev,
                        ],
                    )?;
                    changed += 1;
                }
            }
        }

        for nv in nevers {
            let orig = nv.get("origin").and_then(Value::as_str).unwrap_or("");
            if orig.is_empty() {
                continue;
            }
            let inc_u = nv.get("updated_at").and_then(Value::as_f64).unwrap_or(0.0);
            let inc_d = nv.get("deleted_at").and_then(Value::as_f64).unwrap_or(0.0);
            let inc_dev = nv.get("device_id").and_then(Value::as_str).unwrap_or("");
            let loc: Option<(f64, String)> = tx
                .query_row(
                    "SELECT updated_at, device_id FROM vault_never_save WHERE origin = ?1",
                    params![orig],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            let wins = match loc {
                None => true,
                Some((lu, ldev)) => {
                    (inc_u > lu + 1e-6) || ((inc_u - lu).abs() <= 1e-6 && inc_dev > ldev.as_str())
                }
            };
            if wins {
                tx.execute(
                    "INSERT OR REPLACE INTO vault_never_save (origin, updated_at, deleted_at, device_id)
                     VALUES (?1, ?2, ?3, ?4)",
                    params![orig, inc_u, inc_d, inc_dev],
                )?;
                changed += 1;
            }
        }

        let _ = HashMap::<String, String>::new();
        Ok(changed)
    }
}

fn parse_rfc4180_csv(input: &str) -> Vec<Vec<String>> {
    let mut rows = Vec::new();
    let mut cur_row = Vec::new();
    let mut cur_field = String::new();
    let mut in_quotes = false;
    let mut chars = input.chars().peekable();

    while let Some(ch) = chars.next() {
        if in_quotes {
            if ch == '"' {
                if chars.peek() == Some(&'"') {
                    chars.next();
                    cur_field.push('"');
                } else {
                    in_quotes = false;
                }
            } else {
                cur_field.push(ch);
            }
        } else {
            match ch {
                '"' => in_quotes = true,
                ',' => {
                    cur_row.push(std::mem::take(&mut cur_field));
                }
                '\r' => {
                    if chars.peek() == Some(&'\n') {
                        chars.next();
                    }
                    cur_row.push(std::mem::take(&mut cur_field));
                    if cur_row.iter().any(|f| !f.is_empty()) {
                        rows.push(std::mem::take(&mut cur_row));
                    } else {
                        cur_row.clear();
                    }
                }
                '\n' => {
                    cur_row.push(std::mem::take(&mut cur_field));
                    if cur_row.iter().any(|f| !f.is_empty()) {
                        rows.push(std::mem::take(&mut cur_row));
                    } else {
                        cur_row.clear();
                    }
                }
                _ => cur_field.push(ch),
            }
        }
    }
    if !cur_field.is_empty() || !cur_row.is_empty() {
        cur_row.push(cur_field);
        if cur_row.iter().any(|f| !f.is_empty()) {
            rows.push(cur_row);
        }
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_credential_save_phishing_guards_and_rekey_adoption() {
        let db = BrowserDb::open_in_memory().unwrap();
        let vault = CredentialVault::new(db.clone());

        let seed_b32 = crate::vault::crypto::base32_encode(b"12345678901234567890", true);
        let meta = vault
            .save_credential(
                "https://github.com/login",
                "alice",
                "pw-v1",
                Some(&seed_b32),
                Some("work account"),
            )
            .unwrap();
        assert_eq!(meta.origin, "https://github.com");
        assert!(meta.has_totp);

        // Update password keeps password_history!
        vault
            .save_credential("https://github.com/settings", "alice", "pw-v2", None, None)
            .unwrap();

        // Raw SQLite inspection must NEVER contain plaintext "pw-v2" or "pw-v1"!
        db.with_conn(|conn| {
            let blob: Vec<u8> = conn.query_row(
                "SELECT secret_blob FROM vault_credentials WHERE cred_id = ?1",
                params![meta.cred_id],
                |r| r.get(0),
            )?;
            let raw_lossy = String::from_utf8_lossy(&blob);
            assert!(!raw_lossy.contains("pw-v2"));
            assert!(!raw_lossy.contains("pw-v1"));
            Ok(())
        })
        .unwrap();

        // 1. Exact HTTPS origin reveal succeeds + generates 6-digit TOTP
        let rev = vault
            .reveal_secret(
                &meta.cred_id,
                Some("https://github.com/login"),
                Some("https://github.com"),
                false,
            )
            .unwrap();
        assert_eq!(rev["password"], "pw-v2");
        assert_eq!(rev["history_count"], 1);
        assert_eq!(rev["totp_code"].as_str().unwrap().len(), 6);

        // 2. HTTP protocol downgrade MUST fail!
        assert!(vault.match_for_url("http://github.com/login", true).unwrap().is_empty());
        assert!(vault
            .reveal_secret(&meta.cred_id, Some("http://github.com/login"), None, true)
            .is_err());

        // 3. Cross-origin phishing domain MUST fail!
        assert!(vault
            .reveal_secret(
                &meta.cred_id,
                Some("https://github.com.evil.org/login"),
                None,
                true
            )
            .is_err());

        // 4. Cross-origin iframe MUST fail even when top_frame is github.com!
        assert!(vault
            .reveal_secret(
                &meta.cred_id,
                Some("https://github.com/login"),
                Some("https://ads.evil.org"),
                true
            )
            .is_err());

        // 5. Joining a new MasterKey re-encrypts existing local credentials seamlessly!
        let new_master = MasterKey::generate();
        vault.adopt_master_key(&new_master).unwrap();
        let rev_after = vault
            .reveal_secret(&meta.cred_id, Some("https://github.com/login"), None, false)
            .unwrap();
        assert_eq!(rev_after["password"], "pw-v2");
    }

    #[test]
    fn test_csv_import_chrome_and_bitwarden_formats() {
        let db = BrowserDb::open_in_memory().unwrap();
        let vault = CredentialVault::new(db);
        let csv = "name,url,username,password,note\n\
                   GitHub,https://github.com/login,bob,\"p@ss, \"\"quoted\"\"\",dev\n\
                   Local,http://localhost:3000,admin,local123,\n";
        let res = vault.import_csv(csv).unwrap();
        assert_eq!(res["imported"], 2);
        let list = vault.list_credentials(Some("github")).unwrap();
        assert_eq!(list.len(), 1);
        let rev = vault
            .reveal_secret(&list[0].cred_id, Some("https://github.com"), None, false)
            .unwrap();
        assert_eq!(rev["password"], "p@ss, \"quoted\"");
    }
}
