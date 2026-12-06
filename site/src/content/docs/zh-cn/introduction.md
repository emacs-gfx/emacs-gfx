---
title: 简介与快速安装
description: Emacs GFX 生态概览、官方 ELPA 软件源一键安装、预编译原生模块与源码编译步骤。
---

**Emacs GFX（`egfx`）** 是面向原版 **GNU Emacs 29.1+** 的跨平台原生图形引擎与系统子视图容器宿主。

本组织下全部包仅依赖原版 GNU Emacs 29.1+，零外部 UI 框架依赖，全程零 OpenGL，三端原生图形与音频栈如下：

| 平台 | 原生 GPU 管线 | 字体与图像解码 | 原生浏览器引擎（`egfx-browser`） | 原生音频（`egfx-audio`） |
| --- | --- | --- | --- | --- |
| **macOS** | Cocoa + Metal（`CAMetalLayer`） | CoreText + ImageIO（sRGB） | `WKWebView`（`WebKit.framework`） | CoreAudio（`AudioQueue`） |
| **Windows** | Direct3D 11 / 12 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2`（纯 C COM） | WinMM（`waveOut`） |
| **Linux** | Vulkan 1.0+ WSI（X11 / Wayland，兼容 GTK4 与 GTK3） | 运行时 `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK`（运行时 `dlopen`） | PulseAudio（`dlopen`） |

## 仓库包清单与独立投影仓

开发在 [`emacs-gfx/emacs-gfx`](https://github.com/emacs-gfx/emacs-gfx) 主仓统一维护，按安装边界自动投影到 5 个只读独立仓库：

### 通用基础设施层（`packages/`）

- **[`egfx`](https://github.com/emacs-gfx/egfx)**：纯 Elisp 60 FPS GPU 交互画布（`egfx-canvas`）、保留式 SDF 场景引擎（`egfx-scene-apply`）、浮动子 frame 实时挖洞遮挡、相对鼠标锁定（Pointer Lock）、原生手柄、`< 1 ms` 管道事件、版本化 C Provider ABI（`egfx_abi.h` v3）与预编译模块下载器（`egfx-install-native`）。
- **[`egfx-audio`](https://github.com/emacs-gfx/egfx-audio)**：零外部依赖跨平台低延迟 PCM 与 32 声道 BGM/SFX 混音器（CoreAudio / WinMM / PulseAudio）。
- **[`egfx-wgpu`](https://github.com/emacs-gfx/egfx-wgpu)**：零拷贝 Rust `wgpu` 直连 GPU 管线，支持 WGSL 热重载、PNG 纹理、16K 硬件实例化 2D Sprite 合批、3D 深度网格、非阻塞呈现与 CRT/Bloom/Vignette 全屏后处理。

### 独立应用层（`apps/`）

- **[`egfx-browser`](https://github.com/emacs-gfx/egfx-browser)**：基于 `egfx` 纯原生子视图容器（`native-container` / `EGFX_GPU_NONE`）的跨平台原生 GUI 浏览器。

### 游戏生态层（`games/` → [`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)）

