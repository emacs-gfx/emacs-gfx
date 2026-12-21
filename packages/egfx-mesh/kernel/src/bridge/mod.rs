//! Layer 2 (`L2`): Universal Web Structured I/O Bus (`doc_out`, `net_trace`, `act_in`, `gate_probe`).
//!
//! Turns an opaque browser page (whether executing in local GUI WebView or server
//! headless `egfx-browser-host`) into three deterministic structured descriptors,
//! enriched with 64-bit FNV-1a Merkle block hashes and 64-bit CJK/Latin SimHash fingerprints.

pub mod eye;
pub mod scripts;

use crate::webhost::{HostSupervisor, WebProcessKernel};
pub use scripts::{AssetManifest, IoScriptBundle};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;

// ---------------------------------------------------------------------------
// Deterministic 64-bit FNV-1a, Block Merkle Tree, and CJK/Latin SimHash
// ---------------------------------------------------------------------------

pub const FNV1A_64_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
pub const FNV1A_64_PRIME: u64 = 0x0100_0000_01b3;

pub fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut h = FNV1A_64_OFFSET;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(FNV1A_64_PRIME);
    }
    h
}

pub fn format_hex64(v: u64) -> String {
    format!("{v:016x}")
}

/// Compute a 64-bit Locality-Sensitive SimHash over mixed CJK character bigrams
/// and ASCII/Latin lowercase word shingles for near-duplicate & version-drift scoring.
pub fn simhash_64(text: &str) -> u64 {
    let mut weights = [0i32; 64];
    let mut has_features = false;

    let mut ascii_word = String::new();
    let mut prev_cjk: Option<char> = None;

    let mut add_token = |tok: &str| {
        if tok.is_empty() {
            return;
        }
        has_features = true;
        let h = fnv1a_64(tok.as_bytes());
        for bit in 0..64 {
            if (h & (1u64 << bit)) != 0 {
                weights[bit] += 1;
            } else {
                weights[bit] -= 1;
            }
        }
    };

    for ch in text.chars() {
        if ch.is_ascii_alphanumeric() {
            ascii_word.push(ch.to_ascii_lowercase());
            prev_cjk = None;
        } else {
            if ascii_word.len() >= 2 {
                add_token(&ascii_word);
            }
            ascii_word.clear();
            if is_cjk_char(ch) {
                let mut single = [0u8; 4];
                add_token(ch.encode_utf8(&mut single));
                if let Some(p) = prev_cjk {
                    let mut bigram = String::with_capacity(8);
                    bigram.push(p);
                    bigram.push(ch);
                    add_token(&bigram);
                }
                prev_cjk = Some(ch);
            } else if !ch.is_whitespace() {
                prev_cjk = None;
            }
        }
    }
    if ascii_word.len() >= 2 {
        add_token(&ascii_word);
    }

    if !has_features {
        return 0;
    }
    let mut out = 0u64;
    for (bit, &w) in weights.iter().enumerate() {
        if w > 0 {
            out |= 1u64 << bit;
        }
    }
    out
}

pub fn simhash_hamming_distance(a: u64, b: u64) -> u32 {
    (a ^ b).count_ones()
}

fn is_cjk_char(c: char) -> bool {
    let u = c as u32;
    (0x4E00..=0x9FFF).contains(&u)
        || (0x3400..=0x4DBF).contains(&u)
        || (0x3040..=0x30FF).contains(&u)
        || (0xAC00..=0xD7AF).contains(&u)
}

pub fn compute_merkle_root(block_hashes: &[u64]) -> u64 {
    if block_hashes.is_empty() {
        return 0;
    }
    let mut level: Vec<u64> = block_hashes.to_vec();
    while level.len() > 1 {
        let mut next = Vec::with_capacity((level.len() + 1) / 2);
        for pair in level.chunks(2) {
            let left = pair[0];
            let right = if pair.len() == 2 { pair[1] } else { pair[0] };
            let mut buf = [0u8; 16];
            buf[..8].copy_from_slice(&left.to_le_bytes());
            buf[8..].copy_from_slice(&right.to_le_bytes());
            next.push(fnv1a_64(&buf));
        }
        level = next;
    }
    level[0]
}

// ---------------------------------------------------------------------------
// L2 Standard I/O Data Contracts (`doc_out`, `net_trace`, `act_in`, `gate`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SemanticAnchor {
    #[serde(default)]
    pub heading_path: Vec<String>,
    #[serde(default)]
    pub aria_role: String,
    #[serde(default)]
    pub skeleton_sig: String,
    #[serde(default)]
    pub key_label: String,
    #[serde(default)]
    pub quadrant: u8,
    #[serde(default)]
    pub css_hint: String,
}

