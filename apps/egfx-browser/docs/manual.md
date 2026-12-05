# egfx-browser Manual

## Opening Pages & Smart Omnibar

- `M-x egfx-browser-open` (`t`) and `M-x egfx-browser-goto` (`o`) open a unified `completing-read` Omnibar aggregating:
  - Open browser buffers (`[OPEN]` — selecting one switches directly to that buffer)
  - Bookmarks (`[★]` with folder and tags)
  - Frecency-ranked browsing history (`[HIST]`)
  - Search engine prefixes (`[SEARCH]`)
- Supported targets: explicit URLs (`https://`, `http://`, `file://`, `about:`, `data:`), local file paths, bare domains (`example.com`, `localhost:3000`), search prefixes (`g emacs`, `gh egfx`, `w Emacs`, `mdn fetch`, `ddg query`, `b query` via `egfx-browser-search-engines`), or plain search queries (`egfx-browser-search-url-format`).
- `M-x egfx-browser-open-background` (`T`) creates a lazy background browser buffer without switching windows; its native WebView mounts automatically when the buffer is first displayed.
- `M-x egfx-browser-open-private` (`E`) opens an ephemeral private (incognito) browser buffer backed by non-persistent OS storage that writes nothing to SQLite history, zoom preferences, permissions, downloads, undo-close, or saved sessions.
- `M-x egfx-browser-open-in-profile` opens a page isolated to a named profile (such as `"work"` or `"dev"`).
- `(egfx-browser-open-html HTML :title TITLE :base-url BASE-URL)` renders an in-memory HTML document directly in a new browser buffer.
- Clicking a `target="_blank"` link opens a new `egfx-browser` buffer (in the foreground by default, or in the background when `egfx-browser-new-window-in-background` is non-nil).
- Middle-clicking or `Cmd+Click` (macOS) / `Ctrl+Click` (Linux and Windows) on a link opens the target URL in a background browser buffer.

## Seamless Focus & Passthrough

- **Unified browsing by default (`egfx-browser-auto-focus`)**: All `egfx-browser-mode` shortcuts (`f`, `F`, `o`, `j`, `k`, `/`, `d`, `R`, `e`, `q`), Emacs navigation (`C-n`/`C-p`/`C-v`/`M-v`/`M-<`/`M->`), macOS browser chords (`s-l`, `s-r`, `s-f`, `s-t`, `s-w`, `s-[`, `s-]`, `s-c`), and Emacs commands (`C-x o`, `C-x b`, `M-x`, and all user `C-c <letter>` bindings) work directly. Trackpad smooth scrolling, link hovering, clicking links, and dragging to select text work natively without trapping keyboard focus; copy mouse selections directly with `M-w` or `s-c`.
- **Automatic input focus (`INPUT`)**: Clicking an `<input>`, `<textarea>`, `[contenteditable]`, `<select>`, or embedded `<iframe>`—or focusing one via `f` / `G i` / `M-i`—automatically hands OS focus and native IME composition to the WebView (`Cmd+C/V/X/A/Z` on macOS; `Ctrl+C/V/X/A/Z/Y` on Windows). Clicking outside the field, navigating to a new page, or pressing `ESC` / `C-g` blurs the input and returns seamlessly to browsing. Unsolicited page-load `<input autofocus>` never hijacks focus.
- **Automatic chord escape & explicit passthrough (`C-z`)**: Pressing Emacs command chords (`M-x`, `C-x`, `C-c`, `C-h`) or macOS chrome chords (`Cmd+L/R/F/T/W/[/]`) inside an input automatically executes them in Emacs without an extra `ESC`. For sites with their own single-key shortcuts (e.g. GitHub `?`/`.`/`t`, Figma, Notion, web games), press `C-z` (`egfx-browser-toggle-passthrough`) to forward all single keys to the page until `ESC` or `C-g`; press `C-c ;` or click `≡` in the `header-line` to open the browser menu even while in passthrough or inside an input.

## Clickable Header Line & Status Indicators

Each browser buffer renders a compact, clickable `header-line` while keeping your Emacs `mode-line` intact. Clicking any segment selects the window and invokes the corresponding command:

