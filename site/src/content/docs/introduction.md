---
title: Introduction & Installation
description: Overview of the Emacs GFX ecosystem, platform backends, and installation from source.
---

**Emacs GFX (`egfx`)** is an independent, modern native graphics engine and OS child-view container host for stock **GNU Emacs 29.1+**.

Every package in this organization requires only stock GNU Emacs 29.1+ with zero external UI framework dependencies and zero OpenGL. Native rendering runs exclusively on each operating system's modern graphics stack:

| Platform | Native GPU Pipeline | Text & Image Engine | Native Browser Engine (`egfx-browser`) |
| --- | --- | --- | --- |
| **macOS** | Cocoa + Metal (`CAMetalLayer`) | CoreText + ImageIO (sRGB) | `WKWebView` (`WebKit.framework`) |
| **Windows** | Direct3D 11 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2` (pure C COM) |
| **Linux** | Vulkan 1.0+ WSI (X11 / Wayland, GTK4 & GTK3) | Runtime `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK` (runtime `dlopen`) |

## Packages in Emacs GFX

- **[`egfx`](https://github.com/emacs-gfx/egfx)**: Pure-Elisp 60 FPS GPU canvas (`egfx-canvas`), retained native SDF scene engine (`egfx-scene-apply`), floating child-frame occlusion hole-punching, zero-polling `< 1 ms` OS pipe events, and the versioned C Provider ABI (`egfx_abi.h` v3).
- **[`egfx-browser`](https://github.com/emacs-gfx/egfx-browser)**: Cross-platform native GUI web browser mounted inside Emacs windows via `egfx`'s GPU-less native container host (`native-container` / `EGFX_GPU_NONE`).

## Relationship with ETAF

Emacs GFX has zero dependency on [ETAF](https://etaf.top/). It is built for all Emacs users (stock Emacs, Doom Emacs, Spacemacs, Org-mode workflows, and custom packages). ETAF optionally consumes `egfx` when present on `load-path` for GPU-accelerated canvas widgets, hardware video overlays, and real-time game rendering.

## Quick Installation

Clone the monorepo (recommended for development) or individual standalone repositories:

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make check
```

Add the packages to your Emacs `init.el`:

```elisp
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx")
(add-to-list 'load-path "/path/to/emacs-gfx/apps/egfx-browser")
(require 'egfx)
(require 'egfx-browser)
```

### Build Prerequisites

- **macOS**: Xcode Command Line Tools (`Metal.framework`, `CoreText`, `WebKit.framework` ship with macOS).
- **Linux**: C11 compiler (`gcc` or `clang`) and Emacs 29.1+ headers. Vulkan, Pango, GdkPixbuf, and WebKitGTK are loaded dynamically via `dlopen` at runtime — no `-dev` graphics headers are required.
- **Windows**: MinGW-w64 `gcc` and Edge WebView2 Runtime (preinstalled on Windows 10/11).

### Verify Installation

Inside GUI Emacs, run:

```elisp
M-x egfx-doctor
M-x egfx-browser-doctor
```

Both commands inspect GPU acceleration, display scale factor, `< 1 ms` OS pipe wakeup, and dynamic module availability.
