---
title: "egfx-mesh 与 egaf-mesh 多机持久工作区"
description: "基于常驻守护内核的多机持久工作区：解耦 Emacs 生命周期的 120 FPS GPU 终端、零阻塞 /mesh: 原生 Dired、免配置加密组网、远端 Web 服务同屏预览与跨主机 EGAF 应用总线。"
---

**`egfx-mesh`**（跨平台 Rust 守护内核 `egfx-meshd` 与 Emacs 运行时）与 **`egaf-mesh`**（可翻转停靠侧边栏与全窗工作台）在原版 **GNU Emacs 29.1+** 内构建统一的**多机持久工作区（Multi-Host Persistent Workspace）**。

其核心架构将分散在本机与多台远程 Linux/macOS 服务器上的**终端进程、文件系统、网络服务与主机遥测**，收拢进独立于 Emacs UI 进程生命周期的统一持久会话网格：所有计算与有状态进程在各自节点的守护内核中持续演进，本地 Emacs 以原生 120 FPS 视图与标准文件缓冲区随时接入、切换或重连。

![GNU Emacs 内运行 egaf-mesh 侧边栏、远程 120 FPS GPU 终端（光标锚定中文输入法预编辑）、/mesh: 远程 Dired 与 ace-window 跳窗角标](/showcase/mesh-02-gpu-term-ime-ace-window.webp)

## 一、三层架构总览

整套多机工作区由底向上分为三个正交层级：

| 层级 | 架构职责 | 核心机制 |
| --- | --- | --- |
| **1. 守护内核与加密传输网格（`egfx-meshd`）** | 会话生命周期解耦、免手工配置节点自举与跨网传输 | 本机与远端常驻守护进程、SSH 架构自动探测自举、加密局域网 P2P 直连与 SSH 隧道无缝回退 |
| **2. 三大跨机核心原语（`egfx-mesh`）** | 将远程与本机的终端、文件、Web 端口映射为 Emacs 一等公民 | 120 FPS 原生 GPU 终端（`egfx-term`）、零阻塞 `/mesh:<host>:<path>` 文件名处理器、监听服务自动发现与本地端口映射 |
| **3. 主机隔离控制面与应用总线（`egaf-mesh`）** | 多节点可视化调度与跨主机 EGAF 遥测共享 | `240px+` 自适应左右停靠侧边栏、按主机 1:1 隔离的实时资源列表、面向 [`egaf-monitor`](/zh-cn/egaf/) 等应用的多机数据总线 |

## 二、三大跨机核心原语

### 1. 守护解耦的 120 FPS 原生 GPU 持久终端（`egfx-term`）

- **会话与 UI 生命周期彻底解耦**：伪终端进程树（Shell、编译构建与 `pi` / `claude` / `codex` 等命令行 Agent）直接由各节点的 `egfx-meshd` 托管。关闭重启 Emacs、合盖休眠或切换网络后重新接入，毫秒级恢复完整屏幕字符矩阵、真彩色属性与滚动历史。
- **硬件字形渲染与光标锚定原生输入法**：终端直接运行在 `egfx` 硬件 GPU 渲染器（Metal / Direct3D 11 / Vulkan）之上，支持 120 FPS 滚动与精确锚定在终端光标处的系统原生中/日/韩输入法预编辑框。
- **Emacs 单一事件循环深度融合**：终端窗口作为标准 Emacs window 参与全局事件分发，`C-c` / `C-x` 前缀键、`which-key` 提示、实时主题切换与 `ace-window` / `avy` 跨窗跳转角标全部原样生效。

### 2. 零阻塞统一远程文件系统（`/mesh:<host>:<path>`）

- **标准 Emacs 文件接口透明承载**：`/mesh:<host>:<path>` 注册为原生 Emacs `file-name-handler-alist` 处理器，直接复用标准 `Dired`、常规文件编辑 buffer 与编译跳转工作流。
- **本地影子缓存与异步 Blake2b 原子写回**：目录枚举与文件读取通过常驻守护通道同步至本地高速影子缓存，语法高亮、LSP 与编辑全程不阻塞 Emacs 主线程；保存（`C-x C-s`）时执行 32 字节 Blake2b 修订哈希原子对比写回（CAS），若远端文件被后台任务并发修改，自动拉起 `ediff` 三路合并。
- **流式远程全文检索**：`M-x egfx-mesh-rg` 通过守护通道直接驱动远端多核 `ripgrep`，流式返回匹配行并接入 Emacs 标准跳转。

