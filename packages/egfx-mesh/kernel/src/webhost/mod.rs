//! Location-Transparent WebProcess Kernel, Resource Governor, and Headless Host Supervisor.

pub mod host_supervisor;

use crate::vault::{
    bool_field, f64_field, i64_field, now_sec, str_field, BrowserDb, TabUpdateFields,
};
pub use host_supervisor::{HostEventCallback, HostFlushReport, HostSupervisor};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use tokio::sync::Mutex;

/// Compile-time algebraic execution state of a `WebProcess` (`L1`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum WebProcessState {
    /// Mounted at 120 FPS in a local GUI client (`0 MB` server RAM).
    ClientNative { owner_client: String },
    /// Actively executing headless on the server inside `egfx-browser-host` 24/7.
    ServerLive {
        pinned_daemon: bool,
        started_at: f64,
        last_touch: f64,
    },
    /// Paused awaiting human intervention (`SIGTTIN` parity: QR / 2FA / dialog / auth).
    BlockedInput {
        kind: String,
        message: String,
        since: f64,
        server_hosted: bool,
    },
    /// Pure SQLite WAL checkpoint + `L0 OriginVault` pointer (`0 MB` RAM everywhere).
    Suspended,
}

#[derive(Debug, Clone)]
pub struct ResourceGovernorConfig {
    pub max_server_live: usize,
    pub transient_idle_ttl_sec: f64,
}

impl Default for ResourceGovernorConfig {
    fn default() -> Self {
        let max_live = std::env::var("EGFX_BROWSER_MAX_SERVER_LIVE")
            .ok()
            .and_then(|s| s.parse::<usize>().ok())
            .filter(|&n| n >= 1)
            .unwrap_or(6);
        Self {
            max_server_live: max_live,
            transient_idle_ttl_sec: 180.0,
        }
    }
}

struct LiveMeta {
    pub session_id: String,
    pub pinned_daemon: bool,
    pub started_at: f64,
    pub last_touch: f64,
}

/// Unified `L1` WebProcess scheduler & lifecycle manager over `BrowserDb` + `HostSupervisor`.
pub struct WebProcessKernel {
    pub db: BrowserDb,
    pub host: Arc<HostSupervisor>,
    pub profile_dir: PathBuf,
    pub governor: ResourceGovernorConfig,
    live_table: Mutex<HashMap<String, LiveMeta>>,
    on_kernel_event: HostEventCallback,
}

impl WebProcessKernel {
    pub fn new(
        db: BrowserDb,
        app_root: PathBuf,
        profile_dir: PathBuf,
        governor: ResourceGovernorConfig,
        on_kernel_event: HostEventCallback,
    ) -> Arc<Self> {
        let ev_cb = Arc::clone(&on_kernel_event);
        let kernel_slot: Arc< std::sync::OnceLock<std::sync::Weak<Self>> > =
            Arc::new(std::sync::OnceLock::new());
        let slot_for_cb = Arc::clone(&kernel_slot);

        let host = HostSupervisor::new(
            app_root,
            Some(45.0),
            Arc::new(move |msg: Value| {
                if let Some(weak) = slot_for_cb.get() {
                    if let Some(k) = weak.upgrade() {
                        let msg_cp = msg.clone();
                        tokio::spawn(async move {
                            k.handle_host_event(msg_cp).await;
                        });
                    }
                }
                ev_cb(msg);
            }),
        );

        let kernel = Arc::new(Self {
            db,
            host,
            profile_dir,
            governor,
            live_table: Mutex::new(HashMap::new()),
            on_kernel_event,
        });
        let _ = kernel_slot.set(Arc::downgrade(&kernel));
        kernel
    }

