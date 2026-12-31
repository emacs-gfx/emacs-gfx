# egaf-ncm

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egaf/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `apps/egaf-ncm/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**`egaf-ncm`** is a NetEase Cloud Music 3.x native GPU desktop client (`M-x egaf-ncm`), docked mini-player sidebar (`M-x egaf-ncm-sidebar`), and view-decoupled headless Elisp music engine for stock **GNU Emacs 29.1+**, built declaratively on [`egaf`](https://github.com/emacs-gfx/egaf) and [`egfx`](https://github.com/emacs-gfx/egfx).

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-04-search-and-ret-play.webp" alt="Locate songs via C-s / swiper on the GPU table and press RET directly to play" width="49%">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-05-vinyl-set-mark-copy-lyrics.webp" alt="Press C-SPC set-mark directly on the 60 FPS GPU rotating vinyl lyrics screen to copy lyrics to Org" width="49%">
</p>

## 1. Architecture & Core Capabilities

1. **Adaptive Desktop Chrome & Host-Theme Unity**: Full NetEase 3.1 desktop layout with a responsive left navigation rail (collapsing automatically to a `60px` icon rail in narrow split windows), autocomplete search popover, and `76px` persistent player bar; defaults to `'emacs` OKLCH host-theme synthesis alongside `netease-light` and `netease-dark` brand palettes.
2. **Full Music Catalog, Personal Library & 60 FPS Lossless Audio**:
   - Covers home recommendations, daily picks, editorial playlists, top charts, artist discographies, podcast FM, personal roaming FM, liked tracks, personal playlists, listening ranks, and local lossless FLAC downloads;
   - Driven by non-blocking `mpv.sock` IPC with 60 FPS vinyl turntable motion, word-timed YRC and bilingual LRC synced lyrics, slide-over comments and queue drawers, EQ presets, variable playback speed, and sleep timers.
3. **Headless Audio Service & Deep Emacs Ecosystem Synergy**:
   - **Spatial Text-Canvas Isomorphism & Live Queue Editing**: Search and jump across full virtualized catalogs on the GPU canvas (`isearch`, `swiper`, `consult-line`, `avy`), copy/yank typed `'egaf-object` track entities (`M-w` / `C-y`), and edit play queues or playlists live via `C-x C-q` without hiding the GPU interface (`flush-lines`, `sort-lines`, `reverse-region`, `C-/` undo, `C-c C-c` commit);
   - **Headless Background Execution**: Run `egaf-ncm-mode-line-mode`, `egaf-ncm-dispatch`, or Elisp playback commands without opening `*egaf-ncm*`, then open the GPU client at any time to attach seamlessly to the active session;
   - **Interactive Lyrics Buffer, Org Timestamp Links & Bookmarks**: Open native bilingual `[MM:SS]` lyrics in `*NetEase Lyrics*` (`L`, where `RET` seeks `mpv` to any line), insert `[[netease:song:<id>@<sec>]]` links in Org notes (`M-x egaf-ncm-org-insert-link`), and bookmark views or timestamps (`C-x r m`).

## 2. Installation

### Option 1: egfx Package Archive (Recommended)

Requires `mpv` on `PATH` for audio playback. Auto-detects **Node.js 18+** across Windows, macOS, and Linux, or installs a shared managed portable runtime in one click via the in-app banner (`M-x egaf-nodejs-install`):

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-ncm RET         ;; installs egfx, egaf, egaf-ncm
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
;; M-x egaf-ncm
```

## 3. Interactive Commands & Keys

```elisp
;; M-x egaf-ncm                ;; Open full GPU desktop client
;; M-x egaf-ncm-sidebar        ;; Toggle docked mini-player side window
;; M-x egaf-ncm-dispatch       ;; Magit-style transient panel (from any buffer)
;; M-x egaf-ncm-mode-line-mode ;; Live clickable song + synced lyric in mode-line
;; M-x egaf-ncm-lyrics-buffer  ;; Native Emacs lyrics buffer (RET seeks line)
;; M-x egaf-ncm-quit           ;; Stop background mpv playback and close client
```

| Key (`*egaf-ncm*`) | Action |
| --- | --- |
| `?` / `C-c C-a` | Open `egaf-ncm-dispatch` `transient` panel / `completing-read` action palette |
| `<left>` / `<right>` / `<up>` / `<down>` | Native Emacs buffer cursor motion across GPU text |
| `C-v` / `M-v` / `C-l` / `TAB` / `S-TAB` | Viewport page scroll, recenter, and jump interactive controls |
| `RET` | Activate song row, link, or button at point |
| `SPC` / `n` / `p` | Play / Pause, Next track, Previous track |
| `[` / `]` / `-` / `=` | Seek `-5s`/`+5s` and Volume `-5%`/`+5%` |
| `f` / `a` / `e` / `v` / `r` / `z` | Like current track / Quality / EQ / Speed / Repeat & shuffle / Sleep timer |
| `l` / `L` / `w` / `O` / `M` | GPU vinyl lyrics / `*NetEase Lyrics*` buffer / Copy lyric / Org link / Toggle `mode-line` lyrics |
| `d` / `K` / `m` / `P` / `J` / `S` | Daily picks / Play Liked Music / Private FM / Pick playlist / Jump queue / Play by keyword |
| `c` / `u` / `s` / `q` / `Q` / `ESC` | Comments / Play queue / Mini sidebar / Hide window (keep playing) / Quit client & stop `mpv` / Dismiss overlay |
| `/` / `t` / `F` / `,` / `g` / `1`–`8` | Focus search / Cycle theme / Cycle font / Preferences / Refresh catalog / Switch navigation views |
| `C-s` / `C-SPC` / `M-w` / `C-y` / `C-x C-q` | Live search, visual select, object copy/yank, and in-GUI live visual edit |

## 4. Programmable Elisp API

```elisp
(require 'egaf-ncm)

;; Pure-data queries (auto-starts headless if GUI is not open):
(egaf-ncm-current-song)   ;; => (:id ... :name "理想" :artist "赵雷" ...)
(egaf-ncm-current-lyric)  ;; => (:lyric "..." :trans nil :index 11 ...)
(egaf-ncm-queue)
(egaf-ncm-playlists)

;; Direct playback & audio control:
(egaf-ncm-play-daily)
(egaf-ncm-play-liked)
(egaf-ncm-play-playlist "深夜")
(egaf-ncm-set-eq 'vocal)
(egaf-ncm-set-quality "lossless")

;; Register a custom action (auto-appears in `C-c C-a` and `?` transient):
(egaf-register-action 'egaf-ncm :coding-focus
  (lambda (_app)
    (egaf-ncm-set-eq 'classic)
    (egaf-ncm-set-volume 45)
    (egaf-ncm-play-playlist "纯音"))
  :doc "Coding focus instrumental mode"
  :keys "F")

;; Manipulate GUI queue using standard Emacs buffer editing commands:
(egaf-dom-apply-edit 'egaf-ncm
  (lambda ()
    (flush-lines "Live")
    (reverse-region (point-min) (point-max)))
  'queue)
```
