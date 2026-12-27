//! Compiled Rust L4 Unix CLI (`egfx-browserd ctl` / `egfx-browser-ctl`),
//! exposing all session, live-DOM, remote gateway, `L1` WebProcess (`ps`/`bg`/`fg`/`suspend`),
//! `L3` Temporal Web Memory (`memory`), Semantic Watcher (`watch`), and `WebSyscall` (`syscall`) commands.

use crate::fabric::remote_gateway::expand_tilde;
use crate::service::protocol::{
    broker_is_stale, has_local_desktop_gui, read_broker_info, resolve_app_root,
    resolve_default_store_dir, resolve_runtime_dir, RpcFail,
};
use crate::vault::{bool_field, gen_id, i64_field, local_hostname, pid_alive, str_field};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
#[cfg(unix)]
use std::process::Command;
use std::time::{Duration, Instant};

pub const HELP_TEXT: &str = "\
egfx-mesh / egfx-browser-ctl — Emacs 跨机全栈节点内核 CLI (Rust Mesh Kernel)

用法:
  egfx-mesh <命令> [参数...] [--json] [--dry-run] [--session <S>] [--client <C>] [--tab <T>]

跨机网格、持久化终端与零阻塞文件 (Mesh Fabric, PTY & VFS):
  nodes / telemetry                    查看本机与全部在线远端节点的实时算力、延迟、端口与任务全景
  pty <open|list|input|screen|kill>    管理跨重启不断线的持久化终端与 CLI AI Agent (--node <HOST> --agent)
  fs <read|write|ls|git> ...           反 TRAMP 零阻塞远端/本地文件原子读写与目录快照 (--node <HOST>)
  rg <QUERY> [DIR] [--node <HOST>]     跨节点极速代码搜索 (ripgrep + Rust 并行回退)
  route <list|add|remove> ...          管理多节点按域名/CIDR/端口自动分流规则 (10.0.0.0/8 -> windows)
  show [<FILE|URL|->] [--node <HOST>]  将命令行文件、网址或标准输入 HTML/SVG/JSON 直投到 120 FPS 图形区
  eye [<URL>] [--live] [--clear]       读取真实浏览器的 JS 报错栈、失败请求与布局溢出供 Coding Agent 自检
  inbox [list|approve|reject|continue|resolve|dismiss] [ID]
                                       统一查看并单键放行多机阻塞的 AI Agent 与待扫码/登录网页

网页进程与会话调度:
  check                                自检：Rust 内核状态、在线客户端、Remote Control 与常驻进程数
  ps                                   列出网页进程表 (CLIENT_NATIVE / SERVER_LIVE / BLOCKED_INPUT / SUSPENDED)
  bg [<TAB>] [--transient]             将标签托管到服务端无头宿主 24/7 常驻运行 (合盖不断、自动续期凭证)
  fg [<TAB>]                           将服务端常驻或待人工确认标签刷写最新凭证并接回本机 120 FPS 视图
  suspend [<TAB>]                      刷写最新凭证与检查点后将后台进程休眠为 0 MB 存档态
  sessions                             列出全部会话
  session <switch|create|fork|delete> <NAME> [DST]
  tabs                                 列出会话内全部标签
  open <URL|FILE>... [--bg] [--pin] [--profile <P>] [--headless]
  close [<TAB>]                        关闭指定或当前活跃标签

网页标准 I/O、记忆库、盯盘与系统调用 (L2 & L3 Compute):
  memory <search|recent|show|diff|ingest> [ARG] [--limit <N>]
                                       服务端 FTS5 全正文时间旅行搜索、离线快照读取与前后版本块级差分
  watch <add|list|check|events|remove> ...
                                       双周期自学习抗噪语义 DOM 守望者 (--selector / --key / --lt / --gt / --contains)
  syscall <start|stop|list|show|run|remove> [NAME] [--arg k=v]... [--force-browser]
                                       将网页点击查询一键编译成 Unix CLI / JSON 接口 (极速 HTTP + 真页面签名兜底)

加密密码库与跨设备无锁同步 (L0 Vault & Sync):
  vault <status|list|match|save|delete|generate|totp|import-csv|export-key|lock|unlock> ...
                                       AEAD 加密密码库、防钓鱼域名匹配、强密码生成、TOTP 动态码与 CSV 迁移
  sync <status|setup|join|now|send-tab|pause|resume> ...
                                       无中心服务器 256-bit Sync Key 跨设备加密同步 (folder/git/webdav/s3/mesh)

远程与活页控制:
  remote [<HOST>|connect|status|ports|egress|sync|disconnect] [--egress split|full] [--transport auto|p2p|ssh]
  extract [<TAB>] [--format md|org|text|reader]
  eval <JS> [<TAB>]
  nav <goto|back|forward|reload|mute|unmute|zoom> [ARG]
  cookies [<TAB>] [--export] [--format storage-state|json|netscape] [--domain <DOM|all>] [--out <FILE>]
  shot <OUT.png> [--full-page]
  pdf <OUT.pdf>
  status <list|set|resolve> ...
  events [--since <SEQ>] [--wait-resolved <TAB>]
  stop                                 停止后台 egfx-browserd 内核守护进程
  help                                 显示本帮助";

enum RawTransport {
    #[cfg(unix)]
    Unix(std::os::unix::net::UnixStream),
    Tcp(TcpStream),
}

impl RawTransport {
    fn connect(info: &Value, timeout_sec: f64) -> Result<Self, String> {
        let transport = str_field(info, "transport", "unix");
        let addr = str_field(info, "address", "");
        let dur = Duration::from_secs_f64(timeout_sec.max(0.5));
        #[cfg(unix)]
        if transport != "tcp" {
            let s = std::os::unix::net::UnixStream::connect(&addr)
                .map_err(|e| format!("连接 Unix socket 失败 ({addr}): {e}"))?;
            let _ = s.set_read_timeout(Some(dur));
            let _ = s.set_write_timeout(Some(dur));
            return Ok(Self::Unix(s));
        }
        let sa: std::net::SocketAddr = addr
            .parse()
            .map_err(|e| format!("无效 TCP 地址 ({addr}): {e}"))?;
        let s = TcpStream::connect_timeout(&sa, dur)
            .map_err(|e| format!("连接 TCP broker 失败 ({addr}): {e}"))?;
        let _ = s.set_read_timeout(Some(dur));
        let _ = s.set_write_timeout(Some(dur));
        Ok(Self::Tcp(s))
    }

    fn write_frame(&mut self, val: &Value) -> Result<(), String> {
        let mut bytes = serde_json::to_vec(val).map_err(|e| e.to_string())?;
        bytes.push(b'\n');
        match self {
            #[cfg(unix)]
            Self::Unix(s) => {
                s.write_all(&bytes).map_err(|e| e.to_string())?;
                s.flush().map_err(|e| e.to_string())
            }
            Self::Tcp(s) => {
                s.write_all(&bytes).map_err(|e| e.to_string())?;
                s.flush().map_err(|e| e.to_string())
            }
        }
    }

    fn try_clone_reader(&self) -> Result<Box<dyn std::io::Read + Send>, String> {
        match self {
            #[cfg(unix)]
            Self::Unix(s) => Ok(Box::new(s.try_clone().map_err(|e| e.to_string())?)),
            Self::Tcp(s) => Ok(Box::new(s.try_clone().map_err(|e| e.to_string())?)),
        }
    }
}

#[cfg(windows)]
fn spawn_detached_windows_daemon(
    exe: &Path,
    runtime_dir: &Path,
    store_dir: &Path,
    app_root: &Path,
) -> Result<(), String> {
    use std::os::windows::ffi::OsStrExt;

    #[repr(C)]
    struct StartupInfoW {
        cb: u32,
        lp_reserved: *mut u16,
        lp_desktop: *mut u16,
        lp_title: *mut u16,
        dw_x: u32,
        dw_y: u32,
        dw_x_size: u32,
        dw_y_size: u32,
        dw_x_count_chars: u32,
        dw_y_count_chars: u32,
        dw_fill_attribute: u32,
        dw_flags: u32,
        w_show_window: u16,
        cb_reserved2: u16,
        lp_reserved2: *mut u8,
        h_std_input: isize,
        h_std_output: isize,
        h_std_error: isize,
    }

    #[repr(C)]
    struct ProcessInformation {
        h_process: isize,
        h_thread: isize,
        dw_process_id: u32,
        dw_thread_id: u32,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn CreateProcessW(
            lp_application_name: *const u16,
            lp_command_line: *mut u16,
            lp_process_attributes: *const core::ffi::c_void,
            lp_thread_attributes: *const core::ffi::c_void,
            b_inherit_handles: i32,
            dw_creation_flags: u32,
            lp_environment: *const core::ffi::c_void,
            lp_current_directory: *const u16,
            lp_startup_info: *const StartupInfoW,
            lp_process_information: *mut ProcessInformation,
        ) -> i32;
        fn CloseHandle(h_object: isize) -> i32;
    }

    fn quote_win_arg(s: &str) -> String {
        let mut out = String::from("\"");
        let mut bs = 0usize;
        for ch in s.chars() {
            if ch == '\\' {
                bs += 1;
            } else if ch == '"' {
                for _ in 0..(bs * 2 + 1) {
                    out.push('\\');
                }
                out.push('"');
                bs = 0;
            } else {
                for _ in 0..bs {
                    out.push('\\');
                }
                bs = 0;
                out.push(ch);
            }
        }
        for _ in 0..(bs * 2) {
            out.push('\\');
        }
        out.push('"');
        out
    }

    let cmdline = format!(
        "{} daemon --runtime-dir {} --store-dir {} --app-root {}",
        quote_win_arg(&exe.to_string_lossy()),
        quote_win_arg(&runtime_dir.to_string_lossy()),
        quote_win_arg(&store_dir.to_string_lossy()),
        quote_win_arg(&app_root.to_string_lossy()),
    );
    let mut wide: Vec<u16> = std::ffi::OsStr::new(&cmdline)
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    let mut si: StartupInfoW = unsafe { core::mem::zeroed() };
    si.cb = core::mem::size_of::<StartupInfoW>() as u32;
    let mut pi: ProcessInformation = unsafe { core::mem::zeroed() };
    const DETACHED_PROCESS: u32 = 0x0000_0008;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let ok = unsafe {
        CreateProcessW(
            core::ptr::null(),
            wide.as_mut_ptr(),
            core::ptr::null(),
            core::ptr::null(),
            0, // bInheritHandles = FALSE: never inherit caller capture pipes!
            DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW,
            core::ptr::null(),
            core::ptr::null(),
            &si,
            &mut pi,
        )
    };
    if ok == 0 {
        return Err(format!(
            "启动 egfx-browserd 守护进程失败: {}",
            std::io::Error::last_os_error()
        ));
    }
    unsafe {
        CloseHandle(pi.h_process);
        CloseHandle(pi.h_thread);
    }
    Ok(())
}