    /// Derive the authoritative algebraic `WebProcessState` of a tab row.
    pub async fn classify_tab_state(&self, tab: &Value) -> WebProcessState {
        let tid = str_field(tab, "tab_id", "");
        let need_human = bool_field(tab, "need_human");
        let live_guard = self.live_table.lock().await;
        let in_live = live_guard.get(&tid);

        if need_human {
            return WebProcessState::BlockedInput {
                kind: str_field(tab, "act_kind", "human"),
                message: str_field(tab, "act_msg", "Awaiting human verification"),
                since: f64_field(tab, "updated_at", now_sec()),
                server_hosted: in_live.is_some(),
            };
        }
        if let Some(meta) = in_live {
            let _ = &meta.session_id;
            return WebProcessState::ServerLive {
                pinned_daemon: meta.pinned_daemon,
                started_at: meta.started_at,
                last_touch: meta.last_touch,
            };
        }
        let owner = str_field(tab, "owner_client", "");
        if !owner.is_empty() && owner != "worker" {
            WebProcessState::ClientNative {
                owner_client: owner,
            }
        } else {
            WebProcessState::Suspended
        }
    }

    /// List all `WebProcess` descriptors in `session_id` (or across all sessions),
    /// enriched with their live `WebProcessState` (`ps` command backend).
    pub async fn list_processes(&self, session_id: Option<&str>) -> Result<Vec<Value>, String> {
        let tabs = self
            .db
            .list_tabs(session_id)
            .map_err(|e| format!("查询进程表失败: {e}"))?;
        let mut out = Vec::with_capacity(tabs.len());
        for mut t in tabs {
            let st = self.classify_tab_state(&t).await;
            if let Some(obj) = t.as_object_mut() {
                obj.insert(
                    "process_state".to_string(),
                    serde_json::to_value(&st).unwrap_or(Value::Null),
                );
            }
            out.push(t);
        }
        Ok(out)
    }

    /// Promote a tab into `SERVER_LIVE` (`bg`!): runs continuously inside `egfx-browser-host`
    /// even after all GUI clients disconnect, hydrated from `L0 OriginVault` + `tab_checkpoints`,
    /// enforcing the `ResourceGovernor` concurrency cap via LRU checkpointing & suspension.
    pub async fn promote_bg(
        self: &Arc<Self>,
        tab_id: &str,
        pinned_daemon: bool,
        extra_start_js: Option<&str>,
        proxy: Option<&str>,
    ) -> Result<(Value, Vec<String>), String> {
        let tab = self
            .db
            .get_tab(tab_id)
            .map_err(|e| e.to_string())?
            .ok_or_else(|| format!("未找到标签进程: {tab_id}"))?;
        let sid = str_field(&tab, "session_id", "default");
        let url = str_field(&tab, "url", "about:blank");
        let zoom = f64_field(&tab, "zoom", 1.0);
        let muted = bool_field(&tab, "muted");

        // Fast touch if already live!
        {
            let mut tbl = self.live_table.lock().await;
            if let Some(meta) = tbl.get_mut(tab_id) {
                meta.last_touch = now_sec();
                if pinned_daemon {
                    meta.pinned_daemon = true;
                }
                drop(tbl);
                let updated = self
                    .db
                    .get_tab(tab_id)
                    .map_err(|e| e.to_string())?
                    .unwrap_or(tab);
                return Ok((updated, Vec::new()));
            }
        }

        // Enforce `ResourceGovernor` quota before spawning a new WebKit process tree.
        let evicted = self.enforce_quota_for_one_more().await;

        let ckpt = json!({
            "sx": i64_field(&tab, "scroll_x", 0),
            "sy": i64_field(&tab, "scroll_y", 0),
            "ratio": f64_field(&tab, "scroll_ratio", 0.0),
            "mediaTime": f64_field(&tab, "media_time", 0.0),
            "drafts": serde_json::from_str::<Value>(&str_field(&tab, "drafts_json", "{}")).unwrap_or_else(|_| json!({})),
            "anchor": serde_json::from_str::<Value>(&str_field(&tab, "anchor_json", "{}")).unwrap_or_else(|_| json!({})),
        });

        self.host
            .spawn_hydrated_tab(
                &self.db,
                &sid,
                tab_id,
                &url,
                "headless",
                &self.profile_dir,
                extra_start_js,
                Some(&ckpt),
                zoom,
                muted,
                proxy,
            )
            .await?;

        let now = now_sec();
        self.live_table.lock().await.insert(
            tab_id.to_string(),
            LiveMeta {
                session_id: sid.clone(),
                pinned_daemon,
                started_at: now,
                last_touch: now,
            },
        );

        let updated = self
            .db
            .update_tab(
                tab_id,
                &TabUpdateFields {
                    host_mode: Some(if pinned_daemon {
                        "server-live".into()
                    } else {
                        "headless".into()
                    }),
                    owner_client: Some("worker".into()),
                    act_state: Some(if pinned_daemon {
                        "daemon".into()
                    } else {
                        "working".into()
                    }),
                    ..Default::default()
                },
            )
            .map_err(|e| e.to_string())?
            .unwrap_or(tab);

        (self.on_kernel_event)(json!({
            "event": "proc.promoted_bg",
            "tab_id": tab_id,
            "session_id": sid,
            "pinned_daemon": pinned_daemon,
            "evicted": evicted,
        }));

        Ok((updated, evicted))
    }

