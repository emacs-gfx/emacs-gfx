# Emacs Mesh Runtime 系统架构与组合式可能性白皮书

本文面向架构师与核心开发者，系统阐述两件事：
1. **如何从第一性原理出发，把持久终端（Tmux / REX）、跨端浏览器服务、零阻塞远程文件系统（Anti-TRAMP）与多机 AI Agent 人机协同收拢进同一个 Rust 分布式微内核（`egfx-meshd`）？**
2. **当身份、网络拓扑、持久进程、文件同步与语义计算解耦为正交模块后，它们之间的自由组合会涌现出哪些跨时代的工作流？**

---

## 一、第一性原理：终端、浏览器、远程文件与 AI Agent 的共同超集是什么？

表面上看，下面四类工具分属完全不同的软件品类：
- **Tmux / REX / Mosh**：在远端保活命令行进程，容忍断网漫游，同步字符网格；
- **Browser Server（`egfx-browser`）**：跨重启与跨设备共享登录态、标签页、网页记忆与自动化动作；
- **TRAMP / SSHFS / Remote-SSH**：在本地编辑器读写远端服务器上的源码并执行检索；
- **Claude Code / Codex / Agent 编排器**：在多台机器后台并发改代码、跑测试、查网页，关键节点等待人类拍板。

追问到最底层，它们在解决**完全相同的五个操作系统级根问题**：
1. **身份与状态真源（Vault）**：谁持有跨重启不丢的凭证、会话 WAL 与全文记忆？
2. **跨机传输与路由网格（Fabric）**：如何穿透 NAT 建立毫秒级加密通道，并按域名、网段与端口智能分流到不同主机？
3. **远端有状态执行体（Execution Supervisors）**：远端驻留的不管是 Unix PTY 进程树还是无头 WebKit 网页进程，本质都是「算力留在服务端持续演进，画面按增量帧投射到本地客户端渲染」。
4. **乐观本地镜像与原子对账（Content-Addressed VFS）**：如何让本地 Emacs 永远以 `0 ms` 读写本地内存与 NVMe，而在后台用内容哈希原子同步远端磁盘？
5. **中断驱动的人机接力总线（Attention Inbox）**：当任何机器上的 CLI Agent 或网页任务遇到权限审批、OAuth 跳转或二次验证门禁时，如何零轮询唤醒人类一键闭环？

**`Emacs Mesh Runtime`（`packages/egfx-mesh` + `apps/egfx-browser` + `apps/egaf-mesh`）把这五件事收拢进单一 ~8 MB 纯静态 Rust 二进制 `egfx-meshd`（多合一 CLI 入口 `egfx-mesh`，向下兼容 `egfx-browserd` / `egfx-browser-ctl`），构建出统一的跨设备分布式工作台内核。**

---

## 二、语义化模块架构（`packages/egfx-mesh/kernel/src/`）

内核源码按纯粹的领域职责划分为八个正交子系统，自底向上单向依赖，严禁跨层耦合：

```mermaid
flowchart BT
  subgraph Vault["vault/ · 权威身份金库与 SQLite WAL 状态基石"]
    VA["OriginVault: HttpOnly Cookie + Web Storage + 登出墓碑 Tombstone"]
    VB["单调版本序号 vault_seq + RFC 6265 合成器 + FTS5 trigram 索引"]
  end

  subgraph Fabric["fabric/ · 多节点加密 P2P 网格与智能分流路由"]
    FA["单次 SSH 引导 + STUN/LAN/Tailnet 加密 UDP 打洞多路复用 + 端口漫游"]
    FB["RouteTable + MultiNodeRouterProxy (域名/CIDR/:port 智能分流) + 主机遥测"]
  end

  subgraph Exec["远端持久执行与乐观文件子系统"]
    PTY["pty/ · PtySupervisor + 内核态 VtGrid 脏行差分 + SemanticTap 语义嗅探"]
    VFS["vfs/ · Blake2b 内容寻址读取 + CAS 原子写冲突保护 + 远端 ripgrep"]
    WEB["webhost/ · 四态网页生命周期 (ClientNative/ServerLive/Blocked/Suspended)"]
  end

  subgraph Sem["bridge/ 与 compute/ · 双向语义总线与时序因果引擎"]
    BR["bridge/ · 6 维语义锚点 doc_out + 手势因果 net_trace + BrowserEye 前端探针"]
    CM["compute/ · TemporalMemory 全文记忆 + 双周期抗噪 Watch + WebSyscall 编译器"]
  end

  subgraph Svc["service/ · 统一守护进程、待办收件箱与多表面入口"]
    SVA["daemon.rs (NDJSON-RPC 2.0) + inbox.rs (跨机 AttentionInbox) + cli.rs"]
    SVB["Emacs 原生表面: egfx-browser (120 FPS Web) · egfx-mesh-term/fs/inbox · egaf-mesh (GPU 驾驶舱)"]
  end

  Vault --> Fabric --> Exec --> Sem --> Svc
```

