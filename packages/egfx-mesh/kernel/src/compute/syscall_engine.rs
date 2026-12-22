//! Causal `WebSyscall` Compiler & Dual-Mode Adaptive Executor (`L3`):
//!   1. **Compile-time Backward Provenance Slicing (`compile_trace`)**:
//!      Distills an `L2 TraceRecording` into a minimal declarative multi-step DAG
//!      (`WebSyscallSpec`), automatically parameterizing user input values (`{{arg}}`),
//!      linking preceding CSRF / pre-auth token responses (`{{step0_tok}}`), and
//!      flagging dynamic JS signature parameters.
//!   2. **Run-time Dual-Mode Adaptive Execution (`execute_syscall`)**:
//!      - *Fast Path (`< 50 ms`, `0 MB` WebKit RAM)*: Pure-Rust `ureq` (`rustls`) HTTP
//!        execution hydrated directly from `L0 OriginVault`, ingesting `Set-Cookie`
//!        rotations back into `OriginVault`.
//!      - *First-Party WebKit Fallback*: Automatic execution via `window.fetch(...)`
//!        inside an `L1` headless `egfx-browser-host` tab at `spec.page_url` whenever
//!        first-party obfuscated JS signatures or browser TLS context are required.

use crate::bridge::{TraceEntry, TraceRecording};
use crate::vault::{now_sec, BrowserDb};
use crate::webhost::WebProcessKernel;
use rusqlite::{params, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::sync::Arc;
use std::time::Duration;

const DYNAMIC_SIGN_KEYS: &[&str] = &[
    "sign",
    "signature",
    "x-sign",
    "x-signature",
    "wbi",
    "w_rid",
    "x-bogus",
    "a_bogus",
    "x-s",
    "x-t",
];

const SKIP_REQ_HEADERS: &[&str] = &[
    "cookie",
    "host",
    "content-length",
    "connection",
    "accept-encoding",
    "sec-ch-ua",
    "sec-ch-ua-mobile",
    "sec-ch-ua-platform",
    "sec-fetch-dest",
    "sec-fetch-mode",
    "sec-fetch-site",
    "user-agent",
];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyscallParamSpec {
    pub name: String,
    pub default_value: String,
    pub source_label: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StepTokenBinding {
    pub var_name: String,
    pub json_pointer: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyscallStepSpec {
    pub step_index: usize,
    pub method: String,
    pub url_template: String,
    #[serde(default)]
    pub headers_template: BTreeMap<String, String>,
    #[serde(default)]
    pub body_template: String,
    #[serde(default)]
    pub exports: Vec<StepTokenBinding>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WebSyscallSpec {
    pub name: String,
    pub session_id: String,
    pub page_url: String,
    pub origin: String,
    pub description: String,
    pub params: Vec<SyscallParamSpec>,
    pub steps: Vec<SyscallStepSpec>,
    pub has_dynamic_signature: bool,
    pub prefer_browser_context: bool,
    pub created_at: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyscallRunResult {
    pub ok: bool,
    pub name: String,
    pub mode_used: String, // "fast-http" | "webkit-context"
    pub status: u16,
    pub elapsed_ms: f64,
    pub data: Value,
}

/// Compile a recorded `L2 TraceRecording` into a minimal `WebSyscallSpec` via
/// Backward Provenance Slicing.
pub fn compile_trace_to_syscall(
    name: &str,
    session_id: &str,
    trace: &TraceRecording,
    endpoint_filter: Option<&str>,
) -> Result<WebSyscallSpec, String> {
    if trace.entries.is_empty() {
        return Err("录制期间未捕获到任何业务接口请求".into());
    }

    // 1. Score and select the primary terminal business request!
    let max_epoch = trace
        .entries
        .iter()
        .map(|e| e.gesture_epoch)
        .max()
        .unwrap_or(1);

    let target_idx = trace
        .entries
        .iter()
        .enumerate()
        .filter(|(_, e)| {
            endpoint_filter
                .map(|flt| e.url.contains(flt))
                .unwrap_or(true)
        })
        .max_by_key(|(idx, e)| score_trace_entry(e, max_epoch, *idx))
        .map(|(idx, _)| idx)
        .ok_or_else(|| "未找到匹配的终点业务请求".to_string())?;

    let target = &trace.entries[target_idx];

    // 2. Collect unique non-trivial user input samples for taint parameterization (`{{arg}}`).
    let mut input_vars: Vec<(String, String, String)> = Vec::new(); // (param_name, raw_val, label)
    let mut used_names = std::collections::HashSet::new();
    for inp in trace.inputs.iter().rev() {
        let val = inp.value.trim();
        if val.len() < 2 {
            continue;
        }
        if input_vars.iter().any(|(_, v, _)| v == val) {
            continue;
        }
        let base_name = infer_api_param_key(&target.url, &target.req_body, val)
            .unwrap_or_else(|| sanitize_param_name(&inp.key));
        let mut pname = base_name.clone();
        let mut suffix = 2usize;
        while !used_names.insert(pname.clone()) {
            pname = format!("{base_name}_{suffix}");
            suffix += 1;
        }
        input_vars.push((pname, val.to_string(), inp.key.clone()));
    }
    // Sort longer values first so substring replacement never splits a longer token prematurely.
    input_vars.sort_by(|a, b| b.1.len().cmp(&a.1.len()));

    let mut url_tmpl = target.url.clone();
    let mut body_tmpl = target.req_body.clone();
    let mut hdrs_tmpl = filter_replay_headers(&target.req_headers);
    let mut active_params = Vec::new();

    for (pname, raw_val, label) in &input_vars {
        let placeholder = format!("{{{{{pname}}}}}");
        let url_encoded = percent_encode_component(raw_val);
        let mut hit = false;

        if url_tmpl.contains(&url_encoded) {
            url_tmpl = url_tmpl.replace(&url_encoded, &placeholder);
            hit = true;
        }
        if url_tmpl.contains(raw_val) {
            url_tmpl = url_tmpl.replace(raw_val, &placeholder);
            hit = true;
        }
        if !body_tmpl.is_empty() {
            if body_tmpl.contains(&url_encoded) {
                body_tmpl = body_tmpl.replace(&url_encoded, &placeholder);
                hit = true;
            }
            if body_tmpl.contains(raw_val) {
                body_tmpl = body_tmpl.replace(raw_val, &placeholder);
                hit = true;
            }
        }
        if hit {
            active_params.push(SyscallParamSpec {
                name: pname.clone(),
                default_value: raw_val.clone(),
                source_label: label.clone(),
            });
        }
    }

    // 3. Backward Provenance Slicing across preceding requests (`0 .. target_idx`)
    //    to discover multi-step token dependencies (e.g., `/api/csrf` -> `X-CSRF-Token`)!
    let mut prereq_steps: BTreeMap<usize, (TraceEntry, Vec<StepTokenBinding>)> = BTreeMap::new();

    let candidate_tokens = collect_non_input_tokens(&hdrs_tmpl, &url_tmpl, &body_tmpl);
    for (tok_idx, tok_val) in candidate_tokens.into_iter().enumerate() {
        for (pidx, prev) in trace.entries[..target_idx].iter().enumerate().rev() {
            if prev.status < 200 || prev.status >= 300 || prev.resp_body.is_empty() {
                continue;
            }
            if let Ok(resp_json) = serde_json::from_str::<Value>(&prev.resp_body) {
                if let Some(ptr) = find_json_pointer_for_value(&resp_json, &tok_val, "") {
                    let var_name = format!("step{pidx}_tok{tok_idx}");
                    let placeholder = format!("{{{{{var_name}}}}}");
                    for v in hdrs_tmpl.values_mut() {
                        if v.contains(&tok_val) {
                            *v = v.replace(&tok_val, &placeholder);
                        }
                    }
                    if url_tmpl.contains(&tok_val) {
                        url_tmpl = url_tmpl.replace(&tok_val, &placeholder);
                    }
                    if body_tmpl.contains(&tok_val) {
                        body_tmpl = body_tmpl.replace(&tok_val, &placeholder);
                    }
                    let entry = prereq_steps
                        .entry(pidx)
                        .or_insert_with(|| (prev.clone(), Vec::new()));
                    entry.1.push(StepTokenBinding {
                        var_name,
                        json_pointer: ptr,
                    });
                    break;
                }
            }
        }
    }

    // 4. Detect dynamic JS signature keys (`wbi`, `X-Sign`, `a_bogus`, etc.)
    let has_dynamic_sig = detect_dynamic_signature(&target.url, &target.req_headers);

    let mut steps = Vec::with_capacity(prereq_steps.len() + 1);
    for (_, (pre, exports)) in prereq_steps {
        steps.push(SyscallStepSpec {
            step_index: steps.len(),
            method: pre.method.clone(),
            url_template: pre.url.clone(),
            headers_template: filter_replay_headers(&pre.req_headers),
            body_template: pre.req_body.clone(),
            exports,
        });
    }
    steps.push(SyscallStepSpec {
        step_index: steps.len(),
        method: target.method.clone(),
        url_template: url_tmpl,
        headers_template: hdrs_tmpl,
        body_template: body_tmpl,
        exports: Vec::new(),
    });

    Ok(WebSyscallSpec {
        name: name.trim().to_string(),
        session_id: session_id.to_string(),
        page_url: trace.page_url.clone(),
        origin: trace.origin.clone(),
        description: format!(
            "{} {} (from {})",
            target.method,
            target.url.split('?').next().unwrap_or(&target.url),
            if trace.page_title.is_empty() {
                &trace.origin
            } else {
                &trace.page_title
            }
        ),
        params: active_params,
        steps,
        has_dynamic_signature: has_dynamic_sig,
        prefer_browser_context: false,
        created_at: now_sec(),
    })
}

fn score_trace_entry(e: &TraceEntry, max_epoch: u64, idx: usize) -> i64 {
    let mut sc = (idx as i64) * 3;
    if (200..300).contains(&e.status) {
        sc += 100;
    } else {
        sc -= 150;
    }
    if e.gesture_epoch == max_epoch && max_epoch > 1 {
        sc += 180;
    }
    let ct = e.resp_content_type.to_ascii_lowercase();
    if ct.contains("json") || e.resp_body.trim_start().starts_with(['{', '[']) {
        sc += 120;
    }
    if e.method != "GET" && e.method != "OPTIONS" {
        sc += 25;
    }
    sc += (e.resp_body.len().min(8192) / 64) as i64;
    sc
}

fn sanitize_param_name(raw: &str) -> String {
    let mut out = String::new();
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
        } else if (ch == '_' || ch == '-') && !out.ends_with('_') && !out.is_empty() {
            out.push('_');
        }
    }
    let trimmed = out.trim_matches('_');
    if trimmed.is_empty() {
        "q".to_string()
    } else {
        trimmed.to_string()
    }
}

fn filter_replay_headers(src: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for (k, v) in src {
        let low = k.trim().to_ascii_lowercase();
        if low.starts_with(':') || SKIP_REQ_HEADERS.contains(&low.as_str()) {
            continue;
        }
        out.insert(k.trim().to_string(), v.clone());
    }
    out
}

fn collect_non_input_tokens(
    hdrs: &BTreeMap<String, String>,
    url_tmpl: &str,
    body_tmpl: &str,
) -> Vec<String> {
    let mut out = Vec::new();
    for (k, v) in hdrs {
        let low = k.to_ascii_lowercase();
        if (low.contains("csrf")
            || low.contains("token")
            || low.contains("auth")
            || low.contains("nonce"))
            && v.len() >= 8
            && !v.contains("{{")
        {
            let clean = v.strip_prefix("Bearer ").unwrap_or(v).trim();
            if clean.len() >= 8 {
                out.push(clean.to_string());
            }
        }
    }
    if let Some((_, q)) = url_tmpl.split_once('?') {
        for pair in q.split('&') {
            if let Some((k, v)) = pair.split_once('=') {
                let low = k.to_ascii_lowercase();
                if (low.contains("token") || low.contains("csrf") || low.contains("nonce"))
                    && v.len() >= 8
                    && !v.contains("{{")
                {
                    out.push(v.to_string());
                }
            }
        }
    }
    if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(body_tmpl) {
        for (k, v) in map {
            let low = k.to_ascii_lowercase();
            if let Some(vs) = v.as_str() {
                if (low.contains("token") || low.contains("csrf") || low.contains("nonce"))
                    && vs.len() >= 8
                    && !vs.contains("{{")
                {
                    out.push(vs.to_string());
                }
            }
        }
    }
    out
}

fn find_json_pointer_for_value(val: &Value, needle: &str, cur_ptr: &str) -> Option<String> {
    match val {
        Value::String(s) if s == needle => Some(cur_ptr.to_string()),
        Value::Object(map) => {
            for (k, child) in map {
                let escaped = k.replace('~', "~0").replace('/', "~1");
                let next = format!("{cur_ptr}/{escaped}");
                if let Some(found) = find_json_pointer_for_value(child, needle, &next) {
                    return Some(found);
                }
            }
            None
        }
        Value::Array(arr) => {
            for (idx, child) in arr.iter().enumerate().take(16) {
                let next = format!("{cur_ptr}/{idx}");
                if let Some(found) = find_json_pointer_for_value(child, needle, &next) {
                    return Some(found);
                }
            }
            None
        }
        _ => None,
    }
}

fn detect_dynamic_signature(url: &str, hdrs: &BTreeMap<String, String>) -> bool {
    for k in hdrs.keys() {
        let low = k.to_ascii_lowercase();
        if DYNAMIC_SIGN_KEYS.contains(&low.as_str()) {
            return true;
        }
    }
    if let Some((_, q)) = url.split_once('?') {
        for pair in q.split('&') {
            let k = pair.split('=').next().unwrap_or("").to_ascii_lowercase();
            if DYNAMIC_SIGN_KEYS.contains(&k.as_str()) {
                return true;
            }
        }
    }
    false
}

fn percent_encode_component(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            use std::fmt::Write;
            let _ = write!(&mut out, "%{b:02X}");
        }
    }
    out
}

fn render_template(tmpl: &str, vars: &HashMap<String, String>, url_encode_vals: bool) -> String {
    let mut out = tmpl.to_string();
    for (k, v) in vars {
        let token = format!("{{{{{k}}}}}");
        if out.contains(&token) {
            let rep = if url_encode_vals {
                percent_encode_component(v)
            } else {
                v.clone()
            };
            out = out.replace(&token, &rep);
        }
    }
    out
}

/// Persistent `L3` WebSyscall catalog & Dual-Mode Adaptive Executor.
#[derive(Clone)]
pub struct WebSyscallEngine {
    db: BrowserDb,
}

impl WebSyscallEngine {
    pub fn new(db: BrowserDb) -> rusqlite::Result<Self> {
        db.with_conn(|conn| {
            conn.execute_batch(
                "CREATE TABLE IF NOT EXISTS web_syscalls (
                   name TEXT PRIMARY KEY,
                   session_id TEXT NOT NULL DEFAULT 'default',
                   spec_json TEXT NOT NULL,
                   run_count INTEGER NOT NULL DEFAULT 0,
                   last_status INTEGER NOT NULL DEFAULT 0,
                   last_mode TEXT NOT NULL DEFAULT '',
                   last_run_at REAL NOT NULL DEFAULT 0.0,
                   created_at REAL NOT NULL
                 );",
            )?;
            Ok(())
        })?;
        Ok(Self { db })
    }

    pub fn save_syscall(&self, spec: &WebSyscallSpec) -> rusqlite::Result<Value> {
        let spec_str = serde_json::to_string(spec).unwrap_or_else(|_| "{}".into());
        self.db.with_conn(|conn| {
            conn.execute(
                "INSERT OR REPLACE INTO web_syscalls
                   (name, session_id, spec_json, run_count, last_status, last_mode, last_run_at, created_at)
                 VALUES (?1, ?2, ?3,
                   COALESCE((SELECT run_count FROM web_syscalls WHERE name = ?1), 0),
                   COALESCE((SELECT last_status FROM web_syscalls WHERE name = ?1), 0),
                   COALESCE((SELECT last_mode FROM web_syscalls WHERE name = ?1), ''),
                   COALESCE((SELECT last_run_at FROM web_syscalls WHERE name = ?1), 0.0),
                   ?4)",
                params![spec.name, spec.session_id, spec_str, spec.created_at],
            )?;
            Ok(())
        })?;
        Ok(serde_json::to_value(spec).unwrap_or(Value::Null))
    }

    pub fn get_syscall(&self, name: &str) -> rusqlite::Result<Option<WebSyscallSpec>> {
        self.db.with_conn(|conn| {
            let raw: Option<String> = conn
                .query_row(
                    "SELECT spec_json FROM web_syscalls WHERE name = ?1",
                    params![name.trim()],
                    |r| r.get(0),
                )
                .optional()?;
            Ok(raw.and_then(|s| serde_json::from_str::<WebSyscallSpec>(&s).ok()))
        })
    }

    pub fn list_syscalls(&self) -> rusqlite::Result<Vec<Value>> {
        self.db.with_conn(|conn| {
            let mut st = conn.prepare(
                "SELECT name, session_id, spec_json, run_count, last_status, last_mode, last_run_at, created_at
                 FROM web_syscalls ORDER BY created_at DESC",
            )?;
            let rows = st.query_map([], |r| {
                let spec_raw: String = r.get(2)?;
                let spec: Value = serde_json::from_str(&spec_raw).unwrap_or(Value::Null);
                Ok(json!({
                    "name": r.get::<_, String>(0)?,
                    "session_id": r.get::<_, String>(1)?,
                    "description": spec.get("description").cloned().unwrap_or(json!("")),
                    "page_url": spec.get("page_url").cloned().unwrap_or(json!("")),
                    "params": spec.get("params").cloned().unwrap_or(json!([])),
                    "steps_count": spec.get("steps").and_then(|s| s.as_array()).map(|a| a.len()).unwrap_or(1),
                    "has_dynamic_signature": spec.get("has_dynamic_signature").cloned().unwrap_or(json!(false)),
                    "run_count": r.get::<_, i64>(3)?,
                    "last_status": r.get::<_, i64>(4)?,
                    "last_mode": r.get::<_, String>(5)?,
                    "last_run_at": r.get::<_, f64>(6)?,
                    "created_at": r.get::<_, f64>(7)?,
                }))
            })?;
            rows.collect()
        })
    }

    pub fn remove_syscall(&self, name: &str) -> rusqlite::Result<bool> {
        self.db.with_conn(|conn| {
            let n = conn.execute(
                "DELETE FROM web_syscalls WHERE name = ?1",
                params![name.trim()],
            )?;
            Ok(n > 0)
        })
    }

    /// Execute a compiled `WebSyscallSpec` via the Dual-Mode Adaptive Executor:
    /// tries `< 50 ms` Fast-HTTP first (unless `prefer_browser_context`), falling back
    /// automatically to `L1` headless first-party `window.fetch` on auth/signature failure.
    pub async fn execute_syscall(
        &self,
        name: &str,
        args: &BTreeMap<String, String>,
        session_override: Option<&str>,
        proxy_url: Option<&str>,
        force_browser: bool,
        kernel: Option<&Arc<WebProcessKernel>>,
    ) -> Result<SyscallRunResult, String> {
        let spec = self
            .get_syscall(name)
            .map_err(|e| e.to_string())?
            .ok_or_else(|| format!("未找到已编译的 WebSyscall: {name}"))?;

        let sid = session_override.unwrap_or(&spec.session_id).to_string();
        let mut vars: HashMap<String, String> = HashMap::new();
        for p in &spec.params {
            vars.insert(p.name.clone(), p.default_value.clone());
        }
        for (k, v) in args {
            vars.insert(k.clone(), v.clone());
        }

        let t0 = std::time::Instant::now();
        let try_fast_http = !force_browser && !spec.prefer_browser_context;

        if try_fast_http {
            match self
                .run_fast_http_dag(&spec, &sid, &vars, proxy_url.map(String::from))
                .await
            {
                Ok((status, body_val)) if (200..300).contains(&status) => {
                    let elapsed = t0.elapsed().as_secs_f64() * 1000.0;
                    self.record_run_stats(&spec.name, status, "fast-http");
                    return Ok(SyscallRunResult {
                        ok: true,
                        name: spec.name,
                        mode_used: "fast-http".into(),
                        status,
                        elapsed_ms: (elapsed * 10.0).round() / 10.0,
                        data: body_val,
                    });
                }
                Ok((status, body_val)) if kernel.is_none() => {
                    let elapsed = t0.elapsed().as_secs_f64() * 1000.0;
                    self.record_run_stats(&spec.name, status, "fast-http");
                    return Ok(SyscallRunResult {
                        ok: (200..300).contains(&status),
                        name: spec.name,
                        mode_used: "fast-http".into(),
                        status,
                        elapsed_ms: (elapsed * 10.0).round() / 10.0,
                        data: body_val,
                    });
                }
                _ => {
                    // Fall through to first-party WebKit context fallback!
                }
            }
        }

        let Some(kern) = kernel else {
            return Err("Fast-HTTP 执行未通过且无可用 L1 WebKit 内核做真页面兜底".into());
        };

        let (status, body_val) = self
            .run_webkit_context_dag(&spec, &sid, &vars, proxy_url, kern)
            .await?;
        let elapsed = t0.elapsed().as_secs_f64() * 1000.0;
        self.record_run_stats(&spec.name, status, "webkit-context");
        Ok(SyscallRunResult {
            ok: (200..300).contains(&status),
            name: spec.name,
            mode_used: "webkit-context".into(),
            status,
            elapsed_ms: (elapsed * 10.0).round() / 10.0,
            data: body_val,
        })
    }

    async fn run_fast_http_dag(
        &self,
        spec: &WebSyscallSpec,
        session_id: &str,
        initial_vars: &HashMap<String, String>,
        proxy_url: Option<String>,
    ) -> Result<(u16, Value), String> {
        let db = self.db.clone();
        let spec_cp = spec.clone();
        let sid_cp = session_id.to_string();
        let mut vars = initial_vars.clone();

        tokio::task::spawn_blocking(move || {
            let mut builder = ureq::AgentBuilder::new()
                .timeout_connect(Duration::from_secs(6))
                .timeout(Duration::from_secs(20))
                .redirects(5);
            if let Some(px_raw) = &proxy_url {
                if !px_raw.is_empty() {
                    let norm_px = px_raw.replace("socks5h://", "socks5://");
                    if let Ok(px) = ureq::Proxy::new(&norm_px) {
                        builder = builder.proxy(px);
                    }
                }
            }
            let agent = builder.build();

            let mut last_status = 0u16;
            let mut last_json = Value::Null;

            for step in &spec_cp.steps {
                let url = render_template_url(&step.url_template, &vars);
                let body = render_template(&step.body_template, &vars, false);
                let bundle = db
                    .checkout_origin(&sid_cp, &url)
                    .map_err(|e| e.to_string())?;

                let mut req = agent.request(&step.method, &url);
                req = req.set(
                    "User-Agent",
                    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                );
                if !spec_cp.page_url.is_empty() {
                    req = req.set("Referer", &spec_cp.page_url);
                }
                if !spec_cp.origin.is_empty() && step.method != "GET" {
                    req = req.set("Origin", &spec_cp.origin);
                }
                if let Some(ck_hdr) = &bundle.cookie_header {
                    req = req.set("Cookie", ck_hdr);
                }
                for (hk, hv) in &step.headers_template {
                    let rendered_hv = render_template(hv, &vars, false);
                    req = req.set(hk, &rendered_hv);
                }

                let call_res = if body.is_empty()
                    && matches!(step.method.as_str(), "GET" | "HEAD" | "DELETE")
                {
                    req.call()
                } else {
                    req.send_string(&body)
                };

                let (status, set_cookies, resp_text) = match call_res {
                    Ok(resp) => {
                        let st = resp.status();
                        let sc: Vec<String> = resp
                            .all("set-cookie")
                            .into_iter()
                            .map(String::from)
                            .collect();
                        let txt = resp.into_string().unwrap_or_default();
                        (st, sc, txt)
                    }
                    Err(ureq::Error::Status(st, resp)) => {
                        let sc: Vec<String> = resp
                            .all("set-cookie")
                            .into_iter()
                            .map(String::from)
                            .collect();
                        let txt = resp.into_string().unwrap_or_default();
                        (st, sc, txt)
                    }
                    Err(e) => return Err(format!("HTTP 请求失败: {e}")),
                };

                if !set_cookies.is_empty() {
                    let _ = db.commit_http_set_cookies(&sid_cp, &url, &set_cookies);
                }

                let parsed = serde_json::from_str::<Value>(&resp_text)
                    .unwrap_or_else(|_| json!({ "text": resp_text }));

                for exp in &step.exports {
                    if let Some(val) = parsed.pointer(&exp.json_pointer) {
                        let extracted = match val {
                            Value::String(s) => s.clone(),
                            other => other.to_string(),
                        };
                        vars.insert(exp.var_name.clone(), extracted);
                    }
                }

                last_status = status;
                last_json = parsed;
                if !(200..300).contains(&status) {
                    break;
                }
            }

            Ok((last_status, last_json))
        })
        .await
        .map_err(|e| format!("HTTP 线程异常: {e}"))?
    }

    async fn run_webkit_context_dag(
        &self,
        spec: &WebSyscallSpec,
        session_id: &str,
        initial_vars: &HashMap<String, String>,
        proxy_url: Option<&str>,
        kernel: &Arc<WebProcessKernel>,
    ) -> Result<(u16, Value), String> {
        let mut vars = initial_vars.clone();
        let temp_tid = format!("syscall_ctx_{}", spec.name);
        let entry_url = if !spec.page_url.is_empty() {
            &spec.page_url
        } else {
            &spec.origin
        };
        let worker_store = kernel.profile_dir.join("worker-store");
        kernel
            .host
            .spawn_hydrated_tab(
                &self.db,
                session_id,
                &temp_tid,
                entry_url,
                "headless",
                &worker_store,
                None,
                None,
                1.0,
                true,
                proxy_url,
            )
            .await?;

        for _ in 0..120 {
            tokio::time::sleep(Duration::from_millis(60)).await;
            if let Ok(r) = kernel
                .host
                .call(
                    "eval_js",
                    json!({
                        "tab_id": temp_tid,
                        "script": "(location.href !== 'about:blank' && document.readyState === 'complete') ? '1' : '0'"
                    }),
                    3.0,
                )
                .await
            {
                if r.get("value").and_then(|v| v.as_str()) == Some("1") {
                    tokio::time::sleep(Duration::from_millis(60)).await;
                    break;
                }
            }
        }

        let mut last_status = 0u16;
        let mut last_val = Value::Null;

        for step in &spec.steps {
            let url = render_template_url(&step.url_template, &vars);
            let body = render_template(&step.body_template, &vars, false);
            let mut hdrs = serde_json::Map::new();
            for (hk, hv) in &step.headers_template {
                hdrs.insert(hk.clone(), json!(render_template(hv, &vars, false)));
            }

            let fetch_cfg = json!({
                "url": url,
                "method": step.method,
                "headers": Value::Object(hdrs),
                "body": body,
            });
            let cfg_lit = serde_json::to_string(&fetch_cfg).unwrap();
            let js_kick = format!(
                "(function(c){{\
                   window.__egfxScRes = null;\
                   var opts = {{ method: c.method, headers: c.headers, credentials: 'include' }};\
                   if (c.body && c.method !== 'GET' && c.method !== 'HEAD') opts.body = c.body;\
                   fetch(c.url, opts).then(function(r){{\
                     return r.text().then(function(t){{ window.__egfxScRes = JSON.stringify({{status: r.status, body: t}}); }});\
                   }}).catch(function(e){{\
                     window.__egfxScRes = JSON.stringify({{status: 599, body: String(e)}});\
                   }});\
                   return 'started';\
                 }})({cfg_lit})"
            );
            let _ = kernel
                .host
                .call("eval_js", json!({"tab_id": temp_tid, "script": js_kick}), 6.0)
                .await;

            let mut step_raw = String::new();
            for _ in 0..80 {
                tokio::time::sleep(Duration::from_millis(50)).await;
                if let Ok(r) = kernel
                    .host
                    .call(
                        "eval_js",
                        json!({"tab_id": temp_tid, "script": "window.__egfxScRes || ''"}),
                        3.0,
                    )
                    .await
                {
                    let s = r.get("value").and_then(|v| v.as_str()).unwrap_or("");
                    if !s.is_empty() {
                        step_raw = s.to_string();
                        break;
                    }
                }
            }

            let env_obj: Value = serde_json::from_str(&step_raw)
                .unwrap_or_else(|_| json!({"status": 598, "body": ""}));
            let st = env_obj.get("status").and_then(|v| v.as_u64()).unwrap_or(0) as u16;
            let rtxt = env_obj.get("body").and_then(|v| v.as_str()).unwrap_or("");
            let parsed = serde_json::from_str::<Value>(rtxt)
                .unwrap_or_else(|_| json!({ "text": rtxt }));

            for exp in &step.exports {
                if let Some(val) = parsed.pointer(&exp.json_pointer) {
                    let extracted = match val {
                        Value::String(s) => s.clone(),
                        other => other.to_string(),
                    };
                    vars.insert(exp.var_name.clone(), extracted);
                }
            }

            last_status = st;
            last_val = parsed;
            if !(200..300).contains(&st) {
                break;
            }
        }

        let _ = kernel.host.flush_tab_to_vault(&self.db, &temp_tid).await;
        let _ = kernel.host.destroy_tab(&temp_tid).await;
        Ok((last_status, last_val))
    }

    fn record_run_stats(&self, name: &str, status: u16, mode: &str) {
        let now = now_sec();
        let _ = self.db.with_conn(|conn| {
            conn.execute(
                "UPDATE web_syscalls
                 SET run_count = run_count + 1, last_status = ?1, last_mode = ?2, last_run_at = ?3
                 WHERE name = ?4",
                params![status as i64, mode, now, name],
            )?;
            Ok(())
        });
    }
}