    /// Demote a `SERVER_LIVE` tab back to `CLIENT_NATIVE` (`fg`!) or `SUSPENDED` (`0 MB` RAM):
    /// atomically flushes live `HttpOnly` cookies, Web Storage, URL/title, and DOM checkpoint
    /// into `L0` SQLite WAL before destroying the headless WebView.
    pub async fn demote_fg_or_suspend(
        self: &Arc<Self>,
        tab_id: &str,
        target_owner_client: &str,
        clear_blocked: bool,
    ) -> Result<(Value, Option<HostFlushReport>), String> {
        let was_live = self.live_table.lock().await.remove(tab_id).is_some()
            || self.host.has_tab(tab_id).await;

        let mut flush_report = None;
        if was_live {
            flush_report = self.host.flush_tab_to_vault(&self.db, tab_id).await.ok();
            let _ = self.host.destroy_tab(tab_id).await;
        }

        let mut fields = TabUpdateFields {
            host_mode: Some("embedded".into()),
            owner_client: Some(target_owner_client.to_string()),
            ..Default::default()
        };
        if clear_blocked {
            fields.need_human = Some(false);
            fields.act_state = Some("idle".into());
            fields.act_kind = Some(String::new());
            fields.act_msg = Some(String::new());
        } else if was_live {
            // Reset daemon/working badge if transitioning to suspended/client without blocked gate.
            if let Ok(Some(cur)) = self.db.get_tab(tab_id) {
                if !bool_field(&cur, "need_human") {
                    fields.act_state = Some("idle".into());
                }
            }
        }

        let updated = self
            .db
            .update_tab(tab_id, &fields)
            .map_err(|e| e.to_string())?
            .ok_or_else(|| format!("未找到标签进程: {tab_id}"))?;

        (self.on_kernel_event)(json!({
            "event": "proc.demoted",
            "tab_id": tab_id,
            "owner_client": target_owner_client,
            "flushed": flush_report.is_some(),
        }));

        Ok((updated, flush_report))
    }

    /// Transition a `WebProcess` into `BlockedInput (need_human = true)` (`SIGTTIN` parity).
    pub async fn mark_blocked_input(
        &self,
        tab_id: &str,
        kind: &str,
        message: &str,
    ) -> Result<Option<Value>, String> {
        let updated = self
            .db
            .update_tab(
                tab_id,
                &TabUpdateFields {
                    act_state: Some("blocked".into()),
                    act_kind: Some(kind.to_string()),
                    act_msg: Some(message.to_string()),
                    need_human: Some(true),
                    ..Default::default()
                },
            )
            .map_err(|e| e.to_string())?;
        if let Some(ref t) = updated {
            (self.on_kernel_event)(json!({
                "event": "proc.blocked_input",
                "tab_id": tab_id,
                "kind": kind,
                "message": message,
                "tab": t,
            }));
        }
        Ok(updated)
    }