struct SyncCtlClient {
    app_root: PathBuf,
    runtime_dir: PathBuf,
    store_dir: PathBuf,
    timeout_sec: f64,
    session_id: String,
    req_id: i64,
    conn: Option<(RawTransport, BufReader<Box<dyn std::io::Read + Send>>, Value)>,
}

impl SyncCtlClient {
    fn new(runtime_dir: PathBuf, store_dir: PathBuf, timeout_sec: f64, session_id: String) -> Self {
        Self {
            app_root: resolve_app_root(),
            runtime_dir,
            store_dir,
            timeout_sec,
            session_id,
            req_id: 0,
            conn: None,
        }
    }

    fn stop_stale_daemon(&self, info: &Value) {
        let pid = i64_field(info, "pid", 0);
        if let Ok(mut tr) = RawTransport::connect(info, 1.0) {
            if let Ok(rd) = tr.try_clone_reader() {
                let mut br = BufReader::new(rd);
                let _ = tr.write_frame(&json!({
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "client.hello",
                    "params": {
                        "token": str_field(info, "token", ""),
                        "client_id": gen_id("upgrader"),
                        "label": "egfx-browser-upgrader",
                        "kind": "cli",
                        "pid": std::process::id(),
                        "session_id": self.session_id,
                        "store_dir": self.store_dir.to_string_lossy(),
                    }
                }));
                let mut l = String::new();
                let _ = br.read_line(&mut l);
                let _ = tr.write_frame(&json!({
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "server.shutdown",
                    "params": {},
                }));
                let _ = br.read_line(&mut l);
            }
        }
        if pid > 0 && pid != std::process::id() as i64 {
            let deadline = Instant::now() + Duration::from_millis(1500);
            while Instant::now() < deadline && pid_alive(pid) {
                std::thread::sleep(Duration::from_millis(40));
            }
        }
    }

    fn spawn_daemon(&self) -> Result<Value, String> {
        let exe = std::env::current_exe().map_err(|e| format!("无法解析当前二进制路径: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            use std::process::Stdio;
            let mut cmd = Command::new(&exe);
            cmd.args([
                "daemon",
                "--runtime-dir",
                &self.runtime_dir.to_string_lossy(),
                "--store-dir",
                &self.store_dir.to_string_lossy(),
                "--app-root",
                &self.app_root.to_string_lossy(),
            ])
            .env("EGFX_BROWSER_APP_ROOT", &self.app_root)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
            unsafe {
                cmd.pre_exec(|| {
                    libc::setsid();
                    Ok(())
                });
            }
            let _ = cmd
                .spawn()
                .map_err(|e| format!("启动 egfx-browserd 守护进程失败: {e}"))?;
        }
        #[cfg(windows)]
        {
            spawn_detached_windows_daemon(&exe, &self.runtime_dir, &self.store_dir, &self.app_root)?;
        }

        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if let Some(info) = read_broker_info(&self.runtime_dir) {
                if !broker_is_stale(&info, &self.app_root) {
                    return Ok(info);
                }
            }
            std::thread::sleep(Duration::from_millis(35));
        }
        read_broker_info(&self.runtime_dir)
            .ok_or_else(|| "等待 egfx-browserd 就绪超时".to_string())
    }

    fn ensure_connected(&mut self) -> Result<(), RpcFail> {
        if self.conn.is_some() {
            return Ok(());
        }
        let mut info_opt = read_broker_info(&self.runtime_dir);
        if let Some(ref info) = info_opt {
            if broker_is_stale(info, &self.app_root) {
                self.stop_stale_daemon(info);
                info_opt = None;
            }
        }
        let info = match info_opt {
            Some(i) => i,
            None => self.spawn_daemon().map_err(RpcFail::internal)?,
        };

        let tr = match RawTransport::connect(&info, self.timeout_sec) {
            Ok(t) => t,
            Err(_) => {
                let fresh = self.spawn_daemon().map_err(RpcFail::internal)?;
                RawTransport::connect(&fresh, self.timeout_sec).map_err(RpcFail::internal)?
            }
        };
        let reader = BufReader::new(tr.try_clone_reader().map_err(RpcFail::internal)?);
        self.conn = Some((tr, reader, info.clone()));

        let tok = str_field(&info, "token", "");
        let _ = self.call(
            "client.hello",
            json!({
                "token": tok,
                "client_id": gen_id("ctl"),
                "label": "egfx-browser-ctl",
                "kind": "cli",
                "pid": std::process::id(),
                "session_id": self.session_id,
                "store_dir": self.store_dir.to_string_lossy(),
            }),
        )?;
        Ok(())
    }

    fn call(&mut self, method: &str, params: Value) -> Result<Value, RpcFail> {
        if method != "client.hello" {
            self.ensure_connected()?;
        }
        self.req_id += 1;
        let my_id = self.req_id;
        let (tr, reader, _) = self
            .conn
            .as_mut()
            .ok_or_else(|| RpcFail::internal("未建立连接"))?;
        tr.write_frame(&json!({
            "jsonrpc": "2.0",
            "id": my_id,
            "method": method,
            "params": params,
        }))
        .map_err(RpcFail::internal)?;

        loop {
            let mut line = String::new();
            let n = reader
                .read_line(&mut line)
                .map_err(|e| RpcFail::timeout(format!("读取 RPC 响应失败: {e}")))?;
            if n == 0 {
                return Err(RpcFail::internal("broker 连接意外关闭"));
            }
            let Ok(v) = serde_json::from_str::<Value>(line.trim()) else {
                continue;
            };
            if v.get("id").and_then(|i| i.as_i64()) != Some(my_id) {
                continue;
            }
            if let Some(err) = v.get("error") {
                let code = i64_field(err, "code", -32603);
                let msg = str_field(err, "message", "RPC error");
                let data = err.get("data");
                let tag = data
                    .map(|d| str_field(d, "error", "external"))
                    .unwrap_or_else(|| "external".into());
                let mut fail = RpcFail::new(code, msg, &tag);
                if let Some(d) = data {
                    fail.need = d.get("need").and_then(|x| x.as_str()).map(String::from);
                    fail.hint = d.get("hint").and_then(|x| x.as_str()).map(String::from);
                }
                return Err(fail);
            }
            return Ok(v.get("result").cloned().unwrap_or(Value::Null));
        }
    }
}

