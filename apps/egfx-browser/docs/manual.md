# egfx-browser Complete Manual (Human & AI Agent Guide)

`egfx-browser` is a cross-platform native GUI web browser for GNU Emacs 29.1+ built on `egfx`'s GPU-less native container host (`EGFX_GPU_NONE`: macOS `WKWebView`, Linux `WebKitGTK`, Windows Edge `WebView2`) with zero external Elisp dependencies.

This manual is structured for both **human users** and **AI agents**: start with the capability index below for instant command/key discovery, then dive into detailed workflows and configuration. Chinese guide: [manual.zh-CN.md](manual.zh-CN.md). Architecture: [architecture.md](architecture.md).

---

## 1. Quick Capability Index (Human & Agent Reference)

| Domain | Capabilities | Keys | Public Entry Commands | Key `defcustom` Variables |
| --- | --- | --- | --- | --- |
| Open & Navigate | Direct launch + built-in offline start page, smart Omnibar, URL edit, back/forward, hard reload, stop, pagination | `M-x egfx-browser`, `o`, `O`, `l`, `r`, `L`, `g`, `S`, `[[`, `]]` | `egfx-browser`, `egfx-browser-open`, `egfx-browser-goto`, `egfx-browser-reload` | `egfx-browser-home-url`, `egfx-browser-search-engines` |
| Fluid 3-State Shell & Split View | EGAF 120 FPS GPU chrome (auto-DPI-scaled flush-fit top bar + live hover previews, full-height sidebar with `0px` top bar, narrow-split floating overlay drawer), in-card Omni-Switcher, Dual-WebView Split View | `V`, `s-k`, `v`, `s-b`, `\|`, `s-\`, `s`, `M y`, `s-1..9`, `C-<tab>`, `] t`, `[ t` | `egfx-browser-omni-switcher`, `egfx-browser-sidebar-toggle`, `egfx-browser-split-toggle`, `egfx-browser-chrome-layout-set` | `egaf-scale`, `egfx-browser-ui-scale`, `egfx-browser-chrome-engine`, `egfx-browser-chrome-layout`, `egfx-browser-topbar-height`, `egfx-browser-sidebar-width`, `egfx-browser-tab-max-width`, `egfx-browser-show-chrome`, `egfx-browser-hover-preview` |
| Automatic Butler, Spaces & Stacks | 4-col Pinned Dock (home anchor + `q` guard + 1-click mute), adjacent child growth, zero-typing Auto-Stacking, optional idle RAM suspend & `Earlier` drawer (disabled by default), 3-in-1 Spaces (Tabs + Profile + Route), Stack ⇄ Bookmark Folder | `T`, `c`, `x`, `z`, `u`, `q`, `Q`, `M` (`S/N/E/G/r/v/l/X/f/c/x/F/D/e/g`) | `egfx-browser-space-switch`, `egfx-browser-space-create`, `egfx-browser-space-configure`, `egfx-browser-group-create`, `egfx-browser-group-archive-to-bookmarks`, `egfx-browser-bookmark-open-folder-as-group`, `egfx-browser-earlier-restore` | `egfx-browser-auto-stack`, `egfx-browser-auto-suspend-minutes`, `egfx-browser-auto-archive-hours`, `egfx-browser-auto-project-space`, `egfx-browser-auto-save-session` |
| Broker, Kernel CLI & Human Relay | Rust L0-L4 Web Runtime Kernel (`ps`/`bg`/`fg`, `FTS5` Web Memory, 24/7 Semantic Watchers, WebSyscall compiler), opt-in Remote Control gate, `need=human` relay | `C-c C-c`, `M` (`R/B/P/g/j//=/w/W/a/A`) | `egfx-browser-process-list`, `egfx-browser-process-bg`, `egfx-browser-process-fg`, `egfx-browser-memory-search`, `egfx-browser-memory-diff`, `egfx-browser-watch-add`, `egfx-browser-watch-list`, `egfx-browser-syscall-record`, `egfx-browser-syscall-run`, `egfx-browser-remote-control-toggle`, `egfx-browser-server-status` | `egfx-browser-server-policy`, `egfx-browser-remote-control`, `egfx-browser-memory-auto-index`, `egfx-browser-client-label`, `egfx-browser-status-hook` |
| Focus & Passthrough | Automatic input focus + native OS IME; single-key web-app passthrough | Automatic; `i`/`M-i` input; `C-z` passthrough; `ESC`/`C-g` exit | `egfx-browser-focus-input`, `egfx-browser-toggle-passthrough`, `egfx-browser-focus-emacs` | `egfx-browser-auto-focus` |
| Keyboard Browsing & Find | Prefix-free Link Hints, caret/visual text selection, scrolling, per-origin zoom, counted in-page find | `f`, `F`, `y f`, `y c`, `C`, `j/k/SPC`, `+/-`/`0`, `/`, `N`/`P` | `egfx-browser-hint-follow`, `egfx-browser-hint-copy-code`, `egfx-browser-caret-mode`, `egfx-browser-find`, `egfx-browser-zoom-in` | `egfx-browser-hint-chars`, `egfx-browser-hints-on-scroll`, `egfx-browser-zoom-step` |
| Library & Downloads | Built-in SQLite store, Netscape HTML bookmarks, download manager | `b`, `B`, `H`, `D` | `egfx-browser-bookmark-toggle`, `egfx-browser-bookmarks`, `egfx-browser-history`, `egfx-browser-downloads` | `egfx-browser-profile-directory`, `egfx-browser-download-directory` |
| Passwords & E2EE Account Sync | AEAD-encrypted password vault + `auth-source`/`pass` autofill, TOTP 2FA, 2-step login capture, password generator, CSV import, zero-server 256-bit `Sync Key` multi-device sync (`folder`/`git`/`webdav`/`s3`/`mesh`) & `Send Tab to Device` | `C-c C-p`, `A` (`f/g/w/V/Y/y/J`), `M T` | `egfx-browser-password-fill`, `egfx-browser-password-save`, `egfx-browser-password-generate`, `egfx-browser-passwords`, `egfx-browser-import-passwords-csv`, `egfx-browser-sync-setup`, `egfx-browser-sync-join`, `egfx-browser-sync-now`, `egfx-browser-sync-status`, `egfx-browser-send-tab-to-device` | `egfx-browser-password-sources`, `egfx-browser-password-offer-save`, `egfx-browser-password-clipboard-clear-seconds`, `egfx-browser-sync-auto-interval`, `egfx-browser-sync-cookie-domains` |
| Privacy, Profiles & Login Reuse | Incognito tabs, isolated multi-profiles, per-site data clear / forget site, HttpOnly cookie inspector & export, desktop cookie & bookmark import, native adblock, UA/proxy | `E`, `A` (`c/x/D/a/r/R/X/P/O/N/L/K/E/I/B/S/F/M/t/i/s/u/p`) | `egfx-browser-open-private`, `egfx-browser-clear-site-data`, `egfx-browser-forget-site`, `egfx-browser-clear-data`, `egfx-browser-site-cookies`, `egfx-browser-export-cookies`, `egfx-browser-open-in-profile`, `egfx-browser-profile-switch`, `egfx-browser-import-site-cookies` | `egfx-browser-profiles-root`, `egfx-browser-active-profile`, `egfx-browser-cookie-import-browser`, `egfx-browser-cookie-import-profile`, `egfx-browser-cookie-sync-domains`, `egfx-browser-adblock-enabled`, `egfx-browser-proxy` |
| Page Enhancement | Adaptive color scheme, Reader Mode, native UserScripts & UserStyles | `d`, `R`, `m`, `G u`, `G U` | `egfx-browser-color-scheme-toggle`, `egfx-browser-reader-mode`, `egfx-browser-userscripts-reload` | `egfx-browser-color-scheme`, `egfx-browser-dark-reader`, `egfx-browser-userscripts-directory`, `egfx-browser-userscripts`, `egfx-browser-userstyles` |
| Export & DevTools | Native print, paginated/single-page PDF export, viewport/full PNG, DevTools, Console REPL, Source | `G` (`p/P/s/h/v/c/d/i`), `I`, `<f12>` | `egfx-browser-export-pdf`, `egfx-browser-screenshot`, `egfx-browser-console`, `egfx-browser-view-source`, `egfx-browser-page-info` | `egfx-browser-pdf-paginated`, `egfx-browser-console-max-entries` |
| Emacs Ecosystem | `browse-url` routing, `bookmark.el`, Org/Markdown clipping, Edit with Emacs | `e`, `y o`, `y m`, `y l`, `G b`, `C-x r m`/`b` | `egfx-browser-edit-field`, `egfx-browser-clip-org`, `egfx-browser-clip-markdown`, `egfx-browser-browse-url-install` | `egfx-browser-browse-url-rules`, `egfx-browser-clip-org-file`, `egfx-browser-edit-default-mode` |
| Interactive Command Palette | Floating EGAF GPU Command Palette (live quick toggles, 3-col keycaps, sub-panels, `SPC` search, dimmed scrim; `transient` fallback on TTY) | `?`, `C-c ;`, `s`, `M`, `A`, `G`, click `≡` | `egfx-browser-menu`, `egfx-browser-group-menu`, `egfx-browser-session-menu`, `egfx-browser-privacy-menu`, `egfx-browser-tools-menu` | `egfx-browser-chrome-engine` |
| Diagnostics | Inspect WebView engine, capabilities, SQLite, and native module health | `M-x egfx-browser-doctor` | `egfx-browser-doctor`, `egfx-browser-available-p`, `egfx-browser-state` | — |

---

## 2. Core UX Model

### 2.1 Direct Keybindings + 1:1 Mirror `?` Floating Cheatsheet

- **Every command works directly from the keyboard** without opening a menu first.
- High-frequency actions use clean single keys (`o`, `l`, `r`, `t`, `b`, `d`, `R`, `m`, `f`, `e`, `v`, `x`, `z`, `q`, `I`, `<f12>`), and grouped actions use **four semantic direct prefixes**:
  - `y`: Copy & Clip (`y y`, `y f`, `y c`, `y s`, `y o`, `y m`, `y l`)
  - `M`: Tab UI Style & Named Sessions (`M y` switch style, `M b` sidebar, `M p` popover, `M s`/`r`/`l`/`d` sessions)
  - `A`: Privacy, Adblock, Profiles, Network & Permissions (`A a`, `A P`, `A O`, `A N`, `A X`, `A u`, `A p`, ...)
  - `G`: Export, DevTools, Console, UserScripts & `browse-url` (`G p`, `G P`, `G s`, `G h`, `G v`, `G c`, `G d`, `G u`, `G U`, `G b`)
- Pressing **`?`** (or `C-c ;` in input/passthrough mode, or clicking `≡` in the toolbar) opens the centered EGAF GPU **Command Palette** (`egfx-browser-menu`) over a subtly dimmed backdrop scrim with a live Quick Page Toggles strip, 3-column keycap grid, in-place sub-panels (`s`/`M`/`A`/`G`), and `SPC` / `C-s` fuzzy search across all 65+ commands (automatically falling back to `transient` on TTY or `egfx-browser-chrome-engine 'text`).

### 2.2 EGAF 120 FPS Fluid 3-State Shell, Automatic Butler & Split View

On GUI frames, `egfx-browser` renders its tab and navigation chrome on a persistent 120 FPS `egaf` GPU surface (`egfx-browser-chrome-engine` = `'egaf`, removing character `header-line-format` completely while falling back automatically to `'text` on TTY):

- **Three adaptive viewport states**:
  1. **40 px Fluid Single-Row Top Bar (`topbar`, default)**: horizontally scrollable flat architectural tabs with your live Emacs frame font stack, real `16x16` cached site favicons, Pinned Dock tiles with 1-click audio mute badges, colored Auto-Stack chips (`● GitHub · 3`), drag-to-reorder, middle-click close, right-click OS context menu, full status/override badges (`INPUT`/`PASS`/`KEEP-ALIVE`/`125%`/find/download/progress bar), Split-View & Omni-Switcher buttons, and **Live WebView Hover Thumbnail Preview Cards** (`egfx-browser-hover-preview`) showing cached viewport PNG snapshots without switching tabs.
  2. **260 px Full-Height Sidebar with 0 px Top Bar (`sidebar`, `s-b` on windows `>= 900 px`)**: embeds Back/Forward/Reload, Split View, Bookmark star, Menu, and the clickable Address / Omni-Switcher bar directly into the top of the sidebar, eliminating the top bar completely (`y = 0`) and returning 100% vertical height to the web page.
  3. **Narrow Split Floating Overlay Drawer (`drawer`, `s-b` on windows `< 900 px`)**: when browsing inside a narrow Emacs code + browser split window (`egfx-browser-narrow-drawer-threshold`), toggling the sidebar slides out a floating EGAF `child-frame` drawer over the left edge (punching an `egfx` occlusion hole without shrinking the WebView width by 1 pixel) and auto-closes on tab selection.
- **Zero-Effort Automatic Butler**:
  - **4-Column Pinned Dock (`x`)**: anchors each pinned tile's `pinned-home-url`; pressing `q` on a drifted pinned tab snaps it back to its home URL instead of closing (`egfx-browser-pinned-reset`), while `C-u q` closes it explicitly. Background audio tabs expose a 1-click mute badge (`egfx-browser-toggle-mute-buffer`).
  - **Adjacent Child Growth & Zero-Typing Auto-Stacking (`egfx-browser-auto-stack`)**: child links grow immediately right of their parent tab and return focus to the parent when closed; `>= 2` children from one parent or `>= 3` unpinned tabs sharing a domain auto-bundle into a colored 1-click collapsible stack. Setting `egfx-browser-auto-stack` to `nil` immediately dissolves automatic stacks while preserving manually created or customized tab groups.
  - **Optional Two-Stage Time Decay** (both disabled by default so tabs stay alive without forced reloads): set `egfx-browser-auto-suspend-minutes` to silently release idle hidden WebView RAM (`0 MB`, exempting visible/Split-View, pinned, audio-playing, `need=human`, and 24/7 worker tabs), or set `egfx-browser-auto-archive-hours` to fold stale unpinned tabs into the collapsible `Earlier` drawer at the bottom of the sidebar.
- **3-in-1 Spaces, Hierarchical Bookmarks, Omni-Switcher & Split View**:
  - **Spaces (`M S` switch, `M N` create, `M E` configure)**: each Space atomically binds **Tab Set + Cookie/Auth Profile + Proxy/Remote Route** (plus optional `egfx-browser-auto-project-space` `project.el` auto-follow).
  - **Stack ⇄ Hierarchical Bookmark Folder (`M G`, `B` → `M` / `G`)**: bookmarks support slash-delimited nested folder trees (`"Research/2026/Rust"`); click `归档` (`M G`) on any tab stack to archive it into a bookmark folder and free its tabs, or press `G` in `*Browser Bookmarks*` (or `RET` on a folder in Omni-Switcher) to reopen an entire folder as a live colored stack.
  - **Unified Two-Pane EGAF Omni-Switcher (`s-k` / `v`)**: searches Open Tabs, `Earlier` drawer, Hierarchical Bookmark Folders/Items, and `FTS5` Full-Text Page Memory with direct in-card typing + native OS IME (zero bottom minibuffer prompt), right-hand live WebView thumbnail preview, and `C-j` to pair side-by-side in Split View.
  - **Built-in Dual-WebView Split View (`|` / `s-\`)**: mounts two native WebViews side-by-side inside one Emacs browser window (`egfx-browser-split-toggle`, `egfx-browser-split-view`, `egfx-browser-split-swap`, `egfx-browser-split-close`).

### 2.3 Seamless Focus & Passthrough (`C-z`)

- **Default browsing (`egfx-browser-auto-focus`)**: Browser shortcuts, standard Emacs movement (`C-n/p/v`/`M-v`/`M-</>`), macOS browser chords (`s-l`, `s-r`, `s-t`, `s-w`, `s-1..9`), macOS two-finger trackpad back/forward swipe, link hovering, and drag-selecting text (`M-w` / `s-c` to copy) all work immediately. Major mode binds zero user-reserved `C-c <letter>` keys.
- **Automatic input focus (`INPUT`)**: Clicking any editable element (`<input>`, `<textarea>`, `[contenteditable]`, `<iframe>`) or pressing `i` / `M-i` / `f` hands OS focus and native IME to the WebView. Clicking outside, navigating, or pressing `ESC` / `C-g` returns focus to Emacs. Unsolicited page-load `<input autofocus>` never hijacks focus.
- **Explicit passthrough (`PASS`)**: For web apps with single-letter shortcuts (GitHub `?`/`.`/`t`, Figma, Notion, web games), press `C-z` (`egfx-browser-toggle-passthrough`) to send all single keys to the page; press `ESC`, `C-g`, or click `PASS` to return.

---

## 3. Complete Keybinding Reference (`egfx-browser-mode`)

### 3.0 Keymap Styles & User Customization

`egfx-browser` ships two built-in keymap presets via `egfx-browser-keymap-style` (`'default` Emacs-first or `'vimium` official Vimium preset), and layers `egfx-browser-mode-map` dynamically on top of the active preset so every customization method works cleanly across both presets and survives live style switches:

- **Declarative overrides (`egfx-browser-keybindings`)**: Set an alist of `(KEY . COMMAND)` pairs (or `(KEY . nil)` to unbind a preset key). Bare `<escape>` (`ESC`) is reserved for native focus release and cannot be overridden.
  ```elisp
  (setq egfx-browser-keymap-style 'vimium
        egfx-browser-keybindings
        '(("h"   . egfx-browser-back)
          ("l"   . egfx-browser-forward)
          ("DEL" . egfx-browser-back)
          ("<"   . egfx-browser-scroll-top)
          (">"   . egfx-browser-scroll-bottom)
          ("w"   . egfx-browser-copy-url)))
  ```
- **Standard Emacs keymap APIs**: Direct `keymap-set` / `define-key` / `use-package :bind` changes on `egfx-browser-mode-map` take precedence over both presets (`egfx-browser-default-mode-map` and `egfx-browser-vimium-mode-map`) and remain intact when switching `egfx-browser-keymap-style`.
- **Dynamic `?` cheatsheet**: `egfx-browser-menu` (`?`) dynamically mirrors active user overrides and resolves prefix conflicts automatically.

### 3.1 Navigation & Pagination

| Key | Command | Description |
| --- | --- | --- |
| `o` | `egfx-browser-goto` | Navigate current tab via Omnibar (open tabs, bookmarks, history, search) |
| `O`, `s-l` | `egfx-browser-edit-url` | Edit current URL in minibuffer |
| `l`, `M-<left>`, `s-[` | `egfx-browser-back` | Go back (same WebView stack as `←` button and macOS trackpad swipe) |
| `r`, `M-<right>`, `s-]` | `egfx-browser-forward` | Go forward (same WebView stack as `→` button and macOS trackpad swipe) |
| `L` | `egfx-browser-tab-history` | Jump to any entry in the current tab's history |
| `g`, `s-r` | `egfx-browser-reload` | Reload page, wake suspended tab, or retry failed load |
| `C-u g`, `s-R` | `egfx-browser-reload` | Hard reload bypassing HTTP cache (also Shift-click `↻`) |
| `S` | `egfx-browser-stop` | Stop loading |
| `[[` / `]]` | `egfx-browser-prev-page` / `next-page` | Follow previous / next pagination link |

### 3.2 Tabs & Lifecycle

| Key | Command | Description |
| --- | --- | --- |
| `t`, `s-t` | `egfx-browser-open` | Open new browser tab via Omnibar (or switch if open tab selected) |
| `T` | `egfx-browser-open-background` | Open lazy background tab (mounts WebView on first display) |
| `E` | `egfx-browser-open-private` | Open ephemeral private (incognito) tab |
| `] t`, `C-<tab>`, `s-}` | `egfx-browser-tab-next` | Switch to next browser tab in tab-bar order |
| `[ t`, `C-S-<tab>`, `s-{` | `egfx-browser-tab-previous` | Switch to previous browser tab in tab-bar order |
| `s-1` .. `s-9` | `egfx-browser-tab-select` | Jump directly to tab 1..9 (`s-9` jumps to last tab when >9) |
| `s-k` | `egfx-browser-omni-switcher` | Open unified two-pane EGAF Omni-Switcher (`C-j` opens in Split View) |
| `v` | `egfx-browser-tabs` | Open EGAF Omni-Switcher (or toggle sidebar when `sidebar` style active) |
| `s-b` | `egfx-browser-sidebar-toggle` | Toggle 260px EGAF full-height sidebar (wide) or floating drawer (`<900px`) |
| `\|`, `s-\` | `egfx-browser-split-toggle` | Toggle built-in Dual-WebView Split View side-by-side |
| `M y` | `egfx-browser-chrome-layout-set` | Switch chrome layout live (`topbar` / `classic` / `sidebar` / `minimal`) |
| `M p` | `egfx-browser-tabs-popover` | Open floating `child-frame` tab popover directly |
| `V` | `egfx-browser-switch-tab` | Switch open browser tab via `completing-read` |
| `u`, `s-T` | `egfx-browser-undo-close` | Reopen most recently closed tab (with scroll and zoom) |
| `c` | `egfx-browser-duplicate` | Duplicate current tab |
| `x` | `egfx-browser-toggle-pin` | Pin / unpin tab (anchors left; protected from close-all & auto-suspend) |
| `z` | `egfx-browser-suspend` | Suspend tab (destroy WebView to free RAM; wakes on revisit or `g`) |
| `q`, `s-w` | `egfx-browser-close` | Close current tab and switch to adjacent browser tab |
| `Q` | `egfx-browser-close-all` | Close all unpinned tabs (`C-u Q` includes pinned tabs) |

### 3.3 Scrolling, Zoom, Find & Page View

| Key | Command | Description |
| --- | --- | --- |
| `j`/`k`, `n`/`p`, `C-n`/`C-p`, `<down>`/`<up>` | `egfx-browser-scroll-down` / `up` | Scroll page or active SPA inner container vertically |
| `C-b`/`C-f`, `<left>`/`<right>` | `egfx-browser-scroll-left` / `right` | Scroll horizontally (Vimium `z H` / `z L` jump to left / right edge) |
| `SPC`/`C-v`/`<next>`, `DEL`/`S-SPC`/`M-v`/`<prior>` | `egfx-browser-scroll-page-down` / `up` | Scroll one viewport page |
| `<`/`M-<`, `>`/`M->` | `egfx-browser-scroll-top` / `bottom` | Jump to top / bottom |
| `f` / `F` | `egfx-browser-hint-follow` / `follow-background` | Prefix-free Link Hints (click/focus or open in background) |
| `i`, `M-i` | `egfx-browser-focus-input` | Focus primary visible text input (`INPUT` mode) |
| `C-z` | `egfx-browser-toggle-passthrough` | Toggle raw single-key passthrough (`ESC`/`C-g` exits; `C-u C-z` persists auto-PASS for site) |
| `d` | `egfx-browser-color-scheme-toggle` | Toggle site color scheme (`C-u d` cycles global `auto`/`dark`/`light`) |
| `R` | `egfx-browser-reader-mode` | Toggle in-place Reader Mode (`C-u R` opens in native Emacs buffer) |
| `m` | `egfx-browser-toggle-mute` | Toggle audio mute for current tab |
| `+`/`=`/`s-=`, `-`/`s--`, `0`/`s-0` | `zoom-in` / `out` / `reset` | Adjust or reset zoom (persisted per origin) |
| `/`, `C-s`, `s-f` / `C-r` | `egfx-browser-find` / `find-backward` | Counted in-page search forward / backward |
| `N` / `P` | `egfx-browser-find-next` / `previous` | Next / previous find match |
| `C-g` | `egfx-browser-quit-or-clear-find` | Clear active search or web focus, else `keyboard-quit` |

### 3.4 Library, Copy & Emacs Integration

| Key | Command | Description |
| --- | --- | --- |
| `b` | `egfx-browser-bookmark-toggle` | Toggle bookmark (`C-u b` edits metadata; remote Mesh files bookmark canonical `mesh://<host>/<path>`) |
| `B` | `egfx-browser-bookmarks` | Open `*Browser Bookmarks*` manager |
| `H` | `egfx-browser-history` | Open `*Browser History*` manager |
| `D` | `egfx-browser-downloads` | Open `*Browser Downloads*` manager |
| `e`, `C-c '`, `C-c C-e` | `egfx-browser-edit-field` | Edit active/primary web textarea or input in an Emacs buffer |
| `w`, `y y` | `egfx-browser-copy-url` | Copy current URL to kill ring |
| `M-w`, `s-c`, `y s` | `egfx-browser-copy-selection` | Copy page text selection to kill ring |
| `y f` | `egfx-browser-hint-yank` | Copy hinted link URL to kill ring |
| `y c` / `y T` / `y p` | `hint-copy-code` / `table` / `element` | Copy hinted code block, HTML `<table>` (Markdown/Org), or paragraph/blockquote |
| `y M` / `y O` | `copy-markdown-link` / `copy-org-link` | Copy `[TITLE](URL)` or `[[URL][TITLE]]` directly to kill ring |
| `y a` | `egfx-browser-selection-act` | Run extensible Emacs action (`egfx-browser-selection-actions`) on page selection |
| `C` (Vimium `c`) | `egfx-browser-caret-mode` | Keyboard caret browsing & visual text selection (`v`/`C-SPC` mark, `y s`/`y a`/`y o`/`y m` copy/act/clip, `ESC`/`C-g` exit) |
| `y o`, `C-c C-o` | `egfx-browser-clip-org` | Clip selection or full article (`C-u`) as Org |
| `y m` | `egfx-browser-clip-markdown` | Clip selection or full article (`C-u`) as Markdown |
| `y l`, `C-c C-l` | `egfx-browser-org-store-link` | Store Org link `[[URL][TITLE]]` |
| `&` | `egfx-browser-open-external` | Open current URL in external system browser |

### 3.5 Direct Semantic Prefix Menus (`M`, `A`, `G`)

| Keys | Command | Description |
| --- | --- | --- |
| `M +` / `M /` / `M =` | `memory-index-page` / `memory-search` / `memory-diff` | Index current page immediately, search full-text Page Memory, or diff against previous visit |
| `M S` / `M r` / `M v` / `M l` / `M X` | `session-switch` / `restore` / `save` / `list` / `delete` | Switch isolated workspaces (delegating `remote:*` to `remote-connect`), or restore/save/list/delete local tab sessions without mixing workspaces |
| `A c` / `A x` / `A D` | `site-cookies` / `clear-site-data` / `forget-site` | Inspect site cookies (incl. `HttpOnly`) & storage / clear this site data / forget site (data + history + overrides) |
| `A X` | `clear-data` | Clear browsing data across the active profile by scope & time |
| `A a` / `A t` / `A i` / `A s` | `adblock-toggle-site` / `toggle` / `import-file` / `status` | Pause site adblock / toggle global / import EasyList / status |
| `A P` / `A O` / `A N` / `A L` / `A K` | `profile-switch` / `open-in-profile` / `create` / `list` / `delete` | Switch active profile / open tab in profile / create / list / delete |
| `A E` | `egfx-browser-export-cookies` | Export native cookies (incl. `HttpOnly`) & `localStorage` as Playwright `storageState.json`, Cookie JSON, or Netscape `cookies.txt` (`0600`) |
| `A I` / `A B` / `A S` / `A F` / `A M` | `import-site-cookies` / `import-browser-cookies` / `sync-domain-cookies` / `import-cookies-file` / `import-browser-bookmarks` | Reuse desktop logins (current site / browser scope / domain list / file) or import Chromium bookmarks |
| `A u` / `A U` / `A p` / `A r` / `A R` | `set-user-agent` / `set-site-user-agent` / `set-proxy` / `permissions` / `reset-permissions` | Set tab/global (`C-u`) or per-site User-Agent (`egfx-browser-site-rules`) / proxy / site permissions |
| `G p` / `G P` / `G s` / `G h` / `G v` | `print` / `export-pdf` / `screenshot` / `save-page` / `view-source` | Print / paginated PDF (`C-u` continuous 1-page) / PNG screenshot (`C-u` full) / save HTML / view source |
| `G c` / `G d` / `G i` | `console` / `devtools` / `page-info` | Console REPL / native DevTools (`<f12>`, `C-u` detach/dock) / page security info (`I`) |
| `G u` / `G U` / `G b` | `userscripts` / `userscripts-reload` / `browse-url-install` | List or reload UserScripts / install `browse-url` (`C-u` uninstall) |
| `,` (`G S`) / `G x` | `settings` / `reset-site` | Inspect 3-tier global preferences & all site overrides / reset all overrides on current site |
| `?`, `C-c ;` / `h` | `egfx-browser-menu` / `describe-mode` | 1:1 mirror floating cheatsheet / Emacs mode help |

---

## 4. Feature Walkthroughs

### 4.1 Multi-Profile Isolation & Private Tabs (`A`, `E`)

Each named profile gets completely separate OS WebView cookies/cache/storage and its own `browser.sqlite` database (bookmarks, history, zoom, site overrides, permissions, downloads, adblock allowlist). `"default"` maps to `egfx-browser-profile-directory`; additional profiles live under `egfx-browser-profiles-root/<name>/`. Saved Tab Sessions (URL layouts) are stored globally in the default profile database while recording each tab's profile name, so switching `egfx-browser-active-profile` never hides saved tab sessions.

- **Create a profile**: `A N` (`M-x egfx-browser-profile-create`) → enter e.g. `work`.
- **Open one isolated tab in `work`**: `A O` (`M-x egfx-browser-open-in-profile`) → choose `work` + URL. Both the tab bar and address bar display `[work]`.
- **Switch default profile for new tabs**: `A P` (`M-x egfx-browser-profile-switch`) → choose `work` (or back to `default`).
- **List / Delete**: `A L` lists profiles; close tabs using a profile first, then `A K` deletes both the profile directory and its OS WebView data store (`"default"` cannot be deleted).
- **Ephemeral Private (Incognito) tab**: press `E` (`egfx-browser-open-private`) for a `PRIV` tab backed by non-persistent OS storage that writes nothing to SQLite or the closed-tab stack.

- **Customizing keybindings (`egfx-browser-keymap-style`, `egfx-browser-keybindings`, `egfx-browser-mode-map`)**: Choose `'default` or `'vimium` via `egfx-browser-keymap-style`, then override or unbind individual keys via `egfx-browser-keybindings` (alist of `(KEY . COMMAND)`, with `nil` to unbind) or directly via `keymap-set` / `use-package :bind (:map egfx-browser-mode-map ...)`. `egfx-browser-mode-map` remains the active local keymap across both presets, `*Browser Tabs*` inherits overrides automatically, bare `ESC` stays reserved for native focus release, and the `?` cheatsheet reflects custom bindings live.

### 4.1.1 Reusing Desktop Browser Logins, Exporting Cookies & Bookmarks (`A E`, `A I`, `A B`, `A S`, `A F`, `A M`)

Each `egfx-browser` profile uses its own native WebView data store (`WKWebsiteDataStore` on macOS, `WebKitWebsiteDataManager` on Linux, `WebView2` profile on Windows) so it never collides with Chrome's database locks, while still letting you import existing logins on demand with zero third-party dependencies:

- **One-key current-site sync (`A I` / `M-x egfx-browser-import-site-cookies`)**: While viewing a site (e.g. `bilibili.com` or `github.com`), press `A I` to decrypt and inject matching cookies (including `HttpOnly`, `Secure`, and `SameSite`) from your desktop browser (`egfx-browser-cookie-import-browser`, defaulting to `'auto` -> Chrome first, and `egfx-browser-cookie-import-profile`, defaulting to `"Default"`) into the active profile's native cookie store, then automatically reload once persisted. Prefix with `C-u` to pick another browser/profile/domain.
- **Scoped desktop browser import (`A B` / `M-x egfx-browser-import-browser-cookies`)**: Choose browser (`chrome`, `arc`, `edge`, `brave`, `chromium`, `vivaldi`, `chrome-canary`, `firefox`), source profile, and scope (`current-site`, custom comma-separated domains, configured `egfx-browser-cookie-sync-domains`, or `all`).
- **Configured domain batch sync (`A S` / `M-x egfx-browser-sync-domain-cookies`)**: Set `(setq egfx-browser-cookie-sync-domains '("github.com" "bilibili.com" "emacs-china.org"))` and sync them all in one command.
- **Universal file import (`A F` / `M-x egfx-browser-import-cookies-file`)**: Auto-detects Netscape `cookies.txt` (`#HttpOnly_` supported), cookie JSON arrays (EditThisCookie / Cookie-Editor / CDP), and Playwright `storageState.json` (injecting both cookies and per-origin `localStorage` entries without touching macOS Keychain).
- **Export cookies & `storageState.json` for AI browsers (`A E`, `A c` → `e`, `M-x egfx-browser-export-cookies`, `egfx-browser-export-cookies-async`)**: Exports native cookies (including `HttpOnly`, `Secure`, and `SameSite`) for the current site's root domain, specified domains, or the entire active profile (with confirmation) into owner-only `0600` files in Playwright `storageState.json` (including the current page's `localStorage`), Cookie JSON array (CDP / Puppeteer), or Netscape `cookies.txt` (`#HttpOnly_`). Refuses private (`PRIV`) tabs and never logs cookie values. From shell or external AI tools (with `M R` remote control enabled), run `egfx-browser-ctl cookies --export --format storage-state [--domain example.com|all] --out state.json`.
- **Desktop Chromium bookmarks (`A M` / `M-x egfx-browser-import-browser-bookmarks`)**: Imports plain-JSON bookmarks from Chrome/Arc/Edge/Brave/Chromium/Vivaldi with folder tags and zero Keychain prompt.
- **Security & scope notes**: On macOS, decrypting Chromium cookies prompts native macOS Keychain once for `<Browser> Safe Storage`; keys stay only in session memory and cookie values are never logged. Imports are one-way snapshots persisted inside `egfx-browser`'s profile store and are refused inside private (`PRIV`) tabs. Sites relying purely on device-bound credentials may still require one sign-in inside `egfx-browser`.

### 4.1.2 Exporting Cookies & Auth State for AI Browsers (`A E`)

To hand off authenticated sessions logged into `egfx-browser` to Playwright, Puppeteer/CDP, AI browser agents, or CLI tools (`curl`, `yt-dlp`), press **`A E`** (`M-x egfx-browser-export-cookies`, or press `e` inside the `A c` Site Cookies card):

- **Three standard output formats**:
  1. **`storage-state` (default, Playwright `storageState.json`)**: Native cookies (including `HttpOnly`, `Secure`, `SameSite`, with session `expires: -1` and `SameSite=None` guarded for non-secure cookies) plus the active page's `localStorage` in `origins`, ready for `browser.newContext({ storageState: "state.json" })` or Playwright MCP `--storage-state`.
  2. **`json`**: Standard Cookie JSON array compatible with CDP `Network.setCookies` and Puppeteer `page.setCookie`.
  3. **`netscape`**: Standard Netscape `cookies.txt` with `#HttpOnly_` prefixes for `curl -b` and `yt-dlp --cookies`.
- **Scoped & safe by default**: Choose `current-site` (default, current registrable root domain), `domains` (comma-separated domain filter), or `all` (entire active profile, requires explicit `y-or-n-p` confirmation interactively). Ephemeral private (`PRIV`) tabs are refused, exported files are written with owner-only `0600` permissions, and cookie values are never logged.
- **Programmatic Elisp API**: Call `(egfx-browser-export-cookies FILE FORMAT SCOPE DOMAINS CALLBACK)` to write directly, or `(egfx-browser-export-cookies-async CALLBACK DOMAINS INCLUDE-STORAGE BUFFER)` to consume structured cookie + `localStorage` data asynchronously in Elisp.
- **Native module requirement**: Cookie export uses the native `export-cookies` provider call (`WKHTTPCookieStore` on macOS, `WebKitCookieManager` on Linux, `ICoreWebView2CookieManager` on Windows). Run `M-x egfx-install-native` (or `C-u M-x egfx-install-native` to refresh cached binaries) if `egfx-browser-doctor` does not list `export-cookies`.

### 4.2 Tab Sessions (`M`) & RAM Hibernation (`z`)

Tab Sessions record open tab URLs, pinned state, and per-tab profile names globally (independent of login cookies/auth sessions, which live inside each Profile's OS WebView store).

- When `egfx-browser-auto-save-session` is non-nil (default), exiting Emacs saves open non-private tabs to `"default"`. Press `M r` (restores immediately without prompting when only one saved session exists) or click Restore on the built-in start page to restore lazily (only the active tab mounts immediately).
- Save topic-specific tab groups with `M v` (e.g. `"work"`, `"reading"`), inspect with `M l`, remove with `M X`. All saved sessions stay visible regardless of the active profile.
- Press `z` to release a tab's WebView process immediately (revisit or press `g` to wake), or set `egfx-browser-auto-suspend-minutes` to automatically suspend idle hidden tabs.

### 4.3 Site Data Inspection, Per-Site & Profile Cleanup, Adblock & Network (`A`, `I`)

The privacy menu (`A`) and Page Info card (`I`) distinguish **This Site** actions from **Active Profile** actions:

- **Inspect Site Cookies & Storage (`A c` or `I` → `c`)**: Queries the native OS cookie store (exposing `HttpOnly`, `Secure`, and `Session` cookies) alongside `localStorage` and `sessionStorage` counts, with one-key actions for `Clear Site Data` (`c`), `Forget Site` (`F`), and `Clear Profile Data` (`X`).
- **Clear This Site Data (`A x` / `M-x egfx-browser-clear-site-data`)**: Removes cookies (including `HttpOnly`), HTTP cache, and Web Storage (`localStorage`, IndexedDB, Service Workers) for the target site/root domain only, keeping browsing history and browser overrides untouched.
- **Forget This Site (`A D`, `I` → `X`, or `F` in `*Browser History*` / `M-x egfx-browser-forget-site`)**: Complete domain erasure in the active profile: clears native website data, all history entries under the domain and its subdomains (strict host boundary), and all persisted site overrides (zoom, dark mode, custom font, permissions, adblock allowlist).
- **Clear Active Profile Data (`A X` / `M-x egfx-browser-clear-data`)**: Clears selected scopes (`cookies+cache+storage`, `cache`, `cookies`, `history`, `storage`, `downloads`, `permissions`, `zoom`, `site-prefs`, or `all`, which also clears the profile's adblock allowlist) across `hour`, `day`, `week`, or `all time` in both SQLite and native WebView storage for the active profile.
- **Adblock**: Enabled by default (`egfx-browser-adblock-enabled`), compiling to native WebKit bytecode on macOS/Linux and targeted per-domain `WebResourceRequested` filters on Windows. Press `A a` to pause/resume on the current domain, `A t` globally, `A i` to import an EasyList or hosts `.txt` file.
- **User-Agent (`A u`, `C-u` global)**: Pick from `egfx-browser-user-agent-presets` or enter a custom string; switching UA automatically invalidates stale HTTP cache while preserving cookies and logins.
- **Proxy (`A p`)**: Configure `"direct"`, `http://host:port`, `https://host:port`, or `socks5://host:port` for new views.

### 4.4 Three-Tier Settings, UserScripts, Adaptive Dark Mode & Reader Mode

- **Three-Tier Settings Model (`,`, `I`, `G x`)**:
  - **Tier 1 (Global Preferences)**: Interactive global changes (`C-u d`, `G D`, `C-u a`, `G f`, `M y`, `A t`, `A P`, `C-u A u`, `A p`) automatically persist in the default profile store when `egfx-browser-persist-settings` is non-nil (default `t`). Startup restoration uses 3-way baseline comparison so edits in `init.el` always take precedence over stale persisted choices. Press `,` (`egfx-browser-settings`) to inspect all global preferences (`[saved]` / `[init.el]` / `[default]`) and every persisted site override in one card, or run `M-x egfx-browser-settings-reset` to revert saved globals back to `init.el` defaults.
  - **Tier 2 (Per-Origin Site Overrides)**: Per-site dark mode (`d`), custom font (`a`), zoom (`+`/`-`/`0`), adblock allowlist (`A a`), and permissions persist per origin inside the active profile's `browser.sqlite` and immediately synchronize across all open tabs on the same origin. Menu badges (`[dark/dr, site]` vs `[dark/dr, auto]`) and Page Info (`I`) distinguish site overrides from inherited global policies; press `G x` (`egfx-browser-reset-site`) to clear all overrides for the current site.
  - **Tier 3 (Ephemeral Tab State)**: Audio mute (`m`), Reader Mode (`R`), passthrough (`C-z`), per-tab header bar (`M h`), per-tab User-Agent (`A u`), and all overrides inside private (`E`) tabs live only in the current buffer.
- Drop `*.user.js` or `*.user.css` files with `@name`, `@match`, `@exclude`, and `@run-at` (`document-start` / `document-end`) headers inside `egfx-browser-userscripts-directory`, or configure `egfx-browser-userscripts` / `egfx-browser-userstyles`. Inspect via `G u` and reload after editing via `G U`.
- **Adaptive Color Scheme & Dark Reader (`d`, `G D`)**: Controlled by `egfx-browser-color-scheme` (`auto` follows Emacs theme polarity, `dark`, `light`) and `egfx-browser-dark-reader` (`auto` default: native-dark sites such as GitHub/MDN render their official dark themes untouched via OS `prefers-color-scheme: dark`, while light-only sites automatically use the bundled MIT Dark Reader dynamic CSS engine with tunable `egfx-browser-dark-reader-options` `:brightness`, `:contrast`, and `:sepia`; `force` applies Dark Reader on every dark page; `nil` never alters CSS). `d` flips the current site against global polarity (pressing `d` again clears the override back to `auto`); `C-u d` cycles global policy; `G D` configures Dark Reader live; inside `*Browser Settings*` (`,`), press `d` / `f` / `x` on a site row to clear overrides directly.
- **Built-in Custom CJK/Latin Web Font Plugin (`a`, `G f`, `G r`)**: One-key per-site custom typography (`a`, persisted per origin in `browser.sqlite`; `C-u a` toggles global `always`/`manual`; setting `egfx-browser-font-override` to `never` disables custom fonts globally) with separate Latin/CJK body and monospace stacks (defaulting to `nil` for neutral system fallbacks until customized), built-in presets (`pragmata-wenkai`, `emacs-frame`, `inter-pingfang`, `georgia-songti`, `jetbrains-wenkai`, plus interactive `custom` system font picker via `G f`, persisted automatically), and automatic icon-font / PUA-glyph / KaTeX / MathJax / SVG protection so icons and code blocks stay intact.
- **Reader Mode (`R`)**: Powered by a live-DOM pre-pass + bundled MIT Defuddle engine (lazily injected on demand); renders a distraction-free theme-matched overlay using your configured font stacks (`R` toggles off without reloading), while `C-u R` opens the extracted article in a native Emacs buffer with aligned tables, callouts, definition lists, nested tasks, and clickable links.

### 4.5 Emacs Ecosystem Integration

- **`browse-url` domain routing (`G b`)**:

```elisp
(setq egfx-browser-browse-url-rules
      '(("corp\\.example\\.com" . (:profile "work"))
        ("bank\\.example\\.com" . external)
        ("secret\\.example\\.com" . private)
        ("docs\\.example\\.com" . background)))
(egfx-browser-browse-url-install) ; C-u to restore previous handler
```

- **`bookmark.el`**: Standard `C-x r m` / `C-x r b` / `C-x 4 r b` works seamlessly across source files and web pages via `egfx-browser-bookmark-jump`.
- **Org & Markdown Clipping**: `y l` / `C-c C-l` (and standard `M-x org-store-link`) stores Org links; `y o` / `C-c C-o` clips rich DOM selections or the full article (`C-u`) to native Org (or appends directly to `egfx-browser-clip-org-file`); `y m` clips to GFM Markdown. Both preserve tables (with alignment, escaping, and Org `colspan`/`rowspan` expansion), syntax-highlighted code blocks, inline formatting, resolved links/images, nested/task lists, definition lists, callouts, `<details>`, footnotes, and LaTeX math.
- **Edit with Emacs (`e` / `C-c '` / `C-c C-e`)**: Pulls the active/primary `<textarea>`, `<input>`, `[contenteditable]`, or CodeMirror 5/6 code editor (full document via editor API) into `egfx-browser-edit-mode`; `C-c C-c` writes back with React/Vue-compatible `input`/`change` events and closes (preserving text on the kill ring if write-back fails), `C-c C-s` syncs live without closing, `C-c C-k` aborts.
- **HTTP Basic / Digest Auth**: Saved `auth-source` entries are offered only for same-site challenges on `https://` or loopback `http://` pages (filtered to HTTP/HTTPS ports so non-web secrets are never suggested) and always require explicit confirmation before sending; declining falls through to manual prompts.

---

## 5. Auxiliary Manager Keybindings

All list buffers use `j` / `k` for navigation and `RET` / `o` to open or switch:

- `*Browser Bookmarks*` (`B`): `RET`/`o` open, `T` background, `e` edit, `d` delete, `w` copy URL, `/` filter, `I` import Netscape HTML, `E` export HTML.
- `*Browser History*` (`H`): `RET`/`o` open, `T` background, `d` delete, `F` forget site, `w` copy URL, `/` filter, `C` clear history.
- `*Browser Tabs*` (`v`): `RET`/`o` switch, `z` suspend, `x` pin, `m` mute, `d` close, `u` undo close, `S` save session, `R` restore session.
- `*Browser Downloads*` (`D`): `RET` open file (`egfx-browser-download-open-action`, OS default app by default; `C-u RET` or `e` open in Emacs), `o` reveal in Finder/Explorer/Folder, `d` Dired, `R` send to remote server, `x` cancel, `c` clear finished.
- `*Browser Console*` (`G c`): `e`/`RET` evaluate JS expression, `/` filter logs, `c` clear logs.

---

## 6. Configuration Variables (`defcustom`)

- **Chrome, UI Scaling, Tabs, Color Scheme & Fonts**: `egaf-scale` (global EGAF UI scale across `egfx-browser`, Omni-Switcher, Command Palette, `egaf-ncm`, and all EGAF apps: `'auto` default tracks OS DPI & Emacs font height, number multiplier e.g. `1.25`, or `'(:fixed . N)`), `egfx-browser-ui-scale` (`'inherit` default follows `egaf-scale`, `'auto`, multiplier, or `'(:fixed . N)`), `egfx-browser-chrome-engine`, `egfx-browser-chrome-layout` (`'topbar` / `'classic` / `'sidebar` / `'minimal`), `egfx-browser-chrome-theme`, `egfx-browser-show-chrome`, `egfx-browser-show-mode-line` (`t` default keeps Emacs `mode-line` visible and auto-hides it only during `<f11>` / HTML5 fullscreen; `nil` hides window-level `mode-line` on EGAF browser windows and restores it automatically on buffer switch), `egfx-browser-topbar-height` (`'auto` default, text lines int, `em`/ratio float, `(dp . N)`, `(px . N)`), `egfx-browser-sidebar-width` (`'auto` default, columns int, ratio/`em` float, `(dp . N)`, `(px . N)`), `egfx-browser-sidebar-side`, `egfx-browser-tab-max-width` (`'auto` default with Chrome-style progressive shrink-to-fit down to centered favicons, `nil`/`'fill` to fill the visible tab strip evenly, columns int, ratio/`em` float, `(dp . N)`, `(px . N)`), `egfx-browser-pinned-tab-style`, `egfx-browser-show-favicons`, `egfx-browser-show-load-progress`, `egfx-browser-narrow-drawer-threshold` (`'auto` default, columns int, ratio/`em` float, `(dp . N)`, `(px . N)`), `egfx-browser-hover-preview`, `egfx-browser-hover-url-display`, `egfx-browser-omnibar-style` (`'popup` default / `'minibuffer`), `egfx-browser-panel-style`, `egfx-browser-workspace-dock`, `egfx-browser-color-scheme`, `egfx-browser-dark-reader`, `egfx-browser-dark-reader-options`, `egfx-browser-font-override`, `egfx-browser-font-latin`, `egfx-browser-font-cjk`, `egfx-browser-font-mono-latin`, `egfx-browser-font-mono-cjk`, `egfx-browser-font-scale`, `egfx-browser-font-line-height`, `egfx-browser-font-presets`.
- **Navigation, PiP & Search**: `egfx-browser-home-url`, `egfx-browser-search-url-format`, `egfx-browser-search-engines`, `egfx-browser-new-window-in-background`, `egfx-browser-external-browser-function`, `egfx-browser-pip-fallback-to-frame`, `egfx-browser-pip-frame-position`, `egfx-browser-pip-frame-size` (`'auto` default 16:9 scaled with UI scale, or `(WIDTH . HEIGHT)` in cols/lines, ratio, `(dp . N)`, `(px . N)`).
- **Interaction, Keybindings & Auto-Stacking**: `egfx-browser-keymap-style`, `egfx-browser-keybindings`, `egfx-browser-auto-focus`, `egfx-browser-auto-stack`, `egfx-browser-auto-stack-children-threshold`, `egfx-browser-auto-stack-domain-threshold`, `egfx-browser-scroll-step`, `egfx-browser-zoom-step`, `egfx-browser-hint-chars`, `egfx-browser-hints-on-scroll`, `egfx-browser-find-case-sensitive`, `egfx-browser-next-page-patterns`, `egfx-browser-prev-page-patterns`.
- **Storage, Sessions, Broker & Suspension**: `egfx-browser-profile-directory`, `egfx-browser-profiles-root`, `egfx-browser-active-profile`, `egfx-browser-persist-settings`, `egfx-browser-cookie-import-browser`, `egfx-browser-cookie-import-profile`, `egfx-browser-import-browser-directories`, `egfx-browser-cookie-sync-domains`, `egfx-browser-download-directory`, `egfx-browser-download-open-action`, `egfx-browser-remote-download-target`, `egfx-browser-remote-notify-new-ports`, `egfx-browser-closed-tabs-max`, `egfx-browser-auto-save-session`, `egfx-browser-restore-session-on-startup`, `egfx-browser-session-scope`, `egfx-browser-client-label`, `egfx-browser-restore-form-drafts`, `egfx-browser-server-policy`, `egfx-browser-remote-control`, `egfx-browser-status-hook`, `egfx-browser-auto-suspend-minutes`, `egfx-browser-auto-archive-hours`, `egfx-browser-auto-project-space`, `egfx-browser-memory-auto-index`.
- **Privacy, Network & Scripts**: `egfx-browser-adblock-enabled`, `egfx-browser-adblock-custom-rules`, `egfx-browser-adblock-allowlist`, `egfx-browser-user-agent`, `egfx-browser-user-agent-presets`, `egfx-browser-proxy`, `egfx-browser-permission-policy`, `egfx-browser-file-chooser-style`, `egfx-browser-dialog-handler`, `egfx-browser-userscripts`, `egfx-browser-userstyles`, `egfx-browser-userscripts-directory`.
- **Integrations & Debugging**: `egfx-browser-browse-url-rules`, `egfx-browser-browse-url-default-action`, `egfx-browser-browse-url-fallback`, `egfx-browser-clip-org-file`, `egfx-browser-edit-default-mode`, `egfx-browser-edit-focus-web-on-commit`, `egfx-browser-console-max-entries`, `egfx-browser-message-hook`.

---

## 7. Programmatic API & Diagnostics

Consumers and AI agents require only `(require 'egfx-browser)` (complete authoritative export list in [egfx-browser.el](../egfx-browser.el)).

- Open & inspect: `(egfx-browser-open URL)`, `(egfx-browser-open-in-profile "work" URL)`, `(egfx-browser-open-html HTML :title TITLE)`, `(egfx-browser-state &optional BUFFER)`, `(egfx-browser-eval-js SCRIPT CALLBACK)`.
- Diagnose environment: `M-x egfx-browser-doctor` checks GUI availability, `egfx` `:native-container`, `egfx-browser-webview.{dylib,so,dll}`, WebView engine capabilities, SQLite persistence, and the active runtime kernel (`egfx-meshd` vs Python fallback) and `egfx-browser-host`.
- Local Browser & 24/7 Remote Browser Server (`M-x egfx-browser-remote-connect` & `bin/egfx-browser-ctl`):
  - Crash-safe WAL & multi-client sessions: `(egfx-browser-session-switch "work")`, `(egfx-browser-session-fork "experiment")`.
  - Dual-channel Runtime Kernel & CLI (`bin/egfx-browser-ctl`, sharing the unified `egfx-meshd` Rust binary with `egfx-mesh`):
    - **Automatic native kernel & headless host provisioning**: Installing or updating `egfx-browser` via `M-x egfx-install` / `M-x egfx-install-update` (or running `M-x egfx-install-native RET egfx-mesh` / `egfx-browser-host`, or on first use with `egfx-install-auto-native`) downloads and SHA-256-verifies both prebuilt `egfx-meshd` (into `${XDG_CACHE_HOME:-~/.cache}/emacs-gfx/native/egfx-mesh/1/`) and `egfx-browser-host` (into `${XDG_CACHE_HOME:-~/.cache}/emacs-gfx/native/egfx-browser-host/2/`). Both Emacs and `bin/egfx-browser-ctl` automatically discover these cached binaries (passing `EGFX_BROWSER_APP_ROOT`).
    - **Rust runtime kernel commands** (`engine="rust-kernel"`): Full command set including `L1` `WebProcess` job control (`ps`/`bg`/`fg`/`suspend`, `M P` & `M g`), `L3` `FTS5` Temporal Web Memory (`memory search|recent|show|diff|ingest`, `M /` & `M =`), 2-cycle noise-masked `SemanticWatchers` (`watch add|list|check|events|remove`, `M w` & `M W`), compiled `WebSyscalls` / Quick Actions (`syscall start|stop|list|show|run|remove`, `M a` & `M A`, automatically flushing the active tab's `HttpOnly` session cookies into `OriginVault` on save), and `eye`/`show`/`pty`/`fs`/`rg`/`route`/`inbox`/`nodes`. Transparently delegates to a connected remote server; local `--headless` and `SERVER_LIVE` (`bg`) tabs execute inside `egfx-browser-host`.
    - **Zero-binary Python fallback** (`engine="python-fallback"`, used when `egfx-meshd` is not installed or `EGFX_BROWSER_FORCE_PYTHON_CTL=1` is set): Supports `check`, `sessions`, `session`, `tabs`, `open`, `close`, `remote`, `extract`, `eval`, `nav`, `cookies`, `shot`, `pdf`, `status`, `events`, and `stop`. Rust-only CLI commands fail fast with `exit 1`, `error="unsupported"`, and `need="rust-kernel"` (with installation hint), and Emacs checks broker capabilities before starting Quick Action recording or running kernel-only commands.
    - **Security gate**: Live-DOM inspection on local Emacs tabs from external CLIs requires `M-x egfx-browser-remote-control-toggle` (returning `exit 1` with `error="blocked", need="human"` when disabled).
  - Human-in-the-loop relay: CLI agents mark 2FA/CAPTCHA steps via `egfx-browser-ctl status set --state blocked --kind auth --need-human --msg "Scan QR"` and wait via `egfx-browser-ctl events --wait-resolved <tab_id>`; Emacs highlights the tab `header-line` pill, fires `egfx-browser-status-hook`, and wakes the waiting CLI immediately on `C-c C-c` (`egfx-browser-tab-resolve-activity`).
  - Remote Browser Server with 120 FPS native local execution, `<30ms` local-first restore & offline resilience (`M-x egfx-browser-remote-connect` / `M c`, disconnect via `M x` / `egfx-browser-remote-disconnect`):
    - Races encrypted multi-path P2P UDP hole-punching (`tailnet-p2p`, `lan-p2p`, `stun-p2p`, roam-safe across Wi-Fi switches and laptop sleep with zero TCP-over-TCP head-of-line blocking) with automatic fallback to an auto-healing `ssh -N -D` tunnel behind constant local gateway ports isolated to profile `remote-<host>`. Smart Split-Tunneling (`split`, default; toggle to `full` via `M e` / `M-x egfx-browser-remote-egress-toggle` or `egfx-browser-ctl remote egress full`) routes remote `localhost`, private networks, and remote `/etc/hosts` domains through the tunnel while sending public CDNs directly out locally.
    - Integrated remote development workflow: remote listening web/dev ports are hot-detected every 3 s (`egfx-browser-remote-notify-new-ports`) and appear directly at the top of the `o` Omnibar (`[REMOTE <host>:<port> · <proc>]`) as well as `M O` / `M-x egfx-browser-remote-ports`; setting `export BROWSER=egfx-browser-open` on the remote host bounces remote CLI OAuth URLs and remote local files (`egfx-browser-open ./report.html`, or `M F` / `M-x egfx-browser-remote-open-file` from Emacs) straight into a local 120 FPS WebView tab over an ephemeral read-only HTTP mount; `<input type="file">` uploads on remote tabs (`egfx-browser-file-chooser-style` `'auto`) browse and stage remote server files over P2P RPC without `scp`, and `M D` (`egfx-browser-remote-download`), `R` in `*Browser Downloads*` (`egfx-browser-download-to-remote`), or `egfx-browser-remote-download-target` (`'remote` / `'ask`) stream large downloads directly onto the remote server's disk with full `HttpOnly` session cookies and live header-line progress.
    - Every tab runs with 100% native CSS, WebGL, MSE `<video>`, and 120 FPS smoothness inside local GUI Emacs's native WebView while synchronizing authoritative tab lists, `HttpOnly` cookies (pre-committed before `load-url`), `localStorage` + `sessionStorage` (preloaded at `document-start` with zero login-page flash or reload), per-tab Back/Forward history (`l` / `r` / `L`), SPA scroll offsets, media timestamps, and non-sensitive form drafts (`<input>`, `<textarea>`, `<select>`, checkboxes/radios) with the remote `egfx-browserd` server. Reconnecting restores cached local Shadow WAL tabs in `<30ms` (mounting only the active tab lazily) and reconciles remote diffs asynchronously without reloading unchanged tabs; when the remote host is unreachable, `egfx-browser` works offline from the local cache (`[<host>:OFFLINE]`) and auto-syncs when connectivity returns.