- `INPUT` / `PASS` / `BG` / `SUSP` (shown only when active, keeping normal browsing chrome clutter-free): Click to exit input/passthrough (`egfx-browser-focus-emacs`) or wake a suspended/lazy tab (`egfx-browser-reload`).
- `≡`: Click to open the interactive `transient` command menu (`egfx-browser-menu`, also on `?` and `C-c ;`).
- `←` `→` `↻` (or loading percentage): Back, forward, and reload/stop buttons.
- `PRIV` / `[profile]`: Shown for ephemeral private tabs or tabs belonging to a non-default profile.
- `PIN`: Shown on pinned tabs; click to unpin (`x`).
- `AD-OFF`: Shown when content blocking is paused on the current site; click to resume (`A`).
- `READ`: Shown when distraction-free Reader Mode is active; click or press `R` to exit.
- `★` / `☆`: Bookmark status indicator; click to toggle bookmark (`b`).
- Security / error warnings: `!HTTP`, `!TLS`, `!CRASH`, `!ERR` — click to open `*egfx-browser-info*` (`I`).
- Audio status: `♪` (playing) or `✕♪` (muted) — click to toggle mute (`m`).
- Title & URL: Click to edit the current URL (`O`). Hovering over a link temporarily replaces the URL segment with `↗ <target-url>`.
- `[120%]`: Per-origin zoom level (shown when not 100%) — click to reset to 100% (`0`).
- `[/query 3/17]` (plus `Aa` when case-sensitive): Active in-page find counter — click for next match (`N`).
- `↓1 45%`: Active download progress — click to open `*Browser Downloads*` (`D`).

## Keybindings (`egfx-browser-mode`) & Interactive Command Menu (`?`)

`egfx-browser-mode` keeps only high-frequency daily keys on the top-level keymap, never binds user-reserved `C-c <letter>` sequences, and puts all 35+ commands (with live dark-mode, adblock, mute, pin, zoom, profile, and passthrough indicators) one keypress away inside the built-in `transient` command menu (`?`, `C-c ;`, or clicking `≡` in the `header-line`; `h` / `C-h m` shows standard `describe-mode` help). By default on GUI frames, `egfx-browser-menu-display` floats the menu in a centered `child-frame` over the page so playing videos and layouts never shrink or reflow; set `egfx-browser-menu-display` to `'side-window` to use Emacs's default bottom side window instead.

