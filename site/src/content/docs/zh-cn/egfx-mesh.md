---
title: "egfx-mesh 与 egaf-mesh 多机持久工作区"
description: "重开 Emacs 不丢现场的 120 FPS GPU 持久终端、零卡顿 /mesh: 原生 Dired、免手工部署 SSH/P2P 组网、远端 Web 服务直达与跨主机 EGAF 应用联动。"
---

**`egfx-mesh`**（Rust 守护内核 `egfx-meshd` 与 Emacs 运行时）与 **`egaf-mesh`**（左右可停靠侧边栏与全窗工作台）把持久终端、远程文件系统、远端 Web 服务与跨主机 EGAF 应用统一收进同一个原生 GNU Emacs 工作区。

不再需要手工拼凑 `vterm`、`tmux`、`TRAMP` 与零散的 SSH 端口转发：`egfx-mesh` 在本机与多台 Linux/macOS 服务器之间维护统一的持久会话层。哪怕关掉 Emacs、电脑合盖休眠或切换网络，重新打开后终端现场与工作区状态原样接回。

![GNU Emacs 内运行 egaf-mesh 侧边栏、120 FPS GPU 终端、原生 Dired 与 ace-window 跳窗透出](/showcase/egaf-mesh.webp)

## 核心能力

### 1. 120 FPS 原生 GPU 持久终端（`egfx-term`）

- **硬件 GPU 字形渲染与原生中文输入法**：终端直接运行在 `egfx` 硬件 GPU 管线（Metal / Direct3D 11 / Vulkan）之上，支持 120 FPS 丝滑滚动与光标锚定的系统原生中/日/韩输入法预编辑。
- **真正融入 Emacs 按键体系**：终端共享 Emacs 单一事件循环，`C-c` / `C-x` 前缀、`which-key` 提示、实时切换 Emacs 主题、`ace-window` 与 `avy` 浮窗角标全部直接透出，不劫持快捷键。
- **关闭 Emacs 不丢现场**：PTY 托管在 `egfx-meshd` 守护进程中（本机与远程主机一致）。关闭并重开 Emacs 后，直接接回原屏幕矩阵、滚动历史与正在运行的构建或 CLI Agent（`pi`、`claude`、`codex`）。

### 2. 零卡顿 `/mesh:` 原生 Dired 与影子文件编辑

- **直接用原生 Emacs `Dired`**：访问 `/mesh:<host>:<path>` 直接调用标准 `Dired` 与普通文件 buffer，无需学习额外的自定义文件管理器。
- **本地影子缓存 + 异步 Blake2b CAS 写回**：避开 TRAMP 同步阻塞主线程的问题，目录枚举与文件读写走常驻守护通道与本地影子缓存，保存时执行原子 Blake2b 校验写回（遇到远端并发修改自动触发 `ediff` 合并）。
- **流式远程搜索**：`M-x egfx-mesh-rg` 通过守护通道流式拉回远程 `ripgrep` 命中结果，直接接入 Emacs 跳转流。

### 3. 免手工部署加主机与远端 Web 服务直达

- **图形化一键加主机（`+`）**：点侧边栏 `+`（或执行 `M-x egfx-mesh-connect`）输入 `user@host` 或 `~/.ssh/config` 别名即可接入新机器。系统自动识别远端平台架构、自举 `egfx-meshd` 并建立加密的局域网 P2P 或 SSH 隧道通道。
- **远端 Web 服务自动发现与直达**：自动识别远端正在监听的 HTTP 开发端口，点击即可建立本地 `127.0.0.1` 转发并在右侧 [`egfx-browser`](/zh-cn/egfx-browser/) 内置浏览器打开。
- **跨主机 EGAF 应用联动**：[`egaf-monitor`](/zh-cn/egaf/) 等 EGAF 应用自动感知已连接的 Mesh 主机，一键切到远端 Linux 查看实时 CPU/内存/进程树、发送杀进程信号或直接进入远程 `/mesh:` `Dired`。

## 侧边栏与工作台（`egaf-mesh`）

- `M-x egaf-mesh-sidebar`：开关常驻侧边栏（默认贴合 Emacs 主题 `'emacs`，支持左右边缘停靠，点击 `⇄` 或按 `L` / `M-x egaf-mesh-sidebar-flip` 实时翻转；窄至 `240px` 仍零横向滚动）。
- `M-x egaf-mesh`：打开全窗口多机工作台。
- **三个直达按钮（`Term` / `Dired` / `Web`）**：针对当前选中主机新建 120 FPS 持久终端、打开原生 `/mesh:` `Dired`、或打开右侧同步浏览器。
- **三组实时同步列表（`Terminals` / `Pages` / `Services`）**：按主机严格隔离，实时反映该主机的活跃终端、已开网页与监听服务。

## 安装方式（无需安装 Rust 工具链）

`egfx-meshd` 已通过 GitHub Actions 提供 5 平台预编译二进制（`darwin-arm64`、`darwin-x86_64`、`linux-x86_64`、`linux-arm64`、`windows-x86_64`），配合 `egfx-install-all-native` 开箱即用：

```elisp
;; 将 ("egfx" . "https://emacs-gfx.github.io/packages/") 加入 package-archives 后：
M-x package-refresh-contents RET
M-x package-install RET egaf-mesh RET        ;; 自动安装 egfx + egaf + egfx-mesh + egaf-mesh
M-x egfx-install-all-native RET              ;; 一键下载经 SHA-256 校验的 egfx 与 egfx-meshd
```

安装完成后直接启动：

```elisp
M-x egaf-mesh-sidebar   ;; 打开多机持久工作区侧边栏
M-x egfx-mesh-shell     ;; 直接打开 120 FPS GPU 持久终端
M-x egfx-mesh-find-file ;; 用 Dired 或 find-file 打开 /mesh:<host>:<path>
```

### 从源码编译 `egfx-meshd`（可选）

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make -C packages/egfx-mesh/kernel
```
