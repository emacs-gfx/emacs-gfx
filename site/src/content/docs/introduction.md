---
title: Introduction & Installation
description: Overview of the Emacs GFX ecosystem, egfx package archive, prebuilt native binaries, and source builds.
---

**Emacs GFX (`egfx`)** is a native graphics and application runtime stack for stock **GNU Emacs 29.1+**. Without patching Emacs's C core, pulling in external UI toolkits, or using OpenGL, the ecosystem is structured from the bottom up across three progressive layers:

1. **Native Hardware Microkernel (`egfx`, `egfx-audio`, `egfx-wgpu`)**: Drives modern OS-native GPU composition, zero-copy child-view containers, and low-latency audio with 0% idle CPU and on-demand 60/120 FPS pacing.
2. **Core Runtime Frameworks (`egaf`, `egfx-mesh`)**: Provides **EGAF**, a pure-Elisp declarative desktop GUI framework that inherits Emacs's text and Elisp ecosystems via Spatial Text-Canvas Isomorphism and headless programmability, alongside **`egfx-mesh`**, a persistent multi-host session kernel unifying local and remote terminals, filesystems, and network services.
3. **Native Applications & Game Suite (`apps/*`, `games/*`)**: Delivers daily-driver tools and 60 FPS experiences on one shared foundation, including `egaf-mesh`, `egaf-monitor`, `egaf-market`, `egfx-browser`, `egaf-telegram`, `egaf-ncm`, `egaf-podcast`, and `egfx-arcade`.

Native platform backends across operating systems:

| Platform | Native GPU Pipeline | Text & Image Engine | Native Browser Engine (`egfx-browser`) | Native Audio (`egfx-audio`) |
| --- | --- | --- | --- | --- |
| **macOS** | Cocoa + Metal (`CAMetalLayer`) | CoreText + ImageIO (sRGB) | `WKWebView` (`WebKit.framework`) | CoreAudio (`AudioQueue`) |
| **Windows** | Direct3D 11 / 12 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2` (pure C COM) | WinMM (`waveOut`) |
| **Linux** | Vulkan 1.0+ WSI (X11 / Wayland, GTK4 & GTK3) | Runtime `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK` (runtime `dlopen`) | PulseAudio (`dlopen`) |

## Packages & Projected Repositories

Development takes place in the [`emacs-gfx/emacs-gfx`](https://github.com/emacs-gfx/emacs-gfx) monorepo and projects automatically to standalone read-only repositories:

### Core Infrastructure (`packages/`)

- **[`egfx`](https://github.com/emacs-gfx/egfx)**: Pure-Elisp 60/120 FPS GPU canvas (`egfx-canvas`), retained native SDF scene engine (`egfx-scene-apply`), built-in 120 FPS GPU terminal (`egfx-term`), native OS IME anchoring, floating child-frame occlusion hole-punching (`ace-window` / `avy`), relative Pointer Lock, native Gamepad, `< 1 ms` OS pipe events, versioned C Provider ABI (`egfx_abi.h` v3), and 1-click prebuilt binary installer (`egfx-install-all-native`).
- **[`egaf`](https://github.com/emacs-gfx/egaf)**: Five-layer declarative GPU GUI framework with OKLCH host-theme fusion, **Spatial Text-Canvas Isomorphism (`egaf-dom`)** (zero-adapter `isearch`/`swiper`/`avy`/`C-x C-q` live editing), and headless Elisp programmability (`egaf-emacs`). See [EGAF Manual](/egaf/).
- **[`egfx-mesh`](https://github.com/emacs-gfx/egfx-mesh)**: Multi-host persistent workspace kernel backed by Rust `egfx-meshd` (prebuilt for 5 platforms): persistent 120 FPS GPU terminals that survive Emacs restarts, zero-freeze `/mesh:` native Dired, and SSH/P2P auto-bootstrap. See [egfx-mesh Manual](/egfx-mesh/).
- **[`egfx-audio`](https://github.com/emacs-gfx/egfx-audio)**: Zero-dependency OS-native streaming PCM & 32-voice BGM/SFX audio mixer (CoreAudio, WinMM, PulseAudio).
- **[`egfx-wgpu`](https://github.com/emacs-gfx/egfx-wgpu)**: Zero-copy Rust `wgpu` direct-GPU provider with WGSL shader hot-reload, PNG textures, 16K instanced 2D Sprite Batch, 3D depth mesh pipeline, non-blocking presentation, and CRT/Bloom/Vignette Post-FX.

### Applications (`apps/`)

- **[`egaf-mesh`](https://github.com/emacs-gfx/egaf-mesh)**: Dockable Left/Right multi-host workspace sidebar (`M-x egaf-mesh-sidebar`) and full workbench (`M-x egaf-mesh`) for persistent terminals, `/mesh:` Dired, and remote Web services.
- **[`egaf-monitor`](https://github.com/emacs-gfx/egaf-monitor)**: Cross-host adaptive Activity Monitor (`M-x egaf-monitor` & `M-x egaf-monitor-sidebar`) for local and remote OS processes, memory, disks, network, and Emacs internals.
- **[`egaf-market`](https://github.com/emacs-gfx/egaf-market)**: Multi-market CN/HK/US & Options F5/F9 research, charting, screening, macro rates, and real-holdings workstation (`M-x egaf-market` & `M-x egaf-market-sidebar`).
- **[`egaf-ncm`](https://github.com/emacs-gfx/egaf-ncm)**: NetEase Cloud Music 3.x native GPU desktop client (`M-x egaf-ncm`), mini-player sidebar, headless Elisp API, `transient` panel, `mode-line` synced lyrics, and lossless `mpv` playback.
- **[`egaf-podcast`](https://github.com/emacs-gfx/egaf-podcast)**: Account-free open-protocol native GPU podcast client (`M-x egaf-podcast` & `M-x egaf-podcast-sidebar`) supporting RSS / Podcasting 2.0 / OPML 2.0, bilingual `中文 / Global` discovery, public Apple Podcasts & Xiaoyuzhou share-link resolution, SQLite WAL subscriptions & listening stats, symmetric soundwave scrubber, `mpv` Trim Silence & Voice Boost DSP, Shownotes & transcripts, and Org clip capture.
- **[`egaf-telegram`](https://github.com/emacs-gfx/egaf-telegram)**: Sub-millisecond 60/120 FPS declarative GPU Telegram Desktop client (`M-x egaf-telegram` & `M-x egaf-telegram-sidebar`) over official TDLib (`libtdjson`), featuring Frame-0 `ui-cache.eld` pre-hydration, fullscreen cinema gallery & 24 FPS in-window GPU video player, QR / Phone / 2FA login, SOCKS5 / HTTP / MTProto proxy, voice recording & waveforms, multi-file DnD albums, Chat Folders & Forum Topics, inline translation & Voice-to-Text, Org `tg:` links, and Org/Markdown export.
- **[`egfx-browser`](https://github.com/emacs-gfx/egfx-browser)**: Cross-platform native GUI web browser mounted inside Emacs windows via `egfx`'s GPU-less native container host.

### Game Ecosystem (`games/` → [`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games))