| Key | Command | Description |
| --- | --- | --- |
| `?`, `C-c ;` | `egfx-browser-menu` | Open interactive `transient` command menu with live state |
| `h` | `describe-mode` | Show full Emacs mode documentation |
| `C-z` | `egfx-browser-toggle-passthrough` | Forward raw single keys to web apps like GitHub / Figma (`ESC` exits) |
| `o` | `egfx-browser-goto` | Navigate current buffer via Omnibar |
| `O`, `s-l` | `egfx-browser-edit-url` | Edit current URL in the minibuffer |
| `t`, `s-t` | `egfx-browser-open` | Open a new browser buffer via Omnibar (or switch to open tab) |
| `T` | `egfx-browser-open-background` | Open a new lazy background browser buffer |
| `l`, `M-<left>`, `s-[` | `egfx-browser-back` | Go back in history |
| `r`, `M-<right>`, `s-]` | `egfx-browser-forward` | Go forward in history |
| `g`, `s-r` (`C-u g`, `s-R`) | `egfx-browser-reload` | Reload page, wake suspended tab, or retry (`C-u g` / `s-R` hard-reloads bypassing HTTP cache) |
| `[[` / `]]` | `egfx-browser-prev-page` / `next-page` | Follow previous / next pagination link |
| `b` / `B` | `egfx-browser-bookmark-toggle` / `bookmarks` | Toggle bookmark (`C-u b` edits) / open `*Browser Bookmarks*` |
| `H` / `D` | `egfx-browser-history` / `downloads` | Open `*Browser History*` / `*Browser Downloads*` |
| `u`, `s-T` | `egfx-browser-undo-close` | Reopen the most recently closed browser tab |
| `q`, `s-w` | `egfx-browser-close` | Close current browser tab |
| `n`, `j`, `C-n`, `<down>` / `p`, `k`, `C-p`, `<up>` | `egfx-browser-scroll-down` / `up` | Scroll page or active SPA container vertically |
| `C-b`, `<left>` / `C-f`, `<right>` | `egfx-browser-scroll-left` / `right` | Scroll page or active SPA container horizontally |
| `SPC`, `C-v`, `<next>` / `DEL`, `S-SPC`, `M-v`, `<prior>` | `egfx-browser-scroll-page-down` / `up` | Scroll by one viewport page |
| `<`, `M-<` / `>`, `M->` | `egfx-browser-scroll-top` / `bottom` | Jump to top / bottom of page or active container |
| `f` / `F` | `egfx-browser-hint-follow` / `follow-background` | Keyboard Link Hints (click/focus or open in background) |
| `M-i` | `egfx-browser-focus-input` | Focus primary visible text input for typing |
| `y y` / `y f` / `y s` | `copy-url` / `hint-yank` / `copy-selection` | Copy current URL, hinted link URL, or page selection |
| `y l` / `y o` / `y m` | `org-store-link` / `clip-org` / `clip-markdown` | Store Org link or clip selection/article as Org / Markdown |
| `+`, `=`, `s-=` / `-`, `s--` / `0`, `s-0` | `egfx-browser-zoom-in` / `out` / `reset` | Adjust or reset zoom (persisted per origin) |
| `/`, `C-s`, `s-f` / `C-r` | `egfx-browser-find` / `find-backward` | Search text forward / backward in page with match counts |
| `N` / `P` | `egfx-browser-find-next` / `previous` | Jump to next / previous match |
| `C-g` | `egfx-browser-quit-or-clear-find` | Clear active search highlight or web focus, else `keyboard-quit` |
| `d` | `egfx-browser-dark-mode-toggle` | Toggle dark mode for current site (`C-u d` cycles global) |
| `R` | `egfx-browser-reader-mode` | Toggle in-place Reader Mode (`C-u R` opens in Emacs buffer) |
| `e`, `C-c C-e` | `egfx-browser-edit-field` | Edit active/primary web textarea or input in an Emacs buffer |
| `C-c C-o` / `C-c C-l` | `egfx-browser-clip-org` / `org-store-link` | Clip page/selection as Org / store Org link |
| `<f12>` | `egfx-browser-devtools` | Open native DevTools or `*Browser Console*` |
| `w` / `M-w`, `s-c` | `egfx-browser-copy-url` / `copy-selection` | Copy URL or selected page text to kill ring |
| `&` | `egfx-browser-open-external` | Open current URL in external system browser |

All additional features—private tabs (`? E`), tab overview & switching (`? v` / `? V`), pin / suspend / duplicate / close-all (`? x` / `? Z` / `? 2` / `? Q`), named sessions (`? M`), audio mute (`? m`), adblock & privacy/profile/proxy (`? a` / `? A` / `? U` / `? X`), print / PDF / screenshot / save HTML / view source / Console REPL / UserScripts / page info (`? p` / `? P` / `? s` / `? h` / `? G` / `? C` / `? c u` / `? K`)—are immediately discoverable and runnable from `?` (`egfx-browser-menu`).

## Bookmarks, History & SQLite Persistence

When Emacs 29.1+ is built with native SQLite support (`sqlite-available-p`), `egfx-browser` persists browsing history, bookmarks, per-origin zoom and permissions, finished downloads, and named tab sessions in `<egfx-browser-profile-directory>/browser.sqlite` (WAL mode) with zero external packages. If SQLite is unavailable, it automatically degrades to an in-memory store for the session.

### Bookmarks (`*Browser Bookmarks*`, `B`)

Press `b` in any browser buffer to bookmark or remove the current page, or `C-u b` (`M-x egfx-browser-bookmark-add`) to set title, folder, comma-separated tags, and notes.

| Key | Command | Description |
| --- | --- | --- |
| `RET`, `o` | `egfx-browser-bookmark-open-at-point` | Open bookmark (`C-u` opens in other window) |
| `T` | `egfx-browser-bookmark-open-background-at-point` | Open bookmark in a lazy background tab |
| `j` / `k` | `next-line` / `previous-line` | Move cursor down / up |
| `e` | `egfx-browser-bookmark-edit-at-point` | Edit bookmark title, folder, tags, and notes |
| `d` | `egfx-browser-bookmark-delete-at-point` | Delete bookmark |
| `w` | `egfx-browser-bookmark-copy-url-at-point` | Copy bookmark URL to kill ring |
| `s`, `/` | `egfx-browser-bookmarks-filter` | Filter rows by substring (empty clears filter) |
| `I` | `egfx-browser-bookmarks-import-html` | Import standard Netscape HTML bookmarks (Chrome/Firefox/Safari) |
| `E` | `egfx-browser-bookmarks-export-html` | Export bookmarks to standard Netscape HTML |

