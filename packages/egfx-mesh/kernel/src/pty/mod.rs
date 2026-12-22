//! Persistent PTY Process Pool & AI Agent Supervisor (`pty`).
//!
//! Hosts long-running interactive shells, build pipelines, and CLI AI Agents
//! (`pi`, `codex`, `claude`) decoupled from any single Emacs client lifecycle.
//! Maintains an in-kernel `VtGrid` + `SemanticTap` per session so reconnecting
//! after laptop sleep or Emacs restart restores the exact terminal screen in
//! `< 5 ms` while automatically surfacing OAuth links, dev ports, and approval
//! gates onto the Mesh Bus.

pub mod semantic_tap;
pub mod vt_grid;
pub mod vt_parser;

use crate::fabric::remote_gateway::expand_tilde;
use crate::pty::semantic_tap::{AgentAttention, TapFindings};
use crate::pty::vt_grid::VtGrid;
use crate::vault::{gen_id, now_sec};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;
use tokio::sync::Notify;

pub type PtyEventCallback = Arc<dyn Fn(&str, Value) + Send + Sync>;

struct PtyWriter {
    #[cfg(unix)]
    master_file: std::fs::File,
    #[cfg(not(unix))]
    stdin_pipe: Option<std::process::ChildStdin>,
}

struct PtySessionInner {
    pub pty_id: String,
    pub label: String,
    pub command: String,
    pub initial_cwd: String,
    pub is_agent: bool,
    pub pid: u32,
    pub alive: bool,
    pub exit_code: Option<i32>,
    pub started_at: f64,
    pub last_active_at: f64,
    pub grid: VtGrid,
    pub attention: AgentAttention,
    pub oauth_url: Option<String>,
    pub oauth_callback_port: Option<u16>,
    pub detected_ports: Vec<u16>,
    #[cfg(unix)]
    master_fd: i32,
    writer: Option<PtyWriter>,
    child: Option<Child>,
    notify: Arc<Notify>,
}

