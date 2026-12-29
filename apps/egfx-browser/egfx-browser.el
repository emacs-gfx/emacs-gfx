;;; egfx-browser.el --- Cross-platform native WebView browser for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.8.34
;; Package-Requires: ((emacs "29.1") (egfx "0.2.32") (egaf "0.1.26"))
;; Keywords: hypermedia, web, tools
;; URL: https://github.com/emacs-gfx/egfx-browser

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Cross-platform native GUI web browser inside GNU Emacs 29.1+.
;;
;; Mounts each operating system's built-in multi-process WebView directly
;; inside an Emacs window through `egfx''s GPU-less native container host:
;; - macOS:   `WKWebView' (`WebKit.framework')
;; - Linux:   `WebKitGTK' (`libwebkit2gtk-4.1.so.0' via runtime `dlopen')
;; - Windows: Edge `WebView2' (pure C COM + runtime discovery)
;;
;; Each web page lives in its own Emacs buffer with a clickable compact
;; `header-line' (leaving the user's `mode-line' intact), Emacs-first
;; keyboard navigation, seamless native OS IME / hardware video / smooth
;; scrolling in web focus mode, instant escape back to Emacs via `ESC' or
;; `C-g', built-in Emacs 29 SQLite persistence (history with frecency,
;; bookmarks with Netscape HTML import/export, per-origin zoom and
;; permissions, downloads, and named sessions), a smart `completing-read'
;; Omnibar with multi-engine search prefixes, closed-tab undo, tab pinning
;; and hibernation, lazy session restoration, file uploads, counted in-page
;; find, hover URL previews, error/crash recovery pages, HTTP auth, async
;; JavaScript dialogs, audio mute control, ephemeral private mode, named
;; multi-profile isolation, native content blocking, keyboard Link Hints,
;; UserScripts/UserStyles, adaptive dark mode, Reader Mode, native print / PDF
;; export / PNG screenshots, DevTools, live Console REPL, View Source, and
;; deep Emacs ecosystem integration (`browse-url' routing, `bookmark.el',
;; `org-mode' link storage & Org/Markdown clipping, and Edit with Emacs).
;;
;; Public API
;;
;; Load this package with (require 'egfx-browser) after adding this repository
;; and `egfx' to `load-path'.  Only the interfaces listed below are supported
;; for use by other packages.  All unlisted symbols and implementation
;; features are internal, including names without a double hyphen.  Do not
;; require files below lisp/ from consumers.  This Commentary is the
;; authoritative export list; implementations and precise docstrings remain
;; beside their definitions, and docs/manual.md contains workflows.
;;
;; --- Configuration, Diagnostics & Modes ---
;;
;; Error: egfx-browser-error
;; Root error signaled when an `egfx-browser' operation fails.
;;
;; Variable: egfx-browser-home-url
;; Default URL opened by `egfx-browser' and by `egfx-browser-open' with no target (defaults to built-in offline `"about:start"').
;;
;; Variable: egfx-browser-prewarm-new-tab
;; When non-nil, pre-warm one idle `about:start' WebView behind the active tab for instant zero-flash new tabs.
;;
;; Variable: egfx-browser-search-url-format
;; URL template containing `%s' used when navigating to a plain search query.
;;
;; Variable: egfx-browser-search-engines
;; Alist of search engine shortcut prefixes `(PREFIX NAME URL-FORMAT)'.
;;
;; Variable: egfx-browser-profile-directory
;; Local directory storing persistent cookies, SQLite data, and site storage.
;;
;; Variable: egfx-browser-profiles-root
;; Parent directory storing named `egfx-browser' profiles other than "default".
;;
;; Variable: egfx-browser-active-profile
;; Name of the currently active `egfx-browser' profile.
;;
;; Variable: egfx-browser-persist-settings
;; When non-nil, persist interactive global settings across Emacs sessions.
;;
;; Variable: egfx-browser-cookie-import-browser
;; Default desktop browser (`auto', `chrome', `arc', `edge', `brave', etc.) for cookie import.
;;
;; Variable: egfx-browser-cookie-import-profile
;; Default source profile name (e.g. "Default") when importing desktop browser cookies.
;;
;; Variable: egfx-browser-cookie-sync-domains
;; List of root domains synced together by `egfx-browser-sync-domain-cookies'.
;;
;; Variable: egfx-browser-import-browser-directories
;; Optional alist `(BROWSER . DIRECTORY)' overriding external browser data or portable profile paths.
;;
;; Variable: egfx-browser-password-sources
;; Ordered credential sources (`vault' and `auth-source') consulted by `egfx-browser-password-fill'.
;;
;; Variable: egfx-browser-password-offer-save
;; When non-nil, offer a non-blocking Save/Update prompt on web login submissions.
;;
;; Variable: egfx-browser-password-clipboard-clear-seconds
;; Seconds before copied passwords or TOTP codes are scrubbed from clipboard (or nil).
;;
;; Variable: egfx-browser-password-default-length
;; Default character length used by `egfx-browser-password-generate'.
;;
;; Variable: egfx-browser-sync-auto-interval
;; Seconds between background E2EE cross-device sync cycles when enabled (or nil).
;;
;; Variable: egfx-browser-sync-cookie-domains
;; Optional list of root domains whose `OriginVault' login cookies roam via E2EE Sync.
;;
;; Variable: egfx-browser-adblock-enabled
;; When non-nil, enable native content blocking for ads and trackers.
;;
;; Variable: egfx-browser-adblock-custom-rules
;; List of custom content-blocking rules (domains, EasyList, or URL paths).
;;
;; Variable: egfx-browser-adblock-allowlist
;; List of hostnames where `egfx-browser' content blocking is paused.
;;
;; Variable: egfx-browser-user-agent
;; Default User-Agent override for new browser buffers, or nil for default.
;;
;; Variable: egfx-browser-user-agent-presets
;; Alist of `(NAME . USER-AGENT-STRING)' presets for `egfx-browser-set-user-agent'.
;;
;; Variable: egfx-browser-site-rules
;; Declarative per-site policy alist `(DOMAIN-OR-HOST . PLIST)' (`:user-agent', `:passthrough').
;;
;; Variable: egfx-browser-proxy
;; Optional proxy URL ("direct", http://..., socks5://...) for new views.
;;
;; Variable: egfx-browser-download-directory
;; Default directory where `egfx-browser' saves downloaded files.
;;
;; Variable: egfx-browser-download-open-action
;; Default action when opening a downloaded file (`system', `smart', `reveal', or `emacs').
;;
;; Variable: egfx-browser-new-window-in-background
;; When non-nil, open `target="_blank"' links in background browser buffers.
;;
;; Variable: egfx-browser-file-chooser-style
;; Dialog style (`auto', `native', or `emacs') used for web file uploads.
;;
;; Variable: egfx-browser-omnibar-style
;; Prompt interface (`popup' or `minibuffer') used by `egfx-browser-goto' (`o'), `egfx-browser-open' (`O'), and `egfx-browser-edit-url'.
;;
;; Variable: egfx-browser-permission-policy
;; Default policy (`ask', `deny', or `allow') for web site permission requests.
;;
;; Variable: egfx-browser-dialog-handler
;; Optional custom handler for JavaScript `alert', `confirm', and `prompt'.
;;
;; Variable: egfx-browser-find-case-sensitive
;; When non-nil, in-page find defaults to case-sensitive matching.
;;
;; Variable: egfx-browser-chrome-layout
;; Default layout for the EGAF GPU chrome shell (`topbar', `classic', `sidebar', or `minimal').
;;
;; Variable: egfx-browser-show-mode-line
;; When non-nil, keep Emacs's bottom `mode-line' visible on EGAF GUI browser windows (default t; auto-hidden in fullscreen).
;;
;; Variable: egfx-browser-tab-style
;; Obsolete legacy tab presentation variable; prefer `egfx-browser-chrome-layout'.
;;
;; Variable: egfx-browser-chrome-engine
;; Chrome rendering engine (`egaf' 120 FPS GPU fluid shell on GUI, or `text' fallback).
;;
;; Variable: egfx-browser-ui-scale
;; Per-browser UI scale override (`inherit' default follows `egaf-scale', `auto', multiplier, or `(:fixed . N)').
;;
;; Variable: egfx-browser-topbar-height
;; Height of the single-row top bar (`auto' default, lines int, em/ratio float, `(dp . N)', `(px . N)', or nil).
;;
;; Variable: egfx-browser-sidebar-pixel-width
;; Obsolete alias for `egfx-browser-sidebar-width'.
;;
;; Variable: egfx-browser-narrow-drawer-threshold
;; Width threshold below which the sidebar opens as a floating drawer (`auto' default, columns int, ratio/em float, `(dp . N)', `(px . N)').
;;
;; Variable: egfx-browser-hover-preview
;; When non-nil, hovering inactive top-bar tabs shows a live WebView preview card.
;;
;; Variable: egfx-browser-auto-archive-hours
;; Optional idle hours before untouched unpinned tabs fold into `Earlier' (default nil).
;;
;; Variable: egfx-browser-auto-stack
;; When non-nil, automatically bundle related child or same-domain tabs into colored stacks; setting to nil immediately dissolves automatic stacks while keeping manual groups.
;;
;; Variable: egfx-browser-auto-stack-children-threshold
;; Child-tab count spawned from one parent page that triggers Auto-Stacking (default 2).
;;
;; Variable: egfx-browser-auto-stack-domain-threshold
;; Same-domain unpinned tab count that triggers automatic domain stacking (default 3).
;;
;; Variable: egfx-browser-auto-project-space
;; When non-nil, automatically switch browser Space to match Emacs `project.el'.
;;
;; Variable: egfx-browser-sidebar-width
;; Width of the collapsible vertical sidebar (`auto' default, columns int, ratio/em float, `(dp . N)', `(px . N)').
;;
;; Variable: egfx-browser-sidebar-side
;; Window side (`left' or `right') used by the collapsible vertical tab sidebar.
;;
;; Variable: egfx-browser-tab-max-width
;; Maximum width for uniform top-bar tabs (`auto' default, nil/`fill' to fill evenly, columns int, ratio/em float, `(dp . N)', `(px . N)').
;;
;; Variable: egfx-browser-show-chrome
;; When non-nil, display the browser chrome (top tab bar or sidebar) by default.
;;
;; Variable: egfx-browser-show-header-line
;; Obsolete alias for `egfx-browser-show-chrome'.
;;
;; Variable: egfx-browser-show-favicons
;; When non-nil, display 16x16 website favicons in tabs and address pills.
;;
;; Variable: egfx-browser-show-load-progress
;; Toolbar loading progress mode (`icon', `percent', or nil).
;;
;; Variable: egfx-browser-hover-url-display
;; Where to display hovered link URLs (`overlay', `echo', `header', or nil).
;;
;; Variable: egfx-browser-pinned-tab-style
;; Top-bar pinned tab presentation (`icon-only' or `icon-title').
;;
;; Variable: egfx-browser-chrome-theme
;; Chrome color theme (`auto', `chrome', `light', or `dark') for top bar, sidebar, and Hub.
;;
;; Variable: egfx-browser-header-height
;; Obsolete alias for `egfx-browser-topbar-height'.
;;
;; Variable: egfx-browser-pip-frame-size
;; Size for `egfx-browser-pip-frame' (`auto' default, or `(WIDTH . HEIGHT)' in cols/lines, ratio, em, `(dp . N)', `(px . N)').
;;
;; Variable: egfx-browser-pip-frame-position
;; Screen corner (`bottom-right', `top-right', `bottom-left', `top-left') for PiP frame.
;;
;; Variable: egfx-browser-pip-fallback-to-frame
;; When non-nil, fall back to `egfx-browser-pip-frame' when native `<video>' PiP fails.
;;
;; Variable: egfx-browser-panel-style
;; Presentation style for browser Hub and inspector panels (`popup', `split', or `same-window').
;;
;; Variable: egfx-browser-workspace-dock
;; Default docking position for side-by-side workspace buffers (`auto', `bottom', `right', or `default').
;;
;; Variable: egfx-browser-popover-auto-search
;; When non-nil, opening the floating Browser Hub starts live fuzzy search.
;;
;; Variable: egfx-browser-closed-tabs-max
;; Maximum number of recently closed tabs kept for `egfx-browser-undo-close'.
;;
;; Variable: egfx-browser-auto-save-session
;; How `egfx-browser' auto-saves open tabs into SQLite WAL (`t', `exit-only', or nil).
;;
;; Variable: egfx-browser-restore-session-on-startup
;; Startup session restore behavior (`ask', `auto', or nil) when the first tab opens.
;;
;; Variable: egfx-browser-session-scope
;; Default session binding policy (`global', `project', or `instance').
;;
;; Variable: egfx-browser-client-label
;; Human-readable label identifying this Emacs client, or nil for `emacs-<pid>'.
;;
;; Variable: egfx-browser-restore-form-drafts
;; When non-nil, include dirty non-sensitive form inputs in tab checkpoints.
;;
;; Variable: egfx-browser-server-policy
;; Lifecycle policy (`on-demand', `always', or `disabled') for `egfx-browserd'.
;;
;; Variable: egfx-browser-remote-control
;; When non-nil, allow authenticated local CLI and AI agents to control live tabs.
;;
;; Variable: egfx-browser-remote-notify-new-ports
;; When non-nil, notify in echo area when a connected remote opens a dev port.
;;
;; Variable: egfx-browser-remote-download-target
;; Where WebView downloads save when browsing a remote Browser Server (`local', `remote', or `ask').
;;
;; Variable: egfx-browser-memory-auto-index
;; When non-nil, index settled non-private web pages into L3 Temporal Web Memory.
;;
;; Variable: egfx-browser-status-hook
;; Hook run when a browser tab's activity status changes (`OSC 7501' parity).
;;
;; Variable: egfx-browser-keymap-style
;; Keyboard binding preset (`default' or `vimium') for `egfx-browser-mode'.
;;
;; Variable: egfx-browser-keybindings
;; Alist of `(KEY . COMMAND)' user overrides applied on top of `egfx-browser-keymap-style'.
;;
;; Variable: egfx-browser-auto-suspend-minutes
;; Optional idle minutes before hidden browser tabs are suspended (default nil).
;;
;; Variable: egfx-browser-zoom-step
;; Zoom increment or decrement applied by zoom commands.
;;
;; Variable: egfx-browser-scroll-step
;; Vertical scroll step in CSS pixels for line scrolling commands.
;;
;; Variable: egfx-browser-external-browser-function
;; Function called with URL by `egfx-browser-open-external', or nil for `browse-url'.
;;
;; Variable: egfx-browser-hint-chars
;; Alphabet of characters used to generate Link Hints labels.
;;
;; Variable: egfx-browser-hints-on-scroll
;; Policy when scrolling during Link Hints (`reposition' live or `cancel').
;;
;; Variable: egfx-browser-auto-focus
;; When non-nil, switch OS focus automatically based on editable page inputs.
;;
;; Variable: egfx-browser-menu-display
;; Display style for `egfx-browser-menu' (`child-frame' or `side-window').
;;
;; Variable: egfx-browser-next-page-patterns
;; Case-insensitive text patterns matched by `egfx-browser-next-page'.
;;
;; Variable: egfx-browser-prev-page-patterns
;; Case-insensitive text patterns matched by `egfx-browser-prev-page'.
;;
;; Variable: egfx-browser-userscripts
;; List of UserScript plists injected into matching web pages.
;;
;; Variable: egfx-browser-userstyles
;; List of UserStyle plists injected at `document-start' into matching pages.
;;
;; Variable: egfx-browser-userscripts-directory
;; Directory scanned automatically for `*.user.js' and `*.user.css' files.
;;
;; Variable: egfx-browser-color-scheme
;; Color scheme policy (`auto', `dark', or `light') for web pages.
;;
;; Variable: egfx-browser-dark-reader
;; Dark Reader behavior (`auto', `force', or nil) for dark web pages.
;;
;; Variable: egfx-browser-dark-reader-options
;; Theme tuning plist (`:brightness', `:contrast', `:sepia') for Dark Reader.
;;
;; Variable: egfx-browser-font-override
;; Custom CJK/Latin web font policy (`manual', `always', or `never').
;;
;; Variable: egfx-browser-font-latin
;; Primary Latin font family for custom web page body typography.
;;
;; Variable: egfx-browser-font-cjk
;; Primary CJK font family for custom web page body typography.
;;
;; Variable: egfx-browser-font-mono-latin
;; Primary Latin monospace font family for web code blocks.
;;
;; Variable: egfx-browser-font-mono-cjk
;; Primary CJK monospace font family for web code blocks.
;;
;; Variable: egfx-browser-font-scale
;; Optional root font-size scale multiplier for custom web typography.
;;
;; Variable: egfx-browser-font-line-height
;; Optional paragraph line-height override for custom web typography.
;;
;; Variable: egfx-browser-font-presets
;; Named typography presets for `egfx-browser-font-set'.
;;
;; Variable: egfx-browser-console-max-entries
;; Maximum number of console log entries retained per `egfx-browser' buffer.
;;
;; Variable: egfx-browser-pdf-paginated
;; When non-nil, `egfx-browser-export-pdf' produces paginated `@media print' PDFs (`C-u' toggles continuous single-page export on macOS).
;;
;; Variable: egfx-browser-browse-url-rules
;; Ordered alist of `(REGEXP . ACTION)' URL routing rules for `browse-url'.
;;
;; Variable: egfx-browser-browse-url-default-action
;; Default routing action when no rule in `egfx-browser-browse-url-rules' matches.
;;
;; Variable: egfx-browser-browse-url-fallback
;; External browser function used when routing a URL to `external'.
;;
;; Variable: egfx-browser-clip-org-file
;; Optional Org file path where `egfx-browser-clip-org' appends clipped notes.
;;
;; Variable: egfx-browser-hint-copy-format
;; Default serialization format (`markdown' or `org') for `y T' and `y p' hints.
;;
;; Variable: egfx-browser-selection-actions
;; Extensible alist of `(LABEL . FUNCTION)' actions for `egfx-browser-selection-act'.
;;
;; Variable: egfx-browser-edit-default-mode
;; Major mode function or URL alist used in `egfx-browser-edit-field' buffers.
;;
;; Variable: egfx-browser-edit-focus-web-on-commit
;; When non-nil, hand focus back to the edited web field on `C-c C-c'.
;;
;; Variable: egfx-browser-mode-map
;; Keymap active in all `egfx-browser-mode' buffers (overlays active preset and survives style switches).
;;
;; Variable: egfx-browser-default-mode-map
;; Emacs-first default preset keymap for `egfx-browser-mode' (`default' style).
;;
;; Variable: egfx-browser-vimium-mode-map
;; Vimium-compatible preset keymap for `egfx-browser-mode' (`vimium' style).
;;
;; Variable: egfx-browser-downloads-mode-map
;; Keymap active in `egfx-browser-downloads-mode' buffers.
;;
;; Variable: egfx-browser-bookmarks-mode-map
;; Keymap active in `egfx-browser-bookmarks-mode' buffers.
;;
;; Variable: egfx-browser-history-mode-map
;; Keymap active in `egfx-browser-history-mode' buffers.
;;
;; Variable: egfx-browser-tabs-mode-map
;; Keymap active in `egfx-browser-tabs-mode' buffers.
;;
;; Variable: egfx-browser-console-mode-map
;; Keymap active in `egfx-browser-console-mode' buffers.
;;
;; Variable: egfx-browser-edit-mode-map
;; Keymap active in `egfx-browser-edit-mode' buffers.
;;
;; Variable: egfx-browser-caret-mode-map
;; Keymap of `egfx-browser-caret-mode', the same in both key styles.
;;
;; Variable: egfx-browser-passwords-mode-map
;; Keymap active in `egfx-browser-passwords-mode' buffers.
;;
;; Hook: egfx-browser-mode-hook
;; Normal hook run after entering `egfx-browser-mode' (e.g., to hide `mode-line-format').
;;;###autoload (defvar egfx-browser-mode-hook nil "Normal hook run after entering `egfx-browser-mode'.")
;;
;; Hook: egfx-browser-message-hook
;; Abnormal hook called with `(BUFFER MESSAGE)' on custom page web messages.
;;
;; Function: egfx-browser-available-p (&optional frame)
;; Return non-nil when native WebView hosting is available on FRAME.
;;;###autoload (autoload 'egfx-browser-available-p "egfx-browser" nil nil)
;;
;; Function: egfx-browser-capabilities (&optional buffer)
;; Return the list of capability symbols supported by the active WebView.
;;;###autoload (autoload 'egfx-browser-capabilities "egfx-browser" nil nil)
;;
;; Function: egfx-browser-doctor ()
;; Display an interactive diagnostic report and return structured
;; capability facts (`:required', `:optional', `:ready') for
;; `egfx-browser'.
;;;###autoload (autoload 'egfx-browser-doctor "egfx-browser" nil t)
;;
;; Function: egfx-browser-menu ()
;; Open the interactive `transient' command menu (`?' or `C-c ;') with live status.
;;;###autoload (autoload 'egfx-browser-menu "egfx-browser" nil t)
;;
;; Function: egfx-browser-vimium-menu ()
;; Open the interactive 1:1 Vimium keybinding cheatsheet & command menu.
;;;###autoload (autoload 'egfx-browser-vimium-menu "egfx-browser" nil t)
;;
;; Function: egfx-browser-group-menu ()
;; Open the `transient' sub-menu for creating, organizing, and archiving Tab Groups (`s' / `s-g').
;;;###autoload (autoload 'egfx-browser-group-menu "egfx-browser" nil t)
;;
;; Function: egfx-browser-session-menu ()
;; Open the `transient' sub-menu for managing named browser tab sessions.
;;;###autoload (autoload 'egfx-browser-session-menu "egfx-browser" nil t)
;;
;; Function: egfx-browser-privacy-menu ()
;; Open the `transient' sub-menu for privacy, adblock, profiles, and network.
;;;###autoload (autoload 'egfx-browser-privacy-menu "egfx-browser" nil t)
;;
;; Function: egfx-browser-tools-menu ()
;; Open the `transient' sub-menu for export, DevTools, UserScripts, and Emacs tools.
;;;###autoload (autoload 'egfx-browser-tools-menu "egfx-browser" nil t)
;;
;; Function: egfx-browser-mode ()
;; Major mode for native cross-platform WebView browser buffers.
;;;###autoload (autoload 'egfx-browser-mode "egfx-browser" nil t)
;;
;; Function: egfx-browser-downloads-mode ()
;; Major mode for inspecting and managing `egfx-browser' file downloads.
;;;###autoload (autoload 'egfx-browser-downloads-mode "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmarks-mode ()
;; Major mode for browsing and managing `egfx-browser' bookmarks.
;;;###autoload (autoload 'egfx-browser-bookmarks-mode "egfx-browser" nil t)
;;
;; Function: egfx-browser-history-mode ()
;; Major mode for inspecting and searching `egfx-browser' browsing history.
;;;###autoload (autoload 'egfx-browser-history-mode "egfx-browser" nil t)
;;
;; Function: egfx-browser-tabs-mode ()
;; Major mode for inspecting, switching, pinning, and suspending browser tabs.
;;;###autoload (autoload 'egfx-browser-tabs-mode "egfx-browser" nil t)
;;
;; Function: egfx-browser-console-mode ()
;; Major mode for inspecting web console output and evaluating JavaScript.
;;;###autoload (autoload 'egfx-browser-console-mode "egfx-browser" nil t)
;;
;; Function: egfx-browser-passwords-mode ()
;; Major mode for inspecting and managing encrypted browser credentials.
;;;###autoload (autoload 'egfx-browser-passwords-mode "egfx-browser" nil t)
;;
;; Function: egfx-browser-edit-mode (&optional arg)
;; Minor mode for editing a web page input field inside an Emacs buffer.
;;;###autoload (autoload 'egfx-browser-edit-mode "egfx-browser" nil t)
;;
;; Function: egfx-browser-caret-mode (&optional arg)
;; Move a caret through page text and select from the keyboard.
;;;###autoload (autoload 'egfx-browser-caret-mode "egfx-browser" nil t)
;;
;; Function: egfx-browser-caret-toggle-mark ()
;; Toggle the mark in caret mode.
;;;###autoload (autoload 'egfx-browser-caret-toggle-mark "egfx-browser" nil t)
;;
;; Function: egfx-browser-caret-exit ()
;; Leave caret mode, keeping the page selection.
;;;###autoload (autoload 'egfx-browser-caret-exit "egfx-browser" nil t)
;;
;; --- Opening & Navigation ---
;;
;; Function: egfx-browser (&optional new-tab)
;; Open or switch to `egfx-browser' directly without prompting for a URL.
;;;###autoload (autoload 'egfx-browser "egfx-browser" nil t)
;;
;; Function: egfx-browser-open (&optional url-or-query other-window)
;; Open URL-OR-QUERY in a new native `egfx-browser' buffer and return it.
;;;###autoload (autoload 'egfx-browser-open "egfx-browser" nil t)
;;
;; Function: egfx-browser-open-file (file &optional other-window)
;; Open local FILE (PDF, HTML, image, etc.) in a new `egfx-browser' buffer.
;;;###autoload (autoload 'egfx-browser-open-file "egfx-browser" nil t)
;;
;; Function: egfx-browser-open-background (url-or-query)
;; Open URL-OR-QUERY in a new lazy background `egfx-browser' buffer and return it.
;;;###autoload (autoload 'egfx-browser-open-background "egfx-browser" nil t)
;;
;; Function: egfx-browser-open-private (&optional url-or-query other-window)
;; Open URL-OR-QUERY in a new ephemeral private (incognito) browser buffer.
;;;###autoload (autoload 'egfx-browser-open-private "egfx-browser" nil t)
;;
;; Function: egfx-browser-open-html (html &key (title nil) (base-url nil) (other-window nil))
;; Open raw HTML string in a new native `egfx-browser' buffer and return it.
;;;###autoload (autoload 'egfx-browser-open-html "egfx-browser" nil nil)
;;
;; Function: egfx-browser-goto (url-or-query)
;; Navigate the current `egfx-browser' buffer to URL-OR-QUERY.
;;;###autoload (autoload 'egfx-browser-goto "egfx-browser" nil t)
;;
;; Function: egfx-browser-edit-url ()
;; Edit the current page's URL in the Browser Hub or minibuffer and navigate to it.
;;;###autoload (autoload 'egfx-browser-edit-url "egfx-browser" nil t)
;;
;; Function: egfx-browser-inline-edit-url ()
;; Edit the current page's URL directly in place inside the EGAF top bar or sidebar (`<f6>').
;;;###autoload (autoload 'egfx-browser-inline-edit-url "egfx-browser" nil t)
;;
;; Function: egfx-browser-url-up ()
;; Navigate up one level in the current page's URL hierarchy.
;;;###autoload (autoload 'egfx-browser-url-up "egfx-browser" nil t)
;;
;; Function: egfx-browser-url-root ()
;; Navigate to the root of the current page's URL hierarchy.
;;;###autoload (autoload 'egfx-browser-url-root "egfx-browser" nil t)
;;
;; Function: egfx-browser-back ()
;; Navigate backward in the current browser buffer's history.
;;;###autoload (autoload 'egfx-browser-back "egfx-browser" nil t)
;;
;; Function: egfx-browser-forward ()
;; Navigate forward in the current browser buffer's history.
;;;###autoload (autoload 'egfx-browser-forward "egfx-browser" nil t)
;;
;; Function: egfx-browser-reload (&optional ignore-cache)
;; Reload the current page (`C-u' bypasses cache), wake a suspended tab, or retry.
;;;###autoload (autoload 'egfx-browser-reload "egfx-browser" nil t)
;;
;; Function: egfx-browser-stop ()
;; Stop loading the current web page.
;;;###autoload (autoload 'egfx-browser-stop "egfx-browser" nil t)
;;
;; --- Focus, Scrolling, Zoom, Find, Audio & JavaScript ---
;;
;; Function: egfx-browser-focus-web ()
;; Hand OS keyboard focus to the native WebView for page typing and IME.
;;;###autoload (autoload 'egfx-browser-focus-web "egfx-browser" nil t)
;;
;; Function: egfx-browser-focus-emacs ()
;; Return OS keyboard focus from the native WebView back to Emacs.
;;;###autoload (autoload 'egfx-browser-focus-emacs "egfx-browser" nil t)
;;
;; Function: egfx-browser-toggle-focus ()
;; Toggle keyboard focus between Emacs browsing and WebView passthrough.
;;;###autoload (autoload 'egfx-browser-toggle-focus "egfx-browser" nil t)
;;
;; Function: egfx-browser-toggle-passthrough (&optional persist-site)
;; Toggle raw-key passthrough mode (`C-z'; `C-u C-z' persists for site).
;;;###autoload (autoload 'egfx-browser-toggle-passthrough "egfx-browser" nil t)
;;
;; Function: egfx-browser-site-passthrough-toggle (&optional origin)
;; Toggle persisted per-origin auto-passthrough (`PASS') rule for ORIGIN.
;;;###autoload (autoload 'egfx-browser-site-passthrough-toggle "egfx-browser" nil t)
;;
;; Function: egfx-browser-eval-js (script &optional callback)
;; Evaluate JavaScript SCRIPT asynchronously in the current browser buffer.
;;;###autoload (autoload 'egfx-browser-eval-js "egfx-browser" nil nil)
;;
;; Function: egfx-browser-scroll-down (&optional pixels)
;; Scroll the current web page down by PIXELS.
;;;###autoload (autoload 'egfx-browser-scroll-down "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-up (&optional pixels)
;; Scroll the current web page up by PIXELS.
;;;###autoload (autoload 'egfx-browser-scroll-up "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-half-page-down ()
;; Scroll the current web page down by half a viewport page.
;;;###autoload (autoload 'egfx-browser-scroll-half-page-down "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-half-page-up ()
;; Scroll the current web page up by half a viewport page.
;;;###autoload (autoload 'egfx-browser-scroll-half-page-up "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-page-down ()
;; Scroll the current web page down by one viewport page.
;;;###autoload (autoload 'egfx-browser-scroll-page-down "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-page-up ()
;; Scroll the current web page up by one viewport page.
;;;###autoload (autoload 'egfx-browser-scroll-page-up "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-top ()
;; Scroll to the top of the current web page.
;;;###autoload (autoload 'egfx-browser-scroll-top "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-bottom ()
;; Scroll to the bottom of the current web page.
;;;###autoload (autoload 'egfx-browser-scroll-bottom "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-left (&optional pixels)
;; Scroll the current web page left by PIXELS.
;;;###autoload (autoload 'egfx-browser-scroll-left "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-right (&optional pixels)
;; Scroll the current web page right by PIXELS.
;;;###autoload (autoload 'egfx-browser-scroll-right "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-left-max ()
;; Scroll the current web page or active horizontal container all the way left (`z H').
;;;###autoload (autoload 'egfx-browser-scroll-left-max "egfx-browser" nil t)
;;
;; Function: egfx-browser-scroll-right-max ()
;; Scroll the current web page or active horizontal container all the way right (`z L').
;;;###autoload (autoload 'egfx-browser-scroll-right-max "egfx-browser" nil t)
;;
;; Function: egfx-browser-zoom-in ()
;; Increase the current web page zoom level.
;;;###autoload (autoload 'egfx-browser-zoom-in "egfx-browser" nil t)
;;
;; Function: egfx-browser-zoom-out ()
;; Decrease the current web page zoom level.
;;;###autoload (autoload 'egfx-browser-zoom-out "egfx-browser" nil t)
;;
;; Function: egfx-browser-zoom-reset ()
;; Reset the current web page zoom level to 100%.
;;;###autoload (autoload 'egfx-browser-zoom-reset "egfx-browser" nil t)
;;
;; Function: egfx-browser-find (query &optional backward)
;; Find QUERY inside the current web page.
;;;###autoload (autoload 'egfx-browser-find "egfx-browser" nil t)
;;
;; Function: egfx-browser-find-backward (query)
;; Find QUERY backward inside the current web page.
;;;###autoload (autoload 'egfx-browser-find-backward "egfx-browser" nil t)
;;
;; Function: egfx-browser-find-next ()
;; Jump to the next occurrence of the active in-page search.
;;;###autoload (autoload 'egfx-browser-find-next "egfx-browser" nil t)
;;
;; Function: egfx-browser-find-previous ()
;; Jump to the previous occurrence of the active in-page search.
;;;###autoload (autoload 'egfx-browser-find-previous "egfx-browser" nil t)
;;
;; Function: egfx-browser-find-toggle-case ()
;; Toggle case-sensitive matching for in-page search in the current buffer.
;;;###autoload (autoload 'egfx-browser-find-toggle-case "egfx-browser" nil t)
;;
;; Function: egfx-browser-find-clear ()
;; Clear active in-page search highlight and return focus to Emacs.
;;;###autoload (autoload 'egfx-browser-find-clear "egfx-browser" nil t)
;;
;; Function: egfx-browser-quit-or-clear-find ()
;; Clear active find highlights or web focus, else signal `keyboard-quit'.
;;;###autoload (autoload 'egfx-browser-quit-or-clear-find "egfx-browser" nil t)
;;
;; Function: egfx-browser-toggle-mute ()
;; Toggle audio mute for the current `egfx-browser' buffer.
;;;###autoload (autoload 'egfx-browser-toggle-mute "egfx-browser" nil t)
;;
;; --- Bookmarks & History ---
;;
;; Function: egfx-browser-bookmark-toggle (&optional edit)
;; Toggle bookmark status for the current `egfx-browser' page.
;;;###autoload (autoload 'egfx-browser-bookmark-toggle "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmark-add (&optional url title folder tags notes)
;; Add or update a bookmark with TITLE, FOLDER, TAGS, and NOTES.
;;;###autoload (autoload 'egfx-browser-bookmark-add "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmark-list (&optional query folder tag)
;; Return a list of bookmark plists matching optional QUERY, FOLDER, and TAG.
;;;###autoload (autoload 'egfx-browser-bookmark-list "egfx-browser" nil nil)
;;
;; Function: egfx-browser-bookmarks (&optional full-buffer)
;; Open bookmarks via the unified floating Browser Hub or full manager buffer.
;;;###autoload (autoload 'egfx-browser-bookmarks "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmark-open-at-point (&optional other-window)
;; Open the bookmarked URL on the current line in `egfx-browser'.
;;;###autoload (autoload 'egfx-browser-bookmark-open-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmark-open-background-at-point ()
;; Open the bookmarked URL on the current line in a background buffer.
;;;###autoload (autoload 'egfx-browser-bookmark-open-background-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmark-edit-at-point ()
;; Edit metadata for the bookmark on the current line.
;;;###autoload (autoload 'egfx-browser-bookmark-edit-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmark-delete-at-point ()
;; Delete the bookmark on the current line.
;;;###autoload (autoload 'egfx-browser-bookmark-delete-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmark-copy-url-at-point ()
;; Copy the bookmarked URL on the current line to the kill ring.
;;;###autoload (autoload 'egfx-browser-bookmark-copy-url-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmarks-filter (query)
;; Filter `*Browser Bookmarks*' rows by QUERY.
;;;###autoload (autoload 'egfx-browser-bookmarks-filter "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmarks-export-html (file)
;; Export `egfx-browser' bookmarks to FILE in Netscape HTML format.
;;;###autoload (autoload 'egfx-browser-bookmarks-export-html "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmarks-import-html (file)
;; Import bookmarks from Netscape HTML FILE into `egfx-browser'.
;;;###autoload (autoload 'egfx-browser-bookmarks-import-html "egfx-browser" nil t)
;;
;; Function: egfx-browser-history (&optional full-buffer)
;; Open browsing history via the unified floating Browser Hub or full buffer.
;;;###autoload (autoload 'egfx-browser-history "egfx-browser" nil t)
;;
;; Function: egfx-browser-history-list (&optional query limit)
;; Return browsing history plists matching optional QUERY, newest first.
;;;###autoload (autoload 'egfx-browser-history-list "egfx-browser" nil nil)
;;
;; Function: egfx-browser-history-open-at-point (&optional other-window)
;; Open the history URL on the current line in `egfx-browser'.
;;;###autoload (autoload 'egfx-browser-history-open-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-history-open-background-at-point ()
;; Open the history URL on the current line in a background buffer.
;;;###autoload (autoload 'egfx-browser-history-open-background-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-history-delete-at-point ()
;; Delete the browsing history entry on the current line.
;;;###autoload (autoload 'egfx-browser-history-delete-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-history-forget-site-at-point ()
;; Forget the site/domain of the history entry on the current line.
;;;###autoload (autoload 'egfx-browser-history-forget-site-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-history-copy-url-at-point ()
;; Copy the history URL on the current line to the kill ring.
;;;###autoload (autoload 'egfx-browser-history-copy-url-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-history-filter (query)
;; Filter `*Browser History*' rows by QUERY.
;;;###autoload (autoload 'egfx-browser-history-filter "egfx-browser" nil t)
;;
;; Function: egfx-browser-history-clear (&optional spec)
;; Clear browsing history entries according to SPEC and return count deleted.
;;;###autoload (autoload 'egfx-browser-history-clear "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-history ()
;; Jump directly to any visited page in the current browser tab's history.
;;;###autoload (autoload 'egfx-browser-tab-history "egfx-browser" nil t)
;;
;; --- Tabs & Sessions ---
;;
;; Function: egfx-browser-undo-close ()
;; Reopen the most recently closed `egfx-browser' tab and return its buffer.
;;;###autoload (autoload 'egfx-browser-undo-close "egfx-browser" nil t)
;;
;; Function: egfx-browser-duplicate ()
;; Duplicate the current `egfx-browser' page into a new browser buffer.
;;;###autoload (autoload 'egfx-browser-duplicate "egfx-browser" nil t)
;;
;; Function: egfx-browser-toggle-pin ()
;; Toggle pinned status for the current `egfx-browser' buffer.
;;;###autoload (autoload 'egfx-browser-toggle-pin "egfx-browser" nil t)
;;
;; Function: egfx-browser-suspend (&optional buffer)
;; Suspend BUFFER by releasing its native WebView until next displayed.
;;;###autoload (autoload 'egfx-browser-suspend "egfx-browser" nil t)
;;
;; Function: egfx-browser-tabs ()
;; Open or toggle the configured browser tabs UI (`sidebar' or `popover').
;;;###autoload (autoload 'egfx-browser-tabs "egfx-browser" nil t)
;;
;; Function: egfx-browser-sidebar-toggle (&optional focus)
;; Toggle the Arc/Zen-style collapsible vertical `*Browser Tabs*' sidebar.
;;;###autoload (autoload 'egfx-browser-sidebar-toggle "egfx-browser" nil t)
;;
;; Function: egfx-browser-hub (&optional section)
;; Toggle or switch the unified floating Browser Hub (`tabs', `bookmarks', `history', `downloads').
;;;###autoload (autoload 'egfx-browser-hub "egfx-browser" nil t)
;;
;; Function: egfx-browser-tabs-popover ()
;; Toggle the floating Browser Hub on the `tabs' section without resizing the page.
;;;###autoload (autoload 'egfx-browser-tabs-popover "egfx-browser" nil t)
;;
;; Function: egfx-browser-chrome-layout-set (layout)
;; Switch `egfx-browser-chrome-layout' live (`topbar', `classic', `sidebar', or `minimal').
;;;###autoload (autoload 'egfx-browser-chrome-layout-set "egfx-browser" nil t)
;;
;; Function: egfx-browser-toggle-fullscreen (&optional arg)
;; Toggle borderless browser fullscreen on the current Emacs frame (`<f11>').
;;;###autoload (autoload 'egfx-browser-toggle-fullscreen "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-style-set (style)
;; Obsolete alias command; prefer `egfx-browser-chrome-layout-set'.
;;;###autoload (autoload 'egfx-browser-tab-style-set "egfx-browser" nil t)
;;
;; Function: egfx-browser-switch-tab ()
;; Switch to an open `egfx-browser' buffer via `completing-read'.
;;;###autoload (autoload 'egfx-browser-switch-tab "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-next ()
;; Switch to the next open `egfx-browser' tab in tab-bar order.
;;;###autoload (autoload 'egfx-browser-tab-next "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-previous ()
;; Switch to the previous open `egfx-browser' tab in tab-bar order.
;;;###autoload (autoload 'egfx-browser-tab-previous "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-select (index)
;; Switch to the open `egfx-browser' tab at 1-based INDEX (9 jumps to last).
;;;###autoload (autoload 'egfx-browser-tab-select "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-previous-visited ()
;; Switch to the most recently visited other `egfx-browser' tab.
;;;###autoload (autoload 'egfx-browser-tab-previous-visited "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-move-left ()
;; Move the current `egfx-browser' tab one slot to the left.
;;;###autoload (autoload 'egfx-browser-tab-move-left "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-move-right ()
;; Move the current `egfx-browser' tab one slot to the right.
;;;###autoload (autoload 'egfx-browser-tab-move-right "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-switch-at-point ()
;; Switch to the browser buffer on the current line in `*Browser Tabs*'.
;;;###autoload (autoload 'egfx-browser-tab-switch-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-suspend-at-point ()
;; Suspend the browser tab on the current line in `*Browser Tabs*'.
;;;###autoload (autoload 'egfx-browser-tab-suspend-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-pin-at-point ()
;; Toggle pinned state for the browser tab on the current line.
;;;###autoload (autoload 'egfx-browser-tab-pin-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-mute-at-point ()
;; Toggle audio mute for the browser tab on the current line.
;;;###autoload (autoload 'egfx-browser-tab-mute-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-close-at-point (&optional force)
;; Close the browser tab on the current line in `*Browser Tabs*'.
;;;###autoload (autoload 'egfx-browser-tab-close-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-session-save (&optional name)
;; Save all open `egfx-browser' tabs under session NAME.
;;;###autoload (autoload 'egfx-browser-session-save "egfx-browser" nil t)
;;
;; Function: egfx-browser-session-restore (&optional name)
;; Restore saved local session NAME (switching workspaces cleanly when NAME
;; differs from the active session; excludes isolated `remote:*' workspaces).
;;;###autoload (autoload 'egfx-browser-session-restore "egfx-browser" nil t)
;;
;; Function: egfx-browser-session-list ()
;; Return the list of saved local session names.
;;;###autoload (autoload 'egfx-browser-session-list "egfx-browser" nil t)
;;
;; Function: egfx-browser-session-delete (name)
;; Delete saved browser session NAME.
;;;###autoload (autoload 'egfx-browser-session-delete "egfx-browser" nil t)
;;
;; Function: egfx-browser-session-switch (&optional session-id)
;; Switch this Emacs client to SESSION-ID, swapping open browser tabs cleanly.
;;;###autoload (autoload 'egfx-browser-session-switch "egfx-browser" nil t)
;;
;; Function: egfx-browser-session-fork (&optional new-name)
;; Fork the current browser session into NEW-NAME without reloading live tabs.
;;;###autoload (autoload 'egfx-browser-session-fork "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-set-activity (state &optional kind message need-human buffer)
;; Set `OSC 7501'-style activity STATE on BUFFER.
;;;###autoload (autoload 'egfx-browser-tab-set-activity "egfx-browser" nil t)
;;
;; Function: egfx-browser-tab-resolve-activity (&optional tab-id-or-buffer)
;; Clear `blocked' / `need=human' activity on TAB-ID-OR-BUFFER and wake waiters.
;;;###autoload (autoload 'egfx-browser-tab-resolve-activity "egfx-browser" nil t)
;;
;; Function: egfx-browser-remote-control-toggle (&optional arg)
;; Toggle `egfx-browser-remote-control' for external CLI and AI agents.
;;;###autoload (autoload 'egfx-browser-remote-control-toggle "egfx-browser" nil t)
;;
;; Function: egfx-browser-server-connect ()
;; Connect this Emacs client to `egfx-browserd' (spawning it if needed).
;;;###autoload (autoload 'egfx-browser-server-connect "egfx-browser" nil t)
;;
;; Function: egfx-browser-server-disconnect ()
;; Disconnect this Emacs client from `egfx-browserd'.
;;;###autoload (autoload 'egfx-browser-server-disconnect "egfx-browser" nil t)
;;
;; Function: egfx-browser-server-status ()
;; Return and optionally display `egfx-browserd' broker & client lease status.
;;;###autoload (autoload 'egfx-browser-server-status "egfx-browser" nil t)
;;
;; Function: egfx-browser-remote-connect (host &optional url remote-session)
;; Connect local 120 FPS `egfx-browser' directly to remote HOST via P2P UDP or SSH.
;;;###autoload (autoload 'egfx-browser-remote-connect "egfx-browser" nil t)
;;
;; Function: egfx-browser-remote-ports (&optional host port)
;; Discover and open listening web/dev ports on connected remote HOST.
;;;###autoload (autoload 'egfx-browser-remote-ports "egfx-browser" nil t)
;;
;; Function: egfx-browser-remote-open-file (&optional remote-path host background)
;; Browse and open a remote static file or directory on HOST in local 120 FPS WebView.
;;;###autoload (autoload 'egfx-browser-remote-open-file "egfx-browser" nil t)
;;
;; Function: egfx-browser-remote-upload-file (&optional remote-path host selector)
;; Pick REMOTE-PATH on remote HOST and attach it to `<input type="file">'.
;;;###autoload (autoload 'egfx-browser-remote-upload-file "egfx-browser" nil t)
;;
;; Function: egfx-browser-remote-download (&optional url dest-dir filename host)
;; Download URL directly onto connected remote Browser Server HOST (`~/Downloads').
;;;###autoload (autoload 'egfx-browser-remote-download "egfx-browser" nil t)
;;
;; Function: egfx-browser-remote-egress-toggle (&optional mode host)
;; Toggle Smart Split-Tunneling (`split') vs full remote egress (`full').
;;;###autoload (autoload 'egfx-browser-remote-egress-toggle "egfx-browser" nil t)
;;
;; Function: egfx-browser-remote-sync (&optional host)
;; Force an immediate bidirectional tab and cookie sync with remote HOST.
;;;###autoload (autoload 'egfx-browser-remote-sync "egfx-browser" nil t)
;;
;; Function: egfx-browser-remote-disconnect (&optional host close-tabs)
;; Disconnect active remote browser link HOST (or choose interactively).
;;;###autoload (autoload 'egfx-browser-remote-disconnect "egfx-browser" nil t)
;;
;; Function: egfx-browser-remote-status ()
;; Return and optionally display active P2P/SSH remote browser connections.
;;;###autoload (autoload 'egfx-browser-remote-status "egfx-browser" nil t)
;;
;; Function: egfx-browser-keep-alive-toggle (&optional arg)
;; Toggle 24/7 background Keep Alive on the current tab (`M g').
;;;###autoload (autoload 'egfx-browser-keep-alive-toggle "egfx-browser" nil t)
;;
;; Function: egfx-browser-process-list ()
;; Display active and 24/7 background Keep-Alive pages across the workspace.
;;;###autoload (autoload 'egfx-browser-process-list "egfx-browser" nil t)
;;
;; Function: egfx-browser-process-bg (&optional transient)
;; Keep the current tab running 24/7 in the background (`Keep Alive ON').
;;;###autoload (autoload 'egfx-browser-process-bg "egfx-browser" nil t)
;;
;; Function: egfx-browser-process-fg (&optional tab-id)
;; Bring a 24/7 Keep-Alive or waiting background tab back to local Emacs.
;;;###autoload (autoload 'egfx-browser-process-fg "egfx-browser" nil t)
;;
;; Function: egfx-browser-memory-index-page ()
;; Index the current non-private `http(s)://' page into Page Memory immediately (`M +').
;;;###autoload (autoload 'egfx-browser-memory-index-page "egfx-browser" nil t)
;;
;; Function: egfx-browser-memory-search (query &optional view-offline)
;; Search full-text Page Memory across everything you have read for QUERY.
;;;###autoload (autoload 'egfx-browser-memory-search "egfx-browser" nil t)
;;
;; Function: egfx-browser-memory-diff (&optional url)
;; Compare content changes between the latest two visits of URL (`M =').
;;;###autoload (autoload 'egfx-browser-memory-diff "egfx-browser" nil t)
;;
;; Function: egfx-browser-watch-add (selector-or-key &optional interval-sec trigger-spec)
;; Watch a page or page section 24/7 for real changes (`M w').
;;;###autoload (autoload 'egfx-browser-watch-add "egfx-browser" nil t)
;;
;; Function: egfx-browser-watch-list (&optional check-now)
;; Display watched pages and recent change alerts (`M W').
;;;###autoload (autoload 'egfx-browser-watch-list "egfx-browser" nil t)
;;
;; Function: egfx-browser-syscall-record (&optional name)
;; Record or save a web interaction as a reusable Quick Action (`M a').
;;;###autoload (autoload 'egfx-browser-syscall-record "egfx-browser" nil t)
;;
;; Function: egfx-browser-syscall-run (name &optional args-alist force-browser)
;; Run a saved Quick Action NAME and display its result (`M A').
;;;###autoload (autoload 'egfx-browser-syscall-run "egfx-browser" nil t)
;;
;; --- Downloads ---
;;
;; Function: egfx-browser-downloads (&optional full-buffer)
;; Open downloads via the unified floating Browser Hub or full manager buffer.
;;;###autoload (autoload 'egfx-browser-downloads "egfx-browser" nil t)
;;
;; Function: egfx-browser-download-list ()
;; Return a detached list of `egfx-browser' download status plists.
;;;###autoload (autoload 'egfx-browser-download-list "egfx-browser" nil nil)
;;
;; Function: egfx-browser-download-cancel (id)
;; Cancel the active `egfx-browser' download identified by global ID.
;;;###autoload (autoload 'egfx-browser-download-cancel "egfx-browser" nil t)
;;
;; Function: egfx-browser-download-open (&optional in-emacs)
;; Open the downloaded file on the current line via `egfx-browser-download-open-action' (or Emacs with `C-u').
;;;###autoload (autoload 'egfx-browser-download-open "egfx-browser" nil t)
;;
;; Function: egfx-browser-download-open-emacs ()
;; Open the downloaded file on the current line directly in Emacs.
;;;###autoload (autoload 'egfx-browser-download-open-emacs "egfx-browser" nil t)
;;
;; Function: egfx-browser-download-reveal ()
;; Reveal and highlight the downloaded file at point in the OS file manager (or Dired remotely).
;;;###autoload (autoload 'egfx-browser-download-reveal "egfx-browser" nil t)
;;
;; Function: egfx-browser-download-dired ()
;; Open Dired on the containing directory of the downloaded file at point.
;;;###autoload (autoload 'egfx-browser-download-dired "egfx-browser" nil t)
;;
;; Function: egfx-browser-download-to-remote (&optional ask-dir)
;; Redirect or download the entry at point directly onto the remote Browser Server.
;;;###autoload (autoload 'egfx-browser-download-to-remote "egfx-browser" nil t)
;;
;; Function: egfx-browser-download-cancel-at-point ()
;; Cancel the active download on the current line.
;;;###autoload (autoload 'egfx-browser-download-cancel-at-point "egfx-browser" nil t)
;;
;; Function: egfx-browser-download-clear ()
;; Remove finished entries from the `egfx-browser' downloads list.
;;;###autoload (autoload 'egfx-browser-download-clear "egfx-browser" nil t)
;;
;; --- Privacy, Profiles, Content Blocking, Clear Data & Network ---
;;
;; Function: egfx-browser-profile-list ()
;; Return sorted list of available `egfx-browser' profile names.
;;;###autoload (autoload 'egfx-browser-profile-list "egfx-browser" nil t)
;;
;; Function: egfx-browser-profile-create (name)
;; Create a named `egfx-browser' profile directory for NAME and return its path.
;;;###autoload (autoload 'egfx-browser-profile-create "egfx-browser" nil t)
;;
;; Function: egfx-browser-profile-switch (name)
;; Switch the active `egfx-browser' profile to NAME.
;;;###autoload (autoload 'egfx-browser-profile-switch "egfx-browser" nil t)
;;
;; Function: egfx-browser-profile-delete (name)
;; Delete named `egfx-browser' profile NAME and its stored data.
;;;###autoload (autoload 'egfx-browser-profile-delete "egfx-browser" nil t)
;;
;; Function: egfx-browser-open-in-profile (profile &optional url-or-query)
;; Open URL-OR-QUERY in a new `egfx-browser' buffer isolated to PROFILE.
;;;###autoload (autoload 'egfx-browser-open-in-profile "egfx-browser" nil t)
;;
;; Function: egfx-browser-adblock-status (&optional url)
;; Return a status plist describing active content-blocking configuration.
;;;###autoload (autoload 'egfx-browser-adblock-status "egfx-browser" nil t)
;;
;; Function: egfx-browser-adblock-toggle ()
;; Toggle global native content blocking (adblock) across all browser buffers.
;;;###autoload (autoload 'egfx-browser-adblock-toggle "egfx-browser" nil t)
;;
;; Function: egfx-browser-adblock-toggle-site (&optional host)
;; Pause or resume content blocking for HOST (defaults to current page's host).
;;;###autoload (autoload 'egfx-browser-adblock-toggle-site "egfx-browser" nil t)
;;
;; Function: egfx-browser-adblock-import-file (file)
;; Import EasyList or hosts-format rules from FILE into the active profile.
;;;###autoload (autoload 'egfx-browser-adblock-import-file "egfx-browser" nil t)
;;
;; Function: egfx-browser-clear-site-data (&optional target types)
;; Clear website data (cookies, cache, storage) for a single site TARGET.
;;;###autoload (autoload 'egfx-browser-clear-site-data "egfx-browser" nil t)
;;
;; Function: egfx-browser-forget-site (&optional target)
;; Completely forget TARGET site (data, domain history, and site overrides).
;;;###autoload (autoload 'egfx-browser-forget-site "egfx-browser" nil t)
;;
;; Function: egfx-browser-clear-data (&optional types since)
;; Clear browsing data TYPES from the active profile since SINCE.
;;;###autoload (autoload 'egfx-browser-clear-data "egfx-browser" nil t)
;;
;; Function: egfx-browser-site-cookies (&optional full-buffer)
;; Inspect site cookies (including HttpOnly when supported) and Web Storage counts.
;;;###autoload (autoload 'egfx-browser-site-cookies "egfx-browser" nil t)
;;
;; Function: egfx-browser-export-cookies-async (callback &optional domains include-storage buffer)
;; Asynchronously export native cookies (including `HttpOnly') and optional `localStorage' to CALLBACK.
;;;###autoload (autoload 'egfx-browser-export-cookies-async "egfx-browser" nil nil)
;;
;; Function: egfx-browser-export-cookies (&optional file format scope domains callback)
;; Export cookies (Playwright `storageState.json', Cookie JSON, or Netscape `cookies.txt') to FILE (`0600').
;;;###autoload (autoload 'egfx-browser-export-cookies "egfx-browser" nil t)
;;
;; Function: egfx-browser-import-site-cookies (&optional browser profile domain)
;; Import login cookies for the current site from a desktop browser and reload.
;;;###autoload (autoload 'egfx-browser-import-site-cookies "egfx-browser" nil t)
;;
;; Function: egfx-browser-import-browser-cookies (browser profile scope &optional domains)
;; Import cookies from desktop BROWSER and PROFILE into active `egfx-browser' profile.
;;;###autoload (autoload 'egfx-browser-import-browser-cookies "egfx-browser" nil t)
;;
;; Function: egfx-browser-sync-domain-cookies (&optional browser profile)
;; Sync all domains configured in `egfx-browser-cookie-sync-domains'.
;;;###autoload (autoload 'egfx-browser-sync-domain-cookies "egfx-browser" nil t)
;;
;; Function: egfx-browser-import-cookies-file (file &optional domain-filter)
;; Import cookies (`cookies.txt', JSON, or Playwright `storageState.json') from FILE.
;;;###autoload (autoload 'egfx-browser-import-cookies-file "egfx-browser" nil t)
;;
;; Function: egfx-browser-import-browser-bookmarks (&optional browser profile)
;; Import bookmarks from a desktop Chromium browser into the active profile.
;;;###autoload (autoload 'egfx-browser-import-browser-bookmarks "egfx-browser" nil t)
;;
;; Function: egfx-browser-passwords (&optional query)
;; Open `*Browser Passwords*' manager for `egfx-browser''s encrypted vault.
;;;###autoload (autoload 'egfx-browser-passwords "egfx-browser" nil t)
;;
;; Function: egfx-browser-password-fill (&optional choose)
;; Autofill login credentials (and optional TOTP 2FA) into the active web page.
;;;###autoload (autoload 'egfx-browser-password-fill "egfx-browser" nil t)
;;
;; Function: egfx-browser-password-save (&optional url username password totp)
;; Save or update a credential in `egfx-browser''s encrypted password vault.
;;;###autoload (autoload 'egfx-browser-password-save "egfx-browser" nil t)
;;
;; Function: egfx-browser-password-generate (&optional passphrase length)
;; Generate a strong CSPRNG password, fill visible password fields, and copy it.
;;;###autoload (autoload 'egfx-browser-password-generate "egfx-browser" nil t)
;;
;; Function: egfx-browser-import-passwords-csv (file)
;; Import saved passwords from browser/password-manager CSV FILE into the AEAD vault.
;;;###autoload (autoload 'egfx-browser-import-passwords-csv "egfx-browser" nil t)
;;
;; Function: egfx-browser-vault-lock ()
;; Lock the in-memory MasterKey of `egfx-browser''s encrypted password vault.
;;;###autoload (autoload 'egfx-browser-vault-lock "egfx-browser" nil t)
;;
;; Function: egfx-browser-vault-unlock ()
;; Unlock `egfx-browser''s encrypted password vault from OS keyring / keyfile.
;;;###autoload (autoload 'egfx-browser-vault-unlock "egfx-browser" nil t)
;;
;; Function: egfx-browser-sync-setup (&optional backend target device-name)
;; Set up 256-bit `Sync Key' E2EE cross-device sync on this machine.
;;;###autoload (autoload 'egfx-browser-sync-setup "egfx-browser" nil t)
;;
;; Function: egfx-browser-sync-join (sync-key &optional backend target device-name)
;; Pair this machine to an existing `egfx-browser' Sync account using SYNC-KEY.
;;;###autoload (autoload 'egfx-browser-sync-join "egfx-browser" nil t)
;;
;; Function: egfx-browser-sync-now ()
;; Run an immediate E2EE cross-device pull, CRDT merge, and push (`A y').
;;;###autoload (autoload 'egfx-browser-sync-now "egfx-browser" nil t)
;;
;; Function: egfx-browser-sync-status ()
;; Display E2EE Sync account status, peer devices, and open peer tabs (`A Y').
;;;###autoload (autoload 'egfx-browser-sync-status "egfx-browser" nil t)
;;
;; Function: egfx-browser-send-tab-to-device (&optional target-device url title)
;; Send the current browser tab (or URL) to another synced device (`M T').
;;;###autoload (autoload 'egfx-browser-send-tab-to-device "egfx-browser" nil t)
;;
;; Function: egfx-browser-set-user-agent (user-agent &optional global)
;; Set USER-AGENT for the current `egfx-browser' buffer, site (`C-u C-u'), or globally (`C-u').
;;;###autoload (autoload 'egfx-browser-set-user-agent "egfx-browser" nil t)
;;
;; Function: egfx-browser-set-site-user-agent (&optional user-agent origin)
;; Persist a per-origin USER-AGENT override for ORIGIN (`A U').
;;;###autoload (autoload 'egfx-browser-set-site-user-agent "egfx-browser" nil t)
;;
;; Function: egfx-browser-set-proxy (proxy)
;; Configure `egfx-browser-proxy' to PROXY for new browser views.
;;;###autoload (autoload 'egfx-browser-set-proxy "egfx-browser" nil t)
;;
;; --- Keyboard Link Hints, Page Enhancement, Export & DevTools ---
;;
;; Function: egfx-browser-hint-follow ()
;; Show keyboard Link Hints to click links or focus inputs in the viewport.
;;;###autoload (autoload 'egfx-browser-hint-follow "egfx-browser" nil t)
;;
;; Function: egfx-browser-hint-follow-background ()
;; Show keyboard Link Hints to open a link in a lazy background buffer.
;;;###autoload (autoload 'egfx-browser-hint-follow-background "egfx-browser" nil t)
;;
;; Function: egfx-browser-hint-yank ()
;; Show keyboard Link Hints to copy a target link's URL to the kill ring.
;;;###autoload (autoload 'egfx-browser-hint-yank "egfx-browser" nil t)
;;
;; Function: egfx-browser-hint-copy-code ()
;; Show Link Hints on visible code blocks and copy the chosen block's text.
;;;###autoload (autoload 'egfx-browser-hint-copy-code "egfx-browser" nil t)
;;
;; Function: egfx-browser-hint-copy-table (&optional alternate-format)
;; Show Link Hints on visible HTML `<table>' elements and copy as Markdown or Org (`y T').
;;;###autoload (autoload 'egfx-browser-hint-copy-table "egfx-browser" nil t)
;;
;; Function: egfx-browser-hint-copy-element (&optional alternate-format)
;; Show Link Hints on visible paragraphs, blockquotes, tables, and code blocks (`y p').
;;;###autoload (autoload 'egfx-browser-hint-copy-element "egfx-browser" nil t)
;;
;; Function: egfx-browser-focus-input (&optional index)
;; Focus the primary visible text input (or 1-based INDEX) and enter `[WEB]' mode.
;;;###autoload (autoload 'egfx-browser-focus-input "egfx-browser" nil t)
;;
;; Function: egfx-browser-next-page ()
;; Follow the next-page pagination link (`rel="next"' or matching label).
;;;###autoload (autoload 'egfx-browser-next-page "egfx-browser" nil t)
;;
;; Function: egfx-browser-prev-page ()
;; Follow the previous-page pagination link (`rel="prev"' or matching label).
;;;###autoload (autoload 'egfx-browser-prev-page "egfx-browser" nil t)
;;
;; Function: egfx-browser-userscripts (&optional full-buffer)
;; Display configured and disk-discovered UserScripts and UserStyles.
;;;###autoload (autoload 'egfx-browser-userscripts "egfx-browser" nil t)
;;
;; Function: egfx-browser-userscripts-reload ()
;; Re-scan UserScripts/UserStyles and re-sync all open `egfx-browser' tabs.
;;;###autoload (autoload 'egfx-browser-userscripts-reload "egfx-browser" nil t)
;;
;; Function: egfx-browser-userscript-add (name match code &optional run-at)
;; Register or replace UserScript NAME for MATCH patterns with JavaScript CODE.
;;;###autoload (autoload 'egfx-browser-userscript-add "egfx-browser" nil t)
;;
;; Function: egfx-browser-userstyle-add (name match css)
;; Register or replace UserStyle NAME for MATCH patterns with CSS rules.
;;;###autoload (autoload 'egfx-browser-userstyle-add "egfx-browser" nil t)
;;
;; Function: egfx-browser-color-scheme-toggle (&optional global)
;; Toggle color scheme for the current site, or cycle globally if GLOBAL.
;;;###autoload (autoload 'egfx-browser-color-scheme-toggle "egfx-browser" nil t)
;;
;; Function: egfx-browser-dark-reader-set (setting)
;; Set `egfx-browser-dark-reader' interactively (`auto', `force', or nil) live.
;;;###autoload (autoload 'egfx-browser-dark-reader-set "egfx-browser" nil t)
;;
;; Function: egfx-browser-color-scheme-reset-site ()
;; Clear the persisted per-site color-scheme override to follow global policy.
;;;###autoload (autoload 'egfx-browser-color-scheme-reset-site "egfx-browser" nil t)
;;
;; Function: egfx-browser-font-toggle (&optional global)
;; Toggle custom CJK/Latin web fonts for the current site (or globally with C-u).
;;;###autoload (autoload 'egfx-browser-font-toggle "egfx-browser" nil t)
;;
;; Function: egfx-browser-font-set (&optional preset latin cjk mono-latin mono-cjk)
;; Select a web typography preset or configure custom Latin/CJK fonts live.
;;;###autoload (autoload 'egfx-browser-font-set "egfx-browser" nil t)
;;
;; Function: egfx-browser-font-reset-site ()
;; Clear the persisted custom font override for the current site.
;;;###autoload (autoload 'egfx-browser-font-reset-site "egfx-browser" nil t)
;;
;; Function: egfx-browser-reader-mode (&optional in-emacs)
;; Toggle distraction-free Reader Mode (or open in Emacs buffer with prefix arg).
;;;###autoload (autoload 'egfx-browser-reader-mode "egfx-browser" nil t)
;;
;; Function: egfx-browser-print ()
;; Open the native print dialog for the current `egfx-browser' page.
;;;###autoload (autoload 'egfx-browser-print "egfx-browser" nil t)
;;
;; Function: egfx-browser-export-pdf (&optional file callback mode)
;; Export the current `egfx-browser' page to PDF FILE (paginated by default; `C-u' or MODE `continuous' for single-page PDF).
;;;###autoload (autoload 'egfx-browser-export-pdf "egfx-browser" nil t)
;;
;; Function: egfx-browser-screenshot (&optional file full-page callback)
;; Save a PNG screenshot of the current `egfx-browser' page to FILE.
;;;###autoload (autoload 'egfx-browser-screenshot "egfx-browser" nil t)
;;
;; Function: egfx-browser-devtools (&optional detach)
;; Toggle native developer tools (C-u to detach/dock, fallback `*Browser Console*').
;;;###autoload (autoload 'egfx-browser-devtools "egfx-browser" nil t)
;;
;; Function: egfx-browser-console (&optional buffer)
;; Open the interactive `*Browser Console*' and JS REPL for BUFFER.
;;;###autoload (autoload 'egfx-browser-console "egfx-browser" nil t)
;;
;; Function: egfx-browser-console-logs (&optional buffer)
;; Return detached list of console log plists for BUFFER, oldest first.
;;;###autoload (autoload 'egfx-browser-console-logs "egfx-browser" nil nil)
;;
;; Function: egfx-browser-console-eval (expression)
;; Evaluate JavaScript EXPRESSION in the linked browser buffer and log result.
;;;###autoload (autoload 'egfx-browser-console-eval "egfx-browser" nil t)
;;
;; Function: egfx-browser-console-clear ()
;; Clear captured console log entries for the linked browser buffer.
;;;###autoload (autoload 'egfx-browser-console-clear "egfx-browser" nil t)
;;
;; Function: egfx-browser-console-filter (filter)
;; Filter `*Browser Console*' output by level or substring.
;;;###autoload (autoload 'egfx-browser-console-filter "egfx-browser" nil t)
;;
;; Function: egfx-browser-view-source (&optional live-dom)
;; Inspect the current page's HTML source in an Emacs `html-mode' buffer.
;;;###autoload (autoload 'egfx-browser-view-source "egfx-browser" nil t)
;;
;; Function: egfx-browser-save-page (&optional file)
;; Save the current page's serialized HTML source to FILE.
;;;###autoload (autoload 'egfx-browser-save-page "egfx-browser" nil t)
;;
;; --- Emacs Ecosystem Integration (browse-url, bookmark.el, Org & Edit with Emacs) ---
;;
;; Function: egfx-browser-browse-url (url &optional new-window)
;; Open URL according to `egfx-browser-browse-url-rules' (`browse-url' handler).
;;;###autoload (autoload 'egfx-browser-browse-url "egfx-browser" nil t)
;;
;; Function: egfx-browser-browse-url-install (&optional disable)
;; Install `egfx-browser-browse-url' as `browse-url-browser-function' (or restore).
;;;###autoload (autoload 'egfx-browser-browse-url-install "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmark-jump (bookmark)
;; Jump to an `egfx-browser' BOOKMARK created via `bookmark-set' (`C-x r m').
;;;###autoload (autoload 'egfx-browser-bookmark-jump "egfx-browser" nil nil)
;;
;; Function: egfx-browser-org-store-link ()
;; Store an Org link (`[[URL][TITLE]]') and optional page selection.
;;;###autoload (autoload 'egfx-browser-org-store-link "egfx-browser" nil t)
;;
;; Function: egfx-browser-clip-org (&optional full-page)
;; Clip the current web selection or extracted article as Org syntax.
;;;###autoload (autoload 'egfx-browser-clip-org "egfx-browser" nil t)
;;
;; Function: egfx-browser-clip-markdown (&optional full-page)
;; Clip the current web selection or extracted article as Markdown.
;;;###autoload (autoload 'egfx-browser-clip-markdown "egfx-browser" nil t)
;;
;; Function: egfx-browser-edit-field ()
;; Pull the active (or primary) web page text field into an Emacs buffer.
;;;###autoload (autoload 'egfx-browser-edit-field "egfx-browser" nil t)
;;
;; Function: egfx-browser-edit-commit ()
;; Write edited text back to the web page, close edit buffer, and return.
;;;###autoload (autoload 'egfx-browser-edit-commit "egfx-browser" nil t)
;;
;; Function: egfx-browser-edit-sync ()
;; Push current Emacs edit buffer text to the web field without closing.
;;;###autoload (autoload 'egfx-browser-edit-sync "egfx-browser" nil t)
;;
;; Function: egfx-browser-edit-abort ()
;; Cancel editing without modifying the web page field and close buffer.
;;;###autoload (autoload 'egfx-browser-edit-abort "egfx-browser" nil t)
;;
;; --- Info, Permissions, Clipboard, State & Lifecycle ---
;;
;; Function: egfx-browser-page-info (&optional full-buffer)
;; Display security, navigation, site overrides, audio, and capability info for the current page.
;;;###autoload (autoload 'egfx-browser-page-info "egfx-browser" nil t)
;;
;; Function: egfx-browser-settings (&optional full-buffer)
;; Inspect 3-tier global preferences and persisted per-site overrides.
;;;###autoload (autoload 'egfx-browser-settings "egfx-browser" nil t)
;;
;; Function: egfx-browser-settings-reset ()
;; Clear saved Tier-1 global settings and restore `init.el' / default baselines.
;;;###autoload (autoload 'egfx-browser-settings-reset "egfx-browser" nil t)
;;
;; Function: egfx-browser-reset-site (&optional origin)
;; Reset all per-site overrides (dark, font, zoom, permissions, adblock) for ORIGIN.
;;;###autoload (autoload 'egfx-browser-reset-site "egfx-browser" nil t)
;;
;; Function: egfx-browser-permissions (&optional full-buffer)
;; Display remembered per-origin site permissions and return an alist copy.
;;;###autoload (autoload 'egfx-browser-permissions "egfx-browser" nil t)
;;
;; Function: egfx-browser-reset-permissions (&optional origin)
;; Clear remembered site permissions for ORIGIN, or all origins when nil.
;;;###autoload (autoload 'egfx-browser-reset-permissions "egfx-browser" nil t)
;;
;; Function: egfx-browser-copy-url ()
;; Copy the current page's URL to the Emacs kill ring.
;;;###autoload (autoload 'egfx-browser-copy-url "egfx-browser" nil t)
;;
;; Function: egfx-browser-copy-selection ()
;; Copy the currently selected text from the web page to the Emacs kill ring.
;;;###autoload (autoload 'egfx-browser-copy-selection "egfx-browser" nil t)
;;
;; Function: egfx-browser-copy-markdown-link ()
;; Copy the current page's URL and title as a Markdown link `[TITLE](URL)' (`y M').
;;;###autoload (autoload 'egfx-browser-copy-markdown-link "egfx-browser" nil t)
;;
;; Function: egfx-browser-copy-org-link ()
;; Copy the current page's URL and title as an Org link `[[URL][TITLE]]' (`y O').
;;;###autoload (autoload 'egfx-browser-copy-org-link "egfx-browser" nil t)
;;
;; Function: egfx-browser-with-selection (callback)
;; Invoke CALLBACK asynchronously with `(TEXT META-PLIST)' for current web selection.
;;;###autoload (autoload 'egfx-browser-with-selection "egfx-browser" nil nil)
;;
;; Function: egfx-browser-selection-act (&optional action-fn)
;; Run an extensible Emacs action from `egfx-browser-selection-actions' on page selection (`y a').
;;;###autoload (autoload 'egfx-browser-selection-act "egfx-browser" nil t)
;;
;; Function: egfx-browser-open-external ()
;; Open the current page's URL in the external system browser.
;;;###autoload (autoload 'egfx-browser-open-external "egfx-browser" nil t)
;;
;; Function: egfx-browser-state (&optional buffer)
;; Return a detached status plist describing `egfx-browser' BUFFER.
;;;###autoload (autoload 'egfx-browser-state "egfx-browser" nil nil)
;;
;; Function: egfx-browser-close (&optional force)
;; Close the current `egfx-browser' buffer (protecting Pinned Dock tabs unless FORCE).
;;;###autoload (autoload 'egfx-browser-close "egfx-browser" nil t)
;;
;; Function: egfx-browser-toggle-mute-buffer (buffer)
;; Toggle audio mute on browser BUFFER (foreground or background) and return state.
;;;###autoload (autoload 'egfx-browser-toggle-mute-buffer "egfx-browser" nil nil)
;;
;; Function: egfx-browser-omni-switcher ()
;; Open the unified EGAF Omni-Switcher (Tabs + Earlier + Bookmark Tree + Memory) with live preview.
;;;###autoload (autoload 'egfx-browser-omni-switcher "egfx-browser" nil t)
;;
;; Function: egfx-browser-split-view (&optional secondary)
;; Display SECONDARY (tab buffer or URL) side-by-side in Dual-WebView Split View.
;;;###autoload (autoload 'egfx-browser-split-view "egfx-browser" nil t)
;;
;; Function: egfx-browser-split-toggle ()
;; Toggle built-in Dual-WebView Split View inside the active browser window.
;;;###autoload (autoload 'egfx-browser-split-toggle "egfx-browser" nil t)
;;
;; Function: egfx-browser-split-swap ()
;; Swap left and right WebView panes in Split View.
;;;###autoload (autoload 'egfx-browser-split-swap "egfx-browser" nil t)
;;
;; Function: egfx-browser-split-close ()
;; Exit Dual-WebView Split View, keeping both tabs open in the tab list.
;;;###autoload (autoload 'egfx-browser-split-close "egfx-browser" nil t)
;;
;; Function: egfx-browser-space-list ()
;; Return ordered list of 3-in-1 Space plists (Tabs + Cookie Profile + Route).
;;;###autoload (autoload 'egfx-browser-space-list "egfx-browser" nil nil)
;;
;; Function: egfx-browser-space-create (name &optional profile proxy color)
;; Create and switch to a new 3-in-1 browser Space NAME.
;;;###autoload (autoload 'egfx-browser-space-create "egfx-browser" nil t)
;;
;; Function: egfx-browser-space-configure (space-id &key label profile proxy color)
;; Configure 3-in-1 Space SPACE-ID (`:label', `:profile', `:proxy', `:color').
;;;###autoload (autoload 'egfx-browser-space-configure "egfx-browser" nil t)
;;
;; Function: egfx-browser-space-switch (&optional space-id)
;; Switch active browser Space (Tabs + Cookie Profile + Route) to SPACE-ID.
;;;###autoload (autoload 'egfx-browser-space-switch "egfx-browser" nil t)
;;
;; Function: egfx-browser-group-list ()
;; Return active tab group plists enriched with member `:buffers' and `:count'.
;;;###autoload (autoload 'egfx-browser-group-list "egfx-browser" nil nil)
;;
;; Function: egfx-browser-group-create (title &optional buffers color)
;; Create a colored tab group TITLE containing BUFFERS (defaults to current tab).
;;;###autoload (autoload 'egfx-browser-group-create "egfx-browser" nil t)
;;
;; Function: egfx-browser-group-add-tab (&optional group-id buffer)
;; Add browser BUFFER (default active tab) to tab group GROUP-ID.
;;;###autoload (autoload 'egfx-browser-group-add-tab "egfx-browser" nil t)
;;
;; Function: egfx-browser-group-remove-tab (&optional buffer)
;; Remove browser BUFFER (default active tab) from its tab group.
;;;###autoload (autoload 'egfx-browser-group-remove-tab "egfx-browser" nil t)
;;
;; Function: egfx-browser-group-set-color (group-id color)
;; Set accent color of tab group GROUP-ID to COLOR (swatch name or `#rrggbb').
;;;###autoload (autoload 'egfx-browser-group-set-color "egfx-browser" nil t)
;;
;; Function: egfx-browser-group-new-tab (group-id &optional url)
;; Open a new browser tab inside tab group GROUP-ID.
;;;###autoload (autoload 'egfx-browser-group-new-tab "egfx-browser" nil t)
;;
;; Function: egfx-browser-group-toggle-collapse (group-id)
;; Toggle collapsed state of tab group GROUP-ID and return new boolean state.
;;;###autoload (autoload 'egfx-browser-group-toggle-collapse "egfx-browser" nil t)
;;
;; Function: egfx-browser-group-rename (group-id new-title)
;; Rename tab group GROUP-ID to NEW-TITLE.
;;;###autoload (autoload 'egfx-browser-group-rename "egfx-browser" nil t)
;;
;; Function: egfx-browser-group-ungroup (group-id)
;; Dissolve tab group GROUP-ID while keeping all its member tabs open.
;;;###autoload (autoload 'egfx-browser-group-ungroup "egfx-browser" nil t)
;;
;; Function: egfx-browser-group-close (group-id)
;; Close all member tabs of GROUP-ID and remove the group.
;;;###autoload (autoload 'egfx-browser-group-close "egfx-browser" nil t)
;;
;; Function: egfx-browser-group-archive-to-bookmarks (group-id &optional folder)
;; Archive all tabs in GROUP-ID into hierarchical bookmark FOLDER and close them.
;;;###autoload (autoload 'egfx-browser-group-archive-to-bookmarks "egfx-browser" nil t)
;;
;; Function: egfx-browser-pinned-reset (&optional buffer)
;; Navigate pinned BUFFER (default current) back to its anchored home URL.
;;;###autoload (autoload 'egfx-browser-pinned-reset "egfx-browser" nil t)
;;
;; Function: egfx-browser-earlier-archive (&optional buffer)
;; Move unpinned BUFFER (default current) into the `Earlier' drawer immediately.
;;;###autoload (autoload 'egfx-browser-earlier-archive "egfx-browser" nil t)
;;
;; Function: egfx-browser-earlier-restore (buffer)
;; Restore BUFFER from the `Earlier' drawer into the active tab workspace.
;;;###autoload (autoload 'egfx-browser-earlier-restore "egfx-browser" nil t)
;;
;; Function: egfx-browser-earlier-clear ()
;; Close all tabs currently folded into the `Earlier' auto-archive drawer.
;;;###autoload (autoload 'egfx-browser-earlier-clear "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmark-folders ()
;; Return sorted list of hierarchical slash-delimited bookmark folder paths.
;;;###autoload (autoload 'egfx-browser-bookmark-folders "egfx-browser" nil nil)
;;
;; Function: egfx-browser-bookmark-tree (&optional query)
;; Return nested hierarchical bookmark folder tree matching optional QUERY.
;;;###autoload (autoload 'egfx-browser-bookmark-tree "egfx-browser" nil nil)
;;
;; Function: egfx-browser-bookmark-move-folder (old-folder new-folder)
;; Move or rename hierarchical bookmark folder OLD-FOLDER (and subfolders) to NEW-FOLDER.
;;;###autoload (autoload 'egfx-browser-bookmark-move-folder "egfx-browser" nil t)
;;
;; Function: egfx-browser-bookmark-open-folder-as-group (folder)
;; Open all bookmarks inside hierarchical FOLDER as a live colored tab group.
;;;###autoload (autoload 'egfx-browser-bookmark-open-folder-as-group "egfx-browser" nil t)
;;
;; Function: egfx-browser-close-all (&optional include-pinned)
;; Close all live `egfx-browser' buffers (preserving pinned unless forced).
;;;###autoload (autoload 'egfx-browser-close-all "egfx-browser" nil t)
;;
;; Function: egfx-browser-toggle-header-line (&optional arg)
;; Toggle visibility of the top `header-line' address/tab bar in this buffer.
;;;###autoload (autoload 'egfx-browser-toggle-header-line "egfx-browser" nil t)
;;
;; Function: egfx-browser-toggle-pip (&optional frame-pip)
;; Toggle native `<video>' Picture-in-Picture or floating Emacs PiP mini-frame.
;;;###autoload (autoload 'egfx-browser-toggle-pip "egfx-browser" nil t)
;;
;; Function: egfx-browser-pip-frame (&optional buffer)
;; Toggle an always-on-top floating Emacs mini-frame hosting browser BUFFER.
;;;###autoload (autoload 'egfx-browser-pip-frame "egfx-browser" nil t)
;;
;; Function: egfx-browser-pip-close ()
;; Close the floating `egfx-browser-pip-frame' and dock its tab back.
;;;###autoload (autoload 'egfx-browser-pip-close "egfx-browser" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-browser")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-browser.el" dir))
                                (file-exists-p (expand-file-name "egfx-browser.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir)))
  ;; Invalidate stale Emacs 31 `load-path-filter-cache-directory-files' caches
  ;; so newly added sibling `lisp/*.el' modules always resolve cleanly.
  (when (bound-and-true-p load-path-filter--cache)
    (set 'load-path-filter--cache nil)))

(require 'egfx)
(require 'egaf)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-popup)
(require 'egfx-browser-downloads)
(require 'egfx-browser-privacy)
(require 'egfx-browser-import)
(require 'egfx-browser-omnibar)
(require 'egfx-browser-library)
(require 'egfx-browser-favicon)
(require 'egfx-browser-session)
(require 'egfx-browser-client)
(require 'egfx-browser-passwords)
(require 'egfx-browser-sync)
(require 'egfx-browser-tabs)
(require 'egfx-browser-hub)
(require 'egfx-browser-hints)
(require 'egfx-browser-enhance)
(require 'egfx-browser-devtools)
(require 'egfx-browser-shell)
(require 'egfx-browser-integrations)
(require 'egfx-browser-caret)
(require 'egfx-browser-start)
(require 'egfx-browser-app)
(require 'egfx-browser-menu)

(defvar egfx-mesh-open-url-function)
(defvar egfx-mesh-focus-tab-function)
(defvar egfx-mesh-close-tab-function)
(defvar egfx-mesh-remote-changed-hook)
(defvar egfx-mesh-node-changed-hook)

(defun egfx-browser--resolve-remote-for-node (node)
  "Find live remote gateway alist for NODE, syncing local cache if needed."
  (when (and (stringp node)
             (not (string-empty-p node))
             (not (equal node "local"))
             (egfx-browser--client-ensure-connected t))
    (let* ((st (ignore-errors
                 (egfx-browser--client-rpc-sync "remote.status" nil 3.0)))
           (rems (append (alist-get 'remotes st) nil))
           (hit (cl-find-if
                 (lambda (r)
                   (or (string-equal-ignore-case (or (alist-get 'host r) "") node)
                       (string-equal-ignore-case (or (alist-get 'slug r) "") node)))
                 rems)))
      (when hit
        (egfx-browser--client-cache-remote-entry hit))
      hit)))

(defun egfx-browser--session-id-for-node (node)
  "Return isolated browser session ID (`\"default\"' or `\"remote:<slug>\"') for NODE."
  (if (or (null node) (string-empty-p node) (equal node "local"))
      "default"
    (let ((rem (egfx-browser--resolve-remote-for-node node)))
      (or (alist-get 'session_id rem)
          (concat "remote:"
                  (replace-regexp-in-string "[^a-z0-9_-]" "-"
                                            (downcase node)))))))

(defun egfx-browser--ensure-node-session (node)
  "Switch active browser session cleanly to NODE's isolated workspace."
  (let ((target-sid (egfx-browser--session-id-for-node node)))
    (when (or (not (equal target-sid (egfx-browser--active-session)))
              (and (null (egfx-browser--all-buffers))
                   (not egfx-browser--startup-session-checked)))
      (ignore-errors (egfx-browser-session-switch target-sid))
      (setq egfx-browser--active-session-id target-sid
            egfx-browser--startup-session-checked t))
    target-sid))

(defun egfx-browser--mesh-open-url (url &optional node)
  "Open Mesh OAuth, dev-port, or `show' URL inside Emacs at 120 FPS."
  (prog1
      (if (and (stringp node)
               (not (string-empty-p node))
               (not (equal node "local"))
               (egfx-browser--client-ensure-connected t))
          (let* ((rem (egfx-browser--resolve-remote-for-node node))
                 (rprof (or (alist-get 'profile rem)
                            (concat "remote-"
                                    (replace-regexp-in-string "[^a-z0-9_-]" "-"
                                                              (downcase node)))))
                 (eff-url
                  (if (string-match-p
                       "\\`https?://\\(?:localhost\\|127\\.0\\.0\\.1\\|\\[::1\\]\\)"
                       (or url ""))
                      (let ((fwd (ignore-errors
                                   (egfx-browser--client-rpc-sync
                                    "remote.forward_url"
                                    `(("host" . ,node) ("url" . ,url))
                                    4.0))))
                        (or (alist-get 'url fwd) url))
                    url)))
            (egfx-browser--ensure-node-session node)
            (egfx-browser--open-with-options eff-url :profile-name rprof))
        (egfx-browser--ensure-node-session "local")
        (egfx-browser-open url))
    (ignore-errors (egfx-browser--session-mark-dirty t))))

(defun egfx-browser--mesh-focus-tab (tab-id &optional session-id url)
  "Focus or open `egfx-browser' TAB-ID directly in the selected Emacs window."
  (when (and (stringp session-id)
             (not (string-empty-p session-id))
             (string-prefix-p "remote:" session-id))
    (egfx-browser--resolve-remote-for-node (substring session-id 7)))
  (when (and (stringp session-id)
             (not (string-empty-p session-id))
             (not (equal session-id (egfx-browser--active-session))))
    (ignore-errors (egfx-browser-session-switch session-id)))
  (if-let* ((buf (and (stringp tab-id)
                      (not (string-empty-p tab-id))
                      (egfx-browser--client-find-buffer-by-tab-id tab-id))))
      (progn
        (switch-to-buffer buf)
        (setq egfx-browser--last-browser-window (selected-window))
        (egfx-browser--tabs-refresh-buffer)
        buf)
    (when (and (stringp url) (not (string-empty-p url)))
      (let ((node (and (stringp session-id)
                       (string-prefix-p "remote:" session-id)
                       (substring session-id 7))))
        (egfx-browser--mesh-open-url url node)))))

(defun egfx-browser--mesh-close-tab (tab-id &optional session-id)
  "Close TAB-ID across live Emacs buffers and SQLite WAL for 1:1 Mesh sync."
  (let ((buf (and (stringp tab-id)
                  (not (string-empty-p tab-id))
                  (egfx-browser--client-find-buffer-by-tab-id tab-id))))
    (when (buffer-live-p buf)
      (egfx-browser--close-buffer buf))
    (when (and (stringp session-id)
               (equal session-id (egfx-browser--active-session)))
      (ignore-errors (egfx-browser--session-flush-now session-id t)))
    (when (and (stringp tab-id)
               (not (string-empty-p tab-id))
               (egfx-browser--client-ensure-connected t))
      (ignore-errors
        (egfx-browser--client-rpc
         "tab.close"
         `(("tab_id" . ,tab-id)
           ("session_id" . ,(or session-id (egfx-browser--active-session)))))))))

(defun egfx-browser--on-mesh-node-changed (node)
  "Keep open `egfx-browser' workspace isolated to active Mesh machine NODE."
  (unless (bound-and-true-p egfx-browser--syncing-mesh-node)
    (let* ((egfx-browser--syncing-mesh-node t)
           (target-sid (egfx-browser--session-id-for-node node))
           (prev-sid (egfx-browser--active-session))
           (bwin (cl-find-if
                  (lambda (w)
                    (with-current-buffer (window-buffer w)
                      (derived-mode-p 'egfx-browser-mode)))
                  (window-list (selected-frame) 'no-minibuf))))
      (unless (equal target-sid prev-sid)
        (cond
         ((window-live-p bwin)
          (save-selected-window
            (select-window bwin)
            (ignore-errors (egfx-browser-session-switch target-sid))))
         ((egfx-browser--all-buffers)
          (let ((egfx-browser--switching-session t))
            (ignore-errors (egfx-browser--session-flush-now prev-sid))
            (dolist (b (copy-sequence (egfx-browser--all-buffers)))
              (when (and (buffer-live-p b)
                         (not (buffer-local-value 'egfx-browser--private b)))
                (kill-buffer b))))
          (setq egfx-browser--active-session-id target-sid
                egfx-browser--startup-session-checked nil))
         (t
          (setq egfx-browser--active-session-id target-sid
                egfx-browser--startup-session-checked nil)))))))

(defun egfx-browser--on-mesh-remote-changed (action _host res)
  "Synchronize `egfx-browser' workspace when `egfx-mesh' connects/disconnects."
  (pcase action
    ('connect
     (when-let* ((rem (alist-get 'remote res)))
       (egfx-browser--client-cache-remote-entry rem)
       (if (egfx-browser--all-buffers)
           (ignore-errors (egfx-browser--apply-remote-connect-result res nil))
         (when-let* ((rsid (alist-get 'session_id rem))
                     ((stringp rsid))
                     ((not (string-empty-p rsid))))
           (setq egfx-browser--active-session-id rsid)))))
    ('disconnect
     (egfx-browser--clear-remote-loopback-cache)
     (egfx-browser--refresh-all-chrome))))

(with-eval-after-load 'egfx-mesh
  (setq egfx-mesh-open-url-function #'egfx-browser--mesh-open-url
        egfx-mesh-focus-tab-function #'egfx-browser--mesh-focus-tab
        egfx-mesh-close-tab-function #'egfx-browser--mesh-close-tab)
  (add-hook 'egfx-mesh-remote-changed-hook
            #'egfx-browser--on-mesh-remote-changed)
  (add-hook 'egfx-mesh-node-changed-hook
            #'egfx-browser--on-mesh-node-changed))

(unless noninteractive
  (if after-init-time
      (egfx-browser--prefs-ensure-hydrated)
    (add-hook 'after-init-hook #'egfx-browser--prefs-ensure-hydrated)))

(provide 'egfx-browser)
;;; egfx-browser.el ends here
