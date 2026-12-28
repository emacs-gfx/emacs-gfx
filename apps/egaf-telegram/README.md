# egaf-telegram

Sub-millisecond, 60/120 FPS declarative GPU Telegram Desktop client for GNU Emacs 29.1+, built on **EGAF** (`packages/egaf`) and **EGFX** (`packages/egfx`) over official **TDLib** (`libtdjson`).

## Highlights

- **Zero-Flash Startup & Sub-Millisecond Signal-Isolated Architecture**:
  - Frame-0 pre-hydration (`ui-cache.eld` + pre-mount palette and CJK × Latin typography resolution) renders the live conversation workspace immediately on launch while `scripts/tdlib-worker.py` completes TDLib `authorizationStateReady` sync in the background.
  - Fine-grained `egaf-defcomponent` isolation (`folder-rail`, `chat-list`, `conv-header`, `voice-pill`, `timeline` with O(1) per-message VNode memoization, `composer`, `info-dock`, `overlays`, and `media-viewer`) so typing in the composer or rendering 24 FPS video frames never rebuilds sibling panes or message bubbles.
- **Full-Screen Cinema Media Gallery & 24 FPS In-Emacs GPU Video Player**:
  - Edge-to-edge 100% viewport media gallery (`V` or click any photo, album tile, video, GIF, or round video note) with live circular download progress and automatic playback on completion.
  - Synchronized 24 FPS GPU MJPEG ring streaming (`scripts/video-frame-stream.py` + `mpv`/`ffplay` audio) with interactive timeline scrubbing, Play/Pause (`SPC`), Speed (`1x..2x`, `v`), Mute (`m`), Loop (`l`), GPU Zoom (`+`/`-`/`0`/wheel/double-click + drag-pan), `90°` Rotate (`r`), chat-wide Thumbnail Filmstrip (`[`/`]`), Save to `~/Downloads` (`s`), Copy (`c`), External `mpv` (`x`), and Frame Fullscreen (`f`).
- **Complete Telegram Desktop & Telega Feature Set**:
  - **Voice Recording, Autocomplete & Pre-Send Attachment Preview**: Live 48 kHz Opus `.ogg` voice note recording (`🎤` or `C-c r`) with 5-bit TDLib waveform encoding; composer `@member` mention and `/command` bot command autocomplete (`TAB` / `RET` / `↑` / `↓`); pre-send Attachment Preview modal (compressed Photo/Video vs original Document, Spoiler blur toggle, Silent toggle, Caption, and `+1h` Schedule); Clipboard PNG Image Paste (`C-c C-v`); Scheduled Messages Queue (`C-c q`, `Send Now` / `Delete`); Tabbed `Emoji · Stickers · GIFs` picker (`☺`); Create Poll modal (`P`); and Animated Dice (`🎲`).
  - **Deep History Penetration & Unread Navigation**: Cross-history context jump (`load_around_message`) when clicking unloaded Reply Quotes, Pinned Banner, All Pinned Messages modal (`C-c P`), Global Message Search hits, or `org-mode` `tg:` links, with floating `↓` returning cleanly to live latest messages; Jump to Date (`C-c d`, `YYYY-MM-DD`); Jump to Next Unread Chat (`u`); and floating `@` Unread Mention (`@`) and `♥` Unread Reaction FABs.
  - **AI Translation, Voice-to-Text, Code Cards & Full Reactions**: Inline Message Translation (`T`, TDLib `translateText` with proxy-aware HTTPS fallback); Voice-to-Text speech recognition (`→A` or `X`, TDLib `recognizeSpeech` with macOS `SFSpeechRecognizer` fallback); Fenced Code Block (`pre`) GPU cards with language header, 1-click `Copy`, and `Buffer` (opens snippet in an Emacs major-mode buffer); 36-Emoji Full Reaction Picker + `View Who Reacted…`; Forward with or without sender quote (`f`); Multi-Message Batch Bar (`m`); Save to Saved Messages (`B`); and Thread Replies viewer (`↩ N`).
  - **Folders, Forum Topics & Group Administration**: Always-available Left Folder/Category Rail (`All Chats`, `Unread`, custom TDLib Chat Folders with right-click Edit/Delete + `+ Folder` creator `C-c f`, or automatic `Personal / Groups / Channels / Bots` categories when no custom folders exist); New Group creation with contact multi-select and Supergroup Forum toggle; `+ Topic` forum thread creator; and Right Info Pane admin controls (`Edit Info`, `+ Add Member`, `Invite Link`, `Block / Unblock User`, and `Members / Media / Files / Links / Voice / Common Groups` tabs).
  - **Custom Proxy, Storage Cleanup & Active Devices**: Full proxy editor in Settings (`S`: `Direct`, `SOCKS5`, `HTTP`, `MTProto` with editable Host, Port, Username/Password, MTProto Secret, and live `Apply & Ping` latency); TDLib Storage Statistics & 1-click `Clear Media Cache` (`optimizeStorage`); `Active Devices` session manager (`getActiveSessions` / `terminateSession`); Stealth Ghost Read mode (`G` / `R`); and incoming Mention/DM notifications.
  - **Curated CJK × Latin Typography, Host Theme Harmony & Emacs Synergy**: Preserves the native Emacs `mode-line`, defaults to `emacs` OKLCH host-theme palette alongside `tg-night` and `tg-day` (`t`), pairs distinct Latin & CJK fonts (`wenkai` `PragmataPro × 霞鹜文楷` default, plus `modern-kai`, `sarasa-geek`, `editorial`, `modern-round`, and `system` via header `字` or `F`), and integrates `M-x egaf-telegram-send-region`, `M-x egaf-telegram-send-buffer`, `M-x egaf-telegram-send-file`, `M-x egaf-telegram-search` (`C-c j`), `M-x egaf-telegram-chat-buffer` (`E`), `M-x egaf-telegram-org-insert-link` (`O`), `egaf-telegram-mode-line-mode`, `C-c '` Emacs composer edit, and Spatial Text-DOM (`C-s`, `M-w`, `C-x C-q`).

## Quick Start

```elisp
(require 'egaf-telegram)
;; M-x egaf-telegram              ;; open responsive Telegram Desktop workstation
;; M-x egaf-telegram-sidebar      ;; toggle docked side-window Telegram client
;; M-x egaf-telegram-search       ;; centered GPU Chat Switcher Omnibox (C-c j)
;; M-x egaf-telegram-send-region  ;; send region as code block to any Telegram chat
;; M-x egaf-telegram-send-file    ;; send file (or Dired file at point) to Telegram
```

## Verify

```sh
PATH=/opt/homebrew/bin:$PATH make -C apps/egaf-telegram check
```
