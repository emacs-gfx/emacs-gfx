<h1 align="center"><img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/design/egfx-logo.svg" alt="EGFX - Emacs Native Graphics Engine" width="420"></h1>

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
  <a href="https://emacs-gfx.github.io/packages/"><img src="https://img.shields.io/badge/egfx_archive-emacs--gfx.github.io%2Fpackages-0284c7" alt="egfx Archive"></a>
  <img src="https://img.shields.io/badge/Emacs-29.1%2B-0284c7" alt="Emacs 29.1+">
  <a href="https://t.me/vhkdzszh"><img src="https://img.shields.io/badge/Telegram-@vhkdzszh-26A5E4?logo=telegram&logoColor=white" alt="Telegram channel"></a>
  <a href="https://t.me/+4X48uOJC0KBkOWY1"><img src="https://img.shields.io/badge/Group-Telegram-26A5E4?logo=telegram&logoColor=white" alt="Telegram group"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/">官网与参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a>
</p>

**Emacs GFX（`egfx`）** 是面向原版 **GNU Emacs 29.1+** 的跨平台硬件加速原生图形引擎、零拷贝系统子视图容器宿主、原生 GUI 浏览器与 60 FPS 游戏生态 monorepo。

本组织全部包仅依赖原版 GNU Emacs 29.1+（零外部 UI 框架依赖），全程**零 OpenGL**，直接运行于三端现代原生图形与音频栈：

| 平台 | 原生 GPU 管线 | 字体与图像解码 | 原生容器（`egfx-browser`） | 原生音频（`egfx-audio`） |
| --- | --- | --- | --- | --- |
| **macOS** | Cocoa + Metal（`CAMetalLayer`） | CoreText + ImageIO（sRGB） | `WKWebView`（`WebKit.framework`） | CoreAudio（`AudioQueue`） |
| **Windows** | Direct3D 11 / 12 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2`（纯 C COM） | WinMM（`waveOut`） |
| **Linux** | Vulkan 1.0+ WSI（X11 / Wayland，兼容 GTK4 / GTK3） | 运行时 `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK`（运行时 `dlopen`） | PulseAudio（`dlopen`） |

## 实机界面展示

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egfx-hero.webp" alt="EGFX 旗舰演示：GNU Emacs 内以 Metal GPU 实时渲染可拖拽节点图与 60 FPS 频谱" width="100%">
</p>

<table>
  <tr>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egfx-browser.webp" alt="egfx-browser 原生浏览器：默认 Safari 风格单行紧凑标签栏与原生 WKWebView 渲染" width="100%">
      <br><sub><strong>egfx-browser</strong>：原生系统 WebView，默认 Safari 风格单行紧凑标签、Link Hints 与 Edit with Emacs</sub>
    </td>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egfx-arcade.webp" alt="EGFX ARCADE 26 款精选作品 GPU 封面墙大厅" width="100%">
      <br><sub><strong>EGFX ARCADE</strong>：26 款精选作品统一 GPU 封面墙、中英双语界面、即时搜索与真实时长统计</sub>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/arcade-live-coding.webp" alt="Emacs 实时热重载：在运行中的 60 FPS egfx-game 窗口旁编辑 tuning.el 保存生效" width="100%">
      <br><sub><strong>保存即热重载</strong>：在运行中的 60 FPS <code>egfx-game</code> 窗口旁编辑 <code>tuning.el</code>，按 <code>C-x C-s</code> 立即生效</sub>
    </td>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/arcade-controls-modal.webp" alt="共享居中浮动玩法说明与实时改键子 frame 弹窗" width="100%">
      <br><sub><strong>居中说明与实时改键</strong>：跨引擎双语浮动 child-frame 说明（<code>?</code>）与方向键优先改键面板（<code>K</code>）</sub>
    </td>
  </tr>
</table>

## 仓库结构与独立投影仓

全部开发、Issue 与 PR 都在本 monorepo（`emacs-gfx/emacs-gfx`）内统一维护，按安装边界自动投影到 5 个只读 GitHub 仓库：

### 通用基础设施层（`packages/`）

| 包名 | 目录 | 独立投影仓 | 说明 |
| --- | --- | --- | --- |
| **`egfx`** | [`packages/egfx`](packages/egfx) | [emacs-gfx/egfx](https://github.com/emacs-gfx/egfx) | 纯 Elisp 60 FPS GPU 交互画布、保留式 SDF 场景引擎、浮动子 frame 实时挖洞、几何同步合并（`egfx-with-sync-inhibited`）、相对鼠标锁定、原生手柄、`< 1 ms` 管道事件、统一 USB HID 键码表（`egfx-hid-code`）、统一动态库加载器（`egfx-load-native-module`）、多镜像预编译一键下载器（`egfx-install-all-native`）与单头文件版本化 C Provider ABI v3（`egfx_abi.h`） |
| **`egaf`** | [`packages/egaf`](packages/egaf) | Monorepo 与 egfx 归档源 | **Emacs 图形应用框架**：构建在 `egfx` 保留式 GPU 场景之上的五层声明式 GUI 框架，提供细粒度响应式 `egaf-ref` / `egaf-store`、非阻塞 `egaf-process-run`、ECSS 选择器层叠、OKLCH 宿主主题融合、2D Flex / Track Grid / 弹性虚拟滚动布局、画布内建 `egaf-editable` 编辑器、无样式行为原语与自适应桌面组件库（`egaf-toolbar`、`egaf-data-table`、`egaf-chart`、`M-x egaf-gallery`） |
| **`egfx-audio`** | [`packages/egfx-audio`](packages/egfx-audio) | [emacs-gfx/egfx-audio](https://github.com/emacs-gfx/egfx-audio) | 零外部依赖三端原生低延迟 PCM 音频流与 32 声道立体声 BGM/SFX 混音器，支持 WAV、OGG/Vorbis（`egfx-audio-load-ogg` / `egfx-audio-load-file`）、程序合成波形与全局静音钩子（`egfx-audio-mute-hook`） |
| **`egfx-wgpu`** | [`packages/egfx-wgpu`](packages/egfx-wgpu) | [emacs-gfx/egfx-wgpu](https://github.com/emacs-gfx/egfx-wgpu) | 零拷贝 Rust `wgpu` 直连 GPU 管线，支持 WGSL 着色器热重载、PNG 纹理、16K 硬件实例化 2D Sprite 合批、3D 深度网格与 CRT/Bloom/Vignette 后处理 |

### 独立应用层（`apps/`）

| 包名 | 目录 | 独立投影仓 | 说明 |
| --- | --- | --- | --- |
| **`egfx-browser`** | [`apps/egfx-browser`](apps/egfx-browser) | [emacs-gfx/egfx-browser](https://github.com/emacs-gfx/egfx-browser) | 基于 `egfx` 纯原生子视图容器的跨平台原生 GUI 浏览器，默认 Safari 风格单行紧凑标签栏（`'compact`，兼容 `'sidebar` / `'popover` / `'none`）、中性默认网页字体（`nil`，按需开启自定义中英文字体），内置 Link Hints、Edit with Emacs、阅读模式、SQLite 历史、广告拦截与多 Profile 隔离 |
| **`egaf-monitor`** | [`apps/egaf-monitor`](apps/egaf-monitor) | Monorepo 与 egfx 归档源 | 自适应桌面系统与 Emacs 活动监视器（`M-x egaf-monitor` 与侧栏 `M-x egaf-monitor-sidebar`），用 ~587 行声明式 `egaf` UI 净代码实现进程树、内存、磁盘、网络吞吐与 Emacs 内部监控 |

### 游戏生态层（`games/` → [`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)）

