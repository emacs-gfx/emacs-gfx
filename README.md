<h1 align="center"><img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/design/egfx-logo.svg" alt="EGFX — Emacs Native Graphics Engine" width="420"></h1>

<p align="center">
  <a href="https://emacs-gfx.github.io"><img src="https://img.shields.io/badge/docs-emacs--gfx.github.io-0284c7" alt="Documentation"></a>
  <a href="https://emacs-gfx.github.io/packages/"><img src="https://img.shields.io/badge/archive-egfx-0284c7" alt="egfx Archive"></a>
  <img src="https://img.shields.io/badge/Emacs-29.1%2B-0284c7" alt="Emacs 29.1+">
  <a href="https://t.me/vhkdzszh"><img src="https://img.shields.io/badge/Telegram-@vhkdzszh-26A5E4?logo=telegram&logoColor=white" alt="Telegram channel"></a>
  <a href="https://t.me/+4X48uOJC0KBkOWY1"><img src="https://img.shields.io/badge/Group-Telegram-26A5E4?logo=telegram&logoColor=white" alt="Telegram group"></a>
</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io">Website &amp; Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://emacs-gfx.github.io/sponsor/">Sponsor</a>
</p>

**Emacs GFX (`egfx`)** is a native graphics and application runtime stack for stock **GNU Emacs 29.1+**. Without patching Emacs's C core, pulling in external UI toolkits, or touching OpenGL, it brings hardware-accelerated GPU rendering, declarative 120 FPS desktop interfaces, persistent multi-host workspaces, and native OS child-view applications directly into standard Emacs windows.

## System Architecture: Three Progressive Layers

The ecosystem is organized from the bottom up around one unifying principle: **deliver native desktop GPU performance while preserving 100% of Emacs's text-centric editing and Elisp programmability**:

| Layer | Core Packages | Architectural Role | Key Mechanisms |
| --- | --- | --- | --- |
| **1. Native Hardware Microkernel** | `egfx`, `egfx-audio`, `egfx-wgpu` | Provide zero-copy cross-platform GPU composition, OS child-view hosting, and low-latency audio inside stock Emacs windows | Retained Metal / Direct3D 11 / Vulkan SDF scene graph, `< 1 ms` pipe input wakeup, cursor-anchored OS IME, child-frame occlusion hole-punching, 0% idle CPU with on-demand 60/120 FPS pacing |
| **2. Core Runtime Frameworks** | `egaf`, `egfx-mesh` | Turn raw GPU surfaces into Emacs-native declarative desktop GUIs and unify local/remote compute into persistent sessions | **Spatial Text-Canvas Isomorphism (`egaf-dom`)** for zero-adapter text-ecosystem compatibility; **Headless Programmability (`egaf-emacs`)** decoupling state from views; **Persistent Session Kernel (`egfx-meshd`)** unifying multi-host terminals, files, and services |
| **3. Native Applications & Games** | `apps/*`, `games/*` | Ship production daily-driver workspaces, system tools, media apps, and 60 FPS games on one shared foundation | Multi-host workbench `egaf-mesh`, cross-host Activity Monitor `egaf-monitor`, native WebView browser `egfx-browser`, Telegram Desktop client `egaf-telegram`, desktop music client `egaf-ncm`, open-protocol podcast client `egaf-podcast`, and 26-title GPU game hub `egfx-arcade` |

Every platform talks directly to modern OS-native graphics, typography, container, and audio APIs:

| Platform | Native GPU Pipeline | Text & Image Engine | Native Container (`egfx-browser`) | Native Audio (`egfx-audio`) |
| --- | --- | --- | --- | --- |
| **macOS** | Cocoa + Metal (`CAMetalLayer`) | CoreText + ImageIO (sRGB) | `WKWebView` (`WebKit.framework`) | CoreAudio (`AudioQueue`) |
| **Windows** | Direct3D 11 / 12 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2` (pure C COM) | WinMM (`waveOut`) |
| **Linux** | Vulkan 1.0+ WSI (X11 / Wayland, GTK4 / GTK3) | Runtime `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK` (runtime `dlopen`) | PulseAudio (`dlopen`) |

## Showcase

<p align="center">
  <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egfx-hero.webp" alt="EGFX Hero Showcase — Pure-Elisp 60 FPS Metal GPU interactive node graph and live spectrum inside GNU Emacs" width="100%">
</p>

<table>
  <tr>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-monitor.webp" alt="EGAF and egaf-monitor — Cross-host native GPU Activity Monitor built declaratively in pure Elisp" width="100%">
      <br><sub><strong>EGAF &amp; egaf-monitor</strong> — Declarative GPU GUI framework with OKLCH host-theme sync and zero-adapter Spatial Text-Canvas Isomorphism (<code>C-s</code> / <code>avy</code> / <code>C-x C-q</code>)</sub>
    </td>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egaf-mesh.webp" alt="egfx-mesh and egaf-mesh — Multi-host persistent workspace sidebar, 120 FPS GPU terminal, native Dired, and ace-window overlay badges" width="100%">
      <br><sub><strong>egfx-mesh &amp; egaf-mesh</strong> — Multi-host persistent workspace with 120 FPS GPU terminals, zero-freeze <code>/mesh:</code> Dired, remote services, and native <code>ace-window</code> fusion</sub>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egfx-browser.webp" alt="egfx-browser — Native OS WebView browser inside GNU Emacs with compact single-row inline tabs" width="100%">
      <br><sub><strong>egfx-browser</strong> — Native OS WebView with Safari-style compact inline tabs, Link Hints, and Edit with Emacs</sub>
    </td>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egfx-arcade.webp" alt="EGFX ARCADE — 26-title GPU cover-wall launcher inside GNU Emacs" width="100%">
      <br><sub><strong>EGFX ARCADE</strong> — Unified 26-title GPU cover-wall launcher with bilingual UI, instant search, and playtime tracking</sub>
    </td>
  </tr>
</table>

## Repository Layout & Projected Repositories

Development, issues, and pull requests happen in this monorepo (`emacs-gfx/emacs-gfx`). Stable installation surfaces are projected automatically to standalone read-only GitHub repositories:

### Core Infrastructure (`packages/`)

| Package | Path | Projected Repo | Description |
| --- | --- | --- | --- |
| **`egfx`** | [`packages/egfx`](packages/egfx) | [emacs-gfx/egfx](https://github.com/emacs-gfx/egfx) | Pure-Elisp 60/120 FPS GPU canvas, retained SDF scene protocol, built-in 120 FPS GPU terminal (`egfx-term`), native OS IME anchoring, floating child-frame occlusion hole-punching (`ace-window` / `avy`), geometry sync coalescing, relative Pointer Lock, native Gamepad, `< 1 ms` pipe events, unified native loader, 1-click multi-mirror prebuilt installer (`egfx-install-all-native`), and versioned C Provider ABI v3 (`egfx_abi.h`) |
| **`egaf`** | [`packages/egaf`](packages/egaf) | [emacs-gfx/egaf](https://github.com/emacs-gfx/egaf) | **Emacs Graphical Application Framework**: five-layer pure-Elisp declarative GPU GUI framework combining reactive signals/stores, non-blocking async processes, ECSS stylesheets, and OKLCH host-theme synthesis with **Spatial Text-Canvas Isomorphism (`egaf-dom`)** (bidirectional glyph-to-buffer mapping for zero-adapter navigation, search, structured clipboards, and live in-GUI `C-x C-q` editing) and **Headless Programmability (`egaf-emacs`)** (standardized queries, extensible actions, `transient` menus, and native bookmarks) |
| **`egfx-mesh`** | [`packages/egfx-mesh`](packages/egfx-mesh) | [emacs-gfx/egfx-mesh](https://github.com/emacs-gfx/egfx-mesh) | **Multi-Host Persistent Workspace Kernel**: powered by standalone Rust daemon `egfx-meshd` (prebuilt across 5 platforms), decoupling session lifetimes from Emacs to unify persistent 120 FPS GPU terminals, zero-blocking `/mesh:<host>:<path>` native `Dired` file editing (local shadow cache + async Blake2b atomic writes), zero-config SSH/P2P mesh networking, and remote service forwarding |
| **`egfx-audio`** | [`packages/egfx-audio`](packages/egfx-audio) | [emacs-gfx/egfx-audio](https://github.com/emacs-gfx/egfx-audio) | Zero-dependency OS-native streaming PCM sink and 32-voice stereo BGM/SFX mixer supporting WAV, OGG/Vorbis (`egfx-audio-load-ogg` / `egfx-audio-load-file`), procedural synthesis, and global mute hook (`egfx-audio-mute-hook`) |
| **`egfx-wgpu`** | [`packages/egfx-wgpu`](packages/egfx-wgpu) | [emacs-gfx/egfx-wgpu](https://github.com/emacs-gfx/egfx-wgpu) | Zero-copy Rust `wgpu` direct-GPU provider with live WGSL hot-reload, PNG textures, 16K instanced 2D sprite batching, 3D depth meshes, and CRT/Bloom/Vignette post-processing |

### Applications (`apps/`)

| Package | Path | Projected Repo | Description |
| --- | --- | --- | --- |
| **`egaf-mesh`** | [`apps/egaf-mesh`](apps/egaf-mesh) | [emacs-gfx/egaf-mesh](https://github.com/emacs-gfx/egaf-mesh) | Dockable Left/Right multi-host workspace sidebar (`M-x egaf-mesh-sidebar`) and full workbench (`M-x egaf-mesh`) built on `egaf` and `egfx-mesh`: one-click SSH/P2P host onboarding, live persistent terminals, `/mesh:` remote Dired, verified remote Web services with local forwarding, and `egfx-browser` page sync |
| **`egaf-monitor`** | [`apps/egaf-monitor`](apps/egaf-monitor) | [emacs-gfx/egaf-monitor](https://github.com/emacs-gfx/egaf-monitor) | Cross-host adaptive desktop Activity Monitor (`M-x egaf-monitor`) and docked sidebar (`M-x egaf-monitor-sidebar`) for local and remote OS processes, memory, disk volumes, network throughput, and Emacs internals, with `C-s` virtual search and `C-x C-q` live process/buffer editing |
| **`egaf-ncm`** | [`apps/egaf-ncm`](apps/egaf-ncm) | [emacs-gfx/egaf-ncm](https://github.com/emacs-gfx/egaf-ncm) | NetEase Cloud Music 3.x native GPU desktop client (`M-x egaf-ncm`), mini-player sidebar (`M-x egaf-ncm-sidebar`), headless Elisp API, Magit-style `transient` panel, `mode-line` live lyrics, Org timestamp links, and lossless `mpv` playback |
| **`egaf-podcast`** | [`apps/egaf-podcast`](apps/egaf-podcast) | [emacs-gfx/egaf-podcast](https://github.com/emacs-gfx/egaf-podcast) | Account-free open-protocol native GPU podcast client (`M-x egaf-podcast`) and docked mini-player sidebar (`M-x egaf-podcast-sidebar`): bilingual `中文 / Global` directory, RSS / Podcasting 2.0 / OPML 2.0, public Apple Podcasts & Xiaoyuzhou share-link resolution, SQLite WAL library & listening stats, symmetric soundwave scrubber, `mpv` Trim Silence & Voice Boost DSP, Shownotes & searchable transcripts, and Org clip capture |
| **`egaf-telegram`** | [`apps/egaf-telegram`](apps/egaf-telegram) | [emacs-gfx/egaf-telegram](https://github.com/emacs-gfx/egaf-telegram) | Sub-millisecond 60/120 FPS declarative GPU Telegram Desktop client (`M-x egaf-telegram`) and docked sidebar (`M-x egaf-telegram-sidebar`) over official TDLib (`libtdjson`): Frame-0 `ui-cache.eld` pre-hydration, fullscreen cinema gallery & 24 FPS in-window GPU video player, QR / Phone / 2FA login, SOCKS5 / HTTP / MTProto proxy, voice recording & 5-bit waveforms, multi-file DnD albums, Chat Folders & Forum Topics, inline translation & Voice-to-Text, Org `tg:` links, and Org/Markdown chat export |
| **`egfx-browser`** | [`apps/egfx-browser`](apps/egfx-browser) | [emacs-gfx/egfx-browser](https://github.com/emacs-gfx/egfx-browser) | Cross-platform native OS WebView browser (`WKWebView` / `WebKitGTK` / `WebView2`) mounted inside Emacs windows with compact tab chrome, Link Hints, Edit with Emacs, Reader mode, SQLite history & bookmarks, adblock, and multi-profile isolation |

### Game Ecosystem (`games/` → [`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games))