### 1. `vault/`：权威身份与持久化存储基石
- 在 SQLite WAL 中统一托管跨端会话树、`HttpOnly` Cookie、`localStorage` / `sessionStorage` 与单调递增的 `vault_seq`。
- **墓碑防复活（Tombstones）**：显式记录主动注销或服务端清除的凭证键，杜绝多端重连时旧节点把过期凭证重新推活。
- **全栈共享**：同一份实时凭证既能预注入本地 `WKWebView` / `WebKitGTK` / `WebView2` 实现首帧免登录渲染，也能注入远端无头宿主或由纯 Rust `rustls` 客户端直接合成 HTTP 请求并回写轮转后的 `Set-Cookie`。

### 2. `fabric/`：多节点加密 P2P 传输网格与智能分流代理
- **零配置 P2P 打洞与无感漫游**：首次通过单次 SSH 自动部署或唤醒远端 `egfx-meshd`，随后并发竞速局域网直连、Tailnet 与 STUN UDP 打洞（`BLAKE2b-CTR + BLAKE2b-128-MAC` 认证加密 + 64 包滑动窗口选择性确认），切换手机热点时自动完成外网端口漫游，UDP 受阻环境无缝降级自愈 SSH 通道。
- **多节点智能路由（`RouteTable` + `MultiNodeRouterProxy`）**：本机暴露单一智能 SOCKS5h 入口，按 `*.internal` 通配域名、CIDR 网段或 `:port` 规则把流量精确导向 `lightos`、`dgx` 等不同节点，未命中公网大流量直出本机网卡。
- **无额外依赖主机遥测**：直接读取 Linux `/proc` 与 macOS Mach / `vm_stat` 内核计数器，实时汇总各节点 CPU、内存、磁盘余量与新监听的开发端口。

### 3. `pty/`：内核态持久伪终端与命令行语义嗅探器
- **`PtySupervisor`**：通过 `openpty` / `fork` / `setsid` 直接监管独立于 Emacs 生命周期的远端 Shell 与 CLI AI Agent 进程树，即使本地 Emacs 彻底退出也毫发无损。
- **内核态 `VtGrid` 矩阵与 60 Hz 脏行同步**：在 Rust 内核直接完成高性能 VT100 / ANSI / 24-bit 真彩色与中英文宽字符状态机解析，维护主屏、Alt-Screen（`htop` / `vim`）与环形回滚缓冲区。重连时无需重放几十 MB 原始日志流，十余毫秒直传当前屏幕快照，日常交互仅增量推送变更脏行（`dirty_rows`），配合 `egfx-mesh-term.el` 的本地预测回显实现跨公网零延迟敲字手感。
- **`SemanticTap` 旁路嗅探**：零侵入扫描终端输出流，自动捕获三类高价值信号：
  1. 命令行打印的交互式 OAuth 授权 URL 与本地 `localhost:<port>` 回调端口；
  2. 新启动的 Web 服务监听端口；
  3. CLI AI Agent 的 `[y/n]` 审批阻塞提示与模型容量限流中断，自动汇入全局 `AttentionInbox`。

### 4. `vfs/`：反 TRAMP 内容寻址远程文件引擎
- **彻底绕开 Emacs 主线程 I/O 阻塞**：`egfx-mesh-find-file` 通过 `vfs.read` 拉取远端文件内容与 32 字节 `Blake2b` 修订哈希（`rev`），落盘为本机高速缓存影子文件，LSP 语法分析、`treesit` 与编辑全程跑在本地 NVMe 上。
- **CAS 乐观并发锁（Compare-And-Swap）**：按 `C-x C-s` 时提交 `expected_rev` 并在远端执行临时文件写入加 `rename` 原子替换；若远端后台 AI Agent 在此期间修改了同一文件，内核精准返回 `conflict` 与远端最新文本，Emacs 一键拉起 `ediff-buffers` 三路合并，杜绝静默覆写。断网保存自动转入离线队列，链路恢复后按序对账冲刷。
- **远端原生秒搜（`vfs.search`）**：在远端直接驱动多核 `ripgrep`（无 `rg` 环境自动回退内置 Rust 并行搜索器），流式返回结构化命中行。

### 5. `webhost/`、`bridge/` 与 `compute/`：网页生命周期、双向视觉桥与因果计算
- **四态网页生命周期（`webhost/`）**：每个标签在 `ClientNative`（本地 120 FPS 渲染，服务端 `0 MB`）、`ServerLive`（`M g` 一键切入云端 24/7 无头常驻）、`BlockedInput`（遇登录扫码或验证门禁安全挂起）与 `Suspended`（刷盘休眠，双端 `0 MB`）之间无损转换，并由 LRU 配额器自动回收闲置内存。
- **双向视觉与前端健康桥（`bridge/`）**：
  - `egfx-io-bus.js` 提取 6 维语义锚点正文块树（`doc_out`）、手势纪元因果网络流（`net_trace`）、抗改版多锚点执行（`act_in`）与被动门禁探测（`gate_probe`）；
  - **`BrowserEyeStore`（`eye.rs`）**：实时汇集 `egfx-browser` 捕获的 JS 控制台异常、HTTP `4xx/5xx` 失败与 DOM 水平溢出故障，通过 `egfx-mesh eye` 赋予 CLI AI Agent 真实的「前端视觉闭环」；同时支持 `egfx-mesh show` 把远端终端生成的图表、HTML 或 Markdown 即时投射到本地 120 FPS 浏览器标签。