### History (`*Browser History*`, `H`)

| Key | Command | Description |
| --- | --- | --- |
| `RET`, `o` | `egfx-browser-history-open-at-point` | Open history URL (`C-u` opens in other window) |
| `T` | `egfx-browser-history-open-background-at-point` | Open history URL in a lazy background tab |
| `j` / `k` | `next-line` / `previous-line` | Move cursor down / up |
| `d` | `egfx-browser-history-delete-at-point` | Delete single history entry |
| `w` | `egfx-browser-history-copy-url-at-point` | Copy URL to kill ring |
| `s`, `/` | `egfx-browser-history-filter` | Filter history by URL or title substring |
| `C` | `egfx-browser-history-clear` | Clear all history, last 1/7 days, or a specific domain |

## Tabs, Hibernation & Sessions

- **Closed-tab undo stack (`u`)**: Closing any browser buffer saves its URL, title, zoom, pin state, and scroll position (up to `egfx-browser-closed-tabs-max` entries) so `egfx-browser-undo-close` restores tabs in LIFO order.
- **Pinning (`x`)**: Pinned tabs display `PIN` in the `header-line` and are skipped by `egfx-browser-close-all` (`Q`) unless invoked with a prefix argument (`C-u Q`), and are exempt from idle auto-suspension.
- **Tab suspension (`z` / idle auto-suspend)**: `egfx-browser-suspend` destroys the native WebView process to reclaim RAM while retaining URL, title, zoom, and scroll offset. Press `g` (or click `SUSP`, or switch away and back) to wake and remount. Setting `egfx-browser-auto-suspend-minutes` to a positive integer automatically suspends hidden, non-pinned, silent tabs after the idle threshold.
- **Named sessions**: Save the current set of open tabs with `M-x egfx-browser-session-save` (defaults to `"default"`), restore with `M-x egfx-browser-session-restore` (only the active tab mounts immediately; all other tabs restore lazily until first displayed), inspect names via `egfx-browser-session-list`, and remove via `M-x egfx-browser-session-delete`. When `egfx-browser-auto-save-session` is non-nil, open tabs are automatically saved to `"default"` on Emacs exit.

### Tab Overview (`*Browser Tabs*`, `v`)

| Key | Command | Description |
| --- | --- | --- |
| `RET`, `o` | `egfx-browser-tab-switch-at-point` | Switch to tab buffer |
| `j` / `k` | `next-line` / `previous-line` | Move cursor down / up |
| `z` | `egfx-browser-tab-suspend-at-point` | Suspend tab to release native WebView memory |
| `x` | `egfx-browser-tab-pin-at-point` | Toggle pinned state |
| `m` | `egfx-browser-tab-mute-at-point` | Toggle audio mute |
| `d` | `egfx-browser-tab-close-at-point` | Close tab |
| `u` | `egfx-browser-undo-close` | Reopen most recently closed tab |
| `S` | `egfx-browser-session-save` | Save open tabs as a named session |
| `R` | `egfx-browser-session-restore` | Restore a saved session lazily |

## Downloads (`egfx-browser-downloads-mode`)

Downloads triggered from web pages save automatically into `egfx-browser-download-directory` with automatic collision-safe naming (`file (1).ext`), and completed records persist across restarts in `browser.sqlite`. Press `D` or run `M-x egfx-browser-downloads` to open `*Browser Downloads*`:

| Key | Command | Description |
| --- | --- | --- |
| `RET`, `o` | `egfx-browser-download-open` | Open the downloaded file in Emacs |
| `j` / `k` | `next-line` / `previous-line` | Move cursor down / up |
| `d` | `egfx-browser-download-dired` | Open Dired on the containing directory at the file |
| `x` | `egfx-browser-download-cancel-at-point` | Cancel an active download |
| `c` | `egfx-browser-download-clear` | Clear finished (completed, failed, canceled) entries |

## Privacy, Multi-Profile, Content Blocking, Data Cleanup & Network

