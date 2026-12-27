# egfx-browser

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egfx-browser/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `apps/egfx-browser/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

Cross-platform native GUI web browser inside GNU Emacs 29.1+.

`egfx-browser` mounts each operating system's built-in multi-process browser engine directly inside an Emacs window through `egfx`'s GPU-less native container host (`native-container` / `EGFX_GPU_NONE`) — zero CEF bundling, zero Emacs binary patching, and zero pixel-copy overhead:

- **macOS**: `WKWebView` (`WebKit.framework`)
- **Linux**: `WebKitGTK` (`libwebkit2gtk-4.1.so.0` loaded at runtime via `dlopen`, zero `-dev` headers; works on PGTK Wayland, PGTK X11, and X11-GTK3)
- **Windows**: Microsoft Edge `WebView2` (pure C COM with runtime loader / Registry discovery; zero SDK headers)

## Features

- **EGAF 120 FPS Fluid 3-State Adaptive Shell, Live Hover Previews & Built-in Dual-WebView Split View (`egfx-browser-chrome-engine`)**: hardware-accelerated 120 FPS GPU browser shell powered by `egaf` on GUI frames (`header-line-format` cleanly removed, inheriting your live Emacs frame Latin + CJK font stack, flat architectural palette, cached `16x16` site favicons, and full toolbar status badges, with automatic `'text` fallback on TTY): **(1) 40 px Fluid Single-Row Top Bar** (`topbar`) with smooth horizontal scrolling, drag-to-reorder, middle-click close, right-click tab context menu, inline colored Auto-Stack group chips, and **Live WebView Hover Thumbnail Preview Cards**; **(2) 260 px Full-Height Sidebar with 0 px Top Bar** (`sidebar` via `v` / `s-b` on wide windows `>= 900 px`, embedding nav arrows & the clickable address/Omni-Switcher bar into the sidebar header so 100% of vertical screen height returns to the web page); **(3) Narrow Split Floating Drawer** (`drawer` on `< 900 px` Emacs code+browser splits, sliding out an overlay `child-frame` drawer without squeezing the WebView width and auto-closing on tab pick); and **Built-in Dual-WebView Split View** (`|` / `s-\`, `egfx-browser-split-toggle` / `egfx-browser-split-view` / `egfx-browser-split-swap`) mounting two native WebViews side-by-side inside a single Emacs window.
- **Zero-Effort Automatic Tab Butler, Spaces (3-in-1) & Unified EGAF Omni-Switcher (`s-k`)**: **4-Column Pinned Dock** (`x` pins with an anchored `pinned-home-url`, protecting against accidental `q` close by snapping drifted tabs home first unless `C-u q`, plus 1-click corner audio badge mute on background tabs); **Adjacent Child Growth & Zero-Typing Auto-Stacking** (`egfx-browser-auto-stack`, growing child tabs immediately next to their parent, returning focus to parent on close, and automatically bundling `>= 2` children from one parent or `>= 3` same-domain tabs into 1-click collapsible colored stacks); **Optional Two-Stage Time Decay** (disabled by default so open tabs never unexpectedly reload; configure `egfx-browser-auto-suspend-minutes` to silently free idle hidden WebView RAM while exempting visible/Split-View, pinned, audio-playing, `need=human`, and 24/7 keep-alive tabs, or `egfx-browser-auto-archive-hours` to fold stale unpinned tabs into the quiet bottom `Earlier` drawer, or press `z` anytime to suspend manually); **3-in-1 Spaces** (`M S` / `M N` / `M E`: `Tab Set + Cookie Profile + Proxy/Remote Route` switched atomically, with optional `egfx-browser-auto-project-space` `project.el` auto-follow); **Hierarchical Bookmark Folder Tree** (`/`-delimited nested folders with 1-click **Stack ⇄ Bookmark Folder** archiving `M G` and folder-open `G` in `*Browser Bookmarks*`); and the **Two-Pane EGAF Omni-Switcher** (`s-k` / `M-x egfx-browser-omni-switcher`) with direct in-card typing + OS IME (zero bottom minibuffer prompt), searching Open Tabs + `Earlier` Drawer + Bookmark Folders/Items + `FTS5` Page Memory alongside a right-hand live WebView snapshot preview and `C-j` to pair side-by-side in Split View.
- **Direct full keymap + EGAF GPU Command Palette (`?` / `s` / `M` / `A` / `G` / `≡`)**: every command works directly from the keyboard (high-frequency single keys plus four semantic direct prefixes: `y` Copy/Clip, `s` Tab Groups, `M` Spaces & Remote, `A` Privacy/Profiles/Network, `G` Export/DevTools/Scripts) with zero `C-c <letter>` collisions; press `?` (or `C-c ;` / click `≡`) to open the centered EGAF GPU **Command Palette** over a subtly dimmed backdrop scrim with a 6-tile live Quick Page Toggles strip, 3-column keycap grid, in-place compact sub-workspace panels, live prefix continuation strip, and `SPC` / `C-s` fuzzy search across all 65+ commands (automatically falling back to `transient` on TTY or `egfx-browser-chrome-engine 'text`). Clicking editable inputs grants OS IME focus automatically, and `C-z` forwards raw single keys to rich web apps (GitHub, Figma, Notion) until `ESC`.
- **One Emacs buffer per page, crash-safe WAL sessions & Distributed Web Runtime Kernel (`egfx-browserd`)**: works seamlessly with `C-x b` and split windows alongside lazy background tabs (`T`, middle-click, `Cmd`/`Ctrl+Click`), closed-tab undo (`u`), duplicate (`c`), pin (`x`), RAM-freeing tab suspension (`z`), continuous 150 ms SQLite WAL checkpointing (surviving `kill -9` with scroll position, per-tab Back/Forward history, and non-sensitive form drafts intact while isolating secondary Emacs test instances into `scratch-<pid>`), instant session switching and zero-reload forking (`M S` / `M f`), Remote Browser Server (`M-x egfx-browser-remote-connect` / `M c` pairing 120 FPS native local WebView rendering with encrypted P2P UDP / auto-healing SSH Smart Split-Tunneling, `<30ms` local-first instant restore, zero-flash `document-start` `HttpOnly` cookie & `localStorage`/`sessionStorage` sync, and offline cache resilience), 24/7 Keep-Alive background page hosting (`M g` single-key toggle with `KEEP-ALIVE` badge, `M P` background pages list), `FTS5` full-text Page Memory (`M /` search & offline snapshots, automatic recall in `o` Omnibar & `H` History, `M =` semantic diff against previous visit), 2-cycle noise-masked 24/7 Page Watchers (`M w` / `M W`), 1-click Quick Action compilation (`M a` record / `M A` run in `<50ms` via `egfx-browser-ctl syscall run`), and dual-channel CLI / `egfx-mesh` orchestration (`bin/egfx-browser-ctl` gated by `egfx-browser-remote-control` with `need=human` attention pills and `--wait-resolved`).
- **Unified Floating Browser Hub, Inspector Cards & Docked Workspaces**: `v` (Tabs), `B` (Bookmarks), `H` (History), and `D` (Downloads) share one centered floating `child-frame` Hub card (`egfx-browser-hub`, `TAB`/`S-TAB` cross-section switching, live orderless CJK/Latin fuzzy search with OS IME, favicons, in-place delete/copy, and `E` / `C-u` promotion to full `tabulated-list-mode` buffers without resizing the WebView); `I` (Page Info), Permissions (`A r`), Site Cookies (`A c`), and UserScripts (`G u`) share centered floating inspector cards (`egfx-browser-panel-style`: `'popup` / `'split` / `'same-window`), while side-by-side work buffers (Console bottom, Edit Input / View Source / Doctor right) follow `egfx-browser-workspace-dock` (`'auto` / `'bottom` / `'right` / `'default`). `o` / `t` open a unified `completing-read` Omnibar ranking open tabs, bookmarks, frecency history, and multi-engine search prefixes (`g`, `ddg`, `gh`, `w`, `mdn`, `b`); Emacs 29.1+ SQLite (`browser.sqlite`, WAL mode + O(1) memory caches) backs bookmarks with Netscape HTML import/export, history, per-tab history jump (`L`), and per-origin zoom/permissions.
- **Privacy, multi-profile, desktop login reuse, cookie export & native content blocking**: ephemeral private tabs (`E`), isolated named profiles (`A N` / `A O` / `A P` with separate cookies and `browser.sqlite`), zero-dependency desktop login cookie & bookmark import (`A I` current-site sync from Chrome/Arc/Edge/Brave/Chromium/Vivaldi/Firefox, `A B` scoped import, `A S` domain list sync, `A F` `cookies.txt` / JSON / Playwright `storageState.json`, `A M` Chromium bookmarks), `0600` cookie & `localStorage` export for AI browsers (`A E` / `egfx-browser-export-cookies` / `egfx-browser-export-cookies-async` / `egfx-browser-ctl cookies --export --format storage-state|json|netscape --out FILE`), native ad & tracker blocking across macOS, Linux, and Windows (`A a` site toggle, `A i` EasyList import), clear browsing data (`A X`), site cookies (`A c`), User-Agent switching (`A u`), and proxy routing (`A p`).
- **Keyboard Link Hints, Caret Browsing, UserScripts, native-first Dark Reader, custom CJK/Latin web fonts & Reader Mode**: prefix-free Link Hints (`f` / `F` / `y f` / `y c` for gutter-free code blocks), keyboard caret browsing & visual text selection (`C` / Vimium `c`, `v`/`C-SPC` mark, `y s`/`y o`/`y m` copy/clip), primary input focus (`i` / `M-i`), smart pagination (`[[` / `]]`), native `document-start`/`document-end` UserScripts & UserStyles (`G u` / `G U`), native-first dark mode with bundled MIT Dark Reader dynamic engine for light-only sites (`d` / `G D`), icon-safe one-key CJK/Latin custom web font plugin (`a` / `G f` with presets including live `emacs-frame` font sync), and Reader Mode (`R` overlay or `C-u R` Emacs buffer).
- **Export, DevTools & Emacs ecosystem integration**: native print (`G p`), PDF export (`G P`), viewport/full-page PNG screenshots (`G s`), DevTools (`<f12>` / `G d`), `*Browser Console*` REPL (`G c`), View Source (`G v`), rule-based `browse-url` routing (`G b`), `bookmark.el` (`C-x r m` / `C-x r b`), Org/Markdown clipping (`y o` / `y m` / `y l`), and **Edit with Emacs** (`e`).
- **Downloads, uploads, auth & error recovery**: built-in download pipeline with collision-safe filenames, persisted history, cancellation, `*Browser Downloads*` (`D`), and direct remote-server downloads (`M D` / `R` carrying live `HttpOnly` cookies), remote-aware `<input type="file">` uploads (`egfx-browser-file-chooser-style` `'auto` browsing local or remote server files), theme-adapted error/crash recovery pages, HTTP Basic/Digest auth (`auth-source`), and non-blocking async JavaScript dialogs.

