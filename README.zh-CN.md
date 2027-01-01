<h1 align="center"><img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/design/egfx-logo.svg" alt="EGFX - Emacs Native Graphics Engine" width="420"></h1>

<p align="center">
  <a href="https://emacs-gfx.github.io/zh-cn/"><img src="https://img.shields.io/badge/docs-emacs--gfx.github.io-0284c7" alt="Documentation"></a>
  <a href="https://emacs-gfx.github.io/packages/"><img src="https://img.shields.io/badge/archive-egfx-0284c7" alt="egfx Archive"></a>
  <img src="https://img.shields.io/badge/Emacs-29.1%2B-0284c7" alt="Emacs 29.1+">
  <a href="https://t.me/vhkdzszh"><img src="https://img.shields.io/badge/Telegram-@vhkdzszh-26A5E4?logo=telegram&logoColor=white" alt="Telegram channel"></a>
  <a href="https://t.me/+4X48uOJC0KBkOWY1"><img src="https://img.shields.io/badge/Group-Telegram-26A5E4?logo=telegram&logoColor=white" alt="Telegram group"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/">官网与参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://emacs-gfx.github.io/zh-cn/sponsor/">赞助支持</a>
</p>

**Emacs GFX（`egfx`）** 是一套面向原版 **GNU Emacs 29.1+** 的原生图形与应用运行时体系。它在不修改 Emacs C 源码、不依赖外部 UI 框架、全程零 OpenGL 的前提下，把现代硬件加速渲染、声明式桌面 GUI、跨主机持久工作区与原生应用生态引入标准 Emacs 环境。

## 整体架构：自底向上的三层体系

整套系统围绕「硬件性能达到原生桌面水准，交互与可编程性 100% 归属 Emacs 生态」这一核心目标，自下而上划分为三个正交层级：

| 层级 | 核心包 | 解决的通用命题 | 关键机制 |
| --- | --- | --- | --- |
| **1. 原生硬件微内核层** | `egfx`、`egfx-audio`、`egfx-wgpu` | 如何在原版 Emacs 窗口内获得零拷贝、低延迟的跨平台图形、系统子视图容器与音频底座 | Metal / Direct3D 11 / Vulkan 保留式场景合成、`< 1 ms` 管道唤醒、系统输入法光标锚定、浮动子 frame 遮挡透出、静息 0% CPU 与按需 60/120 FPS 驱动 |
| **2. 核心运行时框架层** | `egaf`、`egfx-mesh` | 如何用纯 Elisp 声明式构建融合宿主生态的桌面 GUI，并将跨主机计算资源统一为持久会话 | **空间文本画布同构（`egaf-dom`）** 实现文本生态零适配通吃；**无头可编程总线（`egaf-emacs`）** 解耦界面与状态；**持久会话内核（`egfx-meshd`）** 统一多机终端、文件与网络服务 |
| **3. 原生应用与游戏生态层** | `apps/*`、`games/*` | 如何在统一底座上交付开箱即用的日常生产力工具与高性能交互体验 | 多机持久工作台 `egaf-mesh`、跨主机活动监视器 `egaf-monitor`、原生 WebView 浏览器 `egfx-browser`、Telegram 桌面客户端 `egaf-telegram`、桌面音乐客户端 `egaf-ncm`、免登录开放播客客户端 `egaf-podcast`、26 款作品 GPU 游戏大厅 `egfx-arcade` |

三端底层图形、字体、容器与音频均直接调用操作系统现代原生接口：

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
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-monitor.webp" alt="EGAF 与 egaf-monitor：纯 Elisp 声明式编写的跨主机原生 GPU 活动监视器" width="100%">
      <br><sub><strong>EGAF 与 egaf-monitor</strong>：声明式 GPU GUI 框架，自动同步 Emacs 主题并支持空间文本画布同构（<code>C-s</code> / <code>avy</code> / <code>C-x C-q</code> 零适配通吃）</sub>
    </td>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-mesh.webp" alt="egfx-mesh 与 egaf-mesh：多机持久工作区侧边栏、120 FPS GPU 终端、原生 Dired 与 ace-window 跳窗透出" width="100%">
      <br><sub><strong>egfx-mesh 与 egaf-mesh</strong>：多机持久工作区侧边栏、120 FPS 原生 GPU 终端、零阻塞 <code>/mesh:</code> Dired、远端服务直达与 <code>ace-window</code> 透出</sub>
    </td>
  </tr>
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
</table>