#[cfg(target_os = "macos")]
fn detect_fg_process(master_fd: i32, fallback_cmd: &str) -> String {
    extern "C" {
        fn proc_name(pid: i32, buffer: *mut libc::c_void, buffersize: u32) -> i32;
    }
    if master_fd >= 0 {
        let pgrp = unsafe { libc::tcgetpgrp(master_fd) };
        if pgrp > 0 {
            let mut buf = [0u8; 256];
            let n = unsafe {
                proc_name(pgrp, buf.as_mut_ptr() as *mut libc::c_void, buf.len() as u32)
            };
            if n > 0 {
                let s = String::from_utf8_lossy(&buf[..(n as usize)]).trim().to_string();
                if !s.is_empty() {
                    return s.trim_start_matches('-').to_string();
                }
            }
        }
    }
    fallback_cmd
        .split_whitespace()
        .next()
        .and_then(|p| std::path::Path::new(p).file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("shell")
        .trim_start_matches('-')
        .to_string()
}

#[cfg(target_os = "linux")]
fn detect_fg_process(master_fd: i32, fallback_cmd: &str) -> String {
    if master_fd >= 0 {
        let pgrp = unsafe { libc::tcgetpgrp(master_fd) };
        if pgrp > 0 {
            if let Ok(comm) = std::fs::read_to_string(format!("/proc/{pgrp}/comm")) {
                let s = comm.trim();
                if !s.is_empty() {
                    return s.trim_start_matches('-').to_string();
                }
            }
        }
    }
    fallback_cmd
        .split_whitespace()
        .next()
        .and_then(|p| std::path::Path::new(p).file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("shell")
        .trim_start_matches('-')
        .to_string()
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn detect_fg_process(_master_fd: i32, fallback_cmd: &str) -> String {
    fallback_cmd
        .split_whitespace()
        .next()
        .and_then(|p| std::path::Path::new(p).file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("shell")
        .to_string()
}

impl PtySessionInner {
    fn summary_json(&self, host: &str) -> Value {
        let (rows, cols) = self.grid.dimensions();
        let eff_cwd = if self.grid.cwd().is_empty() {
            &self.initial_cwd
        } else {
            self.grid.cwd()
        };
        let fg_proc = {
            #[cfg(unix)]
            {
                if self.alive {
                    detect_fg_process(self.master_fd, &self.command)
                } else {
                    String::new()
                }
            }
            #[cfg(not(unix))]
            {
                detect_fg_process(-1, &self.command)
            }
        };
        json!({
            "pty_id": self.pty_id,
            "node": host,
            "label": self.label,
            "command": self.command,
            "fg_process": fg_proc,
            "cwd": eff_cwd,
            "title": self.grid.title(),
            "is_agent": self.is_agent,
            "pid": self.pid,
            "alive": self.alive,
            "exit_code": self.exit_code.or(self.grid.last_exit_code()),
            "rows": rows,
            "cols": cols,
            "alt_screen": self.grid.is_alt_screen(),
            "gen": self.grid.generation(),
            "started_at": self.started_at,
            "last_active_at": self.last_active_at,
            "attention": self.attention,
            "oauth_url": self.oauth_url,
            "oauth_callback_port": self.oauth_callback_port,
            "detected_ports": self.detected_ports,
        })
    }
}

pub struct PtySupervisor {
    host_name: String,
    sessions: Arc<StdMutex<HashMap<String, Arc<StdMutex<PtySessionInner>>>>>,
    event_cb: StdMutex<Option<PtyEventCallback>>,
}

impl PtySupervisor {
    pub fn new(host_name: String) -> Arc<Self> {
        Arc::new(Self {
            host_name,
            sessions: Arc::new(StdMutex::new(HashMap::new())),
            event_cb: StdMutex::new(None),
        })
    }

    pub fn set_event_callback(&self, cb: PtyEventCallback) {
        if let Ok(mut slot) = self.event_cb.lock() {
            *slot = Some(cb);
        }
    }

    fn emit(&self, topic: &str, data: Value) {
        let cb_opt = self.event_cb.lock().ok().and_then(|g| g.clone());
        if let Some(cb) = cb_opt {
            cb(topic, data);
        }
    }

    /// Open a new persistent PTY session (or re-attach an existing live `pty_id`!).
    #[allow(clippy::too_many_arguments)]
    pub fn open_or_attach(
        self: &Arc<Self>,
        requested_id: Option<&str>,
        label: Option<&str>,
        command: Option<&str>,
        cwd: Option<&str>,
        rows: usize,
        cols: usize,
        is_agent: bool,
        extra_env: Option<&HashMap<String, String>>,
    ) -> Result<Value, String> {
        let r = rows.clamp(4, 300);
        let c = cols.clamp(16, 600);

        // Re-attach existing live session if `requested_id` matches!
        if let Some(req_id) = requested_id.map(str::trim).filter(|s| !s.is_empty()) {
            let existing = self.sessions.lock().ok().and_then(|m| m.get(req_id).cloned());
            if let Some(sess_arc) = existing {
                let mut sess = sess_arc.lock().map_err(|_| "PTY lock poisoned")?;
                Self::refresh_child_status(&mut sess);
                if sess.alive {
                    Self::resize_inner(&mut sess, r, c);
                    let summary = sess.summary_json(&self.host_name);
                    let screen = sess.grid.snapshot(0, 1500);
                    return Ok(json!({
                        "ok": true,
                        "reattached": true,
                        "session": summary,
                        "screen": screen,
                    }));
                }
            }
        }

        let pty_id = requested_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| gen_id("pty"));

        let default_shell = std::env::var("SHELL")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty() && (!cfg!(windows) || std::path::Path::new(s).is_file()))
            .unwrap_or_else(|| {
                if cfg!(windows) {
                    std::env::var("COMSPEC")
                        .ok()
                        .filter(|s| !s.trim().is_empty())
                        .unwrap_or_else(|| "cmd.exe".to_string())
                } else if std::path::Path::new("/bin/zsh").exists() {
                    "/bin/zsh".to_string()
                } else {
                    "/bin/bash".to_string()
                }
            });

        let cmd_str = command
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| default_shell.clone());

        let work_dir = cwd
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(expand_tilde)
            .filter(|p| p.is_dir())
            .unwrap_or_else(|| {
                std::env::var("HOME")
                    .map(std::path::PathBuf::from)
                    .unwrap_or_else(|_| std::env::temp_dir())
            });
        let work_dir_str = work_dir.to_string_lossy().to_string();

        let lbl = label
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| {
                cmd_str
                    .split_whitespace()
                    .next()
                    .and_then(|p| std::path::Path::new(p).file_name())
                    .and_then(|s| s.to_str())
                    .unwrap_or("shell")
                    .to_string()
            });

        let (child, writer, reader_file, master_fd_val) =
            spawn_platform_pty(&cmd_str, &default_shell, &work_dir, r, c, &pty_id, extra_env)?;
        let pid = child.id();
        let now = now_sec();

        let sess_arc = Arc::new(StdMutex::new(PtySessionInner {
            pty_id: pty_id.clone(),
            label: lbl,
            command: cmd_str,
            initial_cwd: work_dir_str,
            is_agent,
            pid,
            alive: true,
            exit_code: None,
            started_at: now,
            last_active_at: now,
            grid: VtGrid::new(r, c),
            attention: if is_agent {
                AgentAttention {
                    state: "running".into(),
                    kind: String::new(),
                    summary: String::new(),
                    need_human: false,
                }
            } else {
                AgentAttention::default()
            },
            oauth_url: None,
            oauth_callback_port: None,
            detected_ports: Vec::new(),
            #[cfg(unix)]
            master_fd: master_fd_val,
            writer: Some(writer),
            child: Some(child),
            notify: Arc::new(Notify::new()),
        }));
        #[cfg(not(unix))]
        let _ = master_fd_val;

        self.sessions
            .lock()
            .map_err(|_| "PTY registry poisoned")?
            .insert(pty_id.clone(), sess_arc.clone());

        self.spawn_reader_thread(pty_id.clone(), sess_arc.clone(), reader_file);

        let (summary, screen) = {
            let sess = sess_arc.lock().map_err(|_| "PTY lock poisoned")?;
            (sess.summary_json(&self.host_name), sess.grid.snapshot(0, 1500))
        };
        self.emit("pty.opened", json!({ "session": summary }));

        Ok(json!({
            "ok": true,
            "reattached": false,
            "session": summary,
            "screen": screen,
        }))
    }

    fn spawn_reader_thread(
        self: &Arc<Self>,
        pty_id: String,
        sess_arc: Arc<StdMutex<PtySessionInner>>,
        mut reader: Box<dyn Read + Send>,
    ) {
        let sup = Arc::clone(self);
        std::thread::Builder::new()
            .name(format!("pty-rx-{pty_id}"))
            .spawn(move || {
                let mut buf = [0u8; 8192];
                loop {
                    match reader.read(&mut buf) {
                        Ok(0) => break,
                        Ok(n) => {
                            let mut pending_events: Vec<(&'static str, Value)> = Vec::new();
                            if let Ok(mut sess) = sess_arc.lock() {
                                sess.last_active_at = now_sec();
                                let osc_evs = sess.grid.feed_bytes(&buf[..n]);
                                let replies = sess.grid.take_pending_replies();
                                if !replies.is_empty() {
                                    if let Some(ref mut w) = sess.writer {
                                        for rep in replies {
                                            #[cfg(unix)]
                                            {
                                                let _ = w.master_file.write_all(&rep);
                                                let _ = w.master_file.flush();
                                            }
                                            #[cfg(not(unix))]
                                            if let Some(ref mut sin) = w.stdin_pipe {
                                                let _ = sin.write_all(&rep);
                                                let _ = sin.flush();
                                            }
                                        }
                                    }
                                }
                                if !sess.grid.is_sync_active() {
                                    sess.notify.notify_waiters();
                                }
                                let lines = sess.grid.visible_lines();
                                if let Some(findings) =
                                    TapFindings::analyze(&lines, &osc_evs, sess.is_agent)
                                {
                                    if findings.oauth_url.is_some()
                                        && findings.oauth_url != sess.oauth_url
                                    {
                                        sess.oauth_url = findings.oauth_url.clone();
                                        sess.oauth_callback_port = findings.oauth_callback_port;
                                        pending_events.push((
                                            "pty.oauth",
                                            json!({
                                                "pty_id": sess.pty_id,
                                                "node": sup.host_name,
                                                "url": sess.oauth_url,
                                                "callback_port": sess.oauth_callback_port,
                                            }),
                                        ));
                                    }
                                    for p in findings.detected_ports {
                                        if !sess.detected_ports.contains(&p) {
                                            sess.detected_ports.push(p);
                                            pending_events.push((
                                                "pty.port",
                                                json!({
                                                    "pty_id": sess.pty_id,
                                                    "node": sup.host_name,
                                                    "port": p,
                                                    "url": format!("http://localhost:{p}"),
                                                }),
                                            ));
                                        }
                                    }
                                    if findings.attention != sess.attention {
                                        sess.attention = findings.attention;
                                        let sum = sess.summary_json(&sup.host_name);
                                        pending_events
                                            .push(("pty.attention", json!({ "session": sum })));
                                    }
                                }
                            }
                            for (topic, payload) in pending_events {
                                sup.emit(topic, payload);
                            }
                        }
                        Err(e) => {
                            if e.kind() == std::io::ErrorKind::Interrupted {
                                continue;
                            }
                            break;
                        }
                    }
                }

                let exit_summary = if let Ok(mut sess) = sess_arc.lock() {
                    Self::refresh_child_status(&mut sess);
                    sess.alive = false;
                    sess.writer = None;
                    sess.notify.notify_waiters();
                    sess.attention = AgentAttention {
                        state: "exited".into(),
                        kind: String::new(),
                        summary: String::new(),
                        need_human: false,
                    };
                    Some(sess.summary_json(&sup.host_name))
                } else {
                    None
                };
                if let Some(sum) = exit_summary {
                    sup.emit("pty.exited", json!({ "session": sum }));
                }
            })
            .ok();
    }

    pub fn write_input(&self, pty_id: &str, data: &[u8]) -> Result<Value, String> {
        let sess_arc = self
            .sessions
            .lock()
            .ok()
            .and_then(|m| m.get(pty_id).cloned())
            .ok_or_else(|| format!("未找到 PTY 会话: {pty_id}"))?;
        let mut cleared_attention = None;
        {
            let mut sess = sess_arc.lock().map_err(|_| "PTY lock poisoned")?;
            let Some(ref mut w) = sess.writer else {
                return Err(format!("PTY 会话 {pty_id} 已退出"));
            };
            #[cfg(unix)]
            {
                w.master_file
                    .write_all(data)
                    .map_err(|e| format!("PTY 写入失败: {e}"))?;
                let _ = w.master_file.flush();
            }
            #[cfg(not(unix))]
            if let Some(ref mut sin) = w.stdin_pipe {
                let mut norm = Vec::with_capacity(data.len() + 2);
                for (i, &b) in data.iter().enumerate() {
                    if b == b'\r' && data.get(i + 1) != Some(&b'\n') {
                        norm.push(b'\n');
                    } else {
                        norm.push(b);
                    }
                }
                sin.write_all(&norm)
                    .map_err(|e| format!("PTY 写入失败: {e}"))?;
                let _ = sin.flush();
            }
            sess.last_active_at = now_sec();
            if sess.attention.need_human && (data.contains(&b'\r') || data.contains(&b'\n')) {
                sess.attention = AgentAttention {
                    state: if sess.is_agent {
                        "running".into()
                    } else {
                        "idle".into()
                    },
                    kind: String::new(),
                    summary: String::new(),
                    need_human: false,
                };
                sess.oauth_url = None;
                cleared_attention = Some(sess.summary_json(&self.host_name));
            }
        }
        if let Some(sum) = cleared_attention {
            self.emit("pty.attention", json!({ "session": sum }));
        }
        Ok(json!({ "ok": true, "written": data.len() }))
    }

    pub fn resize(&self, pty_id: &str, rows: usize, cols: usize) -> Result<Value, String> {
        let sess_arc = self
            .sessions
            .lock()
            .ok()
            .and_then(|m| m.get(pty_id).cloned())
            .ok_or_else(|| format!("未找到 PTY 会话: {pty_id}"))?;
        let mut sess = sess_arc.lock().map_err(|_| "PTY lock poisoned")?;
        Self::resize_inner(&mut sess, rows.clamp(4, 300), cols.clamp(16, 600));
        sess.notify.notify_waiters();
        Ok(json!({
            "ok": true,
            "rows": rows,
            "cols": cols,
            "gen": sess.grid.generation(),
        }))
    }

    pub fn screen(&self, pty_id: &str, since_gen: u64, scrollback_limit: usize) -> Result<Value, String> {
        self.screen_delta(pty_id, since_gen, scrollback_limit, None)
    }

    pub async fn frame_b64(
        &self,
        pty_id: &str,
        since_gen: u64,
        since_sb_seq: u64,
        wait_ms: u64,
    ) -> Result<Value, String> {
        let sess_arc = self
            .sessions
            .lock()
            .ok()
            .and_then(|m| m.get(pty_id).cloned())
            .ok_or_else(|| format!("未找到 PTY 会话: {pty_id}"))?;

        let notify = {
            let s = sess_arc.lock().map_err(|_| "PTY lock poisoned")?;
            Arc::clone(&s.notify)
        };

        if since_gen > 0 && wait_ms > 0 {
            let fut = notify.notified();
            let (should_wait, in_sync) = {
                let mut s = sess_arc.lock().map_err(|_| "PTY lock poisoned")?;
                Self::refresh_child_status(&mut s);
                let sync_on = s.grid.is_sync_active();
                let pub_gen = s.grid.published_generation();
                let wait = s.alive
                    && (sync_on
                        || (pub_gen <= since_gen
                            && s.grid.scrollback_sequence() <= since_sb_seq));
                (wait, sync_on)
            };
            if should_wait {
                let cap_ms = if in_sync { wait_ms.min(200) } else { wait_ms.min(1000) };
                let _ = tokio::time::timeout(Duration::from_millis(cap_ms), fut).await;
                // Coalesce sub-millisecond output bursts into crisp ~120-240 Hz frames
                if !in_sync {
                    tokio::time::sleep(Duration::from_millis(3)).await;
                }
            }
        }

        let mut sess = sess_arc.lock().map_err(|_| "PTY lock poisoned")?;
        Self::refresh_child_status(&mut sess);
        let (gen_v, sb_seq, frame_opt) = sess.grid.pack_frame_b64(since_gen, since_sb_seq);
        let eff_cwd = if sess.grid.cwd().is_empty() {
            sess.initial_cwd.clone()
        } else {
            sess.grid.cwd().to_string()
        };
        Ok(json!({
            "ok": true,
            "pty_id": sess.pty_id,
            "node": self.host_name,
            "alive": sess.alive,
            "gen": gen_v,
            "sb_seq": sb_seq,
            "cwd": eff_cwd,
            "title": sess.grid.title(),
            "frame_b64": frame_opt.unwrap_or_default(),
        }))
    }

    pub fn screen_delta(
        &self,
        pty_id: &str,
        since_gen: u64,
        scrollback_limit: usize,
        since_scrollback_seq: Option<u64>,
    ) -> Result<Value, String> {
        let sess_arc = self
            .sessions
            .lock()
            .ok()
            .and_then(|m| m.get(pty_id).cloned())
            .ok_or_else(|| format!("未找到 PTY 会话: {pty_id}"))?;
        let mut sess = sess_arc.lock().map_err(|_| "PTY lock poisoned")?;
        Self::refresh_child_status(&mut sess);
        let snap = sess
            .grid
            .snapshot_delta(since_gen, scrollback_limit, since_scrollback_seq);
        Ok(json!({
            "ok": true,
            "pty_id": sess.pty_id,
            "node": self.host_name,
            "alive": sess.alive,
            "exit_code": sess.exit_code.or(sess.grid.last_exit_code()),
            "attention": sess.attention,
            "oauth_url": sess.oauth_url,
            "detected_ports": sess.detected_ports,
            "screen": snap,
        }))
    }

    pub fn list(&self) -> Vec<Value> {
        let arcs: Vec<Arc<StdMutex<PtySessionInner>>> = self
            .sessions
            .lock()
            .map(|m| m.values().cloned().collect())
            .unwrap_or_default();
        let mut out = Vec::with_capacity(arcs.len());
        for arc in arcs {
            if let Ok(mut s) = arc.lock() {
                Self::refresh_child_status(&mut s);
                out.push(s.summary_json(&self.host_name));
            }
        }
        out.sort_by(|a, b| {
            let ta = a.get("started_at").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let tb = b.get("started_at").and_then(|v| v.as_f64()).unwrap_or(0.0);
            ta.partial_cmp(&tb).unwrap_or(std::cmp::Ordering::Equal)
        });
        out
    }

    pub fn clear_attention(&self, pty_id: &str) -> bool {
        let Some(arc) = self.sessions.lock().ok().and_then(|m| m.get(pty_id).cloned()) else {
            return false;
        };
        let sum_opt = if let Ok(mut s) = arc.lock() {
            s.attention.need_human = false;
            s.attention.state = if s.alive && s.is_agent {
                "running".into()
            } else {
                "idle".into()
            };
            s.attention.kind.clear();
            s.attention.summary.clear();
            s.oauth_url = None;
            Some(s.summary_json(&self.host_name))
        } else {
            None
        };
        if let Some(sum) = sum_opt {
            self.emit("pty.attention", json!({ "session": sum }));
            true
        } else {
            false
        }
    }

    pub fn kill(&self, pty_id: &str, remove: bool) -> Result<Value, String> {
        let sess_arc = if remove {
            self.sessions.lock().ok().and_then(|mut m| m.remove(pty_id))
        } else {
            self.sessions.lock().ok().and_then(|m| m.get(pty_id).cloned())
        }
        .ok_or_else(|| format!("未找到 PTY 会话: {pty_id}"))?;

        if let Ok(mut sess) = sess_arc.lock() {
            sess.writer = None;
            #[cfg(unix)]
            if sess.pid > 0 && sess.alive {
                unsafe {
                    let _ = libc::kill(-(sess.pid as i32), libc::SIGTERM);
                }
            }
            if let Some(ref mut ch) = sess.child {
                let _ = ch.kill();
                if let Ok(st) = ch.wait() {
                    sess.exit_code = st.code();
                }
            }
            sess.alive = false;
        }
        Ok(json!({ "ok": true, "pty_id": pty_id, "removed": remove }))
    }

    fn refresh_child_status(sess: &mut PtySessionInner) {
        if let Some(ref mut ch) = sess.child {
            if let Ok(Some(st)) = ch.try_wait() {
                sess.alive = false;
                sess.exit_code = st.code();
            }
        }
    }

    fn resize_inner(sess: &mut PtySessionInner, rows: usize, cols: usize) {
        sess.grid.resize(rows, cols);
        #[cfg(unix)]
        if sess.master_fd >= 0 && sess.alive {
            let ws = libc::winsize {
                ws_row: rows as u16,
                ws_col: cols as u16,
                ws_xpixel: 0,
                ws_ypixel: 0,
            };
            unsafe {
                let _ = libc::ioctl(sess.master_fd, libc::TIOCSWINSZ as _, &ws);
            }
        }
    }
}

#[cfg(unix)]
fn spawn_platform_pty(
    cmd_str: &str,
    default_shell: &str,
    work_dir: &std::path::Path,
    rows: usize,
    cols: usize,
    pty_id: &str,
    extra_env: Option<&HashMap<String, String>>,
) -> Result<(Child, PtyWriter, Box<dyn Read + Send>, i32), String> {
    use std::os::unix::io::FromRawFd;
    use std::os::unix::process::CommandExt;

    let mut master_fd: libc::c_int = -1;
    let mut slave_fd: libc::c_int = -1;
    let mut ws = libc::winsize {
        ws_row: rows as u16,
        ws_col: cols as u16,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    let ws_ptr = &mut ws as *mut libc::winsize;
    let rc = unsafe {
        libc::openpty(
            &mut master_fd,
            &mut slave_fd,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            ws_ptr as _,
        )
    };
    if rc != 0 || master_fd < 0 || slave_fd < 0 {
        return Err("openpty 分配伪终端失败".into());
    }

    // Ensure master_fd is not leaked into child across exec!
    unsafe {
        let flags = libc::fcntl(master_fd, libc::F_GETFD);
        if flags >= 0 {
            let _ = libc::fcntl(master_fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
        }
    }

    let slave_in = unsafe { libc::dup(slave_fd) };
    let slave_out = unsafe { libc::dup(slave_fd) };
    if slave_in < 0 || slave_out < 0 {
        unsafe {
            libc::close(master_fd);
            libc::close(slave_fd);
            if slave_in >= 0 {
                libc::close(slave_in);
            }
            if slave_out >= 0 {
                libc::close(slave_out);
            }
        }
        return Err("dup 伪终端句柄失败".into());
    }

    let mut cmd = if cmd_str == default_shell {
        let mut c = Command::new(default_shell);
        c.arg("-i");
        c
    } else {
        let mut c = Command::new(default_shell);
        c.arg("-lc").arg(cmd_str);
        c
    };

    cmd.current_dir(work_dir)
        .env("TERM", "xterm-256color")
        .env("COLORTERM", "truecolor")
        .env("EGFX_MESH_PTY_ID", pty_id)
        .stdin(unsafe { Stdio::from_raw_fd(slave_in) })
        .stdout(unsafe { Stdio::from_raw_fd(slave_out) })
        .stderr(unsafe { Stdio::from_raw_fd(slave_fd) });

    if let Some(envs) = extra_env {
        for (k, v) in envs {
            cmd.env(k, v);
        }
    }

    unsafe {
        cmd.pre_exec(|| {
            if libc::setsid() < 0 {
                return Err(std::io::Error::last_os_error());
            }
            let _ = libc::ioctl(0, libc::TIOCSCTTY as _, 0);
            Ok(())
        });
    }

    let child = match cmd.spawn() {
        Ok(ch) => ch,
        Err(e) => {
            unsafe {
                libc::close(master_fd);
            }
            return Err(format!("启动 PTY 进程失败: {e}"));
        }
    };

    let reader_fd = unsafe { libc::dup(master_fd) };
    if reader_fd < 0 {
        unsafe {
            libc::close(master_fd);
        }
        return Err("复制 PTY 读取句柄失败".into());
    }
    unsafe {
        let flags = libc::fcntl(reader_fd, libc::F_GETFD);
        if flags >= 0 {
            let _ = libc::fcntl(reader_fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
        }
    }

    let writer_file = unsafe { std::fs::File::from_raw_fd(master_fd) };
    let reader_file = unsafe { std::fs::File::from_raw_fd(reader_fd) };

    Ok((
        child,
        PtyWriter {
            master_file: writer_file,
        },
        Box::new(reader_file),
        master_fd,
    ))
}

#[cfg(not(unix))]
fn spawn_platform_pty(
    cmd_str: &str,
    default_shell: &str,
    work_dir: &std::path::Path,
    _rows: usize,
    _cols: usize,
    pty_id: &str,
    extra_env: Option<&HashMap<String, String>>,
) -> Result<(Child, PtyWriter, Box<dyn Read + Send>, i32), String> {
    let mut cmd = Command::new(default_shell);
    if cmd_str != default_shell {
        let stem = std::path::Path::new(default_shell)
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("cmd")
            .to_ascii_lowercase();
        if matches!(stem.as_str(), "powershell" | "pwsh") {
            cmd.arg("-NoProfile").arg("-Command").arg(cmd_str);
        } else if matches!(stem.as_str(), "sh" | "bash" | "zsh" | "fish") {
            cmd.arg("-c").arg(cmd_str);
        } else {
            #[cfg(windows)]
            {
                use std::os::windows::process::CommandExt;
                cmd.arg("/S").arg("/C").raw_arg(format!("\"{cmd_str}\""));
            }
            #[cfg(not(windows))]
            {
                cmd.arg("/C").arg(cmd_str);
            }
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd.current_dir(work_dir)
        .env("TERM", "xterm-256color")
        .env("EGFX_MESH_PTY_ID", pty_id)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    if let Some(envs) = extra_env {
        for (k, v) in envs {
            cmd.env(k, v);
        }
    }
    let mut child = cmd.spawn().map_err(|e| format!("启动进程失败: {e}"))?;
    let sin = child.stdin.take();
    let sout = child.stdout.take().ok_or_else(|| "无法获取 stdout".to_string())?;
    Ok((
        child,
        PtyWriter { stdin_pipe: sin },
        Box::new(sout),
        -1,
    ))
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn test_persistent_pty_spawn_input_reattach_and_kill() {
        let sup = PtySupervisor::new("local".into());
        let res = sup
            .open_or_attach(
                Some("test_shell"),
                Some("dev"),
                Some("printf 'READY_MESH_PTY\\n'; cat"),
                None,
                24,
                80,
                false,
                None,
            )
            .expect("open pty");
        assert_eq!(res["reattached"].as_bool(), Some(false));

        // Wait briefly for initial output
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        let mut saw_ready = false;
        while std::time::Instant::now() < deadline {
            let sc = sup.screen("test_shell", 0, 20).unwrap();
            let rows = sc["screen"]["dirty_rows"].as_array().unwrap();
            if rows
                .iter()
                .any(|r| r["t"].as_str().unwrap_or("").contains("READY_MESH_PTY"))
            {
                saw_ready = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        assert!(saw_ready, "PTY must capture live stdout into VtGrid");

        // Send interactive input and verify echo/cat
        sup.write_input("test_shell", b"HELLO_ROUNDTRIP\n").unwrap();
        let deadline2 = std::time::Instant::now() + std::time::Duration::from_secs(3);
        let mut saw_echo = false;
        while std::time::Instant::now() < deadline2 {
            let sc = sup.screen("test_shell", 0, 20).unwrap();
            let rows = sc["screen"]["dirty_rows"].as_array().unwrap();
            if rows
                .iter()
                .any(|r| r["t"].as_str().unwrap_or("").contains("HELLO_ROUNDTRIP"))
            {
                saw_echo = true;
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(25));
        }
        assert!(saw_echo, "PTY must roundtrip interactive stdin -> VtGrid");

        // Reattach returns `reattached: true` without losing screen state
        let re = sup
            .open_or_attach(Some("test_shell"), None, None, None, 30, 100, false, None)
            .unwrap();
        assert_eq!(re["reattached"].as_bool(), Some(true));
        assert_eq!(re["session"]["rows"].as_u64(), Some(30));

        sup.kill("test_shell", true).unwrap();
        assert!(sup.list().is_empty());
    }
}