fn render_template_url(url_tmpl: &str, vars: &HashMap<String, String>) -> String {
    if let Some((base, q)) = url_tmpl.split_once('?') {
        format!(
            "{}?{}",
            render_template(base, vars, true),
            render_template(q, vars, true)
        )
    } else {
        render_template(url_tmpl, vars, true)
    }
}

/// Infer the actual API query-string or JSON body parameter key whose value matches `raw_val`
/// (e.g. `<input id="q-in">` firing `/api/search?q=kernel` -> parameter `"q"`).
fn infer_api_param_key(url: &str, body: &str, raw_val: &str) -> Option<String> {
    let encoded = percent_encode_component(raw_val);
    if let Some((_, qs)) = url.split_once('?') {
        let qs_no_hash = qs.split('#').next().unwrap_or(qs);
        for pair in qs_no_hash.split('&') {
            if let Some((k, v)) = pair.split_once('=') {
                if !k.is_empty() && (v == raw_val || v == encoded) {
                    return Some(sanitize_param_name(k));
                }
            }
        }
    }
    if !body.is_empty() {
        if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(body) {
            for (k, v) in map {
                if v.as_str() == Some(raw_val) && !k.is_empty() {
                    return Some(sanitize_param_name(&k));
                }
            }
        } else if body.contains('=') {
            for pair in body.split('&') {
                if let Some((k, v)) = pair.split_once('=') {
                    if !k.is_empty() && (v == raw_val || v == encoded) {
                        return Some(sanitize_param_name(k));
                    }
                }
            }
        }
    }
    None
}
