---
title: 简介与快速安装
description: Emacs GFX 生态概览、三端原生图形后端与源码安装步骤。
---

**Emacs GFX（`egfx`）** 是面向原版 **GNU Emacs 29.1+** 的跨平台原生图形引擎与系统子视图容器宿主。

本组织下全部包仅依赖原版 GNU Emacs 29.1+，零外部 UI 框架依赖，全程零 OpenGL，三端原生图形栈如下：

| 平台 | 原生 GPU 管线 | 字体与图像解码 | 原生浏览器引擎（`egfx-browser`） |
| --- | --- | --- | --- |
| **macOS** | Cocoa + Metal（`CAMetalLayer`） | CoreText + ImageIO（sRGB） | `WKWebView`（`WebKit.framework`） |
| **Windows** | Direct3D 11 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2`（纯 C COM） |
| **Linux** | Vulkan 1.0+ WSI（X11 / Wayland，兼容 GTK4 与 GTK3） | 运行时 `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK`（运行时 `dlopen`） |

## 仓库包清单

### 核心与引擎层（`packages/`）

- **[`egfx`](https://github.com/emacs-gfx/egfx)**：纯 Elisp 60 FPS GPU 交互画布（`egfx-canvas`）、保留式 SDF 场景引擎（`egfx-scene-apply`）、浮动子 frame 实时挖洞遮挡、相对鼠标锁定（Pointer Lock）、原生手柄、`< 1 ms` 管道事件、版本化 C Provider ABI（`egfx_abi.h` v3）与一键预编译下载器（`egfx-install-native`）。
- **[`egfx-audio`](https://github.com/emacs-gfx/egfx-audio)**：零外部依赖跨平台低延迟 PCM 与 32 声道 BGM/SFX 混音器（CoreAudio / WinMM / PulseAudio）。
- **[`egfx-wgpu`](https://github.com/emacs-gfx/egfx-wgpu)**：零拷贝 Rust `wgpu` 2.0 直连 GPU 管线，支持 WGSL 热重载、PNG 纹理、16K 硬件实例化 2D Sprite Batch、3D 深度网格与 CRT/Bloom/Vignette 全屏后处理。
- **[`egfx-game`](https://github.com/emacs-gfx/egfx-game)**：L1 通用 60 Hz GPU 游戏开发框架，内置 Sprite Atlas、Tiled `.tmj` 地图碰撞、粒子、JSON 存档、保存即热重载与 `M-x egfx-new-game` 项目脚手架。

### 应用与游戏运行层（`apps/` 与 `games/`）

- **[`egfx-browser`](https://github.com/emacs-gfx/egfx-browser)**：基于 `egfx` 纯原生子视图容器（`native-container` / `EGFX_GPU_NONE`）的跨平台原生 GUI 浏览器。
- **[`egfx-arcade`](https://github.com/emacs-gfx/egfx-arcade)**：统一 GPU 封面墙游戏大厅，聚合全部四大内容源，支持搜索、收藏、手柄导航与全局老板键。
- **[`egfx-retro`](https://github.com/emacs-gfx/egfx-retro)**：原生 Libretro 复古主机与幻想机宿主（`mGBA`、`Snes9x`、`FCEUmm`、`TIC-80`、`WASM-4`、`2048`），含一键核心/卡带安装、4 路手柄、TIFF 存档缩略图与倒带。
- **[`egfx-webgame`](https://github.com/emacs-gfx/egfx-webgame)**：无边框 WebGL2 / WASM / PICO-8 运行器，内置纯 Elisp COOP/COEP 本地服务器。
- **[`egfx-doom`](https://github.com/emacs-gfx/egfx-doom)**、**[`egfx-bevy`](https://github.com/emacs-gfx/egfx-bevy)**、**[`egfx-platformer`](https://github.com/emacs-gfx/egfx-platformer)**：原生 C 3D FPS（*Freedoom* / *DOOM*）、零拷贝 Rust Bevy 0.15 ECS 3D 宿主与实时检视器、Kenney CC0 像素平台跳跃游戏。

## 与 ETAF 的关系

Emacs GFX 完全独立于 [ETAF](https://etaf.top/zh-cn/)，面向全体 Emacs 用户（原版 Emacs、Doom Emacs、Spacemacs、Org-mode 与自定义包）。当 `egfx` 出现在 `load-path` 中时，ETAF 会以软可选方式接入 `egfx`，为组件画布、硬件解码视频和实时游戏提供 GPU 加速。

## 快速安装

检出 monorepo（开发推荐）或单独检出所需包仓库：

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
```

### 编译前置条件

- **macOS**：Xcode Command Line Tools（系统自带 `Metal.framework`、`CoreText` 与 `WebKit.framework`）。
- **Linux**：C11 编译器（`gcc` 或 `clang`）与 Emacs 29.1+ 头文件；Vulkan、Pango、GdkPixbuf 与 WebKitGTK 均在运行时通过 `dlopen` 加载，无需安装图形 `-dev` 开发头文件包。
- **Windows**：MinGW-w64 `gcc` 与 Edge WebView2 Runtime（Windows 10/11 已预装）。

### 安装自检

在 GUI Emacs 中运行：

```elisp
M-x egfx-doctor
M-x egfx-browser-doctor
```

两条命令会检查硬件 GPU 后端、屏幕缩放倍率、`< 1 ms` 管道唤醒与动态模块就绪状态。
