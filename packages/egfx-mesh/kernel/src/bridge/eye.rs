//! Browser Eye (`eye.*`) & CLI Rich Output Projection (`bridge.show`).
//!
//! 1. `BrowserEyeStore`: Gives CLI Coding Agents real-time visual & runtime
//!    eyes into live web pages rendered by `egfx-browser` or `egfx-browser-host`
//!    (JS `console.error` / unhandled rejections, HTTP `4xx/5xx` failures, and
//!    DOM layout overflow geometry audits).
//! 2. `stage_show_payload`: Stages piped stdin HTML/Markdown/SVG/JSON into the
//!    runtime presentation folder so `cat report.html | egfx-mesh show` opens
//!    instantly at 120 FPS inside Emacs.

use crate::vault::{gen_id, now_sec, str_field};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::fs;
use std::path::Path;
use std::sync::Mutex;

const MAX_EYE_EVENTS_PER_PAGE: usize = 64;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PageEyeRecord {
    pub url: String,
    pub title: String,
    pub updated_at: f64,
    pub viewport_width: i64,
    pub viewport_height: i64,
    pub scroll_width: i64,
    pub console_errors: VecDeque<Value>,
    pub network_failures: VecDeque<Value>,
    pub layout_issues: Vec<Value>,
    pub visible_headings: Vec<String>,
}

pub struct BrowserEyeStore {
    pages: Mutex<HashMap<String, PageEyeRecord>>,
}

impl Default for BrowserEyeStore {
    fn default() -> Self {
        Self::new()
    }
}

impl BrowserEyeStore {
    pub fn new() -> Self {
        Self {
            pages: Mutex::new(HashMap::new()),
        }
    }

    pub fn report(&self, payload: &Value) -> Value {
        let url = str_field(payload, "url", "");
        if url.trim().is_empty() {
            return json!({ "ok": false, "error": "missing url" });
        }
        let key = normalize_eye_key(&url);
        let now = now_sec();
        let Ok(mut map) = self.pages.lock() else {
            return json!({ "ok": false });
        };
        let rec = map.entry(key.clone()).or_insert_with(|| PageEyeRecord {
            url: url.clone(),
            ..Default::default()
        });
        rec.url = url;
        let ttl = str_field(payload, "title", "");
        if !ttl.is_empty() {
            rec.title = ttl;
        }
        rec.updated_at = now;
        if let Some(vw) = payload.get("viewport_width").and_then(|v| v.as_i64()) {
            rec.viewport_width = vw;
        }
        if let Some(vh) = payload.get("viewport_height").and_then(|v| v.as_i64()) {
            rec.viewport_height = vh;
        }
        if let Some(sw) = payload.get("scroll_width").and_then(|v| v.as_i64()) {
            rec.scroll_width = sw;
        }

        if let Some(errs) = payload.get("console_errors").and_then(|v| v.as_array()) {
            for e in errs {
                if rec.console_errors.len() >= MAX_EYE_EVENTS_PER_PAGE {
                    rec.console_errors.pop_front();
                }
                rec.console_errors.push_back(e.clone());
            }
        }
        if let Some(single_err) = payload.get("console_error") {
            if rec.console_errors.len() >= MAX_EYE_EVENTS_PER_PAGE {
                rec.console_errors.pop_front();
            }
            rec.console_errors.push_back(single_err.clone());
        }

        if let Some(nets) = payload.get("network_failures").and_then(|v| v.as_array()) {
            for n in nets {
                if rec.network_failures.len() >= MAX_EYE_EVENTS_PER_PAGE {
                    rec.network_failures.pop_front();
                }
                rec.network_failures.push_back(n.clone());
            }
        }

        if let Some(issues) = payload.get("layout_issues").and_then(|v| v.as_array()) {
            rec.layout_issues = issues.clone();
        }
        if let Some(heads) = payload.get("headings").and_then(|v| v.as_array()) {
            rec.visible_headings = heads
                .iter()
                .filter_map(|x| x.as_str().map(String::from))
                .collect();
        }

        json!({
            "ok": true,
            "key": key,
            "console_error_count": rec.console_errors.len(),
            "network_failure_count": rec.network_failures.len(),
            "layout_issue_count": rec.layout_issues.len(),
        })
    }

