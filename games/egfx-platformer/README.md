# egfx-platformer

60 FPS GPU 2D pixel platformer showcase built atop `packages/egfx-game`, `packages/egfx-wgpu` 2.0 (hardware-instanced 2D Sprite Batch + PNG GPU textures + CRT/Bloom Post-FX), and `packages/egfx-audio`.

## Assets & License

Uses the official **Kenney Pixel Platformer** sprite atlases (`assets/kenney/`, CC0 1.0 Universal Public Domain) and a Tiled JSON `.tmj` map (`assets/level1.tmj`).

## Live-Coding Workflow

```elisp
(require 'egfx-platformer)
(egfx-platformer-play)
(egfx-platformer-live-tune) ;; Edit gravity/jump/sky/postfx and press C-x C-s to hot-reload live!
```