## Installation

### Option 1: egfx Package Archive (Recommended)

Installs `egfx`, `egaf`, and `egfx-browser` automatically via Emacs's built-in `package.el` (no local C compiler needed when paired with prebuilt native binaries):

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-browser RET
;; M-x egfx-install-native RET
```

### Option 2: From Source

```sh
git clone https://github.com/emacs-gfx/egfx.git
git clone https://github.com/emacs-gfx/egaf.git
git clone https://github.com/emacs-gfx/egfx-browser.git
make -C egfx/native
make -C egaf/native
make -C egfx-browser/native
```

Or clone the full monorepo (`git clone https://github.com/emacs-gfx/emacs-gfx.git`) and run `make native`.

Build prerequisites:
- **macOS**: Xcode Command Line Tools (`WebKit.framework` ships with macOS).
- **Linux**: C11 compiler + runtime `libwebkit2gtk-4.1-0` (or `libwebkit2gtk-4.0-37`); no `-dev` headers required.
- **Windows**: MinGW-w64 `gcc` and Edge WebView2 Runtime (preinstalled on Windows 10/11).

```elisp
(add-to-list 'load-path "/path/to/egfx")
(add-to-list 'load-path "/path/to/egaf")
(add-to-list 'load-path "/path/to/egfx-browser")
(require 'egfx-browser)
```