pub fn run_ctl_cli(raw_args: &[String]) -> i32 {
    let mut json_out = false;
    let mut dry_run = false;
    let mut session_id = "default".to_string();
    let mut target_client = String::new();
    let mut target_tab = String::new();
    let mut timeout_sec = 20.0f64;
    let mut runtime_dir_opt: Option<String> = None;
    let mut store_dir_opt: Option<String> = None;
    let mut pos: Vec<String> = Vec::new();

    let mut i = 0usize;
    while i < raw_args.len() {
        let a = &raw_args[i];
        match a.as_str() {
            "--json" => json_out = true,
            "--dry-run" => dry_run = true,
            "--session" if i + 1 < raw_args.len() => {
                i += 1;
                session_id = raw_args[i].clone();
            }
            "--client" if i + 1 < raw_args.len() => {
                i += 1;
                target_client = raw_args[i].clone();
            }
            "--tab" if i + 1 < raw_args.len() => {
                i += 1;
                target_tab = raw_args[i].clone();
            }
            "--timeout" if i + 1 < raw_args.len() => {
                i += 1;
                timeout_sec = raw_args[i].parse().unwrap_or(20.0);
            }
            "--runtime-dir" if i + 1 < raw_args.len() => {
                i += 1;
                runtime_dir_opt = Some(raw_args[i].clone());
            }
            "--store-dir" if i + 1 < raw_args.len() => {
                i += 1;
                store_dir_opt = Some(raw_args[i].clone());
            }
            "--app-root" if i + 1 < raw_args.len() => {
                i += 1;
                std::env::set_var("EGFX_BROWSER_APP_ROOT", &raw_args[i]);
            }
            "-h" | "--help" if pos.is_empty() => {
                println!("{HELP_TEXT}");
                return 0;
            }
            _ => pos.push(a.clone()),
        }
        i += 1;
    }

    let cmd = pos.first().map(|s| s.as_str()).unwrap_or("help");
    if matches!(cmd, "help" | "-h" | "--help") {
        if json_out {
            println!("{}", json!({"ok": true, "help": HELP_TEXT}));
        } else {
            println!("{HELP_TEXT}");
        }
        return 0;
    }

    let rdir = resolve_runtime_dir(runtime_dir_opt.as_deref());
    let sdir = resolve_default_store_dir(store_dir_opt.as_deref());

    if cmd == "stop" {
        if dry_run {
            return emit_ok(json_out, json!({"ok": true, "dry_run": true, "method": "server.shutdown"}));
        }
        if let Some(info) = read_broker_info(&rdir) {
            let cli = SyncCtlClient::new(rdir, sdir, 3.0, session_id);
            cli.stop_stale_daemon(&info);
            return emit_ok(json_out, json!({"ok": true, "stopped": true}));
        }
        return emit_ok(json_out, json!({"ok": true, "stopped": false, "status": "not-running"}));
    }

    if dry_run {
        return emit_ok(
            json_out,
            json!({
                "ok": true,
                "dry_run": true,
                "command": cmd,
                "args": &pos[1..],
                "session_id": session_id,
            }),
        );
    }

    let mut client = SyncCtlClient::new(rdir.clone(), sdir.clone(), timeout_sec, session_id.clone());

    let result: Result<Value, RpcFail> = (|| {
        match cmd {
            "check" => client.call("server.status", json!({})),

            "sessions" => {
                let res = client.call("session.list", json!({}))?;
                let count = res
                    .get("sessions")
                    .and_then(|s| s.as_array())
                    .map(|a| a.len())
                    .unwrap_or(0);
                Ok(json!({ "ok": true, "count": count, "sessions": res["sessions"] }))
            }

            "session" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("");
                match sub {
                    "create" | "switch" => {
                        let name = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("缺少会话名"))?;
                        let res = client.call(
                            "session.create",
                            json!({ "session_id": name, "label": name }),
                        )?;
                        Ok(with_ok(res))
                    }
                    "fork" => {
                        let src = pos.get(2).map(|s| s.as_str()).unwrap_or(&session_id);
                        let dst = pos
                            .get(3)
                            .cloned()
                            .unwrap_or_else(|| format!("{src}-fork"));
                        let res = client.call(
                            "session.fork",
                            json!({ "source_session_id": src, "new_session_id": dst, "new_label": dst }),
                        )?;
                        let tc = res
                            .get("tabs")
                            .and_then(|t| t.as_array())
                            .map(|a| a.len())
                            .unwrap_or(0);
                        let mut out = with_ok(res);
                        if let Some(obj) = out.as_object_mut() {
                            obj.insert("tab_count".into(), json!(tc));
                        }
                        Ok(out)
                    }
                    "delete" => {
                        let name = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("缺少要删除的会话名"))?;
                        let res =
                            client.call("session.delete", json!({ "session_id": name }))?;
                        Ok(with_ok(res))
                    }
                    _ => Err(RpcFail::usage("用法: session <switch|create|fork|delete> <NAME> [DST]")),
                }
            }

            "tabs" => {
                let res = client.call("tab.list", json!({ "session_id": session_id }))?;
                let arr = res
                    .get("tabs")
                    .and_then(|t| t.as_array())
                    .cloned()
                    .unwrap_or_default();
                Ok(json!({
                    "ok": true,
                    "session_id": session_id,
                    "count": arr.len(),
                    "tabs": arr,
                }))
            }

            "open" => {
                let mut bg = false;
                let mut pin = false;
                let mut headless = false;
                let mut profile = "default".to_string();
                let mut urls = Vec::new();
                let mut idx = 1usize;
                while idx < pos.len() {
                    match pos[idx].as_str() {
                        "--bg" | "--background" => bg = true,
                        "--pin" => pin = true,
                        "--headless" => headless = true,
                        "--profile" if idx + 1 < pos.len() => {
                            idx += 1;
                            profile = pos[idx].clone();
                        }
                        u if !u.starts_with('-') => urls.push(u.to_string()),
                        _ => {}
                    }
                    idx += 1;
                }
                if urls.is_empty() {
                    return Err(RpcFail::usage("open 缺少 URL 或本地文件路径"));
                }
                let app_root = resolve_app_root();
                let serve_http = !has_local_desktop_gui(&app_root);
                let mut opened = Vec::new();
                for raw_u in urls {
                    let candidate_p = expand_tilde(&raw_u);
                    let (final_u, is_local) = if !raw_u.contains("://")
                        && !raw_u.starts_with("about:")
                        && candidate_p.exists()
                    {
                        let canon = crate::vault::clean_canonicalize(&candidate_p).unwrap_or(candidate_p);
                        (canon.to_string_lossy().to_string(), true)
                    } else {
                        (raw_u, false)
                    };
                    let tab = client.call(
                        "tab.open",
                        json!({
                            "session_id": session_id,
                            "url": final_u,
                            "local_file": is_local,
                            "serve_http": is_local && serve_http,
                            "background": bg,
                            "pin": pin,
                            "profile": profile,
                            "host_mode": if headless { "headless" } else { "embedded" },
                        }),
                    )?;
                    opened.push(tab);
                }
                if opened.len() == 1 {
                    Ok(with_ok(opened.into_iter().next().unwrap()))
                } else {
                    Ok(json!({ "ok": true, "count": opened.len(), "tabs": opened }))
                }
            }

            "close" => {
                let tid = pos
                    .get(1)
                    .cloned()
                    .unwrap_or_else(|| target_tab.clone());
                let res = client.call(
                    "tab.close",
                    json!({ "session_id": session_id, "tab_id": tid }),
                )?;
                Ok(with_ok(res))
            }

            // ---------------------------------------------------------------
            // L1 WebProcess Commands (`ps`, `bg`, `fg`, `suspend`)
            // ---------------------------------------------------------------

            "ps" => client.call("proc.ps", json!({ "session_id": session_id })),

            "bg" => {
                let mut pinned = true;
                let mut tid = target_tab.clone();
                for arg in &pos[1..] {
                    if arg == "--transient" {
                        pinned = false;
                    } else if !arg.starts_with('-') && tid.is_empty() {
                        tid = arg.clone();
                    }
                }
                client.call(
                    "proc.bg",
                    json!({
                        "session_id": session_id,
                        "tab_id": tid,
                        "pinned_daemon": pinned,
                    }),
                )
            }

            "fg" => {
                let tid = pos
                    .get(1)
                    .cloned()
                    .unwrap_or_else(|| target_tab.clone());
                client.call(
                    "proc.fg",
                    json!({ "session_id": session_id, "tab_id": tid }),
                )
            }

            "suspend" => {
                let tid = pos
                    .get(1)
                    .cloned()
                    .unwrap_or_else(|| target_tab.clone());
                client.call(
                    "proc.suspend",
                    json!({ "session_id": session_id, "tab_id": tid }),
                )
            }

            // ---------------------------------------------------------------
            // L3 Temporal Web Memory (`memory`)
            // ---------------------------------------------------------------

            "memory" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("recent");
                let mut lim = 20i64;
                let mut rest = Vec::new();
                let mut idx = 2usize;
                while idx < pos.len() {
                    if pos[idx] == "--limit" && idx + 1 < pos.len() {
                        idx += 1;
                        lim = pos[idx].parse().unwrap_or(20);
                    } else {
                        rest.push(pos[idx].clone());
                    }
                    idx += 1;
                }
                match sub {
                    "search" => {
                        let q = rest.join(" ");
                        client.call(
                            "memory.search",
                            json!({ "session_id": session_id, "query": q, "limit": lim }),
                        )
                    }
                    "recent" => client.call("memory.recent", json!({ "limit": lim })),
                    "show" | "get" => {
                        let id: i64 = rest
                            .first()
                            .and_then(|s| s.parse().ok())
                            .ok_or_else(|| RpcFail::usage("用法: memory show <DOC_ID>"))?;
                        client.call(
                            "memory.get",
                            json!({ "session_id": session_id, "doc_id": id }),
                        )
                    }
                    "diff" => {
                        let u = rest
                            .first()
                            .ok_or_else(|| RpcFail::usage("用法: memory diff <URL>"))?;
                        client.call(
                            "memory.diff",
                            json!({ "session_id": session_id, "url": u }),
                        )
                    }
                    "ingest" => {
                        let tid = rest.first().cloned().unwrap_or_else(|| target_tab.clone());
                        let res = client.call(
                            "memory.ingest",
                            json!({ "session_id": session_id, "tab_id": tid }),
                        )?;
                        Ok(with_ok(res))
                    }
                    _ => Err(RpcFail::usage(
                        "用法: memory <search|recent|show|diff|ingest> [参数]",
                    )),
                }
            }

            // ---------------------------------------------------------------
            // L3 Noise-Masked Semantic Watcher (`watch`)
            // ---------------------------------------------------------------

            "watch" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("list");
                match sub {
                    "list" => client.call("watch.list", json!({ "session_id": session_id })),
                    "events" => {
                        let wid = pos.get(2).cloned();
                        client.call(
                            "watch.events",
                            json!({ "session_id": session_id, "watch_id": wid }),
                        )
                    }
                    "check" => {
                        let wid = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: watch check <WATCH_ID>"))?;
                        client.call(
                            "watch.check",
                            json!({ "session_id": session_id, "watch_id": wid }),
                        )
                    }
                    "remove" | "rm" => {
                        let wid = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: watch remove <WATCH_ID>"))?;
                        client.call(
                            "watch.remove",
                            json!({ "session_id": session_id, "watch_id": wid }),
                        )
                    }
                    "add" => {
                        let mut url = String::new();
                        let mut name = String::new();
                        let mut selector = String::new();
                        let mut key_label = String::new();
                        let mut interval = 60.0f64;
                        let mut on_fire = String::new();
                        let mut trigger = json!({ "kind": "any_change" });
                        let mut idx = 2usize;
                        while idx < pos.len() {
                            match pos[idx].as_str() {
                                "--url" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    url = pos[idx].clone();
                                }
                                "--name" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    name = pos[idx].clone();
                                }
                                "--selector" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    selector = pos[idx].clone();
                                }
                                "--key" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    key_label = pos[idx].clone();
                                }
                                "--interval" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    interval = pos[idx].parse().unwrap_or(60.0);
                                }
                                "--cmd" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    on_fire = pos[idx].clone();
                                }
                                "--contains" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    trigger = json!({ "kind": "contains", "keyword": pos[idx] });
                                }
                                "--lt" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    let v: f64 = pos[idx].parse().unwrap_or(0.0);
                                    trigger = json!({ "kind": "numeric_threshold", "op": "lt", "value": v });
                                }
                                "--gt" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    let v: f64 = pos[idx].parse().unwrap_or(0.0);
                                    trigger = json!({ "kind": "numeric_threshold", "op": "gt", "value": v });
                                }
                                u if !u.starts_with('-') && url.is_empty() && u.contains("://") => {
                                    url = u.to_string();
                                }
                                _ => {}
                            }
                            idx += 1;
                        }
                        let mut req = json!({
                            "session_id": session_id,
                            "name": name,
                            "url": url,
                            "selector": selector,
                            "anchor": {
                                "css_hint": selector,
                                "key_label": key_label,
                            },
                            "trigger": trigger,
                            "interval_sec": interval,
                            "on_fire_cmd": on_fire,
                        });
                        if !target_tab.is_empty() || url.is_empty() {
                            if let Some(obj) = req.as_object_mut() {
                                obj.insert("tab_id".into(), json!(target_tab));
                            }
                        }
                        client.call("watch.add", req)
                    }
                    _ => Err(RpcFail::usage(
                        "用法: watch <add|list|check|events|remove> [参数]",
                    )),
                }
            }

            // ---------------------------------------------------------------
            // L3 Live Web-to-API Syscall Compiler & Executor (`syscall`)
            // ---------------------------------------------------------------

            "syscall" | "api" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("list");
                match sub {
                    "list" => client.call("syscall.list", json!({ "session_id": session_id })),
                    "show" | "get" => {
                        let name = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: syscall show <NAME>"))?;
                        client.call("syscall.get", json!({ "name": name }))
                    }
                    "start" | "record" => {
                        let tid = pos.get(2).cloned().unwrap_or_else(|| target_tab.clone());
                        client.call(
                            "io.trace_start",
                            json!({ "session_id": session_id, "tab_id": tid }),
                        )
                    }
                    "stop" | "save" => {
                        let name = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: syscall stop <NAME> [--filter <SUBSTR>]"))?;
                        let mut flt = String::new();
                        let mut idx = 3usize;
                        while idx < pos.len() {
                            if pos[idx] == "--filter" && idx + 1 < pos.len() {
                                idx += 1;
                                flt = pos[idx].clone();
                            }
                            idx += 1;
                        }
                        client.call(
                            "syscall.record_stop",
                            json!({
                                "session_id": session_id,
                                "tab_id": target_tab,
                                "name": name,
                                "endpoint_filter": flt,
                            }),
                        )
                    }
                    "run" => {
                        let name = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: syscall run <NAME> [--arg k=v]..."))?;
                        let mut args_map = BTreeMap::new();
                        let mut force_browser = false;
                        let mut idx = 3usize;
                        while idx < pos.len() {
                            match pos[idx].as_str() {
                                "--force-browser" => force_browser = true,
                                "--arg" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    if let Some((k, v)) = pos[idx].split_once('=') {
                                        args_map.insert(k.to_string(), v.to_string());
                                    }
                                }
                                kv if !kv.starts_with('-') && kv.contains('=') => {
                                    if let Some((k, v)) = kv.split_once('=') {
                                        args_map.insert(k.to_string(), v.to_string());
                                    }
                                }
                                _ => {}
                            }
                            idx += 1;
                        }
                        client.call(
                            "syscall.run",
                            json!({
                                "session_id": session_id,
                                "name": name,
                                "args": args_map,
                                "force_browser": force_browser,
                            }),
                        )
                    }
                    "remove" | "rm" => {
                        let name = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: syscall remove <NAME>"))?;
                        client.call(
                            "syscall.remove",
                            json!({ "session_id": session_id, "name": name }),
                        )
                    }
                    _ => Err(RpcFail::usage(
                        "用法: syscall <start|stop|list|show|run|remove> [参数]",
                    )),
                }
            }

            // ---------------------------------------------------------------
            // L0 Vault & E2EE Sync Commands
            // ---------------------------------------------------------------

            "vault" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("status");
                match sub {
                    "status" => client.call("vault.status", json!({})),
                    "lock" => client.call("vault.lock", json!({})),
                    "unlock" => {
                        let k = pos.get(2).cloned().unwrap_or_default();
                        client.call("vault.unlock", json!({ "sync_key": k }))
                    }
                    "export-key" => client.call("vault.export_key", json!({})),
                    "list" => {
                        let q = pos.get(2).cloned().unwrap_or_default();
                        client.call("vault.list", json!({ "query": q }))
                    }
                    "match" => {
                        let u = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("vault match 缺少 URL"))?;
                        client.call("vault.match", json!({ "url": u }))
                    }
                    "generate" => {
                        let mut len = 20i64;
                        let mut passphrase = false;
                        let mut symbols = true;
                        let mut idx = 2usize;
                        while idx < pos.len() {
                            match pos[idx].as_str() {
                                "--length" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    len = pos[idx].parse::<i64>().unwrap_or(20);
                                }
                                "--passphrase" => passphrase = true,
                                "--no-symbols" => symbols = false,
                                _ => {}
                            }
                            idx += 1;
                        }
                        client.call(
                            "vault.generate_password",
                            json!({
                                "length": len,
                                "symbols": symbols,
                                "passphrase": passphrase,
                            }),
                        )
                    }
                    "totp" => {
                        let sec = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("vault totp 缺少 secret 或 otpauth:// URI"))?;
                        client.call("vault.totp", json!({ "secret": sec }))
                    }
                    "save" => {
                        let url = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("vault save 用法: vault save <URL> <USERNAME> <PASSWORD> [--totp <SECRET>]"))?;
                        let username = pos
                            .get(3)
                            .ok_or_else(|| RpcFail::usage("vault save 缺少 USERNAME"))?;
                        let password = pos
                            .get(4)
                            .ok_or_else(|| RpcFail::usage("vault save 缺少 PASSWORD"))?;
                        let mut totp: Option<String> = None;
                        let mut idx = 5usize;
                        while idx < pos.len() {
                            if pos[idx] == "--totp" && idx + 1 < pos.len() {
                                idx += 1;
                                totp = Some(pos[idx].clone());
                            }
                            idx += 1;
                        }
                        client.call(
                            "vault.save",
                            json!({
                                "url": url,
                                "username": username,
                                "password": password,
                                "totp": totp,
                            }),
                        )
                    }
                    "delete" | "rm" => {
                        let cid = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("vault delete 缺少 cred_id"))?;
                        client.call("vault.delete", json!({ "cred_id": cid }))
                    }
                    "import-csv" => {
                        let file = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("vault import-csv 缺少 CSV 文件路径"))?;
                        client.call("vault.import_csv", json!({ "file": file }))
                    }
                    other => Err(RpcFail::usage(format!("未知 vault 子命令: {other}"))),
                }
            }

            "sync" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("status");
                match sub {
                    "status" => client.call("sync.status", json!({})),
                    "now" => client.call("sync.now", json!({})),
                    "pause" => client.call("sync.configure", json!({ "enabled": false })),
                    "resume" => client.call("sync.configure", json!({ "enabled": true })),
                    "setup" | "join" => {
                        let mut backend = "folder".to_string();
                        let mut target = String::new();
                        let mut sync_key = String::new();
                        let mut device_name = String::new();
                        let mut auth_user = String::new();
                        let mut auth_secret = String::new();
                        let mut s3_region = String::new();
                        let mut git_branch = String::new();
                        let mut idx = 2usize;
                        while idx < pos.len() {
                            match pos[idx].as_str() {
                                "--backend" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    backend = pos[idx].clone();
                                }
                                "--target" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    target = pos[idx].clone();
                                }
                                "--key" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    sync_key = pos[idx].clone();
                                }
                                "--device-name" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    device_name = pos[idx].clone();
                                }
                                "--user" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    auth_user = pos[idx].clone();
                                }
                                "--secret" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    auth_secret = pos[idx].clone();
                                }
                                "--region" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    s3_region = pos[idx].clone();
                                }
                                "--branch" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    git_branch = pos[idx].clone();
                                }
                                x if !x.starts_with('-') && target.is_empty() => {
                                    target = x.to_string();
                                }
                                _ => {}
                            }
                            idx += 1;
                        }
                        let method = if sub == "join" { "sync.join" } else { "sync.setup" };
                        let mut params = json!({
                            "backend": backend,
                            "target": target,
                        });
                        if let Some(obj) = params.as_object_mut() {
                            if !sync_key.is_empty() {
                                obj.insert("sync_key".into(), json!(sync_key));
                            }
                            if !device_name.is_empty() {
                                obj.insert("device_name".into(), json!(device_name));
                            }
                            if !auth_user.is_empty() {
                                obj.insert("auth_user".into(), json!(auth_user));
                            }
                            if !auth_secret.is_empty() {
                                obj.insert("auth_secret".into(), json!(auth_secret));
                            }
                            if !s3_region.is_empty() {
                                obj.insert("s3_region".into(), json!(s3_region));
                            }
                            if !git_branch.is_empty() {
                                obj.insert("git_branch".into(), json!(git_branch));
                            }
                        }
                        client.call(method, params)
                    }
                    "send-tab" => {
                        let url = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("sync send-tab 用法: sync send-tab <URL> [--to <DEVICE>] [--title <TITLE>]"))?;
                        let mut to = "*".to_string();
                        let mut title = String::new();
                        let mut idx = 3usize;
                        while idx < pos.len() {
                            match pos[idx].as_str() {
                                "--to" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    to = pos[idx].clone();
                                }
                                "--title" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    title = pos[idx].clone();
                                }
                                _ => {}
                            }
                            idx += 1;
                        }
                        client.call(
                            "sync.send_tab",
                            json!({
                                "url": url,
                                "target_device": to,
                                "title": title,
                            }),
                        )
                    }
                    other => Err(RpcFail::usage(format!("未知 sync 子命令: {other}"))),
                }
            }

            // ---------------------------------------------------------------
            // Existing Remote & Live-DOM Commands
            // ---------------------------------------------------------------

            "remote" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("status");
                match sub {
                    "status" => client.call("remote.status", json!({})),
                    "ports" => client.call("remote.ports", json!({})),
                    "sync" => client.call("remote.sync", json!({ "session_id": session_id })),
                    "disconnect" => {
                        let h = pos.get(2).cloned().unwrap_or_default();
                        client.call("remote.disconnect", json!({ "host": h }))
                    }
                    "egress" => {
                        let mode = pos.get(2).map(|s| s.as_str()).unwrap_or("split");
                        client.call("remote.egress", json!({ "egress_mode": mode }))
                    }
                    _ => {
                        let host = if sub == "connect" {
                            pos.get(2)
                                .ok_or_else(|| RpcFail::usage("remote connect 缺少主机名"))?
                                .as_str()
                        } else {
                            sub
                        };
                        let mut egress = "split".to_string();
                        let mut transport = "auto".to_string();
                        let mut ssh_port: Option<u16> = None;
                        let mut ssh_password: Option<String> = None;
                        let mut idx = if sub == "connect" { 3 } else { 2 };
                        while idx < pos.len() {
                            match pos[idx].as_str() {
                                "--egress" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    egress = pos[idx].clone();
                                }
                                "--transport" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    transport = pos[idx].clone();
                                }
                                "--port" | "-p" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    ssh_port = pos[idx].parse::<u16>().ok();
                                }
                                "--password-stdin" => {
                                    let mut pw = String::new();
                                    let _ = std::io::stdin().read_line(&mut pw);
                                    let clean = pw.trim_end_matches(&['\r', '\n'][..]).to_string();
                                    if !clean.is_empty() {
                                        ssh_password = Some(clean);
                                    }
                                }
                                _ => {}
                            }
                            idx += 1;
                        }
                        client.call(
                            "remote.connect",
                            json!({
                                "host": host,
                                "ssh_port": ssh_port,
                                "ssh_password": ssh_password,
                                "egress_mode": egress,
                                "transport": transport,
                            }),
                        )
                    }
                }
            }

            "extract" => {
                let mut fmt = "md".to_string();
                let mut selection = false;
                let mut tid = target_tab.clone();
                let mut idx = 1usize;
                while idx < pos.len() {
                    match pos[idx].as_str() {
                        "--format" if idx + 1 < pos.len() => {
                            idx += 1;
                            fmt = pos[idx].clone();
                        }
                        "--selection" => selection = true,
                        x if !x.starts_with('-') && tid.is_empty() => tid = x.to_string(),
                        _ => {}
                    }
                    idx += 1;
                }
                let res = client.call(
                    "client.perform",
                    json!({
                        "session_id": session_id,
                        "target_client": target_client,
                        "tab_id": tid,
                        "timeout": timeout_sec,
                        "action": "page.extract",
                        "args": { "format": fmt, "full_page": !selection },
                    }),
                )?;
                Ok(with_ok(res))
            }

            "eval" => {
                let js = pos
                    .get(1)
                    .ok_or_else(|| RpcFail::usage("eval 缺少 JS 表达式"))?;
                let tid = pos.get(2).cloned().unwrap_or_else(|| target_tab.clone());
                let res = client.call(
                    "client.perform",
                    json!({
                        "session_id": session_id,
                        "target_client": target_client,
                        "tab_id": tid,
                        "timeout": timeout_sec,
                        "action": "page.eval",
                        "args": { "script": js },
                    }),
                )?;
                Ok(with_ok(res))
            }

            "nav" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("");
                let (action, args) = match sub {
                    "goto" => (
                        "page.navigate",
                        json!({ "url": pos.get(2).cloned().unwrap_or_default() }),
                    ),
                    "back" => ("page.back", json!({})),
                    "forward" => ("page.forward", json!({})),
                    "reload" => ("page.reload", json!({})),
                    "mute" => ("page.mute", json!({ "muted": true })),
                    "unmute" => ("page.mute", json!({ "muted": false })),
                    "zoom" => (
                        "page.zoom",
                        json!({
                            "zoom": pos.get(2).and_then(|s| s.parse::<f64>().ok()).unwrap_or(1.0)
                        }),
                    ),
                    _ => return Err(RpcFail::usage("用法: nav <goto|back|forward|reload|mute|unmute|zoom> [ARG]")),
                };
                let res = client.call(
                    "client.perform",
                    json!({
                        "session_id": session_id,
                        "target_client": target_client,
                        "tab_id": target_tab,
                        "timeout": timeout_sec,
                        "action": action,
                        "args": args,
                    }),
                )?;
                Ok(with_ok(res))
            }

            "cookies" => {
                let mut export_vals = false;
                let mut tid = target_tab.clone();
                let mut fmt_raw = String::new();
                let mut domain = String::new();
                let mut out_file = String::new();
                let mut i = 1usize;
                while i < pos.len() {
                    match pos[i].as_str() {
                        "--export" => export_vals = true,
                        "--format" if i + 1 < pos.len() => {
                            i += 1;
                            fmt_raw = pos[i].clone();
                        }
                        "--domain" if i + 1 < pos.len() => {
                            i += 1;
                            domain = pos[i].clone();
                        }
                        "--out" if i + 1 < pos.len() => {
                            i += 1;
                            out_file = pos[i].clone();
                        }
                        x if !x.starts_with('-') && tid.is_empty() => tid = x.to_string(),
                        _ => {}
                    }
                    i += 1;
                }
                let fmt_norm = if !fmt_raw.is_empty() {
                    match fmt_raw.trim().to_ascii_lowercase().as_str() {
                        "storage-state" | "storage_state" | "playwright" | "storagestate" => {
                            "storage-state"
                        }
                        "json" | "json-array" | "cdp" => "json",
                        "netscape" | "cookies.txt" | "txt" => "netscape",
                        other => {
                            return Err(RpcFail::usage(format!(
                                "不支持的 Cookie 导出格式: {other:?}（支持 storage-state / json / netscape）"
                            )))
                        }
                    }
                } else if !out_file.is_empty() {
                    "storage-state"
                } else {
                    ""
                };
                if !fmt_norm.is_empty() || !out_file.is_empty() {
                    export_vals = true;
                }
                let act = if export_vals {
                    "page.cookies.export"
                } else {
                    "page.cookies.get"
                };
                let mut rpc_args = serde_json::Map::new();
                if !domain.trim().is_empty() {
                    rpc_args.insert("domain".into(), json!(domain.trim()));
                }
                if fmt_norm == "storage-state" {
                    rpc_args.insert("include_storage".into(), json!(true));
                }
                let res = client.call(
                    "client.perform",
                    json!({
                        "session_id": session_id,
                        "target_client": target_client,
                        "tab_id": tid,
                        "timeout": timeout_sec,
                        "action": act,
                        "args": Value::Object(rpc_args),
                    }),
                )?;
                if fmt_norm.is_empty() {
                    Ok(with_ok(res))
                } else {
                    let cks = res
                        .get("cookies")
                        .and_then(|v| v.as_array())
                        .cloned()
                        .unwrap_or_default();
                    let origs = res
                        .get("origins")
                        .and_then(|v| v.as_array())
                        .cloned()
                        .unwrap_or_default();
                    let rendered = format_exported_cookies(&cks, &origs, fmt_norm);
                    if !out_file.is_empty() {
                        let dest = make_abs_output_path(&out_file);
                        write_secret_file_0600(&dest, &rendered).map_err(RpcFail::internal)?;
                        Ok(json!({
                            "ok": true,
                            "path": dest,
                            "format": fmt_norm,
                            "count": cks.len(),
                            "origins": origs.len(),
                        }))
                    } else if !json_out {
                        Ok(json!({ "ok": true, "__raw_stdout__": rendered }))
                    } else {
                        let mut out = serde_json::Map::new();
                        out.insert("ok".into(), json!(true));
                        out.insert("format".into(), json!(fmt_norm));
                        out.insert("count".into(), json!(cks.len()));
                        out.insert("cookies".into(), json!(cks));
                        if fmt_norm == "storage-state" {
                            if let Ok(ss_val) = serde_json::from_str::<Value>(&rendered) {
                                out.insert("storage_state".into(), ss_val);
                            }
                        } else if fmt_norm == "netscape" {
                            out.insert("text".into(), json!(rendered));
                        }
                        Ok(Value::Object(out))
                    }
                }
            }

            "shot" => {
                let out_path = pos
                    .get(1)
                    .ok_or_else(|| RpcFail::usage("shot 缺少输出 PNG 路径"))?;
                let full_p = pos.get(2..).unwrap_or(&[]).iter().any(|a| a == "--full-page");
                let abs = make_abs_output_path(out_path);
                let res = client.call(
                    "client.perform",
                    json!({
                        "session_id": session_id,
                        "target_client": target_client,
                        "tab_id": target_tab,
                        "timeout": timeout_sec,
                        "action": "page.screenshot",
                        "args": { "path": abs, "full_page": full_p },
                    }),
                )?;
                Ok(with_ok(res))
            }

            "pdf" => {
                let out_path = pos
                    .get(1)
                    .ok_or_else(|| RpcFail::usage("pdf 缺少输出 PDF 路径"))?;
                let abs = make_abs_output_path(out_path);
                let res = client.call(
                    "client.perform",
                    json!({
                        "session_id": session_id,
                        "target_client": target_client,
                        "tab_id": target_tab,
                        "timeout": timeout_sec,
                        "action": "page.pdf",
                        "args": { "path": abs },
                    }),
                )?;
                Ok(with_ok(res))
            }

            "status" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("list");
                match sub {
                    "list" => {
                        let only_b = pos
                            .get(2..)
                            .unwrap_or(&[])
                            .iter()
                            .any(|a| a == "--blocked" || a == "--need-human");
                        let res = client.call(
                            "activity.list",
                            json!({ "session_id": session_id, "only_blocked": only_b }),
                        )?;
                        Ok(with_ok(res))
                    }
                    "set" => {
                        let mut state = "working".to_string();
                        let mut kind = String::new();
                        let mut msg = String::new();
                        let mut need_h: Option<bool> = None;
                        let mut tid = target_tab.clone();
                        let mut idx = 2usize;
                        while idx < pos.len() {
                            match pos[idx].as_str() {
                                "--state" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    state = pos[idx].clone();
                                }
                                "--kind" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    kind = pos[idx].clone();
                                }
                                "--msg" if idx + 1 < pos.len() => {
                                    idx += 1;
                                    msg = pos[idx].clone();
                                }
                                "--need-human" => need_h = Some(true),
                                x if !x.starts_with('-') && tid.is_empty() => tid = x.to_string(),
                                _ => {}
                            }
                            idx += 1;
                        }
                        let nh = need_h.unwrap_or(state == "blocked");
                        let res = client.call(
                            "activity.set",
                            json!({
                                "session_id": session_id,
                                "tab_id": tid,
                                "state": state,
                                "kind": kind,
                                "msg": msg,
                                "need_human": nh,
                            }),
                        )?;
                        let tab_obj = res.get("tab").cloned().unwrap_or(res);
                        Ok(with_ok(tab_obj))
                    }
                    "resolve" => {
                        let tid = pos.get(2).cloned().unwrap_or_else(|| target_tab.clone());
                        let res = client.call(
                            "activity.resolve",
                            json!({ "session_id": session_id, "tab_id": tid }),
                        )?;
                        Ok(with_ok(res))
                    }
                    _ => Err(RpcFail::usage("用法: status <list|set|resolve> ...")),
                }
            }

            "events" => {
                let mut since = 0i64;
                let mut wait_tid = String::new();
                let mut idx = 1usize;
                while idx < pos.len() {
                    match pos[idx].as_str() {
                        "--since" if idx + 1 < pos.len() => {
                            idx += 1;
                            since = pos[idx].parse().unwrap_or(0);
                        }
                        "--wait-resolved" if idx + 1 < pos.len() => {
                            idx += 1;
                            wait_tid = pos[idx].clone();
                        }
                        _ => {}
                    }
                    idx += 1;
                }
                let sub = client.call("events.subscribe", json!({ "since_seq": since }))?;
                if !wait_tid.is_empty() {
                    if let Some(replayed) = sub.get("replayed").and_then(|r| r.as_array()) {
                        for ev in replayed {
                            if is_resolved_event_for(ev, &wait_tid) {
                                return Ok(with_ok(ev["data"].clone()));
                            }
                        }
                    }
                    let (_, reader, _) = client
                        .conn
                        .as_mut()
                        .ok_or_else(|| RpcFail::internal("未连接"))?;
                    let deadline = Instant::now() + Duration::from_secs_f64(timeout_sec);
                    while Instant::now() < deadline {
                        let mut ln = String::new();
                        let n = reader
                            .read_line(&mut ln)
                            .map_err(|e| RpcFail::timeout(format!("等待事件超时: {e}")))?;
                        if n == 0 {
                            break;
                        }
                        if let Ok(frame) = serde_json::from_str::<Value>(ln.trim()) {
                            if frame.get("method").and_then(|m| m.as_str()) == Some("event") {
                                if let Some(ev) = frame.get("params") {
                                    if is_resolved_event_for(ev, &wait_tid) {
                                        return Ok(with_ok(ev["data"].clone()));
                                    }
                                }
                            }
                        }
                    }
                    return Err(RpcFail::timeout(format!("等待标签 {wait_tid} 解除阻塞超时")));
                }

                // Stream NDJSON events until interrupted
                if let Some(replayed) = sub.get("replayed").and_then(|r| r.as_array()) {
                    for ev in replayed {
                        println!("{}", serde_json::to_string(ev).unwrap_or_default());
                    }
                }
                let (_, reader, _) = client
                    .conn
                    .as_mut()
                    .ok_or_else(|| RpcFail::internal("未连接"))?;
                loop {
                    let mut ln = String::new();
                    match reader.read_line(&mut ln) {
                        Ok(0) | Err(_) => break,
                        Ok(_) => {
                            if let Ok(frame) = serde_json::from_str::<Value>(ln.trim()) {
                                if let Some(ev) = frame.get("params") {
                                    println!("{}", serde_json::to_string(ev).unwrap_or_default());
                                }
                            }
                        }
                    }
                }
                Ok(json!({ "ok": true }))
            }

            // ---------------------------------------------------------------
            // Mesh Node Telemetry, Persistent PTY, Anti-TRAMP VFS, Routes,
            // Projection (`show`), Browser Eye (`eye`) & Attention Inbox
            // ---------------------------------------------------------------

            "telemetry" | "nodes" => {
                let local_only = pos[1..].iter().any(|a| a == "--local-only");
                client.call("mesh.telemetry", json!({ "local_only": local_only }))
            }

            "mount" => {
                let host = pos
                    .get(1)
                    .ok_or_else(|| RpcFail::usage("用法: mount <NODE> <REMOTE_PORT> [--local <LOCAL_PORT>]"))?;
                let rport: u64 = pos
                    .get(2)
                    .and_then(|s| s.parse().ok())
                    .ok_or_else(|| RpcFail::usage("用法: mount <NODE> <REMOTE_PORT> [--local <LOCAL_PORT>]"))?;
                let mut lport: Option<u64> = None;
                let mut idx = 3usize;
                while idx < pos.len() {
                    if pos[idx] == "--local" && idx + 1 < pos.len() {
                        idx += 1;
                        lport = pos[idx].parse().ok();
                    }
                    idx += 1;
                }
                let mut p_obj = json!({ "host": host, "remote_port": rport });
                if let Some(lp) = lport {
                    p_obj["local_port"] = json!(lp);
                }
                client.call("remote.mount_port", p_obj)
            }

            "unmount" => {
                let host = pos
                    .get(1)
                    .ok_or_else(|| RpcFail::usage("用法: unmount <NODE> <REMOTE_PORT>"))?;
                let rport: u64 = pos
                    .get(2)
                    .and_then(|s| s.parse().ok())
                    .ok_or_else(|| RpcFail::usage("用法: unmount <NODE> <REMOTE_PORT>"))?;
                client.call(
                    "remote.unmount_port",
                    json!({ "host": host, "remote_port": rport }),
                )
            }

            "start-service" => {
                let mut node = "local".to_string();
                let mut cwd = "~".to_string();
                let mut cmd_str = String::new();
                let mut port: i64 = 0;
                let mut i = 1usize;
                while i < pos.len() {
                    match pos[i].as_str() {
                        "--node" if i + 1 < pos.len() => {
                            i += 1;
                            node = pos[i].clone();
                        }
                        "--cwd" if i + 1 < pos.len() => {
                            i += 1;
                            cwd = pos[i].clone();
                        }
                        "--cmd" | "--command" if i + 1 < pos.len() => {
                            i += 1;
                            cmd_str = pos[i].clone();
                        }
                        "--port" if i + 1 < pos.len() => {
                            i += 1;
                            port = pos[i].parse().unwrap_or(0);
                        }
                        _ => {}
                    }
                    i += 1;
                }
                client.call(
                    "service.start",
                    json!({
                        "node": node,
                        "cwd": cwd,
                        "command": cmd_str,
                        "port": port,
                    }),
                )
            }

            "broadcast" => {
                let mut nodes: Vec<String> = Vec::new();
                let mut cwd = "~".to_string();
                let mut parts: Vec<String> = Vec::new();
                let mut i = 1usize;
                while i < pos.len() {
                    match pos[i].as_str() {
                        "--nodes" if i + 1 < pos.len() => {
                            i += 1;
                            nodes = pos[i]
                                .split(',')
                                .map(|s| s.trim().to_string())
                                .filter(|s| !s.is_empty())
                                .collect();
                        }
                        "--cwd" if i + 1 < pos.len() => {
                            i += 1;
                            cwd = pos[i].clone();
                        }
                        x => parts.push(x.to_string()),
                    }
                    i += 1;
                }
                let cmd_s = parts.join(" ");
                if cmd_s.trim().is_empty() {
                    return Err(RpcFail::usage("用法: broadcast <COMMAND> [--nodes a,b]"));
                }
                client.call(
                    "fleet.broadcast",
                    json!({
                        "command": cmd_s,
                        "cwd": cwd,
                        "nodes": nodes,
                    }),
                )
            }

            "beam" | "transfer" => {
                let raw_src = pos
                    .get(1)
                    .ok_or_else(|| RpcFail::usage("用法: beam <[SRC_NODE:]PATH> <[DST_NODE:]PATH>"))?;
                let raw_dst = pos
                    .get(2)
                    .ok_or_else(|| RpcFail::usage("用法: beam <[SRC_NODE:]PATH> <[DST_NODE:]PATH>"))?;
                let (src_node, src_path) = match raw_src.split_once(':') {
                    Some((n, p)) if !n.is_empty() && !n.starts_with('/') && !n.starts_with('~') => {
                        (n.to_string(), p.to_string())
                    }
                    _ => ("local".to_string(), raw_src.to_string()),
                };
                let (dst_node, dst_path) = match raw_dst.split_once(':') {
                    Some((n, p)) if !n.is_empty() && !n.starts_with('/') && !n.starts_with('~') => {
                        (n.to_string(), p.to_string())
                    }
                    _ => ("local".to_string(), raw_dst.to_string()),
                };
                client.call(
                    "fleet.transfer",
                    json!({
                        "src_node": src_node,
                        "src_path": src_path,
                        "dst_node": dst_node,
                        "dst_path": dst_path,
                    }),
                )
            }

            "clip" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("get");
                if sub == "set" {
                    let txt = pos.get(2..).map(|s| s.join(" ")).unwrap_or_default();
                    client.call(
                        "clip.set",
                        json!({ "text": txt, "source_node": local_hostname() }),
                    )
                } else {
                    client.call("clip.get", json!({}))
                }
            }

            "pty" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("list");
                let mut node = "local".to_string();
                let mut idx_scan = 2usize;
                while idx_scan < pos.len() {
                    if pos[idx_scan] == "--node" && idx_scan + 1 < pos.len() {
                        node = pos[idx_scan + 1].clone();
                    }
                    idx_scan += 1;
                }
                match sub {
                    "list" | "ls" => {
                        let eff_node = if pos.get(2..).unwrap_or(&[]).iter().any(|a| a == "--node") {
                            node
                        } else {
                            "all".into()
                        };
                        client.call("pty.list", json!({ "node": eff_node }))
                    }
                    "open" | "start" => {
                        let mut pty_id = String::new();
                        let mut label = String::new();
                        let mut command = String::new();
                        let mut cwd = String::new();
                        let mut is_agent = false;
                        let mut rows = 28i64;
                        let mut cols = 100i64;
                        let mut i = 2usize;
                        while i < pos.len() {
                            match pos[i].as_str() {
                                "--node" if i + 1 < pos.len() => i += 1,
                                "--id" if i + 1 < pos.len() => {
                                    i += 1;
                                    pty_id = pos[i].clone();
                                }
                                "--label" if i + 1 < pos.len() => {
                                    i += 1;
                                    label = pos[i].clone();
                                }
                                "--cmd" if i + 1 < pos.len() => {
                                    i += 1;
                                    command = pos[i].clone();
                                }
                                "--cwd" if i + 1 < pos.len() => {
                                    i += 1;
                                    cwd = pos[i].clone();
                                }
                                "--rows" if i + 1 < pos.len() => {
                                    i += 1;
                                    rows = pos[i].parse().unwrap_or(28);
                                }
                                "--cols" if i + 1 < pos.len() => {
                                    i += 1;
                                    cols = pos[i].parse().unwrap_or(100);
                                }
                                "--agent" => is_agent = true,
                                x if !x.starts_with('-') && command.is_empty() => {
                                    command = x.to_string();
                                }
                                _ => {}
                            }
                            i += 1;
                        }
                        client.call(
                            "pty.open",
                            json!({
                                "node": node,
                                "pty_id": pty_id,
                                "label": label,
                                "command": command,
                                "cwd": cwd,
                                "rows": rows,
                                "cols": cols,
                                "is_agent": is_agent,
                            }),
                        )
                    }
                    "input" | "send" => {
                        let pid = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: pty input <PTY_ID> <TEXT> [--node <HOST>]"))?;
                        let text = pos.get(3).cloned().unwrap_or_default();
                        client.call(
                            "pty.input",
                            json!({ "node": node, "pty_id": pid, "data": format!("{text}\r") }),
                        )
                    }
                    "screen" => {
                        let pid = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: pty screen <PTY_ID> [--node <HOST>]"))?;
                        client.call(
                            "pty.screen",
                            json!({ "node": node, "pty_id": pid, "since_gen": 0, "scrollback_lines": 100 }),
                        )
                    }
                    "kill" | "stop" => {
                        let pid = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: pty kill <PTY_ID> [--node <HOST>]"))?;
                        client.call("pty.kill", json!({ "node": node, "pty_id": pid, "remove": true }))
                    }
                    _ => Err(RpcFail::usage(
                        "用法: pty <open|list|input|screen|kill> [参数]",
                    )),
                }
            }

            "fs" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("ls");
                let mut node = "local".to_string();
                let mut rest: Vec<String> = Vec::new();
                let mut i = 2usize;
                while i < pos.len() {
                    if pos[i] == "--node" && i + 1 < pos.len() {
                        i += 1;
                        node = pos[i].clone();
                    } else {
                        rest.push(pos[i].clone());
                    }
                    i += 1;
                }
                match sub {
                    "ls" | "list" => {
                        let p = rest.first().map(|s| s.as_str()).unwrap_or("~");
                        client.call("vfs.list_dir", json!({ "node": node, "path": p }))
                    }
                    "read" | "cat" => {
                        let p = rest
                            .first()
                            .ok_or_else(|| RpcFail::usage("用法: fs read <PATH> [--node <HOST>]"))?;
                        client.call("vfs.read", json!({ "node": node, "path": p }))
                    }
                    "write" => {
                        let p = rest
                            .first()
                            .ok_or_else(|| RpcFail::usage("用法: fs write <PATH> <TEXT> [--node <HOST>]"))?;
                        let txt = if let Some(t) = rest.get(1) {
                            t.clone()
                        } else {
                            use std::io::Read;
                            let mut buf = String::new();
                            let _ = std::io::stdin().read_to_string(&mut buf);
                            buf
                        };
                        client.call(
                            "vfs.write_atomic",
                            json!({ "node": node, "path": p, "text": txt, "force": true }),
                        )
                    }
                    "git" => {
                        let root = rest.first().map(|s| s.as_str()).unwrap_or(".");
                        client.call("vfs.git_status", json!({ "node": node, "root": root }))
                    }
                    _ => Err(RpcFail::usage("用法: fs <ls|read|write|git> [PATH] [--node <HOST>]")),
                }
            }

            "rg" => {
                let mut node = "local".to_string();
                let mut glob_f = String::new();
                let mut positional: Vec<String> = Vec::new();
                let mut i = 1usize;
                while i < pos.len() {
                    match pos[i].as_str() {
                        "--node" if i + 1 < pos.len() => {
                            i += 1;
                            node = pos[i].clone();
                        }
                        "--glob" if i + 1 < pos.len() => {
                            i += 1;
                            glob_f = pos[i].clone();
                        }
                        x if !x.starts_with('-') => positional.push(x.to_string()),
                        _ => {}
                    }
                    i += 1;
                }
                let q = positional
                    .first()
                    .ok_or_else(|| RpcFail::usage("用法: rg <QUERY> [DIR] [--node <HOST>] [--glob <G>]"))?;
                let root = positional.get(1).map(|s| s.as_str()).unwrap_or(".");
                client.call(
                    "vfs.search",
                    json!({ "node": node, "root": root, "query": q, "glob": glob_f, "limit": 120 }),
                )
            }

            "route" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("list");
                match sub {
                    "list" | "ls" => client.call("route.list", json!({})),
                    "add" => {
                        let pat = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: route add <PATTERN> <NODE> [NOTE]"))?;
                        let target = pos
                            .get(3)
                            .ok_or_else(|| RpcFail::usage("用法: route add <PATTERN> <NODE> [NOTE]"))?;
                        let note = pos.get(4).cloned().unwrap_or_default();
                        client.call(
                            "route.add",
                            json!({ "pattern": pat, "target_node": target, "note": note }),
                        )
                    }
                    "remove" | "rm" => {
                        let key = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: route remove <PATTERN|ID>"))?;
                        client.call("route.remove", json!({ "pattern": key }))
                    }
                    _ => Err(RpcFail::usage("用法: route <list|add|remove> ...")),
                }
            }

            "show" => {
                let mut node = "local".to_string();
                let mut title = String::new();
                let mut fmt = String::new();
                let mut target = String::new();
                let mut i = 1usize;
                while i < pos.len() {
                    match pos[i].as_str() {
                        "--node" if i + 1 < pos.len() => {
                            i += 1;
                            node = pos[i].clone();
                        }
                        "--title" if i + 1 < pos.len() => {
                            i += 1;
                            title = pos[i].clone();
                        }
                        "--format" if i + 1 < pos.len() => {
                            i += 1;
                            fmt = pos[i].clone();
                        }
                        x if target.is_empty() => target = x.to_string(),
                        _ => {}
                    }
                    i += 1;
                }
                if target.is_empty() || target == "-" {
                    use std::io::Read;
                    let mut stdin_buf = String::new();
                    std::io::stdin()
                        .read_to_string(&mut stdin_buf)
                        .map_err(|e| RpcFail::internal(e.to_string()))?;
                    client.call(
                        "bridge.show",
                        json!({
                            "node": node,
                            "content": stdin_buf,
                            "format": fmt,
                            "title": if title.is_empty() { "CLI Output".into() } else { title },
                        }),
                    )
                } else {
                    client.call(
                        "bridge.show",
                        json!({
                            "node": node,
                            "target": target,
                            "format": fmt,
                            "title": if title.is_empty() { target.clone() } else { title },
                        }),
                    )
                }
            }

            "eye" => {
                let mut clear = false;
                let mut live = true;
                let mut url = String::new();
                for arg in &pos[1..] {
                    match arg.as_str() {
                        "--clear" => clear = true,
                        "--cached" => live = false,
                        "--live" => live = true,
                        x if !x.starts_with('-') && url.is_empty() => url = x.to_string(),
                        _ => {}
                    }
                }
                if clear {
                    client.call("eye.clear", json!({ "url": url }))
                } else {
                    client.call(
                        "eye.status",
                        json!({ "session_id": session_id, "url": url, "live_audit": live }),
                    )
                }
            }

            "inbox" => {
                let sub = pos.get(1).map(|s| s.as_str()).unwrap_or("list");
                match sub {
                    "list" | "ls" => client.call("inbox.list", json!({})),
                    "approve" | "yes" => {
                        let id = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: inbox approve <ITEM_ID>"))?;
                        client.call("inbox.act", json!({ "item_id": id, "action": "approve_yes" }))
                    }
                    "reject" | "no" => {
                        let id = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: inbox reject <ITEM_ID>"))?;
                        client.call("inbox.act", json!({ "item_id": id, "action": "approve_no" }))
                    }
                    "continue" => {
                        let id = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: inbox continue <ITEM_ID>"))?;
                        client.call("inbox.act", json!({ "item_id": id, "action": "continue" }))
                    }
                    "resolve" => {
                        let id = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: inbox resolve <ITEM_ID>"))?;
                        client.call("inbox.act", json!({ "item_id": id, "action": "resolve" }))
                    }
                    "dismiss" => {
                        let id = pos
                            .get(2)
                            .ok_or_else(|| RpcFail::usage("用法: inbox dismiss <ITEM_ID>"))?;
                        client.call("inbox.act", json!({ "item_id": id, "action": "dismiss" }))
                    }
                    _ => Err(RpcFail::usage(
                        "用法: inbox [list|approve|reject|continue|resolve|dismiss] [ITEM_ID]",
                    )),
                }
            }

            _ => Err(RpcFail::usage(format!(
                "未知命令 '{cmd}'（运行 egfx-browser-ctl help 查看用法）"
            ))),
        }
    })();

    match result {
        Ok(val) => emit_ok(json_out, with_ok(val)),
        Err(fail) => emit_err(json_out, fail),
    }
}