impl SemanticAnchor {
    /// Multi-dimensional anchor similarity score `[0.0 ..= 1.0]` used by `L3 SemanticDiff`
    /// to automatically relocate a watched card/metric after a site DOM refactor.
    pub fn similarity(&self, other: &Self) -> f64 {
        let mut score = 0.0;
        let mut max_w = 0.0;

        if !self.key_label.is_empty() || !other.key_label.is_empty() {
            max_w += 35.0;
            if !self.key_label.is_empty() && self.key_label == other.key_label {
                score += 35.0;
            }
        }
        if !self.css_hint.is_empty() || !other.css_hint.is_empty() {
            max_w += 25.0;
            if !self.css_hint.is_empty() && self.css_hint == other.css_hint {
                score += 25.0;
            }
        }
        if !self.heading_path.is_empty() || !other.heading_path.is_empty() {
            max_w += 20.0;
            if self.heading_path == other.heading_path {
                score += 20.0;
            } else if self.heading_path.last() == other.heading_path.last()
                && self.heading_path.last().is_some()
            {
                score += 14.0;
            }
        }
        max_w += 12.0;
        if !self.skeleton_sig.is_empty() && self.skeleton_sig == other.skeleton_sig {
            score += 12.0;
        }
        max_w += 5.0;
        if !self.aria_role.is_empty() && self.aria_role == other.aria_role {
            score += 5.0;
        }
        max_w += 3.0;
        if self.quadrant == other.quadrant {
            score += 3.0;
        }
        if max_w <= 0.0 {
            0.0
        } else {
            score / max_w
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SemanticBlock {
    pub index: usize,
    pub anchor: SemanticAnchor,
    pub text: String,
    #[serde(default)]
    pub content_hash: String,
    #[serde(default)]
    pub simhash: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct GateStatus {
    pub blocked: bool,
    pub kind: String,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DocOutSnapshot {
    pub url: String,
    pub origin: String,
    pub title: String,
    pub markdown: String,
    pub blocks: Vec<SemanticBlock>,
    pub root_merkle_hash: String,
    pub doc_simhash: String,
    pub gate: GateStatus,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TraceInputSample {
    pub epoch: u64,
    pub key: String,
    pub value: String,
    pub ts: f64,
}

fn null_as_default<'de, D, T>(deserializer: D) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Default + Deserialize<'de>,
{
    Ok(Option::<T>::deserialize(deserializer)?.unwrap_or_default())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TraceEntry {
    #[serde(default, deserialize_with = "null_as_default")]
    pub seq: u64,
    #[serde(default, deserialize_with = "null_as_default")]
    pub gesture_epoch: u64,
    #[serde(default, deserialize_with = "null_as_default")]
    pub trigger_gesture: String,
    pub method: String,
    pub url: String,
    #[serde(default, deserialize_with = "null_as_default")]
    pub req_headers: BTreeMap<String, String>,
    #[serde(default, deserialize_with = "null_as_default")]
    pub req_body: String,
    pub status: u16,
    #[serde(default, deserialize_with = "null_as_default")]
    pub resp_content_type: String,
    #[serde(default, deserialize_with = "null_as_default")]
    pub resp_body: String,
    #[serde(default, deserialize_with = "null_as_default")]
    pub ts: f64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TraceRecording {
    #[serde(default, deserialize_with = "null_as_default")]
    pub page_url: String,
    #[serde(default, deserialize_with = "null_as_default")]
    pub page_title: String,
    #[serde(default, deserialize_with = "null_as_default")]
    pub origin: String,
    #[serde(default, deserialize_with = "null_as_default")]
    pub inputs: Vec<TraceInputSample>,
    #[serde(default, deserialize_with = "null_as_default")]
    pub entries: Vec<TraceEntry>,
}

/// High-level `L2` Web I/O Bus coordinator driving `doc_out`, `net_trace`, `act_in`, and `gate_probe`.
pub struct WebIoBus {
    pub scripts: IoScriptBundle,
}

impl WebIoBus {
    pub fn new(app_root: impl AsRef<Path>) -> Arc<Self> {
        Arc::new(Self {
            scripts: IoScriptBundle::new(app_root),
        })
    }

    /// Execute an `egfx-io-bus.js` expression against a live tab in `HostSupervisor`,
    /// lazily injecting the JS bundle only on first call.
    pub async fn eval_bus_on_host(
        &self,
        host: &Arc<HostSupervisor>,
        tab_id: &str,
        bus_expr: &str,
        require_clip_engine: bool,
        timeout_sec: f64,
    ) -> Result<Value, String> {
        let fast_probe = self.scripts.fast_call(bus_expr, require_clip_engine);
        let first = host
            .call(
                "eval_js",
                json!({ "tab_id": tab_id, "script": fast_probe }),
                timeout_sec,
            )
            .await?;
        let mut raw_val = first
            .get("value")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();

        let bus_sent = self.scripts.io_bus_sentinel();
        let clip_sent = self.scripts.clip_sentinel();
        if raw_val == bus_sent || raw_val == clip_sent {
            let prefix = if require_clip_engine || raw_val == clip_sent {
                self.scripts.full_bundle()
            } else {
                self.scripts.io_bus_only()
            };
            let full_script = format!("{prefix}\n(function(){{return {bus_expr};}})()");
            let second = host
                .call(
                    "eval_js",
                    json!({ "tab_id": tab_id, "script": full_script }),
                    timeout_sec,
                )
                .await?;
            raw_val = second
                .get("value")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
        }

        serde_json::from_str::<Value>(&raw_val)
            .map_err(|e| format!("解析 L2 I/O 响应失败: {e} (raw={raw_val})"))
    }

    /// Enrich raw `docOut` JSON (from either local Emacs WebView or server `egfx-browser-host`)
    /// with deterministic 64-bit Merkle block hashes and CJK/Latin SimHash fingerprints.
    pub fn enrich_doc_out_payload(raw: Value) -> Result<DocOutSnapshot, String> {
        let url = raw
            .get("url")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let origin = raw
            .get("origin")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let title = raw
            .get("title")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let markdown = raw
            .get("markdown")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let gate: GateStatus = raw
            .get("gate")
            .cloned()
            .and_then(|g| serde_json::from_value(g).ok())
            .unwrap_or_default();

        let mut raw_blocks: Vec<SemanticBlock> = raw
            .get("blocks")
            .cloned()
            .and_then(|b| serde_json::from_value(b).ok())
            .unwrap_or_default();

        let mut block_hashes = Vec::with_capacity(raw_blocks.len());
        for (idx, blk) in raw_blocks.iter_mut().enumerate() {
            blk.index = idx;
            let ch = fnv1a_64(blk.text.as_bytes());
            let sh = simhash_64(&blk.text);
            blk.content_hash = format_hex64(ch);
            blk.simhash = format_hex64(sh);
            block_hashes.push(ch);
        }

        let merkle = compute_merkle_root(&block_hashes);
        let full_text = if !markdown.is_empty() {
            &markdown
        } else {
            &title
        };
        let doc_sh = simhash_64(full_text);

        Ok(DocOutSnapshot {
            url,
            origin,
            title,
            markdown,
            blocks: raw_blocks,
            root_merkle_hash: format_hex64(merkle),
            doc_simhash: format_hex64(doc_sh),
            gate,
        })
    }

    /// Pull `doc_out` from a server-hosted `WebProcess`, automatically escalating to `L1`
    /// `BlockedInput (need_human = true)` if `gate.blocked` is detected!
    pub async fn pull_doc_out_from_kernel(
        &self,
        kernel: &Arc<WebProcessKernel>,
        tab_id: &str,
        max_blocks: usize,
    ) -> Result<DocOutSnapshot, String> {
        kernel.touch(tab_id).await;
        let expr = format!("window.__egfxIoBus.docOut({{\"maxBlocks\":{max_blocks}}})");
        let raw = self
            .eval_bus_on_host(&kernel.host, tab_id, &expr, true, 16.0)
            .await?;
        let snap = Self::enrich_doc_out_payload(raw)?;
        if snap.gate.blocked {
            let _ = kernel
                .mark_blocked_input(tab_id, &snap.gate.kind, &snap.gate.message)
                .await;
        }
        Ok(snap)
    }

    pub async fn start_trace_on_host(
        &self,
        host: &Arc<HostSupervisor>,
        tab_id: &str,
    ) -> Result<Value, String> {
        self.eval_bus_on_host(host, tab_id, "window.__egfxIoBus.startTrace()", false, 8.0)
            .await
    }

    pub async fn stop_trace_on_host(
        &self,
        host: &Arc<HostSupervisor>,
        tab_id: &str,
    ) -> Result<TraceRecording, String> {
        let raw = self
            .eval_bus_on_host(host, tab_id, "window.__egfxIoBus.stopTrace()", false, 10.0)
            .await?;
        serde_json::from_value(raw).map_err(|e| format!("解析 TraceRecording 失败: {e}"))
    }

    pub async fn act_in_on_host(
        &self,
        host: &Arc<HostSupervisor>,
        tab_id: &str,
        cmd: &Value,
    ) -> Result<Value, String> {
        let arg = serde_json::to_string(cmd).map_err(|e| e.to_string())?;
        let expr = format!("window.__egfxIoBus.actIn({arg})");
        self.eval_bus_on_host(host, tab_id, &expr, false, 10.0)
            .await
    }

    pub async fn probe_gate_on_kernel(
        &self,
        kernel: &Arc<WebProcessKernel>,
        tab_id: &str,
    ) -> Result<GateStatus, String> {
        let raw = self
            .eval_bus_on_host(
                &kernel.host,
                tab_id,
                "window.__egfxIoBus.probeGate()",
                false,
                6.0,
            )
            .await?;
        let gate: GateStatus =
            serde_json::from_value(raw).map_err(|e| format!("解析 GateStatus 失败: {e}"))?;
        if gate.blocked {
            let _ = kernel
                .mark_blocked_input(tab_id, &gate.kind, &gate.message)
                .await;
        }
        Ok(gate)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vault::BrowserDb;
    use crate::webhost::{ResourceGovernorConfig, WebProcessKernel, WebProcessState};
    use std::path::PathBuf;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[test]
    fn test_cjk_latin_simhash_locality_and_anchor_relocation_similarity() {
        let v1 = simhash_64(
            "EGFX 分布式网页运行时内核：支持本机 120 FPS 原生渲染与远端无头 WebKit 持续算力协同，更新于 3 分钟前。",
        );
        let v2 = simhash_64(
            "EGFX 分布式网页运行时内核：支持本机 120 FPS 原生渲染与远端无头 WebKit 持续算力协同，更新于 8 分钟前。",
        );
        let completely_diff =
            simhash_64("今日 A 股与期货市场收盘行情简报：沪深两市成交额与板块轮动统计分析。");

        // Minor timestamp drift ("3 分钟前" -> "8 分钟前") has tiny Hamming distance!
        assert!(simhash_hamming_distance(v1, v2) <= 6);
        // Unrelated document has large Hamming distance!
        assert!(simhash_hamming_distance(v1, completely_diff) >= 18);

        // Anchor similarity across CSS class rename refactor:
        let before = SemanticAnchor {
            heading_path: vec!["工单详情".into(), "审批进度".into()],
            aria_role: "status".into(),
            skeleton_sig: "div>span+strong".into(),
            key_label: "当前状态".into(),
            quadrant: 1,
            css_hint: "div.old-card".into(),
        };
        let after_refactor = SemanticAnchor {
            heading_path: vec!["工单详情".into(), "审批进度".into()],
            aria_role: "status".into(),
            skeleton_sig: "div>span+strong".into(),
            key_label: "当前状态".into(),
            quadrant: 1,
            css_hint: "div.new-v2-card".into(),
        };
        assert!(before.similarity(&after_refactor) >= 0.72);
    }

    #[tokio::test]
    async fn test_l2_live_doc_out_causal_net_trace_and_gate_escalation() {
        let app_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .to_path_buf();
        let tmp_dir =
            std::env::temp_dir().join(format!("egfx_bridge_test_{}", crate::vault::gen_id("t")));
        let _ = std::fs::create_dir_all(&tmp_dir);

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((mut sk, _)) = listener.accept().await {
                let mut buf = [0u8; 4096];
                let n = sk.read(&mut buf).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let first_line = req.lines().next().unwrap_or("");
                let (ctype, body) = if first_line.contains("GET /api/ticket?id=DMP-2026") {
                    (
                        "application/json",
                        r#"{"id":"DMP-2026","state":"APPROVED","owner":"geekinney"}"#.to_string(),
                    )
                } else if first_line.contains("GET /login") {
                    (
                        "text/html; charset=utf-8",
                        "<!doctype html><html><head><title>Sign In</title></head>\
                         <body><form><input type=\"password\" name=\"pw\"></form></body></html>"
                            .to_string(),
                    )
                } else {
                    (
                        "text/html; charset=utf-8",
                        "<!doctype html><html><head><title>Ticket Console</title></head><body>\
                         <main><h2>工单查询台</h2>\
                         <p data-testid=\"status-card\">当前状态：待查询</p>\
                         <input id=\"q\" name=\"ticket_id\" value=\"\">\
                         <button id=\"go\" onclick=\"var v=document.getElementById('q').value;fetch('/api/ticket?id='+encodeURIComponent(v),{headers:{'X-Client':'egfx'}}).then(r=>r.json()).then(d=>{document.querySelector('[data-testid=status-card]').textContent='当前状态：'+d.state;});\">查询</button>\
                         </main><img src=\"/noise.png\" onerror=\"\"></body></html>"
                            .to_string(),
                    )
                };
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = sk.write_all(resp.as_bytes()).await;
            }
        });

        let db = BrowserDb::open(&tmp_dir).unwrap();
        let kernel = WebProcessKernel::new(
            db.clone(),
            app_root.clone(),
            tmp_dir.clone(),
            ResourceGovernorConfig::default(),
            Arc::new(|_| {}),
        );
        let io_bus = WebIoBus::new(&app_root);

        if kernel.host.binary_path().is_some() {
            let main_url = format!("http://127.0.0.1:{port}/console");
            db.open_or_append_tab(
                "default",
                &main_url,
                Some("t_io"),
                "",
                "default",
                false,
                true,
                "embedded",
                "",
            )
            .unwrap();
            kernel.promote_bg("t_io", true, None, None).await.unwrap();

            // Wait for page DOM ready
            for _ in 0..25 {
                tokio::time::sleep(Duration::from_millis(60)).await;
                if let Ok(snap) = io_bus.pull_doc_out_from_kernel(&kernel, "t_io", 32).await {
                    if !snap.blocks.is_empty() && snap.title == "Ticket Console" {
                        break;
                    }
                }
            }

            // 1. Verify `net_trace` + `act_in` causal capture!
            let st_res = io_bus.start_trace_on_host(&kernel.host, "t_io").await.unwrap();
            assert_eq!(st_res.get("ok").and_then(|v| v.as_bool()), Some(true));

            io_bus
                .act_in_on_host(
                    &kernel.host,
                    "t_io",
                    &json!({"kind": "fill", "target": "#q", "value": "DMP-2026"}),
                )
                .await
                .unwrap();
            io_bus
                .act_in_on_host(
                    &kernel.host,
                    "t_io",
                    &json!({"kind": "click", "target": "#go"}),
                )
                .await
                .unwrap();

            // Wait for async fetch response
            for _ in 0..25 {
                tokio::time::sleep(Duration::from_millis(50)).await;
                let reg = io_bus
                    .act_in_on_host(
                        &kernel.host,
                        "t_io",
                        &json!({"kind": "extract_region", "target": {"key_label": "当前状态"}}),
                    )
                    .await
                    .unwrap();
                if reg
                    .get("text")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .contains("APPROVED")
                {
                    break;
                }
            }

            let trace = io_bus.stop_trace_on_host(&kernel.host, "t_io").await.unwrap();
            assert!(trace.inputs.iter().any(|i| i.value == "DMP-2026"));
            assert_eq!(trace.entries.len(), 1);
            assert!(trace.entries[0].url.contains("/api/ticket?id=DMP-2026"));
            assert!(trace.entries[0].resp_body.contains("\"APPROVED\""));

            // 2. Verify `doc_out` updated SemanticBlockTree & Merkle hash!
            let doc = io_bus.pull_doc_out_from_kernel(&kernel, "t_io", 32).await.unwrap();
            assert!(!doc.gate.blocked);
            assert!(doc.blocks.iter().any(|b| b.text.contains("APPROVED")));

            // 3. Navigate to `/login` and verify `gate_probe` automatically transitions L1 to `BlockedInput`!
            kernel
                .host
                .call(
                    "load_url",
                    json!({"tab_id": "t_io", "url": format!("http://127.0.0.1:{port}/login")}),
                    5.0,
                )
                .await
                .unwrap();
            for _ in 0..25 {
                tokio::time::sleep(Duration::from_millis(60)).await;
                if let Ok(g) = io_bus.probe_gate_on_kernel(&kernel, "t_io").await {
                    if g.blocked {
                        assert_eq!(g.kind, "login_wall");
                        break;
                    }
                }
            }
            let tab_row = db.get_tab("t_io").unwrap().unwrap();
            assert!(matches!(
                kernel.classify_tab_state(&tab_row).await,
                WebProcessState::BlockedInput { .. }
            ));

            kernel.shutdown().await;
        }

        let _ = std::fs::remove_dir_all(&tmp_dir);
    }
}