- **Private / Incognito mode (`E`, `M-x egfx-browser-open-private`)**: Uses non-persistent OS WebView storage (macOS `[WKWebsiteDataStore nonPersistentDataStore]`, Linux `webkit_website_data_manager_new_ephemeral`, Windows WebView2 `IsInPrivateModeEnabled`). Private tabs display `PRIV` in the `header-line`, propagate private mode to child popups/background links, and never persist history, per-origin zoom, site permissions, finished downloads, undo-close snapshots, or sessions.
- **Multi-profile isolation**: `"default"` maps to `egfx-browser-profile-directory`, while additional named profiles (created via `M-x egfx-browser-profile-create`) live under `egfx-browser-profiles-root` with separate OS WebView cookie/storage partitions and separate `browser.sqlite` databases. Switch active profiles with `M-x egfx-browser-profile-switch`, open a single isolated tab with `M-x egfx-browser-open-in-profile`, list profiles via `egfx-browser-profile-list`, and remove unused profiles with `M-x egfx-browser-profile-delete`.
- **Native content blocking (Adblock / Tracker blocking)**: Enabled by default (`egfx-browser-adblock-enabled`) with a curated built-in tracker/ad domain list plus `egfx-browser-adblock-custom-rules` and imported EasyList or hosts files (`M-x egfx-browser-adblock-import-file`). Compiles to native WebKit bytecode on macOS (`WKContentRuleListStore`) and Linux (`WebKitUserContentFilterStore`), and filters requests natively in Windows WebView2 (`WebResourceRequested`). Pause or resume per site with `A` (`egfx-browser-adblock-toggle-site`), toggle globally with `M-x egfx-browser-adblock-toggle`, or query via `egfx-browser-adblock-status`.
- **Clear browsing data & site cookies**: Press `X` (`M-x egfx-browser-clear-data`) to clear selected scopes (`all`, `history`, `cookies`, `cache`, `storage`, `downloads`, `permissions`, `zoom`) across a chosen time range (`all`, `hour`, `day`, `week`) in both SQLite and native WebView storage. Run `M-x egfx-browser-site-cookies` to inspect visible cookies and Web Storage counts for the current page.
- **User-Agent & Proxy switching**: Press `U` (in `?` menu, `M-x egfx-browser-set-user-agent`) to pick a desktop/mobile preset (`egfx-browser-user-agent-presets`) or enter a custom string (pass `C-u` to apply globally and update `egfx-browser-user-agent`). Switching User-Agent or upgrading the engine automatically invalidates stale HTTP disk/memory cache (preserving cookies, storage, and logins) and hard-reloads without manual cache cleanup. Run `M-x egfx-browser-set-proxy` (or set `egfx-browser-proxy`) to route new views through `"direct"`, `http://host:port`, `https://host:port`, or `socks5://host:port` (native support on macOS 14+, Linux WebKitGTK, and Windows WebView2).

## Keyboard Link Hints, Page Enhancement, Export & DevTools

