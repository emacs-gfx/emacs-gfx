;;; egfx-browser-app.el --- Native WebView browser application layer for Emacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Buffer lifecycle, URL/search normalization, clickable compact
;; `header-line-format', Emacs/Web dual-mode focus switching, keyboard
;; navigation, per-origin persisted zoom & permissions, counted in-page find,
;; async JavaScript evaluation, background lazy-mount & suspended tabs,
;; per-tab and global SQLite history, error/crash recovery pages, HTTP
;; authentication, async JS dialogs, file upload handling, audio mute control,
;; and download event routing for `egfx-browser'.

;;; Code:

(require 'auth-source)
(require 'cl-lib)
(require 'subr-x)
(require 'url-parse)
(require 'url-util)
(require 'url-domsuf)
;; Invalidate stale Emacs 31 `load-path-filter-cache-directory-files' caches
;; if `documentation' / `which-key--update' reloads this `.elc' after new
;; sibling `lisp/*.el' modules (such as `egfx-browser-shell') appear on disk.
(eval-and-compile
  (when (bound-and-true-p load-path-filter--cache)
    (set 'load-path-filter--cache nil)))

(require 'egfx)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-downloads)
(require 'egfx-browser-privacy)
(require 'egfx-browser-import)
(require 'egfx-browser-omnibar)
(require 'egfx-browser-library)
(require 'egfx-browser-favicon)
(require 'egfx-browser-session)
(require 'egfx-browser-client)
(require 'egfx-browser-tabs)
(require 'egfx-browser-hub)
(require 'egfx-browser-hints)
(require 'egfx-browser-enhance)
(require 'egfx-browser-devtools)
(require 'egfx-browser-shell)
(require 'egfx-browser-integrations)
(require 'egfx-browser-caret)
(require 'egfx-browser-start)

(define-error 'egfx-browser-error "egfx-browser error")

(defgroup egfx-browser nil
  "Cross-platform native WebView browser inside Emacs."
  :group 'applications
  :prefix "egfx-browser-")

(defcustom egfx-browser-home-url egfx-browser--start-page-url
  "Default URL opened by `egfx-browser' and by `egfx-browser-open' with no target.
Defaults to \"about:start\", which renders the built-in offline start page
with search, bookmarks, frequently visited sites, and session restore.
Set to any \"https://...\" URL to use an external homepage instead."
  :type `(choice (const :tag "Built-in offline start page" ,egfx-browser--start-page-url)
                 (string :tag "Custom URL"))
  :group 'egfx-browser)

(defcustom egfx-browser-prewarm-new-tab t
  "When non-nil, pre-warm one idle `about:start' WebView behind the active tab.
Eliminates multi-process WebView spin-up latency and visual flash when
opening new tabs."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym val)
         (if val
             (when (fboundp 'egfx-browser--spare-schedule-warm)
               (egfx-browser--spare-schedule-warm))
           (when (fboundp 'egfx-browser--spare-discard)
             (egfx-browser--spare-discard))))
  :group 'egfx-browser)

(defcustom egfx-browser-search-url-format "https://duckduckgo.com/?q=%s"
  "URL template containing `%s' used when navigating to a plain search query."
  :type 'string
  :group 'egfx-browser)

(defcustom egfx-browser-profile-directory
  (expand-file-name "egfx-browser/profile" user-emacs-directory)
  "Local directory storing persistent cookies, SQLite data, and site storage."
  :type 'directory
  :group 'egfx-browser)

(defcustom egfx-browser-download-directory
  (let ((dl (expand-file-name "~/Downloads")))
    (if (file-directory-p dl) dl (expand-file-name "~")))
  "Default directory where `egfx-browser' saves downloaded files."
  :type 'directory
  :group 'egfx-browser)

(defcustom egfx-browser-new-window-in-background nil
  "When non-nil, open `target=\"_blank\"' links in background browser buffers."
  :type 'boolean
  :group 'egfx-browser)

(defcustom egfx-browser-file-chooser-style 'auto
  "Dialog style used for web `<input type=\"file\">' uploads.
`auto' uses the Emacs remote/local chooser on remote Browser Server tabs and
the OS file panel on local tabs; `native' always uses the OS file panel;
`emacs' always prompts in the Emacs minibuffer."
  :type '(choice (const :tag "Auto (remote-aware Emacs / local OS)" auto)
                 (const :tag "Native OS dialog" native)
                 (const :tag "Emacs minibuffer" emacs))
  :group 'egfx-browser)

(defcustom egfx-browser-omnibar-style 'popup
  "Prompt interface used by `egfx-browser-goto' (`o'), `egfx-browser-open' (`O'),
and `egfx-browser-edit-url'.
- `popup': Open the floating EGAF Browser Hub card when the GPU shell is active
  (default).
- `minibuffer': Prompt in Emacs's native minibuffer via `completing-read'
  (compatible with Vertico, Ivy, Helm, and built-in completion)."
  :type '(choice (const :tag "Floating EGAF Browser Hub popup (default)" popup)
                 (const :tag "Native Emacs minibuffer (completing-read)" minibuffer))
  :group 'egfx-browser)

(defcustom egfx-browser-remote-notify-new-ports t
  "When non-nil, notify in echo area when a connected remote opens a dev port."
  :type 'boolean
  :group 'egfx-browser)

(defcustom egfx-browser-remote-download-target 'local
  "Where WebView file downloads save when browsing a remote Browser Server.
`local' saves to `egfx-browser-download-directory' on this machine (press `R'
in `*Browser Downloads*' or `M D' to download on the remote host); `remote'
automatically redirects HTTP/HTTPS downloads onto the remote host's
`~/Downloads'; `ask' prompts for each download."
  :type '(choice (const :tag "Local disk (press R to send remote)" local)
                 (const :tag "Remote server ~/Downloads" remote)
                 (const :tag "Ask each time" ask))
  :group 'egfx-browser)

(defcustom egfx-browser-permission-policy 'ask
  "Default policy when a web page requests camera, microphone, or location access.
`ask' prompts in the minibuffer (with per-origin persistent memory); `allow'
or `deny' answers automatically without prompting."
  :type '(choice (const :tag "Ask in minibuffer" ask)
                 (const :tag "Always deny" deny)
                 (const :tag "Always allow" allow))
  :group 'egfx-browser)

(defcustom egfx-browser-dialog-handler nil
  "Optional custom handler for JavaScript `alert', `confirm', and `prompt'.
When non-nil, called as `(FUNCALL HANDLER KIND MESSAGE DEFAULT-TEXT)' where
KIND is `alert', `confirm', or `prompt'.  Should return `(OK . TEXT)' or a
boolean for `alert'/`confirm'.  When nil, uses Emacs minibuffer prompts."
  :type '(choice (const :tag "Built-in minibuffer prompts" nil) function)
  :group 'egfx-browser)

(defcustom egfx-browser-find-case-sensitive nil
  "When non-nil, in-page find defaults to case-sensitive matching."
  :type 'boolean
  :group 'egfx-browser)

(defcustom egfx-browser-zoom-step 0.1
  "Zoom step applied by `egfx-browser-zoom-in' and `egfx-browser-zoom-out'."
  :type 'number
  :group 'egfx-browser)

(defcustom egfx-browser-scroll-step 80
  "Vertical scroll step in CSS pixels for line scrolling commands."
  :type 'integer
  :group 'egfx-browser)

(defcustom egfx-browser-external-browser-function nil
  "URL opener for `egfx-browser-open-external', or nil for `browse-url'."
  :type '(choice (const :tag "Default (`browse-url')" nil) function)
  :group 'egfx-browser)

(defcustom egfx-browser-auto-focus t
  "When non-nil, manage OS keyboard focus automatically by page interaction state.
Clicking or focusing editable inputs or active keyboard widgets (such as ARIA
dropdown menus, modal dialogs, or sliders) grants WebView focus; dismissing
them, clicking regular content, blurring inputs, or navigating returns focus
to Emacs seamlessly without manual mode switching."
  :type 'boolean
  :group 'egfx-browser)

(defcustom egfx-browser-message-hook nil
  "Abnormal hook run when a web page posts a custom `web-message'.
Each function is called with `(BUFFER MESSAGE)' for messages not consumed
by `egfx-browser''s internal bridge."
  :type 'hook
  :group 'egfx-browser)

(defvar egfx-browser--show-header-line)

(define-obsolete-variable-alias 'egfx-browser-show-header-line
  'egfx-browser-show-chrome "0.8.0")
(defcustom egfx-browser-show-chrome t
  "When non-nil, display the browser chrome (top tab bar or vertical sidebar).
Set to nil for full-bleed browsing; toggle per buffer at any time with
`egfx-browser-toggle-header-line'."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym val)
         (when (and (fboundp 'egfx-browser--all-buffers)
                    (egfx-browser--all-buffers t))
           (dolist (b (egfx-browser--all-buffers t))
             (when (buffer-live-p b)
               (with-current-buffer b
                 (setq egfx-browser--show-header-line val))))
           (when (fboundp 'egfx-browser--refresh-all-chrome)
             (egfx-browser--refresh-all-chrome))
           (when (fboundp 'egfx-browser--shell-sync)
             (egfx-browser--shell-sync t))))
  :group 'egfx-browser)

(defcustom egfx-browser-show-load-progress 'icon
  "How `egfx-browser' displays page loading progress in the top toolbar.
- `icon': Replace the fixed-width reload icon with a stop icon while loading
  so tabs never shift horizontally (default).
- `percent': Show stop icon together with numeric loading percentage.
- nil: Hide loading progress changes on the toolbar reload button and tabs."
  :type '(choice (const :tag "Fixed-width icon only (no tab jitter)" icon)
                 (const :tag "Icon with numeric percentage" percent)
                 (const :tag "Disabled" nil))
  :set (lambda (sym val)
         (set-default sym val)
         (when (and (fboundp 'egfx-browser--all-buffers)
                    (egfx-browser--all-buffers t)
                    (fboundp 'egfx-browser--refresh-all-chrome))
           (egfx-browser--refresh-all-chrome)))
  :group 'egfx-browser)

(defcustom egfx-browser-hover-url-display 'overlay
  "Where to display hovered link target URLs.
- `overlay': Chrome-style floating status bubble at the bottom-left inside the
  web page without touching the `header-line' (default, zero tab jitter).
- `echo': Display in Emacs's echo area without logging to `*Messages*'.
- `header': Show inline inside the active `header-line' address pill.
- nil: Disable hover link previews."
  :type '(choice (const :tag "In-page bottom-left overlay (no tab jitter)" overlay)
                 (const :tag "Emacs echo area" echo)
                 (const :tag "Header-line address pill" header)
                 (const :tag "Disabled" nil))
  :group 'egfx-browser)

(defcustom egfx-browser-pip-frame-size 'auto
  "Default size for `egfx-browser-pip-frame'.
- `auto' (or nil, default): Automatically derives 16:9 `480x270 dp' scaled by
  `egfx-browser--ui-scale' across OS DPIs and font sizes.
- `(WIDTH . HEIGHT)' cons pair where each component may be:
  - integer (Emacs columns / lines, e.g. `(56 . 16)')
  - float 0.0-1.0 (fraction of parent frame, e.g. `(0.32 . 0.32)')
  - `(dp . N)' (logical pixels scaled by UI scale)
  - `(px . N)' / `(text-pixels . N)' (raw frame pixels)."
  :type '(choice (const :tag "Automatic (16:9 scaled with DPI & font)" auto)
                 (cons :tag "(WIDTH . HEIGHT)" sexp sexp))
  :group 'egfx-browser)

(defcustom egfx-browser-pip-frame-position 'bottom-right
  "Screen corner used to place the floating `egfx-browser-pip-frame' window."
  :type '(choice (const :tag "Bottom right" bottom-right)
                 (const :tag "Top right" top-right)
                 (const :tag "Bottom left" bottom-left)
                 (const :tag "Top left" top-left))
  :group 'egfx-browser)

(defcustom egfx-browser-pip-fallback-to-frame t
  "When non-nil, fall back to `egfx-browser-pip-frame' if native `<video>' PiP
is unavailable or blocked by browser user-gesture policy."
  :type 'boolean
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Global & buffer-local state
;; ---------------------------------------------------------------------------

(defvar egfx-browser--url-history nil
  "Minibuffer history of URLs and search queries entered in `egfx-browser'.")

(defvar egfx-browser--find-history nil
  "Minibuffer history of in-page search strings in `egfx-browser'.")

(defvar egfx-browser--live-buffers nil
  "Tracked list of live `egfx-browser-mode' buffers for O(1) hook checks.")

(defvar egfx-browser--last-scroll-activity-time 0.0
  "Timestamp (`float-time') of the latest web page scroll activity.")

(defvar-local egfx-browser--canvas nil
  "Live `egfx-canvas' hosting the native WebView for this buffer.")

(defvar-local egfx-browser--first-paint-pending nil
  "Non-nil before a newly mounted cold WebView completes its initial paint.")

(defvar-local egfx-browser--spare-claimed-ready nil
  "Non-nil when this buffer claimed a ready spare `about:start' WebView.")

(defvar-local egfx-browser--spare-claimed-html nil
  "Pre-rendered `about:start' HTML loaded inside a claimed spare WebView.")

(defvar-local egfx-browser--spare-claimed-gen nil
  "Value of `egfx-browser--start-data-gen' when claimed spare was rendered.")

(defvar egfx-browser--outgoing-window-buffer nil
  "Dynamic outgoing buffer displayed in a browser window prior to switch.")

(defvar egfx-browser--transition-cover nil
  "Active cold-tab cover plist `(:cover BUF :owned-canvas CV :target BUF ...)'.")

(defvar egfx-browser--deferred-close-canvases nil
  "Detached `egfx-canvas' surfaces hidden in batch and awaiting post-batch close.")

(defvar egfx-browser--deferred-close-timer nil
  "Fallback zero-delay timer flushing `egfx-browser--deferred-close-canvases'.")

(defvar egfx-browser--force-transition-cover nil
  "When non-nil in tests, enable cold-tab transition cover on mock backends.")

(defconst egfx-browser--transition-cover-max-sec 1.5
  "Maximum seconds to hold outgoing tab over an unrendered cold WebView.")

(defvar egfx-browser--spare-webview nil
  "Pre-warmed spare `about:start' WebView plist, or nil.")

(defvar egfx-browser--spare-warm-timer nil
  "Idle timer warming the next spare `about:start' WebView.")

(defvar egfx-browser--force-spare-prewarm nil
  "When non-nil in tests, enable spare `about:start' pre-warming in batch.")

(defconst egfx-browser--spare-warm-idle-sec 0.18
  "Idle delay in seconds before warming the next spare `about:start' WebView.")

(defvar-local egfx-browser--host-window nil
  "Sticky Emacs window currently hosting this buffer's native WebView.
Prevents native `split-window-right' (`C-x 3') / `split-window-below' (`C-x 2')
duplicate buffer clones from teleporting the WebView when focus moves to the
newly split window before the user switches its buffer.")

(defvar-local egfx-browser--url ""
  "Current URL displayed in this browser buffer.")

(defvar-local egfx-browser--title ""
  "Current document title for this browser buffer.")

(defvar-local egfx-browser--loading nil
  "Non-nil while the WebView is currently loading.")

(defvar-local egfx-browser--redirected-dl-ids nil
  "List of native download integer IDs handed off to remote Browser Server.")

(defvar-local egfx-browser--progress 0.0
  "Current page load progress in 0.0..1.0.")

(defvar-local egfx-browser--can-back nil
  "Non-nil when backward navigation history is available.")

(defvar-local egfx-browser--can-forward nil
  "Non-nil when forward navigation history is available.")

(defvar-local egfx-browser--zoom 1.0
  "Current page zoom factor.")

(defvar-local egfx-browser--web-focused nil
  "Non-nil when native OS keyboard focus currently resides in the WebView.")

(defvar-local egfx-browser--input-active nil
  "Non-nil when the web page's active element is an editable text input.")

(defvar-local egfx-browser--widget-active nil
  "Non-nil when the web page's active element is a non-text keyboard widget.")

(defvar-local egfx-browser--selection-active nil
  "Non-nil when text is currently selected inside the web page.")

(defvar-local egfx-browser--passthrough nil
  "Non-nil when raw-key passthrough mode is explicitly active (`C-z').")

(defvar-local egfx-browser--hover-url nil
  "Target URL currently hovered by the pointer inside the web page, or nil.")

(defvar-local egfx-browser--favicon-url nil
  "Most recently discovered favicon URL for this browser buffer, or nil.")

(defvar-local egfx-browser--show-header-line t
  "Buffer-local effective visibility of the top `header-line' toolbar.")

(defvar-local egfx-browser--pip-saved-mode-line nil
  "Saved `(SET-P . VALUE)' of `mode-line-format' before entering PiP frame.")

(defvar egfx-browser--pip-frame nil
  "Active always-on-top floating Emacs mini-frame for PiP, or nil.")

(defvar egfx-browser--pip-buffer nil
  "Browser buffer currently hosted inside `egfx-browser--pip-frame', or nil.")

(defvar egfx-browser--pip-return-window nil
  "Main-frame window to restore when docking `egfx-browser--pip-buffer'.")

(defvar-local egfx-browser--find-query nil
  "Current active in-page find query string, or nil.")

(defvar-local egfx-browser--find-found nil
  "Match status of the latest in-page find (`t', `nil', or `pending').")

(defvar-local egfx-browser--find-index 0
  "1-based active match index for the latest in-page find, or 0.")

(defvar-local egfx-browser--find-count 0
  "Total match count for the latest in-page find, or 0.")

(defvar-local egfx-browser--find-case-sensitive nil
  "Non-nil when in-page find is case-sensitive in this buffer.")

(defvar-local egfx-browser--playing-audio nil
  "Non-nil when the web page is currently playing audio.")

(defvar-local egfx-browser--muted nil
  "Non-nil when audio output for this browser buffer is muted.")

(defvar-local egfx-browser--pinned nil
  "Non-nil when this browser buffer is pinned.")

(defvar-local egfx-browser--private nil
  "Non-nil when this browser buffer runs in ephemeral incognito/private mode.")

(defvar-local egfx-browser--profile-name "default"
  "Named profile associated with this browser buffer.")

(defvar-local egfx-browser--profile-dir nil
  "Expanded profile directory associated with this browser buffer.")

(defvar-local egfx-browser--user-agent nil
  "Buffer-local User-Agent override, or nil for engine default.")

(defvar-local egfx-browser--user-agent-tab-override nil
  "Cons `(t . UA)' when an explicit single-tab User-Agent override is active.")

(defvar-local egfx-browser--applied-canvas-ua :unset
  "Last User-Agent string sent to `egfx-browser--canvas' via `set-user-agent'.")

(defvar-local egfx-browser--ua-resync-url nil
  "URL last reloaded after a mid-navigation cross-origin User-Agent switch.")

(defvar-local egfx-browser--proxy nil
  "Proxy URL active when this browser buffer was mounted, or nil.")

(defvar-local egfx-browser--suspended nil
  "Non-nil when this browser buffer's native WebView is currently suspended.")

(defvar-local egfx-browser--manual-suspend-visible nil
  "Non-nil when this buffer was manually suspended while visible in a window.")

(defvar-local egfx-browser--last-active 0.0
  "Epoch timestamp when this browser buffer was last active or visible.")

(defvar-local egfx-browser--scroll-x 0
  "Last known horizontal scroll offset in CSS pixels.")

(defvar-local egfx-browser--scroll-y 0
  "Last known vertical scroll offset in CSS pixels.")

(defvar-local egfx-browser--pending-scroll nil
  "Cons `(X . Y)' to restore once the page finishes loading, or nil.")

(defvar-local egfx-browser--ckpt-guard-until 0.0
  "Timestamp until which transient `(0, 0)' page-boot scroll events are ignored.")

(defvar-local egfx-browser--tab-history nil
  "Ordered list of `(:url STR :title STR)' entries visited in this buffer.")

(defvar-local egfx-browser--virtual-fwd-history nil
  "Forward history entries popped by cross-restart virtual `egfx-browser-back'.")

(defvar-local egfx-browser--native-nav-depth 0
  "Number of in-session native WebView back steps available above restore root.")

(defvar-local egfx-browser--in-virtual-history nil
  "Non-nil while navigated behind the session-restore root via virtual Back.")

(defvar-local egfx-browser--virtual-nav-in-progress nil
  "Non-nil while a virtual cross-restart Back/Forward load is in flight.")

(defvar-local egfx-browser--last-recorded-url nil
  "Last URL recorded into history for this buffer to deduplicate KVO updates.")

(defvar-local egfx-browser--syscall-recording nil
  "Non-nil while quick-action trace recording is active in this tab.")

(defun egfx-browser--keep-alive-p (&optional buffer)
  "Return non-nil when BUFFER is currently kept alive 24/7 in the background."
  (let ((buf (or buffer (current-buffer))))
    (and (buffer-live-p buf)
         (with-current-buffer buf
           (and (derived-mode-p 'egfx-browser-mode)
                (or (equal egfx-browser--host-mode "server-live")
                    (equal egfx-browser--act-state "daemon")
                    (equal egfx-browser--act-kind "server-live")))))))

(defvar-local egfx-browser--last-typed-url nil
  "Last URL explicitly typed by the user for frecency typed-count weighting.")

(defvar-local egfx-browser--last-origin nil
  "Last origin whose per-site zoom preference was applied in this buffer.")

(defvar-local egfx-browser--last-error nil
  "Plist describing the most recent navigation or process error, or nil.")

(defvar-local egfx-browser--error-url nil
  "Original URL that failed before rendering the built-in error page.")

(defvar-local egfx-browser--error-page-active nil
  "Non-nil while the built-in error/crash page is currently displayed.")

(defvar-local egfx-browser--inline-html-active nil
  "Non-nil while the WebView holds inline HTML loaded via `load-html'.")

(defvar-local egfx-browser--url-before-error nil
  "Last URL active prior to a failed navigation, ignored by error-page KVO.")

(defvar-local egfx-browser--pending-load nil
  "Non-nil when a background or suspended buffer is waiting for display to mount.")

(defvar-local egfx-browser--pending-html nil
  "Cons `(HTML . BASE-URL)' queued for a lazy background buffer, or nil.")

(defvar-local egfx-browser--js-seq 0
  "Monotonic request counter for asynchronous JavaScript evaluation.")

(defvar-local egfx-browser--js-callbacks nil
  "Hash table mapping pending JS request IDs to completion callbacks.")

(defvar-local egfx-browser--next-cookie-req-id 0
  "Monotonic request counter for asynchronous native cookie imports.")

(defvar-local egfx-browser--cookie-callbacks nil
  "Hash table mapping pending cookie-import request IDs to callbacks.")

(defun egfx-browser--canvas-of (buffer)
  "Return the live `egfx-canvas' owned by BUFFER, or nil."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (and egfx-browser--canvas
           (egfx-live-p egfx-browser--canvas)
           egfx-browser--canvas))))

(defun egfx-browser--buffer-in-space-p (buf space-id)
  "Return non-nil when live browser BUF belongs to SPACE-ID (or is private)."
  (and (buffer-live-p buf)
       (or (buffer-local-value 'egfx-browser--private buf)
           (let ((bsid (buffer-local-value 'egfx-browser--space-id buf)))
             (or (null bsid) (equal bsid space-id))))))

(defun egfx-browser--all-buffers (&optional all-spaces)
  "Return live `egfx-browser-mode' buffers in `buffer-list' order.
By default returns buffers belonging to the active Space (plus private tabs).
When ALL-SPACES is non-nil, returns live buffers across every warm Space."
  (when egfx-browser--live-buffers
    (setq egfx-browser--live-buffers
          (cl-remove-if-not
           (lambda (buf)
             (and (buffer-live-p buf)
                  (with-current-buffer buf (derived-mode-p 'egfx-browser-mode))))
           egfx-browser--live-buffers))
    (when egfx-browser--live-buffers
      (let ((cur-sid (unless all-spaces (egfx-browser--active-session))))
        (cl-remove-if-not
         (lambda (buf)
           (and (memq buf egfx-browser--live-buffers)
                (or all-spaces
                    (egfx-browser--buffer-in-space-p buf cur-sid))))
         (buffer-list))))))

;; ---------------------------------------------------------------------------
;; URL / Origin / Security Normalization & Buffer Naming
;; ---------------------------------------------------------------------------

(defconst egfx-browser--file-url-segment-chars
  (let ((vec (make-bool-vector 128 nil)))
    (dolist (ch (append (number-sequence ?a ?z)
                        (number-sequence ?A ?Z)
                        (number-sequence ?0 ?9)
                        '(?- ?. ?_ ?~ ?! ?$ ?& ?' ?\( ?\) ?* ?+ ?, ?\; ?= ?@)))
      (aset vec ch t))
    vec)
  "RFC 3986 safe ASCII characters left unescaped in `file://' path segments.")

(defun egfx-browser--file-to-url (file)
  "Convert local filesystem path FILE into a valid RFC 8089 `file://' URL.
Handles POSIX paths, Windows drive letters (`C:\\...'), UNC paths, spaces,
UTF-8 characters, and reserved path characters (`#', `?', `%')."
  (let* ((raw (string-trim (or file "")))
         (win-drive-p (string-match-p "\\`[A-Za-z]:[\\\\/]" raw))
         (unc-p (string-match-p "\\`\\(?:\\\\\\\\\\|//\\)[^\\\\/]" raw))
         (norm
          (cond
           ((and win-drive-p (not (eq system-type 'windows-nt)))
            (replace-regexp-in-string "\\\\" "/" raw))
           (unc-p
            (replace-regexp-in-string "\\\\" "/" raw))
           (t
            (replace-regexp-in-string "\\\\" "/" (expand-file-name raw)))))
         (norm (if (string-match-p "\\`[A-Za-z]:/" norm)
                   (concat "/" norm)
                 norm))
         (parts (split-string norm "/"))
         (encoded-parts
          (mapcar (lambda (seg)
                    (cond
                     ((string-empty-p seg) "")
                     ((string-match-p "\\`[A-Za-z]:\\'" seg) (upcase seg))
                     (t
                      (mapconcat
                       (lambda (b)
                         (if (and (< b 128) (aref egfx-browser--file-url-segment-chars b))
                             (char-to-string b)
                           (format "%%%02X" b)))
                       (encode-coding-string seg 'utf-8)
                       ""))))
                  parts))
         (joined (mapconcat #'identity encoded-parts "/")))
    (if (string-prefix-p "//" joined)
        (concat "file:" joined)
      (concat "file://" joined))))

(defun egfx-browser--parse-mesh-uri (input)
  "Parse a `mesh://<host>/<path>' or `/mesh:<host>:<path>' target in INPUT.
Return `(HOST . REMOTE-PATH)' when INPUT is a canonical or TRAMP-style Mesh
remote file target, or nil otherwise."
  (let ((s (string-trim (or input ""))))
    (cond
     ((string-match "\\`mesh://\\([^/?# \t\n]+\\)\\(/.*\\)?\\'" s)
      (let* ((host (match-string 1 s))
             (rest (replace-regexp-in-string "\\`/+" "/" (or (match-string 2 s) "/")))
             (rpath (if (string-prefix-p "/~" rest)
                        (substring rest 1)
                      rest)))
        (when (and (not (string-empty-p host))
                   (not (string-empty-p rpath)))
          (cons host rpath))))
     ((string-match "\\`/mesh:\\([^:/ \t\n]+\\):\\(.+\\)\\'" s)
      (let* ((host (match-string 1 s))
             (raw (string-trim (match-string 2 s)))
             (rpath (if (string-prefix-p "/" raw)
                        (replace-regexp-in-string "\\`/+" "/" raw)
                      raw)))
        (when (and (not (string-empty-p host))
                   (not (string-empty-p rpath)))
          (cons host rpath))))
     (t nil))))

(defun egfx-browser--format-mesh-uri (host remote-path)
  "Format HOST and REMOTE-PATH into a canonical `mesh://<host>/<path>' URI."
  (let ((h (string-trim (or host "")))
        (p (string-trim (or remote-path ""))))
    (cond
     ((or (string-empty-p h) (string-empty-p p)) "")
     ((string-prefix-p "/" p)
      (format "mesh://%s%s" h (replace-regexp-in-string "\\`/+" "/" p)))
     (t (format "mesh://%s/%s" h p)))))

(defvar-local egfx-browser--logical-url nil
  "Canonical logical URI (such as `mesh://<host>/<path>') for the current page.
Preserves stable bookmark/session identity when the WebView loads an ephemeral
loopback static-mount port or temporary staged file.")

(defvar-local egfx-browser--logical-transport-url nil
  "Underlying transport URL last resolved for `egfx-browser--logical-url'.")

(defvar-local egfx-browser--logical-mount nil
  "Cons `(TRANSPORT-PREFIX . MESH-DIR-PREFIX)' for relative remote-file links.")

(defvar egfx-browser--mesh-url-resolver nil
  "Optional function `(HOST REMOTE-PATH BUFFER)' resolving `mesh://' URIs.
When non-nil, returns a plist `(:url TRANSPORT-URL :canonical-url CANON
:mount-prefix MPFX :mesh-dir-prefix DPFX :title TITLE)'.")

(defun egfx-browser--canonical-url (&optional buffer)
  "Return the stable bookmark/session URL of BUFFER (preferring `mesh://')."
  (with-current-buffer (or buffer (current-buffer))
    (or (and (stringp egfx-browser--logical-url)
             (not (string-empty-p egfx-browser--logical-url))
             egfx-browser--logical-url)
        egfx-browser--url
        "")))

(defun egfx-browser--bookmarked-buffer-p (&optional buffer)
  "Return non-nil when BUFFER's canonical or transport URL is bookmarked."
  (with-current-buffer (or buffer (current-buffer))
    (and (not egfx-browser--private)
         (or (and (stringp egfx-browser--logical-url)
                  (not (string-empty-p egfx-browser--logical-url))
                  (egfx-browser--store-bookmark-p egfx-browser--logical-url))
             (and (stringp egfx-browser--url)
                  (not (string-empty-p egfx-browser--url))
                  (egfx-browser--store-bookmark-p egfx-browser--url))))))

(defun egfx-browser--normalize-target (input)
  "Normalize user INPUT into a navigable URL string.
Accepts explicit schemes (`http://', `https://', `file://', `mesh://',
`/mesh:<host>:<path>', `about:', `data:', `blob:'), local file paths (POSIX,
`~/', Windows `C:\\...', or existing files), bare hostnames (`example.com',
`localhost:8080'), search engine prefixes (`g query', `gh query', ...), or
plain search queries."
  (let ((s (string-trim (or input ""))))
    (cond
     ((string-empty-p s)
      egfx-browser-home-url)
     ((when-let* ((mp (egfx-browser--parse-mesh-uri s)))
        (egfx-browser--format-mesh-uri (car mp) (cdr mp))))
     ((string-match "\\`file://\\([A-Za-z]:[\\\\/].*\\)\\'" s)
      (concat "file:///"
              (replace-regexp-in-string "\\\\" "/" (match-string 1 s))))
     ((string-match-p "\\`\\(?:https?\\|file\\|about\\|data\\|blob\\):" s)
      s)
     ((or (string-match-p "\\`[A-Za-z]:[\\\\/]" s)
          (file-name-absolute-p s)
          (string-prefix-p "~/" s)
          (string-prefix-p "~\\" s)
          (and (string-match-p "\\`\\.\\.?[\\\\/]" s)
               (not (string-match-p "\n" s))
               (file-exists-p s))
          (and (not (string-match-p "\n" s))
               (file-regular-p s)))
      (egfx-browser--file-to-url s))
     ((and (not (string-match-p "[ \t\n]" s))
           (or (string-match-p "\\`localhost\\(?:[:/].*\\)?\\'" s)
               (string-match-p "\\`[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\(?:[:/].*\\)?\\'" s)
               (string-match-p "\\`[[:alnum:]_-]+\\.[[:alpha:]][[:alnum:].-]*\\(?:[:/?#].*\\)?\\'" s)))
      (concat (if (or (string-prefix-p "localhost" s)
                      (string-match-p "\\`[0-9]+\\." s))
                  "http://"
                "https://")
              s))
     ((egfx-browser--expand-search-prefix s))
     (t
      (format egfx-browser-search-url-format (url-hexify-string s))))))

(defun egfx-browser--origin-of (url-or-origin)
  "Normalize URL-OR-ORIGIN to `scheme://host[:port]' or canonical `file:///' URL."
  (let ((s (string-trim (or url-or-origin ""))))
    (cond
     ((string-empty-p s)
      "unknown")
     ((and (fboundp 'egfx-browser--start-page-url-p)
           (egfx-browser--start-page-url-p s))
      egfx-browser--start-page-url)
     ((let ((case-fold-search t))
        (string-prefix-p "file://" s))
      (let* ((rest (substring s 7))
             (rest (if (let ((case-fold-search t))
                         (string-prefix-p "localhost/" rest))
                       (substring rest 9)
                     rest))
             (base (car (split-string rest "[?#]"))))
        (if (string-empty-p base)
            "file://"
          (let ((norm (if (let ((case-fold-search nil))
                            (string-match "\\`/[a-z]:" base))
                          (concat "/" (upcase (substring base 1 2)) (substring base 2))
                        base)))
            (concat "file://" norm)))))
     (t
      (let* ((parsed (url-generic-parse-url s))
             (scheme (url-type parsed))
             (host (url-host parsed))
             (port (url-portspec parsed)))
        (cond
         ((and scheme host (not (string-empty-p host)))
          (if (and port (> port 0)
                   (not (or (and (string= scheme "https") (= port 443))
                            (and (string= scheme "http") (= port 80)))))
              (format "%s://%s:%d" scheme host port)
            (format "%s://%s" scheme host)))
         (t s)))))))

(defconst egfx-browser--loopback-http-regexp
  "\\`http://\\(?:localhost\\|127\\.0\\.0\\.1\\|\\[::1\\]\\)\\(?::[0-9]*\\)?\\(?:[/?#]\\|\\'\\)"
  "Regexp matching plain-HTTP URLs strictly on the loopback interface.
Rejects userinfo spoofing such as `http://localhost:80@evil.example/'.")

(defun egfx-browser--secure-url-p (url)
  "Return non-nil when URL is a secure context (HTTPS or loopback HTTP)."
  (and (stringp url)
       (or (let ((case-fold-search t))
             (and (string-prefix-p "https://" url t)
                  (let ((host (url-host (url-generic-parse-url url))))
                    (and (stringp host) (not (string-empty-p host))))))
           (let ((case-fold-search t))
             (and (string-match-p egfx-browser--loopback-http-regexp url) t)))))

(defun egfx-browser--security-state ()
  "Return the security symbol for the current browser buffer.
One of `error', `secure', `insecure', or `local'."
  (cond
   ((and egfx-browser--last-error
         (or (plist-get egfx-browser--last-error :tls)
             (plist-get egfx-browser--last-error :crash)
             (plist-get egfx-browser--last-error :code)))
    'error)
   ((string-prefix-p "https://" (or egfx-browser--url "") t)
    'secure)
   ((string-prefix-p "http://" (or egfx-browser--url "") t)
    (let ((case-fold-search t))
      (if (string-match-p egfx-browser--loopback-http-regexp egfx-browser--url)
          'local
        'insecure)))
   (t 'local)))

(defun egfx-browser--truncate (str max-len)
  "Truncate STR to MAX-LEN characters with an ellipsis if longer."
  (let ((s (or str "")))
    (if (<= (length s) max-len)
        s
      (concat (substring s 0 (max 1 (- max-len 1))) "…"))))

(defun egfx-browser--short-host (url)
  "Extract a readable short host or label from URL."
  (cond
   ((or (null url) (string-empty-p url)
        (egfx-browser--start-page-url-p url))
    egfx-browser--start-page-title)
   ((string-match "\\`https?://\\(?:www\\.\\)?\\([^/:?#]+\\)" url)
    (match-string 1 url))
   ((string-prefix-p "file://" url)
    (let* ((raw (substring url 7))
           (no-frag (car (split-string raw "[?#]" nil)))
           (decoded (or (ignore-errors
                          (decode-coding-string (url-unhex-string no-frag t) 'utf-8))
                        no-frag))
           (base (file-name-nondirectory (directory-file-name decoded))))
      (if (string-empty-p base) "Local File" base)))
   (t (egfx-browser--truncate url 24))))

(defun egfx-browser--update-buffer-name ()
  "Update the current browser buffer name from page title or host."
  (when (derived-mode-p 'egfx-browser-mode)
    (let* ((label (if (and (stringp egfx-browser--title)
                           (not (string-empty-p (string-trim egfx-browser--title))))
                      (egfx-browser--truncate (string-trim egfx-browser--title) 32)
                    (egfx-browser--short-host egfx-browser--url)))
           (want (format "*Browser%s: %s*"
                         (if egfx-browser--private " (Private)" "")
                         label)))
      (unless (string= (buffer-name) want)
        (rename-buffer (generate-new-buffer-name want))))))

(defun egfx-browser--zoom-persistable-url-p (url)
  "Return non-nil when URL supports persisted `site_prefs' zoom."
  (or (egfx-browser--store-trackable-url-p url)
      (and (fboundp 'egfx-browser--start-page-url-p)
           (egfx-browser--start-page-url-p url))))

(defun egfx-browser--record-navigation (url &optional title typed)
  "Record URL into SQLite history, per-tab history, and apply site zoom."
  (when (egfx-browser--store-trackable-url-p url)
    (if egfx-browser--virtual-nav-in-progress
        (progn
          (setq egfx-browser--last-recorded-url url)
          (when (and egfx-browser--tab-history
                     (not (equal (plist-get (car egfx-browser--tab-history) :url) url)))
            (plist-put (car egfx-browser--tab-history) :url url)))
      (unless (equal url egfx-browser--last-recorded-url)
        (setq egfx-browser--last-recorded-url url)
        (unless egfx-browser--private
          (let ((is-typed (or typed (equal url egfx-browser--last-typed-url))))
            (when (equal url egfx-browser--last-typed-url)
              (setq egfx-browser--last-typed-url nil))
            (ignore-errors (egfx-browser--store-record-visit url (or title "") is-typed))
            (when (boundp 'egfx-browser--start-data-gen)
              (cl-incf egfx-browser--start-data-gen))))
        (unless (and egfx-browser--tab-history
                     (equal (plist-get (car egfx-browser--tab-history) :url) url))
          (when egfx-browser--tab-history
            (setq egfx-browser--native-nav-depth
                  (1+ (or egfx-browser--native-nav-depth 0))))
          (setq egfx-browser--virtual-fwd-history nil
                egfx-browser--in-virtual-history nil)
          (push (list :url url :title (or title "")) egfx-browser--tab-history)))))
  ;; Apply remembered per-origin zoom when entering a new origin (non-private only).
  (when (and (not egfx-browser--private)
             (egfx-browser--zoom-persistable-url-p url))
    (let ((orig (egfx-browser--origin-of url)))
      (unless (equal orig egfx-browser--last-origin)
        (setq egfx-browser--last-origin orig)
        (let ((target-z (or (egfx-browser--store-site-zoom-get orig) 1.0)))
          (when (> (abs (- target-z (or egfx-browser--zoom 1.0))) 0.01)
            (setq egfx-browser--zoom target-z)
            (when egfx-browser--canvas
              (egfx-browser--call egfx-browser--canvas 'set-zoom target-z))))))))

(defun egfx-browser--tab-history-entries ()
  "Return ordered per-tab history entries for the current browser buffer."
  (let ((cur egfx-browser--url)
        (past (reverse egfx-browser--tab-history))
        (fwd egfx-browser--virtual-fwd-history))
    (mapcar (lambda (e)
              (list :url (plist-get e :url)
                    :title (plist-get e :title)
                    :current (equal (plist-get e :url) cur)))
            (append past fwd))))

;; ---------------------------------------------------------------------------
;; Clickable Compact Header Line
;; ---------------------------------------------------------------------------

(defun egfx-browser--hl-escape (text)
  "Escape literal `%' in TEXT so `format-mode-line' prints it verbatim."
  (string-replace "%" "%%" (or text "")))

(defvar egfx-browser--editing-url nil
  "Browser buffer currently prompting for URL editing in the minibuffer, or nil.")

(defun egfx-browser--hl-button (text face help command &optional hover-face shift-command disabled icon-spec drag-tab-buf)
  "Return a clickable `header-line' segment TEXT invoking public COMMAND.
Blocks `[header-line down-mouse-1]' so global `mouse-drag-header-line' never
swallows clicks.  When DRAG-TAB-BUF is non-nil, `[header-line down-mouse-1]'
supports live tab drag-to-reorder while preserving clicks on COMMAND.
When DISABLED is non-nil, omits hover highlight.  Optional ICON-SPEC
`(NAME COLOR WIDTH HEIGHT)' renders a crisp vector SVG icon on GUI frames
while preserving TEXT as fallback."
  (let* ((click-fn
          (if disabled
              #'ignore
            (lambda (event)
              (let* ((win (and (consp (event-start event))
                               (posn-window (event-start event))))
                     (mods (event-modifiers event))
                     (multi-click (or (memq 'double mods) (memq 'triple mods))))
                (cond
                 ((and (eq command #'egfx-browser-edit-url) multi-click)
                  nil)
                 ((and (eq command #'egfx-browser-edit-url)
                       (egfx-browser--frame-minibuffer-active-p win)
                       (window-live-p win)
                       (eq egfx-browser--editing-url (window-buffer win)))
                  (egfx-browser--run-outside-minibuffer win nil))
                 (t
                  (egfx-browser--run-outside-minibuffer
                   win
                   (lambda ()
                     (when (window-live-p win)
                       (select-window win))
                     (when (and (derived-mode-p 'egfx-browser-mode)
                                egfx-browser--web-focused
                                (not (eq command #'egfx-browser-focus-emacs)))
                       (egfx-browser-focus-emacs))
                     (call-interactively command)))))))))
         (map (make-sparse-keymap)))
    (if (and drag-tab-buf (not disabled))
        (progn
          (define-key map [header-line down-mouse-1]
                      (lambda (event)
                        (interactive "e")
                        (egfx-browser--header-tab-mouse-down drag-tab-buf event click-fn)))
          (define-key map [header-line drag-mouse-1] #'ignore))
      (define-key map [header-line down-mouse-1] #'ignore))
    (define-key map [header-line mouse-1]
                (if disabled
                    #'ignore
                  (lambda (event)
                    (interactive "e")
                    (funcall click-fn event))))
    (when (functionp shift-command)
      (define-key map [header-line S-down-mouse-1] #'ignore)
      (define-key map [header-line S-mouse-1]
                  (lambda (event)
                    (interactive "e")
                    (let ((win (and (consp (event-start event))
                                    (posn-window (event-start event)))))
                      (egfx-browser--run-outside-minibuffer
                       win
                       (lambda ()
                         (when (window-live-p win)
                           (select-window win))
                         (funcall shift-command)))))))
    (let* ((escaped (egfx-browser--hl-escape text))
           (img (when icon-spec
                  (egfx-browser--svg-icon (nth 0 icon-spec)
                                          (nth 1 icon-spec)
                                          (nth 2 icon-spec)
                                          (nth 3 icon-spec))))
           (props (list 'face face
                        'mouse-face (unless disabled (or hover-face 'mode-line-highlight))
                        'help-echo help
                        'local-map map)))
      (when img
        (setq props (append (list 'display img) props)))
      (apply #'propertize escaped props))))

(defun egfx-browser--header-line ()
  "Render the single-row, theme-adaptive `header-line-format' browser toolbar.
Adapts seamlessly to `egfx-browser-tab-style' (`compact', `fixed', `sidebar',
`popover', or `none') without stacking an extra top `tab-line'."
  (when egfx-browser--show-header-line
    (let* ((pal (egfx-browser--chrome-palette))
           (hm  (egfx-browser--header-metrics))
           (bv  (plist-get hm :box-v))
           (iw  (plist-get hm :icon-w))
           (ih  (plist-get hm :icon-h))
           (sw  (plist-get hm :star-w))
           (csz (plist-get hm :close-sz))
           (tbg  (plist-get pal :toolbar-bg))
           (pbg  (plist-get pal :pill-bg))
           (phbg (or (plist-get pal :pill-hover) (plist-get pal :hover-bg)))
           (hbg  (plist-get pal :hover-bg))
           (fg   (plist-get pal :fg))
           (fgm  (plist-get pal :fg-muted))
           (fgd  (plist-get pal :fg-dim))
           (acc  (plist-get pal :accent))
           (warn (plist-get pal :warn))
           (ok   (plist-get pal :ok))
           (err  (plist-get pal :err))
           (priv (plist-get pal :priv))
           (style (with-suppressed-warnings ((obsolete egfx-browser-tab-style))
                    egfx-browser-tab-style))
           (cur-buf (current-buffer))
           (drag-cur (and (memq style '(compact fixed)) cur-buf))
           (tab-count (max 1 (length (egfx-browser--ordered-tabs))))
           (tb-sp (propertize " " 'face `(:background ,tbg :box (:line-width (0 . ,bv) :color ,tbg))))
           (tb-gap (egfx-browser--px-space 6 tbg bv))
           (pl-sp (propertize " " 'face `(:background ,pbg :box (:line-width (0 . ,bv) :color ,pbg))))
           (pl-pad (egfx-browser--px-space 6 pbg bv))
           (nav-face `(:background ,tbg :foreground ,fg :box (:line-width (0 . ,bv) :color ,tbg)))
           (nav-hover `(:background ,hbg :foreground ,fg :box (:line-width (0 . ,bv) :color ,hbg)))
           (pill-hover `(:background ,phbg :foreground ,fg :box (:line-width (0 . ,bv) :color ,phbg)))
           (nav-dim `(:background ,tbg :foreground ,fgd :box (:line-width (0 . ,bv) :color ,tbg)))
         ;; Optional far-left sidebar toggle button (`sidebar' style)
         (sb-open (and (eq style 'sidebar) (egfx-browser--sidebar-open-p)))
         (sb-part
          (when (eq style 'sidebar)
            (let* ((s-bg (if sb-open hbg tbg))
                   (s-fg (if sb-open acc fg))
                   (s-face `(:background ,s-bg :foreground ,s-fg :weight ,(if sb-open 'semibold 'normal)
                                         :box (:line-width (0 . ,bv) :color ,s-bg)))
                   (s-hov `(:background ,hbg :foreground ,fg :weight semibold
                                        :box (:line-width (0 . ,bv) :color ,hbg)))
                   (tip (format "Toggle vertical tabs sidebar (v / s-b) · %d tab%s"
                                tab-count (if (= tab-count 1) "" "s"))))
              (concat
               (egfx-browser--hl-button
                " ◧ " s-face tip #'egfx-browser-sidebar-toggle s-hov
                nil nil (list 'sidebar s-fg iw ih))
               (egfx-browser--hl-button
                (format "%d " tab-count)
                `(:background ,s-bg :foreground ,(if sb-open acc fgm) :weight semibold
                              :box (:line-width (0 . ,bv) :color ,s-bg))
                tip #'egfx-browser-sidebar-toggle s-hov)
               tb-sp))))
         ;; Left navigation controls (crisp Retina vector SVG icons)
         (back (egfx-browser--hl-button
                " ← "
                (if egfx-browser--can-back nav-face nav-dim)
                (if egfx-browser--can-back
                    "Back (l / s-[ / two-finger swipe right)"
                  "No previous page in this tab")
                #'egfx-browser-back nav-hover nil (not egfx-browser--can-back)
                (list 'back (if egfx-browser--can-back fg fgd) iw ih)))
         (fwd  (egfx-browser--hl-button
                " → "
                (if egfx-browser--can-forward nav-face nav-dim)
                (if egfx-browser--can-forward
                    "Forward (r / s-] / two-finger swipe left)"
                  "No forward page in this tab")
                #'egfx-browser-forward nav-hover nil (not egfx-browser--can-forward)
                (list 'forward (if egfx-browser--can-forward fg fgd) iw ih)))
         (rld  (cond
                ((and egfx-browser--loading (eq egfx-browser-show-load-progress 'percent))
                 (concat
                  (egfx-browser--hl-button
                   " × "
                   `(:background ,tbg :foreground ,warn :weight bold
                                 :box (:line-width (0 . ,bv) :color ,tbg))
                   "Stop loading (S)"
                   #'egfx-browser-stop
                   `(:background ,hbg :foreground ,warn :weight bold
                                 :box (:line-width (0 . ,bv) :color ,hbg))
                   nil nil (list 'stop warn iw ih))
                  (egfx-browser--hl-button
                   (format "%d%% " (min 99 (max 1 (round (* 100.0 (or egfx-browser--progress 0.0))))))
                   `(:background ,tbg :foreground ,warn :weight semibold
                                 :box (:line-width (0 . ,bv) :color ,tbg))
                   "Stop loading (S)"
                   #'egfx-browser-stop
                   `(:background ,hbg :foreground ,warn :weight semibold
                                 :box (:line-width (0 . ,bv) :color ,hbg)))))
                ((and egfx-browser--loading (eq egfx-browser-show-load-progress 'icon))
                 (egfx-browser--hl-button
                  " × "
                  `(:background ,tbg :foreground ,warn :weight bold
                                :box (:line-width (0 . ,bv) :color ,tbg))
                  "Stop loading (S)"
                  #'egfx-browser-stop
                  `(:background ,hbg :foreground ,warn :weight bold
                                :box (:line-width (0 . ,bv) :color ,hbg))
                  nil nil (list 'stop warn iw ih)))
                (t
                 (egfx-browser--hl-button
                  " ↻ " nav-face
                  "Reload (g / s-r) · Shift-click or C-u g: hard reload"
                  #'egfx-browser-reload nav-hover
                  (lambda () (egfx-browser-reload t))
                  nil (list 'reload fg iw ih)))))
         ;; State & security pills (inside recessed address bar only when active)
         (badge (cond
                 (egfx-browser--need-human
                  (let ((short-msg (truncate-string-to-width
                                    (if (and (stringp egfx-browser--act-msg)
                                             (not (string-empty-p egfx-browser--act-msg)))
                                        egfx-browser--act-msg
                                      "ACTION NEEDED")
                                    22 nil nil "…")))
                    (egfx-browser--hl-button
                     (format " ! %s " short-msg)
                     `(:background ,warn :foreground ,pbg :weight bold
                                   :box (:line-width (0 . ,bv) :color ,warn))
                     "Tab waiting on human action — click or press C-c C-c to mark resolved"
                     #'egfx-browser-tab-resolve-activity
                     `(:background ,warn :foreground ,fg :weight bold
                                   :box (:line-width (0 . ,bv) :color ,warn)))))
                 (egfx-browser--syscall-recording
                  (egfx-browser--hl-button
                   " REC "
                   `(:background ,err :foreground ,pbg :weight bold
                                 :box (:line-width (0 . ,bv) :color ,err))
                   "Recording quick action — click or press M a to save"
                   #'egfx-browser-syscall-record
                   `(:background ,err :foreground ,fg :weight bold
                                 :box (:line-width (0 . ,bv) :color ,err))))
                 ((egfx-browser--keep-alive-p)
                  (egfx-browser--hl-button
                   " KEEP-ALIVE "
                   `(:background ,acc :foreground ,pbg :weight bold
                                 :box (:line-width (0 . ,bv) :color ,acc))
                   "Running 24/7 in background — click or press M g to bring back"
                   #'egfx-browser-keep-alive-toggle
                   `(:background ,acc :foreground ,fg :weight bold
                                 :box (:line-width (0 . ,bv) :color ,acc))))
                 (egfx-browser--suspended
                  (egfx-browser--hl-button
                   " SUSP "
                   `(:background ,hbg :foreground ,fgm :weight bold
                                 :box (:line-width (0 . ,bv) :color ,hbg))
                   "Suspended tab — click or press g to wake"
                   #'egfx-browser-reload nav-hover))
                 (egfx-browser--pending-load
                  (egfx-browser--hl-button
                   " BG "
                   `(:background ,hbg :foreground ,fgm :weight bold
                                 :box (:line-width (0 . ,bv) :color ,hbg))
                   "Lazy background tab — click to load"
                   #'egfx-browser-reload nav-hover))
                 (egfx-browser--passthrough
                  (egfx-browser--hl-button
                   " PASS "
                   `(:background ,warn :foreground ,pbg :weight bold
                                 :box (:line-width (0 . ,bv) :color ,warn))
                   "Raw-key passthrough active — click or press ESC / C-z to exit"
                   #'egfx-browser-focus-emacs
                   `(:background ,warn :foreground ,fg :weight bold
                                 :box (:line-width (0 . ,bv) :color ,warn))))
                 (egfx-browser-caret-mode
                  (egfx-browser--hl-button
                   (if egfx-browser--caret-visual " VISUAL " " CARET ")
                   `(:background ,ok :foreground ,pbg :weight bold
                                 :box (:line-width (0 . ,bv) :color ,ok))
                   "Caret mode — click or press ESC / C-g to leave"
                   #'egfx-browser-caret-exit
                   `(:background ,ok :foreground ,fg :weight bold
                                 :box (:line-width (0 . ,bv) :color ,ok))))
                 ((and egfx-browser--web-focused
                       (or egfx-browser--input-active
                           (not egfx-browser-auto-focus)))
                  (egfx-browser--hl-button
                   " INPUT "
                   `(:background ,ok :foreground ,pbg :weight bold
                                 :box (:line-width (0 . ,bv) :color ,ok))
                   "Typing in web input — click or press ESC to return to Emacs"
                   #'egfx-browser-focus-emacs
                   `(:background ,ok :foreground ,fg :weight bold
                                 :box (:line-width (0 . ,bv) :color ,ok))))
                 (t nil)))
         (sec-state (egfx-browser--security-state))
         (sec-pill (cond
                    ((and egfx-browser--last-error (plist-get egfx-browser--last-error :tls))
                     (egfx-browser--hl-button
                      "!TLS" `(:background ,pbg :foreground ,err :weight bold
                                           :box (:line-width (0 . ,bv) :color ,pbg))
                      "TLS error — click for page info (I)" #'egfx-browser-page-info pill-hover))
                    ((and egfx-browser--last-error (plist-get egfx-browser--last-error :crash))
                     (egfx-browser--hl-button
                      "!CRASH" `(:background ,pbg :foreground ,err :weight bold
                                             :box (:line-width (0 . ,bv) :color ,pbg))
                      "Renderer terminated — click for page info (I)" #'egfx-browser-page-info pill-hover))
                    ((eq sec-state 'error)
                     (egfx-browser--hl-button
                      "!ERR" `(:background ,pbg :foreground ,err :weight bold
                                           :box (:line-width (0 . ,bv) :color ,pbg))
                      "Load error — click for page info (I)" #'egfx-browser-page-info pill-hover))
                    ((eq sec-state 'insecure)
                     (egfx-browser--hl-button
                      "!HTTP" `(:background ,pbg :foreground ,warn :weight bold
                                            :box (:line-width (0 . ,bv) :color ,pbg))
                      "Unencrypted HTTP — click for page info (I)" #'egfx-browser-page-info pill-hover))
                    ((eq sec-state 'secure)
                     (when (egfx-browser--svg-available-p)
                       (egfx-browser--hl-button
                        " " `(:background ,pbg :foreground ,fgm
                                          :box (:line-width (0 . ,bv) :color ,pbg))
                        "HTTPS connection — click for page info (I)"
                        #'egfx-browser-page-info pill-hover nil nil
                        (list 'lock fgm 18 18))))
                    (t nil)))
         (start-p (egfx-browser--start-page-url-p egfx-browser--url))
         (active-fav
          (when (and egfx-browser-show-favicons (display-graphic-p) (not start-p))
            (let* ((host (egfx-browser--short-host egfx-browser--url))
                   (fstr (egfx-browser--favicon-str host pal egfx-browser--private " ")))
              (unless (string-empty-p fstr)
                (propertize fstr
                            'face `(:background ,pbg
                                                :box (:line-width (0 . ,bv) :color ,pbg)))))))
         (tag-parts
          (delq nil
                (list active-fav
                      (when egfx-browser--private
                        (propertize "PRIV"
                                    'face `(:background ,pbg :foreground ,priv :weight bold
                                                        :box (:line-width (0 . ,bv) :color ,pbg))
                                    'help-echo "Private ephemeral tab (no history, cookies, or session saved)"))
                      (when (and (not egfx-browser--private)
                                 (stringp egfx-browser--profile-name)
                                 (not (string-empty-p egfx-browser--profile-name))
                                 (not (string= egfx-browser--profile-name "default"))
                                 (not (egfx-browser--client-remote-entry-for
                                       egfx-browser--profile-name)))
                        (propertize (egfx-browser--hl-escape
                                     (format "[%s]" egfx-browser--profile-name))
                                    'face `(:background ,pbg :foreground ,acc :weight semibold
                                                        :box (:line-width (0 . ,bv) :color ,pbg))
                                    'help-echo (format "Profile: %s (press A to manage profiles)"
                                                       egfx-browser--profile-name)))
                      (when (and egfx-browser--pinned
                                 (eq egfx-browser-pinned-tab-style 'icon-title))
                        (egfx-browser--hl-button
                         "PIN" `(:background ,pbg :foreground ,warn :weight bold
                                             :box (:line-width (0 . ,bv) :color ,pbg))
                         "Pinned tab — click or press x to unpin" #'egfx-browser-toggle-pin pill-hover))
                      (when (and egfx-browser-adblock-enabled
                                 (egfx-browser--adblock-site-allowed-p
                                  egfx-browser--url egfx-browser--profile-dir))
                        (egfx-browser--hl-button
                         "AD-OFF" `(:background ,pbg :foreground ,warn :weight bold
                                                :box (:line-width (0 . ,bv) :color ,pbg))
                         "Content blocker paused on this site — click or press A a to resume"
                         #'egfx-browser-adblock-toggle-site pill-hover))
                      (when egfx-browser--reader-active
                        (egfx-browser--hl-button
                         "READ" `(:background ,pbg :foreground ,acc :weight bold
                                              :box (:line-width (0 . ,bv) :color ,pbg))
                         "Reader Mode active — click or press R to exit"
                         #'egfx-browser-reader-mode pill-hover))
                      (when (egfx-browser--font-override-effective (current-buffer))
                        (let ((fsrc (egfx-browser--font-override-source (current-buffer))))
                          (egfx-browser--hl-button
                           "Aa" `(:background ,pbg :foreground ,acc :weight semibold
                                              :box (:line-width (0 . ,bv) :color ,pbg))
                           (format "Custom font active [%s] (%s + %s) — click or press a to toggle, G r to reset"
                                   (pcase fsrc ('site "site") ('tab "tab") (_ "global"))
                                   (or egfx-browser-font-latin "default")
                                   (or egfx-browser-font-cjk "default"))
                           #'egfx-browser-font-toggle pill-hover)))
                      sec-pill)))
         (tags-str (if tag-parts
                       (concat (mapconcat #'identity tag-parts pl-sp) pl-sp)
                     ""))
         ;; Optional right-side floating tab popover pill (`popover' style)
         (pop-part
          (if (eq style 'popover)
              (let ((pop-live (egfx-browser--popover-live-p))
                    (tip (format "Open tabs popover (v) · %d tab%s"
                                 tab-count (if (= tab-count 1) "" "s"))))
                (concat
                 tb-sp
                 (egfx-browser--hl-button
                  " ❐ "
                  `(:background ,(if pop-live hbg pbg)
                                :foreground ,(if pop-live acc fg)
                                :box (:line-width (0 . ,bv) :color ,(if pop-live hbg pbg)))
                  tip #'egfx-browser-tabs-popover nav-hover
                  nil nil (list 'tabs (if pop-live acc fg) sw ih))
                 (egfx-browser--hl-button
                  (format "%d ▾ " tab-count)
                  `(:background ,(if pop-live hbg pbg)
                                :foreground ,(if pop-live acc fg) :weight semibold
                                :box (:line-width (0 . ,bv) :color ,(if pop-live hbg pbg)))
                  tip #'egfx-browser-tabs-popover nav-hover)))
            ""))
         ;; Right action controls (crisp speaker, zoom, find, downloads, menu icons)
         (audio-part (cond
                      (egfx-browser--muted
                       (concat tb-sp (egfx-browser--hl-button
                                      " ×♪ "
                                      `(:background ,tbg :foreground ,fgd
                                                    :box (:line-width (0 . ,bv) :color ,tbg))
                                      "Muted — click or press m to unmute"
                                      #'egfx-browser-toggle-mute nav-hover
                                      nil nil (list 'volume-muted fgd iw ih))))
                      (egfx-browser--playing-audio
                       (concat tb-sp (egfx-browser--hl-button
                                      " ♪ "
                                      `(:background ,tbg :foreground ,ok :weight bold
                                                    :box (:line-width (0 . ,bv) :color ,tbg))
                                      "Playing audio — click or press m to mute"
                                      #'egfx-browser-toggle-mute nav-hover
                                      nil nil (list 'volume-on ok iw ih))))
                      (t "")))
         (zoom-part (if (and (numberp egfx-browser--zoom)
                             (> (abs (- egfx-browser--zoom 1.0)) 0.01))
                        (concat tb-sp (egfx-browser--hl-button
                                       (format " [%d%%] " (round (* 100.0 egfx-browser--zoom)))
                                       `(:background ,tbg :foreground ,fgm
                                                     :box (:line-width (0 . ,bv) :color ,tbg))
                                       "Click or press 0 to reset zoom to 100%"
                                       #'egfx-browser-zoom-reset nav-hover))
                      ""))
         (find-part (if (and (stringp egfx-browser--find-query)
                             (not (string-empty-p egfx-browser--find-query)))
                        (let ((case-tag (if egfx-browser--find-case-sensitive " Aa" ""))
                              (cnt-str (cond
                                        ((eq egfx-browser--find-found 'pending) " …")
                                        ((> (or egfx-browser--find-count 0) 0)
                                         (if (> (or egfx-browser--find-index 0) 0)
                                             (format " %d/%d"
                                                     egfx-browser--find-index
                                                     egfx-browser--find-count)
                                           (format " %d" egfx-browser--find-count)))
                                        ((eq egfx-browser--find-found nil) " 0/0")
                                        (t ""))))
                          (concat tb-sp (egfx-browser--hl-button
                                         (format " [/%s%s%s] "
                                                 (egfx-browser--truncate egfx-browser--find-query 18)
                                                 case-tag cnt-str)
                                         `(:background ,pbg
                                                       :foreground ,(if (eq egfx-browser--find-found nil) err acc)
                                                       :weight bold
                                                       :box (:line-width (0 . ,bv) :color ,pbg))
                                         "Click or press N for next match (C-g clears)"
                                         #'egfx-browser-find-next nav-hover)))
                      ""))
         (dl-sum (egfx-browser--downloads-active-summary))
         (dl-part (if (string-empty-p dl-sum)
                      ""
                    (concat tb-sp (egfx-browser--hl-button
                                   (concat " " (string-trim dl-sum) " ")
                                   `(:background ,tbg :foreground ,warn :weight bold
                                                 :box (:line-width (0 . ,bv) :color ,tbg))
                                   "Open downloads manager (D)"
                                   #'egfx-browser-downloads nav-hover))))
         (rem-entry (egfx-browser--client-remote-entry-for
                     egfx-browser--profile-name
                     (egfx-browser--active-session)))
         (rem-part
          (if (not rem-entry)
              ""
            (let* ((rhost (or (alist-get 'host rem-entry) "remote"))
                   (short-h (egfx-browser--truncate
                             (car (split-string rhost "@\\|\\.")) 12))
                   (lstate (or (alist-get 'link_state rem-entry) "connected"))
                   (tr (or (alist-get 'transport rem-entry) "ssh"))
                   (p2p-p (string-match-p "p2p" tr))
                   (rtt (alist-get 'rtt_ms rem-entry))
                   (egress (or (alist-get 'egress_mode rem-entry) "split"))
                   (reconn-p (member lstate '("reconnecting" "syncing" "connecting")))
                   (offline-p (equal lstate "offline"))
                   (label (cond
                           (offline-p
                            (format " %s:OFFLINE " short-h))
                           (reconn-p
                            (format " %s:SYNC " short-h))
                           (t
                            (format " %s:%s%s%s "
                                    short-h
                                    (if p2p-p "P2P" "SSH")
                                    (if (and (numberp rtt) (> rtt 0))
                                        (format " %dms" (max 1 (round rtt)))
                                      "")
                                    (if (equal egress "full") " FULL" "")))))
                   (bcol (cond ((or offline-p reconn-p) warn) (p2p-p ok) (t acc)))
                   (tip (if offline-p
                            (format "Remote %s (offline cached mode; auto-syncs when reachable)"
                                    rhost)
                          (format "Remote %s (%s, %s egress) - Click: open dev ports (M O) | M e: toggle egress"
                                  rhost tr egress))))
              (concat tb-sp
                      (egfx-browser--hl-button
                       label
                       `(:background ,pbg :foreground ,bcol :weight bold
                                     :box (:line-width (0 . ,bv) :color ,pbg))
                       tip #'egfx-browser-remote-ports nav-hover)))))
         (menu-btn (egfx-browser--hl-button
                    " ≡ " nav-face
                    "Command menu & shortcuts cheatsheet (? or C-c ;)"
                    #'egfx-browser-menu nav-hover
                    nil nil (list 'menu fg iw ih)))
         (gui-p (display-graphic-p))
         (char-w (if gui-p (max 1 (frame-char-width)) 1))
         (left-str (concat tb-sp (or sb-part "") back tb-sp fwd tb-sp rld
                           (if gui-p tb-gap tb-sp)))
         (right-str (concat rem-part pop-part audio-part zoom-part find-part dl-part tb-sp menu-btn))
         (right-block (concat right-str tb-sp))
         (left-px (egfx-browser--str-pixel-width left-str t))
         (right-px (egfx-browser--str-pixel-width right-block t))
         (win-avail-px (if gui-p
                           (- (window-pixel-width)
                              (window-scroll-bar-width)
                              (window-right-divider-width))
                         (max 24 (window-width))))
         (edge-px (if gui-p
                      (- win-avail-px
                         (* (or (car (window-margins)) 0) char-w)
                         (or (car (window-fringes)) 0))
                    win-avail-px))
         (win-cols (if gui-p
                       (max 24 (/ win-avail-px char-w))
                     win-avail-px))
         (left-visual-cols (if gui-p (ceiling left-px (float char-w)) left-px))
         (right-visual-cols (if gui-p (ceiling right-px (float char-w)) right-px))
         (bookmarked (and (not start-p)
                          (egfx-browser--bookmarked-buffer-p)))
         (bm-btn (if start-p
                     ""
                   (egfx-browser--hl-button
                    (if bookmarked " ★ " " ☆ ")
                    `(:background ,pbg :foreground ,(if bookmarked warn fgm)
                                  :box (:line-width (0 . ,bv) :color ,pbg))
                    (if bookmarked "Bookmarked — click or press b to remove (C-u b edits)"
                      "Bookmark this page (b)")
                    #'egfx-browser-bookmark-toggle
                    `(:background ,hbg :foreground ,(if bookmarked warn fg)
                                  :box (:line-width (0 . ,bv) :color ,hbg))
                    nil nil
                    (list (if bookmarked 'star-filled 'star-empty)
                          (if bookmarked warn fgm) sw ih))))
         (tab-close-btn
          (if (and (memq style '(compact fixed))
                   (not egfx-browser--pinned))
              (egfx-browser--hl-button
               "×"
               `(:background ,pbg :foreground ,fgd
                             :box (:line-width (0 . ,bv) :color ,pbg))
               "Close tab (q / s-w)"
               #'egfx-browser-close
               `(:background ,hbg :foreground ,err :weight bold
                             :box (:line-width (0 . ,bv) :color ,hbg))
               nil nil
               (list 'close fgd csz csz))
            ""))
         (make-addr-pill
          (lambda (budget expand-p &optional fixed-px)
            (let* ((has-title (and (stringp egfx-browser--title)
                                   (not (string-empty-p (string-trim egfx-browser--title)))))
                   (has-url (and (stringp egfx-browser--url)
                                 (not (string-empty-p egfx-browser--url))))
                   (url-allowed (not (eq style 'fixed)))
                   (title-raw (if has-title
                                  (string-trim egfx-browser--title)
                                (if (and has-url url-allowed)
                                    egfx-browser--url
                                  (egfx-browser--short-host egfx-browser--url))))
                   (badge-tail (if badge (concat badge pl-sp) ""))
                   (tight-tty (and (not gui-p) (<= budget 12)))
                   (lead-pad (if tight-tty "" (if (or gui-p (> budget 16)) pl-pad pl-sp)))
                   (close-tail (if (string-empty-p tab-close-btn)
                                   (if tight-tty "" pl-pad)
                                 (if gui-p
                                     (concat (egfx-browser--px-space 2 pbg bv)
                                             tab-close-btn
                                             (egfx-browser--px-space 5 pbg bv))
                                   tab-close-btn)))
                   (pill-tail (concat badge-tail bm-btn close-tail))
                   (fixed-cols (if gui-p
                                   (ceiling (+ (egfx-browser--str-pixel-width
                                                (concat lead-pad tags-str pill-tail) t)
                                               char-w)
                                            (float char-w))
                                 (+ (string-width lead-pad)
                                    (string-width (string-replace "%%" "%" tags-str))
                                    (if tight-tty 0 1)
                                    (string-width (string-replace "%%" "%" pill-tail)))))
                   (inner-budget (max (if tight-tty 1 3) (- budget fixed-cols)))
                   (show-url-tail (and url-allowed (not start-p) has-title has-url (>= inner-budget 36)))
                   (title-cap (if show-url-tail
                                  (min 38 (max 12 (/ (* inner-budget 42) 100)))
                                inner-budget))
                   (fixed-tab-tip
                    (when (not url-allowed)
                      (format "%s\n%s\nDrag to reorder tab · Press O / s-l to edit URL"
                              title-raw (or egfx-browser--url ""))))
                   (active-click-cmd (if url-allowed #'egfx-browser-edit-url #'ignore))
                   (mk-title-btn
                    (lambda (cap)
                      (egfx-browser--hl-button
                       (truncate-string-to-width title-raw (max 1 cap) nil nil "…")
                       `(:background ,pbg :foreground ,fg :weight bold
                                     :box (:line-width (0 . ,bv) :color ,pbg))
                       (if url-allowed
                           (if drag-cur
                               "Click or press O / s-l to edit URL · Drag to reorder tab"
                             "Click or press O / s-l to edit URL")
                         fixed-tab-tip)
                       active-click-cmd
                       (if url-allowed
                           `(:background ,pbg :foreground ,acc :weight bold
                                         :box (:line-width (0 . ,bv) :color ,pbg))
                         `(:background ,pbg :foreground ,fg :weight bold
                                       :box (:line-width (0 . ,bv) :color ,pbg)))
                       nil nil nil drag-cur)))
                   (title-str (truncate-string-to-width title-raw title-cap nil nil "…"))
                   (url-cap (max 12 (- inner-budget (string-width title-str) 4)))
                   (pill-title (funcall mk-title-btn title-cap))
                   (pill-url (cond
                              ((and (eq egfx-browser-hover-url-display 'header)
                                    (stringp egfx-browser--hover-url)
                                    (not (string-empty-p egfx-browser--hover-url)))
                               (concat (propertize " ↗ "
                                                   'face `(:background ,pbg :foreground ,acc
                                                                       :box (:line-width (0 . ,bv) :color ,pbg)))
                                       (propertize (egfx-browser--hl-escape
                                                    (truncate-string-to-width
                                                     egfx-browser--hover-url
                                                     (max 16 url-cap) nil nil "…"))
                                                   'face `(:background ,pbg :foreground ,acc
                                                                       :box (:line-width (0 . ,bv) :color ,pbg)))))
                              (show-url-tail
                               (concat (propertize " · "
                                                   'face `(:background ,pbg :foreground ,fgd
                                                                       :box (:line-width (0 . ,bv) :color ,pbg)))
                                       (egfx-browser--hl-button
                                        (truncate-string-to-width egfx-browser--url url-cap nil nil "…")
                                        `(:background ,pbg :foreground ,fgm
                                                      :box (:line-width (0 . ,bv) :color ,pbg))
                                        "Click or press O / s-l to edit URL"
                                        #'egfx-browser-edit-url
                                        `(:background ,pbg :foreground ,fg
                                                      :box (:line-width (0 . ,bv) :color ,pbg))
                                        nil nil nil drag-cur)))
                              (t "")))
                   (res
                    (if fixed-px
                        (if gui-p
                            (let* ((prefix (concat lead-pad tags-str))
                                   (prefix-px (egfx-browser--str-pixel-width prefix t))
                                   (tail-px (egfx-browser--str-pixel-width pill-tail t))
                                   (min-gap 4)
                                   (avail-body-px (max 0 (- fixed-px prefix-px tail-px min-gap)))
                                   (body-px (egfx-browser--str-pixel-width (concat pill-title pill-url) t)))
                              (when (and (> body-px avail-body-px) (not (string-empty-p pill-url)))
                                (setq pill-url ""
                                      title-cap (max 1 (/ avail-body-px char-w))
                                      pill-title (funcall mk-title-btn title-cap)
                                      body-px (egfx-browser--str-pixel-width pill-title t)))
                              (while (and (> body-px avail-body-px) (> title-cap 1))
                                (let ((step (max 1 (/ (- body-px avail-body-px) char-w))))
                                  (setq title-cap (max 1 (- title-cap step))
                                        pill-title (funcall mk-title-btn title-cap)
                                        body-px (egfx-browser--str-pixel-width pill-title t))))
                              (let* ((rem-px (max min-gap (- fixed-px prefix-px body-px tail-px)))
                                     (spacer (propertize
                                              (egfx-browser--hl-button
                                               " "
                                               `(:background ,pbg :box (:line-width (0 . ,bv) :color ,pbg))
                                               (if url-allowed
                                                   "Click or press O / s-l to edit URL"
                                                 fixed-tab-tip)
                                               active-click-cmd
                                               `(:background ,pbg :box (:line-width (0 . ,bv) :color ,pbg))
                                               nil nil nil drag-cur)
                                              'display `(space :width (,rem-px)))))
                                (concat prefix pill-title pill-url spacer pill-tail)))
                          (let* ((prefix (concat lead-pad tags-str))
                                 (prefix-w (string-width (string-replace "%%" "%" prefix)))
                                 (tail-w (string-width (string-replace "%%" "%" pill-tail)))
                                 (avail-w (max 1 (- fixed-px prefix-w tail-w 1)))
                                 (body-w (string-width (string-replace "%%" "%" (concat pill-title pill-url)))))
                            (when (> body-w avail-w)
                              (setq pill-url ""
                                    pill-title (funcall mk-title-btn avail-w)
                                    body-w (string-width (string-replace "%%" "%" pill-title))))
                            (let ((pad-cols (max 1 (- fixed-px prefix-w body-w tail-w))))
                              (concat prefix pill-title pill-url
                                      (propertize (make-string pad-cols ?\s)
                                                  'face `(:background ,pbg :box (:line-width (0 . ,bv) :color ,pbg)))
                                      pill-tail))))
                      (let* ((pill-head (concat lead-pad tags-str pill-title pill-url))
                             (after-flex-px (when (and expand-p gui-p)
                                              (egfx-browser--str-pixel-width
                                               (concat pill-tail tb-sp right-block) t)))
                             (pill-head-px (when (and expand-p gui-p)
                                             (egfx-browser--str-pixel-width pill-head t)))
                             (pill-flex
                              (if (and expand-p gui-p
                                       (< (+ left-px pill-head-px char-w)
                                          (- edge-px after-flex-px)))
                                  (propertize
                                   (egfx-browser--hl-button
                                    " "
                                    `(:background ,pbg :box (:line-width (0 . ,bv) :color ,pbg))
                                    (if url-allowed
                                        "Click or press O / s-l to edit URL"
                                      fixed-tab-tip)
                                    active-click-cmd
                                    `(:background ,pbg :box (:line-width (0 . ,bv) :color ,pbg))
                                    nil nil nil drag-cur)
                                   'display `(space :align-to (,(max 0 (- edge-px after-flex-px)))))
                                (if tight-tty "" pl-pad))))
                        (concat pill-head pill-flex pill-tail)))))
              (when drag-cur
                (add-text-properties 0 (length res)
                                     (list 'egfx-browser-tab-buffer cur-buf)
                                     res))
              res))))
    (if (memq style '(compact fixed))
        (let* ((strip-avail-px (when gui-p (max 40 (- edge-px left-px right-px))))
               (strip (egfx-browser--header-compact-strip
                       make-addr-pill win-cols left-visual-cols right-visual-cols pal strip-avail-px))
               (trail (if gui-p
                          (propertize " "
                                      'face `(:background ,tbg :box (:line-width (0 . ,bv) :color ,tbg))
                                      'display `(space :align-to (,(max 0 (- edge-px right-px)))))
                        "")))
          (concat left-str strip trail right-block))
      (let ((addr-budget (max 10 (- win-cols left-visual-cols right-visual-cols (if gui-p 1 0)))))
        (concat left-str (funcall make-addr-pill addr-budget t) (if gui-p tb-sp "") right-block))))))

(defun egfx-browser--refresh-chrome ()
  "Force browser chrome redraw (EGAF 120 FPS shell or TTY `header-line')."
  (when (derived-mode-p 'egfx-browser-mode)
    (when (fboundp 'egfx-browser--shell-sync)
      (egfx-browser--shell-sync))
    (force-mode-line-update t)))

(defun egfx-browser--refresh-all-chrome ()
  "Force browser chrome and tab UI redraw across all live buffers."
  (dolist (buf (egfx-browser--all-buffers))
    (when (buffer-live-p buf)
      (egfx-browser--apply-chrome-faces buf)))
  (when (and (fboundp 'egfx-browser--shell-sync)
             (or (egfx-browser--all-buffers t)
                 (bound-and-true-p egfx-browser--shell-app)))
    (egfx-browser--shell-sync))
  (egfx-browser--tabs-refresh-buffer)
  (force-mode-line-update t))

(defun egfx-browser--ensure-buffer ()
  "Signal `egfx-browser-error' unless current buffer uses `egfx-browser-mode'."
  (unless (derived-mode-p 'egfx-browser-mode)
    (signal 'egfx-browser-error '("Not in an egfx-browser buffer"))))

;; ---------------------------------------------------------------------------
;; Built-in Error / Crash Page & Suspended Notice Renderers
;; ---------------------------------------------------------------------------

(defun egfx-browser--html-escape (str)
  "Escape HTML special characters in STR."
  (let ((s (or str "")))
    (setq s (replace-regexp-in-string "&" "&amp;" s t t))
    (setq s (replace-regexp-in-string "<" "&lt;" s t t))
    (setq s (replace-regexp-in-string ">" "&gt;" s t t))
    (setq s (replace-regexp-in-string "\"" "&quot;" s t t))
    s))

(defun egfx-browser--safe-css-color (color fallback)
  "Return COLOR if it is a valid CSS hex color, otherwise FALLBACK."
  (if (and (stringp color)
           (string-match-p "\\`#[0-9a-fA-F]\\{3,8\\}\\'" color))
      color
    fallback))

(defun egfx-browser--build-error-html (url code message is-tls is-crash)
  "Build theme-adapted HTML for a navigation error or renderer crash page."
  (let* ((dark (eq (frame-parameter nil 'background-mode) 'dark))
         (bg (if (fboundp 'egfx-browser--theme-bg-hex)
                 (egfx-browser--theme-bg-hex)
               (egfx-browser--safe-css-color
                (face-background 'default nil t) (if dark "#16181d" "#f8fafc"))))
         (fg (egfx-browser--safe-css-color
              (face-foreground 'default nil t) (if dark "#e5e7eb" "#1e293b")))
         (muted (if dark "#9ca3af" "#64748b"))
         (card (if dark "rgba(255,255,255,0.04)" "rgba(15,23,42,0.04)"))
         (border (if dark "rgba(255,255,255,0.12)" "rgba(15,23,42,0.12)"))
         (accent (cond (is-tls "#ef4444") (is-crash "#f59e0b") (t "#3b82f6")))
         (heading (cond
                   (is-crash "Web page process terminated")
                   (is-tls "Connection is not secure (TLS error)")
                   (t "Unable to load page")))
         (esc-url (egfx-browser--html-escape url))
         (esc-msg (egfx-browser--html-escape (or message "Navigation failed")))
         (esc-code (if (and (integerp code) (/= code 0))
                       (format "Error code: %d" code)
                     "")))
    (concat
     "<!doctype html><html data-egfx-builtin='1'><head><meta charset='utf-8'>"
     "<meta name='color-scheme' content='" (if dark "dark" "light") "'>"
     "<title>" (egfx-browser--html-escape heading) "</title>"
     "<style id='__egfx_error_css'>"
     "html,body{margin:0;padding:0;background:" bg ";color:" fg ";"
     "font:16px/1.6 -apple-system,BlinkMacSystemFont,'PingFang SC','Noto Sans CJK SC',sans-serif;}"
     ".wrap{max-width:640px;margin:10vh auto;padding:28px 32px;"
     "background:" card ";border:1px solid " border ";border-radius:10px;}"
     "h1{margin:0 0 10px;font-size:20px;border-left:4px solid " accent ";padding-left:12px;}"
     ".url{word-break:break-all;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;"
     "font-size:13px;color:" muted ";margin:8px 0 16px;}"
     ".msg{margin:0 0 12px;}"
     ".code{font-size:13px;color:" muted ";margin:0 0 20px;}"
     ".actions{display:flex;gap:10px;flex-wrap:wrap;}"
     "button{padding:7px 14px;border-radius:6px;border:1px solid " border ";"
     "background:transparent;color:" fg ";font-size:14px;cursor:pointer;}"
     "button.primary{background:" accent ";border-color:" accent ";color:#fff;}"
     ".hint{margin-top:18px;font-size:13px;color:" muted ";}"
     "</style></head><body><div class='wrap'>"
     "<h1>" (egfx-browser--html-escape heading) "</h1>"
     "<div class='url'>" esc-url "</div>"
     "<p class='msg'>" esc-msg "</p>"
     (if (string-empty-p esc-code) "" (concat "<p class='code'>" esc-code "</p>"))
     "<div class='actions'>"
     "<button class='primary' onclick=\"window.__egfxBridge&&window.__egfxBridge.send('egfx:cmd:reload')\">Retry</button>"
     "<button onclick=\"window.__egfxBridge&&window.__egfxBridge.send('egfx:cmd:back')\">Go Back</button>"
     "<button onclick=\"window.__egfxBridge&&window.__egfxBridge.send('egfx:cmd:external')\">Open Externally</button>"
     "</div>"
     "<div class='hint'>Emacs shortcuts: <code>g</code> reload, <code>l</code> back, <code>&amp;</code> open externally.</div>"
     "</div></body></html>")))

(defun egfx-browser--render-suspended-notice ()
  "Render a lightweight placeholder inside a suspended browser buffer."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert "\n  Browser tab suspended (WebView process released to save memory).\n\n")
    (insert (format "  Title:  %s\n" (or egfx-browser--title "")))
    (insert (format "  URL:    %s\n\n" (or egfx-browser--url "")))
    (insert "  Press `g' to wake and reload, `&' to open externally, or `q' to close.\n")
    (goto-char (point-min))))

;; ---------------------------------------------------------------------------
;; Async Permission, Auth, Dialog & File Chooser Handlers
;; ---------------------------------------------------------------------------

(defun egfx-browser--invoke-js-callback (cb ok val)
  "Invoke JS evaluation callback CB with OK and VAL safely.
Adapts 0-arg and 1-arg callbacks gracefully instead of crashing the native
event dispatcher with `wrong-number-of-arguments', and isolates callback
errors so one caller cannot break unrelated browser events."
  (when (functionp cb)
    (condition-case err
        (let* ((arity (ignore-errors (func-arity cb)))
               (max-a (cdr-safe arity)))
          (cond
           ((eql max-a 0) (funcall cb))
           ((eql max-a 1) (funcall cb (if ok val nil)))
           (t (funcall cb ok val))))
      (error
       (egfx-browser--notify "egfx-browser: JS callback error: %s"
                             (error-message-string err))))))

(defun egfx-browser--flush-pending-callbacks (&optional reason include-all)
  "Clear pending async JS/source callbacks in the current browser buffer.
When REASON is a non-empty string, notifies pending JS callbacks with
`(nil REASON)' so callers never hang silently.  When INCLUDE-ALL is non-nil
(e.g. suspend, kill, or renderer crash), also clears cookie and export tables."
  (when (hash-table-p egfx-browser--js-callbacks)
    (let ((pending nil))
      (when (and (stringp reason) (not (string-empty-p reason)))
        (maphash (lambda (_id cb) (when (functionp cb) (push cb pending)))
                 egfx-browser--js-callbacks))
      (clrhash egfx-browser--js-callbacks)
      (dolist (cb (nreverse pending))
        (egfx-browser--invoke-js-callback cb nil reason))))
  (when (hash-table-p egfx-browser--source-callbacks)
    (clrhash egfx-browser--source-callbacks))
  (when include-all
    (when (hash-table-p egfx-browser--cookie-callbacks)
      (clrhash egfx-browser--cookie-callbacks))
    (when (hash-table-p egfx-browser--export-callbacks)
      (clrhash egfx-browser--export-callbacks))))

(defun egfx-browser--defer-interactive (buffer fn &optional on-abort)
  "Run interactive prompt FN for BUFFER on the top-level event loop.
Avoids entering recursive minibuffer prompts synchronously inside the
`egfx' pipe process filter, which would block other native events.
When ON-ABORT is non-nil, calls it if FN exits abnormally before responding."
  (run-at-time
   0 nil
   (lambda ()
     (when (buffer-live-p buffer)
       (with-current-buffer buffer
         (when (and (derived-mode-p 'egfx-browser-mode)
                    egfx-browser--canvas
                    (egfx-live-p egfx-browser--canvas))
           (let ((done nil))
             (unwind-protect
                 (progn
                   (funcall fn)
                   (setq done t))
               (when (and (not done) (functionp on-abort)
                          (buffer-live-p buffer))
                 (with-current-buffer buffer
                   (when (and egfx-browser--canvas
                              (egfx-live-p egfx-browser--canvas))
                     (ignore-errors (funcall on-abort)))))))))))))

(defun egfx-browser--handle-permission-request (ev)
  "Handle native `permission-requested' event EV in current browser buffer."
  (let* ((buf (current-buffer))
         (req-id (plist-get ev :id))
         (raw-orig (plist-get ev :origin))
         (origin (egfx-browser--origin-of
                  (if (and (stringp raw-orig) (not (string-empty-p raw-orig)))
                      raw-orig
                    egfx-browser--url)))
         (raw-kind (plist-get ev :kind))
         (kind (cond ((symbolp raw-kind) raw-kind)
                     ((stringp raw-kind) (intern raw-kind))
                     (t 'other)))
         (remembered (and (not egfx-browser--private)
                          (egfx-browser--store-permission-get origin kind))))
    (cond
     (remembered
      (egfx-browser--call egfx-browser--canvas 'permission-respond
                          req-id (eq remembered 'allow)))
     ((eq egfx-browser-permission-policy 'allow)
      (egfx-browser--call egfx-browser--canvas 'permission-respond req-id t))
     ((eq egfx-browser-permission-policy 'deny)
      (egfx-browser--call egfx-browser--canvas 'permission-respond req-id nil))
     ((and (fboundp 'egfx-browser--shell-active-p)
           (egfx-browser--shell-active-p)
           (fboundp 'egfx-browser--toast-egaf-show-permission))
      (let ((answered nil)
            (is-priv egfx-browser--private))
        (egfx-browser--toast-egaf-show-permission
         origin kind is-priv
         (lambda (action)
           (unless answered
             (setq answered t)
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (let ((allow-p (memq action '(allow always-allow))))
                   (unless is-priv
                     (cond
                      ((eq action 'always-allow)
                       (egfx-browser--store-permission-set origin kind 'allow))
                      ((eq action 'always-deny)
                       (egfx-browser--store-permission-set origin kind 'deny))))
                   (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
                     (egfx-browser--call egfx-browser--canvas 'permission-respond
                                         req-id (and allow-p t))))))))
         (get-buffer-window buf t))))
     (t
      (egfx-browser--defer-interactive
       buf
       (lambda ()
         (egfx-browser-focus-emacs)
         (let* ((choice
                 (condition-case nil
                     (read-char-choice
                      (format "Allow %s to access %s? [a]llow once, [A]lways allow, [d]eny once, [D]eny always: "
                              origin kind)
                      '(?a ?A ?d ?D))
                   (quit ?d)))
                (decision (pcase choice
                            (?a t)
                            (?A (unless egfx-browser--private
                                  (egfx-browser--store-permission-set origin kind 'allow))
                                t)
                            (?D (unless egfx-browser--private
                                  (egfx-browser--store-permission-set origin kind 'deny))
                                nil)
                            (_ nil))))
           (egfx-browser--call egfx-browser--canvas 'permission-respond
                               req-id (and decision t))))
       (lambda ()
         (egfx-browser--call egfx-browser--canvas 'permission-respond req-id nil)))))))

(defun egfx-browser--auth-candidate-hosts (host)
  "Return candidate `auth-source' hosts for HOST, most specific first.
Walks parent domains down to HOST's registrable domain (`url-domain'),
never crossing onto a public suffix."
  (let* ((h (downcase (or host "")))
         (domain (and (not (string-empty-p h))
                      (url-domain (url-generic-parse-url (concat "https://" h))))))
    (cond
     ((string-empty-p h) nil)
     ((not (and domain
                (or (equal h domain)
                    (string-suffix-p (concat "." domain) h))))
      (list h))
     (t
      (let ((cur h) (out nil))
        (push cur out)
        (while (not (equal cur domain))
          (setq cur (substring cur (1+ (string-search "." cur))))
          (push cur out))
        (nreverse out))))))

(defun egfx-browser--auth-registrable-domain (host)
  "Return the registrable domain of HOST, or lowercased HOST when it has none."
  (car (last (egfx-browser--auth-candidate-hosts host))))

(defun egfx-browser--auth-http-ports (raw-host)
  "Return the `auth-source' `:port' filter list for an HTTP auth challenge.
RAW-HOST is the raw challenge host/URI; falls back to `egfx-browser--url'.
Always restricts lookup to HTTP/HTTPS ports so non-web secrets (such as SSH
port 22 or database credentials) in `~/.authinfo' are never offered."
  (let* ((src (if (and (stringp raw-host) (string-match-p "\\`https?://" raw-host))
                  raw-host
                (or egfx-browser--url "")))
         (parsed (url-generic-parse-url src))
         (scheme (downcase (or (url-type parsed) "https")))
         (port (url-portspec parsed))
         (ports (if (string= scheme "http")
                    (list "http" "80")
                  (list "https" "443"))))
    (if (and port (> port 0))
        (cl-adjoin (number-to-string port) ports :test #'equal)
      ports)))

(defun egfx-browser--auth-saved-allowed-p (raw-host host is-proxy)
  "Return non-nil when saved `auth-source' entries may be offered for HTTP auth.
Requires a non-proxy challenge on a secure page (`https://' or loopback
`http://'), a secure challenge URI when RAW-HOST is a full URI, and a
challenge HOST that matches the page host or shares its registrable domain."
  (and (not is-proxy)
       (stringp host)
       (not (string-empty-p host))
       (egfx-browser--secure-url-p egfx-browser--url)
       (or (not (and (stringp raw-host) (string-match-p "\\`https?://" raw-host)))
           (egfx-browser--secure-url-p raw-host))
       (let ((page-host (url-host (url-generic-parse-url egfx-browser--url))))
         (and (stringp page-host)
              (not (string-empty-p page-host))
              (equal (egfx-browser--auth-registrable-domain host)
                     (egfx-browser--auth-registrable-domain page-host))))))

(defun egfx-browser--auth-saved-entries (raw-host host is-proxy)
  "Return deduplicated `auth-source' entries for an HTTP auth challenge.
Each entry is a plist (:host H :user U :port P :secret S).  Returns nil when
disallowed or on lookup error; propagates `quit'."
  (when (egfx-browser--auth-saved-allowed-p raw-host host is-proxy)
    (let ((ports (egfx-browser--auth-http-ports raw-host))
          (seen nil)
          (entries nil))
      (condition-case nil
          (progn
            (dolist (h (egfx-browser--auth-candidate-hosts host))
              (dolist (found (auth-source-search :host h :port ports :max 50
                                                 :require '(:secret)
                                                 :create nil))
                (let* ((user (or (plist-get found :user) ""))
                       (port (let ((p (plist-get found :port)))
                               (cond ((stringp p) p)
                                     ((integerp p) (number-to-string p))
                                     (t ""))))
                       (key (list h user port)))
                  (unless (member key seen)
                    (push key seen)
                    (push (list :host h :user user :port port
                                :secret (plist-get found :secret))
                          entries)))))
            (nreverse entries))
        (error nil)))))

(defun egfx-browser--auth-entry-label (entry)
  "Format saved `auth-source' ENTRY for user confirmation without secrets."
  (let ((user (or (plist-get entry :user) ""))
        (host (or (plist-get entry :host) ""))
        (port (or (plist-get entry :port) "")))
    (format "%s@%s%s" user host
            (if (string-empty-p port) "" (format ":%s" port)))))

(defun egfx-browser--auth-pick-saved (entries realm host)
  "Prompt the user to confirm or select one of ENTRIES for HTTP auth.
REALM and HOST are displayed for verification.  Returns (USER . SECRET) when
confirmed, or nil to fall through to manual credential entry."
  (let* ((manual-choice "Type credentials manually")
         (entry
          (if (null (cdr entries))
              (let* ((e (car entries))
                     (label (egfx-browser--auth-entry-label e))
                     (realm-part (if (string-empty-p realm) "" (format " (%s)" realm)))
                     (host-part (if (equal (downcase host) (downcase (plist-get e :host)))
                                    ""
                                  (format " for %s" host))))
                (and (y-or-n-p (format "Use saved credentials %s%s%s? "
                                       label realm-part host-part))
                     e))
            (let* ((labels (mapcar #'egfx-browser--auth-entry-label entries))
                   (table (lambda (string pred action)
                            (if (eq action 'metadata)
                                '(metadata (display-sort-function . identity)
                                           (cycle-sort-function . identity))
                              (complete-with-action action
                                                    (append labels (list manual-choice))
                                                    string pred))))
                   (prompt (format "HTTP credentials for %s%s: "
                                   host
                                   (if (string-empty-p realm) "" (format " (%s)" realm))))
                   (choice (completing-read prompt table nil t)))
              (unless (equal choice manual-choice)
                (cl-find choice entries
                         :key #'egfx-browser--auth-entry-label
                         :test #'equal))))))
    (when entry
      (let* ((s (plist-get entry :secret))
             (secret (condition-case nil
                         (if (functionp s) (funcall s) s)
                       (error nil))))
        (and (stringp secret)
             (cons (or (plist-get entry :user) "") secret))))))

(defun egfx-browser--handle-auth-request (ev)
  "Handle native `auth-requested' event EV in current browser buffer.
Saved `auth-source' credentials are offered only on secure same-site pages
with HTTP/HTTPS port filtering and require explicit user confirmation."
  (let* ((buf (current-buffer))
         (req-id (plist-get ev :id))
         (raw-host (or (plist-get ev :host) ""))
         (host (if (string-match-p "\\`https?://" raw-host)
                   (or (url-host (url-generic-parse-url raw-host)) raw-host)
                 raw-host))
         (realm (or (plist-get ev :realm) ""))
         (is-proxy (and (plist-get ev :proxy) t)))
    (egfx-browser--defer-interactive
     buf
     (lambda ()
       ;; Return OS focus first so any GPG/Keychain or minibuffer prompt is visible.
       (egfx-browser-focus-emacs)
       (let ((picked nil)
             (sent nil))
         (condition-case nil
             (let ((entries (egfx-browser--auth-saved-entries raw-host host is-proxy)))
               (when entries
                 (setq picked (condition-case nil
                                  (egfx-browser--auth-pick-saved entries realm host)
                                (error nil)))
                 ;; Re-check in case the tab navigated while waiting for confirmation.
                 (unless (egfx-browser--auth-saved-allowed-p raw-host host is-proxy)
                   (setq picked nil))))
           (quit
            (egfx-browser--call egfx-browser--canvas 'auth-respond req-id nil "" "")
            (setq sent t)))
         (when (and picked (not sent))
           (egfx-browser--call egfx-browser--canvas 'auth-respond
                               req-id t (car picked) (cdr picked))
           (setq sent t))
         (unless sent
           (let ((ok nil) (user "") (pass ""))
             (condition-case nil
                 (let* ((label (if (string-empty-p realm)
                                   host
                                 (format "%s (%s)" host realm)))
                        (u (read-string (format "%s username for %s: "
                                                (if is-proxy "Proxy" "HTTP") label)))
                        (p (read-passwd (format "%s password for %s@%s: "
                                                (if is-proxy "Proxy" "HTTP") u host))))
                   (setq user u pass p ok t))
               (quit
                (setq ok nil user "" pass "")))
             (egfx-browser--call egfx-browser--canvas 'auth-respond
                                 req-id ok user pass)))))
     (lambda ()
       (egfx-browser--call egfx-browser--canvas 'auth-respond req-id nil "" "")))))

(defun egfx-browser--handle-js-dialog (ev)
  "Handle native `js-dialog' event EV in current browser buffer."
  (let* ((buf (current-buffer))
         (req-id (plist-get ev :id))
         (raw-kind (plist-get ev :kind))
         (kind (cond ((symbolp raw-kind) raw-kind)
                     ((stringp raw-kind) (intern raw-kind))
                     (t 'alert)))
         (msg (or (plist-get ev :message) ""))
         (def (or (plist-get ev :default) "")))
    (cond
     ((functionp egfx-browser-dialog-handler)
      (let* ((ok nil)
             (text "")
             (res (condition-case err
                      (funcall egfx-browser-dialog-handler kind msg def)
                    (error
                     (message "egfx-browser-dialog-handler error: %S" err)
                     nil))))
        (if (consp res)
            (setq ok (and (car res) t)
                  text (if (stringp (cdr res)) (cdr res) ""))
          (setq ok (and res t)
                text (if (stringp res) res "")))
        (egfx-browser--call egfx-browser--canvas 'dialog-respond req-id ok text)))
     ((eq kind 'alert)
      (egfx-browser--notify "[Web alert] %s" msg)
      (egfx-browser--call egfx-browser--canvas 'dialog-respond req-id t ""))
     (t
      (egfx-browser--defer-interactive
       buf
       (lambda ()
         (egfx-browser-focus-emacs)
         (let ((ok nil) (text ""))
           (pcase kind
             ('confirm
              (setq ok (condition-case nil
                           (y-or-n-p (format "[Web confirm] %s " msg))
                         (quit nil))))
             ('prompt
              (condition-case nil
                  (setq text (read-string (format "[Web prompt] %s: " msg) def)
                        ok t)
                (quit (setq ok nil text "")))))
           (egfx-browser--call egfx-browser--canvas 'dialog-respond
                               req-id ok text)))
       (lambda ()
         (egfx-browser--call egfx-browser--canvas 'dialog-respond req-id nil "")))))))

(defun egfx-browser--active-online-remote-entry (&optional buffer)
  "Return online remote gateway alist for BUFFER (or current session), or nil."
  (let* ((buf (or buffer (current-buffer)))
         (prof (and (buffer-live-p buf)
                    (buffer-local-value 'egfx-browser--profile-name buf)))
         (sid (egfx-browser--active-session))
         (rem (egfx-browser--client-remote-entry-for prof sid)))
    (when (and rem
               (not (equal (alist-get 'link_state rem) "offline")))
      rem)))

(defun egfx-browser--effective-file-chooser-style (&optional profile-name session-id)
  "Resolve effective `'native' or `'emacs' file chooser style for mount."
  (cond
   ((eq egfx-browser-file-chooser-style 'emacs) 'emacs)
   ((eq egfx-browser-file-chooser-style 'native) 'native)
   (t
    (let ((prof (or profile-name egfx-browser--profile-name))
          (sid (or session-id (egfx-browser--active-session))))
      (if (or (and (stringp prof) (string-prefix-p "remote-" prof))
              (and (stringp sid) (string-prefix-p "remote:" sid))
              (egfx-browser--client-remote-entry-for prof sid))
          'emacs
        'native)))))

(defun egfx-browser--format-remote-size (bytes)
  "Format integer BYTES into a compact human-readable label."
  (let ((n (float (max 0 (or bytes 0)))))
    (cond
     ((>= n (* 1024.0 1024.0 1024.0)) (format "%.1f GB" (/ n 1073741824.0)))
     ((>= n (* 1024.0 1024.0)) (format "%.1f MB" (/ n 1048576.0)))
     ((>= n 1024.0) (format "%.1f KB" (/ n 1024.0)))
     (t (format "%d B" (round n))))))

(defun egfx-browser--read-remote-file (prompt &optional host initial-dir allow-dir)
  "Browse and pick a file (or directory if ALLOW-DIR) on remote HOST via P2P RPC."
  (egfx-browser-server-connect)
  (let ((cwd (or initial-dir ""))
        (chosen nil))
    (while (null chosen)
      (let* ((res (egfx-browser--client-rpc-sync
                   "remote.fs_list"
                   `(("host" . ,(or host ""))
                     ("path" . ,cwd))
                   8.0))
             (cur-dir (or (alist-get 'cwd res) "~/"))
             (parent-dir (or (alist-get 'parent res) cur-dir))
             (entries (append (alist-get 'entries res) nil))
             (table (make-hash-table :test #'equal))
             (ann-table (make-hash-table :test #'equal))
             (order nil))
        (cl-flet ((add-item (key meta ann)
                    (puthash key meta table)
                    (puthash key ann ann-table)
                    (push key order)))
          (when allow-dir
            (add-item "./" (cons 'select cur-dir)
                      (propertize " [SELECT THIS DIR]" 'face 'success)))
          (unless (equal cur-dir parent-dir)
            (add-item "../" (cons 'dir parent-dir)
                      (propertize " [UP]" 'face 'shadow)))
          (dolist (e entries)
            (let* ((nm (or (alist-get 'name e) ""))
                   (ep (or (alist-get 'path e) ""))
                   (is-d (eq (alist-get 'is_dir e) t))
                   (sz (or (alist-get 'size e) 0)))
              (when (and (not (string-empty-p nm)) (not (string-empty-p ep)))
                (if is-d
                    (add-item nm (cons 'dir ep)
                              (propertize " [DIR]" 'face 'font-lock-keyword-face))
                  (unless nil
                    (add-item nm (cons 'file ep)
                              (propertize
                               (format " [%s]" (egfx-browser--format-remote-size sz))
                               'face 'shadow))))))))
        (let* ((cands (nreverse order))
               (coll (lambda (string pred action)
                       (if (eq action 'metadata)
                           `(metadata
                             (display-sort-function . identity)
                             (cycle-sort-function . identity)
                             (annotation-function
                              . ,(lambda (c) (or (gethash c ann-table) ""))))
                         (complete-with-action action cands string pred))))
               (full-prompt (format "[%s:%s] %s" (or host "remote") cur-dir prompt))
               (pick (string-trim (completing-read full-prompt coll nil nil)))
               (hit (gethash pick table)))
          (cond
           ((string-empty-p pick)
            (setq chosen ""))
           ((and hit (eq (car hit) 'dir))
            (setq cwd (cdr hit)))
           ((and hit (memq (car hit) '(file select)))
            (setq chosen (cdr hit)))
           ((or (string-prefix-p "/" pick) (string-prefix-p "~/" pick))
            (if (and (not allow-dir) (string-suffix-p "/" pick))
                (setq cwd pick)
              (setq chosen pick)))
           (t
            (let ((joined (concat cur-dir pick)))
              (if (and (not allow-dir) (string-suffix-p "/" joined))
                  (setq cwd joined)
                (setq chosen joined))))))))
    (if (string-empty-p chosen) nil chosen)))

(defun egfx-browser--stage-remote-upload-file (host remote-path)
  "Pull REMOTE-PATH from HOST into local upload staging dir and return local path."
  (message "Staging remote file %s:%s for upload..." host remote-path)
  (let* ((res (egfx-browser--client-rpc-sync
               "remote.stage_upload"
               `(("host" . ,host)
                 ("remote_path" . ,remote-path))
               30.0))
         (lpath (alist-get 'local_path res)))
    (unless (and (stringp lpath) (file-exists-p lpath))
      (error "Failed to stage remote file %s:%s" host remote-path))
    lpath))

(defun egfx-browser--handle-file-chooser (ev)
  "Handle native `file-chooser' event EV in current browser buffer."
  (let ((buf (current-buffer))
        (req-id (plist-get ev :id))
        (multi (and (plist-get ev :multiple) t))
        (dirs (and (plist-get ev :directories) t)))
    (egfx-browser--defer-interactive
     buf
     (lambda ()
       (egfx-browser-focus-emacs)
       (let ((paths nil)
             (ok nil)
             (rem (and (not dirs) (egfx-browser--active-online-remote-entry buf))))
         (condition-case nil
             (if dirs
                 (let ((d (read-directory-name "Select directory for web upload: " nil nil t)))
                   (when (and (stringp d) (not (string-empty-p d)))
                     (setq paths (list (expand-file-name d))
                           ok t)))
               (let* ((rhost (and rem (alist-get 'host rem)))
                      (use-remote
                       (and rhost
                            (memq (read-char-choice
                                   (format "Upload file from [r] Remote %s or [l] Local disk? (RET=r): "
                                           rhost)
                                   '(?r ?l ?\r ?\n))
                                  '(?r ?\r ?\n)))))
                 (if use-remote
                     (let ((first-r (egfx-browser--read-remote-file
                                     (if multi "Select remote file (first): "
                                       "Select remote file for upload: ")
                                     rhost)))
                       (when (and (stringp first-r) (not (string-empty-p first-r)))
                         (push (egfx-browser--stage-remote-upload-file rhost first-r) paths)
                         (setq ok t)
                         (when multi
                           (let ((more t))
                             (while more
                               (let ((next-r (egfx-browser--read-remote-file
                                              "Select another remote file (empty to finish): "
                                              rhost)))
                                 (if (or (null next-r) (string-empty-p next-r))
                                     (setq more nil)
                                   (push (egfx-browser--stage-remote-upload-file rhost next-r)
                                         paths))))))))
                   (let ((first (read-file-name
                                 (if multi "Select file (first) for web upload: "
                                   "Select file for web upload: ")
                                 nil nil t)))
                     (when (and (stringp first) (not (string-empty-p first)))
                       (push (expand-file-name first) paths)
                       (setq ok t)
                       (when multi
                         (let ((more t))
                           (while more
                             (let ((next (read-file-name
                                          "Select another file (empty to finish): "
                                          nil "" nil)))
                               (if (or (null next) (string-empty-p (string-trim next)))
                                   (setq more nil)
                                 (push (expand-file-name next) paths)))))))))))
           (quit
            (setq ok nil paths nil)))
         (let ((ordered (nreverse paths)))
           (if (> (length ordered) 12)
               ;; Pack >12 paths into one newline-delimited string so we never hit
               ;; `egfx--native-surface-call''s 16-arg C ceiling.
               (egfx-browser--call egfx-browser--canvas 'file-chooser-respond
                                   req-id ok (mapconcat #'identity ordered "\n"))
             (apply #'egfx-browser--call egfx-browser--canvas
                    'file-chooser-respond req-id ok ordered)))))
     (lambda ()
       (egfx-browser--call egfx-browser--canvas 'file-chooser-respond req-id nil)))))

(declare-function egfx-browser--pw-on-page-loaded "egfx-browser-passwords"
                  (&optional buffer))
(declare-function egfx-browser--pw-refresh-match-count-async "egfx-browser-passwords"
                  (buf))

(defun egfx-browser--handle-web-message (msg)
  "Dispatch a JS `web-message' string MSG in the current browser buffer."
  (cond
   ((not (stringp msg)) nil)
   ((or (string-prefix-p "egfx:st:" msg)
        (string-prefix-p "egfx:click:" msg))
    (let* ((is-click (string-prefix-p "egfx:click:" msg))
           (raw-bits (substring msg (if is-click 11 8)))
           (bits (replace-regexp-in-string ":" "" raw-bits))
           (ed (and (>= (length bits) 1) (eq (aref bits 0) ?1)))
           (sel (and (>= (length bits) 2) (eq (aref bits 1) ?1)))
           (user-act (and (>= (length bits) 3) (eq (aref bits 2) ?1)))
           (widget (and (>= (length bits) 4) (eq (aref bits 3) ?1)))
           (allowed (or egfx-browser--web-focused user-act is-click)))
      (when is-click
        (when (and (bound-and-true-p egfx-browser--ctx-menu-open-p)
                   (fboundp 'egfx-browser--ctx-menu-egaf-close))
          (egfx-browser--ctx-menu-egaf-close))
        (egfx-browser--popup-dismiss-tooltip)
        (egfx-browser--clear-echo))
      (setq egfx-browser--selection-active sel
            egfx-browser--input-active (and ed allowed t)
            egfx-browser--widget-active (and (not ed) widget allowed t))
      (when egfx-browser-auto-focus
        (cond
         (egfx-browser--passthrough nil)
         (ed
          ;; Grant WebView OS focus only on user-initiated interaction so
          ;; background/page-load <input autofocus> never hijacks Emacs.
          (when (and (or user-act is-click)
                     (not egfx-browser--web-focused))
            (egfx-browser--enter-input-focus)))
         (widget
          ;; Keep WebView OS focus for active ARIA menus, dialogs, and sliders
          ;; without mislabeling them as text-editable `INPUT' mode.
          (when (and (or user-act is-click)
                     (not egfx-browser--web-focused))
            (egfx-browser--enter-widget-focus)))
         ((and (not ed) (not widget)
               (or egfx-browser--web-focused is-click))
          (egfx-browser--release-web-focus))))
      (egfx-browser--refresh-chrome)))
   ((string= msg "egfx:first-paint")
    (setq egfx-browser--first-paint-pending nil)
    (when (and egfx-browser--transition-cover
               (eq (plist-get egfx-browser--transition-cover :target)
                   (current-buffer)))
      (egfx-browser--transition-cover-schedule-release (current-buffer))))
   ((string= msg "egfx:hints:cancel")
    (egfx-browser--hints-cancel-local (current-buffer)))
   ((string-prefix-p "egfx:hover:" msg)
    (when (or (bound-and-true-p tooltip-help-message)
              (bound-and-true-p tooltip-timeout-id))
      (egfx-browser--popup-dismiss-tooltip))
    (let ((prev egfx-browser--hover-url)
          (u (substring msg 11)))
      (setq egfx-browser--hover-url (unless (string-empty-p u) u))
      (pcase egfx-browser-hover-url-display
        ('header
         (egfx-browser--refresh-chrome))
        ('echo
         (unless (or (active-minibuffer-window)
                     (and (boundp 'egfx-browser--hints-state)
                          egfx-browser--hints-state))
           (let ((message-log-max nil))
             (cond
              (egfx-browser--hover-url
               (message "%s" egfx-browser--hover-url))
              ((and (stringp prev) (equal (current-message) prev))
               (message nil)))))))))
   ((string-prefix-p "egfx:favicon:" msg)
    (let ((u (substring msg 13)))
      (when (and (stringp u) (not (string-empty-p u))
                 (stringp egfx-browser--url)
                 (string-match-p "\\`https?://" egfx-browser--url))
        (setq egfx-browser--favicon-url u)
        (egfx-browser--favicon-request
         (egfx-browser--short-host egfx-browser--url) u
         egfx-browser--private (current-buffer)))))
   ((string-prefix-p "egfx:favicon-data:" msg)
    (let* ((payload (substring msg 18))
           (sep (string-search "|" payload))
           (cur-host (and (stringp egfx-browser--url)
                          (string-match-p "\\`https?://" egfx-browser--url)
                          (downcase (egfx-browser--short-host egfx-browser--url)))))
      (when (and sep (> sep 0) (not egfx-browser--private) cur-host)
        (let ((claimed (downcase (string-trim (substring payload 0 sep)))))
          (when (string= claimed cur-host)
            (egfx-browser--favicon-store-data-uri
             claimed
             (substring payload (1+ sep))))))))
   ((string-prefix-p "egfx:pip:" msg)
    (egfx-browser--handle-pip-message (substring msg 9)))
   ((string= msg "egfx:need-darkreader")
    (egfx-browser--inject-darkreader-live (current-buffer)))
   ((string= msg "egfx:fullscreen:1")
    (egfx-browser--set-fullscreen t t))
   ((string= msg "egfx:fullscreen:0")
    (egfx-browser--set-fullscreen nil t))
   ((string= msg "egfx:nav-btn:back")
    (egfx-browser-back))
   ((string= msg "egfx:nav-btn:forward")
    (egfx-browser-forward))
   ((string-prefix-p "egfx:zoom:" msg)
    (let ((z (string-to-number (substring msg 10))))
      (when (and (numberp z) (> z 0.05))
        (egfx-browser--sync-external-zoom z))))
   ((string-prefix-p "egfx:open-bg:" msg)
    (let ((u (substring msg 13)))
      (when (not (string-empty-p u))
        (egfx-browser--open-with-options u :background t
                                         :private egfx-browser--private
                                         :profile-name egfx-browser--profile-name
                                         :parent-buffer (current-buffer)))))
   ((string-prefix-p "egfx:scroll:" msg)
    (setq egfx-browser--last-scroll-activity-time (float-time))
    (let* ((parts (split-string (substring msg 12) ":"))
           (sx (and (car parts) (string-to-number (car parts))))
           (sy (and (nth 1 parts) (string-to-number (nth 1 parts))))
           (rat (and (nth 2 parts) (string-to-number (nth 2 parts)))))
      (when (and (numberp sx) (numberp sy) (>= sx 0) (>= sy 0)
                 (not (and (< sy 16)
                           (> (or egfx-browser--scroll-y 0) 24)
                           (or egfx-browser--pending-checkpoint
                               (< (float-time) (or egfx-browser--ckpt-guard-until 0.0))))))
        (setq egfx-browser--scroll-x (round sx)
              egfx-browser--scroll-y (round sy))
        (when (and (numberp rat) (>= rat 0.0) (<= rat 1.0))
          (setq egfx-browser--scroll-ratio (float rat)))
        (egfx-browser--session-mark-dirty
         nil egfx-browser--scroll-checkpoint-debounce-sec))))
   ((string-prefix-p "egfx:ckpt:" msg)
    (let ((parsed (ignore-errors
                    (json-parse-string (substring msg 10)
                                       :object-type 'alist
                                       :null-object nil
                                       :false-object nil))))
      (when parsed
        (let* ((new-sy (alist-get 'sy parsed))
               (guard-scroll (and (numberp new-sy)
                                  (< new-sy 16)
                                  (> (or egfx-browser--scroll-y 0) 24)
                                  (or egfx-browser--pending-checkpoint
                                      (< (float-time) (or egfx-browser--ckpt-guard-until 0.0))))))
          (unless guard-scroll
            (when (numberp (alist-get 'sx parsed))
              (setq egfx-browser--scroll-x (round (alist-get 'sx parsed))))
            (when (numberp new-sy)
              (setq egfx-browser--scroll-y (round new-sy)))
            (when (numberp (alist-get 'ratio parsed))
              (setq egfx-browser--scroll-ratio (float (alist-get 'ratio parsed))))
            (when (alist-get 'anchor parsed)
              (setq egfx-browser--anchor-json
                    (decode-coding-string
                     (json-serialize (alist-get 'anchor parsed))
                     'utf-8)))))
        (when (numberp (alist-get 'mediaTime parsed))
          (setq egfx-browser--media-time (float (alist-get 'mediaTime parsed))))
        (when (and egfx-browser-restore-form-drafts
                   (not egfx-browser--private)
                   (alist-get 'drafts parsed))
          (setq egfx-browser--drafts-json
                (decode-coding-string
                 (json-serialize (alist-get 'drafts parsed))
                 'utf-8)))
        (egfx-browser--session-mark-dirty))))
   ((string= msg "egfx:auth-dirty")
    (egfx-browser--schedule-remote-cookie-push (current-buffer)))
   ((string-prefix-p "egfx:console:" msg)
    (egfx-browser--console-handle-message msg))
   ((string-prefix-p "egfx:source:" msg)
    (egfx-browser--source-handle-message msg))
   ((egfx-browser--start-handle-message msg))
   ((string= msg "egfx:cmd:reload")
    (when egfx-browser--error-page-active
      (egfx-browser-reload)))
   ((string= msg "egfx:cmd:back")
    (when egfx-browser--error-page-active
      (egfx-browser-back)))
   ((string= msg "egfx:cmd:external")
    (when egfx-browser--error-page-active
      (egfx-browser-open-external)))
   (t
    (run-hook-with-args 'egfx-browser-message-hook (current-buffer) msg))))

;; ---------------------------------------------------------------------------
;; Native event handling (<1ms OS pipe from WebView)
;; ---------------------------------------------------------------------------

(defun egfx-browser--synthetic-inline-url-p (url)
  "Return non-nil when URL is a synthetic inline-HTML document URI.
Edge WebView2 reports `data:text/html;charset=utf-8;base64,...' during
`NavigateToString' (`load-html') where WKWebView and WebKitGTK report
`about:blank'."
  (and (stringp url)
       (or (string= url "about:blank")
           (and (or egfx-browser--inline-html-active
                    egfx-browser--error-page-active
                    (and (fboundp 'egfx-browser--start-page-url-p)
                         (egfx-browser--start-page-url-p egfx-browser--url)))
                (let ((case-fold-search t))
                  (string-match-p "\\`data:text/html[;,]" url))))))

(defun egfx-browser--handle-native-event (buffer ev)
  "Handle custom native WebView event EV targeting BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (pcase (plist-get ev :type)
        ('nav-changed
         (let ((u (plist-get ev :url))
               (loading (and (plist-get ev :loading) t))
               (was-loading egfx-browser--loading)
               (prev-can-back egfx-browser--can-back)
               (prev-can-fwd egfx-browser--can-forward)
               (prev-buf-name (buffer-name))
               (url-changed nil)
               (in-doc-spa-p nil))
           (cond
            (egfx-browser--error-page-active
             (when (and (stringp u)
                        (not (string-empty-p u))
                        (not (egfx-browser--synthetic-inline-url-p u))
                        (not (equal u egfx-browser--error-url))
                        (not (equal u egfx-browser--url-before-error)))
               (setq url-changed t
                     egfx-browser--url u
                     egfx-browser--error-page-active nil
                     egfx-browser--inline-html-active nil
                     egfx-browser--last-error nil
                     egfx-browser--error-url nil
                     egfx-browser--url-before-error nil
                     egfx-browser--hover-url nil)
               (egfx-browser--record-navigation u egfx-browser--title)))
            ((and (stringp u) (not (string-empty-p u)))
             (unless (egfx-browser--synthetic-inline-url-p u)
               (let* ((prev-u egfx-browser--url)
                      (changed (not (equal u prev-u)))
                      (same-doc-spa
                       (and changed
                            (not loading)
                            (not was-loading)
                            (stringp prev-u)
                            (not (string-empty-p prev-u))
                            (not (string= prev-u "about:blank"))
                            (not (and (fboundp 'egfx-browser--start-page-url-p)
                                      (egfx-browser--start-page-url-p prev-u)))
                            (equal (egfx-browser--origin-of u)
                                   (egfx-browser--origin-of prev-u))))
                      (base-changed
                       (and changed
                            (not same-doc-spa)
                            (not (equal (car (split-string (or u "") "#"))
                                        (car (split-string (or prev-u "") "#")))))))
                 (setq url-changed changed
                       in-doc-spa-p same-doc-spa
                       egfx-browser--url u
                       egfx-browser--inline-html-active nil
                       egfx-browser--last-error nil
                       egfx-browser--error-url nil)
                 (cond
                  ((and (consp egfx-browser--logical-mount)
                        (stringp (car egfx-browser--logical-mount))
                        (not (string-empty-p (car egfx-browser--logical-mount)))
                        (string-prefix-p (car egfx-browser--logical-mount) u))
                   (let* ((tpfx (car egfx-browser--logical-mount))
                          (mpfx (cdr egfx-browser--logical-mount))
                          (rel-raw (car (split-string (substring u (length tpfx)) "[?#]")))
                          (rel (url-unhex-string rel-raw)))
                     (setq egfx-browser--logical-transport-url u
                           egfx-browser--logical-url (concat mpfx rel))))
                  ((and egfx-browser--logical-url
                        (not (equal u egfx-browser--logical-transport-url))
                        (not (egfx-browser--parse-mesh-uri u)))
                   (setq egfx-browser--logical-url nil
                         egfx-browser--logical-transport-url nil
                         egfx-browser--logical-mount nil)))
                 (unless same-doc-spa
                   (setq egfx-browser--hover-url nil))
                 (when base-changed
                   (egfx-browser--flush-pending-callbacks "Navigation interrupted")
                   (setq egfx-browser--clip-engine-ready nil
                         egfx-browser--io-bus-ready nil)
                   (when egfx-browser--reader-active
                     (setq egfx-browser--reader-active nil)
                     (when egfx-browser--canvas
                       (egfx-browser-eval-js
                        "(function(){var r=document.getElementById('__egfx_reader_root');if(r&&r.parentNode)r.parentNode.removeChild(r);document.documentElement.removeAttribute('data-egfx-reader');document.documentElement.style.overflow='';})();")))
                   (setq egfx-browser--input-active nil
                         egfx-browser--widget-active nil
                         egfx-browser--selection-active nil
                         egfx-browser--favicon-url nil)
                   (egfx-browser--hints-clear-overlay (current-buffer))
                   (let* ((pol (egfx-browser--apply-site-policy (current-buffer) u t))
                          (auto-pass (plist-get pol :passthrough)))
                     (if auto-pass
                         (progn
                           (setq egfx-browser--passthrough t)
                           (when (and (not noninteractive)
                                      (not (active-minibuffer-window))
                                      (eq (selected-window)
                                          (get-buffer-window (current-buffer))))
                             (ignore-errors (egfx-browser-focus-web))))
                       (setq egfx-browser--passthrough nil)
                       (when (and egfx-browser-auto-focus egfx-browser--web-focused)
                         (egfx-browser--release-web-focus)))))
                 (if (and same-doc-spa
                          (< (- (float-time) egfx-browser--last-scroll-activity-time) 1.2))
                     ;; Scroll-spy `history.replaceState' (e.g. Discourse post
                     ;; URL updates while scrolling): update top entry in-place
                     ;; without synchronous SQLite history commits mid-scroll.
                     (progn
                       (setq egfx-browser--last-recorded-url u)
                       (when egfx-browser--tab-history
                         (plist-put (car egfx-browser--tab-history) :url u)))
                   (egfx-browser--record-navigation u egfx-browser--title))))))
           (when (and loading (not was-loading))
             (when (boundp 'egfx-browser--pw-form-info)
               (setq egfx-browser--pw-form-info nil))
             (setq egfx-browser--clip-engine-ready nil
                   egfx-browser--io-bus-ready nil))
           (when (and (not loading)
                      (null (plist-get ev :can-back))
                      (<= (length egfx-browser--tab-history) 2)
                      (null egfx-browser--virtual-fwd-history)
                      (not egfx-browser--virtual-nav-in-progress)
                      (= (or egfx-browser--native-nav-depth 0) 1))
             ;; Initial HTTP 301/302 redirect replaced root entry without adding native back step
             (setq egfx-browser--native-nav-depth 0))
           (when (not loading)
             (setq egfx-browser--virtual-nav-in-progress nil)
             (if (and egfx-browser--transition-cover
                      (eq (plist-get egfx-browser--transition-cover :target) buffer))
                 (egfx-browser--transition-cover-on-nav-loaded buffer)
               (setq egfx-browser--first-paint-pending nil))
             (egfx-browser--spare-schedule-warm))
           (setq egfx-browser--loading (and loading (not egfx-browser--error-page-active))
                 egfx-browser--progress (float (or (plist-get ev :progress) 0.0))
                 egfx-browser--can-back (if egfx-browser--in-virtual-history
                                            (> (length egfx-browser--tab-history) 1)
                                          (or (and (plist-get ev :can-back) t)
                                              (> (length egfx-browser--tab-history) 1)))
                 egfx-browser--can-forward (if egfx-browser--in-virtual-history
                                               (consp egfx-browser--virtual-fwd-history)
                                             (or (and (plist-get ev :can-forward) t)
                                                 (consp egfx-browser--virtual-fwd-history))))
           (when (and (not loading) egfx-browser--canvas
                      (not egfx-browser--error-page-active)
                      (not in-doc-spa-p)
                      (or was-loading url-changed))
             (egfx-browser--enhance-sync-buffer (current-buffer) t)
             (when (fboundp 'egfx-browser--pw-on-page-loaded)
               (egfx-browser--pw-on-page-loaded (current-buffer)))
             (let ((hydrating
                    (egfx-browser--import-maybe-hydrate-origin
                     (current-buffer) egfx-browser--url)))
               (egfx-browser-eval-js
                (format "window.__egfxBridge&&window.__egfxBridge.setHoverBubble(%s);"
                        (if (eq egfx-browser-hover-url-display 'overlay) "true" "false")))
               (when (and (stringp egfx-browser--url)
                          (string-match-p "\\`https?://" egfx-browser--url))
                 (egfx-browser--favicon-request
                  (egfx-browser--short-host egfx-browser--url)
                  egfx-browser--favicon-url
                  egfx-browser--private
                  (current-buffer)))
               (unless hydrating
                 (egfx-browser--schedule-remote-cookie-push (current-buffer)))))
           (when (and (not loading) egfx-browser--canvas
                      (not egfx-browser--error-page-active)
                      in-doc-spa-p
                      url-changed
                      (fboundp 'egfx-browser--pw-refresh-match-count-async))
             (egfx-browser--pw-refresh-match-count-async (current-buffer)))
           (when (and (not loading) egfx-browser--canvas
                      (not egfx-browser--error-page-active)
                      (if in-doc-spa-p
                          (and url-changed
                               (>= (- (float-time) egfx-browser--last-scroll-activity-time) 1.2))
                        (or was-loading url-changed)))
             (egfx-browser--schedule-memory-auto-ingest (current-buffer)))
           (when (and (not loading) egfx-browser--canvas
                      (not egfx-browser--error-page-active)
                      (stringp u)
                      (not (string-empty-p u))
                      (not (string= u "about:blank"))
                      (or egfx-browser--pending-checkpoint
                          egfx-browser--pending-scroll))
             (let ((ckpt egfx-browser--pending-checkpoint)
                   (ps egfx-browser--pending-scroll))
               (setq egfx-browser--pending-checkpoint nil
                     egfx-browser--pending-scroll nil
                     egfx-browser--ckpt-guard-until (+ (float-time) 1.8))
               (if (and (stringp ckpt) (not (string-empty-p ckpt)))
                   (let ((safe-ckpt (if (multibyte-string-p ckpt)
                                        ckpt
                                      (decode-coding-string ckpt 'utf-8))))
                     (egfx-browser-eval-js
                      (format "window.__egfxBridge&&window.__egfxBridge.restoreCheckpoint(%s);"
                              (decode-coding-string (json-serialize safe-ckpt) 'utf-8))))
                 (when ps
                   (let ((sx (car ps)) (sy (cdr ps)))
                     (when (or (> sx 0) (> sy 0))
                       (egfx-browser-eval-js (format "window.scrollTo(%d, %d);" sx sy))))))))
           (when (or url-changed (and (not loading) was-loading))
             (egfx-browser--session-mark-dirty
              nil (when in-doc-spa-p egfx-browser--scroll-checkpoint-debounce-sec))
             (when (and (not loading)
                        (not in-doc-spa-p)
                        (not egfx-browser--private)
                        (fboundp 'egfx-browser--shell-schedule-thumb))
               (egfx-browser--shell-schedule-thumb (current-buffer) 0.75)))
           (when (and url-changed (not in-doc-spa-p))
             (egfx-browser--butler-reconcile-auto-stacks (current-buffer)))
           (egfx-browser--update-buffer-name)
           (when (or (not in-doc-spa-p)
                     header-line-format
                     (not (eq prev-can-back egfx-browser--can-back))
                     (not (eq prev-can-fwd egfx-browser--can-forward))
                     (not (equal prev-buf-name (buffer-name))))
             (egfx-browser--refresh-chrome)
             (egfx-browser--tabs-schedule-refresh))))
        ('title-changed
         (let ((ttl (or (plist-get ev :title) "")))
           (setq egfx-browser--title ttl)
           (when (and (not egfx-browser--error-page-active)
                      (egfx-browser--store-trackable-url-p egfx-browser--url))
             (unless egfx-browser--private
               (ignore-errors (egfx-browser--store-history-update-title egfx-browser--url ttl)))
             (when (and egfx-browser--tab-history
                        (equal (plist-get (car egfx-browser--tab-history) :url)
                               egfx-browser--url))
               (plist-put (car egfx-browser--tab-history) :title ttl)))
           (egfx-browser--update-buffer-name)
           (egfx-browser--session-mark-dirty)
           (egfx-browser--schedule-remote-cookie-push (current-buffer))
           (egfx-browser--refresh-chrome)
           (egfx-browser--tabs-schedule-refresh)))
        ('focus-changed
         (let ((focused (and (plist-get ev :focused) t))
               (was-focused egfx-browser--web-focused)
               (had-badge (or egfx-browser--input-active
                              egfx-browser--passthrough
                              (not egfx-browser-auto-focus))))
           (when focused
             (egfx-browser--popup-dismiss-tooltip))
           (setq egfx-browser--web-focused focused)
           (unless focused
             (setq egfx-browser--input-active nil
                   egfx-browser--widget-active nil)
             (when was-focused
               (setq egfx-browser--passthrough nil))
             (egfx-browser--schedule-remote-cookie-push (current-buffer)))
           ;; Avoid redundant chrome redraws on transient non-input page clicks.
           (when (or had-badge (not focused))
             (egfx-browser--refresh-chrome)
             (egfx-browser--tabs-schedule-refresh))))
        ('new-window
         (let ((u (plist-get ev :url)))
           (when (and (stringp u) (not (string-empty-p u)))
             (egfx-browser--open-with-options
              u :background egfx-browser-new-window-in-background
              :private egfx-browser--private
              :profile-name egfx-browser--profile-name
              :parent-buffer (current-buffer)))))
        ('js-result
         (let* ((id (plist-get ev :id))
                (ok (and (plist-get ev :ok) t))
                (val (or (plist-get ev :value) ""))
                (cb (and (hash-table-p egfx-browser--js-callbacks)
                         (gethash id egfx-browser--js-callbacks))))
           (when (hash-table-p egfx-browser--js-callbacks)
             (remhash id egfx-browser--js-callbacks))
           (when (functionp cb)
             (egfx-browser--invoke-js-callback cb ok val))))
        ('find-result
         (setq egfx-browser--find-found (and (plist-get ev :found) t)
               egfx-browser--find-count (or (plist-get ev :count) 0)
               egfx-browser--find-index (or (plist-get ev :index) 0))
         (egfx-browser--refresh-chrome))
        ('web-message
         (egfx-browser--handle-web-message (plist-get ev :message)))
        ('load-error
         (let* ((url (let ((u (plist-get ev :url)))
                       (if (and (stringp u) (not (string-empty-p u))
                                (not (egfx-browser--synthetic-inline-url-p u)))
                           u
                         (or egfx-browser--error-url egfx-browser--url ""))))
                (code (or (plist-get ev :code) -1))
                (msg (or (plist-get ev :message) "Navigation failed"))
                (tls (and (plist-get ev :tls) t))
                (crash (and (plist-get ev :crash) t)))
           (when crash
             (egfx-browser--flush-pending-callbacks "Renderer process crashed" t))
           (unless egfx-browser--error-page-active
             (setq egfx-browser--url-before-error egfx-browser--url))
           (setq egfx-browser--url url
                 egfx-browser--error-url url
                 egfx-browser--loading nil
                 egfx-browser--first-paint-pending nil
                 egfx-browser--last-error (list :url url :code code
                                                :message msg :tls tls :crash crash)
                 egfx-browser--error-page-active t
                 egfx-browser--inline-html-active t)
           (when (and egfx-browser--transition-cover
                      (eq (plist-get egfx-browser--transition-cover :target) buffer))
             (egfx-browser--transition-cover-clear t))
           (when egfx-browser--canvas
             (egfx-browser--call
              egfx-browser--canvas 'load-html
              (egfx-browser--build-error-html url code msg tls crash)
              nil))
           (egfx-browser--refresh-chrome)))
        ('download-updated
         (if-let* ((st (plist-get ev :state))
                   ((or (eq st 'started) (equal st "started")))
                   (dl-u (plist-get ev :url))
                   ((and (stringp dl-u) (string-prefix-p "http" dl-u)))
                   (rem (and (memq egfx-browser-remote-download-target '(remote ask))
                             (egfx-browser--active-online-remote-entry buffer)))
                   (nid (plist-get ev :id))
                   ((not (memql nid (buffer-local-value 'egfx-browser--redirected-dl-ids buffer)))))
             (let* ((rhost (alist-get 'host rem))
                    (fname (or (plist-get ev :filename) ""))
                    (go-remote
                     (or (eq egfx-browser-remote-download-target 'remote)
                         (y-or-n-p (format "Download %s directly onto remote %s:~/Downloads? "
                                           (if (string-empty-p fname) dl-u fname)
                                           rhost)))))
               (with-current-buffer buffer
                 (push nid egfx-browser--redirected-dl-ids))
               (if go-remote
                   (progn
                     (when egfx-browser--canvas
                       (egfx-browser--call egfx-browser--canvas 'download-cancel nid))
                     (egfx-browser-remote-download dl-u nil fname rhost))
                 (egfx-browser--downloads-record buffer ev)))
           (unless (memql (plist-get ev :id)
                          (and (buffer-live-p buffer)
                               (buffer-local-value 'egfx-browser--redirected-dl-ids buffer)))
             (egfx-browser--downloads-record buffer ev))))
        ('permission-requested
         (egfx-browser--handle-permission-request ev))
        ('auth-requested
         (egfx-browser--handle-auth-request ev))
        ('js-dialog
         (egfx-browser--handle-js-dialog ev))
        ('file-chooser
         (egfx-browser--handle-file-chooser ev))
        ('audio-changed
         (setq egfx-browser--playing-audio (and (plist-get ev :playing) t)
               egfx-browser--muted (and (plist-get ev :muted) t))
         (egfx-browser--refresh-chrome)
         (egfx-browser--tabs-schedule-refresh))
        ('export-result
         (egfx-browser--handle-export-result ev))
        ('cookies-result
         (let* ((id (plist-get ev :id))
                (ok (and (plist-get ev :ok) t))
                (count (or (plist-get ev :count) 0))
                (err (or (plist-get ev :error) ""))
                (cb (and (hash-table-p egfx-browser--cookie-callbacks)
                         (gethash id egfx-browser--cookie-callbacks))))
           (when (hash-table-p egfx-browser--cookie-callbacks)
             (remhash id egfx-browser--cookie-callbacks))
           (when (functionp cb)
             (funcall cb ok count err))))
        ('site-data-cleared
         (egfx-browser--handle-site-data-cleared ev))
        ('cookies-list
         (egfx-browser--handle-cookies-list ev))))))

;; ---------------------------------------------------------------------------
;; Keymap & Major Mode
;; ---------------------------------------------------------------------------

(declare-function egfx-browser-menu "egfx-browser-menu" ())
(declare-function egfx-browser-vimium-menu "egfx-browser-menu" ())
(declare-function egfx-browser-group-menu "egfx-browser-menu" ())
(declare-function egfx-browser-session-menu "egfx-browser-menu" ())
(declare-function egfx-browser-privacy-menu "egfx-browser-menu" ())
(declare-function egfx-browser-password-fill "egfx-browser-passwords" (&optional choose))
(declare-function egfx-browser--pw-install-buffer-hooks "egfx-browser-passwords" ())
(declare-function egfx-browser--sync-ensure-periodic-timer "egfx-browser-sync" ())
(declare-function egfx-browser-tools-menu "egfx-browser-menu" ())
(declare-function egfx-browser--on-first-tab-opened "egfx-browser-tabs" (buf))
(declare-function egfx-browser--session-toast-close "egfx-browser-popup" ())

(defcustom egfx-browser-keymap-style 'default
  "Keyboard binding preset active in `egfx-browser-mode' buffers.
- `default': Emacs-first bindings (`l'/`r' back/forward, `g' reload, `d' dark
  mode, `q' close tab, `u' undo close, default).
- `vimium': Vimium-compatible bindings (`h'/`j'/`k'/`l' scroll, `d'/`u'
  half-page scroll, `gg'/`G' top/bottom, `H'/`L' back/forward, `J'/`K' and
  `gT'/`gt' tabs, `x'/`X' close/undo, `r' reload, `o'/`O' Omnibar, `b'
  bookmarks, `T' switch tab, `f'/`F' hints, `i' passthrough, `gi' focus input,
  `gu'/`gU' URL up/root, `ge' edit URL, `yt' duplicate, `yy' copy URL, `^'
  previous tab, `<<'/`>>' reorder tab).  Press `?' anytime for a matching
  cheatsheet."
  :type '(choice (const :tag "Emacs-first default bindings" default)
                 (const :tag "Vimium-compatible bindings" vimium))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'egfx-browser--sync-keymap-style)
           (egfx-browser--sync-keymap-style)))
  :group 'egfx-browser)

(defcustom egfx-browser-keybindings nil
  "User keybinding overrides applied on top of `egfx-browser-keymap-style'.
Each element has the form `(KEY . COMMAND)', where KEY is a `kbd' string
\(e.g. \"h\", \"DEL\", \"<\", \"g x\") and COMMAND is an interactive command
function/symbol, or nil to unbind KEY from the active preset so parent/global
bindings apply.

Direct `keymap-set' / `define-key' / `use-package :bind' changes on
`egfx-browser-mode-map' also take precedence over every preset and survive
live `egfx-browser-keymap-style' switches.  Bare `<escape>' (`ESC') is
reserved for native focus release and cannot be bound here."
  :type '(alist :key-type (string :tag "Key (kbd syntax)")
                :value-type (choice (const :tag "Unbind from preset" nil)
                                    (function :tag "Command")))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'egfx-browser--sync-keymap-style)
           (egfx-browser--sync-keymap-style)))
  :group 'egfx-browser)

(defvar egfx-browser-default-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    ;; Interactive Command Cheatsheet (`?' mirrors every key below 1:1; `C-c ;' or `≡' anytime)
    (define-key map (kbd "?") #'egfx-browser-menu)
    (define-key map (kbd "C-c ;") #'egfx-browser-menu)
    (define-key map (kbd "C-c C-c") #'egfx-browser-tab-resolve-activity)
    ;; Passthrough toggle (send raw single-letter keys to rich web apps like GitHub/Figma)
    (define-key map (kbd "C-z") #'egfx-browser-toggle-passthrough)
    ;; Navigation
    (define-key map (kbd "o") #'egfx-browser-goto)
    (define-key map (kbd "O") #'egfx-browser-edit-url)
    (define-key map (kbd "l") #'egfx-browser-back)
    (define-key map (kbd "r") #'egfx-browser-forward)
    (define-key map (kbd "L") #'egfx-browser-tab-history)
    (define-key map (kbd "M-<left>") #'egfx-browser-back)
    (define-key map (kbd "M-<right>") #'egfx-browser-forward)
    (define-key map (kbd "<mouse-8>") #'egfx-browser-back)
    (define-key map (kbd "<mouse-9>") #'egfx-browser-forward)
    (define-key map (kbd "<XF86Back>") #'egfx-browser-back)
    (define-key map (kbd "<XF86Forward>") #'egfx-browser-forward)
    (when (eq system-type 'windows-nt)
      (define-key map (kbd "<mouse-4>") #'egfx-browser-back)
      (define-key map (kbd "<mouse-5>") #'egfx-browser-forward))
    (define-key map (kbd "g") #'egfx-browser-reload)
    (define-key map (kbd "<f5>") #'egfx-browser-reload)
    (define-key map (kbd "C-<f5>") (lambda () (interactive) (egfx-browser-reload t)))
    (define-key map (kbd "S-<f5>") (lambda () (interactive) (egfx-browser-reload t)))
    (define-key map (kbd "<f6>") #'egfx-browser-inline-edit-url)
    (define-key map (kbd "<f11>") #'egfx-browser-toggle-fullscreen)
    (define-key map (kbd "S") #'egfx-browser-stop)
    (define-key map (kbd "[ [") #'egfx-browser-prev-page)
    (define-key map (kbd "] ]") #'egfx-browser-next-page)
    ;; Tabs & Lifecycle
    (define-key map (kbd "t") #'egfx-browser-open)
    (define-key map (kbd "T") #'egfx-browser-open-background)
    (define-key map (kbd "E") #'egfx-browser-open-private)
    (define-key map (kbd "[ t") #'egfx-browser-tab-previous)
    (define-key map (kbd "] t") #'egfx-browser-tab-next)
    (define-key map (kbd "[ T") #'egfx-browser-tab-move-left)
    (define-key map (kbd "] T") #'egfx-browser-tab-move-right)
    (define-key map (kbd "M-S-<left>") #'egfx-browser-tab-move-left)
    (define-key map (kbd "M-S-<right>") #'egfx-browser-tab-move-right)
    (define-key map (kbd "C-<tab>") #'egfx-browser-tab-next)
    (define-key map (kbd "C-S-<tab>") #'egfx-browser-tab-previous)
    (define-key map (kbd "C-<iso-lefttab>") #'egfx-browser-tab-previous)
    (define-key map (kbd "v") #'egfx-browser-tabs)
    (define-key map (kbd "V") #'egfx-browser-switch-tab)
    (define-key map (kbd "s") #'egfx-browser-group-menu)
    (define-key map (kbd "u") #'egfx-browser-undo-close)
    (define-key map (kbd "c") #'egfx-browser-duplicate)
    (define-key map (kbd "C") #'egfx-browser-caret-mode)
    (define-key map (kbd "x") #'egfx-browser-toggle-pin)
    (define-key map (kbd "z") #'egfx-browser-suspend)
    (define-key map (kbd "q") #'egfx-browser-close)
    (define-key map (kbd "Q") #'egfx-browser-close-all)
    ;; Library
    (define-key map (kbd "b") #'egfx-browser-bookmark-toggle)
    (define-key map (kbd "B") #'egfx-browser-bookmarks)
    (define-key map (kbd "H") #'egfx-browser-history)
    (define-key map (kbd "D") #'egfx-browser-downloads)
    ;; Semantic Direct Prefix Groups (also mirrored in `?')
    (define-key map (kbd "M") #'egfx-browser-session-menu)
    (define-key map (kbd "A") #'egfx-browser-privacy-menu)
    (define-key map (kbd "G") #'egfx-browser-tools-menu)
    (define-key map (kbd "I") #'egfx-browser-page-info)
    (define-key map (kbd ",") #'egfx-browser-settings)
    ;; Scrolling (standard Emacs + Vim keys; `h' inherits `special-mode' help)
    (define-key map (kbd "n") #'egfx-browser-scroll-down)
    (define-key map (kbd "p") #'egfx-browser-scroll-up)
    (define-key map (kbd "j") #'egfx-browser-scroll-down)
    (define-key map (kbd "k") #'egfx-browser-scroll-up)
    (define-key map (kbd "C-n") #'egfx-browser-scroll-down)
    (define-key map (kbd "C-p") #'egfx-browser-scroll-up)
    (define-key map (kbd "<down>") #'egfx-browser-scroll-down)
    (define-key map (kbd "<up>") #'egfx-browser-scroll-up)
    (define-key map (kbd "C-b") #'egfx-browser-scroll-left)
    (define-key map (kbd "<left>") #'egfx-browser-scroll-left)
    (define-key map (kbd "C-f") #'egfx-browser-scroll-right)
    (define-key map (kbd "<right>") #'egfx-browser-scroll-right)
    (define-key map (kbd "SPC") #'egfx-browser-scroll-page-down)
    (define-key map (kbd "C-v") #'egfx-browser-scroll-page-down)
    (define-key map (kbd "<next>") #'egfx-browser-scroll-page-down)
    (define-key map (kbd "DEL") #'egfx-browser-scroll-page-up)
    (define-key map (kbd "S-SPC") #'egfx-browser-scroll-page-up)
    (define-key map (kbd "M-v") #'egfx-browser-scroll-page-up)
    (define-key map (kbd "<prior>") #'egfx-browser-scroll-page-up)
    (define-key map (kbd "<") #'egfx-browser-scroll-top)
    (define-key map (kbd "M-<") #'egfx-browser-scroll-top)
    (define-key map (kbd ">") #'egfx-browser-scroll-bottom)
    (define-key map (kbd "M->") #'egfx-browser-scroll-bottom)
    ;; Keyboard Link Hints, Input Focus & Unified `y' Copy/Clip Prefix
    (define-key map (kbd "f") #'egfx-browser-hint-follow)
    (define-key map (kbd "F") #'egfx-browser-hint-follow-background)
    (define-key map (kbd "i") #'egfx-browser-focus-input)
    (define-key map (kbd "M-i") #'egfx-browser-focus-input)
    (define-key map (kbd "y y") #'egfx-browser-copy-url)
    (define-key map (kbd "y f") #'egfx-browser-hint-yank)
    (define-key map (kbd "y c") #'egfx-browser-hint-copy-code)
    (define-key map (kbd "y T") #'egfx-browser-hint-copy-table)
    (define-key map (kbd "y p") #'egfx-browser-hint-copy-element)
    (define-key map (kbd "y s") #'egfx-browser-copy-selection)
    (define-key map (kbd "y a") #'egfx-browser-selection-act)
    (define-key map (kbd "y l") #'egfx-browser-org-store-link)
    (define-key map (kbd "y O") #'egfx-browser-copy-org-link)
    (define-key map (kbd "y M") #'egfx-browser-copy-markdown-link)
    (define-key map (kbd "y o") #'egfx-browser-clip-org)
    (define-key map (kbd "y m") #'egfx-browser-clip-markdown)
    ;; Zoom
    (define-key map (kbd "+") #'egfx-browser-zoom-in)
    (define-key map (kbd "=") #'egfx-browser-zoom-in)
    (define-key map (kbd "-") #'egfx-browser-zoom-out)
    (define-key map (kbd "0") #'egfx-browser-zoom-reset)
    ;; In-page find
    (define-key map (kbd "/") #'egfx-browser-find)
    (define-key map (kbd "C-s") #'egfx-browser-find)
    (define-key map (kbd "C-r") #'egfx-browser-find-backward)
    (define-key map (kbd "N") #'egfx-browser-find-next)
    (define-key map (kbd "P") #'egfx-browser-find-previous)
    (define-key map (kbd "C-g") #'egfx-browser-quit-or-clear-find)
    ;; Page & Emacs Actions (never occupies user-reserved `C-c <letter>')
    (define-key map (kbd "d") #'egfx-browser-color-scheme-toggle)
    (define-key map (kbd "a") #'egfx-browser-font-toggle)
    (define-key map (kbd "R") #'egfx-browser-reader-mode)
    (define-key map (kbd "W") #'egfx-browser-toggle-pip)
    (define-key map (kbd "m") #'egfx-browser-toggle-mute)
    (define-key map (kbd "e") #'egfx-browser-edit-field)
    (define-key map (kbd "C-c '") #'egfx-browser-edit-field)
    (define-key map (kbd "C-c C-e") #'egfx-browser-edit-field)
    (define-key map (kbd "C-c C-o") #'egfx-browser-clip-org)
    (define-key map (kbd "C-c C-l") #'egfx-browser-org-store-link)
    (define-key map (kbd "<f12>") #'egfx-browser-devtools)
    (define-key map (kbd "w") #'egfx-browser-copy-url)
    (define-key map (kbd "C-c C-p") #'egfx-browser-password-fill)
    (define-key map [remap kill-ring-save] #'egfx-browser-copy-selection)
    (define-key map (kbd "&") #'egfx-browser-open-external)
    (define-key map (kbd "|") #'egfx-browser-split-toggle)
    ;; Familiar macOS / Super browser chords (buffer-local only)
    (define-key map (kbd "s-b") #'egfx-browser-sidebar-toggle)
    (define-key map (kbd "s-g") #'egfx-browser-group-menu)
    (define-key map (kbd "s-k") #'egfx-browser-omni-switcher)
    (define-key map (kbd "s-\\") #'egfx-browser-split-toggle)
    (define-key map (kbd "s-l") #'egfx-browser-edit-url)
    (define-key map (kbd "s-r") #'egfx-browser-reload)
    (define-key map (kbd "s-R") (lambda () (interactive) (egfx-browser-reload t)))
    (define-key map (kbd "s-f") #'egfx-browser-find)
    (define-key map (kbd "s-t") #'egfx-browser-open)
    (define-key map (kbd "s-T") #'egfx-browser-undo-close)
    (define-key map (kbd "s-w") #'egfx-browser-close)
    (define-key map (kbd "s-[") #'egfx-browser-back)
    (define-key map (kbd "s-]") #'egfx-browser-forward)
    (define-key map (kbd "s-{") #'egfx-browser-tab-previous)
    (define-key map (kbd "s-}") #'egfx-browser-tab-next)
    (dotimes (idx 9)
      (let ((n (1+ idx)))
        (define-key map (kbd (format "s-%d" n))
                    (lambda () (interactive) (egfx-browser-tab-select n)))))
    (define-key map (kbd "s-=") #'egfx-browser-zoom-in)
    (define-key map (kbd "s-+") #'egfx-browser-zoom-in)
    (define-key map (kbd "s--") #'egfx-browser-zoom-out)
    (define-key map (kbd "s-0") #'egfx-browser-zoom-reset)
    (define-key map (kbd "s-c") #'egfx-browser-copy-selection)
    map)
  "Emacs-first default preset keymap for `egfx-browser-mode' (`default' style).")

(defvar egfx-browser-vimium-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    ;; Interactive Command Cheatsheet (`?' opens the Vimium 1:1 mirror menu)
    (define-key map (kbd "?") #'egfx-browser-menu)
    (define-key map (kbd "C-c ;") #'egfx-browser-menu)
    (define-key map (kbd "C-c C-c") #'egfx-browser-tab-resolve-activity)
    ;; Insert / Passthrough mode (Vimium `i' + `C-z')
    (define-key map (kbd "i") #'egfx-browser-toggle-passthrough)
    (define-key map (kbd "C-z") #'egfx-browser-toggle-passthrough)
    ;; Scrolling (Vimium `h/j/k/l', `d/u', `gg/G', `zH/zL' + Emacs/arrow keys)
    (define-key map (kbd "h") #'egfx-browser-scroll-left)
    (define-key map (kbd "j") #'egfx-browser-scroll-down)
    (define-key map (kbd "k") #'egfx-browser-scroll-up)
    (define-key map (kbd "l") #'egfx-browser-scroll-right)
    (define-key map (kbd "d") #'egfx-browser-scroll-half-page-down)
    (define-key map (kbd "u") #'egfx-browser-scroll-half-page-up)
    (define-key map (kbd "g g") #'egfx-browser-scroll-top)
    (define-key map (kbd "G") #'egfx-browser-scroll-bottom)
    (define-key map (kbd "z H") #'egfx-browser-scroll-left-max)
    (define-key map (kbd "z L") #'egfx-browser-scroll-right-max)
    (define-key map (kbd "C-n") #'egfx-browser-scroll-down)
    (define-key map (kbd "C-p") #'egfx-browser-scroll-up)
    (define-key map (kbd "<down>") #'egfx-browser-scroll-down)
    (define-key map (kbd "<up>") #'egfx-browser-scroll-up)
    (define-key map (kbd "C-b") #'egfx-browser-scroll-left)
    (define-key map (kbd "<left>") #'egfx-browser-scroll-left)
    (define-key map (kbd "C-f") #'egfx-browser-scroll-right)
    (define-key map (kbd "<right>") #'egfx-browser-scroll-right)
    (define-key map (kbd "SPC") #'egfx-browser-scroll-page-down)
    (define-key map (kbd "C-v") #'egfx-browser-scroll-page-down)
    (define-key map (kbd "<next>") #'egfx-browser-scroll-page-down)
    (define-key map (kbd "DEL") #'egfx-browser-scroll-page-up)
    (define-key map (kbd "S-SPC") #'egfx-browser-scroll-page-up)
    (define-key map (kbd "M-v") #'egfx-browser-scroll-page-up)
    (define-key map (kbd "<prior>") #'egfx-browser-scroll-page-up)
    (define-key map (kbd "M-<") #'egfx-browser-scroll-top)
    (define-key map (kbd "M->") #'egfx-browser-scroll-bottom)
    ;; Navigation & URL Hierarchy (Vimium `o/O', `H/L', `r', `gu/gU', `ge', `gs', `[[/]]')
    (define-key map (kbd "o") #'egfx-browser-goto)
    (define-key map (kbd "O") #'egfx-browser-open)
    (define-key map (kbd "H") #'egfx-browser-back)
    (define-key map (kbd "L") #'egfx-browser-forward)
    (define-key map (kbd "M-<left>") #'egfx-browser-back)
    (define-key map (kbd "M-<right>") #'egfx-browser-forward)
    (define-key map (kbd "<mouse-8>") #'egfx-browser-back)
    (define-key map (kbd "<mouse-9>") #'egfx-browser-forward)
    (define-key map (kbd "<XF86Back>") #'egfx-browser-back)
    (define-key map (kbd "<XF86Forward>") #'egfx-browser-forward)
    (when (eq system-type 'windows-nt)
      (define-key map (kbd "<mouse-4>") #'egfx-browser-back)
      (define-key map (kbd "<mouse-5>") #'egfx-browser-forward))
    (define-key map (kbd "r") #'egfx-browser-reload)
    (define-key map (kbd "<f5>") #'egfx-browser-reload)
    (define-key map (kbd "C-<f5>") (lambda () (interactive) (egfx-browser-reload t)))
    (define-key map (kbd "S-<f5>") (lambda () (interactive) (egfx-browser-reload t)))
    (define-key map (kbd "<f6>") #'egfx-browser-inline-edit-url)
    (define-key map (kbd "<f11>") #'egfx-browser-toggle-fullscreen)
    (define-key map (kbd "S") #'egfx-browser-stop)
    (define-key map (kbd "g e") #'egfx-browser-edit-url)
    (define-key map (kbd "g u") #'egfx-browser-url-up)
    (define-key map (kbd "g U") #'egfx-browser-url-root)
    (define-key map (kbd "g s") #'egfx-browser-view-source)
    (define-key map (kbd "[ [") #'egfx-browser-prev-page)
    (define-key map (kbd "] ]") #'egfx-browser-next-page)
    ;; Link Hints, Input Focus & Copy / Clip (`f/F', `gi', `y ...')
    (define-key map (kbd "f") #'egfx-browser-hint-follow)
    (define-key map (kbd "F") #'egfx-browser-hint-follow-background)
    (define-key map (kbd "g i") #'egfx-browser-focus-input)
    (define-key map (kbd "M-i") #'egfx-browser-focus-input)
    (define-key map (kbd "y y") #'egfx-browser-copy-url)
    (define-key map (kbd "y f") #'egfx-browser-hint-yank)
    (define-key map (kbd "y c") #'egfx-browser-hint-copy-code)
    (define-key map (kbd "y T") #'egfx-browser-hint-copy-table)
    (define-key map (kbd "y p") #'egfx-browser-hint-copy-element)
    (define-key map (kbd "y s") #'egfx-browser-copy-selection)
    (define-key map (kbd "y a") #'egfx-browser-selection-act)
    (define-key map (kbd "y l") #'egfx-browser-org-store-link)
    (define-key map (kbd "y O") #'egfx-browser-copy-org-link)
    (define-key map (kbd "y M") #'egfx-browser-copy-markdown-link)
    (define-key map (kbd "y o") #'egfx-browser-clip-org)
    (define-key map (kbd "y m") #'egfx-browser-clip-markdown)
    (define-key map (kbd "y t") #'egfx-browser-duplicate)
    (define-key map (kbd "c") #'egfx-browser-caret-mode)
    ;; Tabs (Vimium `J/K', `gT/gt', `g0/g$', `^', `t', `x/X', `T', `M-p', `M-m', `<</>>')
    (define-key map (kbd "t") #'egfx-browser-open)
    (define-key map (kbd "T") #'egfx-browser-switch-tab)
    (define-key map (kbd "E") #'egfx-browser-open-private)
    (define-key map (kbd "J") #'egfx-browser-tab-previous)
    (define-key map (kbd "K") #'egfx-browser-tab-next)
    (define-key map (kbd "g T") #'egfx-browser-tab-previous)
    (define-key map (kbd "g t") #'egfx-browser-tab-next)
    (define-key map (kbd "g 0") (lambda () (interactive) (egfx-browser-tab-select 1)))
    (define-key map (kbd "g $") (lambda () (interactive) (egfx-browser-tab-select 9)))
    (define-key map (kbd "^") #'egfx-browser-tab-previous-visited)
    (define-key map (kbd "[ t") #'egfx-browser-tab-previous)
    (define-key map (kbd "] t") #'egfx-browser-tab-next)
    (define-key map (kbd "< <") #'egfx-browser-tab-move-left)
    (define-key map (kbd "> >") #'egfx-browser-tab-move-right)
    (define-key map (kbd "[ T") #'egfx-browser-tab-move-left)
    (define-key map (kbd "] T") #'egfx-browser-tab-move-right)
    (define-key map (kbd "M-S-<left>") #'egfx-browser-tab-move-left)
    (define-key map (kbd "M-S-<right>") #'egfx-browser-tab-move-right)
    (define-key map (kbd "C-<tab>") #'egfx-browser-tab-next)
    (define-key map (kbd "C-S-<tab>") #'egfx-browser-tab-previous)
    (define-key map (kbd "C-<iso-lefttab>") #'egfx-browser-tab-previous)
    (define-key map (kbd "v") #'egfx-browser-tabs)
    (define-key map (kbd "s") #'egfx-browser-group-menu)
    (define-key map (kbd "x") #'egfx-browser-close)
    (define-key map (kbd "X") #'egfx-browser-undo-close)
    (define-key map (kbd "M-p") #'egfx-browser-toggle-pin)
    (define-key map (kbd "M-m") #'egfx-browser-toggle-mute)
    (define-key map (kbd "z z") #'egfx-browser-suspend)
    (define-key map (kbd "Q") #'egfx-browser-close-all)
    ;; Find (Vimium `/', `n', `N' + Emacs `C-s/C-r/C-g')
    (define-key map (kbd "/") #'egfx-browser-find)
    (define-key map (kbd "C-s") #'egfx-browser-find)
    (define-key map (kbd "C-r") #'egfx-browser-find-backward)
    (define-key map (kbd "n") #'egfx-browser-find-next)
    (define-key map (kbd "N") #'egfx-browser-find-previous)
    (define-key map (kbd "C-g") #'egfx-browser-quit-or-clear-find)
    ;; Library & Page Enhancements
    (define-key map (kbd "b") #'egfx-browser-bookmarks)
    (define-key map (kbd "B") #'egfx-browser-bookmarks)
    (define-key map (kbd "g b") #'egfx-browser-bookmark-toggle)
    (define-key map (kbd "g h") #'egfx-browser-history)
    (define-key map (kbd "g D") #'egfx-browser-downloads)
    (define-key map (kbd "g d") #'egfx-browser-color-scheme-toggle)
    (define-key map (kbd "g a") #'egfx-browser-font-toggle)
    (define-key map (kbd "g R") #'egfx-browser-reader-mode)
    (define-key map (kbd "R") #'egfx-browser-reader-mode)
    (define-key map (kbd "W") #'egfx-browser-toggle-pip)
    (define-key map (kbd "m") #'egfx-browser-toggle-mute)
    ;; Sub-Menus, Emacs Integration & Zoom
    (define-key map (kbd "M") #'egfx-browser-session-menu)
    (define-key map (kbd "A") #'egfx-browser-privacy-menu)
    (define-key map (kbd "g G") #'egfx-browser-tools-menu)
    (define-key map (kbd "I") #'egfx-browser-page-info)
    (define-key map (kbd ",") #'egfx-browser-settings)
    (define-key map (kbd "+") #'egfx-browser-zoom-in)
    (define-key map (kbd "=") #'egfx-browser-zoom-in)
    (define-key map (kbd "-") #'egfx-browser-zoom-out)
    (define-key map (kbd "0") #'egfx-browser-zoom-reset)
    (define-key map (kbd "e") #'egfx-browser-edit-field)
    (define-key map (kbd "C-c '") #'egfx-browser-edit-field)
    (define-key map (kbd "C-c C-e") #'egfx-browser-edit-field)
    (define-key map (kbd "C-c C-o") #'egfx-browser-clip-org)
    (define-key map (kbd "C-c C-l") #'egfx-browser-org-store-link)
    (define-key map (kbd "<f12>") #'egfx-browser-devtools)
    (define-key map (kbd "C-c C-p") #'egfx-browser-password-fill)
    (define-key map [remap kill-ring-save] #'egfx-browser-copy-selection)
    (define-key map (kbd "&") #'egfx-browser-open-external)
    (define-key map (kbd "|") #'egfx-browser-split-toggle)
    ;; Familiar macOS / Super browser chords (buffer-local only)
    (define-key map (kbd "s-b") #'egfx-browser-sidebar-toggle)
    (define-key map (kbd "s-g") #'egfx-browser-group-menu)
    (define-key map (kbd "s-k") #'egfx-browser-omni-switcher)
    (define-key map (kbd "s-\\") #'egfx-browser-split-toggle)
    (define-key map (kbd "s-l") #'egfx-browser-edit-url)
    (define-key map (kbd "s-r") #'egfx-browser-reload)
    (define-key map (kbd "s-R") (lambda () (interactive) (egfx-browser-reload t)))
    (define-key map (kbd "s-f") #'egfx-browser-find)
    (define-key map (kbd "s-t") #'egfx-browser-open)
    (define-key map (kbd "s-T") #'egfx-browser-undo-close)
    (define-key map (kbd "s-w") #'egfx-browser-close)
    (define-key map (kbd "s-[") #'egfx-browser-back)
    (define-key map (kbd "s-]") #'egfx-browser-forward)
    (define-key map (kbd "s-{") #'egfx-browser-tab-previous)
    (define-key map (kbd "s-}") #'egfx-browser-tab-next)
    (dotimes (idx 9)
      (let ((n (1+ idx)))
        (define-key map (kbd (format "s-%d" n))
                    (lambda () (interactive) (egfx-browser-tab-select n)))))
    (define-key map (kbd "s-=") #'egfx-browser-zoom-in)
    (define-key map (kbd "s-+") #'egfx-browser-zoom-in)
    (define-key map (kbd "s--") #'egfx-browser-zoom-out)
    (define-key map (kbd "s-0") #'egfx-browser-zoom-reset)
    (define-key map (kbd "s-c") #'egfx-browser-copy-selection)
    map)
  "Vimium-compatible preset keymap for `egfx-browser-mode' (`vimium' style).")

(defvar egfx-browser-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map egfx-browser-default-mode-map)
    map)
  "Keymap active in all `egfx-browser-mode' buffers regardless of preset.
Its parent dynamically tracks `egfx-browser-keymap-style' (`default' or
`vimium') overlaid with `egfx-browser-keybindings', so bindings added directly
via `keymap-set', `define-key', or `use-package :bind' apply in every style
and survive live style switches.")

(defvar egfx-browser--synced-keymap-sig nil
  "Cached `(STYLE . OVERRIDES)' signature of the last applied keymap sync.")

(defun egfx-browser--key-vec (key)
  "Normalize KEY (kbd string or key vector) into a key vector, or nil."
  (cond
   ((vectorp key) (and (> (length key) 0) key))
   ((and (stringp key) (not (string-empty-p (string-trim key))))
    (let ((parsed (ignore-errors (kbd key))))
      (and parsed (> (length parsed) 0) (vconcat parsed))))
   (t nil)))

(defun egfx-browser--key-is-escape-p (vec)
  "Return non-nil when key vector VEC is bare ESC / `<escape>'."
  (and (vectorp vec)
       (= (length vec) 1)
       (memq (aref vec 0) '(escape 27))))

(defun egfx-browser--apply-keybinding-overrides (preset-map overrides)
  "Return PRESET-MAP or a copy of it with OVERRIDES applied safely.
Multi-key sequences clear conflicting non-keymap prefixes on the copy, nil
commands remove preset bindings so global/parent bindings shine through, and
bare ESC is refused to preserve native focus release."
  (if (null overrides)
      preset-map
    (let ((m (copy-keymap preset-map)))
      (dolist (entry overrides)
        (when (consp entry)
          (let* ((raw-key (car entry))
                 (cmd (cdr entry))
                 (vec (egfx-browser--key-vec raw-key)))
            (cond
             ((null vec) nil)
             ((egfx-browser--key-is-escape-p vec)
              (message "egfx-browser: ignoring binding on bare ESC (reserved for focus release)"))
             ((null cmd)
              (if (and (stringp raw-key) (fboundp 'keymap-unset))
                  (ignore-errors (keymap-unset m raw-key t))
                (define-key m vec nil)))
             (t
              (let ((n (length vec)))
                (dotimes (i (1- n))
                  (let* ((pfx (cl-subseq vec 0 (1+ i)))
                         (existing (lookup-key m pfx)))
                    (when (and existing
                               (not (keymapp existing))
                               (not (integerp existing)))
                      (define-key m pfx nil)))))
              (define-key m vec cmd))))))
      m)))

(defun egfx-browser--ensure-keymap-synced ()
  "Sync `egfx-browser-mode-map' if style or `egfx-browser-keybindings' changed."
  (let ((sig (cons egfx-browser-keymap-style egfx-browser-keybindings)))
    (unless (equal sig egfx-browser--synced-keymap-sig)
      (egfx-browser--sync-keymap-style))))

(defun egfx-browser--active-mode-map ()
  "Return the active `egfx-browser-mode' keymap (`egfx-browser-mode-map')."
  (egfx-browser--ensure-keymap-synced)
  egfx-browser-mode-map)

(defun egfx-browser--sync-keymap-style ()
  "Apply `egfx-browser-keymap-style' and `egfx-browser-keybindings' live."
  (let* ((preset (if (eq egfx-browser-keymap-style 'vimium)
                     egfx-browser-vimium-mode-map
                   egfx-browser-default-mode-map))
         (base (egfx-browser--apply-keybinding-overrides
                preset egfx-browser-keybindings)))
    (set-keymap-parent egfx-browser-mode-map base)
    (setq egfx-browser--synced-keymap-sig
          (cons egfx-browser-keymap-style
                (copy-tree egfx-browser-keybindings)))
    (when (boundp 'egfx-browser-tabs-mode-map)
      (set-keymap-parent egfx-browser-tabs-mode-map egfx-browser-mode-map))
    (dolist (buf (egfx-browser--all-buffers))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when (derived-mode-p 'egfx-browser-mode)
            (use-local-map egfx-browser-mode-map)))))))

;; Share active browser shortcuts seamlessly with the `*Browser Tabs*' sidebar.
(egfx-browser--sync-keymap-style)

;; ---------------------------------------------------------------------------
;; Lifecycle, Lazy Mounting, Suspension & Session Helpers
;; ---------------------------------------------------------------------------

(defun egfx-browser--buffer-session-entry (buffer active-p)
  "Build a serializable Schema v4 tab snapshot plist for BUFFER."
  (with-current-buffer buffer
    (let ((tid (egfx-browser--ensure-tab-id buffer))
          (hist-json
           (if egfx-browser--tab-history
               (ignore-errors
                 (decode-coding-string
                  (json-serialize
                   (vconcat
                    (mapcar (lambda (h)
                              (let ((ht (make-hash-table :test #'equal)))
                                (puthash "url" (or (plist-get h :url) "") ht)
                                (puthash "title" (or (plist-get h :title) "") ht)
                                ht))
                            (cl-subseq egfx-browser--tab-history
                                       0 (min 20 (length egfx-browser--tab-history))))))
                  'utf-8))
             "[]")))
      (list :tab-id tid
            :url (or (egfx-browser--canonical-url buffer) egfx-browser--url "")
            :title (or egfx-browser--title "")
            :zoom (float (or egfx-browser--zoom 1.0))
            :pinned (and egfx-browser--pinned t)
            :private (and egfx-browser--private t)
            :profile (or egfx-browser--profile-name "default")
            :scroll-x (or egfx-browser--scroll-x 0)
            :scroll-y (or egfx-browser--scroll-y 0)
            :scroll-ratio (float (or egfx-browser--scroll-ratio 0.0))
            :muted (and egfx-browser--muted t)
            :host-mode (or egfx-browser--host-mode "embedded")
            :owner-client (cond
                           ((not (equal (or egfx-browser--host-mode "embedded") "embedded"))
                            "worker")
                           ((and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
                            (egfx-browser--client-id))
                           (t (or egfx-browser--owner-client "")))
            :act-state (or egfx-browser--act-state "idle")
            :act-kind (or egfx-browser--act-kind "")
            :act-msg (or egfx-browser--act-msg "")
            :need-human (and egfx-browser--need-human t)
            :history-json (or hist-json "[]")
            :drafts-json (or egfx-browser--drafts-json "{}")
            :media-time (float (or egfx-browser--media-time 0.0))
            :anchor-json (or egfx-browser--anchor-json "{}")
            :parent-tab-id (or egfx-browser--parent-tab-id "")
            :group-id (or egfx-browser--group-id "")
            :pinned-home-url (or egfx-browser--pinned-home-url "")
            :archived-earlier (and egfx-browser--archived-earlier t)
            :last-active (float (or egfx-browser--last-active (float-time)))
            :active (and active-p t)))))

(defun egfx-browser--toggle-pin-buffer (buffer)
  "Toggle pinned state for BUFFER (anchoring home URL in Pinned Dock)."
  (with-current-buffer buffer
    (setq egfx-browser--pinned (not egfx-browser--pinned))
    (if egfx-browser--pinned
        (setq egfx-browser--pinned-home-url (or egfx-browser--url "")
              egfx-browser--group-id ""
              egfx-browser--archived-earlier nil)
      (setq egfx-browser--pinned-home-url ""))
    (egfx-browser--butler-prune-empty-groups)
    (egfx-browser--session-mark-dirty t)
    (egfx-browser--refresh-all-chrome)
    egfx-browser--pinned))

(defun egfx-browser--flush-deferred-close-canvases ()
  "Destroy detached canvases that have already been hidden in a sync batch."
  (when (timerp egfx-browser--deferred-close-timer)
    (cancel-timer egfx-browser--deferred-close-timer)
    (setq egfx-browser--deferred-close-timer nil))
  (let ((cvs (nreverse egfx-browser--deferred-close-canvases)))
    (setq egfx-browser--deferred-close-canvases nil)
    (dolist (cv cvs)
      (when (and cv (egfx-live-p cv))
        (ignore-errors (egfx-close cv))))))

(defun egfx-browser--retire-canvas-for-close (cv)
  "Detach CV from buffer ownership, queue batched hide, and defer `egfx-close'."
  (when (and cv (egfx-live-p cv))
    (ignore-errors
      (egfx-configure cv
                      :in (list :rect-fn #'ignore)
                      :visible nil
                      :on-native-event nil))
    (cl-pushnew cv egfx-browser--deferred-close-canvases :test #'eq)
    (unless (timerp egfx-browser--deferred-close-timer)
      (setq egfx-browser--deferred-close-timer
            (run-at-time 0 nil #'egfx-browser--flush-deferred-close-canvases)))))

(defun egfx-browser--transition-cover-enabled-p ()
  "Return non-nil when cold-tab first-paint cover hold is enabled."
  (or egfx-browser--force-transition-cover
      (and (not noninteractive)
           (display-graphic-p)
           (not (eq egfx-default-backend 'mock)))))

(defun egfx-browser--owned-cover-rect (win target-buf)
  "Return primary WebView rect for detached cover holding WIN over TARGET-BUF."
  (if (and (window-live-p win)
           (buffer-live-p target-buf)
           (eq (window-buffer win) target-buf)
           (fboundp 'egfx-browser--window-primary-webview-rect))
      (egfx-browser--window-primary-webview-rect win nil)
    (egfx-browser--transition-cover-clear nil)
    nil))

(defun egfx-browser--transition-cover-clear (&optional refresh-p)
  "Release any active cold-tab transition cover and restore `:z-index 0'."
  (when-let* ((cov egfx-browser--transition-cover))
    (setq egfx-browser--transition-cover nil)
    (when (timerp (plist-get cov :timer))
      (cancel-timer (plist-get cov :timer)))
    (when (timerp (plist-get cov :post-load-timer))
      (cancel-timer (plist-get cov :post-load-timer)))
    (when (timerp (plist-get cov :settle-timer))
      (cancel-timer (plist-get cov :settle-timer)))
    (let ((cbuf (plist-get cov :cover))
          (ocv (plist-get cov :owned-canvas))
          (tbuf (plist-get cov :target)))
      (when (buffer-live-p tbuf)
        (with-current-buffer tbuf
          (setq egfx-browser--first-paint-pending nil)))
      (when (buffer-live-p cbuf)
        (let ((ccv (buffer-local-value 'egfx-browser--canvas cbuf)))
          (when (and ccv (egfx-live-p ccv))
            (ignore-errors (egfx-configure ccv :z-index 0)))))
      (when (and ocv (egfx-live-p ocv))
        (egfx-browser--retire-canvas-for-close ocv)))
    (when refresh-p
      (when (fboundp 'egfx-refresh)
        (egfx-refresh))
      (egfx-browser--flush-deferred-close-canvases))
    t))

(defun egfx-browser--transition-cover-detach-to-owned ()
  "Convert a buffer-backed `:cover' into `:owned-canvas' before killing `:cover'."
  (when-let* ((cov egfx-browser--transition-cover)
              (cbuf (plist-get cov :cover))
              ((null (plist-get cov :owned-canvas)))
              ((buffer-live-p cbuf))
              (win (plist-get cov :window))
              (tbuf (plist-get cov :target))
              (ccv (egfx-browser--canvas-of cbuf)))
    (with-current-buffer cbuf
      (when egfx-browser--web-focused
        (egfx-browser--release-focus-native ccv)
        (setq egfx-browser--web-focused nil))
      (setq egfx-browser--canvas nil))
    (egfx-configure ccv
                    :on-native-event nil
                    :z-index 1
                    :visible t
                    :in (list :rect-fn
                              (lambda ()
                                (egfx-browser--owned-cover-rect win tbuf))))
    (plist-put cov :cover nil)
    (plist-put cov :owned-canvas ccv)
    ccv))

(defun egfx-browser--transition-cover-steal-owned-for (win prev-buf)
  "Steal live `:owned-canvas' from active cover on WIN when PREV-BUF is unrendered."
  (when-let* ((cov egfx-browser--transition-cover)
              (ocv (plist-get cov :owned-canvas))
              ((egfx-live-p ocv))
              ((eq (plist-get cov :window) win))
              ((or (not (buffer-live-p prev-buf))
                   (eq prev-buf (plist-get cov :target))
                   (buffer-local-value
                    'egfx-browser--first-paint-pending prev-buf))))
    (plist-put cov :owned-canvas nil)
    (egfx-browser--transition-cover-clear nil)
    ocv))

(defun egfx-browser--transition-cover-begin-owned (owned-cv target-buf win)
  "Hold detached rendered OWNED-CV (`:z-index 1') over cold TARGET-BUF in WIN."
  (when (and egfx-browser--transition-cover
             (eq (plist-get egfx-browser--transition-cover :owned-canvas)
                 owned-cv))
    (plist-put egfx-browser--transition-cover :owned-canvas nil))
  (egfx-browser--transition-cover-clear nil)
  (let ((tcv (and (buffer-live-p target-buf)
                  (buffer-local-value 'egfx-browser--canvas target-buf))))
    (if (not (and (egfx-browser--transition-cover-enabled-p)
                  owned-cv (egfx-live-p owned-cv)
                  tcv (egfx-live-p tcv)
                  (window-live-p win)
                  (buffer-live-p target-buf)))
        (progn
          (when (and owned-cv (egfx-live-p owned-cv))
            (egfx-browser--retire-canvas-for-close owned-cv))
          nil)
      (with-current-buffer target-buf
        (setq egfx-browser--first-paint-pending t))
      (egfx-configure tcv :z-index 0)
      (egfx-configure owned-cv
                      :on-native-event nil
                      :z-index 1
                      :visible t
                      :in (list :rect-fn
                                (lambda ()
                                  (egfx-browser--owned-cover-rect win target-buf))))
      (setq egfx-browser--transition-cover
            (list :cover nil
                  :owned-canvas owned-cv
                  :target target-buf
                  :window win
                  :timer (run-at-time
                          egfx-browser--transition-cover-max-sec nil
                          (lambda (tb)
                            (when (and egfx-browser--transition-cover
                                       (eq (plist-get egfx-browser--transition-cover
                                                      :target)
                                           tb))
                              (egfx-browser--transition-cover-clear t)))
                          target-buf)))
      t)))

(defun egfx-browser--transition-cover-schedule-release (target-buf)
  "Schedule release of cold-tab cover when TARGET-BUF finishes first paint."
  (when-let* ((cov egfx-browser--transition-cover)
              ((eq (plist-get cov :target) target-buf)))
    (when (timerp (plist-get cov :post-load-timer))
      (cancel-timer (plist-get cov :post-load-timer))
      (plist-put cov :post-load-timer nil))
    (if (and (eq system-type 'windows-nt)
             (not noninteractive)
             (not (eq egfx-default-backend 'mock))
             (not egfx-browser--force-transition-cover))
        (unless (timerp (plist-get cov :settle-timer))
          (plist-put cov :settle-timer
                     (run-at-time
                      0.016 nil
                      (lambda (tb)
                        (when (and egfx-browser--transition-cover
                                   (eq (plist-get egfx-browser--transition-cover :target) tb))
                          (egfx-browser--transition-cover-clear t)))
                      target-buf)))
      (egfx-browser--transition-cover-clear t))))

(defun egfx-browser--transition-cover-on-nav-loaded (target-buf)
  "Handle `NavigationCompleted' for covered TARGET-BUF.
Live GUI WebViews wait for compositor-synchronized `egfx:first-paint' with a
post-load fallback for non-HTML documents (PDFs/media)."
  (when-let* ((cov egfx-browser--transition-cover)
              ((eq (plist-get cov :target) target-buf)))
    (if (or noninteractive
            (eq egfx-default-backend 'mock)
            egfx-browser--force-transition-cover)
        (egfx-browser--transition-cover-schedule-release target-buf)
      (unless (or (timerp (plist-get cov :settle-timer))
                  (timerp (plist-get cov :post-load-timer)))
        (plist-put cov :post-load-timer
                   (run-at-time
                    0.28 nil
                    (lambda (tb)
                      (when (and egfx-browser--transition-cover
                                 (eq (plist-get egfx-browser--transition-cover :target) tb))
                        (egfx-browser--transition-cover-clear t)))
                    target-buf))))))

(defun egfx-browser--transition-cover-on-switch (win target)
  "Clear cold-tab cover if WIN is switching away from its target buffer."
  (when-let* ((cov egfx-browser--transition-cover))
    (when (or (not (window-live-p (plist-get cov :window)))
              (and (eq (plist-get cov :window) win)
                   (not (eq (plist-get cov :target) target))))
      (egfx-browser--transition-cover-clear nil))))

(defun egfx-browser--transition-cover-window-for (buffer)
  "Return window covered by outgoing BUFFER during cold-tab spin-up, or nil."
  (when-let* ((cov egfx-browser--transition-cover)
              ((eq buffer (plist-get cov :cover))))
    (let ((win (plist-get cov :window))
          (tbuf (plist-get cov :target)))
      (if (and (window-live-p win)
               (buffer-live-p buffer)
               (buffer-live-p tbuf)
               (eq (window-buffer win) tbuf)
               (not (get-buffer-window buffer t))
               (not (eq buffer egfx-browser--split-secondary-buffer)))
          win
        (egfx-browser--transition-cover-clear nil)
        nil))))

(defun egfx-browser--transition-cover-pick-source (win prev-buf new-buf)
  "Pick the best rendered browser buffer on WIN to cover cold NEW-BUF."
  (let* ((cov egfx-browser--transition-cover)
         (held (and cov
                    (eq (plist-get cov :window) win)
                    (plist-get cov :cover)))
         (cand (if (and (buffer-live-p held)
                        (or (not (buffer-live-p prev-buf))
                            (eq prev-buf (plist-get cov :target))
                            (buffer-local-value
                             'egfx-browser--first-paint-pending prev-buf)))
                   held
                 prev-buf)))
    (when (and (bufferp cand)
               (buffer-live-p cand)
               (not (eq cand new-buf))
               (not (eq cand egfx-browser--split-secondary-buffer))
               (with-current-buffer cand
                 (and (derived-mode-p 'egfx-browser-mode)
                      (not egfx-browser--first-paint-pending)
                      egfx-browser--canvas
                      (egfx-live-p egfx-browser--canvas))))
      cand)))

(defun egfx-browser--transition-cover-begin (cover-buf target-buf win)
  "Hold rendered COVER-BUF (`:z-index 1') over cold TARGET-BUF in WIN."
  (egfx-browser--transition-cover-clear nil)
  (when (and (egfx-browser--transition-cover-enabled-p)
             (window-live-p win)
             (buffer-live-p cover-buf)
             (buffer-live-p target-buf)
             (not (eq cover-buf target-buf))
             (not (get-buffer-window cover-buf t)))
    (let ((ccv (buffer-local-value 'egfx-browser--canvas cover-buf))
          (tcv (buffer-local-value 'egfx-browser--canvas target-buf)))
      (when (and ccv (egfx-live-p ccv) tcv (egfx-live-p tcv))
        (with-current-buffer target-buf
          (setq egfx-browser--first-paint-pending t))
        (egfx-configure tcv :z-index 0)
        (egfx-configure ccv :z-index 1)
        (setq egfx-browser--transition-cover
              (list :cover cover-buf
                    :target target-buf
                    :window win
                    :timer (run-at-time
                            egfx-browser--transition-cover-max-sec nil
                            (lambda (tb)
                              (when (and egfx-browser--transition-cover
                                         (eq (plist-get egfx-browser--transition-cover
                                                        :target)
                                             tb))
                                (egfx-browser--transition-cover-clear t)))
                            target-buf)))
        t))))

(defun egfx-browser--spare-eligible-p ()
  "Return non-nil when a background spare `about:start' WebView may warm."
  (and egfx-browser-prewarm-new-tab
       (or egfx-browser--force-spare-prewarm
           (and (not noninteractive)
                (display-graphic-p)
                (not (eq egfx-default-backend 'mock))))
       (not (bound-and-true-p egfx-browser--exiting-emacs))
       (not (bound-and-true-p egfx-browser--switching-session))
       (egfx-browser--all-buffers t)
       (let ((win (if egfx-browser--force-spare-prewarm
                      (egfx-browser--target-browser-window)
                    (and (fboundp 'egfx-browser--primary-browser-window)
                         (egfx-browser--primary-browser-window)))))
         (and (window-live-p win)
              (or egfx-browser--force-spare-prewarm
                  (and (fboundp 'egfx-browser--shell-active-p)
                       (egfx-browser--shell-active-p win)))
              (let ((b (window-buffer win)))
                (and (buffer-live-p b)
                     (with-current-buffer b
                       (and (derived-mode-p 'egfx-browser-mode)
                            (not egfx-browser--private)
                            egfx-browser--canvas
                            (egfx-live-p egfx-browser--canvas)))))))
       t))

(defun egfx-browser--spare-key (pname pdir)
  "Return cache validation key for a non-private spare WebView in PNAME/PDIR."
  (let* ((scheme (symbol-name (egfx-browser--dark-mode-base nil)))
         (ov-csv (let ((egfx-browser--store-dir-override pdir))
                   (or (ignore-errors (egfx-browser--store-dark-mode-overrides-csv)) "")))
         (proxy (or (egfx-browser--client-remote-proxy-for pname)
                    egfx-browser-proxy))
         (bg (if (fboundp 'egfx-browser--canvas-bg-color)
                 (egfx-browser--canvas-bg-color
                  scheme egfx-browser--start-page-url)
               (if (equal scheme "light") "#ffffff" "#181a1b"))))
    (list (expand-file-name pdir)
          pname
          (egfx-browser--effective-file-chooser-style pname)
          (or egfx-browser-user-agent "")
          (or proxy "")
          scheme
          ov-csv
          bg)))

(defun egfx-browser--spare-discard ()
  "Cancel pending spare warm timer and destroy any unclaimed spare WebView."
  (when (timerp egfx-browser--spare-warm-timer)
    (cancel-timer egfx-browser--spare-warm-timer)
    (setq egfx-browser--spare-warm-timer nil))
  (when-let* ((sp egfx-browser--spare-webview))
    (setq egfx-browser--spare-webview nil)
    (let ((cv (plist-get sp :canvas))
          (ocell (plist-get sp :owner-cell)))
      (when (and (null (car-safe ocell))
                 cv (egfx-live-p cv))
        (ignore-errors (egfx-close cv))))
    t))

(defun egfx-browser--spare-warm-now ()
  "Warm one hidden `about:start' spare WebView behind the primary browser tab."
  (setq egfx-browser--spare-warm-timer nil)
  (when (and (null egfx-browser--spare-webview)
             (egfx-browser--spare-eligible-p))
    (let* ((win (if egfx-browser--force-spare-prewarm
                    (egfx-browser--target-browser-window)
                  (and (fboundp 'egfx-browser--primary-browser-window)
                       (egfx-browser--primary-browser-window))))
           (ref-buf (and (window-live-p win) (window-buffer win)))
           (pname (egfx-browser--active-profile-name))
           (pdir (egfx-browser--profile-dir-for pname))
           (key (egfx-browser--spare-key pname pdir))
           (fstyle (nth 2 key))
           (ua (let ((s (nth 3 key))) (unless (string-empty-p s) s)))
           (proxy (let ((s (nth 4 key))) (unless (string-empty-p s) s)))
           (scheme (nth 5 key))
           (ov-csv (let ((s (nth 6 key))) (unless (string-empty-p s) s)))
           (bg (nth 7 key))
           (owner-cell (list nil))
           (ready-cell (list nil))
           (in-target
            (list :rect-fn
                  (lambda ()
                    (let ((ob (car owner-cell)))
                      (if (buffer-live-p ob)
                          (egfx-browser--shell-webview-rect ob)
                        (when (fboundp 'egfx-browser--spare-webview-rect)
                          (egfx-browser--spare-webview-rect)))))))
           (cv (egfx-browser--mount-canvas
                win
                pdir
                (lambda (ev)
                  (let ((ob (car owner-cell)))
                    (if (buffer-live-p ob)
                        (egfx-browser--handle-native-event ob ev)
                      (when (or (and (eq (plist-get ev :type) 'web-message)
                                     (equal (plist-get ev :message) "egfx:first-paint"))
                                (and (or noninteractive
                                         (eq egfx-default-backend 'mock)
                                         egfx-browser--force-spare-prewarm)
                                     (eq (plist-get ev :type) 'nav-changed)
                                     (null (plist-get ev :loading))))
                        (setcar ready-cell t)))))
                egfx-browser-download-directory
                fstyle
                nil
                ua
                proxy
                scheme
                scheme
                ov-csv
                bg
                in-target
                -10)))
      (when (and cv (egfx-live-p cv))
        (let ((enh-sig nil)
              (html nil))
          (when (buffer-live-p ref-buf)
            (with-current-buffer ref-buf
              (let ((egfx-browser--canvas cv)
                    (egfx-browser--url egfx-browser--start-page-url)
                    (egfx-browser--private nil)
                    (egfx-browser--profile-name pname)
                    (egfx-browser--profile-dir pdir)
                    (egfx-browser--last-enhance-sig nil))
                (egfx-browser--adblock-apply-to-buffer ref-buf)
                (egfx-browser--enhance-sync-buffer ref-buf nil)
                (setq enh-sig egfx-browser--last-enhance-sig
                      html (egfx-browser--start-page-html ref-buf)))))
          (unless html
            (setq html (egfx-browser--start-page-html)))
          (let ((start-z (let ((egfx-browser--store-dir-override pdir))
                           (or (ignore-errors
                                 (egfx-browser--store-site-zoom-get
                                  egfx-browser--start-page-url))
                               1.0))))
            (when (> (abs (- start-z 1.0)) 0.01)
              (egfx-browser--call cv 'set-zoom start-z)))
          (egfx-browser--call cv 'load-html html nil)
          (setq egfx-browser--spare-webview
                (list :canvas cv
                      :owner-cell owner-cell
                      :ready-cell ready-cell
                      :key key
                      :enhance-sig enh-sig
                      :data-gen egfx-browser--start-data-gen
                      :html html)))))))

(defun egfx-browser--spare-schedule-warm ()
  "Schedule idle warming of the next spare `about:start' WebView."
  (when (and (null egfx-browser--spare-webview)
             (not (timerp egfx-browser--spare-warm-timer))
             (egfx-browser--spare-eligible-p))
    (setq egfx-browser--spare-warm-timer
          (run-with-idle-timer
           egfx-browser--spare-warm-idle-sec nil
           #'egfx-browser--spare-warm-now))))

(defun egfx-browser--spare-refresh-html ()
  "Refresh pre-rendered `about:start' HTML inside an unclaimed spare WebView."
  (when-let* ((sp egfx-browser--spare-webview)
              (cv (plist-get sp :canvas))
              ((and (egfx-live-p cv)
                    (null (car-safe (plist-get sp :owner-cell))))))
    (let* ((ref (car (egfx-browser--all-buffers)))
           (html (egfx-browser--start-page-html ref)))
      (unless (equal html (plist-get sp :html))
        (setcar (plist-get sp :ready-cell) nil)
        (plist-put sp :data-gen egfx-browser--start-data-gen)
        (plist-put sp :html html)
        (egfx-browser--call cv 'load-html html nil)))))

(defun egfx-browser--spare-refresh-or-discard ()
  "Discard stale spare WebView after theme or profile change and re-schedule."
  (when (or egfx-browser--spare-webview
            (timerp egfx-browser--spare-warm-timer))
    (egfx-browser--spare-discard)
    (egfx-browser--spare-schedule-warm)))

(defun egfx-browser--spare-claim (buf win pname pdir)
  "Claim a matching pre-warmed spare WebView for BUF in WIN, or return nil."
  (when (and egfx-browser--spare-webview
             (buffer-live-p buf)
             (window-live-p win)
             (not (buffer-local-value 'egfx-browser--private buf))
             (egfx-browser--start-page-url-p
              (buffer-local-value 'egfx-browser--url buf))
             (or egfx-browser--force-spare-prewarm
                 (and (fboundp 'egfx-browser--shell-active-p)
                      (egfx-browser--shell-active-p win))))
    (let* ((sp egfx-browser--spare-webview)
           (cv (plist-get sp :canvas))
           (want-key (egfx-browser--spare-key pname pdir)))
      (if (not (and cv (egfx-live-p cv)
                    (null (car-safe (plist-get sp :owner-cell)))
                    (equal (plist-get sp :key) want-key)))
          (progn
            (egfx-browser--spare-discard)
            nil)
        (setq egfx-browser--spare-webview nil)
        (setcar (plist-get sp :owner-cell) buf)
        (with-current-buffer buf
          (let ((start-z (let ((egfx-browser--store-dir-override pdir))
                           (or (ignore-errors
                                 (egfx-browser--store-site-zoom-get
                                  egfx-browser--start-page-url))
                               1.0))))
            (setq egfx-browser--canvas cv
                  egfx-browser--zoom start-z
                  egfx-browser--last-origin egfx-browser--start-page-url
                  egfx-browser--last-enhance-sig (plist-get sp :enhance-sig)
                  egfx-browser--spare-claimed-ready
                  (and (car (plist-get sp :ready-cell)) t)
                  egfx-browser--spare-claimed-html (plist-get sp :html)
                  egfx-browser--spare-claimed-gen (plist-get sp :data-gen)
                  egfx-browser--inline-html-active t)))
        (egfx-configure cv :z-index 0 :background (nth 7 want-key))
        (egfx-browser--spare-schedule-warm)
        cv))))

(defun egfx-browser--suspend-buffer (buffer)
  "Release native WebView owned by BUFFER and mark it suspended."
  (when (buffer-live-p buffer)
    (when (and egfx-browser--transition-cover
               (eq buffer (plist-get egfx-browser--transition-cover :cover)))
      (egfx-browser--transition-cover-detach-to-owned))
    (when (and egfx-browser--transition-cover
               (eq buffer (plist-get egfx-browser--transition-cover :target)))
      (egfx-browser--transition-cover-clear nil))
    (with-current-buffer buffer
      (when (derived-mode-p 'egfx-browser-mode)
        (egfx-browser--flush-pending-callbacks nil t)
        (setq egfx-browser--hints-state nil
              egfx-browser--reader-active nil
              egfx-browser--clip-engine-ready nil
              egfx-browser--io-bus-ready nil)
        (when (eq (current-buffer) egfx-browser--pip-buffer)
          (egfx-browser-pip-close))
        (let ((dying-cv egfx-browser--canvas)
              (vis-win (get-buffer-window buffer t)))
          (when (and egfx-browser--web-focused dying-cv (egfx-live-p dying-cv))
            (egfx-browser--release-focus-native dying-cv))
          (setq egfx-browser--canvas nil
                egfx-browser--web-focused nil
                egfx-browser--first-paint-pending nil
                egfx-browser--loading nil
                egfx-browser--playing-audio nil
                egfx-browser--suspended t
                egfx-browser--pending-load t
                egfx-browser--manual-suspend-visible (and vis-win t)
                egfx-browser--pending-scroll (cons egfx-browser--scroll-x egfx-browser--scroll-y)
                egfx-browser--pending-checkpoint (egfx-browser--build-restore-checkpoint-json buffer))
          (egfx-with-sync-inhibited
            (when (and dying-cv (egfx-live-p dying-cv))
              (egfx-browser--retire-canvas-for-close dying-cv))
            (egfx-browser--session-mark-dirty t)
            (egfx-browser--render-suspended-notice)
            (egfx-browser--refresh-chrome)
            (when (and vis-win (fboundp 'egfx-browser--shell-sync))
              (egfx-browser--shell-sync t)))
          (egfx-browser--flush-deferred-close-canvases))
        t))))

(defun egfx-browser--mount-in-window (buf win)
  "Mount BUF's native WebView inside live window WIN and dispatch pending load."
  (when (and (buffer-live-p buf) (window-live-p win))
    (with-current-buffer buf
      (cond
       ((and (derived-mode-p 'egfx-browser-mode)
             (null egfx-browser--canvas))
        (let ((inhibit-read-only t))
          (erase-buffer))
        (egfx-with-sync-inhibited
          (let* ((prev-buf egfx-browser--outgoing-window-buffer)
                 (stolen-ocv (egfx-browser--transition-cover-steal-owned-for
                              win prev-buf))
                 (pname (or egfx-browser--profile-name "default"))
                 (pdir (or egfx-browser--profile-dir (egfx-browser--active-profile-dir)))
                 (eff-proxy (or (egfx-browser--client-remote-proxy-for pname)
                                egfx-browser--proxy))
                 (_ (setq egfx-browser--proxy eff-proxy))
                 (scheme (symbol-name (egfx-browser--dark-mode-effective buf)))
                 (bg (and (fboundp 'egfx-browser--canvas-bg-color)
                          (egfx-browser--canvas-bg-color scheme egfx-browser--url)))
                 (cv (egfx-browser--mount-canvas
                      win
                      pdir
                      (lambda (ev) (egfx-browser--handle-native-event buf ev))
                      egfx-browser-download-directory
                      (egfx-browser--effective-file-chooser-style pname)
                      egfx-browser--private
                      egfx-browser--user-agent
                      egfx-browser--proxy
                      scheme
                      (symbol-name (egfx-browser--dark-mode-base buf))
                      (unless egfx-browser--private
                        (let ((egfx-browser--store-dir-override pdir))
                          (ignore-errors (egfx-browser--store-dark-mode-overrides-csv))))
                      bg)))
            (setq egfx-browser--canvas cv
                  egfx-browser--host-window win
                  egfx-browser--pending-load nil
                  egfx-browser--suspended nil
                  egfx-browser--manual-suspend-visible nil
                  egfx-browser--last-active (float-time))
            (if cv
                (progn
                  (egfx-browser--adblock-apply-to-buffer buf)
                  (egfx-browser--enhance-sync-buffer buf nil)
                  (cond
                   (stolen-ocv
                    (egfx-browser--transition-cover-begin-owned
                     stolen-ocv buf win))
                   (t
                    (when-let* ((src (egfx-browser--transition-cover-pick-source
                                      win prev-buf buf)))
                      (egfx-browser--transition-cover-begin src buf win))))
                  (when (and (numberp egfx-browser--zoom)
                             (> (abs (- egfx-browser--zoom 1.0)) 0.01))
                    (egfx-browser--call cv 'set-zoom egfx-browser--zoom))
                  (when egfx-browser--muted
                    (egfx-browser--call cv 'set-muted t))
                  (cond
                   (egfx-browser--pending-html
                    (let ((html (car egfx-browser--pending-html))
                          (base (cdr egfx-browser--pending-html)))
                      (setq egfx-browser--pending-html nil
                            egfx-browser--inline-html-active t)
                      (egfx-browser--call cv 'load-html html base)))
                   ((and (stringp egfx-browser--url)
                         (not (string-empty-p egfx-browser--url)))
                    (egfx-browser--record-navigation egfx-browser--url egfx-browser--title)
                    (egfx-browser--dispatch-canvas-load buf egfx-browser--url))))
              (when stolen-ocv
                (egfx-browser--retire-canvas-for-close stolen-ocv))
              (egfx-browser--render-unavailable-notice egfx-browser--url))
            (egfx-browser--refresh-chrome)
            (when (and (fboundp 'egfx-browser--shell-active-p)
                       (egfx-browser--shell-active-p win)
                       (fboundp 'egfx-browser--shell-sync))
              (egfx-browser--shell-sync t))
            (egfx-browser--tabs-refresh-buffer)
            cv)))))))

(defun egfx-browser--parse-restored-history-json (raw-json current-url title profile-name)
  "Deserialize RAW-JSON into most-recent-first `(:url U :title T)' tab history."
  (let* ((arr (and (stringp raw-json)
                   (not (string-empty-p raw-json))
                   (ignore-errors
                     (json-parse-string raw-json
                                        :object-type 'alist
                                        :array-type 'list
                                        :null-object nil
                                        :false-object nil))))
         (out nil))
    (when (listp arr)
      (dolist (item (reverse arr))
        (let* ((raw-u (cond ((stringp item) item)
                            ((listp item) (alist-get 'url item))
                            (t nil)))
               (ttl (if (listp item) (or (alist-get 'title item) "") ""))
               (u (and (stringp raw-u)
                       (not (string-empty-p raw-u))
                       (not (string= raw-u "about:blank"))
                       (egfx-browser--resolve-remote-loopback-url raw-u profile-name))))
          (when (and u
                     (not (and out (equal (plist-get (car out) :url) u))))
            (push (list :url u :title ttl) out)))))
    (when (and (stringp current-url)
               (not (string-empty-p current-url))
               (not (string= current-url "about:blank")))
      (if (and out (equal (plist-get (car out) :url) current-url))
          (when (and (stringp title) (not (string-empty-p title)))
            (plist-put (car out) :title title))
        (push (list :url current-url :title (or title "")) out)))
    out))

(defun egfx-browser--open-restored-tab (entry background)
  "Create a restored `egfx-browser' buffer from snapshot ENTRY.
When BACKGROUND is non-nil, keep it lazy until first displayed."
  (let* ((url (egfx-browser--normalize-target (plist-get entry :url)))
         (tid (or (plist-get entry :tab-id) (egfx-browser--store-gen-id "tab")))
         (ttl (or (plist-get entry :title) ""))
         (z (float (or (plist-get entry :zoom) 1.0)))
         (pin (and (plist-get entry :pinned) t))
         (priv (and (plist-get entry :private) t))
         (prof (or (plist-get entry :profile) (egfx-browser--active-profile-name)))
         (sx (or (plist-get entry :scroll-x) 0))
         (sy (or (plist-get entry :scroll-y) 0))
         (rat (float (or (plist-get entry :scroll-ratio) 0.0)))
         (muted (and (plist-get entry :muted) t))
         (astate (or (plist-get entry :act-state) "idle"))
         (akind (or (plist-get entry :act-kind) ""))
         (amsg (or (plist-get entry :act-msg) ""))
         (nhuman (and (plist-get entry :need-human) t))
         (hist-raw (or (plist-get entry :history-json) "[]"))
         (drafts (or (plist-get entry :drafts-json) "{}"))
         (mtime (float (or (plist-get entry :media-time) 0.0)))
         (anchor (or (plist-get entry :anchor-json) "{}"))
         (ptid (or (plist-get entry :parent-tab-id) ""))
         (gid (or (plist-get entry :group-id) ""))
         (phome (or (plist-get entry :pinned-home-url) (if pin url "")))
         (earlier (and (not pin) (plist-get entry :archived-earlier) t))
         (lact (float (or (plist-get entry :last-active) (plist-get entry :saved-at) (float-time))))
         (buf (let ((egfx-browser--switching-session t))
                (egfx-browser--create-buffer url nil t priv prof))))
    (with-current-buffer buf
      (let ((restored-hist
             (egfx-browser--parse-restored-history-json
              hist-raw egfx-browser--url ttl prof)))
        (setq egfx-browser--tab-id tid
              egfx-browser--parent-tab-id ptid
              egfx-browser--group-id (if pin "" gid)
              egfx-browser--pinned-home-url (if pin phome "")
              egfx-browser--archived-earlier earlier
              egfx-browser--last-active lact
              egfx-browser--title ttl
              egfx-browser--zoom z
              egfx-browser--pinned pin
              egfx-browser--scroll-x sx
              egfx-browser--scroll-y sy
              egfx-browser--scroll-ratio rat
              egfx-browser--muted muted
              egfx-browser--host-mode "embedded"
              egfx-browser--owner-client ""
              egfx-browser--act-state astate
              egfx-browser--act-kind akind
              egfx-browser--act-msg amsg
              egfx-browser--need-human nhuman
              egfx-browser--tab-history restored-hist
              egfx-browser--virtual-fwd-history nil
              egfx-browser--native-nav-depth 0
              egfx-browser--in-virtual-history nil
              egfx-browser--virtual-nav-in-progress nil
              egfx-browser--last-recorded-url egfx-browser--url
              egfx-browser--can-back (> (length restored-hist) 1)
              egfx-browser--can-forward nil
              egfx-browser--drafts-json drafts
              egfx-browser--media-time mtime
              egfx-browser--anchor-json anchor
              egfx-browser--ckpt-guard-until (if (> sy 24) (+ (float-time) 4.0) 0.0)
              egfx-browser--pending-scroll (when (or (> sx 0) (> sy 0)) (cons sx sy))
              egfx-browser--pending-checkpoint
              (when (or (> sx 0) (> sy 0) (> rat 0.0) (> mtime 0.5)
                        (not (equal drafts "{}")))
                (egfx-browser--build-restore-checkpoint-json buf))))
      (when (> (abs (- z 1.0)) 0.01)
        (setq egfx-browser--last-origin (egfx-browser--origin-of url)))
      (egfx-browser--update-buffer-name)
      (unless background
        (let* ((win (or (egfx-browser--target-browser-window)
                        (selected-window)))
               (prev-buf (and (window-live-p win) (window-buffer win))))
          (egfx-with-sync-inhibited
            (set-window-buffer win buf)
            (select-window win)
            (setq egfx-browser--last-browser-window win)
            (let ((egfx-browser--outgoing-window-buffer prev-buf))
              (egfx-browser--mount-in-window buf win)))
          (egfx-browser--flush-deferred-close-canvases)))
      (egfx-browser--refresh-chrome))
    buf))

(defun egfx-browser--on-window-buffer-change (&optional frame-or-win)
  "Mount any lazy background `egfx-browser' buffer that just became visible."
  (when egfx-browser--live-buffers
    ;; Clear manual-suspend pause once a suspended buffer leaves all windows so
    ;; switching back to it later wakes it automatically.
    (dolist (b (egfx-browser--all-buffers t))
      (when (and (buffer-live-p b) (not (get-buffer-window b t)))
        (with-current-buffer b
          (setq egfx-browser--manual-suspend-visible nil))))
    (let ((wins (cond
                 ((windowp frame-or-win) (list frame-or-win))
                 ((framep frame-or-win) (window-list frame-or-win 'no-minibuf))
                 (t (window-list nil 'no-minibuf)))))
      (dolist (w wins)
        (when (window-live-p w)
          (let ((buf (window-buffer w)))
            (when (memq buf egfx-browser--live-buffers)
              (egfx-browser--sync-window-chrome buf)
              (let ((host (buffer-local-value 'egfx-browser--host-window buf)))
                (when (and (eq w (selected-window))
                           (not (and (window-live-p egfx-browser--last-browser-window)
                                     (not (eq egfx-browser--last-browser-window w))
                                     (eq (window-frame egfx-browser--last-browser-window)
                                         (window-frame w))
                                     (eq (window-buffer egfx-browser--last-browser-window)
                                         buf)))
                           (not (and (window-live-p host)
                                     (not (eq host w))
                                     (eq (window-frame host) (window-frame w))
                                     (eq (window-buffer host) buf))))
                  (setq egfx-browser--last-browser-window w)))
              (with-current-buffer buf
                (setq egfx-browser--last-active (float-time))
                (when egfx-browser--archived-earlier
                  (setq egfx-browser--archived-earlier nil)
                  (egfx-browser--session-mark-dirty))
                (when (and egfx-browser--pending-load
                           (equal (or egfx-browser--host-mode "embedded") "embedded")
                           (null egfx-browser--canvas)
                           (not egfx-browser--manual-suspend-visible))
                  (egfx-browser--mount-in-window buf w)))))))
      (when (fboundp 'egfx-browser--shell-sync-window-mode-lines)
        (egfx-browser--shell-sync-window-mode-lines))
      (when (fboundp 'egfx-browser--shell-sync)
        (egfx-browser--shell-sync))
      (when (egfx-browser--sidebar-open-p)
        (egfx-browser--tabs-schedule-refresh))
      (when (and (window-live-p (selected-window))
                 (with-current-buffer (window-buffer (selected-window))
                   (derived-mode-p 'egfx-browser-mode)))
        (egfx-browser--maybe-schedule-current-echo)))))

(defun egfx-browser--release-focus-native (canvas)
  "Release OS keyboard focus from native WebView CANVAS cleanly back to Emacs."
  (when (and canvas (egfx-live-p canvas))
    (egfx-browser--call canvas 'focus nil)
    (when (fboundp 'egfx-grab-focus)
      (egfx-grab-focus canvas t))))

(defun egfx-browser--on-minibuffer-setup ()
  "Ensure Emacs owns OS keyboard focus whenever a minibuffer activates."
  (when egfx-browser--live-buffers
    (dolist (buf (egfx-browser--all-buffers t))
      (with-current-buffer buf
        (when (and egfx-browser--canvas
                   (egfx-live-p egfx-browser--canvas)
                   (or egfx-browser--web-focused
                       egfx-browser--input-active
                       egfx-browser--widget-active
                       egfx-browser--passthrough
                       (and (get-buffer-window buf t)
                            (egfx-browser--call egfx-browser--canvas 'focused-p))))
          (egfx-browser--release-focus-native egfx-browser--canvas)
          (setq egfx-browser--web-focused nil
                egfx-browser--input-active nil
                egfx-browser--widget-active nil
                egfx-browser--passthrough nil)
          (egfx-browser--refresh-chrome))))))

(defvar egfx-browser--kill-refresh-timer nil
  "Coalesced deferred timer refreshing browser chrome after tab kills.")

(defun egfx-browser--on-kill-buffer ()
  "Record closed tab for undo, release native WebView, and clean hooks."
  (when (and (derived-mode-p 'egfx-browser-mode)
             (not (bound-and-true-p egfx-browser--exiting-emacs)))
    (egfx-browser--tabs-record-closed
     (egfx-browser--buffer-session-entry (current-buffer) nil)))
  (let ((closing-tid egfx-browser--tab-id)
        (closing-owner egfx-browser--owner-client)
        (closing-priv egfx-browser--private))
    (setq egfx-browser--live-buffers (delq (current-buffer) egfx-browser--live-buffers))
    (egfx-browser--tab-unregister (current-buffer))
    (when (and (not closing-priv)
               (not (bound-and-true-p egfx-browser--exiting-emacs)))
      (egfx-browser--session-mark-dirty t)
      (when (and (not egfx-browser--switching-session)
                 (not egfx-browser--client-reconciling)
                 (stringp closing-tid)
                 (equal closing-owner "worker")
                 (egfx-browser--client-connected-p))
        (ignore-errors
          (egfx-browser--client-rpc "tab.close" `(("tab_id" . ,closing-tid)))))))
  (egfx-browser--flush-pending-callbacks nil t)
  (egfx-browser--hints-cancel-local (current-buffer))
  (setq egfx-browser--reader-active nil
        egfx-browser--clip-engine-ready nil
        egfx-browser--io-bus-ready nil
        egfx-browser--input-active nil
        egfx-browser--widget-active nil
        egfx-browser--selection-active nil
        egfx-browser--passthrough nil)
  (when (and egfx-browser--transition-cover
             (eq (current-buffer)
                 (plist-get egfx-browser--transition-cover :cover)))
    (egfx-browser--transition-cover-detach-to-owned))
  (when (and egfx-browser--transition-cover
             (eq (current-buffer)
                 (plist-get egfx-browser--transition-cover :target)))
    (egfx-browser--transition-cover-clear nil))
  (when (eq (current-buffer) egfx-browser--pip-buffer)
    (egfx-browser-pip-close))
  (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
    (ignore-errors (egfx-close egfx-browser--canvas)))
  (setq egfx-browser--canvas nil
        egfx-browser--web-focused nil
        egfx-browser--pending-load nil
        egfx-browser--suspended nil)
  (unless (egfx-browser--all-buffers t)
    (dolist (fr (frame-list))
      (when (and (frame-live-p fr)
                 (plist-get (frame-parameter fr 'egfx-browser-fullscreen-state) :active))
        (let ((prev (plist-get (frame-parameter fr 'egfx-browser-fullscreen-state) :prev-fs)))
          (set-frame-parameter fr 'egfx-browser-fullscreen-state nil)
          (unless noninteractive
            (ignore-errors (set-frame-parameter fr 'fullscreen prev))))))
    (when (fboundp 'egfx-browser--session-toast-close)
      (egfx-browser--session-toast-close))
    (when (fboundp 'egfx-browser--shell-teardown-if-idle)
      (egfx-browser--shell-teardown-if-idle))
    (when (fboundp 'egfx-browser--shell-sync-window-mode-lines)
      (egfx-browser--shell-sync-window-mode-lines))
    (egfx-browser--stop-echo-idle-timer)
    (remove-hook 'minibuffer-setup-hook #'egfx-browser--on-minibuffer-setup)
    (remove-hook 'window-buffer-change-functions #'egfx-browser--on-window-buffer-change))
  (unless (timerp egfx-browser--kill-refresh-timer)
    (setq egfx-browser--kill-refresh-timer
          (run-at-time 0 nil
                       (lambda ()
                         (setq egfx-browser--kill-refresh-timer nil)
                         (egfx-browser--tabs-update-auto-suspend-timer)
                         (egfx-browser--refresh-all-chrome)
                         (egfx-browser--tabs-refresh-buffer))))))

(defun egfx-browser--sync-window-chrome (buf)
  "Suppress text fringes, margins, and Emacs scroll-bars on windows showing BUF."
  (when (buffer-live-p buf)
    (dolist (w (get-buffer-window-list buf nil t))
      (when (window-live-p w)
        (set-window-fringes w 0 0)
        (set-window-margins w nil nil)
        (when (fboundp 'set-window-scroll-bars)
          (set-window-scroll-bars w 0 nil 0 nil))))))

(defun egfx-browser--sync-current-buffer-chrome (&optional _win)
  "Sync zero-fringe/margin/scrollbar chrome for current `egfx-browser-mode' buffer."
  (when (derived-mode-p 'egfx-browser-mode)
    (egfx-browser--sync-window-chrome (current-buffer))))

(defun egfx-browser--disable-modal ()
  "Keep modal prose, line-wrap, fringes, and margins off in `egfx-browser-mode'."
  (when (derived-mode-p 'egfx-browser-mode)
    (when (and (bound-and-true-p auto-modal-mode)
               (fboundp 'auto-modal-mode))
      (auto-modal-mode -1))
    (when (and (bound-and-true-p visual-line-mode)
               (fboundp 'visual-line-mode))
      (visual-line-mode -1))
    (setq-local cursor-type nil
                cursor-in-non-selected-windows nil
                truncate-lines t
                word-wrap nil
                left-fringe-width 0
                right-fringe-width 0
                left-margin-width 0
                right-margin-width 0
                fringe-indicator-alist nil
                fringe-cursor-alist nil
                vertical-scroll-bar nil
                horizontal-scroll-bar nil
                show-trailing-whitespace nil
                tab-line-format nil)
    (egfx-browser--sync-window-chrome (current-buffer))))

(defun egfx-browser--enforce-no-cursor (&optional _win)
  "Keep Emacs buffer cursor hidden behind WebView even if modal modes override it."
  (when (derived-mode-p 'egfx-browser-mode)
    (when (and (bound-and-true-p auto-modal-mode)
               (fboundp 'auto-modal-mode))
      (auto-modal-mode -1))
    (when cursor-type
      (setq-local cursor-type nil))
    (when cursor-in-non-selected-windows
      (setq-local cursor-in-non-selected-windows nil))))

(defun egfx-browser--on-post-command ()
  "Record browser activity, keep cursor hidden, and clear transient echo."
  (when (derived-mode-p 'egfx-browser-mode)
    (setq egfx-browser--last-active (float-time)))
  (egfx-browser--enforce-no-cursor)
  (egfx-browser--maybe-schedule-current-echo))

(define-derived-mode egfx-browser-mode special-mode "Browser"
  "Major mode for native cross-platform WebView browser buffers.
Preserves Emacs `mode-line' by default (customize per-buffer settings such as
hiding `mode-line-format' via `egfx-browser-mode-hook') and provides unified
keyboard browsing: shortcuts work by default while clicking editable page
inputs automatically hands focus and native OS IME to the WebView.  Press `ESC'
or click outside an input to return seamlessly, or press `C-z' for explicit
raw-key passthrough."
  (egfx-browser--disable-modal)
  (setq-local buffer-read-only t)
  (use-local-map (egfx-browser--active-mode-map))
  (setq-local cursor-type nil
              cursor-in-non-selected-windows nil
              left-fringe-width 0
              right-fringe-width 0
              left-margin-width 0
              right-margin-width 0
              fringe-indicator-alist nil
              fringe-cursor-alist nil
              vertical-scroll-bar nil
              horizontal-scroll-bar nil
              show-trailing-whitespace nil
              tab-line-format nil)
  (add-hook 'after-change-major-mode-hook #'egfx-browser--disable-modal 95 t)
  (add-hook 'after-change-major-mode-hook #'egfx-browser--enforce-no-cursor 95 t)
  (add-hook 'window-configuration-change-hook #'egfx-browser--sync-current-buffer-chrome nil t)
  (add-hook 'pre-redisplay-functions #'egfx-browser--enforce-no-cursor nil t)
  (when (fboundp 'egfx-browser--pw-install-buffer-hooks)
    (egfx-browser--pw-install-buffer-hooks))
  (when (fboundp 'egfx-browser--sync-ensure-periodic-timer)
    (egfx-browser--sync-ensure-periodic-timer))
  (setq-local truncate-lines t)
  (setq-local egfx-browser--show-header-line (and egfx-browser-show-chrome t))
  (setq-local header-line-format
              (when (and egfx-browser--show-header-line
                         (not (and (fboundp 'egfx-browser--shell-active-p)
                                   (egfx-browser--shell-active-p))))
                '(:eval (egfx-browser--header-line))))
  (setq-local bookmark-make-record-function #'egfx-browser--bookmark-make-record)
  (setq-local egfx-browser--find-case-sensitive egfx-browser-find-case-sensitive)
  (setq-local egfx-browser--space-id (egfx-browser--active-session))
  (setq-local egfx-browser--last-active (float-time))
  (setq-local egfx-browser--js-callbacks (make-hash-table :test #'eql))
  (setq-local egfx-browser--cookie-callbacks (make-hash-table :test #'eql))
  (setq-local egfx-browser--export-callbacks (make-hash-table :test #'eql))
  (setq-local egfx-browser--source-callbacks (make-hash-table :test #'eql))
  (cl-pushnew (current-buffer) egfx-browser--live-buffers)
  (egfx-browser--tab-register (current-buffer))
  (egfx-browser--apply-chrome-faces (current-buffer))
  (egfx-browser--refresh-all-chrome)
  (egfx-browser--ensure-echo-idle-timer)
  (add-hook 'minibuffer-setup-hook #'egfx-browser--on-minibuffer-setup)
  (add-hook 'window-buffer-change-functions #'egfx-browser--on-window-buffer-change)
  (add-hook 'post-command-hook #'egfx-browser--on-post-command nil t)
  (add-hook 'kill-buffer-hook #'egfx-browser--on-kill-buffer nil t)
  (egfx-browser--tabs-update-auto-suspend-timer))

;; ---------------------------------------------------------------------------
;; Diagnostic & Availability API
;; ---------------------------------------------------------------------------

(defun egfx-browser-available-p (&optional frame)
  "Return non-nil when native WebView hosting is available on FRAME."
  (egfx-browser--native-ready-p frame))

(defun egfx-browser-capabilities (&optional buffer)
  "Return the list of capability symbols supported by the active WebView.
When BUFFER is non-nil (or the current buffer is an `egfx-browser' buffer
with a live native canvas), queries that canvas first; otherwise queries the
loaded native module."
  (let ((buf (or buffer (and (derived-mode-p 'egfx-browser-mode) (current-buffer)))))
    (or (when (and buf (buffer-live-p buf))
          (with-current-buffer buf
            (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
              (let ((raw (ignore-errors (egfx-browser--call egfx-browser--canvas 'capabilities))))
                (and (stringp raw) (egfx-browser--parse-capabilities raw))))))
        (egfx-browser--native-capabilities-list))))

(defvar egfx-browser-memory-auto-index)
(defvar egfx-browser--memory-last-ingest)

(defun egfx-browser-doctor ()
  "Display an interactive diagnostic report for `egfx-browser'.
Return a structured capability plist (`:required' and `:optional' lists
of `(LABEL AVAILABLE REMEDY)') together with detailed browser diagnostics
(`:ready', `:engine', `:capabilities', `:sqlite',
`:egfx-native-container', `:module-loaded', `:module-path',
`:profile-directory', `:download-directory')."
  (interactive)
  (let* ((mod-path (egfx-browser--discover-module-path))
         (mod-loaded (and (egfx-browser--load-module) t))
         (mod-ready (and (egfx-browser--module-ready-p) t))
         (mod-outdated (and (egfx-browser--module-outdated-p) t))
         (engine (egfx-browser--engine-symbol))
         (caps (egfx-browser--native-capabilities-list))
         (sqlite-ok (egfx-browser--store-sqlite-p))
         (gui-ok (and (not noninteractive) (display-graphic-p) t))
         (container-ok (and (egfx-available-p 'native-container) t))
         (toolkit-hint (and (not container-ok) (egfx-browser--linux-toolkit-hint)))
         (kernel-bin (egfx-browser--client-rust-daemon-bin nil nil))
         (host-bin (egfx-browser--client-headless-host-bin nil))
         (broker-info (egfx-browser--client-read-broker-info))
         (kernel-engine
          (or egfx-browser--client-engine
              (and broker-info (alist-get 'engine broker-info))
              (if kernel-bin "rust-kernel (idle)" "python-fallback (idle)")))
         (live-st (when (egfx-browser--client-connected-p)
                    (ignore-errors (egfx-browser--client-rpc-sync "server.status" nil 1.0))))
         (k-runtime-dir (or (and live-st (alist-get 'runtime_dir live-st))
                            (and broker-info (alist-get 'runtime_dir broker-info))))
         (k-store-dir (or (and live-st (alist-get 'store_dir live-st))
                          (and broker-info (alist-get 'store_dir broker-info))))
         (prof-dir (egfx-browser--active-profile-dir))
         (k-store-match (and (stringp k-store-dir) (stringp prof-dir)
                             (equal (file-name-as-directory (file-truename (expand-file-name k-store-dir)))
                                    (file-name-as-directory (file-truename (expand-file-name prof-dir))))))
         (k-mem-docs (and live-st (alist-get 'memory_docs live-st)))
         (k-mem-urls (and live-st (alist-get 'memory_urls live-st)))
         (abuf (egfx-browser--active-browser-buffer))
         (last-ing (and (buffer-live-p abuf)
                        (buffer-local-value 'egfx-browser--memory-last-ingest abuf)))
         (ready (egfx-browser-available-p))
         (required
          (list
           (list "Graphical Emacs frame"
                 gui-ok
                 "Run inside GUI Emacs (macOS WKWebView, Linux WebKitGTK, or Windows WebView2).")
           (list "egfx native-container host"
                 container-ok
                 (or toolkit-hint
                     "Run in GUI Emacs (GTK3 on Linux) and install egfx-core via M-x egfx-install-native or make -C packages/egfx/native."))
           (list "egfx-browser-webview native module"
                 mod-ready
                 "Install the latest GitHub Release via M-x egfx-install-native (do not use legacy etaf.top binaries), or build with make -C apps/egfx-browser/native.")))
         (optional
          (list
           (list "Emacs built-in SQLite"
                 sqlite-ok
                 "Build Emacs 29.1+ with SQLite3 support for persistent history, bookmarks, site settings, and sessions.")
           (list "Rust runtime kernel (egfx-meshd)"
                 (not (null kernel-bin))
                 "Install via M-x egfx-install-native RET egfx-mesh (or M-x egfx-install-update) to enable Quick Actions, Page Memory, Page Watchers, and Background Pages.")
           (list "Headless WebView host (egfx-browser-host)"
                 (not (null host-bin))
                 "Install via M-x egfx-install-native RET egfx-browser-host (or M-x egfx-install-update, or build with make -C apps/egfx-browser/native host) for local 24/7 Keep Alive and --headless tabs.")))
         (info (list :ready ready
                     :required required
                     :optional optional
                     :engine engine
                     :capabilities caps
                     :sqlite sqlite-ok
                     :egfx-native-container container-ok
                     :module-loaded mod-loaded
                     :module-outdated mod-outdated
                     :module-path mod-path
                     :kernel-engine kernel-engine
                     :kernel-binary kernel-bin
                     :kernel-runtime-dir k-runtime-dir
                     :kernel-store-dir k-store-dir
                     :kernel-store-matches-profile k-store-match
                     :memory-docs k-mem-docs
                     :memory-urls k-mem-urls
                     :last-memory-ingest last-ing
                     :headless-host-binary host-bin
                     :active-profile (egfx-browser--active-profile-name)
                     :profile-directory (egfx-browser--active-profile-dir)
                     :adblock-enabled (and egfx-browser-adblock-enabled t)
                     :proxy egfx-browser-proxy
                     :download-directory egfx-browser-download-directory))
         (lines
          (list
           "egfx-browser Diagnostic Report"
           "=============================="
           (format "Status:                 %s" (if ready "ready" "unavailable"))
           (format "WebView engine:         %s" engine)
           (format "Capabilities:           %s"
                   (cond
                    (caps (mapconcat #'symbol-name caps ", "))
                    (mod-outdated
                     "(none; outdated native module detected, run M-x egfx-install-native to update from GitHub Releases)")
                    (t "(none)")))
           (format "Storage backend:        %s (%s)"
                   (if sqlite-ok "sqlite" "memory-fallback")
                   (egfx-browser--store-path))
           (format "Active profile:         %s (%s)"
                   (egfx-browser--active-profile-name)
                   (egfx-browser--active-profile-dir))
           (format "Content blocker:        %s" (if egfx-browser-adblock-enabled "enabled" "disabled"))
           (format "Proxy:                  %s" (or egfx-browser-proxy "system default"))
           (format "egfx native-container:  %s%s"
                   (if container-ok "ready" "unavailable")
                   (if toolkit-hint (format " (%s)" toolkit-hint) ""))
           (format "Module loaded:          %s%s"
                   (if mod-loaded "yes" "no")
                   (cond
                    ((and mod-outdated egfx-browser--module-missing-methods)
                     (format " (OUTDATED; missing: %s; run C-u M-x egfx-install-native and restart Emacs)"
                             (mapconcat (lambda (m) (format "%s" m))
                                        egfx-browser--module-missing-methods ", ")))
                    (mod-outdated
                     " (OUTDATED; run C-u M-x egfx-install-native and restart Emacs)")
                    (t "")))
           (format "Module path:            %s" (or mod-path "(not built)"))
           (format "Runtime kernel:         %s (%s)"
                   kernel-engine
                   (or kernel-bin "not installed; run M-x egfx-install-native RET egfx-mesh"))
           (format "Kernel store:           %s%s"
                   (or k-store-dir "(daemon not connected)")
                   (cond ((not k-store-dir) "")
                         (k-store-match " (matches active profile)")
                         (t (format " (MISMATCH vs active profile %s)" prof-dir))))
           (format "Page Memory:            %s (auto-index: %s%s)"
                   (cond ((numberp k-mem-docs)
                          (format "%d indexed snapshot%s across %d URL%s"
                                  k-mem-docs (if (= k-mem-docs 1) "" "s")
                                  (or k-mem-urls 0) (if (= (or k-mem-urls 0) 1) "" "s")))
                         ((egfx-browser--client-connected-p) "unavailable (python-fallback)")
                         (t "daemon offline (connect via M-x egfx-browser-server-connect)"))
                   (if egfx-browser-memory-auto-index "on" "off")
                   (if last-ing
                       (format ", current tab: %s"
                               (egfx-browser--format-memory-last-ingest last-ing))
                     ""))
           (format "Headless host:          %s"
                   (or host-bin
                       "not installed; run M-x egfx-install-native RET egfx-browser-host"))
           (format "Download directory:     %s" egfx-browser-download-directory))))
    (when (called-interactively-p 'any)
      (if noninteractive
          (princ (concat (mapconcat #'identity lines "\n") "\n"))
        (with-current-buffer (get-buffer-create "*egfx-browser-doctor*")
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (mapconcat #'identity lines "\n") "\n"))
          (special-mode)
          (goto-char (point-min))
          (egfx-browser--display-workspace-buffer (current-buffer) 'report))))
    info))

;; ---------------------------------------------------------------------------
;; Buffer Creation & Navigation API
;; ---------------------------------------------------------------------------

(defun egfx-browser--render-unavailable-notice (url)
  "Insert a clear diagnostic notice when native WebView hosting is unavailable."
  (let ((inhibit-read-only t)
        (pkg-root (directory-file-name
                   (or (egfx-browser--package-root) "apps/egfx-browser")))
        (reason (or egfx-browser--last-mount-error
                    (and (egfx-browser--module-outdated-p)
                         "Loaded egfx-browser-webview module is outdated; run M-x egfx-install-native to update from GitHub Releases")
                    (and (not (egfx-available-p 'native-container))
                         (egfx-browser--linux-toolkit-hint)))))
    (erase-buffer)
    (insert "\n  Native WebView backend is not available in this Emacs session.\n\n")
    (insert (format "  Target URL:  %s\n" (or url "")))
    (insert (format "  Display:     %s\n" (if (display-graphic-p) (window-system) "tty")))
    (insert (format "  Engine:      %s\n" (egfx-browser--engine-symbol)))
    (insert (format "  egfx host:   %s\n" (if (egfx-available-p 'native-container) "ready" "unavailable")))
    (when (and (stringp reason) (not (string-empty-p reason)))
      (insert (format "  Reason:      %s\n" reason)))
    (insert "\n  To enable native browsing:\n")
    (insert "    1. Install prebuilt modules from GitHub Releases: M-x egfx-install-all-native\n")
    (insert (format "       (or build locally: make -C %s/native)\n" pkg-root))
    (insert "    2. Run inside GUI Emacs (macOS WKWebView, Linux GTK3 + WebKitGTK, or Windows WebView2).\n")
    (insert "    3. Run M-x egfx-browser-doctor / M-x egfx-doctor for detailed diagnostics.\n")
    (insert "    4. Press `&' to open this URL in your external browser, or `q' to close.\n")
    (goto-char (point-min))))

(defvar egfx-browser--remote-loopback-cache (make-hash-table :test #'equal)
  "Zero-blocking cache mapping `(PROFILE . ORIGIN)' to forwarded loopback origin.")

(defvar egfx-browser--pending-profile-cookies (make-hash-table :test #'equal)
  "Map expanded `profile-dir' to pre-navigation cookie plists.")

(defvar egfx-browser--inflight-cookie-barriers (make-hash-table :test #'equal)
  "Map expanded `profile-dir' to FIFO load thunks awaiting `set-cookies'.")

(defvar-local egfx-browser--remote-cookie-timer nil
  "Debounce timer pushing changed cookies and storage to remote broker.")

(defvar-local egfx-browser--last-cookie-digest nil
  "MD5 digest of last synced cookie set for this remote browser buffer.")

(defvar-local egfx-browser--last-storage-digest nil
  "MD5 digest of last synced `localStorage' snapshot for this remote buffer.")

(defvar-local egfx-browser--had-nonempty-storage nil
  "Non-nil once this buffer has observed or hydrated non-empty `localStorage'.")

(defun egfx-browser--clear-remote-loopback-cache (&optional profile)
  "Clear cached loopback URL mappings for PROFILE (or all profiles if nil)."
  (if (not profile)
      (clrhash egfx-browser--remote-loopback-cache)
    (let ((drop nil))
      (maphash (lambda (k _v)
                 (when (equal (car k) profile)
                   (push k drop)))
               egfx-browser--remote-loopback-cache)
      (dolist (k drop)
        (remhash k egfx-browser--remote-loopback-cache)))))

(defun egfx-browser--resolve-remote-loopback-url (url &optional profile-name)
  "Ensure local loopback forwarder exists when loading localhost URL in remote tab."
  (let ((prof (or profile-name egfx-browser--profile-name "default")))
    (if (and (stringp url)
             (string-match
              "\\`\\(https?://\\(?:127\\.0\\.0\\.1\\|localhost\\|\\[::1\\]\\)\\(?::[0-9]+\\)?\\)\\(.*\\)\\'"
              url)
             (egfx-browser--client-remote-proxy-for prof))
        (let* ((origin (match-string 1 url))
               (rest (match-string 2 url))
               (key (cons prof origin))
               (cached (gethash key egfx-browser--remote-loopback-cache)))
          (if cached
              (concat cached rest)
            (if (egfx-browser--client-ensure-connected t)
                (let* ((res (ignore-errors
                              (egfx-browser--client-rpc-sync
                               "remote.forward_url"
                               `(("url" . ,origin) ("profile" . ,prof))
                               2.0)))
                       (fwd (or (alist-get 'url res) origin)))
                  (puthash key fwd egfx-browser--remote-loopback-cache)
                  (concat fwd rest))
              url)))
      url)))

(defun egfx-browser--json-key-string (key)
  "Convert parsed JSON object KEY (symbol or string) into a plain string."
  (cond
   ((stringp key) key)
   ((symbolp key) (symbol-name key))
   (t (format "%s" key))))

(defun egfx-browser--stage-remote-profile-cookies (profile-dir raw-cookies)
  "Stage RAW-COOKIES for pre-navigation injection into PROFILE-DIR."
  (let* ((pdir (expand-file-name profile-dir))
         (cks (append raw-cookies nil))
         (plists (egfx-browser--exported-json-cookies-to-plists cks)))
    (when plists
      (puthash pdir plists egfx-browser--pending-profile-cookies))))

(defun egfx-browser--stage-remote-storage-origins (profile-dir origins-obj)
  "Stage remote `localStorage' ORIGINS-OBJ alist/hash-table for PROFILE-DIR."
  (when (and profile-dir origins-obj)
    (let ((pdir (expand-file-name profile-dir))
          (entries nil))
      (cond
       ((hash-table-p origins-obj)
        (maphash (lambda (k v) (push (cons k v) entries)) origins-obj))
       ((listp origins-obj)
        (setq entries origins-obj)))
      (dolist (entry entries)
        (when (consp entry)
          (let ((orig (egfx-browser--json-key-string (car entry)))
                (kv-obj (cdr entry))
                (pairs nil))
            (cond
             ((hash-table-p kv-obj)
              (maphash (lambda (k v)
                         (when (stringp v)
                           (push (cons (egfx-browser--json-key-string k) v) pairs)))
                       kv-obj))
             ((listp kv-obj)
              (dolist (kv kv-obj)
                (when (consp kv)
                  (let ((k (egfx-browser--json-key-string (car kv)))
                        (v (cdr kv)))
                    (when (stringp v)
                      (push (cons k v) pairs)))))))
            (when (and (string-prefix-p "http" orig) pairs)
              (puthash (egfx-browser--import-storage-key pdir orig)
                       (nreverse pairs)
                       egfx-browser--pending-origin-storage)))))
      ;; Refresh `document-start' UserScript bundle on any pre-mounted buffer
      ;; sharing PROFILE-DIR before its initial `load-url' fires.
      (dolist (b (egfx-browser--all-buffers))
        (when (and (buffer-live-p b)
                   (not (buffer-local-value 'egfx-browser--private b))
                   (equal (and (stringp (buffer-local-value 'egfx-browser--profile-dir b))
                               (expand-file-name
                                (buffer-local-value 'egfx-browser--profile-dir b)))
                          pdir)
                   (buffer-local-value 'egfx-browser--canvas b))
          (egfx-browser--enhance-sync-buffer b nil))))))

(defun egfx-browser--run-after-cookie-barrier (buf thunk)
  "Execute THUNK in BUF after committing any staged profile `HttpOnly' cookies."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let ((pdir (and (not egfx-browser--private)
                       (stringp egfx-browser--profile-dir)
                       (expand-file-name egfx-browser--profile-dir))))
        (cond
         ((and pdir (gethash pdir egfx-browser--inflight-cookie-barriers))
          (puthash pdir
                   (append (gethash pdir egfx-browser--inflight-cookie-barriers)
                           (list thunk))
                   egfx-browser--inflight-cookie-barriers))
         ((and pdir (gethash pdir egfx-browser--pending-profile-cookies))
          (let ((ck-plists (gethash pdir egfx-browser--pending-profile-cookies))
                (released nil))
            (remhash pdir egfx-browser--pending-profile-cookies)
            (puthash pdir (list thunk) egfx-browser--inflight-cookie-barriers)
            (let ((release-fn
                   (lambda (&rest _)
                     (unless released
                       (setq released t)
                       (let ((waiters (gethash pdir egfx-browser--inflight-cookie-barriers)))
                         (remhash pdir egfx-browser--inflight-cookie-barriers)
                         (dolist (fn waiters)
                           (ignore-errors (funcall fn))))))))
              (run-at-time 0.6 nil release-fn)
              (condition-case nil
                  (egfx-browser--import-inject buf ck-plists nil nil release-fn nil)
                (error (funcall release-fn))))))
         (t
          (funcall thunk)))))))

(defun egfx-browser--stamp-mesh-identity (buf canonical-url transport-url &optional mount-prefix mesh-dir-prefix title)
  "Attach `mesh://' CANONICAL-URL and optional directory mount prefixes to BUF."
  (when (and (buffer-live-p buf)
             (stringp canonical-url)
             (not (string-empty-p canonical-url)))
    (with-current-buffer buf
      (setq egfx-browser--logical-url canonical-url
            egfx-browser--logical-transport-url transport-url
            egfx-browser--logical-mount
            (if (and (stringp mount-prefix) (not (string-empty-p mount-prefix))
                     (stringp mesh-dir-prefix) (not (string-empty-p mesh-dir-prefix)))
                (cons mount-prefix mesh-dir-prefix)
              nil))
      (when (and (stringp title) (not (string-empty-p title))
                 (string-empty-p (or egfx-browser--title "")))
        (setq egfx-browser--title title)
        (egfx-browser--update-buffer-name)))))

(defun egfx-browser--resolve-mesh-url-for-buffer (buf mesh-url)
  "Resolve canonical `mesh://' MESH-URL into a loadable URL for BUF."
  (if-let* ((parsed (egfx-browser--parse-mesh-uri mesh-url)))
      (let* ((host (car parsed))
             (rpath (cdr parsed))
             (canon (egfx-browser--format-mesh-uri host rpath)))
        (cond
         ((functionp egfx-browser--mesh-url-resolver)
          (let* ((pl (funcall egfx-browser--mesh-url-resolver host rpath buf))
                 (tu (or (plist-get pl :url) canon))
                 (cu (or (plist-get pl :canonical-url) canon)))
            (egfx-browser--stamp-mesh-identity
             buf cu tu (plist-get pl :mount-prefix) (plist-get pl :mesh-dir-prefix)
             (plist-get pl :title))
            tu))
         ((member host '("local" "localhost" "127.0.0.1"))
          (let ((tu (egfx-browser--file-to-url rpath)))
            (egfx-browser--stamp-mesh-identity buf canon tu)
            tu))
         (t
          (egfx-browser-server-connect)
          (when (fboundp 'egfx-browser--resolve-remote-for-node)
            (ignore-errors (egfx-browser--resolve-remote-for-node host)))
          (let* ((res (condition-case nil
                          (egfx-browser--client-rpc-sync
                           "remote.open_file"
                           `(("host" . ,host)
                             ("remote_path" . ,rpath)
                             ("open_tab" . :json-false))
                           12.0)
                        (error
                         (egfx-browser--client-rpc-sync
                          "bridge.show"
                          `(("node" . ,host)
                            ("target" . ,rpath)
                            ("title" . ,rpath))
                          12.0))))
                 (tu (or (alist-get 'url res) ""))
                 (cu (let ((c (alist-get 'canonical_url res)))
                       (if (and (stringp c) (not (string-empty-p c))) c canon))))
            (when (string-empty-p tu)
              (signal 'egfx-browser-error
                      (list (format "Failed to resolve remote Mesh file: %s" canon))))
            (egfx-browser--stamp-mesh-identity
             buf cu tu
             (alist-get 'mount_prefix res)
             (alist-get 'mesh_dir_prefix res)
             (alist-get 'title res))
            tu))))
    mesh-url))

(defun egfx-browser--apply-site-policy (buf &optional url from-nav-changed)
  "Apply Tier-2 per-site User-Agent and auto-passthrough policy to BUF for URL.
Returns plist `(:user-agent EFF-UA :passthrough AUTO-PASS)'."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let* ((u (or url egfx-browser--url ""))
             (eff-ua (egfx-browser--effective-site-user-agent
                      u egfx-browser--profile-dir egfx-browser--private
                      egfx-browser--user-agent-tab-override))
             (auto-pass (egfx-browser--effective-site-passthrough-p
                         u egfx-browser--profile-dir egfx-browser--private)))
        (setq egfx-browser--user-agent eff-ua)
        (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas)
                   (or (eq egfx-browser--applied-canvas-ua :unset)
                       (not (equal eff-ua egfx-browser--applied-canvas-ua))))
          (let ((prev-ua egfx-browser--applied-canvas-ua))
            (setq egfx-browser--applied-canvas-ua eff-ua)
            (egfx-browser--call egfx-browser--canvas 'set-user-agent eff-ua)
            (when (and from-nav-changed
                       (not (eq prev-ua :unset))
                       (not (equal egfx-browser--ua-resync-url u))
                       (string-match-p "\\`https?://" u))
              (setq egfx-browser--ua-resync-url u)
              (run-at-time
               0 nil
               (lambda (b target-u)
                 (when (buffer-live-p b)
                   (with-current-buffer b
                     (when (and egfx-browser--canvas
                                (egfx-live-p egfx-browser--canvas)
                                (equal egfx-browser--url target-u))
                       (egfx-browser--call egfx-browser--canvas 'reload t)))))
               buf u))))
        (list :user-agent eff-ua :passthrough auto-pass)))))

(defun egfx-browser--dispatch-canvas-load (buf &optional target-url)
  "Load TARGET-URL natively in BUF's WebView after cookie and storage preload.
Commits remote `HttpOnly' cookies into `WKHTTPCookieStore', resolves canonical
`mesh://<host>/<path>' targets dynamically to live loopback static mounts,
applies Tier-2 per-site User-Agent and auto-passthrough policies, and refreshes
`document-start' `localStorage'/`sessionStorage' preload scripts before the
first HTTP request leaves WebKit."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let* ((raw-url (or target-url egfx-browser--url))
             (url (if (egfx-browser--parse-mesh-uri raw-url)
                      (let ((resolved (egfx-browser--resolve-mesh-url-for-buffer buf raw-url)))
                        (setq egfx-browser--url resolved)
                        resolved)
                    raw-url))
             (pol (egfx-browser--apply-site-policy buf url nil))
             (auto-pass (plist-get pol :passthrough)))
        (when auto-pass
          (setq egfx-browser--passthrough t))
        (if (egfx-browser--start-page-url-p url)
            (egfx-browser--start-page-load-in-buffer buf)
          (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
            (egfx-browser--run-after-cookie-barrier
             buf
             (lambda ()
               (when (buffer-live-p buf)
                 (with-current-buffer buf
                   (when (and egfx-browser--canvas
                              (egfx-live-p egfx-browser--canvas)
                              (stringp url)
                              (not (string-empty-p url)))
                     (egfx-browser--apply-site-policy buf url nil)
                     (when (> (hash-table-count egfx-browser--pending-origin-storage) 0)
                       (egfx-browser--enhance-sync-buffer buf nil))
                     (setq egfx-browser--inline-html-active nil
                           egfx-browser--ua-resync-url url)
                     (egfx-browser--call egfx-browser--canvas 'load-url url)
                     (when (and auto-pass
                                (not noninteractive)
                                (not (active-minibuffer-window))
                                (eq (selected-window) (get-buffer-window buf)))
                       (ignore-errors (egfx-browser-focus-web))))))))))))))

(defconst egfx-browser--capture-local-storage-js
  "(function(){try{if(!location||!/^https?:$/.test(location.protocol))return \"\";var o={},ks=Object.keys(localStorage);for(var i=0;i<ks.length&&i<128;i++){var k=ks[i],v=localStorage.getItem(k);if(typeof v===\"string\"&&v.length<=32768&&k.indexOf(\"__egfx_ss__:\")!==0&&k.indexOf(\"__egfx_\")!==0)o[k]=v;}try{var sks=Object.keys(sessionStorage);for(var j=0;j<sks.length&&j<64;j++){var sk=sks[j],sv=sessionStorage.getItem(sk);if(typeof sv===\"string\"&&sv.length<=32768&&sk.indexOf(\"__egfx_\")!==0)o[\"__egfx_ss__:\"+sk]=sv;}}catch(e2){}return JSON.stringify({origin:location.origin,items:o});}catch(e){return \"\";}})();"
  "JavaScript returning `{origin, items}' JSON for web storage.")

(defun egfx-browser--push-remote-auth-for-buffer (buf &optional on-done)
  "Export and delta-push cookies and `localStorage' for remote-profile BUF.
Calls optional ON-DONE with no arguments when both async probes complete."
  (if (not (and (buffer-live-p buf)
                (not (buffer-local-value 'egfx-browser--private buf))
                (egfx-browser--client-connected-p)))
      (when on-done (funcall on-done))
    (with-current-buffer buf
      (let* ((prof egfx-browser--profile-name)
             (pdir (and (stringp egfx-browser--profile-dir)
                        (expand-file-name egfx-browser--profile-dir)))
             (sid (egfx-browser--active-session))
             (dom (or (and (stringp egfx-browser--url)
                           (egfx-browser--store-host-of-url egfx-browser--url))
                      ""))
             (root (if (string-empty-p dom) "" (egfx-browser--privacy-root-domain dom))))
        (if (or (not (egfx-browser--client-remote-proxy-for prof sid))
                (null egfx-browser--canvas)
                (not (egfx-live-p egfx-browser--canvas))
                (and pdir
                     (or (gethash pdir egfx-browser--pending-profile-cookies)
                         (gethash pdir egfx-browser--inflight-cookie-barriers))))
            (when on-done (funcall on-done))
          (let ((pending 2))
            (cl-labels ((step-done ()
                          (setq pending (1- pending))
                          (when (and (<= pending 0) on-done)
                            (funcall on-done))))
              (egfx-browser--export-buffer-cookies-async
               buf
               (lambda (cookies)
                 (unwind-protect
                     (when (and (buffer-live-p buf) (or cookies (not (string-empty-p root))))
                       (let* ((vec (vconcat cookies))
                              (act-doms (if (string-empty-p root) [] (vector root)))
                              (dig (md5 (concat root ":" (json-encode vec)))))
                         (with-current-buffer buf
                           (unless (equal dig egfx-browser--last-cookie-digest)
                             (setq egfx-browser--last-cookie-digest dig)
                             (egfx-browser--client-rpc
                              "remote.push_cookies"
                              `(("session_id" . ,sid)
                                ("profile" . ,prof)
                                ("active_domains" . ,act-doms)
                                ("cookies" . ,vec)))))))
                   (step-done)))
               t)
              (if (not (and (stringp egfx-browser--url)
                            (string-match-p "\\`https?://" egfx-browser--url)))
                  (step-done)
                (egfx-browser-eval-js
                 egfx-browser--capture-local-storage-js
                 (lambda (ok raw)
                   (unwind-protect
                       (when (and ok (stringp raw) (not (string-empty-p raw))
                                  (buffer-live-p buf))
                         (let* ((parsed (ignore-errors
                                          (json-parse-string raw :object-type 'hash-table)))
                                (orig (and (hash-table-p parsed) (gethash "origin" parsed)))
                                (items (and (hash-table-p parsed) (gethash "items" parsed))))
                           (when (and (stringp orig)
                                      (string-prefix-p "http" orig)
                                      (hash-table-p items))
                             (let* ((cnt (hash-table-count items))
                                    (dig (md5 raw)))
                               (with-current-buffer buf
                                 (when (and (not (equal dig egfx-browser--last-storage-digest))
                                            (or (> cnt 0) egfx-browser--had-nonempty-storage))
                                   (setq egfx-browser--last-storage-digest dig)
                                   (when (> cnt 0)
                                     (setq egfx-browser--had-nonempty-storage t))
                                   (egfx-browser--client-rpc
                                    "remote.push_storage"
                                    `(("session_id" . ,sid)
                                      ("profile" . ,prof)
                                      ("origin" . ,orig)
                                      ("items" . ,items)
                                      ("allow_empty" . ,(if (= cnt 0) t :json-false))))))))))
                     (step-done))))))))))))

(defun egfx-browser--schedule-remote-cookie-push (buffer)
  "Export and delta-push changed cookies and web storage for BUFFER."
  (when (and (buffer-live-p buffer)
             (not (buffer-local-value 'egfx-browser--private buffer))
             (egfx-browser--client-connected-p))
    (with-current-buffer buffer
      (when (egfx-browser--client-remote-proxy-for
             egfx-browser--profile-name (egfx-browser--active-session))
        (when (timerp egfx-browser--remote-cookie-timer)
          (cancel-timer egfx-browser--remote-cookie-timer))
        (setq egfx-browser--remote-cookie-timer
              (run-at-time
               0.35 nil
               (lambda (buf)
                 (when (buffer-live-p buf)
                   (with-current-buffer buf
                     (setq egfx-browser--remote-cookie-timer nil))
                   (egfx-browser--push-remote-auth-for-buffer buf)))
               buffer))))))

(defun egfx-browser--flush-remote-auth-sync (&optional max-wait only-buffer)
  "Flush pending cookies and storage for remote buffers before close/exit.
Waits up to MAX-WAIT seconds (default 0.25s; 0ms when no remote buffer)."
  (when (and (not noninteractive)
             (egfx-browser--client-connected-p))
    (let* ((sid (egfx-browser--active-session))
           (cands (if (bufferp only-buffer)
                      (and (buffer-live-p only-buffer) (list only-buffer))
                    (egfx-browser--all-buffers)))
           (targets
            (cl-remove-if-not
             (lambda (b)
               (and (buffer-live-p b)
                    (with-current-buffer b
                      (and (not egfx-browser--private)
                           egfx-browser--canvas
                           (egfx-live-p egfx-browser--canvas)
                           (egfx-browser--client-remote-proxy-for
                            egfx-browser--profile-name sid)))))
             cands)))
      (when targets
        (let ((rem (length targets))
              (deadline (+ (float-time) (or max-wait 0.25))))
          (dolist (b targets)
            (with-current-buffer b
              (when (timerp egfx-browser--remote-cookie-timer)
                (cancel-timer egfx-browser--remote-cookie-timer)
                (setq egfx-browser--remote-cookie-timer nil)))
            (egfx-browser--push-remote-auth-for-buffer
             b (lambda () (setq rem (1- rem)))))
          (while (and (> rem 0) (< (float-time) deadline))
            (accept-process-output nil 0.015)))))))

(defun egfx-browser--apply-remote-cookies-event (data)
  "Inject live cookie updates pushed via `remote.cookies' DATA into remote profile."
  (let* ((prof (alist-get 'profile data))
         (raw-cks (append (alist-get 'cookies data) nil))
         (plists (egfx-browser--exported-json-cookies-to-plists raw-cks)))
    (when (and (stringp prof) plists)
      (let* ((ser (json-encode (vconcat raw-cks)))
             (dig (md5 ser))
             (target-buf
              (cl-find-if
               (lambda (b)
                 (and (buffer-live-p b)
                      (equal (buffer-local-value 'egfx-browser--profile-name b) prof)
                      (buffer-local-value 'egfx-browser--canvas b)))
               (egfx-browser--all-buffers))))
        (if (buffer-live-p target-buf)
            (with-current-buffer target-buf
              (unless (equal dig egfx-browser--last-cookie-digest)
                (setq egfx-browser--last-cookie-digest dig)
                (egfx-browser--import-inject target-buf plists nil nil #'ignore nil)))
          (egfx-browser--stage-remote-profile-cookies
           (egfx-browser--profile-dir-for prof) raw-cks))))))

(defun egfx-browser--apply-remote-storage-event (data)
  "Stage and hydrate `localStorage' updates pushed via `remote.storage' DATA."
  (let* ((prof (alist-get 'profile data))
         (origins (alist-get 'origins data)))
    (when (and (stringp prof) origins)
      (let ((pdir (egfx-browser--profile-dir-for prof)))
        (egfx-browser--stage-remote-storage-origins pdir origins)
        (dolist (b (egfx-browser--all-buffers))
          (when (and (buffer-live-p b)
                     (equal (buffer-local-value 'egfx-browser--profile-name b) prof)
                     (buffer-local-value 'egfx-browser--canvas b))
            (with-current-buffer b
              (setq egfx-browser--had-nonempty-storage t)
              (egfx-browser--import-maybe-hydrate-origin b egfx-browser--url))))))))

(defun egfx-browser--create-buffer (initial-url other-window &optional background private profile-name parent-buffer)
  "Create and mount a new `egfx-browser-mode' buffer for INITIAL-URL.
When BACKGROUND is non-nil, create a lazy buffer without switching windows.
When PRIVATE is non-nil, mount an ephemeral incognito WebView.
PROFILE-NAME selects the isolated profile (defaults to active profile).
Optional PARENT-BUFFER places the new tab adjacent to its parent tab."
  (egfx-browser--prefs-ensure-hydrated)
  (unless private
    (egfx-browser--maybe-follow-project-space))
  (let* ((first-tab-p (and (not private)
                           (not egfx-browser--startup-session-checked)
                           (not noninteractive)
                           egfx-browser-restore-session-on-startup
                           (null (egfx-browser--all-buffers))))
         (pname (or (and (stringp profile-name)
                         (not (string-empty-p (string-trim profile-name)))
                         (string-trim profile-name))
                    (egfx-browser--active-profile-name)))
         (pdir (let ((d (egfx-browser--profile-dir-for pname)))
                 (unless (string= pname "default")
                   (ignore-errors (make-directory d t)))
                 d))
         (buf (generate-new-buffer
               (format "*Browser%s: %s*"
                       (if private " (Private)" "")
                       (egfx-browser--short-host initial-url))))
         (win nil))
    ;; Initialize `egfx-browser-mode' and buffer metadata BEFORE displaying BUF
    ;; in any window, and coalesce window switch + canvas mount inside a single
    ;; `egfx-with-sync-inhibited' pass so the EGAF GPU chrome and outgoing tab
    ;; never hide momentarily (exposing the underlying Emacs buffer).
    (with-current-buffer buf
      (egfx-browser-mode)
      (when (and (bufferp parent-buffer) (buffer-live-p parent-buffer))
        (egfx-browser--tab-unregister buf)
        (egfx-browser--tab-register buf parent-buffer))
      (egfx-browser--ensure-tab-id buf)
      (let* ((resolved-u (egfx-browser--resolve-remote-loopback-url
                          (or initial-url "") pname))
             (is-start (egfx-browser--start-page-url-p resolved-u))
             (init-ua (egfx-browser--effective-site-user-agent
                       resolved-u pdir private nil))
             (init-pass (egfx-browser--effective-site-passthrough-p
                         resolved-u pdir private)))
        (when (egfx-browser--parse-mesh-uri resolved-u)
          (setq egfx-browser--logical-url resolved-u))
        (setq egfx-browser--url resolved-u
              egfx-browser--title (if is-start egfx-browser--start-page-title "")
              egfx-browser--inline-html-active is-start
              egfx-browser--zoom 1.0
              egfx-browser--private (and private t)
              egfx-browser--profile-name pname
              egfx-browser--profile-dir pdir
              egfx-browser--user-agent init-ua
              egfx-browser--applied-canvas-ua init-ua
              egfx-browser--passthrough init-pass
              egfx-browser--proxy (or (egfx-browser--client-remote-proxy-for pname)
                                      egfx-browser-proxy))
        (when is-start
          (egfx-browser--update-buffer-name))))
    (if background
        (with-current-buffer buf
          (setq egfx-browser--pending-load t)
          (egfx-browser--refresh-chrome))
      (egfx-with-sync-inhibited
        (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)
          (egfx-browser-focus-emacs))
        (when (and (not other-window)
                   (eq (selected-window) (egfx-browser--sidebar-window)))
          (let ((bw (egfx-browser--target-browser-window)))
            (when (window-live-p bw)
              (select-window bw))))
        (let* ((target-win (unless other-window (selected-window)))
               (prev-buf (and (window-live-p target-win)
                              (window-buffer target-win)))
               (stolen-ocv (and (not other-window)
                                (window-live-p target-win)
                                (egfx-browser--transition-cover-steal-owned-for
                                 target-win prev-buf))))
          (setq win (if other-window
                        (display-buffer buf '(display-buffer-pop-up-window))
                      (progn
                        (switch-to-buffer buf)
                        (selected-window))))
          (when (and (window-live-p win) (eq win (selected-window)))
            (setq egfx-browser--last-browser-window win))
          (with-current-buffer buf
            (setq egfx-browser--host-window win)
            (let* ((claimed-cv (and (not other-window)
                                    (egfx-browser--spare-claim buf win pname pdir)))
                   (cv (or claimed-cv
                           (let* ((scheme (symbol-name
                                           (egfx-browser--dark-mode-effective buf)))
                                  (bg (and (fboundp 'egfx-browser--canvas-bg-color)
                                           (egfx-browser--canvas-bg-color
                                            scheme egfx-browser--url))))
                             (egfx-browser--mount-canvas
                              win
                              pdir
                              (lambda (ev) (egfx-browser--handle-native-event buf ev))
                              egfx-browser-download-directory
                              (egfx-browser--effective-file-chooser-style pname)
                              egfx-browser--private
                              egfx-browser--user-agent
                              egfx-browser--proxy
                              scheme
                              (symbol-name (egfx-browser--dark-mode-base buf))
                              (unless egfx-browser--private
                                (let ((egfx-browser--store-dir-override pdir))
                                  (ignore-errors
                                    (egfx-browser--store-dark-mode-overrides-csv))))
                              bg)))))
              (setq egfx-browser--canvas cv)
              (if cv
                  (progn
                    (unless claimed-cv
                      (egfx-browser--adblock-apply-to-buffer buf)
                      (egfx-browser--enhance-sync-buffer buf nil))
                    (if (and claimed-cv egfx-browser--spare-claimed-ready)
                        (progn
                          (when stolen-ocv
                            (egfx-browser--retire-canvas-for-close stolen-ocv))
                          (egfx-browser--transition-cover-clear nil))
                      (if stolen-ocv
                          (egfx-browser--transition-cover-begin-owned
                           stolen-ocv buf win)
                        (when-let* ((src (and (not other-window)
                                              (egfx-browser--transition-cover-pick-source
                                               win prev-buf buf))))
                          (egfx-browser--transition-cover-begin src buf win)))))
                (when stolen-ocv
                  (egfx-browser--retire-canvas-for-close stolen-ocv))
                (egfx-browser--transition-cover-clear nil)
                (egfx-browser--render-unavailable-notice initial-url)))
            (egfx-browser--refresh-chrome)
            (when (and (fboundp 'egfx-browser--shell-active-p)
                       (egfx-browser--shell-active-p win)
                       (fboundp 'egfx-browser--shell-sync))
              (egfx-browser--shell-sync t))))))
    (egfx-browser--tabs-refresh-buffer)
    (when first-tab-p
      (egfx-browser--on-first-tab-opened buf))
    (unless private
      (unless egfx-browser--switching-session
        (egfx-browser--butler-reconcile-auto-stacks buf parent-buffer))
      (when (fboundp 'egfx-browser--client-ensure-watch-timer)
        (egfx-browser--client-ensure-watch-timer))
      (when (fboundp 'egfx-browser--client-maybe-auto-connect)
        (egfx-browser--client-maybe-auto-connect))
      (egfx-browser--session-mark-dirty t))
    buf))

(cl-defun egfx-browser--open-with-options (url-or-query &key other-window background private profile-name parent-buffer)
  "Open URL-OR-QUERY with explicit privacy, profile, and placement options."
  (let* ((target (if (and (consp url-or-query) (eq (car url-or-query) 'buffer))
                     (if (buffer-live-p (cdr url-or-query))
                         (plist-get (egfx-browser-state (cdr url-or-query)) :url)
                       egfx-browser-home-url)
                   url-or-query))
         (url (egfx-browser--normalize-target target))
         (buf nil))
    (egfx-with-sync-inhibited
      (setq buf (egfx-browser--create-buffer url other-window background private profile-name parent-buffer))
      (unless background
        (with-current-buffer buf
          (setq egfx-browser--last-typed-url url)
          (egfx-browser--record-navigation egfx-browser--url "" t)
          (egfx-browser--dispatch-canvas-load buf egfx-browser--url))))
    (egfx-browser--flush-deferred-close-canvases)
    buf))

(defun egfx-browser-open-private (&optional url-or-query other-window)
  "Open URL-OR-QUERY in a new ephemeral private (incognito) browser buffer.
Private buffers use non-persistent OS WebView storage and never record
history, per-origin zoom, site permissions, downloads, undo-close, or
sessions into SQLite."
  (interactive
   (let ((history-add-new-input nil))
     (list (read-string "Private URL or search: " nil nil egfx-browser-home-url)
           current-prefix-arg)))
  (egfx-browser--open-with-options url-or-query
                                   :other-window other-window
                                   :private t))

(defun egfx-browser (&optional new-tab)
  "Open or switch to `egfx-browser' directly without prompting for a URL.
When browser tabs are already open and NEW-TAB is nil, switch to the most
recently active browser tab (selecting its window if already visible on the
current frame).  When no browser tabs are open yet, restore the saved
session automatically if `egfx-browser-restore-session-on-startup' is
`auto'; otherwise open `egfx-browser-home-url' directly without prompting.
With prefix argument NEW-TAB (`C-u'), always open a fresh tab at
`egfx-browser-home-url'."
  (interactive "P")
  (egfx-browser--maybe-follow-project-space)
  (let* ((existing (and (not new-tab) (egfx-browser--active-browser-buffer)))
         (restored (and (not new-tab)
                        (not (buffer-live-p existing))
                        (null (egfx-browser--all-buffers))
                        (egfx-browser--maybe-restore-startup-session
                         (called-interactively-p 'any)))))
    (cond
     ((buffer-live-p existing)
      (let ((win (get-buffer-window existing (selected-frame))))
        (if (window-live-p win)
            (select-window win)
          (switch-to-buffer existing)))
      (setq egfx-browser--last-browser-window (selected-window))
      existing)
     (restored
      (or (egfx-browser--active-browser-buffer)
          (car restored)))
     (t
      (egfx-browser--open-with-options egfx-browser-home-url)))))

(defun egfx-browser-open (&optional url-or-query other-window)
  "Open URL-OR-QUERY in a new native `egfx-browser' buffer and return it.
When `egfx-browser-restore-session-on-startup' is `auto' and no browser tabs
are open yet, restores the saved \"default\" session immediately; in `ask'
mode, opening the first page through any entry point shows a non-blocking
top-right popup to restore it.  Selecting an already-open tab switches to it
directly.  When URL-OR-QUERY is nil or empty, opens `egfx-browser-home-url'."
  (interactive
   (if-let* ((restored (egfx-browser--maybe-restore-startup-session t)))
       (list (cons 'restored restored) current-prefix-arg)
     (cond
      ((and (not noninteractive)
            (not current-prefix-arg)
            (fboundp 'egfx-browser--shell-active-p)
            (egfx-browser--shell-active-p))
       (cond
        ((and (eq egfx-browser-keymap-style 'vimium)
              (eq last-command-event ?O))
         (if (and (not (eq egfx-browser-omnibar-style 'minibuffer))
                  (fboundp 'egfx-browser--hub-egaf-open))
             (progn
               (egfx-browser--hub-egaf-open 'all)
               (list 'hub-opened nil))
           (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)
             (egfx-browser-focus-emacs))
           (list (egfx-browser--omnibar-read "Open URL, bookmark, history, or search: "
                                             nil t egfx-browser-home-url)
                 nil)))
        (t
         (list egfx-browser-home-url nil))))
      (t
       (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)
         (egfx-browser-focus-emacs))
       (list (egfx-browser--omnibar-read "Open URL, bookmark, history, or search: "
                                         nil t egfx-browser-home-url)
             current-prefix-arg)))))
  (cond
   ((eq url-or-query 'hub-opened)
    (egfx-browser--active-browser-buffer))
   ((and (consp url-or-query) (eq (car url-or-query) 'restored))
    (or (egfx-browser--active-browser-buffer)
        (car (cdr url-or-query))))
   ((and (consp url-or-query) (eq (car url-or-query) 'buffer)
         (buffer-live-p (cdr url-or-query)))
    (let ((buf (cdr url-or-query)))
      (if other-window
          (pop-to-buffer buf)
        (switch-to-buffer buf))
      buf))
   ((and (consp url-or-query) (eq (car url-or-query) 'remote-port))
    (let* ((rp (cdr url-or-query))
           (rsid (plist-get rp :session-id))
           (rprof (plist-get rp :profile))
           (rurl (plist-get rp :url)))
      (when (and (stringp rsid) (not (string-empty-p rsid))
                 (not (equal rsid (egfx-browser--active-session))))
        (ignore-errors (egfx-browser-session-switch rsid)))
      (egfx-browser--open-with-options rurl
                                       :other-window other-window
                                       :profile-name rprof)))
   (t
    (let* ((url (egfx-browser--normalize-target url-or-query))
           (buf nil))
      (egfx-with-sync-inhibited
        (setq buf (egfx-browser--create-buffer url other-window nil))
        (with-current-buffer buf
          (setq egfx-browser--last-typed-url url)
          (egfx-browser--record-navigation egfx-browser--url "" t)
          (egfx-browser--dispatch-canvas-load buf egfx-browser--url)))
      buf))))

(defun egfx-browser-open-file (file &optional other-window)
  "Open local FILE (PDF, HTML, image, text, etc.) in a new `egfx-browser' buffer.
With prefix argument OTHER-WINDOW, display the browser buffer in another window."
  (interactive
   (list (read-file-name "Open local file in egfx-browser: " nil nil t)
         current-prefix-arg))
  (let ((expanded (expand-file-name file)))
    (unless (file-exists-p expanded)
      (user-error "Local file does not exist: %s" file))
    (egfx-browser-open (egfx-browser--file-to-url expanded) other-window)))

(defun egfx-browser-open-background (url-or-query)
  "Open URL-OR-QUERY in a new lazy background `egfx-browser' buffer and return it.
The buffer stays undisplayed and mounts its native WebView lazily when first
selected in a window."
  (interactive
   (list (egfx-browser--omnibar-read "Open in background (URL, bookmark, or search): "
                                     nil nil egfx-browser-home-url)))
  (let* ((target (if (and (consp url-or-query) (eq (car url-or-query) 'buffer))
                     (if (buffer-live-p (cdr url-or-query))
                         (plist-get (egfx-browser-state (cdr url-or-query)) :url)
                       egfx-browser-home-url)
                   url-or-query))
         (url (egfx-browser--normalize-target target))
         (buf (egfx-browser--create-buffer url nil t)))
    (when (called-interactively-p 'any)
      (message "Opened in background: %s" (buffer-name buf)))
    buf))

(cl-defun egfx-browser-open-html (html &key (title nil) (base-url nil) (other-window nil))
  "Open raw HTML string in a new native `egfx-browser' buffer and return it.
Optional TITLE initializes the buffer title, BASE-URL resolves relative
assets, and OTHER-WINDOW displays in another window."
  (unless (stringp html)
    (signal 'egfx-browser-error (list (format "Expected HTML string: %S" html))))
  (let* ((url (or base-url "about:blank"))
         (buf (egfx-browser--create-buffer url other-window nil)))
    (with-current-buffer buf
      (when (and (stringp title) (not (string-empty-p title)))
        (setq egfx-browser--title title)
        (egfx-browser--update-buffer-name))
      (when egfx-browser--canvas
        (setq egfx-browser--inline-html-active t)
        (egfx-browser--call egfx-browser--canvas 'load-html html base-url))
      (egfx-browser--refresh-chrome))
    buf))

(defun egfx-browser-goto (url-or-query)
  "Navigate the current `egfx-browser' buffer to URL-OR-QUERY."
  (interactive
   (progn
     (egfx-browser--ensure-buffer)
     (if (and (not noninteractive)
              (not current-prefix-arg)
              (not (eq egfx-browser-omnibar-style 'minibuffer))
              (fboundp 'egfx-browser--shell-active-p)
              (egfx-browser--shell-active-p)
              (fboundp 'egfx-browser--hub-egaf-open))
         (list 'hub-goto)
       (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)
         (egfx-browser-focus-emacs))
       (let ((history-add-new-input (not egfx-browser--private)))
         (list (egfx-browser--omnibar-read "Go to URL, bookmark, history, or search: "
                                           nil t))))))
  (cond
   ((eq url-or-query 'hub-goto)
    (egfx-browser--hub-egaf-open 'all :in-current-tab t)
    egfx-browser--url)
   ((and (consp url-or-query) (eq (car url-or-query) 'buffer)
         (buffer-live-p (cdr url-or-query)))
    (switch-to-buffer (cdr url-or-query))
    (plist-get (egfx-browser-state (cdr url-or-query)) :url))
   ((and (consp url-or-query) (eq (car url-or-query) 'remote-port))
    (let* ((rp (cdr url-or-query))
           (rprof (plist-get rp :profile))
           (rsid (plist-get rp :session-id))
           (rurl (plist-get rp :url)))
      (if (and rprof (equal egfx-browser--profile-name rprof))
          (egfx-browser-goto rurl)
        (when (and (stringp rsid) (not (string-empty-p rsid))
                   (not (equal rsid (egfx-browser--active-session))))
          (ignore-errors (egfx-browser-session-switch rsid)))
        (let ((nbuf (egfx-browser--open-with-options rurl :profile-name rprof)))
          (plist-get (egfx-browser-state nbuf) :url)))))
   ((and (called-interactively-p 'any)
         (or (null url-or-query)
             (and (stringp url-or-query) (string-empty-p (string-trim url-or-query)))))
    egfx-browser--url)
   (t
    (egfx-browser--ensure-buffer)
    (let* ((prev egfx-browser--url)
           (norm (egfx-browser--normalize-target url-or-query))
           (mesh-p (egfx-browser--parse-mesh-uri norm))
           (url (if mesh-p norm (egfx-browser--resolve-remote-loopback-url norm))))
      (egfx-browser--flush-pending-callbacks "Navigation interrupted")
      (unless mesh-p
        (setq egfx-browser--logical-url nil
              egfx-browser--logical-transport-url nil
              egfx-browser--logical-mount nil))
      (setq egfx-browser--url-before-error prev
            egfx-browser--url url
            egfx-browser--last-typed-url url
            egfx-browser--hover-url nil
            egfx-browser--last-error nil
            egfx-browser--error-url nil
            egfx-browser--error-page-active nil
            egfx-browser--inline-html-active nil
            egfx-browser--find-query nil
            egfx-browser--find-found nil
            egfx-browser--find-index 0
            egfx-browser--find-count 0)
      (when (boundp 'egfx-browser--pw-form-info)
        (setq egfx-browser--pw-form-info nil))
      (egfx-browser--update-buffer-name)
      (when (and egfx-browser--pending-load (get-buffer-window (current-buffer)))
        (egfx-browser--mount-in-window (current-buffer)
                                       (get-buffer-window (current-buffer))))
      (egfx-browser--record-navigation url "" t)
      (cond
       (egfx-browser--canvas
        (egfx-browser--dispatch-canvas-load (current-buffer) url))
       ((not egfx-browser--pending-load)
        (egfx-browser--render-unavailable-notice url)))
      (egfx-browser--refresh-chrome)
      (egfx-browser--tabs-refresh-buffer)
      url))))

(defun egfx-browser-edit-url ()
  "Edit the current page's URL in the Browser Hub or minibuffer and navigate."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((init (if (egfx-browser--start-page-url-p egfx-browser--url)
                  ""
                egfx-browser--url)))
    (if (and (not noninteractive)
             (not current-prefix-arg)
             (not (eq egfx-browser-omnibar-style 'minibuffer))
             (fboundp 'egfx-browser--shell-active-p)
             (egfx-browser--shell-active-p)
             (fboundp 'egfx-browser--hub-egaf-open))
        (egfx-browser--hub-egaf-open 'all :initial-query init :in-current-tab t :edit-url t)
      (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)
        (egfx-browser-focus-emacs))
      (let* ((egfx-browser--editing-url (current-buffer))
             (history-add-new-input (not egfx-browser--private))
             (next (read-string "URL: " init
                                (unless egfx-browser--private 'egfx-browser--url-history))))
        (unless (string-empty-p (string-trim next))
          (egfx-browser-goto next))))))

(defun egfx-browser--url-origin-prefix (parsed)
  "Return `scheme://host[:port]' prefix for PARSED URL, or nil if unsupported."
  (let ((scheme (url-type parsed))
        (host (url-host parsed))
        (port (url-portspec parsed)))
    (cond
     ((and (stringp scheme) (member (downcase scheme) '("http" "https"))
           (stringp host) (not (string-empty-p host)))
      (concat scheme "://" host (if port (format ":%d" port) "")))
     ((and (stringp scheme) (string= (downcase scheme) "file"))
      (if (and (stringp host) (not (string-empty-p host)))
          (concat "file://" host)
        "file://"))
     (t nil))))

(defun egfx-browser--url-parent (url)
  "Return the parent URL one level up from URL, or nil when already at root."
  (when (and (stringp url) (not (string-empty-p url)))
    (let* ((parsed (url-generic-parse-url url))
           (prefix (egfx-browser--url-origin-prefix parsed)))
      (when prefix
        (let* ((file-p (string= (downcase (or (url-type parsed) "")) "file"))
               (pq (url-path-and-query parsed))
               (raw-path (car pq))
               (path (if (and (stringp raw-path) (not (string-empty-p raw-path)))
                         raw-path
                       "/"))
               (query (cdr pq))
               (frag (url-target parsed)))
          (cond
           ((and (stringp frag) (not (string-empty-p frag)))
            (concat prefix path (if (and (stringp query) (not (string-empty-p query)))
                                    (concat "?" query)
                                  "")))
           ((and (stringp query) (not (string-empty-p query)))
            (concat prefix path))
           ((or (string= path "/")
                (and file-p (string-match-p "\\`/[A-Za-z]:/?\\'" path)))
            nil)
           (t
            (let* ((trimmed (replace-regexp-in-string "/+\\'" "" path))
                   (slash (cl-position ?/ trimmed :from-end t))
                   (parent (if (and slash (> slash 0))
                               (substring trimmed 0 slash)
                             "/")))
              (when (and file-p (not (string-suffix-p "/" parent)))
                (setq parent (concat parent "/")))
              (concat prefix parent)))))))))

(defun egfx-browser--url-root-of (url)
  "Return the root URL for hierarchical URL, or nil if unsupported."
  (when (and (stringp url) (not (string-empty-p url)))
    (let* ((parsed (url-generic-parse-url url))
           (prefix (egfx-browser--url-origin-prefix parsed)))
      (when prefix
        (let* ((file-p (string= (downcase (or (url-type parsed) "")) "file"))
               (path (or (car (url-path-and-query parsed)) "/")))
          (if (and file-p (string-match "\\`\\(/[A-Za-z]:\\)\\(?:/\\|\\'\\)" path))
              (concat prefix (match-string 1 path) "/")
            (concat prefix "/")))))))

(defun egfx-browser-url-up ()
  "Navigate up one level in the current page's URL hierarchy."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((parent (egfx-browser--url-parent egfx-browser--url)))
    (if parent
        (egfx-browser-goto parent)
      (when (called-interactively-p 'any)
        (message "Already at URL root"))
      nil)))

(defun egfx-browser-url-root ()
  "Navigate to the root of the current page's URL hierarchy."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((root (egfx-browser--url-root-of egfx-browser--url)))
    (cond
     ((null root)
      (when (called-interactively-p 'any)
        (message "Cannot navigate to root from current URL"))
      nil)
     ((string= root egfx-browser--url)
      (when (called-interactively-p 'any)
        (message "Already at URL root"))
      nil)
     (t
      (egfx-browser-goto root)))))

(defun egfx-browser-back ()
  "Navigate backward in the current browser buffer's history.
Falls back seamlessly to persisted per-tab `history_json' across Emacs restarts."
  (interactive)
  (egfx-browser--ensure-buffer)
  (cond
   ((and (not egfx-browser--in-virtual-history)
         (or (> (or egfx-browser--native-nav-depth 0) 0)
             (<= (length egfx-browser--tab-history) 1))
         (egfx-browser--call egfx-browser--canvas 'back))
    (when (> (or egfx-browser--native-nav-depth 0) 0)
      (setq egfx-browser--native-nav-depth (1- egfx-browser--native-nav-depth))
      (when (cdr egfx-browser--tab-history)
        (push (pop egfx-browser--tab-history) egfx-browser--virtual-fwd-history)))
    (setq egfx-browser--virtual-nav-in-progress t
          egfx-browser--error-page-active nil
          egfx-browser--last-error nil
          egfx-browser--error-url nil
          egfx-browser--can-forward t)
    (egfx-browser--refresh-chrome)
    t)
   ((cdr egfx-browser--tab-history)
    (let* ((cur-entry (pop egfx-browser--tab-history))
           (target (car egfx-browser--tab-history))
           (turl (egfx-browser--resolve-remote-loopback-url
                  (plist-get target :url) egfx-browser--profile-name)))
      (push cur-entry egfx-browser--virtual-fwd-history)
      (setq egfx-browser--in-virtual-history t
            egfx-browser--virtual-nav-in-progress t
            egfx-browser--url turl
            egfx-browser--last-recorded-url turl
            egfx-browser--error-page-active nil
            egfx-browser--last-error nil
            egfx-browser--error-url nil
            egfx-browser--can-back (> (length egfx-browser--tab-history) 1)
            egfx-browser--can-forward t)
      (egfx-browser--update-buffer-name)
      (when egfx-browser--canvas
        (egfx-browser--dispatch-canvas-load (current-buffer) turl))
      (egfx-browser--session-mark-dirty)
      (egfx-browser--refresh-chrome)
      t))
   (t
    (when (called-interactively-p 'any)
      (message "Already at oldest page in this tab"))
    nil)))

(defun egfx-browser-forward ()
  "Navigate forward in the current browser buffer's history.
Supports forward navigation after cross-restart virtual Back steps."
  (interactive)
  (egfx-browser--ensure-buffer)
  (cond
   ((and egfx-browser--in-virtual-history
         egfx-browser--virtual-fwd-history)
    (let* ((target (pop egfx-browser--virtual-fwd-history))
           (turl (egfx-browser--resolve-remote-loopback-url
                  (plist-get target :url) egfx-browser--profile-name)))
      (push target egfx-browser--tab-history)
      (unless egfx-browser--virtual-fwd-history
        (setq egfx-browser--in-virtual-history nil))
      (setq egfx-browser--virtual-nav-in-progress t
            egfx-browser--url turl
            egfx-browser--last-recorded-url turl
            egfx-browser--error-page-active nil
            egfx-browser--last-error nil
            egfx-browser--error-url nil
            egfx-browser--can-back t
            egfx-browser--can-forward (consp egfx-browser--virtual-fwd-history))
      (egfx-browser--update-buffer-name)
      (when egfx-browser--canvas
        (egfx-browser--dispatch-canvas-load (current-buffer) turl))
      (egfx-browser--session-mark-dirty)
      (egfx-browser--refresh-chrome)
      t))
   ((and (not egfx-browser--in-virtual-history)
         (egfx-browser--call egfx-browser--canvas 'forward))
    (when egfx-browser--virtual-fwd-history
      (setq egfx-browser--native-nav-depth (1+ (or egfx-browser--native-nav-depth 0)))
      (push (pop egfx-browser--virtual-fwd-history) egfx-browser--tab-history))
    (setq egfx-browser--virtual-nav-in-progress t
          egfx-browser--error-page-active nil
          egfx-browser--last-error nil
          egfx-browser--error-url nil
          egfx-browser--can-back t)
    (egfx-browser--refresh-chrome)
    t)
   (t
    (when (called-interactively-p 'any)
      (message "Already at newest page in this tab"))
    nil)))

(defun egfx-browser-reload (&optional ignore-cache)
  "Reload the current web page, wake a suspended tab, or retry a failed URL.
With prefix argument IGNORE-CACHE (`C-u g' or `s-R'), bypass HTTP cache."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (cond
   ((and egfx-browser--pending-load (null egfx-browser--canvas))
    (let ((win (or (get-buffer-window (current-buffer)) (selected-window))))
      (when (window-live-p win)
        (set-window-buffer win (current-buffer))
        (egfx-browser--mount-in-window (current-buffer) win))))
   ((and egfx-browser--last-error
         (stringp egfx-browser--error-url)
         (not (string-empty-p egfx-browser--error-url)))
    (let ((retry-url egfx-browser--error-url))
      (setq egfx-browser--last-error nil
            egfx-browser--error-url nil
            egfx-browser--error-page-active nil
            egfx-browser--inline-html-active nil)
      (egfx-browser--refresh-chrome)
      (egfx-browser--call egfx-browser--canvas 'load-url retry-url)))
   ((and egfx-browser--canvas
         (egfx-browser--start-page-url-p egfx-browser--url))
    (egfx-browser--start-page-load-in-buffer (current-buffer)))
   (ignore-cache
    (egfx-browser--call egfx-browser--canvas 'reload-bypass-cache))
   (t
    (egfx-browser--call egfx-browser--canvas 'reload))))

(defun egfx-browser-stop ()
  "Stop loading the current web page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--call egfx-browser--canvas 'stop))

;; ---------------------------------------------------------------------------
;; Focus Switching, Scrolling, Zoom, Find, Audio & JS Evaluation
;; ---------------------------------------------------------------------------

(defun egfx-browser--enter-input-focus ()
  "Grant OS keyboard focus to the native WebView for an active page input.
Never steals focus while an Emacs minibuffer is active."
  (when (and egfx-browser--canvas
             (not (active-minibuffer-window))
             (egfx-browser--call egfx-browser--canvas 'focus t))
    (setq egfx-browser--input-active t
          egfx-browser--widget-active nil
          egfx-browser--web-focused t)
    (egfx-browser--refresh-chrome)
    t))

(defun egfx-browser--enter-widget-focus ()
  "Grant OS keyboard focus to the native WebView for an active page widget.
Never steals focus while an Emacs minibuffer is active."
  (when (and egfx-browser--canvas
             (not (active-minibuffer-window))
             (egfx-browser--call egfx-browser--canvas 'focus t))
    (setq egfx-browser--input-active nil
          egfx-browser--widget-active t
          egfx-browser--web-focused t)
    (egfx-browser--refresh-chrome)
    t))

(defun egfx-browser--release-web-focus ()
  "Return OS keyboard focus to Emacs without disturbing page text selections."
  (setq egfx-browser--input-active nil
        egfx-browser--widget-active nil)
  (egfx-browser--release-focus-native egfx-browser--canvas)
  (setq egfx-browser--web-focused nil)
  (egfx-browser--refresh-chrome)
  t)

(defun egfx-browser-focus-web ()
  "Hand OS keyboard focus to the native WebView (passthrough / direct typing)."
  (interactive)
  (egfx-browser--ensure-buffer)
  (when (and (not (active-minibuffer-window))
             (egfx-browser--call egfx-browser--canvas 'focus t))
    (setq egfx-browser--passthrough t
          egfx-browser--web-focused t)
    (egfx-browser--refresh-chrome)
    t))

(defun egfx-browser-focus-emacs ()
  "Return OS keyboard focus from the native WebView back to Emacs."
  (interactive)
  (egfx-browser--ensure-buffer)
  (setq egfx-browser--input-active nil
        egfx-browser--widget-active nil
        egfx-browser--passthrough nil)
  (egfx-browser--release-focus-native egfx-browser--canvas)
  (setq egfx-browser--web-focused nil)
  (egfx-browser--refresh-chrome)
  t)

(defun egfx-browser-toggle-focus ()
  "Toggle keyboard focus between Emacs browsing and WebView passthrough."
  (interactive)
  (egfx-browser--ensure-buffer)
  (if egfx-browser--web-focused
      (egfx-browser-focus-emacs)
    (egfx-browser-focus-web)))

(defun egfx-browser-site-passthrough-toggle (&optional origin)
  "Toggle persisted per-origin auto-passthrough (`PASS') rule for ORIGIN.
When enabled for an origin, visiting or navigating within that site enters
`PASS' mode automatically while `ESC' / `C-g' still temporarily releases focus
back to Emacs."
  (interactive)
  (let* ((in-br (derived-mode-p 'egfx-browser-mode))
         (pdir (if (and in-br egfx-browser--profile-dir)
                   egfx-browser--profile-dir
                 (egfx-browser--active-profile-dir)))
         (orig (cond
                ((and (stringp origin) (not (string-empty-p (string-trim origin))))
                 (egfx-browser--origin-of (string-trim origin)))
                ((and in-br (egfx-browser--store-trackable-url-p egfx-browser--url))
                 (egfx-browser--origin-of egfx-browser--url))
                (t (user-error "Current page has no trackable http(s) origin")))))
    (when (and in-br egfx-browser--private (null origin))
      (user-error "Per-site auto-passthrough rules are not saved in private tabs"))
    (let* ((currently-on (egfx-browser--effective-site-passthrough-p
                          orig pdir nil))
           (rule-on (plist-get (cdr (egfx-browser--site-rule-for-url orig)) :passthrough))
           (next-on (not currently-on))
           (stored-val (cond
                        (next-on (if rule-on nil "on"))
                        (rule-on "off")
                        (t nil))))
      (let ((egfx-browser--store-dir-override pdir))
        (egfx-browser--store-site-pref-set orig 'passthrough stored-val))
      (let ((exp-pdir (expand-file-name pdir)))
        (dolist (b (egfx-browser--all-buffers))
          (when (and (buffer-live-p b)
                     (not (buffer-local-value 'egfx-browser--private b)))
            (let ((b-url (buffer-local-value 'egfx-browser--url b))
                  (b-pdir (buffer-local-value 'egfx-browser--profile-dir b)))
              (when (and (equal (and (stringp b-pdir) (expand-file-name b-pdir)) exp-pdir)
                         (egfx-browser--store-trackable-url-p b-url)
                         (equal (egfx-browser--origin-of b-url) orig))
                (with-current-buffer b
                  (if next-on
                      (progn
                        (setq egfx-browser--passthrough t)
                        (when (and (eq b (current-buffer))
                                   (not noninteractive)
                                   (not (active-minibuffer-window)))
                          (ignore-errors (egfx-browser-focus-web)))
                        (egfx-browser--refresh-chrome))
                    (if egfx-browser--web-focused
                        (egfx-browser-focus-emacs)
                      (setq egfx-browser--passthrough nil)
                      (egfx-browser--refresh-chrome)))))))))
      (when (called-interactively-p 'any)
        (message "Site auto-passthrough %s for %s%s"
                 (if next-on "ON" "OFF")
                 orig
                 (if next-on " (ESC returns to Emacs temporarily; C-u C-z clears)" "")))
      next-on)))

(defun egfx-browser-toggle-passthrough (&optional persist-site)
  "Toggle raw-key passthrough mode (`C-z') for web apps with own shortcuts.
With prefix argument PERSIST-SITE (`C-u C-z'), persist or clear a per-origin
auto-passthrough (`PASS') rule for the current site."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (if persist-site
      (egfx-browser-site-passthrough-toggle)
    (if (or egfx-browser--passthrough egfx-browser--web-focused)
        (progn
          (egfx-browser-focus-emacs)
          (when (called-interactively-p 'any)
            (message "Web passthrough off")))
      (when (egfx-browser-focus-web)
        (when (called-interactively-p 'any)
          (message "Web passthrough on (press ESC or C-g to return; C-u C-z saves for site)"))
        t))))

(defun egfx-browser--set-fullscreen (enable &optional from-html5 frame)
  "Enter or exit borderless browser fullscreen on FRAME when ENABLE is non-nil.
When FROM-HTML5 is non-nil, records that fullscreen was initiated by a web
page's HTML5 Fullscreen API (`requestFullscreen')."
  (let* ((win (or (and (derived-mode-p 'egfx-browser-mode)
                       (get-buffer-window (current-buffer) t))
                  (and (fboundp 'egfx-browser--primary-browser-window)
                       (egfx-browser--primary-browser-window frame))
                  (selected-window)))
         (fr (or (and (framep frame) (frame-live-p frame) frame)
                 (and (window-live-p win) (window-frame win))
                 (selected-frame)))
         (cur (and (frame-live-p fr)
                   (frame-parameter fr 'egfx-browser-fullscreen-state)))
         (was-active (plist-get cur :active)))
    (when (frame-live-p fr)
      (cond
       (enable
        (let ((prev (if was-active
                        (plist-get cur :prev-fs)
                      (frame-parameter fr 'fullscreen))))
          (set-frame-parameter fr 'egfx-browser-fullscreen-state
                               (list :active t :prev-fs prev :html5 (and from-html5 t)))
          (unless noninteractive
            (ignore-errors (set-frame-parameter fr 'fullscreen 'fullboth)))))
       (was-active
        (let ((prev (plist-get cur :prev-fs))
              (was-html5 (plist-get cur :html5)))
          (set-frame-parameter fr 'egfx-browser-fullscreen-state nil)
          (when (and was-html5 (not from-html5)
                     (derived-mode-p 'egfx-browser-mode)
                     egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
            (ignore-errors
              (egfx-browser-eval-js
               "(function(){try{if(document.fullscreenElement&&document.exitFullscreen)document.exitFullscreen();else if(document.webkitFullscreenElement&&document.webkitExitFullscreen)document.webkitExitFullscreen();}catch(e){}})();")))
          (unless noninteractive
            (ignore-errors (set-frame-parameter fr 'fullscreen prev))))))
      (when (fboundp 'egfx-browser--shell-sync)
        (egfx-browser--shell-sync t))
      (when (fboundp 'egfx-refresh)
        (egfx-refresh))
      (and enable t))))

(defun egfx-browser-toggle-fullscreen (&optional arg)
  "Toggle borderless browser fullscreen on the current Emacs frame (`<f11>').
Expands the frame to `fullboth' and hides the browser chrome and `mode-line'
so the WebView fills 100% of the screen.  With positive prefix ARG, enter
fullscreen; with zero or negative ARG, exit fullscreen."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let* ((win (or (get-buffer-window (current-buffer) t) (selected-window)))
         (fr (window-frame win))
         (cur (plist-get (frame-parameter fr 'egfx-browser-fullscreen-state) :active))
         (next (cond
                ((null arg) (not cur))
                ((> (prefix-numeric-value arg) 0) t)
                (t nil))))
    (egfx-browser--set-fullscreen next nil fr)))

(defun egfx-browser-quit-or-clear-find ()
  "Clear web focus, floating overlay, minibuffer, fullscreen, or find highlights."
  (interactive)
  (cond
   ((and (bound-and-true-p egfx-browser--ctx-menu-open-p)
         (fboundp 'egfx-browser--ctx-menu-egaf-close))
    (egfx-browser--ctx-menu-egaf-close))
   ((and (bound-and-true-p egfx-browser--inline-url-open-p)
         (fboundp 'egfx-browser--inline-url-close))
    (egfx-browser--inline-url-close))
   ((and (fboundp 'egfx-browser--find-egaf-live-p)
         (egfx-browser--find-egaf-live-p)
         (fboundp 'egfx-browser--find-egaf-close))
    (egfx-browser--find-egaf-close t))
   ((and (bound-and-true-p egfx-browser--omni-open-p)
         (fboundp 'egfx-browser--omni-close))
    (egfx-browser--omni-close))
   ((and (fboundp 'egfx-browser--info-egaf-live-p)
         (egfx-browser--info-egaf-live-p)
         (fboundp 'egfx-browser--info-egaf-close))
    (egfx-browser--info-egaf-close))
   ((and (fboundp 'egfx-browser--shell-drawer-visible-p)
         (egfx-browser--shell-drawer-visible-p))
    (egfx-browser--shell-dismiss-drawer))
   ((and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)
    (egfx-browser-focus-emacs))
   ((and (> (minibuffer-depth) 0)
         (not (minibufferp))
         (egfx-browser--frame-minibuffer-active-p (selected-window)))
    (abort-recursive-edit))
   ((and (derived-mode-p 'egfx-browser-mode)
         (stringp egfx-browser--find-query)
         (not (string-empty-p egfx-browser--find-query)))
    (egfx-browser-find-clear))
   ((plist-get (frame-parameter (selected-frame) 'egfx-browser-fullscreen-state) :active)
    (egfx-browser--set-fullscreen nil nil (selected-frame)))
   (t
    (keyboard-quit))))

(defun egfx-browser-eval-js (script &optional callback)
  "Evaluate JavaScript SCRIPT asynchronously in the current browser buffer.
When CALLBACK is non-nil, call `(funcall CALLBACK OK VALUE)' once done
(1-arg and 0-arg callbacks are also adapted safely).
If the WebView canvas is not live or native dispatch fails, invokes
CALLBACK with `(nil REASON)' instead of leaving the request silent."
  (egfx-browser--ensure-buffer)
  (unless (stringp script)
    (signal 'egfx-browser-error (list (format "Expected JS string: %S" script))))
  (when (and callback (not (functionp callback)))
    (signal 'wrong-type-argument (list 'functionp callback)))
  (cond
   ((and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
    (let ((id (cl-incf egfx-browser--js-seq)))
      (when (functionp callback)
        (unless (hash-table-p egfx-browser--js-callbacks)
          (setq egfx-browser--js-callbacks (make-hash-table :test #'eql)))
        (puthash id callback egfx-browser--js-callbacks))
      (if (egfx-browser--call egfx-browser--canvas 'eval-js id script)
          id
        (when (hash-table-p egfx-browser--js-callbacks)
          (remhash id egfx-browser--js-callbacks))
        (when (functionp callback)
          (egfx-browser--invoke-js-callback callback nil "Failed to dispatch JavaScript to WebView"))
        nil)))
   (t
    (when (functionp callback)
      (egfx-browser--invoke-js-callback callback nil "WebView is not live"))
    nil)))

(defun egfx-browser--native-scroll-supported-p ()
  "Return non-nil when the current canvas may support native `scroll-wheel'.
For `native-container' canvases, check the loaded module's advertised
capabilities so platforms without wheel injection skip extra JS probes."
  (and egfx-browser--canvas
       (egfx-live-p egfx-browser--canvas)
       (if (eq (plist-get (egfx-canvas-info egfx-browser--canvas) :backend)
               'native-container)
           (let ((caps (egfx-browser--native-capabilities-list)))
             (or (null caps) (memq 'scroll-wheel caps)))
         t)))

(defun egfx-browser--native-scroll (dx dy &optional page point)
  "Scroll by DX, DY through a native wheel event; return non-nil on success.
DX and DY are CSS pixels, or with PAGE fractions of the viewport.  POINT,
a cons (X . Y) of viewport CSS pixels, aims the event at the container
there instead of the viewport centre.  A JavaScript scroll can leave
WebKit's composited overflow scrollers unpainted (their text vanishes),
while a wheel event scrolls like the mouse.  Return nil where the native
module lacks wheel injection."
  (when (egfx-browser--native-scroll-supported-p)
    (setq egfx-browser--last-scroll-activity-time (float-time))
    (ignore-errors
      (apply #'egfx-browser--call egfx-browser--canvas 'scroll-wheel dx dy
             (cond (point (list (and page t) (car point) (cdr point)))
                   (page '(t)))))))

(defun egfx-browser-scroll-down (&optional pixels)
  "Scroll the current web page or active container down by PIXELS.
Defaults to `egfx-browser-scroll-step'."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let ((dy (if (numberp pixels) (prefix-numeric-value pixels) egfx-browser-scroll-step)))
    (setq egfx-browser--scroll-y (max 0 (+ egfx-browser--scroll-y dy)))
    (or (egfx-browser--native-scroll 0 dy)
        (egfx-browser-eval-js
         (format "window.__egfxBridge?window.__egfxBridge.scroll(0,%d):window.scrollBy(0,%d);"
                 dy dy)))))

(defun egfx-browser-scroll-up (&optional pixels)
  "Scroll the current web page or active container up by PIXELS.
Defaults to `egfx-browser-scroll-step'."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let ((dy (if (numberp pixels) (prefix-numeric-value pixels) egfx-browser-scroll-step)))
    (setq egfx-browser--scroll-y (max 0 (- egfx-browser--scroll-y dy)))
    (or (egfx-browser--native-scroll 0 (- dy))
        (egfx-browser-eval-js
         (format "window.__egfxBridge?window.__egfxBridge.scroll(0,%d):window.scrollBy(0,%d);"
                 (- dy) (- dy))))))

(defun egfx-browser-scroll-half-page-down ()
  "Scroll the current web page or active container down by half a viewport."
  (interactive)
  (egfx-browser--ensure-buffer)
  (or
   (egfx-browser--native-scroll 0 0.5 t)
   (egfx-browser-eval-js
    "(function(){var d=Math.round((window.innerHeight||600)*0.5);if(window.__egfxBridge)window.__egfxBridge.scroll(0,d);else window.scrollBy(0,d);})();")))

(defun egfx-browser-scroll-half-page-up ()
  "Scroll the current web page or active container up by half a viewport."
  (interactive)
  (egfx-browser--ensure-buffer)
  (or
   (egfx-browser--native-scroll 0 -0.5 t)
   (egfx-browser-eval-js
    "(function(){var d=-Math.round((window.innerHeight||600)*0.5);if(window.__egfxBridge)window.__egfxBridge.scroll(0,d);else window.scrollBy(0,d);})();")))

(defun egfx-browser-scroll-page-down ()
  "Scroll the current web page or active container down by one viewport page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (or
   (egfx-browser--native-scroll 0 0.85 t)
   (egfx-browser-eval-js
    "(function(){var d=Math.round((window.innerHeight||600)*0.85);if(window.__egfxBridge)window.__egfxBridge.scroll(0,d);else window.scrollBy(0,d);})();")))

(defun egfx-browser-scroll-page-up ()
  "Scroll the current web page or active container up by one viewport page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (or
   (egfx-browser--native-scroll 0 -0.85 t)
   (egfx-browser-eval-js
    "(function(){var d=-Math.round((window.innerHeight||600)*0.85);if(window.__egfxBridge)window.__egfxBridge.scroll(0,d);else window.scrollBy(0,d);})();")))

(defun egfx-browser-scroll-top ()
  "Scroll to the top of the current web page or active container."
  (interactive)
  (egfx-browser--ensure-buffer)
  (setq egfx-browser--scroll-y 0)
  (egfx-browser-eval-js
   "window.__egfxBridge?window.__egfxBridge.scroll(0,0,'top'):window.scrollTo(0,0);"))

(defun egfx-browser-scroll-bottom ()
  "Scroll to the bottom of the current web page or active container."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser-eval-js
   "window.__egfxBridge?window.__egfxBridge.scroll(0,0,'bottom'):window.scrollTo(0,Math.max(document.body.scrollHeight,document.documentElement.scrollHeight));"))

(defun egfx-browser--sync-spare-start-zoom (pdir factor)
  "Keep any unclaimed pre-warmed `about:start' spare WebView in PDIR at FACTOR."
  (when-let* ((sp egfx-browser--spare-webview)
              (sp-cv (plist-get sp :canvas))
              (sp-key (plist-get sp :key))
              ((null (car-safe (plist-get sp :owner-cell))))
              ((egfx-live-p sp-cv))
              ((equal (car-safe sp-key) (and (stringp pdir) (expand-file-name pdir)))))
    (egfx-browser--call sp-cv 'set-zoom factor)))

(defun egfx-browser--apply-zoom (factor)
  "Clamp, apply, and persist per-origin zoom FACTOR for the current buffer.
Synchronizes sibling non-private tabs on the same origin and profile."
  (let ((z (max 0.25 (min 5.0 (float factor)))))
    (setq egfx-browser--zoom z)
    (egfx-browser--call egfx-browser--canvas 'set-zoom z)
    (when (and (not egfx-browser--private)
               (egfx-browser--zoom-persistable-url-p egfx-browser--url))
      (let ((orig (egfx-browser--origin-of egfx-browser--url))
            (pdir (and (stringp egfx-browser--profile-dir)
                       (expand-file-name egfx-browser--profile-dir))))
        (setq egfx-browser--last-origin orig)
        (ignore-errors (egfx-browser--store-site-zoom-set orig z))
        (when (and (fboundp 'egfx-browser--start-page-url-p)
                   (egfx-browser--start-page-url-p orig))
          (egfx-browser--sync-spare-start-zoom pdir z))
        (dolist (b (egfx-browser--all-buffers))
          (when (and (buffer-live-p b)
                     (not (eq b (current-buffer)))
                     (not (buffer-local-value 'egfx-browser--private b)))
            (let ((b-url (buffer-local-value 'egfx-browser--url b))
                  (b-pdir (buffer-local-value 'egfx-browser--profile-dir b)))
              (when (and (equal (and (stringp b-pdir) (expand-file-name b-pdir)) pdir)
                         (egfx-browser--zoom-persistable-url-p b-url)
                         (equal (egfx-browser--origin-of b-url) orig))
                (with-current-buffer b
                  (setq egfx-browser--zoom z
                        egfx-browser--last-origin orig)
                  (when egfx-browser--canvas
                    (egfx-browser--call egfx-browser--canvas 'set-zoom z))
                  (egfx-browser--refresh-chrome))))))))
    (egfx-browser--refresh-chrome)
    z))

(defun egfx-browser--sync-external-zoom (factor)
  "Persist and propagate native WebView zoom FACTOR without redundant echo.
Handles native `Ctrl+Wheel' and trackpad pinch zoom callbacks."
  (let ((z (max 0.25 (min 5.0 (float factor)))))
    (when (> (abs (- z (or egfx-browser--zoom 1.0))) 0.003)
      (setq egfx-browser--zoom z)
      (when (and (not egfx-browser--private)
                 (egfx-browser--zoom-persistable-url-p egfx-browser--url))
        (let ((orig (egfx-browser--origin-of egfx-browser--url))
              (pdir (and (stringp egfx-browser--profile-dir)
                         (expand-file-name egfx-browser--profile-dir))))
          (setq egfx-browser--last-origin orig)
          (ignore-errors (egfx-browser--store-site-zoom-set orig z))
          (when (and (fboundp 'egfx-browser--start-page-url-p)
                     (egfx-browser--start-page-url-p orig))
            (egfx-browser--sync-spare-start-zoom pdir z))
          (dolist (b (egfx-browser--all-buffers))
            (when (and (buffer-live-p b)
                       (not (eq b (current-buffer)))
                       (not (buffer-local-value 'egfx-browser--private b)))
              (let ((b-url (buffer-local-value 'egfx-browser--url b))
                    (b-pdir (buffer-local-value 'egfx-browser--profile-dir b)))
                (when (and (equal (and (stringp b-pdir) (expand-file-name b-pdir)) pdir)
                           (egfx-browser--zoom-persistable-url-p b-url)
                           (equal (egfx-browser--origin-of b-url) orig))
                  (with-current-buffer b
                    (setq egfx-browser--zoom z
                          egfx-browser--last-origin orig)
                    (when egfx-browser--canvas
                      (egfx-browser--call egfx-browser--canvas 'set-zoom z))
                    (egfx-browser--refresh-chrome))))))))
      (egfx-browser--refresh-chrome)
      z)))

(defun egfx-browser-zoom-in ()
  "Increase the current web page zoom level."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--apply-zoom (+ egfx-browser--zoom egfx-browser-zoom-step)))

(defun egfx-browser-zoom-out ()
  "Decrease the current web page zoom level."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--apply-zoom (- egfx-browser--zoom egfx-browser-zoom-step)))

(defun egfx-browser-zoom-reset ()
  "Reset the current web page zoom level to 100%."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--apply-zoom 1.0))

(defun egfx-browser-find (query &optional backward)
  "Find QUERY inside the current web page (reverse when BACKWARD is non-nil).
When called interactively under the EGAF GPU chrome shell, opens the live
non-resizing top-right floating Find Bar instead of a blocking minibuffer."
  (interactive
   (progn
     (egfx-browser--ensure-buffer)
     (if (and (fboundp 'egfx-browser--shell-active-p)
              (egfx-browser--shell-active-p)
              (fboundp 'egfx-browser--find-egaf-open))
         (list :egaf-ui nil)
       (let ((history-add-new-input (not egfx-browser--private)))
         (list (read-string "Find in page: " egfx-browser--find-query
                            (unless egfx-browser--private 'egfx-browser--find-history))
               nil)))))
  (egfx-browser--ensure-buffer)
  (cond
   ((eq query :egaf-ui)
    (egfx-browser--find-egaf-open backward))
   ((or (null query) (string-empty-p query))
    (egfx-browser-find-clear))
   (t
    (setq egfx-browser--find-query query
          egfx-browser--find-found 'pending)
    (egfx-browser--call egfx-browser--canvas 'find
                        query (and backward t) (and egfx-browser--find-case-sensitive t))
    (egfx-browser--refresh-chrome)
    t)))

(defun egfx-browser-find-backward (query)
  "Find QUERY backward inside the current web page."
  (interactive
   (progn
     (egfx-browser--ensure-buffer)
     (if (and (fboundp 'egfx-browser--shell-active-p)
              (egfx-browser--shell-active-p)
              (fboundp 'egfx-browser--find-egaf-open))
         (list :egaf-ui)
       (let ((history-add-new-input (not egfx-browser--private)))
         (list (read-string "Find backward in page: " egfx-browser--find-query
                            (unless egfx-browser--private 'egfx-browser--find-history)))))))
  (egfx-browser-find query t))

(defun egfx-browser-find-next ()
  "Jump to the next occurrence of the active in-page search."
  (interactive)
  (egfx-browser--ensure-buffer)
  (if (and (stringp egfx-browser--find-query)
           (not (string-empty-p egfx-browser--find-query)))
      (egfx-browser-find egfx-browser--find-query nil)
    (call-interactively #'egfx-browser-find)))

(defun egfx-browser-find-previous ()
  "Jump to the previous occurrence of the active in-page search."
  (interactive)
  (egfx-browser--ensure-buffer)
  (if (and (stringp egfx-browser--find-query)
           (not (string-empty-p egfx-browser--find-query)))
      (egfx-browser-find egfx-browser--find-query t)
    (call-interactively #'egfx-browser-find-backward)))

(defun egfx-browser-find-toggle-case ()
  "Toggle case-sensitive matching for in-page search in the current buffer."
  (interactive)
  (egfx-browser--ensure-buffer)
  (setq egfx-browser--find-case-sensitive (not egfx-browser--find-case-sensitive))
  (if (and (stringp egfx-browser--find-query)
           (not (string-empty-p egfx-browser--find-query)))
      (egfx-browser-find egfx-browser--find-query nil)
    (egfx-browser--refresh-chrome))
  (when (called-interactively-p 'any)
    (message "In-page find case-sensitive: %s"
             (if egfx-browser--find-case-sensitive "on" "off")))
  egfx-browser--find-case-sensitive)

(defun egfx-browser-find-clear ()
  "Clear active in-page search highlight and return focus to Emacs."
  (interactive)
  (egfx-browser--ensure-buffer)
  (when (and (fboundp 'egfx-browser--find-egaf-live-p)
             (egfx-browser--find-egaf-live-p)
             (fboundp 'egfx-browser--find-egaf-close))
    (egfx-browser--find-egaf-close nil))
  (setq egfx-browser--find-query nil
        egfx-browser--find-found nil
        egfx-browser--find-index 0
        egfx-browser--find-count 0)
  (egfx-browser--call egfx-browser--canvas 'find-clear)
  (egfx-browser--refresh-chrome)
  (egfx-browser-focus-emacs)
  t)

(defun egfx-browser-toggle-header-line (&optional arg)
  "Toggle visibility of the top `header-line' address/tab bar in this buffer.
With positive prefix ARG, show the header bar; with zero or negative ARG,
hide it; with nil ARG, toggle.  Synchronizes native WebView geometry so the
reclaimed height is immediately used by the page."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let ((show (cond
               ((null arg) (not egfx-browser--show-header-line))
               ((> (prefix-numeric-value arg) 0) t)
               (t nil))))
    (setq egfx-browser--show-header-line show
          header-line-format
          (when (and show
                     (not (and (fboundp 'egfx-browser--shell-active-p)
                               (egfx-browser--shell-active-p))))
            '(:eval (egfx-browser--header-line))))
    (when (fboundp 'egfx-browser--shell-sync)
      (egfx-browser--shell-sync t))
    (force-window-update (current-buffer))
    (when (fboundp 'egfx-refresh)
      (egfx-refresh (current-buffer)))
    (when (called-interactively-p 'any)
      (egfx-browser--notify "Browser header bar %s (this tab)" (if show "shown" "hidden")))
    show))

(defun egfx-browser--pip-frame-coords (parent w h)
  "Compute `(LEFT . TOP)' pixel coordinates for a W x H floating PiP frame."
  (let* ((wa (or (and (fboundp 'frame-monitor-workarea)
                      (frame-live-p parent)
                      (frame-monitor-workarea parent))
                 (list 0 0
                       (if (display-graphic-p) (display-pixel-width) 1280)
                       (if (display-graphic-p) (display-pixel-height) 800))))
         (mx (nth 0 wa))
         (my (nth 1 wa))
         (mw (nth 2 wa))
         (mh (nth 3 wa))
         (pad 24)
         (left (if (memq egfx-browser-pip-frame-position '(top-left bottom-left))
                   (+ mx pad)
                 (max mx (- (+ mx mw) w pad))))
         (top (if (memq egfx-browser-pip-frame-position '(top-left top-right))
                  (+ my pad)
                (max my (- (+ my mh) h pad)))))
    (cons left top)))

(defun egfx-browser--pip-mode-line ()
  "Render a compact interactive mode-line for the floating PiP mini-frame."
  (let* ((muted egfx-browser--muted)
         (dock-map (let ((m (make-sparse-keymap)))
                     (define-key m [mode-line down-mouse-1] #'ignore)
                     (define-key m [mode-line mouse-1]
                                 (lambda (_ev) (interactive "e") (egfx-browser-pip-close)))
                     m))
         (mute-map (let ((m (make-sparse-keymap)))
                     (define-key m [mode-line down-mouse-1] #'ignore)
                     (define-key m [mode-line mouse-1]
                                 (lambda (ev)
                                   (interactive "e")
                                   (let ((w (posn-window (event-start ev))))
                                     (when (window-live-p w)
                                       (with-current-buffer (window-buffer w)
                                         (when (derived-mode-p 'egfx-browser-mode)
                                           (egfx-browser-toggle-mute)))))))
                     m))
         (max-t (max 8 (- (window-width) 20)))
         (title (truncate-string-to-width
                 (or (and (stringp egfx-browser--title)
                          (not (string-empty-p egfx-browser--title))
                          egfx-browser--title)
                     (egfx-browser--short-host egfx-browser--url)
                     "PiP")
                 max-t nil nil "…")))
    (concat
     " "
     (propertize "[Dock]" 'face 'bold 'mouse-face 'mode-line-highlight
                 'help-echo "Dock back into main Emacs frame (W)"
                 'local-map dock-map)
     " "
     (propertize (if muted "[Unmute]" "[Mute]") 'mouse-face 'mode-line-highlight
                 'help-echo "Toggle audio mute (m)"
                 'local-map mute-map)
     " · " (egfx-browser--hl-escape title))))

(defun egfx-browser-pip-close ()
  "Close the floating `egfx-browser-pip-frame' and dock its tab back."
  (interactive)
  (let ((frame egfx-browser--pip-frame)
        (buf egfx-browser--pip-buffer)
        (ret-win egfx-browser--pip-return-window))
    (setq egfx-browser--pip-frame nil
          egfx-browser--pip-buffer nil
          egfx-browser--pip-return-window nil)
    (when (and (framep frame) (frame-live-p frame))
      (ignore-errors (delete-frame frame t)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq header-line-format
              (when (and egfx-browser--show-header-line
                         (not (and (fboundp 'egfx-browser--shell-active-p)
                                   (egfx-browser--shell-active-p))))
                '(:eval (egfx-browser--header-line))))
        (when (consp egfx-browser--pip-saved-mode-line)
          (if (car egfx-browser--pip-saved-mode-line)
              (setq-local mode-line-format (cdr egfx-browser--pip-saved-mode-line))
            (kill-local-variable 'mode-line-format))
          (setq egfx-browser--pip-saved-mode-line nil)))
      (when (and (window-live-p ret-win)
                 (frame-live-p (window-frame ret-win)))
        (set-window-buffer ret-win buf))
      (when (fboundp 'egfx-browser--shell-sync)
        (egfx-browser--shell-sync t))
      (when (fboundp 'egfx-refresh)
        (egfx-refresh buf)
        (run-at-time 0.05 nil
                     (lambda ()
                       (when (buffer-live-p buf)
                         (egfx-refresh buf))))))
    (when (called-interactively-p 'any)
      (message "Closed PiP floating window"))
    t))

(defun egfx-browser-pip-frame (&optional buffer)
  "Toggle an always-on-top floating mini-frame hosting browser BUFFER.
Works identically across macOS, Windows, and Linux WebKitGTK, preserving
player overlays, subtitles, and danmaku while you keep editing in Emacs.
Call again (or run `egfx-browser-pip-close') to dock the tab back."
  (interactive)
  (let ((buf (or buffer (current-buffer))))
    (with-current-buffer buf
      (egfx-browser--ensure-buffer))
    (if (and (framep egfx-browser--pip-frame)
             (frame-live-p egfx-browser--pip-frame)
             (eq egfx-browser--pip-buffer buf))
        (progn
          (egfx-browser-pip-close)
          nil)
      (when (and (framep egfx-browser--pip-frame)
                 (frame-live-p egfx-browser--pip-frame))
        (egfx-browser-pip-close))
      (unless (display-graphic-p)
        (user-error "Floating PiP frame requires a graphical Emacs display"))
      (let* ((parent (selected-frame))
             (ret-win (or (get-buffer-window buf parent) (selected-window)))
             (pip-sz (egfx-browser--resolve-pip-size parent))
             (w (car pip-sz))
             (h (cdr pip-sz))
             (coords (egfx-browser--pip-frame-coords parent w h))
             (frame-resize-pixelwise t)
             (f (let ((default-frame-alist nil)
                      (window-system-default-frame-alist nil))
                  (make-frame
                   `((name . "egfx-browser PiP")
                     (left . ,(car coords))
                     (top . ,(cdr coords))
                     (width . (text-pixels . ,w))
                     (height . (text-pixels . ,h))
                     (minibuffer . nil)
                     (undecorated . t)
                     (z-group . above)
                     (unsplittable . t)
                     (desktop-dont-save . t)
                     (menu-bar-lines . 0)
                     (tool-bar-lines . 0)
                     (tab-bar-lines . 0)
                     (vertical-scroll-bars . nil)
                     (horizontal-scroll-bars . nil)
                     (left-fringe . 0)
                     (right-fringe . 0)
                     (internal-border-width . 1)
                     (egfx-preserve-internal-border . t)
                     (background-color . "#111318"))))))
        (with-current-buffer buf
          (when egfx-browser--web-focused
            (ignore-errors (egfx-browser-focus-emacs)))
          (setq egfx-browser--pip-saved-mode-line
                (cons (local-variable-p 'mode-line-format) mode-line-format))
          (setq-local header-line-format nil)
          (setq-local mode-line-format '(:eval (egfx-browser--pip-mode-line))))
        ;; Vacate BUF from EVERY non-PiP window so the native WebView
        ;; unambiguously re-parents into the floating PiP frame even when
        ;; split windows were displaying BUF.
        (let ((alt (other-buffer buf t)))
          (when (or (null alt) (eq alt buf))
            (setq alt (get-buffer-create "*scratch*")))
          (dolist (w (get-buffer-window-list buf nil t))
            (when (and (window-live-p w)
                       (not (eq (window-frame w) f)))
              (set-window-buffer w alt))))
        (set-window-buffer (frame-root-window f) buf)
        (setq egfx-browser--pip-frame f
              egfx-browser--pip-buffer buf
              egfx-browser--pip-return-window ret-win)
        (when (frame-live-p parent)
          (select-frame parent))
        (when (fboundp 'egfx-refresh)
          (egfx-refresh buf)
          (run-at-time 0.08 nil
                       (lambda ()
                         (when (and (buffer-live-p buf) (frame-live-p f))
                           (egfx-refresh buf)))))
        (when (called-interactively-p 'any)
          (message "Opened floating PiP window (%dx%d) — press W again to dock" w h))
        f))))

(defun egfx-browser--handle-pip-message (payload)
  "Handle `egfx:pip:<JSON>' bridge message PAYLOAD in the current buffer."
  (let* ((res (and (stringp payload) (not (string-empty-p payload))
                   (ignore-errors
                     (json-parse-string payload :object-type 'plist))))
         (ok (and (listp res) (eq (plist-get res :ok) t)))
         (action (and (listp res) (plist-get res :action)))
         (mode (and (listp res) (plist-get res :mode)))
         (reason (and (listp res) (plist-get res :reason))))
    (cond
     (ok
      (egfx-browser--notify "Picture-in-Picture %s (%s)"
                            (if (equal action "exit") "exited" "active")
                            (or mode "native")))
     ((and egfx-browser-pip-fallback-to-frame
           (display-graphic-p)
           (not noninteractive))
      (egfx-browser-pip-frame (current-buffer))
      (egfx-browser--notify "Native <video> PiP unavailable (%s) — opened floating Emacs PiP frame"
                            (or reason "unsupported")))
     (t
      (egfx-browser--notify "Picture-in-Picture unavailable: %s (use C-u W for floating Emacs PiP frame)"
                            (or reason "no playable <video> found"))))))

(defun egfx-browser-toggle-pip (&optional frame-pip)
  "Toggle Picture-in-Picture for the active video or browser tab.
Without prefix arg, triggers native `<video>' Picture-in-Picture via W3C
`requestPictureInPicture' or WebKit `webkitSetPresentationMode' (falling back
to `egfx-browser-pip-frame' when `egfx-browser-pip-fallback-to-frame' is
non-nil).  With prefix arg FRAME-PIP (`C-u W'), directly toggles the
cross-platform floating Emacs PiP mini-frame (or docks it if already open)."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (cond
   ((or frame-pip
        (and (framep egfx-browser--pip-frame)
             (frame-live-p egfx-browser--pip-frame)
             (eq egfx-browser--pip-buffer (current-buffer))))
    (egfx-browser-pip-frame (current-buffer)))
   (t
    (let ((buf (current-buffer)))
      (egfx-browser-eval-js
       "window.__egfxBridge&&window.__egfxBridge.togglePiP?window.__egfxBridge.togglePiP():'no-bridge';"
       (lambda (ok val)
         (when (and (buffer-live-p buf)
                    (or (not ok) (equal val "no-bridge"))
                    egfx-browser-pip-fallback-to-frame
                    (display-graphic-p) (not noninteractive))
           (egfx-browser-pip-frame buf)
           (egfx-browser--notify "Native PiP unavailable (%s); opened floating Emacs PiP frame"
                                 (if ok val (or val "eval failed"))))))))))

(defun egfx-browser-toggle-mute-buffer (buffer)
  "Toggle audio mute on browser BUFFER and return the new mute state."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (egfx-browser--ensure-buffer)
      (let ((next (not egfx-browser--muted)))
        (setq egfx-browser--muted next)
        (egfx-browser--call egfx-browser--canvas 'set-muted next)
        (egfx-browser--session-mark-dirty)
        (egfx-browser--refresh-all-chrome)
        next))))

(defun egfx-browser-toggle-mute ()
  "Toggle audio mute for the current `egfx-browser' buffer."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((next (egfx-browser-toggle-mute-buffer (current-buffer))))
    (when (called-interactively-p 'any)
      (message "Browser audio %s" (if next "muted" "unmuted")))
    next))

;; ---------------------------------------------------------------------------
;; Page Info, Permissions, Clipboard, External Handoff, State & Close
;; ---------------------------------------------------------------------------

(defun egfx-browser--format-dark-info (st)
  "Format color scheme and Dark Reader status string from state plist ST."
  (let ((cs (plist-get st :color-scheme))
        (src (plist-get st :color-scheme-source))
        (dr (or egfx-browser-dark-reader 'off)))
    (pcase src
      ('site (format "%s [site override; Dark Reader: %s, global: %s]" cs dr egfx-browser-color-scheme))
      ('tab  (format "%s [tab only; Dark Reader: %s]" cs dr))
      (_     (format "%s [global: %s, Dark Reader: %s]" cs egfx-browser-color-scheme dr)))))

(defun egfx-browser--format-font-info (st)
  "Format Custom Font status and source string from state plist ST."
  (let ((on (plist-get st :font-override))
        (src (plist-get st :font-override-source))
        (fams (format "%s + %s"
                      (or egfx-browser-font-latin "default")
                      (or egfx-browser-font-cjk "default"))))
    (pcase src
      ('site (format "%s [site override; %s]" (if on "ON" "off") fams))
      ('tab  (format "%s [tab only; %s]" (if on "ON" "off") fams))
      (_     (format "%s [global: %s; %s]" (if on "ON" "off") egfx-browser-font-override fams)))))

(defun egfx-browser--page-info-open-buffer (st &optional perms-str)
  "Populate and display the full `*egfx-browser-info*' buffer from ST."
  (let* ((err (plist-get st :last-error))
         (caps (plist-get st :capabilities))
         (lines
          (delq nil
                (list
                 "egfx-browser Page Info"
                 "======================"
                 (format "Title:          %s" (plist-get st :title))
                 (format "URL:            %s" (plist-get st :url))
                 (format "Security:       %s" (plist-get st :security))
                 (format "Privacy:        %s (profile: %s)"
                         (if (plist-get st :private) "private / ephemeral" "standard")
                         (plist-get st :profile))
                 (format "Content block:  %s"
                         (cond
                          ((not (plist-get st :adblock-enabled)) "disabled")
                          ((plist-get st :adblock-site-allowed) "paused on this site")
                          (t "active")))
                 (when perms-str
                   (format "Permissions:    %s" perms-str))
                 (format "User-Agent:     %s" (or (plist-get st :user-agent) "engine default"))
                 (format "Proxy:          %s" (or (plist-get st :proxy) "system default"))
                 (format "Bookmarked:     %s" (if (plist-get st :bookmarked) "yes" "no"))
                 (format "Pinned:         %s" (if (plist-get st :pinned) "yes" "no"))
                 (format "Engine:         %s (%s)"
                         (plist-get st :engine) (or (plist-get st :backend) "unmounted"))
                 (format "Zoom:           %d%% [%s]"
                         (round (* 100.0 (plist-get st :zoom)))
                         (if (plist-get st :zoom-override) "site override" "default"))
                 (format "Audio:          %s (muted: %s)"
                         (if (plist-get st :playing-audio) "playing" "idle")
                         (if (plist-get st :muted) "yes" "no"))
                 (format "Dark mode:      %s" (egfx-browser--format-dark-info st))
                 (format "Custom font:    %s" (egfx-browser--format-font-info st))
                 (format "Reader mode:    %s"
                         (if (plist-get st :reader-mode) "active" "off"))
                 (format "Console logs:   %d" (plist-get st :console-count))
                 (format "Capabilities:   %s"
                         (if caps (mapconcat #'symbol-name caps ", ") "(none)"))
                 (when err
                   (format "Last error:     [%s] %s (tls=%s crash=%s)"
                           (plist-get err :code)
                           (plist-get err :message)
                           (if (plist-get err :tls) "yes" "no")
                           (if (plist-get err :crash) "yes" "no")))))))
    (with-current-buffer (get-buffer-create "*egfx-browser-info*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (mapconcat #'identity lines "\n") "\n"))
      (special-mode)
      (goto-char (point-min))
      (egfx-browser--display-panel-buffer (current-buffer)))))

(defun egfx-browser-page-info (&optional full-buffer)
  "Display security, overrides, permissions, and capabilities for this page.
When called interactively on a GUI frame with `egfx-browser-panel-style' set
to `popup' and without prefix argument FULL-BUFFER, opens a centered floating
inspector card with quick actions (`w' copy URL, `d' dark, `f' font, `0' reset
zoom, `R' reader, `m' mute, `a' adblock, `b' bookmark, `c' cookies & data,
`r' reset overrides, `X' forget site, `E' full buffer).  Always returns the
page state plist."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let* ((buf (current-buffer))
         (st (egfx-browser-state buf))
         (sec (plist-get st :security))
         (sec-tone (pcase sec ('secure :ok) ('insecure :err) (_ :dim)))
         (ad-val (cond
                  ((not (plist-get st :adblock-enabled)) '("disabled" :dim))
                  ((plist-get st :adblock-site-allowed) '("paused on this site" :warn))
                  (t '("active" :ok))))
         (site-perms
          (when (and (not (plist-get st :private))
                     (egfx-browser--store-trackable-url-p (plist-get st :url)))
            (let* ((orig (egfx-browser--origin-of (plist-get st :url)))
                   (egfx-browser--store-dir-override egfx-browser--profile-dir))
              (cl-loop for e in (egfx-browser--store-permissions-all)
                       when (equal (caar e) orig)
                       collect (cons (cdar e) (cdr e))))))
         (perms-str
          (if site-perms
              (mapconcat (lambda (p) (format "%s=%s" (car p) (cdr p))) site-perms ", ")
            (format "default (%s)" egfx-browser-permission-policy)))
         (err (plist-get st :last-error))
         (zoom-val (or (plist-get st :zoom) 1.0))
         (zoomed-p (> (abs (- zoom-val 1.0)) 0.01))
         (audio-p (or (plist-get st :playing-audio) (plist-get st :muted)))
         (ka-p (and (fboundp 'egfx-browser--keep-alive-p)
                    (egfx-browser--keep-alive-p buf)))
         (use-popup (and (not full-buffer)
                         (called-interactively-p 'any)
                         (display-graphic-p)
                         (eq egfx-browser-panel-style 'popup))))
    (if use-popup
        (egfx-browser--popup-show-info-card
         :title "Page Info"
         :subtitle (format "%s · %s" (upcase (symbol-name (or sec 'local))) (plist-get st :profile))
         :sections
         (delq nil
               (list
                (cons "Page"
                      (list (cons "Title" (or (plist-get st :title) ""))
                            (cons "URL" (or (plist-get st :url) ""))
                            (list "Security" (symbol-name (or sec 'unknown)) sec-tone)
                            (list "Privacy"
                                  (if (plist-get st :private) "private / ephemeral" "standard")
                                  (if (plist-get st :private) :accent :dim))))
                (cons "Site Overrides & Controls"
                      (delq nil
                            (list (cons "Content block" ad-val)
                                  (list "Permissions"
                                        perms-str
                                        (if site-perms :warn :dim))
                                  (list "Color scheme"
                                        (egfx-browser--format-dark-info st)
                                        (if (eq (plist-get st :color-scheme-source) 'site) :warn
                                          (if (eq (plist-get st :color-scheme) 'dark) :accent :dim)))
                                  (list "Custom font"
                                        (egfx-browser--format-font-info st)
                                        (if (eq (plist-get st :font-override-source) 'site) :warn
                                          (if (plist-get st :font-override) :accent :dim)))
                                  (list "Zoom"
                                        (format "%d%% [%s]"
                                                (round (* 100.0 zoom-val))
                                                (if (plist-get st :zoom-override) "site" "default"))
                                        (if (or (plist-get st :zoom-override) zoomed-p) :warn :dim))
                                  (list "Audio"
                                        (format "%s (muted: %s)"
                                                (if (plist-get st :playing-audio) "playing" "idle")
                                                (if (plist-get st :muted) "yes" "no"))
                                        (cond ((plist-get st :muted) :warn)
                                              ((plist-get st :playing-audio) :ok)
                                              (t :dim)))
                                  (list "Status"
                                        (format "bookmarked: %s · pinned: %s · reader: %s"
                                                (if (plist-get st :bookmarked) "yes" "no")
                                                (if (plist-get st :pinned) "yes" "no")
                                                (if (plist-get st :reader-mode) "on" "off"))
                                        (when (plist-get st :reader-mode) :accent))
                                  (when ka-p
                                    (list "Keep-Alive" "active (24/7 background)" :accent))
                                  (cons "Engine" (format "%s (%s) · %d console logs"
                                                         (plist-get st :engine)
                                                         (or (plist-get st :backend) "unmounted")
                                                         (or (plist-get st :console-count) 0)))
                                  (cons "Network" (format "UA: %s · Proxy: %s"
                                                          (or (plist-get st :user-agent) "default")
                                                          (or (plist-get st :proxy) "system"))))))
                (when err
                  (cons "Last Error"
                        (list (list "Code" (format "%s" (plist-get err :code)) :err)
                              (list "Message" (or (plist-get err :message) "") :err))))))
         :actions
         (delq nil
               (list (list "w" "Copy URL"
                           (lambda ()
                             (when (buffer-live-p buf)
                               (with-current-buffer buf (egfx-browser-copy-url)))
                             (egfx-browser--info-card-close)))
                     (list "d" "Color scheme"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (when (buffer-live-p buf)
                               (with-current-buffer buf
                                 (egfx-browser-color-scheme-toggle)
                                 (call-interactively #'egfx-browser-page-info)))))
                     (list "f" "Font"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (when (buffer-live-p buf)
                               (with-current-buffer buf
                                 (egfx-browser-font-toggle)
                                 (call-interactively #'egfx-browser-page-info)))))
                     (when zoomed-p
                       (list "0" (format "Zoom %d%%→100%%" (round (* 100.0 zoom-val)))
                             (lambda ()
                               (egfx-browser--info-card-close)
                               (when (buffer-live-p buf)
                                 (with-current-buffer buf
                                   (egfx-browser-zoom-reset)
                                   (call-interactively #'egfx-browser-page-info))))))
                     (list "R" (if (plist-get st :reader-mode) "Exit Reader" "Reader")
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (when (buffer-live-p buf)
                               (with-current-buffer buf
                                 (egfx-browser-reader-mode)
                                 (call-interactively #'egfx-browser-page-info)))))
                     (when audio-p
                       (list "m" (if (plist-get st :muted) "Unmute" "Mute")
                             (lambda ()
                               (egfx-browser--info-card-close)
                               (when (buffer-live-p buf)
                                 (with-current-buffer buf
                                   (egfx-browser-toggle-mute)
                                   (call-interactively #'egfx-browser-page-info))))))
                     (list "a" "Ads"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (when (buffer-live-p buf)
                               (with-current-buffer buf
                                 (egfx-browser-adblock-toggle-site)
                                 (call-interactively #'egfx-browser-page-info)))))
                     (list "b" "Star"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (when (buffer-live-p buf)
                               (with-current-buffer buf
                                 (egfx-browser-bookmark-toggle)
                                 (call-interactively #'egfx-browser-page-info)))))
                     (list "c" "Cookies & Data"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (when (buffer-live-p buf)
                               (with-current-buffer buf
                                 (call-interactively #'egfx-browser-site-cookies)))))
                     (list "r" "Reset Overrides"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (when (buffer-live-p buf)
                               (with-current-buffer buf
                                 (egfx-browser-reset-site)
                                 (call-interactively #'egfx-browser-page-info)))))
                     (list "X" (if (plist-get st :private) "Clear Site Data" "Forget Site")
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (when (buffer-live-p buf)
                               (with-current-buffer buf
                                 (if (plist-get st :private)
                                     (call-interactively #'egfx-browser-clear-site-data)
                                   (call-interactively #'egfx-browser-forget-site))))))))
         :buffer-fn (lambda () (egfx-browser--page-info-open-buffer st perms-str)))
      (egfx-browser--page-info-open-buffer st perms-str))
    st))

(defun egfx-browser--reset-site-origin (orig pdir)
  "Reset all persisted site overrides for ORIG in PDIR and live-sync tabs.
Returns non-nil if any override was removed."
  (let* ((egfx-browser--store-dir-override pdir)
         (had-sp (egfx-browser--store-site-reset orig))
         (had-ab (egfx-browser--adblock-site-reset orig pdir))
         (exp-pdir (expand-file-name pdir)))
    (when (and (fboundp 'egfx-browser--start-page-url-p)
               (egfx-browser--start-page-url-p orig))
      (egfx-browser--sync-spare-start-zoom exp-pdir 1.0))
    (dolist (b (egfx-browser--all-buffers))
      (when (and (buffer-live-p b)
                 (not (buffer-local-value 'egfx-browser--private b)))
        (let ((b-url (buffer-local-value 'egfx-browser--url b))
              (b-pdir (buffer-local-value 'egfx-browser--profile-dir b)))
          (when (and (equal (and (stringp b-pdir) (expand-file-name b-pdir)) exp-pdir)
                     (egfx-browser--zoom-persistable-url-p b-url)
                     (equal (egfx-browser--origin-of b-url) orig))
            (with-current-buffer b
              (setq egfx-browser--user-agent-tab-override nil)
              (let ((pol (egfx-browser--apply-site-policy b b-url)))
                (unless (plist-get pol :passthrough)
                  (if egfx-browser--web-focused
                      (egfx-browser-focus-emacs)
                    (setq egfx-browser--passthrough nil))))
              (when (> (abs (- (or egfx-browser--zoom 1.0) 1.0)) 0.01)
                (setq egfx-browser--zoom 1.0)
                (when egfx-browser--canvas
                  (egfx-browser--call egfx-browser--canvas 'set-zoom 1.0))))))))
    (egfx-browser--enhance-sync-origin orig pdir nil t)
    (or had-sp had-ab)))

(defun egfx-browser-reset-site (&optional origin)
  "Reset all per-site overrides for ORIGIN (defaults to current page's origin).
Clears persisted dark mode, custom font, zoom, permissions, and adblock
allowlist entries for that site and immediately synchronizes all open tabs
on the same origin and profile."
  (interactive)
  (let* ((in-browser (derived-mode-p 'egfx-browser-mode))
         (priv (and in-browser egfx-browser--private (null origin)))
         (pdir (if (and in-browser egfx-browser--profile-dir)
                   egfx-browser--profile-dir
                 (egfx-browser--active-profile-dir)))
         (orig (cond
                ((and (stringp origin) (not (string-empty-p (string-trim origin))))
                 (egfx-browser--origin-of (string-trim origin)))
                (in-browser
                 (and (egfx-browser--zoom-persistable-url-p egfx-browser--url)
                      (egfx-browser--origin-of egfx-browser--url)))
                (t nil))))
    (cond
     (priv
      (setq egfx-browser--dark-mode-override nil
            egfx-browser--font-override-local nil
            egfx-browser--zoom 1.0)
      (when egfx-browser--canvas
        (egfx-browser--call egfx-browser--canvas 'set-zoom 1.0))
      (egfx-browser--enhance-sync-buffer (current-buffer) t t)
      (egfx-browser--refresh-chrome)
      (when (called-interactively-p 'any)
        (message "Reset tab overrides (private tab -> global defaults)"))
      t)
     ((not orig)
      (user-error "No trackable site origin to reset"))
     (t
      (let ((had (egfx-browser--reset-site-origin orig pdir)))
        (when (called-interactively-p 'any)
          (message "Reset site overrides for %s%s"
                   orig (if had " (restored global defaults)" " (already default)")))
        (or had t))))))

(defun egfx-browser-settings-reset ()
  "Clear all interactively saved Tier-1 global settings and restore defaults.
Restores startup `init.el' / `defcustom' baselines and re-syncs all open tabs."
  (interactive)
  (when (and (called-interactively-p 'any)
             (not (y-or-n-p "Reset all saved global egfx-browser settings to init.el/defaults? ")))
    (user-error "Reset canceled"))
  (let ((cleared (egfx-browser--prefs-reset-all)))
    (when (and (not (eq (egfx-browser--effective-chrome-layout) 'sidebar))
               (fboundp 'egfx-browser--sidebar-open-p)
               (egfx-browser--sidebar-open-p))
      (egfx-browser--tabs-quit-sidebar))
    (egfx-browser--adblock-apply-all)
    (egfx-browser--enhance-sync-all t t)
    (egfx-browser--refresh-all-chrome)
    (when (called-interactively-p 'any)
      (message "Reset %d saved global setting(s) to init.el/defaults" cleared))
    cleared))

(defun egfx-browser--settings-collect (&optional profile-dir)
  "Collect 3-tier settings summary plist for PROFILE-DIR."
  (egfx-browser--prefs-ensure-hydrated)
  (let* ((pdir (expand-file-name (or profile-dir (egfx-browser--active-profile-dir))))
         (egfx-browser--store-dir-override pdir)
         (global-entries
          (mapcar (lambda (spec)
                    (let* ((key (nth 0 spec))
                           (sym (nth 1 spec))
                           (label (nth 4 spec))
                           (val (and (boundp sym) (symbol-value sym)))
                           (src (egfx-browser--pref-source sym)))
                      (list :key key :symbol sym :label label :value val :source src)))
                  egfx-browser--global-pref-specs))
         (sp-rows (egfx-browser--store-site-prefs-all))
         (ab-hosts (egfx-browser--adblock-store-allowlist-get pdir))
         (by-origin (make-hash-table :test #'equal))
         (site-entries nil))
    (dolist (r sp-rows)
      (puthash (plist-get r :origin) (copy-sequence r) by-origin))
    (dolist (rule egfx-browser-site-rules)
      (when (and (consp rule) (stringp (car rule)))
        (let* ((dom (string-remove-prefix "." (string-trim (downcase (car rule)))))
               (rpl (cdr rule))
               (rua (and (listp rpl) (plist-get rpl :user-agent)))
               (rps (and (listp rpl) (plist-get rpl :passthrough)))
               (matched-orig nil))
          (maphash (lambda (orig pl)
                     (let ((h (egfx-browser--adblock-host-of orig)))
                       (when (and (stringp h)
                                  (or (string= h dom)
                                      (string-suffix-p (concat "." dom) h)))
                         (setq matched-orig t)
                         (when (and rua (null (plist-get pl :user-agent)))
                           (plist-put pl :user-agent
                                      (egfx-browser--normalize-user-agent-value rua))
                           (plist-put pl :rule-source t))
                         (when (and rps (null (plist-get pl :passthrough)))
                           (plist-put pl :passthrough 'on)
                           (plist-put pl :rule-source t)))))
                   by-origin)
          (when (and (not matched-orig) (or rua rps))
            (puthash (concat "https://" dom)
                     (list :origin (concat "https://" dom)
                           :user-agent (and rua (egfx-browser--normalize-user-agent-value rua))
                           :passthrough (and rps 'on)
                           :rule-source t)
                     by-origin)))))
    (dolist (h ab-hosts)
      (let ((matched nil))
        (maphash (lambda (orig pl)
                   (when (equal (egfx-browser--adblock-host-of orig) h)
                     (plist-put pl :adblock-paused t)
                     (setq matched t)))
                 by-origin)
        (unless matched
          (puthash h (list :origin h :adblock-paused t) by-origin))))
    (maphash (lambda (_k v) (push v site-entries)) by-origin)
    (setq site-entries
          (sort site-entries
                (lambda (a b)
                  (string< (or (plist-get a :origin) "")
                           (or (plist-get b :origin) "")))))
    (list :persist-settings (and egfx-browser-persist-settings t)
          :profile (if (and (derived-mode-p 'egfx-browser-mode) egfx-browser--profile-name)
                       egfx-browser--profile-name
                     (egfx-browser--active-profile-name))
          :profile-directory pdir
          :global global-entries
          :sites site-entries)))

(defun egfx-browser--settings-format-val (val)
  "Format preference value VAL cleanly for display."
  (cond
   ((eq val t) "ON")
   ((null val) "default")
   ((symbolp val) (symbol-name val))
   (t (format "%s" val))))

(defun egfx-browser--settings-format-site (pl)
  "Format per-site override plist PL as a compact summary string."
  (let ((parts nil))
    (when-let* ((cs (plist-get pl :color-scheme)))
      (push (format "scheme=%s" cs) parts))
    (when-let* ((fo (plist-get pl :font-override)))
      (push (format "font=%s" fo) parts))
    (when-let* ((ua (plist-get pl :user-agent)))
      (push (format "ua=%s" (egfx-browser--user-agent-short-label ua)) parts))
    (when-let* ((ps (plist-get pl :passthrough)))
      (push (format "pass=%s" (if (eq ps 'off) "off" "auto")) parts))
    (when-let* ((z (plist-get pl :zoom)))
      (push (format "zoom=%d%%" (round (* 100.0 z))) parts))
    (when (plist-get pl :adblock-paused)
      (push "adblock=paused" parts))
    (when-let* ((perms (plist-get pl :permissions)))
      (push (format "perms=%d" (length perms)) parts))
    (when (plist-get pl :rule-source)
      (push "[init.el]" parts))
    (mapconcat #'identity (nreverse parts) ", ")))

(defun egfx-browser--settings-render-buffer (data &optional keep-line)
  "Populate `*Browser Settings*' from DATA with interactive site-row keys."
  (let* ((buf (get-buffer-create "*Browser Settings*"))
         (pdir (plist-get data :profile-directory))
         (line (and keep-line (with-current-buffer buf (line-number-at-pos)))))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "egfx-browser Settings & Site Overrides\n")
        (insert "======================================\n")
        (insert (format "Persist global tweaks: %s (`egfx-browser-persist-settings')\n"
                        (if (plist-get data :persist-settings) "ON (auto-saved)" "OFF (session only)")))
        (insert (format "Active profile:        %s (%s)\n\n"
                        (plist-get data :profile)
                        (abbreviate-file-name pdir)))
        (insert "Tier 1 — Global Preferences (init.el + interactive persistence)\n")
        (insert "---------------------------------------------------------------\n")
        (dolist (g (plist-get data :global))
          (insert (format "  %-20s %-26s [%s]\n"
                          (plist-get g :label)
                          (if (and (equal (plist-get g :key) "dark-reader")
                                   (null (plist-get g :value)))
                              "off"
                            (egfx-browser--settings-format-val (plist-get g :value)))
                          (pcase (plist-get g :source)
                            ('saved "saved")
                            ('init "init.el")
                            ('session "session")
                            (_ "default")))))
        (let ((sites (plist-get data :sites)))
          (insert (format "\nTier 2 — Per-Site Overrides (%d site%s in this profile)\n"
                          (length sites) (if (= (length sites) 1) "" "s")))
          (insert "------------------------------------------------------\n")
          (insert "  Keys on site row: [d] clear scheme  [f] clear font  [u] clear UA  [p] clear pass  [x] reset all  [g] refresh\n")
          (if (null sites)
              (insert "  (none — all sites follow global preferences)\n")
            (dolist (s sites)
              (let ((beg (point))
                    (orig (plist-get s :origin)))
                (insert (format "  %-34s %s\n"
                                orig
                                (egfx-browser--settings-format-site s)))
                (put-text-property beg (point) 'egfx-browser-site-origin orig)))))
        (insert "\nTier 3 — Ephemeral Tab State (never persisted)\n")
        (insert "----------------------------------------------\n")
        (insert "  Audio mute (m), Reader mode (R), Single-tab Passthrough (C-z; C-u C-z saves site),\n")
        (insert "  Header bar (M h), Single-tab User-Agent (A u; A U saves site), Private tabs (E).\n")
        (insert "\nCommands: `egfx-browser-reset-site' (G x), `egfx-browser-settings-reset',\n")
        (insert "`egfx-browser-clear-data' (A X).\n"))
      (special-mode)
      (let ((map (make-sparse-keymap)))
        (set-keymap-parent map special-mode-map)
        (define-key map (kbd "j") #'next-line)
        (define-key map (kbd "k") #'previous-line)
        (define-key map (kbd "g")
                    (lambda ()
                      (interactive)
                      (egfx-browser--settings-render-buffer
                       (egfx-browser--settings-collect pdir) t)))
        (define-key map (kbd "d")
                    (lambda ()
                      (interactive)
                      (let ((orig (get-text-property (line-beginning-position) 'egfx-browser-site-origin)))
                        (unless orig (user-error "Move point to a site override row"))
                        (let ((egfx-browser--store-dir-override pdir))
                          (egfx-browser--store-site-pref-set orig 'dark-mode nil))
                        (egfx-browser--enhance-sync-origin orig pdir nil t)
                        (egfx-browser--settings-render-buffer
                         (egfx-browser--settings-collect pdir) t)
                        (egfx-browser--notify "Cleared color scheme override for %s (auto)" orig))))
        (define-key map (kbd "f")
                    (lambda ()
                      (interactive)
                      (let ((orig (get-text-property (line-beginning-position) 'egfx-browser-site-origin)))
                        (unless orig (user-error "Move point to a site override row"))
                        (let ((egfx-browser--store-dir-override pdir))
                          (egfx-browser--store-site-pref-set orig 'font-override nil))
                        (egfx-browser--enhance-sync-origin orig pdir nil nil)
                        (egfx-browser--settings-render-buffer
                         (egfx-browser--settings-collect pdir) t)
                        (egfx-browser--notify "Cleared font override for %s" orig))))
        (define-key map (kbd "u")
                    (lambda ()
                      (interactive)
                      (let ((orig (get-text-property (line-beginning-position) 'egfx-browser-site-origin)))
                        (unless orig (user-error "Move point to a site override row"))
                        (let ((egfx-browser--store-dir-override pdir))
                          (egfx-browser--store-site-pref-set orig 'user-agent nil))
                        (dolist (b (egfx-browser--all-buffers))
                          (when (and (buffer-live-p b)
                                     (not (buffer-local-value 'egfx-browser--private b))
                                     (equal (egfx-browser--origin-of (buffer-local-value 'egfx-browser--url b)) orig))
                            (egfx-browser--apply-site-policy b)))
                        (egfx-browser--settings-render-buffer
                         (egfx-browser--settings-collect pdir) t)
                        (egfx-browser--notify "Cleared site User-Agent override for %s" orig))))
        (define-key map (kbd "p")
                    (lambda ()
                      (interactive)
                      (let ((orig (get-text-property (line-beginning-position) 'egfx-browser-site-origin)))
                        (unless orig (user-error "Move point to a site override row"))
                        (let ((egfx-browser--store-dir-override pdir))
                          (egfx-browser--store-site-pref-set orig 'passthrough nil))
                        (egfx-browser--settings-render-buffer
                         (egfx-browser--settings-collect pdir) t)
                        (egfx-browser--notify "Cleared site auto-passthrough override for %s" orig))))
        (define-key map (kbd "x")
                    (lambda ()
                      (interactive)
                      (let ((orig (get-text-property (line-beginning-position) 'egfx-browser-site-origin)))
                        (unless orig (user-error "Move point to a site override row"))
                        (egfx-browser--reset-site-origin orig pdir)
                        (egfx-browser--settings-render-buffer
                         (egfx-browser--settings-collect pdir) t)
                        (egfx-browser--notify "Reset all overrides for %s" orig))))
        (define-key map (kbd "DEL") (lookup-key map (kbd "x")))
        (use-local-map map))
      (if (and line (> line 1))
          (progn
            (goto-char (point-min))
            (forward-line (1- (min line (count-lines (point-min) (point-max))))))
        (goto-char (point-min))))
    buf))

(defun egfx-browser--settings-open-buffer (data)
  "Populate and display `*Browser Settings*' from DATA."
  (egfx-browser--display-panel-buffer (egfx-browser--settings-render-buffer data)))

(defun egfx-browser--settings-merge-source (&rest sources)
  "Combine multiple Tier-1 source tags into the highest-priority tag."
  (cond
   ((memq 'saved sources) 'saved)
   ((memq 'session sources) 'session)
   ((memq 'init sources) 'init)
   (t 'default)))

(defun egfx-browser--settings-source-tag (src)
  "Format Tier-1 source symbol SRC into a display tag string."
  (pcase src
    ('saved "saved")
    ('init "init.el")
    ('session "session")
    (_ "default")))

(defun egfx-browser--settings-source-tone (src)
  "Return info-card face tone for Tier-1 source symbol SRC."
  (pcase src
    ('saved :accent)
    ('init :ok)
    ('session :warn)
    (_ :dim)))

(defun egfx-browser--settings-card-global-rows (globals)
  "Build compact grouped Tier-1 rows from GLOBALS for the floating settings card."
  (cl-flet ((gget (k) (cl-find k globals :key (lambda (x) (plist-get x :key)) :test #'equal)))
    (let* ((cs (gget "color-scheme"))
           (dr (gget "dark-reader"))
           (fo (gget "font-override"))
           (fl (gget "font-latin"))
           (fc (gget "font-cjk"))
           (ml (gget "font-mono-latin"))
           (mc (gget "font-mono-cjk"))
           (cl (or (gget "chrome-layout") (gget "tab-style")))
           (ab (gget "adblock-enabled"))
           (pr (gget "active-profile"))
           (ua (gget "user-agent"))
           (px (gget "proxy"))
           (cs-src (egfx-browser--settings-merge-source (plist-get cs :source) (plist-get dr :source)))
           (ft-src (egfx-browser--settings-merge-source (plist-get fo :source) (plist-get fl :source) (plist-get fc :source)))
           (mo-src (egfx-browser--settings-merge-source (plist-get ml :source) (plist-get mc :source)))
           (ui-src (egfx-browser--settings-merge-source (plist-get cl :source) (plist-get ab :source)))
           (pr-src (plist-get pr :source))
           (nw-src (egfx-browser--settings-merge-source (plist-get ua :source) (plist-get px :source))))
      (list
       (list "Color scheme"
             (format "%s · Dark Reader: %s [%s]"
                     (egfx-browser--settings-format-val (plist-get cs :value))
                     (if (plist-get dr :value)
                         (egfx-browser--settings-format-val (plist-get dr :value))
                       "off")
                     (egfx-browser--settings-source-tag cs-src))
             (egfx-browser--settings-source-tone cs-src))
       (list "Fonts"
             (format "%s · %s + %s [%s]"
                     (egfx-browser--settings-format-val (plist-get fo :value))
                     (egfx-browser--settings-format-val (plist-get fl :value))
                     (egfx-browser--settings-format-val (plist-get fc :value))
                     (egfx-browser--settings-source-tag ft-src))
             (egfx-browser--settings-source-tone ft-src))
       (list "Mono fonts"
             (format "%s + %s [%s]"
                     (egfx-browser--settings-format-val (plist-get ml :value))
                     (egfx-browser--settings-format-val (plist-get mc :value))
                     (egfx-browser--settings-source-tag mo-src))
             (egfx-browser--settings-source-tone mo-src))
       (list "Layout / Ads"
             (format "%s · adblock %s [%s]"
                     (egfx-browser--settings-format-val (plist-get cl :value))
                     (egfx-browser--settings-format-val (plist-get ab :value))
                     (egfx-browser--settings-source-tag ui-src))
             (egfx-browser--settings-source-tone ui-src))
       (list "Profile"
             (format "%s [%s]"
                     (egfx-browser--settings-format-val (plist-get pr :value))
                     (egfx-browser--settings-source-tag pr-src))
             (egfx-browser--settings-source-tone pr-src))
       (list "Network"
             (format "UA: %s · Proxy: %s [%s]"
                     (if (plist-get ua :value) "custom" "default")
                     (or (plist-get px :value) "system")
                     (egfx-browser--settings-source-tag nw-src))
             (egfx-browser--settings-source-tone nw-src))))))

(defun egfx-browser-settings (&optional full-buffer)
  "Inspect 3-tier global preferences and persisted per-site overrides.
When called interactively on a GUI frame with `egfx-browser-panel-style' set
to `popup' and without prefix argument FULL-BUFFER, opens a centered floating
inspector card with quick actions (`f' fonts, `D' dark engine, `y' tab style,
`r' reset current site, `R' reset saved globals, `C' clear site overrides,
`E' full buffer).  Always returns the structured settings plist."
  (interactive "P")
  (let* ((buf (and (derived-mode-p 'egfx-browser-mode) (current-buffer)))
         (pdir (and buf egfx-browser--profile-dir))
         (data (egfx-browser--settings-collect pdir))
         (sites (plist-get data :sites))
         (use-popup (and (not full-buffer)
                         (called-interactively-p 'any)
                         (display-graphic-p)
                         (eq egfx-browser-panel-style 'popup))))
    (if use-popup
        (egfx-browser--popup-show-info-card
         :title "Browser Settings"
         :subtitle (format "%s · persist %s"
                           (plist-get data :profile)
                           (if (plist-get data :persist-settings) "ON" "off"))
         :sections
         (list
          (cons "Tier 1: Global Preferences"
                (egfx-browser--settings-card-global-rows (plist-get data :global)))
          (cons (format "Tier 2: Site Overrides (%d)" (length sites))
                (if (null sites)
                    (list "(none — all sites follow global preferences)")
                  (let* ((limit 4)
                         (shown (if (> (length sites) limit)
                                    (cl-subseq sites 0 limit)
                                  sites))
                         (rows (mapcar (lambda (s)
                                         (list (plist-get s :origin)
                                               (egfx-browser--settings-format-site s)
                                               :warn))
                                       shown)))
                    (if (> (length sites) limit)
                        (append rows
                                (list (format "… +%d more (press E for full list)"
                                              (- (length sites) limit))))
                      rows))))
          (cons "Tier 3: Ephemeral (Tab Only)"
                (list "Mute (m) · Reader (R) · Pass (C-z) · Header (M h) · Tab UA (A u)")))
         :actions
         (delq nil
               (list (list "f" "Fonts"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (if (and buf (buffer-live-p buf))
                                 (with-current-buffer buf
                                   (call-interactively #'egfx-browser-font-set))
                               (call-interactively #'egfx-browser-font-set))))
                     (list "D" "Dark Reader"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (call-interactively #'egfx-browser-dark-reader-set)))
                     (list "y" "Layout"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (call-interactively #'egfx-browser-chrome-layout-set)))
                     (when buf
                       (list "r" "Reset Site"
                             (lambda ()
                               (egfx-browser--info-card-close)
                               (when (buffer-live-p buf)
                                 (with-current-buffer buf
                                   (egfx-browser-reset-site)
                                   (call-interactively #'egfx-browser-settings))))))
                     (list "R" "Reset Globals"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (call-interactively #'egfx-browser-settings-reset)
                             (if (and buf (buffer-live-p buf))
                                 (with-current-buffer buf
                                   (call-interactively #'egfx-browser-settings))
                               (call-interactively #'egfx-browser-settings))))
                     (list "C" "Clear Site Prefs"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (when (y-or-n-p "Clear all dark-mode & font site overrides in this profile? ")
                               (if (and buf (buffer-live-p buf))
                                   (with-current-buffer buf
                                     (egfx-browser-clear-data '(site-prefs)))
                                 (egfx-browser-clear-data '(site-prefs))))
                             (if (and buf (buffer-live-p buf))
                                 (with-current-buffer buf
                                   (call-interactively #'egfx-browser-settings))
                               (call-interactively #'egfx-browser-settings))))))
         :buffer-fn (lambda () (egfx-browser--settings-open-buffer data)))
      (egfx-browser--settings-open-buffer data))
    data))

(defun egfx-browser--permissions-open-buffer (entries)
  "Populate and display `*egfx-browser-permissions*' for ENTRIES."
  (with-current-buffer (get-buffer-create "*egfx-browser-permissions*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert "egfx-browser Remembered Site Permissions\n")
      (insert "========================================\n")
      (insert (format "Default policy: %s\n\n" egfx-browser-permission-policy))
      (if (null entries)
          (insert "(No remembered site permissions)\n")
        (dolist (e entries)
          (insert (format "%-38s %-18s %s\n"
                          (caar e) (cdar e) (cdr e)))))
      (insert "\nRun `M-x egfx-browser-reset-permissions' to clear.\n"))
    (special-mode)
    (goto-char (point-min))
    (egfx-browser--display-panel-buffer (current-buffer))))

(defun egfx-browser-permissions (&optional full-buffer)
  "Display remembered per-origin site permissions and return an alist copy.
When called interactively on a GUI frame with `egfx-browser-panel-style' set
to `popup' and without prefix argument FULL-BUFFER, opens a centered floating
inspector card (press `R' to reset or `E' for `*egfx-browser-permissions*')."
  (interactive "P")
  (let ((entries (egfx-browser--store-permissions-all)))
    (when (called-interactively-p 'any)
      (if (and (not full-buffer)
               (display-graphic-p)
               (eq egfx-browser-panel-style 'popup))
          (egfx-browser--popup-show-info-card
           :title "Site Permissions"
           :subtitle (format "policy: %s · %d saved" egfx-browser-permission-policy (length entries))
           :sections
           (list (cons "Remembered Origins"
                       (if (null entries)
                           (list "(No remembered site permissions)")
                         (mapcar (lambda (e)
                                   (let* ((dec (cdr e))
                                          (tone (if (eq dec 'allow) :ok :err)))
                                     (list (format "%s" (cdar e))
                                           (format "%s  [%s]" (caar e) dec)
                                           tone)))
                                 entries))))
           :actions
           (list (list "R" "Reset"
                       (lambda ()
                         (egfx-browser--info-card-close)
                         (call-interactively #'egfx-browser-reset-permissions))))
           :buffer-fn (lambda () (egfx-browser--permissions-open-buffer entries)))
        (egfx-browser--permissions-open-buffer entries)))
    entries))

(defun egfx-browser-reset-permissions (&optional origin)
  "Clear remembered site permissions for ORIGIN, or all origins when nil.
Return the number of cleared permission entries."
  (interactive
   (let ((origins (delete-dups (mapcar #'caar (egfx-browser--store-permissions-all)))))
     (list (if origins
               (let ((pick (completing-read
                            "Reset permissions for origin (empty for all): "
                            origins nil nil)))
                 (unless (string-empty-p (string-trim pick)) pick))
             nil))))
  (let* ((norm (and (stringp origin) (not (string-empty-p origin))
                    (egfx-browser--origin-of origin)))
         (removed (egfx-browser--store-permissions-clear norm)))
    (when (called-interactively-p 'any)
      (message "Cleared %d site permission(s)" removed))
    removed))

(defun egfx-browser-copy-url ()
  "Copy the current page's URL to the Emacs kill ring."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((u (egfx-browser--canonical-url)))
    (when (string-empty-p u)
      (user-error "No URL in current browser buffer"))
    (kill-new u)
    (message "Copied URL: %s" u)
    u))

(defun egfx-browser-copy-selection ()
  "Copy the currently selected text from the web page to the Emacs kill ring."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser-eval-js
   "(window.__egfxBridge&&window.__egfxBridge.selectedText?window.__egfxBridge.selectedText():(window.getSelection?window.getSelection().toString():''))"
   (lambda (ok val)
     (if (and ok (stringp val) (not (string-empty-p val)))
         (progn
           (kill-new val)
           (egfx-browser--notify "Copied %d chars from web page" (length val)))
       (egfx-browser--notify "No selection in web page")))))

(defun egfx-browser-open-external ()
  "Open the current page's URL in the external system browser."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((u (or egfx-browser--url "")))
    (when (string-empty-p u)
      (user-error "No URL in current browser buffer"))
    (egfx-browser--external-open-url u)
    u))

(defun egfx-browser-state (&optional buffer)
  "Return a detached status plist for `egfx-browser' BUFFER.
BUFFER defaults to the current buffer."
  (let ((buf (or buffer (current-buffer))))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (signal 'egfx-browser-error (list (format "Buffer is not live: %S" buf))))
    (with-current-buffer buf
      (unless (derived-mode-p 'egfx-browser-mode)
        (signal 'egfx-browser-error '("Not an egfx-browser buffer")))
      (let* ((cv egfx-browser--canvas)
             (live (and cv (egfx-live-p cv)))
             (info (and live (egfx-canvas-info cv))))
        (list :tab-id (egfx-browser--ensure-tab-id buf)
              :session (egfx-browser--active-session)
              :url (or egfx-browser--url "")
              :logical-url egfx-browser--logical-url
              :canonical-url (egfx-browser--canonical-url buf)
              :title (or egfx-browser--title "")
              :loading (and egfx-browser--loading t)
              :progress (float (or egfx-browser--progress 0.0))
              :can-back (and egfx-browser--can-back t)
              :can-forward (and egfx-browser--can-forward t)
              :zoom (float (or egfx-browser--zoom 1.0))
              :scroll-x (or egfx-browser--scroll-x 0)
              :scroll-y (or egfx-browser--scroll-y 0)
              :scroll-ratio (float (or egfx-browser--scroll-ratio 0.0))
              :host-mode (or egfx-browser--host-mode "embedded")
              :owner-client (or egfx-browser--owner-client "")
              :act-state (or egfx-browser--act-state "idle")
              :act-kind (or egfx-browser--act-kind "")
              :act-msg (or egfx-browser--act-msg "")
              :need-human (and egfx-browser--need-human t)
              :zoom-override (and (not egfx-browser--private)
                                  (egfx-browser--zoom-persistable-url-p egfx-browser--url)
                                  (let ((egfx-browser--store-dir-override egfx-browser--profile-dir))
                                    (and (egfx-browser--store-site-zoom-get
                                          (egfx-browser--origin-of egfx-browser--url))
                                         t)))
              :web-focused (and egfx-browser--web-focused t)
              :input-active (and egfx-browser--input-active t)
              :widget-active (and egfx-browser--widget-active t)
              :passthrough (and egfx-browser--passthrough t)
              :hover-url egfx-browser--hover-url
              :security (egfx-browser--security-state)
              :private (and egfx-browser--private t)
              :profile (or egfx-browser--profile-name "default")
              :profile-directory (or egfx-browser--profile-dir (egfx-browser--active-profile-dir))
              :user-agent egfx-browser--user-agent
              :proxy egfx-browser--proxy
              :adblock-enabled (and egfx-browser-adblock-enabled t)
              :adblock-site-allowed (and (egfx-browser--adblock-site-allowed-p
                                          egfx-browser--url egfx-browser--profile-dir)
                                         t)
              :bookmarked (and (egfx-browser--bookmarked-buffer-p buf) t)
              :pinned (and egfx-browser--pinned t)
              :suspended (and egfx-browser--suspended t)
              :last-active (float (or egfx-browser--last-active 0.0))
              :tab-history-count (length egfx-browser--tab-history)
              :find-query egfx-browser--find-query
              :find-found egfx-browser--find-found
              :find-index (or egfx-browser--find-index 0)
              :find-count (or egfx-browser--find-count 0)
              :find-case-sensitive (and egfx-browser--find-case-sensitive t)
              :playing-audio (and egfx-browser--playing-audio t)
              :muted (and egfx-browser--muted t)
              :color-scheme (egfx-browser--dark-mode-effective buf)
              :color-scheme-source (egfx-browser--dark-mode-source buf)
              :font-override (and (egfx-browser--font-override-effective buf) t)
              :font-override-source (egfx-browser--font-override-source buf)
              :reader-mode (and egfx-browser--reader-active t)
              :header-line (and egfx-browser--show-header-line t)
              :pip-frame (and (framep egfx-browser--pip-frame)
                              (frame-live-p egfx-browser--pip-frame)
                              (eq egfx-browser--pip-buffer buf)
                              t)
              :console-count (length egfx-browser--console-logs)
              :last-error (and egfx-browser--last-error
                               (copy-sequence egfx-browser--last-error))
              :pending-load (and egfx-browser--pending-load t)
              :engine (egfx-browser--engine-symbol)
              :capabilities (egfx-browser-capabilities buf)
              :backend (and info (plist-get info :backend))
              :live (and live t))))))

(defun egfx-browser-close (&optional force)
  "Close current `egfx-browser' buffer and focus its parent or adjacent tab.
Pinned Dock tabs are protected from accidental `q' / close: without prefix arg
FORCE (`C-u'), drifted pinned tabs snap back to their anchored home URL and
already-home pinned tabs switch focus away without closing."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (if (and egfx-browser--pinned (not force))
      (let ((home (string-trim (or egfx-browser--pinned-home-url ""))))
        (if (and (not (string-empty-p home))
                 (not (equal home egfx-browser--url)))
            (progn
              (egfx-browser-pinned-reset (current-buffer))
              (when (called-interactively-p 'any)
                (egfx-browser--notify
                 "Pinned Dock reset to home URL (use C-u q or unpin to close)")))
          (let* ((others (delq (current-buffer)
                               (copy-sequence (egfx-browser--ordered-tabs))))
                 (unpinned (cl-find-if-not
                            (lambda (b) (buffer-local-value 'egfx-browser--pinned b))
                            others))
                 (next (or unpinned (car others))))
            (if (buffer-live-p next)
                (egfx-browser--switch-browser-window-to next)
              (quit-window))
            (when (called-interactively-p 'any)
              (egfx-browser--notify
               "Pinned Dock tab kept alive (use C-u q or unpin to close)"))))
        t)
    (ignore-errors (egfx-browser--flush-remote-auth-sync 0.20 (current-buffer)))
    (egfx-browser--close-buffer (current-buffer))
    t))

(defun egfx-browser-close-all (&optional include-pinned)
  "Close all live `egfx-browser' buffers.
Pinned buffers are preserved unless INCLUDE-PINNED (prefix arg) is non-nil.
Prompts for confirmation interactively when closing more than one tab."
  (interactive "P")
  (let ((targets
         (cl-remove-if-not
          (lambda (buf)
            (and (buffer-live-p buf)
                 (with-current-buffer buf
                   (and (derived-mode-p 'egfx-browser-mode)
                        (or include-pinned (not egfx-browser--pinned))))))
          (copy-sequence (or (egfx-browser--all-buffers) (buffer-list))))))
    (if (and (called-interactively-p 'any)
             (> (length targets) 1)
             (not (y-or-n-p (format "Close %d browser tabs? " (length targets)))))
        0
      (let ((count 0)
            (bg-targets nil)
            (vis-targets nil))
        (egfx-browser--spare-discard)
        (egfx-browser--transition-cover-clear nil)
        (dolist (buf targets)
          (if (or (get-buffer-window-list buf nil t)
                  (eq buf egfx-browser--split-secondary-buffer))
              (push buf vis-targets)
            (push buf bg-targets)))
        (when bg-targets
          (egfx-with-sync-inhibited
            (dolist (buf (nreverse bg-targets))
              (when (buffer-live-p buf)
                (when-let* ((cv (egfx-browser--canvas-of buf)))
                  (with-current-buffer buf (setq egfx-browser--canvas nil))
                  (egfx-browser--retire-canvas-for-close cv))
                (kill-buffer buf)
                (cl-incf count))))
          (egfx-browser--flush-deferred-close-canvases))
        (dolist (buf (nreverse vis-targets))
          (when (buffer-live-p buf)
            (egfx-browser--close-buffer buf)
            (cl-incf count)))
        count))))

;; ---------------------------------------------------------------------------
;; Activity Status Bus (`OSC 7501' Parity) & Broker Reverse-RPC Actions
;; ---------------------------------------------------------------------------

(defun egfx-browser-tab-set-activity (state &optional kind message need-human buffer)
  "Set `OSC 7501'-style activity STATE on BUFFER (default current).
STATE is one of \"idle\", \"working\", \"blocked\", \"done\", or \"error\"."
  (interactive
   (list (completing-read "Tab activity state: "
                          '("working" "blocked" "done" "error" "idle")
                          nil t nil nil "blocked")
         (read-string "Activity kind (auth/captcha/agent/custom): " "auth")
         (read-string "Activity message: " "Action required")
         t))
  (let ((buf (or buffer (current-buffer))))
    (unless (buffer-live-p buf)
      (user-error "Browser buffer is not live"))
    (with-current-buffer buf
      (egfx-browser--ensure-buffer)
      (let* ((st (or state "working"))
             (nh (if (null need-human) (equal st "blocked") (and need-human t)))
             (tid (egfx-browser--ensure-tab-id buf)))
        (setq egfx-browser--act-state st
              egfx-browser--act-kind (or kind "")
              egfx-browser--act-msg (or message "")
              egfx-browser--need-human nh)
        (egfx-browser--session-mark-dirty t)
        (when (egfx-browser--client-connected-p)
          (egfx-browser--client-rpc
           "activity.set"
           `(("tab_id" . ,tid)
             ("session_id" . ,(egfx-browser--active-session))
             ("state" . ,st)
             ("kind" . ,(or kind ""))
             ("msg" . ,(or message ""))
             ("need_human" . ,(if nh t :json-false)))))
        (egfx-browser--refresh-chrome)
        (egfx-browser--tabs-schedule-refresh)
        (let ((pl (list :tab-id tid
                        :session (egfx-browser--active-session)
                        :state st
                        :kind (or kind "")
                        :message (or message "")
                        :need-human nh
                        :url egfx-browser--url
                        :title egfx-browser--title)))
          (run-hook-with-args 'egfx-browser-status-hook pl)
          pl)))))

(defun egfx-browser-tab-resolve-activity (&optional tab-id-or-buffer)
  "Clear `blocked' / `need=human' activity on TAB-ID-OR-BUFFER and wake waiters."
  (interactive)
  (let* ((buf (cond
               ((bufferp tab-id-or-buffer) tab-id-or-buffer)
               ((stringp tab-id-or-buffer)
                (egfx-browser--client-find-buffer-by-tab-id tab-id-or-buffer))
               ((derived-mode-p 'egfx-browser-mode) (current-buffer))
               (t (cl-find-if
                   (lambda (b) (buffer-local-value 'egfx-browser--need-human b))
                   (egfx-browser--ordered-tabs))))))
    (unless (buffer-live-p buf)
      (user-error "No blocked browser tab found"))
    (with-current-buffer buf
      (let ((tid (egfx-browser--ensure-tab-id buf)))
        (setq egfx-browser--act-state "idle"
              egfx-browser--act-kind ""
              egfx-browser--act-msg ""
              egfx-browser--need-human nil)
        (egfx-browser--session-mark-dirty t)
        (when (egfx-browser--client-connected-p)
          (egfx-browser--client-rpc
           "activity.resolve"
           `(("tab_id" . ,tid)
             ("session_id" . ,(egfx-browser--active-session)))))
        (egfx-browser--refresh-chrome)
        (egfx-browser--tabs-schedule-refresh)
        (run-hook-with-args
         'egfx-browser-status-hook
         (list :tab-id tid
               :session (egfx-browser--active-session)
               :state "idle"
               :kind ""
               :message ""
               :need-human nil
               :url egfx-browser--url
               :title egfx-browser--title))
        (when (called-interactively-p 'any)
          (message "Resolved human-action status for tab %s" tid))
        t))))

(defun egfx-browser--export-buffer-cookies-async (buffer callback &optional all-domains)
  "Export `HttpOnly'-inclusive JSON cookie list for BUFFER and call CALLBACK.
When ALL-DOMAINS is non-nil, exports all cookies in BUFFER's profile store."
  (if (not (buffer-live-p buffer))
      (funcall callback nil)
    (with-current-buffer buffer
      (if (and egfx-browser--canvas
               (egfx-live-p egfx-browser--canvas)
               (not egfx-browser--private))
          (let* ((rid (cl-incf egfx-browser--next-privacy-req-id))
                 (dom (if all-domains
                          ""
                        (or (and (stringp egfx-browser--url)
                                 (egfx-browser--store-host-of-url egfx-browser--url))
                            "")))
                 (root (if (string-empty-p dom)
                           ""
                         (egfx-browser--privacy-root-domain dom)))
                 (done nil)
                 (tm nil))
            (puthash rid
                     (lambda (ok json _err)
                       (unless done
                         (setq done t)
                         (when (timerp tm) (cancel-timer tm))
                         (let ((arr (and ok (stringp json)
                                         (ignore-errors
                                           (json-parse-string json
                                                              :object-type 'alist
                                                              :array-type 'list
                                                              :false-object :json-false)))))
                           (funcall callback (if (listp arr) arr nil)))))
                     egfx-browser--cookies-list-callbacks)
            (if (egfx-browser--call egfx-browser--canvas 'export-cookies rid root)
                (setq tm (run-at-time
                          2.0 nil
                          (lambda ()
                            (unless done
                              (setq done t)
                              (remhash rid egfx-browser--cookies-list-callbacks)
                              (funcall callback nil)))))
              (remhash rid egfx-browser--cookies-list-callbacks)
              (setq done t)
              (funcall callback nil)))
        (funcall callback nil)))))

(defun egfx-browser--exported-json-cookies-to-plists (cookie-alists)
  "Convert exported JSON COOKIE-ALISTS into `egfx-browser--import-inject' plists."
  (let ((out nil))
    (dolist (c cookie-alists)
      (let ((nm (alist-get 'name c))
            (vl (alist-get 'value c))
            (dm (alist-get 'domain c)))
        (when (and (stringp nm) (not (string-empty-p nm))
                   (stringp dm) (not (string-empty-p dm))
                   (stringp vl))
          (push (list :name nm
                      :value vl
                      :domain dm
                      :path (or (alist-get 'path c) "/")
                      :expires (float (or (alist-get 'expires c) 0.0))
                      :secure (eq (alist-get 'secure c) t)
                      :http-only (eq (alist-get 'httpOnly c) t)
                      :same-site (or (alist-get 'sameSite c) ""))
                out))))
    (nreverse out)))

(defun egfx-browser--export-tab-handoff-async (buffer callback)
  "Capture live checkpoint and `HttpOnly' cookies from BUFFER into CALLBACK."
  (egfx-browser--capture-live-checkpoint
   buffer
   (lambda (_entry)
     (egfx-browser--export-buffer-cookies-async
      buffer
      (lambda (cookies)
        (if (buffer-live-p buffer)
            (with-current-buffer buffer
              (let ((ckpt (ignore-errors
                            (json-parse-string
                             (egfx-browser--build-restore-checkpoint-json buffer)
                             :object-type 'alist))))
                (funcall callback
                         `(("url" . ,(or egfx-browser--url ""))
                           ("title" . ,(or egfx-browser--title ""))
                           ("cookies" . ,(vconcat cookies))
                           ("checkpoint" . ,(or ckpt '()))))))
          (funcall callback '(("cookies" . [])))))))))

(defun egfx-browser--apply-attached-handoff (buf tab handoff)
  "Mount BUF locally in Emacs after receiving HANDOFF cookies and checkpoint."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let* ((new-url (or (alist-get 'url handoff)
                          (alist-get 'url tab)
                          egfx-browser--url))
             (new-ttl (or (alist-get 'title handoff)
                          (alist-get 'title tab)
                          egfx-browser--title))
             (ckpt (alist-get 'checkpoint handoff))
             (raw-cks (append (alist-get 'cookies handoff) nil))
             (raw-stg (alist-get 'storage handoff))
             (ck-plists (egfx-browser--exported-json-cookies-to-plists raw-cks)))
        (when (and raw-stg egfx-browser--profile-dir)
          (egfx-browser--stage-remote-storage-origins egfx-browser--profile-dir raw-stg))
        (setq egfx-browser--host-mode "embedded"
              egfx-browser--owner-client (egfx-browser--client-id)
              egfx-browser--url new-url
              egfx-browser--title (or new-ttl ""))
        (when ckpt
          (when (numberp (alist-get 'sx ckpt))
            (setq egfx-browser--scroll-x (round (alist-get 'sx ckpt))))
          (when (numberp (alist-get 'sy ckpt))
            (setq egfx-browser--scroll-y (round (alist-get 'sy ckpt))))
          (when (numberp (alist-get 'ratio ckpt))
            (setq egfx-browser--scroll-ratio (float (alist-get 'ratio ckpt))))
          (when (numberp (alist-get 'mediaTime ckpt))
            (setq egfx-browser--media-time (float (alist-get 'mediaTime ckpt))))
          (when (alist-get 'drafts ckpt)
            (setq egfx-browser--drafts-json (json-encode (alist-get 'drafts ckpt)))))
        (setq egfx-browser--pending-checkpoint
              (egfx-browser--build-restore-checkpoint-json buf))
        (let ((win (or (get-buffer-window buf t)
                       (egfx-browser--target-browser-window)
                       (selected-window))))
          (when (window-live-p win)
            (set-window-buffer win buf)
            (if (null ck-plists)
                (egfx-browser--mount-in-window buf win)
              (let ((target-url egfx-browser--url))
                (setq egfx-browser--url "about:blank")
                (egfx-browser--mount-in-window buf win)
                (setq egfx-browser--url target-url)
                (if egfx-browser--canvas
                    (egfx-browser--import-inject
                     buf ck-plists nil nil
                     (lambda (_ok _cnt _err)
                       (when (and (buffer-live-p buf)
                                  (with-current-buffer buf egfx-browser--canvas))
                         (egfx-browser--dispatch-canvas-load buf target-url)))
                     nil)
                  (setq egfx-browser--pending-load t))))))
        (egfx-browser--session-mark-dirty t)
        (egfx-browser--refresh-chrome)
        (egfx-browser--tabs-refresh-buffer)))))

(defun egfx-browser--resolve-action-buffer (tab-id)
  "Locate live `egfx-browser-mode' buffer for reverse RPC TAB-ID."
  (or (and (stringp tab-id)
           (not (string-empty-p tab-id))
           (egfx-browser--client-find-buffer-by-tab-id tab-id))
      (egfx-browser--active-browser-buffer)
      (car (egfx-browser--ordered-tabs))))

(defun egfx-browser--ensure-mounted-for-action (buf after-fn err-fn)
  "Ensure BUF has a live mounted WebView before running `(funcall AFTER-FN BUF)'."
  (if (not (buffer-live-p buf))
      (funcall err-fn "Target browser buffer is not open" "notfound")
    (with-current-buffer buf
      (if (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
          (funcall after-fn buf)
        (let ((win (or (get-buffer-window buf t)
                       (egfx-browser--target-browser-window)
                       (selected-window))))
          (if (not (window-live-p win))
              (funcall err-fn "No graphical window available to mount lazy tab")
            (set-window-buffer win buf)
            (egfx-browser--mount-in-window buf win)
            (if (not (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas)))
                (funcall err-fn "Native WebView failed to mount")
              ;; Wait briefly for initial load to finish before running DOM action
              (let ((tries 0)
                    (poll nil))
                (setq poll
                      (lambda ()
                        (if (not (buffer-live-p buf))
                            (funcall err-fn "Buffer closed during load")
                          (with-current-buffer buf
                            (if (or (not egfx-browser--loading) (>= tries 40))
                                (funcall after-fn buf)
                              (cl-incf tries)
                              (run-at-time 0.1 nil poll))))))
                (run-at-time 0.15 nil poll)))))))))

(defun egfx-browser--register-client-actions ()
  "Register all reverse RPC `client.perform' handlers with `egfx-browser-client'."
  (egfx-browser--client-register-action
   "page.extract"
   (lambda (tab-id args ok-fn err-fn)
     (let ((buf (egfx-browser--resolve-action-buffer tab-id))
           (fmt (or (alist-get 'format args) "md"))
           (full (not (eq (alist-get 'full_page args) nil))))
       (egfx-browser--ensure-mounted-for-action
        buf
        (lambda (b)
          (with-current-buffer b
            (let ((mode (cond ((equal fmt "reader") "reader-emacs")
                              ((equal fmt "org") "clip-org")
                              (t "clip-md"))))
              (egfx-browser--clip-engine-eval
               `((mode . ,mode) (fullPage . ,(if full t :json-false)))
               (lambda (ok val)
                 (if (not ok)
                     (funcall err-fn "Clip engine evaluation failed")
                   (let ((parsed (ignore-errors
                                   (json-parse-string val
                                                      :object-type 'alist
                                                      :false-object :json-false
                                                      :null-object nil))))
                     (if parsed
                         (progn
                           (when (and (equal fmt "text")
                                      (null (alist-get 'text parsed)))
                             (push (cons 'text (or (alist-get 'markdown parsed)
                                                   (alist-get 'org parsed)
                                                   ""))
                                   parsed))
                           (funcall ok-fn parsed))
                       (funcall ok-fn `(("ok" . t)
                                        ("markdown" . ,(or val ""))
                                        ("text" . ,(or val ""))))))))))))
        err-fn))))

  (egfx-browser--client-register-action
   "page.eval"
   (lambda (tab-id args ok-fn err-fn)
     (let ((buf (egfx-browser--resolve-action-buffer tab-id))
           (script (or (alist-get 'script args) "")))
       (egfx-browser--ensure-mounted-for-action
        buf
        (lambda (b)
          (with-current-buffer b
            (egfx-browser-eval-js
             script
             (lambda (ok val)
               (if ok
                   (funcall ok-fn `(("ok" . t) ("value" . ,(or val ""))))
                 (funcall err-fn (or val "JavaScript evaluation error")))))))
        err-fn))))

  (egfx-browser--client-register-action
   "page.navigate"
   (lambda (tab-id args ok-fn err-fn)
     (let ((buf (egfx-browser--resolve-action-buffer tab-id))
           (url (egfx-browser--normalize-target (or (alist-get 'url args) ""))))
       (if (not (buffer-live-p buf))
           (funcall err-fn "No browser buffer found" "notfound")
         (with-current-buffer buf
           (egfx-browser-goto url)
           (funcall ok-fn `(("ok" . t) ("url" . ,url))))))))

  (dolist (pair '(("page.reload"  . egfx-browser-reload)
                  ("page.back"    . egfx-browser-back)
                  ("page.forward" . egfx-browser-forward)))
    (let ((act (car pair))
          (fn (cdr pair)))
      (egfx-browser--client-register-action
       act
       (lambda (tab-id _args ok-fn err-fn)
         (let ((buf (egfx-browser--resolve-action-buffer tab-id)))
           (if (not (buffer-live-p buf))
               (funcall err-fn "No browser buffer found" "notfound")
             (with-current-buffer buf
               (funcall fn)
               (funcall ok-fn '(("ok" . t))))))))))

  (egfx-browser--client-register-action
   "page.mute"
   (lambda (tab-id args ok-fn err-fn)
     (let ((buf (egfx-browser--resolve-action-buffer tab-id))
           (muted (and (alist-get 'muted args) t)))
       (if (not (buffer-live-p buf))
           (funcall err-fn "No browser buffer found" "notfound")
         (with-current-buffer buf
           (setq egfx-browser--muted muted)
           (when egfx-browser--canvas
             (egfx-browser--call egfx-browser--canvas 'set-muted muted))
           (egfx-browser--session-mark-dirty)
           (egfx-browser--refresh-chrome)
           (funcall ok-fn `(("ok" . t) ("muted" . ,(if muted t :json-false)))))))))

  (egfx-browser--client-register-action
   "page.zoom"
   (lambda (tab-id args ok-fn err-fn)
     (let ((buf (egfx-browser--resolve-action-buffer tab-id))
           (z (float (or (alist-get 'zoom args) 1.0))))
       (if (not (buffer-live-p buf))
           (funcall err-fn "No browser buffer found" "notfound")
         (with-current-buffer buf
           (setq egfx-browser--zoom z)
           (when egfx-browser--canvas
             (egfx-browser--call egfx-browser--canvas 'set-zoom z))
           (egfx-browser--session-mark-dirty)
           (egfx-browser--refresh-chrome)
           (funcall ok-fn `(("ok" . t) ("zoom" . ,z))))))))

  (egfx-browser--client-register-action
   "page.screenshot"
   (lambda (tab-id args ok-fn err-fn)
     (let ((buf (egfx-browser--resolve-action-buffer tab-id))
           (path (or (alist-get 'path args) ""))
           (full (and (alist-get 'full_page args) t)))
       (egfx-browser--ensure-mounted-for-action
        buf
        (lambda (b)
          (with-current-buffer b
            (egfx-browser-screenshot
             path full
             (lambda (ok out err)
               (if ok
                   (funcall ok-fn `(("ok" . t) ("path" . ,out)))
                 (funcall err-fn (or err "Screenshot failed")))))))
        err-fn))))

  (egfx-browser--client-register-action
   "page.pdf"
   (lambda (tab-id args ok-fn err-fn)
     (let* ((buf (egfx-browser--resolve-action-buffer tab-id))
            (path (or (alist-get 'path args) ""))
            (has-pag (assq 'paginated args))
            (mode (and has-pag (if (cdr has-pag) 'paginated 'continuous))))
       (egfx-browser--ensure-mounted-for-action
        buf
        (lambda (b)
          (with-current-buffer b
            (egfx-browser-export-pdf
             path
             (lambda (ok out err)
               (if ok
                   (funcall ok-fn `(("ok" . t) ("path" . ,out)))
                 (funcall err-fn (or err "PDF export failed"))))
             mode)))
        err-fn))))

  (dolist (pair '(("page.cookies.get"    . get-cookies)
                  ("page.cookies.export" . export-cookies)))
    (let ((act (car pair))
          (method (cdr pair)))
      (egfx-browser--client-register-action
       act
       (lambda (tab-id args ok-fn err-fn)
         (let ((buf (egfx-browser--resolve-action-buffer tab-id)))
           (egfx-browser--ensure-mounted-for-action
            buf
            (lambda (b)
              (with-current-buffer b
                (let* ((rid (cl-incf egfx-browser--next-privacy-req-id))
                       (arg-dom (alist-get 'domain args))
                       (want-storage (and (equal act "page.cookies.export")
                                          (alist-get 'include_storage args)
                                          (not (eq (alist-get 'include_storage args) :json-false))))
                       (cur-host (or (egfx-browser--store-host-of-url egfx-browser--url) ""))
                       (cur-root (if (string-empty-p cur-host) ""
                                   (egfx-browser--privacy-root-domain cur-host)))
                       (filters (cond
                                 ((and (stringp arg-dom) (not (string-empty-p (string-trim arg-dom))))
                                  (egfx-browser--cookie-normalize-domain-filters arg-dom))
                                 ((not (string-empty-p cur-root)) (list cur-root))
                                 (t nil)))
                       (target (cond
                                ((eq filters 'all) "")
                                ((and (listp filters) (= (length filters) 1)) (car filters))
                                (t ""))))
                  (puthash rid
                           (lambda (ok json err)
                             (if (not ok)
                                 (funcall err-fn (or err "Cookie query failed"))
                               (let* ((parsed (or (ignore-errors
                                                    (json-parse-string json
                                                                       :object-type 'alist
                                                                       :array-type 'list
                                                                       :false-object :json-false))
                                                  nil))
                                      (filtered (if (and (listp filters) filters)
                                                    (cl-remove-if-not
                                                     (lambda (c)
                                                       (egfx-browser--cookie-domain-matches-filters-p
                                                        (alist-get 'domain c) filters))
                                                     parsed)
                                                  parsed))
                                      (arr (vconcat filtered)))
                                 (if (and want-storage
                                          (not (string-empty-p cur-host))
                                          (egfx-browser--cookie-domain-matches-filters-p cur-host filters))
                                     (egfx-browser--capture-origin-local-storage
                                      b
                                      (lambda (orig)
                                        (let ((orig-vec
                                               (if (and (listp orig) (alist-get 'origin orig))
                                                   (vector
                                                    `(("origin" . ,(alist-get 'origin orig))
                                                      ("localStorage"
                                                       . ,(vconcat (alist-get 'localStorage orig)))))
                                                 [])))
                                          (funcall ok-fn
                                                   `(("ok" . t)
                                                     ("cookies" . ,arr)
                                                     ("origins" . ,orig-vec))))))
                                   (funcall ok-fn `(("ok" . t) ("cookies" . ,arr)))))))
                           egfx-browser--cookies-list-callbacks)
                  (unless (egfx-browser--call egfx-browser--canvas method rid target)
                    (remhash rid egfx-browser--cookies-list-callbacks)
                    (funcall err-fn (format "Native backend lacks %s" method))))))
            err-fn))))))

  (egfx-browser--client-register-action
   "tab.receive_attach"
   (lambda (tab-id args ok-fn _err-fn)
     (let* ((tab (alist-get 'tab args))
            (handoff (alist-get 'handoff args))
            (buf (or (egfx-browser--client-find-buffer-by-tab-id tab-id)
                     (car (egfx-browser--restore-session-entries
                           (list (egfx-browser--client-tab-alist-to-entry tab))
                           t nil)))))
       (egfx-browser--apply-attached-handoff buf tab handoff)
       (funcall ok-fn '(("ok" . t))))))

  (egfx-browser--client-register-action
   "tab.yield"
   (lambda (tab-id _args ok-fn _err-fn)
     (if-let* ((buf (egfx-browser--client-find-buffer-by-tab-id tab-id)))
         (egfx-browser--export-tab-handoff-async
          buf
          (lambda (h)
            (when (buffer-live-p buf)
              (egfx-browser--suspend-buffer buf))
            (funcall ok-fn h)))
       (funcall ok-fn '(("cookies" . []))))))

  (egfx-browser--client-register-action
   "ui.select_session"
   (lambda (_tab-id args ok-fn _err-fn)
     (let ((sid (or (alist-get 'session_id args) "default")))
       (egfx-browser-session-switch sid)
       (funcall ok-fn `(("ok" . t) ("session_id" . ,sid))))))

  (egfx-browser--client-register-action
   "ui.select_tab"
   (lambda (tab-id _args ok-fn err-fn)
     (let ((buf (egfx-browser--resolve-action-buffer tab-id)))
       (if (not (buffer-live-p buf))
           (funcall err-fn "Tab not found" "notfound")
         (egfx-browser--switch-browser-window-to buf)
         (funcall ok-fn '(("ok" . t)))))))

  (egfx-browser--client-register-action
   "page.io_bus"
   (lambda (tab-id args ok-fn err-fn)
     (let ((buf (egfx-browser--resolve-action-buffer tab-id))
           (script (or (alist-get 'script args) "")))
       (egfx-browser--ensure-mounted-for-action
        buf
        (lambda (b)
          (with-current-buffer b
            (egfx-browser-eval-js
             script
             (lambda (ok val)
               (if ok
                   (funcall ok-fn `(("ok" . t) ("value" . ,(or val ""))))
                 (funcall err-fn (or val "I/O bus evaluation error")))))))
        err-fn))))

  (egfx-browser--client-register-action
   "ui.sidebar_toggle"
   (lambda (_tab-id _args ok-fn _err-fn)
     (egfx-browser-sidebar-toggle)
     (funcall ok-fn '(("ok" . t))))))

(egfx-browser--register-client-actions)

;; ---------------------------------------------------------------------------
;; Multi-Path P2P UDP + SSH Remote Browser Federation Commands
;; ---------------------------------------------------------------------------

(defvar egfx-browser--remote-host-history nil
  "Minibuffer history dedicated to `egfx-browser-remote-connect' hostnames.")

(defun egfx-browser--remote-host-candidates ()
  "Return completion candidates of active remotes and `~/.ssh/config' hosts."
  (let ((hosts nil))
    (dolist (r (ignore-errors (egfx-browser--client-read-live-remotes)))
      (when-let* ((h (alist-get 'host r))
                  ((stringp h))
                  ((not (string-empty-p h))))
        (push h hosts)))
    (let ((cfg (expand-file-name "~/.ssh/config")))
      (when (file-readable-p cfg)
        (with-temp-buffer
          (insert-file-contents cfg)
          (goto-char (point-min))
          (while (re-search-forward "^[ \t]*Host[ \t]+\\(.+\\)$" nil t)
            (dolist (tok (split-string (match-string 1) "[ \t]+" t))
              (unless (or (string-prefix-p "#" tok)
                          (string-prefix-p "!" tok)
                          (string-match-p "[*?]" tok))
                (push tok hosts)))))))
    (delete-dups (nreverse hosts))))

(defun egfx-browser--sanitize-remote-slug (host)
  "Convert HOST string into a profile-safe slug matching `remote_bridge.py'."
  (let* ((raw (string-trim (or host "")))
         (s1 (replace-regexp-in-string "[^A-Za-z0-9_-]+" "-" raw))
         (s2 (replace-regexp-in-string "\\`[-_]+\\|[-_]+\\'" "" s1))
         (s3 (if (or (string-empty-p s2)
                     (not (string-match-p "\\`[A-Za-z0-9]" s2)))
                 (if (string-empty-p s2) "ssh" (concat "h-" s2))
               s2)))
    (substring s3 0 (min 48 (length s3)))))

(defun egfx-browser--preload-local-remote-vaults (session-id profile-dir)
  "Pre-stage cached runtime cookies and web storage for SESSION-ID in <1ms."
  (let* ((rdir (egfx-browser--client-runtime-dir))
         (safe-sid (egfx-browser--sanitize-remote-slug
                    (string-replace ":" "-" session-id)))
         (ck-file (expand-file-name (format "cookies-%s.json" safe-sid) rdir))
         (st-file (expand-file-name (format "storage-%s.json" safe-sid) rdir)))
    (when (file-readable-p st-file)
      (when-let* ((raw-st (ignore-errors
                            (with-temp-buffer
                              (insert-file-contents st-file)
                              (json-parse-string (buffer-string)
                                                 :object-type 'hash-table)))))
        (egfx-browser--stage-remote-storage-origins profile-dir raw-st)))
    (when (file-readable-p ck-file)
      (when-let* ((raw-ck (ignore-errors
                            (with-temp-buffer
                              (insert-file-contents ck-file)
                              (json-parse-string (buffer-string)
                                                 :object-type 'alist
                                                 :array-type 'list
                                                 :false-object :false)))))
        (egfx-browser--stage-remote-profile-cookies profile-dir raw-ck)))))

(defun egfx-browser--reconcile-remote-session-tabs (rsid rprof proxy egress remote-tabs offline-cached otab)
  "Diff-reconcile authoritative REMOTE-TABS into already-open RSID buffers.
Updates changed URLs, titles, tab order, and closed tabs without reloading
unchanged live WebViews."
  (let ((egfx-browser--client-reconciling t)
        (egfx-browser--switching-session t)
        (seen (make-hash-table :test #'equal))
        (ordered-bufs nil)
        (otab-tid (and otab (alist-get 'tab_id otab))))
    (dolist (rtab remote-tabs)
      (let* ((tid (alist-get 'tab_id rtab))
             (new-u (or (alist-get 'url rtab) ""))
             (is-act (eq (alist-get 'active rtab) t))
             (buf (and (stringp tid) (egfx-browser--client-find-buffer-by-tab-id tid))))
        (when (stringp tid)
          (puthash tid t seen))
        (if (buffer-live-p buf)
            (progn
              (push buf ordered-bufs)
              (with-current-buffer buf
                (let ((old-proxy egfx-browser--proxy)
                      (old-u egfx-browser--url)
                      (had-err egfx-browser--error-page-active))
                  (setq egfx-browser--profile-name (or rprof egfx-browser--profile-name)
                        egfx-browser--proxy (or proxy egfx-browser--proxy)
                        egfx-browser--pinned (and (eq (alist-get 'pinned rtab) t) t))
                  (egfx-browser--client-apply-tab-meta buf rtab nil)
                  (egfx-browser--update-buffer-name)
                  (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
                    (let ((rearm-ckpt
                           (lambda ()
                             (let ((rsx (or (alist-get 'scroll_x rtab) egfx-browser--scroll-x 0))
                                   (rsy (or (alist-get 'scroll_y rtab) egfx-browser--scroll-y 0))
                                   (rrat (float (or (alist-get 'scroll_ratio rtab)
                                                    egfx-browser--scroll-ratio 0.0)))
                                   (rdrafts (or (alist-get 'drafts_json rtab)
                                                egfx-browser--drafts-json "{}"))
                                   (rmtime (float (or (alist-get 'media_time rtab)
                                                      egfx-browser--media-time 0.0)))
                                   (ranch (or (alist-get 'anchor_json rtab)
                                              egfx-browser--anchor-json "{}")))
                               (setq egfx-browser--scroll-x rsx
                                     egfx-browser--scroll-y rsy
                                     egfx-browser--scroll-ratio rrat
                                     egfx-browser--drafts-json rdrafts
                                     egfx-browser--media-time rmtime
                                     egfx-browser--anchor-json ranch
                                     egfx-browser--pending-scroll
                                     (when (or (> rsx 0) (> rsy 0)) (cons rsx rsy))
                                     egfx-browser--pending-checkpoint
                                     (when (or (> rsx 0) (> rsy 0) (> rrat 0.0) (> rmtime 0.5)
                                               (not (equal rdrafts "{}")))
                                       (egfx-browser--build-restore-checkpoint-json buf)))))))
                      (cond
                       ((and (null old-proxy) proxy
                             (or had-err (equal egress "full")))
                        (funcall rearm-ckpt)
                        (let ((win (get-buffer-window buf t)))
                          (egfx-browser--suspend-buffer buf)
                          (setq egfx-browser--url new-u
                                egfx-browser--error-page-active nil
                                egfx-browser--last-error nil)
                          (when (window-live-p win)
                            (egfx-browser--mount-in-window buf win))))
                       ((or had-err
                            (and (not (string-empty-p new-u))
                                 (not (string= new-u "about:blank"))
                                 (not (equal new-u old-u))))
                        (funcall rearm-ckpt)
                        (setq egfx-browser--error-page-active nil
                              egfx-browser--last-error nil
                              egfx-browser--error-url nil
                              egfx-browser--url new-u)
                        (egfx-browser--dispatch-canvas-load buf new-u))))))))
          (let* ((need-fg (and is-act (null (egfx-browser--active-browser-buffer))))
                 (nbuf (car (egfx-browser--restore-session-entries
                             (list (egfx-browser--client-tab-alist-to-entry rtab))
                             (not need-fg) nil))))
            (when (buffer-live-p nbuf)
              (push nbuf ordered-bufs))))))
    (unless offline-cached
      (dolist (b (copy-sequence (egfx-browser--all-buffers)))
        (when (and (buffer-live-p b)
                   (not (buffer-local-value 'egfx-browser--private b)))
          (let ((btid (buffer-local-value 'egfx-browser--tab-id b))
                (bu (buffer-local-value 'egfx-browser--url b)))
            (when (and (stringp btid)
                       (not (equal btid otab-tid))
                       (not (gethash btid seen))
                       (not (and (null remote-tabs)
                                 (string= (or bu "") "about:blank"))))
              (kill-buffer b))))))
    (when ordered-bufs
      (setq egfx-browser--tab-order (nreverse ordered-bufs)))
    (ignore-errors (egfx-browser--session-flush-now rsid t))))

(defun egfx-browser--apply-remote-connect-result (res &optional interactive-p)
  "Apply `remote.connect' RPC response RES non-destructively to local Emacs."
  (let* ((rem (alist-get 'remote res))
         (rsid (alist-get 'session_id rem))
         (rprof (alist-get 'profile rem))
         (proxy (alist-get 'proxy rem))
         (lstate (or (alist-get 'link_state rem) "connected"))
         (tr (or (alist-get 'transport rem) "ssh"))
         (rtt (alist-get 'rtt_ms rem))
         (egress (or (alist-get 'egress_mode rem) "split"))
         (offline-cached (eq (alist-get 'offline_cached res) t))
         (remote-tabs (append (alist-get 'tabs res) nil))
         (synced (or (alist-get 'synced_tabs res) (length remote-tabs)))
         (otab (alist-get 'opened_tab res))
         (cks (or (alist-get 'handoff_cookies res) (alist-get 'cookies res)))
         (stg (or (alist-get 'handoff_storage res) (alist-get 'storage res)))
         (ckpt (alist-get 'handoff_checkpoint res)))
    (egfx-browser--client-cache-remote-entry rem)
    (when (and (fboundp 'egfx-mesh-set-active-node)
               (stringp (alist-get 'host rem))
               (not (string-empty-p (alist-get 'host rem))))
      (funcall 'egfx-mesh-set-active-node (alist-get 'host rem)))
    (when (and (stringp rprof) (not (string-empty-p rprof)))
      (let* ((pdir (egfx-browser--profile-dir-for rprof))
             (mounted-buf
              (cl-find-if
               (lambda (b)
                 (and (buffer-live-p b)
                      (equal (buffer-local-value 'egfx-browser--profile-name b) rprof)
                      (buffer-local-value 'egfx-browser--canvas b)))
               (egfx-browser--all-buffers))))
        (unless (string= rprof "default")
          (ignore-errors (make-directory pdir t)))
        (egfx-browser--stage-remote-storage-origins pdir stg)
        (if (and (buffer-live-p mounted-buf) (> (length cks) 0))
            (let ((plists (egfx-browser--exported-json-cookies-to-plists
                           (append cks nil))))
              (when plists
                (ignore-errors
                  (egfx-browser--import-inject mounted-buf plists nil nil #'ignore nil))))
          (egfx-browser--stage-remote-profile-cookies pdir cks))))
    (when (and rsid (not (equal (egfx-browser--active-session) rsid)))
      (ignore-errors (egfx-browser-session-switch rsid)))
    (when rsid
      (egfx-browser--reconcile-remote-session-tabs
       rsid rprof proxy egress remote-tabs offline-cached otab))
    (cond
     ((and otab (let ((ou (alist-get 'url otab)))
                  (and (stringp ou) (not (string-empty-p ou))
                       (let ((tid (alist-get 'tab_id otab)))
                         (not (cl-some (lambda (rt) (equal (alist-get 'tab_id rt) tid))
                                       remote-tabs))))))
      (let* ((tid (alist-get 'tab_id otab))
             (existing-buf (egfx-browser--client-find-buffer-by-tab-id tid))
             (buf (or existing-buf
                      (car (egfx-browser--restore-session-entries
                            (list (egfx-browser--client-tab-alist-to-entry otab))
                            nil nil)))))
        (when (and (buffer-live-p buf) (not existing-buf) (display-graphic-p))
          (with-current-buffer buf
            (setq egfx-browser--profile-name (or rprof egfx-browser--profile-name)
                  egfx-browser--proxy (or proxy egfx-browser--proxy)))
          (egfx-browser--apply-attached-handoff
           buf otab
           `((url . ,(alist-get 'url otab))
             (title . ,(or (alist-get 'title otab) ""))
             (cookies . ,(or cks []))
             (storage . ,stg)
             (checkpoint . ,(or ckpt '())))))))
     ((and otab (alist-get 'tab_id otab))
      (when-let* ((buf (egfx-browser--client-find-buffer-by-tab-id
                        (alist-get 'tab_id otab))))
        (with-current-buffer buf
          (setq egfx-browser--profile-name (or rprof egfx-browser--profile-name)
                egfx-browser--proxy (or proxy egfx-browser--proxy)))
        (when (and (display-graphic-p)
                   (not (eq buf (window-buffer (selected-window)))))
          (egfx-browser--switch-browser-window-to buf))))
     ((and (= synced 0) (null (egfx-browser--all-buffers)))
      (egfx-browser--create-buffer "about:blank" nil nil nil rprof)))
    (egfx-browser--refresh-all-chrome)
    (egfx-browser--tabs-schedule-refresh)
    (when interactive-p
      (if (or offline-cached (equal lstate "offline"))
          (message "Remote %s offline: restored %d cached tab(s); will auto-sync when reachable"
                   (alist-get 'host rem) synced)
        (message "Remote ready: %s [%s%s, %s egress, %d tab(s) synced]"
                 (alist-get 'host rem)
                 tr
                 (if (and (numberp rtt) (> rtt 0))
                     (format " %.1fms" rtt)
                   "")
                 egress
                 synced)))
    res))

(defun egfx-browser-remote-connect (host &optional url remote-session)
  "Connect local 120 FPS `egfx-browser' to Browser Server on HOST.
Restores local cached tabs, `HttpOnly' cookies, `localStorage'/`sessionStorage',
scroll checkpoints, form drafts, and per-tab history immediately in <30ms, then
establishes encrypted P2P UDP hole-punching (or auto-healing SSH fallback) and
reconciles authoritative remote state asynchronously without reloading
unchanged tabs.  Works offline from local cache when HOST is unreachable.
With prefix argument (`C-u'), also prompts for URL and REMOTE-SESSION."
  (interactive
   (let* ((live-hosts
           (delq nil
                 (mapcar (lambda (r) (alist-get 'host r))
                         (ignore-errors (egfx-browser--client-read-live-remotes)))))
          (cands (egfx-browser--remote-host-candidates))
          (def (or (car egfx-browser--remote-host-history)
                   (car live-hosts)))
          (ordered (if def (cons def (delete def (copy-sequence cands))) cands))
          (prompt (if def
                      (format "Connect to Browser Server host (default %s): " def)
                    "Connect to Browser Server host (e.g. lightos): "))
          (picked (string-trim
                   (completing-read prompt ordered nil nil nil
                                    'egfx-browser--remote-host-history def))))
     (if current-prefix-arg
         (let ((u (string-trim
                   (read-string "Also open new URL (optional, empty=none): ")))
               (s (string-trim
                   (read-string "Remote session name (default \"default\"): "
                                nil nil "default"))))
           (list picked
                 (if (string-empty-p u) nil u)
                 (if (string-empty-p s) "default" s)))
       (list picked nil "default"))))
  (let* ((clean-host (string-trim (or host "")))
         (r-sess (if (and (stringp remote-session)
                          (not (string-empty-p (string-trim remote-session))))
                     (string-trim remote-session)
                   "default"))
         (interactive-p (called-interactively-p 'any)))
    (when (string-empty-p clean-host)
      (user-error "Remote host cannot be empty"))
    (let* ((slug (egfx-browser--sanitize-remote-slug clean-host))
           (rprof (format "remote-%s" slug))
           (local-sid (if (string= r-sess "default")
                          (format "remote:%s" slug)
                        (format "remote:%s:%s"
                                slug (egfx-browser--sanitize-remote-slug r-sess))))
           (pdir (egfx-browser--profile-dir-for rprof))
           (cached-entries (ignore-errors (egfx-browser--store-session-load local-sid)))
           (rpc-params `(("host" . ,clean-host)
                         ("url" . ,(or url ""))
                         ("session_id" . ,local-sid)
                         ("remote_session" . ,r-sess)
                         ("open_mode" . "auto")
                         ("allow_offline" . t)
                         ("activate" . t))))
      (ignore-errors (make-directory pdir t))
      (egfx-browser--preload-local-remote-vaults local-sid pdir)
      (egfx-browser-server-connect)
      (if (not interactive-p)
          (let ((res (egfx-browser--client-rpc-sync
                      "remote.connect" rpc-params 25.0)))
            (egfx-browser--apply-remote-connect-result res nil))
        (unless (egfx-browser--client-remote-entry-for rprof local-sid)
          (egfx-browser--client-cache-remote-entry
           `((host . ,clean-host)
             (slug . ,slug)
             (session_id . ,local-sid)
             (profile . ,rprof)
             (transport . "p2p")
             (link_state . "syncing")
             (egress_mode . "split"))))
        (when (and cached-entries
                   (not (equal (egfx-browser--active-session) local-sid)))
          (ignore-errors (egfx-browser-session-switch local-sid)))
        (egfx-browser--refresh-all-chrome)
        (if cached-entries
            (message "Restored %d cached tab(s) for %s; syncing remote state..."
                     (length cached-entries) clean-host)
          (message "Connecting to Browser Server %s..." clean-host))
        (egfx-browser--client-rpc
         "remote.connect"
         rpc-params
         (lambda (res)
           (egfx-browser--apply-remote-connect-result res t))
         (lambda (err)
           (let ((msg (or (alist-get 'message err) "Remote connection failed")))
             (if cached-entries
                 (progn
                   (egfx-browser--client-cache-remote-entry
                    `((host . ,clean-host)
                      (slug . ,slug)
                      (session_id . ,local-sid)
                      (profile . ,rprof)
                      (transport . "offline")
                      (link_state . "offline")
                      (egress_mode . "split")))
                   (egfx-browser--refresh-all-chrome)
                   (message "Remote %s offline (%s); working from local cache"
                            clean-host msg))
               (message "Failed to connect to %s: %s" clean-host msg)))))
        nil))))

(defun egfx-browser-remote-ports (&optional host port)
  "Discover and open listening web/dev ports on connected remote HOST.
Forwards `http://localhost:<PORT>' over the active P2P/SSH tunnel (binding
the exact same local port whenever free so WebSocket HMR and OAuth callbacks
work natively) and opens it at 120 FPS."
  (interactive)
  (egfx-browser-server-connect)
  (let* ((res (egfx-browser--client-rpc-sync
               "remote.ports"
               (if host `(("host" . ,host)) nil)
               8.0))
         (rhost (or (alist-get 'host res) host "remote"))
         (rsid (alist-get 'session_id res))
         (rprof (alist-get 'profile res))
         (ports (append (alist-get 'ports res) nil))
         (chosen-port
          (or port
              (let* ((cands
                      (mapcar
                       (lambda (item)
                         (let ((p (alist-get 'port item))
                               (proc (or (alist-get 'process item) ""))
                               (bind (or (alist-get 'bind item) "0.0.0.0")))
                           (cons (format "http://localhost:%d  [%s%s on %s]"
                                         p
                                         (if (string-empty-p proc) "" (concat proc " @ "))
                                         bind
                                         rhost)
                                 p)))
                       ports))
                     (prompt (if cands
                                 (format "Open %s dev port (or enter port/URL): " rhost)
                               (format "No listening web ports detected on %s; enter port: " rhost)))
                     (pick (completing-read prompt (mapcar #'car cands) nil nil)))
                (cond
                 ((assoc pick cands) (cdr (assoc pick cands)))
                 ((string-match "\\`[0-9]+\\'" (string-trim pick))
                  (string-to-number (string-trim pick)))
                 ((string-match ":\\([0-9]+\\)" pick)
                  (string-to-number (match-string 1 pick)))
                 (t (user-error "Invalid port selection: %s" pick)))))))
    (let* ((fres (egfx-browser--client-rpc-sync
                  "remote.ports"
                  `(("host" . ,rhost) ("open_port" . ,chosen-port))
                  5.0))
           (furl (or (alist-get 'opened_url fres)
                     (format "http://localhost:%d" chosen-port))))
      (when (and rsid (not (equal rsid (egfx-browser--active-session))))
        (ignore-errors (egfx-browser-session-switch rsid)))
      (egfx-browser--open-with-options furl :profile-name rprof))))

(defun egfx-browser-remote-egress-toggle (&optional mode host)
  "Toggle Smart Split-Tunneling (`split') vs full remote egress (`full').
In `split' mode (default), remote `localhost', private networks, and remote
`/etc/hosts' domains route over the P2P/SSH tunnel while public CDN and web
traffic uses fast local direct egress.  In `full' mode, all traffic exits
through remote HOST."
  (interactive)
  (egfx-browser-server-connect)
  (let* ((res (egfx-browser--client-rpc-sync
               "remote.egress"
               `(("mode" . ,(or mode "toggle"))
                 ,@(when host `(("host" . ,host))))
               5.0))
         (rem (alist-get 'remote res))
         (em (or (alist-get 'egress_mode res) "split")))
    (when rem
      (egfx-browser--client-cache-remote-entry rem)
    (when (and (fboundp 'egfx-mesh-set-active-node)
               (stringp (alist-get 'host rem))
               (not (string-empty-p (alist-get 'host rem))))
      (funcall 'egfx-mesh-set-active-node (alist-get 'host rem))))
    (egfx-browser--refresh-all-chrome)
    (when (called-interactively-p 'any)
      (message "Remote %s egress switched to `%s' (%s)"
               (or (alist-get 'host rem) "tunnel")
               em
               (if (equal em "full")
                   "100% traffic via remote server"
                 "remote intranet/localhost via tunnel, public web direct")))
    res))

(defun egfx-browser-remote-sync (&optional host)
  "Force an immediate bidirectional tab and cookie sync with remote HOST."
  (interactive)
  (egfx-browser-server-connect)
  (let* ((res (egfx-browser--client-rpc-sync
               "remote.sync"
               (if host `(("host" . ,host)) nil)
               10.0))
         (rem (alist-get 'remote res))
         (cnt (or (alist-get 'synced_tabs res) 0)))
    (when rem
      (egfx-browser--client-cache-remote-entry rem)
    (when (and (fboundp 'egfx-mesh-set-active-node)
               (stringp (alist-get 'host rem))
               (not (string-empty-p (alist-get 'host rem))))
      (funcall 'egfx-mesh-set-active-node (alist-get 'host rem))))
    (egfx-browser--refresh-all-chrome)
    (when (called-interactively-p 'any)
      (message "Synced %d tab(s) with remote %s"
               cnt (or (alist-get 'host rem) "host")))
    res))

(defun egfx-browser-remote-disconnect (&optional host close-tabs)
  "Disconnect active remote browser link HOST (or choose interactively).
With prefix argument CLOSE-TABS (`C-u'), also close detached worker tabs
using that remote profile."
  (interactive
   (let* ((live (if (egfx-browser--client-connected-p)
                    (append (alist-get 'remotes
                                       (ignore-errors
                                         (egfx-browser--client-rpc-sync
                                          "remote.status" nil 2.0)))
                            nil)
                  (egfx-browser--client-read-live-remotes)))
          (hosts (mapcar (lambda (r) (alist-get 'host r)) live)))
     (unless hosts
       (user-error "No active remote browser connections"))
     (list (if (= (length hosts) 1)
               (car hosts)
             (completing-read "Disconnect remote host: "
                              (append hosts '("all")) nil t nil nil (car hosts)))
           (and current-prefix-arg t))))
  (egfx-browser-server-connect)
  (let* ((target-host (or host "all"))
         (res (egfx-browser--client-rpc-sync
               "remote.disconnect"
               `(("host" . ,target-host)
                 ("close_tabs" . ,(if close-tabs t :json-false)))
               10.0))
         (cur-sid (egfx-browser--active-session)))
    (egfx-browser--clear-remote-loopback-cache)
    (when (fboundp 'egfx-mesh-set-active-node)
      (funcall 'egfx-mesh-set-active-node nil))
    (when (and (egfx-browser--store-remote-session-p cur-sid)
               (or (equal target-host "all")
                   (null (egfx-browser--client-remote-entry-for nil cur-sid))
                   (let ((slug (egfx-browser--sanitize-remote-slug target-host)))
                     (or (equal cur-sid (concat "remote:" slug))
                         (string-prefix-p (concat "remote:" slug ":") cur-sid)))))
      (ignore-errors (egfx-browser-session-switch "default")))
    (egfx-browser--refresh-all-chrome)
    (when (called-interactively-p 'any)
      (message "Disconnected %d remote browser connection(s)"
               (or (alist-get 'count res) 0)))
    res))

(defun egfx-browser-remote-status ()
  "Return and optionally display active P2P/SSH remote browser connections."
  (interactive)
  (let* ((raw (if (egfx-browser--client-connected-p)
                  (alist-get 'remotes
                             (ignore-errors
                               (egfx-browser--client-rpc-sync "remote.status" nil 3.0)))
                (egfx-browser--client-read-live-remotes)))
         (items (append raw nil)))
    (dolist (it items)
      (egfx-browser--client-cache-remote-entry it))
    (when (called-interactively-p 'any)
      (if (null items)
          (message "No active remote browser connections")
        (message "Active remotes (%d): %s"
                 (length items)
                 (mapconcat
                  (lambda (r)
                    (format "%s [%s %sms, %s egress, %s%s]"
                            (alist-get 'host r)
                            (or (alist-get 'transport r) "ssh")
                            (or (alist-get 'rtt_ms r) "-")
                            (or (alist-get 'egress_mode r) "split")
                            (alist-get 'profile r)
                            (if (eq (alist-get 'has_remote_broker r) t)
                                ", federated"
                              "")))
                  items "; "))))
    items))

(defun egfx-browser--on-remote-ports-changed (rem added)
  "Notify when connected remote REM opens newly detected dev ports ADDED."
  (when (and egfx-browser-remote-notify-new-ports added (not noninteractive))
    (let* ((rhost (or (alist-get 'host rem) "remote"))
           (desc (mapconcat
                  (lambda (p)
                    (let ((pnum (alist-get 'port p))
                          (proc (or (alist-get 'process p) "")))
                      (format "http://localhost:%s%s"
                              pnum
                              (if (string-empty-p proc) "" (format " [%s]" proc)))))
                  added ", ")))
      (message "Remote %s new port listening: %s (press o in browser to open)"
               rhost desc))))

(defun egfx-browser-remote-open-file (&optional remote-path host background)
  "Browse and open a remote static file or directory on HOST at 120 FPS.
Supports remote `.html' (with relative CSS/JS/images), `.md' / `.org', `.pdf',
`.svg', images, and directories without starting `http.server' or copying."
  (interactive
   (let* ((rem (or (egfx-browser--active-online-remote-entry)
                   (car (egfx-browser--client-read-live-remotes))))
          (rhost (or (alist-get 'host rem)
                     (completing-read "Remote host: "
                                      (egfx-browser--remote-host-candidates))))
          (picked (egfx-browser--read-remote-file
                   "Open remote file or directory: " rhost nil t)))
     (unless (and (stringp picked) (not (string-empty-p picked)))
       (user-error "No remote file selected"))
     (list picked rhost (and current-prefix-arg t))))
  (egfx-browser-server-connect)
  (let* ((res (egfx-browser--client-rpc-sync
               "remote.open_file"
               `(("host" . ,(or host ""))
                 ("remote_path" . ,remote-path)
                 ("background" . ,(if background t :json-false)))
               12.0))
         (rsid (alist-get 'session_id res))
         (tab (alist-get 'tab res))
         (tid (alist-get 'tab_id tab))
         (rhost-eff (or (alist-get 'host res) host ""))
         (rpath-eff (or (alist-get 'remote_path res) remote-path ""))
         (canon (let ((c (alist-get 'canonical_url res)))
                  (if (and (stringp c) (not (string-empty-p c)))
                      c
                    (egfx-browser--format-mesh-uri rhost-eff rpath-eff))))
         (tu (or (alist-get 'url res) (alist-get 'url tab) "")))
    (when (and (not background) rsid (not (equal rsid (egfx-browser--active-session))))
      (ignore-errors (egfx-browser-session-switch rsid)))
    (let ((buf (or (egfx-browser--client-find-buffer-by-tab-id tid)
                   (car (egfx-browser--restore-session-entries
                         (list (egfx-browser--client-tab-alist-to-entry tab))
                         background nil)))))
      (when (buffer-live-p buf)
        (egfx-browser--stamp-mesh-identity
         buf canon tu
         (alist-get 'mount_prefix res)
         (alist-get 'mesh_dir_prefix res)
         (alist-get 'title res))
        (when (not background)
          (egfx-browser--switch-browser-window-to buf)))
      buf)))

(defun egfx-browser-remote-upload-file (&optional remote-path host selector)
  "Pick REMOTE-PATH on remote HOST and attach it to `<input type=\"file\">'.
Allows keyboard-only remote file uploads without touching the mouse (`M U').
Targets SELECTOR when given, otherwise the focused or first file input."
  (interactive
   (let* ((buf (egfx-browser--active-browser-buffer))
          (rem (or (and buf (egfx-browser--active-online-remote-entry buf))
                   (car (egfx-browser--client-read-live-remotes))))
          (rhost (or (alist-get 'host rem)
                     (completing-read "Upload file from remote host: "
                                      (egfx-browser--remote-host-candidates))))
          (picked (egfx-browser--read-remote-file
                   "Select remote file for web upload: " rhost)))
     (unless (and (stringp picked) (not (string-empty-p picked)))
       (user-error "No remote file selected"))
     (list picked rhost nil)))
  (let* ((buf (or (egfx-browser--active-browser-buffer)
                  (user-error "No active egfx-browser buffer")))
         (rem (or (egfx-browser--active-online-remote-entry buf)
                  (car (egfx-browser--client-read-live-remotes))))
         (rhost (or host (alist-get 'host rem)
                    (user-error "No connected remote Browser Server")))
         (lpath (egfx-browser--stage-remote-upload-file rhost remote-path))
         (fname (file-name-nondirectory lpath))
         (b64 (with-temp-buffer
                (set-buffer-multibyte nil)
                (insert-file-contents-literally lpath)
                (base64-encode-region (point-min) (point-max) t)
                (buffer-string)))
         (sel-json (decode-coding-string (json-serialize (or selector "")) 'utf-8))
         (fn-json (decode-coding-string (json-serialize fname) 'utf-8))
         (b64-json (decode-coding-string (json-serialize b64) 'utf-8)))
    (with-current-buffer buf
      (egfx-browser-eval-js
       (format "(function(){
         var sel=%s, fname=%s, b64=%s;
         var el = (sel && document.querySelector(sel))
           || (document.activeElement && document.activeElement.type==='file' && document.activeElement)
           || document.querySelector('input[type=\"file\"]');
         if(!el) return 'NO_FILE_INPUT';
         var bin = atob(b64), arr = new Uint8Array(bin.length);
         for(var i=0;i<bin.length;i++) arr[i] = bin.charCodeAt(i);
         var dt = new DataTransfer();
         dt.items.add(new File([arr], fname));
         el.files = dt.files;
         el.dispatchEvent(new Event('input', {bubbles:true}));
         el.dispatchEvent(new Event('change', {bubbles:true}));
         return 'UPLOADED:' + fname + ':' + arr.length;
       })()" sel-json fn-json b64-json)))
    (when (called-interactively-p 'any)
      (message "Attached remote file %s:%s (%s)"
               rhost remote-path
               (egfx-browser--format-remote-size
                (file-attribute-size (file-attributes lpath)))))
    lpath))

(defun egfx-browser-remote-download (&optional url dest-dir filename host)
  "Download URL directly onto connected remote Browser Server HOST.
Streams using the remote server's network and disk while carrying the active
tab's `HttpOnly' session cookies, `Referer', and `User-Agent', and reports
live progress in the local Emacs header-line and Downloads Hub."
  (interactive
   (let* ((buf (egfx-browser--active-browser-buffer))
          (rem (or (and buf (egfx-browser--active-online-remote-entry buf))
                   (car (egfx-browser--client-read-live-remotes))))
          (rhost (or (alist-get 'host rem)
                     (completing-read "Download onto remote host: "
                                      (egfx-browser--remote-host-candidates))))
          (def-u (and (buffer-live-p buf)
                      (with-current-buffer buf
                        (or (and (stringp egfx-browser--hover-url)
                                 (string-prefix-p "http" egfx-browser--hover-url)
                                 egfx-browser--hover-url)
                            (and (stringp egfx-browser--url)
                                 (string-prefix-p "http" egfx-browser--url)
                                 egfx-browser--url)))))
          (picked-u (string-trim
                     (read-string
                      (if def-u
                          (format "Download URL to %s:~/Downloads [%s]: " rhost def-u)
                        (format "Download URL to %s:~/Downloads: " rhost))
                      nil nil def-u)))
          (ddir (when current-prefix-arg
                  (read-string (format "Remote destination folder on %s: " rhost)
                               "~/Downloads"))))
     (when (string-empty-p picked-u)
       (user-error "Download URL cannot be empty"))
     (list picked-u ddir nil rhost)))
  (egfx-browser-server-connect)
  (let* ((buf (egfx-browser--active-browser-buffer))
         (ref (or (and (buffer-live-p buf)
                       (buffer-local-value 'egfx-browser--url buf))
                  ""))
         (ua (or (and (buffer-live-p buf)
                      (buffer-local-value 'egfx-browser--user-agent buf))
                 ""))
         (start-fn
          (lambda (cookies)
            (let ((res (egfx-browser--client-rpc-sync
                        "remote.download_start"
                        `(("host" . ,(or host ""))
                          ("url" . ,url)
                          ("dest_dir" . ,(or dest-dir ""))
                          ("filename" . ,(or filename ""))
                          ("cookies" . ,(vconcat cookies))
                          ("referer" . ,ref)
                          ("user_agent" . ,ua))
                        12.0)))
              (when (fboundp 'egfx-browser--downloads-record-remote)
                (egfx-browser--downloads-record-remote res))
              res))))
    (if (and (buffer-live-p buf)
             (not (buffer-local-value 'egfx-browser--private buf))
             (with-current-buffer buf
               (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))))
        (let ((exported nil)
              (done nil))
          (egfx-browser--export-buffer-cookies-async
           buf
           (lambda (cks)
             (setq exported cks done t)))
          (let ((dl (+ (float-time) 0.4)))
            (while (and (not done) (< (float-time) dl))
              (accept-process-output nil 0.02)))
          (funcall start-fn exported))
      (funcall start-fn nil))))

;; ---------------------------------------------------------------------------
;; L1-L3 Distributed Web Runtime Kernel Commands
;; (WebProcess bg/fg/ps, Temporal Web Memory FTS5, Semantic Watchers & Syscalls)
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-memory-auto-index t
  "When non-nil, index settled non-private web pages into L3 Temporal Web Memory.
After an `http(s)://' page finishes loading and remains stable for 3.5 seconds,
extracts clean article/block structure asynchronously via `egfx-io-bus.js' and
sends `memory.ingest' to `egfx-browserd' (with zero UI blocking and automatic
sensitive-URL exclusion)."
  :type 'boolean
  :group 'egfx-browser)

(defvar-local egfx-browser--memory-ingest-timer nil
  "Debounce timer for passive L3 Temporal Web Memory ingestion.")

(defvar-local egfx-browser--last-ingested-url nil
  "Last URL automatically ingested into Page Memory for this tab.")

(defvar-local egfx-browser--memory-last-ingest nil
  "Plist recording the latest Page Memory ingest outcome for this tab.
Keys: `:status', `:ingested', `:doc-id', `:revision-count', `:url', `:time'.")

(defun egfx-browser--format-memory-last-ingest (&optional info)
  "Format Page Memory ingest plist INFO for diagnostics and echo messages."
  (let ((pl (or info egfx-browser--memory-last-ingest)))
    (if (not pl)
        "none"
      (let ((st (or (plist-get pl :status) "unknown"))
            (did (plist-get pl :doc-id))
            (u (plist-get pl :url)))
        (format "%s%s%s"
                st
                (if (and (integerp did) (> did 0)) (format " (doc #%d)" did) "")
                (if (and (stringp u) (not (string-empty-p u)))
                    (format " [%s]" (truncate-string-to-width u 48 nil nil "…"))
                  ""))))))

(defun egfx-browser--memory-ingest-buffer (buffer &optional force callback)
  "Extract `docOut' from BUFFER and send `memory.ingest' to `egfx-browserd'.
When FORCE is non-nil, connects to the daemon on demand and re-ingests even if
the URL matches `egfx-browser--last-ingested-url'.  Invokes CALLBACK with the
recorded ingest plist `(list :status ... :ingested ... :doc-id ... :url ...)'."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((target-url egfx-browser--url))
        (cond
         (egfx-browser--private
          (let ((rec (list :status "skipped_private" :ingested nil :doc-id 0
                           :url target-url :time (float-time))))
            (setq egfx-browser--memory-last-ingest rec)
            (when callback (funcall callback rec))))
         ((not (and (stringp target-url) (string-match-p "\\`https?://" target-url)))
          (let ((rec (list :status "skipped_non_http" :ingested nil :doc-id 0
                           :url target-url :time (float-time))))
            (setq egfx-browser--memory-last-ingest rec)
            (when callback (funcall callback rec))))
         ((not (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas)))
          (let ((rec (list :status "skipped_unmounted" :ingested nil :doc-id 0
                           :url target-url :time (float-time))))
            (setq egfx-browser--memory-last-ingest rec)
            (when callback (funcall callback rec))))
         ((not (and (if force
                        (egfx-browser--client-ensure-connected t)
                      (or (egfx-browser--client-connected-p)
                          (and (egfx-browser--client-read-broker-info)
                               (egfx-browser--client-ensure-connected nil))))
                    (egfx-browser--client-has-capability-p "memory")))
          (let ((rec (list :status "daemon_offline" :ingested nil :doc-id 0
                           :url target-url :time (float-time))))
            (setq egfx-browser--memory-last-ingest rec)
            (when callback (funcall callback rec))))
         (t
          (egfx-browser--io-bus-eval
           "window.__egfxIoBus.docOut({maxChars: 120000})"
           t
           (lambda (ok raw)
             (when (buffer-live-p buffer)
               (let ((doc (and ok (stringp raw)
                               (ignore-errors
                                 (json-parse-string
                                  raw
                                  :object-type 'alist
                                  :false-object :json-false
                                  :null-object nil)))))
                 (if (not (and doc (alist-get 'ok doc)))
                     (let ((rec (list :status "extract_failed" :ingested nil :doc-id 0
                                      :url target-url :time (float-time))))
                       (with-current-buffer buffer
                         (setq egfx-browser--memory-last-ingest rec))
                       (when callback (funcall callback rec)))
                   (with-current-buffer buffer
                     (setq egfx-browser--last-ingested-url target-url)
                     (egfx-browser--client-rpc
                      "memory.ingest"
                      `(("session_id" . ,(egfx-browser--active-session))
                        ("doc_out" . ,doc))
                      (lambda (res)
                        (let ((rec (list :status (or (alist-get 'status res) "ingested")
                                         :ingested (eq (alist-get 'ingested res) t)
                                         :doc-id (or (alist-get 'doc_id res) 0)
                                         :revision-count (or (alist-get 'revision_count res) 0)
                                         :url (or (alist-get 'url doc) target-url)
                                         :time (float-time))))
                          (when (buffer-live-p buffer)
                            (with-current-buffer buffer
                              (setq egfx-browser--memory-last-ingest rec)))
                          (when (fboundp 'egfx-browser--client-invalidate-memory-caches)
                            (egfx-browser--client-invalidate-memory-caches))
                          (when (fboundp 'egfx-browser--omni-invalidate-caches)
                            (egfx-browser--omni-invalidate-caches))
                          (when callback (funcall callback rec))))
                      (lambda (err)
                        (let ((rec (list :status (format "rpc_error: %s" err)
                                         :ingested nil :doc-id 0
                                         :url target-url :time (float-time))))
                          (when (buffer-live-p buffer)
                            (with-current-buffer buffer
                              (setq egfx-browser--memory-last-ingest rec)))
                          (when callback (funcall callback rec)))))))))))))))))

(defun egfx-browser--schedule-memory-auto-ingest (buffer)
  "Schedule non-blocking L3 `memory.ingest' on BUFFER after 3.5s settle time."
  (when (and egfx-browser-memory-auto-index
             (not noninteractive)
             (not (eq egfx-browser-server-policy 'disabled))
             (buffer-live-p buffer))
    (with-current-buffer buffer
      (when (timerp egfx-browser--memory-ingest-timer)
        (cancel-timer egfx-browser--memory-ingest-timer)
        (setq egfx-browser--memory-ingest-timer nil))
      (let ((target-url egfx-browser--url))
        (when (and (not egfx-browser--private)
                   (stringp target-url)
                   (string-match-p "\\`https?://" target-url)
                   (not (equal target-url egfx-browser--last-ingested-url)))
          (setq egfx-browser--memory-ingest-timer
                (run-at-time
                 3.5 nil
                 (lambda (b expected-u)
                   (when (buffer-live-p b)
                     (with-current-buffer b
                       (setq egfx-browser--memory-ingest-timer nil)
                       (when (and egfx-browser-memory-auto-index
                                  (not egfx-browser--private)
                                  (not egfx-browser--loading)
                                  egfx-browser--canvas
                                  (egfx-live-p egfx-browser--canvas)
                                  (equal egfx-browser--url expected-u))
                         (egfx-browser--memory-ingest-buffer b nil)))))
                 buffer target-url)))))))

(defun egfx-browser-memory-index-page ()
  "Index the current non-private page into Page Memory immediately (`M +').
Connects to `egfx-meshd' on demand and reports the exact ingestion outcome
(`created', `new_revision', `unchanged', `skipped_sensitive', or
`skipped_empty')."
  (interactive)
  (egfx-browser--ensure-buffer)
  (when egfx-browser--private
    (user-error "Private tabs are never indexed into Page Memory"))
  (unless (and (stringp egfx-browser--url)
               (string-match-p "\\`https?://" egfx-browser--url))
    (user-error "Page Memory only indexes http:// and https:// pages (current: %s)"
                (or egfx-browser--url "none")))
  (egfx-browser--client-require-capability "memory" "Page Memory")
  (let ((buf (current-buffer)))
    (egfx-browser--memory-ingest-buffer
     buf t
     (lambda (rec)
       (when (buffer-live-p buf)
         (egfx-browser--notify
          "Page Memory: %s"
          (egfx-browser--format-memory-last-ingest rec)))))))

(defun egfx-browser--show-kernel-report (buf-name lines)
  "Display LINES in read-only special-mode workspace buffer BUF-NAME."
  (let ((buf (get-buffer-create buf-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (mapconcat #'identity lines "\n") "\n"))
      (special-mode)
      (goto-char (point-min)))
    (egfx-browser--display-workspace-buffer buf 'report)
    buf))

(defun egfx-browser--friendly-process-state (raw-state)
  "Convert internal RAW-STATE string into a clear user-facing status label."
  (pcase (downcase (or raw-state ""))
    ((or "server_live" "server-live" "daemon") "KEEP-ALIVE")
    ((or "client_native" "embedded") "LOCAL")
    ("blocked_input" "WAITING")
    (_ "SLEEPING")))

(defun egfx-browser-process-list ()
  "Display active and 24/7 background Keep-Alive pages across the workspace.
Queries the connected remote host when active, or the local runtime."
  (interactive)
  (egfx-browser--client-require-capability "proc" "Background Pages")
  (let* ((sid (egfx-browser--active-session))
         (res (egfx-browser--client-rpc-sync
               "proc.ps" `(("session_id" . ,sid)) 8.0))
         (host (or (alist-get 'host res) (system-name)))
         (live-n (or (alist-get 'server_live_count res) 0))
         (procs (append (alist-get 'processes res) nil)))
    (when (called-interactively-p 'any)
      (let ((lines
             (list
              (format "Background & Active Pages  [Host: %s | Workspace: %s | Keep-Alive: %d]"
                      host sid live-n)
              (make-string 84 ?=)
              (format "%-15s %-18s %-24s %s" "STATUS" "TAB ID" "TITLE" "URL")
              (make-string 84 ?-))))
        (if (null procs)
            (setq lines (append lines '("  (no pages in active workspace)")))
          (dolist (p procs)
            (let* ((pst (alist-get 'process_state p))
                   (st (egfx-browser--friendly-process-state
                        (or (alist-get 'state pst)
                            (alist-get 'host_mode p)
                            "suspended")))
                   (tid (or (alist-get 'tab_id p) ""))
                   (ttl (truncate-string-to-width
                         (or (alist-get 'title p) "-") 22 nil nil t))
                   (url (or (alist-get 'url p) "")))
              (setq lines
                    (append lines
                            (list (format "%-15s %-18s %-24s %s"
                                          st tid ttl url)))))))
        (egfx-browser--show-kernel-report "*Browser Background Pages*" lines)))
    res))

(defun egfx-browser--sync-tab-cookies-to-vault (buf sid)
  "Export `HttpOnly' cookies from live non-private BUF into OriginVault SID."
  (when (and (buffer-live-p buf)
             (not (buffer-local-value 'egfx-browser--private buf))
             (with-current-buffer buf
               (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))))
    (let ((done nil)
          (cks nil))
      (egfx-browser--export-buffer-cookies-async
       buf (lambda (c) (setq cks c done t)))
      (let ((dl (+ (float-time) 0.5)))
        (while (and (not done) (< (float-time) dl))
          (accept-process-output nil 0.02)))
      (when cks
        (ignore-errors
          (egfx-browser--client-rpc-sync
           "remote.push_cookies"
           `(("session_id" . ,sid)
             ("cookies" . ,(vconcat cks)))
           4.0))))))

(defun egfx-browser-process-bg (&optional transient)
  "Keep the current tab running 24/7 in the background (`Keep Alive ON').
Syncs current cookies, Web Storage, and tab state first so the background
page continues seamlessly (on the connected remote host or locally).
With prefix argument TRANSIENT, allow automatic idle reclamation."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (when egfx-browser--private
    (user-error "Private tabs cannot use 24/7 Keep Alive"))
  (egfx-browser--client-require-capability "proc" "24/7 Keep Alive")
  (unless (egfx-browser--active-online-remote-entry (current-buffer))
    (egfx-browser--client-require-capability "headless-host" "24/7 Keep Alive"))
  (let* ((buf (current-buffer))
         (tid egfx-browser--tab-id)
         (sid (egfx-browser--active-session))
         (pinned (not transient)))
    (egfx-browser--session-flush-now)
    (egfx-browser--sync-tab-cookies-to-vault buf sid)
    (let* ((res (egfx-browser--client-rpc-sync
                 "proc.bg"
                 `(("session_id" . ,sid)
                   ("tab_id" . ,tid)
                   ("pinned_daemon" . ,(if pinned t :json-false)))
                 15.0))
           (host (or (alist-get 'host res) "local"))
           (tab (alist-get 'tab res)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (setq egfx-browser--host-mode "server-live"))
        (if tab
            (egfx-browser--client-apply-tab-meta buf tab t)
          (with-current-buffer buf
            (egfx-browser--refresh-chrome))))
      (when (called-interactively-p 'any)
        (message "Keep Alive ON: page stays running 24/7 on %s (press M g to bring back)"
                 host))
      res)))

(defun egfx-browser-process-fg (&optional tab-id)
  "Bring a 24/7 Keep-Alive or waiting background tab back to local Emacs.
Syncs any updated cookies and Web Storage back to your local view."
  (interactive)
  (egfx-browser--client-require-capability "proc" "24/7 Keep Alive")
  (let* ((sid (egfx-browser--active-session))
         (tid (or tab-id
                  (and (derived-mode-p 'egfx-browser-mode) egfx-browser--tab-id)
                  (let* ((ps (egfx-browser--client-rpc-sync
                              "proc.ps" `(("session_id" . ,sid)) 6.0))
                         (cands
                          (cl-loop
                           for p in (append (alist-get 'processes ps) nil)
                           for st = (or (alist-get 'state (alist-get 'process_state p)) "")
                           when (member st '("server_live" "blocked_input"))
                           collect (cons (format "%s [%s] %s (%s)"
                                                 (alist-get 'tab_id p)
                                                 (egfx-browser--friendly-process-state st)
                                                 (or (alist-get 'title p) "")
                                                 (or (alist-get 'url p) ""))
                                         (alist-get 'tab_id p)))))
                    (if cands
                        (cdr (assoc (completing-read "Bring background page back to Emacs: "
                                                     (mapcar #'car cands) nil t)
                                    cands))
                      (user-error "No Keep-Alive background pages in workspace %s" sid)))))
         (res (egfx-browser--client-rpc-sync
               "proc.fg"
               `(("session_id" . ,sid)
                 ("tab_id" . ,tid))
               15.0))
         (cks-res (ignore-errors
                    (egfx-browser--client-rpc-sync
                     "cookies.sync"
                     `(("session_id" . ,sid) ("direction" . "pull"))
                     4.0))))
    (when-let* ((cks (and cks-res (alist-get 'cookies cks-res))))
      (ignore-errors
        (egfx-browser--apply-remote-cookies-event
         `(("session_id" . ,sid) ("cookies" . ,cks)))))
    (let ((buf (or (egfx-browser--client-find-buffer-by-tab-id tid)
                   (when-let* ((tab (alist-get 'tab res)))
                     (car (egfx-browser--restore-session-entries
                           (list (egfx-browser--client-tab-alist-to-entry tab))
                           nil nil))))))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (setq egfx-browser--host-mode "embedded"))
        (if-let* ((tab (alist-get 'tab res)))
            (egfx-browser--client-apply-tab-meta buf tab t)
          (with-current-buffer buf
            (egfx-browser--refresh-chrome)))
        (egfx-browser--switch-browser-window-to buf)
        (with-current-buffer buf
          (when egfx-browser--suspended
            (egfx-browser-reload)))))
    (when (called-interactively-p 'any)
      (message "Keep Alive OFF: brought page back to local view"))
    res))

(defun egfx-browser-keep-alive-toggle (&optional arg)
  "Toggle 24/7 background Keep Alive on the current tab (`M g').
When OFF, hosts the current page 24/7 in the background (on your connected
remote server or locally) so WebSockets and long tasks stay alive even if
you quit Emacs.  When ON, brings the page back to local view.
Outside a browser tab, prompts to bring an active Keep-Alive tab back."
  (interactive "P")
  (cond
   ((not (derived-mode-p 'egfx-browser-mode))
    (call-interactively #'egfx-browser-process-fg))
   ((egfx-browser--keep-alive-p)
    (let ((res (egfx-browser-process-fg egfx-browser--tab-id)))
      (when (called-interactively-p 'any)
        (message "Keep Alive OFF: brought page back to local view"))
      res))
   (t
    (let* ((res (egfx-browser-process-bg arg))
           (host (or (alist-get 'host res) "local")))
      (when (called-interactively-p 'any)
        (message "Keep Alive ON: page stays running 24/7 on %s (press M g to bring back)"
                 host))
      res))))

(defun egfx-browser-memory-search (query &optional view-offline)
  "Search full-text Page Memory across everything you have read for QUERY.
Interactively lets you pick a matching page to open live in `egfx-browser'
(or with prefix argument VIEW-OFFLINE, read the saved offline snapshot
directly inside Emacs without network access)."
  (interactive
   (list (read-string "Search page memory: ")
         current-prefix-arg))
  (when (string-empty-p (string-trim (or query "")))
    (user-error "Search query cannot be empty"))
  (egfx-browser--client-require-capability "memory" "Page Memory")
  (let* ((sid (egfx-browser--active-session))
         (res (egfx-browser--client-rpc-sync
               "memory.search"
               `(("session_id" . ,sid)
                 ("query" . ,query)
                 ("limit" . 25))
               6.0))
         (hits (append (alist-get 'hits res) nil)))
    (when (called-interactively-p 'any)
      (if (null hits)
          (message "No remembered pages matched \"%s\"" query)
        (let* ((items
                (mapcar
                 (lambda (h)
                   (let* ((ttl (or (alist-get 'title h) "(Untitled)"))
                          (url (or (alist-get 'url h) ""))
                          (snip (replace-regexp-in-string
                                 "[\r\n]+" " " (or (alist-get 'snippet h) ""))))
                     (cons (format "%s · %s  [%s]" ttl snip url) h)))
                 hits))
               (choice (completing-read
                        (format "Page memory (%d match%s%s): "
                                (length hits)
                                (if (= (length hits) 1) "" "es")
                                (if view-offline ", offline snapshot" ""))
                        (mapcar #'car items) nil t))
               (hit (cdr (assoc choice items))))
          (when hit
            (if view-offline
                (let* ((doc-id (alist-get 'doc_id hit))
                       (got (egfx-browser--client-rpc-sync
                             "memory.get"
                             `(("session_id" . ,sid) ("doc_id" . ,doc-id))
                             5.0))
                       (snap (alist-get 'snapshot got)))
                  (egfx-browser--show-kernel-report
                   "*Browser Memory Snapshot*"
                   (list (format "# %s" (or (alist-get 'title snap) ""))
                         (format "URL: %s" (or (alist-get 'url snap) ""))
                         (make-string 72 ?-)
                         (or (alist-get 'markdown snap) ""))))
              (egfx-browser-open (alist-get 'url hit)))))))
    res))

(defun egfx-browser-memory-diff (&optional url)
  "Compare content changes between the latest two visits of URL (`M =').
When invoked inside an `egfx-browser-mode' buffer, snapshots the current
page first so changes since your previous visit appear immediately."
  (interactive)
  (egfx-browser--client-require-capability "memory" "Page Memory")
  (let ((sid (egfx-browser--active-session))
        (target-url (or url
                        (and (derived-mode-p 'egfx-browser-mode) egfx-browser--url)
                        (read-string "Compare page changes for URL: "))))
    (when (and (null url)
               (derived-mode-p 'egfx-browser-mode)
               (not egfx-browser--private)
               egfx-browser--canvas
               (egfx-live-p egfx-browser--canvas))
      (let ((done nil)
            (doc nil))
        (egfx-browser--io-bus-eval
         "window.__egfxIoBus.docOut({maxChars: 120000})"
         t
         (lambda (ok raw)
           (when (and ok (stringp raw))
             (setq doc (ignore-errors
                         (json-parse-string raw
                                            :object-type 'alist
                                            :false-object :json-false
                                            :null-object nil))))
           (setq done t)))
        (let ((dl (+ (float-time) 1.5)))
          (while (and (not done) (< (float-time) dl))
            (accept-process-output nil 0.02)))
        (when (and doc (alist-get 'ok doc))
          (ignore-errors
            (egfx-browser--client-rpc-sync
             "memory.ingest"
             `(("session_id" . ,sid) ("doc_out" . ,doc))
             5.0)))))
    (let* ((res (egfx-browser--client-rpc-sync
                 "memory.diff"
                 `(("session_id" . ,sid) ("url" . ,target-url))
                 6.0))
           (changes (append (alist-get 'changes res) nil)))
      (when (called-interactively-p 'any)
        (let ((lines
               (list (format "Changes Since Previous Visit: %s" target-url)
                     (format "Changed sections: %d" (length changes))
                     (make-string 76 ?=))))
          (if (null changes)
              (setq lines (append lines
                                  (list (or (alist-get 'note res)
                                            "No content changes since your previous visit."))))
            (dolist (c changes)
              (let ((kind (upcase (or (alist-get 'change c) "changed")))
                    (hp (mapconcat #'identity
                                   (append (alist-get 'heading_path c) nil) " > "))
                    (before (alist-get 'before c))
                    (after (alist-get 'after c)))
                (setq lines
                      (append lines
                              (list (format "[%s] %s" kind (if (string-empty-p hp) "(content)" hp)))
                              (when before (list (format "  - %s" before)))
                              (when after (list (format "  + %s" after)))
                              '(""))))))
          (egfx-browser--show-kernel-report "*Browser Page Changes*" lines)))
      res)))

(defun egfx-browser-watch-add (selector-or-key &optional interval-sec trigger-spec)
  "Watch a page or page section 24/7 for real changes (`M w').
Automatically ignores timestamps, counters, and dynamic tokens.
SELECTOR-OR-KEY may be a visible label (e.g. `Build Status'), a CSS
selector (e.g. `#price'), or empty for the main page content.
INTERVAL-SEC defaults to 60s.  TRIGGER-SPEC may be `any', `contains:<text>',
`lt:<number>', or `gt:<number>'."
  (interactive
   (progn
     (egfx-browser--client-require-capability "watch" "Page Watchers")
     (list (read-string "Area to watch (label or CSS selector, RET for main content): ")
           (read-number "Check every N seconds: " 60)
           (read-string "Notify when (any | contains:TEXT | lt:NUM | gt:NUM): "
                        nil nil "any"))))
  (egfx-browser--client-require-capability "watch" "Page Watchers")
  (let* ((sid (egfx-browser--active-session))
         (in-br (derived-mode-p 'egfx-browser-mode))
         (url (if in-br egfx-browser--url (read-string "URL to watch: ")))
         (sel-trim (string-trim (or selector-or-key "")))
         (is-css (or (string-empty-p sel-trim)
                     (string-match-p "\\`[#.\\[:a-zA-Z]" sel-trim)))
         (trig-str (string-trim (or trigger-spec "any")))
         (trigger
          (cond
           ((string-prefix-p "contains:" trig-str)
            `(("kind" . "contains")
              ("keyword" . ,(substring trig-str (length "contains:")))))
           ((string-prefix-p "lt:" trig-str)
            `(("kind" . "numeric_threshold")
              ("op" . "lt")
              ("value" . ,(string-to-number (substring trig-str 3)))))
           ((string-prefix-p "gt:" trig-str)
            `(("kind" . "numeric_threshold")
              ("op" . "gt")
              ("value" . ,(string-to-number (substring trig-str 3)))))
           (t '(("kind" . "any_change")))))
         (init-text nil)
         (anchor `(("css_hint" . ,(if (string-empty-p sel-trim)
                                      "main, article, body"
                                    sel-trim))
                   ("key_label" . ,(if is-css "" sel-trim)))))
    (when (and in-br egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
      (let ((done nil))
        (egfx-browser--io-bus-eval
         (format "window.__egfxIoBus.actIn(%s)"
                 (json-encode `(("kind" . "extract_region")
                                ("target" . ,anchor))))
         nil
         (lambda (ok raw)
           (when (and ok (stringp raw))
             (when-let* ((reg (ignore-errors
                                (json-parse-string raw :object-type 'alist)))
                         ((eq (alist-get 'ok reg) t)))
               (setq init-text (alist-get 'text reg))
               (when-let* ((a (alist-get 'anchor reg)))
                 (setq anchor a))))
           (setq done t)))
        (let ((dl (+ (float-time) 1.2)))
          (while (and (not done) (< (float-time) dl))
            (accept-process-output nil 0.02)))))
    (let* ((w-name (if (string-empty-p sel-trim)
                       (or (and in-br egfx-browser--title) url)
                     sel-trim))
           (res (egfx-browser--client-rpc-sync
                 "watch.add"
                 `(("session_id" . ,sid)
                   ("name" . ,w-name)
                   ("url" . ,url)
                   ("anchor" . ,anchor)
                   ("trigger" . ,trigger)
                   ("interval_sec" . ,(float (or interval-sec 60)))
                   ("initial_text" . ,init-text))
                 10.0))
           (host (or (alist-get 'host res) "local")))
      (when (called-interactively-p 'any)
        (message "Watching \"%s\" on %s (every %ss, auto-ignoring timestamps & noise)"
                 w-name host (or interval-sec 60)))
      res)))

(defun egfx-browser-watch-list (&optional check-now)
  "Display watched pages and recent change alerts (`M W').
With prefix argument CHECK-NOW, check all watched pages immediately."
  (interactive "P")
  (egfx-browser--client-require-capability "watch" "Page Watchers")
  (let* ((sid (egfx-browser--active-session))
         (lst (egfx-browser--client-rpc-sync
               "watch.list" `(("session_id" . ,sid)) 6.0))
         (watchers (append (alist-get 'watchers lst) nil)))
    (when (and check-now watchers)
      (dolist (w watchers)
        (when-let* ((wid (alist-get 'watch_id w)))
          (ignore-errors
            (egfx-browser--client-rpc-sync
             "watch.check"
             `(("session_id" . ,sid) ("watch_id" . ,wid))
             25.0))))
      (setq lst (egfx-browser--client-rpc-sync
                 "watch.list" `(("session_id" . ,sid)) 6.0)
            watchers (append (alist-get 'watchers lst) nil)))
    (let* ((evs-res (egfx-browser--client-rpc-sync
                     "watch.events" `(("session_id" . ,sid) ("limit" . 15)) 6.0))
           (events (append (alist-get 'events evs-res) nil)))
      (when (called-interactively-p 'any)
        (let ((lines
               (list (format "Watched Pages (%d active)" (length watchers))
                     (make-string 80 ?=))))
          (if (null watchers)
              (setq lines (append lines
                                  '("  (no watched pages yet — press M w on any page to watch changes)")))
            (dolist (w watchers)
              (setq lines
                    (append lines
                            (list (format "  [%s] %s  (alerts=%s, every %ss)"
                                          (alist-get 'watch_id w)
                                          (or (alist-get 'name w) "")
                                          (or (alist-get 'fire_count w) 0)
                                          (or (alist-get 'interval_sec w) 60))
                                  (format "       URL: %s" (or (alist-get 'url w) ""))
                                  (format "       Current: %s"
                                          (truncate-string-to-width
                                           (or (alist-get 'baseline_masked w) "(calibrating)")
                                           66 nil nil t)))))))
          (when events
            (setq lines (append lines '("" "Recent Change Alerts:" "---------------------")))
            (dolist (e events)
              (setq lines
                    (append lines
                            (list (format "  #%s [%s] %s -> %s"
                                          (or (alist-get 'event_id e) (alist-get 'id e) "?")
                                          (alist-get 'watch_id e)
                                          (truncate-string-to-width
                                           (or (alist-get 'prev_sig e) (alist-get 'old_text e) "")
                                           28 nil nil t)
                                          (truncate-string-to-width
                                           (or (alist-get 'new_text e) "")
                                           36 nil nil t)))))))
          (egfx-browser--show-kernel-report "*Browser Watched Pages*" lines)))
      `((watchers . ,watchers) (events . ,events)))))

(defun egfx-browser-syscall-record (&optional name)
  "Record or save a web interaction as a reusable Quick Action (`M a').
First press starts recording on the current tab.  Perform your search or
button click on the web page, then press `M a' again to save it so you can
run it anytime via `M A' or `egfx-browser-ctl syscall run <NAME>'."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--client-require-capability "syscall" "Quick Actions")
  (let ((buf (current-buffer))
        (sid (egfx-browser--active-session)))
    (if (not egfx-browser--syscall-recording)
        (progn
          (let ((done nil)
                (ok-start nil))
            (egfx-browser--io-bus-eval
             "window.__egfxIoBus.startTrace()"
             nil
             (lambda (ok _val)
               (setq ok-start ok done t)))
            (let ((dl (+ (float-time) 1.2)))
              (while (and (not done) (< (float-time) dl))
                (accept-process-output nil 0.02)))
            (unless ok-start
              (user-error "Could not start recording on current page")))
          (setq egfx-browser--syscall-recording t)
          (egfx-browser-tab-set-activity
           "working" "record" "Recording quick action (perform action, then press M a)" nil buf)
          (when (called-interactively-p 'any)
            (message "Recording quick action... perform your search or click, then press M a again"))
          '(:recording t))
      (let* ((sc-name (or name
                          (read-string "Save quick action name (e.g. search-issues): ")))
             (trace-obj nil)
             (done nil))
        (when (string-empty-p (string-trim sc-name))
          (user-error "Quick action name cannot be empty"))
        (egfx-browser--io-bus-eval
         "window.__egfxIoBus.stopTrace()"
         nil
         (lambda (ok raw)
           (when (and ok (stringp raw))
             (setq trace-obj (ignore-errors
                               (json-parse-string raw
                                                  :object-type 'hash-table
                                                  :false-object :json-false
                                                  :null-object nil))))
           (setq done t)))
        (let ((dl (+ (float-time) 1.5)))
          (while (and (not done) (< (float-time) dl))
            (accept-process-output nil 0.02)))
        (setq egfx-browser--syscall-recording nil)
        (egfx-browser-tab-resolve-activity buf)
        (unless trace-obj
          (user-error "No web request captured during recording"))
        ;; Flush the current tab's HttpOnly session cookies into OriginVault so
        ;; fast-HTTP and CLI Quick Action replays carry live auth credentials.
        (egfx-browser--sync-tab-cookies-to-vault buf sid)
        (let* ((res (egfx-browser--client-rpc-sync
                     "syscall.compile"
                     `(("session_id" . ,sid)
                       ("name" . ,sc-name)
                       ("trace" . ,trace-obj))
                     8.0))
               (spec (alist-get 'syscall res))
               (params (append (alist-get 'params spec) nil))
               (steps (append (alist-get 'steps spec) nil)))
          (when (called-interactively-p 'any)
            (message "Saved quick action `%s' (%d step%s, %d arg%s) — press M A to run"
                     sc-name
                     (length steps) (if (= (length steps) 1) "" "s")
                     (length params) (if (= (length params) 1) "" "s")))
          res)))))

(defun egfx-browser-syscall-run (name &optional args-alist force-browser)
  "Run a saved Quick Action NAME and display its result (`M A').
Executes directly in milliseconds using your saved login session."
  (interactive
   (progn
     (egfx-browser--client-require-capability "syscall" "Quick Actions")
     (let* ((sid (egfx-browser--active-session))
            (lst (egfx-browser--client-rpc-sync
                  "syscall.list" `(("session_id" . ,sid)) 6.0))
            (specs (append (alist-get 'syscalls lst) nil)))
       (unless specs
         (user-error "No quick actions saved yet (press M a on any page to record one)"))
       (let* ((names (mapcar (lambda (s) (alist-get 'name s)) specs))
              (picked (completing-read "Run quick action: " names nil t))
              (spec (cl-find-if (lambda (s) (equal (alist-get 'name s) picked)) specs))
              (params (append (alist-get 'params spec) nil))
              (collected nil))
         (dolist (p params)
           (let* ((pname (alist-get 'name p))
                  (def (or (alist-get 'default_value p) ""))
                  (val (read-string (format "Input `%s' (default %s): " pname def)
                                    nil nil def)))
             (push (cons pname val) collected)))
         (list picked (nreverse collected) current-prefix-arg)))))
  (egfx-browser--client-require-capability "syscall" "Quick Actions")
  (when (and force-browser
             (not (egfx-browser--active-online-remote-entry)))
    (egfx-browser--client-require-capability "headless-host" "Browser-mode Quick Actions"))
  (let* ((sid (egfx-browser--active-session))
         (args-ht (make-hash-table :test #'equal)))
    (dolist (kv args-alist)
      (puthash (format "%s" (car kv)) (format "%s" (cdr kv)) args-ht))
    (let ((res (egfx-browser--client-rpc-sync
                "syscall.run"
                `(("session_id" . ,sid)
                  ("name" . ,name)
                  ("args" . ,args-ht)
                  ("force_browser" . ,(if force-browser t :json-false)))
                25.0)))
      (when (called-interactively-p 'any)
        (let* ((body-json (or (alist-get 'data res)
                              (alist-get 'body_json res)))
               (pretty (if body-json
                           (let ((json-encoding-pretty-print t))
                             (json-encode body-json))
                         (or (alist-get 'body_text res) ""))))
          (egfx-browser--show-kernel-report
           "*Browser Quick Action*"
           (list (format "Quick Action: %s  [HTTP %s | %sms]"
                         name
                         (or (alist-get 'status res) "-")
                         (or (alist-get 'elapsed_ms res) "-"))
                 (make-string 76 ?=)
                 pretty))))
      res)))

(provide 'egfx-browser-app)
;;; egfx-browser-app.el ends here
