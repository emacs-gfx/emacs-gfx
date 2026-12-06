---
title: 游戏生态与 EGFX ARCADE
description: 面向 GNU Emacs 的原生 GPU 游戏引擎、音频混音器、四大内容源、EGFX ARCADE 封面墙启动器与预编译分发体系。
---

Emacs GFX 为原版 **GNU Emacs 29.1+** 提供完整的跨平台原生游戏生态，三端直连系统现代图形栈（macOS Metal、Windows Direct3D 11 / 12、Linux Vulkan），支持 60 FPS 硬件渲染、原生低延迟音频与原生手柄，全程零 OpenGL。

## 四层生态架构

| 层级 | 核心包 | 职责 |
| --- | --- | --- |
| **L0 纯底层底座（`packages/`）** | `egfx`、`egfx-audio`、`egfx-wgpu` | 与游戏无关的通用基础设施：原生 GPU 合成器、子视图容器、焦点接管（`egfx-grab-focus`）、Pointer Lock、原生手柄、32 声道混音器与 Rust `wgpu` 2.0 后端。 |
| **L1 游戏公共底座（`games/`）** | `egfx-game` | 纯 Elisp 游戏公共层：居中浮动 child-frame 玩法说明弹窗（`egfx-game-guide-show`）、注册制方向键优先改键引擎（`egfx-game-keys-register` / `egfx-game-keys-customize`）、60 Hz 2D 游戏引擎（按需加载 `egfx-wgpu` 与 `egfx-audio`），内置 3 世界作品 *Starlight Meadow*（`egfx-game-starlight-play`）。 |
| **L2 正交原生后端（`games/`）** | `egfx-retro`、`egfx-doom`、`egfx-bevy` | 三套互不依赖的原生 C / Rust 引擎宿主，各自携带独立动态库并向 `egfx-game` 注册按键与玩法信息。 |
| **L3 统一大厅（`games/`）** | `egfx-arcade` | **EGFX ARCADE** 全窗口 16:9 封面墙启动器：一体式 GPU 顶栏、基于可选 `egfx-browser` 的 WebGL/HTML5 托管器（含 COOP/COEP 本地服）、收藏统计与全局静音隐藏。 |

## 四大内容源

### 1. 复古主机与幻想机（`egfx-retro`）

通过 `egfx_abi.h` v3 与 `egfx-audio` 在 Emacs 窗口内直接托管标准 **Libretro** 核心：

- **一键安装核心与精选掌机作品**：直接拉取 Libretro 官方 Buildbot 核心（`mGBA`、`Snes9x`、`FCEUmm`、`TIC-80`、`WASM-4`、`2048`）与精选开源 GBA 作品（*Celeste Classic* 与 *Apotris*），支持鼠标与指针输入扩展。
- **主机级体验**：支持 4 路原生手柄、带 TIFF 可视化缩略图的即时存档槽位，内置 C 内存环形倒带缓冲。

### 2. HTML5、WebGL2 与 WASM（`egfx-arcade-webgame-*`）

内置在 `egfx-arcade` 中，基于可选 `egfx-browser` 的无边框原生 WebView（`WKWebView` / `WebView2` / `WebKitGTK`）直接运行网页游戏与本地离线包：

- **内置纯 Elisp COOP/COEP 本地服务器**：在 `127.0.0.1` 自动附带 `Cross-Origin-Opener-Policy: same-origin`、`Cross-Origin-Embedder-Policy: require-corp` 与 `application/wasm` 响应头，开箱启用 `SharedArrayBuffer` 与多线程 WASM。

### 3. 原生 C / Rust 成熟引擎（`egfx-doom`、`egfx-bevy`）

以零回读拷贝方式直接挂载成熟 C 与 Rust 3D 引擎：