- **Link Hints (`f`, `F`, `y f`)**: `f` (`egfx-browser-hint-follow`) overlays shortest prefix-free labels (from `egfx-browser-hint-chars`, including open Shadow DOM elements) over every visible clickable or editable element; type a label to activate immediately (inputs automatically focus for typing), `DEL` edits the prefix, `RET` activates the first match, and `ESC`/`C-g` or any unused letter cancels cleanly without leaking into other browser commands. Scrolling updates badge coordinates live via `requestAnimationFrame` (or dismisses hints when `egfx-browser-hints-on-scroll` is `cancel`), and clicking the page dismisses hints automatically. `F` opens the chosen link in a lazy background buffer, `y f` copies the target URL to the kill ring, `G i` / `M-i` focuses the primary visible input field, and `[[` / `]]` follows previous/next pagination links matching `egfx-browser-prev-page-patterns` / `egfx-browser-next-page-patterns`.
- **UserScripts & UserStyles**: Configure inline rules via `egfx-browser-userscripts` / `egfx-browser-userstyles` (`M-x egfx-browser-userscript-add` / `egfx-browser-userstyle-add`), or place `*.user.js` / `*.user.css` files with standard `@name` / `@match` / `@exclude` / `@run-at` headers inside `egfx-browser-userscripts-directory`. Compiled bundles inject natively at `document-start` and `document-end` across macOS (`WKUserScript`), Linux (`WebKitUserScript`), and Windows (`AddScriptToExecuteOnDocumentCreated`). Inspect with `C-c C-u` / `G u` (`M-x egfx-browser-userscripts`) and refresh with `M-x egfx-browser-userscripts-reload`.
- **Adaptive Dark Mode (`d`)**: Controlled by `egfx-browser-dark-mode` (`auto` follows the current Emacs frame theme polarity, `always` forces dark, `never` disables). Signals native OS `prefers-color-scheme` (macOS `NSAppearance`, Windows `PreferredColorScheme`) and, when `egfx-browser-dark-mode-stylesheet` is non-nil, applies a fixed-layout-safe semantic dark stylesheet (avoiding root CSS `filter` inversions so `position: fixed` headers, media, and hints stay intact) to pages that do not already render dark backgrounds. Press `d` (`egfx-browser-dark-mode-toggle`) to override dark mode per origin (persisted in SQLite for standard tabs), or `C-u d` to cycle the global mode.
- **Reader Mode (`R`)**: `egfx-browser-reader-mode` extracts the main article content and renders a clean, theme-matched reader overlay inside the page (press `R` again to restore the original page without reloading). Pass a prefix argument (`C-u R`) to read the extracted article directly in a native Emacs buffer with clickable links.
- **Print, PDF Export & Screenshots**: `C-c C-p` (`egfx-browser-print`) opens the native print dialog; `G p` (`egfx-browser-export-pdf`) renders a native PDF (`createPDFWithConfiguration:` on macOS, `WebKitPrintOperation` on Linux, `ICoreWebView2_7::PrintToPdf` on Windows); `C-c C-s` / `G S` (`egfx-browser-screenshot`) saves a viewport PNG (or full-page PNG with `C-u`); `C-c C-f` (`egfx-browser-save-page`) writes the page HTML to disk.
- **DevTools, Console REPL & View Source**: `<f12>` / `G d` (`egfx-browser-devtools`) opens the native Chromium DevTools window on Windows, WebKit Web Inspector on Linux, and enables Safari Web Inspector (`isInspectable`) alongside `*Browser Console*` on macOS. `C-c C-d` / `G c` (`egfx-browser-console`) opens `*Browser Console*` (`egfx-browser-console-mode`), streaming live `console.log/info/warn/error/debug` and uncaught page errors (capped by `egfx-browser-console-max-entries`) with `e`/`RET` JS REPL evaluation (`egfx-browser-console-eval`), `/` filtering (`egfx-browser-console-filter`), and `c` clearing (`egfx-browser-console-clear`). Press `s` (`egfx-browser-view-source`) to inspect page HTML in `html-mode` (`C-u s` for live serialized DOM).

## Emacs Ecosystem Integration

- **`browse-url` routing**: Run `M-x egfx-browser-browse-url-install` (or set `browse-url-browser-function` to `#'egfx-browser-browse-url`; pass `C-u` to restore). Configure `egfx-browser-browse-url-rules` as an ordered alist of `(REGEXP . ACTION)` where `ACTION` is `egfx-browser`, `background`, `private`, `external` (via `egfx-browser-browse-url-fallback`, never recursing), `(:profile "work")`, or a custom function; unmatched URLs follow `egfx-browser-browse-url-default-action`. In TTY frames where native WebView hosting is unavailable, `egfx-browser-browse-url` falls back cleanly to the external browser.
- **`bookmark.el` (`C-x r m` / `C-x r b`)**: Every `egfx-browser-mode` buffer configures `bookmark-make-record-function`, allowing Emacs standard `bookmark-set` (`C-x r m`), `bookmark-jump` (`C-x r b`), `bookmark-jump-other-window` (`C-x 4 r b`), and `bookmark-bmenu-list` (`C-x r l`) to store and jump seamlessly across local source files and web pages (reusing already-open matching buffers and honoring saved profiles via `egfx-browser-bookmark-jump`).
- **`org-mode` links & clipping**: Integrates with `org-link-set-parameters` (standard `M-x org-store-link`, plus `C-c C-l` / `y l` via `egfx-browser-org-store-link` and `egfx-browser:` link following). Press `C-c C-o` / `y o` (`egfx-browser-clip-org`) or `C-c C-w` / `y m` (`egfx-browser-clip-markdown`) to clip the active web selection (or full extracted article when nothing is selected or `C-u` is passed) into crisp Org or Markdown format, copied to the kill ring and opened in `*Browser Clip*` (or appended directly to `egfx-browser-clip-org-file`).
- **Edit with Emacs (`e` / `C-c C-e`)**: Pulls the active (or most recently focused / largest visible) `<textarea>`, text `<input>`, or `contenteditable` field from the web page into a full Emacs buffer (`egfx-browser-edit-mode`, using `egfx-browser-edit-default-mode`). Edit with all your Emacs tools, then press `C-c C-c` (`egfx-browser-edit-commit`) to write changes back using React/Vue-compatible native value setters plus `input`/`change` events and optionally refocus the web field (`egfx-browser-edit-focus-web-on-commit`), `C-c C-s` (`egfx-browser-edit-sync`) to push live without closing, or `C-c C-k` (`egfx-browser-edit-abort`) to cancel cleanly.