- **时序记忆、抗噪守望与系统调用编译（`compute/`）**：
  - `TemporalMemory`：基于块级 Merkle 根哈希 O(1) 去重，利用 SQLite `FTS5 trigram` 实现 `< 15 ms` 中英文全文召回（直接接入浏览器 `o` 地址栏与 `H` 历史），并支持任意两版快照的语义块级 Diff；
  - `SemanticWatch`：前两轮采样自动学习动态时钟等 `<NOISE>` 槽位掩码，实现零误报后台盯盘；
  - `WebSyscall`：从单次人工点击反向切片出带 CSRF 依赖链的最小请求 DAG，优先走纯 Rust 极速 HTTP 模式（实测毫秒级返回 JSON），遇前端动态签名自动回退无头真页面上下文执行。

### 6. `service/` 与 `apps/egaf-mesh`：中断驱动收件箱与 120 FPS GPU 驾驶舱
- **`AttentionInbox`（`inbox.rs`）**：聚合所有节点上处于阻塞或告警态的 CLI AI Agent、OAuth 授权请求、网页二次验证门禁与盯盘变更事件；Emacs 端通过 `egfx-mesh-inbox`（快捷键 `y` 批准 / `n` 拒绝 / `c` 续跑 / `RET` 直达）在毫秒间完成跨机器人工拍板。
- **`apps/egaf-mesh`（120 FPS 声明式 GPU 驾驶舱）**：基于 `packages/egaf` 构建，全程异步非阻塞采集 `egfx-mesh --json telemetry`，自适应 `~500px` 窄侧边栏、`~860px` 双栏分屏与 `1050px+` 全宽工作台三档响应式布局。

---

## 三、原语正交组合涌现的跨时代工作流

当 `vault + fabric + pty + vfs + webhost + bridge + compute + inbox` 同处一个微内核内，不同子系统的正交组合直接打通了过去彼此割裂的工具孤岛：

1. **多机 AI 军团的「单人塔台」工作流（`pty` + `SemanticTap` + `inbox` + `vfs`）**
   - 在 `lightos`、`dgx` 与本机同时开启 5 个持久 `egfx-mesh-agent` 跑重构、训练与测试；平时专心写自己的代码，只有当某台机器的 Agent 停在危险操作确认或限流点时，状态栏才亮起 `[!Mesh:1 waiting]`，按 `y` 三毫秒隔空放行，再用 `egfx-mesh-find-file` 零延迟审阅并合并远端改动。
2. **远程 CLI OAuth 与内网 SSO 的零摩擦闭环（`pty` + `fabric` + `vault` + `webhost`）**
   - 在远端无桌面服务器上运行 `gh auth login`、云厂商 CLI 或私有服务登录时，`SemanticTap` 自动捕获授权 URL 与远端 `localhost` 回调端口，在本地 120 FPS `egfx-browser` 里复用已有登录态一键点确认，授权回调经 P2P 隧道直穿远端环回端口瞬间完成认证。
3. **CLI AI Agent 的「真浏览器视觉自愈环」（`pty` + `bridge/eye` + `vfs`）**
   - 远端 Agent 修改前端组件后，本地 120 FPS `egfx-browser` 热重载渲染并将控制台报错与排版溢出自动推入 `BrowserEyeStore`；Agent 调用 `egfx-mesh --json eye` 拿到精确报错栈与溢出选择器，自行定位修复，无需人类反复截图喂给大模型。
4. **跨内网无 API 系统的 Unix 管道化（`vault` + `fabric` + `compute/syscall` + `watch`）**
   - 结合多节点智能路由与 `WebSyscall` 录制，把散落在不同内网环境的工单台、算力面板与监控页编译成几毫秒返回的本地 JSON 命令，串入 Shell 脚本或 `SemanticWatch` 告警回调，实现「监控发现异常 -> 自动调接口拉日志 -> 汇总成报告」的全自动闭环。
5. **永不腐烂的跨设备第二大脑（`bridge/doc_out` + `compute/memory` + Omnibar）**
   - 在任何连接设备上读过的技术文档、论文与内部 Wiki 自动去重沉淀进 FTS5 记忆库；几个月后只需在地址栏 `o` 敲入半句印象深刻的术语，即可秒级找回原页、离线阅读快照或对比上游悄悄改动的条款。
