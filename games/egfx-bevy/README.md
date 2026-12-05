# egfx-bevy

Zero-copy Bevy 0.15 ECS 3D host prototype for GNU Emacs 29.1+, linking `egfx-wgpu-core`'s Rust `rlib` directly onto `egfx`'s Metal / Direct3D 11 / Vulkan surface.

## Quick Start

```elisp
(require 'egfx-bevy)
(egfx-bevy-demo)
;; Press `s' to spawn dynamic bouncing 3D cubes into the live Bevy World
;; Press `i' to inspect live Bevy ECS entities in a side Emacs buffer
```
