---
title: 游戏生态与 EGFX ARCADE
description: 面向 GNU Emacs 的原生 GPU 游戏引擎、音频混音器、四大内容源、26 款精选作品 EGFX ARCADE 封面墙启动器与预编译分发体系。
---

Emacs GFX 为原版 **GNU Emacs 29.1+** 提供完整的跨平台原生游戏生态，三端直连系统现代图形栈（macOS Metal、Windows Direct3D 11 / 12、Linux Vulkan），支持 60 FPS 硬件渲染、原生低延迟音频与原生手柄，全程零 OpenGL。

![EGFX ARCADE 26 款双语精选作品统一 GPU 封面墙启动器](/showcase/egfx-arcade.webp)

## 四层生态架构

| 层级 | 核心包 | 职责 |
| --- | --- | --- |
| **L0 纯底层底座（`packages/`）** | `egfx`、`egfx-audio`、`egfx-wgpu` | 与游戏无关的通用基础设施：原生 GPU 合成器、子视图容器、几何同步合并（`egfx-with-sync-inhibited`）、焦点接管（`egfx-grab-focus`）、统一 USB HID 键码表（`egfx-hid-code`）、统一动态库加载器（`egfx-load-native-module`）、多镜像预编译下载器（`egfx-install-all-native`）、Pointer Lock、原生手柄、零依赖 32 声道 WAV/OGG/Vorbis/合成混音器（`egfx-audio`）与 Rust `wgpu` 2.0 后端。 |
| **L1 游戏公共底座（`games/`）** | `egfx-game` | 纯 Elisp 游戏公共层：`egfx-game-shell`（会话登记、扣减暂停时间的游玩时长钩子 `egfx-game-playtime-hook`、解耦全局老板键 `egfx-game-shell-boss-key`、共享 `header-line` 按钮）、`egfx-game-i18n`（`egfx-game-language` `'auto`/`'en`/`'zh-cn`、`egfx-game-t`）、居中说明弹窗（`egfx-game-guide-show`）、方向键优先改键引擎（`egfx-game-keys-register` / `egfx-game-keys-customize`）、60 Hz 2D 引擎（5×7 像素点阵字 `egfx-game-draw-text`、零 GC 固定粒子池），内置 *Starlight Meadow* 与 *Neon Survivors*。 |
| **L2 正交原生后端（`games/`）** | `egfx-retro`、`egfx-doom`、`egfx-tyrian`、`egfx-bevy` | 四套互不依赖的原生 C / Rust 引擎宿主，各自携带独立动态库并接入 `egfx-game-shell`、`egfx-game-i18n` 与 `egfx-game-keys`。 |
| **L3 统一大厅（`games/`）** | `egfx-arcade` | **EGFX ARCADE** 全窗口 26 款双语 16:9 封面墙启动器：一体式 62 px GPU 顶栏、基于可选 `egfx-browser` 的 WebGL2/HTML5 托管器（固定 `47890` 端口 COOP/COEP 本地服与 5 款开源作品一键离线安装）、收藏与真实游玩时长统计（`:seconds`）与解耦全局老板键。 |

## 四大内容源

### 1. 复古主机与幻想机（`egfx-retro`）

通过单头文件版本化 `egfx_abi.h` v3 与 `egfx-audio` 在 Emacs 窗口内直接托管标准 **Libretro** 核心：

- **12 个官方 Buildbot 核心**：`M-x egfx-retro-install-core` 一键拉取 `mgba`、`snes9x`、`fceumm`、`tic80`、`wasm4`、`2048`、`nxengine`、`tyrquake`、`retro8`、`scummvm`、`gambatte` 与 `mrboom`（同时支持 `dlopen`/`LoadLibrary` 加载任意标准 Libretro 核心）。
- **9 款开源精选作品一键安装**：`M-x egfx-retro-install-game` 自动处理单文件 ROM、多文件 `.zip`/`.tar.gz` 压缩包与免 ROM 核心，覆盖 *Celeste Classic*、*Apotris*、*Cave Story*、*LibreQuake*、*Celeste Classic 2*、*Beneath a Steel Sky*（全语音 CD 版）、*Tobu Tobu Girl Deluxe*、*uCity* 与 *Mr. Boom*（免 ROM）。
- **主机级特性与操控**：
  - 支持 **Core Options v2**（`M-x egfx-retro-set-option` / `O`）与原生键盘回调（`RETRO_ENVIRONMENT_SET_KEYBOARD_CALLBACK`）。
  - **30 秒脏 SRAM 自动保存**：按帧周期比对 FNV-1a 哈希并在变化时原子落盘（关闭窗口自动兜底刷盘）。
  - **显示滤镜与可视化存档槽位**：按 `V`（`egfx-retro-cycle-shader`）实时切换 `none` / `crt` / `lcd` 滤镜；按 `S`（`egfx-retro-save-slots`）打开带 `.tiff` 画面缩略图的 0–9 存档槽位选择器；支持快存快读（`s`/`l`）、C 环形缓冲倒带（`u`）与 4 路手柄。
  - **方向键优先默认按键**：方向键 = 十字键、`Z`/`X` = B/A、`C`/`V` = X/Y、`Q`/`E` = L/R 肩键、`Enter` = Start、`Tab` = Select（按 `K` 随时自定义）。

