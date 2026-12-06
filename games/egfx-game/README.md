# egfx-game

L1 60 Hz 2D GPU game framework, shared game shell/i18n/keybinding foundation, and two built-in 60 FPS GPU showcase games (*Starlight Meadow* and *Neon Survivors*) for stock **GNU Emacs 29.1+**.

## Features

- **Zero-Allocation 60 Hz 2D Sprite Batcher & Built-in Pixel Text**: Precomputed flat UV tables and a reusable float batch vector submitted in one `egfx-wgpu-sprite-frame` call per frame (up to 16,384 hardware-instanced quads, flat RSS with zero per-frame GC churn), plus a crisp built-in 5×7 pixel bitmap font (`egfx-game-draw-text`) rendered directly inside the sprite batch.
- **Complete 2D Gameplay Building Blocks**: Fixed-timestep scene stack, frame-edge keyboard & native Gamepad input, PNG Sprite Atlases, Tiled `.tmj` tilemap collisions, smooth camera tracking & trauma screen shake, zero-GC fixed-capacity particle pools (`egfx-game-particles-make`), WAV + OGG/Vorbis (`egfx-audio-load-ogg` / `egfx-audio-load-file`) + procedural synthesis audio, JSON save slots, GPU Post-FX (`none` / `crt` / `bloom` / `vignette`), and save-on-edit file watchers (`egfx-game-watch-file`).
- **Shared L1 Shell, i18n, Controls & Keybinding Layer**:
  - **`egfx-game-shell`**: Unified IoC session registry (`egfx-game-shell-register-session`), pause-excluded playtime tracking (`egfx-game-playtime-hook`), decoupled global Boss Key (`egfx-game-shell-boss-key`), clickable `header-line` HUD helpers, and single-layer OS focus handoff (`egfx-game-shell-grab-focus`).
  - **`egfx-game-i18n`**: Bilingual EN/ZH localization via `egfx-game-language` (`'auto`, `'en`, `'zh-cn`), `egfx-game-t`, and `egfx-game-format-duration`.
  - **Controls & Keybindings**: Centered floating child-frame guide (`egfx-game-guide-show`) and schema-driven arrow-first keybinding customizer (`egfx-game-keys-register`, `egfx-game-keys-customize`), shared by `egfx-retro`, `egfx-doom`, `egfx-bevy`, and `egfx-arcade`.
- **Two Built-in 60 FPS GPU Showcase Games**:
  1. ***Starlight Meadow*** (`M-x egfx-game-starlight-play`, live tuning via `M-x egfx-game-starlight-live-tune`): 3-world Kenney CC0 pixel side-scrolling platformer (*Sunny Meadow*, *Sunset Canyon*, *Starlight Snowpeak*) with Tiled `.tmj` levels, springs, coyote time & jump buffering, pixel HUD banners, and procedural chiptune BGM.
  2. ***Neon Survivors*** (`M-x egfx-game-neon-play`, live tuning via `M-x egfx-game-neon-live-tune`): Zero-GC top-down neon bullet-heaven roguelite featuring 4 enemy types (chasers, dashers, crimson tanks, violet orbiters), Wave 5 Apex Overlord Boss + Endless Mode, HID `1`/`2`/`3` upgrade drafts (Rapid Fire, Multi-Shot, Orbit Blades), Bloom/CRT/Vignette Post-FX, live `tuning.el` hot-reload, and procedural synthwave BGM.
- **Project Scaffolder**: `M-x egfx-new-game` generates a runnable hot-reloading 60 FPS GPU project (`M-x <slug>-play`), automatic `with-eval-after-load 'egfx-arcade` registration, ERT smoke tests, and `Makefile` `compile`/`test`/`check` targets.

## Quick Start

```elisp
(require 'egfx-game)

;; Play the built-in 3-world pixel platformer:
M-x egfx-game-starlight-play

;; Play the built-in 60 FPS neon bullet-heaven roguelite:
M-x egfx-game-neon-play

;; Scaffold a new 60 FPS GPU game project (creates M-x <slug>-play):
M-x egfx-new-game
```

## Build & Verify

```sh
make -C games/egfx-game check
```

See [Building Games with `egfx-game`](https://emacs-gfx.github.io/egfx-game/) ([中文](https://emacs-gfx.github.io/zh-cn/egfx-game/)) and [Adding Games to EGFX ARCADE](../../docs/adding-games.md) for full API examples.