    pub async fn resolve_blocked_input(&self, tab_id: &str) -> Result<Option<Value>, String> {
        let is_live = self.live_table.lock().await.contains_key(tab_id);
        let next_state = if is_live { "daemon" } else { "idle" };
        let updated = self
            .db
            .update_tab(
                tab_id,
                &TabUpdateFields {
                    act_state: Some(next_state.into()),
                    act_kind: Some(String::new()),
                    act_msg: Some(String::new()),
                    need_human: Some(false),
                    ..Default::default()
                },
            )
            .map_err(|e| e.to_string())?;
        if let Some(ref t) = updated {
            (self.on_kernel_event)(json!({
                "event": "proc.resolved_input",
                "tab_id": tab_id,
                "tab": t,
            }));
        }
        Ok(updated)
    }

    pub async fn touch(&self, tab_id: &str) {
        if let Some(meta) = self.live_table.lock().await.get_mut(tab_id) {
            meta.last_touch = now_sec();
        }
    }

    pub async fn live_count(&self) -> usize {
        self.live_table.lock().await.len()
    }

    /// Periodic maintenance: flush active `ServerLive` tabs' refreshed OAuth/HttpOnly cookies
    /// into `L0 OriginVault` and suspend unpinned transient tabs exceeding `transient_idle_ttl_sec`.
    pub async fn periodic_governor_sweep(self: &Arc<Self>) -> Vec<String> {
        let now = now_sec();
        let (expired_transients, active_daemons): (Vec<String>, Vec<String>) = {
            let tbl = self.live_table.lock().await;
            let mut exp = Vec::new();
            let mut daemons = Vec::new();
            for (tid, meta) in tbl.iter() {
                if !meta.pinned_daemon
                    && self.governor.transient_idle_ttl_sec > 0.0
                    && (now - meta.last_touch) >= self.governor.transient_idle_ttl_sec
                {
                    exp.push(tid.clone());
                } else {
                    daemons.push(tid.clone());
                }
            }
            (exp, daemons)
        };

        let mut suspended = Vec::new();
        for tid in expired_transients {
            if self.demote_fg_or_suspend(&tid, "", false).await.is_ok() {
                suspended.push(tid);
            }
        }
        for tid in active_daemons {
            let _ = self.host.flush_tab_to_vault(&self.db, &tid).await;
        }
        suspended
    }

    async fn enforce_quota_for_one_more(self: &Arc<Self>) -> Vec<String> {
        let mut evicted = Vec::new();
        loop {
            let victim_opt = {
                let tbl = self.live_table.lock().await;
                if tbl.len() < self.governor.max_server_live {
                    None
                } else {
                    // Pick oldest non-blocked tab, preferring unpinned transient tabs first.
                    let mut candidates: Vec<(bool, i64, String)> = Vec::with_capacity(tbl.len());
                    for (tid, meta) in tbl.iter() {
                        let is_blocked = self
                            .db
                            .get_tab(tid)
                            .ok()
                            .flatten()
                            .is_some_and(|t| bool_field(&t, "need_human"));
                        if !is_blocked {
                            candidates.push((
                                meta.pinned_daemon,
                                (meta.last_touch * 1000.0) as i64,
                                tid.clone(),
                            ));
                        }
                    }
                    candidates.sort();
                    candidates
                        .first()
                        .map(|(_, _, tid)| tid.clone())
                        .or_else(|| tbl.keys().next().cloned())
                }
            };
            let Some(victim_id) = victim_opt else {
                break;
            };
            let _ = self.demote_fg_or_suspend(&victim_id, "", false).await;
            evicted.push(victim_id);
        }
        evicted
    }