### 2. HTML5、WebGL2 与 WASM（`egfx-arcade-webgame-*`）

内置在 `egfx-arcade` 中，基于可选 `egfx-browser` 的无边框原生 WebView（`WKWebView` / `WebView2` / `WebKitGTK`）直接运行在线网页与本地离线游戏包：

- **固定端口纯 Elisp 本地服务器与一键离线安装**：把 `egfx-arcade-webgame-directory` 中的 HTML5 / Godot 4 Web / Unity WebGL / PICO-8 目录挂载在 `egfx-arcade-webgame-server-port`（默认 `47890`，被占时自动顺延最多 15 个端口至 `47905`）下的固定 `/games/<slug>/...` 路径，重启 Emacs 仍保持同一 HTTP Origin，让 `localStorage` 与 `IndexedDB` 存档永久留存。5 款开源精选作品（*Spelunky Classic HD*、*Sandspiel*、*A Dark Room*、*HexGL*、*2048*）支持 `M-x egfx-arcade-webgame-install` 一键离线安装，并自动剔除广告统计脚本、改写相对 WASM 路径。
- **现代 WASM 传输能力**：自动附带 `Cross-Origin-Opener-Policy: same-origin`、`Cross-Origin-Embedder-Policy: require-corp` 与 `application/wasm` 响应头（开箱支持 `SharedArrayBuffer`），支持 HTTP `Range` 分片请求（`206` / `416`）、`.gz`/`.br` 预压缩资源识别、256 KiB 非阻塞分块流式传输与严格路径穿越拦截。

### 3. 原生 C / Rust 成熟引擎（`egfx-doom`、`egfx-tyrian`、`egfx-bevy`）

以零回读拷贝方式直接挂载成熟 C 与 Rust 原生引擎：

- **`egfx-doom`**：基于可移植 `doomgeneric` 的原生 3D FPS 引擎，集成纯 C **MUS/FM（16 复音双算子 OPL2 风格）背景音乐合成器**与 16 声道 **DMX 数字音效**（直通 `egfx-audio`）、Pointer Lock 鼠标转向与原生手柄，支持一键下载 **Freedoom: Phase 1 与 Phase 2** 开源 WAD（`M-x egfx-doom-install-freedoom`）与 `-file` 自定义 PWAD 模组加载（`M-x egfx-doom-play-pwad`）。
- **`egfx-tyrian`**：零 SDL2 依赖纯 C 原生 **OpenTyrian**（`v2.1.20260913`）纵版卷轴空战射击引擎，直连 `egfx_abi.h` v3 输出清晰 320×200 VGA 画面，内置真实 **AdLib OPL2 FM 合成音乐与 8 声道数字音效**（直通 `egfx-audio`），支持键盘/鼠标/手柄、暂停补偿虚拟时钟与一键安装免费版 **Tyrian 2.1** 数据包（`M-x egfx-tyrian-install-data`）。
- **`egfx-bevy`**：链接真实 **Bevy 0.15 ECS**（`World` / `Schedule` / `Query`）与 `egfx-wgpu-core` Rust `rlib`，零拷贝输出 3D Metal / D3D12 / Vulkan 画面。内置 5+ 关卡 3D 动作游戏 ***Prism Orbit***（`M-x egfx-bevy-play`），支持跟随轨道视角移动、棱镜水晶连击、猩红巡逻哨兵，在 Emacs 中按 `c` 生成水晶、`h` 生成哨兵、`s` 生成方块、`i` 打开实时侧边编辑器 `*egfx-bevy-ecs*`。

### 4. Emacs 实时热重载 60 FPS GPU 游戏（`egfx-game`）

用 Emacs Lisp 配合硬件实例化 Sprite Batch、内置 5×7 像素点阵字（`egfx-game-draw-text`）、Tiled `.tmj` 关卡、零 GC 固定粒子池、WAV/OGG/Vorbis/合成音频与 GPU 后处理直接写 60 FPS 游戏，保存文件即实时热重载生效。教程见 [用 `egfx-game` 开发 GPU 游戏](/zh-cn/egfx-game/)，也可直接体验两款内置 60 FPS GPU 作品：

