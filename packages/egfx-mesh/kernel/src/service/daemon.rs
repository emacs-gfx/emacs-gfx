//! L4 Unified Async NDJSON-RPC 2.0 Broker Daemon (`egfx-browserd`), integrating:
//!   - `L0` `BrowserDb` (`OriginVault` + Schema v4/v5 SQLite WAL),
//!   - `L1` `WebProcessKernel` + `HostSupervisor` + `ManagedRemoteGateway` + `StaticMountServer`,
//!   - `L2` `WebIoBus` (`doc_out`, `net_trace`, `act_in`, `gate_probe`),
//!   - `L3` `TemporalMemoryStore`, `SemanticWatchEngine`, & `WebSyscallEngine`.

use crate::bridge::eye::{stage_show_payload, BrowserEyeStore, BROWSER_EYE_AUDIT_JS};
use crate::bridge::{SemanticAnchor, TraceRecording, WebIoBus};
use crate::compute::{
    compile_trace_to_syscall, SemanticWatchEngine, TemporalMemoryStore, WatchTrigger,
    WebSyscallEngine, WebSyscallSpec,
};
use crate::fabric::p2p::{invalidate_http_probe_cache, scan_listening_dev_ports};
use crate::fabric::remote_gateway::{
    expand_tilde, parse_ssh_endpoint, ManagedRemoteGateway, StaticMountServer,
};
use crate::fabric::{
    collect_local_telemetry, MultiNodeRouterProxy, RouteRule, RouteTable,
};
use crate::pty::PtySupervisor;
use crate::service::inbox::AttentionInbox;
use crate::service::protocol::{
    compute_binary_fingerprint, compute_code_fingerprint, has_local_desktop_gui,
    kernel_capabilities, load_live_remotes_file, resolve_app_root, sanitize_remote_slug,
    write_atomic_0600, EventRingBuffer, RpcFail, BROKER_PROTOCOL_REV, ERR_AUTH,
    ERR_METHOD_NOT_FOUND, SERVER_VERSION,
};
use crate::vault::{
    bool_field, f64_field, gen_id, generate_strong_password, generate_token, generate_totp,
    handle_blind_relay_get, handle_blind_relay_list, handle_blind_relay_put, i64_field,
    local_hostname, normalize_session_id, now_sec, str_field, BrowserDb, CredentialVault,
    MasterKey, SyncConfig, SyncEngine, TabUpdateFields,
};
use crate::pty::vt_grid::pack_legacy_screen_json_b64;
use crate::vfs::{
    blake2b_hex, vfs_chmod, vfs_delete, vfs_git_status, vfs_list_dir, vfs_mkdir, vfs_read_file,
    vfs_rename, vfs_search, vfs_stat_batch, vfs_write_atomic,
};
use crate::webhost::{ResourceGovernorConfig, WebProcessKernel};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::fs;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use tokio::sync::{mpsc, oneshot, Mutex, Notify};
use tokio::time::timeout;

fn format_mesh_file_uri(host: &str, remote_path: &str) -> String {
    let h = host.trim();
    let p = remote_path.trim();
    if h.is_empty() || p.is_empty() {
        return String::new();
    }
    if p.starts_with('/') {
        format!("mesh://{h}{p}")
    } else {
        format!("mesh://{h}/{p}")
    }
}

fn extract_static_mount_prefix(url: &str) -> String {
    if let Some(pos) = url.find("/s/") {
        let after = &url[pos + 3..];
        if let Some(slash) = after.find('/') {
            return url[..pos + 3 + slash + 1].to_string();
        }
    }
    String::new()
}

struct ClientConn {
    conn_id: u64,
    tx: mpsc::UnboundedSender<String>,
    authenticated: bool,
    subscribed: bool,
    client_id: String,
    label: String,
    kind: String,
    pid: i64,
    session_id: String,
    remote_control: bool,
}

pub struct KernelDaemon {
    pub app_root: PathBuf,
    pub runtime_dir: PathBuf,
    pub token: String,
    pub started_at: f64,
    pub code_fingerprint: String,
    pub binary_fingerprint: String,
    pub db: BrowserDb,
    pub vault: Arc<CredentialVault>,
    pub sync: Arc<SyncEngine>,
    pub kernel: Arc<WebProcessKernel>,
    pub io_bus: Arc<WebIoBus>,
    pub memory: TemporalMemoryStore,
    pub watcher: SemanticWatchEngine,
    pub syscalls: WebSyscallEngine,
    pub static_server: Arc<StaticMountServer>,
    pub pty: Arc<PtySupervisor>,
    pub routes: Arc<RouteTable>,
    pub router_proxy: Mutex<Option<MultiNodeRouterProxy>>,
    pub eye: BrowserEyeStore,
    pub inbox: AttentionInbox,
    events: Mutex<EventRingBuffer>,
    clients: Mutex<HashMap<u64, ClientConn>>,
    reverse_seq: AtomicI64,
    reverse_pending: Mutex<HashMap<i64, oneshot::Sender<Result<Value, RpcFail>>>>,
    prompts: Mutex<HashMap<String, oneshot::Sender<Value>>>,
    downloads_cancel: Mutex<HashMap<String, Arc<AtomicBool>>>,
    remotes: Arc<Mutex<HashMap<String, Arc<ManagedRemoteGateway>>>>,
    offline_remotes: Mutex<HashMap<String, Value>>,
    recent_transfers: Mutex<VecDeque<Value>>,
    last_broadcast: Mutex<Option<Value>>,
    shared_clipboard: Mutex<Value>,
    shared_kv: Mutex<BTreeMap<String, Value>>,
    shutdown_notify: Arc<Notify>,
}

impl KernelDaemon {
    pub fn build(runtime_dir: PathBuf, store_dir: PathBuf) -> Result<Arc<Self>, String> {
        let app_root = resolve_app_root();
        let db = BrowserDb::open(&store_dir).map_err(|e| format!("打开 SQLite 失败: {e}"))?;
        let _ = db.reset_orphaned_worker_tabs();
        let _ = db.import_legacy_runtime_vaults(&runtime_dir);
        let vault = CredentialVault::new(db.clone());
        let sync = SyncEngine::new(db.clone(), Arc::clone(&vault));

        let memory =
            TemporalMemoryStore::new(db.clone()).map_err(|e| format!("初始化 L3 Memory 失败: {e}"))?;
        let watcher = SemanticWatchEngine::new(db.clone())
            .map_err(|e| format!("初始化 L3 Watcher 失败: {e}"))?;
        let syscalls = WebSyscallEngine::new(db.clone())
            .map_err(|e| format!("初始化 L3 Syscall 失败: {e}"))?;
        let io_bus = WebIoBus::new(&app_root);
        let static_server = StaticMountServer::new();
        let pty = PtySupervisor::new(local_hostname());
        let routes = Arc::new(RouteTable::new());
        if let Ok(raw_rt) = fs::read_to_string(runtime_dir.join("routes.json")) {
            if let Ok(saved) = serde_json::from_str::<Vec<RouteRule>>(&raw_rt) {
                routes.load_rules(saved);
            }
        }

        let daemon_slot: Arc<std::sync::OnceLock<std::sync::Weak<Self>>> =
            Arc::new(std::sync::OnceLock::new());
        let slot_cb = Arc::clone(&daemon_slot);
        let pty_slot_cb = Arc::clone(&daemon_slot);
        let rt_handle = tokio::runtime::Handle::try_current().ok();
        pty.set_event_callback(Arc::new(move |topic: &str, payload: Value| {
            if let (Some(h), Some(w)) = (&rt_handle, pty_slot_cb.get()) {
                if let Some(d) = w.upgrade() {
                    let t_owned = topic.to_string();
                    h.spawn(async move {
                        d.publish_event(&t_owned, payload, None).await;
                    });
                }
            }
        }));

        let kernel = WebProcessKernel::new(
            db.clone(),
            app_root.clone(),
            store_dir,
            ResourceGovernorConfig::default(),
            Arc::new(move |ev: Value| {
                if let Some(w) = slot_cb.get() {
                    if let Some(d) = w.upgrade() {
                        tokio::spawn(async move {
                            d.on_internal_kernel_event(ev).await;
                        });
                    }
                }
            }),
        );

        let daemon = Arc::new(Self {
            code_fingerprint: compute_code_fingerprint(&app_root),
            binary_fingerprint: compute_binary_fingerprint(),
            app_root,
            runtime_dir,
            token: generate_token(),
            started_at: now_sec(),
            db,
            vault,
            sync,
            kernel,
            io_bus,
            memory,
            watcher,
            syscalls,
            static_server,
            pty,
            routes,
            router_proxy: Mutex::new(None),
            eye: BrowserEyeStore::new(),
            inbox: AttentionInbox::new(),
            events: Mutex::new(EventRingBuffer::new(1024)),
            clients: Mutex::new(HashMap::new()),
            reverse_seq: AtomicI64::new(100_000),
            reverse_pending: Mutex::new(HashMap::new()),
            prompts: Mutex::new(HashMap::new()),
            downloads_cancel: Mutex::new(HashMap::new()),
            remotes: Arc::new(Mutex::new(HashMap::new())),
            offline_remotes: Mutex::new(HashMap::new()),
            recent_transfers: Mutex::new(VecDeque::with_capacity(16)),
            last_broadcast: Mutex::new(None),
            shared_clipboard: Mutex::new(json!({
                "text": "",
                "source_node": "",
                "updated_at": 0.0,
            })),
            shared_kv: Mutex::new(BTreeMap::new()),
            shutdown_notify: Arc::new(Notify::new()),
        });
        let _ = daemon_slot.set(Arc::downgrade(&daemon));
        Ok(daemon)
    }

    async fn on_internal_kernel_event(&self, ev: Value) {
        let Some(name) = ev.get("event").and_then(|v| v.as_str()) else {
            return;
        };
        match name {
            "proc.blocked_input" => {
                if let Some(tab) = ev.get("tab") {
                    self.publish_event("activity.changed", json!({ "tab": tab }), None)
                        .await;
                }
            }
            "proc.resolved_input" => {
                if let Some(tid) = ev.get("tab_id").and_then(|v| v.as_str()) {
                    self.publish_event(
                        "activity.resolved",
                        json!({ "tab_id": tid, "resolved": true }),
                        None,
                    )
                    .await;
                }
            }
            "new_window" => {
                if let (Some(parent_tid), Some(url)) = (
                    ev.get("tab_id").and_then(|v| v.as_str()),
                    ev.get("url").and_then(|v| v.as_str()),
                ) {
                    if !url.is_empty() {
                        let sid = self
                            .db
                            .get_tab(parent_tid)
                            .ok()
                            .flatten()
                            .map(|t| str_field(&t, "session_id", "default"))
                            .unwrap_or_else(|| "default".to_string());
                        if let Ok(tab) = self.db.open_or_append_tab(
                            &sid,
                            url,
                            None,
                            "",
                            "default",
                            false,
                            false,
                            "embedded",
                            "",
                        ) {
                            self.publish_event(
                                "tab.opened",
                                json!({ "tab": tab, "background": true }),
                                None,
                            )
                            .await;
                        }
                    }
                }
            }
            _ => {}
        }
    }

    pub async fn publish_event(&self, topic: &str, data: Value, exclude_client: Option<&str>) {
        let ev = self.events.lock().await.publish(topic, data);
        let frame = serde_json::to_string(&json!({
            "jsonrpc": "2.0",
            "method": "event",
            "params": ev,
        }))
        .unwrap_or_default()
            + "\n";

        let clients = self.clients.lock().await;
        for c in clients.values() {
            if c.authenticated
                && c.subscribed
                && exclude_client.is_none_or(|ex| ex != c.client_id)
            {
                let _ = c.tx.send(frame.clone());
            }
        }
    }

    pub async fn serve(self: &Arc<Self>) -> Result<(), String> {
        let broker_json_path = self.runtime_dir.join("broker.json");

        #[cfg(unix)]
        let (transport_name, bind_addr, unix_listener_opt, tcp_listener_opt) = {
            let sock_path = self.runtime_dir.join("broker.sock");
            let _ = fs::remove_file(&sock_path);
            let ul = tokio::net::UnixListener::bind(&sock_path)
                .map_err(|e| format!("绑定 Unix socket 失败 ({}): {e}", sock_path.display()))?;
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&sock_path, fs::Permissions::from_mode(0o600));
            (
                "unix".to_string(),
                sock_path.to_string_lossy().to_string(),
                Some((ul, sock_path)),
                None::<TcpListener>,
            )
        };

        #[cfg(not(unix))]
        let (transport_name, bind_addr, unix_listener_opt, tcp_listener_opt): (
            String,
            String,
            Option<((), PathBuf)>,
            Option<TcpListener>,
        ) = {
            let tl = TcpListener::bind("127.0.0.1:0")
                .await
                .map_err(|e| format!("绑定 TCP 端口失败: {e}"))?;
            let addr = tl.local_addr().map_err(|e| e.to_string())?.to_string();
            ("tcp".to_string(), addr, None, Some(tl))
        };

        let mut router_proxy_url = String::new();
        if let Ok(rp) =
            MultiNodeRouterProxy::start(Arc::clone(&self.routes), Arc::clone(&self.remotes)).await
        {
            router_proxy_url = rp.proxy_url();
            *self.router_proxy.lock().await = Some(rp);
        }

        let my_pid = std::process::id() as i64;
        let caps = kernel_capabilities(self.kernel.host.binary_path().is_some());
        let info = json!({
            "pid": my_pid,
            "version": SERVER_VERSION,
            "kernel_version": env!("CARGO_PKG_VERSION"),
            "engine": "rust-kernel",
            "protocol_rev": BROKER_PROTOCOL_REV,
            "capabilities": caps,
            "code_fingerprint": self.code_fingerprint,
            "binary_fingerprint": self.binary_fingerprint,
            "app_root": self.app_root.to_string_lossy(),
            "transport": transport_name,
            "address": bind_addr,
            "router_proxy": router_proxy_url,
            "token": self.token,
            "store_dir": self.db.store_dir().to_string_lossy(),
            "started_at": self.started_at,
        });
        write_atomic_0600(&broker_json_path, &info)
            .map_err(|e| format!("写入 broker.json 失败: {e}"))?;

        // Auto-reconnect previously saved machines (`saved_remotes.json`) in background!
        let boot_daemon = Arc::clone(self);
        tokio::spawn(async move {
            boot_daemon.restore_saved_remotes_on_boot().await;
        });

