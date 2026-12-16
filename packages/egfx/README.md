# egfx

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `packages/egfx/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

Pure-Elisp hardware-accelerated canvas, retained SDF scene engine, OS child-view container host, and C/Rust Provider ABI (`egfx_abi.h` v3) for stock **GNU Emacs 29.1+**.

`egfx` encapsulates native GPU rendering and OS compositor hosting (macOS Cocoa/Metal `CAMetalLayer`, Windows Direct3D 11 + DXGI Flip Model + DirectComposition, Linux Vulkan 1.0+ WSI on X11/Wayland with GTK4/GTK3 support), platform-native UTF-8/CJK text rasterization and image decoding (CoreText/ImageIO, DirectWrite/Direct2D/WIC, Pango/Cairo/GdkPixbuf), floating child-frame occlusion hole-punching, relative Pointer Lock, native Gamepad, and zero-polling `< 1 ms` pipe event delivery. Zero OpenGL and zero external UI framework dependencies.

## Capabilities

- **One pure-Elisp abstraction (`egfx-canvas`)**: mount inline at point, inside a window, on an overlay, on a frame, or via a custom layout callback.
- **Retained interactive graphics**: `egfx-add` shapes (`:box`, `:circle`, `:line`, `:polyline`, `:curve`, `:triangle`, `:polygon`, `:arc`, `:pie`, `:text`, `:image`) with `:draggable`, `:hover-style`, `:focus-style`, gradients, and 1-argument event callbacks.
- **Auto-routing connectors**: `egfx-connect` draws curved Bezier or straight connectors with arrowheads between named items and recomputes endpoints automatically during drag, update, or animation.
- **Emacs-first interaction**: `:pan` and `:zoom`, automatic pointer capture on demand, and keyboard focus kept in Emacs (`egfx-focus-next`) unless `:key-mode 'raw` is explicitly requested.
- **0% idle to 60 FPS animations**: `egfx-animate` tweens positions, sizes, opacity, and hex colors with easing curves; `egfx-on-frame` drives custom 60 FPS visualizers and games, returning automatically to 0% idle CPU when inactive.
- **Zero-link C/Rust Provider ABI (`egfx_abi.h` v3)**: hosts pixel blitters, direct GPU surfaces (`egfx-wgpu`, `egfx-bevy`), and GPU-less native OS containers (`egfx-browser`).
- **Graceful fallback everywhere**: falls back transparently to Emacs 32 `:type canvas`, in-memory images, Kitty Graphics Protocol, 24-bit half-block text, or ASCII when hardware GPU acceleration is unavailable.

## Installation

### Option 1: egfx Package Archive (Recommended)

Install via Emacs's built-in `package.el` (no local C compiler needed when paired with prebuilt binaries):

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx RET
;; M-x egfx-install-native RET
```

`M-x egfx-install-native` downloads the SHA-256 verified prebuilt dynamic module for your platform (macOS `arm64`/`x86_64`, Linux `x86_64`/`arm64`, Windows `x86_64`) into `~/.cache/emacs-gfx/native/`.

### Option 2: From Source

```sh
git clone https://github.com/emacs-gfx/egfx.git
make -C egfx/native
```

Build prerequisites:
- **macOS**: Xcode Command Line Tools (`Metal.framework` and `CoreText` ship with macOS).
- **Linux**: C11 compiler (`gcc` or `clang`) and Emacs 29.1+ headers. Vulkan, Pango, Cairo, and GdkPixbuf load at runtime via `dlopen` (no `-dev` graphics headers required).
- **Windows**: MinGW-w64 `gcc` (Direct3D 11, DXGI, DirectWrite, Direct2D, WIC ship with Windows).

```elisp
(add-to-list 'load-path "/path/to/egfx")
(require 'egfx)
```

## Quick Example & Verification

Run `M-x egfx-doctor` inside GUI Emacs to check native GPU readiness, display scale, and `< 1 ms` pipe wakeups.

Try the interactive architecture graph & 60 FPS GPU spectrum showcase bundled in [`examples/egfx-hero-showcase.el`](examples/egfx-hero-showcase.el) (`M-x egfx-hero-showcase`), or evaluate:

```elisp
(require 'egfx)

(let ((cv (egfx-canvas :in (selected-window)
                       :background "#0f172a"
                       :pan t :zoom t)))
  (egfx-batch cv
    (egfx-add cv 'parse :box :at '(60 80) :size '(180 68) :radius 10
              :fill "#1e293b" :stroke "#38bdf8" :line-width 2
              :text "Parser" :subtext "parser.el"
              :draggable t
              :hover-style '(:fill "#263449" :stroke "#7dd3fc")
              :focus-style '(:stroke "#f59e0b" :line-width 3)
              :on-click (lambda (ev) (message "Clicked %s" (plist-get ev :id))))
    (egfx-add cv 'render :box :at '(340 120) :size '(180 68) :radius 10
              :fill "#1e293b" :stroke "#22c55e" :line-width 2
              :text "GPU Render" :subtext "egfx-canvas"
              :draggable t
              :hover-style '(:fill "#263449"))
    (egfx-connect cv 'e1 'parse 'render :curve t :arrow t)))
```

## Documentation

- [Online Reference Manual](https://emacs-gfx.github.io/) — bilingual installation, canvas, retained scene protocol, and native provider guides
- [Local Manual](docs/manual.md) — pure-Elisp workflows, animation/interaction recipes, and `M-x egfx-doctor`
- [Architecture](docs/architecture.md) — internal L0/L1/Canvas layering and invariants
- [中文说明](README.zh-CN.md)

## Contributing

This repository is a read-only projection. Please feel free to open issues here, and submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)** following [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md).

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
