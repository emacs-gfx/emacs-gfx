# egfx-wgpu

> Read-only projection of `packages/egfx-wgpu/` from [`emacs-gfx/emacs-gfx`](https://github.com/emacs-gfx/emacs-gfx). Open issues and PRs in the monorepo.

Zero-copy Rust `wgpu` direct-GPU surface, 2D/3D hardware renderer, and live WGSL shader bridge for GNU Emacs 29.1+, built on `egfx` ABI v3.

## Architecture

- **True Zero-Copy GPU Handover**: Adopts `egfx`'s native OS graphics handle via `host->get_raw_handle` (`CAMetalLayer` on macOS, `HWND` on Windows, X11 / Wayland surface on Linux) and presents directly from `wgpu` (`render() => true`) with zero CPU pixel copies.
- **Non-Blocking Presentation & On-Demand Pacing**: Prefers `Mailbox` / `Immediate` presentation modes so GPU submits never stall Emacs's main thread, with `vsync` or `on-demand` pacing and 0% idle CPU when hidden.
- **2D Sprite Batch, 3D Mesh & Post-FX**: Hardware-instanced 2D sprite batching (up to 16,384 quads/frame with zero-allocation slice submission), PNG texture uploads, 3D depth-buffered mesh rendering, and built-in CRT / Bloom / Vignette post-processing.
- **Full `egfx` Integration**: Inherits window scroll clipping, rounded corners, floating-panel occlusion hole-punching, 0-latency pointer/wheel/pinch camera control, and GPU offscreen `egfx-snapshot` readback (`vtable->grab_rgba`).
- **Live WGSL Hot-Reload**: Compile custom WGSL fragment shaders at runtime via `egfx-wgpu-set-shader` or `M-x egfx-wgpu-live-shader` (`C-c C-c`) with safe GPU validation error scopes.

## Build & Verify

```sh
make native
make check
```

## Quick Start

```elisp
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx")
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx-wgpu")
(require 'egfx-wgpu)

;; Launch interactive 3D raymarched WGSL showcase:
M-x egfx-wgpu-demo

;; Embed a live wgpu surface in any buffer or app:
(let ((cv (egfx-wgpu-canvas :in (selected-window) :preset 'crystal)))
  (egfx-wgpu-set-shader cv my-wgsl-source))
```
