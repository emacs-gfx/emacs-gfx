---
title: Introduction & Installation
description: Overview of the Emacs GFX ecosystem, platform backends, and installation from source.
---

**Emacs GFX (`egfx`)** is an independent, modern native graphics engine and OS child-view container host for stock **GNU Emacs 29.1+**.

Every package in this organization requires only stock GNU Emacs 29.1+ with zero external UI framework dependencies and zero OpenGL. Native rendering runs exclusively on each operating system's modern graphics stack:

| Platform | Native GPU Pipeline | Text & Image Engine | Native Browser Engine (`egfx-browser`) |
| --- | --- | --- | --- |
| **macOS** | Cocoa + Metal (`CAMetalLayer`) | CoreText + ImageIO (sRGB) | `WKWebView` (`WebKit.framework`) |
| **Windows** | Direct3D 11 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2` (pure C COM) |
| **Linux** | Vulkan 1.0+ WSI (X11 / Wayland, GTK4 & GTK3) | Runtime `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK` (runtime `dlopen`) |

## Packages in Emacs GFX

### Core & Engine Packages (`packages/`)

- **[`egfx`](https://github.com/emacs-gfx/egfx)**: Pure-Elisp 60 FPS GPU canvas (`egfx-canvas`), retained native SDF scene engine (`egfx-scene-apply`), floating child-frame occlusion hole-punching, relative Pointer Lock, native Gamepad, `< 1 ms` OS pipe events, versioned C Provider ABI (`egfx_abi.h` v3), and 1-click prebuilt module downloader (`egfx-install-native`).
- **[`egfx-audio`](https://github.com/emacs-gfx/egfx-audio)**: Zero-dependency OS-native streaming PCM & 32-voice BGM/SFX audio mixer (CoreAudio, WinMM, PulseAudio).
- **[`egfx-wgpu`](https://github.com/emacs-gfx/egfx-wgpu)**: Zero-copy Rust `wgpu` 2.0 direct-GPU provider with WGSL shader hot-reload, PNG textures, 16K instanced 2D Sprite Batch, 3D depth mesh pipeline, and CRT/Bloom/Vignette Post-FX.
- **[`egfx-game`](https://github.com/emacs-gfx/egfx-game)**: Universal L1 60 Hz GPU game framework with Sprite Atlases, Tiled `.tmj` tilemaps, collisions, particles, JSON saves, live-coding hot-reload, and `M-x egfx-new-game` project scaffolder.

### Applications & Game Runtimes (`apps/` & `games/`)

- **[`egfx-browser`](https://github.com/emacs-gfx/egfx-browser)**: Cross-platform native GUI web browser mounted inside Emacs windows via `egfx`'s GPU-less native container host.
- **[`egfx-arcade`](https://github.com/emacs-gfx/egfx-arcade)**: Unified GPU cover-wall game hub aggregating all four content springs with search, favorites, gamepad navigation, and a global Boss Key.
- **[`egfx-retro`](https://github.com/emacs-gfx/egfx-retro)**: Native Libretro console & fantasy-console host (`mGBA`, `Snes9x`, `FCEUmm`, `TIC-80`, `WASM-4`, `2048`) with 1-click core/ROM installer, 4-port Gamepad, TIFF save thumbnails, and rewind.
- **[`egfx-webgame`](https://github.com/emacs-gfx/egfx-webgame)**: Chromeless WebGL2 / WASM / PICO-8 runner with a built-in pure-Elisp COOP/COEP localhost server.
- **[`egfx-doom`](https://github.com/emacs-gfx/egfx-doom)**, **[`egfx-bevy`](https://github.com/emacs-gfx/egfx-bevy)**, **[`egfx-platformer`](https://github.com/emacs-gfx/egfx-platformer)**: Native C 3D FPS (*Freedoom* / *DOOM*), zero-copy Rust Bevy 0.15 ECS 3D host with live Emacs inspector, and CC0 Kenney pixel platformer.

## Relationship with ETAF

Emacs GFX has zero dependency on [ETAF](https://etaf.top/). It is built for all Emacs users (stock Emacs, Doom Emacs, Spacemacs, Org-mode workflows, and custom packages). ETAF optionally consumes `egfx` when present on `load-path` for GPU-accelerated canvas widgets, hardware video overlays, and real-time game rendering.

## Quick Installation

Clone the monorepo (recommended for development) or individual standalone repositories:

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
```

### Build Prerequisites

- **macOS**: Xcode Command Line Tools (`Metal.framework`, `CoreText`, `WebKit.framework` ship with macOS).
- **Linux**: C11 compiler (`gcc` or `clang`) and Emacs 29.1+ headers. Vulkan, Pango, GdkPixbuf, and WebKitGTK are loaded dynamically via `dlopen` at runtime — no `-dev` graphics headers are required.
- **Windows**: MinGW-w64 `gcc` and Edge WebView2 Runtime (preinstalled on Windows 10/11).

### Verify Installation

Inside GUI Emacs, run:

```elisp
M-x egfx-doctor
M-x egfx-browser-doctor
```

Both commands inspect GPU acceleration, display scale factor, `< 1 ms` OS pipe wakeup, and dynamic module availability.