全部 5 个分层游戏包整体聚合投影到 **[`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)**：

- **`egfx-game`**（L1）：60 Hz 2D GPU 游戏框架（零每帧分配合批、Sprite Atlas、Tiled `.tmj` 地图碰撞、粒子、JSON 存档、热重载、`M-x egfx-new-game`）、共享居中说明弹窗与方向键优先改键（`K`），内置 3 世界像素平台跳跃游戏 *Starlight Meadow*。
- **`egfx-retro`**（L2）：原生 Libretro 复古主机宿主（`mGBA`、`Snes9x`、`FCEUmm`、`TIC-80`、`WASM-4`、`2048`），含一键核心与开源 GBA 作品安装（*Celeste Classic*、*Apotris*）、4 路手柄、TIFF 存档缩略图与倒带。
- **`egfx-doom`**（L2）：原生 C 3D DOOM / *Freedoom* 射击宿主，含 Pointer Lock 鼠标转向、原生手柄、16 声道 DMX 音效与一键下载 *Freedoom* WAD。
- **`egfx-bevy`**（L2）：零拷贝 Rust Bevy 0.15 ECS 3D 宿主，配套 Emacs 实时实体检视器。
- **`egfx-arcade`**（L3）：**EGFX ARCADE** 统一 GPU 封面墙启动器，提供一体式 62 px GPU 顶栏、分类筛选、即时搜索、收藏统计、基于可选 `egfx-browser` 的 WebGL2/WASM 运行器（内置纯 Elisp COOP/COEP 本地服务器）与全局静音隐藏。

## 与 ETAF 的关系

Emacs GFX 完全独立于 [ETAF](https://etaf.top/zh-cn/)，面向全体 Emacs 用户（原版 Emacs、Doom Emacs、Spacemacs、Org-mode 与自定义包）。当 `egfx` 出现在 `load-path` 中时，ETAF 会以软可选方式接入 `egfx`，为组件画布、硬件解码视频和实时游戏提供 GPU 加速。

## 安装方式

### 方式一：官方 ELPA 软件源一键安装（推荐）

Emacs GFX 提供官方 `package.el` ELPA 软件源：**[`https://emacs-gfx.github.io/packages/`](https://emacs-gfx.github.io/packages/)**。配合 `M-x egfx-install-native` 下载预编译原生模块，全程无需本机安装 C 或 Rust 编译器：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
```

随后在 GUI Emacs 中执行：

```elisp
M-x package-refresh-contents
M-x package-install RET egfx-browser RET   ;; 原生浏览器（自动安装 egfx）
M-x package-install RET egfx-arcade RET    ;; 完整游戏套件（自动拉齐依赖包）
M-x egfx-install-native                    ;; 一键下载预编译原生动态模块
```

`egfx-install-native` 按当前平台拉取预编译产物（macOS `arm64`/`x86_64`、Linux `x86_64`/`arm64`、Windows `x86_64`），校验 SHA-256 摘要（macOS 自动附带 ad-hoc 签名）后缓存到 `~/.cache/emacs-gfx/native/`。

### 方式二：从源码构建

检出 monorepo（贡献者推荐）或单独检出所需只读投影仓：

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make check
```

在 Emacs 配置中加入加载路径：

```elisp
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx")
(add-to-list 'load-path "/path/to/emacs-gfx/apps/egfx-browser")
(require 'egfx)
(require 'egfx-browser)

;; 可选：加载游戏生态套件
(dolist (dir '("packages/egfx-audio" "packages/egfx-wgpu"
               "games/egfx-game" "games/egfx-retro"
               "games/egfx-doom" "games/egfx-bevy" "games/egfx-arcade"))
  (add-to-list 'load-path (expand-file-name dir "/path/to/emacs-gfx")))
(require 'egfx-arcade)
```

#### 源码编译前置条件

- **macOS**：Xcode Command Line Tools（系统自带 `Metal.framework`、`CoreText`、`AudioToolbox` 与 `WebKit.framework`）。
- **Linux**：C11 编译器（`gcc` 或 `clang`）与 Emacs 29.1+ 头文件；Vulkan、Pango、GdkPixbuf、PulseAudio 与 WebKitGTK 均在运行时通过 `dlopen` 加载，无需安装图形 `-dev` 开发头文件包。
- **Windows**：MinGW-w64 `gcc` 与 Edge WebView2 Runtime（Windows 10/11 已预装）。
- **可选 Rust 包（`egfx-wgpu`、`egfx-bevy`）**：从源码编译时需安装 Rust `cargo` 工具链。

## 安装自检与交互演示

在 GUI Emacs 中运行自检命令，核对硬件 GPU 后端、屏幕缩放倍率、`< 1 ms` 管道唤醒、音频输出与动态模块状态：

```elisp
M-x egfx-doctor
M-x egfx-audio-doctor
M-x egfx-wgpu-doctor
M-x egfx-browser-doctor
M-x egfx-retro-doctor
M-x egfx-doom-doctor
```

立即运行交互演示：

- `M-x egfx-hero-showcase`（位于 `packages/egfx/examples/egfx-hero-showcase.el`）：官网首页同款可拖拽节点图与 60 FPS GPU 频谱
- `M-x egfx-browser-open`：在 Emacs 窗口内用系统原生 WebView 打开任意网页
- `M-x egfx-arcade`：启动 **EGFX ARCADE** 封面墙游戏库

## 本地数据与缓存目录

| 数据类别 | 默认路径 | 配置变量 |
| --- | --- | --- |
| 预编译原生模块缓存 | `~/.cache/emacs-gfx/native/<pkg>/<ver>/` | `XDG_CACHE_HOME` |
| `egfx-browser` Profile 与 SQLite 库 | `~/.emacs.d/egfx-browser/profile/` | `egfx-browser-profile-directory` |
| `egfx-browser` 下载目录 | `~/Downloads/` | `egfx-browser-download-directory` |
| 游戏改键与 `egfx-game` 存档 | `~/.emacs.d/egfx-game/keybindings.json` | `egfx-game-keys-file` |
| Libretro ROM / 存档 / 系统文件 | `~/.emacs.d/egfx-retro/{roms,saves,system}/` | `egfx-retro-{roms,saves,system}-directory` |
| Freedoom WAD 与存档 | `~/.emacs.d/egfx-doom/{wads,saves}/` | `egfx-doom-{wads,saves}-directory` |