All six layered game packages project together to **[emacs-gfx/egfx-games](https://github.com/emacs-gfx/egfx-games)** so players and game authors install the complete suite from one repository:

| Layer | Package | Path | Description |
| --- | --- | --- | --- |
| **L1 Foundation** | **`egfx-game`** | [`games/egfx-game`](games/egfx-game) | 60 Hz 2D GPU game framework (Sprite Atlases, Tiled `.tmj` tilemaps, zero-GC fixed particle pools, built-in 5×7 pixel text `egfx-game-draw-text`, JSON saves, hot-reload, `M-x egfx-new-game`), shared `egfx-game-shell` (session registry, playtime tracking, decoupled Boss Key), `egfx-game-i18n` (`egfx-game-language`), modal guide & arrow-first key customizer, and two built-in 60 FPS GPU games: *Starlight Meadow* and *Neon Survivors* |
| **L2 Runtime** | **`egfx-retro`** | [`games/egfx-retro`](games/egfx-retro) | Native Libretro console host supporting 12 official cores and 9 curated free/open-source games (1-click multi-file & ROM-less installer), Core Options v2, keyboard callback, 30s dirty SRAM auto-save, CRT/LCD shaders (`V`), visual `.tiff` save-slot picker (`S`), 4-port Gamepad, and rewind |
| **L2 Runtime** | **`egfx-doom`** | [`games/egfx-doom`](games/egfx-doom) | Native C 3D DOOM / *Freedoom* (Phase 1 & Phase 2) FPS host with Pointer Lock mouse turning, Gamepad, pure-C MUS/FM (OPL2-style) background music + 16-channel DMX digital SFX, `-file` PWAD loading (`egfx-doom-play-pwad`), and 1-click *Freedoom* WAD download |
| **L2 Runtime** | **`egfx-tyrian`** | [`games/egfx-tyrian`](games/egfx-tyrian) | Zero-SDL native C **OpenTyrian** vertical shoot-'em-up host over `egfx_abi.h` v3 with crisp 320×200 VGA output, authentic AdLib OPL2 FM music & digital SFX over `egfx-audio`, keyboard + mouse + Gamepad, and 1-click freeware Tyrian 2.1 data installer |
| **L2 Runtime** | **`egfx-bevy`** | [`games/egfx-bevy`](games/egfx-bevy) | Zero-copy Rust Bevy 0.15 ECS 3D host featuring playable 5+ stage arcade game *Prism Orbit* (`M-x egfx-bevy-play`) with camera-relative controls, combo crystals, crimson sentinels, and real-time Emacs ECS level editing (`*egfx-bevy-ecs*`) |
| **L3 Hub** | **`egfx-arcade`** | [`games/egfx-arcade`](games/egfx-arcade) | **EGFX ARCADE** unified 26-title bilingual GPU cover-wall launcher built on `egaf`, with category filters, instant search, favorites, real playtime tracking, decoupled Boss Key, and built-in WebGL2/WASM runner (fixed-port `47890` COOP/COEP localhost server with 1-click offline archive installer) |

## Quick Start

### Option 1: egfx Package Archive (Recommended)

Install any package directly with Emacs's built-in `package.el` from **`https://emacs-gfx.github.io/packages/`** — no local C or Rust toolchain required when paired with prebuilt native binaries:

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
;; China / Forgejo dev archive mirror (auto-synced with forgejo.vhkd.top):
;; (add-to-list 'package-archives '("egfx" . "https://vhkd.top/egfx/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-mesh RET      ;; multi-host workspace (+ egfx, egaf, egfx-mesh)
;; M-x package-install RET egaf-monitor RET   ;; native GPU Activity Monitor (+ egfx, egaf)
;; M-x package-install RET egaf-ncm RET       ;; NetEase Cloud Music GPU client (+ egfx, egaf)
;; M-x package-install RET egaf-podcast RET   ;; open-protocol GPU podcast client (+ egfx, egaf)
;; M-x package-install RET egaf-telegram RET  ;; native GPU Telegram Desktop client (+ egfx, egaf)
;; M-x package-install RET egfx-browser RET   ;; native OS WebView browser (+ egfx)
;; M-x package-install RET egfx-arcade RET    ;; full 60 FPS game suite
;; M-x egfx-install-all-native RET            ;; 1-click install all SHA-256 verified prebuilt binaries
```

### Option 2: Build from Monorepo Source

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
# China / Forgejo dev mirror: git clone https://forgejo.vhkd.top/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
make check
```

```elisp
;; Load all 15 workspace packages lazily with zero eager startup cost:
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-mesh-sidebar  ;; multi-host persistent workspace sidebar
;; M-x egaf-monitor       ;; cross-host Activity Monitor
;; M-x egaf-ncm           ;; NetEase Cloud Music GPU client
;; M-x egaf-podcast       ;; open-protocol GPU podcast client
;; M-x egaf-telegram      ;; native GPU Telegram Desktop client
;; M-x egfx-browser-open  ;; native OS WebView browser
;; M-x egfx-arcade        ;; 26-title GPU game launcher
```

### Diagnostics & Local Data Paths

- **Diagnostics**: Run `M-x egfx-doctor`, `M-x egfx-audio-doctor`, `M-x egfx-wgpu-doctor`, `M-x egfx-browser-doctor`, `M-x egfx-retro-doctor`, or `M-x egfx-doom-doctor` inside GUI Emacs.
- **Local storage**: Prebuilt binaries (`egfx`, `egfx-meshd`, `egfx-browser`, etc.) live in `~/.cache/emacs-gfx/native/`; user data lives under `~/.emacs.d/egfx-browser/profile/`, `~/.emacs.d/egfx-game/`, `~/.emacs.d/egfx-retro/`, `~/.emacs.d/egfx-doom/`, and `~/.emacs.d/egfx-arcade/library.json`.

## Documentation & Contributing

- **Online Manual & Showcase**: [https://emacs-gfx.github.io](https://emacs-gfx.github.io) (English & 简体中文)
- **egfx Package Archive**: [https://emacs-gfx.github.io/packages/](https://emacs-gfx.github.io/packages/)
- **EGAF GUI Framework & Emacs Fusion**: [EGAF Manual](https://emacs-gfx.github.io/egaf/) · [Building GUI Applications with EGAF](docs/building-egaf-apps.md)
- **Multi-Host Persistent Workspace**: [egfx-mesh & egaf-mesh Manual](https://emacs-gfx.github.io/egfx-mesh/)
- **Native Browser Guide**: [egfx-browser Manual](https://emacs-gfx.github.io/egfx-browser/)
- **Game Ecosystem Guide**: [Game Ecosystem & EGFX ARCADE](https://emacs-gfx.github.io/game-ecosystem/) · [Building Games with `egfx-game`](https://emacs-gfx.github.io/egfx-game/) · [Adding Games to EGFX ARCADE](docs/adding-games.md)
- **Native Provider Guide (C / Rust)**: [Native Providers](https://emacs-gfx.github.io/native-providers/)
- **Contributing**: See [CONTRIBUTING.md](CONTRIBUTING.md) for monorepo layout, checks (`make check`, `make archive`, `make site-build`), and commit conventions.
- **Website Source**: [`site/`](site) (Astro + Starlight)
- **Sibling Ecosystem**: [ETAF](https://etaf.top) optionally consumes `egfx` for GPU surfaces and hardware video overlays while `emacs-gfx` remains 100% standalone.

## Sponsor

Emacs GFX and every package in this monorepo are free software under GPL-3.0-or-later. If EGFX is useful to your daily workflow, consider [supporting ongoing development](https://emacs-gfx.github.io/sponsor/) — every public supporter is featured on the [Sponsors page](https://emacs-gfx.github.io/sponsors/) and GitHub regardless of amount.

<p align="center">
  <a href="https://emacs-gfx.github.io/sponsors/"><img src="https://cn.etaf.top/api/egfx-sponsor/sponsors.svg" alt="Emacs GFX Sponsors" width="840"></a>
</p>

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
