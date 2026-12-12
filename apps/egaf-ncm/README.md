# egaf-ncm

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egaf/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `apps/egaf-ncm/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Please open all issues and pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

NetEase Cloud Music 3.x native GPU desktop client (`M-x egaf-ncm`), mini-player sidebar (`M-x egaf-ncm-sidebar`), and headless programmable Elisp music engine for stock **GNU Emacs 29.1+**, built declaratively on [`egaf`](https://github.com/emacs-gfx/egaf) and [`egfx`](https://github.com/emacs-gfx/egfx).

## Features

- **1:1 NetEase 3.1 Desktop Chrome**: Responsive left navigation rail (auto-collapsing to a `60px` icon rail in split windows), autocomplete search popover, `76px` vinyl player bar, and three themes (`emacs` pure OKLCH host-theme sync by default, plus authentic `#FC3D49` `netease-light` and `netease-dark`).
- **Full Discovery & Personal Library**: Home banners, daily picks, editorial posters, official playlists, top charts, artists (biography & album tabs), podcast FM tuner, personal roaming FM, liked songs, subscribed albums/artists/podcasts, listening rank, multi-select batch actions, and local lossless FLAC downloads.
- **Immersive 60 FPS Playback**: O(1) GPU-patched black vinyl turntable and equalizer, YRC word-timed & bilingual LRC lyrics, slide-over comments & play queue drawers, EQ presets, variable playback speed, sleep timer, and non-blocking `mpv.sock` IPC.
- **First-Class Emacs Programmability & Ecosystem Fusion**:
  - **Spatial Text-Canvas Isomorphism & Live `C-x C-q` Editing**: `isearch`, `swiper`, `consult-line`, and `avy` composite directly onto the live GPU canvas across full virtualized tables; `M-w` copies substrings or `'egaf-object` songs and `C-y` yanks them into the play queue or playlists; `C-x C-q` edits queues and playlists in place without hiding the GPU canvas (`flush-lines`, `sort-lines`, `reverse-region`, `C-/` undo, `C-c C-c` commit).
  - **Headless Background Engine**: Call any `egaf-ncm-*` Elisp function or enable `egaf-ncm-mode-line-mode` without opening `*egaf-ncm*`; opening `M-x egaf-ncm` later promotes the live headless session into a GPU window with zero state loss.
  - **Magit-Style `transient` Control Panel**: `M-x egaf-ncm-dispatch` (or `?` inside `*egaf-ncm*`) controls transport, EQ, speed, quality, repeat, sleep timer, and one-key playback from any buffer.
  - **Interactive `*NetEase Lyrics*` Buffer & Org Links**: `M-x egaf-ncm-lyrics-buffer` (`L`) opens native bilingual `[MM:SS]` lyrics where `RET` seeks `mpv` to any line; `M-x egaf-ncm-org-insert-link` inserts `[[netease:song:<id>@<sec>]]` Org timestamp links; `C-x r m` bookmarks playlists, albums, artists, or timestamps.

## Installation

### Option 1: egfx Package Archive (Recommended)

Requires `mpv` and `node` on `PATH` for audio playback and NetEase API worker requests:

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

## Interactive Commands & Keys

```elisp
;; M-x egaf-ncm                ;; Open full GPU desktop client
;; M-x egaf-ncm-sidebar        ;; Toggle docked mini-player side window
;; M-x egaf-ncm-dispatch       ;; Magit-style transient panel (from any buffer)
;; M-x egaf-ncm-mode-line-mode ;; Live clickable song + synced lyric in mode-line
;; M-x egaf-ncm-lyrics-buffer  ;; Native Emacs lyrics buffer (RET seeks line)
```

| Key (`*egaf-ncm*`) | Action |
| --- | --- |
| `?` / `C-c C-a` | Open `egaf-ncm-dispatch` `transient` panel / `completing-read` action palette |
| `<left>` / `<right>` / `<up>` / `<down>` | Native Emacs buffer cursor motion across GPU text |
| `C-v` / `M-v` / `C-l` / `TAB` / `S-TAB` | Viewport page scroll, recenter, and jump interactive controls |
| `RET` | Activate song row, link, or button at point |
| `SPC` / `n` / `p` | Play / Pause, Next track, Previous track |
| `[` / `]` / `-` / `=` | Seek `-5s`/`+5s` and Volume `-5%`/`+5%` |
| `f` / `l` / `L` / `w` | Like current track / GPU vinyl lyrics / `*NetEase Lyrics*` buffer / Copy lyric |
| `c` / `u` / `q` / `ESC` | Comments drawer / Play queue drawer / Dismiss overlay or `quit-window` |
| `/` / `t` / `g` / `1`–`8` | Focus search / Cycle theme / Refresh catalog / Switch navigation views |
| `C-s` / `C-SPC` / `M-w` / `C-y` / `C-x C-q` | Live search, visual select, object copy/yank, and in-GUI live visual edit |

## Programmable Elisp API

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
