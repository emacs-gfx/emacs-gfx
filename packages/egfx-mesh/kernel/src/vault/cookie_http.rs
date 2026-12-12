//! RFC 6265 cookie domain/path matching, HTTP `Cookie` / `Set-Cookie` codec,
//! and WebKit `document-start` `localStorage` + `sessionStorage` hydration JS.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;

/// Normalized origin components extracted from an HTTP(S) URL.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UrlParts {
    pub scheme: String,
    pub host: String,
    pub port: Option<u16>,
    pub origin: String,
    pub path: String,
}

/// Unique identity key of a cookie inside an `OriginVault` session.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct CookieKey {
    pub domain: String,
    pub path: String,
    pub name: String,
}

/// Canonical cookie record shared across GUI `WKWebView`/`WebKitGTK`/`WebView2`,
/// headless `egfx-browser-host`, and the Rust fast-HTTP syscall executor.
#[derive(Debug, Clone, PartialEq)]
pub struct VaultCookie {
    pub name: String,
    pub value: String,
    pub domain: String,
    pub path: String,
    pub expires: f64,
    pub secure: bool,
    pub http_only: bool,
    pub same_site: String,
    pub session: bool,
    pub updated_at: f64,
    pub vault_seq: i64,
}

impl VaultCookie {
    pub fn key(&self) -> CookieKey {
        CookieKey {
            domain: normalize_cookie_domain_key(&self.domain),
            path: normalize_cookie_path(&self.path),
            name: self.name.clone(),
        }
    }

    pub fn is_expired(&self, now: f64) -> bool {
        !self.session && self.expires > 0.0 && self.expires <= now
    }

    /// Parse a JSON cookie object emitted by Elisp, C `egfx-browser-host`, or Python peers.
    pub fn from_json_value(v: &Value, fallback_host: &str, now: f64) -> Option<Self> {
        let obj = v.as_object()?;
        let name = obj.get("name")?.as_str()?.trim().to_string();
        if name.is_empty() {
            return None;
        }
        let raw_dom = obj
            .get("domain")
            .and_then(|d| d.as_str())
            .unwrap_or("")
            .trim();
        let domain = if raw_dom.is_empty() {
            fallback_host.trim().to_ascii_lowercase()
        } else {
            raw_dom.to_ascii_lowercase()
        };
        if domain.is_empty() {
            return None;
        }
        let path = normalize_cookie_path(
            obj.get("path")
                .and_then(|p| p.as_str())
                .unwrap_or("/"),
        );
        let value = obj
            .get("value")
            .and_then(|x| x.as_str())
            .unwrap_or("")
            .to_string();
        let raw_expires = obj
            .get("expires")
            .and_then(|x| x.as_f64().or_else(|| x.as_i64().map(|i| i as f64)))
            .unwrap_or(0.0);
        let explicit_session = obj
            .get("session")
            .and_then(|x| x.as_bool())
            .unwrap_or(raw_expires <= 0.0);
        let (session, expires) = if explicit_session && raw_expires <= 0.0 {
            (true, 0.0)
        } else if raw_expires > 0.0 {
            (false, raw_expires)
        } else {
            (true, 0.0)
        };
        let secure = obj.get("secure").and_then(|x| x.as_bool()).unwrap_or(false);
        let http_only = obj
            .get("httpOnly")
            .or_else(|| obj.get("http_only"))
            .and_then(|x| x.as_bool())
            .unwrap_or(false);
        let same_site = obj
            .get("sameSite")
            .or_else(|| obj.get("same_site"))
            .and_then(|x| x.as_str())
            .unwrap_or("")
            .to_string();
        let updated_at = obj
            .get("updated_at")
            .and_then(|x| x.as_f64())
            .unwrap_or(now);
        let vault_seq = obj
            .get("vault_seq")
            .and_then(|x| x.as_i64())
            .unwrap_or(0);

        Some(Self {
            name,
            value,
            domain,
            path,
            expires,
            secure,
            http_only,
            same_site,
            session,
            updated_at,
            vault_seq,
        })
    }

    /// Serialize into wire JSON understood identically by Emacs, C `egfx-browser-host`, and peers.
    pub fn to_json_value(&self) -> Value {
        json!({
            "name": self.name,
            "value": self.value,
            "domain": self.domain,
            "path": self.path,
            "expires": if self.session { 0.0 } else { self.expires },
            "session": self.session,
            "secure": self.secure,
            "httpOnly": self.http_only,
            "sameSite": self.same_site,
            "valueLen": self.value.len(),
            "updated_at": self.updated_at,
            "vault_seq": self.vault_seq,
        })
    }
}