    pub fn query(&self, filter_url: Option<&str>) -> Value {
        let f = filter_url.unwrap_or("").trim().to_ascii_lowercase();
        let Ok(map) = self.pages.lock() else {
            return json!({ "ok": false });
        };
        let mut matched: Vec<Value> = Vec::new();
        let mut total_console = 0usize;
        let mut total_net = 0usize;
        let mut total_layout = 0usize;

        for (k, rec) in map.iter() {
            if !f.is_empty() && !k.contains(&f) && !rec.url.to_ascii_lowercase().contains(&f) {
                continue;
            }
            let horiz_overflow =
                rec.viewport_width > 0 && rec.scroll_width > rec.viewport_width + 4;
            let layout_n = rec.layout_issues.len() + usize::from(horiz_overflow);
            total_console += rec.console_errors.len();
            total_net += rec.network_failures.len();
            total_layout += layout_n;
            matched.push(json!({
                "url": rec.url,
                "title": rec.title,
                "updated_at": rec.updated_at,
                "healthy": rec.console_errors.is_empty() && rec.network_failures.is_empty() && layout_n == 0,
                "viewport": [rec.viewport_width, rec.viewport_height],
                "scroll_width": rec.scroll_width,
                "horizontal_overflow": horiz_overflow,
                "console_errors": rec.console_errors,
                "network_failures": rec.network_failures,
                "layout_issues": rec.layout_issues,
                "headings": rec.visible_headings,
            }));
        }

        matched.sort_by(|a, b| {
            let ta = a["updated_at"].as_f64().unwrap_or(0.0);
            let tb = b["updated_at"].as_f64().unwrap_or(0.0);
            tb.partial_cmp(&ta).unwrap_or(std::cmp::Ordering::Equal)
        });

        json!({
            "ok": true,
            "healthy": total_console == 0 && total_net == 0 && total_layout == 0,
            "page_count": matched.len(),
            "console_error_count": total_console,
            "network_failure_count": total_net,
            "layout_issue_count": total_layout,
            "pages": matched,
        })
    }

    pub fn clear(&self, filter_url: Option<&str>) -> usize {
        let f = filter_url.unwrap_or("").trim().to_ascii_lowercase();
        let Ok(mut map) = self.pages.lock() else {
            return 0;
        };
        if f.is_empty() {
            let n = map.len();
            map.clear();
            n
        } else {
            let before = map.len();
            map.retain(|k, r| !k.contains(&f) && !r.url.to_ascii_lowercase().contains(&f));
            before - map.len()
        }
    }
}

/// JS snippet executed on demand inside live `egfx-browser` or `egfx-browser-host`
/// to audit layout overflow, broken images, and console errors.
pub const BROWSER_EYE_AUDIT_JS: &str = r#"(function(){
  var vw = window.innerWidth || 0;
  var vh = window.innerHeight || 0;
  var sw = (document.documentElement && document.documentElement.scrollWidth) || 0;
  var issues = [];
  if (vw > 0 && sw > vw + 4) {
    issues.push({kind: "horizontal_overflow", detail: "scrollWidth " + sw + " > viewport " + vw});
  }
  var imgs = document.querySelectorAll("img");
  for (var i = 0; i < imgs.length && issues.length < 20; i++) {
    var im = imgs[i];
    if (im.complete && im.naturalWidth === 0 && im.getAttribute("src")) {
      issues.push({kind: "broken_image", src: im.getAttribute("src")});
    }
  }
  var heads = [];
  var hs = document.querySelectorAll("h1, h2, h3");
  for (var j = 0; j < hs.length && heads.length < 16; j++) {
    var t = (hs[j].innerText || "").trim();
    if (t) heads.push(t.slice(0, 120));
  }
  var errs = (window.__egfxEyeErrors || []).slice(-25);
  var nets = (window.__egfxEyeNetFailures || []).slice(-25);
  return JSON.stringify({
    url: location.href,
    title: document.title || "",
    viewport_width: vw,
    viewport_height: vh,
    scroll_width: sw,
    layout_issues: issues,
    headings: heads,
    console_errors: errs,
    network_failures: nets
  });
})()"#;

