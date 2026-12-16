# egfx-mesh

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egfx-mesh/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `packages/egfx-mesh/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**`egfx-mesh`** 是面向原版 **GNU Emacs 29.1+** 的多机持久工作区运行时，由跨平台常驻 Rust 守护内核 **`egfx-meshd`**（提供 5 平台预编译二进制）与 [`egfx`](https://github.com/emacs-gfx/egfx) 120 FPS 原生 GPU 终端渲染管线共同构成。

其核心架构将本机与多台远程 Linux/macOS 服务器上的**终端进程、文件系统、监听服务与主机遥测**收拢进独立于 Emacs UI 生命周期的持久会话网格，让跨主机开发具备与操作本机一致的流畅度与永久会话保活能力。

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-mesh.webp" alt="GNU Emacs 内运行的 egfx-mesh 120 FPS 持久 GPU 终端、原生 Dired 与 ace-window 跳窗透出" width="100%">
</p>
<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/mesh-04-remote-web-three-pane.webp" alt="左侧 lightos 侧栏、中间远程 Web 服务终端与右侧内置 egfx-browser 实时网页三栏同框" width="49%">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/mesh-06-cross-host-linux-monitor.webp" alt="egaf-monitor 监控远程 16 核 Linux 实时波形与 systemd 进程树" width="49%">
</p>

## 一、三层架构与核心能力

1. **守护进程解耦与免配置加密组网（`egfx-meshd` / `M-x egfx-mesh-connect`）**：
   - 会话生命周期由各节点的常驻守护内核独立托管；退出重启 Emacs、设备休眠或网络切换后重连，所有本机与远端会话原样恢复。
   - 输入任意 `user@host` 或 `~/.ssh/config` 主机别名即可自动探测远端系统架构、完成远端 `egfx-meshd` 自举，并建立加密局域网 P2P 直连通道（UDP 受限时自动无缝回退 SSH 隧道）。
2. **三大跨主机核心原语的原生统一**：
   - **120 FPS 原生 GPU 持久终端（`M-x egfx-mesh-shell`）**：基于 Metal / Direct3D 11 / Vulkan 硬件字形渲染与光标锚定系统原生中文输入法，直接运行在 Emacs 单一事件循环内，完整保留 `C-c` / `C-x` 前缀键、实时换主题与 `ace-window` / `avy` 跳窗角标。
   - **零阻塞统一远程文件系统（`/mesh:<host>:<path>` / `M-x egfx-mesh-find-file`）**：注册为标准 Emacs 文件名处理器，直接承载原生 `Dired`、常规文件 buffer 与远端流式检索（`M-x egfx-mesh-rg`）；底层通过常驻通道、本地影子缓存与异步 Blake2b 原子 CAS 校验写回消除主线程 I/O 阻塞，遇到并发修改自动拉起 `ediff` 三路合并。
   - **远端 Web 服务自动发现与端口映射（`M-x egfx-mesh-forward`）**：实时感知远端节点监听的 HTTP 服务端口，按需建立本地 `127.0.0.1` 转发并在同帧 `egfx-browser` 内并排预览。
3. **跨主机 EGAF 应用数据总线**：向 [`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh) 与 [`egaf-monitor`](https://github.com/emacs-gfx/egaf-monitor) 统一开放多节点状态、进程控制与实时遥测接口。

## 二、安装方式（免装 Rust 工具链）

### 方式一：egfx 归档源一键安装（推荐）

macOS（`arm64` / `x86_64`）、Linux（`x86_64` / `arm64`）、Windows（`x86_64`）5 平台预编译 `egfx-meshd` 由 `M-x egfx-install-all-native` 自动下载并做 SHA-256 校验：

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

## 三、核心命令速查

| 命令 | 说明 |
| --- | --- |
| `M-x egfx-mesh` | 唤出单页多机总控调度面板 |
| `M-x egfx-mesh-connect` | 接入并自动自举一台远程主机（`user@host` 或 SSH 别名） |
| `M-x egfx-mesh-shell` | 在本机或远程主机新建/接回 120 FPS 持久 GPU 终端 |
| `M-x egfx-mesh-find-file` | 用标准 `Dired` 或普通文件 buffer 打开 `/mesh:<host>:<path>` |
| `M-x egfx-mesh-rg` | 在目标主机上执行流式多核远程 `ripgrep` |
| `M-x egfx-mesh-forward` | 建立到本地 `127.0.0.1` 的远端服务端口转发 |

常驻图形化侧边栏与多机工作台请搭配 **[`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh)**（`M-x egaf-mesh-sidebar`）使用。

## 参考文档

- 中文手册：[https://emacs-gfx.github.io/zh-cn/egfx-mesh/](https://emacs-gfx.github.io/zh-cn/egfx-mesh/)
