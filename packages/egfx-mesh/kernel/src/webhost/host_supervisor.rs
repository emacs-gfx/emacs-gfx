//! Async supervisor for the standalone native WebView binary (`egfx-browser-host`),
//! wired directly to `L0 OriginVault` for bidirectional `HttpOnly` Cookie & Web Storage sync.

use crate::vault::{BrowserDb, TabUpdateFields, VaultCommitSummary, STORAGE_EXTRACTION_JS};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{mpsc, oneshot, Mutex};
use tokio::time::{timeout, Duration};

pub type HostEventCallback = Arc<dyn Fn(Value) + Send + Sync + 'static>;

/// Async NDJSON supervisor over `native/egfx-browser-host`.
pub struct HostSupervisor {
    app_root: PathBuf,
    idle_sec: f64,
    on_event: HostEventCallback,
    seq: AtomicI64,
    state: Arc<Mutex<SupervisorState>>,
    start_lock: Mutex<()>,
}

struct SupervisorState {
    child: Option<Child>,
    stdin: Option<ChildStdin>,
    pending: HashMap<i64, oneshot::Sender<Value>>,
    /// Map `tab_id -> session_id` for all live tabs hosted inside `egfx-browser-host`.
    active_tabs: HashMap<String, String>,
    idle_abort: Option<tokio::task::AbortHandle>,
}

#[derive(Debug, Clone)]
pub struct HostFlushReport {
    pub tab_id: String,
    pub session_id: String,
    pub url: String,
    pub title: String,
    pub cookies_commit: Option<VaultCommitSummary>,
    pub storage_commit: Option<VaultCommitSummary>,
}

impl HostSupervisor {
    pub fn new(app_root: PathBuf, idle_sec: Option<f64>, on_event: HostEventCallback) -> Arc<Self> {
        let env_idle = std::env::var("EGFX_BROWSER_WORKER_IDLE_SEC")
            .ok()
            .and_then(|s| s.parse::<f64>().ok());
        let eff_idle = env_idle.or(idle_sec).unwrap_or(45.0);
        Arc::new(Self {
            app_root,
            idle_sec: eff_idle,
            on_event,
            seq: AtomicI64::new(1),
            state: Arc::new(Mutex::new(SupervisorState {
                child: None,
                stdin: None,
                pending: HashMap::new(),
                active_tabs: HashMap::new(),
                idle_abort: None,
            })),
            start_lock: Mutex::new(()),
        })
    }

    pub fn binary_path(&self) -> Option<PathBuf> {
        let exe = if cfg!(windows) {
            "egfx-browser-host.exe"
        } else {
            "egfx-browser-host"
        };
        let mut candidates = Vec::new();
        if let Ok(env_bin) = std::env::var("EGFX_BROWSER_HOST_BIN") {
            if !env_bin.trim().is_empty() {
                candidates.push(PathBuf::from(env_bin));
            }
        }
        candidates.push(self.app_root.join("native").join(exe));
        candidates.push(self.app_root.join("native").join("build").join(exe));
        if let Some(cache) = crate::service::protocol::native_cache_dir() {
            candidates.push(cache.join("egfx-browser-host").join("2").join(exe));
            candidates.push(cache.join("egfx-browser").join("2").join(exe));
        }
        candidates.into_iter().find(|p| is_executable_file(p))
    }

    pub async fn is_running(&self) -> bool {
        let mut st = self.state.lock().await;
        if let Some(child) = st.child.as_mut() {
            match child.try_wait() {
                Ok(None) => return true,
                _ => {
                    st.child = None;
                    st.stdin = None;
                }
            }
        }
        false
    }

    pub async fn active_tab_ids(&self) -> HashSet<String> {
        self.state
            .lock()
            .await
            .active_tabs
            .keys()
            .cloned()
            .collect()
    }

    pub async fn has_tab(&self, tab_id: &str) -> bool {
        self.state.lock().await.active_tabs.contains_key(tab_id)
    }

