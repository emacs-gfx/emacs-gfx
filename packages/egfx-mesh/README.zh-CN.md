# egfx-mesh

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egfx-mesh/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `packages/egfx-mesh/` 目录。提交 Issue 或 PR 请前往 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**`egfx-mesh`** 是面向原版 **GNU Emacs 29.1+** 的多机持久工作区内核，由 Rust 守护进程 **`egfx-meshd`**（提供 5 平台预编译二进制）与 [`egfx`](https://github.com/emacs-gfx/egfx) 120 FPS 原生 GPU 终端共同驱动。

它把以往碎片化的 `vterm` + `tmux` + `TRAMP` + 手工 `ssh -L` 端口转发收进同一套持久会话层，覆盖本机与多台远程 Linux/macOS 主机。

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-mesh.webp" alt="GNU Emacs 内运行的 egfx-mesh 120 FPS 持久 GPU 终端、原生 Dired 与 ace-window 跳窗透出" width="100%">
</p>

## 核心特性

- **重开 Emacs 不丢现场的 120 FPS 持久 GPU 终端（`M-x egfx-mesh-shell`）**：基于 Metal / Direct3D 11 / Vulkan 硬件字形渲染，支持光标锚定的系统原生中文输入法；共享 Emacs 单一事件循环，`C-c`、`which-key`、实时换主题与 `ace-window` / `avy` 跳窗角标全部直接透出；PTY 托管在 `egfx-meshd`，关掉 Emacs、电脑休眠或切网重连后屏幕现场原封不动接回。
- **零卡顿 `/mesh:<host>:<path>` 原生 Emacs Dired（`M-x egfx-mesh-find-file`）**：直接用标准 `Dired` 与普通文件 buffer 编辑远程文件，底层走常驻通道 + 本地影子缓存 + 异步 Blake2b CAS 原子写回（并发冲突自动拉起 `ediff`），彻底告别 TRAMP 阻塞假死。
- **流式远程搜索（`M-x egfx-mesh-rg`）**：通过持久通道流式拉回远程 `ripgrep` 搜索结果，直接接入 Emacs 跳转。
- **免手工部署 SSH/P2P 组网（`M-x egfx-mesh-connect`）**：输入 `user@host` 或 `~/.ssh/config` 别名自动探测架构、自举拉起 `egfx-meshd` 并优先走加密局域网 P2P（不通则自动回退 SSH 隧道），自动发现远端 HTTP 端口并一键本地转发。
- **跨主机 EGAF 应用底座**：为 [`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh) 与 [`egaf-monitor`](https://github.com/emacs-gfx/egaf-monitor) 提供统一多机状态与遥测总线。

## 安装方式

### 方式一：egfx 归档源一键安装（推荐，无需装 Rust 工具链）

macOS（`arm64` / `x86_64`）、Linux（`x86_64` / `arm64`）、Windows（`x86_64`）5 平台预编译 `egfx-meshd` 由 `M-x egfx-install-all-native` 自动下载并校验：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-mesh RET        ;; 一并安装 egfx / egaf / egfx-mesh / egaf-mesh
;; M-x egfx-install-all-native RET              ;; 一键下载预编译 egfx 与 egfx-meshd
```

### 方式二：从源码编译

```sh
git clone https://github.com/emacs-gfx/egfx.git
git clone https://github.com/emacs-gfx/egfx-mesh.git
make -C egfx/native
make -C egfx-mesh/kernel
```

```elisp
(add-to-list 'load-path "/path/to/egfx")
(add-to-list 'load-path "/path/to/egfx-mesh")
(require 'egfx-mesh)
```

## 常用命令

| 命令 | 说明 |
| --- | --- |
| `M-x egfx-mesh-connect` | 接入并自动自举一台远程主机（`user@host` 或 SSH 别名） |
| `M-x egfx-mesh-shell` | 在本机或远程主机新建/接回 120 FPS 持久 GPU 终端 |
| `M-x egfx-mesh-find-file` | 用标准 `Dired` 或普通 buffer 打开 `/mesh:<host>:<path>` |
| `M-x egfx-mesh-rg` | 在已连接主机上执行流式远程 `ripgrep` |
| `M-x egfx-mesh-forward` | 建立到本地 `127.0.0.1` 的远端端口转发 |

如需常驻多机工作区侧边栏，搭配 **[`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh)**（`M-x egaf-mesh-sidebar`）使用。

## 参考文档

- 中文手册：[https://emacs-gfx.github.io/zh-cn/egfx-mesh/](https://emacs-gfx.github.io/zh-cn/egfx-mesh/)