        // Background Task 1: Watchdog self-reap when `broker.json` is deleted or superseded.
        let wd_dur_sec = std::env::var("EGFX_BROWSER_WATCHDOG_SEC")
            .ok()
            .and_then(|s| s.parse::<f64>().ok())
            .unwrap_or(2.0)
            .clamp(0.10, 30.0);
        let wd_self = Arc::clone(self);
        let wd_bjson = broker_json_path.clone();
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs_f64(wd_dur_sec)).await;
                let valid = fs::read_to_string(&wd_bjson)
                    .ok()
                    .and_then(|s| serde_json::from_str::<Value>(&s).ok())
                    .and_then(|v| v.get("pid").and_then(|p| p.as_i64()))
                    == Some(my_pid);
                if !valid {
                    wd_self.shutdown_notify.notify_waiters();
                    break;
                }
            }
        });

        // Background Task 2: L1 ResourceGovernor sweep & L3 Semantic Watcher scheduler!
        let sched_self = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(10)).await;
                let _ = sched_self.kernel.periodic_governor_sweep().await;
                if sched_self.kernel.host.binary_path().is_some() {
                    for wid in sched_self.watcher.due_watcher_ids() {
                        if let Ok(out) = sched_self
                            .watcher
                            .poll_watcher_live(&wid, &sched_self.kernel, &sched_self.io_bus)
                            .await
                        {
                            if out.fired {
                                sched_self
                                    .publish_event(
                                        "watch.fired",
                                        serde_json::to_value(&out).unwrap_or(Value::Null),
                                        None,
                                    )
                                    .await;
                            }
                        }
                    }
                }
            }
        });

        let mut next_conn_id = 1u64;

        #[cfg(unix)]
        if let Some((ul, sock_path)) = unix_listener_opt {
            loop {
                tokio::select! {
                    _ = self.shutdown_notify.notified() => {
                        break;
                    }
                    acc = ul.accept() => {
                        if let Ok((stream, _)) = acc {
                            let cid = next_conn_id;
                            next_conn_id += 1;
                            let d = Arc::clone(self);
                            let (r, w) = stream.into_split();
                            tokio::spawn(async move {
                                d.handle_connection(cid, r, w).await;
                            });
                        }
                    }
                }
            }
            let _ = fs::remove_file(&sock_path);
        }

        if let Some(tl) = tcp_listener_opt {
            loop {
                tokio::select! {
                    _ = self.shutdown_notify.notified() => {
                        break;
                    }
                    acc = tl.accept() => {
                        if let Ok((stream, _)) = acc {
                            let cid = next_conn_id;
                            next_conn_id += 1;
                            let d = Arc::clone(self);
                            let (r, w) = stream.into_split();
                            tokio::spawn(async move {
                                d.handle_connection(cid, r, w).await;
                            });
                        }
                    }
                }
            }
        }

        // Clean shutdown of L1 headless host & remote gateways.
        let gws: Vec<Arc<ManagedRemoteGateway>> =
            self.remotes.lock().await.drain().map(|(_, g)| g).collect();
        for gw in gws {
            gw.close().await;
        }
        self.kernel.shutdown().await;
        if fs::read_to_string(&broker_json_path)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("pid").and_then(|p| p.as_i64()))
            == Some(my_pid)
        {
            let _ = fs::remove_file(&broker_json_path);
        }
        Ok(())
    }

    async fn handle_connection<R, W>(self: Arc<Self>, conn_id: u64, reader: R, mut writer: W)
    where
        R: AsyncRead + Unpin + Send + 'static,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        let (tx, mut rx) = mpsc::unbounded_channel::<String>();
        {
            self.clients.lock().await.insert(
                conn_id,
                ClientConn {
                    conn_id,
                    tx: tx.clone(),
                    authenticated: false,
                    subscribed: false,
                    client_id: format!("anon_{conn_id}"),
                    label: String::new(),
                    kind: "cli".into(),
                    pid: 0,
                    session_id: "default".into(),
                    remote_control: false,
                },
            );
        }

        let writer_task = tokio::spawn(async move {
            while let Some(frame) = rx.recv().await {
                if writer.write_all(frame.as_bytes()).await.is_err() {
                    break;
                }
                let _ = writer.flush().await;
            }
        });

        let mut lines = BufReader::new(reader).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let Ok(msg) = serde_json::from_str::<Value>(trimmed) else {
                continue;
            };

            // Check if this frame is a reverse-RPC response (`perform` reply from Emacs GUI)!
            if msg.get("method").is_none() {
                if let Some(rid) = msg.get("id").and_then(|v| v.as_i64()) {
                    if let Some(waiter) = self.reverse_pending.lock().await.remove(&rid) {
                        if let Some(err_obj) = msg.get("error") {
                            let code = err_obj
                                .get("code")
                                .and_then(|v| v.as_i64())
                                .unwrap_or(-32603);
                            let emsg = err_obj
                                .get("message")
                                .and_then(|v| v.as_str())
                                .unwrap_or("Client perform error");
                            let tag = err_obj
                                .get("data")
                                .and_then(|d| d.get("error"))
                                .and_then(|v| v.as_str())
                                .unwrap_or("external");
                            let mut fail = RpcFail::new(code, emsg, tag);
                            fail.need = err_obj
                                .get("data")
                                .and_then(|d| d.get("need"))
                                .and_then(|v| v.as_str())
                                .map(String::from);
                            fail.hint = err_obj
                                .get("data")
                                .and_then(|d| d.get("hint"))
                                .and_then(|v| v.as_str())
                                .map(String::from);
                            let _ = waiter.send(Err(fail));
                        } else {
                            let _ = waiter.send(Ok(msg
                                .get("result")
                                .cloned()
                                .unwrap_or_else(|| json!({"ok": true}))));
                        }
                    }
                }
                continue;
            }

            let req_id = msg.get("id").cloned().unwrap_or(Value::Null);
            let method = msg
                .get("method")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let params = msg
                .get("params")
                .cloned()
                .unwrap_or_else(|| json!({}));

            if matches!(
                method.as_str(),
                "client.hello" | "client.heartbeat" | "events.subscribe"
            ) {
                let outcome = self.dispatch_rpc(conn_id, &method, params).await;
                if !req_id.is_null() {
                    let reply = match outcome {
                        Ok(res) => json!({
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "result": res,
                        }),
                        Err(fail) => json!({
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "error": fail.to_rpc_error(),
                        }),
                    };
                    if let Ok(mut s) = serde_json::to_string(&reply) {
                        s.push('\n');
                        let _ = tx.send(s);
                    }
                }
                continue;
            }

            let d = Arc::clone(&self);
            let tx_cp = tx.clone();
            // Spawn per-request task so blocking reverse-RPCs (`client.perform`) never stall
            // reading the reverse response on the same client socket!
            tokio::spawn(async move {
                let outcome = d.dispatch_rpc(conn_id, &method, params).await;
                if !req_id.is_null() {
                    let reply = match outcome {
                        Ok(res) => json!({
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "result": res,
                        }),
                        Err(fail) => json!({
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "error": fail.to_rpc_error(),
                        }),
                    };
                    if let Ok(mut s) = serde_json::to_string(&reply) {
                        s.push('\n');
                        let _ = tx_cp.send(s);
                    }
                }
            });
        }

        // Cleanup disconnected client lease
        let removed_cid = {
            let mut cls = self.clients.lock().await;
            cls.remove(&conn_id).map(|c| (c.client_id, c.kind))
        };
        if let Some((cid, kind)) = removed_cid {
            if kind.starts_with("emacs") {
                let _ = self.db.remove_lease(&cid);
            }
        }
        drop(tx);
        let _ = writer_task.await;
    }

    async fn dispatch_rpc(
        self: &Arc<Self>,
        conn_id: u64,
        method: &str,
        p: Value,
    ) -> Result<Value, RpcFail> {
        if method == "client.hello" {
            let tok = str_field(&p, "token", "");
            if tok != self.token {
                return Err(RpcFail::new(ERR_AUTH, "无效的 broker 认证令牌", "auth"));
            }
            let cid = {
                let raw = str_field(&p, "client_id", "");
                if raw.is_empty() {
                    gen_id("cli")
                } else {
                    raw
                }
            };
            let label = {
                let l = str_field(&p, "label", "");
                if l.is_empty() {
                    cid.clone()
                } else {
                    l
                }
            };
            let kind = {
                let k = str_field(&p, "kind", "cli");
                if k.is_empty() {
                    "cli".into()
                } else {
                    k
                }
            };
            let pid = i64_field(&p, "pid", 0);
            let sid = normalize_session_id(&str_field(&p, "session_id", "default"));
            let rc = bool_field(&p, "remote_control");

            // Guard against a secondary scratch client hijacking `store_dir` while an
            // `emacs-gui` client is actively connected!
            let req_store = str_field(&p, "store_dir", "");
            if !req_store.is_empty() {
                let has_active_gui = {
                    let cls = self.clients.lock().await;
                    cls.values().any(|c| {
                        c.conn_id != conn_id
                            && c.authenticated
                            && matches!(c.kind.as_str(), "emacs-gui" | "emacs-tty")
                    })
                };
                if !has_active_gui {
                    let target_p = expand_tilde(&req_store);
                    let canon = crate::vault::clean_canonicalize(&target_p).unwrap_or(target_p);
                    if canon != self.db.store_dir() {
                        let _ = self.db.switch_dir(&canon);
                    }
                }
            }

            {
                let mut cls = self.clients.lock().await;
                if let Some(c) = cls.get_mut(&conn_id) {
                    c.authenticated = true;
                    c.client_id = cid.clone();
                    c.label = label.clone();
                    c.kind = kind.clone();
                    c.pid = pid;
                    c.session_id = sid.clone();
                    c.remote_control = rc;
                }
            }
            if kind.starts_with("emacs") {
                let _ = self.db.upsert_lease(
                    &cid,
                    &label,
                    &kind,
                    &local_hostname(),
                    pid,
                    &sid,
                    rc,
                );
            }
            let latest_seq = self.events.lock().await.seq;
            let worker_available = self.kernel.host.binary_path().is_some();
            return Ok(json!({
                "ok": true,
                "client_id": cid,
                "server_pid": std::process::id(),
                "version": SERVER_VERSION,
                "kernel_version": env!("CARGO_PKG_VERSION"),
                "engine": "rust-kernel",
                "protocol_rev": BROKER_PROTOCOL_REV,
                "capabilities": kernel_capabilities(worker_available),
                "worker_available": worker_available,
                "code_fingerprint": self.code_fingerprint,
                "binary_fingerprint": self.binary_fingerprint,
                "store_dir": self.db.store_dir().to_string_lossy(),
                "latest_seq": latest_seq,
            }));
        }

        // All subsequent methods require an authenticated connection.
        let caller = {
            let cls = self.clients.lock().await;
            let Some(c) = cls.get(&conn_id) else {
                return Err(RpcFail::new(ERR_AUTH, "连接已断开", "auth"));
            };
            if !c.authenticated {
                return Err(RpcFail::new(ERR_AUTH, "请先调用 client.hello", "auth"));
            }
            (
                c.client_id.clone(),
                c.label.clone(),
                c.kind.clone(),
                c.session_id.clone(),
                c.remote_control,
            )
        };
        let (caller_id, caller_label, caller_kind, caller_sid, _caller_rc) = caller;

        match method {
            "server.ping" => Ok(json!({
                "ok": true,
                "pid": std::process::id(),
                "engine": "rust-kernel",
                "protocol_rev": BROKER_PROTOCOL_REV,
            })),

            "server.shutdown" => {
                self.shutdown_notify.notify_waiters();
                Ok(json!({ "ok": true, "stopping": true }))
            }

            "server.dev_ports" => {
                let ports = tokio::task::spawn_blocking(|| {
                    scan_listening_dev_ports(&HashSet::new())
                })
                .await
                .unwrap_or_default();
                Ok(json!({ "ok": true, "ports": ports }))
            }

            "server.status" => {
                let sessions = self.db.list_sessions().map_err(|e| RpcFail::internal(e.to_string()))?;
                let leases = self.db.list_leases(30.0).map_err(|e| RpcFail::internal(e.to_string()))?;
                let (gui_count, any_rc) = {
                    let cls = self.clients.lock().await;
                    let guis: Vec<&ClientConn> = cls
                        .values()
                        .filter(|c| c.authenticated && c.kind.starts_with("emacs"))
                        .collect();
                    let rc_on = guis.iter().any(|c| c.remote_control);
                    (guis.len(), rc_on)
                };
                let rc_status = if gui_count == 0 {
                    "no-app"
                } else if any_rc {
                    "on"
                } else {
                    "off"
                };
                let worker_running = self.kernel.host.is_running().await;
                let worker_available = self.kernel.host.binary_path().is_some();
                let server_live_count = self.kernel.live_count().await;
                let (memory_docs, memory_urls) = self.memory.stats().unwrap_or((0, 0));
                Ok(json!({
                    "ok": true,
                    "server_pid": std::process::id(),
                    "version": SERVER_VERSION,
                    "kernel_version": env!("CARGO_PKG_VERSION"),
                    "engine": "rust-kernel",
                    "protocol_rev": BROKER_PROTOCOL_REV,
                    "capabilities": kernel_capabilities(worker_available),
                    "code_fingerprint": self.code_fingerprint,
                    "binary_fingerprint": self.binary_fingerprint,
                    "app_root": self.app_root.to_string_lossy(),
                    "runtime_dir": self.runtime_dir.to_string_lossy(),
                    "store_dir": self.db.store_dir().to_string_lossy(),
                    "memory_docs": memory_docs,
                    "memory_urls": memory_urls,
                    "remote_control": rc_status,
                    "worker_running": worker_running,
                    "worker_available": worker_available,
                    "server_live_tabs": server_live_count,
                    "sessions": sessions,
                    "clients": leases,
                }))
            }

            "client.heartbeat" => {
                let new_rc = p.get("remote_control").and_then(|v| v.as_bool());
                let new_sid = p
                    .get("session_id")
                    .and_then(|v| v.as_str())
                    .map(normalize_session_id);
                let mut cls = self.clients.lock().await;
                if let Some(c) = cls.get_mut(&conn_id) {
                    if let Some(rc) = new_rc {
                        c.remote_control = rc;
                    }
                    if let Some(sid) = new_sid {
                        c.session_id = sid;
                    }
                    if c.kind.starts_with("emacs") {
                        let _ = self.db.upsert_lease(
                            &c.client_id,
                            &c.label,
                            &c.kind,
                            &local_hostname(),
                            c.pid,
                            &c.session_id,
                            c.remote_control,
                        );
                    }
                }
                Ok(json!({ "ok": true }))
            }

            "client.list" => {
                let leases = self.db.list_leases(30.0).map_err(|e| RpcFail::internal(e.to_string()))?;
                Ok(json!({ "clients": leases }))
            }

            "events.subscribe" => {
                let since = i64_field(&p, "since_seq", -1);
                {
                    let mut cls = self.clients.lock().await;
                    if let Some(c) = cls.get_mut(&conn_id) {
                        c.subscribed = true;
                    }
                }
                let (latest, gap, missed) = {
                    let evs = self.events.lock().await;
                    let (g, m) = if since >= 0 {
                        evs.replay_since(since)
                    } else {
                        (false, Vec::new())
                    };
                    (evs.seq, g, m)
                };
                Ok(json!({
                    "subscribed": true,
                    "latest_seq": latest,
                    "resync_required": gap,
                    "replayed": missed,
                }))
            }

            // ---------------------------------------------------------------
            // Sessions & Tabs (Schema v4/v5)
            // ---------------------------------------------------------------

            "session.list" => {
                let mut sessions = self
                    .db
                    .list_sessions()
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                let cls = self.clients.lock().await;
                for s in &mut sessions {
                    let sid = str_field(s, "session_id", "");
                    let attached: Vec<String> = cls
                        .values()
                        .filter(|c| {
                            c.authenticated
                                && c.kind.starts_with("emacs")
                                && c.session_id == sid
                        })
                        .map(|c| {
                            if c.label.is_empty() {
                                c.client_id.clone()
                            } else {
                                c.label.clone()
                            }
                        })
                        .collect();
                    if let Some(obj) = s.as_object_mut() {
                        obj.insert("clients".into(), json!(attached));
                    }
                }
                Ok(json!({ "sessions": sessions }))
            }

            "session.get" => {
                let sid = self.param_session(&p, &caller_sid);
                self.db
                    .get_session(&sid)
                    .map_err(|e| RpcFail::internal(e.to_string()))
            }

            "session.create" => {
                let sid = normalize_session_id(&str_field(
                    &p,
                    "session_id",
                    &str_field(&p, "label", "default"),
                ));
                let lbl = str_field(&p, "label", &sid);
                let sc = str_field(
                    &p,
                    "scope",
                    if sid == "default" { "global" } else { "named" },
                );
                let proj = str_field(&p, "project_root", "");
                let meta = self
                    .db
                    .ensure_session(&sid, Some(&lbl), Some(&sc), &proj, "")
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                self.publish_event("session.created", meta.clone(), None)
                    .await;
                Ok(meta)
            }

            "session.fork" => {
                let src = normalize_session_id(&str_field(&p, "source_session_id", &caller_sid));
                let default_dst = format!("{src}-fork");
                let dst = str_field(
                    &p,
                    "new_session_id",
                    &str_field(&p, "new_label", &default_dst),
                );
                let lbl = str_field(&p, "new_label", &dst);
                let res = self
                    .db
                    .fork_session(&src, &dst, Some(&lbl))
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                self.publish_event(
                    "session.forked",
                    json!({ "source": src, "session": res }),
                    None,
                )
                .await;
                Ok(res)
            }

            "session.delete" => {
                let sid = str_field(&p, "session_id", "").trim().to_string();
                if sid.is_empty() {
                    return Err(RpcFail::usage("缺少 session_id"));
                }
                if let Ok(tabs) = self.db.list_tabs(Some(&sid)) {
                    for t in tabs {
                        let tid = str_field(&t, "tab_id", "");
                        if !tid.is_empty() && self.kernel.host.has_tab(&tid).await {
                            let _ = self.kernel.host.destroy_tab(&tid).await;
                        }
                    }
                }
                self.db
                    .delete_session(&sid)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                self.publish_event("session.deleted", json!({ "session_id": sid }), None)
                    .await;
                Ok(json!({ "deleted": sid }))
            }

            "session.notify_flushed" => {
                let sid = self.param_session(&p, &caller_sid);
                if let Some(c) = self.clients.lock().await.get_mut(&conn_id) {
                    c.session_id = sid.clone();
                }
                let snap = self
                    .db
                    .get_session(&sid)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                let tabs = snap
                    .get("tabs")
                    .and_then(|v| v.as_array())
                    .cloned()
                    .unwrap_or_default();
                self.publish_event(
                    "session.synced",
                    json!({
                        "session_id": sid,
                        "source_client": caller_id,
                        "tabs": tabs,
                    }),
                    Some(&caller_id),
                )
                .await;
                self.mirror_to_remote_if_linked(&sid).await;
                Ok(json!({ "ok": true, "tab_count": tabs.len() }))
            }

            "session.mirror_tabs" => {
                let sid = self.param_session(&p, &caller_sid);
                let tabs_in = p
                    .get("tabs")
                    .and_then(|v| v.as_array())
                    .cloned()
                    .unwrap_or_default();
                let act_tid = str_field(&p, "active_tab_id", "");

                // Preserve ONLY genuinely live `server-live` pinned daemons currently running in L1;
                // dead/legacy `headless` rows omitted from `tabs_in` are authoritatively deleted!
                let live_ids = self.kernel.host.active_tab_ids().await;
                let incoming_ids: HashSet<String> = tabs_in
                    .iter()
                    .map(|t| str_field(t, "tab_id", ""))
                    .filter(|s| !s.is_empty())
                    .collect();

                if let Ok(old_tabs) = self.db.list_tabs(Some(&sid)) {
                    for ot in old_tabs {
                        let otid = str_field(&ot, "tab_id", "");
                        let hmode = str_field(&ot, "host_mode", "");
                        if !incoming_ids.contains(&otid)
                            && live_ids.contains(&otid)
                            && hmode != "server-live"
                        {
                            let _ = self.kernel.host.destroy_tab(&otid).await;
                        }
                    }
                }

                let preserve_pinned = p
                    .get("preserve_worker_tabs")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let owner = if caller_kind == "emacs-gui" {
                    &caller_id
                } else {
                    ""
                };
                let synced = self
                    .db
                    .mirror_session_tabs(&sid, &tabs_in, &act_tid, owner, preserve_pinned)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                self.publish_event(
                    "session.synced",
                    json!({
                        "session_id": sid,
                        "source_client": caller_id,
                        "tabs": synced,
                    }),
                    Some(&caller_id),
                )
                .await;
                Ok(json!({
                    "ok": true,
                    "tab_count": synced.len(),
                    "tabs": synced,
                }))
            }

            // ---------------------------------------------------------------
            // L0 OriginVault Sync (`cookies.sync`, `storage.sync`, `vault.checkout`)
            // ---------------------------------------------------------------

            "cookies.sync" => {
                let sid = self.param_session(&p, &caller_sid);
                let dir = str_field(&p, "direction", "push");
                if dir == "pull" {
                    let cks = self
                        .db
                        .load_cookies_json(&sid)
                        .map_err(|e| RpcFail::internal(e.to_string()))?;
                    let seq = self.db.current_vault_seq().unwrap_or(0);
                    return Ok(json!({
                        "ok": true,
                        "session_id": sid,
                        "vault_seq": seq,
                        "count": cks.len(),
                        "cookies": cks,
                    }));
                }
                let incoming = p
                    .get("cookies")
                    .and_then(|v| v.as_array())
                    .cloned()
                    .unwrap_or_default();
                let act_doms: Option<Vec<String>> = p
                    .get("active_domains")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|x| x.as_str().map(String::from))
                            .collect()
                    });
                let ephem = bool_field(&p, "ephemeral");
                let summary = self
                    .db
                    .commit_cookies_json(&sid, &incoming, act_doms.as_deref(), ephem)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                if summary.changed > 0 && !incoming.is_empty() {
                    let _ = self
                        .kernel
                        .host
                        .push_cookies_to_live_tabs(&sid, &incoming)
                        .await;
                }
                self.publish_event(
                    "cookies.updated",
                    json!({
                        "session_id": sid,
                        "source_client": caller_id,
                        "vault_seq": summary.vault_seq,
                        "count": summary.total,
                    }),
                    Some(&caller_id),
                )
                .await;
                Ok(json!({
                    "ok": true,
                    "session_id": sid,
                    "vault_seq": summary.vault_seq,
                    "changed": summary.changed,
                    "count": summary.total,
                }))
            }

            "storage.sync" => {
                let sid = self.param_session(&p, &caller_sid);
                let dir = str_field(&p, "direction", "push");
                if dir == "pull" {
                    let origins = self
                        .db
                        .load_storage_json(&sid)
                        .map_err(|e| RpcFail::internal(e.to_string()))?;
                    let count = origins.as_object().map(|m| m.len()).unwrap_or(0);
                    return Ok(json!({
                        "ok": true,
                        "session_id": sid,
                        "count": count,
                        "origins": origins,
                    }));
                }
                let origins_in = p.get("origins").cloned().unwrap_or_else(|| json!({}));
                let allow_empty = bool_field(&p, "allow_empty");
                let ephem = bool_field(&p, "ephemeral");
                let summary = self
                    .db
                    .commit_storage_json(&sid, &origins_in, allow_empty, ephem)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                self.publish_event(
                    "storage.updated",
                    json!({
                        "session_id": sid,
                        "source_client": caller_id,
                        "vault_seq": summary.vault_seq,
                        "count": summary.total,
                    }),
                    Some(&caller_id),
                )
                .await;
                Ok(json!({
                    "ok": true,
                    "session_id": sid,
                    "vault_seq": summary.vault_seq,
                    "count": summary.total,
                }))
            }

            // ---------------------------------------------------------------
            // Tab Operations & Activity Bus
            // ---------------------------------------------------------------

            "tab.list" => {
                let sid_opt = p.get("session_id").and_then(|v| v.as_str());
                let tabs = self
                    .db
                    .list_tabs(sid_opt)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                Ok(json!({ "tabs": tabs }))
            }

            "tab.open" => {
                let sid = self.param_session(&p, &caller_sid);
                let raw_url = str_field(&p, "url", "").trim().to_string();
                if raw_url.is_empty() {
                    return Err(RpcFail::usage("tab.open 缺少 url"));
                }
                let url = self.normalize_open_target_url(&raw_url, &p).await?;
                let bg = bool_field(&p, "background");
                let pin = bool_field(&p, "pin");
                let prof = {
                    let s = str_field(&p, "profile", "default");
                    if s.is_empty() { "default".into() } else { s }
                };
                let hmode = {
                    let s = str_field(&p, "host_mode", "embedded");
                    if s.is_empty() { "embedded".into() } else { s }
                };

                if matches!(hmode.as_str(), "headless" | "floating" | "server-live") {
                    let tid = {
                        let s = str_field(&p, "tab_id", "");
                        if s.is_empty() { gen_id("tab") } else { s }
                    };
                    let px = self.effective_proxy_for(&sid, &prof).await;
                    let tab = self
                        .db
                        .open_or_append_tab(
                            &sid,
                            &url,
                            Some(&tid),
                            "",
                            &prof,
                            pin,
                            !bg,
                            &hmode,
                            "worker",
                        )
                        .map_err(|e| RpcFail::internal(e.to_string()))?;
                    if hmode == "floating" {
                        let wstore = self.db.store_dir().join("worker-store");
                        self.kernel
                            .host
                            .spawn_hydrated_tab(
                                &self.db,
                                &sid,
                                &tid,
                                &url,
                                "floating",
                                &wstore,
                                None,
                                None,
                                1.0,
                                false,
                                px.as_deref(),
                            )
                            .await
                            .map_err(RpcFail::internal)?;
                    } else {
                        self.kernel
                            .promote_bg(&tid, hmode == "server-live", None, px.as_deref())
                            .await
                            .map_err(RpcFail::internal)?;
                    }
                    let fresh = self
                        .db
                        .get_tab(&tid)
                        .map_err(|e| RpcFail::internal(e.to_string()))?
                        .unwrap_or(tab);
                    self.publish_event("tab.opened", json!({ "tab": fresh, "background": bg }), None)
                        .await;
                    return Ok(fresh);
                }

                let gui_owner = self.first_gui_client_id(&sid).await;
                let req_tid = {
                    let s = str_field(&p, "tab_id", "");
                    if s.is_empty() { None } else { Some(s) }
                };
                let owner_str = if !bg {
                    gui_owner.as_deref().unwrap_or("")
                } else {
                    ""
                };
                let tab = self
                    .db
                    .open_or_append_tab(
                        &sid,
                        &url,
                        req_tid.as_deref(),
                        "",
                        &prof,
                        pin,
                        !bg,
                        "embedded",
                        owner_str,
                    )
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                if gui_owner.is_none() {
                    let _ = self.db.enqueue_pending(
                        &sid,
                        "tab.open",
                        &json!({
                            "tab_id": tab["tab_id"],
                            "url": url,
                            "pin": pin,
                            "profile": prof,
                            "background": bg,
                        }),
                    );
                }
                self.publish_event(
                    "tab.opened",
                    json!({ "tab": tab, "background": bg }),
                    None,
                )
                .await;
                self.mirror_to_remote_if_linked(&sid).await;
                Ok(tab)
            }

            "tab.close" => {
                let tid = self.resolve_tab_id(&p, &caller_sid)?;
                let cur = self
                    .db
                    .get_tab(&tid)
                    .map_err(|e| RpcFail::internal(e.to_string()))?
                    .ok_or_else(|| RpcFail::not_found(format!("标签 {tid} 不存在")))?;
                let sid = str_field(&cur, "session_id", "default");
                if self.kernel.host.has_tab(&tid).await {
                    let _ = self.kernel.demote_fg_or_suspend(&tid, "", false).await;
                }
                let closed = self
                    .db
                    .close_tab(&tid)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                self.publish_event(
                    "tab.closed",
                    json!({ "tab_id": tid, "session_id": sid }),
                    None,
                )
                .await;
                self.mirror_to_remote_if_linked(&sid).await;
                Ok(json!({ "closed": tid, "tab": closed }))
            }

            "tab.claim" => {
                let tid = self.resolve_tab_id(&p, &caller_sid)?;
                let (updated, flush) = self
                    .kernel
                    .demote_fg_or_suspend(&tid, &caller_id, false)
                    .await
                    .map_err(RpcFail::internal)?;
                self.publish_event(
                    "tab.claimed",
                    json!({ "tab": updated, "new_owner": caller_id }),
                    None,
                )
                .await;
                Ok(json!({
                    "tab": updated,
                    "flushed_from_worker": flush.is_some(),
                }))
            }

            "activity.list" => {
                let only_blocked = bool_field(&p, "only_blocked");
                let sid_opt = p.get("session_id").and_then(|v| v.as_str());
                let tabs = self
                    .db
                    .list_tabs(sid_opt)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                let items: Vec<Value> = tabs
                    .into_iter()
                    .filter(|t| {
                        if only_blocked {
                            bool_field(t, "need_human")
                        } else {
                            str_field(t, "act_state", "idle") != "idle"
                        }
                    })
                    .collect();
                Ok(json!({ "activities": items }))
            }

            "activity.set" => {
                let tid = self.resolve_tab_id(&p, &caller_sid)?;
                let state = str_field(&p, "state", "working");
                if !matches!(
                    state.as_str(),
                    "idle" | "working" | "blocked" | "done" | "error" | "daemon"
                ) {
                    return Err(RpcFail::usage(format!("非法状态 {state}")));
                }
                let need_h = p
                    .get("need_human")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(state == "blocked");
                let updated = self
                    .db
                    .update_tab(
                        &tid,
                        &TabUpdateFields {
                            act_state: Some(state),
                            act_kind: Some(str_field(&p, "kind", "")),
                            act_msg: Some(str_field(&p, "msg", "")),
                            need_human: Some(need_h),
                            ..Default::default()
                        },
                    )
                    .map_err(|e| RpcFail::internal(e.to_string()))?
                    .ok_or_else(|| RpcFail::not_found(format!("标签 {tid} 不存在")))?;
                self.publish_event("activity.changed", json!({ "tab": updated }), None)
                    .await;
                Ok(json!({ "tab": updated }))
            }

            "activity.resolve" => {
                let tid = self.resolve_tab_id(&p, &caller_sid)?;
                let updated = self
                    .kernel
                    .resolve_blocked_input(&tid)
                    .await
                    .map_err(RpcFail::internal)?
                    .ok_or_else(|| RpcFail::not_found(format!("标签 {tid} 不存在")))?;
                let payload = json!({
                    "tab_id": tid,
                    "resolved": true,
                    "url": updated["url"],
                    "title": updated["title"],
                    "result": p.get("result").cloned().unwrap_or(Value::Null),
                });
                self.publish_event("activity.resolved", payload.clone(), None)
                    .await;
                Ok(payload)
            }

            "prompt.request" => {
                let has_rc_gui = {
                    let cls = self.clients.lock().await;
                    cls.values()
                        .any(|c| c.authenticated && c.kind.starts_with("emacs") && c.remote_control)
                };
                if !has_rc_gui {
                    return Err(RpcFail::blocked_human(
                        "没有已开启 Remote Control 的 Emacs 客户端可响应交互弹窗",
                        Some("执行 M-x egfx-browser-remote-control-toggle"),
                    ));
                }
                let pid = gen_id("prm");
                let (tx, rx) = oneshot::channel();
                self.prompts.lock().await.insert(pid.clone(), tx);
                self.publish_event(
                    "prompt.requested",
                    json!({
                        "prompt_id": pid,
                        "title": str_field(&p, "title", "Browser Prompt"),
                        "choices": p.get("choices").cloned().unwrap_or_else(|| json!([])),
                    }),
                    None,
                )
                .await;
                let t_sec = f64_field(&p, "timeout", 120.0);
                let res = timeout(Duration::from_secs_f64(t_sec), rx).await;
                self.prompts.lock().await.remove(&pid);
                self.publish_event("prompt.dismissed", json!({ "prompt_id": pid }), None)
                    .await;
                match res {
                    Ok(Ok(val)) => Ok(val),
                    _ => Err(RpcFail::timeout("交互弹窗等待超时")),
                }
            }

            "prompt.reply" => {
                let pid = str_field(&p, "prompt_id", "");
                if let Some(tx) = self.prompts.lock().await.remove(&pid) {
                    let _ = tx.send(json!({
                        "ok": true,
                        "value": p.get("value").cloned().unwrap_or(Value::Null),
                        "client": caller_label,
                    }));
                }
                Ok(json!({ "ok": true }))
            }

            // ---------------------------------------------------------------
            // Live-DOM Client / Headless Worker Dispatch (`client.perform`)
            // ---------------------------------------------------------------

            "client.perform" => self.handle_client_perform(&p, &caller_sid).await,

            // ---------------------------------------------------------------
            // Static Mount, Remote FS & Cookie-Authenticated Downloads
            // ---------------------------------------------------------------

            "static.mount" => {
                let path = str_field(&p, "path", "");
                if path.is_empty() {
                    return Err(RpcFail::usage("static.mount 缺少 path"));
                }
                self.static_server
                    .mount_path(&path)
                    .await
                    .map_err(RpcFail::internal)
            }

            "fs.list" => {
                let raw_p = str_field(&p, "path", "~");
                let dir = expand_tilde(if raw_p.is_empty() { "~" } else { &raw_p });
                let rd = fs::read_dir(&dir)
                    .map_err(|e| RpcFail::not_found(format!("目录不可读 ({}): {e}", dir.display())))?;
                let mut entries = Vec::new();
                for ent in rd.flatten().take(500) {
                    let meta = ent.metadata().ok();
                    let is_dir = meta.as_ref().is_some_and(|m| m.is_dir());
                    let size = meta.as_ref().map(|m| m.len()).unwrap_or(0);
                    entries.push(json!({
                        "name": ent.file_name().to_string_lossy(),
                        "path": ent.path().to_string_lossy(),
                        "is_dir": is_dir,
                        "size": size,
                    }));
                }
                entries.sort_by(|a, b| {
                    let ad = bool_field(a, "is_dir");
                    let bd = bool_field(b, "is_dir");
                    bd.cmp(&ad)
                        .then_with(|| str_field(a, "name", "").cmp(&str_field(b, "name", "")))
                });
                Ok(json!({
                    "ok": true,
                    "path": crate::vault::clean_canonicalize(&dir).unwrap_or(dir).to_string_lossy(),
                    "entries": entries,
                }))
            }

            "fs.read_chunk" => {
                let raw_p = str_field(&p, "path", "");
                let offset = i64_field(&p, "offset", 0).max(0) as u64;
                let length = i64_field(&p, "length", 65536).clamp(1, 1048576) as usize;
                let fpath = expand_tilde(&raw_p);
                let mut file = fs::File::open(&fpath)
                    .map_err(|e| RpcFail::not_found(format!("文件不可读 ({raw_p}): {e}")))?;
                let total = file.metadata().map(|m| m.len()).unwrap_or(0);
                let _ = file.seek(SeekFrom::Start(offset));
                let mut buf = vec![0u8; length];
                let n = file
                    .read(&mut buf)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                buf.truncate(n);
                let eof = offset + (n as u64) >= total || n == 0;
                Ok(json!({
                    "ok": true,
                    "offset": offset,
                    "read": n,
                    "total": total,
                    "eof": eof,
                    "data_b64": base64_encode(&buf),
                }))
            }

            "fs.write_chunk" => {
                let raw_p = str_field(&p, "path", "");
                if raw_p.trim().is_empty() {
                    return Err(RpcFail::usage("fs.write_chunk 缺少 path"));
                }
                let mut fpath = expand_tilde(&raw_p);
                if fpath.is_dir() {
                    let fname = str_field(&p, "file_name", "transfer.bin");
                    let safe_name = Path::new(&fname)
                        .file_name()
                        .map(|s| s.to_os_string())
                        .unwrap_or_else(|| "transfer.bin".into());
                    fpath = fpath.join(safe_name);
                }
                if let Some(parent) = fpath.parent() {
                    let _ = fs::create_dir_all(parent);
                }
                let offset = i64_field(&p, "offset", 0).max(0) as u64;
                let trunc = bool_field(&p, "truncate") || offset == 0;
                let raw = base64_decode(&str_field(&p, "data_b64", ""));
                let mut opts = fs::OpenOptions::new();
                opts.create(true).write(true);
                if trunc {
                    opts.truncate(true);
                }
                let mut file = opts
                    .open(&fpath)
                    .map_err(|e| RpcFail::internal(format!("打开目标文件失败: {e}")))?;
                file.seek(SeekFrom::Start(offset))
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                file.write_all(&raw)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                let _ = file.flush();
                let mut out = json!({
                    "ok": true,
                    "path": fpath.to_string_lossy(),
                    "offset": offset,
                    "written": raw.len(),
                });
                if bool_field(&p, "finalize") {
                    if let Ok(meta) = fs::metadata(&fpath) {
                        out["size"] = json!(meta.len());
                        if meta.len() <= 64 * 1024 * 1024 {
                            if let Ok(all) = fs::read(&fpath) {
                                out["hash"] = json!(blake2b_hex(&all));
                            }
                        }
                    }
                }
                Ok(out)
            }

            "download.start" => self.handle_download_start(&p, &caller_sid).await,

            "download.cancel" => {
                let dl_id = str_field(&p, "download_id", "");
                if let Some(flag) = self.downloads_cancel.lock().await.get(&dl_id) {
                    flag.store(true, Ordering::Relaxed);
                }
                Ok(json!({ "ok": true, "download_id": dl_id, "canceled": true }))
            }

            // ---------------------------------------------------------------
            // Remote Gateway Management & Federation (`remote.*`)
            // ---------------------------------------------------------------

            "remote.status" => {
                let mut live_map = load_live_remotes_file(&self.runtime_dir);
                for (slug, off) in self.offline_remotes.lock().await.iter() {
                    live_map.insert(slug.clone(), off.clone());
                }
                let gws: Vec<(String, Arc<ManagedRemoteGateway>)> = self
                    .remotes
                    .lock()
                    .await
                    .iter()
                    .map(|(k, v)| (k.clone(), Arc::clone(v)))
                    .collect();
                for (slug, gw) in gws {
                    live_map.insert(slug, gw.status_json().await);
                }
                let list: Vec<Value> = live_map.into_values().collect();
                Ok(json!({ "ok": true, "count": list.len(), "remotes": list }))
            }

            "remote.connect" => self.handle_remote_connect(&p).await,

            "remote.disconnect" => {
                let host_or_slug = str_field(&p, "slug", &str_field(&p, "host", ""));
                let keep_saved = bool_field(&p, "keep_saved");
                let mut removed = Vec::new();
                let targets: Vec<(String, Arc<ManagedRemoteGateway>)> = {
                    let mut gws = self.remotes.lock().await;
                    if host_or_slug.is_empty() || host_or_slug == "all" {
                        gws.drain().collect()
                    } else {
                        let ep = parse_ssh_endpoint(&host_or_slug, None);
                        let slug = sanitize_remote_slug(&ep.display_host, ep.ssh_port);
                        let mut matched_key = gws.contains_key(&slug).then_some(slug.clone());
                        if matched_key.is_none() {
                            matched_key = gws
                                .iter()
                                .find(|(k, g)| {
                                    *k == &host_or_slug
                                        || g.host.eq_ignore_ascii_case(&host_or_slug)
                                        || g.host.eq_ignore_ascii_case(&ep.display_host)
                                })
                                .map(|(k, _)| k.clone());
                        }
                        matched_key
                            .and_then(|k| gws.remove(&k).map(|g| (k, g)))
                            .into_iter()
                            .collect()
                    }
                };
                for (slug, gw) in targets {
                    gw.close().await;
                    removed.push(slug);
                }
                {
                    let mut offs = self.offline_remotes.lock().await;
                    if host_or_slug.is_empty() || host_or_slug == "all" {
                        removed.extend(offs.drain().map(|(k, _)| k));
                    } else {
                        let ep = parse_ssh_endpoint(&host_or_slug, None);
                        let slug = sanitize_remote_slug(&ep.display_host, ep.ssh_port);
                        if offs.remove(&slug).is_some() {
                            removed.push(slug.clone());
                        }
                        let extra: Vec<String> = offs
                            .iter()
                            .filter(|(k, v)| {
                                *k == &host_or_slug
                                    || str_field(v, "host", "").eq_ignore_ascii_case(&host_or_slug)
                            })
                            .map(|(k, _)| k.clone())
                            .collect();
                        for k in extra {
                            offs.remove(&k);
                            removed.push(k);
                        }
                    }
                }
                if !keep_saved {
                    if host_or_slug.is_empty() || host_or_slug == "all" {
                        self.clear_saved_remotes();
                    } else {
                        self.remove_saved_remote(&host_or_slug, &removed);
                    }
                }
                self.persist_remotes_json().await;
                Ok(json!({ "ok": true, "disconnected": removed }))
            }

            "remote.egress" => {
                let mode = str_field(&p, "egress_mode", "split");
                let slug = sanitize_remote_slug(&str_field(&p, "slug", &str_field(&p, "host", "")), None);
                let gws: Vec<Arc<ManagedRemoteGateway>> = {
                    let map = self.remotes.lock().await;
                    if slug.is_empty() || slug == "remote" {
                        map.values().cloned().collect()
                    } else {
                        map.get(&slug).cloned().into_iter().collect()
                    }
                };
                for gw in &gws {
                    gw.set_egress_mode(&mode).await;
                }
                self.persist_remotes_json().await;
                Ok(json!({ "ok": true, "egress_mode": mode, "updated": gws.len() }))
            }

            "remote.ports" => {
                let mut all = Vec::new();
                let gws: Vec<Arc<ManagedRemoteGateway>> =
                    self.remotes.lock().await.values().cloned().collect();
                for gw in gws {
                    let st = gw.status_json().await;
                    if let Some(arr) = st.get("dev_ports").and_then(|v| v.as_array()) {
                        for item in arr {
                            all.push(item.clone());
                        }
                    }
                }
                Ok(json!({ "ok": true, "ports": all }))
            }

            "remote.rebind_p2p" => {
                let gws: Vec<Arc<ManagedRemoteGateway>> =
                    self.remotes.lock().await.values().cloned().collect();
                let Some(gw) = gws.first() else {
                    return Err(RpcFail::not_found("当前无活跃远程网关"));
                };
                let new_port = gw.rebind_p2p().await.map_err(RpcFail::internal)?;
                Ok(json!({ "ok": true, "local_udp_port": new_port }))
            }

            "remote.sync" => {
                let sid = self.param_session(&p, &caller_sid);
                self.mirror_to_remote_if_linked(&sid).await;
                Ok(json!({ "ok": true, "session_id": sid }))
            }

            "remote.push_cookies" => {
                let sid = self.param_session(&p, &caller_sid);
                let cks = p
                    .get("cookies")
                    .and_then(|v| v.as_array())
                    .cloned()
                    .unwrap_or_default();
                let act_doms: Option<Vec<String>> = p
                    .get("active_domains")
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect());
                let summary = self
                    .db
                    .commit_cookies_json(&sid, &cks, act_doms.as_deref(), false)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                if let Some(gw) = self.gateway_for_session(&sid).await {
                    let _ = gw
                        .remote_rpc(
                            "cookies.sync",
                            json!({
                                "session_id": gw.remote_session,
                                "direction": "push",
                                "cookies": cks,
                                "active_domains": p.get("active_domains").cloned().unwrap_or(Value::Null),
                            }),
                            5.0,
                        )
                        .await;
                }
                Ok(json!({ "ok": true, "count": summary.total, "vault_seq": summary.vault_seq }))
            }

            "remote.push_storage" => {
                let sid = self.param_session(&p, &caller_sid);
                let origins = p.get("origins").cloned().unwrap_or_else(|| json!({}));
                let allow_e = bool_field(&p, "allow_empty");
                let summary = self
                    .db
                    .commit_storage_json(&sid, &origins, allow_e, false)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                if let Some(gw) = self.gateway_for_session(&sid).await {
                    let _ = gw
                        .remote_rpc(
                            "storage.sync",
                            json!({
                                "session_id": gw.remote_session,
                                "direction": "push",
                                "origins": origins,
                                "allow_empty": allow_e,
                            }),
                            5.0,
                        )
                        .await;
                }
                Ok(json!({ "ok": true, "count": summary.total, "vault_seq": summary.vault_seq }))
            }

            "remote.forward_url" => {
                let raw_u = str_field(&p, "url", "");
                let host_p = str_field(&p, "host", &str_field(&p, "node", ""));
                let sid = self.param_session(&p, &caller_sid);
                let prof = str_field(&p, "profile", "");
                let gw_opt = if !host_p.is_empty() {
                    self.gateway_by_node_name(&host_p).await
                } else {
                    let gws = self.remotes.lock().await;
                    gws.values()
                        .find(|g| {
                            (!prof.is_empty() && g.profile == prof) || g.session_id == sid
                        })
                        .or_else(|| gws.values().next())
                        .cloned()
                };
                let resolved = if let Some(gw) = gw_opt {
                    gw.ensure_loopback_forward(&raw_u).await
                } else {
                    raw_u
                };
                Ok(json!({ "ok": true, "url": resolved }))
            }

            "remote.mount_port" => {
                let host_p = str_field(&p, "host", &str_field(&p, "node", ""));
                let rport = i64_field(&p, "remote_port", i64_field(&p, "port", 0)) as u16;
                if host_p.is_empty() || host_p == "local" || rport == 0 {
                    return Err(RpcFail::usage("remote.mount_port 需要远端 host 与 port"));
                }
                let req_lp = p
                    .get("local_port")
                    .and_then(|v| v.as_u64())
                    .filter(|v| *v > 0 && *v <= 65535)
                    .map(|v| v as u16);
                let gw = self
                    .gateway_by_node_name(&host_p)
                    .await
                    .ok_or_else(|| RpcFail::not_found(format!("未找到在线远端节点: {host_p}")))?;
                let lport = gw.mount_port(rport, req_lp).await.map_err(RpcFail::internal)?;
                let payload = json!({
                    "ok": true,
                    "host": gw.host,
                    "slug": gw.slug,
                    "remote_port": rport,
                    "local_port": lport,
                    "local_url": format!("http://127.0.0.1:{lport}"),
                    "mesh_url": format!("http://{}.mesh:{rport}", gw.slug),
                });
                self.publish_event("remote.port_mounted", payload.clone(), None)
                    .await;
                Ok(payload)
            }

            "remote.unmount_port" => {
                let host_p = str_field(&p, "host", &str_field(&p, "node", ""));
                let rport = i64_field(&p, "remote_port", i64_field(&p, "port", 0)) as u16;
                let gw = self
                    .gateway_by_node_name(&host_p)
                    .await
                    .ok_or_else(|| RpcFail::not_found(format!("未找到在线远端节点: {host_p}")))?;
                let freed = gw.unmount_port(rport).await;
                let payload = json!({
                    "ok": true,
                    "host": gw.host,
                    "remote_port": rport,
                    "unmounted_local_port": freed,
                });
                self.publish_event("remote.port_unmounted", payload.clone(), None)
                    .await;
                Ok(payload)
            }

            "remote.mounted_ports" => {
                let mut all = Vec::new();
                for gw in self.live_gateways().await {
                    all.extend(gw.list_mounted_ports().await);
                }
                Ok(json!({ "ok": true, "count": all.len(), "mounts": all }))
            }

            "remote.fs_list" => {
                let sid = self.param_session(&p, &caller_sid);
                let gw = self
                    .gateway_for_session(&sid)
                    .await
                    .ok_or_else(|| RpcFail::not_found("当前未连接远程浏览器服务"))?;
                gw.remote_rpc("fs.list", p, 8.0)
                    .await
                    .map_err(RpcFail::internal)
            }

            "remote.open_file" => {
                let sid = self.param_session(&p, &caller_sid);
                let host_p = str_field(&p, "host", &str_field(&p, "node", ""));
                let rpath = {
                    let rp = str_field(&p, "remote_path", "");
                    if rp.is_empty() {
                        str_field(&p, "path", "")
                    } else {
                        rp
                    }
                };
                if rpath.is_empty() {
                    return Err(RpcFail::usage("remote.open_file 缺少 remote_path"));
                }
                let bg = bool_field(&p, "background");
                let open_tab = p.get("open_tab").and_then(|v| v.as_bool()).unwrap_or(true);
                let gw = if !host_p.is_empty() {
                    self.gateway_by_node_name(&host_p).await
                } else {
                    match self.gateway_for_session(&sid).await {
                        Some(g) => Some(g),
                        None => self.live_gateways().await.into_iter().next(),
                    }
                }
                .ok_or_else(|| RpcFail::not_found("当前未连接远程浏览器服务"))?;

                let (mapped_u, resolved_path, title, mount_prefix, mesh_dir_prefix) =
                    match gw
                        .remote_rpc("static.mount", json!({ "path": rpath }), 8.0)
                        .await
                    {
                        Ok(mounted) => {
                            let raw_u = str_field(&mounted, "url", "");
                            if raw_u.is_empty() {
                                return Err(RpcFail::internal("远端静态文件挂载未返回 URL"));
                            }
                            let mapped = gw.ensure_loopback_forward(&raw_u).await;
                            let r_full = {
                                let mp = str_field(&mounted, "path", "");
                                if !mp.is_empty() {
                                    mp
                                } else {
                                    let root = str_field(&mounted, "root_dir", "");
                                    let ent = str_field(&mounted, "entry", "");
                                    if !root.is_empty() && !ent.is_empty() {
                                        format!("{}/{}", root.trim_end_matches('/'), ent)
                                    } else if !root.is_empty() {
                                        root
                                    } else {
                                        rpath.clone()
                                    }
                                }
                            };
                            let ttl = {
                                let nm = str_field(&mounted, "name", "");
                                if !nm.is_empty() {
                                    nm
                                } else {
                                    Path::new(&r_full)
                                        .file_name()
                                        .and_then(|s| s.to_str())
                                        .unwrap_or(&r_full)
                                        .to_string()
                                }
                            };
                            let m_pfx = extract_static_mount_prefix(&mapped);
                            let root_d = str_field(&mounted, "root_dir", "");
                            let d_pfx = if !root_d.is_empty() {
                                format!(
                                    "{}/",
                                    format_mesh_file_uri(&gw.host, root_d.trim_end_matches('/'))
                                )
                            } else {
                                String::new()
                            };
                            (mapped, r_full, ttl, m_pfx, d_pfx)
                        }
                        Err(_) => {
                            let read_res = gw
                                .remote_rpc("vfs.read", json!({ "path": rpath }), 10.0)
                                .await
                                .map_err(RpcFail::internal)?;
                            let txt = str_field(&read_res, "text", "");
                            let ext = Path::new(&rpath)
                                .extension()
                                .and_then(|s| s.to_str())
                                .unwrap_or("html");
                            let (u, _) = stage_show_payload(
                                &self.runtime_dir,
                                &txt,
                                Some(ext),
                                Some(&rpath),
                            )
                            .map_err(RpcFail::internal)?;
                            let ttl = Path::new(&rpath)
                                .file_name()
                                .and_then(|s| s.to_str())
                                .unwrap_or(&rpath)
                                .to_string();
                            (u, rpath.clone(), ttl, String::new(), String::new())
                        }
                    };
                let canonical_url = format_mesh_file_uri(&gw.host, &resolved_path);
                let tab = if open_tab {
                    let gui_owner = self.first_gui_client_id(&gw.session_id).await;
                    let owner_str = if !bg {
                        gui_owner.as_deref().unwrap_or("")
                    } else {
                        ""
                    };
                    let t = self
                        .db
                        .open_or_append_tab(
                            &gw.session_id,
                            &mapped_u,
                            None,
                            &title,
                            &gw.profile,
                            false,
                            !bg,
                            "embedded",
                            owner_str,
                        )
                        .map_err(|e| RpcFail::internal(e.to_string()))?;
                    self.publish_event(
                        "tab.opened",
                        json!({
                            "tab": t,
                            "background": bg,
                            "canonical_url": canonical_url,
                        }),
                        None,
                    )
                    .await;
                    t
                } else {
                    Value::Null
                };
                Ok(json!({
                    "ok": true,
                    "host": gw.host,
                    "session_id": gw.session_id,
                    "profile": gw.profile,
                    "remote_path": resolved_path,
                    "canonical_url": canonical_url,
                    "mount_prefix": mount_prefix,
                    "mesh_dir_prefix": mesh_dir_prefix,
                    "title": title,
                    "url": mapped_u,
                    "tab": tab,
                }))
            }

            "remote.stage_upload" => {
                let sid = self.param_session(&p, &caller_sid);
                let rpath = str_field(&p, "path", "");
                let gw = self
                    .gateway_for_session(&sid)
                    .await
                    .ok_or_else(|| RpcFail::not_found("当前未连接远程浏览器服务"))?;
                let stage_dir = self.runtime_dir.join("staged-uploads");
                let _ = fs::create_dir_all(&stage_dir);
                let fname = Path::new(&rpath)
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("upload.bin");
                let local_dest = stage_dir.join(fname);
                let mut out_f = fs::File::create(&local_dest)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                let mut offset = 0u64;
                loop {
                    let chunk = gw
                        .remote_rpc(
                            "fs.read_chunk",
                            json!({ "path": rpath, "offset": offset, "length": 262144 }),
                            12.0,
                        )
                        .await
                        .map_err(RpcFail::internal)?;
                    let b64 = str_field(&chunk, "data_b64", "");
                    let bytes = base64_decode(&b64);
                    if !bytes.is_empty() {
                        out_f
                            .write_all(&bytes)
                            .map_err(|e| RpcFail::internal(e.to_string()))?;
                        offset += bytes.len() as u64;
                    }
                    if bool_field(&chunk, "eof") || bytes.is_empty() {
                        break;
                    }
                }
                Ok(json!({
                    "ok": true,
                    "local_path": local_dest.to_string_lossy(),
                    "size": offset,
                }))
            }

            "remote.download_start" => {
                let sid = self.param_session(&p, &caller_sid);
                let gw = self
                    .gateway_for_session(&sid)
                    .await
                    .ok_or_else(|| RpcFail::not_found("当前未连接远程浏览器服务"))?;
                let mut dl_params = p.clone();
                if let Some(obj) = dl_params.as_object_mut() {
                    if !obj.contains_key("cookies") {
                        let url = obj
                            .get("url")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        if let Ok(bundle) = self.db.checkout_origin(&sid, &url) {
                            let cks: Vec<Value> =
                                bundle.cookies.iter().map(|c| c.to_json_value()).collect();
                            obj.insert("cookies".into(), json!(cks));
                        }
                    }
                }
                let res = gw
                    .remote_rpc("download.start", dl_params, 15.0)
                    .await
                    .map_err(RpcFail::internal)?;
                self.publish_event("remote.download", res.clone(), None)
                    .await;
                Ok(res)
            }

            "remote.download_cancel" => {
                let sid = self.param_session(&p, &caller_sid);
                let gw = self
                    .gateway_for_session(&sid)
                    .await
                    .ok_or_else(|| RpcFail::not_found("当前未连接远程浏览器服务"))?;
                gw.remote_rpc("download.cancel", p, 6.0)
                    .await
                    .map_err(RpcFail::internal)
            }

            // ===============================================================
            // NEW UNIFIED KERNEL RPCS (L1 WebProcess, L2 I/O Bus, L3 Compute)
            // ===============================================================

            "proc.ps" => {
                let sid = self.param_session(&p, &caller_sid);
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        if let Ok(rem) = gw
                            .remote_rpc(
                                "proc.ps",
                                json!({ "session_id": gw.remote_session, "local_only": true }),
                                6.0,
                            )
                            .await
                        {
                            return Ok(rem);
                        }
                    }
                }
                let procs = self
                    .kernel
                    .list_processes(Some(&sid))
                    .await
                    .map_err(RpcFail::internal)?;
                Ok(json!({
                    "ok": true,
                    "session_id": sid,
                    "host": local_hostname(),
                    "server_live_count": self.kernel.live_count().await,
                    "processes": procs,
                }))
            }

            "proc.bg" => {
                let sid = self.param_session(&p, &caller_sid);
                let tid = self.resolve_tab_id(&p, &sid)?;
                let pinned = p
                    .get("pinned_daemon")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);

                // If connected to a remote server (`lightos`), mirror latest local tab state & cookies
                // and promote the process to `SERVER_LIVE` directly on `lightos`!
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        self.mirror_to_remote_if_linked(&sid).await;
                        let rem = gw
                            .remote_rpc(
                                "proc.bg",
                                json!({
                                    "session_id": gw.remote_session,
                                    "tab_id": tid,
                                    "pinned_daemon": pinned,
                                    "local_only": true,
                                }),
                                25.0,
                            )
                            .await
                            .map_err(RpcFail::internal)?;
                        let _ = self.db.update_tab(
                            &tid,
                            &TabUpdateFields {
                                host_mode: Some("server-live".into()),
                                act_state: Some("daemon".into()),
                                ..Default::default()
                            },
                        );
                        if let Ok(Some(t)) = self.db.get_tab(&tid) {
                            self.publish_event("activity.changed", json!({ "tab": t }), None)
                                .await;
                        }
                        return Ok(rem);
                    }
                }

                let prof = self
                    .db
                    .get_tab(&tid)
                    .ok()
                    .flatten()
                    .map(|t| str_field(&t, "profile", "default"))
                    .unwrap_or_else(|| "default".into());
                let px = self.effective_proxy_for(&sid, &prof).await;
                let (tab, evicted) = self
                    .kernel
                    .promote_bg(&tid, pinned, None, px.as_deref())
                    .await
                    .map_err(RpcFail::internal)?;
                self.publish_event("activity.changed", json!({ "tab": tab }), None)
                    .await;
                Ok(json!({
                    "ok": true,
                    "host": local_hostname(),
                    "tab": tab,
                    "evicted": evicted,
                }))
            }

            "proc.fg" | "proc.suspend" => {
                let sid = self.param_session(&p, &caller_sid);
                let tid = self.resolve_tab_id(&p, &sid)?;
                let is_fg = method == "proc.fg";
                let clear_blocked = p
                    .get("clear_blocked")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(is_fg);

                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        let rem = gw
                            .remote_rpc(
                                method,
                                json!({
                                    "session_id": gw.remote_session,
                                    "tab_id": tid,
                                    "clear_blocked": clear_blocked,
                                    "local_only": true,
                                }),
                                15.0,
                            )
                            .await
                            .map_err(RpcFail::internal)?;
                        // Pull back any fresh cookies/storage flushed on remote server during demotion!
                        if let Ok(cks_r) = gw
                            .remote_rpc(
                                "cookies.sync",
                                json!({ "session_id": gw.remote_session, "direction": "pull" }),
                                5.0,
                            )
                            .await
                        {
                            if let Some(arr) = cks_r.get("cookies").and_then(|v| v.as_array()) {
                                let _ = self.db.commit_cookies_json(&sid, arr, None, false);
                            }
                        }
                        let target_owner = if is_fg {
                            self.first_gui_client_id(&sid).await.unwrap_or_default()
                        } else {
                            String::new()
                        };
                        let _ = self.db.update_tab(
                            &tid,
                            &TabUpdateFields {
                                host_mode: Some("embedded".into()),
                                owner_client: Some(target_owner),
                                act_state: Some("idle".into()),
                                need_human: if clear_blocked { Some(false) } else { None },
                                ..Default::default()
                            },
                        );
                        if let Ok(Some(t)) = self.db.get_tab(&tid) {
                            self.publish_event("activity.changed", json!({ "tab": t }), None)
                                .await;
                        }
                        return Ok(rem);
                    }
                }

                let target_owner = if is_fg {
                    self.first_gui_client_id(&sid)
                        .await
                        .unwrap_or_else(|| caller_id.clone())
                } else {
                    String::new()
                };
                let (tab, flush) = self
                    .kernel
                    .demote_fg_or_suspend(&tid, &target_owner, clear_blocked)
                    .await
                    .map_err(RpcFail::internal)?;
                self.publish_event("activity.changed", json!({ "tab": tab }), None)
                    .await;
                Ok(json!({
                    "ok": true,
                    "host": local_hostname(),
                    "tab": tab,
                    "flushed": flush.is_some(),
                }))
            }

            "io.doc_out" => {
                let sid = self.param_session(&p, &caller_sid);
                let tid = self.resolve_tab_id(&p, &sid)?;
                let snap = self.capture_tab_doc_out(&tid, &sid).await?;
                Ok(serde_json::to_value(&snap).unwrap_or(Value::Null))
            }

            "io.trace_start" => {
                let sid = self.param_session(&p, &caller_sid);
                let tid = self.resolve_tab_id(&p, &sid)?;
                self.run_bus_call_on_tab(&tid, &sid, "window.__egfxIoBus.startTrace()", false)
                    .await
            }

            "io.trace_stop" => {
                let sid = self.param_session(&p, &caller_sid);
                let tid = self.resolve_tab_id(&p, &sid)?;
                self.run_bus_call_on_tab(&tid, &sid, "window.__egfxIoBus.stopTrace()", false)
                    .await
            }

            "io.act_in" => {
                let sid = self.param_session(&p, &caller_sid);
                let tid = self.resolve_tab_id(&p, &sid)?;
                let cmd_val = p.get("command").cloned().unwrap_or_else(|| p.clone());
                let arg_lit = serde_json::to_string(&cmd_val).unwrap_or_else(|_| "{}".into());
                let expr = format!("window.__egfxIoBus.actIn({arg_lit})");
                self.run_bus_call_on_tab(&tid, &sid, &expr, false).await
            }

            // ---------------------------------------------------------------
            // L3 Temporal Web Memory (`memory.*`)
            // ---------------------------------------------------------------

            "memory.stats" => {
                let (memory_docs, memory_urls) = self
                    .memory
                    .stats()
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                Ok(json!({
                    "ok": true,
                    "memory_docs": memory_docs,
                    "memory_urls": memory_urls,
                    "store_dir": self.db.store_dir().to_string_lossy(),
                }))
            }

            "memory.ingest" => {
                let sid = self.param_session(&p, &caller_sid);
                let ephem = bool_field(&p, "ephemeral");
                let snap = if let Some(raw_doc) = p.get("doc_out") {
                    WebIoBus::enrich_doc_out_payload(raw_doc.clone()).map_err(RpcFail::usage)?
                } else {
                    let tid = self.resolve_tab_id(&p, &sid)?;
                    self.capture_tab_doc_out(&tid, &sid).await?
                };
                let local_res = self
                    .memory
                    .ingest_snapshot(&sid, &snap, ephem)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;

                // Dual-write to remote server (`lightos`) when federated so all devices share the memory!
                if !bool_field(&p, "local_only") && local_res.ingested {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        let _ = gw
                            .remote_rpc(
                                "memory.ingest",
                                json!({
                                    "session_id": gw.remote_session,
                                    "doc_out": snap,
                                    "ephemeral": ephem,
                                    "local_only": true,
                                }),
                                8.0,
                            )
                            .await;
                    }
                }
                Ok(serde_json::to_value(local_res).unwrap_or(Value::Null))
            }

            "memory.search" => {
                let sid = self.param_session(&p, &caller_sid);
                let query = str_field(&p, "query", "");
                let limit = i64_field(&p, "limit", 20).clamp(1, 100) as usize;
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        if let Ok(rem) = gw
                            .remote_rpc(
                                "memory.search",
                                json!({ "query": query, "limit": limit, "local_only": true }),
                                5.0,
                            )
                            .await
                        {
                            return Ok(rem);
                        }
                    }
                }
                let hits = self
                    .memory
                    .search(&query, limit)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                Ok(json!({
                    "ok": true,
                    "query": query,
                    "count": hits.len(),
                    "hits": hits,
                }))
            }

            "memory.recent" => {
                let limit = i64_field(&p, "limit", 20).clamp(1, 100) as usize;
                let hits = self
                    .memory
                    .recent(limit)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                Ok(json!({ "ok": true, "count": hits.len(), "hits": hits }))
            }

            "memory.get" => {
                let sid = self.param_session(&p, &caller_sid);
                let doc_id = i64_field(&p, "doc_id", 0);
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        if let Ok(rem) = gw
                            .remote_rpc(
                                "memory.get",
                                json!({ "doc_id": doc_id, "local_only": true }),
                                5.0,
                            )
                            .await
                        {
                            return Ok(rem);
                        }
                    }
                }
                let snap = self
                    .memory
                    .get_snapshot(doc_id)
                    .map_err(|e| RpcFail::internal(e.to_string()))?
                    .ok_or_else(|| RpcFail::not_found(format!("未找到记忆快照 #{doc_id}")))?;
                Ok(json!({ "ok": true, "snapshot": snap }))
            }

            "memory.diff" => {
                let sid = self.param_session(&p, &caller_sid);
                let url = str_field(&p, "url", "");
                if url.is_empty() {
                    return Err(RpcFail::usage("memory.diff 缺少 url"));
                }
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        if let Ok(rem) = gw
                            .remote_rpc(
                                "memory.diff",
                                json!({ "url": url, "local_only": true }),
                                5.0,
                            )
                            .await
                        {
                            return Ok(rem);
                        }
                    }
                }
                let older = p.get("older_doc_id").and_then(|v| v.as_i64());
                let newer = p.get("newer_doc_id").and_then(|v| v.as_i64());
                self.memory
                    .diff_url_revisions(&url, older, newer)
                    .map_err(|e| RpcFail::internal(e.to_string()))
            }

            // ---------------------------------------------------------------
            // L3 Noise-Masked Semantic Watchers (`watch.*`)
            // ---------------------------------------------------------------

            "watch.add" => {
                let sid = self.param_session(&p, &caller_sid);
                let mut url = str_field(&p, "url", "");
                let mut init_text = p
                    .get("initial_text")
                    .and_then(|v| v.as_str())
                    .map(String::from);
                let mut anchor: SemanticAnchor = p
                    .get("anchor")
                    .cloned()
                    .and_then(|a| serde_json::from_value(a).ok())
                    .unwrap_or_default();

                let selector = str_field(&p, "selector", "");
                if !selector.is_empty() && anchor.css_hint.is_empty() {
                    anchor.css_hint = selector.clone();
                }

                // If `tab_id` (or active tab) is given and `url`/`initial_text` not yet extracted,
                // pull live region anchor + baseline text via `L2 act_in(extract_region)`!
                if (url.is_empty() || init_text.is_none()) && p.get("tab_id").is_some() {
                    if let Ok(tid) = self.resolve_tab_id(&p, &sid) {
                        if url.is_empty() {
                            if let Ok(Some(t)) = self.db.get_tab(&tid) {
                                url = str_field(&t, "url", "");
                            }
                        }
                        let target_spec = if !anchor.css_hint.is_empty() || !anchor.key_label.is_empty() {
                            serde_json::to_value(&anchor).unwrap_or(json!("body"))
                        } else {
                            json!("main, article, body")
                        };
                        if let Ok(reg) = self
                            .run_bus_call_on_tab(
                                &tid,
                                &sid,
                                &format!(
                                    "window.__egfxIoBus.actIn({{\"kind\":\"extract_region\",\"target\":{target_spec}}})"
                                ),
                                false,
                            )
                            .await
                        {
                            if reg.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                                if init_text.is_none() {
                                    init_text =
                                        reg.get("text").and_then(|v| v.as_str()).map(String::from);
                                }
                                if let Some(a_val) = reg.get("anchor") {
                                    if let Ok(extracted_anc) =
                                        serde_json::from_value::<SemanticAnchor>(a_val.clone())
                                    {
                                        anchor = extracted_anc;
                                    }
                                }
                            }
                        }
                    }
                }
                if url.is_empty() {
                    return Err(RpcFail::usage("watch.add 缺少 url 或有效 tab_id"));
                }

                let trigger: WatchTrigger = p
                    .get("trigger")
                    .cloned()
                    .and_then(|t| serde_json::from_value(t).ok())
                    .unwrap_or(WatchTrigger::AnyChange);
                let interval = f64_field(&p, "interval_sec", 60.0);
                let calibrate = p
                    .get("calibrate_two_cycle")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let name = str_field(&p, "name", &anchor.key_label);
                let on_fire = str_field(&p, "on_fire_cmd", "");

                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        self.mirror_to_remote_if_linked(&sid).await;
                        return gw
                            .remote_rpc(
                                "watch.add",
                                json!({
                                    "session_id": gw.remote_session,
                                    "name": name,
                                    "url": url,
                                    "anchor": anchor,
                                    "trigger": trigger,
                                    "interval_sec": interval,
                                    "calibrate_two_cycle": calibrate,
                                    "on_fire_cmd": on_fire,
                                    "initial_text": init_text,
                                    "local_only": true,
                                }),
                                10.0,
                            )
                            .await
                            .map_err(RpcFail::internal);
                    }
                }

                let w = self
                    .watcher
                    .add_watcher(
                        &sid,
                        &name,
                        &url,
                        &anchor,
                        &trigger,
                        interval,
                        calibrate,
                        &on_fire,
                        init_text.as_deref(),
                    )
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                Ok(json!({ "ok": true, "host": local_hostname(), "watcher": w }))
            }

            "watch.list" => {
                let sid = self.param_session(&p, &caller_sid);
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        if let Ok(rem) = gw
                            .remote_rpc(
                                "watch.list",
                                json!({ "session_id": gw.remote_session, "local_only": true }),
                                5.0,
                            )
                            .await
                        {
                            return Ok(rem);
                        }
                    }
                }
                let list = self
                    .watcher
                    .list_watchers(None)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                Ok(json!({ "ok": true, "count": list.len(), "watchers": list }))
            }

            "watch.check" => {
                let sid = self.param_session(&p, &caller_sid);
                let wid = str_field(&p, "watch_id", "");
                if wid.is_empty() {
                    return Err(RpcFail::usage("watch.check 缺少 watch_id"));
                }
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        return gw
                            .remote_rpc(
                                "watch.check",
                                json!({ "watch_id": wid, "local_only": true }),
                                25.0,
                            )
                            .await
                            .map_err(RpcFail::internal);
                    }
                }
                let out = self
                    .watcher
                    .poll_watcher_live(&wid, &self.kernel, &self.io_bus)
                    .await
                    .map_err(RpcFail::internal)?;
                if out.fired {
                    self.publish_event(
                        "watch.fired",
                        serde_json::to_value(&out).unwrap_or(Value::Null),
                        None,
                    )
                    .await;
                }
                Ok(json!({ "ok": true, "outcome": out }))
            }

            "watch.events" => {
                let sid = self.param_session(&p, &caller_sid);
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        if let Ok(rem) = gw
                            .remote_rpc(
                                "watch.events",
                                json!({
                                    "watch_id": p.get("watch_id").cloned().unwrap_or(Value::Null),
                                    "limit": i64_field(&p, "limit", 30),
                                    "local_only": true,
                                }),
                                5.0,
                            )
                            .await
                        {
                            return Ok(rem);
                        }
                    }
                }
                let wid = p
                    .get("watch_id")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty());
                let lim = i64_field(&p, "limit", 30) as usize;
                let evs = self
                    .watcher
                    .list_events(wid, lim)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                Ok(json!({ "ok": true, "count": evs.len(), "events": evs }))
            }

            "watch.remove" => {
                let sid = self.param_session(&p, &caller_sid);
                let wid = str_field(&p, "watch_id", "");
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        return gw
                            .remote_rpc(
                                "watch.remove",
                                json!({ "watch_id": wid, "local_only": true }),
                                5.0,
                            )
                            .await
                            .map_err(RpcFail::internal);
                    }
                }
                let removed = self
                    .watcher
                    .remove_watcher(&wid)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                Ok(json!({ "ok": true, "removed": removed, "watch_id": wid }))
            }

            // ---------------------------------------------------------------
            // L3 Live Web-to-API Syscall Compiler & Executor (`syscall.*`)
            // ---------------------------------------------------------------

            "syscall.record_stop" | "syscall.compile" => {
                let sid = self.param_session(&p, &caller_sid);
                let name = str_field(&p, "name", "");
                if name.trim().is_empty() {
                    return Err(RpcFail::usage("缺少 syscall 名称 name"));
                }
                let trace: TraceRecording = if let Some(tr_val) = p.get("trace") {
                    serde_json::from_value(tr_val.clone())
                        .map_err(|e| RpcFail::usage(format!("无效 trace JSON: {e}")))?
                } else {
                    let tid = self.resolve_tab_id(&p, &sid)?;
                    let raw = self
                        .run_bus_call_on_tab(&tid, &sid, "window.__egfxIoBus.stopTrace()", false)
                        .await?;
                    serde_json::from_value(raw)
                        .map_err(|e| RpcFail::internal(format!("解析录制结果失败: {e}")))?
                };
                let filter = p
                    .get("endpoint_filter")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty());
                let mut spec =
                    compile_trace_to_syscall(&name, &sid, &trace, filter).map_err(RpcFail::usage)?;
                if bool_field(&p, "prefer_browser_context") {
                    spec.prefer_browser_context = true;
                }
                self.syscalls
                    .save_syscall(&spec)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;

                // Sync compiled WebSyscall spec + latest cookies to remote server (`lightos`) too!
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        self.mirror_to_remote_if_linked(&sid).await;
                        let mut remote_spec = spec.clone();
                        remote_spec.session_id = gw.remote_session.clone();
                        let _ = gw
                            .remote_rpc(
                                "syscall.save_raw",
                                json!({ "spec": remote_spec, "local_only": true }),
                                6.0,
                            )
                            .await;
                    }
                }
                Ok(json!({ "ok": true, "syscall": spec }))
            }

            "syscall.save_raw" => {
                let spec: WebSyscallSpec = serde_json::from_value(
                    p.get("spec").cloned().unwrap_or(Value::Null),
                )
                .map_err(|e| RpcFail::usage(format!("无效 WebSyscallSpec: {e}")))?;
                let saved = self
                    .syscalls
                    .save_syscall(&spec)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                Ok(json!({ "ok": true, "syscall": saved }))
            }

            "syscall.list" => {
                let sid = self.param_session(&p, &caller_sid);
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        if let Ok(rem) = gw
                            .remote_rpc("syscall.list", json!({ "local_only": true }), 5.0)
                            .await
                        {
                            return Ok(rem);
                        }
                    }
                }
                let list = self
                    .syscalls
                    .list_syscalls()
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                Ok(json!({ "ok": true, "count": list.len(), "syscalls": list }))
            }

            "syscall.get" => {
                let name = str_field(&p, "name", "");
                let spec = self
                    .syscalls
                    .get_syscall(&name)
                    .map_err(|e| RpcFail::internal(e.to_string()))?
                    .ok_or_else(|| RpcFail::not_found(format!("未找到 WebSyscall: {name}")))?;
                Ok(json!({ "ok": true, "syscall": spec }))
            }

            "syscall.run" => {
                let sid = self.param_session(&p, &caller_sid);
                let name = str_field(&p, "name", "");
                if name.is_empty() {
                    return Err(RpcFail::usage("syscall.run 缺少 name"));
                }
                let force_browser = bool_field(&p, "force_browser");
                let mut args_map = BTreeMap::new();
                if let Some(obj) = p.get("args").and_then(|v| v.as_object()) {
                    for (k, v) in obj {
                        let vs = match v {
                            Value::String(s) => s.clone(),
                            other => other.to_string(),
                        };
                        args_map.insert(k.clone(), vs);
                    }
                }

                // Offload execution to remote server (`lightos`) when federated!
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        if let Ok(rem) = gw
                            .remote_rpc(
                                "syscall.run",
                                json!({
                                    "session_id": gw.remote_session,
                                    "name": name,
                                    "args": args_map,
                                    "force_browser": force_browser,
                                    "local_only": true,
                                }),
                                30.0,
                            )
                            .await
                        {
                            return Ok(rem);
                        }
                    }
                }

                let px = self.effective_proxy_for(&sid, "default").await;
                let res = self
                    .syscalls
                    .execute_syscall(
                        &name,
                        &args_map,
                        Some(&sid),
                        px.as_deref(),
                        force_browser,
                        Some(&self.kernel),
                    )
                    .await
                    .map_err(RpcFail::internal)?;
                Ok(serde_json::to_value(res).unwrap_or(Value::Null))
            }

            "syscall.remove" => {
                let sid = self.param_session(&p, &caller_sid);
                let name = str_field(&p, "name", "");
                let removed = self
                    .syscalls
                    .remove_syscall(&name)
                    .map_err(|e| RpcFail::internal(e.to_string()))?;
                if !bool_field(&p, "local_only") {
                    if let Some(gw) = self.gateway_for_session(&sid).await {
                        let _ = gw
                            .remote_rpc(
                                "syscall.remove",
                                json!({ "name": name, "local_only": true }),
                                5.0,
                            )
                            .await;
                    }
                }
                Ok(json!({ "ok": true, "removed": removed, "name": name }))
            }

            // ---------------------------------------------------------------
            // Mesh Persistent PTY & AI Agent Supervisor (`pty.*`)
            // ---------------------------------------------------------------

            "pty.open" => {
                let node = str_field(&p, "node", "local");
                if let Some(gw) = self.gateway_by_node_name(&node).await {
                    let mut rp = p.clone();
                    if let Some(obj) = rp.as_object_mut() {
                        obj.insert("node".into(), json!("local"));
                    }
                    let mut rem = gw
                        .remote_rpc("pty.open", rp, 12.0)
                        .await
                        .map_err(RpcFail::internal)?;
                    if let Some(sess) = rem.get_mut("session").and_then(|v| v.as_object_mut()) {
                        sess.insert("node".into(), json!(gw.host));
                    }
                    return Ok(rem);
                }
                let req_id = str_field(&p, "pty_id", "");
                let label = str_field(&p, "label", "");
                let cmd = str_field(&p, "command", "");
                let cwd = str_field(&p, "cwd", "");
                let rows = i64_field(&p, "rows", 28).clamp(4, 300) as usize;
                let cols = i64_field(&p, "cols", 100).clamp(16, 600) as usize;
                let is_agent = bool_field(&p, "is_agent");
                let mut env_map = HashMap::new();
                if let Some(eobj) = p.get("env").and_then(|v| v.as_object()) {
                    for (k, v) in eobj {
                        if let Some(s) = v.as_str() {
                            env_map.insert(k.clone(), s.to_string());
                        }
                    }
                }
                self.pty
                    .open_or_attach(
                        (!req_id.is_empty()).then_some(req_id.as_str()),
                        (!label.is_empty()).then_some(label.as_str()),
                        (!cmd.is_empty()).then_some(cmd.as_str()),
                        (!cwd.is_empty()).then_some(cwd.as_str()),
                        rows,
                        cols,
                        is_agent,
                        (!env_map.is_empty()).then_some(&env_map),
                    )
                    .map_err(RpcFail::internal)
            }

            "pty.list" => {
                let node = str_field(&p, "node", "all");
                let local_only = bool_field(&p, "local_only") || node == "local";
                if !local_only && node != "all" && !node.is_empty() {
                    if let Some(gw) = self.gateway_by_node_name(&node).await {
                        let mut rem = gw
                            .remote_rpc("pty.list", json!({ "local_only": true }), 5.0)
                            .await
                            .map_err(RpcFail::internal)?;
                        Self::stamp_pty_node(&mut rem, &gw.host);
                        return Ok(rem);
                    }
                }
                let mut all = self.pty.list();
                if !local_only {
                    for gw in self.live_gateways().await {
                        if let Ok(mut rem) = gw
                            .remote_rpc("pty.list", json!({ "local_only": true }), 3.0)
                            .await
                        {
                            Self::stamp_pty_node(&mut rem, &gw.host);
                            if let Some(arr) = rem.get("sessions").and_then(|v| v.as_array()) {
                                all.extend(arr.iter().cloned());
                            }
                        }
                    }
                }
                Ok(json!({
                    "ok": true,
                    "count": all.len(),
                    "sessions": all,
                }))
            }

            "pty.input" => {
                let node = str_field(&p, "node", "local");
                if let Some(gw) = self.gateway_by_node_name(&node).await {
                    let mut rp = p.clone();
                    if let Some(obj) = rp.as_object_mut() {
                        obj.insert("node".into(), json!("local"));
                    }
                    return gw
                        .remote_rpc("pty.input", rp, 5.0)
                        .await
                        .map_err(RpcFail::internal);
                }
                let pty_id = str_field(&p, "pty_id", "");
                let bytes = if let Some(b64) = p.get("data_b64").and_then(|v| v.as_str()) {
                    base64_decode(b64)
                } else {
                    str_field(&p, "data", "").into_bytes()
                };
                self.pty
                    .write_input(&pty_id, &bytes)
                    .map_err(RpcFail::internal)
            }

            "pty.resize" => {
                let node = str_field(&p, "node", "local");
                if let Some(gw) = self.gateway_by_node_name(&node).await {
                    let mut rp = p.clone();
                    if let Some(obj) = rp.as_object_mut() {
                        obj.insert("node".into(), json!("local"));
                    }
                    return gw
                        .remote_rpc("pty.resize", rp, 5.0)
                        .await
                        .map_err(RpcFail::internal);
                }
                let pty_id = str_field(&p, "pty_id", "");
                let rows = i64_field(&p, "rows", 24).clamp(4, 300) as usize;
                let cols = i64_field(&p, "cols", 80).clamp(16, 600) as usize;
                self.pty
                    .resize(&pty_id, rows, cols)
                    .map_err(RpcFail::internal)
            }

            "pty.frame_b64" => {
                let node = str_field(&p, "node", "local");
                let pty_id = str_field(&p, "pty_id", "");
                let since = p.get("since_gen").and_then(|v| v.as_u64()).unwrap_or(0);
                let since_sb = p.get("since_sb_seq").and_then(|v| v.as_u64()).unwrap_or(0);
                let wait_ms = p.get("wait_ms").and_then(|v| v.as_u64()).unwrap_or(0).min(1000);
                if let Some(gw) = self.gateway_by_node_name(&node).await {
                    let mut rp = p.clone();
                    if let Some(obj) = rp.as_object_mut() {
                        obj.insert("node".into(), json!("local"));
                    }
                    match gw.remote_rpc("pty.frame_b64", rp, 5.0).await {
                        Ok(mut rem) => {
                            if let Some(obj) = rem.as_object_mut() {
                                obj.insert("node".into(), json!(gw.host));
                            }
                            return Ok(rem);
                        }
                        Err(_) => {
                            if since > 0 && wait_ms > 0 {
                                tokio::time::sleep(Duration::from_millis(16)).await;
                            }
                            let rem = gw
                                .remote_rpc(
                                    "pty.screen",
                                    json!({
                                        "node": "local",
                                        "pty_id": pty_id,
                                        "since_gen": since,
                                        "since_scrollback_seq": since_sb,
                                        "scrollback_lines": if since == 0 { 1500 } else { 0 },
                                    }),
                                    5.0,
                                )
                                .await
                                .map_err(RpcFail::internal)?;
                            let sc = rem.get("screen").cloned().unwrap_or_else(|| json!({}));
                            let (gen_v, sb_seq, fb64) = pack_legacy_screen_json_b64(&sc);
                            return Ok(json!({
                                "ok": true,
                                "pty_id": pty_id,
                                "node": gw.host,
                                "alive": rem.get("alive").and_then(|v| v.as_bool()).unwrap_or(true),
                                "gen": gen_v,
                                "sb_seq": sb_seq,
                                "cwd": sc.get("cwd").and_then(|v| v.as_str()).unwrap_or(""),
                                "title": sc.get("title").and_then(|v| v.as_str()).unwrap_or(""),
                                "frame_b64": fb64.unwrap_or_default(),
                            }));
                        }
                    }
                }
                self.pty
                    .frame_b64(&pty_id, since, since_sb, wait_ms)
                    .await
                    .map_err(RpcFail::internal)
            }

            "pty.screen" => {
                let node = str_field(&p, "node", "local");
                if let Some(gw) = self.gateway_by_node_name(&node).await {
                    let mut rp = p.clone();
                    if let Some(obj) = rp.as_object_mut() {
                        obj.insert("node".into(), json!("local"));
                    }
                    let mut rem = gw
                        .remote_rpc("pty.screen", rp, 5.0)
                        .await
                        .map_err(RpcFail::internal)?;
                    if let Some(obj) = rem.as_object_mut() {
                        obj.insert("node".into(), json!(gw.host));
                    }
                    return Ok(rem);
                }
                let pty_id = str_field(&p, "pty_id", "");
                let since = p.get("since_gen").and_then(|v| v.as_u64()).unwrap_or(0);
                let sb_lim = i64_field(&p, "scrollback_lines", 0).clamp(0, 5000) as usize;
                let since_sb = p.get("since_scrollback_seq").and_then(|v| v.as_u64());
                self.pty
                    .screen_delta(&pty_id, since, sb_lim, since_sb)
                    .map_err(RpcFail::internal)
            }

            "pty.kill" => {
                let node = str_field(&p, "node", "local");
                if let Some(gw) = self.gateway_by_node_name(&node).await {
                    let mut rp = p.clone();
                    if let Some(obj) = rp.as_object_mut() {
                        obj.insert("node".into(), json!("local"));
                    }
                    return gw
                        .remote_rpc("pty.kill", rp, 5.0)
                        .await
                        .map_err(RpcFail::internal);
                }
                let pty_id = str_field(&p, "pty_id", "");
                let remove = p.get("remove").and_then(|v| v.as_bool()).unwrap_or(true);
                self.pty.kill(&pty_id, remove).map_err(RpcFail::internal)
            }

            // ---------------------------------------------------------------
            // Anti-TRAMP Zero-Freeze Virtual File System (`vfs.*`)
            // ---------------------------------------------------------------

            "vfs.read" | "vfs.write_atomic" | "vfs.list_dir" | "vfs.stat_batch"
            | "vfs.mkdir" | "vfs.delete" | "vfs.rename" | "vfs.chmod"
            | "vfs.search" | "vfs.git_status" => {
                let node = str_field(&p, "node", "local");
                if let Some(gw) = self.gateway_by_node_name(&node).await {
                    let mut rp = p.clone();
                    if let Some(obj) = rp.as_object_mut() {
                        obj.insert("node".into(), json!("local"));
                    }
                    let mut rem = gw
                        .remote_rpc(method, rp, 15.0)
                        .await
                        .map_err(RpcFail::internal)?;
                    if let Some(obj) = rem.as_object_mut() {
                        obj.insert("node".into(), json!(gw.host));
                    }
                    return Ok(rem);
                }
                match method {
                    "vfs.read" => {
                        let path = str_field(&p, "path", "");
                        let kh = str_field(&p, "known_hash", "");
                        vfs_read_file(&path, (!kh.is_empty()).then_some(kh.as_str()))
                            .map_err(RpcFail::internal)
                    }
                    "vfs.write_atomic" => {
                        let path = str_field(&p, "path", "");
                        let is_b64 = p.get("content_b64").is_some();
                        let payload = if is_b64 {
                            str_field(&p, "content_b64", "")
                        } else {
                            str_field(&p, "text", "")
                        };
                        let exp = p.get("expected_hash").and_then(|v| v.as_str());
                        let force = bool_field(&p, "force");
                        vfs_write_atomic(&path, &payload, is_b64, exp, force)
                            .map_err(RpcFail::internal)
                    }
                    "vfs.list_dir" => {
                        let path = str_field(&p, "path", "~");
                        vfs_list_dir(&path).map_err(RpcFail::internal)
                    }
                    "vfs.stat_batch" => {
                        let paths: Vec<String> = p
                            .get("paths")
                            .and_then(|v| v.as_array())
                            .map(|arr| {
                                arr.iter()
                                    .filter_map(|x| x.as_str().map(String::from))
                                    .collect()
                            })
                            .unwrap_or_default();
                        Ok(vfs_stat_batch(&paths))
                    }
                    "vfs.mkdir" => {
                        let path = str_field(&p, "path", "");
                        let parents = p.get("parents").and_then(|v| v.as_bool()).unwrap_or(true);
                        vfs_mkdir(&path, parents).map_err(RpcFail::internal)
                    }
                    "vfs.delete" => {
                        let path = str_field(&p, "path", "");
                        let recursive = bool_field(&p, "recursive");
                        vfs_delete(&path, recursive).map_err(RpcFail::internal)
                    }
                    "vfs.rename" => {
                        let from = str_field(&p, "from", "");
                        let to = str_field(&p, "to", "");
                        let overwrite = p.get("overwrite").and_then(|v| v.as_bool()).unwrap_or(true);
                        vfs_rename(&from, &to, overwrite).map_err(RpcFail::internal)
                    }
                    "vfs.chmod" => {
                        let path = str_field(&p, "path", "");
                        let mode = i64_field(&p, "mode", 0o644) as u32;
                        vfs_chmod(&path, mode).map_err(RpcFail::internal)
                    }
                    "vfs.search" => {
                        let root = str_field(&p, "root", ".");
                        let query = str_field(&p, "query", "");
                        let glob = str_field(&p, "glob", "");
                        let lim = i64_field(&p, "limit", 100).clamp(1, 500) as usize;
                        vfs_search(
                            &root,
                            &query,
                            (!glob.is_empty()).then_some(glob.as_str()),
                            lim,
                        )
                        .map_err(RpcFail::usage)
                    }
                    _ => {
                        let root = str_field(&p, "root", ".");
                        vfs_git_status(&root).map_err(RpcFail::internal)
                    }
                }
            }

            // ---------------------------------------------------------------
            // Multi-Node Smart Routing, Projection, Browser Eye & Inbox
            // ---------------------------------------------------------------

            "route.list" => {
                let px = self
                    .router_proxy
                    .lock()
                    .await
                    .as_ref()
                    .map(|r| r.proxy_url())
                    .unwrap_or_default();
                let rules = self.routes.list();
                Ok(json!({
                    "ok": true,
                    "router_proxy": px,
                    "count": rules.len(),
                    "rules": rules,
                }))
            }

            "route.add" => {
                let pat = str_field(&p, "pattern", "");
                let node = str_field(&p, "target_node", "");
                let note = str_field(&p, "note", "");
                let rule = self
                    .routes
                    .add_or_update(&pat, &node, &note)
                    .map_err(RpcFail::usage)?;
                self.persist_routes_json();
                let px = self
                    .router_proxy
                    .lock()
                    .await
                    .as_ref()
                    .map(|r| r.proxy_url())
                    .unwrap_or_default();
                Ok(json!({ "ok": true, "rule": rule, "router_proxy": px }))
            }

            "route.remove" => {
                let key = str_field(&p, "pattern", &str_field(&p, "rule_id", ""));
                let removed = self.routes.remove(&key);
                self.persist_routes_json();
                Ok(json!({ "ok": true, "removed": removed }))
            }

            "bridge.show" => {
                let node = str_field(&p, "node", "local");
                let title = str_field(&p, "title", "Mesh View");
                let raw_target = str_field(&p, "target", "");
                let content = str_field(&p, "content", "");
                let fmt = str_field(&p, "format", "");
                let mut canonical_url = String::new();

                let url = if !content.is_empty() {
                    let (u, _) = stage_show_payload(
                        &self.runtime_dir,
                        &content,
                        (!fmt.is_empty()).then_some(fmt.as_str()),
                        Some(&title),
                    )
                    .map_err(RpcFail::internal)?;
                    u
                } else if raw_target.starts_with("mesh://") || raw_target.starts_with("/mesh:") {
                    canonical_url = raw_target.clone();
                    raw_target
                } else if raw_target.starts_with("http://")
                    || raw_target.starts_with("https://")
                    || raw_target.starts_with("file://")
                {
                    if let Some(gw) = self.gateway_by_node_name(&node).await {
                        gw.ensure_loopback_forward(&raw_target).await
                    } else {
                        raw_target
                    }
                } else if !raw_target.is_empty() {
                    if let Some(gw) = self.gateway_by_node_name(&node).await {
                        if let Ok(mounted) = gw
                            .remote_rpc("static.mount", json!({ "path": raw_target }), 8.0)
                            .await
                        {
                            let raw_u = str_field(&mounted, "url", "");
                            let r_full = {
                                let mp = str_field(&mounted, "path", "");
                                if !mp.is_empty() {
                                    mp
                                } else {
                                    let root = str_field(&mounted, "root_dir", "");
                                    let ent = str_field(&mounted, "entry", "");
                                    if !root.is_empty() && !ent.is_empty() {
                                        format!("{}/{}", root.trim_end_matches('/'), ent)
                                    } else if !root.is_empty() {
                                        root
                                    } else {
                                        raw_target.clone()
                                    }
                                }
                            };
                            canonical_url = format_mesh_file_uri(&gw.host, &r_full);
                            gw.ensure_loopback_forward(&raw_u).await
                        } else {
                            let read_res = gw
                                .remote_rpc("vfs.read", json!({ "path": raw_target }), 10.0)
                                .await
                                .map_err(RpcFail::internal)?;
                            let txt = str_field(&read_res, "text", "");
                            let ext = Path::new(&raw_target)
                                .extension()
                                .and_then(|s| s.to_str())
                                .unwrap_or("md");
                            let (u, _) = stage_show_payload(
                                &self.runtime_dir,
                                &txt,
                                Some(ext),
                                Some(&raw_target),
                            )
                            .map_err(RpcFail::internal)?;
                            canonical_url = format_mesh_file_uri(&gw.host, &raw_target);
                            u
                        }
                    } else {
                        let local_p = expand_tilde(&raw_target);
                        if !local_p.exists() {
                            return Err(RpcFail::not_found(format!(
                                "展示文件不存在: {}",
                                local_p.display()
                            )));
                        }
                        let mounted = self
                            .static_server
                            .mount_path(&local_p.to_string_lossy())
                            .await
                            .map_err(RpcFail::internal)?;
                        str_field(&mounted, "url", "")
                    }
                } else {
                    return Err(RpcFail::usage("bridge.show 需要 target 或 content"));
                };

                self.publish_event(
                    "bridge.present",
                    json!({
                        "url": url,
                        "canonical_url": canonical_url,
                        "title": title,
                        "node": node,
                    }),
                    None,
                )
                .await;
                Ok(json!({
                    "ok": true,
                    "url": url,
                    "canonical_url": canonical_url,
                    "title": title,
                }))
            }

            "eye.report" => {
                let res = self.eye.report(&p);
                if res["console_error_count"].as_u64().unwrap_or(0) > 0
                    || res["layout_issue_count"].as_u64().unwrap_or(0) > 0
                {
                    self.publish_event("eye.issue", p.clone(), None).await;
                }
                Ok(res)
            }

            "eye.status" => {
                let url_flt = str_field(&p, "url", "");
                if bool_field(&p, "live_audit") {
                    let sid = self.param_session(&p, &caller_sid);
                    if let Ok(tabs) = self.db.list_tabs(Some(&sid)) {
                        for t in tabs {
                            let tu = str_field(&t, "url", "");
                            if !url_flt.is_empty()
                                && !tu.to_ascii_lowercase().contains(&url_flt.to_ascii_lowercase())
                            {
                                continue;
                            }
                            let tid = str_field(&t, "tab_id", "");
                            let owner = str_field(&t, "owner_client", "");
                            if let Ok(ev) = self
                                .call_gui_client(
                                    None,
                                    &sid,
                                    &owner,
                                    "page.eval",
                                    &tid,
                                    json!({ "script": BROWSER_EYE_AUDIT_JS }),
                                    3.0,
                                )
                                .await
                            {
                                let val_s = str_field(&ev, "value", "");
                                if let Ok(parsed) = serde_json::from_str::<Value>(&val_s) {
                                    self.eye.report(&parsed);
                                }
                            } else if self.kernel.host.has_tab(&tid).await {
                                if let Ok(ev) = self
                                    .kernel
                                    .host
                                    .call(
                                        "eval_js",
                                        json!({ "tab_id": tid, "script": BROWSER_EYE_AUDIT_JS }),
                                        3.0,
                                    )
                                    .await
                                {
                                    let val_s = str_field(&ev, "value", "");
                                    if let Ok(parsed) = serde_json::from_str::<Value>(&val_s) {
                                        self.eye.report(&parsed);
                                    }
                                }
                            }
                        }
                    }
                }
                Ok(self
                    .eye
                    .query((!url_flt.is_empty()).then_some(url_flt.as_str())))
            }

            "eye.clear" => {
                let url_flt = str_field(&p, "url", "");
                let n = self
                    .eye
                    .clear((!url_flt.is_empty()).then_some(url_flt.as_str()));
                Ok(json!({ "ok": true, "cleared": n }))
            }

            "inbox.list" => Ok(self.collect_inbox_snapshot().await),

            "inbox.act" => {
                let item_id = str_field(&p, "item_id", "");
                let action = str_field(&p, "action", "dismiss");
                if item_id.is_empty() {
                    return Err(RpcFail::usage("inbox.act 缺少 item_id"));
                }
                match action.as_str() {
                    "dismiss" => {
                        self.inbox.dismiss(&item_id);
                    }
                    "approve_yes" | "approve_no" | "continue" => {
                        let send_str = match action.as_str() {
                            "approve_yes" => "y\r",
                            "approve_no" => "n\r",
                            _ => "继续\r",
                        };
                        // item_id format: `pty:<node>:<pty_id>`
                        let parts: Vec<&str> = item_id.splitn(3, ':').collect();
                        if parts.len() == 3 && parts[0] == "pty" {
                            let node = parts[1];
                            let pid_id = parts[2];
                            if let Some(gw) = self.gateway_by_node_name(node).await {
                                let _ = gw
                                    .remote_rpc(
                                        "pty.input",
                                        json!({ "node": "local", "pty_id": pid_id, "data": send_str }),
                                        5.0,
                                    )
                                    .await
                                    .map_err(RpcFail::internal)?;
                            } else {
                                self.pty
                                    .write_input(pid_id, send_str.as_bytes())
                                    .map_err(RpcFail::internal)?;
                            }
                        }
                    }
                    "resolve" => {
                        let parts: Vec<&str> = item_id.splitn(3, ':').collect();
                        if parts.len() == 3 && parts[0] == "web" {
                            let tid = parts[2];
                            let _ = self.db.update_tab(
                                tid,
                                &TabUpdateFields {
                                    need_human: Some(false),
                                    act_state: Some("idle".into()),
                                    act_kind: Some(String::new()),
                                    act_msg: Some(String::new()),
                                    ..Default::default()
                                },
                            );
                        } else if parts.len() == 3 && parts[0] == "pty" {
                            let node = parts[1];
                            let pid_id = parts[2];
                            if self.gateway_by_node_name(node).await.is_none() {
                                self.pty.clear_attention(pid_id);
                            }
                        }
                        self.inbox.dismiss(&item_id);
                    }
                    _ => {
                        self.inbox.dismiss(&item_id);
                    }
                }
                let snap = self.collect_inbox_snapshot().await;
                self.publish_event("inbox.updated", snap.clone(), None).await;
                Ok(snap)
            }

            "exec.once" => {
                let node = str_field(&p, "node", "local");
                if !node.is_empty() && node != "local" {
                    if let Some(gw) = self.gateway_by_node_name(&node).await {
                        let mut rp = p.clone();
                        if let Some(obj) = rp.as_object_mut() {
                            obj.insert("node".into(), json!("local"));
                        }
                        let mut rem = gw
                            .remote_rpc("exec.once", rp, f64_field(&p, "timeout_sec", 12.0) + 3.0)
                            .await
                            .map_err(RpcFail::internal)?;
                        if let Some(obj) = rem.as_object_mut() {
                            obj.insert("node".into(), json!(gw.host));
                        }
                        return Ok(rem);
                    }
                    return Err(RpcFail::not_found(format!("未找到在线远端节点: {node}")));
                }
                let cmd = str_field(&p, "command", "");
                let cwd = str_field(&p, "cwd", "~");
                let t_sec = f64_field(&p, "timeout_sec", 12.0).clamp(0.5, 60.0);
                run_local_exec_once(&cmd, &cwd, t_sec)
                    .await
                    .map_err(RpcFail::usage)
            }

            "service.start" => self.handle_service_start(&p).await,

            "fleet.broadcast" => self.handle_fleet_broadcast(&p).await,

            "fleet.transfer" => self.handle_fleet_transfer(&p).await,

            "clip.set" => {
                let txt = str_field(&p, "text", "");
                let src = str_field(&p, "source_node", "local");
                let entry = json!({
                    "text": txt,
                    "source_node": src,
                    "updated_at": now_sec(),
                });
                *self.shared_clipboard.lock().await = entry.clone();
                self.publish_event("clip.updated", entry.clone(), None).await;
                Ok(json!({ "ok": true, "clipboard": entry }))
            }

            "clip.get" => {
                let entry = self.shared_clipboard.lock().await.clone();
                Ok(json!({ "ok": true, "clipboard": entry }))
            }

            "kv.set" => {
                let key = str_field(&p, "key", "");
                if key.is_empty() {
                    return Err(RpcFail::usage("kv.set 缺少 key"));
                }
                let val = p.get("value").cloned().unwrap_or(Value::Null);
                let src = str_field(&p, "source_node", "local");
                let entry = json!({
                    "key": key,
                    "value": val,
                    "source_node": src,
                    "updated_at": now_sec(),
                });
                self.shared_kv.lock().await.insert(key.clone(), entry.clone());
                self.publish_event("kv.updated", entry.clone(), None).await;
                Ok(json!({ "ok": true, "entry": entry }))
            }

            "kv.get" => {
                let key = str_field(&p, "key", "");
                let kv = self.shared_kv.lock().await;
                if key.is_empty() {
                    Ok(json!({ "ok": true, "entries": *kv }))
                } else {
                    Ok(json!({ "ok": true, "entry": kv.get(&key).cloned().unwrap_or(Value::Null) }))
                }
            }

            "mesh.telemetry" => {
                let local_only = bool_field(&p, "local_only");
                let local_ptys = self.pty.list();
                let local_agents = local_ptys
                    .iter()
                    .filter(|s| s["is_agent"].as_bool() == Some(true) && s["alive"].as_bool() == Some(true))
                    .count();
                let live_web = self.kernel.live_count().await;
                let mut local_node = collect_local_telemetry(
                    &local_hostname(),
                    local_ptys.len(),
                    local_agents,
                    live_web,
                );
                if let Some(obj) = local_node.as_object_mut() {
                    obj.insert("role".into(), json!("local"));
                    obj.insert("transport".into(), json!("local"));
                    obj.insert("rtt_ms".into(), json!(0.0));
                    obj.insert("link_state".into(), json!("connected"));
                }
                if local_only {
                    return Ok(json!({
                        "ok": true,
                        "node": local_node,
                        "ptys": local_ptys,
                    }));
                }

                let mut nodes = vec![local_node];
                let mut all_ptys = local_ptys;
                let mut all_mounted = Vec::new();
                for gw in self.live_gateways().await {
                    let gw_mounts = gw.list_mounted_ports().await;
                    let mount_map: HashMap<u16, u16> = gw_mounts
                        .iter()
                        .filter_map(|m| {
                            Some((
                                m.get("remote_port")?.as_u64()? as u16,
                                m.get("local_port")?.as_u64()? as u16,
                            ))
                        })
                        .collect();
                    all_mounted.extend(gw_mounts.clone());
                    match gw
                        .remote_rpc("mesh.telemetry", json!({ "local_only": true }), 2.5)
                        .await
                    {
                        Ok(rem_tel) => {
                            let gw_st = gw.status_json().await;
                            if let Some(mut rn) = rem_tel.get("node").cloned() {
                                if let Some(obj) = rn.as_object_mut() {
                                    obj.insert("node".into(), json!(gw.host));
                                    obj.insert("slug".into(), json!(gw.slug));
                                    obj.insert("role".into(), json!("remote"));
                                    obj.insert(
                                        "transport".into(),
                                        gw_st.get("transport").cloned().unwrap_or(json!("ssh")),
                                    );
                                    obj.insert(
                                        "active_path".into(),
                                        gw_st.get("active_path").cloned().unwrap_or(json!("p2p")),
                                    );
                                    obj.insert(
                                        "rtt_ms".into(),
                                        gw_st.get("rtt_ms").cloned().unwrap_or(json!(0.0)),
                                    );
                                    obj.insert(
                                        "link_state".into(),
                                        gw_st.get("link_state").cloned().unwrap_or(json!("connected")),
                                    );
                                    obj.insert("has_broker".into(), json!(true));
                                    obj.insert("last_error".into(), json!(""));
                                    obj.insert(
                                        "peer_kind".into(),
                                        gw_st.get("peer_kind").cloned().unwrap_or(json!("native")),
                                    );
                                    obj.insert(
                                        "egress_mode".into(),
                                        gw_st.get("egress_mode").cloned().unwrap_or(json!("split")),
                                    );
                                    obj.insert("mounted_ports".into(), json!(gw_mounts));
                                    if let Some(dports) =
                                        obj.get_mut("dev_ports").and_then(|v| v.as_array_mut())
                                    {
                                        for dp in dports {
                                            if let Some(p_u64) = dp.get("port").and_then(|x| x.as_u64()) {
                                                if let Some(&lp) = mount_map.get(&(p_u64 as u16)) {
                                                    if let Some(dobj) = dp.as_object_mut() {
                                                        dobj.insert("mounted_local_port".into(), json!(lp));
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                                nodes.push(rn);
                            }
                            if let Some(rps) = rem_tel.get("ptys").and_then(|v| v.as_array()) {
                                for rp in rps {
                                    let mut item = rp.clone();
                                    if let Some(obj) = item.as_object_mut() {
                                        obj.insert("node".into(), json!(gw.host));
                                    }
                                    all_ptys.push(item);
                                }
                            }
                        }
                        Err(rpc_err) => {
                            let gw_st = gw.status_json().await;
                            let has_b = gw_st
                                .get("has_broker")
                                .and_then(|v| v.as_bool())
                                .unwrap_or(false);
                            let honest_state = if !has_b { "degraded" } else { "offline" };
                            let err_msg = gw_st
                                .get("last_error")
                                .and_then(|v| v.as_str())
                                .filter(|s| !s.is_empty())
                                .unwrap_or(rpc_err.as_str())
                                .to_string();
                            nodes.push(json!({
                                "node": gw.host,
                                "role": "remote",
                                "os": "unreachable",
                                "arch": "",
                                "cpu_pct": 0.0,
                                "mem_pct": 0.0,
                                "transport": gw_st.get("transport").cloned().unwrap_or(json!("ssh")),
                                "active_path": gw_st.get("active_path").cloned().unwrap_or(json!("offline")),
                                "rtt_ms": gw_st.get("rtt_ms").cloned().unwrap_or(json!(0.0)),
                                "link_state": honest_state,
                                "has_broker": has_b,
                                "last_error": err_msg,
                                "dev_ports": gw_st.get("dev_ports").cloned().unwrap_or(json!([])),
                            }));
                        }
                    }
                }
                for (slug, off) in self.offline_remotes.lock().await.iter() {
                    let h = str_field(off, "host", slug);
                    if !nodes
                        .iter()
                        .any(|n| n.get("node").and_then(|v| v.as_str()) == Some(h.as_str()))
                    {
                        nodes.push(json!({
                            "node": h,
                            "role": "remote",
                            "os": "unreachable",
                            "arch": "",
                            "cpu_pct": 0.0,
                            "mem_pct": 0.0,
                            "transport": "offline",
                            "active_path": "offline",
                            "rtt_ms": 0.0,
                            "link_state": "offline",
                            "has_broker": false,
                            "last_error": str_field(off, "last_error", "Host offline"),
                            "dev_ports": [],
                        }));
                    }
                }

                let web_tabs = self.db.list_tabs(None).unwrap_or_default();
                let watchers = self.watcher.list_watchers(None).unwrap_or_default();
                let syscalls = self.syscalls.list_syscalls().unwrap_or_default();
                let watch_evs = self.watcher.list_events(None, 10).unwrap_or_default();
                let inbox = self.inbox.aggregate(&all_ptys, &web_tabs, &watch_evs);
                let routes = self.routes.list();
                let router_px = self
                    .router_proxy
                    .lock()
                    .await
                    .as_ref()
                    .map(|r| r.proxy_url())
                    .unwrap_or_default();
                let eye = self.eye.query(None);
                let transfers: Vec<Value> = self
                    .recent_transfers
                    .lock()
                    .await
                    .iter()
                    .cloned()
                    .collect();
                let last_bcast = self.last_broadcast.lock().await.clone();
                let clip = self.shared_clipboard.lock().await.clone();

                Ok(json!({
                    "ok": true,
                    "router_proxy": router_px,
                    "nodes": nodes,
                    "ptys": all_ptys,
                    "inbox": inbox,
                    "routes": routes,
                    "eye": eye,
                    "mounted_ports": all_mounted,
                    "transfers": transfers,
                    "last_broadcast": last_bcast,
                    "clipboard": clip,
                    "web_tab_count": web_tabs.len(),
                    "web_tabs": web_tabs,
                    "watchers": watchers,
                    "syscalls": syscalls,
                }))
            }

            // ---------------------------------------------------------------
            // L0 AEAD Credential Vault (`vault.*`)
            // ---------------------------------------------------------------

            "vault.status" => self.vault.status().map_err(RpcFail::internal),

            "vault.lock" => {
                self.vault.lock();
                self.publish_event("vault.changed", json!({ "action": "locked" }), None)
                    .await;
                self.vault.status().map_err(RpcFail::internal)
            }

            "vault.unlock" => {
                let key_opt = p
                    .get("sync_key")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty());
                let st = self.vault.unlock(key_opt).map_err(RpcFail::usage)?;
                self.publish_event("vault.changed", json!({ "action": "unlocked" }), None)
                    .await;
                Ok(st)
            }

            "vault.export_key" => {
                let encoded = self
                    .vault
                    .export_sync_key_string()
                    .map_err(RpcFail::internal)?;
                let st = self.vault.status().map_err(RpcFail::internal)?;
                Ok(json!({
                    "ok": true,
                    "sync_key": encoded,
                    "account_id": st["account_id"],
                }))
            }

            "vault.list" => {
                let q = p.get("query").and_then(Value::as_str);
                let items = self.vault.list_credentials(q).map_err(RpcFail::internal)?;
                Ok(json!({ "ok": true, "credentials": items }))
            }

            "vault.match" => {
                let url = str_field(&p, "url", "");
                if url.trim().is_empty() {
                    return Ok(json!({
                        "ok": true,
                        "never_save": false,
                        "credentials": [],
                    }));
                }
                let allow_sub = p
                    .get("allow_subdomain")
                    .and_then(Value::as_bool)
                    .unwrap_or(true);
                let never = self.vault.is_never_save(&url);
                let items = self
                    .vault
                    .match_for_url(&url, allow_sub)
                    .map_err(RpcFail::internal)?;
                Ok(json!({
                    "ok": true,
                    "never_save": never,
                    "credentials": items,
                }))
            }

            "vault.reveal" => {
                let cid = str_field(&p, "cred_id", "");
                if cid.is_empty() {
                    return Err(RpcFail::usage("vault.reveal 缺少 cred_id"));
                }
                let top_url = p
                    .get("top_frame_url")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty());
                let frame_orig = p
                    .get("frame_origin")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty());
                let allow_sub = p
                    .get("allow_subdomain")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                self.vault
                    .reveal_secret(&cid, top_url, frame_orig, allow_sub)
                    .map_err(RpcFail::usage)
            }

            "vault.save" => {
                let url = str_field(&p, "url", &str_field(&p, "origin", ""));
                let username = str_field(&p, "username", "");
                let password = str_field(&p, "password", "");
                let totp_opt = p.get("totp").and_then(Value::as_str);
                let notes_opt = p.get("notes").and_then(Value::as_str);
                let meta = self
                    .vault
                    .save_credential(&url, &username, &password, totp_opt, notes_opt)
                    .map_err(RpcFail::usage)?;
                self.publish_event(
                    "vault.changed",
                    json!({ "action": "saved", "cred_id": meta.cred_id, "origin": meta.origin }),
                    None,
                )
                .await;
                Ok(json!({ "ok": true, "credential": meta }))
            }

            "vault.delete" => {
                let cid = str_field(&p, "cred_id", "");
                if cid.is_empty() {
                    return Err(RpcFail::usage("vault.delete 缺少 cred_id"));
                }
                let deleted = self.vault.delete_credential(&cid).map_err(RpcFail::internal)?;
                self.publish_event(
                    "vault.changed",
                    json!({ "action": "deleted", "cred_id": cid }),
                    None,
                )
                .await;
                Ok(json!({ "ok": true, "deleted": deleted, "cred_id": cid }))
            }

            "vault.never_save" => {
                let url = str_field(&p, "url", &str_field(&p, "origin", ""));
                let never = p.get("never").and_then(Value::as_bool).unwrap_or(true);
                let orig = self
                    .vault
                    .set_never_save(&url, never)
                    .map_err(RpcFail::usage)?;
                Ok(json!({ "ok": true, "origin": orig, "never": never }))
            }

            "vault.generate_password" => {
                let len = i64_field(&p, "length", 20).clamp(4, 64) as usize;
                let symbols = p.get("symbols").and_then(Value::as_bool).unwrap_or(true);
                let passphrase = bool_field(&p, "passphrase");
                let pwd = generate_strong_password(len, symbols, passphrase);
                Ok(json!({
                    "ok": true,
                    "password": pwd,
                    "length": pwd.len(),
                    "passphrase": passphrase,
                }))
            }

            "vault.totp" => {
                let secret = str_field(&p, "secret", "");
                let code = generate_totp(&secret, now_sec() as u64).map_err(RpcFail::usage)?;
                Ok(json!({
                    "ok": true,
                    "code": code.code,
                    "digits": code.digits,
                    "period": code.period,
                    "remaining_sec": code.remaining_sec,
                }))
            }

            "vault.import_csv" => {
                let csv_text = if let Some(fp) = p
                    .get("file")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                {
                    let exp = expand_tilde(fp);
                    fs::read_to_string(&exp)
                        .map_err(|e| RpcFail::usage(format!("读取 CSV 文件失败 ({fp}): {e}")))?
                } else {
                    str_field(&p, "csv", "")
                };
                let res = self.vault.import_csv(&csv_text).map_err(RpcFail::usage)?;
                self.publish_event("vault.changed", json!({ "action": "imported" }), None)
                    .await;
                Ok(res)
            }

            // ---------------------------------------------------------------
            // Per-Device Lock-Free E2EE CRDT Sync (`sync.*`)
            // ---------------------------------------------------------------

            "sync.status" => self.sync.status().map_err(RpcFail::internal),

            "sync.setup" | "sync.join" => {
                let is_join = method == "sync.join";
                if is_join {
                    let raw_key = str_field(&p, "sync_key", "");
                    if raw_key.trim().is_empty() {
                        return Err(RpcFail::usage("sync.join 需要提供 sync_key"));
                    }
                    let parsed = MasterKey::decode(&raw_key).map_err(RpcFail::usage)?;
                    self.vault
                        .adopt_master_key(&parsed)
                        .map_err(RpcFail::internal)?;
                } else if let Some(raw_key) = p
                    .get("sync_key")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                {
                    let parsed = MasterKey::decode(raw_key).map_err(RpcFail::usage)?;
                    self.vault
                        .adopt_master_key(&parsed)
                        .map_err(RpcFail::internal)?;
                } else {
                    let _ = self.vault.ensure_key(true).map_err(RpcFail::internal)?;
                }

                let prev_cfg = self.sync.load_config().ok().flatten().unwrap_or_default();
                let backend = str_field(&p, "backend", &prev_cfg.backend);
                if !matches!(backend.as_str(), "folder" | "git" | "webdav" | "s3" | "mesh") {
                    return Err(RpcFail::usage(format!(
                        "不支持的同步后端 `{backend}` (可选: folder, git, webdav, s3, mesh)"
                    )));
                }
                let target = str_field(&p, "target", &prev_cfg.target);
                if target.trim().is_empty() && backend != "mesh" {
                    return Err(RpcFail::usage("同步配置缺少 target (目录路径 / Git 地址 / URL)"));
                }

                let cookie_domains: Vec<String> = p
                    .get("cookie_domains")
                    .and_then(Value::as_array)
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|v| v.as_str().map(|s| s.trim().to_string()))
                            .filter(|s| !s.is_empty())
                            .collect()
                    })
                    .unwrap_or(prev_cfg.cookie_domains);

                let fallback_host = local_hostname();
                let def_dev_name = if prev_cfg.device_name.is_empty() {
                    fallback_host.as_str()
                } else {
                    prev_cfg.device_name.as_str()
                };
                let cfg = SyncConfig {
                    enabled: p.get("enabled").and_then(Value::as_bool).unwrap_or(true),
                    backend,
                    target: if target.trim().is_empty() {
                        "auto".to_string()
                    } else {
                        target.trim().to_string()
                    },
                    device_name: str_field(&p, "device_name", def_dev_name),
                    sync_history: p
                        .get("sync_history")
                        .and_then(Value::as_bool)
                        .unwrap_or(prev_cfg.sync_history),
                    sync_tabs: p
                        .get("sync_tabs")
                        .and_then(Value::as_bool)
                        .unwrap_or(prev_cfg.sync_tabs),
                    sync_userscripts: p
                        .get("sync_userscripts")
                        .and_then(Value::as_bool)
                        .unwrap_or(prev_cfg.sync_userscripts),
                    cookie_domains,
                    auth_user: str_field(&p, "auth_user", &prev_cfg.auth_user),
                    auth_secret: str_field(&p, "auth_secret", &prev_cfg.auth_secret),
                    s3_region: str_field(&p, "s3_region", &prev_cfg.s3_region),
                    git_branch: str_field(&p, "git_branch", &prev_cfg.git_branch),
                };
                self.sync.save_config(&cfg).map_err(RpcFail::internal)?;

                let sync_immediately = p.get("sync_now").and_then(Value::as_bool).unwrap_or(true);
                let sync_res = if sync_immediately && cfg.enabled {
                    let gws: Vec<Arc<ManagedRemoteGateway>> =
                        self.remotes.lock().await.values().cloned().collect();
                    let us_dir = p
                        .get("userscripts_dir")
                        .and_then(Value::as_str)
                        .filter(|s| !s.trim().is_empty())
                        .map(expand_tilde);
                    let res = self
                        .sync
                        .sync_now(Some(gws), us_dir.as_deref())
                        .await
                        .map_err(RpcFail::internal)?;
                    self.publish_event("sync.completed", res.clone(), None).await;
                    Some(res)
                } else {
                    None
                };

                let sync_key_out = if !is_join {
                    self.vault.export_sync_key_string().ok()
                } else {
                    None
                };
                let st = self.sync.status().map_err(RpcFail::internal)?;
                Ok(json!({
                    "ok": true,
                    "mode": if is_join { "joined" } else { "setup" },
                    "sync_key": sync_key_out,
                    "status": st,
                    "sync_result": sync_res,
                }))
            }

            "sync.configure" => {
                let mut cfg = self.sync.load_config().ok().flatten().unwrap_or_default();
                if let Some(en) = p.get("enabled").and_then(Value::as_bool) {
                    cfg.enabled = en;
                }
                if let Some(dn) = p.get("device_name").and_then(Value::as_str) {
                    if !dn.trim().is_empty() {
                        cfg.device_name = dn.trim().to_string();
                    }
                }
                if let Some(sh) = p.get("sync_history").and_then(Value::as_bool) {
                    cfg.sync_history = sh;
                }
                if let Some(st) = p.get("sync_tabs").and_then(Value::as_bool) {
                    cfg.sync_tabs = st;
                }
                if let Some(su) = p.get("sync_userscripts").and_then(Value::as_bool) {
                    cfg.sync_userscripts = su;
                }
                if let Some(arr) = p.get("cookie_domains").and_then(Value::as_array) {
                    cfg.cookie_domains = arr
                        .iter()
                        .filter_map(|v| v.as_str().map(|s| s.trim().to_string()))
                        .filter(|s| !s.is_empty())
                        .collect();
                }
                self.sync.save_config(&cfg).map_err(RpcFail::internal)?;
                self.sync.status().map_err(RpcFail::internal)
            }

            "sync.now" => {
                let gws: Vec<Arc<ManagedRemoteGateway>> =
                    self.remotes.lock().await.values().cloned().collect();
                let us_dir = p
                    .get("userscripts_dir")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                    .map(expand_tilde);
                let res = self
                    .sync
                    .sync_now(Some(gws), us_dir.as_deref())
                    .await
                    .map_err(RpcFail::internal)?;
                self.publish_event("sync.completed", res.clone(), None).await;
                Ok(res)
            }

            "sync.send_tab" => {
                let target = str_field(&p, "target_device", "*");
                let url = str_field(&p, "url", "");
                let title = str_field(&p, "title", "");
                let queued = self
                    .sync
                    .queue_send_tab(&target, &url, &title)
                    .map_err(RpcFail::usage)?;
                if p.get("sync_now").and_then(Value::as_bool).unwrap_or(true) {
                    let gws: Vec<Arc<ManagedRemoteGateway>> =
                        self.remotes.lock().await.values().cloned().collect();
                    if let Ok(sr) = self.sync.sync_now(Some(gws), None).await {
                        self.publish_event("sync.completed", sr, None).await;
                    }
                }
                Ok(queued)
            }

            "sync.forget_domain" => {
                let dom = str_field(&p, "domain", "");
                self.sync
                    .record_forget_domain(&dom)
                    .map_err(RpcFail::internal)?;
                Ok(json!({ "ok": true, "domain": dom }))
            }

            "sync.relay_put" => {
                let acct = str_field(&p, "account_id", "");
                let dev = str_field(&p, "device_id", "");
                let hex = str_field(&p, "bundle_hex", "");
                handle_blind_relay_put(&self.db.store_dir(), &acct, &dev, &hex)
                    .map_err(RpcFail::usage)
            }

            "sync.relay_list" => {
                let acct = str_field(&p, "account_id", "");
                handle_blind_relay_list(&self.db.store_dir(), &acct).map_err(RpcFail::usage)
            }

            "sync.relay_get" => {
                let acct = str_field(&p, "account_id", "");
                let dev = str_field(&p, "device_id", "");
                handle_blind_relay_get(&self.db.store_dir(), &acct, &dev).map_err(RpcFail::usage)
            }

            _ => Err(RpcFail::new(
                ERR_METHOD_NOT_FOUND,
                format!("未知 RPC 方法: {method}"),
                "usage",
            )),
        }
    }

    // -----------------------------------------------------------------------
    // Helpers: Tab Resolution, Live-DOM Dispatch, Downloads & Remote Links
    // -----------------------------------------------------------------------

    fn param_session(&self, p: &Value, fallback: &str) -> String {
        let s = str_field(p, "session_id", "");
        if s.trim().is_empty() {
            normalize_session_id(fallback)
        } else {
            normalize_session_id(&s)
        }
    }

    fn resolve_tab_id(&self, p: &Value, default_sid: &str) -> Result<String, RpcFail> {
        let req = str_field(p, "tab_id", "").trim().to_string();
        if !req.is_empty() {
            if self
                .db
                .get_tab(&req)
                .map_err(|e| RpcFail::internal(e.to_string()))?
                .is_some()
            {
                return Ok(req);
            }
            // Suffix match
            let all = self
                .db
                .list_tabs(None)
                .map_err(|e| RpcFail::internal(e.to_string()))?;
            let matches: Vec<String> = all
                .into_iter()
                .map(|t| str_field(&t, "tab_id", ""))
                .filter(|id| id.ends_with(&req))
                .collect();
            if matches.len() == 1 {
                return Ok(matches[0].clone());
            }
            return Err(RpcFail::not_found(format!("未找到标签: {req}")));
        }
        let sid = self.param_session(p, default_sid);
        let sess = self
            .db
            .get_session(&sid)
            .map_err(|e| RpcFail::internal(e.to_string()))?;
        let act = str_field(&sess, "active_tab_id", "");
        if !act.is_empty() {
            return Ok(act);
        }
        if let Some(last) = sess
            .get("tabs")
            .and_then(|v| v.as_array())
            .and_then(|a| a.last())
        {
            let tid = str_field(last, "tab_id", "");
            if !tid.is_empty() {
                return Ok(tid);
            }
        }
        Err(RpcFail::not_found(format!("会话 {sid} 当前没有打开的标签")))
    }

    async fn first_gui_client_id(&self, session_id: &str) -> Option<String> {
        let cls = self.clients.lock().await;
        cls.values()
            .find(|c| {
                c.authenticated
                    && c.kind.starts_with("emacs")
                    && (c.session_id == session_id || session_id.is_empty())
            })
            .or_else(|| {
                cls.values()
                    .find(|c| c.authenticated && c.kind.starts_with("emacs"))
            })
            .map(|c| c.client_id.clone())
    }

    async fn call_gui_client(
        &self,
        target_client: Option<&str>,
        session_id: &str,
        owner_hint: &str,
        action: &str,
        tab_id: &str,
        args: Value,
        timeout_sec: f64,
    ) -> Result<Value, RpcFail> {
        let internal_action = matches!(action, "tab.yield" | "tab.receive_attach");
        let (tx, rc_enabled) = {
            let cls = self.clients.lock().await;
            let guis: Vec<&ClientConn> = cls
                .values()
                .filter(|c| c.authenticated && c.kind.starts_with("emacs"))
                .collect();
            if guis.is_empty() {
                return Err(RpcFail::not_found("当前无在线 GUI Emacs 客户端"));
            }
            let chosen = target_client
                .filter(|s| !s.is_empty() && *s != "auto")
                .and_then(|tc| {
                    guis.iter()
                        .find(|c| c.client_id == tc || c.label == tc)
                        .copied()
                })
                .or_else(|| {
                    if !owner_hint.is_empty() {
                        guis.iter().find(|c| c.client_id == owner_hint).copied()
                    } else {
                        None
                    }
                })
                .or_else(|| {
                    guis.iter()
                        .find(|c| c.session_id == session_id && c.remote_control)
                        .copied()
                })
                .or_else(|| guis.iter().find(|c| c.session_id == session_id).copied())
                .unwrap_or(guis[0]);
            (chosen.tx.clone(), chosen.remote_control)
        };

        if !internal_action && !rc_enabled {
            return Err(RpcFail::blocked_human(
                "Remote Control 未在 Emacs 中启用",
                Some("执行 M-x egfx-browser-remote-control-toggle 开启实时控制"),
            ));
        }

        let rev_id = self.reverse_seq.fetch_add(1, Ordering::Relaxed);
        let (wtx, wrx) = oneshot::channel();
        self.reverse_pending.lock().await.insert(rev_id, wtx);

        let frame = serde_json::to_string(&json!({
            "jsonrpc": "2.0",
            "id": rev_id,
            "method": "perform",
            "params": {
                "tab_id": tab_id,
                "action": action,
                "args": args,
            }
        }))
        .unwrap_or_default()
            + "\n";

        if tx.send(frame).is_err() {
            self.reverse_pending.lock().await.remove(&rev_id);
            return Err(RpcFail::internal("发送客户端指令失败"));
        }

        match timeout(Duration::from_secs_f64(timeout_sec.max(1.0)), wrx).await {
            Ok(Ok(res)) => res,
            _ => {
                self.reverse_pending.lock().await.remove(&rev_id);
                Err(RpcFail::timeout(format!("等待客户端动作 {action} 超时")))
            }
        }
    }

    async fn handle_client_perform(&self, p: &Value, default_sid: &str) -> Result<Value, RpcFail> {
        let action = str_field(p, "action", "");
        let args = p.get("args").cloned().unwrap_or_else(|| json!({}));
        let t_sec = f64_field(p, "timeout", 20.0);
        let target_cli = p.get("target_client").and_then(|v| v.as_str());

        if action.starts_with("ui.") {
            let sid = self.param_session(p, default_sid);
            return self
                .call_gui_client(
                    target_cli,
                    &sid,
                    "",
                    &action,
                    &str_field(p, "tab_id", ""),
                    args,
                    t_sec,
                )
                .await;
        }

        let tid = self.resolve_tab_id(p, default_sid)?;
        let tab = self
            .db
            .get_tab(&tid)
            .map_err(|e| RpcFail::internal(e.to_string()))?
            .ok_or_else(|| RpcFail::not_found(format!("标签 {tid} 不存在")))?;
        let sid = str_field(&tab, "session_id", "default");
        let owner = str_field(&tab, "owner_client", "");

        if self.kernel.host.has_tab(&tid).await {
            return self.perform_on_worker(&tid, &tab, &action, &args, t_sec).await;
        }

        let has_gui = self.first_gui_client_id(&sid).await.is_some();
        if !has_gui
            && self.kernel.host.binary_path().is_some()
            && matches!(
                action.as_str(),
                "page.extract"
                    | "page.eval"
                    | "page.screenshot"
                    | "page.pdf"
                    | "page.frame"
                    | "page.cookies.get"
                    | "page.cookies.export"
            )
        {
            let prof = str_field(&tab, "profile", "default");
            let px = self.effective_proxy_for(&sid, &prof).await;
            self.kernel
                .promote_bg(&tid, false, None, px.as_deref())
                .await
                .map_err(RpcFail::internal)?;
            for _ in 0..30 {
                tokio::time::sleep(Duration::from_millis(60)).await;
                if let Ok(r) = self
                    .kernel
                    .host
                    .call(
                        "eval_js",
                        json!({"tab_id": tid, "script": "(location.href!=='about:blank'&&document.readyState==='complete')?'1':'0'"}),
                        3.0,
                    )
                    .await
                {
                    if r.get("value").and_then(|v| v.as_str()) == Some("1") {
                        break;
                    }
                }
            }
            return self.perform_on_worker(&tid, &tab, &action, &args, t_sec).await;
        }

        self.call_gui_client(target_cli, &sid, &owner, &action, &tid, args, t_sec)
            .await
    }

    async fn perform_on_worker(
        &self,
        tid: &str,
        tab: &Value,
        action: &str,
        args: &Value,
        t_sec: f64,
    ) -> Result<Value, RpcFail> {
        self.kernel.touch(tid).await;
        match action {
            "page.extract" => {
                let fmt = str_field(args, "format", "md");
                let full_p = args
                    .get("full_page")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let mode = match fmt.as_str() {
                    "reader" => "reader-emacs",
                    "org" => "clip-org",
                    _ => "clip-md",
                };
                let expr = format!(
                    "window.__egfxClipEngine.run({{\"mode\":\"{mode}\",\"fullPage\":{full_p}}})"
                );
                let mut parsed = self
                    .io_bus
                    .eval_bus_on_host(&self.kernel.host, tid, &expr, true, t_sec)
                    .await
                    .map_err(RpcFail::internal)?;
                if fmt == "text" && parsed.get("text").is_none() {
                    let md = str_field(&parsed, "markdown", &str_field(&parsed, "org", ""));
                    if let Some(obj) = parsed.as_object_mut() {
                        obj.insert("text".into(), json!(md));
                    }
                }
                Ok(parsed)
            }
            "page.eval" => {
                let script = str_field(args, "script", "");
                let res = self
                    .kernel
                    .host
                    .call("eval_js", json!({ "tab_id": tid, "script": script }), t_sec)
                    .await
                    .map_err(RpcFail::internal)?;
                Ok(json!({ "ok": true, "value": res.get("value").cloned().unwrap_or(json!("")) }))
            }
            "page.navigate" => {
                let url = str_field(args, "url", "");
                self.kernel
                    .host
                    .call("load_url", json!({ "tab_id": tid, "url": url }), t_sec)
                    .await
                    .map_err(RpcFail::internal)?;
                let _ = self.db.update_tab(
                    tid,
                    &TabUpdateFields {
                        url: Some(url.clone()),
                        ..Default::default()
                    },
                );
                Ok(json!({ "ok": true, "url": url }))
            }
            "page.reload" | "page.back" | "page.forward" => {
                let cmd = match action {
                    "page.reload" => "reload",
                    "page.back" => "go_back",
                    _ => "go_forward",
                };
                self.kernel
                    .host
                    .call(cmd, json!({ "tab_id": tid }), t_sec)
                    .await
                    .map_err(RpcFail::internal)?;
                Ok(json!({ "ok": true }))
            }
            "page.mute" => {
                let muted = args.get("muted").and_then(|v| v.as_bool()).unwrap_or(true);
                self.kernel
                    .host
                    .call("set_muted", json!({ "tab_id": tid, "muted": muted }), t_sec)
                    .await
                    .map_err(RpcFail::internal)?;
                let _ = self.db.update_tab(
                    tid,
                    &TabUpdateFields {
                        muted: Some(muted),
                        ..Default::default()
                    },
                );
                Ok(json!({ "ok": true, "muted": muted }))
            }
            "page.zoom" => {
                let zoom = f64_field(args, "zoom", 1.0);
                self.kernel
                    .host
                    .call("set_zoom", json!({ "tab_id": tid, "zoom": zoom }), t_sec)
                    .await
                    .map_err(RpcFail::internal)?;
                let _ = self.db.update_tab(
                    tid,
                    &TabUpdateFields {
                        zoom: Some(zoom),
                        ..Default::default()
                    },
                );
                Ok(json!({ "ok": true, "zoom": zoom }))
            }
            "page.screenshot" => {
                let path = str_field(args, "path", "");
                let full_p = bool_field(args, "full_page");
                let res = self
                    .kernel
                    .host
                    .call(
                        "screenshot",
                        json!({ "tab_id": tid, "path": path, "full_page": full_p }),
                        t_sec,
                    )
                    .await
                    .map_err(RpcFail::internal)?;
                Ok(json!({ "ok": true, "path": res.get("path").cloned().unwrap_or(json!(path)) }))
            }
            "page.pdf" => {
                let path = str_field(args, "path", "");
                let res = self
                    .kernel
                    .host
                    .call("export_pdf", json!({ "tab_id": tid, "path": path }), t_sec)
                    .await
                    .map_err(RpcFail::internal)?;
                Ok(json!({ "ok": true, "path": res.get("path").cloned().unwrap_or(json!(path)) }))
            }
            "page.cookies.get" | "page.cookies.export" => {
                let cmd = if action == "page.cookies.export" {
                    "export_cookies"
                } else {
                    "get_cookies"
                };
                let raw_dom = str_field(args, "domain", "").trim().to_string();
                let url = if raw_dom.eq_ignore_ascii_case("all") || raw_dom == "*" {
                    String::new()
                } else if !raw_dom.is_empty() {
                    raw_dom
                } else {
                    str_field(args, "url", &str_field(tab, "url", ""))
                };
                let res = self
                    .kernel
                    .host
                    .call(cmd, json!({ "tab_id": tid, "url": url }), t_sec)
                    .await
                    .map_err(RpcFail::internal)?;
                let raw = str_field(&res, "cookies", "[]");
                let arr: Value = serde_json::from_str(&raw).unwrap_or_else(|_| json!([]));
                let sid = str_field(tab, "session_id", "default");
                if action == "page.cookies.export" {
                    if let Some(list) = arr.as_array() {
                        let _ = self.db.commit_cookies_json(&sid, list, None, false);
                    }
                }
                if action == "page.cookies.export" && bool_field(args, "include_storage") {
                    let mut origins: Vec<Value> = Vec::new();
                    let script = "(function(){try{if(!location||!/^https?:$/i.test(location.protocol))return '';var out=[];for(var i=0;i<localStorage.length;i++){var k=localStorage.key(i);if(k!==null)out.push({name:k,value:String(localStorage.getItem(k)||'')});}return JSON.stringify({origin:location.origin,localStorage:out});}catch(e){return '';}})()";
                    if let Ok(js_res) = self
                        .kernel
                        .host
                        .call(
                            "eval_js",
                            json!({ "tab_id": tid, "script": script }),
                            t_sec.min(5.0),
                        )
                        .await
                    {
                        let sval = str_field(&js_res, "value", "");
                        if sval.starts_with('{') {
                            if let Ok(parsed) = serde_json::from_str::<Value>(&sval) {
                                let has_orig = !str_field(&parsed, "origin", "").is_empty();
                                let has_ls = parsed
                                    .get("localStorage")
                                    .and_then(|v| v.as_array())
                                    .map(|a| !a.is_empty())
                                    .unwrap_or(false);
                                if has_orig && has_ls {
                                    origins.push(parsed);
                                }
                            }
                        }
                    }
                    Ok(json!({ "ok": true, "cookies": arr, "origins": origins }))
                } else {
                    Ok(json!({ "ok": true, "cookies": arr }))
                }
            }
            _ => Err(RpcFail::usage(format!("独立宿主不支持操作: {action}"))),
        }
    }

    /// Execute an `L2` `egfx-io-bus.js` expression on `tab_id` whether it lives in
    /// headless `egfx-browser-host` OR in a local 120 FPS GUI Emacs WebView!
    async fn run_bus_call_on_tab(
        &self,
        tid: &str,
        sid: &str,
        bus_expr: &str,
        require_clip: bool,
    ) -> Result<Value, RpcFail> {
        if self.kernel.host.has_tab(tid).await {
            return self
                .io_bus
                .eval_bus_on_host(&self.kernel.host, tid, bus_expr, require_clip, 15.0)
                .await
                .map_err(RpcFail::internal);
        }

        // Evaluate inside connected GUI Emacs tab (via `page.io_bus` if registered, or `page.eval`!).
        let tab = self
            .db
            .get_tab(tid)
            .map_err(|e| RpcFail::internal(e.to_string()))?
            .ok_or_else(|| RpcFail::not_found(format!("标签 {tid} 不存在")))?;
        let owner = str_field(&tab, "owner_client", "");

        if self.first_gui_client_id(sid).await.is_some() {
            let fast = self.io_bus.scripts.fast_call(bus_expr, require_clip);
            let first = self
                .call_gui_client(
                    None,
                    sid,
                    &owner,
                    "page.io_bus",
                    tid,
                    json!({ "script": fast }),
                    12.0,
                )
                .await;

            // Fallback to standard `page.eval` if older Emacs buffer hasn't loaded `page.io_bus` yet.
            let mut raw_str = match first {
                Ok(v) => str_field(&v, "value", ""),
                Err(f) if f.code == ERR_METHOD_NOT_FOUND || f.message.contains("Unsupported") => {
                    let ev = self
                        .call_gui_client(
                            None,
                            sid,
                            &owner,
                            "page.eval",
                            tid,
                            json!({ "script": fast }),
                            12.0,
                        )
                        .await?;
                    str_field(&ev, "value", "")
                }
                Err(f) => return Err(f),
            };

            let bus_sent = self.io_bus.scripts.io_bus_sentinel();
            let clip_sent = self.io_bus.scripts.clip_sentinel();
            if raw_str == bus_sent || raw_str == clip_sent {
                let bundle = if require_clip || raw_str == clip_sent {
                    self.io_bus.scripts.full_bundle()
                } else {
                    self.io_bus.scripts.io_bus_only()
                };
                let full_js = format!("{bundle}\n(function(){{return {bus_expr};}})()");
                let second = match self
                    .call_gui_client(
                        None,
                        sid,
                        &owner,
                        "page.io_bus",
                        tid,
                        json!({ "script": full_js }),
                        15.0,
                    )
                    .await
                {
                    Ok(v) => v,
                    Err(_) => {
                        self.call_gui_client(
                            None,
                            sid,
                            &owner,
                            "page.eval",
                            tid,
                            json!({ "script": full_js }),
                            15.0,
                        )
                        .await?
                    }
                };
                raw_str = str_field(&second, "value", "");
            }

            return serde_json::from_str::<Value>(&raw_str)
                .map_err(|e| RpcFail::internal(format!("解析客户端 I/O JSON 失败: {e}")));
        }

        // No GUI Emacs online -> spin up headless worker on demand!
        if self.kernel.host.binary_path().is_some() {
            let prof = str_field(&tab, "profile", "default");
            let px = self.effective_proxy_for(sid, &prof).await;
            self.kernel
                .promote_bg(tid, false, None, px.as_deref())
                .await
                .map_err(RpcFail::internal)?;
            for _ in 0..30 {
                tokio::time::sleep(Duration::from_millis(60)).await;
                if let Ok(r) = self
                    .kernel
                    .host
                    .call(
                        "eval_js",
                        json!({"tab_id": tid, "script": "(location.href!=='about:blank'&&document.readyState==='complete')?'1':'0'"}),
                        3.0,
                    )
                    .await
                {
                    if r.get("value").and_then(|v| v.as_str()) == Some("1") {
                        break;
                    }
                }
            }
            return self
                .io_bus
                .eval_bus_on_host(&self.kernel.host, tid, bus_expr, require_clip, 15.0)
                .await
                .map_err(RpcFail::internal);
        }

        Err(RpcFail::not_found("无在线浏览器前端或无头宿主可执行 L2 I/O"))
    }

    async fn capture_tab_doc_out(
        &self,
        tid: &str,
        sid: &str,
    ) -> Result<crate::bridge::DocOutSnapshot, RpcFail> {
        let raw = self
            .run_bus_call_on_tab(
                tid,
                sid,
                "window.__egfxIoBus.docOut({\"maxBlocks\":160})",
                true,
            )
            .await?;
        WebIoBus::enrich_doc_out_payload(raw).map_err(RpcFail::internal)
    }

    async fn normalize_open_target_url(&self, raw_url: &str, p: &Value) -> Result<String, RpcFail> {
        if raw_url.starts_with("mesh://") {
            return Ok(raw_url.to_string());
        }
        if let Some(rest) = raw_url.strip_prefix("/mesh:") {
            if let Some((host, rpath)) = rest.split_once(':') {
                let uri = format_mesh_file_uri(host, rpath);
                if !uri.is_empty() {
                    return Ok(uri);
                }
            }
        }
        if let Some(rest) = raw_url.strip_prefix("file://") {
            if bool_field(p, "serve_http") || !has_local_desktop_gui(&self.app_root) {
                let mounted = self
                    .static_server
                    .mount_path(rest)
                    .await
                    .map_err(RpcFail::internal)?;
                return Ok(str_field(&mounted, "url", raw_url));
            }
            return Ok(raw_url.to_string());
        }
        let expanded = expand_tilde(raw_url);
        if bool_field(p, "local_file") || expanded.exists() {
            if bool_field(p, "serve_http") || !has_local_desktop_gui(&self.app_root) {
                let mounted = self
                    .static_server
                    .mount_path(&expanded.to_string_lossy())
                    .await
                    .map_err(RpcFail::internal)?;
                return Ok(str_field(&mounted, "url", raw_url));
            }
            if let Ok(canon) = crate::vault::clean_canonicalize(&expanded) {
                let s = canon.to_string_lossy().replace('\\', "/");
                if s.starts_with('/') {
                    return Ok(format!("file://{s}"));
                }
                return Ok(format!("file:///{s}"));
            }
        }
        if !raw_url.contains("://") && !raw_url.starts_with("about:") && !raw_url.starts_with("data:")
        {
            if raw_url.starts_with("localhost") || raw_url.starts_with("127.0.0.1") {
                return Ok(format!("http://{raw_url}"));
            }
            return Ok(format!("https://{raw_url}"));
        }
        Ok(raw_url.to_string())
    }

    async fn handle_download_start(
        self: &Arc<Self>,
        p: &Value,
        default_sid: &str,
    ) -> Result<Value, RpcFail> {
        let url = str_field(p, "url", "");
        if url.is_empty() {
            return Err(RpcFail::usage("download.start 缺少 url"));
        }
        let dl_id = {
            let s = str_field(p, "download_id", "");
            if s.is_empty() {
                gen_id("rdl")
            } else {
                s
            }
        };
        let sid = self.param_session(p, default_sid);
        let dest_dir = {
            let raw = str_field(p, "dest_dir", "~/Downloads");
            expand_tilde(if raw.is_empty() { "~/Downloads" } else { &raw })
        };
        let _ = fs::create_dir_all(&dest_dir);

        // Merge any caller-supplied cookies into L0 OriginVault first, then synthesize header!
        if let Some(cks) = p.get("cookies").and_then(|v| v.as_array()) {
            if !cks.is_empty() {
                let _ = self.db.commit_cookies_json(&sid, cks, None, false);
            }
        }
        let bundle = self
            .db
            .checkout_origin(&sid, &url)
            .map_err(|e| RpcFail::internal(e.to_string()))?;

        let cancel_flag = Arc::new(AtomicBool::new(false));
        self.downloads_cancel
            .lock()
            .await
            .insert(dl_id.clone(), Arc::clone(&cancel_flag));

        let d = Arc::clone(self);
        let dl_id_cp = dl_id.clone();
        let url_cp = url.clone();
        let dest_cp = dest_dir.clone();
        let ck_hdr = bundle.cookie_header.clone();

        tokio::spawn(async move {
            d.publish_event(
                "download.updated",
                json!({
                    "download_id": dl_id_cp,
                    "url": url_cp,
                    "state": "started",
                    "received": 0,
                    "total": -1,
                }),
                None,
            )
            .await;

            let outcome = tokio::task::spawn_blocking(move || -> Result<(PathBuf, u64), String> {
                let agent = ureq::AgentBuilder::new()
                    .timeout_connect(Duration::from_secs(10))
                    .build();
                let mut req = agent.get(&url_cp);
                if let Some(ch) = &ck_hdr {
                    req = req.set("Cookie", ch);
                }
                let resp = req.call().map_err(|e| e.to_string())?;
                let total = resp
                    .header("content-length")
                    .and_then(|s| s.parse::<i64>().ok())
                    .unwrap_or(-1);
                let disp = resp.header("content-disposition").unwrap_or("");
                let fname = extract_filename_from_disposition(disp)
                    .or_else(|| {
                        url_cp
                            .split(['?', '#'])
                            .next()
                            .and_then(|u| u.rsplit('/').next())
                            .filter(|s| !s.is_empty())
                            .map(String::from)
                    })
                    .unwrap_or_else(|| "download.bin".to_string());
                let final_path = unique_dest_path(&dest_cp, &fname);
                let mut out_f = fs::File::create(&final_path).map_err(|e| e.to_string())?;
                let mut reader = resp.into_reader();
                let mut buf = [0u8; 65536];
                let mut received = 0u64;
                loop {
                    if cancel_flag.load(Ordering::Relaxed) {
                        let _ = fs::remove_file(&final_path);
                        return Err("canceled".into());
                    }
                    let n = reader.read(&mut buf).map_err(|e| e.to_string())?;
                    if n == 0 {
                        break;
                    }
                    out_f.write_all(&buf[..n]).map_err(|e| e.to_string())?;
                    received += n as u64;
                    let _ = total;
                }
                Ok((final_path, received))
            })
            .await;

            d.downloads_cancel.lock().await.remove(&dl_id);
            match outcome {
                Ok(Ok((saved, bytes))) => {
                    let fname = saved
                        .file_name()
                        .and_then(|s| s.to_str())
                        .unwrap_or("download.bin");
                    d.publish_event(
                        "download.updated",
                        json!({
                            "download_id": dl_id,
                            "url": url,
                            "filename": fname,
                            "path": saved.to_string_lossy(),
                            "received": bytes,
                            "total": bytes,
                            "state": "completed",
                        }),
                        None,
                    )
                    .await;
                }
                Ok(Err(e)) if e == "canceled" => {
                    d.publish_event(
                        "download.updated",
                        json!({
                            "download_id": dl_id,
                            "url": url,
                            "state": "canceled",
                        }),
                        None,
                    )
                    .await;
                }
                Ok(Err(e)) => {
                    d.publish_event(
                        "download.updated",
                        json!({
                            "download_id": dl_id,
                            "url": url,
                            "state": "failed",
                            "error": e,
                        }),
                        None,
                    )
                    .await;
                }
                Err(e) => {
                    d.publish_event(
                        "download.updated",
                        json!({
                            "download_id": dl_id,
                            "url": url,
                            "state": "failed",
                            "error": e.to_string(),
                        }),
                        None,
                    )
                    .await;
                }
            }
        });

        Ok(json!({
            "ok": true,
            "download_id": str_field(p, "download_id", ""),
            "dest_dir": dest_dir.to_string_lossy(),
            "state": "started",
        }))
    }

    async fn handle_remote_connect(self: &Arc<Self>, p: &Value) -> Result<Value, RpcFail> {
        let raw_host = str_field(p, "host", "").trim().to_string();
        if raw_host.is_empty() {
            return Err(RpcFail::usage("remote.connect 缺少 host"));
        }
        let explicit_port = p
            .get("ssh_port")
            .and_then(|v| v.as_u64())
            .filter(|&n| n > 0)
            .map(|n| n as u16);
        let ep = parse_ssh_endpoint(&raw_host, explicit_port);
        let host = ep.display_host.clone();
        let ssh_port = ep.ssh_port;
        let ssh_password = p
            .get("ssh_password")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(String::from);
        let persist = p.get("persist").and_then(|v| v.as_bool()).unwrap_or(true);
        let slug = sanitize_remote_slug(&host, ssh_port);
        let sid = {
            let s = str_field(p, "session_id", "");
            if s.is_empty() {
                format!("remote:{slug}")
            } else {
                s
            }
        };
        let prof = format!("remote-{slug}");
        let rsid = {
            let s = str_field(p, "remote_session", "default");
            if s.is_empty() { "default".into() } else { s }
        };
        let egress = str_field(p, "egress_mode", "split");
        let tpref = str_field(p, "transport", "auto");
        let allow_offline = bool_field(p, "allow_offline");

        if let Some(old) = self.remotes.lock().await.remove(&slug) {
            old.close().await;
        }

        let d_weak = Arc::downgrade(self);
        let on_ports = Arc::new(move |sl: String, all_ports: Vec<Value>, added: Vec<Value>| {
            if let Some(d) = d_weak.upgrade() {
                tokio::spawn(async move {
                    d.persist_remotes_json().await;
                    if !added.is_empty() {
                        let entry = if let Some(gw) = d.remotes.lock().await.get(&sl).cloned() {
                            gw.status_json().await
                        } else {
                            json!({"slug": sl, "dev_ports": all_ports})
                        };
                        d.publish_event(
                            "remote.ports_changed",
                            json!({
                                "slug": sl,
                                "remote": entry,
                                "added": added,
                                "ports": all_ports,
                            }),
                            None,
                        )
                        .await;
                    }
                });
            }
        });

        match ManagedRemoteGateway::connect(
            slug.clone(),
            raw_host.clone(),
            ssh_port,
            ssh_password,
            prof.clone(),
            sid.clone(),
            rsid.clone(),
            egress.clone(),
            tpref.clone(),
            on_ports,
        )
        .await
        {
            Ok((gw, probe)) => {
                self.offline_remotes.lock().await.remove(&slug);
                self.remotes.lock().await.insert(slug.clone(), Arc::clone(&gw));
                if persist {
                    self.upsert_saved_remote(&slug, &host, ssh_port, &egress, &tpref);
                }
                self.persist_remotes_json().await;

                // Authoritatively sync remote tabs, cookies & storage into local Shadow WAL!
                if let Some(rtabs) = probe.get("tabs").and_then(|v| v.as_array()) {
                    let mut tagged = Vec::with_capacity(rtabs.len());
                    let mut act_id = String::new();
                    for t in rtabs {
                        let mut c = t.clone();
                        if let Some(obj) = c.as_object_mut() {
                            obj.insert("profile".into(), json!(prof));
                            if bool_field(&Value::Object(obj.clone()), "active") && act_id.is_empty()
                            {
                                act_id = str_field(&Value::Object(obj.clone()), "tab_id", "");
                            }
                        }
                        tagged.push(c);
                    }
                    let _ = self
                        .db
                        .mirror_session_tabs(&sid, &tagged, &act_id, "", false);
                }

                // Pull `L0 OriginVault` cookies & storage from remote `egfx-browserd`!
                if let Ok(c_pull) = gw
                    .remote_rpc(
                        "cookies.sync",
                        json!({ "session_id": rsid, "direction": "pull" }),
                        5.0,
                    )
                    .await
                {
                    if let Some(arr) = c_pull.get("cookies").and_then(|v| v.as_array()) {
                        let _ = self.db.commit_cookies_json(&sid, arr, None, false);
                    }
                }
                if let Ok(s_pull) = gw
                    .remote_rpc(
                        "storage.sync",
                        json!({ "session_id": rsid, "direction": "pull" }),
                        5.0,
                    )
                    .await
                {
                    if let Some(origs) = s_pull.get("origins") {
                        let _ = self.db.commit_storage_json(&sid, origs, false, false);
                    }
                }

                let mut opened_tab = Value::Null;
                let raw_init_url = str_field(p, "url", "").trim().to_string();
                if !raw_init_url.is_empty() {
                    let init_url = gw.ensure_loopback_forward(&raw_init_url).await;
                    if let Ok(nt) = self.db.open_or_append_tab(
                        &sid,
                        &init_url,
                        None,
                        "",
                        &prof,
                        false,
                        true,
                        "embedded",
                        "",
                    ) {
                        opened_tab = nt;
                        self.mirror_to_remote_if_linked(&sid).await;
                    }
                }

                let tabs = self.db.list_tabs(Some(&sid)).unwrap_or_default();
                let cookies = self.db.load_cookies_json(&sid).unwrap_or_default();
                let storage = self.db.load_storage_json(&sid).unwrap_or_else(|_| json!({}));
                let st_json = gw.status_json().await;

                Ok(json!({
                    "ok": true,
                    "offline_cached": false,
                    "remote": st_json,
                    "session_id": sid,
                    "profile": prof,
                    "proxy": format!("socks5h://127.0.0.1:{}", gw.socks_port),
                    "synced_tabs": tabs.len(),
                    "tabs": tabs,
                    "opened_tab": opened_tab,
                    "cookies": cookies,
                    "handoff_cookies": cookies,
                    "storage": storage,
                    "handoff_storage": storage,
                }))
            }
            Err(e) if allow_offline => {
                let off_entry = json!({
                    "slug": slug,
                    "host": host,
                    "profile": prof,
                    "session_id": sid,
                    "remote_session": rsid,
                    "transport": "offline",
                    "active_path": "offline-cache",
                    "link_state": "offline",
                    "last_error": e,
                    "gateway_pid": std::process::id(),
                    "has_broker": false,
                    "dev_ports": [],
                });
                self.offline_remotes
                    .lock()
                    .await
                    .insert(slug.clone(), off_entry.clone());
                self.persist_remotes_json().await;
                // Offline resilience: serve local Shadow WAL cached tabs & vault seamlessly!
                let _ = self.db.ensure_session(&sid, Some(&sid), Some("remote"), "", "");
                let tabs = self.db.list_tabs(Some(&sid)).unwrap_or_default();
                let cookies = self.db.load_cookies_json(&sid).unwrap_or_default();
                let storage = self.db.load_storage_json(&sid).unwrap_or_else(|_| json!({}));
                Ok(json!({
                    "ok": true,
                    "offline_cached": true,
                    "warning": e,
                    "remote": off_entry,
                    "session_id": sid,
                    "profile": prof,
                    "tabs": tabs,
                    "cookies": cookies,
                    "storage": storage,
                }))
            }
            Err(e) => {
                if let Some(detail) = e.strip_prefix("AUTH_REQUIRED:") {
                    let mut f = RpcFail::new(
                        ERR_AUTH,
                        format!(
                            "SSH password required for {host} (one-time setup to install SSH key & remote service)"
                        ),
                        "auth_required",
                    );
                    f.need = Some("ssh_password".to_string());
                    f.hint = Some(detail.trim().to_string());
                    f.extra.insert("host".into(), json!(host));
                    return Err(f);
                }
                Err(RpcFail::internal(e))
            }
        }
    }

    async fn gateway_for_session(&self, session_id: &str) -> Option<Arc<ManagedRemoteGateway>> {
        let gws = self.remotes.lock().await;
        gws.values()
            .find(|g| g.session_id == session_id)
            .cloned()
    }

    async fn effective_proxy_for(&self, session_id: &str, profile: &str) -> Option<String> {
        {
            let gws = self.remotes.lock().await;
            for g in gws.values() {
                if g.session_id == session_id || g.profile == profile {
                    return Some(format!("socks5h://127.0.0.1:{}", g.socks_port));
                }
            }
        }
        let live_file = load_live_remotes_file(&self.runtime_dir);
        for v in live_file.values() {
            if str_field(v, "session_id", "") == session_id
                || str_field(v, "profile", "") == profile
            {
                let px = str_field(v, "proxy", "");
                if !px.is_empty() {
                    return Some(px);
                }
            }
        }
        None
    }

    async fn mirror_to_remote_if_linked(&self, session_id: &str) {
        let Some(gw) = self.gateway_for_session(session_id).await else {
            return;
        };
        let Ok(sess) = self.db.get_session(session_id) else {
            return;
        };
        let tabs = sess
            .get("tabs")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let act = str_field(&sess, "active_tab_id", "");
        let cks = self.db.load_cookies_json(session_id).unwrap_or_default();
        let st = self
            .db
            .load_storage_json(session_id)
            .unwrap_or_else(|_| json!({}));

        tokio::spawn(async move {
            let _ = gw
                .remote_rpc(
                    "session.mirror_tabs",
                    json!({
                        "session_id": gw.remote_session,
                        "active_tab_id": act,
                        "tabs": tabs,
                        "preserve_worker_tabs": true,
                    }),
                    6.0,
                )
                .await;
            if !cks.is_empty() {
                let _ = gw
                    .remote_rpc(
                        "cookies.sync",
                        json!({
                            "session_id": gw.remote_session,
                            "direction": "push",
                            "cookies": cks,
                        }),
                        5.0,
                    )
                    .await;
            }
            if st.as_object().is_some_and(|m| !m.is_empty()) {
                let _ = gw
                    .remote_rpc(
                        "storage.sync",
                        json!({
                            "session_id": gw.remote_session,
                            "direction": "push",
                            "origins": st,
                        }),
                        5.0,
                    )
                    .await;
            }
        });
    }

    async fn persist_remotes_json(&self) {
        let mut map = serde_json::Map::new();
        for (slug, off) in self.offline_remotes.lock().await.iter() {
            map.insert(slug.clone(), off.clone());
        }
        let gws: Vec<(String, Arc<ManagedRemoteGateway>)> = self
            .remotes
            .lock()
            .await
            .iter()
            .map(|(k, v)| (k.clone(), Arc::clone(v)))
            .collect();
        for (slug, gw) in gws {
            map.insert(slug, gw.status_json().await);
        }
        let _ = write_atomic_0600(
            &self.runtime_dir.join("remotes.json"),
            &json!({ "remotes": Value::Object(map) }),
        );
    }

    fn saved_remotes_file(&self) -> PathBuf {
        self.db.store_dir().join("saved_remotes.json")
    }

    fn load_saved_remotes(&self) -> serde_json::Map<String, Value> {
        fs::read_to_string(self.saved_remotes_file())
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v.get("remotes").and_then(|r| r.as_object()).cloned())
            .unwrap_or_default()
    }

    fn upsert_saved_remote(
        &self,
        slug: &str,
        host: &str,
        ssh_port: Option<u16>,
        egress_mode: &str,
        transport: &str,
    ) {
        let mut map = self.load_saved_remotes();
        map.insert(
            slug.to_string(),
            json!({
                "slug": slug,
                "host": host,
                "ssh_port": ssh_port,
                "egress_mode": egress_mode,
                "transport": transport,
                "updated_at": now_sec(),
            }),
        );
        let _ = write_atomic_0600(
            &self.saved_remotes_file(),
            &json!({ "remotes": Value::Object(map) }),
        );
    }

    fn remove_saved_remote(&self, host_or_slug: &str, removed_slugs: &[String]) {
        let mut map = self.load_saved_remotes();
        let before = map.len();
        map.retain(|k, v| {
            !removed_slugs.contains(k)
                && k != host_or_slug
                && !str_field(v, "host", "").eq_ignore_ascii_case(host_or_slug)
        });
        if map.len() != before {
            let _ = write_atomic_0600(
                &self.saved_remotes_file(),
                &json!({ "remotes": Value::Object(map) }),
            );
        }
    }

    fn clear_saved_remotes(&self) {
        let _ = write_atomic_0600(&self.saved_remotes_file(), &json!({ "remotes": {} }));
    }

    async fn restore_saved_remotes_on_boot(self: &Arc<Self>) {
        let saved: Vec<Value> = self.load_saved_remotes().into_values().collect();
        if saved.is_empty() {
            return;
        }
        let mut tasks = Vec::with_capacity(saved.len());
        for entry in saved {
            let host = str_field(&entry, "host", "");
            if host.is_empty() {
                continue;
            }
            let d = Arc::clone(self);
            let egress = str_field(&entry, "egress_mode", "split");
            let tpref = str_field(&entry, "transport", "auto");
            let port = entry.get("ssh_port").cloned().unwrap_or(Value::Null);
            tasks.push(tokio::spawn(async move {
                let _ = d
                    .handle_remote_connect(&json!({
                        "host": host,
                        "ssh_port": port,
                        "egress_mode": egress,
                        "transport": tpref,
                        "allow_offline": true,
                        "persist": false,
                    }))
                    .await;
            }));
        }
        for t in tasks {
            let _ = t.await;
        }
    }

    fn persist_routes_json(&self) {
        let rules = self.routes.list();
        if let Ok(val) = serde_json::to_value(&rules) {
            let _ = write_atomic_0600(&self.runtime_dir.join("routes.json"), &val);
        }
    }

    async fn live_gateways(&self) -> Vec<Arc<ManagedRemoteGateway>> {
        self.remotes.lock().await.values().cloned().collect()
    }

    async fn gateway_by_node_name(&self, node: &str) -> Option<Arc<ManagedRemoteGateway>> {
        let key = node.trim().to_ascii_lowercase();
        if key.is_empty()
            || key == "local"
            || key == "localhost"
            || key == local_hostname().to_ascii_lowercase()
        {
            return None;
        }
        let slug = sanitize_remote_slug(&key, None);
        let map = self.remotes.lock().await;
        if let Some(gw) = map.get(&slug) {
            return Some(Arc::clone(gw));
        }
        map.values()
            .find(|gw| {
                gw.host.eq_ignore_ascii_case(&key)
                    || gw.slug == key
                    || gw.slug.starts_with(&key)
            })
            .cloned()
    }

    fn stamp_pty_node(val: &mut Value, host: &str) {
        if let Some(arr) = val.get_mut("sessions").and_then(|v| v.as_array_mut()) {
            for item in arr {
                if let Some(obj) = item.as_object_mut() {
                    obj.insert("node".into(), json!(host));
                }
            }
        }
    }

    async fn collect_inbox_snapshot(&self) -> Value {
        let mut ptys = self.pty.list();
        for gw in self.live_gateways().await {
            if let Ok(mut rem) = gw
                .remote_rpc("pty.list", json!({ "local_only": true }), 2.0)
                .await
            {
                Self::stamp_pty_node(&mut rem, &gw.host);
                if let Some(arr) = rem.get("sessions").and_then(|v| v.as_array()) {
                    ptys.extend(arr.iter().cloned());
                }
            }
        }
        let web_tabs = self.db.list_tabs(None).unwrap_or_default();
        let watch_evs = self.watcher.list_events(None, 10).unwrap_or_default();
        self.inbox.aggregate(&ptys, &web_tabs, &watch_evs)
    }

    async fn handle_service_start(&self, p: &Value) -> Result<Value, RpcFail> {
        let node = {
            let s = str_field(p, "node", "local");
            if s.trim().is_empty() {
                "local".to_string()
            } else {
                s
            }
        };
        let cwd = {
            let s = str_field(p, "cwd", "~");
            if s.trim().is_empty() {
                "~".to_string()
            } else {
                s
            }
        };
        let req_port = i64_field(p, "port", 0).clamp(0, 65535) as u16;
        let explicit_cmd = str_field(p, "command", "").trim().to_string();
        let gw_opt = self.gateway_by_node_name(&node).await;

        // Snapshot currently listening ports before starting so we can spot the new HTTP port.
        let before_ports: HashSet<u16> = if let Some(ref gw) = gw_opt {
            gw.remote_rpc("mesh.telemetry", json!({ "local_only": true }), 3.0)
                .await
                .ok()
                .and_then(|t| t.get("node")?.get("dev_ports")?.as_array().cloned())
                .unwrap_or_default()
                .iter()
                .filter_map(|x| x.get("port")?.as_u64().map(|v| v as u16))
                .collect()
        } else {
            invalidate_http_probe_cache();
            scan_listening_dev_ports(&HashSet::new())
                .iter()
                .filter_map(|x| x.get("port")?.as_u64().map(|v| v as u16))
                .collect()
        };

        let chosen_port = if req_port > 0 {
            req_port
        } else {
            (8110..8195)
                .find(|cand| !before_ports.contains(cand))
                .unwrap_or(8110)
        };

        let final_cmd = if !explicit_cmd.is_empty() {
            explicit_cmd
        } else {
            format!(
                "if [ -f package.json ] && grep -q '\"dev\"' package.json; then npm run dev; \
                 elif [ -f index.html ] || [ -d . ]; then python3 -m http.server {chosen_port} --bind 127.0.0.1; fi"
            )
        };

        let pty_id = format!("svc-{}", gen_id("web"));
        let label = format!("svc:{chosen_port}");

        if let Some(ref gw) = gw_opt {
            gw.remote_rpc(
                "pty.open",
                json!({
                    "node": "local",
                    "pty_id": pty_id,
                    "label": label,
                    "command": final_cmd,
                    "cwd": cwd,
                    "rows": 28,
                    "cols": 100,
                    "is_agent": false,
                }),
                10.0,
            )
            .await
            .map_err(RpcFail::internal)?;
        } else {
            self.pty
                .open_or_attach(
                    Some(&pty_id),
                    Some(&label),
                    Some(&final_cmd),
                    Some(&cwd),
                    28,
                    100,
                    false,
                    None,
                )
                .map_err(RpcFail::internal)?;
        }

        // Poll up to ~3.0s for the newly started HTTP port to pass verification.
        let mut live_port: Option<u16> = None;
        for _ in 0..14 {
            tokio::time::sleep(Duration::from_millis(210)).await;
            if let Some(ref gw) = gw_opt {
                if let Ok(sc) = gw
                    .remote_rpc(
                        "pty.screen",
                        json!({ "pty_id": pty_id, "since_gen": 0, "scrollback_lines": 0 }),
                        2.5,
                    )
                    .await
                {
                    if let Some(dp) = sc
                        .get("detected_ports")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(|v| v.as_u64())
                    {
                        live_port = Some(dp as u16);
                        break;
                    }
                }
                if let Ok(tel) = gw
                    .remote_rpc("mesh.telemetry", json!({ "local_only": true }), 2.5)
                    .await
                {
                    if let Some(arr) = tel
                        .get("node")
                        .and_then(|n| n.get("dev_ports"))
                        .and_then(|v| v.as_array())
                    {
                        if let Some(found) = arr
                            .iter()
                            .filter_map(|x| x.get("port")?.as_u64().map(|v| v as u16))
                            .find(|pt| !before_ports.contains(pt) || *pt == chosen_port)
                        {
                            live_port = Some(found);
                            break;
                        }
                    }
                }
            } else {
                if let Ok(sc) = self.pty.screen(&pty_id, 0, 0) {
                    if let Some(dp) = sc
                        .get("detected_ports")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(|v| v.as_u64())
                    {
                        invalidate_http_probe_cache();
                        live_port = Some(dp as u16);
                        break;
                    }
                }
                invalidate_http_probe_cache();
                let cur_ports = scan_listening_dev_ports(&HashSet::new());
                if let Some(found) = cur_ports
                    .iter()
                    .filter_map(|x| x.get("port")?.as_u64().map(|v| v as u16))
                    .find(|pt| !before_ports.contains(pt) || *pt == chosen_port)
                {
                    live_port = Some(found);
                    break;
                }
            }
        }

        let eff_port = live_port.unwrap_or(chosen_port);
        let raw_url = format!("http://localhost:{eff_port}");
        let open_url = if let Some(ref gw) = gw_opt {
            gw.ensure_loopback_forward(&raw_url).await
        } else {
            raw_url
        };
        let eff_node = gw_opt
            .as_ref()
            .map(|g| g.host.clone())
            .unwrap_or_else(|| "local".to_string());
        let res = json!({
            "ok": true,
            "node": eff_node,
            "pty_id": pty_id,
            "label": label,
            "port": eff_port,
            "ready": live_port.is_some(),
            "url": open_url,
            "command": final_cmd,
        });
        self.publish_event("service.started", res.clone(), None)
            .await;
        Ok(res)
    }

    async fn handle_fleet_broadcast(&self, p: &Value) -> Result<Value, RpcFail> {
        let cmd = str_field(p, "command", "").trim().to_string();
        if cmd.is_empty() {
            return Err(RpcFail::usage("fleet.broadcast 缺少 command"));
        }
        let cwd = str_field(p, "cwd", "~");
        let t_sec = f64_field(p, "timeout_sec", 12.0).clamp(0.5, 60.0);
        let filter_nodes: HashSet<String> = p
            .get("nodes")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|x| x.as_str().map(|s| s.trim().to_ascii_lowercase()))
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default();

        let include_local = filter_nodes.is_empty()
            || filter_nodes.contains("local")
            || filter_nodes.contains(&local_hostname().to_ascii_lowercase());

        let t0 = std::time::Instant::now();
        let mut join_set = tokio::task::JoinSet::new();

        if include_local {
            let c_local = cmd.clone();
            let d_local = cwd.clone();
            join_set.spawn(async move {
                match run_local_exec_once(&c_local, &d_local, t_sec).await {
                    Ok(mut v) => {
                        v["node"] = json!("local");
                        v
                    }
                    Err(e) => json!({
                        "ok": false,
                        "node": "local",
                        "exit_code": -1,
                        "duration_ms": 0.0,
                        "stdout": "",
                        "stderr": e,
                    }),
                }
            });
        }

        for gw in self.live_gateways().await {
            if !filter_nodes.is_empty()
                && !filter_nodes.contains(&gw.host.to_ascii_lowercase())
                && !filter_nodes.contains(&gw.slug.to_ascii_lowercase())
            {
                continue;
            }
            let c_rem = cmd.clone();
            let d_rem = cwd.clone();
            let host_lbl = gw.host.clone();
            join_set.spawn(async move {
                match gw
                    .remote_rpc(
                        "exec.once",
                        json!({
                            "command": c_rem,
                            "cwd": d_rem,
                            "timeout_sec": t_sec,
                        }),
                        t_sec + 3.0,
                    )
                    .await
                {
                    Ok(mut v) => {
                        v["node"] = json!(host_lbl);
                        v
                    }
                    Err(e) => json!({
                        "ok": false,
                        "node": host_lbl,
                        "exit_code": -1,
                        "duration_ms": 0.0,
                        "stdout": "",
                        "stderr": e,
                    }),
                }
            });
        }

        let mut results = Vec::new();
        while let Some(joined) = join_set.join_next().await {
            if let Ok(item) = joined {
                results.push(item);
            }
        }
        results.sort_by(|a, b| {
            let na = str_field(a, "node", "");
            let nb = str_field(b, "node", "");
            (na != "local").cmp(&(nb != "local")).then_with(|| na.cmp(&nb))
        });
        let total_ms = (t0.elapsed().as_secs_f64() * 10000.0).round() / 10.0;
        let summary = json!({
            "ok": true,
            "command": cmd,
            "duration_ms": total_ms,
            "count": results.len(),
            "ran_at": now_sec(),
            "results": results,
        });
        *self.last_broadcast.lock().await = Some(summary.clone());
        self.publish_event("fleet.broadcast_done", summary.clone(), None)
            .await;
        Ok(summary)
    }

    async fn read_node_chunk(
        &self,
        gw_opt: Option<&Arc<ManagedRemoteGateway>>,
        path: &str,
        offset: u64,
        chunk_len: usize,
    ) -> Result<(Vec<u8>, u64, bool), String> {
        if let Some(gw) = gw_opt {
            let r = gw
                .remote_rpc(
                    "fs.read_chunk",
                    json!({
                        "path": path,
                        "offset": offset,
                        "length": chunk_len,
                    }),
                    20.0,
                )
                .await?;
            let raw = base64_decode(&str_field(&r, "data_b64", ""));
            let total = r
                .get("total")
                .and_then(|v| v.as_u64())
                .unwrap_or(offset + raw.len() as u64);
            let eof = bool_field(&r, "eof") || raw.is_empty();
            Ok((raw, total, eof))
        } else {
            let fpath = expand_tilde(path);
            let mut file =
                fs::File::open(&fpath).map_err(|e| format!("读取本地文件失败 ({path}): {e}"))?;
            let total = file.metadata().map(|m| m.len()).unwrap_or(0);
            file.seek(SeekFrom::Start(offset))
                .map_err(|e| e.to_string())?;
            let mut buf = vec![0u8; chunk_len];
            let n = file.read(&mut buf).map_err(|e| e.to_string())?;
            buf.truncate(n);
            let eof = offset + (n as u64) >= total || n == 0;
            Ok((buf, total, eof))
        }
    }

    async fn write_node_chunk(
        &self,
        gw_opt: Option<&Arc<ManagedRemoteGateway>>,
        path: &str,
        file_name: &str,
        offset: u64,
        data: &[u8],
        finalize: bool,
    ) -> Result<Value, String> {
        if let Some(gw) = gw_opt {
            gw.remote_rpc(
                "fs.write_chunk",
                json!({
                    "path": path,
                    "file_name": file_name,
                    "offset": offset,
                    "truncate": offset == 0,
                    "finalize": finalize,
                    "data_b64": base64_encode(data),
                }),
                25.0,
            )
            .await
        } else {
            let mut fpath = expand_tilde(path);
            if fpath.is_dir() {
                let safe_name = Path::new(file_name)
                    .file_name()
                    .map(|s| s.to_os_string())
                    .unwrap_or_else(|| "transfer.bin".into());
                fpath = fpath.join(safe_name);
            }
            if let Some(parent) = fpath.parent() {
                let _ = fs::create_dir_all(parent);
            }
            let mut opts = fs::OpenOptions::new();
            opts.create(true).write(true);
            if offset == 0 {
                opts.truncate(true);
            }
            let mut f = opts
                .open(&fpath)
                .map_err(|e| format!("写入本地目标失败 ({}): {e}", fpath.display()))?;
            f.seek(SeekFrom::Start(offset))
                .map_err(|e| e.to_string())?;
            f.write_all(data).map_err(|e| e.to_string())?;
            let _ = f.flush();
            let mut out = json!({
                "ok": true,
                "path": fpath.to_string_lossy(),
                "written": data.len(),
            });
            if finalize {
                if let Ok(meta) = fs::metadata(&fpath) {
                    out["size"] = json!(meta.len());
                    if meta.len() <= 64 * 1024 * 1024 {
                        if let Ok(all) = fs::read(&fpath) {
                            out["hash"] = json!(blake2b_hex(&all));
                        }
                    }
                }
            }
            Ok(out)
        }
    }

    async fn handle_fleet_transfer(&self, p: &Value) -> Result<Value, RpcFail> {
        let src_node = str_field(p, "src_node", "local");
        let dst_node = str_field(p, "dst_node", "local");
        let src_path = str_field(p, "src_path", "").trim().to_string();
        let mut dst_path = str_field(p, "dst_path", "").trim().to_string();
        if src_path.is_empty() {
            return Err(RpcFail::usage("fleet.transfer 缺少 src_path"));
        }
        let file_name = Path::new(&src_path)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("transfer.bin")
            .to_string();
        if dst_path.is_empty() {
            dst_path = format!("~/{file_name}");
        }

        let src_gw = if src_node == "local" || src_node.is_empty() {
            None
        } else {
            Some(
                self.gateway_by_node_name(&src_node)
                    .await
                    .ok_or_else(|| RpcFail::not_found(format!("源节点不在线: {src_node}")))?,
            )
        };
        let dst_gw = if dst_node == "local" || dst_node.is_empty() {
            None
        } else {
            Some(
                self.gateway_by_node_name(&dst_node)
                    .await
                    .ok_or_else(|| RpcFail::not_found(format!("目标节点不在线: {dst_node}")))?,
            )
        };

        let t0 = std::time::Instant::now();
        let chunk_sz = 262_144usize;
        let mut offset = 0u64;
        let mut resolved_dst = dst_path.clone();
        let mut hasher_bytes: Option<Vec<u8>> = Some(Vec::new());

        loop {
            let (chunk, total, eof) = self
                .read_node_chunk(src_gw.as_ref(), &src_path, offset, chunk_sz)
                .await
                .map_err(RpcFail::internal)?;
            if let Some(ref mut hb) = hasher_bytes {
                if total <= 64 * 1024 * 1024 && hb.len() + chunk.len() <= 64 * 1024 * 1024 {
                    hb.extend_from_slice(&chunk);
                } else {
                    hasher_bytes = None;
                }
            }
            let wres = self
                .write_node_chunk(
                    dst_gw.as_ref(),
                    &dst_path,
                    &file_name,
                    offset,
                    &chunk,
                    eof,
                )
                .await
                .map_err(RpcFail::internal)?;
            if let Some(rp) = wres.get("path").and_then(|v| v.as_str()) {
                if !rp.is_empty() {
                    resolved_dst = rp.to_string();
                }
            }
            offset += chunk.len() as u64;
            if eof {
                let src_hash = hasher_bytes.as_deref().map(blake2b_hex).unwrap_or_default();
                let dst_hash = str_field(&wres, "hash", "");
                if !src_hash.is_empty() && !dst_hash.is_empty() && src_hash != dst_hash {
                    return Err(RpcFail::internal(format!(
                        "跨机传输哈希校验不一致 ({src_hash} != {dst_hash})"
                    )));
                }
                let elapsed_sec = t0.elapsed().as_secs_f64().max(0.001);
                let mb_s = ((offset as f64 / (1024.0 * 1024.0)) / elapsed_sec * 10.0).round() / 10.0;
                let src_lbl = src_gw
                    .as_ref()
                    .map(|g| g.host.clone())
                    .unwrap_or_else(|| "local".to_string());
                let dst_lbl = dst_gw
                    .as_ref()
                    .map(|g| g.host.clone())
                    .unwrap_or_else(|| "local".to_string());
                let record = json!({
                    "ok": true,
                    "file_name": file_name,
                    "src_node": src_lbl,
                    "src_path": src_path,
                    "dst_node": dst_lbl,
                    "dst_path": resolved_dst,
                    "bytes": offset,
                    "hash": if !dst_hash.is_empty() { dst_hash } else { src_hash },
                    "duration_ms": (elapsed_sec * 10000.0).round() / 10.0,
                    "mb_per_sec": mb_s,
                    "finished_at": now_sec(),
                });
                {
                    let mut q = self.recent_transfers.lock().await;
                    if q.len() >= 16 {
                        q.pop_back();
                    }
                    q.push_front(record.clone());
                }
                self.publish_event("fleet.transferred", record.clone(), None)
                    .await;
                return Ok(record);
            }
        }
    }
}

