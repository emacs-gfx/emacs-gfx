//! Layer 0 (`L0`): Unified Identity & State Substrate (`OriginVault` + SQLite WAL).
//!
//! Provides a single location-transparent identity authority across:
//!   1. Local GUI WebViews (`WKWebView`, `WebKitGTK`, `WebView2`),
//!   2. Headless native host instances (`egfx-browser-host`), and
//!   3. Fast-path server HTTP executors (`ureq` / downloader).

pub mod cookie_http;
pub mod credentials;
pub mod crypto;
pub mod schema;
pub mod sync_engine;

pub use cookie_http::{
    build_storage_hydration_js, cookie_matches_host, cookie_matches_path, domains_overlap,
    extract_url_parts, filter_cookies_for_url, normalize_cookie_domain_key, normalize_cookie_path,
    parse_set_cookie_headers, synthesize_cookie_header, CookieKey, UrlParts, VaultCookie,
    SESSION_STORAGE_KEY_PREFIX, STORAGE_EXTRACTION_JS,
};
pub use credentials::{
    deterministic_cred_id, normalize_credential_origin, registrable_root_domain, CredentialMeta,
    CredentialSecretPayload, CredentialVault,
};
pub use crypto::{
    aead_open, aead_seal, generate_strong_password, generate_totp, hkdf_sha256, MasterKey,
    TotpCode,
};
pub use schema::{
    bool_field, clean_canonicalize, f64_field, gen_id, generate_token, i64_field, local_hostname,
    normalize_session_id, now_sec, pid_alive, str_field, BrowserDb, OriginBundle, TabUpdateFields,
    VaultCommitSummary, KERNEL_SCHEMA_VERSION, STORE_SCHEMA_VERSION,
};
pub use sync_engine::{
    handle_blind_relay_get, handle_blind_relay_list, handle_blind_relay_put,
    pack_encrypted_bundle, unpack_encrypted_bundle, BundleHeader, SyncConfig, SyncEngine,
};

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn test_bundled_sqlite_fts5_and_trigram_ready() {
        let db = BrowserDb::open_in_memory().expect("in-memory sqlite");
        assert!(db.verify_fts5_trigram_capable().expect("fts5 trigram"));
    }

    #[test]
    fn test_cookie_domain_path_and_http_synthesis() {
        let now = 1_700_000_000.0;
        let cookies = vec![
            VaultCookie {
                name: "root_sid".into(),
                value: "v_root".into(),
                domain: ".example.com".into(),
                path: "/".into(),
                expires: 0.0,
                secure: true,
                http_only: true,
                same_site: "Lax".into(),
                session: true,
                updated_at: now,
                vault_seq: 1,
            },
            VaultCookie {
                name: "app_sid".into(),
                value: "v_app".into(),
                domain: "sub.example.com".into(),
                path: "/console".into(),
                expires: now + 3600.0,
                secure: true,
                http_only: true,
                same_site: "Strict".into(),
                session: false,
                updated_at: now,
                vault_seq: 2,
            },
            VaultCookie {
                name: "other".into(),
                value: "evil".into(),
                domain: "badexample.com".into(),
                path: "/".into(),
                expires: 0.0,
                secure: false,
                http_only: false,
                same_site: "".into(),
                session: true,
                updated_at: now,
                vault_seq: 3,
            },
        ];

        // Longest path (`/console`) comes first, label boundary blocks `badexample.com`.
        let hdr = synthesize_cookie_header(
            &cookies,
            "https://sub.example.com/console/jobs?id=7",
            now + 10.0,
        )
        .expect("cookie header");
        assert_eq!(hdr, "app_sid=v_app; root_sid=v_root");

        // Plain HTTP to non-loopback must omit `Secure` cookies.
        assert_eq!(
            synthesize_cookie_header(&cookies, "http://sub.example.com/console", now),
            None
        );
    }

    #[test]
    fn test_vault_tombstones_incognito_isolation_and_set_cookie_rotation() {
        let db = BrowserDb::open_in_memory().unwrap();
        let t0 = now_sec();

        // 1. Ephemeral (incognito) commit must be dropped without touching vault_seq.
        let ephem = db
            .commit_cookies_json(
                "default",
                &[json!({"name": "secret", "value": "x", "domain": "a.com", "updated_at": t0})],
                None,
                true,
            )
            .unwrap();
        assert_eq!(ephem.changed, 0);
        assert_eq!(db.load_cookies("default").unwrap().len(), 0);

        // 2. Normal login commits HttpOnly cookie + Web Storage.
        let c1 = db
            .commit_cookies_json(
                "default",
                &[json!({
                    "name": "sid",
                    "value": "tok_v1",
                    "domain": "127.0.0.1",
                    "path": "/",
                    "httpOnly": true,
                    "updated_at": t0
                })],
                None,
                false,
            )
            .unwrap();
        assert_eq!(c1.changed, 1);

        let s1 = db
            .commit_storage_json(
                "default",
                &json!({
                    "http://127.0.0.1:8080": {
                        "jwt": "eyJ_v1",
                        "__egfx_ss__:tab_nonce": "n42"
                    }
                }),
                false,
                false,
            )
            .unwrap();
        assert_eq!(s1.changed, 1);

        let bundle = db
            .checkout_origin("default", "http://127.0.0.1:8080/dashboard")
            .unwrap();
        assert_eq!(bundle.cookie_header.as_deref(), Some("sid=tok_v1"));
        assert_eq!(bundle.storage_kv.get("jwt").map(String::as_str), Some("eyJ_v1"));
        assert!(bundle
            .document_start_js
            .as_deref()
            .unwrap_or("")
            .contains("sessionStorage.setItem"));

        // 3. Server HTTP response rotates `sid` and deletes `legacy` via Max-Age=0.
        db.commit_http_set_cookies(
            "default",
            "http://127.0.0.1:8080/api/refresh",
            &[
                "sid=tok_v2; Path=/; HttpOnly; Max-Age=7200".to_string(),
                "legacy=dead; Path=/; Max-Age=0".to_string(),
            ],
        )
        .unwrap();

        let bundle2 = db
            .checkout_origin("default", "http://127.0.0.1:8080/dashboard")
            .unwrap();
        assert_eq!(bundle2.cookie_header.as_deref(), Some("sid=tok_v2"));
        assert!(bundle2.vault_seq > bundle.vault_seq);

        // 4. Stale offline peer pushing `legacy` with older `updated_at < deleted_at` is blocked by tombstone!
        db.commit_cookies_json(
            "default",
            &[json!({
                "name": "legacy",
                "value": "zombie",
                "domain": "127.0.0.1",
                "path": "/",
                "updated_at": t0 - 10.0
            })],
            None,
            false,
        )
        .unwrap();
        let bundle3 = db
            .checkout_origin("default", "http://127.0.0.1:8080/dashboard")
            .unwrap();
        assert_eq!(bundle3.cookie_header.as_deref(), Some("sid=tok_v2"));
    }
}