fn is_resolved_event_for(ev: &Value, wait_tid: &str) -> bool {
    if str_field(ev, "topic", "") != "activity.resolved" {
        return false;
    }
    let tid = ev
        .get("data")
        .map(|d| str_field(d, "tab_id", ""))
        .unwrap_or_default();
    tid == wait_tid || tid.ends_with(wait_tid)
}

fn make_abs_output_path(raw: &str) -> String {
    let p = expand_tilde(raw);
    if p.is_absolute() {
        p.to_string_lossy().to_string()
    } else {
        std::env::current_dir()
            .unwrap_or_else(|_| PathBuf::from("."))
            .join(p)
            .to_string_lossy()
            .to_string()
    }
}

fn with_ok(mut val: Value) -> Value {
    if let Some(obj) = val.as_object_mut() {
        obj.entry("ok".to_string()).or_insert(json!(true));
        val
    } else {
        json!({ "ok": true, "result": val })
    }
}

fn emit_ok(json_out: bool, val: Value) -> i32 {
    if json_out {
        println!("{}", serde_json::to_string(&val).unwrap_or_else(|_| "{}".into()));
    } else {
        print_human_readable(&val);
    }
    0
}

fn emit_err(json_out: bool, fail: RpcFail) -> i32 {
    let exit_code = if fail.error_tag == "usage" { 2 } else { 1 };
    if json_out {
        let mut out = serde_json::Map::new();
        out.insert("ok".into(), json!(false));
        out.insert("error".into(), json!(fail.error_tag));
        out.insert("code".into(), json!(fail.code));
        out.insert("message".into(), json!(fail.message));
        if let Some(n) = fail.need {
            out.insert("need".into(), json!(n));
        }
        if let Some(h) = fail.hint {
            out.insert("hint".into(), json!(h));
        }
        println!("{}", Value::Object(out));
    } else {
        eprintln!("错误 [{}]: {}", fail.error_tag, fail.message);
        if let Some(h) = fail.hint {
            eprintln!("提示: {h}");
        }
    }
    exit_code
}

