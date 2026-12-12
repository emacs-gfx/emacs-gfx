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
(require 'egfx)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-downloads)
(require 'egfx-browser-privacy)
(require 'egfx-browser-import)
(require 'egfx-browser-omnibar)
(require 'egfx-browser-library)
(require 'egfx-browser-favicon)
(require 'egfx-browser-tabs)
(require 'egfx-browser-hub)
(require 'egfx-browser-hints)
(require 'egfx-browser-enhance)
(require 'egfx-browser-devtools)
(require 'egfx-browser-integrations)

(define-error 'egfx-browser-error "egfx-browser error")

(defgroup egfx-browser nil
  "Cross-platform native WebView browser inside Emacs."
  :group 'applications
  :prefix "egfx-browser-")

(defcustom egfx-browser-home-url "https://duckduckgo.com/"
  "Default URL opened when `egfx-browser-open' is invoked with no target."
  :type 'string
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

(defcustom egfx-browser-file-chooser-style 'native
  "Dialog style used for web `<input type=\"file\">' uploads.
`native' uses the OS file panel; `emacs' prompts in the Emacs minibuffer
when supported by the platform backend."
  :type '(choice (const :tag "Native OS dialog" native)
                 (const :tag "Emacs minibuffer" emacs))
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

(defcustom egfx-browser-show-header-line t
  "When non-nil, display the top `header-line' address and tab bar.
Set to nil to reclaim the top bar height for full-bleed browsing; toggle
per buffer at any time with `egfx-browser-toggle-header-line'."
  :type 'boolean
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

(defcustom egfx-browser-pip-frame-size '(480 . 270)
  "Default `(WIDTH . HEIGHT)' in pixels for `egfx-browser-pip-frame'."
  :type '(cons (integer :tag "Width px") (integer :tag "Height px"))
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

(defvar-local egfx-browser--canvas nil
  "Live `egfx-canvas' hosting the native WebView for this buffer.")

(defvar-local egfx-browser--url ""
  "Current URL displayed in this browser buffer.")

(defvar-local egfx-browser--title ""
  "Current document title for this browser buffer.")

(defvar-local egfx-browser--loading nil
  "Non-nil while the WebView is currently loading.")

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

(defvar-local egfx-browser--tab-history nil
  "Ordered list of `(:url STR :title STR)' entries visited in this buffer.")

(defvar-local egfx-browser--last-recorded-url nil
  "Last URL recorded into history for this buffer to deduplicate KVO updates.")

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

(defun egfx-browser--all-buffers ()
  "Return all live `egfx-browser-mode' buffers in `buffer-list' order."
  (when egfx-browser--live-buffers
    (setq egfx-browser--live-buffers
          (cl-remove-if-not
           (lambda (buf)
             (and (buffer-live-p buf)
                  (with-current-buffer buf (derived-mode-p 'egfx-browser-mode))))
           egfx-browser--live-buffers))
    (when egfx-browser--live-buffers
      (cl-remove-if-not
       (lambda (buf) (memq buf egfx-browser--live-buffers))
       (buffer-list)))))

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

(defun egfx-browser--normalize-target (input)
  "Normalize user INPUT into a navigable URL string.
Accepts explicit schemes (`http://', `https://', `file://', `about:',
`data:', `blob:'), local file paths (POSIX, `~/', Windows `C:\\...', or
existing files), bare hostnames (`example.com', `localhost:8080'), search
engine prefixes (`g query', `gh query', ...), or plain search queries."
  (let ((s (string-trim (or input ""))))
    (cond
     ((string-empty-p s)
      egfx-browser-home-url)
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
  "Normalize URL-OR-ORIGIN to `scheme://host[:port]'."
  (let ((s (string-trim (or url-or-origin ""))))
    (if (string-empty-p s)
        "unknown"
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
         (t s))))))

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
   ((or (null url) (string-empty-p url)) "New Tab")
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

(defun egfx-browser--record-navigation (url &optional title typed)
  "Record URL into SQLite history, per-tab history, and apply site zoom."
  (when (egfx-browser--store-trackable-url-p url)
    (unless (equal url egfx-browser--last-recorded-url)
      (setq egfx-browser--last-recorded-url url)
      (unless egfx-browser--private
        (let ((is-typed (or typed (equal url egfx-browser--last-typed-url))))
          (when (equal url egfx-browser--last-typed-url)
            (setq egfx-browser--last-typed-url nil))
          (ignore-errors (egfx-browser--store-record-visit url (or title "") is-typed))))
      (unless (and egfx-browser--tab-history
                   (equal (plist-get (car egfx-browser--tab-history) :url) url))
        (push (list :url url :title (or title "")) egfx-browser--tab-history))
      ;; Apply remembered per-origin zoom when entering a new origin (non-private only).
      (unless egfx-browser--private
        (let ((orig (egfx-browser--origin-of url)))
          (unless (equal orig egfx-browser--last-origin)
            (setq egfx-browser--last-origin orig)
            (let ((target-z (or (egfx-browser--store-site-zoom-get orig) 1.0)))
              (when (> (abs (- target-z (or egfx-browser--zoom 1.0))) 0.01)
                (setq egfx-browser--zoom target-z)
                (when egfx-browser--canvas
                  (egfx-browser--call egfx-browser--canvas 'set-zoom target-z))))))))))

(defun egfx-browser--tab-history-entries ()
  "Return ordered per-tab history entries for the current browser buffer."
  (let ((cur egfx-browser--url))
    (mapcar (lambda (e)
              (list :url (plist-get e :url)
                    :title (plist-get e :title)
                    :current (equal (plist-get e :url) cur)))
            (reverse egfx-browser--tab-history))))

;; ---------------------------------------------------------------------------
;; Clickable Compact Header Line
;; ---------------------------------------------------------------------------

(defun egfx-browser--hl-escape (text)
  "Escape literal `%' in TEXT so `format-mode-line' prints it verbatim."
  (string-replace "%" "%%" (or text "")))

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
              (let ((win (and (consp (event-start event))
                              (posn-window (event-start event)))))
                (when (window-live-p win)
                  (select-window win)))
              (when (and (derived-mode-p 'egfx-browser-mode)
                         egfx-browser--web-focused
                         (not (eq command #'egfx-browser-focus-emacs)))
                (egfx-browser-focus-emacs))
              (call-interactively command))))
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
                    (let ((win (posn-window (event-start event))))
                      (when (window-live-p win)
                        (select-window win)))
                    (funcall shift-command))))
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
           (style egfx-browser-tab-style)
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
         (active-fav
          (when (and egfx-browser-show-favicons (display-graphic-p))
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
                                 (not (string= egfx-browser--profile-name "default")))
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
         (menu-btn (egfx-browser--hl-button
                    " ≡ " nav-face
                    "Command menu & shortcuts cheatsheet (? or C-c ;)"
                    #'egfx-browser-menu nav-hover
                    nil nil (list 'menu fg iw ih)))
         (gui-p (display-graphic-p))
         (char-w (if gui-p (max 1 (frame-char-width)) 1))
         (left-str (concat tb-sp (or sb-part "") back tb-sp fwd tb-sp rld
                           (if gui-p tb-gap tb-sp)))
         (right-str (concat pop-part audio-part zoom-part find-part dl-part tb-sp menu-btn))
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
         (bookmarked (and (not egfx-browser--private)
                          (egfx-browser--store-bookmark-p egfx-browser--url)))
         (bm-btn (egfx-browser--hl-button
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
                        (if bookmarked warn fgm) sw ih)))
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
                   (show-url-tail (and url-allowed has-title has-url (>= inner-budget 36)))
                   (title-cap (if show-url-tail
                                  (min 38 (max 12 (/ (* inner-budget 42) 100)))
                                inner-budget))
                   (mk-title-btn
                    (lambda (cap)
                      (egfx-browser--hl-button
                       (truncate-string-to-width title-raw (max 1 cap) nil nil "…")
                       `(:background ,pbg :foreground ,fg :weight bold
                                     :box (:line-width (0 . ,bv) :color ,pbg))
                       (if drag-cur
                           "Click or press O / s-l to edit URL · Drag to reorder tab"
                         "Click or press O / s-l to edit URL")
                       #'egfx-browser-edit-url
                       `(:background ,pbg :foreground ,acc :weight bold
                                     :box (:line-width (0 . ,bv) :color ,pbg))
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
                                               "Click or press O / s-l to edit URL"
                                               #'egfx-browser-edit-url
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
                                    "Click or press O / s-l to edit URL"
                                    #'egfx-browser-edit-url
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
  "Force single-row `header-line' redraw for the current browser buffer."
  (when (derived-mode-p 'egfx-browser-mode)
    (force-mode-line-update t)))

(defun egfx-browser--refresh-all-chrome ()
  "Force single-row `header-line' and tab UI redraw across all live buffers."
  (dolist (buf (egfx-browser--all-buffers))
    (when (buffer-live-p buf)
      (egfx-browser--apply-chrome-faces buf)))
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
         (bg (egfx-browser--safe-css-color
              (face-background 'default nil t) (if dark "#16181d" "#f8fafc")))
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
     "<!doctype html><html><head><meta charset='utf-8'>"
     "<title>" (egfx-browser--html-escape heading) "</title>"
     "<style>"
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
       (let ((paths nil) (ok nil))
         (condition-case nil
             (if dirs
                 (let ((d (read-directory-name "Select directory for web upload: " nil nil t)))
                   (when (and (stringp d) (not (string-empty-p d)))
                     (setq paths (list (expand-file-name d))
                           ok t)))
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
                             (push (expand-file-name next) paths)))))))))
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
   ((string= msg "egfx:hints:cancel")
    (egfx-browser--hints-cancel-local (current-buffer)))
   ((string-prefix-p "egfx:hover:" msg)
    (egfx-browser--popup-dismiss-tooltip)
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
   ((string-prefix-p "egfx:open-bg:" msg)
    (let ((u (substring msg 13)))
      (when (not (string-empty-p u))
        (egfx-browser--open-with-options u :background t
                                         :private egfx-browser--private
                                         :profile-name egfx-browser--profile-name))))
   ((string-prefix-p "egfx:console:" msg)
    (egfx-browser--console-handle-message msg))
   ((string-prefix-p "egfx:source:" msg)
    (egfx-browser--source-handle-message msg))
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

(defun egfx-browser--handle-native-event (buffer ev)
  "Handle custom native WebView event EV targeting BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (pcase (plist-get ev :type)
        ('nav-changed
         (let ((u (plist-get ev :url))
               (loading (and (plist-get ev :loading) t))
               (was-loading egfx-browser--loading)
               (url-changed nil))
           (cond
            (egfx-browser--error-page-active
             (when (and (stringp u)
                        (not (string-empty-p u))
                        (not (string= u "about:blank"))
                        (not (equal u egfx-browser--error-url))
                        (not (equal u egfx-browser--url-before-error)))
               (setq url-changed t
                     egfx-browser--url u
                     egfx-browser--error-page-active nil
                     egfx-browser--last-error nil
                     egfx-browser--error-url nil
                     egfx-browser--url-before-error nil
                     egfx-browser--hover-url nil)
               (egfx-browser--record-navigation u egfx-browser--title)))
            ((and (stringp u) (not (string-empty-p u)))
             (unless (string= u "about:blank")
               (let* ((prev-u egfx-browser--url)
                      (changed (not (equal u prev-u)))
                      (base-changed
                       (and changed
                            (not (equal (car (split-string (or u "") "#"))
                                        (car (split-string (or prev-u "") "#")))))))
                 (setq url-changed changed
                       egfx-browser--url u
                       egfx-browser--last-error nil
                       egfx-browser--error-url nil
                       egfx-browser--hover-url nil)
                 (when base-changed
                   (egfx-browser--flush-pending-callbacks "Navigation interrupted")
                   (setq egfx-browser--clip-engine-ready nil)
                   (when egfx-browser--reader-active
                     (setq egfx-browser--reader-active nil)
                     (when egfx-browser--canvas
                       (egfx-browser-eval-js
                        "(function(){var r=document.getElementById('__egfx_reader_root');if(r&&r.parentNode)r.parentNode.removeChild(r);document.documentElement.removeAttribute('data-egfx-reader');document.documentElement.style.overflow='';})();")))
                   (setq egfx-browser--input-active nil
                         egfx-browser--widget-active nil
                         egfx-browser--selection-active nil
                         egfx-browser--passthrough nil
                         egfx-browser--favicon-url nil)
                   (egfx-browser--hints-clear-overlay (current-buffer))
                   (when (and egfx-browser-auto-focus egfx-browser--web-focused)
                     (egfx-browser--release-web-focus)))
                 (egfx-browser--record-navigation u egfx-browser--title)))))
           (when (and loading (not was-loading))
             (setq egfx-browser--clip-engine-ready nil))
           (setq egfx-browser--loading (and loading (not egfx-browser--error-page-active))
                 egfx-browser--progress (float (or (plist-get ev :progress) 0.0))
                 egfx-browser--can-back (and (plist-get ev :can-back) t)
                 egfx-browser--can-forward (and (plist-get ev :can-forward) t))
           (when (and (not loading) egfx-browser--canvas
                      (not egfx-browser--error-page-active)
                      (or was-loading url-changed))
             (egfx-browser--enhance-sync-buffer (current-buffer) t)
             (egfx-browser--import-maybe-hydrate-origin (current-buffer) egfx-browser--url)
             (egfx-browser-eval-js
              (format "window.__egfxBridge&&window.__egfxBridge.setHoverBubble(%s);"
                      (if (eq egfx-browser-hover-url-display 'overlay) "true" "false")))
             (when (and (stringp egfx-browser--url)
                        (string-match-p "\\`https?://" egfx-browser--url))
               (egfx-browser--favicon-request
                (egfx-browser--short-host egfx-browser--url)
                egfx-browser--favicon-url
                egfx-browser--private
                (current-buffer))))
           (when (and (not loading) egfx-browser--pending-scroll egfx-browser--canvas)
             (let ((sx (car egfx-browser--pending-scroll))
                   (sy (cdr egfx-browser--pending-scroll)))
               (setq egfx-browser--pending-scroll nil)
               (when (or (> sx 0) (> sy 0))
                 (egfx-browser-eval-js (format "window.scrollTo(%d, %d);" sx sy)))))
           (egfx-browser--update-buffer-name)
           (egfx-browser--refresh-chrome)
           (egfx-browser--tabs-schedule-refresh)))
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
           (egfx-browser--refresh-chrome)
           (egfx-browser--tabs-schedule-refresh)))
        ('focus-changed
         (let ((focused (and (plist-get ev :focused) t))
               (had-badge (or egfx-browser--input-active
                              egfx-browser--passthrough
                              (not egfx-browser-auto-focus))))
           (when focused
             (egfx-browser--popup-dismiss-tooltip))
           (setq egfx-browser--web-focused focused)
           (unless focused
             (setq egfx-browser--input-active nil
                   egfx-browser--widget-active nil
                   egfx-browser--passthrough nil))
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
              :profile-name egfx-browser--profile-name))))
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
                                (not (string= u "about:blank")))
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
                 egfx-browser--last-error (list :url url :code code
                                                :message msg :tls tls :crash crash)
                 egfx-browser--error-page-active t)
           (when egfx-browser--canvas
             (egfx-browser--call
              egfx-browser--canvas 'load-html
              (egfx-browser--build-error-html url code msg tls crash)
              nil))
           (egfx-browser--refresh-chrome)))
        ('download-updated
         (egfx-browser--downloads-record buffer ev))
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
(declare-function egfx-browser-session-menu "egfx-browser-menu" ())
(declare-function egfx-browser-privacy-menu "egfx-browser-menu" ())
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
    (define-key map (kbd "g") #'egfx-browser-reload)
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
    (define-key map (kbd "u") #'egfx-browser-undo-close)
    (define-key map (kbd "c") #'egfx-browser-duplicate)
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
    (define-key map (kbd "y s") #'egfx-browser-copy-selection)
    (define-key map (kbd "y l") #'egfx-browser-org-store-link)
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
    (define-key map (kbd "C-c C-e") #'egfx-browser-edit-field)
    (define-key map (kbd "C-c C-o") #'egfx-browser-clip-org)
    (define-key map (kbd "C-c C-l") #'egfx-browser-org-store-link)
    (define-key map (kbd "<f12>") #'egfx-browser-devtools)
    (define-key map (kbd "w") #'egfx-browser-copy-url)
    (define-key map [remap kill-ring-save] #'egfx-browser-copy-selection)
    (define-key map (kbd "&") #'egfx-browser-open-external)
    ;; Familiar macOS / Super browser chords (buffer-local only)
    (define-key map (kbd "s-b") #'egfx-browser-sidebar-toggle)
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
    (define-key map (kbd "z H") #'egfx-browser-scroll-left)
    (define-key map (kbd "z L") #'egfx-browser-scroll-right)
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
    (define-key map (kbd "r") #'egfx-browser-reload)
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
    (define-key map (kbd "y s") #'egfx-browser-copy-selection)
    (define-key map (kbd "y l") #'egfx-browser-org-store-link)
    (define-key map (kbd "y o") #'egfx-browser-clip-org)
    (define-key map (kbd "y m") #'egfx-browser-clip-markdown)
    (define-key map (kbd "y t") #'egfx-browser-duplicate)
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
    (define-key map (kbd "C-c C-e") #'egfx-browser-edit-field)
    (define-key map (kbd "C-c C-o") #'egfx-browser-clip-org)
    (define-key map (kbd "C-c C-l") #'egfx-browser-org-store-link)
    (define-key map (kbd "<f12>") #'egfx-browser-devtools)
    (define-key map [remap kill-ring-save] #'egfx-browser-copy-selection)
    (define-key map (kbd "&") #'egfx-browser-open-external)
    ;; Familiar macOS / Super browser chords (buffer-local only)
    (define-key map (kbd "s-b") #'egfx-browser-sidebar-toggle)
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
  "Build a serializable tab snapshot plist for BUFFER."
  (with-current-buffer buffer
    (list :url (or egfx-browser--url "")
          :title (or egfx-browser--title "")
          :zoom (float (or egfx-browser--zoom 1.0))
          :pinned (and egfx-browser--pinned t)
          :private (and egfx-browser--private t)
          :profile (or egfx-browser--profile-name "default")
          :scroll-x (or egfx-browser--scroll-x 0)
          :scroll-y (or egfx-browser--scroll-y 0)
          :active (and active-p t))))

(defun egfx-browser--toggle-pin-buffer (buffer)
  "Toggle pinned state for BUFFER and return the new boolean value."
  (with-current-buffer buffer
    (setq egfx-browser--pinned (not egfx-browser--pinned))
    (egfx-browser--refresh-chrome)
    egfx-browser--pinned))

(defun egfx-browser--suspend-buffer (buffer)
  "Release native WebView owned by BUFFER and mark it suspended."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (derived-mode-p 'egfx-browser-mode)
        (egfx-browser--flush-pending-callbacks nil t)
        (setq egfx-browser--hints-state nil
              egfx-browser--reader-active nil
              egfx-browser--clip-engine-ready nil)
        (when (eq (current-buffer) egfx-browser--pip-buffer)
    (egfx-browser-pip-close))
  (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
          (ignore-errors (egfx-close egfx-browser--canvas)))
        (setq egfx-browser--canvas nil
              egfx-browser--web-focused nil
              egfx-browser--loading nil
              egfx-browser--playing-audio nil
              egfx-browser--suspended t
              egfx-browser--pending-load t
              egfx-browser--manual-suspend-visible (and (get-buffer-window buffer t) t)
              egfx-browser--pending-scroll (cons egfx-browser--scroll-x egfx-browser--scroll-y))
        (egfx-browser--render-suspended-notice)
        (egfx-browser--refresh-chrome)
        t))))

(defun egfx-browser--mount-in-window (buf win)
  "Mount BUF's native WebView inside live window WIN and dispatch pending load."
  (when (and (buffer-live-p buf) (window-live-p win))
    (with-current-buffer buf
      (when (and (derived-mode-p 'egfx-browser-mode)
                 (null egfx-browser--canvas))
        (let ((inhibit-read-only t))
          (erase-buffer))
        (let* ((pdir (or egfx-browser--profile-dir (egfx-browser--active-profile-dir)))
               (cv (egfx-browser--mount-canvas
                    win
                    pdir
                    (lambda (ev) (egfx-browser--handle-native-event buf ev))
                    egfx-browser-download-directory
                    egfx-browser-file-chooser-style
                    egfx-browser--private
                    egfx-browser--user-agent
                    egfx-browser--proxy
                    (symbol-name (egfx-browser--dark-mode-effective buf))
                    (symbol-name (egfx-browser--dark-mode-base buf))
                    (unless egfx-browser--private
                      (let ((egfx-browser--store-dir-override pdir))
                        (ignore-errors (egfx-browser--store-dark-mode-overrides-csv)))))))
          (setq egfx-browser--canvas cv
                egfx-browser--pending-load nil
                egfx-browser--suspended nil
                egfx-browser--manual-suspend-visible nil
                egfx-browser--last-active (float-time))
          (if cv
              (progn
                (egfx-browser--adblock-apply-to-buffer buf)
                (egfx-browser--enhance-sync-buffer buf nil)
                (when (and (numberp egfx-browser--zoom)
                           (> (abs (- egfx-browser--zoom 1.0)) 0.01))
                  (egfx-browser--call cv 'set-zoom egfx-browser--zoom))
                (when egfx-browser--muted
                  (egfx-browser--call cv 'set-muted t))
                (cond
                 (egfx-browser--pending-html
                  (let ((html (car egfx-browser--pending-html))
                        (base (cdr egfx-browser--pending-html)))
                    (setq egfx-browser--pending-html nil)
                    (egfx-browser--call cv 'load-html html base)))
                 ((and (stringp egfx-browser--url)
                       (not (string-empty-p egfx-browser--url)))
                  (egfx-browser--record-navigation egfx-browser--url egfx-browser--title)
                  (egfx-browser--call cv 'load-url egfx-browser--url))))
            (egfx-browser--render-unavailable-notice egfx-browser--url))
          (egfx-browser--refresh-chrome)
          (egfx-browser--tabs-refresh-buffer)
          cv)))))

(defun egfx-browser--open-restored-tab (entry background)
  "Create a restored `egfx-browser' buffer from snapshot ENTRY.
When BACKGROUND is non-nil, keep it lazy until first displayed."
  (let* ((url (egfx-browser--normalize-target (plist-get entry :url)))
         (ttl (or (plist-get entry :title) ""))
         (z (float (or (plist-get entry :zoom) 1.0)))
         (pin (and (plist-get entry :pinned) t))
         (priv (and (plist-get entry :private) t))
         (prof (or (plist-get entry :profile) (egfx-browser--active-profile-name)))
         (sx (or (plist-get entry :scroll-x) 0))
         (sy (or (plist-get entry :scroll-y) 0))
         (buf (egfx-browser--create-buffer url nil background priv prof)))
    (with-current-buffer buf
      (setq egfx-browser--title ttl
            egfx-browser--zoom z
            egfx-browser--pinned pin
            egfx-browser--scroll-x sx
            egfx-browser--scroll-y sy
            egfx-browser--pending-scroll (when (or (> sx 0) (> sy 0)) (cons sx sy)))
      (when (> (abs (- z 1.0)) 0.01)
        (setq egfx-browser--last-origin (egfx-browser--origin-of url)))
      (egfx-browser--update-buffer-name)
      (when egfx-browser--canvas
        (when (> (abs (- z 1.0)) 0.01)
          (egfx-browser--call egfx-browser--canvas 'set-zoom z))
        (egfx-browser--record-navigation url ttl)
        (egfx-browser--call egfx-browser--canvas 'load-url url))
      (egfx-browser--refresh-chrome))
    buf))

(defun egfx-browser--on-window-buffer-change (&optional frame-or-win)
  "Mount any lazy background `egfx-browser' buffer that just became visible."
  (when egfx-browser--live-buffers
    ;; Clear manual-suspend pause once a suspended buffer leaves all windows so
    ;; switching back to it later wakes it automatically.
    (dolist (b (egfx-browser--all-buffers))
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
              (when (eq w (selected-window))
                (setq egfx-browser--last-browser-window w))
              (with-current-buffer buf
                (setq egfx-browser--last-active (float-time))
                (when (and egfx-browser--pending-load
                           (null egfx-browser--canvas)
                           (not egfx-browser--manual-suspend-visible))
                  (egfx-browser--mount-in-window buf w)))))))
      (when (egfx-browser--sidebar-open-p)
        (egfx-browser--tabs-schedule-refresh)))))

(defun egfx-browser--release-focus-native (canvas)
  "Release OS keyboard focus from native WebView CANVAS cleanly back to Emacs."
  (when (and canvas (egfx-live-p canvas))
    (egfx-browser--call canvas 'focus nil)
    (when (fboundp 'egfx-grab-focus)
      (egfx-grab-focus canvas t))))

(defun egfx-browser--on-minibuffer-setup ()
  "Ensure Emacs owns OS keyboard focus whenever a minibuffer activates."
  (when egfx-browser--live-buffers
    (dolist (buf (egfx-browser--all-buffers))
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
  (when (derived-mode-p 'egfx-browser-mode)
    (egfx-browser--tabs-record-closed
     (egfx-browser--buffer-session-entry (current-buffer) nil)))
  (setq egfx-browser--live-buffers (delq (current-buffer) egfx-browser--live-buffers))
  (egfx-browser--tab-unregister (current-buffer))
  (egfx-browser--flush-pending-callbacks nil t)
  (egfx-browser--hints-cancel-local (current-buffer))
  (setq egfx-browser--reader-active nil
        egfx-browser--clip-engine-ready nil
        egfx-browser--input-active nil
        egfx-browser--widget-active nil
        egfx-browser--selection-active nil
        egfx-browser--passthrough nil)
  (when (eq (current-buffer) egfx-browser--pip-buffer)
    (egfx-browser-pip-close))
  (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
    (ignore-errors (egfx-close egfx-browser--canvas)))
  (setq egfx-browser--canvas nil
        egfx-browser--web-focused nil
        egfx-browser--pending-load nil
        egfx-browser--suspended nil)
  (unless (egfx-browser--all-buffers)
    (when (fboundp 'egfx-browser--session-toast-close)
      (egfx-browser--session-toast-close))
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

(defun egfx-browser--on-post-command ()
  "Auto-clear transient echo-area messages displayed in `egfx-browser-mode'."
  (unless (or noninteractive
              (active-minibuffer-window)
              (and (boundp 'egfx-browser--hints-state)
                   egfx-browser--hints-state))
    (when-let* ((msg (current-message)))
      (unless (and (eq egfx-browser-hover-url-display 'echo)
                   (stringp egfx-browser--hover-url)
                   (equal msg egfx-browser--hover-url))
        (egfx-browser--schedule-echo-clear msg)))))

(define-derived-mode egfx-browser-mode special-mode "Browser"
  "Major mode for native cross-platform WebView browser buffers.
Preserves Emacs `mode-line' and provides unified keyboard browsing: shortcuts
work by default while clicking editable page inputs automatically hands focus
and native OS IME to the WebView.  Press `ESC' or click outside an input to
return seamlessly, or press `C-z' for explicit raw-key passthrough."
  (setq-local buffer-read-only t)
  (use-local-map (egfx-browser--active-mode-map))
  (setq-local cursor-type nil)
  (setq-local truncate-lines t)
  (setq-local egfx-browser--show-header-line (and egfx-browser-show-header-line t))
  (setq-local header-line-format
              (when egfx-browser--show-header-line
                '(:eval (egfx-browser--header-line))))
  (setq-local bookmark-make-record-function #'egfx-browser--bookmark-make-record)
  (setq-local egfx-browser--find-case-sensitive egfx-browser-find-case-sensitive)
  (setq-local egfx-browser--last-active (float-time))
  (setq-local egfx-browser--js-callbacks (make-hash-table :test #'eql))
  (setq-local egfx-browser--cookie-callbacks (make-hash-table :test #'eql))
  (setq-local egfx-browser--export-callbacks (make-hash-table :test #'eql))
  (setq-local egfx-browser--source-callbacks (make-hash-table :test #'eql))
  (cl-pushnew (current-buffer) egfx-browser--live-buffers)
  (egfx-browser--tab-register (current-buffer))
  (egfx-browser--apply-chrome-faces (current-buffer))
  (egfx-browser--refresh-all-chrome)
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
                 "Build Emacs 29.1+ with SQLite3 support for persistent history, bookmarks, site settings, and sessions.")))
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

(defun egfx-browser--create-buffer (initial-url other-window &optional background private profile-name)
  "Create and mount a new `egfx-browser-mode' buffer for INITIAL-URL.
When BACKGROUND is non-nil, create a lazy buffer without switching windows.
When PRIVATE is non-nil, mount an ephemeral incognito WebView.
PROFILE-NAME selects the isolated profile (defaults to active profile)."
  (egfx-browser--prefs-ensure-hydrated)
  (let* ((first-tab-p (and (not private)
                           (not egfx-browser--startup-session-checked)
                           (not noninteractive)
                           egfx-browser-restore-session-on-startup
                           (null (egfx-browser--all-buffers))))
         (pname (or (and (stringp profile-name)
                         (not (string-empty-p (string-trim profile-name)))
                         (string-trim profile-name))
                    (egfx-browser--active-profile-name)))
         (pdir (egfx-browser--profile-dir-for pname))
         (buf (generate-new-buffer
               (format "*Browser%s: %s*"
                       (if private " (Private)" "")
                       (egfx-browser--short-host initial-url))))
         (win (unless background
                (if other-window
                    (display-buffer buf '(display-buffer-pop-up-window))
                  (progn
                    (switch-to-buffer buf)
                    (selected-window))))))
    (with-current-buffer buf
      (egfx-browser-mode)
      (setq egfx-browser--url (or initial-url "")
            egfx-browser--title ""
            egfx-browser--zoom 1.0
            egfx-browser--private (and private t)
            egfx-browser--profile-name pname
            egfx-browser--profile-dir pdir
            egfx-browser--user-agent egfx-browser-user-agent
            egfx-browser--proxy egfx-browser-proxy)
      (if background
          (setq egfx-browser--pending-load t)
        (let ((cv (egfx-browser--mount-canvas
                   win
                   pdir
                   (lambda (ev) (egfx-browser--handle-native-event buf ev))
                   egfx-browser-download-directory
                   egfx-browser-file-chooser-style
                   egfx-browser--private
                   egfx-browser--user-agent
                   egfx-browser--proxy
                   (symbol-name (egfx-browser--dark-mode-effective buf))
                   (symbol-name (egfx-browser--dark-mode-base buf))
                   (unless egfx-browser--private
                     (let ((egfx-browser--store-dir-override pdir))
                       (ignore-errors (egfx-browser--store-dark-mode-overrides-csv)))))))
          (setq egfx-browser--canvas cv)
          (if cv
              (progn
                (egfx-browser--adblock-apply-to-buffer buf)
                (egfx-browser--enhance-sync-buffer buf nil))
            (egfx-browser--render-unavailable-notice initial-url))))
      (egfx-browser--refresh-chrome))
    (egfx-browser--tabs-refresh-buffer)
    (when first-tab-p
      (egfx-browser--on-first-tab-opened buf))
    buf))

(cl-defun egfx-browser--open-with-options (url-or-query &key other-window background private profile-name)
  "Open URL-OR-QUERY with explicit privacy, profile, and placement options."
  (let* ((target (if (and (consp url-or-query) (eq (car url-or-query) 'buffer))
                     (if (buffer-live-p (cdr url-or-query))
                         (plist-get (egfx-browser-state (cdr url-or-query)) :url)
                       egfx-browser-home-url)
                   url-or-query))
         (url (egfx-browser--normalize-target target))
         (buf (egfx-browser--create-buffer url other-window background private profile-name)))
    (unless background
      (with-current-buffer buf
        (setq egfx-browser--last-typed-url url)
        (egfx-browser--record-navigation url "" t)
        (when egfx-browser--canvas
          (egfx-browser--call egfx-browser--canvas 'load-url url))))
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
     (list (egfx-browser--omnibar-read "Open URL, bookmark, history, or search: "
                                       nil t egfx-browser-home-url)
           current-prefix-arg)))
  (cond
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
   (t
    (let* ((url (egfx-browser--normalize-target url-or-query))
           (buf (egfx-browser--create-buffer url other-window nil)))
      (with-current-buffer buf
        (setq egfx-browser--last-typed-url url)
        (egfx-browser--record-navigation url "" t)
        (when egfx-browser--canvas
          (egfx-browser--call egfx-browser--canvas 'load-url url)))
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
        (egfx-browser--call egfx-browser--canvas 'load-html html base-url))
      (egfx-browser--refresh-chrome))
    buf))

(defun egfx-browser-goto (url-or-query)
  "Navigate the current `egfx-browser' buffer to URL-OR-QUERY."
  (interactive
   (progn
     (egfx-browser--ensure-buffer)
     (let ((history-add-new-input (not egfx-browser--private)))
       (list (egfx-browser--omnibar-read "Go to URL, bookmark, history, or search: "
                                         nil t)))))
  (cond
   ((and (consp url-or-query) (eq (car url-or-query) 'buffer)
         (buffer-live-p (cdr url-or-query)))
    (switch-to-buffer (cdr url-or-query))
    (plist-get (egfx-browser-state (cdr url-or-query)) :url))
   ((and (called-interactively-p 'any)
         (or (null url-or-query)
             (and (stringp url-or-query) (string-empty-p (string-trim url-or-query)))))
    egfx-browser--url)
   (t
    (egfx-browser--ensure-buffer)
    (let ((prev egfx-browser--url)
          (url (egfx-browser--normalize-target url-or-query)))
      (egfx-browser--flush-pending-callbacks "Navigation interrupted")
      (setq egfx-browser--url-before-error prev
            egfx-browser--url url
            egfx-browser--last-typed-url url
            egfx-browser--hover-url nil
            egfx-browser--last-error nil
            egfx-browser--error-url nil
            egfx-browser--error-page-active nil
            egfx-browser--find-query nil
            egfx-browser--find-found nil
            egfx-browser--find-index 0
            egfx-browser--find-count 0)
      (egfx-browser--update-buffer-name)
      (when (and egfx-browser--pending-load (get-buffer-window (current-buffer)))
        (egfx-browser--mount-in-window (current-buffer)
                                       (get-buffer-window (current-buffer))))
      (egfx-browser--record-navigation url "" t)
      (cond
       (egfx-browser--canvas
        (egfx-browser--enhance-sync-buffer (current-buffer) nil)
        (egfx-browser--call egfx-browser--canvas 'load-url url))
       ((not egfx-browser--pending-load)
        (egfx-browser--render-unavailable-notice url)))
      (egfx-browser--refresh-chrome)
      (egfx-browser--tabs-refresh-buffer)
      url))))

(defun egfx-browser-edit-url ()
  "Edit the current page's URL in the minibuffer and navigate to it."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let* ((history-add-new-input (not egfx-browser--private))
         (next (read-string "URL: " egfx-browser--url
                            (unless egfx-browser--private 'egfx-browser--url-history))))
    (unless (string-empty-p (string-trim next))
      (egfx-browser-goto next))))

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
  "Navigate backward in the current browser buffer's history."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((ok (egfx-browser--call egfx-browser--canvas 'back)))
    (if ok
        (setq egfx-browser--error-page-active nil
              egfx-browser--last-error nil
              egfx-browser--error-url nil)
      (when (called-interactively-p 'any)
        (message "Already at oldest page in this tab")))
    ok))

(defun egfx-browser-forward ()
  "Navigate forward in the current browser buffer's history."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((ok (egfx-browser--call egfx-browser--canvas 'forward)))
    (if ok
        (setq egfx-browser--error-page-active nil
              egfx-browser--last-error nil
              egfx-browser--error-url nil)
      (when (called-interactively-p 'any)
        (message "Already at newest page in this tab")))
    ok))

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
            egfx-browser--error-page-active nil)
      (egfx-browser--refresh-chrome)
      (egfx-browser--call egfx-browser--canvas 'load-url retry-url)))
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

(defun egfx-browser-toggle-passthrough ()
  "Toggle raw-key passthrough mode (`C-z') for web apps with own shortcuts."
  (interactive)
  (egfx-browser--ensure-buffer)
  (if (or egfx-browser--passthrough egfx-browser--web-focused)
      (progn
        (egfx-browser-focus-emacs)
        (when (called-interactively-p 'any)
          (message "Web passthrough off")))
    (when (egfx-browser-focus-web)
      (when (called-interactively-p 'any)
        (message "Web passthrough on (press ESC or C-g to return)"))
      t)))

(defun egfx-browser-quit-or-clear-find ()
  "Clear active find highlights or web focus, else signal `keyboard-quit'."
  (interactive)
  (cond
   ((and (derived-mode-p 'egfx-browser-mode)
         (stringp egfx-browser--find-query)
         (not (string-empty-p egfx-browser--find-query)))
    (egfx-browser-find-clear))
   ((and (derived-mode-p 'egfx-browser-mode) egfx-browser--web-focused)
    (egfx-browser-focus-emacs))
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
  (if (not (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas)))
      (progn
        (when (functionp callback)
          (egfx-browser--invoke-js-callback callback nil "WebView is not live"))
        nil)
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
        nil))))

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

(defun egfx-browser--apply-zoom (factor)
  "Clamp, apply, and persist per-origin zoom FACTOR for the current buffer.
Synchronizes sibling non-private tabs on the same origin and profile."
  (let ((z (max 0.25 (min 5.0 (float factor)))))
    (setq egfx-browser--zoom z)
    (egfx-browser--call egfx-browser--canvas 'set-zoom z)
    (when (and (not egfx-browser--private)
               (egfx-browser--store-trackable-url-p egfx-browser--url))
      (let ((orig (egfx-browser--origin-of egfx-browser--url))
            (pdir (and (stringp egfx-browser--profile-dir)
                       (expand-file-name egfx-browser--profile-dir))))
        (setq egfx-browser--last-origin orig)
        (ignore-errors (egfx-browser--store-site-zoom-set orig z))
        (dolist (b (egfx-browser--all-buffers))
          (when (and (buffer-live-p b)
                     (not (eq b (current-buffer)))
                     (not (buffer-local-value 'egfx-browser--private b)))
            (let ((b-url (buffer-local-value 'egfx-browser--url b))
                  (b-pdir (buffer-local-value 'egfx-browser--profile-dir b)))
              (when (and (equal (and (stringp b-pdir) (expand-file-name b-pdir)) pdir)
                         (egfx-browser--store-trackable-url-p b-url)
                         (equal (egfx-browser--origin-of b-url) orig))
                (with-current-buffer b
                  (setq egfx-browser--zoom z
                        egfx-browser--last-origin orig)
                  (when egfx-browser--canvas
                    (egfx-browser--call egfx-browser--canvas 'set-zoom z))
                  (egfx-browser--refresh-chrome))))))))
    (egfx-browser--refresh-chrome)
    z))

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
  "Find QUERY inside the current web page (reverse when BACKWARD is non-nil)."
  (interactive
   (progn
     (egfx-browser--ensure-buffer)
     (let ((history-add-new-input (not egfx-browser--private)))
       (list (read-string "Find in page: " egfx-browser--find-query
                          (unless egfx-browser--private 'egfx-browser--find-history))
             nil))))
  (egfx-browser--ensure-buffer)
  (if (or (null query) (string-empty-p query))
      (egfx-browser-find-clear)
    (setq egfx-browser--find-query query
          egfx-browser--find-found 'pending)
    (egfx-browser--call egfx-browser--canvas 'find
                        query (and backward t) (and egfx-browser--find-case-sensitive t))
    (egfx-browser--refresh-chrome)
    t))

(defun egfx-browser-find-backward (query)
  "Find QUERY backward inside the current web page."
  (interactive
   (progn
     (egfx-browser--ensure-buffer)
     (let ((history-add-new-input (not egfx-browser--private)))
       (list (read-string "Find backward in page: " egfx-browser--find-query
                          (unless egfx-browser--private 'egfx-browser--find-history))))))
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
  (setq egfx-browser--find-query nil
        egfx-browser--find-found nil
        egfx-browser--find-index 0
        egfx-browser--find-count 0)
  (egfx-browser--call egfx-browser--canvas 'find-clear)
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
          header-line-format (when show '(:eval (egfx-browser--header-line))))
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
              (when egfx-browser--show-header-line
                '(:eval (egfx-browser--header-line))))
        (when (consp egfx-browser--pip-saved-mode-line)
          (if (car egfx-browser--pip-saved-mode-line)
              (setq-local mode-line-format (cdr egfx-browser--pip-saved-mode-line))
            (kill-local-variable 'mode-line-format))
          (setq egfx-browser--pip-saved-mode-line nil)))
      (when (and (window-live-p ret-win)
                 (frame-live-p (window-frame ret-win)))
        (set-window-buffer ret-win buf))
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
             (w (max 240 (or (car-safe egfx-browser-pip-frame-size) 480)))
             (h (max 150 (or (cdr-safe egfx-browser-pip-frame-size) 270)))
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

(defun egfx-browser-toggle-mute ()
  "Toggle audio mute for the current `egfx-browser' buffer."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((next (not egfx-browser--muted)))
    (setq egfx-browser--muted next)
    (egfx-browser--call egfx-browser--canvas 'set-muted next)
    (egfx-browser--refresh-chrome)
    (egfx-browser--tabs-refresh-buffer)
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
inspector card with quick actions (`w' copy URL, `d' dark, `f' font, `a'
adblock, `b' bookmark, `c' cookies & data, `r' reset overrides, `X' forget
site, `E' full buffer).  Always returns the page state plist."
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
                                          (round (* 100.0 (plist-get st :zoom)))
                                          (if (plist-get st :zoom-override) "site" "default"))
                                  (if (plist-get st :zoom-override) :warn :dim))
                            (cons "Audio" (format "%s (muted: %s)"
                                                  (if (plist-get st :playing-audio) "playing" "idle")
                                                  (if (plist-get st :muted) "yes" "no")))
                            (cons "Status" (format "bookmarked: %s · pinned: %s · reader: %s"
                                                   (if (plist-get st :bookmarked) "yes" "no")
                                                   (if (plist-get st :pinned) "yes" "no")
                                                   (if (plist-get st :reader-mode) "on" "off")))
                            (cons "Engine" (format "%s (%s) · %d console logs"
                                                   (plist-get st :engine)
                                                   (or (plist-get st :backend) "unmounted")
                                                   (or (plist-get st :console-count) 0)))
                            (cons "Network" (format "UA: %s · Proxy: %s"
                                                    (or (plist-get st :user-agent) "default")
                                                    (or (plist-get st :proxy) "system")))))
                (when err
                  (cons "Last Error"
                        (list (list "Code" (format "%s" (plist-get err :code)) :err)
                              (list "Message" (or (plist-get err :message) "") :err))))))
         :actions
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
                             (call-interactively #'egfx-browser-forget-site)))))))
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
    (dolist (b (egfx-browser--all-buffers))
      (when (and (buffer-live-p b)
                 (not (buffer-local-value 'egfx-browser--private b)))
        (let ((b-url (buffer-local-value 'egfx-browser--url b))
              (b-pdir (buffer-local-value 'egfx-browser--profile-dir b)))
          (when (and (equal (and (stringp b-pdir) (expand-file-name b-pdir)) exp-pdir)
                     (egfx-browser--store-trackable-url-p b-url)
                     (equal (egfx-browser--origin-of b-url) orig))
            (with-current-buffer b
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
                 (and (egfx-browser--store-trackable-url-p egfx-browser--url)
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
    (when (and (not (eq egfx-browser-tab-style 'sidebar))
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
    (when-let* ((z (plist-get pl :zoom)))
      (push (format "zoom=%d%%" (round (* 100.0 z))) parts))
    (when (plist-get pl :adblock-paused)
      (push "adblock=paused" parts))
    (when-let* ((perms (plist-get pl :permissions)))
      (push (format "perms=%d" (length perms)) parts))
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
          (insert "  Keys on site row: [d] clear scheme  [f] clear font  [x] reset all  [g] refresh\n")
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
        (insert "  Audio mute (m), Reader mode (R), Passthrough (C-z), Header bar (M h),\n")
        (insert "  Tab User-Agent (A u), Private tabs (E).\n")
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
           (ts (gget "tab-style"))
           (ab (gget "adblock-enabled"))
           (pr (gget "active-profile"))
           (ua (gget "user-agent"))
           (px (gget "proxy"))
           (cs-src (egfx-browser--settings-merge-source (plist-get cs :source) (plist-get dr :source)))
           (ft-src (egfx-browser--settings-merge-source (plist-get fo :source) (plist-get fl :source) (plist-get fc :source)))
           (mo-src (egfx-browser--settings-merge-source (plist-get ml :source) (plist-get mc :source)))
           (ui-src (egfx-browser--settings-merge-source (plist-get ts :source) (plist-get ab :source)))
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
       (list "Tabs / Ads"
             (format "%s · adblock %s [%s]"
                     (egfx-browser--settings-format-val (plist-get ts :value))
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
                     (list "y" "Tabs"
                           (lambda ()
                             (egfx-browser--info-card-close)
                             (call-interactively #'egfx-browser-tab-style-set)))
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
  (let ((u (or egfx-browser--url "")))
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
        (list :url (or egfx-browser--url "")
              :title (or egfx-browser--title "")
              :loading (and egfx-browser--loading t)
              :progress (float (or egfx-browser--progress 0.0))
              :can-back (and egfx-browser--can-back t)
              :can-forward (and egfx-browser--can-forward t)
              :zoom (float (or egfx-browser--zoom 1.0))
              :zoom-override (and (not egfx-browser--private)
                                  (egfx-browser--store-trackable-url-p egfx-browser--url)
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
              :bookmarked (and (not egfx-browser--private)
                               (egfx-browser--store-bookmark-p egfx-browser--url))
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

(defun egfx-browser-close ()
  "Close the current `egfx-browser' buffer and switch to an adjacent browser tab."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser--close-buffer (current-buffer))
  t)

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
      (let ((count 0))
        (dolist (buf targets)
          (when (buffer-live-p buf)
            (kill-buffer buf)
            (cl-incf count)))
        count))))

(provide 'egfx-browser-app)
;;; egfx-browser-app.el ends here