## Quick Start & Local Storage

```elisp
(require 'egfx-browser)
;; Open or switch to egfx-browser directly (offline start page, no URL prompt):
;; M-x egfx-browser RET  (C-u M-x egfx-browser opens a fresh start-page tab)
(egfx-browser)
;; Or open a specific URL directly:
(egfx-browser-open "https://emacs-gfx.github.io")
;; Open local PDF, HTML (e.g., Org export), images, or files directly:
;; M-x egfx-browser-open-file RET  (or `G o', or pass a file path to `egfx-browser-open')
```

Run `M-x egfx-browser-doctor` to inspect native module, engine, SQLite, and capability readiness.

- Profiles & SQLite history/bookmarks: `~/.emacs.d/egfx-browser/profile/` (`egfx-browser-profile-directory`)
- Downloads: `~/Downloads/` (`egfx-browser-download-directory`, opened with OS default app via `egfx-browser-download-open-action`)
- UserScripts & UserStyles: `~/.emacs.d/egfx-browser/userscripts/` (`egfx-browser-userscripts-directory`)
- Prebuilt native modules: `~/.cache/emacs-gfx/native/`
- Custom external browser paths (portable / Scoop installs for cookie & bookmark import):
  ```elisp
  (setq egfx-browser-import-browser-directories
        '((firefox . "F:/App/Scoop/persist/firefox/profile")))
  ```
- Chrome layout, cross-platform UI scaling, Vimium keymap, custom keybinding overrides, and startup session restore:
  ```elisp
  ;; Global EGAF UI scale (applies to egfx-browser chrome, Omni-Switcher,
  ;; Command Palette, egaf-ncm, egaf-monitor, and all EGAF popups):
  (setopt egaf-scale 'auto                          ; 'auto (OS DPI & font), multiplier (e.g. 1.25), or '(:fixed . 1.2)
          egfx-browser-ui-scale 'inherit               ; 'inherit (default), 'auto, multiplier, or '(:fixed . N)
          egfx-browser-chrome-layout 'topbar           ; 'topbar, 'classic, 'sidebar, or 'minimal
          egfx-browser-show-mode-line t                ; t keeps Emacs mode-line visible (auto-hides in <f11>/HTML5 fullscreen; nil hides on EGAF windows)
          egfx-browser-topbar-height 'auto             ; 'auto (~2.2em), lines int (2), em (2.2), '(dp . 40), '(px . 40)
          egfx-browser-sidebar-width 'auto             ; 'auto (~14.5em), cols int (30), ratio (0.2), '(dp . 260), '(px . 260)
          egfx-browser-tab-max-width 'auto             ; 'auto (~10.5em, Chrome-style shrink-to-fit), nil/'fill, cols int (22), ratio, '(dp . 188)
          egfx-browser-chrome-theme 'auto              ; 'auto (Emacs theme), 'chrome, 'light, or 'dark
          egfx-browser-keymap-style 'vimium            ; 'default or 'vimium (`?' matches)
          egfx-browser-keybindings                     ; override keys on top of either preset
          '(("h"   . egfx-browser-back)
            ("l"   . egfx-browser-forward)
            ("DEL" . egfx-browser-back)
            ("<"   . egfx-browser-scroll-top)
            (">"   . egfx-browser-scroll-bottom)
            ("w"   . egfx-browser-copy-url))
          egfx-browser-restore-session-on-startup 'ask) ; 'ask (top-right popup), 'auto, or nil
  ```
- Per-buffer mode customization via `egfx-browser-mode-hook` (for example, hiding `mode-line` in browser buffers):
  ```elisp
  (add-hook 'egfx-browser-mode-hook
            (lambda () (setq-local mode-line-format nil)))
  ```
- Export cookies (`HttpOnly` included) & `localStorage` for AI browsers (Playwright `storageState.json`, Cookie JSON, Netscape `cookies.txt` saved with `0600` permissions): press `A E` (`M-x egfx-browser-export-cookies`) or call `egfx-browser-export-cookies-async` from Elisp.

## UserScripts & UserStyles

`egfx-browser` includes a built-in UserScript / UserStyle engine (similar in spirit to Tampermonkey / Stylus, injected natively by the WebView engine without browser extensions).

Drop `*.user.js` or `*.user.css` files into `egfx-browser-userscripts-directory` (`~/.emacs.d/egfx-browser/userscripts/`) and run `M-x egfx-browser-userscripts-reload` (`G U`) to hot-reload. Supported metadata headers: `@name`, `@match`, `@include`, `@exclude`, and `@run-at` (`document-start` or `document-end`). Pure DOM JavaScript and CSS scripts work directly; Tampermonkey privileged extension APIs (`GM_xmlhttpRequest`, `GM_getValue`, etc.) are not emulated.

Example (`~/.emacs.d/egfx-browser/userscripts/clean-docs.user.js`):

```javascript
// ==UserScript==
// @name         Hide Cookie Banner
// @match        https://*.example.com/*
// @run-at       document-end
// ==/UserScript==
document.querySelectorAll('.cookie-banner').forEach(el => el.remove());
```

You can also register inline scripts or styles from your Emacs config via `egfx-browser-userscript-add` / `egfx-browser-userstyle-add`, and inspect loaded entries with `M-x egfx-browser-userscripts` (`G u`).

## Documentation (Humans & AI Agents)

- [Complete Manual (English)](docs/manual.md) — capability index, full keybinding tables, multi-profile / session / adblock / Org walkthroughs, configuration, and API guide.
- [完整使用手册（中文）](docs/manual.zh-CN.md) — 面向人类与 AI Agent 的全功能索引、快捷键总表、多 Profile / 会话 / 广告拦截 / 剪藏实战教程。
- [Architecture](docs/architecture.md) — layering, `egfx` native container protocol, and platform backends.
- [中文简介](README.zh-CN.md)

## Contributing

This repository is a read-only projection. Please feel free to open issues here, and submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)** following [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md).

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