全部 6 个分层协作的游戏包整体聚合投影到 **[emacs-gfx/egfx-games](https://github.com/emacs-gfx/egfx-games)**，玩家与开发者拉取这 1 个仓库就能获得完整游戏套件：

| 层级 | 包名 | 目录 | 说明 |
| --- | --- | --- | --- |
| **L1 公共底座** | **`egfx-game`** | [`games/egfx-game`](games/egfx-game) | 60 Hz 2D GPU 游戏开发框架（Sprite Atlas、Tiled `.tmj` 地图碰撞、零 GC 固定粒子池、内置 5×7 像素点阵字 `egfx-game-draw-text`、JSON 存档、保存即热重载、`M-x egfx-new-game`）、共享 `egfx-game-shell`（会话登记、时长追踪、解耦老板键）、`egfx-game-i18n`（`egfx-game-language`）、居中说明与改键弹窗，内置 *Starlight Meadow* 与 *Neon Survivors* 两款 60 FPS GPU 作品 |
| **L2 运行时** | **`egfx-retro`** | [`games/egfx-retro`](games/egfx-retro) | 原生 Libretro 复古主机宿主，内置 12 个官方核心与 9 款开源作品一键安装（支持多文件压缩包与免 ROM 核心），提供 Core Options v2、原生键盘回调、30 秒脏 SRAM 自动保存、CRT/LCD 滤镜（`V`）、可视化 `.tiff` 存档槽位（`S`）、4 路手柄与倒带 |
| **L2 运行时** | **`egfx-doom`** | [`games/egfx-doom`](games/egfx-doom) | 原生 C 3D DOOM / *Freedoom*（Phase 1 与 Phase 2）射击宿主，集成纯 C MUS/FM（OPL2 风格）背景音乐合成器与 16 声道 DMX 音效、Pointer Lock 鼠标转向、手柄、`-file` PWAD 模组加载（`egfx-doom-play-pwad`）与一键下载 *Freedoom* WAD |
| **L2 运行时** | **`egfx-tyrian`** | [`games/egfx-tyrian`](games/egfx-tyrian) | 零 SDL2 依赖纯 C 原生 **OpenTyrian** 纵版卷轴空战射击宿主（基于 `egfx_abi.h` v3），原生 320×200 VGA 像素输出、真实 AdLib OPL2 FM 合成配乐与数字音效直通 `egfx-audio`，支持键盘/鼠标/手柄与一键下载免费版 Tyrian 2.1 数据包 |
| **L2 运行时** | **`egfx-bevy`** | [`games/egfx-bevy`](games/egfx-bevy) | 零拷贝 Rust Bevy 0.15 ECS 3D 宿主，内置 5+ 关卡 3D 动作游戏 *Prism Orbit*（`M-x egfx-bevy-play`），支持跟随视角移动、水晶连击、巡逻哨兵与 Emacs 侧边实时 ECS 关卡编辑器（`*egfx-bevy-ecs*`） |
| **L3 统一大厅** | **`egfx-arcade`** | [`games/egfx-arcade`](games/egfx-arcade) | **EGFX ARCADE** 26 款双语精选作品统一 GPU 封面墙启动器：一体式 GPU 顶栏、分类筛选、即时搜索、收藏与真实游玩时长、解耦老板键，内置基于可选 `egfx-browser` 的 WebGL2/WASM 运行器（固定 `47890` 端口纯 Elisp COOP/COEP 本地服，支持 5 款开源 HTML5/WASM 作品一键离线安装、HTTP `Range`、`.gz`/`.br` 与持久化 `localStorage`/`IndexedDB`） |

## 快速开始

### 方式一：egfx 归档源一键安装（推荐）

直接把 egfx 归档源 **`https://emacs-gfx.github.io/packages/`** 加入 `package-archives`，配合多镜像预编译原生模块无需本机 C / Rust 编译器：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-browser RET   ;; 原生浏览器（自动拉取 egfx）
;; M-x package-install RET egfx-arcade RET    ;; 完整游戏套件（自动拉齐依赖包）
;; M-x egfx-install-all-native RET            ;; 一键下载全部经 SHA-256 校验的预编译原生模块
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
- **交互演示**：加载 `packages/egfx/examples/egfx-hero-showcase.el` 运行 `M-x egfx-hero-showcase`，或直接体验 `M-x egfx-wgpu-demo`、`M-x egfx-game-starlight-play`、`M-x egfx-game-neon-play`、`M-x egfx-bevy-play` 与 `M-x egfx-arcade`。
- **本地存储路径**：预编译模块缓存在 `~/.cache/emacs-gfx/native/`；用户数据按包存放于 `~/.emacs.d/egfx-browser/profile/`、`~/.emacs.d/egfx-game/`、`~/.emacs.d/egfx-retro/`、`~/.emacs.d/egfx-doom/` 与 `~/.emacs.d/egfx-arcade/library.json`。

## 官网、文档与参与贡献

- **双语官网与在线手册**：[https://emacs-gfx.github.io/zh-cn/](https://emacs-gfx.github.io/zh-cn/)（English / 简体中文）
- **egfx 归档源**：[https://emacs-gfx.github.io/packages/](https://emacs-gfx.github.io/packages/)
- **EGAF GUI 应用开发指南**：[用 EGAF 开发 GUI 应用（英文）](docs/building-egaf-apps.md) · [`packages/egaf`](packages/egaf) · [`apps/egaf-monitor`](apps/egaf-monitor)
- **游戏生态与开发指南**：[游戏生态与 EGFX ARCADE](https://emacs-gfx.github.io/zh-cn/game-ecosystem/) · [用 `egfx-game` 开发 GPU 游戏](https://emacs-gfx.github.io/zh-cn/egfx-game/) · [向 EGFX ARCADE 添加游戏（英文）](docs/adding-games.md)
- **原生 C / Rust Provider 开发指南**：[原生扩展指南](https://emacs-gfx.github.io/zh-cn/native-providers/)
- **贡献指南**：见 [CONTRIBUTING.md](CONTRIBUTING.md)（monorepo 分层、`make check` / `make archive` / `make site-build` 与提交规范）
- **网站源码**：[`site/`](site)（Astro + Starlight）
- **兄弟生态**：[ETAF](https://etaf.top/zh-cn/) 在检测到 `egfx` 时以软可选方式接入硬件渲染与视频叠加，`emacs-gfx` 自身保持 100% 独立。

## 许可

GPL-3.0-or-later，见 [LICENSE](LICENSE)。
