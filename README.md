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
  <a href="https://emacs-gfx.github.io/packages/"><img src="https://img.shields.io/badge/ELPA-emacs--gfx.github.io%2Fpackages-0284c7" alt="ELPA Archive"></a>
  <img src="https://img.shields.io/badge/Emacs-29.1%2B-0284c7" alt="Emacs 29.1+">
  <a href="https://t.me/vhkdzszh"><img src="https://img.shields.io/badge/Telegram-@vhkdzszh-26A5E4?logo=telegram&logoColor=white" alt="Telegram channel"></a>
  <a href="https://t.me/+4X48uOJC0KBkOWY1"><img src="https://img.shields.io/badge/Group-Telegram-26A5E4?logo=telegram&logoColor=white" alt="Telegram group"></a>
</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io">Website &amp; Manual</a> · <a href="https://emacs-gfx.github.io/packages/">ELPA Archive</a>
</p>

**Emacs GFX (`egfx`)** is the official monorepo for a standalone, hardware-accelerated native graphics engine, zero-copy OS child-view container host, native GUI web browser, and cross-platform 60 FPS game ecosystem for stock **GNU Emacs 29.1+**.

All packages depend exclusively on stock GNU Emacs 29.1+ (zero external UI framework dependencies) and run natively on modern platform graphics stacks with **zero OpenGL**:

| Platform | Native GPU Pipeline | Text & Image Engine | Native Container (`egfx-browser`) | Native Audio (`egfx-audio`) |
| --- | --- | --- | --- | --- |
| **macOS** | Cocoa + Metal (`CAMetalLayer`) | CoreText + ImageIO (sRGB) | `WKWebView` (`WebKit.framework`) | CoreAudio (`AudioQueue`) |
| **Windows** | Direct3D 11 / 12 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2` (pure C COM) | WinMM (`waveOut`) |
| **Linux** | Vulkan 1.0+ WSI (X11 / Wayland, GTK4 / GTK3) | Runtime `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK` (runtime `dlopen`) | PulseAudio (`dlopen`) |

## Repository Layout & Projected Repositories

Development, issues, and pull requests happen in this monorepo (`emacs-gfx/emacs-gfx`). Stable installation surfaces are projected automatically to five read-only GitHub repositories:

### Core Infrastructure (`packages/`)

| Package | Path | Projected Repo | Description |
| --- | --- | --- | --- |
| **`egfx`** | [`packages/egfx`](packages/egfx) | [emacs-gfx/egfx](https://github.com/emacs-gfx/egfx) | Pure-Elisp 60 FPS GPU canvas, retained SDF scene protocol, floating child-frame occlusion hole-punching, relative Pointer Lock, native Gamepad, `< 1 ms` pipe events, prebuilt installer (`egfx-install-native`), and C/Rust Provider ABI (`egfx_abi.h` v3) |
| **`egfx-audio`** | [`packages/egfx-audio`](packages/egfx-audio) | [emacs-gfx/egfx-audio](https://github.com/emacs-gfx/egfx-audio) | Zero-dependency OS-native streaming PCM sink and 32-voice stereo BGM/SFX mixer with global mute hook |
| **`egfx-wgpu`** | [`packages/egfx-wgpu`](packages/egfx-wgpu) | [emacs-gfx/egfx-wgpu](https://github.com/emacs-gfx/egfx-wgpu) | Zero-copy Rust `wgpu` direct-GPU provider with live WGSL hot-reload, PNG textures, 16K instanced 2D sprite batching, 3D depth meshes, and CRT/Bloom/Vignette post-processing |

### Applications (`apps/`)

| Package | Path | Projected Repo | Description |
| --- | --- | --- | --- |
| **`egfx-browser`** | [`apps/egfx-browser`](apps/egfx-browser) | [emacs-gfx/egfx-browser](https://github.com/emacs-gfx/egfx-browser) | Cross-platform native OS WebView browser mounted inside Emacs windows with Link Hints, Edit with Emacs, Reader mode, SQLite history, adblock, and multi-profile isolation |

### Game Ecosystem (`games/` → [`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games))

