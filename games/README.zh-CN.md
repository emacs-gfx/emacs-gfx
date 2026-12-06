# EGFX Games（`emacs-gfx/egfx-games`）

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/game-ecosystem/">中文手册</a> · <a href="https://emacs-gfx.github.io/packages/">ELPA 源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓库</a>
</p>

> **只读聚合投影仓库。** 本仓库镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `games/` 目录。所有 Issue 与 Pull Request 请提交至 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**EGFX Games** 汇聚了面向原版 **GNU Emacs 29.1+** 的跨平台 60 FPS 原生游戏生态，运行在 [`egfx`](https://github.com/emacs-gfx/egfx)、[`egfx-audio`](https://github.com/emacs-gfx/egfx-audio) 与 [`egfx-wgpu`](https://github.com/emacs-gfx/egfx-wgpu) 之上。

## 包含的 5 个分层包

| 层级 | 包名 | 目录 | 职责 |
| --- | --- | --- | --- |
| **L1 公共底座** | **`egfx-game`** | [`egfx-game/`](egfx-game) | 60 Hz 2D GPU 游戏框架（Sprite Atlas、Tiled `.tmj` 地图碰撞、粒子、JSON 存档、热重载、`M-x egfx-new-game`）、共享居中说明弹窗与方向键优先改键（`K`），内置 3 世界平台跳跃游戏 *Starlight Meadow* |
| **L2 运行时** | **`egfx-retro`** | [`egfx-retro/`](egfx-retro) | 原生 Libretro 复古主机宿主（`mGBA`、`Snes9x`、`FCEUmm`、`TIC-80`、`WASM-4`、`2048`），支持一键安装核心与开源 GBA 作品（*Celeste Classic*、*Apotris*）、4 路手柄、TIFF 存档缩略图与倒带 |
| **L2 运行时** | **`egfx-doom`** | [`egfx-doom/`](egfx-doom) | 原生 C 3D DOOM / *Freedoom* 射击宿主，支持 Pointer Lock 鼠标转向、手柄、16 声道 DMX 音效与一键下载 *Freedoom* WAD |
| **L2 运行时** | **`egfx-bevy`** | [`egfx-bevy/`](egfx-bevy) | 零拷贝 Rust Bevy 0.15 ECS 3D 宿主，配套 Emacs 实时实体检视器 |
| **L3 统一大厅** | **`egfx-arcade`** | [`egfx-arcade/`](egfx-arcade) | **EGFX ARCADE** 统一 GPU 封面墙启动器：一体式 62 px GPU 顶栏、分类筛选、即时搜索、收藏统计、内置基于可选 [`egfx-browser`](https://github.com/emacs-gfx/egfx-browser) 的 WebGL2/WASM 运行器与全局静音隐藏 |

## 安装

### 方式一：官方 ELPA 源一键安装（推荐）

通过 `package-install` 自动拉齐 `egfx`、`egfx-audio`、`egfx-wgpu`、`egfx-game`、`egfx-retro`、`egfx-doom` 与 `egfx-arcade`（按需另装 `egfx-browser` 畅玩网页作品，或 `egfx-bevy` 体验 Bevy 3D）：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-arcade RET
;; M-x egfx-install-native RET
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
(dolist (sub '("egfx-game" "egfx-retro" "egfx-doom" "egfx-bevy" "egfx-arcade"))
  (add-to-list 'load-path (expand-file-name sub "/path/to/egfx-games")))

(require 'egfx-arcade)
;; 打开 EGFX ARCADE 游戏库：
;; M-x egfx-arcade
;; 或直接玩内置的 Starlight Meadow：
;; M-x egfx-game-starlight-play
```

本机未装 C / Rust 编译器时，在 GUI Emacs 中运行 `M-x egfx-install-native` 一键下载经 SHA-256 校验的预编译原生模块。

## 操控、自检与本地数据目录

- **方向键优先与实时改键**：`egfx-game`、`egfx-retro`、`egfx-doom` 均以方向键为默认配置，按 `K` 随时打开居中改键面板修改并持久化。
- **随时切回 Emacs**：游戏中按 `ESC` 立即归还键盘焦点给 Emacs；按 `?` 查看或隐藏操作说明；在 `EGFX ARCADE` 中按 `B` 或点右上角「隐藏」静音并暂停全部运行中的游戏。
- **自检命令**：在 GUI Emacs 中运行 `M-x egfx-doctor`、`M-x egfx-audio-doctor`、`M-x egfx-wgpu-doctor`、`M-x egfx-retro-doctor` 与 `M-x egfx-doom-doctor` 查看后端就绪状态。
- **本地数据目录**：
  - 预编译原生模块：`~/.cache/emacs-gfx/native/`
  - 自定义按键与 `egfx-game` 存档：`~/.emacs.d/egfx-game/keybindings.json`
  - Libretro ROM / 存档 / 系统文件：`~/.emacs.d/egfx-retro/{roms,saves,system}/`
  - Freedoom WAD 与存档：`~/.emacs.d/egfx-doom/{wads,saves}/`

## 文档

- 在线手册：[游戏生态与 EGFX ARCADE](https://emacs-gfx.github.io/zh-cn/game-ecosystem/) · [用 `egfx-game` 开发 GPU 游戏](https://emacs-gfx.github.io/zh-cn/egfx-game/)
- [English README](README.md)

## 参与贡献

本仓库为只读聚合投影。请前往主仓库 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)** 提交 Issue 与 Pull Request，规范见 [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md)。

## 许可

GPL-3.0-or-later，见 [LICENSE](LICENSE)。
