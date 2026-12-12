//! Layer 3 (`L3`): Server Compute & Intelligence Engine consuming `L2` Structured Streams.
//!
//!   - `memory_store`:   Temporal FTS5 BM25 Web Memory + 64-bit Block Merkle/SimHash revision diffing
//!   - `semantic_diff`:  2-cycle self-learning Noise-Masked Semantic Watcher + Anchor relocation
//!   - `syscall_engine`: Causal Backward-Slicing `WebSyscall` Compiler + Dual-Mode HTTP/WebKit Executor

pub mod memory_store;
pub mod semantic_diff;
pub mod syscall_engine;

pub use memory_store::{MemoryIngestResult, TemporalMemoryStore};
pub use semantic_diff::{
    evaluate_semantic_tick, mask_intrinsic_timestamps_and_tokenize, SemanticWatchEngine,
    WatchCheckOutcome, WatchRuntimeState, WatchTrigger,
};
pub use syscall_engine::{
    compile_trace_to_syscall, SyscallParamSpec, SyscallRunResult, SyscallStepSpec,
    WebSyscallEngine, WebSyscallSpec,
};

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::{TraceEntry, TraceInputSample, TraceRecording, WebIoBus};
    use crate::vault::BrowserDb;
    use crate::webhost::{ResourceGovernorConfig, WebProcessKernel};
    use serde_json::json;
    use std::collections::BTreeMap;
    use std::path::PathBuf;
    use std::sync::Arc;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[test]
    fn test_l3_temporal_memory_fts5_cjk_search_dedup_and_block_diff() {
        let db = BrowserDb::open_in_memory().unwrap();
        let mem = TemporalMemoryStore::new(db).unwrap();

        // 1. Sensitive URLs and incognito tabs must be excluded!
        let login_doc = WebIoBus::enrich_doc_out_payload(json!({
            "url": "https://sso.company.com/login",
            "origin": "https://sso.company.com",
            "title": "SSO Sign In",
            "markdown": "Enter your corporate password",
            "blocks": [{"index": 0, "anchor": {"aria_role": "form"}, "text": "Enter password"}]
        }))
        .unwrap();
        assert_eq!(
            mem.ingest_snapshot("default", &login_doc, false)
                .unwrap()
                .status,
            "skipped_sensitive"
        );

        // 2. Ingest v1 of an architecture doc (with tracking query params stripped!)
        let doc_v1 = WebIoBus::enrich_doc_out_payload(json!({
            "url": "https://docs.internal.dev/arch/web-kernel?utm_source=chat",
            "origin": "https://docs.internal.dev",
            "title": "分布式网页内核设计白皮书",
            "markdown": "# 内核架构\n\n第一层地基采用 SQLite WAL 统一身份金库。\n\n当前吞吐指标：单机延迟 42 ms。",
            "blocks": [
                {"index": 0, "anchor": {"heading_path": ["内核架构"], "aria_role": "paragraph"}, "text": "第一层地基采用 SQLite WAL 统一身份金库。"},
                {"index": 1, "anchor": {"heading_path": ["内核架构"], "key_label": "当前吞吐指标"}, "text": "当前吞吐指标：单机延迟 42 ms。"}
            ]
        }))
        .unwrap();
        let r1 = mem.ingest_snapshot("default", &doc_v1, false).unwrap();
        assert_eq!(r1.status, "created");
        assert_eq!(r1.revision_count, 1);

        // Re-visiting identical content with different `spm` tracking param produces 0 bloat (`unchanged`)!
        let mut doc_v1_dup = doc_v1.clone();
        doc_v1_dup.url = "https://docs.internal.dev/arch/web-kernel?spm=123.456".into();
        let r_dup = mem.ingest_snapshot("default", &doc_v1_dup, false).unwrap();
        assert_eq!(r_dup.status, "unchanged");
        assert_eq!(r_dup.revision_count, 1);

        // 3. Ingest v2 where 1 paragraph changed (`42 ms` -> `9 ms`) and 1 section was added!
        let doc_v2 = WebIoBus::enrich_doc_out_payload(json!({
            "url": "https://docs.internal.dev/arch/web-kernel",
            "origin": "https://docs.internal.dev",
            "title": "分布式网页内核设计白皮书",
            "markdown": "# 内核架构\n\n第一层地基采用 SQLite WAL 统一身份金库。\n\n当前吞吐指标：Rust 内核延迟降至 9 ms。\n\n新增章节：支持双模自适应系统调用执行。",
            "blocks": [
                {"index": 0, "anchor": {"heading_path": ["内核架构"], "aria_role": "paragraph"}, "text": "第一层地基采用 SQLite WAL 统一身份金库。"},
                {"index": 1, "anchor": {"heading_path": ["内核架构"], "key_label": "当前吞吐指标"}, "text": "当前吞吐指标：Rust 内核延迟降至 9 ms。"},
                {"index": 2, "anchor": {"heading_path": ["新增章节"], "aria_role": "paragraph"}, "text": "新增章节：支持双模自适应系统调用执行。"}
            ]
        }))
        .unwrap();
        let r2 = mem.ingest_snapshot("default", &doc_v2, false).unwrap();
        assert_eq!(r2.status, "new_revision");
        assert_eq!(r2.revision_count, 2);

        // 4. FTS5 CJK substring search hits instantly with BM25 ranking & deduplication!
        let hits = mem.search("统一身份金库", 10).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0]["revisions"], 2);
        assert!(hits[0]["snippet"]
            .as_str()
            .unwrap_or("")
            .contains("统一身份金库"));

        // 5. Temporal block diff pinpoints the exact modified metric & newly added block!
        let diff = mem
            .diff_url_revisions("https://docs.internal.dev/arch/web-kernel", None, None)
            .unwrap();
        assert_eq!(diff["has_diff"], true);
        assert_eq!(diff["unchanged_blocks"], 1);
        assert_eq!(diff["modified"].as_array().unwrap().len(), 1);
        assert!(diff["modified"][0]["before"]
            .as_str()
            .unwrap()
            .contains("42 ms"));
        assert!(diff["modified"][0]["after"]
            .as_str()
            .unwrap()
            .contains("9 ms"));
        assert_eq!(diff["added"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn test_l3_two_cycle_noise_masked_semantic_diff_zero_false_alarms() {
        let mut st = WatchRuntimeState::default();
        let trig = WatchTrigger::AnyChange;

        // Tick 0 (Baseline): contains both a relative timestamp AND an online-viewers noisy counter!
        let (fired0, cal0, _, _, _) = evaluate_semantic_tick(
            &mut st,
            &trig,
            "工单状态：审批中 · 更新于 1 分钟前 · 在线围观 1280 人",
            true,
        );
        assert!(!fired0 && cal0);

        // Tick 1 (Calibration): timestamp jumped to `3 分钟前` and online viewers jumped to `1294`!
        // Engine automatically learns that the `1280 -> 1294` slot is dynamic noise!
        let (fired1, cal1, _, _, _) = evaluate_semantic_tick(
            &mut st,
            &trig,
            "工单状态：审批中 · 更新于 3 分钟前 · 在线围观 1294 人",
            true,
        );
        assert!(!fired1 && !cal1);

        // Tick 2..5: Both timestamp (`25 分钟前`, `14:32:10`) AND online counter (`1509`) keep jumping -> 0 FALSE ALARMS!
        let (fired2, _, _, _, _) = evaluate_semantic_tick(
            &mut st,
            &trig,
            "工单状态：审批中 · 更新于 25 分钟前 · 在线围观 1509 人",
            true,
        );
        assert!(!fired2, "must not false-alarm on timestamp + learned counter noise");

        // Tick 6: Real business state transitions (`审批中` -> `已放行`) -> FIRES IMMEDIATELY!
        let (fired3, _, _, _, reason) = evaluate_semantic_tick(
            &mut st,
            &trig,
            "工单状态：已放行 · 更新于 26 分钟前 · 在线围观 1512 人",
            true,
        );
        assert!(fired3);
        assert_eq!(reason, "semantic_content_changed");
    }

    #[tokio::test]
    async fn test_l3_causal_syscall_compiler_two_step_csrf_dag_and_dual_mode_fallback() {
        let app_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .to_path_buf();
        let tmp_dir =
            std::env::temp_dir().join(format!("egfx_compute_test_{}", crate::vault::gen_id("t")));
        let _ = std::fs::create_dir_all(&tmp_dir);

        // Mock upstream web app with:
        //  - `/api/csrf`: requires `Cookie: sid=live_auth` and returns `{"csrf": "csrf_dynamic_998877"}`
        //  - `/api/search?ticket=<ID>`: requires `Cookie: sid=live_auth` AND `X-CSRF-Token: csrf_dynamic_998877`
        //  - `/api/signed?ticket=<ID>`: requires `X-JS-Sign` computed ONLY by page `<script>` (returns 403 to raw HTTP, forcing Mode B WebKit fallback!)
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((mut sk, _)) = listener.accept().await {
                let mut buf = [0u8; 4096];
                let n = sk.read(&mut buf).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let low = req.to_ascii_lowercase();
                let first = req.lines().next().unwrap_or("");
                let authed = req.contains("sid=live_auth");

                let (status, ctype, body) = if first.starts_with("GET /app") {
                    // First-party page defines custom `window.fetch` wrapper injecting `X-JS-Sign: webkit_ok`!
                    (
                        200,
                        "text/html; charset=utf-8",
                        "<!doctype html><html><head><script>\
                         const _origF = window.fetch;\
                         window.fetch = function(u, opts){\
                           opts = opts || {};\
                           opts.headers = Object.assign({}, opts.headers || {}, {'X-JS-Sign': 'webkit_signed_ok'});\
                           return _origF.call(this, u, opts);\
                         };\
                         </script></head><body><h1>App</h1></body></html>"
                            .to_string(),
                    )
                } else if first.starts_with("GET /api/csrf") {
                    if !authed {
                        (401, "application/json", r#"{"err":"no_cookie"}"#.to_string())
                    } else {
                        (
                            200,
                            "application/json",
                            r#"{"csrf":"csrf_tok_live_887766"}"#.to_string(),
                        )
                    }
                } else if first.starts_with("GET /api/search?ticket=") {
                    let ticket = first
                        .split("ticket=")
                        .nth(1)
                        .and_then(|s| s.split_whitespace().next())
                        .unwrap_or("");
                    if !authed || !low.contains("x-csrf-token: csrf_tok_live_887766") {
                        (403, "application/json", r#"{"err":"bad_csrf"}"#.to_string())
                    } else {
                        (
                            200,
                            "application/json",
                            format!(r#"{{"ok":true,"ticket":"{ticket}","fast":true}}"#),
                        )
                    }
                } else if first.starts_with("GET /api/signed?ticket=") {
                    let ticket = first
                        .split("ticket=")
                        .nth(1)
                        .and_then(|s| s.split_whitespace().next())
                        .unwrap_or("");
                    if !authed || !low.contains("x-js-sign: webkit_signed_ok") {
                        (
                            403,
                            "application/json",
                            r#"{"err":"missing_js_sign"}"#.to_string(),
                        )
                    } else {
                        (
                            200,
                            "application/json",
                            format!(r#"{{"ok":true,"ticket":"{ticket}","signed_by_webkit":true}}"#),
                        )
                    }
                } else {
                    (404, "text/plain", "not found".to_string())
                };

                let resp = format!(
                    "HTTP/1.1 {status} OK\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = sk.write_all(resp.as_bytes()).await;
            }
        });

        let db = BrowserDb::open(&tmp_dir).unwrap();
        db.commit_cookies_json(
            "default",
            &[json!({
                "name": "sid",
                "value": "live_auth",
                "domain": "127.0.0.1",
                "path": "/",
                "httpOnly": true,
            })],
            None,
            false,
        )
        .unwrap();

        let engine = WebSyscallEngine::new(db.clone()).unwrap();
        let base_origin = format!("http://127.0.0.1:{port}");

        // 1. Compile a recorded 2-step trace (`/api/csrf` +analytics noise + `/api/search?ticket=DMP-100`)
        let trace = TraceRecording {
            page_url: format!("{base_origin}/app"),
            page_title: "DMP Portal".into(),
            origin: base_origin.clone(),
            inputs: vec![TraceInputSample {
                epoch: 2,
                key: "ticket".into(),
                value: "DMP-100".into(),
                ts: 1.0,
            }],
            entries: vec![
                TraceEntry {
                    seq: 1,
                    gesture_epoch: 1,
                    trigger_gesture: "init".into(),
                    method: "GET".into(),
                    url: format!("{base_origin}/api/csrf"),
                    req_headers: BTreeMap::new(),
                    req_body: String::new(),
                    status: 200,
                    resp_content_type: "application/json".into(),
                    resp_body: r#"{"csrf":"recorded_old_csrf_112233"}"#.into(),
                    ts: 1.0,
                },
                TraceEntry {
                    seq: 2,
                    gesture_epoch: 2,
                    trigger_gesture: "click:查询".into(),
                    method: "GET".into(),
                    url: format!("{base_origin}/api/search?ticket=DMP-100"),
                    req_headers: BTreeMap::from([(
                        "X-CSRF-Token".into(),
                        "recorded_old_csrf_112233".into(),
                    )]),
                    req_body: String::new(),
                    status: 200,
                    resp_content_type: "application/json".into(),
                    resp_body: r#"{"ok":true,"ticket":"DMP-100"}"#.into(),
                    ts: 2.0,
                },
            ],
        };

        let spec = compile_trace_to_syscall("query-ticket", "default", &trace, None).unwrap();
        // Provenance slicer MUST synthesize a 2-step DAG (`step 0: /api/csrf` -> `step 1: /api/search?ticket={{ticket}}`)!
        assert_eq!(spec.steps.len(), 2);
        assert_eq!(spec.params.len(), 1);
        assert_eq!(spec.params[0].name, "ticket");
        engine.save_syscall(&spec).unwrap();

        // Execute with a NEW argument (`ticket = DMP-999`): Mode A Fast-HTTP runs in < 50ms with 0 browser!
        let mut args = BTreeMap::new();
        args.insert("ticket".into(), "DMP-999".into());
        let res_fast = engine
            .execute_syscall("query-ticket", &args, None, None, false, None)
            .await
            .unwrap();
        assert!(res_fast.ok);
        assert_eq!(res_fast.mode_used, "fast-http");
        assert_eq!(res_fast.data["ticket"], "DMP-999");
        assert_eq!(res_fast.data["fast"], true);

        // 2. Test Dual-Mode Automatic Fallback (`403` on Fast-HTTP -> Mode B Live WebKit `window.fetch` succeeds!)
        let kernel = WebProcessKernel::new(
            db.clone(),
            app_root,
            tmp_dir.clone(),
            ResourceGovernorConfig::default(),
            Arc::new(|_| {}),
        );
        if kernel.host.binary_path().is_some() {
            let signed_trace = TraceRecording {
                page_url: format!("{base_origin}/app"),
                page_title: "Signed App".into(),
                origin: base_origin.clone(),
                inputs: vec![TraceInputSample {
                    epoch: 2,
                    key: "ticket".into(),
                    value: "SIG-01".into(),
                    ts: 1.0,
                }],
                entries: vec![TraceEntry {
                    seq: 1,
                    gesture_epoch: 2,
                    trigger_gesture: "click:查签名接口".into(),
                    method: "GET".into(),
                    url: format!("{base_origin}/api/signed?ticket=SIG-01"),
                    req_headers: BTreeMap::new(),
                    req_body: String::new(),
                    status: 200,
                    resp_content_type: "application/json".into(),
                    resp_body: r#"{"ok":true}"#.into(),
                    ts: 1.0,
                }],
            };
            let signed_spec =
                compile_trace_to_syscall("signed-ticket", "default", &signed_trace, None).unwrap();
            engine.save_syscall(&signed_spec).unwrap();

            let mut sargs = BTreeMap::new();
            sargs.insert("ticket".into(), "SIG-777".into());
            let res_fb = engine
                .execute_syscall("signed-ticket", &sargs, None, None, false, Some(&kernel))
                .await
                .unwrap();
            assert!(res_fb.ok);
            assert_eq!(res_fb.mode_used, "webkit-context");
            assert_eq!(res_fb.data["ticket"], "SIG-777");
            assert_eq!(res_fb.data["signed_by_webkit"], true);
            kernel.shutdown().await;
        }

        let _ = std::fs::remove_dir_all(&tmp_dir);
    }
}