All five layered game packages project together to **[emacs-gfx/egfx-games](https://github.com/emacs-gfx/egfx-games)** so players and game authors install the complete suite from one repository:

| Layer | Package | Path | Description |
| --- | --- | --- | --- |
| **L1 Foundation** | **`egfx-game`** | [`games/egfx-game`](games/egfx-game) | 60 Hz 2D GPU game framework (Sprite Atlases, Tiled `.tmj` tilemaps, collisions, particles, JSON saves, hot-reload, `M-x egfx-new-game`), shared modal guide & arrow-first keybinding customizer, and built-in 3-world platformer *Starlight Meadow* |
| **L2 Runtime** | **`egfx-retro`** | [`games/egfx-retro`](games/egfx-retro) | Native Libretro console host (`mGBA`, `Snes9x`, `FCEUmm`, `TIC-80`, `WASM-4`, `2048`) with 1-click core/game installer (*Celeste Classic*, *Apotris*), 4-port Gamepad, TIFF save-state thumbnails, and rewind |
| **L2 Runtime** | **`egfx-doom`** | [`games/egfx-doom`](games/egfx-doom) | Native C 3D DOOM / *Freedoom* FPS host with Pointer Lock mouse turning, Gamepad, 16-channel DMX digital SFX, and 1-click *Freedoom* WAD download |
| **L2 Runtime** | **`egfx-bevy`** | [`games/egfx-bevy`](games/egfx-bevy) | Zero-copy Rust Bevy 0.15 ECS 3D host linking `egfx-wgpu-core` directly onto `egfx`, paired with a live Emacs ECS entity inspector |
| **L3 Hub** | **`egfx-arcade`** | [`games/egfx-arcade`](games/egfx-arcade) | **EGFX ARCADE** unified GPU cover-wall launcher with integrated top bar, category filters, instant search, favorites, built-in WebGL2/WASM runner (with pure-Elisp COOP/COEP localhost server over optional `egfx-browser`), and global mute/hide |

## Quick Start

### Option 1: Official ELPA Package Archive (Recommended)

Install any package directly with Emacs's built-in `package.el` from **`https://emacs-gfx.github.io/packages/`** — no local C or Rust toolchain required when paired with prebuilt native binaries:

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-browser RET   ;; native browser (+ egfx)
;; M-x package-install RET egfx-arcade RET    ;; full game suite (+ egfx/audio/wgpu/game/retro/doom)
;; M-x egfx-install-native RET                ;; download verified prebuilt native modules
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
- **Interactive Showcases**: Load `packages/egfx/examples/egfx-hero-showcase.el` (`M-x egfx-hero-showcase`), run `M-x egfx-wgpu-demo`, or launch `M-x egfx-arcade`.
- **Local storage**: Prebuilt binaries live in `~/.cache/emacs-gfx/native/`; user data lives under `~/.emacs.d/egfx-browser/profile/`, `~/.emacs.d/egfx-game/`, `~/.emacs.d/egfx-retro/`, and `~/.emacs.d/egfx-doom/`.

## Documentation & Contributing

- **Online Manual & Showcase**: [https://emacs-gfx.github.io](https://emacs-gfx.github.io) (English & 简体中文)
- **Official ELPA Archive**: [https://emacs-gfx.github.io/packages/](https://emacs-gfx.github.io/packages/)
- **Game Ecosystem Guide**: [Game Ecosystem & EGFX ARCADE](https://emacs-gfx.github.io/game-ecosystem/) · [Building Games with `egfx-game`](https://emacs-gfx.github.io/egfx-game/)
- **Native Provider Guide (C / Rust)**: [Native Providers](https://emacs-gfx.github.io/native-providers/)
- **Contributing**: See [CONTRIBUTING.md](CONTRIBUTING.md) for monorepo layout, checks (`make check`, `make archive`, `make site-build`), and commit conventions.
- **Website Source**: [`site/`](site) (Astro + Starlight)
- **Sibling Ecosystem**: [ETAF](https://etaf.top) optionally consumes `egfx` for GPU surfaces and hardware video overlays while `emacs-gfx` remains 100% standalone.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
