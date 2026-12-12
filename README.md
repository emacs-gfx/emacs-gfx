<h1 align="center"><img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/design/egfx-logo.svg" alt="EGFX — Emacs Native Graphics Engine" width="420"></h1>

<p align="center">
  <a href="https://github.com/emacs-gfx/emacs-gfx"><img src="https://img.shields.io/badge/monorepo-emacs--gfx-0284c7" alt="Monorepo"></a>
  <a href="https://github.com/emacs-gfx/egfx"><img src="https://img.shields.io/badge/engine-egfx-0ea5e9" alt="Core Engine"></a>
  <a href="https://github.com/emacs-gfx/egfx-wgpu"><img src="https://img.shields.io/badge/gpu-egfx--wgpu-0ea5e9" alt="wgpu Provider"></a>
  <a href="https://github.com/emacs-gfx/egfx-audio"><img src="https://img.shields.io/badge/audio-egfx--audio-0ea5e9" alt="Audio Mixer"></a>
  <a href="https://github.com/emacs-gfx/egfx-browser"><img src="https://img.shields.io/badge/app-egfx--browser-0ea5e9" alt="Native Browser"></a>
  <a href="https://github.com/emacs-gfx/egfx-games"><img src="https://img.shields.io/badge/games-egfx--games-0ea5e9" alt="Games Ecosystem"></a>
</p>

<p align="center">
  <a href="https://emacs-gfx.github.io"><img src="https://img.shields.io/badge/docs-emacs--gfx.github.io-0284c7" alt="Documentation"></a>
  <a href="https://emacs-gfx.github.io/packages/"><img src="https://img.shields.io/badge/egfx_archive-emacs--gfx.github.io%2Fpackages-0284c7" alt="egfx Archive"></a>
  <img src="https://img.shields.io/badge/Emacs-29.1%2B-0284c7" alt="Emacs 29.1+">
  <a href="https://t.me/vhkdzszh"><img src="https://img.shields.io/badge/Telegram-@vhkdzszh-26A5E4?logo=telegram&logoColor=white" alt="Telegram channel"></a>
  <a href="https://t.me/+4X48uOJC0KBkOWY1"><img src="https://img.shields.io/badge/Group-Telegram-26A5E4?logo=telegram&logoColor=white" alt="Telegram group"></a>
</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io">Website &amp; Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a>
</p>

**Emacs GFX (`egfx`)** is the official monorepo for a standalone, hardware-accelerated native graphics engine, zero-copy OS child-view container host, native GUI web browser, and cross-platform 60 FPS game ecosystem for stock **GNU Emacs 29.1+**.

All packages depend exclusively on stock GNU Emacs 29.1+ (zero external UI framework dependencies) and run natively on modern platform graphics stacks with **zero OpenGL**:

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
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egfx-browser.webp" alt="egfx-browser — Native OS WebView browser inside GNU Emacs with compact single-row inline tabs" width="100%">
      <br><sub><strong>egfx-browser</strong> — Native OS WebView with Safari-style compact inline tabs, Link Hints, and Edit with Emacs</sub>
    </td>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/egfx-arcade.webp" alt="EGFX ARCADE — 26-title GPU cover-wall launcher inside GNU Emacs" width="100%">
      <br><sub><strong>EGFX ARCADE</strong> — Unified 26-title GPU cover-wall launcher with bilingual UI, instant search, and playtime tracking</sub>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/arcade-live-coding.webp" alt="Live-coding hot-reload — Editing tuning.el beside a running 60 FPS egfx-game GPU window" width="100%">
      <br><sub><strong>Live-Coding Hot-Reload</strong> — Edit <code>tuning.el</code> beside a live 60 FPS <code>egfx-game</code> window and press <code>C-x C-s</code></sub>
    </td>
    <td width="50%">
      <img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/site/public/showcase/arcade-controls-modal.webp" alt="Shared centered floating controls and live keybinding customizer child-frame modal" width="100%">
      <br><sub><strong>Centered Controls &amp; Keybindings</strong> — Bilingual floating child-frame guide (<code>?</code>) and arrow-first rebinding (<code>K</code>)</sub>
    </td>
  </tr>
</table>

## Repository Layout & Projected Repositories

Development, issues, and pull requests happen in this monorepo (`emacs-gfx/emacs-gfx`). Stable installation surfaces are projected automatically to five read-only GitHub repositories:

### Core Infrastructure (`packages/`)