    pub async fn ensure_started(self: &Arc<Self>) -> Result<(), String> {
        {
            let mut st = self.state.lock().await;
            if let Some(ab) = st.idle_abort.take() {
                ab.abort();
            }
        }
        if self.is_running().await {
            return Ok(());
        }
        let _guard = self.start_lock.lock().await;
        if self.is_running().await {
            return Ok(());
        }

        let bin = self.binary_path().ok_or_else(|| {
            format!(
                "独立原生宿主二进制 egfx-browser-host 未构建 (make -C {} host)",
                self.app_root.join("native").display()
            )
        })?;

        let mut cmd = if cfg!(target_os = "linux")
            && std::env::var("DISPLAY").unwrap_or_default().is_empty()
            && std::env::var("WAYLAND_DISPLAY").unwrap_or_default().is_empty()
        {
            if let Some(xvfb) = find_in_path("xvfb-run") {
                let mut c = Command::new(xvfb);
                c.args([
                    "-a",
                    "-s",
                    "-screen 0 1440x900x24 -nolisten tcp",
                    &bin.to_string_lossy(),
                ]);
                c.env("WEBKIT_DISABLE_COMPOSITING_MODE", "1");
                c
            } else {
                Command::new(&bin)
            }
        } else {
            Command::new(&bin)
        };

        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("启动 egfx-browser-host 失败: {e}"))?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| "egfx-browser-host stdin 管道不可用".to_string())?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| "egfx-browser-host stdout 管道不可用".to_string())?;

        {
            let mut st = self.state.lock().await;
            st.child = Some(child);
            st.stdin = Some(stdin);
        }

        let this = Arc::clone(self);
        tokio::spawn(async move {
            let mut lines = BufReader::new(stdout).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let Ok(msg) = serde_json::from_str::<Value>(trimmed) else {
                    continue;
                };
                if let Some(req_id) = msg.get("id").and_then(|v| v.as_i64()) {
                    let tx = this.state.lock().await.pending.remove(&req_id);
                    if let Some(sender) = tx {
                        let _ = sender.send(msg);
                    }
                } else if let Some(ev_name) = msg.get("event").and_then(|v| v.as_str()) {
                    if matches!(ev_name, "tab_destroyed" | "window_closed") {
                        if let Some(tid) = msg.get("tab_id").and_then(|v| v.as_str()) {
                            let empty = {
                                let mut st = this.state.lock().await;
                                st.active_tabs.remove(tid);
                                st.active_tabs.is_empty()
                            };
                            if empty {
                                this.arm_idle_timer().await;
                            }
                        }
                    }
                    (this.on_event)(msg);
                }
            }

            // Process exited: fail pending RPCs and notify kernel.
            let dead_tabs: Vec<String> = {
                let mut st = this.state.lock().await;
                st.child = None;
                st.stdin = None;
                for (_, tx) in st.pending.drain() {
                    let _ = tx.send(json!({"ok": false, "error": "egfx-browser-host exited"}));
                }
                st.active_tabs.drain().map(|(k, _)| k).collect()
            };
            if !dead_tabs.is_empty() {
                (this.on_event)(json!({
                    "event": "worker_exited",
                    "tab_ids": dead_tabs,
                }));
            }
        });

        Ok(())
    }

    async fn arm_idle_timer(self: &Arc<Self>) {
        if self.idle_sec <= 0.0 {
            return;
        }
        let mut st = self.state.lock().await;
        if let Some(ab) = st.idle_abort.take() {
            ab.abort();
        }
        if !st.active_tabs.is_empty() || st.child.is_none() {
            return;
        }
        let wait_dur = Duration::from_secs_f64(self.idle_sec);
        let this = Arc::clone(self);
        let jh = tokio::spawn(async move {
            tokio::time::sleep(wait_dur).await;
            let empty = this.state.lock().await.active_tabs.is_empty();
            if empty {
                this.stop().await;
            }
        });
        st.idle_abort = Some(jh.abort_handle());
    }

    pub async fn call(
        self: &Arc<Self>,
        cmd: &str,
        params: Value,
        timeout_sec: f64,
    ) -> Result<Value, String> {
        self.ensure_started().await?;
        let req_id = self.seq.fetch_add(1, Ordering::Relaxed);
        let mut payload = params.as_object().cloned().unwrap_or_default();
        payload.insert("id".to_string(), json!(req_id));
        payload.insert("cmd".to_string(), json!(cmd));
        let mut line = serde_json::to_vec(&Value::Object(payload))
            .map_err(|e| format!("JSON 编码失败: {e}"))?;
        line.push(b'\n');

        let (tx, rx) = oneshot::channel();
        {
            let mut st = self.state.lock().await;
            st.pending.insert(req_id, tx);
            let Some(stdin) = st.stdin.as_mut() else {
                st.pending.remove(&req_id);
                return Err("egfx-browser-host stdin 已关闭".to_string());
            };
            if let Err(e) = stdin.write_all(&line).await {
                st.pending.remove(&req_id);
                return Err(format!("写入 egfx-browser-host 失败: {e}"));
            }
            let _ = stdin.flush().await;
        }

        let resp = match timeout(Duration::from_secs_f64(timeout_sec.max(0.5)), rx).await {
            Ok(Ok(v)) => v,
            Ok(Err(_)) => return Err(format!("worker 命令 {cmd} 连接中断")),
            Err(_) => {
                self.state.lock().await.pending.remove(&req_id);
                return Err(format!("worker 命令 {cmd} 超时 ({timeout_sec}s)"));
            }
        };

        if resp.get("ok").and_then(|v| v.as_bool()) != Some(true) {
            let err = resp
                .get("error")
                .and_then(|v| v.as_str())
                .unwrap_or("worker command failed");
            return Err(err.to_string());
        }
        Ok(resp)
    }

    /// Spawn a headless (or floating) tab pre-hydrated from `L0 OriginVault` (`HttpOnly` cookies
    /// before initial navigation + `document-start` `localStorage`/`sessionStorage` + optional L2 scripts).
    #[allow(clippy::too_many_arguments)]
    pub async fn spawn_hydrated_tab(
        self: &Arc<Self>,
        db: &BrowserDb,
        session_id: &str,
        tab_id: &str,
        url: &str,
        mode: &str,
        profile_dir: &Path,
        extra_start_js: Option<&str>,
        checkpoint: Option<&Value>,
        zoom: f64,
        muted: bool,
        proxy: Option<&str>,
    ) -> Result<Value, String> {
        {
            let mut st = self.state.lock().await;
            if let Some(ab) = st.idle_abort.take() {
                ab.abort();
            }
        }
        let bundle = db
            .checkout_origin(session_id, url)
            .map_err(|e| format!("checkout_origin 失败: {e}"))?;
        let cookies_json: Vec<Value> = bundle.cookies.iter().map(|c| c.to_json_value()).collect();
        let mut combined_start_js = String::new();
        if let Some(storage_js) = &bundle.document_start_js {
            combined_start_js.push_str(storage_js);
            combined_start_js.push('\n');
        }
        if let Some(extra) = extra_start_js {
            if !extra.trim().is_empty() {
                combined_start_js.push_str(extra);
                combined_start_js.push('\n');
            }
        }

        let worker_store = profile_dir.join("worker-store");
        let _ = std::fs::create_dir_all(&worker_store);

        let mut req = json!({
            "tab_id": tab_id,
            "mode": if mode.is_empty() { "headless" } else { mode },
            "url": url,
            "profile_dir": worker_store.to_string_lossy(),
            "zoom": zoom,
            "muted": muted,
            "cookies": cookies_json,
        });
        if let Some(obj) = req.as_object_mut() {
            if !combined_start_js.is_empty() {
                obj.insert("user_script_start".into(), json!(combined_start_js));
            }
            if let Some(ckpt) = checkpoint {
                if ckpt.is_object() {
                    obj.insert("checkpoint".into(), ckpt.clone());
                }
            }
            if let Some(px) = proxy {
                if !px.is_empty() {
                    obj.insert("proxy".into(), json!(px));
                }
            }
        }

        let resp = self.call("spawn_tab", req, 22.0).await?;
        self.state
            .lock()
            .await
            .active_tabs
            .insert(tab_id.to_string(), session_id.to_string());
        Ok(resp)
    }

    /// Push newly updated `OriginVault` cookies immediately into all live `egfx-browser-host`
    /// tabs belonging to `session_id` via our runtime `set_cookies` C command.
    pub async fn push_cookies_to_live_tabs(
        self: &Arc<Self>,
        session_id: &str,
        cookies: &[Value],
    ) -> usize {
        if cookies.is_empty() || !self.is_running().await {
            return 0;
        }
        let targets: Vec<String> = {
            let st = self.state.lock().await;
            st.active_tabs
                .iter()
                .filter(|(_, sid)| sid.as_str() == session_id)
                .map(|(tid, _)| tid.clone())
                .collect()
        };
        let mut updated = 0usize;
        for tid in targets {
            if self
                .call(
                    "set_cookies",
                    json!({ "tab_id": tid, "cookies": cookies }),
                    5.0,
                )
                .await
                .is_ok()
            {
                updated += 1;
            }
        }
        updated
    }

    /// Flush live `HttpOnly` cookies, `localStorage`/`sessionStorage`, and DOM checkpoint
    /// from an active `egfx-browser-host` tab back into `L0 OriginVault` + `tab_checkpoints`.
    pub async fn flush_tab_to_vault(
        self: &Arc<Self>,
        db: &BrowserDb,
        tab_id: &str,
    ) -> Result<HostFlushReport, String> {
        let session_id = self
            .state
            .lock()
            .await
            .active_tabs
            .get(tab_id)
            .cloned()
            .or_else(|| {
                db.get_tab(tab_id)
                    .ok()
                    .flatten()
                    .and_then(|t| t.get("session_id").and_then(|v| v.as_str()).map(String::from))
            })
            .unwrap_or_else(|| "default".to_string());

        let info = self
            .call("tab_info", json!({ "tab_id": tab_id }), 6.0)
            .await?;
        let url = info
            .get("url")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let title = info
            .get("title")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();

        let mut cookies_commit = None;
        let mut storage_commit = None;
        if url.starts_with("http://") || url.starts_with("https://") {
            if let Ok(cks_resp) = self
                .call(
                    "export_cookies",
                    json!({ "tab_id": tab_id, "url": url }),
                    6.0,
                )
                .await
            {
                if let Some(raw_str) = cks_resp.get("cookies").and_then(|v| v.as_str()) {
                    if let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(raw_str) {
                        if !arr.is_empty() {
                            cookies_commit =
                                db.commit_cookies_json(&session_id, &arr, None, false).ok();
                        }
                    }
                }
            }

            if let Ok(st_resp) = self
                .call(
                    "eval_js",
                    json!({ "tab_id": tab_id, "script": STORAGE_EXTRACTION_JS }),
                    5.0,
                )
                .await
            {
                if let Some(raw_st) = st_resp.get("value").and_then(|v| v.as_str()) {
                    if let Ok(val) = serde_json::from_str::<Value>(raw_st) {
                        if val.is_object() {
                            storage_commit = db
                                .commit_storage_json(&session_id, &val, false, false)
                                .ok();
                        }
                    }
                }
            }
        }

        // Capture live scroll/form/media checkpoint if bootstrap JS is present.
        let mut fields = TabUpdateFields {
            url: if !url.is_empty() && url != "about:blank" {
                Some(url.clone())
            } else {
                None
            },
            title: if !title.is_empty() {
                Some(title.clone())
            } else {
                None
            },
            ..Default::default()
        };
        let ckpt_probe = r#"(function(){
          try {
            if (window.__egfx && typeof window.__egfx.captureCheckpoint === 'function') {
              return JSON.stringify(window.__egfx.captureCheckpoint());
            }
            return JSON.stringify({
              sx: Math.round(window.scrollX || 0),
              sy: Math.round(window.scrollY || 0)
            });
          } catch (_e) { return "{}"; }
        })()"#;
        if let Ok(ck_res) = self
            .call(
                "eval_js",
                json!({ "tab_id": tab_id, "script": ckpt_probe }),
                4.0,
            )
            .await
        {
            if let Some(raw_ck) = ck_res.get("value").and_then(|v| v.as_str()) {
                if let Ok(ck) = serde_json::from_str::<Value>(raw_ck) {
                    if let Some(sx) = ck.get("sx").and_then(|v| v.as_i64()) {
                        fields.scroll_x = Some(sx);
                    }
                    if let Some(sy) = ck.get("sy").and_then(|v| v.as_i64()) {
                        fields.scroll_y = Some(sy);
                    }
                    if let Some(r) = ck.get("ratio").and_then(|v| v.as_f64()) {
                        fields.scroll_ratio = Some(r);
                    }
                    if let Some(mt) = ck.get("mediaTime").and_then(|v| v.as_f64()) {
                        fields.media_time = Some(mt);
                    }
                    if let Some(dr) = ck.get("drafts") {
                        if dr.is_object() {
                            fields.drafts_json = serde_json::to_string(dr).ok();
                        }
                    }
                    if let Some(an) = ck.get("anchor") {
                        if an.is_object() {
                            fields.anchor_json = serde_json::to_string(an).ok();
                        }
                    }
                }
            }
        }
        let _ = db.update_tab(tab_id, &fields);

        Ok(HostFlushReport {
            tab_id: tab_id.to_string(),
            session_id,
            url,
            title,
            cookies_commit,
            storage_commit,
        })
    }

    pub async fn destroy_tab(self: &Arc<Self>, tab_id: &str) -> Result<(), String> {
        if !self.is_running().await {
            self.state.lock().await.active_tabs.remove(tab_id);
            return Ok(());
        }
        let _ = self
            .call("destroy_tab", json!({ "tab_id": tab_id }), 8.0)
            .await;
        let empty = {
            let mut st = self.state.lock().await;
            st.active_tabs.remove(tab_id);
            st.active_tabs.is_empty()
        };
        if empty {
            self.arm_idle_timer().await;
        }
        Ok(())
    }

    pub async fn stop(&self) {
        let (mut child_opt, mut stdin_opt) = {
            let mut st = self.state.lock().await;
            if let Some(ab) = st.idle_abort.take() {
                ab.abort();
            }
            st.active_tabs.clear();
            (st.child.take(), st.stdin.take())
        };
        if let Some(stdin) = stdin_opt.as_mut() {
            let _ = stdin.write_all(b"{\"id\":0,\"cmd\":\"quit\"}\n").await;
            let _ = stdin.flush().await;
        }
        drop(stdin_opt);
        if let Some(child) = child_opt.as_mut() {
            if timeout(Duration::from_secs(2), child.wait()).await.is_err() {
                let _ = child.kill().await;
                let _ = child.wait().await;
            }
        }
        // Kept silent `mpsc` import clean by avoiding unused warnings.
        let _: Option<mpsc::Sender<()>> = None;
    }
}

fn is_executable_file(p: &Path) -> bool {
    if !p.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        p.metadata()
            .map(|m| (m.permissions().mode() & 0o111) != 0)
            .unwrap_or(false)
    }
    #[cfg(not(unix))]
    {
        true
    }
}

pub fn find_in_path(exe_name: &str) -> Option<PathBuf> {
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let full = dir.join(exe_name);
        if is_executable_file(&full) {
            return Some(full);
        }
    }
    None
}