fn print_human_readable(val: &Value) {
    if let Some(raw) = val.get("__raw_stdout__").and_then(|v| v.as_str()) {
        print!("{raw}");
        return;
    }
    if let Some(procs) = val.get("processes").and_then(|v| v.as_array()) {
        println!(
            "HOST={}  SESSION={}  SERVER_LIVE={}",
            str_field(val, "host", "local"),
            str_field(val, "session_id", "default"),
            i64_field(val, "server_live_count", 0)
        );
        for p in procs {
            let st = p
                .get("process_state")
                .and_then(|s| s.get("state"))
                .and_then(|x| x.as_str())
                .unwrap_or("suspended");
            println!(
                "  [{:<13}] {}  {}  ({})",
                st.to_ascii_uppercase(),
                str_field(p, "tab_id", ""),
                str_field(p, "title", "-"),
                str_field(p, "url", "")
            );
        }
        return;
    }
    if let Some(tabs) = val.get("tabs").and_then(|v| v.as_array()) {
        for t in tabs {
            let mark = if bool_field(t, "active") { "*" } else { " " };
            println!(
                "{mark} {}  [{}]  {}  {}",
                str_field(t, "tab_id", ""),
                str_field(t, "host_mode", "embedded"),
                str_field(t, "title", ""),
                str_field(t, "url", "")
            );
        }
        return;
    }
    if let Some(hits) = val.get("hits").and_then(|v| v.as_array()) {
        for h in hits {
            println!(
                "#{}  {}  ({})\n    {}",
                i64_field(h, "doc_id", 0),
                str_field(h, "title", "(Untitled)"),
                str_field(h, "url", ""),
                str_field(h, "snippet", "")
            );
        }
        return;
    }
    if let Some(md) = val.get("markdown").and_then(|v| v.as_str()) {
        println!("{md}");
        return;
    }
    println!(
        "{}",
        serde_json::to_string_pretty(val).unwrap_or_else(|_| val.to_string())
    );
}