| Package | Path | Projected Repo | Description |
| --- | --- | --- | --- |
| **`egfx`** | [`packages/egfx`](packages/egfx) | [emacs-gfx/egfx](https://github.com/emacs-gfx/egfx) | Pure-Elisp 60 FPS GPU canvas, retained SDF scene protocol, floating child-frame occlusion hole-punching, geometry sync coalescing (`egfx-with-sync-inhibited`), relative Pointer Lock, native Gamepad, `< 1 ms` pipe events, canonical USB HID keymap (`egfx-hid-code`), unified native loader (`egfx-load-native-module`), 1-click multi-mirror prebuilt installer (`egfx-install-all-native`), and single-header versioned C Provider ABI v3 (`egfx_abi.h`) |
| **`egaf`** | [`packages/egaf`](packages/egaf) | Monorepo & egfx Archive | **Emacs Graphical Application Framework**: five-layer declarative GPU GUI framework over `egfx` with fine-grained reactive signals/stores, non-blocking `egaf-process-run`, ECSS selector cascade, OKLCH host-face theme fusion, 2D Flex/Track-Grid/Virtual-Scroll layout, in-canvas `egaf-editable`, zero-style headless primitives, and responsive desktop widget kit (`egaf-toolbar`, `egaf-data-table`, `egaf-chart`, `M-x egaf-gallery`) |
| **`egfx-audio`** | [`packages/egfx-audio`](packages/egfx-audio) | [emacs-gfx/egfx-audio](https://github.com/emacs-gfx/egfx-audio) | Zero-dependency OS-native streaming PCM sink and 32-voice stereo BGM/SFX mixer supporting WAV, OGG/Vorbis (`egfx-audio-load-ogg` / `egfx-audio-load-file`), procedural synthesis, and global mute hook (`egfx-audio-mute-hook`) |
| **`egfx-wgpu`** | [`packages/egfx-wgpu`](packages/egfx-wgpu) | [emacs-gfx/egfx-wgpu](https://github.com/emacs-gfx/egfx-wgpu) | Zero-copy Rust `wgpu` direct-GPU provider with live WGSL hot-reload, PNG textures, 16K instanced 2D sprite batching, 3D depth meshes, and CRT/Bloom/Vignette post-processing |

### Applications (`apps/`)

| Package | Path | Projected Repo | Description |
| --- | --- | --- | --- |
| **`egfx-browser`** | [`apps/egfx-browser`](apps/egfx-browser) | [emacs-gfx/egfx-browser](https://github.com/emacs-gfx/egfx-browser) | Cross-platform native OS WebView browser mounted inside Emacs windows with Safari-style single-row compact tabs by default (`'compact`, plus `'sidebar`, `'popover`, `'none`), neutral default web fonts (`nil`; opt-in custom Latin/CJK typography), Link Hints, Edit with Emacs, Reader mode, SQLite history, adblock, and multi-profile isolation |
| **`egaf-monitor`** | [`apps/egaf-monitor`](apps/egaf-monitor) | Monorepo & egfx Archive | Adaptive desktop Activity Monitor (`M-x egaf-monitor`) and docked sidebar (`M-x egaf-monitor-sidebar`) for OS processes, memory, disk volumes, network throughput, and Emacs internals, built declaratively on `egaf` in ~587 SLOC of UI code |

### Game Ecosystem (`games/` → [`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games))

All six layered game packages project together to **[emacs-gfx/egfx-games](https://github.com/emacs-gfx/egfx-games)** so players and game authors install the complete suite from one repository:

| Layer | Package | Path | Description |
| --- | --- | --- | --- |
| **L1 Foundation** | **`egfx-game`** | [`games/egfx-game`](games/egfx-game) | 60 Hz 2D GPU game framework (Sprite Atlases, Tiled `.tmj` tilemaps, zero-GC fixed particle pools, built-in 5×7 pixel text `egfx-game-draw-text`, JSON saves, hot-reload, `M-x egfx-new-game`), shared `egfx-game-shell` (session registry, playtime tracking, decoupled Boss Key), `egfx-game-i18n` (`egfx-game-language`), modal guide & arrow-first key customizer, and two built-in 60 FPS GPU games: *Starlight Meadow* and *Neon Survivors* |
| **L2 Runtime** | **`egfx-retro`** | [`games/egfx-retro`](games/egfx-retro) | Native Libretro console host supporting 12 official cores and 9 curated free/open-source games (1-click multi-file & ROM-less installer), Core Options v2, keyboard callback, 30s dirty SRAM auto-save, CRT/LCD shaders (`V`), visual `.tiff` save-slot picker (`S`), 4-port Gamepad, and rewind |
| **L2 Runtime** | **`egfx-doom`** | [`games/egfx-doom`](games/egfx-doom) | Native C 3D DOOM / *Freedoom* (Phase 1 & Phase 2) FPS host with Pointer Lock mouse turning, Gamepad, pure-C MUS/FM (OPL2-style) background music + 16-channel DMX digital SFX, `-file` PWAD loading (`egfx-doom-play-pwad`), and 1-click *Freedoom* WAD download |
| **L2 Runtime** | **`egfx-tyrian`** | [`games/egfx-tyrian`](games/egfx-tyrian) | Zero-SDL native C **OpenTyrian** vertical shoot-'em-up host over `egfx_abi.h` v3 with crisp 320×200 VGA output, authentic AdLib OPL2 FM music & digital SFX over `egfx-audio`, keyboard + mouse + Gamepad, and 1-click freeware Tyrian 2.1 data installer |
| **L2 Runtime** | **`egfx-bevy`** | [`games/egfx-bevy`](games/egfx-bevy) | Zero-copy Rust Bevy 0.15 ECS 3D host featuring playable 5+ stage arcade game *Prism Orbit* (`M-x egfx-bevy-play`) with camera-relative controls, combo crystals, crimson sentinels, and real-time Emacs ECS level editing (`*egfx-bevy-ecs*`) |
| **L3 Hub** | **`egfx-arcade`** | [`games/egfx-arcade`](games/egfx-arcade) | **EGFX ARCADE** unified 26-title bilingual GPU cover-wall launcher with integrated GPU top bar, category filters, instant search, favorites, real playtime tracking, decoupled Boss Key, and built-in WebGL2/WASM runner (fixed-port `47890` COOP/COEP localhost server with 1-click offline archive installer for open-source HTML5/WASM titles, HTTP `Range`, `.gz`/`.br`, and persistent `localStorage`/`IndexedDB`) |

## Quick Start

### Option 1: egfx Package Archive (Recommended)

Install any package directly with Emacs's built-in `package.el` from **`https://emacs-gfx.github.io/packages/`** — no local C or Rust toolchain required when paired with prebuilt native binaries:

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-browser RET   ;; native browser (+ egfx)
;; M-x package-install RET egfx-arcade RET    ;; full game suite (+ egfx/audio/wgpu/game/retro/doom/tyrian)
;; M-x egfx-install-all-native RET            ;; 1-click install all SHA-256 verified prebuilt native modules
```

### Option 2: Build from Monorepo Source

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make check
```

```elisp
;; Core engine + native browser:
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx")
(add-to-list 'load-path "/path/to/emacs-gfx/apps/egfx-browser")
(require 'egfx)
(require 'egfx-browser)

;; Optional: add the game ecosystem and launch EGFX ARCADE:
(dolist (dir '("packages/egfx-audio" "packages/egfx-wgpu"
               "games/egfx-game" "games/egfx-retro"
               "games/egfx-doom" "games/egfx-bevy" "games/egfx-arcade"))
  (add-to-list 'load-path (expand-file-name dir "/path/to/emacs-gfx")))
(require 'egfx-arcade)
;; M-x egfx-arcade
```

### Diagnostics, Demos & Local Data Paths

- **Diagnostics**: Run `M-x egfx-doctor`, `M-x egfx-audio-doctor`, `M-x egfx-wgpu-doctor`, `M-x egfx-browser-doctor`, `M-x egfx-retro-doctor`, or `M-x egfx-doom-doctor` inside GUI Emacs.
- **Interactive Showcases**: Load `packages/egfx/examples/egfx-hero-showcase.el` (`M-x egfx-hero-showcase`), run `M-x egfx-wgpu-demo`, `M-x egfx-game-starlight-play`, `M-x egfx-game-neon-play`, `M-x egfx-bevy-play`, or launch `M-x egfx-arcade`.
- **Local storage**: Prebuilt binaries live in `~/.cache/emacs-gfx/native/`; user data lives under `~/.emacs.d/egfx-browser/profile/`, `~/.emacs.d/egfx-game/`, `~/.emacs.d/egfx-retro/`, `~/.emacs.d/egfx-doom/`, and `~/.emacs.d/egfx-arcade/library.json`.

## Documentation & Contributing

- **Online Manual & Showcase**: [https://emacs-gfx.github.io](https://emacs-gfx.github.io) (English & 简体中文)
- **egfx Package Archive**: [https://emacs-gfx.github.io/packages/](https://emacs-gfx.github.io/packages/)
- **EGAF GUI Application Guide**: [Building GUI Applications with EGAF](docs/building-egaf-apps.md) · [`packages/egaf`](packages/egaf) · [`apps/egaf-monitor`](apps/egaf-monitor)
- **Game Ecosystem Guide**: [Game Ecosystem & EGFX ARCADE](https://emacs-gfx.github.io/game-ecosystem/) · [Building Games with `egfx-game`](https://emacs-gfx.github.io/egfx-game/) · [Adding Games to EGFX ARCADE](docs/adding-games.md)
- **Native Provider Guide (C / Rust)**: [Native Providers](https://emacs-gfx.github.io/native-providers/)
- **Contributing**: See [CONTRIBUTING.md](CONTRIBUTING.md) for monorepo layout, checks (`make check`, `make archive`, `make site-build`), and commit conventions.
- **Website Source**: [`site/`](site) (Astro + Starlight)
- **Sibling Ecosystem**: [ETAF](https://etaf.top) optionally consumes `egfx` for GPU surfaces and hardware video overlays while `emacs-gfx` remains 100% standalone.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
