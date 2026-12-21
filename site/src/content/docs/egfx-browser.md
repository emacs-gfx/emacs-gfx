---
title: egfx-browser
description: Cross-platform native GUI web browser inside GNU Emacs 29.1+ powered by WKWebView, WebKitGTK, and Edge WebView2.
---

**`egfx-browser`** mounts your operating system's native multi-process browser engine directly inside Emacs windows using `egfx`'s GPU-less native container host (`native-container` / `EGFX_GPU_NONE`):

- **macOS**: `WKWebView` (`WebKit.framework`)
- **Linux**: `WebKitGTK` (`libwebkit2gtk-4.1.so.0` loaded via `dlopen`, zero `-dev` headers; works on PGTK Wayland, PGTK X11, and X11-GTK3)
- **Windows**: Microsoft Edge `WebView2` (pure C COM with runtime loader / Registry discovery)

No CEF bundling, no Emacs binary patching, zero GPU swapchain allocation, and zero offscreen pixel copying.

![egfx-browser hosting live native WKWebView inside GNU Emacs with compact single-row inline tabs](/showcase/egfx-browser.webp)

## Key Capabilities

- **EGAF 120 FPS Fluid 3-State Shell, Tab Groups, Spaces & Split View**: Use standard `C-x b`, split windows, and `q`, paired with an EGAF 120 FPS hardware-accelerated browser shell (`egfx-browser-chrome-layout`: `'topbar` flush-fit `40 px` top bar with colored Tab Group caps and live hover previews, `'classic` two-row Chrome/Edge tabs + persistent address bar, `'sidebar` `260 px` full-height left/right sidebar with `0 px` top bar and zero-jitter `[| ] ← → ↻` button lock, or `'minimal`), narrow-window `< 900 px` floating drawer, built-in Dual-WebView Split View (`|` / `s-\`), 4-column Pinned Dock (`x`), Auto-Stacking Tab Groups (`s`), warm-switching 3-in-1 Spaces (`M S`), and two-pane EGAF Omni-Switcher (`V` / `s-k`) over a subtly dimmed backdrop scrim.
- **Unified Omnibar & Built-in SQLite**: `o` / `t` open a `completing-read` Omnibar ranking open tabs, bookmarks, frecency history, and search prefixes (`g`, `ddg`, `gh`, `w`, `mdn`, `b`), backed by Emacs 29.1+ built-in SQLite (`browser.sqlite`, WAL mode).
- **Desktop Browser Cookie & Bookmark Import**: Sign into existing sites in seconds without re-authenticating. Import encrypted Chromium cookies (Chrome, Arc, Edge, Brave, Vivaldi, Opera) directly via pure-Elisp GnuTLS AES-128-CBC / PBKDF2-HMAC-SHA1 (`A i`, `A s`) or Firefox `cookies.sqlite`, Netscape `cookies.txt`, and Playwright `storageState.json` (`A I`), plus direct desktop browser bookmark import (`A B` / `A F`).
- **Native-first Dark Mode (MIT Dark Reader) & Opt-in Custom Web Fonts**: Adaptive dark mode (`d`, `G D`, `G R`) preserves official native site dark themes untouched via 9-point luminance sampling and runs the bundled MIT Dark Reader dynamic CSS engine on light-only pages with zero flash and live brightness/contrast/sepia controls (`G B` / `G C` / `G S`). Default web font variables (`egfx-browser-font-latin`, `egfx-browser-font-cjk`, `egfx-browser-font-mono-latin`, `egfx-browser-font-mono-cjk`) are neutral (`nil`), leaving site typography untouched until you opt in via per-site toggle (`a`), custom font families, or presets such as `emacs-frame` (`C-u a`, `G f`, `G r`) while protecting icon fonts, emoji, math (KaTeX/MathJax), and monospace syntax-highlighted code blocks.
- **Emacs-first focus & EGAF GPU Command Palette (`?`)**: Emacs retains keyboard focus until you click an editable input or enter passthrough (`C-z`, `ESC` returns). Press `?` (or click `≡`) to open the EGAF GPU Command Palette over a dimmed scrim with live page toggles, 3-column keycaps, in-place sub-panels (`s`/`M`/`A`/`G`), and `SPC` fuzzy search across all 65+ commands (falling back automatically to `transient` on TTY).
- **Privacy, Multi-Profile & Native Content Blocking**: Ephemeral incognito tabs (`? E`), isolated named profiles (`? A`), native ad/tracker filtering (`WKContentRuleListStore` / `WebKitUserContentFilterStore` / `WebResourceRequested`) with EasyList/hosts import, per-origin zoom/permissions, User-Agent presets, and per-view HTTP/SOCKS5 proxy.
- **Link Hints, UserScripts & Reader Mode**: Prefix-free keyboard Link Hints (`f` / `F` / `y f`), `document-start`/`document-end` UserScripts & UserStyles, and one-key Reader Mode (`R` / `C-u R`).
- **Deep Emacs Integration**: Rule-based `browse-url` routing, `bookmark.el` (`C-x r m` / `C-x r b`), `org-mode` link capture & Org/Markdown clipping (`y o` / `y m`), **Edit with Emacs** (`e`) for any web `<textarea>` or rich editor, PDF export, full-page screenshots, native DevTools (`<f12>`), and `*Browser Console*` JS REPL.

## Quick Start

Install from the [egfx Package Archive](https://emacs-gfx.github.io/packages/) (recommended, zero local compiler needed):

```elisp
(add-to-list 'package-archives '("egfx" . "https://emacs-gfx.github.io/packages/") t)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-browser RET
;; M-x egfx-install-all-native RET ;; or M-x egfx-install-native for individual modules
(require 'egfx-browser)
(egfx-browser-open "https://emacs-gfx.github.io")
```

Or compile from a source checkout:

```sh
make -C /path/to/emacs-gfx/packages/egfx native-build
make -C /path/to/emacs-gfx/apps/egfx-browser native
```

Run `M-x egfx-browser-doctor` to inspect engine readiness, SQLite storage, active profile, and capabilities.

## Common Configuration

```elisp
;; Global UI scale & browser chrome layout (take effect immediately on setopt)
(setopt egaf-ui-scale 'auto                       ; 'auto (OS DPI & font) | multiplier (e.g. 1.25) | '(:fixed . N)
        egfx-browser-ui-scale 'inherit            ; 'inherit (default) | 'auto | multiplier | '(:fixed . N)
        egfx-browser-chrome-layout 'topbar        ; 'topbar | 'classic | 'sidebar | 'minimal
        egfx-browser-chrome-theme 'auto           ; 'auto | 'chrome | 'light | 'dark
        egfx-browser-topbar-height 'auto          ; 'auto | lines int (2) | em (2.2) | '(dp . 40) | '(px . 40)
        egfx-browser-sidebar-width 'auto          ; 'auto | cols int (30) | ratio (0.2) | '(dp . 260) | '(px . 260)
        egfx-browser-tab-max-width 'auto          ; 'auto (Chrome-style shrink-to-fit) | nil/'fill | cols int (22) | '(dp . 188)
        egfx-browser-show-chrome t                ; show/hide top bar & sidebar chrome
        egfx-browser-color-scheme 'auto           ; 'auto | 'dark | 'light
        egfx-browser-dark-reader 'auto            ; 'auto | 'force | nil
        egfx-browser-restore-session-on-startup 'ask) ; 'ask | 'auto | nil
```

Full reference of all customizable variables and keybindings: [manual.md](https://github.com/emacs-gfx/egfx-browser/blob/main/docs/manual.md).