    async fn handle_host_event(&self, msg: Value) {
        let Some(ev) = msg.get("event").and_then(|v| v.as_str()) else {
            return;
        };
        match ev {
            "nav_changed" => {
                if let Some(tid) = msg.get("tab_id").and_then(|v| v.as_str()) {
                    let url = msg.get("url").and_then(|v| v.as_str()).unwrap_or("");
                    if !url.is_empty() && url != "about:blank" {
                        let _ = self.db.update_tab(
                            tid,
                            &TabUpdateFields {
                                url: Some(url.to_string()),
                                ..Default::default()
                            },
                        );
                    }
                }
            }
            "title_changed" => {
                if let Some(tid) = msg.get("tab_id").and_then(|v| v.as_str()) {
                    let title = msg.get("title").and_then(|v| v.as_str()).unwrap_or("");
                    if !title.is_empty() {
                        let _ = self.db.update_tab(
                            tid,
                            &TabUpdateFields {
                                title: Some(title.to_string()),
                                ..Default::default()
                            },
                        );
                    }
                }
            }
            "scroll_changed" => {
                if let Some(tid) = msg.get("tab_id").and_then(|v| v.as_str()) {
                    let sx = msg.get("sx").and_then(|v| v.as_i64());
                    let sy = msg.get("sy").and_then(|v| v.as_i64());
                    let ratio = msg.get("ratio").and_then(|v| v.as_f64());
                    let _ = self.db.update_tab(
                        tid,
                        &TabUpdateFields {
                            scroll_x: sx,
                            scroll_y: sy,
                            scroll_ratio: ratio,
                            ..Default::default()
                        },
                    );
                }
            }
            "blocked" => {
                if let Some(tid) = msg.get("tab_id").and_then(|v| v.as_str()) {
                    let kind = msg.get("kind").and_then(|v| v.as_str()).unwrap_or("dialog");
                    let detail = msg
                        .get("message")
                        .and_then(|v| v.as_str())
                        .unwrap_or("Interactive gate encountered");
                    let _ = self.mark_blocked_input(tid, kind, detail).await;
                }
            }
            "worker_exited" => {
                if let Some(arr) = msg.get("tab_ids").and_then(|v| v.as_array()) {
                    let mut tbl = self.live_table.lock().await;
                    for item in arr {
                        if let Some(tid) = item.as_str() {
                            tbl.remove(tid);
                            let _ = self.db.update_tab(
                                tid,
                                &TabUpdateFields {
                                    host_mode: Some("embedded".into()),
                                    owner_client: Some(String::new()),
                                    ..Default::default()
                                },
                            );
                        }
                    }
                }
            }
            _ => {}
        }
    }

    pub async fn shutdown(self: &Arc<Self>) {
        let live_ids: Vec<String> = self.live_table.lock().await.keys().cloned().collect();
        for tid in live_ids {
            let _ = self.demote_fg_or_suspend(&tid, "", false).await;
        }
        self.host.stop().await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn test_l1_webprocess_bg_fg_vault_hydration_and_lru_governor() {
        let app_root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .to_path_buf();
        let tmp_dir =
            std::env::temp_dir().join(format!("egfx_webhost_test_{}", crate::vault::gen_id("t")));
        let _ = std::fs::create_dir_all(&tmp_dir);

        // Local HTTP server verifying L0 HttpOnly cookie hydration + rotating cookie & localStorage
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((mut sk, _)) = listener.accept().await {
                let mut buf = [0u8; 2048];
                let n = sk.read(&mut buf).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let has_v1 = req.contains("sid=mac_v1");
                let body = format!(
                    "<!doctype html><html><head><title>DaemonOK:{has_v1}</title></head>\
                     <body><script>localStorage.setItem('daemon_tick','ran_ok');</script><h1>ok</h1></body></html>"
                );
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n\
                     Set-Cookie: sid=daemon_rotated_v2; Path=/; HttpOnly\r\n\
                     Content-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = sk.write_all(resp.as_bytes()).await;
            }
        });

        let db = BrowserDb::open(&tmp_dir).unwrap();
        // Seed Mac L0 OriginVault cookie before spawning L1 process!
        db.commit_cookies_json(
            "default",
            &[json!({
                "name": "sid",
                "value": "mac_v1",
                "domain": "127.0.0.1",
                "path": "/",
                "httpOnly": true,
            })],
            None,
            false,
        )
        .unwrap();

