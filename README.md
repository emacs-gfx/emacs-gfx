# Emacs GFX

Hardware-accelerated native graphics engine, zero-copy OS child-view container host, and standalone native applications for GNU Emacs 29.1+.

All packages in this organization depend only on GNU Emacs 29.1+ (zero external UI framework requirements). Native GPU and compositor layers use modern platform APIs exclusively with zero OpenGL:

- **macOS**: Cocoa + Metal (`CAMetalLayer`), CoreText / ImageIO, `WKWebView`
- **Windows**: Direct3D 11 + DXGI Flip Model + DirectComposition, DirectWrite / WIC, Edge `WebView2`
- **Linux**: Vulkan 1.0+ WSI (X11 / Wayland, GTK4 / GTK3), runtime `dlopen` Pango / Cairo / GdkPixbuf, `WebKitGTK`

## Packages

| Package | Path | Description |
| --- | --- | --- |
| [`egfx`](packages/egfx) | `packages/egfx` | Pure-Elisp 60 FPS GPU canvas, retained SDF scene engine, OS compositor microkernel, and versioned C Provider ABI (`egfx_abi.h` v3) |
| [`egfx-browser`](apps/egfx-browser) | `apps/egfx-browser` | Cross-platform native GUI web browser mounted inside Emacs windows via `egfx`'s GPU-less native container host |

## Quick Start

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make check
```

```elisp
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx")
(add-to-list 'load-path "/path/to/emacs-gfx/apps/egfx-browser")
(require 'egfx)
(require 'egfx-browser)
```

Run `M-x egfx-doctor` and `M-x egfx-browser-doctor` inside GUI Emacs to verify native backend readiness.

## Documentation

- [中文说明](README.zh-CN.md)
- [`egfx` Manual](packages/egfx/docs/manual.md) / [Architecture](packages/egfx/docs/architecture.md)
- [`egfx-browser` Manual](apps/egfx-browser/docs/manual.md) / [Architecture](apps/egfx-browser/docs/architecture.md)

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