All six layered game packages project together into **[`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)**:

- **`egfx-game`** (L1): 60 Hz 2D GPU game framework (Sprite Batcher, Sprite Atlases, Tiled `.tmj` tilemaps, collisions, particles, JSON saves, live-coding hot-reload, `M-x egfx-new-game`), shared modal controls & keybinding manager (`K`), and built-in games *Starlight Meadow* and *Neon Survivors*.
- **`egfx-retro`** (L2): Native Libretro console host (12 official cores, 9 open-source games with 1-click installer), 4-port Gamepad, TIFF save thumbnails, and rewind.
- **`egfx-doom`** (L2): Native C 3D DOOM / *Freedoom* FPS host with Pointer Lock mouse turning, Gamepad, pure-C MUS/FM music + 16-channel DMX digital SFX, and 1-click *Freedoom* WAD download.
- **`egfx-tyrian`** (L2): Zero-SDL native C **OpenTyrian** shoot-'em-up host over `egfx_abi.h` v3 with authentic OPL2 FM audio and 1-click freeware data installer.
- **`egfx-bevy`** (L2): Zero-copy Rust Bevy 0.15 ECS 3D host featuring *Prism Orbit* and live Emacs ECS entity inspector.
- **`egfx-arcade`** (L3): **EGFX ARCADE** unified 26-title bilingual GPU cover-wall launcher built on `egaf`, with category filters, instant search, favorites, real playtime tracking, and built-in WebGL2/WASM runner.

## Relationship with ETAF

Emacs GFX has zero dependency on [ETAF](https://etaf.top/). It is built for all Emacs users (stock Emacs, Doom Emacs, Spacemacs, Org-mode workflows, and custom packages). ETAF optionally consumes `egfx` when present on `load-path` for GPU-accelerated canvas widgets, hardware video overlays, and real-time game rendering.

## Installation

### Option 1: egfx Package Archive (Recommended)

Emacs GFX publishes the `egfx` package archive (`package.el`) at **[`https://emacs-gfx.github.io/packages/`](https://emacs-gfx.github.io/packages/)**. Paired with `M-x egfx-install-all-native`, it installs Elisp packages and SHA-256 verified prebuilt native binaries (including `egfx-meshd`) with zero local C or Rust compiler required:

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
```

Then inside GUI Emacs:

```elisp
M-x package-refresh-contents
M-x package-install RET egaf-mesh RET      ;; multi-host workspace (+ egfx, egaf, egfx-mesh)
M-x package-install RET egaf-monitor RET   ;; cross-host Activity Monitor
M-x package-install RET egaf-market RET    ;; multi-market CN/HK/US & Options workstation
M-x package-install RET egaf-ncm RET       ;; NetEase Cloud Music GPU client
M-x package-install RET egaf-podcast RET   ;; open-protocol GPU podcast client
M-x package-install RET egaf-telegram RET  ;; native GPU Telegram Desktop client
M-x package-install RET egfx-browser RET   ;; native OS WebView browser
M-x package-install RET egfx-arcade RET    ;; full 60 FPS game suite
M-x egfx-install-all-native                ;; download all prebuilt native modules & egfx-meshd
```

`egfx-install-all-native` fetches prebuilt artifacts for macOS (`arm64` / `x86_64`), Linux (`x86_64` / `arm64`), and Windows (`x86_64`), verifies SHA-256 digests, ad-hoc signs them on macOS, and caches them under `~/.cache/emacs-gfx/native/`.

### Option 2: Build from Source

Clone the monorepo (recommended for contributors) or individual standalone repositories:

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
make check
```

Add the lazy autoloads file to your Emacs `init.el`:

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
```

#### Source Build Prerequisites

- **macOS**: Xcode Command Line Tools (`Metal.framework`, `CoreText`, `AudioToolbox`, and `WebKit.framework` ship with macOS).
- **Linux**: C11 compiler (`gcc` or `clang`) and Emacs 29.1+ headers. Vulkan, Pango, GdkPixbuf, PulseAudio, and WebKitGTK load dynamically via `dlopen` at runtime — no `-dev` graphics headers are required.
- **Windows**: MinGW-w64 `gcc` and Edge WebView2 Runtime (preinstalled on Windows 10/11).
- **Optional Rust crates (`egfx-mesh`, `egfx-wgpu`, `egfx-bevy`)**: Rust `cargo` toolchain only when compiling from source.

## Verify Installation & Interactive Entrypoints

Run package diagnostics inside GUI Emacs to check native GPU acceleration, display scale factor, `< 1 ms` OS pipe wakeup, audio sinks, and module readiness:

```elisp
M-x egfx-doctor
M-x egfx-audio-doctor
M-x egfx-wgpu-doctor
M-x egfx-browser-doctor
M-x egaf-market-check-env
M-x egfx-retro-doctor
M-x egfx-doom-doctor
```

Launch core apps right away:

- `M-x egaf-mesh-sidebar` — open the dockable multi-host persistent workspace sidebar
- `M-x egaf-monitor` — open the cross-host GPU Activity Monitor
- `M-x egaf-market` — open the multi-market CN/HK/US & Options research workstation
- `M-x egaf-ncm` — open the NetEase Cloud Music 3.x GPU desktop client
- `M-x egaf-podcast` — open the account-free open-protocol GPU podcast client
- `M-x egaf-telegram` — open the native GPU Telegram Desktop client over TDLib
- `M-x egfx-browser-open` — open any URL inside a native OS WebView buffer
- `M-x egfx-arcade` — open the **EGFX ARCADE** cover-wall launcher

## Local Data & Cache Directories

| Data | Default Path | Customization Variable |
| --- | --- | --- |
| Prebuilt native modules & `egfx-meshd` | `~/.cache/emacs-gfx/native/<pkg>/<ver>/` | `XDG_CACHE_HOME` |
| `egfx-browser` profiles & SQLite DB | `~/.emacs.d/egfx-browser/profile/` | `egfx-browser-profile-directory` |
| `egfx-browser` downloads | `~/Downloads/` | `egfx-browser-download-directory` |
| `egaf-market` watchlist, holdings & snapshots | `~/.emacs.d/egaf-market/` | `egaf-market-state-dir` |
| `egaf-podcast` SQLite WAL subscriptions, episodes & stats | `~/.emacs.d/egaf-podcast/` | `egaf-podcast-state-dir` |
| `egaf-telegram` isolated TDLib database, media & settings | `~/.emacs.d/egaf-telegram/` | `egaf-telegram-state-dir` |
| Game keybindings & `egfx-game` saves | `~/.emacs.d/egfx-game/keybindings.json` | `egfx-game-keys-file` |
| Libretro ROMs / saves / system files | `~/.emacs.d/egfx-retro/{roms,saves,system}/` | `egfx-retro-{roms,saves,system}-directory` |
| Freedoom WADs & saves | `~/.emacs.d/egfx-doom/{wads,saves}/` | `egfx-doom-{wads,saves}-directory` |