![远程文件被后台任务并发修改时，保存操作经 Blake2b 哈希校验即时拦截并自动拉起原生并排 Ediff 合并](/showcase/mesh-03-remote-wdired-and-ediff.webp)

### 3. 免配置节点接入与远端 Web 服务同屏预览

- **一键自举接入新节点**：在侧边栏点 `+` 或执行 `M-x egfx-mesh-connect`，输入任意 `user@host` 或 `~/.ssh/config` 主机别名，内核自动识别远端操作系统与 CPU 架构、完成远端 `egfx-meshd` 自举，并建立加密局域网 P2P 或 SSH 传输链路。
- **远端 HTTP 服务自动感知与并排预览**：内核实时探测各主机监听的 Web 服务端口，点击即可在本地 `127.0.0.1` 建立安全转发，并在右侧原生 [`egfx-browser`](/zh-cn/egfx-browser/) 窗口中同屏打开。

![侧边栏内嵌免预装 SSH 主机接入抽屉与底部 M-x egfx-mesh 三栏单页键盘总控卡](/showcase/mesh-01-sidebar-and-command-hub.webp)

![左侧 lightos 侧边栏、中间远程 Web 服务终端日志与右侧内置 egfx-browser 实时网页三栏同框联调](/showcase/mesh-04-remote-web-three-pane.webp)

## 三、主机隔离控制面与跨机应用联动（`egaf-mesh`）

- **可翻转自适应停靠侧边栏（`M-x egaf-mesh-sidebar`）与全窗工作台（`M-x egaf-mesh`）**：默认采用 `'emacs` 主题同步宿主配色；支持左/右窗口边缘停靠（按 `L`、点 `⇄` 或执行 `M-x egaf-mesh-sidebar-flip` 实时翻转），窄至 `240px` 仍保持零横向滚动的多机平铺布局。
- **统一三动作与严格按主机 1:1 隔离的三列表**：
  - 顶部动作栏提供 **`Term`**（新建持久 GPU 终端）、**`Dired`**（打开当前主机 `/mesh:` 原生目录）与 **`Web`**（打开同步浏览器）三个标准入口；
  - 下方 **`Terminals`**、**`Pages`**、**`Services`** 三组列表严格跟随当前选中主机实时切换，点击切换或关闭项与右侧工作窗口保持 1:1 双向同步。
- **跨主机 EGAF 应用总线**：所有接入 `egfx-mesh` 的主机自动暴露给 EGAF 应用生态；在 [`egaf-monitor`](/zh-cn/egaf/) 左上角切换主机徽章，即可实时观测远端 Linux 的 CPU/内存波形、折叠进程树、发送进程信号或一键跳入远端 `Dired`。

![远端命令行任务停在确认提示时，状态栏自动亮起待办提醒并在 *Mesh Inbox* 中一键隔空放行](/showcase/mesh-05-ai-context-and-inbox.webp)

![egaf-monitor 切换监控远程 16 核 Linux（lightos）实时波形、systemd 父子进程树与 Inspector 抽屉](/showcase/mesh-06-cross-host-linux-monitor.webp)

## 四、快速安装与启动（免装 Rust 工具链）

GitHub Releases 已发布 5 平台预编译 `egfx-meshd` 二进制（`darwin-arm64`、`darwin-x86_64`、`linux-x86_64`、`linux-arm64`、`windows-x86_64`），通过 `egfx 归档源` 一键装齐：

```elisp
;; 将 ("egfx" . "https://emacs-gfx.github.io/packages/") 加入 package-archives 后：
M-x package-refresh-contents RET
M-x package-install RET egaf-mesh RET        ;; 自动安装 egfx + egaf + egfx-mesh + egaf-mesh
M-x egfx-install-all-native RET              ;; 一键下载经 SHA-256 校验的 egfx 与 egfx-meshd
```

安装后即可在 GUI Emacs 内直接使用：

```elisp
M-x egaf-mesh-sidebar   ;; 开关多机持久工作区侧边栏
M-x egfx-mesh-connect   ;; 接入新的远程 SSH 主机
M-x egfx-mesh-shell     ;; 在本机或远程主机新建/接回 120 FPS GPU 持久终端
M-x egfx-mesh-find-file ;; 用原生 Dired 或 find-file 打开 /mesh:<host>:<path>
```

### 从源码构建守护内核（可选）

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make -C packages/egfx-mesh/kernel
```