        let kernel = WebProcessKernel::new(
            db.clone(),
            app_root,
            tmp_dir.clone(),
            ResourceGovernorConfig {
                max_server_live: 1, // Strict cap = 1 to prove automatic LRU checkpoint & eviction!
                transient_idle_ttl_sec: 60.0,
            },
            Arc::new(|_| {}),
        );

        let url1 = format!("http://127.0.0.1:{port}/one");
        let url2 = format!("http://127.0.0.1:{port}/two");
        let t1 = db
            .open_or_append_tab(
                "default",
                &url1,
                Some("tab_1"),
                "",
                "default",
                false,
                true,
                "embedded",
                "emacs_mac",
            )
            .unwrap();
        assert_eq!(
            kernel.classify_tab_state(&t1).await,
            WebProcessState::ClientNative {
                owner_client: "emacs_mac".into()
            }
        );

        let _t2 = db
            .open_or_append_tab(
                "default",
                &url2,
                Some("tab_2"),
                "",
                "default",
                false,
                false,
                "embedded",
                "",
            )
            .unwrap();

        // If native `egfx-browser-host` binary is built, run full live WebKit verification!
        if kernel.host.binary_path().is_some() {
            let (p1, ev1) = kernel.promote_bg("tab_1", true, None, None).await.unwrap();
            assert!(ev1.is_empty());
            assert!(matches!(
                kernel.classify_tab_state(&p1).await,
                WebProcessState::ServerLive {
                    pinned_daemon: true,
                    ..
                }
            ));

            // Wait briefly for page load + JS localStorage write + Set-Cookie rotation
            for _ in 0..25 {
                tokio::time::sleep(Duration::from_millis(60)).await;
                if let Ok(info) = kernel
                    .host
                    .call("tab_info", json!({"tab_id": "tab_1"}), 3.0)
                    .await
                {
                    if info
                        .get("title")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .starts_with("DaemonOK:")
                    {
                        break;
                    }
                }
            }

            // Promoting `tab_2` with `max_server_live = 1` MUST flush `tab_1` to L0 Vault & evict it to Suspended!
            let (_p2, evicted) = kernel.promote_bg("tab_2", false, None, None).await.unwrap();
            assert_eq!(evicted, vec!["tab_1".to_string()]);
            assert_eq!(kernel.live_count().await, 1);

            let t1_after = db.get_tab("tab_1").unwrap().unwrap();
            assert_eq!(str_field(&t1_after, "title", ""), "DaemonOK:true");
            assert_eq!(
                kernel.classify_tab_state(&t1_after).await,
                WebProcessState::Suspended
            );

            // Verify L0 OriginVault received BOTH the rotated HttpOnly cookie AND the JS localStorage token!
            let bundle = db.checkout_origin("default", &url1).unwrap();
            assert_eq!(
                bundle.cookie_header.as_deref(),
                Some("sid=daemon_rotated_v2")
            );
            assert_eq!(
                bundle.storage_kv.get("daemon_tick").map(String::as_str),
                Some("ran_ok")
            );

            // Verify `BlockedInput` (`SIGTTIN` parity) and `demote_fg` handoff back to `emacs_mac`!
            let blocked = kernel
                .mark_blocked_input("tab_2", "qr_login", "Scan QR code to continue")
                .await
                .unwrap()
                .unwrap();
            assert!(matches!(
                kernel.classify_tab_state(&blocked).await,
                WebProcessState::BlockedInput { .. }
            ));

            let (fg_tab, _) = kernel
                .demote_fg_or_suspend("tab_2", "emacs_mac", true)
                .await
                .unwrap();
            assert_eq!(
                kernel.classify_tab_state(&fg_tab).await,
                WebProcessState::ClientNative {
                    owner_client: "emacs_mac".into()
                }
            );
            kernel.shutdown().await;
        }

        let _ = std::fs::remove_dir_all(&tmp_dir);
    }
}
