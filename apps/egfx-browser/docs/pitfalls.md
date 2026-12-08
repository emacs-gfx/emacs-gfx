# egfx-browser Platform & UI Pitfalls

On-demand engineering notes for modifying `apps/egfx-browser/native/`, Dark Reader, Reader Mode, Document PiP, or header-line chrome. Read alongside [architecture.md](architecture.md).

## Native WebView Backends

- **Windows WebView2 environment options & proxy isolation (`native/egfx_webview_win32.c`)**:
  - `ICoreWebView2EnvironmentOptions::get_TargetCompatibleBrowserVersion` must return the detected registry runtime version (or `NULL` for `WebView2Loader.dll`), and `get_Language` must return `NULL` (never `L""`, which breaks `CreateWebViewEnvironmentWithOptionsInternal`).
  - Switching proxy mid-session on the same `userDataFolder` hits `ERROR_INVALID_STATE` (`0x8007139F`); isolate proxy environments into `<profile>\wv2-proxy-<hash>` / `wv2-direct` with retry.
  - Set initial dark background `#181a1b` via `ICoreWebView2Controller2::put_DefaultBackgroundColor` before `put_IsVisible(TRUE)`.
  - Never call profile-wide `ICoreWebView2Profile::put_PreferredColorScheme` per tab (bleeds across sibling tabs); use per-WebView CDP `CallDevToolsProtocolMethod("Emulation.setEmulatedMedia", ...)` gated by `init_scripts_inflight` before the first `Navigate()`.
- **Async callback UAF, COM ownership & `eval-js` normalization (`native/`, `packages/egfx/native/core/egfx_module.c`)**:
  - Guard async JS completion handlers with `wv2_is_live(wv)` / `lx_wv_is_live(wv)`, and keep balanced COM refcounts on `wv->h_env`, `wv->h_ctrl`, and `wv->h_evs[]`.
  - Sanitize invalid UTF-8 with `e_make_utf8_string`, free remaining event arrays on exit, normalize `eval-js` booleans (`CFBooleanGetTypeID` on macOS) and null/JSON (`lx_jsc_val_to_str` on Linux), and route Elisp callbacks via `egfx-browser--invoke-js-callback` + `egfx-browser--flush-pending-callbacks`.
- **Document PiP, native media PiP & user-script bootstrap (`native/egfx_webview_*.{m,c}`)**:
  - **macOS (`egfx_webview_macos.m`)**: explicitly enable `WKPreferences` `allowsPictureInPictureMediaPlayback` and `fullScreenEnabled` (close media presentations on destroy); prepend native flags like `window.__egfxHasDocPip=true;\n` inside `wv->bootstrap_script` rather than a separate `WKUserScript` because `egfx_wv_set_user_scripts` calls `removeAllUserScripts` and only re-adds `bootstrap_script`.
  - **Windows (`egfx_webview_win32.c`)**: built-in `window.documentPictureInPicture` stub throws `InvalidStateError: Internal error: no window`; inject `window.__egfxHasDocPip='override'` and host Document PiP in a `WS_EX_TOPMOST` popup (`EgfxDocPipClass`) with a linked `ICoreWebView2` via deferred `NewWindowRequested`. Avoid `-lgdi32` by handling `WM_ERASEBKGND` with `hbrBackground = NULL`, cast `IDC_ARROW` to `(LPCWSTR)(ULONG_PTR)32512` for `LoadCursorW` under non-UNICODE MinGW, and convert CSS pixels via `GetDpiForWindow` / `AdjustWindowRectExForDpi`.
  - **Linux (`egfx_webview_linux.c`)**: host Document PiP in a `gtk_window_set_keep_above` `GtkWindow` backed by `webkit_web_view_new_with_related_view` and dispatch `pagehide` on close so sites restore moved DOM nodes cleanly.