## File Uploads, Dialogs, Auth, Permissions & Error Recovery

- **File uploads (`<input type="file">`)**: Controlled by `egfx-browser-file-chooser-style` (`native` uses the OS file panel on macOS, Linux, and Windows; `emacs` prompts via Emacs `read-file-name` / `read-directory-name` on macOS and Linux).
- **JavaScript dialogs**: `alert()`, `confirm()`, and `prompt()` are handled asynchronously without blocking Emacs (`alert` logs in the echo area; `confirm` and `prompt` prompt in the minibuffer, or delegate to `egfx-browser-dialog-handler`).
- **HTTP authentication**: Basic and Digest auth challenges query `auth-source-search` first and fall back to minibuffer username/password prompts.
- **Site permissions & per-origin zoom**: Camera, microphone, geolocation, and notification requests honor `egfx-browser-permission-policy` (`ask`, `deny`, or `allow`) with persistent per-origin memory in `browser.sqlite`. Run `M-x egfx-browser-permissions` to inspect remembered decisions and `M-x egfx-browser-reset-permissions` to clear them. Page zoom levels (`+`/`-`/`0`) are likewise remembered per origin and automatically applied when revisiting that origin.
- **Error & crash recovery**: Failed navigations, TLS certificate errors, and terminated renderer processes display a theme-adapted error page with Retry (`g`), Go Back (`l`), and Open Externally (`&`) actions.

## Configuration

