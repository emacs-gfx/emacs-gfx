---
title: 简介与快速安装
description: Emacs GFX 生态概览、egfx 归档源一键安装、5 平台预编译产物与源码编译步骤。
---

**Emacs GFX（`egfx`）** 是面向原版 **GNU Emacs 29.1+** 的原生图形与应用运行时体系。在不修改 Emacs C 源码、零外部 UI 框架依赖、全程零 OpenGL 的前提下，它将系统由底向上构建为三个清晰的递进层次：

1. **原生硬件微内核层（`egfx`、`egfx-audio`、`egfx-wgpu`）**：直接调度三端现代原生 GPU 管线、系统子视图容器与低延迟音频输出，提供静息 0% CPU、交互按需 60/120 FPS 的硬件合成底座。
2. **核心运行时框架层（`egaf`、`egfx-mesh`）**：向上提供纯 Elisp 声明式桌面 GUI 框架 **EGAF**（通过空间文本画布同构与无头可编程总线无缝继承 Emacs 生态）与跨主机持久会话内核 **`egfx-mesh`**（统一管理本机与远端主机的持久终端、文件系统与网络服务）。
3. **原生应用与游戏生态层（`apps/*`、`games/*`）**：在同一套底座上交付多机工作台（`egaf-mesh`）、跨主机活动监视器（`egaf-monitor`）、全市场行情与期权投研台（`egaf-market`）、原生 WebView 浏览器（`egfx-browser`）、Telegram 桌面客户端（`egaf-telegram`）、桌面音乐客户端（`egaf-ncm`）、免登录开放播客客户端（`egaf-podcast`）与 60 FPS 游戏套件（`egfx-arcade` 等）。

三端底层图形与音频栈如下：