## 仓库结构与独立投影仓

全部开发、Issue 与 PR 都在本 monorepo（`emacs-gfx/emacs-gfx`）内统一维护，按安装边界自动投影到独立只读 GitHub 仓库：

### 通用基础设施层（`packages/`）

| 包名 | 目录 | 独立投影仓 | 说明 |
| --- | --- | --- | --- |
| **`egfx`** | [`packages/egfx`](packages/egfx) | [emacs-gfx/egfx](https://github.com/emacs-gfx/egfx) | 纯 Elisp 60/120 FPS GPU 交互画布、保留式 SDF 场景引擎、内置 120 FPS GPU 终端（`egfx-term`）、系统原生中文输入法锚定、浮动子 frame 实时挖洞（`ace-window` / `avy`）、几何同步合并、相对鼠标锁定、原生手柄、`< 1 ms` 管道事件、多镜像预编译一键下载器（`egfx-install-all-native`）与单头文件版本化 C Provider ABI v3（`egfx_abi.h`） |
| **`egaf`** | [`packages/egaf`](packages/egaf) | [emacs-gfx/egaf](https://github.com/emacs-gfx/egaf) | **Emacs 图形应用框架**：五层纯 Elisp 声明式 GPU GUI 框架。内置细粒度响应式状态、非阻塞异步进程、ECSS 样式表与 OKLCH 宿主主题实时合成；通过**空间文本画布同构（`egaf-dom`）**将 GPU 字形空间双向映射至 Emacs 文本原语（免适配继承导航、检索、结构化剪贴板与画布常驻的 `C-x C-q` 原位编辑），并通过**无头可编程总线（`egaf-emacs`）**统一暴露数据查询、可扩展动作与 `transient` / 书签集成 |
| **`egfx-mesh`** | [`packages/egfx-mesh`](packages/egfx-mesh) | [emacs-gfx/egfx-mesh](https://github.com/emacs-gfx/egfx-mesh) | **跨主机持久工作区内核**：基于独立 Rust 守护进程 `egfx-meshd`（提供 5 平台预编译二进制），将本机与远程主机的持久会话同 Emacs 界面进程解耦，统一提供 120 FPS 原生 GPU 持久终端、零阻塞 `/mesh:<host>:<path>` 原生 `Dired` 文件系统（本地影子缓存 + 异步 Blake2b 原子校验写回）、零配置 SSH/P2P 组网与远程服务映射 |
| **`egfx-audio`** | [`packages/egfx-audio`](packages/egfx-audio) | [emacs-gfx/egfx-audio](https://github.com/emacs-gfx/egfx-audio) | 零外部依赖三端原生低延迟 PCM 音频流与 32 声道立体声 BGM/SFX 混音器，支持 WAV、OGG/Vorbis（`egfx-audio-load-ogg` / `egfx-audio-load-file`）、程序合成波形与全局静音钩子（`egfx-audio-mute-hook`） |
| **`egfx-wgpu`** | [`packages/egfx-wgpu`](packages/egfx-wgpu) | [emacs-gfx/egfx-wgpu](https://github.com/emacs-gfx/egfx-wgpu) | 零拷贝 Rust `wgpu` 直连 GPU 管线，支持 WGSL 着色器热重载、PNG 纹理、16K 硬件实例化 2D Sprite 合批、3D 深度网格与 CRT/Bloom/Vignette 后处理 |

### 独立应用层（`apps/`）

| 包名 | 目录 | 独立投影仓 | 说明 |
| --- | --- | --- | --- |
| **`egaf-mesh`** | [`apps/egaf-mesh`](apps/egaf-mesh) | [emacs-gfx/egaf-mesh](https://github.com/emacs-gfx/egaf-mesh) | 左右可停靠的多机工作区侧边栏（`M-x egaf-mesh-sidebar`）与全窗工作台（`M-x egaf-mesh`）：图形化一键接入远程主机、管理持久 120 FPS 终端、一键打开 `/mesh:` 远程 Dired、自动发现远端 Web 服务并在右侧内置浏览器打开 |
| **`egaf-monitor`** | [`apps/egaf-monitor`](apps/egaf-monitor) | [emacs-gfx/egaf-monitor](https://github.com/emacs-gfx/egaf-monitor) | 跨主机自适应桌面系统与 Emacs 活动监视器（`M-x egaf-monitor` 与侧栏 `M-x egaf-monitor-sidebar`），覆盖本机与远端进程树、内存、磁盘、网络吞吐与 Emacs 内部状态，支持 `C-s` 跨屏搜索与 `C-x C-q` 像 `proced`/`ibuffer` 一样直接编辑杀进程或关 buffer |
| **`egaf-ncm`** | [`apps/egaf-ncm`](apps/egaf-ncm) | [emacs-gfx/egaf-ncm](https://github.com/emacs-gfx/egaf-ncm) | 长在 Emacs 里的网易云音乐 3.x 原生 GPU 桌面端（`M-x egaf-ncm`）与迷你侧边栏（`M-x egaf-ncm-sidebar`），支持无损 `mpv` 播放、黑胶同步歌词、无头后台 Elisp API、Magit 风格 `transient` 面板、`mode-line` 实时歌词与 Org 时间戳链接 |
| **`egaf-podcast`** | [`apps/egaf-podcast`](apps/egaf-podcast) | [emacs-gfx/egaf-podcast](https://github.com/emacs-gfx/egaf-podcast) | 免登录开放协议原生 GPU 桌面播客客户端（`M-x egaf-podcast`）与迷你播放边栏（`M-x egaf-podcast-sidebar`）：双语公开播客目录、标准 RSS / Podcasting 2.0 / OPML 2.0、Apple Podcasts 与小宇宙公开分享链接直解、SQLite WAL 媒体库与收听统计、对称矢量声波进度条、`mpv` 静音跳过与人声增强、富文本节目简介与逐字稿、Org 时间戳摘录 |
| **`egaf-telegram`** | [`apps/egaf-telegram`](apps/egaf-telegram) | [emacs-gfx/egaf-telegram](https://github.com/emacs-gfx/egaf-telegram) | 基于官方 TDLib（`libtdjson`）的亚毫秒级 60/120 FPS 原生 GPU Telegram 桌面客户端（`M-x egaf-telegram`）与停靠侧边栏（`M-x egaf-telegram-sidebar`）：首帧 `ui-cache.eld` 瞬时水合、全视口媒体画廊与 24 FPS 窗内 GPU 视频播放、二维码/手机号/两步验证登录、SOCKS5 / HTTP / MTProto 代理测速、48 kHz 语音录制与波形、多文件拖拽相册、会话文件夹与超级群话题、行内翻译与语音转文字、Org `tg:` 链接及 Org / Markdown 导出 |
| **`egfx-browser`** | [`apps/egfx-browser`](apps/egfx-browser) | [emacs-gfx/egfx-browser](https://github.com/emacs-gfx/egfx-browser) | 基于 `egfx` 原生系统子视图容器的跨平台 GUI 浏览器（`WKWebView` / `WebKitGTK` / `WebView2`），内置紧凑标签管理、Link Hints、Edit with Emacs、阅读模式、SQLite 历史与书签、广告拦截与多 Profile 隔离 |

### 游戏生态层（`games/` → [`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)）

全部 6 个分层协作的游戏包整体聚合投影到 **[emacs-gfx/egfx-games](https://github.com/emacs-gfx/egfx-games)**，玩家与开发者拉取这 1 个仓库就能获得完整游戏套件：

| 层级 | 包名 | 目录 | 说明 |
| --- | --- | --- | --- |
| **L1 公共底座** | **`egfx-game`** | [`games/egfx-game`](games/egfx-game) | 60 Hz 2D GPU 游戏开发框架（Sprite Atlas、Tiled `.tmj` 地图碰撞、零 GC 固定粒子池、内置 5×7 像素点阵字 `egfx-game-draw-text`、JSON 存档、保存即热重载、`M-x egfx-new-game`）、共享 `egfx-game-shell`（会话登记、时长追踪、解耦老板键）、`egfx-game-i18n`（`egfx-game-language`）、居中说明与改键弹窗，内置 *Starlight Meadow* 与 *Neon Survivors* 两款 60 FPS GPU 作品 |
| **L2 运行时** | **`egfx-retro`** | [`games/egfx-retro`](games/egfx-retro) | 原生 Libretro 复古主机宿主，内置 12 个官方核心与 9 款开源作品一键安装（支持多文件压缩包与免 ROM 核心），提供 Core Options v2、原生键盘回调、30 秒脏 SRAM 自动保存、CRT/LCD 滤镜（`V`）、可视化 `.tiff` 存档槽位（`S`）、4 路手柄与倒带 |
| **L2 运行时** | **`egfx-doom`** | [`games/egfx-doom`](games/egfx-doom) | 原生 C 3D DOOM / *Freedoom*（Phase 1 与 Phase 2）射击宿主，集成纯 C MUS/FM（OPL2 风格）背景音乐合成器与 16 声道 DMX 音效、Pointer Lock 鼠标转向、手柄、`-file` PWAD 模组加载（`egfx-doom-play-pwad`）与一键下载 *Freedoom* WAD |
| **L2 运行时** | **`egfx-tyrian`** | [`games/egfx-tyrian`](games/egfx-tyrian) | 零 SDL2 依赖纯 C 原生 **OpenTyrian** 纵版卷轴空战射击宿主（基于 `egfx_abi.h` v3），原生 320×200 VGA 像素输出、真实 AdLib OPL2 FM 合成配乐与数字音效直通 `egfx-audio`，支持键盘/鼠标/手柄与一键下载免费版 Tyrian 2.1 数据包 |
| **L2 运行时** | **`egfx-bevy`** | [`games/egfx-bevy`](games/egfx-bevy) | 零拷贝 Rust Bevy 0.15 ECS 3D 宿主，内置 5+ 关卡 3D 动作游戏 *Prism Orbit*（`M-x egfx-bevy-play`），支持跟随视角移动、水晶连击、巡逻哨兵与 Emacs 侧边实时 ECS 关卡编辑器（`*egfx-bevy-ecs*`） |
| **L3 统一大厅** | **`egfx-arcade`** | [`games/egfx-arcade`](games/egfx-arcade) | 基于 `egaf` 构建的 **EGFX ARCADE** 26 款双语精选作品统一 GPU 封面墙启动器：分类筛选、即时搜索、收藏与真实游玩时长、解耦老板键，内置基于可选 `egfx-browser` 的 WebGL2/WASM 运行器（固定 `47890` 端口纯 Elisp COOP/COEP 本地服，支持 5 款开源 HTML5/WASM 作品一键离线安装） |

## 快速开始

### 方式一：egfx 归档源一键安装（推荐）

直接把 egfx 归档源 **`https://emacs-gfx.github.io/packages/`** 加入 `package-archives`，配合多镜像预编译原生产物（含 `egfx-meshd`），全程无需本机 C / Rust 编译器：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
;; 国内开发归档源（与 forgejo.vhkd.top 实时同步，含国内预编译二进制加速）：
;; (add-to-list 'package-archives '("egfx" . "https://vhkd.top/egfx/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-mesh RET      ;; 多机持久工作区（自动拉取 egfx / egaf / egfx-mesh）
;; M-x package-install RET egaf-monitor RET   ;; 跨主机 GPU 活动监视器
;; M-x package-install RET egaf-ncm RET       ;; 网易云音乐原生 GPU 客户端
;; M-x package-install RET egaf-podcast RET   ;; 免登录开放协议 GPU 播客客户端
;; M-x package-install RET egaf-telegram RET  ;; 原生 GPU Telegram 桌面客户端
;; M-x package-install RET egfx-browser RET   ;; 原生系统 WebView 浏览器
;; M-x package-install RET egfx-arcade RET    ;; 完整 60 FPS 游戏套件
;; M-x egfx-install-all-native RET            ;; 一键下载全部经 SHA-256 校验的预编译产物
```

### 方式二：从 Monorepo 源码构建

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
# 国内开发仓镜像：git clone https://forgejo.vhkd.top/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
make check
```

```elisp
;; 零启动开销按需加载全仓 15 个包：
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-mesh-sidebar  ;; 多机持久工作区侧边栏
;; M-x egaf-monitor       ;; 跨主机活动监视器
;; M-x egaf-ncm           ;; 网易云音乐 GPU 客户端
;; M-x egaf-podcast       ;; 免登录开放播客 GPU 客户端
;; M-x egaf-telegram      ;; 原生 GPU Telegram 桌面客户端
;; M-x egfx-browser-open  ;; 原生 WebView 浏览器
;; M-x egfx-arcade        ;; 26 款作品 GPU 游戏大厅
```

### 自检与本地数据目录

- **后端自检**：在 GUI Emacs 中运行 `M-x egfx-doctor`、`M-x egfx-audio-doctor`、`M-x egfx-wgpu-doctor`、`M-x egfx-browser-doctor`、`M-x egfx-retro-doctor` 或 `M-x egfx-doom-doctor`。
- **本地存储路径**：预编译动态库与 `egfx-meshd` 缓存在 `~/.cache/emacs-gfx/native/`；用户数据按包存放于 `~/.emacs.d/egfx-browser/profile/`、`~/.emacs.d/egfx-game/`、`~/.emacs.d/egfx-retro/`、`~/.emacs.d/egfx-doom/` 与 `~/.emacs.d/egfx-arcade/library.json`。

## 官网、文档与参与贡献

- **双语官网与在线手册**：[https://emacs-gfx.github.io/zh-cn/](https://emacs-gfx.github.io/zh-cn/)（English / 简体中文）
- **egfx 归档源**：[https://emacs-gfx.github.io/packages/](https://emacs-gfx.github.io/packages/)
- **EGAF 框架与 Emacs 生态融合**：[EGAF 手册](https://emacs-gfx.github.io/zh-cn/egaf/) · [用 EGAF 开发 GUI 应用（英文）](docs/building-egaf-apps.md)
- **多机持久工作区**：[egfx-mesh 与 egaf-mesh 手册](https://emacs-gfx.github.io/zh-cn/egfx-mesh/)
- **原生浏览器手册**：[egfx-browser 手册](https://emacs-gfx.github.io/zh-cn/egfx-browser/)
- **游戏生态与开发指南**：[游戏生态与 EGFX ARCADE](https://emacs-gfx.github.io/zh-cn/game-ecosystem/) · [用 `egfx-game` 开发 GPU 游戏](https://emacs-gfx.github.io/zh-cn/egfx-game/) · [向 EGFX ARCADE 添加游戏（英文）](docs/adding-games.md)
- **原生 C / Rust Provider 开发指南**：[原生扩展指南](https://emacs-gfx.github.io/zh-cn/native-providers/)
- **贡献指南**：见 [CONTRIBUTING.md](CONTRIBUTING.md)（monorepo 分层、`make check` / `make archive` / `make site-build` 与提交规范）
- **网站源码**：[`site/`](site)（Astro + Starlight）
- **兄弟生态**：[ETAF](https://etaf.top/zh-cn/) 在检测到 `egfx` 时以软可选方式接入硬件渲染与视频叠加，`emacs-gfx` 自身保持 100% 独立。

## 赞助支持

Emacs GFX 与本仓库内的全部包均按 GPL-3.0-or-later 免费开源。如果 EGFX 对你的日常工作有帮助，欢迎前往 [支持 EGFX 长期维护](https://emacs-gfx.github.io/zh-cn/sponsor/) 页面扫码赞助（无论金额大小均展示在官网与 GitHub），公开致谢名单见 [赞助者页面](https://emacs-gfx.github.io/zh-cn/sponsors/)。

<p align="center">
  <a href="https://emacs-gfx.github.io/zh-cn/sponsors/"><img src="https://cn.etaf.top/api/egfx-sponsor/sponsors.svg" alt="Emacs GFX Sponsors" width="840"></a>
</p>

## 许可

GPL-3.0-or-later，见 [LICENSE](LICENSE)。
