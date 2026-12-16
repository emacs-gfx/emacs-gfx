# EGFX Games（`emacs-gfx/egfx-games`）

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/game-ecosystem/">中文手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓库</a>
</p>

> **只读聚合投影仓库。** 本仓库镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `games/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**EGFX Games** 汇聚了面向原版 **GNU Emacs 29.1+** 的跨平台 60 FPS 原生游戏生态，运行在 [`egfx`](https://github.com/emacs-gfx/egfx)、[`egfx-audio`](https://github.com/emacs-gfx/egfx-audio)（支持 WAV、OGG/Vorbis 与程序合成）与 [`egfx-wgpu`](https://github.com/emacs-gfx/egfx-wgpu) 之上。

## 实机界面展示

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egfx-arcade.webp" alt="EGFX ARCADE 26 款精选作品统一 GPU 封面墙启动器" width="100%">
</p>

<table>
  <tr>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/arcade-live-coding.webp" alt="Emacs 实时热重载：在 60 FPS egfx-game 旁修改 tuning.el 保存即时生效" width="100%">
      <br><sub><strong>保存即热重载</strong>：在 60 FPS <code>egfx-game</code> 窗口旁编辑 <code>tuning.el</code>，按 <code>C-x C-s</code> 立即生效</sub>
    </td>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/arcade-controls-modal.webp" alt="居中浮动玩法说明与方向键优先改键子 frame 弹窗" width="100%">
      <br><sub><strong>居中说明与实时改键</strong>：双语浮动 child-frame 说明（<code>?</code>）与方向键优先改键面板（<code>K</code>）</sub>
    </td>
  </tr>
</table>

## 包含的 6 个分层包

| 层级 | 包名 | 目录 | 职责 |
| --- | --- | --- | --- |
| **L1 公共底座** | **`egfx-game`** | [`egfx-game/`](egfx-game) | 60 Hz 2D GPU 游戏框架（Sprite Atlas、Tiled `.tmj` 地图碰撞、零 GC 固定粒子池、内置 5×7 像素字 `egfx-game-draw-text`、JSON 存档、热重载、`M-x egfx-new-game`）、共享 `egfx-game-shell`（会话登记、时长追踪、解耦老板键）、`egfx-game-i18n`（`egfx-game-language`）、居中说明与方向键优先改键（`K`），内置 *Starlight Meadow* 与 *Neon Survivors* 两款 60 FPS GPU 作品 |
| **L2 运行时** | **`egfx-retro`** | [`egfx-retro/`](egfx-retro) | 原生 Libretro 复古主机宿主，内置 12 个官方核心（`mgba`、`snes9x`、`fceumm`、`tic80`、`wasm4`、`2048`、`nxengine`、`tyrquake`、`retro8`、`scummvm`、`gambatte`、`mrboom`）与 9 款开源作品一键安装（支持多文件压缩包与免 ROM 核心），具备 Core Options v2、键盘回调、30 秒脏 SRAM 自动保存、CRT/LCD 滤镜（`V`）、可视化 `.tiff` 存档槽位（`S`）、4 路手柄与倒带 |
| **L2 运行时** | **`egfx-doom`** | [`egfx-doom/`](egfx-doom) | 原生 C 3D DOOM / *Freedoom*（Phase 1 与 Phase 2）射击宿主，集成纯 C MUS/FM（OPL2 风格）背景音乐合成器与 16 声道 DMX 音效、Pointer Lock 鼠标转向、手柄、`-file` PWAD 模组加载（`egfx-doom-play-pwad`）与一键下载 *Freedoom* WAD |
| **L2 运行时** | **`egfx-tyrian`** | [`egfx-tyrian/`](egfx-tyrian) | 零 SDL2 依赖纯 C 原生 **OpenTyrian** 纵版卷轴空战射击宿主（基于 `egfx_abi.h` v3），原生 320×200 VGA 像素输出、真实 AdLib OPL2 FM 合成配乐与数字音效直通 `egfx-audio`，支持键盘/鼠标/手柄与一键下载免费版 Tyrian 2.1 数据包 |
| **L2 运行时** | **`egfx-bevy`** | [`egfx-bevy/`](egfx-bevy) | 零拷贝 Rust Bevy 0.15 ECS 3D 宿主，内置 5+ 关卡 3D 动作作品 *Prism Orbit*（`M-x egfx-bevy-play`），支持视角相对移动、棱镜连击、猩红哨兵与 Emacs 侧边实时 ECS 关卡编辑（`c`/`h`/`s`/`i` 联动 `*egfx-bevy-ecs*`） |
| **L3 统一大厅** | **`egfx-arcade`** | [`egfx-arcade/`](egfx-arcade) | **EGFX ARCADE** 26 款双语精选作品统一 GPU 封面墙启动器：一体式 62 px GPU 顶栏、分类筛选、即时搜索、收藏与真实游玩时长、解耦老板键，内置基于可选 [`egfx-browser`](https://github.com/emacs-gfx/egfx-browser) 的 WebGL2/WASM 运行器（固定 `47890` 端口 COOP/COEP 本地服与 5 款开源作品一键离线安装） |

## 26 款双语精选游戏库

- **L1 内置 GPU 作品（`egfx-game`，2 款）**：*Starlight Meadow*、*Neon Survivors*
- **L2 原生 3D 射击（`egfx-doom`，2 款）**：*Freedoom: Phase 1*、*Freedoom: Phase 2*
- **L2 原生 C 纵版空战（`egfx-tyrian`，1 款）**：*OpenTyrian*（4 大战役经典空战射击，内置真实 OPL2 FM 配乐）
- **L2 原生 3D ECS（`egfx-bevy`，1 款）**：*Prism Orbit 3D*
- **L2 复古主机与经典移植（`egfx-retro`，9 款）**：*Celeste Classic*、*Apotris*、*Cave Story*、*LibreQuake*、*Celeste Classic 2*、*Beneath a Steel Sky*、*Tobu Tobu Girl Deluxe*、*uCity*、*Mr. Boom*
- **L3 网页 WebGL2 / HTML5（`egfx-arcade-webgame`，11 款）**：*Slow Roads*、*Townscaper*（官方网页试玩）、*PolyTrack*、*Sandspiel*（一键离线）、*Spelunky Classic HD*（一键离线）、*shapez*（官方网页试玩）、*TETR.IO*、*Lichess*、*A Dark Room*（一键离线）、*HexGL*（一键离线）、*2048*（一键离线），并自动发现本地离线 HTML5/Godot/WASM 包与用户注册作品

## 安装

### 方式一：egfx 归档源一键安装（推荐）

通过 `package-install` 自动拉齐 `egfx`、`egfx-audio`、`egfx-wgpu`、`egfx-game`、`egfx-retro`、`egfx-doom`、`egfx-tyrian` 与 `egfx-arcade`（按需另装 `egfx-browser` 畅玩网页作品，或 `egfx-bevy` 体验 *Prism Orbit*）：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-arcade RET
;; M-x egfx-install-all-native RET
;; M-x egfx-arcade RET
```