| 平台 | 原生 GPU 管线 | 字体与图像解码 | 原生浏览器引擎（`egfx-browser`） | 原生音频（`egfx-audio`） |
| --- | --- | --- | --- | --- |
| **macOS** | Cocoa + Metal（`CAMetalLayer`） | CoreText + ImageIO（sRGB） | `WKWebView`（`WebKit.framework`） | CoreAudio（`AudioQueue`） |
| **Windows** | Direct3D 11 / 12 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2`（纯 C COM） | WinMM（`waveOut`） |
| **Linux** | Vulkan 1.0+ WSI（X11 / Wayland，兼容 GTK4 与 GTK3） | 运行时 `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK`（运行时 `dlopen`） | PulseAudio（`dlopen`） |

## 仓库包清单与独立投影仓

开发在 [`emacs-gfx/emacs-gfx`](https://github.com/emacs-gfx/emacs-gfx) 主仓统一维护，按安装边界自动投影到只读独立仓库：

### 通用基础设施层（`packages/`）

- **[`egfx`](https://github.com/emacs-gfx/egfx)**：纯 Elisp 60/120 FPS GPU 交互画布（`egfx-canvas`）、保留式 SDF 场景引擎（`egfx-scene-apply`）、内置 120 FPS GPU 终端（`egfx-term`）、系统原生中文输入法锚定、浮动子 frame 实时挖洞遮挡（`ace-window` / `avy`）、相对鼠标锁定、原生手柄、`< 1 ms` 管道事件、版本化 C Provider ABI（`egfx_abi.h` v3）与预编译产物一键下载器（`egfx-install-all-native`）。
- **[`egaf`](https://github.com/emacs-gfx/egaf)**：五层声明式 GPU 应用框架，提供 OKLCH 宿主主题融合、**空间文本画布同构（`egaf-dom`）**（免适配支持 `isearch` / `swiper` / `avy` / `C-x C-q` 原位编辑）与无头 Elisp 编程接口（`egaf-emacs`）。详见 [EGAF 手册](/zh-cn/egaf/)。
- **[`egfx-mesh`](https://github.com/emacs-gfx/egfx-mesh)**：基于 Rust `egfx-meshd`（已提供 5 平台预编译二进制）的多机持久工作区内核，提供重开 Emacs 不丢现场的 120 FPS 终端、零卡顿 `/mesh:` 原生 Dired 与 SSH/P2P 免手工部署自举。详见 [egfx-mesh 手册](/zh-cn/egfx-mesh/)。
- **[`egfx-audio`](https://github.com/emacs-gfx/egfx-audio)**：零外部依赖跨平台低延迟 PCM 与 32 声道 BGM/SFX 混音器（CoreAudio / WinMM / PulseAudio）。
- **[`egfx-wgpu`](https://github.com/emacs-gfx/egfx-wgpu)**：零拷贝 Rust `wgpu` 直连 GPU 管线，支持 WGSL 热重载、PNG 纹理、16K 硬件实例化 2D Sprite 合批、3D 深度网格、非阻塞呈现与 CRT/Bloom/Vignette 全屏后处理。

### 独立应用层（`apps/`）

- **[`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh)**：左右可停靠的多机持久工作区侧边栏（`M-x egaf-mesh-sidebar`）与全窗工作台（`M-x egaf-mesh`）。
- **[`egaf-monitor`](https://github.com/emacs-gfx/egaf-monitor)**：跨主机自适应桌面活动监视器（`M-x egaf-monitor` 与侧栏 `M-x egaf-monitor-sidebar`），覆盖本机与远端进程、内存、磁盘、网络与 Emacs 内部状态。
- **[`egaf-market`](https://github.com/emacs-gfx/egaf-market)**：全市场行情与期权投研台（`M-x egaf-market` 与侧栏 `M-x egaf-market-sidebar`），覆盖沪深港美 F5 看盘画线、多因子与可转债选股、F9 深度资料与多股 PK、全市场期权 T 链、宏观国债利差与独立实盘持仓记账。
- **[`egaf-ncm`](https://github.com/emacs-gfx/egaf-ncm)**：网易云音乐 3.x 原生 GPU 桌面客户端（`M-x egaf-ncm`）、迷你侧边栏、无头 Elisp API、`transient` 面板、`mode-line` 实时歌词与无损 `mpv` 播放。
- **[`egaf-podcast`](https://github.com/emacs-gfx/egaf-podcast)**：免登录开放协议原生 GPU 桌面播客客户端（`M-x egaf-podcast` 与侧栏 `M-x egaf-podcast-sidebar`），支持标准 RSS / Podcasting 2.0 / OPML 2.0、双语公开目录检索、Apple Podcasts 与小宇宙公开链接直解、SQLite WAL 媒体库与收听统计、对称矢量声波进度条、`mpv` 静音跳过与人声增强、富文本节目简介与逐字稿、Org 时间戳摘录。
- **[`egaf-telegram`](https://github.com/emacs-gfx/egaf-telegram)**：基于官方 TDLib（`libtdjson`）的亚毫秒级 60/120 FPS 原生 GPU Telegram 桌面客户端（`M-x egaf-telegram` 与侧栏 `M-x egaf-telegram-sidebar`），支持首帧 `ui-cache.eld` 瞬时水合、全视口媒体画廊与 24 FPS 窗内 GPU 视频播放、二维码/手机号/两步验证登录、SOCKS5 / HTTP / MTProto 代理测速、语音录制与波形、多文件拖拽相册、会话文件夹与超级群话题、行内翻译与语音转文字、Org `tg:` 链接及 Org / Markdown 导出。
- **[`egfx-browser`](https://github.com/emacs-gfx/egfx-browser)**：基于 `egfx` 纯原生子视图容器的跨平台原生 GUI 浏览器。

### 游戏生态层（`games/` → [`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)）

全部 6 个分层游戏包整体聚合投影到 **[`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)**：

- **`egfx-game`**（L1）：60 Hz 2D GPU 游戏框架（Sprite Atlas、Tiled `.tmj` 地图碰撞、粒子、JSON 存档、热重载、`M-x egfx-new-game`）、共享居中说明与改键弹窗（`K`），内置 *Starlight Meadow* 与 *Neon Survivors*。
- **`egfx-retro`**（L2）：原生 Libretro 复古主机宿主（12 个官方核心与 9 款开源作品一键安装）、4 路手柄、TIFF 存档缩略图与倒带。
- **`egfx-doom`**（L2）：原生 C 3D DOOM / *Freedoom* 射击宿主，含 Pointer Lock 鼠标转向、纯 C MUS/FM 音乐与 16 声道 DMX 音效、一键下载 *Freedoom* WAD。
- **`egfx-tyrian`**（L2）：零 SDL2 依赖纯 C 原生 **OpenTyrian** 纵版卷轴空战宿主，含真实 AdLib OPL2 FM 音频与一键数据包下载。
- **`egfx-bevy`**（L2）：零拷贝 Rust Bevy 0.15 ECS 3D 宿主，内置 *Prism Orbit* 与 Emacs 实时实体检视器。
- **`egfx-arcade`**（L3）：基于 `egaf` 构建的 **EGFX ARCADE** 26 款双语精选作品 GPU 封面墙启动器，含分类筛选、即时搜索、收藏统计与离线 WebGL2/WASM 运行器。

## 与 ETAF 的关系

Emacs GFX 完全独立于 [ETAF](https://etaf.top/zh-cn/)，面向全体 Emacs 用户（原版 Emacs、Doom Emacs、Spacemacs、Org-mode 与自定义包）。当 `egfx` 出现在 `load-path` 中时，ETAF 会以软可选方式接入 `egfx`，为组件画布、硬件解码视频和实时游戏提供 GPU 加速。

## 安装方式

### 方式一：egfx 归档源一键安装（推荐）

Emacs GFX 提供 egfx 归档源（兼容 `package.el`）：**[`https://emacs-gfx.github.io/packages/`](https://emacs-gfx.github.io/packages/)**。配合 `M-x egfx-install-all-native` 下载经 SHA-256 校验的预编译产物（含 `egfx-meshd`），全程无需本机安装 C 或 Rust 编译器：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
```

随后在 GUI Emacs 中执行：

```elisp
M-x package-refresh-contents
M-x package-install RET egaf-mesh RET      ;; 多机持久工作区（自动安装 egfx / egaf / egfx-mesh）
M-x package-install RET egaf-monitor RET   ;; 跨主机 GPU 活动监视器
M-x package-install RET egaf-market RET    ;; 全市场行情与期权投研台
M-x package-install RET egaf-ncm RET       ;; 网易云音乐 GPU 客户端
M-x package-install RET egaf-podcast RET   ;; 免登录开放协议 GPU 播客客户端
M-x package-install RET egaf-telegram RET  ;; 原生 GPU Telegram 桌面客户端
M-x package-install RET egfx-browser RET   ;; 原生浏览器
M-x package-install RET egfx-arcade RET    ;; 完整 60 FPS 游戏套件
M-x egfx-install-all-native                ;; 一键下载全部预编译动态模块与 egfx-meshd
```

`egfx-install-all-native` 按当前平台拉取预编译产物（macOS `arm64`/`x86_64`、Linux `x86_64`/`arm64`、Windows `x86_64`），校验 SHA-256 摘要（macOS 自动附带 ad-hoc 签名）后缓存到 `~/.cache/emacs-gfx/native/`。

### 方式二：从源码构建

检出 monorepo（贡献者推荐）或单独检出所需只读投影仓：

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
make check
```

在 Emacs 配置中加入按需加载入口：

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
```

#### 源码编译前置条件

- **macOS**：Xcode Command Line Tools（系统自带 `Metal.framework`、`CoreText`、`AudioToolbox` 与 `WebKit.framework`）。
- **Linux**：C11 编译器（`gcc` 或 `clang`）与 Emacs 29.1+ 头文件；Vulkan、Pango、GdkPixbuf、PulseAudio 与 WebKitGTK 均在运行时通过 `dlopen` 加载，无需安装图形 `-dev` 开发头文件包。
- **Windows**：MinGW-w64 `gcc` 与 Edge WebView2 Runtime（Windows 10/11 已预装）。
- **可选 Rust 包（`egfx-mesh`、`egfx-wgpu`、`egfx-bevy`）**：仅从源码编译时需安装 Rust `cargo` 工具链。

## 安装自检与常用入口

在 GUI Emacs 中运行自检命令，核对硬件 GPU 后端、屏幕缩放倍率、`< 1 ms` 管道唤醒、音频输出与动态模块状态：

```elisp
M-x egfx-doctor
M-x egfx-audio-doctor
M-x egfx-wgpu-doctor
M-x egfx-browser-doctor
M-x egaf-market-check-env
M-x egfx-retro-doctor
M-x egfx-doom-doctor
```

立即启动核心应用：

- `M-x egaf-mesh-sidebar`：打开多机持久工作区侧边栏
- `M-x egaf-monitor`：打开跨主机 GPU 活动监视器
- `M-x egaf-market`：打开全市场行情与期权投研台
- `M-x egaf-ncm`：打开网易云音乐 3.x GPU 桌面客户端
- `M-x egaf-podcast`：打开免登录开放协议 GPU 播客客户端
- `M-x egaf-telegram`：打开基于官方 TDLib 的原生 GPU Telegram 桌面客户端
- `M-x egfx-browser-open`：在 Emacs 窗口内用系统原生 WebView 打开任意网页
- `M-x egfx-arcade`：启动 **EGFX ARCADE** 封面墙游戏库

## 本地数据与缓存目录

| 数据类别 | 默认路径 | 配置变量 |
| --- | --- | --- |
| 预编译原生模块与 `egfx-meshd` 缓存 | `~/.cache/emacs-gfx/native/<pkg>/<ver>/` | `XDG_CACHE_HOME` |
| `egfx-browser` Profile 与 SQLite 库 | `~/.emacs.d/egfx-browser/profile/` | `egfx-browser-profile-directory` |
| `egfx-browser` 下载目录 | `~/Downloads/` | `egfx-browser-download-directory` |
| `egaf-market` 自选、实盘账本与本地快照 | `~/.emacs.d/egaf-market/` | `egaf-market-state-dir` |
| `egaf-podcast` SQLite WAL 订阅、单集与收听统计 | `~/.emacs.d/egaf-podcast/` | `egaf-podcast-state-dir` |
| `egaf-telegram` 独立 TDLib 数据库、媒体与本地设置 | `~/.emacs.d/egaf-telegram/` | `egaf-telegram-state-dir` |
| 游戏改键与 `egfx-game` 存档 | `~/.emacs.d/egfx-game/keybindings.json` | `egfx-game-keys-file` |
| Libretro ROM / 存档 / 系统文件 | `~/.emacs.d/egfx-retro/{roms,saves,system}/` | `egfx-retro-{roms,saves,system}-directory` |
| Freedoom WAD 与存档 | `~/.emacs.d/egfx-doom/{wads,saves}/` | `egfx-doom-{wads,saves}-directory` |