- ***Starlight Meadow***（`M-x egfx-game-starlight-play`）：内置 3 大主题世界（阳光草甸、暮色峡谷、星光雪峰）的 Kenney CC0 横版像素平台跳跃游戏，含弹簧踏板、像素 HUD 横幅与芯片音乐。
- ***Neon Survivors***（`M-x egfx-game-neon-play`）：零 GC 俯视角霓虹弹幕肉鸽，包含 4 类敌人（追击者、冲刺怪、猩红重装、紫罗兰环绕者）、第 5 波 Boss 与无尽模式、HID `1`/`2`/`3` 三选一升级、环绕光刃、Bloom/CRT 后处理、实时 `tuning.el` 热重载与合成波配乐。

![在运行中的 60 FPS egfx-game 窗口旁编辑 tuning.el 保存即时热重载](/showcase/arcade-live-coding.webp)

## EGFX ARCADE（`egfx-arcade`）

全部 6 个游戏包（`egfx-game`、`egfx-retro`、`egfx-doom`、`egfx-tyrian`、`egfx-bevy`、`egfx-arcade`）聚合投影在 **[`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)**。运行 `M-x egfx-arcade` 即可在 16:9 封面墙中浏览、安装并启动 **26 款双语精选作品**：

```elisp
M-x egfx-arcade
```

| 层级 / 引擎 | 精选作品（共 26 款） |
| --- | --- |
| **L1 `egfx-game`（2 款）** | *Starlight Meadow*、*Neon Survivors* |
| **L2 `egfx-doom`（2 款）** | *Freedoom: Phase 1*、*Freedoom: Phase 2* |
| **L2 `egfx-tyrian`（1 款）** | *OpenTyrian* |
| **L2 `egfx-bevy`（1 款）** | *Prism Orbit 3D* |
| **L2 `egfx-retro`（9 款）** | *Celeste Classic*、*Apotris*、*Cave Story*、*LibreQuake*、*Celeste Classic 2*、*Beneath a Steel Sky*、*Tobu Tobu Girl Deluxe*、*uCity*、*Mr. Boom* |
| **L3 WebGL2 / HTML5（11 款）** | *Slow Roads*、*Townscaper*（官方网页试玩）、*PolyTrack*、*Sandspiel*（离线）、*Spelunky Classic HD*（离线）、*shapez*（官方网页试玩）、*TETR.IO*、*Lichess*、*A Dark Room*（离线）、*HexGL*（离线）、*2048*（离线） |

- **一体式双语 GPU 顶栏与底部详情栏**：顶部 62 px GPU 导航栏集成 `EGFX ARCADE` 标识、带实时计数的分段筛选（`全部` / `本地` / `网页` / `收藏` 或 `All` / `Local` / `Web` / `Fav`）、带清除按钮的搜索框（`/`）与 `按键` / `隐藏` 快捷操作；设置 `egfx-game-language`（`'auto` / `'en` / `'zh-cn`）统一切换双语文案。
- **真实游玩时长统计**：游戏关闭或刷新时经 `egfx-game-playtime-hook` 自动结算扣减暂停时间后的游玩秒数，以 `:seconds` 持久化到 `~/.emacs.d/egfx-arcade/library.json`。
- **开箱直入与按需说明**：点击启动后直接进入画面并即时响应方向键，游玩中随时按 `?` 呼出居中说明弹窗，按 `ESC` 归还键盘焦点给 Emacs。
- **方向键优先与注册制改键**：按 `K`（`M-x egfx-game-keys-customize`）打开居中改键弹窗，改完即时生效并持久化到 `~/.emacs.d/egfx-game/keybindings.json`。
- **解耦全局老板键**：按 `B`（`egfx-arcade-boss-key`）或点击右上角 `隐藏`，经 `egfx-game-shell-boss-key` 一键静音并暂停全部引擎中的运行会话并切回代码 buffer。

![共享双语居中玩法说明与方向键优先改键子 frame 弹窗](/showcase/arcade-controls-modal.webp)

想添加新游戏或制作 960×540 封面图？见 [Adding Games to EGFX ARCADE](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/adding-games.md)。

## egfx 归档源与预编译分发

全部 8 个原生动态模块（`egfx`、`egfx-audio`、`egfx-wgpu`、`egfx-browser`、`egfx-retro`、`egfx-doom`、`egfx-tyrian`、`egfx-bevy`）均已纳入 `native-modules.yml` 三端 CI 矩阵（macOS `arm64` + `x86_64`、Linux `x86_64` + `arm64`、Windows `x86_64`），编译后自动执行 `module-load` 冒烟校验并产出 SHA-256 清单。

未安装 C / Rust 编译器的用户可直接从 egfx 归档源安装并一键拉取全部预编译模块：

```elisp
(add-to-list 'package-archives '("egfx" . "https://emacs-gfx.github.io/packages/") t)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-arcade RET
;; M-x egfx-install-all-native RET
```

`egfx-install-all-native`（或单包 `egfx-install-native`）支持多镜像自动回退、SHA-256 完整性校验与 macOS 自动 ad-hoc 签名，缓存于 `~/.cache/emacs-gfx/native/<package>/<version>/`。
