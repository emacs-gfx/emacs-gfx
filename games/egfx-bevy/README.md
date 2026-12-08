# egfx-bevy

**Prism Orbit**: Zero-copy Bevy 0.15 ECS 3D arcade game and live Emacs ECS level editor for GNU Emacs 29.1+, linking `egfx-wgpu-core`'s Rust `rlib` directly onto `egfx`'s Metal / Direct3D 11 / Vulkan surface.

## Capabilities

- **True Bevy 0.15 ECS Gameplay**: Runs an authentic `bevy_ecs` `World`, `Schedule`, `Component`, `Resource`, and `Query` 3D game (*Prism Orbit*) with 5+ handcrafted escalating stages, combo prism pickups, radial 3D particle bursts, patrolling crimson sentinels, jump physics, and smooth camera-relative movement.
- **Zero-Copy Presentation**: Links `egfx-wgpu-core`'s `Mesh3dRenderer` directly against `egfx` ABI v3 with reusable GPU vertex/index buffers and zero CPU frame readback.
- **Full Native Input + Optional Audio**: Supports WASD/Arrow keys, Space jump, mouse-drag 3D orbit, wheel/pinch zoom, native Gamepad left stick / D-pad / South button, and optional `egfx-audio` procedural chimes with global Boss Key mute.
- **Live Emacs ECS Level Editor**: Press `i` to open `*egfx-bevy-ecs*` and inspect entity roles/transforms or click to spawn golden crystals (`c`), patrolling sentinels (`h`), and bouncing cubes (`s`) live into the running 3D stage.

## Prerequisites

- `egfx`, `egfx-wgpu`, and `egfx-game` on `load-path` (or installed from the [egfx Package Archive](https://emacs-gfx.github.io/packages/)).
- Optional `egfx-audio` for procedural pickup, stage-clear, and damage chimes.
- Either prebuilt native modules via `M-x egfx-install-native`, or a Rust (`cargo`) toolchain with `make -C games/egfx-bevy native`.

## Quick Start

```elisp
(require 'egfx-bevy)
(egfx-bevy-play)
;; Click the 3D arena (or press Enter) to play:
;;   WASD / Arrows — move (screen-relative to orbit camera)
;;   Space         — jump over sentinels (restart on Game Over)
;;   Drag / Wheel  — orbit & zoom 3D camera
;;   ESC           — return keyboard focus to Emacs
;; In Emacs mode:
;;   c / h / s     — spawn live crystal / sentinel / cube into the 3D world
;;   i / ? / r     — open *egfx-bevy-ecs* editor / controls guide / reset
```
