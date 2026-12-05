<h1 align="center"><img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/design/egfx-logo.svg" alt="EGFX — Emacs Native Graphics Engine" width="420"></h1>

<p align="center">
  <a href="https://github.com/emacs-gfx/emacs-gfx"><img src="https://img.shields.io/badge/monorepo-emacs--gfx-0284c7" alt="Monorepo"></a>
  <a href="https://github.com/emacs-gfx/egfx"><img src="https://img.shields.io/badge/engine-egfx-0ea5e9" alt="Core Engine"></a>
  <a href="https://github.com/emacs-gfx/egfx-browser"><img src="https://img.shields.io/badge/app-egfx--browser-0ea5e9" alt="Native Browser"></a>
  <a href="https://emacs-gfx.github.io"><img src="https://img.shields.io/badge/docs-emacs--gfx.github.io-0284c7" alt="Documentation"></a>
  <img src="https://img.shields.io/badge/Emacs-29.1%2B-0284c7" alt="Emacs 29.1+">
  <a href="https://t.me/vhkdzszh"><img src="https://img.shields.io/badge/Telegram-@vhkdzszh-26A5E4?logo=telegram&logoColor=white" alt="Telegram channel"></a>
  <a href="https://t.me/+4X48uOJC0KBkOWY1"><img src="https://img.shields.io/badge/Group-Telegram-26A5E4?logo=telegram&logoColor=white" alt="Telegram group"></a>
</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io">Website &amp; Manual</a>
</p>

**Emacs GFX (`egfx`)** is the official monorepo for a standalone, hardware-accelerated native graphics engine, zero-copy OS child-view container host, and native GUI applications for stock **GNU Emacs 29.1+**.

All packages in this organization depend exclusively on stock GNU Emacs 29.1+ (zero external UI framework dependencies) and run natively on modern platform graphics stacks with **zero OpenGL**:

| Platform | Native GPU Pipeline | Text & Image Engine | Native Container (`egfx-browser`) |
| --- | --- | --- | --- |
| **macOS** | Cocoa + Metal (`CAMetalLayer`) | CoreText + ImageIO (sRGB) | `WKWebView` (`WebKit.framework`) |
| **Windows** | Direct3D 11 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2` (pure C COM) |
| **Linux** | Vulkan 1.0+ WSI (X11 / Wayland, GTK4 / GTK3) | Runtime `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK` (runtime `dlopen`) |

## Packages

| Package | Path | Standalone Repo | Description |
| --- | --- | --- | --- |
| **`egfx`** | [`packages/egfx`](packages/egfx) | [emacs-gfx/egfx](https://github.com/emacs-gfx/egfx) | Pure-Elisp 60 FPS GPU canvas, retained SDF scene protocol, floating child-frame occlusion hole-punching, `< 1 ms` pipe events, and C/Rust Provider ABI (`egfx_abi.h` v3) |
| **`egfx-browser`** | [`apps/egfx-browser`](apps/egfx-browser) | [emacs-gfx/egfx-browser](https://github.com/emacs-gfx/egfx-browser) | Cross-platform native GUI web browser mounted inside Emacs windows via `egfx`'s GPU-less native container host |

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

## Documentation & Website

- **Online Manual & Showcase**: [https://emacs-gfx.github.io](https://emacs-gfx.github.io) (English & 简体中文)
- **Website Source**: [`site/`](site) (Astro + Starlight)
- **Native Provider Guide (C / Rust)**: [Native Providers](https://emacs-gfx.github.io/native-providers/)
- **Sibling Ecosystem**: [ETAF](https://etaf.top) optionally consumes `egfx` for GPU surfaces and hardware video overlays while `emacs-gfx` remains 100% standalone.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
