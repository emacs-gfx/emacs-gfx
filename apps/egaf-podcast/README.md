# egaf-podcast

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egaf/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `apps/egaf-podcast/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**`egaf-podcast`** is an account-free, open-protocol native GPU desktop podcast client (`M-x egaf-podcast`), docked mini-player sidebar (`M-x egaf-podcast-sidebar`), and headless Elisp podcast engine built declaratively on [`egaf`](https://github.com/emacs-gfx/egaf) and [`egfx`](https://github.com/emacs-gfx/egfx) for stock **GNU Emacs 29.1+** across macOS, Linux, and Windows.

## 1. Highlights

1. **100% Open Protocols, Podcasting 2.0 & Zero Account-Ban Risk (`发现` · `订阅` · `我的`)**:
   - **Bilingual Open Directory & Sticky Zero-Jitter Channels**: Sticky 4-channel Discover bar (`精选` · `榜单` · `分类` · `播客库`) with 1-click **`中文` / `Global`** public directory switching, `继续收听` (Continue Listening) resume strip, and dedicated genre explorer without any account login, private mobile API calls, or device token spoofing.
   - **Direct Public Link Playback, Podcasting 2.0 & OPML 2.0**: Subscribes directly to standard Podcast RSS / Atom XML feeds (auto-parsing Podcasting 2.0 `<podcast:transcript>` SRT/WebVTT/JSON subtitles and Podlove `<psc:chapters>`), resolves Apple Podcasts and public `xiaoyuzhoufm.com` episode/podcast share URLs directly, and imports/exports standard `.opml` subscription backups in one click.
   - **Subscription Triage & Per-Podcast Preferences**: Inline subscription filter, responsive sort modes, 1-click mark-all-finished triage, in-podcast episode search, `只看未听` filter, and per-podcast default speed, skip-intro, and skip-outro settings (`节目偏好`).
   - **SQLite WAL Store, Listening Stats, Bookmarks Hub & Download Manager**: Dual-runtime WAL SQLite database (`podcast.sqlite` shared across Emacs C `sqlite` and Node `node:sqlite`) persists subscriptions, RSS episodes, HTTP ETag/Last-Modified watermarks, transcripts, bookmarks, directory caches, and listening statistics (`累计` · `近 30 天` · `近 7 天`) alongside `收听历史`, `我的收藏`, cross-episode `书签笔记` (`★ MM:SS`), and `离线下载` (live progress bar, cancel, disk usage, and file deletion).
2. **Calm Host-Theme Episode Player Studio, Symmetric Soundwave & Native `mpv` DSP**:
   - Floating mini-player capsule (`egaf-ui-progress-ring`) expanding into a host-theme Episode Player studio (`e`) — adapting seamlessly between a 2-column desktop studio and a compact full-bleed split-pane studio — with a frameless **symmetric `egaf-vector` soundwave scrubber** (hover timestamp preview `→ MM:SS`, click/drag seeking, local bookmark pills `m`).
   - Audio & Podcast DSP modal (`A`): `0..100%` volume slider, mute (`M`), `0.8x..2.5x` speed selector (`v`), and native `mpv` **Trim Silence** (`S`) & **Voice Boost** (`B`) filters.
   - Rich Shownotes (clickable inline `[MM:SS]` timestamps & `https://` links, `{` / `}` chapter stepping) and windowed searchable auto-following transcripts (Podcasting 2.0 native or Whisper via `egaf-podcast-transcribe-command`).
3. **Native Emacs Theme Harmony, Curated CJK × Latin Typography & Unified Preferences (`,`)**:
   - Follows the `'emacs` OKLCH native theme out of the box (with `'daylight` and `'cosmos` palettes via `t` or the `[Aa 外观]` Quick Appearance Popover), ships 6 curated CJK × Latin typography presets (`wenkai`, `source-sans`, `source-serif`, `sarasa`, `emacs`, `system` via `F`), and provides a dedicated **Preferences** view (`,` / `[⚙]` / `M-x egaf-podcast-settings`) with live-font specimens, independent Latin × CJK font pairing, UI zoom scale, audio DSP defaults, OPML backup, and Org note settings.
   - Includes centered GPU Omnibox quick-jump (`J`), centered GPU command panel (`?` / `M-x egaf-podcast-dispatch`), `*Podcast Shownotes*` (`N`), `*Podcast Transcript*` (`L`), and `*Podcast Notes*` (`X` full Org export) buffers, `[[podcast:episode:<eid>@<sec>]]` Org links (`O`), 1-key ±20s Org clip capture (`C`), and `C-x C-q` Spatial Text-DOM editing for the queue, subscriptions, and favorites.

## 2. Installation

Background audio streaming and DSP filters require **`mpv`**; **Node.js 18+** is auto-detected (or installable in one click via `M-x egaf-nodejs-install`):
- **macOS**: `brew install mpv`
- **Linux**: `sudo apt install mpv` (or your distribution's package manager)
- **Windows**: `winget install mpv` (or `scoop install mpv`)

### Option 1: egfx Package Archive (Recommended)

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-podcast RET     ;; installs egfx, egaf, egaf-podcast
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
;; M-x egaf-podcast
```

## 3. Commands & Shortcuts

```elisp
;; M-x egaf-podcast                ;; Open the full GPU desktop podcast client
;; M-x egaf-podcast-sidebar        ;; Toggle the 36-column docked mini-player sidebar
;; M-x egaf-podcast-dispatch       ;; Open the centered GPU podcast control panel (?)
;; M-x egaf-podcast-quick-jump     ;; Fuzzy-jump across chapters, bookmarks, queue & shows (J)
;; M-x egaf-podcast-add-feed       ;; Manage RSS feeds, public share URLs & OPML (a)
;; M-x egaf-podcast-import-opml    ;; Import subscriptions from an OPML 2.0 file
;; M-x egaf-podcast-export-opml    ;; Export subscriptions to an OPML 2.0 file
;; M-x egaf-podcast-capture-clip   ;; Capture active timestamp & ±20s quote to Org notes (C)
;; M-x egaf-podcast-export-notes   ;; Export full episode chapters, bookmarks & transcript to Org (X)
;; M-x egaf-podcast-mode-line-mode ;; Display live clickable progress in mode-line
;; M-x egaf-podcast-settings       ;; Open graphical Preferences (appearance, fonts, DSP & Org) (,)
;; M-x egaf-podcast-quit           ;; Save progress, stop mpv, and close buffers (Q)
```