### 方式二：源码安装

把 L0 底层包（`egfx`、`egfx-audio`、`egfx-wgpu`，可选 `egfx-browser` 用于网页游戏）与本仓库一起加入 `load-path`：

```elisp
;; L0 基础库（来自 emacs-gfx/emacs-gfx 或各独立仓）：
(dolist (dir '("/path/to/egfx" "/path/to/egfx-audio" "/path/to/egfx-wgpu"
               "/path/to/egfx-browser"))
  (when (file-directory-p dir)
    (add-to-list 'load-path dir)))

;; 游戏套件（本仓库）：
(dolist (sub '("egfx-game" "egfx-retro" "egfx-doom" "egfx-tyrian" "egfx-bevy" "egfx-arcade"))
  (add-to-list 'load-path (expand-file-name sub "/path/to/egfx-games")))

(require 'egfx-arcade)
;; 打开 26 款作品 EGFX ARCADE 游戏库：
;; M-x egfx-arcade
;; 或直接启动内置旗舰作品：
;; M-x egfx-game-starlight-play
;; M-x egfx-game-neon-play
;; M-x egfx-bevy-play
```

本机未装 C / Rust 编译器时，在 GUI Emacs 中运行 `M-x egfx-install-all-native` 一键下载全部经 SHA-256 校验的预编译原生模块（支持多镜像自动回退）。

## 操控、双语、自检与本地数据目录

- **方向键优先与实时改键**：`egfx-game`、`egfx-retro`、`egfx-doom`、`egfx-tyrian` 均以方向键为默认配置，按 `K` 随时打开居中改键面板修改并持久化。
- **随时切回 Emacs 与全局老板键**：游戏中按 `ESC` 立即归还键盘焦点给 Emacs；按 `?` 查看或隐藏操作说明；在 `EGFX ARCADE` 中按 `B`（`egfx-arcade-boss-key` / `egfx-game-shell-boss-key`）或点右上角「隐藏」静音并暂停全部运行中的游戏。
- **双语切换**：通过 `egfx-game-language`（`'auto` / `'en` / `'zh-cn`）统一切换大厅标签、说明弹窗、改键界面与状态栏提示。
- **自检命令**：在 GUI Emacs 中运行 `M-x egfx-doctor`、`M-x egfx-audio-doctor`、`M-x egfx-wgpu-doctor`、`M-x egfx-retro-doctor`、`M-x egfx-doom-doctor` 与 `M-x egfx-tyrian-doctor` 查看后端就绪状态。
- **本地数据目录**：
  - 预编译原生模块：`~/.cache/emacs-gfx/native/`
  - 自定义按键与 `egfx-game` 存档：`~/.emacs.d/egfx-game/keybindings.json`
  - 大厅收藏与游玩时长（`:seconds`）：`~/.emacs.d/egfx-arcade/library.json`
  - Libretro 核心 / ROM / 存档 / 系统文件：`~/.emacs.d/egfx-retro/{cores,roms,saves,system}/`
  - Freedoom WAD 与存档：`~/.emacs.d/egfx-doom/{wads,saves}/`
  - 本地离线 HTML5/WASM 游戏包：`~/.emacs.d/egfx-webgame/games/`

## 文档

- 在线手册：[游戏生态与 EGFX ARCADE](https://emacs-gfx.github.io/zh-cn/game-ecosystem/) · [用 `egfx-game` 开发 GPU 游戏](https://emacs-gfx.github.io/zh-cn/egfx-game/)
- 新增游戏开发指南：[Adding Games to EGFX ARCADE](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/adding-games.md)
- [English README](README.md)

## 参与贡献

本仓库为只读聚合投影。请前往主仓库 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)** 提交 Issue 与 Pull Request，规范见 [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md)。

## 许可

GPL-3.0-or-later，见 [LICENSE](LICENSE)。
