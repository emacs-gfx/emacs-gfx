# egaf-telegram

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egaf/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `apps/egaf-telegram/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**`egaf-telegram`** is a sub-millisecond, 60/120 FPS declarative GPU Telegram Desktop client (`M-x egaf-telegram`), docked sidebar (`M-x egaf-telegram-sidebar`), and programmable Elisp Telegram bridge built on [`egaf`](https://github.com/emacs-gfx/egaf) and [`egfx`](https://github.com/emacs-gfx/egfx) over official **TDLib** (`libtdjson`) for stock **GNU Emacs 29.1+** across macOS, Linux, and Windows.

## 1. Highlights

1. **Zero-Flash Startup, Signal-Isolated Panes & Height-Exact Virtualization**:
   - **Frame-0 Pre-Hydration**: Restores `ui-cache.eld` together with pre-mount palette and CJK × Latin typography before Frame 0 renders, opening directly into your conversation workspace while `scripts/tdlib-worker.py` completes TDLib `authorizationStateReady` sync in the background.
   - **Sub-Millisecond Component Isolation**: Fine-grained `egaf-defcomponent` boundaries (`folder-rail`, `chat-list`, `conv-header`, `voice-pill`, `timeline` with O(1) per-message VNode memoization and height-exact virtualization, `composer`, `info-dock`, `overlays`, and `media-viewer`) ensure typing in the composer or playing 24 FPS video never rebuilds sibling panes or message bubbles.
2. **Full-Screen Cinema Media Gallery & 24 FPS In-Emacs GPU Video Player**:
   - Edge-to-edge 100% viewport media gallery (`V` or click any photo, album tile, video, GIF, or round video note) with live circular download progress and automatic playback on completion.
   - Synchronized 24 FPS GPU MJPEG ring streaming (`scripts/video-frame-stream.py` + `mpv`/`ffplay` audio) with interactive timeline scrubbing, Play/Pause (`SPC`), Speed (`1x..2x`, `v`), Mute (`m`), Loop (`l`), GPU Zoom (`+`/`-`/`0`/wheel/double-click + drag-pan), `90°` Rotate (`r`), chat-wide Thumbnail Filmstrip (`[`/`]`), Save to `~/Downloads` (`s`), Copy (`c`), External `mpv` (`x`), and Frame Fullscreen (`f`).
3. **Complete Telegram Desktop & Telega Power Workflow**:
   - **Authentication, Proxy, Storage & Active Devices**: Zero-dependency ISO/IEC 18004 QR Code scan login and Phone / 2FA cloud-password login in an isolated `~/.emacs.d/egaf-telegram/` database (`0600` settings, never colliding with `~/.telega`); custom `Direct / SOCKS5 / HTTP / MTProto` proxy editor with live `Apply & Ping` latency; TDLib `optimizeStorage` 1-click media cache cleanup; and `Active Devices` session manager.
   - **Rich Messaging, Voice, Albums & Deep History**: Live 48 kHz Opus `.ogg` voice note recording (`C-c r`) with 5-bit TDLib waveform encoding; OS multi-file Drag-and-Drop album preview (compressed Photo/Video vs original Document, Spoiler toggle, Silent toggle, Caption, `+1h` Schedule); Clipboard PNG paste (`C-c C-v`); `@member` and `/command` autocomplete; tabbed `Emoji · Stickers · GIFs` picker & Sticker Pack preview modal; Polls (`P`); inline translation (`T`); Voice-to-Text (`X`); fenced code cards (`Copy` / `Buffer`); 36-emoji reaction picker; cross-history jump (`load_around_message`, `C-c d` Jump to Date, `C-c P` Pinned list, `u` Next Unread, `@` Mention FAB); and Chat Folders & Supergroup Forum Topics.
   - **Native Emacs Theme Harmony, CJK × Latin Typography & Text Synergy**: Preserves the native Emacs `mode-line`, defaults to the `'emacs` OKLCH host-theme palette alongside `tg-night` and `tg-day` (`t`), shares EGAF's 6 curated CJK × Latin typography presets (`wenkai`, `source-sans`, `source-serif`, `sarasa`, `emacs`, `system` via `F`, plus free `Latin × CJK` pairing, UI vector zoom, and global appearance defaults), shares a single TDLib worker across `egaf-telegram`, `egaf-telegram-sidebar`, and `egaf-telegram-mode-line-mode`, and integrates `M-x egaf-telegram-search` (`C-c j`), `M-x egaf-telegram-send-region`, `M-x egaf-telegram-send-buffer`, `M-x egaf-telegram-send-file`, `M-x egaf-telegram-chat-buffer` (`E`), `M-x egaf-telegram-export-chat` (`C-c e`, Org/Markdown), `[[tg:chat:<cid>/msg:<mid>]]` Org links (`O`), and Spatial Text-DOM (`C-s`, `M-w`, `C-x C-q`).

## 2. Installation

Runtime dependencies: **Python 3.8+** (standard library `ctypes` only) and official **TDLib** (`libtdjson`), plus optional **`mpv`** and **`ffmpeg`** for voice notes and 24 FPS in-window video playback:
- **macOS**: `brew install tdlib mpv ffmpeg`
- **Linux**: install `libtdjson` (or build TDLib into `~/td/tdlib`), `mpv`, and `ffmpeg`
- **Windows**: install `tdjson.dll` (MSYS2 UCRT64 / Scoop / `~/td/tdlib/bin`), `python3`, `mpv`, and `ffmpeg`

### Option 1: egfx Package Archive (Recommended)

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-telegram RET    ;; installs egfx, egaf, egaf-telegram
;; M-x egfx-install-all-native RET              ;; downloads SHA-256 verified egfx GPU engine
```

### Option 2: From Source (Monorepo)

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
```

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-telegram
```

## 3. Commands & Shortcuts

```elisp
;; M-x egaf-telegram                ;; Open the full GPU Telegram Desktop client
;; M-x egaf-telegram-sidebar        ;; Toggle the docked side-window Telegram client
;; M-x egaf-telegram-dispatch       ;; Open centered GPU Command & Help Palette (?)
;; M-x egaf-telegram-search         ;; Centered GPU Chat Switcher Omnibox (C-c j)
;; M-x egaf-telegram-send-region    ;; Send active buffer region as code block to Telegram
;; M-x egaf-telegram-send-buffer    ;; Send current buffer text or visited file to Telegram
;; M-x egaf-telegram-send-file      ;; Send local file (or Dired file at point) to Telegram
;; M-x egaf-telegram-chat-buffer    ;; Project conversation into native Emacs buffer (E)
;; M-x egaf-telegram-export-chat    ;; Export conversation or marked messages to Org / MD (C-c e)
;; M-x egaf-telegram-org-insert-link ;; Copy or insert Org [[tg:chat:<cid>/msg:<mid>]] link (O)
;; M-x egaf-telegram-mode-line-mode ;; Display live clickable unread badge in mode-line
;; M-x egaf-telegram-quit           ;; Stop TDLib worker, media players, and close buffers (Q)
```
