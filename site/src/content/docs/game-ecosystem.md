---
title: Game Ecosystem & EGFX ARCADE
description: Full-stack native GPU game engine, audio mixer, four content springs, 26-title EGFX ARCADE cover-wall launcher, and prebuilt binary distribution for GNU Emacs.
---

Emacs GFX ships a complete native game ecosystem for stock **GNU Emacs 29.1+** across macOS (Metal), Windows (Direct3D 11 / 12), and Linux (Vulkan). Every runtime renders straight into an Emacs window at 60 FPS with hardware audio, native gamepad support, and zero OpenGL.

![EGFX ARCADE unified 26-title GPU cover-wall launcher inside GNU Emacs](/showcase/egfx-arcade.webp)

## Layered Architecture

| Layer | Packages | Role |
| --- | --- | --- |
| **L0 Core Infrastructure (`packages/`)** | `egfx`, `egfx-audio`, `egfx-wgpu` | Domain-agnostic native GPU compositor, child-view containers, geometry sync coalescing (`egfx-with-sync-inhibited`), focus handoff (`egfx-grab-focus`), canonical USB HID keymap (`egfx-hid-code`), unified native loader (`egfx-load-native-module`), multi-mirror prebuilt installer (`egfx-install-all-native`), relative Pointer Lock, OS Gamepad, zero-dependency 32-voice WAV/OGG/Vorbis/synth hardware audio mixer (`egfx-audio`), and Rust `wgpu` 2.0 direct-GPU provider. |
| **L1 Game Foundation (`games/`)** | `egfx-game` | Shared pure-Elisp game layer: `egfx-game-shell` (session registry, pause-excluded playtime via `egfx-game-playtime-hook`, decoupled `egfx-game-shell-boss-key`, clickable `header-line` HUD helpers), `egfx-game-i18n` (`egfx-game-language` `'auto`/`'en`/`'zh-cn`, `egfx-game-t`), centered controls popup (`egfx-game-guide-show`), schema-registered arrow-first keybindings (`egfx-game-keys-register`, `egfx-game-keys-customize`), 60 Hz 2D GPU engine (`egfx-game-draw-text` 5×7 pixel font, zero-GC fixed particle pool), and built-in *Starlight Meadow* & *Neon Survivors*. |
| **L2 Orthogonal Engine Backends (`games/`)** | `egfx-retro`, `egfx-doom`, `egfx-tyrian`, `egfx-bevy` | Independent native C/Rust engine hosts with isolated dynamic modules. Each integrates with `egfx-game-shell`, `egfx-game-i18n`, and `egfx-game-keys`. |
| **L3 Unified Hub (`games/`)** | `egfx-arcade` | **EGFX ARCADE** full-window 26-title bilingual 16:9 cover-art launcher with unified 62 px GPU top bar, curated WebGL2/HTML5 runner over optional `egfx-browser` (fixed-port `47890` COOP/COEP localhost server + 1-click offline archive installer), favorites, real playtime stats (`:seconds`), and decoupled Boss Key. |

## Four Content Springs

### 1. Retro & Fantasy Consoles (`egfx-retro`)

Runs standard **Libretro** cores natively inside an Emacs GPU surface over single-header versioned `egfx_abi.h` v3 and `egfx-audio`:

- **12 Official Buildbot Cores**: 1-click installation via `M-x egfx-retro-install-core` for `mgba`, `snes9x`, `fceumm`, `tic80`, `wasm4`, `2048`, `nxengine`, `tyrquake`, `retro8`, `scummvm`, `gambatte`, and `mrboom` (plus runtime `dlopen`/`LoadLibrary` discovery for any standard Libretro core).
- **9 Curated Free/Open-Source Games**: `M-x egfx-retro-install-game` installs and launches *Celeste Classic*, *Apotris*, *Cave Story*, *LibreQuake*, *Celeste Classic 2*, *Beneath a Steel Sky* (CD full-voice), *Tobu Tobu Girl Deluxe*, *uCity*, and *Mr. Boom* (ROM-less), handling single ROMs, multi-file `.zip`/`.tar.gz` archives, and ROM-less cores automatically.
- **Console Ergonomics & Emulation Features**:
  - **Core Options v2** (`M-x egfx-retro-set-option` / `O`) and native **keyboard callback** (`RETRO_ENVIRONMENT_SET_KEYBOARD_CALLBACK`).
  - **30-second dirty SRAM auto-save** with atomic FNV-1a write detection (plus flush on close).
  - **Display Shaders & Visual Save Slots**: Cycle `none` → `crt` → `lcd` shaders live (`V` / `egfx-retro-cycle-shader`), browse slots 0–9 with rendered `.tiff` frame thumbnails (`S` / `egfx-retro-save-slots`), quick save/load (`s`/`l`), rewind via C ring buffer (`u`), and 4-port native Gamepad + pointer input.
  - **Arrow-First Default Controls**: Arrows = D-Pad, `Z`/`X` = B/A, `C`/`V` = X/Y, `Q`/`E` = L/R, `Enter` = Start, `Tab` = Select (rebindable live via `K`).

