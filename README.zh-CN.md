<h1 align="center"><img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/design/egfx-logo.svg" alt="EGFX — Emacs Native Graphics Engine" width="420"></h1>

<p align="center">
  <a href="https://github.com/emacs-gfx/emacs-gfx"><img src="https://img.shields.io/badge/monorepo-emacs--gfx-0284c7" alt="Monorepo"></a>
  <a href="https://github.com/emacs-gfx/egfx"><img src="https://img.shields.io/badge/engine-egfx-0ea5e9" alt="Core Engine"></a>
  <a href="https://github.com/emacs-gfx/egfx-wgpu"><img src="https://img.shields.io/badge/gpu-egfx--wgpu-0ea5e9" alt="wgpu Provider"></a>
  <a href="https://github.com/emacs-gfx/egfx-audio"><img src="https://img.shields.io/badge/audio-egfx--audio-0ea5e9" alt="Audio Mixer"></a>
  <a href="https://github.com/emacs-gfx/egfx-browser"><img src="https://img.shields.io/badge/app-egfx--browser-0ea5e9" alt="Native Browser"></a>
  <a href="https://github.com/emacs-gfx/egfx-games"><img src="https://img.shields.io/badge/games-egfx--games-0ea5e9" alt="Games Ecosystem"></a>
</p>

<p align="center">
  <a href="https://emacs-gfx.github.io/zh-cn/"><img src="https://img.shields.io/badge/docs-emacs--gfx.github.io-0284c7" alt="Documentation"></a>
  <a href="https://emacs-gfx.github.io/packages/"><img src="https://img.shields.io/badge/ELPA-emacs--gfx.github.io%2Fpackages-0284c7" alt="ELPA Archive"></a>
  <img src="https://img.shields.io/badge/Emacs-29.1%2B-0284c7" alt="Emacs 29.1+">
  <a href="https://t.me/vhkdzszh"><img src="https://img.shields.io/badge/Telegram-@vhkdzszh-26A5E4?logo=telegram&logoColor=white" alt="Telegram channel"></a>
  <a href="https://t.me/+4X48uOJC0KBkOWY1"><img src="https://img.shields.io/badge/Group-Telegram-26A5E4?logo=telegram&logoColor=white" alt="Telegram group"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/">官网与参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">ELPA 软件源</a>
</p>

**Emacs GFX（`egfx`）** 是面向原版 **GNU Emacs 29.1+** 的跨平台硬件加速原生图形引擎、零拷贝系统子视图容器宿主、原生 GUI 浏览器与 60 FPS 游戏生态 monorepo。

本组织全部包仅依赖原版 GNU Emacs 29.1+（零外部 UI 框架依赖），全程**零 OpenGL**，直接运行于三端现代原生图形与音频栈：

| 平台 | 原生 GPU 管线 | 字体与图像解码 | 原生容器（`egfx-browser`） | 原生音频（`egfx-audio`） |
| --- | --- | --- | --- | --- |
| **macOS** | Cocoa + Metal（`CAMetalLayer`） | CoreText + ImageIO（sRGB） | `WKWebView`（`WebKit.framework`） | CoreAudio（`AudioQueue`） |
| **Windows** | Direct3D 11 / 12 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2`（纯 C COM） | WinMM（`waveOut`） |
| **Linux** | Vulkan 1.0+ WSI（X11 / Wayland，兼容 GTK4 / GTK3） | 运行时 `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK`（运行时 `dlopen`） | PulseAudio（`dlopen`） |

## 仓库结构与独立投影仓

全部开发、Issue 与 PR 都在本 monorepo（`emacs-gfx/emacs-gfx`）内统一维护，按安装边界自动投影到 5 个只读 GitHub 仓库：

### 通用基础设施层（`packages/`）

| 包名 | 目录 | 独立投影仓 | 说明 |
| --- | --- | --- | --- |
| **`egfx`** | [`packages/egfx`](packages/egfx) | [emacs-gfx/egfx](https://github.com/emacs-gfx/egfx) | 纯 Elisp 60 FPS GPU 交互画布、保留式 SDF 场景引擎、浮动子 frame 实时挖洞、相对鼠标锁定、原生手柄、`< 1 ms` 管道事件、预编译下载器（`egfx-install-native`）与稳定 C/Rust Provider ABI（`egfx_abi.h` v3） |
| **`egfx-audio`** | [`packages/egfx-audio`](packages/egfx-audio) | [emacs-gfx/egfx-audio](https://github.com/emacs-gfx/egfx-audio) | 零外部依赖三端原生低延迟 PCM 音频流与 32 声道立体声 BGM/SFX 混音器 |
| **`egfx-wgpu`** | [`packages/egfx-wgpu`](packages/egfx-wgpu) | [emacs-gfx/egfx-wgpu](https://github.com/emacs-gfx/egfx-wgpu) | 零拷贝 Rust `wgpu` 直连 GPU 管线，支持 WGSL 着色器热重载、PNG 纹理、16K 硬件实例化 2D Sprite 合批、3D 深度网格与 CRT/Bloom/Vignette 后处理 |

### 独立应用层（`apps/`）

| 包名 | 目录 | 独立投影仓 | 说明 |
| --- | --- | --- | --- |
| **`egfx-browser`** | [`apps/egfx-browser`](apps/egfx-browser) | [emacs-gfx/egfx-browser](https://github.com/emacs-gfx/egfx-browser) | 基于 `egfx` 纯原生子视图容器的跨平台原生 GUI 浏览器，内置 Link Hints、Edit with Emacs、阅读模式、SQLite 历史、广告拦截与多 Profile 隔离 |

### 游戏生态层（`games/` → [`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)）

