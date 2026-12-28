# egaf-xyz

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egaf/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `apps/egaf-xyz/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**`egaf-xyz`** is a native GPU Xiaoyuzhou FM (`小宇宙`) desktop podcast client (`M-x egaf-xyz`), docked mini-player sidebar (`M-x egaf-xyz-sidebar`), and headless Elisp podcast engine for stock **GNU Emacs 29.1+** across macOS, Linux, and Windows, built declaratively on [`egaf`](https://github.com/emacs-gfx/egaf) and [`egfx`](https://github.com/emacs-gfx/egfx).

## 1. Core Capabilities

1. **Authentic Three-Tab Xiaoyuzhou Architecture (`发现` · `订阅` · `个人`)**:
   - **`发现` (Discover)**: Full 19-category channel switcher (`近期热门` · `为你推荐` · `全部节目`), **今日编辑精选** & **TA 们的喜欢** quote cards, **小宇宙榜单** (`最热榜` · `锋芒榜` · `新星榜`), **播客寻宝** planet grid, and one-click tilted-planet personalized refresh.
   - **`订阅` (Subscriptions)**: Compact foldable **我的订阅** podcast cover strip (`egaf-ui-fold-strip`) aligned with official Xiaoyuzhou sorting (`最近更新` default · `订阅时间` · `星标置顶`), star toggle, filter pills (`全部更新` · `星标常听` · `未听完`), and chronological episode feed with Shownotes excerpts and resume badges.
   - **`个人` (My Cosmos)**: **小宇宙收听时长 × 星球自转周期** cosmic mileage card with per-podcast listening distribution bars (`累计` · `近 30 天` · `近 7 天`), **我的贴纸特藏** badge wall, and paginated `收听历史` · `我的收藏` · `离线下载` sheets.
2. **Immersive Episode Player & 52px High-Energy Clap Waveform**:
   - Floating rounded capsule mini-player with 360-degree circular sky-cyan progress ring (`egaf-ui-progress-ring`) expanding (`e` or click) into the full Xiaoyuzhou Episode Player with dynamic cover-derived atmosphere tint.
   - Interactive **52px high-energy clap histogram waveform** (`egaf-ui-waveform`) with peak highlights, elapsed and remaining time (`-44:26`), variable-speed `mpv` playback (`0.8x..2.0x`), and direct click/drag seeking.
   - Integrated **节目简介** (clickable `[MM:SS]` chapter pills) · **时间轴文稿** (official transcript + optional `egaf-xyz-transcribe-command` Whisper fallback) · **听友评论** (`+ 标记时点` timestamp insertion).
3. **Cross-Platform Typography, Frictionless Auth & Emacs Synergy**:
   - Six built-in CJK × Latin typography presets (`霞鹜文楷`, `人文宋体`, `现代几何`, `书卷雅楷`, `极客更纱`, `系统原生`) with cross-platform CoreText / Fontconfig / DirectWrite fallback chains, plus `'emacs` OKLCH host theme, `xyz-light`, and `xyz-dark`.
   - Zero-CAPTCHA official Web QR login (plus optional on-demand macOS App credential import and guest URL playback), bi-directional cloud queue & second-level progress sync, clickable `*Xiaoyuzhou Shownotes*` (`N`) / `*Xiaoyuzhou Transcript*` (`L`) buffers, `[[xyz:episode:<eid>@<sec>]]` Org links (`O`), and `C-x C-q` live Text-DOM queue editing.

## 2. Installation

Requires **`mpv`** on `PATH` for background podcast audio playback. **Node.js 18+** is auto-detected across Windows, macOS, and Linux, or installed in one click via the in-app banner (`M-x egaf-nodejs-install`):
- **macOS**: `brew install mpv` (optional: `node`)
- **Linux**: `sudo apt install mpv` (or distro equivalent)
- **Windows**: `winget install mpv` (or `scoop install mpv`)

### Option 1: egfx Package Archive (Recommended)

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-xyz RET         ;; installs egfx, egaf, egaf-xyz
;; M-x egfx-install-all-native RET              ;; downloads SHA-256 verified egfx GPU engine
```

### Option 2: From Source

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
```

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-xyz
```

## 3. Interactive Commands & Keys

```elisp
;; M-x egaf-xyz                ;; Open full Xiaoyuzhou FM GPU client
;; M-x egaf-xyz-sidebar        ;; Toggle docked 36-col mini-player side window
;; M-x egaf-xyz-dispatch       ;; GPU transient control panel (from any buffer)
;; M-x egaf-xyz-set-font       ;; Switch built-in CJK × Latin font presets
;; M-x egaf-xyz-mode-line-mode ;; Live clickable podcast progress in mode-line
;; M-x egaf-xyz-play-url       ;; Stream any Xiaoyuzhou episode URL directly
;; M-x egaf-xyz-quit           ;; Flush progress, stop mpv, and close client
```

| Key (`*egaf-xyz*`) | Action |
| --- | --- |
| `?` / `C-c C-a` | Open `egaf-xyz-dispatch` GPU transient panel / `completing-read` action palette |
| `1` / `2` / `3` | Switch main Xiaoyuzhou tabs: `发现` / `订阅` / `个人` |
| `e` / `s` / `l` / `c` | Toggle Full-Screen Episode Player / `节目简介` / `时间轴文稿` / `听友评论` |
| `u` / `/` / `t` / `F` / `g` | Toggle `待播列表` drawer / Focus search / Cycle theme / Cycle CJK × Latin font preset / Refresh |
| `SPC` / `[` / `]` / `v` | Play / Pause, Rewind `-15s`, Fast-forward `+30s`, Cycle playback speed (`0.8x..2.0x`) |
| `n` / `p` / `-` / `=` | Next episode, Previous episode, Volume `-5%` / `+5%` |
| `f` / `m` | Favorite active episode / Mark current timestamp as high-energy clap (`精彩时间点`) |
| `N` / `L` / `O` / `w` | `*Xiaoyuzhou Shownotes*` / `*Xiaoyuzhou Transcript*` / Insert Org link / Copy timestamp |
| `ESC` / `q` / `Q` | Collapse Episode Player or drawer, then hide window / Quit & stop `mpv` |

## 4. Programmable Elisp API

```elisp
(require 'egaf-xyz)

;; Pure-data queries (auto-starts headless if GUI is not open):
(egaf-xyz-current-episode)         ;; => (:eid ... :title "..." :pos 754.0 :duration 3420.0 ...)
(egaf-xyz-current-transcript-line) ;; => (:text "..." :sec 754.0 :index 2)
(egaf-xyz-queue)
(egaf-xyz-subscriptions)

;; Direct playback, speed, typography & URL streaming:
(egaf-xyz-play-inbox)
(egaf-xyz-play-url "https://www.xiaoyuzhoufm.com/episode/676a1001e99bdef7d3990001")
(egaf-xyz-set-speed 1.25)
(egaf-xyz-set-font 'wenkai)
```