- **`egfx-doom`**：基于可移植 `doomgeneric` 的原生 3D FPS 引擎，集成相对鼠标转向（Pointer Lock）、原生手柄、16 声道 DMX 数字音效（经 `egfx-audio`），支持一键下载 *Freedoom Phase 1* 开源 WAD。
- **`egfx-bevy`**：链接真实 **Bevy 0.15 ECS**（`World` / `Schedule` / `Query`）与 `egfx-wgpu-core` Rust `rlib`，零拷贝输出 3D Metal / D3D12 / Vulkan 画面，配套侧边窗口 `*egfx-bevy ECS Inspector*` 实时查看世界实体并从 Elisp 动态生成 3D 物体。

### 4. Emacs 实时热重载 60 FPS GPU 游戏（`egfx-game`）

用 Emacs Lisp 配合硬件实例化 Sprite Batch、Tiled `.tmj` 关卡与 GPU 后处理直接写 60 FPS 游戏，保存文件即实时热重载生效。开发教程见 [用 `egfx-game` 开发 GPU 游戏](/zh-cn/egfx-game/)，运行 `M-x egfx-game-starlight-play` 可直接畅玩内置 3 大主题世界（阳光草甸、暮色峡谷、星光雪峰）的 Kenney CC0 像素平台跳跃游戏 *Starlight Meadow*。

## EGFX ARCADE（`egfx-arcade`）

全部 5 个游戏包（`egfx-game`、`egfx-retro`、`egfx-doom`、`egfx-bevy`、`egfx-arcade`）聚合投影在 **[`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)**。运行 `M-x egfx-arcade` 即可在 16:9 封面墙中浏览、安装并启动 10 款离线与网页作品（*Starlight Meadow*、*Freedoom: Phase 1*、*Celeste Classic*、*Apotris*、*Slow Roads*、*Townscaper*、*shapez*、*TETR.IO*、*Lichess*、*2048*）：

```elisp
M-x egfx-arcade
```

- **一体式 GPU 顶栏与底部详情栏**：顶部 62 px GPU 导航栏集成 `EGFX ARCADE` 标识、实时带计数的分段筛选（`全部` / `本地` / `网页` / `收藏`）、带清除按钮的交互搜索框（`/`）与 `按键` / `隐藏` 快捷操作；底部详情栏常驻展示当前选中作品的简介、按键、收藏切换与启动按钮。
- **开箱直入与按需说明**：点击启动后直接进入游戏画面并即时响应方向键与跳跃，无启动弹窗遮挡；游玩中随时按 `?` 呼出居中说明弹窗，按 `ESC` 归还键盘焦点给 Emacs。
- **方向键优先与注册制改键**：所有本地引擎（`egfx-game`、`egfx-retro`、`egfx-doom`）向 `egfx-game-keys` 注册默认方向键方案，按 `K`（或 `M-x egfx-game-keys-customize`）打开居中改键弹窗，改完立即生效并持久化到 `~/.emacs.d/egfx-game/keybindings.json`。
- **全局静音隐藏**：按 `B`（`egfx-arcade-boss-key`）或点击右上角 `隐藏`，即可静音并暂停所有运行中的游戏并切回代码 buffer。

## 官方 ELPA 源与预编译分发

全部 7 个原生动态模块（`egfx`、`egfx-audio`、`egfx-wgpu`、`egfx-browser`、`egfx-retro`、`egfx-doom`、`egfx-bevy`）均已纳入 `native-modules.yml` 三端 CI 矩阵（macOS `arm64` + `x86_64`、Linux `x86_64` + `arm64`、Windows `x86_64`），编译后自动执行 `module-load` 冒烟校验并产出 SHA-256 清单。

未安装 C / Rust 编译器的用户可直接从官方 ELPA 软件源安装并一键拉取预编译模块：

```elisp
(add-to-list 'package-archives '("egfx" . "https://emacs-gfx.github.io/packages/") t)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-arcade RET
;; M-x egfx-install-native RET
```

下载产物经 SHA-256 校验（macOS 自动附带 ad-hoc 签名）后缓存到 `~/.cache/emacs-gfx/native/<package>/<version>/`。
