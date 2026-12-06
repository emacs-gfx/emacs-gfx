---
title: Introduction & Installation
description: Overview of the Emacs GFX ecosystem, official ELPA package archive, prebuilt native binaries, and source builds.
---

**Emacs GFX (`egfx`)** is an independent, modern native graphics engine and OS child-view container host for stock **GNU Emacs 29.1+**.

Every package in this organization requires only stock GNU Emacs 29.1+ with zero external UI framework dependencies and zero OpenGL. Native rendering runs exclusively on each operating system's modern graphics stack:

| Platform | Native GPU Pipeline | Text & Image Engine | Native Browser Engine (`egfx-browser`) | Native Audio (`egfx-audio`) |
| --- | --- | --- | --- | --- |
| **macOS** | Cocoa + Metal (`CAMetalLayer`) | CoreText + ImageIO (sRGB) | `WKWebView` (`WebKit.framework`) | CoreAudio (`AudioQueue`) |
| **Windows** | Direct3D 11 / 12 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2` (pure C COM) | WinMM (`waveOut`) |
| **Linux** | Vulkan 1.0+ WSI (X11 / Wayland, GTK4 & GTK3) | Runtime `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK` (runtime `dlopen`) | PulseAudio (`dlopen`) |

## Packages & Projected Repositories

Development takes place in the [`emacs-gfx/emacs-gfx`](https://github.com/emacs-gfx/emacs-gfx) monorepo and projects automatically to five read-only standalone repositories:

### Core Infrastructure (`packages/`)

- **[`egfx`](https://github.com/emacs-gfx/egfx)**: Pure-Elisp 60 FPS GPU canvas (`egfx-canvas`), retained native SDF scene engine (`egfx-scene-apply`), floating child-frame occlusion hole-punching, relative Pointer Lock, native Gamepad, `< 1 ms` OS pipe events, versioned C Provider ABI (`egfx_abi.h` v3), and 1-click prebuilt module downloader (`egfx-install-native`).
- **[`egfx-audio`](https://github.com/emacs-gfx/egfx-audio)**: Zero-dependency OS-native streaming PCM & 32-voice BGM/SFX audio mixer (CoreAudio, WinMM, PulseAudio).
- **[`egfx-wgpu`](https://github.com/emacs-gfx/egfx-wgpu)**: Zero-copy Rust `wgpu` direct-GPU provider with WGSL shader hot-reload, PNG textures, 16K instanced 2D Sprite Batch, 3D depth mesh pipeline, non-blocking presentation, and CRT/Bloom/Vignette Post-FX.

### Applications (`apps/`)

- **[`egfx-browser`](https://github.com/emacs-gfx/egfx-browser)**: Cross-platform native GUI web browser mounted inside Emacs windows via `egfx`'s GPU-less native container host.

### Game Ecosystem (`games/` → [`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games))