async fn run_local_exec_once(cmd: &str, cwd: &str, timeout_sec: f64) -> Result<Value, String> {
    let trimmed = cmd.trim();
    if trimmed.is_empty() {
        return Err("exec.once 缺少 command".into());
    }
    let work_dir = {
        let p = expand_tilde(if cwd.trim().is_empty() { "~" } else { cwd });
        if p.is_dir() {
            p
        } else {
            std::env::var("HOME")
                .map(PathBuf::from)
                .unwrap_or_else(|_| std::env::temp_dir())
        }
    };
    let shell = std::env::var("SHELL")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty() && (!cfg!(windows) || Path::new(s).is_file()))
        .unwrap_or_else(|| {
            if cfg!(windows) {
                std::env::var("COMSPEC")
                    .ok()
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| "cmd.exe".to_string())
            } else if Path::new("/bin/zsh").exists() {
                "/bin/zsh".to_string()
            } else {
                "/bin/bash".to_string()
            }
        });
    let t0 = std::time::Instant::now();
    let mut c = tokio::process::Command::new(&shell);
    #[cfg(windows)]
    {
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        c.creation_flags(CREATE_NO_WINDOW);
        let stem = Path::new(&shell)
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("cmd")
            .to_ascii_lowercase();
        if matches!(stem.as_str(), "powershell" | "pwsh") {
            c.args(["-NoProfile", "-Command", trimmed]);
        } else if matches!(stem.as_str(), "sh" | "bash" | "zsh" | "fish") {
            c.args(["-c", trimmed]);
        } else {
            c.arg("/S").arg("/C").raw_arg(format!("\"{trimmed}\""));
        }
    }
    #[cfg(not(windows))]
    {
        c.args(["-lc", trimmed]);
    }
    c.current_dir(&work_dir);
    c.kill_on_drop(true);
    match timeout(Duration::from_secs_f64(timeout_sec), c.output()).await {
        Ok(Ok(out)) => {
            let mut stdout_s = String::from_utf8_lossy(&out.stdout).to_string();
            let mut stderr_s = String::from_utf8_lossy(&out.stderr).to_string();
            if stdout_s.len() > 32768 {
                stdout_s.truncate(32768);
            }
            if stderr_s.len() > 16384 {
                stderr_s.truncate(16384);
            }
            Ok(json!({
                "ok": out.status.success(),
                "node": "local",
                "exit_code": out.status.code().unwrap_or(-1),
                "duration_ms": (t0.elapsed().as_secs_f64() * 10000.0).round() / 10.0,
                "stdout": stdout_s,
                "stderr": stderr_s,
            }))
        }
        Ok(Err(e)) => Err(format!("启动本地命令失败: {e}")),
        Err(_) => Ok(json!({
            "ok": false,
            "node": "local",
            "exit_code": -1,
            "duration_ms": (t0.elapsed().as_secs_f64() * 10000.0).round() / 10.0,
            "stdout": "",
            "stderr": format!("Command timed out after {timeout_sec}s"),
        })),
    }
}