pub fn normalize_cookie_domain_key(domain: &str) -> String {
    domain.trim().trim_start_matches('.').to_ascii_lowercase()
}

pub fn normalize_cookie_path(path: &str) -> String {
    let trimmed = path.trim();
    if trimmed.is_empty() || !trimmed.starts_with('/') {
        "/".to_string()
    } else {
        trimmed.to_string()
    }
}

/// Extract `(scheme, host, port, origin, path)` from an `http://` or `https://` URL.
pub fn extract_url_parts(url: &str) -> Option<UrlParts> {
    let u = url.trim();
    let (scheme_raw, rest) = u.split_once("://")?;
    let scheme = scheme_raw.to_ascii_lowercase();
    if scheme != "http" && scheme != "https" {
        return None;
    }
    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    let tail = &rest[authority_end..];

    // Strip optional userinfo@
    let host_port = authority
        .rsplit_once('@')
        .map(|(_, hp)| hp)
        .unwrap_or(authority);
    if host_port.is_empty() {
        return None;
    }

    let (host, port) = if host_port.starts_with('[') {
        // IPv6 literal: [::1]:8080
        let close = host_port.find(']')?;
        let ipv6 = host_port[..=close].to_ascii_lowercase();
        let after = &host_port[close + 1..];
        let p = if let Some(p_str) = after.strip_prefix(':') {
            Some(p_str.parse::<u16>().ok()?)
        } else if after.is_empty() {
            None
        } else {
            return None;
        };
        (ipv6, p)
    } else if let Some((h, p_str)) = host_port.rsplit_once(':') {
        let p = p_str.parse::<u16>().ok()?;
        (h.to_ascii_lowercase(), Some(p))
    } else {
        (host_port.to_ascii_lowercase(), None)
    };

    if host.is_empty() {
        return None;
    }

    let is_default_port = matches!((scheme.as_str(), port), ("http", Some(80)) | ("https", Some(443)));
    let origin = match (port, is_default_port) {
        (Some(p), false) => format!("{scheme}://{host}:{p}"),
        _ => format!("{scheme}://{host}"),
    };

    let raw_path = if tail.is_empty() || !tail.starts_with('/') {
        "/"
    } else {
        let q = tail.find(['?', '#']).unwrap_or(tail.len());
        &tail[..q]
    };
    let path = if raw_path.is_empty() {
        "/".to_string()
    } else {
        raw_path.to_string()
    };

    Some(UrlParts {
        scheme,
        host,
        port,
        origin,
        path,
    })
}

fn is_ip_literal(host: &str) -> bool {
    if host.starts_with('[') && host.ends_with(']') {
        return true;
    }
    host.parse::<std::net::IpAddr>().is_ok()
}

fn is_loopback_host(host: &str) -> bool {
    matches!(host, "localhost" | "127.0.0.1" | "[::1]" | "::1")
}

/// RFC 6265 §5.1.3 domain matching between a stored cookie domain and target request host.
pub fn cookie_matches_host(cookie_domain: &str, request_host: &str) -> bool {
    let req = request_host.trim().trim_start_matches('.').to_ascii_lowercase();
    let raw_cd = cookie_domain.trim().to_ascii_lowercase();
    let cd = raw_cd.trim_start_matches('.');
    if cd.is_empty() || req.is_empty() {
        return false;
    }
    if cd == req {
        return true;
    }
    if is_ip_literal(&req) {
        return false;
    }
    // Both `.example.com` and domain-scoped `example.com` match `sub.example.com`
    // at strict label boundaries.
    if req.len() > cd.len() && req.ends_with(cd) {
        let prefix_len = req.len() - cd.len();
        return req.as_bytes()[prefix_len - 1] == b'.';
    }
    false
}

/// Symmetric domain overlap check used when purging/replacing an active site's cookie set.
pub fn domains_overlap(a: &str, b: &str) -> bool {
    cookie_matches_host(a, b) || cookie_matches_host(b, a)
}

/// RFC 6265 §5.1.4 path matching.
pub fn cookie_matches_path(cookie_path: &str, request_path: &str) -> bool {
    let cp = normalize_cookie_path(cookie_path);
    let rp = if request_path.starts_with('/') {
        request_path
    } else {
        "/"
    };
    if rp == cp {
        return true;
    }
    if rp.starts_with(&cp) {
        if cp.ends_with('/') {
            return true;
        }
        return rp.as_bytes().get(cp.len()) == Some(&b'/');
    }
    false
}

