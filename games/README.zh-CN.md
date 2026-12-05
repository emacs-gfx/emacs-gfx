# EGFX Games（`emacs-gfx/egfx-games`）

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/game-ecosystem/">中文手册</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓库</a>
</p>

> 本仓库为 [`emacs-gfx/emacs-gfx`](https://github.com/emacs-gfx/emacs-gfx) 中 `games/` 目录的**只读聚合投影**，提交 Issue 与 PR 请前往主仓库。

**EGFX Games** 汇聚了面向原版 **GNU Emacs 29.1+** 的跨平台 60 FPS 原生游戏生态，运行在 [`egfx`](https://github.com/emacs-gfx/egfx)、[`egfx-audio`](https://github.com/emacs-gfx/egfx-audio) 与 [`egfx-wgpu`](https://github.com/emacs-gfx/egfx-wgpu) 之上。

## 包含的 5 个分层包

| 层级 | 包名 | 目录 | 职责 |
| --- | --- | --- | --- |
| **L1 公共底座** | **`egfx-game`** | [`egfx-game/`](egfx-game) | 60 Hz 2D GPU 游戏框架（Sprite Atlas、Tiled `.tmj` 地图碰撞、粒子、JSON 存档、热重载、`M-x egfx-new-game`）、共享居中说明弹窗与方向键优先改键（`K`），内置 3 世界平台跳跃游戏 *Starlight Meadow* |
| **L2 运行时** | **`egfx-retro`** | [`egfx-retro/`](egfx-retro) | 原生 Libretro 复古主机宿主（`mGBA`、`Snes9x`、`FCEUmm`、`TIC-80`、`WASM-4`、`2048`），支持一键安装核心与开源 GBA 作品（*Celeste Classic*、*Apotris*）、4 路手柄、TIFF 存档缩略图与倒带 |
| **L2 运行时** | **`egfx-doom`** | [`egfx-doom/`](egfx-doom) | 原生 C 3D DOOM / *Freedoom* 射击宿主，支持 Pointer Lock 鼠标转向、手柄、16 声道 DMX 音效与一键下载 *Freedoom* WAD |
| **L2 运行时** | **`egfx-bevy`** | [`egfx-bevy/`](egfx-bevy) | 零拷贝 Rust Bevy 0.15 ECS 3D 宿主，配套 Emacs 实时实体检视器 |
| **L3 统一大厅** | **`egfx-arcade`** | [`egfx-arcade/`](egfx-arcade) | **EGFX ARCADE** 统一 GPU 封面墙启动器：一体式 GPU 顶栏、分类筛选、即时搜索、收藏统计、内置基于可选 [`egfx-browser`](https://github.com/emacs-gfx/egfx-browser) 的 WebGL2/WASM 运行器与全局静音隐藏 |

## 快速开始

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

若本机未装 C / Rust 编译器，可在 GUI Emacs 中运行 `M-x egfx-install-native` 一键下载预编译原生模块。

## 操控与自定义

- **方向键优先与实时改键**：`egfx-game`、`egfx-retro`、`egfx-doom` 均以方向键为默认配置，按 `K` 可随时打开居中改键面板修改并持久化。
- **随时切回 Emacs**：游戏中按 `ESC` 立即归还键盘焦点给 Emacs；按 `?` 查看或隐藏操作说明；在 `EGFX ARCADE` 中按 `B` 或点右上角「隐藏」静音并暂停全部运行中的游戏。

## 文档与许可

- 在线手册：[游戏生态与 EGFX ARCADE](https://emacs-gfx.github.io/zh-cn/game-ecosystem/) · [用 `egfx-game` 开发 GPU 游戏](https://emacs-gfx.github.io/zh-cn/egfx-game/)
- 遵循 GPL-3.0-or-later 许可。