- `egfx-browser-home-url`: Default URL when opening with no target.
- `egfx-browser-search-url-format`: Fallback search template containing `%s`.
- `egfx-browser-search-engines`: Alist of `(PREFIX NAME URL-FORMAT)` shortcuts recognized in the Omnibar and navigation commands (`g`, `ddg`, `gh`, `w`, `mdn`, `b` by default).
- `egfx-browser-profile-directory`: Persistent cookie, SQLite (`browser.sqlite`), and site storage directory for the `"default"` profile.
- `egfx-browser-profiles-root`: Parent directory storing named profiles other than `"default"`.
- `egfx-browser-active-profile`: Name of the currently active profile (default `"default"`).
- `egfx-browser-adblock-enabled`: Enable native ad and tracker blocking when non-nil (default `t`).
- `egfx-browser-adblock-custom-rules`: Custom domain, EasyList (`||domain^`), or URL substring rules (`@@` adds exceptions).
- `egfx-browser-adblock-allowlist`: Global list of hostnames where content blocking is paused.
- `egfx-browser-user-agent`: Default User-Agent override for new browser buffers, or `nil` for engine default.
- `egfx-browser-user-agent-presets`: Alist of `(NAME . USER-AGENT)` presets for `egfx-browser-set-user-agent`.
- `egfx-browser-proxy`: Proxy configuration for new views (`nil` OS default, `"direct"`, `http://...`, `https://...`, or `socks5://...`).
- `egfx-browser-download-directory`: Default directory for downloaded files.
- `egfx-browser-new-window-in-background`: Open `target="_blank"` links in background buffers when non-nil.
- `egfx-browser-file-chooser-style`: Choose `native` OS file panels or `emacs` minibuffer file selection for uploads.
- `egfx-browser-permission-policy`: Default policy (`ask`, `deny`, or `allow`) for site permission requests.
- `egfx-browser-dialog-handler`: Optional custom function for JavaScript `alert`, `confirm`, and `prompt` dialogs.
- `egfx-browser-find-case-sensitive`: Default case-sensitivity for in-page search.
- `egfx-browser-zoom-step`: Zoom step per keypress (default `0.1`).
- `egfx-browser-scroll-step`: Vertical scroll step in CSS pixels (default `80`).
- `egfx-browser-closed-tabs-max`: Maximum closed tabs kept in the `egfx-browser-undo-close` stack (default `50`).
- `egfx-browser-auto-save-session`: Automatically save open tabs to the `"default"` session on Emacs exit when non-nil (default `t`).
- `egfx-browser-auto-suspend-minutes`: Idle minutes after which hidden, unpinned, silent tabs automatically suspend, or `nil` to disable (default `nil`).
- `egfx-browser-external-browser-function`: Custom URL opener for `&` (defaults to `browse-url`).
- `egfx-browser-hint-chars`: Alphabet of characters used to generate prefix-free Link Hints labels (default `"sadfjklewcmpgh"`).
- `egfx-browser-hints-on-scroll`: Behavior when scrolling during active Link Hints (`reposition` live via `requestAnimationFrame` or `cancel`, default `reposition`).
- `egfx-browser-auto-focus`: Automatically manage OS keyboard focus based on editable page inputs when non-nil (default `t`).
- `egfx-browser-menu-display`: How `egfx-browser-menu` displays its `transient` popup (`child-frame` floating centered over the frame with zero page/video resize, or `side-window` using Emacs's default bottom side window; default `child-frame`, automatically falling back to `side-window` on TTY frames).
- `egfx-browser-next-page-patterns`: Case-insensitive labels matched by `egfx-browser-next-page` (`]]`).
- `egfx-browser-prev-page-patterns`: Case-insensitive labels matched by `egfx-browser-prev-page` (`[[`).
- `egfx-browser-userscripts`: List of UserScript plists (`:name`, `:match`, `:exclude`, `:run-at`, `:code`, `:file`, `:enabled`).
- `egfx-browser-userstyles`: List of UserStyle plists (`:name`, `:match`, `:exclude`, `:css`, `:file`, `:enabled`).
- `egfx-browser-userscripts-directory`: Directory scanned automatically for `*.user.js` and `*.user.css` files.
- `egfx-browser-dark-mode`: Dark mode policy (`auto`, `always`, or `never`, default `auto`).
- `egfx-browser-dark-mode-stylesheet`: Apply adaptive dark CSS fallback to light-only web pages when non-nil (default `t`).
- `egfx-browser-console-max-entries`: Maximum console log entries retained per browser buffer (default `500`).
- `egfx-browser-browse-url-rules`: Ordered `(REGEXP . ACTION)` routing rules for `egfx-browser-browse-url`.
- `egfx-browser-browse-url-default-action`: Default routing action when no rule matches (default `egfx-browser`).
- `egfx-browser-browse-url-fallback`: External browser function used when routing to `external` (defaults to `egfx-browser-external-browser-function` or `browse-url-default-browser`).
- `egfx-browser-clip-org-file`: Optional Org file path where `egfx-browser-clip-org` appends clipped notes instead of opening a `*Browser Clip*` buffer.
- `egfx-browser-edit-default-mode`: Major mode function (or `(URL-REGEXP . MODE)` alist) used in `egfx-browser-edit-field` editing buffers (default `text-mode`).
- `egfx-browser-edit-focus-web-on-commit`: Hand focus back to the edited web field on `C-c C-c` when non-nil (default `t`).
- `egfx-browser-message-hook`: Abnormal hook receiving `(BUFFER MESSAGE)` for custom messages posted via `window.__egfxBridge.send(...)`.

## Troubleshooting

Run `M-x egfx-browser-doctor` to inspect:

- Whether `egfx` reports `:native-container` ready in the current GUI frame.
- Whether `egfx-browser-webview.{dylib,so,dll}` is built and loaded.
- Which OS WebView engine (`wkwebview`, `webkitgtk`, `webview2`) and capability set are active.
- Whether Emacs built-in SQLite (`browser.sqlite`) or the in-memory fallback is active.

In terminal (TTY) frames or when the native module is absent, `egfx-browser-open` displays a diagnostic buffer with build instructions and still supports `&` (open externally) and `q` (close).
