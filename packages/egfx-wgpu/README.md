# egfx-wgpu

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `packages/egfx-wgpu/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

Zero-copy Rust `wgpu` direct-GPU surface, 2D/3D hardware renderer, and live WGSL shader bridge for stock **GNU Emacs 29.1+**, built on `egfx` ABI v3.

## Architecture

- **True Zero-Copy GPU Handover**: Adopts `egfx`'s native OS graphics handle via `host->get_raw_handle` (`CAMetalLayer` on macOS, `HWND` on Windows, X11 / Wayland surface on Linux) and presents directly from `wgpu` (`render() => true`) with zero CPU pixel copies.
- **Non-Blocking Presentation & On-Demand Pacing**: Prefers `Mailbox` / `Immediate` presentation modes so GPU submits never stall Emacs's main thread, with `vsync` or `on-demand` pacing and 0% idle CPU when hidden.
- **2D Sprite Batch, 3D Mesh & Post-FX**: Hardware-instanced 2D sprite batching (up to 16,384 quads/frame with zero-allocation slice submission), PNG texture uploads, 3D depth-buffered mesh rendering, and built-in CRT / Bloom / Vignette post-processing.
- **Full `egfx` Integration**: Inherits window scroll clipping, rounded corners, floating-panel occlusion hole-punching, low-latency pointer/wheel/pinch camera control, and GPU offscreen `egfx-snapshot` readback (`vtable->grab_rgba`).
- **Live WGSL Hot-Reload**: Compile custom WGSL fragment shaders at runtime via `egfx-wgpu-set-shader` or `M-x egfx-wgpu-live-shader` (`C-c C-c`) with GPU validation error scopes.

## Installation

### Option 1: egfx Package Archive (Recommended)

Installs `egfx` and `egfx-wgpu` automatically (no local Rust toolchain required when using prebuilt native modules):

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-wgpu RET
;; M-x egfx-install-native RET
```

### Option 2: From Source

Requires **Rust (`cargo`)**, a C11 compiler, and `egfx` checked out alongside `egfx-wgpu`:

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make -C packages/egfx native-build
make -C packages/egfx-wgpu native
make -C packages/egfx-wgpu check
```

```elisp
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx")
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx-wgpu")
(require 'egfx-wgpu)
```

## Quick Start & Diagnostics

Run `M-x egfx-wgpu-doctor` inside GUI Emacs to verify `egfx-wgpu` module loading, GPU adapter selection, and ABI registration.

```elisp
(require 'egfx-wgpu)

;; Launch interactive 3D raymarched WGSL showcase:
M-x egfx-wgpu-demo

;; Embed a live wgpu surface in any buffer or app:
(let ((cv (egfx-wgpu-canvas :in (selected-window) :preset 'crystal)))
  (egfx-wgpu-set-shader cv my-wgsl-source))
```

## Contributing

This repository is a read-only projection. Please feel free to open issues here, and submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)** following [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md).

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
