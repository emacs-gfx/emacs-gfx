# Changelog

All notable changes to `egfx-browser` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.8.29] - 2026-12-27

### Fixed

- **EGAF shell & modal `:scale` mount keyword (`lisp/egfx-browser-shell.el`)**: Pass `:scale` across all 15 `egaf-mount` entry points (top bar / sidebar shell, narrow floating drawer, tab hover preview, Omni-Switcher, Page Info, Session Toast, Find-in-Page bar, Context Menu, and Command Palette) to match `egaf` 0.1.18+.

## [0.8.27] - 2026-12-27

### Added

- **Cross-platform OS file open & folder reveal for downloads (`egfx-browser-download-open-action`, `egfx-browser-download-reveal`, `egfx-browser-download-open-emacs`)**: Open completed local downloads with the OS default application by default (`open` on macOS, `w32-shell-execute` on Windows, `xdg-open` / `gio` on Linux; configurable to `'smart`, `'reveal`, or `'emacs`, with `C-u RET` / `e` / `C-RET` opening directly in Emacs and remote TRAMP downloads falling back to `find-file`), and add 1-click file-manager reveal & highlight (`Show in Finder` via `open -R`, `Show in Explorer` via backslash-normalized `explorer.exe /select,`, and `Show in Folder` via bounded `dbus-send --reply-timeout=1500` `org.freedesktop.FileManager1.ShowItems` chaining to `xdg-open` and `dired`) across the EGAF Browser Hub `Downloads` preview pane (`Open` + `Show in Finder/Explorer/Folder`, newest-first ordering, and HiDPI-adaptive vertical sizing), download-complete toasts, fallback text Hub, and `*Browser Downloads*` (`o`).

## [0.8.26] - 2026-12-26

### Improved

- **Anti-FOUC prose recovery, WAI-ARIA table promotion & context-aware metadata denoising (`assets/egfx-clip-engine.js`, `lisp/egfx-browser-hints.el`)**: Preserve dominant main-article prose wrappers hidden during initial anti-FOUC / scroll-reveal mount (`visibility: hidden` / `opacity: 0`, including WeChat `#js_content`) while continuing to strip internal `display: none` and `aria-hidden` noise; promote semantic `role="table"` and `role="grid"` structures into standard aligned tables across Markdown/Org clipping, Reader Mode, and `y T` / `y p` Link Hints (unwrapping sortable `<button>` headers, skipping `aria-hidden` mobile duplicate rows, and recovering accessible `aria-label` cell values on icon-only cells); and denoise extracted authors and publication dates by filtering related-post, comment, and citation clutter, distinguishing publication dates from `Updated` / effective (`施行` / `生效`) timestamps, and abstaining from uncredited site-name author attribution.

## [0.8.25] - 2026-12-26

### Added

- **Paginated `@media print` PDF export on macOS (`egfx-browser-export-pdf`)**: Export multi-page `@media print` PDFs on macOS via silent offscreen `NSPrintOperation` (`NSPrintSaveJob`) with `CGPDFDocument` validation and automatic fallback to continuous single-page `createPDFWithConfiguration:`, matching Linux and Windows pagination by default (`egfx-browser-pdf-paginated`, toggleable per call via `C-u` or `'continuous`, `#27`).

### Fixed

- **Unified 3-layer `file://` per-file color-scheme overrides with zero hot-path SQLite reads**: Normalize `file://` URLs identically across Elisp (`egfx-browser--origin-of` and `egfx-browser--store-host-key`), native C (`egfx_wv_url_scheme_key`), and `document-start` JS (`__egfxDmMode`) while stripping `?query`/`#fragment` and percent-escaping CSV delimiters, keeping per-file overrides in `egfx-browser--store-dark-overrides-cache` so `d` (`egfx-browser-color-scheme-toggle`) and `egfx-browser-color-scheme-reset-site` survive full reloads and `#anchor` navigations before first paint (`emacs-gfx#18`).

## [0.8.24] - 2026-12-26

### Fixed

- **Unified `C-c '` Edit with Emacs across focused macOS `WKWebView` DOM inputs, Shadow DOM & EGAF shell bars**: Bind `C-c '` (alongside `e` and `C-c C-e`) to `egfx-browser-edit-field` in default and Vimium keymaps, hand `C-c` back from focused `EgfxWKWebView` (`performKeyEquivalent:` / `keyDown:`) to `EmacsView` without blurring `document.activeElement`, walk Shadow DOM `activeElement` (`deepActive` + `isConnected`) in `egfx-browser-edit-field`, and forward `C-c '` across the EGAF inline URL bar (`<f6>`), Omni Hub (`s-k`), Find Bar (`/`), and Command Palette search (`?`).

## [0.8.22] - 2026-12-26

### Added

- **Page Memory SPA lifecycle, prose-ratio login-wall gate, manual indexing & Hub recovery**: Trigger settled `Page Memory` auto-indexing across non-scroll-spy same-origin SPA `history.pushState` transitions (`#39`), allow documentation pages with `>= 420` characters of non-form prose despite navigation-bar password inputs (`#47`), add interactive `egfx-browser-memory-index-page` (`M +`, `#49`), add a Browser Hub `Memory` offline `Start Daemon` CTA (`#46`), and report `memory_docs`, `memory_urls`, symlink-resolved `store_dir`, and per-tab ingest status in `egfx-browser-server-status` and `egfx-browser-doctor` (`#48`).
- **Canonical `mesh://<host>/<path>` logical URIs & Python 3.8 stdlib remote static mounts**: Add zero-dependency `StaticMountPool` (`static.mount`) to `peer_agent.py` v2.4.0 for Rust-less remote nodes (`emacs-gfx#19`), fix Rust `remote.open_file` tab creation and tunnel forwarding, and preserve canonical `mesh://<host>/<path>` logical URIs across bookmarks (`b`), `bookmark.el`, Org links, `copy-url`, relative link clicks, and Schema v4 session snapshots (`emacs-gfx#20`).
- **Declarative Tier-2 per-site User-Agent & auto-passthrough policies**: Add `egfx-browser-site-rules` and SQLite `site_prefs` persistence for per-origin User-Agent overrides (`egfx-browser-set-site-user-agent`, `A U`, `#38`) and per-origin automatic `PASS` mode (`egfx-browser-site-passthrough-toggle`, `C-u C-z`, `#42`).
- **Event-driven cross-focus selection persistence, `z H`/`z L`, link copy, semantic block Hints & selection action hook**: Hold web selections across unfocused `blur` until the next pointer down or clear (`#45`), add `egfx-browser-scroll-left-max` (`z H`) and `egfx-browser-scroll-right-max` (`z L`, `#52`), add `egfx-browser-copy-markdown-link` (`y M`) and `egfx-browser-copy-org-link` (`y O`, `#51`), add `egfx-browser-hint-copy-table` (`y T`) and `egfx-browser-hint-copy-element` (`y p`, `C-u` for Org, `#41`), and expose `egfx-browser-with-selection`, `egfx-browser-selection-actions`, and `egfx-browser-selection-act` (`y a`, `#43`).