全部 5 个分层协作的游戏包整体聚合投影到 **[emacs-gfx/egfx-games](https://github.com/emacs-gfx/egfx-games)**，玩家与开发者拉取这 1 个仓库就能获得完整游戏套件：

| 层级 | 包名 | 目录 | 说明 |
| --- | --- | --- | --- |
| **L1 公共底座** | **`egfx-game`** | [`games/egfx-game`](games/egfx-game) | 60 Hz 2D GPU 游戏开发框架（Sprite Atlas、Tiled `.tmj` 地图碰撞、粒子、JSON 存档、保存即热重载、`M-x egfx-new-game`）、共享居中说明与方向键优先改键弹窗，内置 3 世界像素跳跃游戏 *Starlight Meadow* |
| **L2 运行时** | **`egfx-retro`** | [`games/egfx-retro`](games/egfx-retro) | 原生 Libretro 复古主机宿主（`mGBA`、`Snes9x`、`FCEUmm`、`TIC-80`、`WASM-4`、`2048`），支持一键安装核心与开源 GBA 作品（*Celeste Classic*、*Apotris*）、4 路手柄、TIFF 存档缩略图与倒带 |
| **L2 运行时** | **`egfx-doom`** | [`games/egfx-doom`](games/egfx-doom) | 原生 C 3D DOOM / *Freedoom* 射击宿主，支持 Pointer Lock 鼠标转向、原生手柄、16 声道 DMX 音效与一键下载 *Freedoom* WAD |
| **L2 运行时** | **`egfx-bevy`** | [`games/egfx-bevy`](games/egfx-bevy) | 零拷贝 Rust Bevy 0.15 ECS 3D 宿主，链接 `egfx-wgpu-core` 直出画面，配套 Emacs 实时 ECS 实体检视器 |
| **L3 统一大厅** | **`egfx-arcade`** | [`games/egfx-arcade`](games/egfx-arcade) | **EGFX ARCADE** 统一 GPU 封面墙启动器：一体式 GPU 顶栏、分类筛选、即时搜索、收藏统计、内置基于可选 `egfx-browser` 的 WebGL2/WASM 运行器（含纯 Elisp COOP/COEP 本地服务器）与全局静音隐藏 |

## 快速开始

### 方式一：官方 ELPA 源一键安装（推荐）

直接把官方 ELPA 源 **`https://emacs-gfx.github.io/packages/`** 加入 `package-archives`，配合预编译原生模块无需本机 C / Rust 编译器：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-browser RET   ;; 原生浏览器（自动拉取 egfx）
;; M-x package-install RET egfx-arcade RET    ;; 完整游戏套件（自动拉齐依赖包）
;; M-x egfx-install-native RET                ;; 下载经 SHA-256 校验的预编译原生模块
```

### 方式二：从 Monorepo 源码构建

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make check
```

```elisp
;; 核心引擎 + 原生浏览器：
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx")
(add-to-list 'load-path "/path/to/emacs-gfx/apps/egfx-browser")
(require 'egfx)
(require 'egfx-browser)

;; 可选：加载游戏生态并打开 EGFX ARCADE：
(dolist (dir '("packages/egfx-audio" "packages/egfx-wgpu"
               "games/egfx-game" "games/egfx-retro"
               "games/egfx-doom" "games/egfx-bevy" "games/egfx-arcade"))
  (add-to-list 'load-path (expand-file-name dir "/path/to/emacs-gfx")))
(require 'egfx-arcade)
;; M-x egfx-arcade
```

### 自检、演示与本地数据目录

- **后端自检**：在 GUI Emacs 中运行 `M-x egfx-doctor`、`M-x egfx-audio-doctor`、`M-x egfx-wgpu-doctor`、`M-x egfx-browser-doctor`、`M-x egfx-retro-doctor` 或 `M-x egfx-doom-doctor`。
- **交互演示**：加载 `packages/egfx/examples/egfx-hero-showcase.el` 运行 `M-x egfx-hero-showcase`，或体验 `M-x egfx-wgpu-demo`、`M-x egfx-arcade`。
- **本地存储路径**：预编译模块缓存在 `~/.cache/emacs-gfx/native/`；用户数据按包存放于 `~/.emacs.d/egfx-browser/profile/`、`~/.emacs.d/egfx-game/`、`~/.emacs.d/egfx-retro/` 与 `~/.emacs.d/egfx-doom/`。

## 官网、文档与参与贡献

- **双语官网与在线手册**：[https://emacs-gfx.github.io/zh-cn/](https://emacs-gfx.github.io/zh-cn/)（English / 简体中文）
- **官方 ELPA 软件源**：[https://emacs-gfx.github.io/packages/](https://emacs-gfx.github.io/packages/)
- **游戏生态与开发指南**：[游戏生态与 EGFX ARCADE](https://emacs-gfx.github.io/zh-cn/game-ecosystem/) · [用 `egfx-game` 开发 GPU 游戏](https://emacs-gfx.github.io/zh-cn/egfx-game/)
- **原生 C / Rust Provider 开发指南**：[原生扩展指南](https://emacs-gfx.github.io/zh-cn/native-providers/)
- **贡献指南**：见 [CONTRIBUTING.md](CONTRIBUTING.md)（monorepo 分层、`make check` / `make archive` / `make site-build` 与提交规范）
- **网站源码**：[`site/`](site)（Astro + Starlight）
- **兄弟生态**：[ETAF](https://etaf.top/zh-cn/) 在检测到 `egfx` 时以软可选方式接入硬件渲染与视频叠加，`emacs-gfx` 自身保持 100% 独立。

## 许可

GPL-3.0-or-later，见 [LICENSE](LICENSE)。