fn extract_filename_from_disposition(disp: &str) -> Option<String> {
    for part in disp.split(';') {
        let trimmed = part.trim();
        if let Some(rest) = trimmed.strip_prefix("filename=") {
            let clean = rest.trim_matches(|c| c == '"' || c == '\'');
            let base = Path::new(clean).file_name()?.to_str()?;
            if !base.is_empty() {
                return Some(base.to_string());
            }
        }
    }
    None
}

fn unique_dest_path(dir: &Path, filename: &str) -> PathBuf {
    let base = Path::new(filename)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("download.bin");
    let first = dir.join(base);
    if !first.exists() {
        return first;
    }
    let stem = Path::new(base)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("download");
    let ext = Path::new(base)
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    for i in 1..1000 {
        let cand = if ext.is_empty() {
            dir.join(format!("{stem} ({i})"))
        } else {
            dir.join(format!("{stem} ({i}).{ext}"))
        };
        if !cand.exists() {
            return cand;
        }
    }
    first
}

fn base64_encode(data: &[u8]) -> String {
    const TBL: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((data.len() + 2) / 3) * 4);
    for chunk in data.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let v = (b0 << 16) | (b1 << 8) | b2;
        out.push(TBL[((v >> 18) & 63) as usize] as char);
        out.push(TBL[((v >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 {
            TBL[((v >> 6) & 63) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TBL[(v & 63) as usize] as char
        } else {
            '='
        });
    }
    out
}

fn base64_decode(s: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity((s.len() * 3) / 4);
    let mut acc = 0u32;
    let mut bits = 0u8;
    for b in s.bytes() {
        let val = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => continue,
        };
        acc = (acc << 6) | (val as u32);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((acc >> bits) & 0xFF) as u8);
        }
    }
    out
}
