# egfx-browser

Cross-platform native GUI web browser inside GNU Emacs 29.1+.

`egfx-browser` mounts each operating system's built-in multi-process browser engine directly inside an Emacs window through `egfx`'s GPU-less native container host (`native-container` / `EGFX_GPU_NONE`) — zero CEF bundling, zero Emacs binary patching, and zero pixel-copy overhead:

- **macOS**: `WKWebView` (`WebKit.framework`)
- **Linux**: `WebKitGTK` (`libwebkit2gtk-4.1.so.0` loaded at runtime via `dlopen`, zero `-dev` headers; works on PGTK Wayland, PGTK X11, and X11-GTK3)
- **Windows**: Microsoft Edge `WebView2` (pure C COM with runtime loader / Registry discovery; zero SDK headers)

## Features

- **One Emacs buffer per page & full tab lifecycle**: standard `C-x b`, split windows, and `q` workflows manage tabs naturally, alongside lazy background buffers (`T`, middle-click, or `Cmd`/`Ctrl+Click`), closed-tab undo (`u`), duplicate (`c`), pin (`x`), memory-saving tab suspension (`z` or optional idle auto-suspend), `*Browser Tabs*` overview (`v`), and lazy-mounted named sessions (`egfx-browser-session-save` / `restore`).
- **Smart Omnibar & multi-engine search**: `o` and `t` open a unified `completing-read` Omnibar (compatible with default completion, Vertico, Orderless, Ivy, and Helm) ranking open tabs (`[OPEN]`), bookmarks (`[★]`), frecency history (`[HIST]`), and search engine prefixes (`g`, `ddg`, `gh`, `w`, `mdn`, `b`).
- **Built-in SQLite bookmarks, history & per-origin settings**: powered directly by Emacs 29.1+ SQLite (`browser.sqlite`, WAL mode, automatic in-memory fallback) with `*Browser Bookmarks*` (`B`), Netscape HTML import/export (`I`/`E`, Chrome/Firefox/Safari compatible), `*Browser History*` (`H`), per-tab history jump (`L`), and persistent per-origin zoom and site permissions.
- **Seamless automatic focus, slim keymap & `?` floating command menu**: high-frequency browsing keys (`o`, `t`, `l`/`r`, `j`/`k`, `f`/`F`, `/`, `b`, `d`, `R`, `e`, `y *`, `C-u g`/`s-R` hard reload, macOS `Cmd+*`) work directly with zero `C-c <letter>` collisions; press `?` (or `C-c ;` / click `≡` in the `header-line`) to open a built-in Magit-style `transient` menu listing every command with live page state (floating in a centered `child-frame` by default so web pages and playing videos never shrink, or in a bottom `side-window` via `egfx-browser-menu-display`). Clicking editable inputs grants native OS IME focus automatically, and `C-z` forwards all single keys to rich web apps (GitHub, Figma, Notion) until `ESC`.
- **Clickable compact chrome with live feedback**: a single `header-line` provides clickable menu (`≡`), back/forward, reload/stop, pin, bookmark star (`★`/`☆`), security/error, audio/mute, URL edit, zoom reset, counted in-page search (`3/17`), hover URL preview, and download buttons (showing `INPUT`/`PASS` badges only when active) while leaving Emacs's `mode-line` intact.
- **Privacy, multi-profile & native content blocking**: ephemeral private (incognito) buffers (`? E`) with zero history/cookie/session persistence, isolated named profiles (`? A` / `egfx-browser-profile-create`), native ad & tracker blocking (`WKContentRuleListStore` on macOS, `WebKitUserContentFilterStore` on Linux, `WebResourceRequested` on Windows) with EasyList/hosts import and per-site toggle (`? a`), clear browsing data (`? X`), site cookie inspection, User-Agent presets (`? U`), and HTTP/SOCKS5 proxy routing.
- **Keyboard Link Hints, UserScripts, dark mode & Reader Mode**: full keyboard Link Hints (`f` click/focus, `F` background tab, `y f` copy link URL) with live scroll-tracking badges, open Shadow DOM traversal, and non-blocking filtering, primary input focus (`M-i`), smart pagination (`[[` / `]]`), native `document-start`/`document-end` UserScripts and UserStyles (`*.user.js` / `*.user.css`), fixed-layout-safe adaptive dark mode (`d`), and one-key Reader Mode (`R` in-place overlay or `C-u R` Emacs buffer).
- **Export, Print & DevTools**: native print dialog (`? p`), PDF export (`? P`), viewport and full-page PNG screenshots (`? s`), native DevTools / Safari Web Inspector (`<f12>`), cross-platform `*Browser Console*` with live log streaming and JS REPL (`? C`), and `View Source` in `html-mode` (`? G`).
- **Emacs ecosystem integration**: rule-based `browse-url` routing (`egfx-browser-browse-url`, `egfx-browser-browse-url-rules`, `egfx-browser-browse-url-install`), native `bookmark.el` (`C-x r m` / `C-x r b`) interoperability across files and web pages, `org-mode` `org-store-link` (`C-c C-l` / `y l`) plus one-key Org (`C-c C-o` / `y o`) and Markdown (`y m`) clipping, and **Edit with Emacs** (`e` / `C-c C-e`) to edit any web `<textarea>`, `<input>`, or `contenteditable` in a full Emacs buffer and push back with `C-c C-c`.
- **Downloads, uploads, auth & error recovery**: built-in download pipeline with collision-safe filenames, persisted history, cancellation, and `*Browser Downloads*` (`D`), native or Emacs minibuffer `<input type="file">` uploads, theme-adapted error/crash recovery pages, HTTP Basic/Digest auth (`auth-source`), and non-blocking async JavaScript dialogs.

## Installation

### From a source checkout

```sh
git clone https://github.com/emacs-gfx/egfx.git
git clone https://github.com/emacs-gfx/egfx-browser.git
```

Or clone the monorepo:

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
```

```elisp
(add-to-list 'load-path "/path/to/egfx")
(add-to-list 'load-path "/path/to/egfx-browser")
(require 'egfx-browser)
```

## Prerequisites & Build

1. Build `egfx`'s native module:
   ```sh
   make -C /path/to/egfx/native
   ```
2. Build `egfx-browser`'s native WebView module:
   ```sh
   make -C /path/to/egfx-browser/native
   ```
   - macOS: Xcode Command Line Tools (`WebKit.framework` is built into macOS).
   - Linux: runtime `libwebkit2gtk-4.1-0` (or `libwebkit2gtk-4.0-37`) and GTK3 Emacs; no `-dev` headers required.
   - Windows: MinGW-w64 `gcc` and Edge WebView2 Runtime (preinstalled on Windows 10/11).

## Quick Start

```elisp
(require 'egfx-browser)
(egfx-browser-open "https://example.com")
```

Run `M-x egfx-browser-doctor` to inspect native module, engine, and capability readiness.

## Documentation

- [User Manual](docs/manual.md) — keybindings, downloads, permissions, configuration, and troubleshooting.
- [Architecture](docs/architecture.md) — layering, `egfx` native container protocol, and platform backends.
- [中文说明](README.zh-CN.md)