### 2. HTML5, WebGL2 & WASM (`egfx-arcade-webgame-*`)

Integrated directly inside `egfx-arcade` atop optional `egfx-browser`'s chromeless OS WebView (`WKWebView` / `WebView2` / `WebKitGTK`):

- **Fixed-Port Shared Local HTTP Server & 1-Click Offline Installer**: Serves unzipped local HTML5, Godot 4 Web, Unity WebGL, and PICO-8 bundles from `egfx-arcade-webgame-directory` under deterministic `/games/<slug>/...` routes on `egfx-arcade-webgame-server-port` (default `47890`, automatic fallback across 15 ports up to `47905`) so `localStorage` and `IndexedDB` saves persist permanently across Emacs restarts. Open-source curated titles (*Spelunky Classic HD*, *Sandspiel*, *A Dark Room*, *HexGL*, *2048*) support 1-click offline installation via `M-x egfx-arcade-webgame-install` with automatic ad/analytics stripping and relative WASM path rewriting.
- **Modern WASM Delivery**: Emits `Cross-Origin-Opener-Policy: same-origin`, `Cross-Origin-Embedder-Policy: require-corp`, and `application/wasm` headers (`SharedArrayBuffer` ready), supports HTTP byte `Range` requests (`206` / `416`), serves precompressed `.gz`/`.br` assets with accurate inner MIME types, streams files in 256 KiB non-blocking chunks, and blocks path traversal.

### 3. Native C & Rust Engines (`egfx-doom`, `egfx-tyrian`, `egfx-bevy`)

Demonstrates direct adoption of mature C and Rust game engines over `egfx_abi.h` v3 with zero frame-readback overhead:

- **`egfx-doom`**: Portable `doomgeneric` 3D FPS engine with Pointer Lock relative mouse turning, native Gamepad support, pure-C **MUS/FM (16-voice 2-operator OPL2-style) background music synthesizer** + 16-channel **DMX digital SFX** over shared `egfx-audio`, 1-click **Freedoom: Phase 1 & Phase 2** installation (`M-x egfx-doom-install-freedoom`), and custom `-file` PWAD loading (`M-x egfx-doom-play-pwad`).
- **`egfx-tyrian`**: Zero-SDL pure-C **OpenTyrian** (`v2.1.20260913`) vertical scrolling shoot-'em-up behind `egfx_abi.h` v3 with crisp 320×200 VGA output, authentic **AdLib OPL2 FM music & digital SFX** over shared `egfx-audio`, keyboard + mouse + Gamepad input, pause-compensated virtual clock, and 1-click freeware **Tyrian 2.1** data installation (`M-x egfx-tyrian-install-data`).
- **`egfx-bevy`**: Authentic **Bevy 0.15 ECS** (`World`, `Schedule`, `Query`) linked against `egfx-wgpu-core`'s Rust `rlib` for zero-copy 3D Metal/D3D12/Vulkan rendering. Ships playable 5+ stage 3D arcade game ***Prism Orbit*** (`M-x egfx-bevy-play`) with camera-relative movement, combo prism crystals, patrolling crimson sentinels, and real-time Emacs ECS level editing (`c` spawn crystal, `h` spawn sentinel, `s` spawn cube, `i` live `*egfx-bevy-ecs*` inspector).

### 4. Live-Coding 60 FPS GPU Games (`egfx-game`)

Build native 60 FPS 2D games directly in Emacs Lisp with hardware-instanced sprites, built-in 5×7 pixel text (`egfx-game-draw-text`), Tiled `.tmj` levels, zero-GC fixed particle pools, WAV/OGG/Vorbis/synth audio, GPU Post-FX, and save-on-edit hot-reload. See the [Building Games with `egfx-game`](/egfx-game/) guide or launch either built-in showcase immediately:

