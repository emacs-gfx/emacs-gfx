# Emacs GFX

面向 GNU Emacs 29.1+ 的跨平台硬件加速原生图形引擎、零拷贝系统子视图容器宿主与原生 GUI 应用生态。

本组织下全部包仅依赖原版 GNU Emacs 29.1+（零外部 UI 框架依赖），三端原生图形管线全程无 OpenGL：

- **macOS**：Cocoa + Metal（`CAMetalLayer`）、CoreText / ImageIO、`WKWebView`
- **Windows**：Direct3D 11 + DXGI Flip Model + DirectComposition、DirectWrite / WIC、Edge `WebView2`
- **Linux**：Vulkan 1.0+ WSI（X11 / Wayland、GTK4 / GTK3）、运行时 `dlopen` Pango / Cairo / GdkPixbuf、`WebKitGTK`

## 仓库包清单

| 包名 | 目录 | 说明 |
| --- | --- | --- |
| [`egfx`](packages/egfx) | `packages/egfx` | 纯 Elisp 60 FPS GPU 画布、保留式 SDF 场景引擎、跨平台合成微内核与稳定 C Provider ABI（`egfx_abi.h` v3） |
| [`egfx-browser`](apps/egfx-browser) | `apps/egfx-browser` | 基于 `egfx` 纯原生子视图容器的跨平台原生 GUI 浏览器 |

## 快速开始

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

在 GUI Emacs 里执行 `M-x egfx-doctor` 与 `M-x egfx-browser-doctor` 核对原生能力状态。

## 文档

- [English README](README.md)
- [`egfx` 使用手册](packages/egfx/docs/manual.md) / [架构说明](packages/egfx/docs/architecture.md)
- [`egfx-browser` 使用手册](apps/egfx-browser/docs/manual.md) / [架构说明](apps/egfx-browser/docs/architecture.md)

## 许可

GPL-3.0-or-later，见 [LICENSE](LICENSE)。
