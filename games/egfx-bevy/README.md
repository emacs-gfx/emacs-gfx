# egfx-bevy

Zero-copy Bevy 0.15 ECS 3D host for GNU Emacs 29.1+, linking `egfx-wgpu-core`'s Rust `rlib` directly onto `egfx`'s Metal / Direct3D 11 / Vulkan surface with a live Emacs ECS entity inspector.

## Capabilities

- **True Bevy 0.15 ECS**: Runs an authentic `bevy_ecs` `World`, `Schedule`, and `Query` simulation directly inside an Emacs GPU window.
- **Zero-Copy Presentation**: Links `egfx-wgpu-core` directly against `egfx` ABI v3 with zero CPU frame readback.
- **Live Emacs ECS Inspector**: Press `i` inside the viewport to open `*egfx-bevy ECS Inspector*` and inspect or spawn 3D entities from Emacs Lisp.

## Prerequisites

- `egfx` and `egfx-wgpu` on `load-path` (or installed from the [EGFX ELPA Archive](https://emacs-gfx.github.io/packages/)).
- Either prebuilt native modules via `M-x egfx-install-native`, or a Rust (`cargo`) toolchain with `make -C games/egfx-bevy native`.

## Quick Start

```elisp
(require 'egfx-bevy)
(egfx-bevy-demo)
;; Press `s' to spawn dynamic bouncing 3D cubes into the live Bevy World
;; Press `i' to inspect live Bevy ECS entities in a side Emacs buffer
;; Press `ESC' to return keyboard focus to Emacs
```
