<h1 align="center"><img src="https://raw.githubusercontent.com/emacs-gfx/emacs-gfx/main/design/egfx-logo.svg" alt="EGFX — Emacs Native Graphics Engine" width="420"></h1>

<p align="center">
  <a href="https://github.com/emacs-gfx/emacs-gfx"><img src="https://img.shields.io/badge/monorepo-emacs--gfx-0284c7" alt="Monorepo"></a>
  <a href="https://github.com/emacs-gfx/egfx"><img src="https://img.shields.io/badge/engine-egfx-0ea5e9" alt="Core Engine"></a>
  <a href="https://github.com/emacs-gfx/egfx-browser"><img src="https://img.shields.io/badge/app-egfx--browser-0ea5e9" alt="Native Browser"></a>
  <a href="https://emacs-gfx.github.io/zh-cn/"><img src="https://img.shields.io/badge/docs-emacs--gfx.github.io-0284c7" alt="Documentation"></a>
  <img src="https://img.shields.io/badge/Emacs-29.1%2B-0284c7" alt="Emacs 29.1+">
  <a href="https://t.me/vhkdzszh"><img src="https://img.shields.io/badge/Telegram-@vhkdzszh-26A5E4?logo=telegram&logoColor=white" alt="Telegram channel"></a>
  <a href="https://t.me/+4X48uOJC0KBkOWY1"><img src="https://img.shields.io/badge/Group-Telegram-26A5E4?logo=telegram&logoColor=white" alt="Telegram group"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/">官网与参考手册</a>
</p>

**Emacs GFX（`egfx`）** 是面向原版 **GNU Emacs 29.1+** 的独立跨平台硬件加速原生图形引擎、零拷贝系统子视图容器宿主与原生 GUI 应用 monorepo。

本组织全部包仅依赖原版 GNU Emacs 29.1+（零外部 UI 框架依赖），全程**零 OpenGL**，直接运行于三端现代原生图形栈：

| 平台 | 原生 GPU 管线 | 字体与图像解码 | 原生容器（`egfx-browser`） |
| --- | --- | --- | --- |
| **macOS** | Cocoa + Metal（`CAMetalLayer`） | CoreText + ImageIO（sRGB） | `WKWebView`（`WebKit.framework`） |
| **Windows** | Direct3D 11 + DXGI Flip Model + DirectComposition | DirectWrite + Direct2D + WIC | Edge `WebView2`（纯 C COM） |
| **Linux** | Vulkan 1.0+ WSI（X11 / Wayland，兼容 GTK4 / GTK3） | 运行时 `dlopen` Pango / Cairo / GdkPixbuf | `WebKitGTK`（运行时 `dlopen`） |

## 仓库包清单

| 包名 | 目录 | 独立仓库 | 说明 |
| --- | --- | --- | --- |
| **`egfx`** | [`packages/egfx`](packages/egfx) | [emacs-gfx/egfx](https://github.com/emacs-gfx/egfx) | 纯 Elisp 60 FPS GPU 交互画布、保留式 SDF 场景引擎、子 frame 实时挖洞、`< 1 ms` 管道事件与稳定 C/Rust Provider ABI（`egfx_abi.h` v3） |
| **`egfx-browser`** | [`apps/egfx-browser`](apps/egfx-browser) | [emacs-gfx/egfx-browser](https://github.com/emacs-gfx/egfx-browser) | 基于 `egfx` 纯原生子视图容器的跨平台原生 GUI 浏览器 |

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

在 GUI Emacs 中运行 `M-x egfx-doctor` 与 `M-x egfx-browser-doctor` 检查三端原生后端状态。

## 官网与文档

- **双语官网与在线手册**：[https://emacs-gfx.github.io/zh-cn/](https://emacs-gfx.github.io/zh-cn/)（English / 简体中文）
- **网站源码**：[`site/`](site)（Astro + Starlight）
- **原生 C / Rust Provider 开发指南**：[原生扩展指南](https://emacs-gfx.github.io/zh-cn/native-providers/)
- **兄弟生态**：[ETAF](https://etaf.top/zh-cn/) 在检测到 `egfx` 时以软可选方式接入其硬件渲染与视频叠加，`emacs-gfx` 自身保持 100% 独立。

## 许可

GPL-3.0-or-later，见 [LICENSE](LICENSE)。
