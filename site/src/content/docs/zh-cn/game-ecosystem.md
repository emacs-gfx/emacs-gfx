---
title: 游戏生态与 Arcade 聚合大厅
description: 面向 GNU Emacs 的原生 GPU 游戏引擎、音频混音器、四大内容源、统一封面墙大厅与预编译分发体系。
---

Emacs GFX 为原版 **GNU Emacs 29.1+** 提供完整的跨平台原生游戏生态，三端直连系统现代图形栈（macOS Metal、Windows Direct3D 11 / 12、Linux Vulkan），支持 60 FPS 硬件渲染、原生低延迟音频与原生手柄，全程零 OpenGL。

## 四层生态架构

| 层级 | 核心包 | 职责 |
| --- | --- | --- |
| **L0 图形内核** | `egfx` | 原生 GPU 合成器、子视图容器、相对位移 Pointer Lock、原生手柄（`GCController` / `XInput` / Linux `evdev`）、`< 1 ms` 管道事件、`egfx_abi.h` v3 与 `egfx-install-native` 预编译下载器。 |
| **L1 通用引擎** | `egfx-audio`、`egfx-wgpu`、`egfx-game` | 零外部依赖 32 声道 BGM/SFX 混音器（CoreAudio / WinMM / PulseAudio）；Rust `wgpu` 2.0 直连 GPU 管线（PNG 纹理、16K 硬件实例化 2D Sprite Batch、3D 深度网格、CRT/Bloom/Vignette 全屏后处理）；通用 60 Hz Elisp 游戏开发框架。 |
| **L2 四大内容源** | `egfx-retro`、`egfx-webgame`、`egfx-doom`、`egfx-bevy`、`egfx-platformer` | 四条互不冲突的内容供给路线，让成熟引擎与海量现有游戏直接进入 Emacs 窗口。 |
| **L3 统一大厅** | `egfx-arcade` | GPU 渲染响应式封面墙，聚合全部四大内容源，提供分类筛选、搜索、收藏、游玩历史、手柄导航与一键老板键。 |

## 四大内容源

### 1. 复古主机与幻想机（`egfx-retro`）

通过 `egfx_abi.h` v3 与 `egfx-audio` 在 Emacs 窗口内直接托管标准 **Libretro** 核心：

- **一键安装核心与开源游戏**：直接拉取 Libretro 官方 Buildbot 核心（`mGBA`、`Snes9x`、`FCEUmm`、`TIC-80`、`WASM-4`、`2048`）与合法开源卡带（如 *Celeste Classic GBA*、*WASM-4 Antcopter / Watris / Snake / Minesweeper*、*TIC-80 Bunny*）。
- **主机级体验**：支持 4 路原生手柄、带 TIFF 可视化缩略图的即时存档槽位，内置 C 内存环形倒带缓冲。

### 2. HTML5、WebGL2、WASM 与 PICO-8（`egfx-webgame`）

基于无边框原生 WebView（`WKWebView` / `WebView2` / `WebKitGTK`）直接运行网页游戏、Godot 4 / Unity WebGL 导出包与 PICO-8 网页作品：

- **内置纯 Elisp COOP/COEP 本地服务器**：在 `127.0.0.1` 自动附带 `Cross-Origin-Opener-Policy: same-origin`、`Cross-Origin-Embedder-Policy: require-corp` 与 `application/wasm` 响应头，开箱启用 `SharedArrayBuffer` 与多线程 WASM。

### 3. 原生 C / Rust 成熟引擎（`egfx-doom`、`egfx-bevy`）

以零回读拷贝方式直接挂载成熟 C 与 Rust 3D 引擎：

- **`egfx-doom`**：基于可移植 `doomgeneric` 的原生 3D FPS 引擎，集成相对鼠标转向（Pointer Lock）、原生手柄、16 声道 DMX 数字音效（经 `egfx-audio`），支持一键下载 *Freedoom Phase 1* 开源 WAD。
- **`egfx-bevy`**：链接真实 **Bevy 0.15 ECS**（`World` / `Schedule` / `Query`）与 `egfx-wgpu-core` Rust `rlib`，零拷贝输出 3D Metal / D3D12 / Vulkan 画面，配套侧边窗口 `*egfx-bevy ECS Inspector*` 实时查看世界实体并从 Elisp 动态生成 3D 物体。

### 4. Emacs 实时热重载 60 FPS GPU 游戏（`egfx-game`、`egfx-platformer`）

用 Emacs Lisp 配合硬件实例化 Sprite Batch、Tiled `.tmj` 关卡与 GPU 后处理直接写 60 FPS 游戏，保存文件即实时热重载生效。开发教程见 [用 `egfx-game` 开发 GPU 游戏](/zh-cn/egfx-game/)，运行 `M-x egfx-platformer-play` 可直接试玩内置的 Kenney CC0 像素平台跳跃示范游戏。

## 统一游戏大厅（`egfx-arcade`）

通过统一 GPU 封面墙浏览、安装并启动全部四个来源的作品：

```elisp
M-x egfx-arcade
```

- **全方式导航**：支持方向键 / `hjkl`、鼠标悬停点击滚轮、原生手柄十字键 + `A` 启动 / `B` 返回。
- **管理能力**：按来源分类过滤（全部、已安装、收藏、复古主机、WebGL、原生 3D、Elisp GPU）、标题与标签即时检索，本地 JSON 持久记录收藏与游玩次数。
- **全局老板键**：调用 `egfx-arcade-boss-key` 一键静音、暂停全部活动游戏渲染并将游戏 buffer 切回代码窗口。

## 零编译环境预编译分发

全部 7 个原生动态模块（`egfx`、`egfx-audio`、`egfx-wgpu`、`egfx-browser`、`egfx-retro`、`egfx-doom`、`egfx-bevy`）均已纳入 `native-modules.yml` 三端 CI 矩阵（macOS `arm64` + `x86_64`、Linux `x86_64` + `arm64`、Windows `x86_64`），编译后自动执行 `module-load` 冒烟校验并产出 SHA-256 清单。

未安装 C / Rust 编译器的用户可直接在 Emacs 内一键拉取预编译模块：

```elisp
M-x egfx-install-native
```

下载产物经 SHA-256 校验（macOS 自动附带 ad-hoc 签名）后缓存到 `~/.cache/emacs-gfx/native/<package>/<version>/`。
