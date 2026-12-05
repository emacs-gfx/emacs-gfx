---
title: Game Ecosystem & Arcade Hub
description: Full-stack native GPU game engine, audio mixer, four content springs, unified cover-wall launcher, and prebuilt binary distribution for GNU Emacs.
---

Emacs GFX ships a complete native game ecosystem for stock **GNU Emacs 29.1+** across macOS (Metal), Windows (Direct3D 11 / 12), and Linux (Vulkan). Every runtime renders straight into an Emacs window at 60 FPS with hardware audio, native gamepad support, and zero OpenGL.

## Layered Architecture

| Layer | Packages | Role |
| --- | --- | --- |
| **L0 Kernel** | `egfx` | Native GPU compositor, child-view containers, relative Pointer Lock, OS Gamepad (`GCController` / `XInput` / Linux `evdev`), `< 1 ms` event pipe, `egfx_abi.h` v3, and `egfx-install-native` prebuilt downloader. |
| **L1 Shared Engines** | `egfx-audio`, `egfx-wgpu`, `egfx-game` | Zero-dependency 32-voice BGM/SFX mixer (CoreAudio / WinMM / PulseAudio), Rust `wgpu` 2.0 direct-GPU provider (PNG textures, 16K instanced 2D Sprite Batch, 3D depth mesh, CRT/Bloom/Vignette Post-FX), and universal 60 Hz Elisp game framework. |
| **L2 Content Springs** | `egfx-retro`, `egfx-webgame`, `egfx-doom`, `egfx-bevy`, `egfx-platformer` | Four orthogonal ways to play and build games inside Emacs without rewriting existing engines from scratch. |
| **L3 Unified Hub** | `egfx-arcade` | GPU-rendered responsive cover-wall launcher aggregating all four springs with search, filters, favorites, play history, gamepad navigation, and a global Boss Key. |

## Four Content Springs

### 1. Retro & Fantasy Consoles (`egfx-retro`)

Runs standard **Libretro** cores natively inside an Emacs GPU surface over `egfx_abi.h` v3 and `egfx-audio`:

- **1-Click Core & Open-Source Game Installer**: Fetches official Libretro Buildbot cores (`mGBA`, `Snes9x`, `FCEUmm`, `TIC-80`, `WASM-4`, `2048`) and legal free/open-source carts (e.g. *Celeste Classic GBA*, *WASM-4 Antcopter / Watris / Snake / Minesweeper*, *TIC-80 Bunny*) directly from Emacs.
- **Console Ergonomics**: 4-port native Gamepad input, instant save-state slots with companion TIFF visual thumbnails, and an in-memory C rewind ring buffer.

### 2. HTML5, WebGL2, WASM & PICO-8 (`egfx-webgame`)

Hosts modern browser games, Godot 4 / Unity WebGL exports, and PICO-8 HTML exports in a chromeless OS WebView (`WKWebView` / `WebView2` / `WebKitGTK`) embedded in an Emacs window:

- **Built-in Pure-Elisp COOP/COEP Server**: Serves local game directories over `127.0.0.1` with `Cross-Origin-Opener-Policy: same-origin`, `Cross-Origin-Embedder-Policy: require-corp`, and `application/wasm` MIME headers so `SharedArrayBuffer` and multithreaded WASM run out of the box.

### 3. Native C & Rust Engines (`egfx-doom`, `egfx-bevy`)

Demonstrates direct adoption of mature C and Rust game engines over `egfx_abi.h` v3 with zero frame-readback overhead:

- **`egfx-doom`**: Portable `doomgeneric` 3D FPS engine with relative Pointer Lock mouse turning, native Gamepad support, 16-channel DMX digital SFX over `egfx-audio`, and 1-click *Freedoom Phase 1* WAD installation.
- **`egfx-bevy`**: Authentic **Bevy 0.15 ECS** (`World`, `Schedule`, `Query`) linked against `egfx-wgpu-core`'s Rust `rlib` for zero-copy 3D Metal/D3D12/Vulkan rendering, paired with a live side-window `*egfx-bevy ECS Inspector*` that inspects and spawns live 3D entities from Elisp.

### 4. Live-Coding 60 FPS GPU Games (`egfx-game`, `egfx-platformer`)

Build native 60 FPS 2D games directly in Emacs Lisp with hardware-instanced sprites, Tiled `.tmj` levels, GPU Post-FX, and save-on-edit hot-reload. See the [Building Games with `egfx-game`](/egfx-game/) guide for a complete walkthrough, or run `M-x egfx-platformer-play` to play the bundled Kenney CC0 pixel platformer.

## Unified Game Hub (`egfx-arcade`)

Launch all installed and one-click-installable titles from one GPU cover wall:

```elisp
M-x egfx-arcade
```

- **Navigation**: Arrow keys / `hjkl`, mouse hover/click/wheel, or Gamepad D-pad + `A` to launch and `B` to return.
- **Discovery**: Filter by spring (`All`, `Installed`, `Favorites`, `Retro`, `WebGL`, `Native 3D`, `Elisp GPU`), live title/tag search, and persistent JSON favorites + play-count history.
- **Global Boss Key**: Bind `egfx-arcade-boss-key` to pause audio and GPU rendering across active games in one keystroke and bury game buffers back to code.

## Zero-Compiler Prebuilt Distribution

Every native module (`egfx`, `egfx-audio`, `egfx-wgpu`, `egfx-browser`, `egfx-retro`, `egfx-doom`, `egfx-bevy`) is built across macOS (`arm64` + `x86_64`), Linux (`x86_64` + `arm64`), and Windows (`x86_64`) by the `native-modules.yml` release workflow with `module-load` smoke verification and SHA-256 manifests.

Users without a local C or Rust toolchain can install any module directly from Emacs:

```elisp
M-x egfx-install-native
```

Modules are verified against SHA-256 checksums, ad-hoc signed on macOS, and cached under `~/.cache/emacs-gfx/native/<package>/<version>/`.
