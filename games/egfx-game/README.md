# egfx-game

L1 60 Hz 2D GPU game framework, shared modal controls/keybinding foundation, and built-in pixel platformer (*Starlight Meadow*) for stock **GNU Emacs 29.1+**.

## Features

- **Zero-Allocation 60 Hz 2D Sprite Batcher**: Precomputed flat UV tables and a reusable float batch vector submitted in one `egfx-wgpu-sprite-frame` call per frame (up to 16,384 hardware-instanced quads, flat RSS with zero per-frame GC churn).
- **Complete 2D Gameplay Building Blocks**: Fixed-timestep scene stack, frame-edge keyboard & native Gamepad input, PNG Sprite Atlases, Tiled `.tmj` tilemap collisions, camera tracking & screen shake, particle pools, JSON save slots, GPU Post-FX (`none` / `crt` / `bloom` / `vignette`), and save-on-edit file watchers.
- **Shared IoC Controls & Keybinding Layer**: Centered floating child-frame guide (`egfx-game-guide-show`) and schema-driven arrow-first keybinding customizer (`egfx-game-keys-register`, `egfx-game-keys-customize`), reused by `egfx-retro`, `egfx-doom`, and `egfx-arcade`.
- **Built-in Game (*Starlight Meadow*)**: 3-world Kenney CC0 pixel platformer (*Sunny Meadow*, *Sunset Canyon*, *Starlight Peaks*) runnable immediately via `M-x egfx-game-starlight-play`.
- **Project Scaffolder**: `M-x egfx-new-game` generates a runnable hot-reloading 60 FPS GPU game project registered directly into `EGFX ARCADE`.

## Quick Start

```elisp
(require 'egfx-game)

;; Play the built-in 3-world platformer:
M-x egfx-game-starlight-play

;; Scaffold a new 60 FPS GPU game project:
M-x egfx-new-game
```

## Build & Verify

```sh
make -C games/egfx-game check
```

See the [Building Games with `egfx-game`](https://emacs-gfx.github.io/egfx-game/) guide ([中文](https://emacs-gfx.github.io/zh-cn/egfx-game/)) for full API examples.