/// Filter all cookies from `vault` applicable to `url` for WebKit pre-hydration.
pub fn filter_cookies_for_url(cookies: &[VaultCookie], url: &str, now: f64) -> Vec<VaultCookie> {
    let Some(parts) = extract_url_parts(url) else {
        return Vec::new();
    };
    let secure_ok = parts.scheme == "https" || is_loopback_host(&parts.host);
    cookies
        .iter()
        .filter(|ck| {
            !ck.is_expired(now)
                && (!ck.secure || secure_ok)
                && cookie_matches_host(&ck.domain, &parts.host)
        })
        .cloned()
        .collect()
}

/// Build an RFC 6265 §5.4 `Cookie:` HTTP request header for `url` from `cookies`.
pub fn synthesize_cookie_header(cookies: &[VaultCookie], url: &str, now: f64) -> Option<String> {
    let parts = extract_url_parts(url)?;
    let secure_ok = parts.scheme == "https" || is_loopback_host(&parts.host);
    let mut matched: Vec<&VaultCookie> = cookies
        .iter()
        .filter(|ck| {
            !ck.is_expired(now)
                && (!ck.secure || secure_ok)
                && cookie_matches_host(&ck.domain, &parts.host)
                && cookie_matches_path(&ck.path, &parts.path)
        })
        .collect();
    if matched.is_empty() {
        return None;
    }
    // Longer paths first, then earlier/older deterministic ordering.
    matched.sort_by(|a, b| {
        b.path
            .len()
            .cmp(&a.path.len())
            .then_with(|| a.name.cmp(&b.name))
    });
    let mut seen = std::collections::HashSet::new();
    let mut pairs = Vec::with_capacity(matched.len());
    for ck in matched {
        if seen.insert(ck.name.as_str()) {
            pairs.push(format!("{}={}", ck.name, ck.value));
        }
    }
    if pairs.is_empty() {
        None
    } else {
        Some(pairs.join("; "))
    }
}

/// Default cookie path per RFC 6265 §5.1.4 when `Set-Cookie` omits `Path`.
fn default_cookie_path(request_path: &str) -> String {
    if !request_path.starts_with('/') {
        return "/".to_string();
    }
    match request_path.rfind('/') {
        Some(0) | None => "/".to_string(),
        Some(idx) => request_path[..idx].to_string(),
    }
}