fn normalize_samesite_cli(raw: &str, secure: bool, for_playwright: bool) -> &'static str {
    match raw.trim().to_ascii_lowercase().as_str() {
        "strict" | "2" => "Strict",
        "lax" | "1" => "Lax",
        "none" | "no_restriction" | "0" => {
            if for_playwright && !secure {
                "Lax"
            } else {
                "None"
            }
        }
        _ => "Lax",
    }
}

fn format_exported_cookies(cookies: &[Value], origins: &[Value], fmt: &str) -> String {
    match fmt {
        "storage-state" => {
            let pw_cks: Vec<Value> = cookies
                .iter()
                .map(|c| {
                    let sec = bool_field(c, "secure");
                    let exp = c.get("expires").and_then(|v| v.as_f64()).unwrap_or(0.0);
                    let sess = bool_field(c, "session") || exp <= 0.0;
                    let ss = normalize_samesite_cli(&str_field(c, "sameSite", ""), sec, true);
                    json!({
                        "name": str_field(c, "name", ""),
                        "value": str_field(c, "value", ""),
                        "domain": str_field(c, "domain", ""),
                        "path": str_field(c, "path", "/"),
                        "expires": if sess { -1i64 } else { exp as i64 },
                        "httpOnly": bool_field(c, "httpOnly"),
                        "secure": sec,
                        "sameSite": ss,
                    })
                })
                .collect();
            let obj = json!({ "cookies": pw_cks, "origins": origins });
            let mut s = serde_json::to_string_pretty(&obj).unwrap_or_else(|_| "{}".into());
            s.push('\n');
            s
        }
        "json" => {
            let arr: Vec<Value> = cookies
                .iter()
                .map(|c| {
                    let sec = bool_field(c, "secure");
                    let exp = c.get("expires").and_then(|v| v.as_f64()).unwrap_or(0.0);
                    let sess = bool_field(c, "session") || exp <= 0.0;
                    let ss = normalize_samesite_cli(&str_field(c, "sameSite", ""), sec, false);
                    json!({
                        "name": str_field(c, "name", ""),
                        "value": str_field(c, "value", ""),
                        "domain": str_field(c, "domain", ""),
                        "path": str_field(c, "path", "/"),
                        "expires": if sess { 0i64 } else { exp as i64 },
                        "httpOnly": bool_field(c, "httpOnly"),
                        "secure": sec,
                        "sameSite": ss,
                    })
                })
                .collect();
            let mut s = serde_json::to_string_pretty(&Value::Array(arr))
                .unwrap_or_else(|_| "[]".into());
            s.push('\n');
            s
        }
        _ => {
            let clean = |s: String| s.replace(['\t', '\r', '\n'], "");
            let mut lines = vec![
                "# Netscape HTTP Cookie File".to_string(),
                "# Exported by egfx-browser".to_string(),
                String::new(),
            ];
            for c in cookies {
                let dom = clean(str_field(c, "domain", ""));
                let ho = bool_field(c, "httpOnly");
                let sub = if dom.starts_with('.') { "TRUE" } else { "FALSE" };
                let dom_col = if ho { format!("#HttpOnly_{dom}") } else { dom };
                let p = clean(str_field(c, "path", "/"));
                let path = if p.is_empty() { "/".to_string() } else { p };
                let sec = if bool_field(c, "secure") { "TRUE" } else { "FALSE" };
                let exp = c.get("expires").and_then(|v| v.as_f64()).unwrap_or(0.0);
                let sess = bool_field(c, "session") || exp <= 0.0;
                let exp_col = if sess {
                    "0".to_string()
                } else {
                    (exp as i64).to_string()
                };
                lines.push(format!(
                    "{dom_col}\t{sub}\t{path}\t{sec}\t{exp_col}\t{}\t{}",
                    clean(str_field(c, "name", "")),
                    clean(str_field(c, "value", "")),
                ));
            }
            lines.push(String::new());
            lines.join("\n")
        }
    }
}

fn write_secret_file_0600(path: &str, content: &str) -> Result<(), String> {
    let dest = Path::new(path);
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("创建目录失败: {e}"))?;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(dest)
            .map_err(|e| format!("写入文件失败 ({path}): {e}"))?;
        f.write_all(content.as_bytes())
            .map_err(|e| format!("写入文件失败 ({path}): {e}"))?;
        let _ = std::fs::set_permissions(dest, std::fs::Permissions::from_mode(0o600));
        Ok(())
    }
    #[cfg(not(unix))]
    {
        std::fs::write(dest, content).map_err(|e| format!("写入文件失败 ({path}): {e}"))
    }
}

#[allow(dead_code)]
fn _keep_path_ref(_p: &Path) {}