All five layered game packages project together into **[`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)**:

- **`egfx-game`** (L1): 60 Hz 2D GPU game framework (zero-allocation Sprite Batcher, Sprite Atlases, Tiled `.tmj` tilemaps, collisions, particles, JSON saves, live-coding hot-reload, `M-x egfx-new-game`), shared modal controls & arrow-first keybinding manager (`K`), and built-in 3-world pixel platformer *Starlight Meadow*.
- **`egfx-retro`** (L2): Native Libretro console host (`mGBA`, `Snes9x`, `FCEUmm`, `TIC-80`, `WASM-4`, `2048`) with 1-click core/game installer (*Celeste Classic*, *Apotris*), 4-port Gamepad, TIFF save thumbnails, and rewind.
- **`egfx-doom`** (L2): Native C 3D DOOM / *Freedoom* FPS host with Pointer Lock mouse turning, Gamepad, 16-channel DMX digital SFX, and 1-click *Freedoom* WAD download.
- **`egfx-bevy`** (L2): Zero-copy Rust Bevy 0.15 ECS 3D host linking `egfx-wgpu-core` with a live Emacs ECS entity inspector.
- **`egfx-arcade`** (L3): **EGFX ARCADE** unified GPU cover-wall launcher with integrated 62 px GPU top navigation bar, category filters, instant search, favorites, built-in WebGL2/WASM runner (over optional `egfx-browser` with pure-Elisp COOP/COEP localhost server), and global mute/hide.

## Relationship with ETAF

Emacs GFX has zero dependency on [ETAF](https://etaf.top/). It is built for all Emacs users (stock Emacs, Doom Emacs, Spacemacs, Org-mode workflows, and custom packages). ETAF optionally consumes `egfx` when present on `load-path` for GPU-accelerated canvas widgets, hardware video overlays, and real-time game rendering.

## Installation

### Option 1: Official ELPA Package Archive (Recommended)

Emacs GFX publishes an official `package.el` ELPA archive at **[`https://emacs-gfx.github.io/packages/`](https://emacs-gfx.github.io/packages/)**. Paired with `M-x egfx-install-native`, it installs Elisp packages and SHA-256 verified prebuilt native binaries with zero local C or Rust compiler required:

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
```

Then inside GUI Emacs:

```elisp
M-x package-refresh-contents
M-x package-install RET egfx-browser RET   ;; native browser (+ egfx)
M-x package-install RET egfx-arcade RET    ;; full game suite (+ dependencies)
M-x egfx-install-native                    ;; download prebuilt native dynamic modules
```

`egfx-install-native` fetches prebuilt modules for macOS (`arm64` / `x86_64`), Linux (`x86_64` / `arm64`), and Windows (`x86_64`), verifies SHA-256 digests, ad-hoc signs them on macOS, and caches them under `~/.cache/emacs-gfx/native/`.

### Option 2: Build from Source

Clone the monorepo (recommended for contributors) or individual standalone repositories:

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make check
```

Add the packages to your Emacs `init.el`:

```elisp
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx")
(add-to-list 'load-path "/path/to/emacs-gfx/apps/egfx-browser")
(require 'egfx)
(require 'egfx-browser)

;; Optional: load the full game ecosystem
(dolist (dir '("packages/egfx-audio" "packages/egfx-wgpu"
               "games/egfx-game" "games/egfx-retro"
               "games/egfx-doom" "games/egfx-bevy" "games/egfx-arcade"))
  (add-to-list 'load-path (expand-file-name dir "/path/to/emacs-gfx")))
(require 'egfx-arcade)
```

#### Source Build Prerequisites

- **macOS**: Xcode Command Line Tools (`Metal.framework`, `CoreText`, `AudioToolbox`, and `WebKit.framework` ship with macOS).
- **Linux**: C11 compiler (`gcc` or `clang`) and Emacs 29.1+ headers. Vulkan, Pango, GdkPixbuf, PulseAudio, and WebKitGTK load dynamically via `dlopen` at runtime — no `-dev` graphics headers are required.
- **Windows**: MinGW-w64 `gcc` and Edge WebView2 Runtime (preinstalled on Windows 10/11).
- **Optional Rust crates (`egfx-wgpu`, `egfx-bevy`)**: Rust `cargo` toolchain when compiling from source.

## Verify Installation & Interactive Demos

Run the package diagnostics inside GUI Emacs to check native GPU acceleration, display scale factor, `< 1 ms` OS pipe wakeup, audio sinks, and module readiness:

```elisp
M-x egfx-doctor
M-x egfx-audio-doctor
M-x egfx-wgpu-doctor
M-x egfx-browser-doctor
M-x egfx-retro-doctor
M-x egfx-doom-doctor
```

Try the live demos right away:

- `M-x egfx-hero-showcase` (from `packages/egfx/examples/egfx-hero-showcase.el`) — the draggable architecture graph & 60 FPS GPU spectrum shown on the homepage
- `M-x egfx-browser-open` — open any URL inside a native OS WebView buffer
- `M-x egfx-arcade` — open the **EGFX ARCADE** cover-wall launcher

## Local Data & Cache Directories

| Data | Default Path | Customization Variable |
| --- | --- | --- |
| Prebuilt native modules | `~/.cache/emacs-gfx/native/<pkg>/<ver>/` | `XDG_CACHE_HOME` |
| `egfx-browser` profiles & SQLite DB | `~/.emacs.d/egfx-browser/profile/` | `egfx-browser-profile-directory` |
| `egfx-browser` downloads | `~/Downloads/` | `egfx-browser-download-directory` |
| Game keybindings & `egfx-game` saves | `~/.emacs.d/egfx-game/keybindings.json` | `egfx-game-keys-file` |
| Libretro ROMs / saves / system files | `~/.emacs.d/egfx-retro/{roms,saves,system}/` | `egfx-retro-{roms,saves,system}-directory` |
| Freedoom WADs & saves | `~/.emacs.d/egfx-doom/{wads,saves}/` | `egfx-doom-{wads,saves}-directory` |
