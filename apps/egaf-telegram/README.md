# egaf-telegram

Sub-millisecond, 60/120 FPS declarative GPU Telegram Desktop client for GNU Emacs 29.1+, built on **EGAF** (`packages/egaf`) and **EGFX** (`packages/egfx`) over official **TDLib** (`libtdjson`).

## Highlights

- **Sub-Millisecond Signal-Isolated Architecture**:
  - Fine-grained `egaf-defcomponent` isolation (`chat-list`, `conv-header`, `voice-pill`, `timeline` with O(1) per-message VNode memoization, `composer`, `info-dock`, `overlays`, and `media-viewer`) so typing in the composer or rendering 24 FPS video frames never touches sibling panes or message bubbles.
  - Incremental O(1) `chats_patched` TDLib event streaming, non-blocking `< 3 ms` local SQLite chat switching with background `chat_synced` hydration, and thumbnail-first bubble rendering.
- **Full-Screen Cinema Media Gallery & 24 FPS In-Emacs GPU Video Player**:
  - Edge-to-edge 100% viewport media gallery (`V` or click any photo, album tile, video, GIF, or round video note) with live circular download progress and automatic playback on completion.
  - Synchronized 24 FPS GPU MJPEG ring streaming (`scripts/video-frame-stream.py` + `mpv`/`ffplay` audio) with interactive `egaf-ui-slider` timeline scrubbing and hover timestamp preview, Play/Pause (`SPC`), Speed (`1x..2x`, `v`), Mute (`m`), Loop (`l`), GPU Zoom (`+`/`-`/`0`/wheel/double-click + drag-pan), `90°` Rotate (`r`), chat-wide Thumbnail Filmstrip (`[`/`]`), Save to `~/Downloads` (`s`), Copy (`c`), External `mpv` (`x`), and Frame Fullscreen (`f`).
- **Complete Telegram Desktop & Telega Feature Set**:
  - **All Message Content Types**: Rich formatted text (`bold`, `italic`, `underline`, `strike`, `code`, `pre`, `quote` blockquotes, interactive click-to-reveal text & media `spoiler`s, `/bot_commands`, `@mentions`, `#hashtags`, URLs, and Link Previews), `2x2` / `2+3` Media Albums, Photos, Videos, GIFs, circular Round Video Notes, 36-bar 5-bit Voice Waveforms, Audio, Stickers, Animated Emojis, Documents, Interactive Polls, Contact cards, Location/Venue cards, Animated Dice, Call cards, and **Inline Bot Keyboards** (`reply_markup` URL / callback / switch-inline buttons).
  - **Composer & Batch Workflows**: Tabbed `Emoji · Stickers · GIFs` picker (`☺`), Clipboard PNG Image Paste (`C-c C-v`), Create Poll modal (`P`), Send Animated Dice (`🎲`), Send Without Sound & Schedule Message (right-click on `➤`), Multi-Message Batch Selection (`m`), 1-click Save to Saved Messages (`B`), Thread Replies viewer (`↩ N`), Official `t.me` Link Copy (`L`), Join by Invite Link / `@username`, Jump to Next Unread Chat (`u`), and floating `↓` Scroll-to-Bottom FAB.
  - **Three High-Craft Themes & Emacs Integration**: Preserves the native Emacs `mode-line`, defaults to `emacs` OKLCH host-theme harmony alongside `tg-night` and `tg-day`, and provides `M-x egaf-telegram`, `M-x egaf-telegram-sidebar`, `?` (`egaf-telegram-dispatch`), `M-x egaf-telegram-search`, `E` (`egaf-telegram-chat-buffer`), `O` (`tg:` Org links), `egaf-telegram-mode-line-mode`, and Spatial Text-DOM (`C-s`, `M-w`, `C-x C-q`).

## Quick Start

```elisp
(require 'egaf-telegram)
;; M-x egaf-telegram          ;; open full responsive Telegram Desktop workstation
;; M-x egaf-telegram-sidebar  ;; toggle docked side-window Telegram client
;; M-x egaf-telegram-search   ;; centered GPU Chat Switcher Omnibox
```

## Verify

```sh
make -C apps/egaf-telegram check
```