fn normalize_eye_key(url: &str) -> String {
    url.trim()
        .split('#')
        .next()
        .unwrap_or(url)
        .trim_end_matches('/')
        .to_ascii_lowercase()
}

pub fn stage_show_payload(
    runtime_dir: &Path,
    content: &str,
    format_hint: Option<&str>,
    title_opt: Option<&str>,
) -> Result<(String, String), String> {
    let dir = runtime_dir.join("present");
    fs::create_dir_all(&dir).map_err(|e| format!("创建展示缓存目录失败: {e}"))?;
    let trimmed = content.trim_start();
    let fmt = format_hint
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            if trimmed.starts_with("<!DOCTYPE")
                || trimmed.starts_with("<!doctype")
                || trimmed.starts_with("<html")
                || trimmed.starts_with("<div")
            {
                "html"
            } else if trimmed.starts_with("<svg") {
                "svg"
            } else if trimmed.starts_with('{') || trimmed.starts_with('[') {
                "json"
            } else {
                "md"
            }
        });

    let title = title_opt
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("Mesh Projection");
    let id = gen_id("show");
    let html_body = match fmt {
        "html" => content.to_string(),
        "svg" => wrap_styled_document(title, content, false),
        "json" => {
            let pretty = serde_json::from_str::<Value>(content)
                .ok()
                .and_then(|v| serde_json::to_string_pretty(&v).ok())
                .unwrap_or_else(|| content.to_string());
            wrap_styled_document(title, &html_escape_basic(&pretty), true)
        }
        _ => wrap_styled_document(title, &html_escape_basic(content), true),
    };

    let file_path = dir.join(format!("{id}.html"));
    fs::write(&file_path, html_body.as_bytes()).map_err(|e| format!("写入展示文件失败: {e}"))?;
    let file_url = format!("file://{}", file_path.to_string_lossy());
    Ok((file_url, file_path.to_string_lossy().to_string()))
}

fn wrap_styled_document(title: &str, inner: &str, preformatted: bool) -> String {
    let body_el = if preformatted {
        format!("<pre>{inner}</pre>")
    } else {
        inner.to_string()
    };
    format!(
        "<!doctype html><html><head><meta charset=\"utf-8\"><title>{t}</title>\
         <style>body{{background:#13151a;color:#e5e9f0;font:16px/1.7 \"PragmataPro\",\"LXGW WenKai\",\"霞鹜文楷\",\"PingFang SC\",sans-serif;max-width:960px;margin:2rem auto;padding:0 1.5rem}}\
         h1{{font-size:1.25rem;color:#88c0d0;border-bottom:1px solid #2a2f3a;padding-bottom:.5rem}}\
         pre{{white-space:pre-wrap;word-break:break-word;font:15px/1.65 \"PragmataPro\",\"LXGW WenKai Mono\",\"霞鹜文楷等宽\",ui-monospace,monospace;background:#1b1f27;padding:1.2rem;border-radius:8px;border:1px solid #2b303c}}</style></head>\
         <body><h1>{t}</h1>{body_el}</body></html>",
        t = html_escape_basic(title)
    )
}

fn html_escape_basic(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_browser_eye_report_query_overflow_and_show_staging() {
        let eye = BrowserEyeStore::new();
        eye.report(&json!({
            "url": "http://localhost:5173/dashboard",
            "title": "Dashboard",
            "viewport_width": 800,
            "viewport_height": 600,
            "scroll_width": 1024,
            "console_errors": [{"level": "error", "message": "TypeError: x is undefined"}],
        }));
        let q = eye.query(Some("5173"));
        assert_eq!(q["healthy"].as_bool(), Some(false));
        assert_eq!(q["console_error_count"].as_u64(), Some(1));
        assert_eq!(q["layout_issue_count"].as_u64(), Some(1));

        let tmp = std::env::temp_dir().join(format!("egfx_show_{}", gen_id("s")));
        let (url, path) =
            stage_show_payload(&tmp, "{\"score\": 99}", Some("json"), Some("Benchmark")).unwrap();
        assert!(url.starts_with("file://"));
        assert!(Path::new(&path).is_file());
        let _ = fs::remove_dir_all(&tmp);
    }
}