/// Parse HTTP `Set-Cookie` headers returned from `request_url`, producing
/// `(upserted_cookies, deleted_tombstone_keys)`.
pub fn parse_set_cookie_headers(
    headers: &[String],
    request_url: &str,
    now: f64,
) -> (Vec<VaultCookie>, Vec<CookieKey>) {
    let Some(parts) = extract_url_parts(request_url) else {
        return (Vec::new(), Vec::new());
    };
    let mut upserts = Vec::new();
    let mut deletes = Vec::new();

    for raw in headers {
        let line = raw.trim();
        if line.is_empty() {
            continue;
        }
        let mut segments = line.split(';');
        let Some(first) = segments.next() else {
            continue;
        };
        let Some((raw_name, raw_val)) = first.split_once('=') else {
            continue;
        };
        let name = raw_name.trim().to_string();
        if name.is_empty() {
            continue;
        }
        let value = raw_val.trim().to_string();

        let mut domain = parts.host.clone();
        let mut path = default_cookie_path(&parts.path);
        let mut secure = false;
        let mut http_only = false;
        let mut same_site = String::new();
        let mut max_age: Option<i64> = None;
        let mut expired_explicitly = false;

        let mut domain_rejected = false;
        for attr in segments {
            let attr = attr.trim();
            if attr.is_empty() {
                continue;
            }
            if let Some((k, v)) = attr.split_once('=') {
                let k_low = k.trim().to_ascii_lowercase();
                let v_trim = v.trim();
                match k_low.as_str() {
                    "domain" => {
                        let cand = v_trim.trim_start_matches('.').to_ascii_lowercase();
                        if cand.is_empty() {
                            continue;
                        }
                        // Reject cross-domain cookie injection (`evil.com` setting `bank.com`).
                        if !cookie_matches_host(&cand, &parts.host) {
                            domain_rejected = true;
                            break;
                        }
                        domain = format!(".{cand}");
                    }
                    "path" => {
                        if v_trim.starts_with('/') {
                            path = v_trim.to_string();
                        }
                    }
                    "max-age" => {
                        if let Ok(sec) = v_trim.parse::<i64>() {
                            max_age = Some(sec);
                        }
                    }
                    "expires" => {
                        // Fast check for epoch-0 deletion markers (`1970`, `1969`, `0`).
                        if v_trim == "0" || v_trim.contains("1970") || v_trim.contains("1969") {
                            expired_explicitly = true;
                        }
                    }
                    "samesite" => {
                        same_site = v_trim.to_string();
                    }
                    _ => {}
                }
            } else {
                match attr.to_ascii_lowercase().as_str() {
                    "secure" => secure = true,
                    "httponly" => http_only = true,
                    _ => {}
                }
            }
        }

        if domain_rejected {
            continue;
        }

        if let Some(sec) = max_age {
            if sec <= 0 {
                deletes.push(CookieKey {
                    domain: normalize_cookie_domain_key(&domain),
                    path: normalize_cookie_path(&path),
                    name,
                });
                continue;
            }
            upserts.push(VaultCookie {
                name,
                value,
                domain,
                path,
                expires: now + (sec as f64),
                secure,
                http_only,
                same_site,
                session: false,
                updated_at: now,
                vault_seq: 0,
            });
        } else if expired_explicitly {
            deletes.push(CookieKey {
                domain: normalize_cookie_domain_key(&domain),
                path: normalize_cookie_path(&path),
                name,
            });
        } else {
            upserts.push(VaultCookie {
                name,
                value,
                domain,
                path,
                expires: 0.0,
                secure,
                http_only,
                same_site,
                session: true,
                updated_at: now,
                vault_seq: 0,
            });
        }
    }

    (upserts, deletes)
}

/// Prefix used to multiplex `sessionStorage` keys alongside `localStorage` in `OriginVault`
/// (1:1 compatible with `egfx-browser-app.el`).
pub const SESSION_STORAGE_KEY_PREFIX: &str = "__egfx_ss__:";

/// Build a `document-start` JavaScript snippet hydrating `localStorage` and `sessionStorage`
/// for `target_url` before any first-party page script executes.
pub fn build_storage_hydration_js(
    origins_map: &BTreeMap<String, BTreeMap<String, String>>,
    target_url: &str,
) -> Option<String> {
    let parts = extract_url_parts(target_url)?;
    let kv = origins_map.get(&parts.origin)?;
    if kv.is_empty() {
        return None;
    }
    let origin_lit = serde_json::to_string(&parts.origin).ok()?;
    let kv_lit = serde_json::to_string(kv).ok()?;
    Some(format!(
        "(function(){{try{{if(location.origin!=={origin_lit})return;\
         var d={kv_lit},k,v;\
         for(k in d){{if(!Object.prototype.hasOwnProperty.call(d,k))continue;v=d[k];\
         if(k.indexOf('__egfx_ss__:')===0){{sessionStorage.setItem(k.slice(12),v);}}\
         else{{localStorage.setItem(k,v);}}}}}}catch(_e){{}}}})();"
    ))
}

/// JavaScript snippet evaluated inside a live WebView (`WKWebView` / `egfx-browser-host`)
/// to snapshot current `origin`, `localStorage`, and `sessionStorage` back into `OriginVault`.
pub const STORAGE_EXTRACTION_JS: &str = r#"(function(){
  try {
    if (!location || !/^https?:$/.test(location.protocol)) return "{}";
    var out = {}, count = 0, i, k, v;
    for (i = 0; i < localStorage.length && count < 128; i++) {
      k = localStorage.key(i);
      if (!k || k.indexOf("__egfx_") === 0) continue;
      v = localStorage.getItem(k);
      if (typeof v === "string" && v.length <= 32768) { out[k] = v; count++; }
    }
    for (i = 0; i < sessionStorage.length && count < 128; i++) {
      k = sessionStorage.key(i);
      if (!k || k.indexOf("__egfx_") === 0) continue;
      v = sessionStorage.getItem(k);
      if (typeof v === "string" && v.length <= 32768) { out["__egfx_ss__:" + k] = v; count++; }
    }
    var res = {};
    res[location.origin] = out;
    return JSON.stringify(res);
  } catch (_e) {
    return "{}";
  }
})()"#;