## [0.8.21] - 2026-12-24

### Fixed

- **Windows Edge WebView2 file download paths, Unicode directories & interrupt reason reporting**: Normalize Emacs-supplied UTF-8 paths (`/` to `\` while preserving UNC and `\\?\` prefixes) across all Win32 WebView2 filesystem boundaries (`put_ResultFilePath`, `userDataFolder`, `PrintToPdf`, viewport `SHCreateStreamOnFileEx`, and full-page `_wfopen` screenshots), replace ANSI `_mkdir` with UTF-16 `CreateDirectoryW` for Unicode/CJK directories, fix download cancel classification to use the official `COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON` values (`26` `USER_CANCELED` and `27` `USER_SHUTDOWN`), and surface human-readable labels with `(InterruptReason=<N>)` on download failure.

## [0.8.20] - 2026-12-23

### Fixed

- **Linux GTK3 in-process Emacs-to-WebKitGTK clipboard & primary selection paste**: Bridge Emacs `CLIPBOARD` and `PRIMARY` selections (`egfx-browser--install-host-selection-bridge` -> `egfx_wv_sync_host_selection`) by attaching a non-destructive GTK3 `"selection-get"` responder to Emacs's owning frame widget (plus in-memory GTK text targets on `GdkX11Display`), fixing empty `Ctrl+V` and right-click pastes of text copied from Emacs buffers (such as Org mode) into `egfx-browser` inputs across PGTK Wayland (Sway, etc.), PGTK X11, and classic X11-GTK3 builds without stealing selection ownership from Emacs or affecting external apps and web-to-web copy/paste.

## [0.8.19] - 2026-12-22

### Fixed

- **Dark Reader light decorative backdrop `<canvas>` adaptation**: Detect large out-of-flow decorative backdrop `<canvas>` layers (such as full-bleed WebGL hero shaders or flow-field canvases stacked behind transparent foreground text) via offscreen `16x16` pixel sampling and batched transition-free author-text luminance probing in `assets/darkreader.js`, applying a hue-preserving dark inversion filter scoped to `html[data-darkreader-scheme="dark"]` while leaving already-dark hero canvases, in-flow charts, focusable `tabindex >= 0` interactive canvases, and high-`z` cursor overlays untouched.

## [0.8.18] - 2026-12-22

### Fixed

- **Floating Browser Hub (`Bookmarks` / `All`) & Find Bar IME candidate tracking (`#30`)**: Upgrade `Package-Requires` to `egfx 0.2.19` and `egaf 0.1.15` so `fcitx5` and OS input method candidate windows track the live caret inside floating `(no-accept-focus . t)` EGAF `child-frame` panels (`Bookmarks` `B`, `Browser Hub` `b`, floating Find Bar `/`, and inline URL bar `<f6>`).

## [0.8.17] - 2026-12-22

### Changed

- **Preserve Emacs `mode-line` by default (`egfx-browser-show-mode-line` = `t`)**: Keep Emacs's bottom `mode-line` visible on browser windows by default and hide it automatically only during `<f11>` / HTML5 fullscreen (or when `egfx-browser-show-mode-line` is explicitly customized to `nil`), restoring it immediately upon exiting fullscreen or switching buffers.

## [0.8.16] - 2026-12-22

### Changed

- **Single-source injected JS asset manifest & unified pure-C11 WebView core**: Drive injected JavaScript asset versions, load ordering, and origin policies across Elisp, Python, and `egfx-meshd` from `assets/manifest.json`, gate daemon-backed menu actions dynamically on negotiated session capabilities in `lisp/egfx-browser-menu.el`, and share URL normalization, `egfx:` IPC bridge parsing, dark-mode CSS/JS builders, accelerator passthrough policy, cookie header serialization, and MIME lookup across macOS `WKWebView`, Linux `WebKitGTK`, and Windows `WebView2` via `native/egfx_webview_common.{h,c}`.

### Fixed

- **Windows Edge WebView2 pre-controller queuing, non-inheriting daemon autostart & `$BROWSER` wrapper**: Queue cookies, cookie queries, and JavaScript evaluations issued before asynchronous `CreateCoreWebView2Controller` completion in strict causal FIFO order (`cookies -> cookie_queries -> pending_url/html -> pending_js`) in `native/egfx_webview_win32.c`, spawn detached `egfx-meshd` processes without inherited stdio pipe handles on Windows so first-run daemon autostart never stalls Emacs `call-process`, skip unconfigured Microsoft Store `WindowsApps\python3.exe` stubs in `lisp/egfx-browser-client.el`, and run `bin/egfx-browser-open` synchronously via `subprocess.call` on Windows.

## [0.8.15] - 2026-12-22

### Added

- **Live floating top-right EGAF Find Bar, in-place inline URL editing (`<f6>`), and `'classic` two-row Chrome layout**: Open a non-resizing `42 dp` top-right floating EGAF Find Bar on interactive `egfx-browser-find` / `egfx-browser-find-backward` (`/` / `C-s` / `C-r` / `s-f`) with as-you-type highlighting, `N/M` match counter, `Aa` case toggle, and `↑` / `↓` step controls (`0 px` WebView resize); activate in-place inline URL editing (`egfx-browser-inline-edit-url`) via `<f6>`, double-clicking the active tab in `'topbar`, clicking the persistent address bar in `'classic` / `'minimal`, or clicking `URL` in `'sidebar` (making active-tab single-click a clean no-op); and add the `'classic` two-row Chrome/Edge layout option (`74 dp`) to `egfx-browser-chrome-layout`.
- **EGAF GPU right-click context menus, non-blocking permission & download popovers, and automatic window `mode-line` hiding**: Replace legacy Win32/GTK `x-popup-menu` on tab, tab-group, and space right-clicks with theme-matched EGAF GPU floating context menus; surface web `permission-requested` (`Allow` / `Always` / `Deny` / `Block`) and completed `download-updated` (`Open File` / `Show in Folder` / `All`) events in non-blocking top-right EGAF popover cards; and add `egfx-browser-show-mode-line` (default `nil`) to hide redundant window-level Emacs `mode-line` on active EGAF browser windows while preserving buffer-local `mode-line-format` and restoring immediately on buffer switch.
- **System browser shortcuts, mouse side buttons, zoom sync, HTML5/`<f11>` fullscreen, and Windows CDP full-page screenshots**: Pass web-editable `Ctrl` editing/selection chords through to Windows `WebView2` and Linux `WebKitGTK` while preserving Emacs `C-g`, `C-Tab`, and unselected `C-x`/`C-c` prefixes; retain WebView keyboard focus across `<video>`, `<audio>`, focusable `<canvas>`, bounded player overlay containers, and fullscreen elements; wire Windows `ContainsFullScreenElementChanged`, Linux `enter/leave-fullscreen`, and `<f11>` (`egfx-browser-toggle-fullscreen`) with automatic chrome hiding; bind `<f5>` / `C-<f5>` / `S-<f5>` and mouse side buttons (Back/Forward across native and persisted virtual tab history); sync native `Ctrl+Wheel` zoom back to `egfx-browser--zoom` and SQLite; and implement full-page PNG screenshots on Windows via CDP `Page.getLayoutMetrics` + `Page.captureScreenshot` (`captureBeyondViewport`).

## [0.8.12] - 2026-12-19

### Fixed

- **Real-time `egfx-browser-auto-stack` toggle & manual group isolation**: Watch `egfx-browser-auto-stack` via `add-variable-watcher` and `defcustom :set` so setting it to `nil` (via `setq`, `setopt`, or Customize) immediately dissolves all `:auto-created` stacks across live buffers and cached Spaces while keeping manually created or customized tab groups intact; prevent child-tab spawning, `egfx-browser-undo-close`, `egfx-browser-duplicate`, and SQLite session initialization/hydration from inheriting or reviving `:auto-created` groups when `egfx-browser-auto-stack` is `nil`; and exclude manually grouped tabs from domain auto-stacking counts so auto-stacking never absorbs unrelated same-domain tabs into a manual group.

## [0.8.11] - 2026-12-18

### Fixed

- **Sub-16 ms virtualized Browser Hub & Command Palette switching**: Replace 6-per-row synchronous `stat` calls and UI-thread `curl` process spawning in `egfx-browser-favicon.el` with an O(1) in-memory favicon disk index, zero-`stat` adapted icon cache, negative miss TTL cache, and debounced background fetch queue capped at 3 concurrent `curl` processes; virtualize `omni-list-scroll` and `cmd-search-scroll` with `egaf-scroll` `:virtual-items`; memoize Browser Hub candidates and compute hierarchical bookmark folder counts in a single O(B) pass so switching between `All`, `Tabs`, `Bookmarks`, `History`, `Downloads`, and `Memory` stays instant regardless of list size.
- **Synchronized popup cards & translucent dark backdrop scrim**: Pre-warm the hidden backdrop scrim surface with the browser shell, batch child-frame geometry, GPU card pre-render, `make-frame-visible`, and scrim painting inside a single `egfx-with-sync-inhibited` transaction, and hide the scrim + child frame cleanly without an intermediate `'((:clear))` flash when closing or switching modals (paired with `egfx >= 0.2.14` Win32 DirectComposition batch commit).
- **Windows input, Precision Touchpad focus, `auto-modal-mode` & EGAF shell routing**: Deliver forwarded accelerator keys synchronously via `SendMessageTimeoutW` in `wv2_forward_key_to_parent` (`native/egfx_webview_win32.c`) and immediately restore `SetKeyboardState` from physical `GetAsyncKeyState` so `Alt` (`Meta`) never sticks on Emacs's `w32_msg_pump` thread; record `WM_PARENTNOTIFY` click timestamps on the container HWND so fast Windows Precision Touchpad taps reliably grant WebView2 `<input>` focus; disable `auto-modal-mode` in `egfx-browser-mode` buffers; and route interactive `egfx-browser-open` (`t`/`s-t`), `egfx-browser-switch-tab` (`V`), `egfx-browser-goto` (`o`), and `egfx-browser-edit-url` (`O`/`s-l`) through the GPU shell / Browser Hub instead of dropping into bottom minibuffer completion lists.
- **Windows two-row header flash on restore / focus return**: Keep `egfx-browser--primary-browser-window` anchored to iconified (`'icon`) GUI browser frames when no `t`-visible browser frame is active (including `emacs --daemon` and multi-frame setups), strip any stale buffer-local `header-line-format` immediately inside `egfx-browser--shell-chrome-rect` / `egfx-browser--shell-webview-rect` before `pre-redisplay` geometry resolution, and enforce EGAF shell / `header-line-format` mutual exclusion in `egfx-browser-toggle-header-line` and `egfx-browser-pip-close` (paired with `egfx >= 0.2.14` Win32 `IsIconic` GPU readiness).
- **Dark mode CSS custom-property IACVT & Shadow DOM inheritance**: Preserve unset author `var(--x)` and unresolved constructed color tokens (`transparent`/`inherit`/`initial`) without synthetic opaque fallbacks, match Shadow DOM `adoptedStyleSheets` variables before initial render, and subscribe inline `--var` declarations.
- **Zero-jitter topbar controls**: Reserve a fixed `28x28` Page Controls slot and non-reflowing transient HUD so tab-strip widths never shift across navigation or mode changes.

## [0.8.10] - 2026-12-16

### Fixed

- **Shadow DOM text selection, visual highlight, and copy/clip across focus release**: Discover single-root and cross-shadow selection endpoints (such as Bilibili video comments and nested sub-replies inside open Shadow DOM) via iterative `Selection.getComposedRanges` (supporting both W3C `{ shadowRoots }` and variadic Safari signatures, plus Chromium `shadowRoot.getSelection`), snapshot before `egfx:click:` focus release, restore via `setBaseAndExtent` across both `selectionchange`-before-`blur` and `blur`-before-`selectionchange` orderings with a 120 ms fallback window, keep click-to-deselect clean and right-click context menus intact, inject `::selection:window-inactive` into affected open ShadowRoots as well as `document`, and route Markdown/Org selection clip (`egfx-clip-engine.js`) and `egfx-browser-org-store-link` through `__egfxBridge.selectedRange()` / `selectedText()`.

## [0.8.8] - 2026-12-16

### Fixed

- **Windows WebView2 start page & error page actions unresponsive**: Normalize Edge WebView2's synthetic base64 `data:text/html;...` navigation URIs from `NavigateToString` (`load-html`) to `about:blank` in the Win32 native backend (`egfx_webview_win32.c` / `egfx_webview_common.c`), and ignore synthetic `data:text/html[;,]` navigation/load-error events during inline HTML display in Elisp (`egfx-browser-app.el` / `egfx-browser-start.el`) so clicking start-page tiles, session restore, search, quick commands, and built-in error-page buttons works reliably on Windows (including with older native DLLs), while keeping explicit user `data:text/html,` navigation intact.

## [0.8.7] - 2026-12-16

### Fixed

- **Prevent unexpected background tab reloads**: Change `egfx-browser-auto-suspend-minutes` and `egfx-browser-auto-archive-hours` defaults to `nil` (opt-in; manual `z` suspension remains available), add live `:set` timer synchronization, refresh `egfx-browser--last-active` while tabs stay visible or receive commands so opt-in idle timers count only time spent away from a tab, and stop `auto-archive-hours` from forcibly suspending live WebViews when `auto-suspend-minutes` is `nil`.

## [0.8.4] - 2026-12-16

### Fixed
- **Windows header corruption & `scene-apply string offset out of bounds`**: Decode raw Windows ANSI/codepage (`w32-ansi-code-page`, e.g. CP936/GBK) and `eight-bit` font family names returned by `font-get :family` / `face-attribute :family` cleanly into UTF-8 in `egfx-browser--font-family-name` and `egfx-browser--shell-font-spec` (requiring `egfx >= 0.2.9` for strict UTF-8 FFI string-table packing and `egaf >= 0.1.9` for atomic scene cache rollback on `egfx-scene-apply` errors).
- **Windows high-DPI (`egaf-ui-scale != 1.0`) topbar sync**: Divide raw chrome pixel rect dimensions by `egaf-app-effective-ui-scale` in `egfx-browser--shell-sync-now` so `egaf-app-width`/`height` remain in logical `dp` instead of being clobbered with scaled physical pixels, and pass the active browser frame into `egfx-browser--shell-topbar-height-dp`.

## [0.8.3] - 2026-12-15

### Added
- Framework-wide EGAF UI scaling (`egaf-ui-scale` default `'auto` matching OS DPI and Emacs font height across macOS Retina, Windows 150%/200% DPI, and Linux `Xft.dpi`, with optional multiplier e.g. `1.25` or `'(:fixed . N)`, plus interactive `C-x C-+` / `C-x C--` / `C-x C-0` zoom in EGAF buffers) automatically scaling `egfx-browser` top bar, sidebar, floating drawer, dual-pane Omni-Switcher, GPU Command Palette, Page Info, Session Toast, and hover preview cards alongside `egaf-ncm` and all other EGAF apps with crisp native HiDPI glyph rasterization and normalized pointer hit-testing.
- Per-browser override `egfx-browser-ui-scale` (default `'inherit`) and unified Emacs-idiomatic dimension units via `egaf-resolve-dim` (`'auto`, character columns/lines integer, container ratio float `< 1.0`, `em` multiple float `>= 1.0`, `'(dp . N)`, `'(px . N)` / `'(text-pixels . N)`) across `egfx-browser-topbar-height`, `egfx-browser-sidebar-width`, `egfx-browser-tab-max-width`, `egfx-browser-narrow-drawer-threshold`, and `egfx-browser-pip-frame-size`.
- Chrome-style 4-stage Shrink-to-Fit top tab bar (`Normal` → `Compact` hiding inactive `×` → `Micro-Title` → `Favicon-Only` down to a `28 dp` floor + widened Omni-Switcher count badge) keeping all open tabs visible with zero horizontal scrolling and `0.0 px` active-tab click jitter.

### Fixed
- Native Emacs split windows (`C-x 3` / `C-x 2`) ping-ponging browser buffers into newly focused windows: pin the browser shell to its sticky host window (`egfx-browser--host-window`) so switching buffers in adjacent Emacs splits works like standard Emacs.
- `egfx-browser-tab-max-width = nil` (or `'fill`) now divides the exact visible tab-strip width evenly across visible tabs with zero horizontal overflow.
- Live `:set` handlers added for `egfx-browser-show-chrome`, `egfx-browser-show-favicons`, `egfx-browser-show-load-progress`, and `egfx-browser-narrow-drawer-threshold`, plus warm-reused modal child-frames synchronize canvas pixel dimensions immediately on `egaf-ui-scale` changes (requiring `egfx >= 0.2.8` and `egaf >= 0.1.8`).

## [0.8.2] - 2026-12-15

### Changed
- Redesign Sidebar Tab Groups into a clean folder-tree hierarchy (`egfx-browser-shell.el`): replace solid colored pill headers and 4-sided group outline boxes with custom open/closed colored vector folder icons (`egfx-browser--vec-folder`), `18px` member indentation anchored by a single `1.5px` translucent group-colored tree guide aligned under the chevron, and adaptive light-theme contrast deepening (`egfx-browser--group-tone`) so active tabs lead visual hierarchy cleanly across both dark and light Emacs themes.
- Isolate Sidebar group-header and tab-row hover states in `egaf-defcomponent` local signals (`egfx-browser--sb-group-header`, `egfx-browser--sb-tab-row`): group headers display a quiet tab count at rest (tinted badge when collapsed) and cross-fade in-place (`0.0px` shift) to `+` / `⋯` on hover; inactive tab close buttons (`×`) remain hidden until hovered.

## [0.8.1] - 2026-12-15

### Fixed
- macOS vertical scroll tearing / ripples ("波纹") and mid-scroll frame drops on 60 Hz Apple Silicon displays (requiring `egfx` `>= 0.2.7`): enable `CAMetalLayer.displaySyncEnabled = YES` with triple buffering (`allowsNextDrawableTimeout = NO`), mark opaque `EgfxClipView` / `EgfxHostView` / `EgfxWKWebView` backing layers `opaque = YES`, enable `masksToBounds` on `native_container` clip views only when clipping/corners/holes are active, and lazily open native `CATransaction` batches only when surface geometry changes.
- Eliminate mid-scroll UIProcess stalls during SPA `history.replaceState` navigation (e.g. Discourse topic scroll-spy): GPU-downscale tab preview thumbnails to `360px` wide and offload PNG encoding + atomic file writes to a background GCD utility queue (dropping main-thread time from `57 ms` to `< 0.5 ms`), defer thumbnail capture while scrolling, remove the duplicate `egaf-refresh` flush in `egfx-browser--shell-sync-now`, update same-origin in-document SPA URLs in place without mid-scroll DOM teardown / JS re-injection / synchronous SQLite history writes / no-op chrome redraws, and use a `1.2s` trailing quiet-period debounce for scroll WAL checkpoints.
- Enforce `cursor-type = nil` across `after-change-major-mode-hook` and `pre-redisplay-functions` so global modal minor modes cannot re-enable cursor blinking (`EmacsLayer` 20 MB `IOSurface` copies) underneath `WKWebView`.
- Batch custom-font `MutationObserver` icon checks into two-phase read-then-write slices deferred until scrolling settles, make `applyFont` idempotent, drop redundant `history.pushState`/`replaceState` auth-dirty hooks, and tag synthesized macOS keyboard wheel events as continuous for WebKit's async ScrollingTree.

## [0.8.0] - 2026-12-15

### Added
- EGAF 120 FPS fluid 3-state adaptive GPU browser shell (`egfx-browser-chrome-engine` = `'egaf`, automatic `'text` fallback on TTY): architectural `3 px` micro-radius flush-fit `40 px` top bar (`topbar`) with smooth horizontal scrolling, cursor-tracking drag-to-reorder, live WebView hover preview cards, and colored flush-fit Tab Group caps; `260 px` full-height left/right sidebar (`sidebar` via `v` / `s-b`) with `0 px` top bar, `0.0 px` zero-jitter `[| ] ← → ↻` button lock, 4-column Pinned Dock, flat-wrapped Spaces bar, and zero-jitter `Aa` font badge; and `< 900 px` narrow-split floating overlay drawer.
- Built-in Dual-WebView Split View (`|` / `s-\`, `egfx-browser-split-toggle` / `egfx-browser-split-view` / `egfx-browser-split-swap`) hosting two live native WebViews side-by-side in a single Emacs window.
- Automatic Tab Butler, Tab Groups & 3-in-1 Spaces (`s` Tab Groups menu, `egfx-browser-group-create` / `add-tab` / `remove-tab` / `rename` / `set-color` / `toggle-collapse` / `archive-to-bookmarks`, `egfx-browser-auto-stack`, 2-stage auto-suspend & 12h `Earlier` drawer, and warm background Space switching without forced page reloads).
- Unified EGAF GPU Command Palette (`?` / `s` / `M` / `A` / `G` / `≡`) with live 6-tile Quick Page Toggles strip, 3-column keycap grid, in-place compact sub-workspace panels, multi-key prefix continuation strip (`y`), `C-u` prefix badge, `SPC` / `C-s` cross-command fuzzy search across all 65+ commands, and automatic `transient` fallback on TTY / `'text`.
- Unified two-pane EGAF Omni-Switcher (`V` / `s-k`, `egfx-browser-omni-switcher`) and Page Info / Inspector GPU cards (`I` / `,`) with shared translucent GPU modal backdrop scrim, dual-layer Gaussian elevation shadow, and click-outside dismiss.
- Retina 1:1 pixel-grid vector toolbar icons with native GPU analytical `:arc` + `:triangle` reload icon and opaque blended strokes.

### Changed
- Converged overlapping chrome layout/size options into four orthogonal pixel-based variables (`egfx-browser-chrome-layout`, `egfx-browser-topbar-height`, `egfx-browser-sidebar-width`, `egfx-browser-tab-max-width`) plus `egfx-browser-show-chrome`, retaining `obsolete` compatibility aliases (`0.8.0`) for legacy settings.
- Added atomic `CATransaction` batch synchronization in `egfx` (`egfx_host_sync_batch_begin/end`) eliminating layout jitter during sidebar toggles and theme switches.

## [Unreleased]

### Added
- Built-in theme-adaptive offline start page (`about:start`, `egfx-browser-start.el`) opened directly by `M-x egfx-browser` (default `egfx-browser-home-url`) with search/URL entry, engine prefix chips, one-click previous-session restore banner, offline cached-favicon bookmark tiles, frecency history cards, keymap-aware shortcut strip, and origin-guarded `egfx:start:*` bridge dispatch.

### Fixed
- Strict isolation between local sessions and federated `remote:*` host workspaces: `M r` (`egfx-browser-session-restore`), `M l`, and `M X` exclude `remote:*` workspaces; restoring a different local session performs a full isolated workspace switch (`egfx-browser-session-switch`) instead of appending tabs into the active session; interactive `M S` on `remote:*` delegates to `egfx-browser-remote-connect`; SQLite read/write guards reject `remote-*` profile leakage into local sessions and prevent cross-session `tab_id` hijacking while persisting canonical `scope = "remote"`; `about:start` never falls back from an empty remote or named workspace to `"default"`; dead `scratch-<pid>` isolation sessions are pruned automatically and closing a sole empty `about:start` tab preserves saved `"default"` tabs.
- Quick Actions (`M a`/`M A`), Page Memory, Page Watchers, and Background Pages (`M P`/`M g`) failing with `Unknown method: syscall.compile` / CLI `invalid choice: 'syscall'` on ELPA installs without a local Rust build (Refs `emacs-gfx/egfx-browser#33`): declare `:native-deps (egfx-mesh egfx-browser-host)` for `egfx-browser` so `egfx-install` / `egfx-install-update` / first-run auto-native provisioning downloads and SHA-256-verifies prebuilt `egfx-meshd` and `egfx-browser-host` across all 5 platforms, propagate `EGFX_BROWSER_APP_ROOT` across Emacs, `bin/egfx-browser-ctl`, and `egfx-meshd`, flush active tab `HttpOnly` cookies into `OriginVault` on Quick Action save, advertise explicit broker `engine`/`capabilities` with live seamless upgrade from Python fallback, and fail fast with actionable `unsupported`/`rust-kernel` or `egfx-browser-host` diagnostics when a native binary is unavailable.
- macOS `WKWebView` AVFoundation MSE missing `ended` events (WebKit bug 303126 / `4dd78df`, causing sites like Bilibili DASH auto-next-episode to freeze at the final frame with `video.ended === true` and `video.paused === false`): inject `window.__egfxMacWebKit=true` in `egfx_webview_macos.m` and run an on-demand media end watchdog in `egfx_webview_scripts.h` (including Document PiP documents, with zero timers when idle) that calls `pause()` and dispatches `ended` once if a playing media element remains stuck for ≥ 550 ms.
- ARIA popup triggers with deferred expansion or non-focusable buttons (such as YouTube player settings menus on macOS `WKWebView` and Windows `WebView2`): track user-clicked `[aria-haspopup]` triggers and their visible `aria-controls`/`aria-owns` popup containers in `egfx_webview_scripts.h` so `egfx-browser-auto-focus` preserves WebView focus across open/submenu/back transitions without flashing closed, and releases focus cleanly on close, outside click, or bare `ESC`.
- Linux WebKitGTK IME candidate window positioning (`fcitx5`, `ibus`, and Wayland `text-input-v3`): attach a custom `WebKitInputMethodContext` (`EgfxWebKitIMContext` wrapping `GtkIMMulticontext`) driven by live DOM viewport caret tracking (`egfx:caret:...`) so candidate popups track scrolled pages, inner scrollable containers, page zoom, HiDPI/DPI scaling, multi-line `<textarea>`, `contenteditable`, Shadow DOM, same-origin `<iframe>`, and split Emacs windows accurately; walk focus restoration and forwarded Emacs chords past `GtkEventBox` directly to focusable `EmacsFixed`.

### Added
- Publicly declared and autoloaded `egfx-browser-mode-hook` (`egfx-browser.el` public API Commentary, `;;;###autoload`, and bilingual manuals/READMEs) for per-buffer customization such as hiding `mode-line-format` before `egfx-browser` is loaded.
- Layered user keybinding customization (`egfx-browser-keybindings`, `egfx-browser-default-mode-map`, and dynamic `egfx-browser-mode-map` parenting across `default` and `vimium` styles) with `keymap-set`/`define-key`/`use-package :bind` survival across style switches, bare `ESC` focus-release protection, and dynamic 1:1 `?` `transient` cheatsheet mirroring with automatic prefix-collision resolution.
- Native cross-platform cookie export (`export-cookies` across macOS `WKHTTPCookieStore`, Linux `WebKitCookieManager`, and Windows `ICoreWebView2CookieManager`, exposing `HttpOnly`, `Secure`, and `SameSite`) plus `egfx-browser-export-cookies` (`A E` and `A c` card `e` action) and `egfx-browser-export-cookies-async`, exporting Playwright `storageState.json` (cookies + active origin `localStorage`), Cookie JSON arrays, or Netscape `cookies.txt` (`#HttpOnly_`) with `0600` file permissions and private-tab refusal.
- Single-row theme-adaptive vector toolbar and configurable Tab UI (`egfx-browser-tab-style`, live-switchable via `M y` / `egfx-browser-tab-style-set`): strictly one `header-line` toolbar (never stacking an extra `tab-line` bar) with cached Retina vector SVG icons, `#rrggbb` contrast-guarded dark/light palette, recessed address pill, earned hover on disabled arrows, and Shift-click hard reload; supports `'sidebar` (default Arc/Zen collapsible vertical sidebar via `v` / `s-b`, `egfx-browser-sidebar-width`, `egfx-browser-sidebar-side`), `'popover` (zero-resize floating `child-frame` tab card `egfx-browser-tabs-popover`), `'compact` (Safari single-bar inline tabs with `+` and overflow popover), and `'none` (minimal), plus stable creation ordering, pinned-left tabs, adjacent-tab focus on close, and fast tab navigation (`egfx-browser-tab-next` / `] t` / `C-<tab>` / `s-}`, `egfx-browser-tab-previous` / `[ t` / `C-S-<tab>` / `s-{`, `egfx-browser-tab-select` / `s-1..9`).
- Complete bilingual human & AI Agent manuals (`docs/manual.md`, `docs/manual.zh-CN.md`) featuring a top-level capability index, complete keybinding reference, and step-by-step workflows for multi-profiles, sessions, adblock, UserScripts, and Emacs integrations.
- Emacs ecosystem integration: `browse-url` handler with ordered regexp domain routing (`egfx-browser-browse-url`, `egfx-browser-browse-url-rules`, `egfx-browser-browse-url-default-action`, `egfx-browser-browse-url-fallback`, `egfx-browser-browse-url-install`), `bookmark.el` protocol support (`bookmark-make-record-function`, `egfx-browser-bookmark-jump` for `C-x r m` / `C-x r b`), `org-mode` link storage and Org/Markdown clipping (`egfx-browser-org-store-link` / `C-c C-l` / `y l`, `egfx-browser-clip-org` / `C-c C-o` / `y o`, `egfx-browser-clip-markdown` / `C-c C-w` / `y m`, `egfx-browser-clip-org-file`), and Edit with Emacs (`egfx-browser-edit-field` / `e` / `C-c C-e`, `egfx-browser-edit-mode`, `egfx-browser-edit-commit` / `C-c C-c`, `egfx-browser-edit-sync` / `C-c C-s`, `egfx-browser-edit-abort` / `C-c C-k`).
- Built-in 1:1 mirror `transient` command menu (`egfx-browser-menu` on `?`, `C-c ;`, and clickable `≡` toolbar button, plus direct semantic sub-menus `egfx-browser-session-menu` on `M`, `egfx-browser-privacy-menu` on `A`, and `egfx-browser-tools-menu` on `G`) mirroring `egfx-browser-mode-map` 1:1 with strict ASCII-aligned live status badges and configurable floating `child-frame` or bottom `side-window` display (`egfx-browser-menu-display`).
- Seamless automatic input focus (`egfx-browser-auto-focus`), macOS `WKWebView` native Safari `applicationNameForUserAgent` detection with automatic per-profile HTTP cache invalidation on User-Agent or engine updates (preserving cookies and logins), cache-bypassing hard reload (`C-u g` / `s-R`), explicit raw-key passthrough (`egfx-browser-toggle-passthrough` / `C-z`), SPA inner-container smart scrolling, fixed-layout-safe semantic dark mode, non-invasive Emacs keybindings (zero user-reserved `C-c <letter>` collisions, `C-n/p/v`/`M-v`/`M-</>`, `M-w`/`s-c` copy selection, macOS `s-*` browser chords, smart `C-g` via `egfx-browser-quit-or-clear-find`, `h` help, safe `j`/`k` list navigation, `Q` confirmation), and O(1) short-circuited global buffer/minibuffer hooks.
- Keyboard Link Hints (`egfx-browser-hint-follow` / `f`, `egfx-browser-hint-follow-background` / `F`, `egfx-browser-hint-yank` / `y f`, `egfx-browser-hint-chars`, `egfx-browser-hints-on-scroll`) with live scroll-tracking badges, open Shadow DOM discovery, non-hint key protection, primary input focus (`egfx-browser-focus-input` / `G i` / `M-i`), horizontal scrolling (`egfx-browser-scroll-left` / `scroll-right`), and smart pagination (`egfx-browser-prev-page` / `[[`, `egfx-browser-next-page` / `]]`).
- Native `document-start` and `document-end` UserScripts and UserStyles (`egfx-browser-userscripts`, `egfx-browser-userstyles`, `egfx-browser-userscripts-directory` with `*.user.js` / `*.user.css` metadata header discovery, `egfx-browser-userscript-add`, `egfx-browser-userstyle-add`, `egfx-browser-userscripts-reload`).
- Theme-synchronized adaptive dark mode (`egfx-browser-dark-mode`, `egfx-browser-dark-mode-stylesheet`, `egfx-browser-dark-mode-toggle` / `d`) with native OS color-scheme signaling (macOS `NSAppearance`, Windows `PreferredColorScheme`), smart stylesheet fallback for light-only sites, and per-origin SQLite overrides.
- Distraction-free Reader Mode (`egfx-browser-reader-mode` / `R`) supporting both a theme-matched in-place overlay (with `READ` header-line badge) and native Emacs buffer extraction (`C-u R`).
- Native print dialog (`egfx-browser-print` / `C-c C-p`), async PDF export (`egfx-browser-export-pdf` / `G p`), viewport and full-page PNG screenshots (`egfx-browser-screenshot` / `C-c C-s` / `G S`), native DevTools / Safari Web Inspector launcher (`egfx-browser-devtools` / `<f12>` / `G d`), cross-platform `*Browser Console*` (`egfx-browser-console` / `C-c C-d` / `G c`, `egfx-browser-console-mode`, `eval`, `filter`, `clear`, `logs`), and `View Source` / `Save Page` (`egfx-browser-view-source` / `s`, `egfx-browser-save-page` / `C-c C-f`).
- Ephemeral private (incognito) browsing (`egfx-browser-open-private` / `E`) across macOS (`WKWebsiteDataStore nonPersistentDataStore`), Linux (`webkit_website_data_manager_new_ephemeral`), and Windows (`ICoreWebView2ControllerOptions::put_IsInPrivateModeEnabled`), with `PRIV` chrome indicator and zero SQLite history, zoom, permission, download, undo-close, or session persistence.
- Named multi-profile isolation (`egfx-browser-profile-list`, `create`, `switch`, `delete`, `open-in-profile`, `egfx-browser-profiles-root`, `egfx-browser-active-profile`) with per-profile WebView partitions (including multi-context caching on Linux WebKitGTK and per-profile+proxy environments on Windows WebView2) and isolated `browser.sqlite` databases.
- Native cross-platform content blocking / adblock (`egfx-browser-adblock-enabled`, `egfx-browser-adblock-custom-rules`, `egfx-browser-adblock-allowlist`, `egfx-browser-adblock-toggle`, `egfx-browser-adblock-toggle-site` / `A`, `egfx-browser-adblock-import-file`, `egfx-browser-adblock-status`) compiled to native WebKit bytecode on macOS (`WKContentRuleListStore`) and Linux (`WebKitUserContentFilterStore`) and enforced natively in Windows WebView2 (`WebResourceRequested`), with EasyList and hosts-file import.
- Browsing data cleanup (`egfx-browser-clear-data` / `X`) clearing SQLite data and native WebView cookies/cache/storage (`removeDataOfTypes:`, `webkit_website_data_manager_clear`, `ICoreWebView2Profile2::ClearBrowsingData`), site cookie inspection (`egfx-browser-site-cookies`), per-buffer/global User-Agent switching (`egfx-browser-set-user-agent` / `U`, `egfx-browser-user-agent`, `egfx-browser-user-agent-presets`), and per-view HTTP/SOCKS5 proxy routing (`egfx-browser-set-proxy`, `egfx-browser-proxy`).
- Built-in Emacs 29.1+ SQLite persistence layer (`browser.sqlite`, WAL mode, automatic in-memory fallback) storing browsing history with frecency scoring, bookmarks, per-origin zoom and site permissions, finished downloads, and named tab sessions.
- Unified `completing-read` Omnibar (`egfx-browser-open` / `egfx-browser-goto`) aggregating open browser buffers, bookmarks, frecency history, and configurable multi-engine search prefixes (`egfx-browser-search-engines`: `g`, `ddg`, `gh`, `w`, `mdn`, `b`).
- Bookmarks and history managers: quick toggle/edit (`egfx-browser-bookmark-toggle` / `b`, `egfx-browser-bookmark-add`), `*Browser Bookmarks*` (`egfx-browser-bookmarks` / `B`), standard Netscape HTML import/export (`egfx-browser-bookmarks-import-html` / `export-html`), `*Browser History*` (`egfx-browser-history` / `H`, `egfx-browser-history-clear`), and per-tab history jump (`egfx-browser-tab-history` / `L`).
- Full tab lifecycle and session management: closed-tab undo stack (`egfx-browser-undo-close` / `u`, `egfx-browser-closed-tabs-max`), tab duplication (`egfx-browser-duplicate` / `c`), pinning (`egfx-browser-toggle-pin` / `x`), manual and optional idle auto-suspension (`egfx-browser-suspend` / `z`, `egfx-browser-auto-suspend-minutes`), `*Browser Tabs*` overview (`egfx-browser-tabs` / `v`), quick switcher (`egfx-browser-switch-tab` / `V`), and lazy-mounted named sessions (`egfx-browser-session-save` / `restore` / `list` / `delete`, `egfx-browser-auto-save-session`).
- Clickable compact `header-line` controls (`egfx-browser-toggle-focus`, navigation arrows, reload/stop, pin, bookmark star, security/info, audio mute, URL edit, zoom reset, next find match, and downloads) plus automatic per-origin zoom persistence and restoration.
- Shared cross-platform document-start JavaScript bridge (`egfx_webview_scripts.h`) and bidirectional `web-message` event channel (`egfx-browser-message-hook`) with structured `init_args` and runtime capability probing (`egfx-browser-capabilities`).
- Full native download pipeline across macOS (`WKDownloadDelegate`), Linux (`WebKitDownload`), and Windows (`ICoreWebView2_4`) with collision-safe saving to `egfx-browser-download-directory`, header-line progress indicator, cancellation (`egfx-browser-download-cancel`), and interactive `*Browser Downloads*` manager (`egfx-browser-downloads` / `D`).
- File upload support (`<input type="file">`) across platforms including macOS `runOpenPanelWithParameters:` (native `NSOpenPanel` or Emacs minibuffer mode via `egfx-browser-file-chooser-style`) and Linux `run-file-chooser`.
- Hover URL preview in the `header-line`, middle-click / `Cmd+Click` / `Ctrl+Click` background tab opening, and lazy-mounted background buffers (`egfx-browser-open-background` / `T`, `egfx-browser-new-window-in-background`).
- Theme-adapted built-in error and renderer-crash recovery pages with retry support (`load-error`), security badges (`!HTTP`, `!TLS`, `!CRASH`, `!ERR`), and page diagnostics (`egfx-browser-page-info` / `I`).
- Non-blocking asynchronous JavaScript `alert` / `confirm` / `prompt` handling (`egfx-browser-dialog-handler`), HTTP Basic / Digest authentication with `auth-source` integration, per-origin site permission prompts (`egfx-browser-permission-policy`, `egfx-browser-permissions`, `egfx-browser-reset-permissions`), and per-buffer audio playback indicator and mute toggle (`egfx-browser-toggle-mute` / `m`).
- Cross-platform zero-DOM-mutation counted in-page search (`index/total` display using CSS Custom Highlight API with selection fallback) and case-sensitivity toggle (`egfx-browser-find-toggle-case` / `C`, `egfx-browser-find-case-sensitive`).
- Native cross-platform WebView browser inside Emacs built on `egfx` pure native containers (`EGFX_GPU_NONE`): macOS `WKWebView`, Linux `WebKitGTK` (runtime `dlopen`), and Windows Edge `WebView2` (pure C COM + runtime discovery).
- Single-buffer-per-page workflow with a compact `header-line-format` leaving Emacs `mode-line` intact, dual-mode Emacs/Web keyboard focus (`i`/`RET` to focus WebView, `ESC`/`C-g` to return to Emacs), native OS IME and clipboard support, URL/search navigation, zoom, in-page find, async JavaScript evaluation, persistent cookies, and `target="_blank"` new-buffer handling.

### Changed
- Automatically hand keyboard focus back from `[WEB]` mode to `[EMACS]` and forward Emacs command chords (`M-x`, `M-<key>`, `C-x`, `C-h`, `C-s`, etc.) directly to Emacs across Windows Edge WebView2 (preserving `Ctrl+C/V/X/A/Z/Y` inside active editable fields and text selections), macOS `WKWebView` (completing multi-key prefix sequences such as `C-x b` / `C-x o`), and Linux `WebKitGTK`.
- Cached Windows WebView2 `ICoreWebView2Environment` instances per profile directory so multiple browser buffers reuse a single environment.

### Fixed
- Fixed `header-line` mouse clicks being swallowed by global `mouse-drag-header-line` drag handlers (`down-mouse-1` now explicitly silenced on clickable segments), fixed East Asian Ambiguous width misalignment of `☆`/`★` inside the `transient` popup menu (replaced with strict 1-column `[saved]`/`[off]`), eliminated duplicate hostname display in the address bar before `<title>` arrives, and added clear echo-area feedback when clicking Back/Forward at history boundaries.
- Eliminated main-thread Emacs stutters during slow page loads across platforms: added O(1) in-memory caches for SQLite `meta`, `site_prefs`, parsed adblock allowlists, compiled content-blocker JSON, and disk-scanned UserScripts/UserStyles (zero SQLite queries during `header-line` redisplay); throttled `estimatedProgress`-only `nav-changed` event bursts on macOS and Linux (120 ms minimum interval while still emitting URL/loading/history transitions immediately); skipped redundant native `set-color-scheme`/`set-user-scripts` RPCs and post-load re-syncs; made `*Browser Tabs*` refreshes FFI/SQLite-free and debounced during native event bursts; deferred `auth-source-search` out of the `egfx` pipe process filter; and switched Windows WebView2 adblock interception to targeted per-domain `AddWebResourceRequestedFilter` patterns while skipping `get_Source` COM calls when no site allowlist is active.
- Windows Edge WebView2: fixed swapped `ICoreWebView2Vtbl` `DocumentTitle` / `DocumentTitleChanged` slots, rejected multi-method COM infrastructure IIDs (`IMarshal`, `IInspectable`, `IDispatch`, `IAgileObject`, etc.) in `QueryInterface`, and bridged Emacs Windows GUI/Lisp threads with `AttachThreadInput` during focus transfers.