- ***Starlight Meadow*** (`M-x egfx-game-starlight-play`): 3-world Kenney CC0 pixel side-scrolling platformer (*Sunny Meadow*, *Sunset Canyon*, *Starlight Snowpeak*) with springs, pixel HUD banners, and chiptune BGM.
- ***Neon Survivors*** (`M-x egfx-game-neon-play`): Zero-GC top-down neon bullet-heaven roguelite with 4 enemy archetypes, Wave 5 Apex Overlord Boss + Endless Mode, HID `1`/`2`/`3` upgrades, Orbit Blades, Bloom/CRT post-fx, live `tuning.el` hot-reload, and synthwave BGM.

![Live-coding hot-reload editing tuning.el beside a running 60 FPS egfx-game window](/showcase/arcade-live-coding.webp)

## EGFX ARCADE (`egfx-arcade`)

All six game packages (`egfx-game`, `egfx-retro`, `egfx-doom`, `egfx-tyrian`, `egfx-bevy`, `egfx-arcade`) project together to **[`emacs-gfx/egfx-games`](https://github.com/emacs-gfx/egfx-games)**. Launch the **26-title bilingual curated library** from the 16:9 GPU cover gallery:

```elisp
M-x egfx-arcade
```

| Layer / Engine | Curated Titles (26 Total) |
| --- | --- |
| **L1 `egfx-game` (2)** | *Starlight Meadow*, *Neon Survivors* |
| **L2 `egfx-doom` (2)** | *Freedoom: Phase 1*, *Freedoom: Phase 2* |
| **L2 `egfx-tyrian` (1)** | *OpenTyrian* |
| **L2 `egfx-bevy` (1)** | *Prism Orbit 3D* |
| **L2 `egfx-retro` (9)** | *Celeste Classic*, *Apotris*, *Cave Story*, *LibreQuake*, *Celeste Classic 2*, *Beneath a Steel Sky*, *Tobu Tobu Girl Deluxe*, *uCity*, *Mr. Boom* |
| **L3 WebGL2 / HTML5 (11)** | *Slow Roads*, *Townscaper* (web demo), *PolyTrack*, *Sandspiel* (offline), *Spelunky Classic HD* (offline), *shapez* (web demo), *TETR.IO*, *Lichess*, *A Dark Room* (offline), *HexGL* (offline), *2048* (offline) |

- **Unified Bilingual GPU Top Bar & Inspector Dock**: A single 62 px GPU navigation bar provides the `EGFX ARCADE` brand mark, segmented category filters (`All` / `Local` / `Web` / `Fav` or `全部` / `本地` / `网页` / `收藏`) with live counts, an interactive search box with clear button (`/`), and quick `Keys` / `Hide` actions. Switch languages anytime via `egfx-game-language` (`'auto`, `'en`, `'zh-cn`).
- **Real Playtime Tracking**: Active pause-excluded playtime flushes automatically via `egfx-game-playtime-hook` and persists as `:seconds` alongside favorites and play counts in `~/.emacs.d/egfx-arcade/library.json`.
- **Zero-Friction Startup & On-Demand Controls**: Games launch straight into gameplay with immediate keyboard response; press `?` to toggle the centered controls overlay and `ESC` to return keyboard focus to Emacs.
- **Arrow-First Customizable Keybindings**: Press `K` (`M-x egfx-game-keys-customize`) to rebind any local engine profile live with JSON persistence (`~/.emacs.d/egfx-game/keybindings.json`).
- **Decoupled Boss Key**: Press `B` (`egfx-arcade-boss-key`) or click `Hide` to invoke `egfx-game-shell-boss-key`, muting audio, pausing every active game session across all engines, and returning to code.

![Centered bilingual controls guide and live keybinding customizer child-frame modal](/showcase/arcade-controls-modal.webp)

Contributing a new game or 960×540 cover art? Read [Adding Games to EGFX ARCADE](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/adding-games.md).

## egfx Package Archive & Prebuilt Distribution

Every native module (`egfx`, `egfx-audio`, `egfx-wgpu`, `egfx-browser`, `egfx-retro`, `egfx-doom`, `egfx-tyrian`, `egfx-bevy`) is built across macOS (`arm64` + `x86_64`), Linux (`x86_64` + `arm64`), and Windows (`x86_64`) by the `native-modules.yml` release workflow with `module-load` smoke verification and SHA-256 manifests.

Install the full suite and all prebuilt modules directly from Emacs with zero local C or Rust toolchain:

```elisp
(add-to-list 'package-archives '("egfx" . "https://emacs-gfx.github.io/packages/") t)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-arcade RET
;; M-x egfx-install-all-native RET
```

`egfx-install-all-native` (and per-package `egfx-install-native`) downloads binaries with automatic multi-mirror fallback, verifies SHA-256 checksums, ad-hoc signs binaries on macOS, and caches them under `~/.cache/emacs-gfx/native/<package>/<version>/`.