- **macOS selection, attached Web Inspector layout & local dylib rebuilds**:
  - `WKWebView` clears non-editable selections on focus loss; preserve passive selections via `window.blur` + 25 ms timer fallback.
  - Native macOS Web Inspector (`developerExtrasEnabled` + `_WKInspector`) attaches `WKInspectorWKWebView` as a sibling subview inside `EgfxClipView`: `egfx_wv_resize` and full-page snapshot restore must route through `egfx_macos_sync_layout` (never unconditionally assigning `wv->webview.frame = parent.bounds`), clamp sibling overflow when `EgfxClipView` shrinks, mount a topmost `EgfxInspectorSplitterView` (10 pt seam hit strip straddling page and inspector, since WebKit's `#docked-resizer` is only 3 px inside the inspector edge) synced via `NSViewFrameDidChangeNotification` that writes final dimensions back via `InspectorFrontendHost.setAttachedWindowWidth/Height`, sync `NSAppearance`, route `Cmd+C/V/X/A/Z`, `F12`, and docked `C-g`/`C-x`/`M-x` via an on-demand local key monitor only while an inspector is active, and close `_inspector` in `egfx_wv_destroy`.
  - Always rebuild `apps/egfx-browser/native/egfx-browser-webview.dylib` inside the main checkout before asking the user to test.

## Injected UI, Dark Mode, Reader Mode & Chrome

- **Dark Reader & fast suspend/resume (`native/egfx_webview_scripts.h`, `lisp/egfx-browser-enhance.el`)**:
  - Add `class="darkreader"` (not `.darkreader--*`) to injected UI `<style>` tags so Dark Reader skips them and does not strip them on theme removal.
  - `drSuspend()`/`drResume()` must toggle `.disabled` across `document`, open `shadowRoot`s (`collectDrRoots()`), and `#__darkreader` `adoptedStyleSheets` (skipping `__egfx_*` bridge styles) with `MutationObserver` guards while light.
  - Wrap on-demand `darkreader.js` in `(function(define,module,exports){...}).call(window,void 0,void 0,void 0)` to prevent AMD/RequireJS UMD hijacking; freeze transitions for 2 rAFs (`freezeTransitions`) and coordinate native `set-color-scheme` with `applyDarkMode` so controls and `body` flip on the same frame.
  - Only activate dark scrollbar injection (`setDarkScrollbar`) when dark mode actually activates (`color-scheme:dark!important;` without inherited `scrollbar-color`).
- **Reader Mode & CJK narrow header-line (`lisp/egfx-browser-enhance.el`, `lisp/egfx-browser-app.el`)**:
  - Strip visually hidden nodes (`display:none`, `visibility:hidden/collapse`, `opacity:0`, `[hidden]`, `[aria-hidden="true"]`, 1–2 px `position:absolute/fixed` `overflow:hidden` `.sr-only` boxes) via live `getComputedStyle` before applying `position:static!important`.
  - Avoid `:overline` on `header-line` items mixing 22 px SVGs with text (creates 1 px step artifacts); test compact header width budgets under `LC_ALL=zh_CN.UTF-8` where East Asian Ambiguous glyphs (`←`, `→`, `…`, `☆`, `≡`) occupy 2 columns.
- **PiP reparenting, asset lookup, favicons & echo notifications**:
  - In `egfx-browser-pip-frame`, vacate every non-PiP window from `(get-buffer-window-list buf nil t)` so native WebViews reparent cleanly across splits, and place `[Dock] [Mute]` on the left of the PiP mode-line with a `(window-width)`-fitted title.
  - `egfx-browser--package-root` must resolve symlinks and sibling `straight/repos/<pkg>/` directories for `assets/darkreader.js`.
  - `egfx-browser--favicon-detect-bytes` must strip UTF-8 BOM, XML decl, `<!-- ... -->` comments, and DOCTYPE before matching `<svg>`, supersede speculative `/favicon.ico` with explicit `<link rel="icon">`, forward `egfx-browser-proxy`, and fall back to in-WebView `fetchFavicon`.
  - Route async status notifications through `egfx-browser--notify` (3 s auto-clear + immediate clear on `egfx:click:` without clobbering active minibuffers, Link Hints, or foreign messages).
- **macOS NS `child-frame` hide-and-reuse (avoid `delete-frame` on popup dismiss)**: Trigger: when creating or maintaining floating `child-frame` overlays in `egfx-browser` (`lisp/egfx-browser-popup.el`, `lisp/egfx-browser-hub.el`, `lisp/egfx-browser-menu.el`, inspector cards). On macOS NS Emacs, calling `(delete-frame frame t)` synchronously during `C-g` `unwind-protect` teardown triggers `EXC_BAD_ACCESS` in `-[EmacsWindow dealloc] -> -[NSCGSWindow setContentLayer:] -> CA::Layer::property_did_change`. Always dismiss via `egfx-browser--popup-hide-frame` (`(make-frame-invisible frame t)`) and reuse the live hidden child frame (`set-window-dedicated-p` to `nil` before rebinding the buffer; `egfx--detect-child-frame-occlusion` ignores invisible frames automatically), preventing the crash and keeping reopen latency < 10 ms.
- **Windows GUI screenshot scripts**: read `(frame-parameter nil 'window-id)` directly as the `PrintWindow` HWND rather than matching window titles or launcher PIDs.
