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
(require 'egfx)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-downloads)
(require 'egfx-browser-privacy)
(require 'egfx-browser-omnibar)
(require 'egfx-browser-library)
(require 'egfx-browser-tabs)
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
  "When non-nil, manage OS keyboard focus automatically by page input state.
Clicking or focusing editable inputs grants WebView focus and native IME;
clicking non-editable content, blurring inputs, or navigating returns focus
to Emacs seamlessly without manual mode switching."
  :type 'boolean
  :group 'egfx-browser)

(defcustom egfx-browser-message-hook nil
  "Abnormal hook run when a web page posts a custom `web-message'.
Each function is called with `(BUFFER MESSAGE)' for messages not consumed
by `egfx-browser''s internal bridge."
  :type 'hook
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

(defvar-local egfx-browser--selection-active nil
  "Non-nil when text is currently selected inside the web page.")

(defvar-local egfx-browser--passthrough nil
  "Non-nil when raw-key passthrough mode is explicitly active (`C-z').")

(defvar-local egfx-browser--hover-url nil
  "Target URL currently hovered by the pointer inside the web page, or nil.")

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

(defun egfx-browser--normalize-target (input)
  "Normalize user INPUT into a navigable URL string.
Accepts explicit schemes (`http://', `https://', `file://', `about:',
`data:', `blob:'), existing local file paths, bare hostnames (`example.com',
`localhost:8080'), search engine prefixes (`g query', `gh query', ...), or
plain search queries."
  (let ((s (string-trim (or input ""))))
    (cond
     ((string-empty-p s)
      egfx-browser-home-url)
     ((string-match-p "\\`\\(?:https?\\|file\\|about\\|data\\|blob\\):" s)
      s)
     ((or (file-name-absolute-p s)
          (string-prefix-p "~/" s)
          (and (not (string-match-p "[ \t\n]" s)) (file-exists-p s)))
      (concat "file://" (expand-file-name s)))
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

(defun egfx-browser--security-state ()
  "Return the security symbol for the current browser buffer.
One of `error', `secure', `insecure', or `local'."
  (cond
   ((and egfx-browser--last-error
         (or (plist-get egfx-browser--last-error :tls)
             (plist-get egfx-browser--last-error :crash)
             (plist-get egfx-browser--last-error :code)))
    'error)
   ((string-prefix-p "https://" (or egfx-browser--url ""))
    'secure)
   ((string-prefix-p "http://" (or egfx-browser--url ""))
    (if (string-match-p "\\`http://\\(?:localhost\\|127\\.0\\.0\\.1\\|\\[::1\\]\\)\\(?:[:/]\\|\\'\\)"
                        egfx-browser--url)
        'local
      'insecure))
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
    (file-name-nondirectory (substring url 7)))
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

(defun egfx-browser--hl-button (text face help command)
  "Return a clickable `header-line' segment TEXT invoking public COMMAND."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1]
                (lambda (event)
                  (interactive "e")
                  (let ((win (posn-window (event-start event))))
                    (when (window-live-p win)
                      (select-window win)))
                  (call-interactively command)))
    (propertize (egfx-browser--hl-escape text)
                'face face
                'mouse-face 'mode-line-highlight
                'help-echo help
                'local-map map)))

(defun egfx-browser--header-line ()
  "Render the clickable, compact theme-native `header-line-format' string."
  (let* ((badge (cond
                 (egfx-browser--suspended
                  (egfx-browser--hl-button
                   " SUSP " '(:inherit shadow :weight bold)
                   "Suspended tab — click to wake" #'egfx-browser-reload))
                 (egfx-browser--pending-load
                  (egfx-browser--hl-button
                   " BG " '(:inherit shadow :weight bold)
                   "Lazy background tab" #'egfx-browser-reload))
                 (egfx-browser--passthrough
                  (egfx-browser--hl-button
                   " PASS " '(:inherit warning :weight bold :inverse-video t)
                   "Web passthrough — click or press ESC to return" #'egfx-browser-focus-emacs))
                 (egfx-browser--web-focused
                  (egfx-browser--hl-button
                   " INPUT " '(:inherit success :weight bold :inverse-video t)
                   "Typing in web input — click or press ESC to leave" #'egfx-browser-focus-emacs))
                 (t "")))
         (menu-btn (egfx-browser--hl-button
                    "≡" 'shadow
                    "Command menu (? or C-c ;)" #'egfx-browser-menu))
         (back (egfx-browser--hl-button
                "←" (if egfx-browser--can-back 'default 'shadow)
                "Back (l)" #'egfx-browser-back))
         (fwd  (egfx-browser--hl-button
                "→" (if egfx-browser--can-forward 'default 'shadow)
                "Forward (r)" #'egfx-browser-forward))
         (rld  (if egfx-browser--loading
                   (egfx-browser--hl-button
                    (format "%d%%" (min 99 (max 1 (round (* 100.0 (or egfx-browser--progress 0.0))))))
                    'warning "Stop loading (S)" #'egfx-browser-stop)
                 (egfx-browser--hl-button
                  "↻" 'shadow "Reload (g)" #'egfx-browser-reload)))
         (priv-part (if egfx-browser--private
                        (concat " " (propertize "PRIV"
                                                'face '(:inherit font-lock-constant-face :weight bold)
                                                'help-echo "Private ephemeral tab (no history, cookies, or session saved)"))
                      ""))
         (prof-part (if (and (not egfx-browser--private)
                             (stringp egfx-browser--profile-name)
                             (not (string-empty-p egfx-browser--profile-name))
                             (not (string= egfx-browser--profile-name "default")))
                        (concat " " (propertize (egfx-browser--hl-escape
                                                 (format "[%s]" egfx-browser--profile-name))
                                                'face 'shadow
                                                'help-echo (format "Profile: %s" egfx-browser--profile-name)))
                      ""))
         (pin-part (if egfx-browser--pinned
                       (concat " " (egfx-browser--hl-button
                                    "PIN" '(:inherit warning :weight bold)
                                    "Pinned tab — click to unpin (x)" #'egfx-browser-toggle-pin))
                     ""))
         (ad-part (if (and egfx-browser-adblock-enabled
                           (egfx-browser--adblock-site-allowed-p
                            egfx-browser--url egfx-browser--profile-dir))
                      (concat " " (egfx-browser--hl-button
                                   "AD-OFF" 'warning
                                   "Content blocker paused on this site — click to resume (A)"
                                   #'egfx-browser-adblock-toggle-site))
                    ""))
         (reader-part (if egfx-browser--reader-active
                          (concat " " (egfx-browser--hl-button
                                       "READ" '(:inherit font-lock-type-face :weight bold)
                                       "Reader Mode active — click or press R to exit"
                                       #'egfx-browser-reader-mode))
                        ""))
         (bookmarked (and (not egfx-browser--private)
                          (egfx-browser--store-bookmark-p egfx-browser--url)))
         (bm-part (concat " " (egfx-browser--hl-button
                               (if bookmarked "★" "☆")
                               (if bookmarked 'warning 'shadow)
                               (if bookmarked "Bookmarked — click to remove (b)"
                                 "Bookmark page (b)")
                               #'egfx-browser-bookmark-toggle)))
         (sec-state (egfx-browser--security-state))
         (sec-part (cond
                    ((and egfx-browser--last-error (plist-get egfx-browser--last-error :tls))
                     (concat " " (egfx-browser--hl-button
                                  "!TLS" '(:inherit error :weight bold)
                                  "TLS error — click for page info (I)" #'egfx-browser-page-info)))
                    ((and egfx-browser--last-error (plist-get egfx-browser--last-error :crash))
                     (concat " " (egfx-browser--hl-button
                                  "!CRASH" '(:inherit error :weight bold)
                                  "Process terminated — click for page info (I)" #'egfx-browser-page-info)))
                    ((eq sec-state 'error)
                     (concat " " (egfx-browser--hl-button
                                  "!ERR" '(:inherit error :weight bold)
                                  "Load error — click for page info (I)" #'egfx-browser-page-info)))
                    ((eq sec-state 'insecure)
                     (concat " " (egfx-browser--hl-button
                                  "!HTTP" '(:inherit warning :weight bold)
                                  "Unencrypted HTTP — click for page info (I)" #'egfx-browser-page-info)))
                    (t "")))
         (audio-part (cond
                      (egfx-browser--muted
                       (concat " " (egfx-browser--hl-button
                                    "✕♪" 'shadow "Muted — click to unmute (m)"
                                    #'egfx-browser-toggle-mute)))
                      (egfx-browser--playing-audio
                       (concat " " (egfx-browser--hl-button
                                    "♪" 'success "Playing audio — click to mute (m)"
                                    #'egfx-browser-toggle-mute)))
                      (t "")))
         (title-str (if (and (stringp egfx-browser--title)
                             (not (string-empty-p egfx-browser--title)))
                        (egfx-browser--truncate egfx-browser--title 34)
                      (egfx-browser--short-host egfx-browser--url)))
         (title (egfx-browser--hl-button title-str 'bold
                                         "Click to edit URL (O)" #'egfx-browser-edit-url))
         (url-part (cond
                    ((and (stringp egfx-browser--hover-url)
                          (not (string-empty-p egfx-browser--hover-url)))
                     (concat (propertize " ↗ " 'face 'link)
                             (propertize (egfx-browser--hl-escape
                                          (egfx-browser--truncate egfx-browser--hover-url 60))
                                         'face 'link)))
                    ((and (stringp egfx-browser--url)
                          (not (string-empty-p egfx-browser--url)))
                     (concat (propertize " · " 'face 'shadow)
                             (egfx-browser--hl-button
                              (egfx-browser--truncate egfx-browser--url 54)
                              'shadow "Click to edit URL (O)" #'egfx-browser-edit-url)))
                    (t "")))
         (zoom-part (if (and (numberp egfx-browser--zoom)
                             (> (abs (- egfx-browser--zoom 1.0)) 0.01))
                        (concat " " (egfx-browser--hl-button
                                     (format "[%d%%]" (round (* 100.0 egfx-browser--zoom)))
                                     'shadow "Click to reset zoom to 100% (0)"
                                     #'egfx-browser-zoom-reset))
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
                          (concat " " (egfx-browser--hl-button
                                       (format "[/%s%s%s]"
                                               (egfx-browser--truncate egfx-browser--find-query 18)
                                               case-tag cnt-str)
                                       (if (eq egfx-browser--find-found nil) 'error 'match)
                                       "Click for next match (N)" #'egfx-browser-find-next)))
                      ""))
         (dl-sum (egfx-browser--downloads-active-summary))
         (dl-part (if (string-empty-p dl-sum)
                      ""
                    (egfx-browser--hl-button dl-sum 'warning
                                             "Open downloads manager (D)"
                                             #'egfx-browser-downloads))))
    (concat (if (string-empty-p badge) " " (concat " " badge " "))
            menu-btn " " back " " fwd " " rld priv-part prof-part pin-part ad-part reader-part bm-part sec-part audio-part
            "  " title url-part zoom-part find-part dl-part)))

(defun egfx-browser--refresh-chrome ()
  "Force `header-line' redraw for the current browser buffer."
  (when (derived-mode-p 'egfx-browser-mode)
    (force-mode-line-update)))

(defun egfx-browser--refresh-all-chrome ()
  "Force `header-line' redraw across all live `egfx-browser' buffers."
  (dolist (buf (egfx-browser--all-buffers))
    (with-current-buffer buf
      (force-mode-line-update))))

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

(defun egfx-browser--defer-interactive (buffer fn)
  "Run interactive prompt FN for BUFFER on the top-level event loop.
Avoids entering recursive minibuffer prompts synchronously inside the
`egfx' pipe process filter, which would block other native events."
  (run-at-time
   0 nil
   (lambda ()
     (when (buffer-live-p buffer)
       (with-current-buffer buffer
         (when (and (derived-mode-p 'egfx-browser-mode)
                    egfx-browser--canvas
                    (egfx-live-p egfx-browser--canvas))
           (funcall fn)))))))

(defun egfx-browser--handle-permission-request (ev)
  "Handle native `permission-requested' event EV in current browser buffer."
  (let* ((buf (current-buffer))
         (req-id (plist-get ev :id))
         (origin (egfx-browser--origin-of (or (plist-get ev :origin) egfx-browser--url)))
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
                               req-id (and decision t)))))))))

(defun egfx-browser--handle-auth-request (ev)
  "Handle native `auth-requested' event EV in current browser buffer."
  (let* ((buf (current-buffer))
         (req-id (plist-get ev :id))
         (host (or (plist-get ev :host) ""))
         (realm (or (plist-get ev :realm) ""))
         (is-proxy (and (plist-get ev :proxy) t))
         (found (and (not is-proxy)
                     (not (string-empty-p host))
                     (ignore-errors
                       (car (auth-source-search :host host :max 1 :create nil))))))
    (if found
        (let* ((u (or (plist-get found :user) ""))
               (s (plist-get found :secret))
               (p (if (functionp s) (funcall s) (or s ""))))
          (egfx-browser--call egfx-browser--canvas 'auth-respond req-id t u p))
      (egfx-browser--defer-interactive
       buf
       (lambda ()
         (egfx-browser-focus-emacs)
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
                               req-id ok user pass)))))))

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
                  text (or (cdr res) ""))
          (setq ok (and res t)
                text (if (stringp res) res "")))
        (egfx-browser--call egfx-browser--canvas 'dialog-respond req-id ok text)))
     ((eq kind 'alert)
      (message "[Web alert] %s" msg)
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
                               req-id ok text))))))))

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
         (apply #'egfx-browser--call egfx-browser--canvas
                'file-chooser-respond req-id ok (nreverse paths)))))))

(defun egfx-browser--handle-web-message (msg)
  "Dispatch a JS `web-message' string MSG in the current browser buffer."
  (cond
   ((not (stringp msg)) nil)
   ((or (string-prefix-p "egfx:st:" msg)
        (string-prefix-p "egfx:click:" msg))
    (let* ((is-click (string-prefix-p "egfx:click:" msg))
           (bits (substring msg (if is-click 11 8)))
           (ed (and (>= (length bits) 1) (eq (aref bits 0) ?1)))
           (sel (and (>= (length bits) 2) (eq (aref bits 1) ?1)))
           (user-act (and (>= (length bits) 3) (eq (aref bits 2) ?1))))
      (setq egfx-browser--selection-active sel
            egfx-browser--input-active
            (and ed (or egfx-browser--web-focused user-act is-click) t))
      (when egfx-browser-auto-focus
        (cond
         (egfx-browser--passthrough nil)
         (ed
          ;; Grant WebView OS focus only on user-initiated interaction so
          ;; background/page-load <input autofocus> never hijacks Emacs.
          (when (and (or user-act is-click)
                     (not egfx-browser--web-focused))
            (egfx-browser--enter-input-focus)))
         ((and (not ed)
               (or egfx-browser--web-focused is-click))
          (egfx-browser--release-web-focus))))
      (egfx-browser--refresh-chrome)))
   ((string= msg "egfx:hints:cancel")
    (egfx-browser--hints-cancel-local (current-buffer)))
   ((string-prefix-p "egfx:hover:" msg)
    (let ((u (substring msg 11)))
      (setq egfx-browser--hover-url (unless (string-empty-p u) u))
      (egfx-browser--refresh-chrome)))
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
    (egfx-browser-reload))
   ((string= msg "egfx:cmd:back")
    (egfx-browser-back))
   ((string= msg "egfx:cmd:external")
    (egfx-browser-open-external))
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
               (loading (and (plist-get ev :loading) t)))
           (cond
            (egfx-browser--error-page-active
             (when (and (stringp u)
                        (not (string-empty-p u))
                        (not (string= u "about:blank"))
                        (not (equal u egfx-browser--error-url))
                        (not (equal u egfx-browser--url-before-error)))
               (setq egfx-browser--url u
                     egfx-browser--error-page-active nil
                     egfx-browser--last-error nil
                     egfx-browser--error-url nil
                     egfx-browser--url-before-error nil
                     egfx-browser--hover-url nil)
               (egfx-browser--record-navigation u egfx-browser--title)))
            ((and (stringp u) (not (string-empty-p u)))
             (unless (string= u "about:blank")
               (let ((changed (not (equal u egfx-browser--url))))
                 (setq egfx-browser--url u
                       egfx-browser--last-error nil
                       egfx-browser--error-url nil
                       egfx-browser--hover-url nil)
                 (when changed
                   (setq egfx-browser--reader-active nil
                         egfx-browser--input-active nil
                         egfx-browser--selection-active nil
                         egfx-browser--passthrough nil)
                   (egfx-browser--hints-clear-overlay (current-buffer))
                   (when (and egfx-browser-auto-focus egfx-browser--web-focused)
                     (egfx-browser--release-web-focus)))
                 (egfx-browser--record-navigation u egfx-browser--title)))))
           (setq egfx-browser--loading (and loading (not egfx-browser--error-page-active))
                 egfx-browser--progress (float (or (plist-get ev :progress) 0.0))
                 egfx-browser--can-back (and (plist-get ev :can-back) t)
                 egfx-browser--can-forward (and (plist-get ev :can-forward) t))
           (when (and (not loading) egfx-browser--canvas
                      (not egfx-browser--error-page-active))
             (egfx-browser--enhance-sync-buffer (current-buffer) t))
           (when (and (not loading) egfx-browser--pending-scroll egfx-browser--canvas)
             (let ((sx (car egfx-browser--pending-scroll))
                   (sy (cdr egfx-browser--pending-scroll)))
               (setq egfx-browser--pending-scroll nil)
               (when (or (> sx 0) (> sy 0))
                 (egfx-browser-eval-js (format "window.scrollTo(%d, %d);" sx sy)))))
           (egfx-browser--update-buffer-name)
           (egfx-browser--refresh-chrome)
           (egfx-browser--tabs-refresh-buffer)))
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
           (egfx-browser--tabs-refresh-buffer)))
        ('focus-changed
         (let ((focused (and (plist-get ev :focused) t)))
           (setq egfx-browser--web-focused focused)
           (unless focused
             (setq egfx-browser--input-active nil
                   egfx-browser--passthrough nil)))
         (egfx-browser--refresh-chrome)
         (egfx-browser--tabs-refresh-buffer))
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
             (funcall cb ok val))))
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
         (egfx-browser--tabs-refresh-buffer))
        ('export-result
         (egfx-browser--handle-export-result ev))))))

;; ---------------------------------------------------------------------------
;; Keymap & Major Mode
;; ---------------------------------------------------------------------------

(declare-function egfx-browser-menu "egfx-browser-menu" ())

(defvar egfx-browser-mode-map
  (let ((map (make-sparse-keymap)))
    ;; Interactive Command Menu (`?' in browse mode; `C-c ;' or `≡' button anytime)
    (define-key map (kbd "?") #'egfx-browser-menu)
    (define-key map (kbd "C-c ;") #'egfx-browser-menu)
    ;; Passthrough toggle (send raw single-letter keys to rich web apps like GitHub/Figma)
    (define-key map (kbd "C-z") #'egfx-browser-toggle-passthrough)
    ;; Navigation & Tabs (high-frequency core only; full set in `?' menu)
    (define-key map (kbd "o") #'egfx-browser-goto)
    (define-key map (kbd "O") #'egfx-browser-edit-url)
    (define-key map (kbd "t") #'egfx-browser-open)
    (define-key map (kbd "T") #'egfx-browser-open-background)
    (define-key map (kbd "l") #'egfx-browser-back)
    (define-key map (kbd "r") #'egfx-browser-forward)
    (define-key map (kbd "M-<left>") #'egfx-browser-back)
    (define-key map (kbd "M-<right>") #'egfx-browser-forward)
    (define-key map (kbd "g") #'egfx-browser-reload)
    (define-key map (kbd "[ [") #'egfx-browser-prev-page)
    (define-key map (kbd "] ]") #'egfx-browser-next-page)
    ;; Library & Tab Basics
    (define-key map (kbd "b") #'egfx-browser-bookmark-toggle)
    (define-key map (kbd "B") #'egfx-browser-bookmarks)
    (define-key map (kbd "H") #'egfx-browser-history)
    (define-key map (kbd "D") #'egfx-browser-downloads)
    (define-key map (kbd "u") #'egfx-browser-undo-close)
    (define-key map (kbd "q") #'egfx-browser-close)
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
    ;; Core Page & Emacs Actions (never occupies user-reserved `C-c <letter>')
    (define-key map (kbd "d") #'egfx-browser-dark-mode-toggle)
    (define-key map (kbd "R") #'egfx-browser-reader-mode)
    (define-key map (kbd "e") #'egfx-browser-edit-field)
    (define-key map (kbd "C-c C-e") #'egfx-browser-edit-field)
    (define-key map (kbd "C-c C-o") #'egfx-browser-clip-org)
    (define-key map (kbd "C-c C-l") #'egfx-browser-org-store-link)
    (define-key map (kbd "<f12>") #'egfx-browser-devtools)
    (define-key map (kbd "w") #'egfx-browser-copy-url)
    (define-key map [remap kill-ring-save] #'egfx-browser-copy-selection)
    (define-key map (kbd "&") #'egfx-browser-open-external)
    ;; Familiar macOS / Super browser chords (buffer-local only)
    (define-key map (kbd "s-l") #'egfx-browser-edit-url)
    (define-key map (kbd "s-r") #'egfx-browser-reload)
    (define-key map (kbd "s-R") (lambda () (interactive) (egfx-browser-reload t)))
    (define-key map (kbd "s-f") #'egfx-browser-find)
    (define-key map (kbd "s-t") #'egfx-browser-open)
    (define-key map (kbd "s-T") #'egfx-browser-undo-close)
    (define-key map (kbd "s-w") #'egfx-browser-close)
    (define-key map (kbd "s-[") #'egfx-browser-back)
    (define-key map (kbd "s-]") #'egfx-browser-forward)
    (define-key map (kbd "s-=") #'egfx-browser-zoom-in)
    (define-key map (kbd "s-+") #'egfx-browser-zoom-in)
    (define-key map (kbd "s--") #'egfx-browser-zoom-out)
    (define-key map (kbd "s-0") #'egfx-browser-zoom-reset)
    (define-key map (kbd "s-c") #'egfx-browser-copy-selection)
    map)
  "Keymap active in `egfx-browser-mode' buffers.")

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
        (when (hash-table-p egfx-browser--js-callbacks)
          (clrhash egfx-browser--js-callbacks))
        (when (hash-table-p egfx-browser--export-callbacks)
          (clrhash egfx-browser--export-callbacks))
        (when (hash-table-p egfx-browser--source-callbacks)
          (clrhash egfx-browser--source-callbacks))
        (setq egfx-browser--hints-state nil
              egfx-browser--reader-active nil)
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
        (let ((cv (egfx-browser--mount-canvas
                   win
                   (or egfx-browser--profile-dir (egfx-browser--active-profile-dir))
                   (lambda (ev) (egfx-browser--handle-native-event buf ev))
                   egfx-browser-download-directory
                   egfx-browser-file-chooser-style
                   egfx-browser--private
                   egfx-browser--user-agent
                   egfx-browser--proxy)))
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
              (with-current-buffer buf
                (setq egfx-browser--last-active (float-time))
                (when (and egfx-browser--pending-load
                           (null egfx-browser--canvas)
                           (not egfx-browser--manual-suspend-visible))
                  (egfx-browser--mount-in-window buf w))))))))))

(defun egfx-browser--on-minibuffer-setup ()
  "Ensure Emacs owns OS keyboard focus whenever a minibuffer activates."
  (when egfx-browser--live-buffers
    (dolist (buf (egfx-browser--all-buffers))
      (with-current-buffer buf
        (when (and egfx-browser--canvas
                   (egfx-live-p egfx-browser--canvas)
                   (or egfx-browser--web-focused
                       (egfx-browser--call egfx-browser--canvas 'focused-p)))
          (egfx-browser--call egfx-browser--canvas 'focus nil)
          (setq egfx-browser--web-focused nil
                egfx-browser--input-active nil
                egfx-browser--passthrough nil)
          (egfx-browser--refresh-chrome))))))

(defun egfx-browser--on-kill-buffer ()
  "Record closed tab for undo, release native WebView, and clean hooks."
  (when (derived-mode-p 'egfx-browser-mode)
    (egfx-browser--tabs-record-closed
     (egfx-browser--buffer-session-entry (current-buffer) nil)))
  (setq egfx-browser--live-buffers (delq (current-buffer) egfx-browser--live-buffers))
  (when (hash-table-p egfx-browser--js-callbacks)
    (clrhash egfx-browser--js-callbacks))
  (when (hash-table-p egfx-browser--export-callbacks)
    (clrhash egfx-browser--export-callbacks))
  (when (hash-table-p egfx-browser--source-callbacks)
    (clrhash egfx-browser--source-callbacks))
  (egfx-browser--hints-cancel-local (current-buffer))
  (setq egfx-browser--reader-active nil
        egfx-browser--input-active nil
        egfx-browser--selection-active nil
        egfx-browser--passthrough nil)
  (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
    (ignore-errors (egfx-close egfx-browser--canvas)))
  (setq egfx-browser--canvas nil
        egfx-browser--web-focused nil
        egfx-browser--pending-load nil
        egfx-browser--suspended nil)
  (unless (egfx-browser--all-buffers)
    (remove-hook 'minibuffer-setup-hook #'egfx-browser--on-minibuffer-setup)
    (remove-hook 'window-buffer-change-functions #'egfx-browser--on-window-buffer-change)
    (remove-hook 'buffer-list-update-hook #'egfx-browser--on-window-buffer-change))
  (run-at-time 0 nil
               (lambda ()
                 (egfx-browser--tabs-update-auto-suspend-timer)
                 (egfx-browser--tabs-refresh-buffer))))

(define-derived-mode egfx-browser-mode special-mode "Browser"
  "Major mode for native cross-platform WebView browser buffers.
Preserves Emacs `mode-line' and provides unified keyboard browsing: shortcuts
work by default while clicking editable page inputs automatically hands focus
and native OS IME to the WebView.  Press `ESC' or click outside an input to
return seamlessly, or press `C-z' for explicit raw-key passthrough."
  (setq-local buffer-read-only t)
  (setq-local cursor-type nil)
  (setq-local truncate-lines t)
  (setq-local header-line-format '(:eval (egfx-browser--header-line)))
  (setq-local bookmark-make-record-function #'egfx-browser--bookmark-make-record)
  (setq-local egfx-browser--find-case-sensitive egfx-browser-find-case-sensitive)
  (setq-local egfx-browser--last-active (float-time))
  (setq-local egfx-browser--js-callbacks (make-hash-table :test #'eql))
  (setq-local egfx-browser--export-callbacks (make-hash-table :test #'eql))
  (setq-local egfx-browser--source-callbacks (make-hash-table :test #'eql))
  (cl-pushnew (current-buffer) egfx-browser--live-buffers)
  (add-hook 'minibuffer-setup-hook #'egfx-browser--on-minibuffer-setup)
  (add-hook 'window-buffer-change-functions #'egfx-browser--on-window-buffer-change)
  (add-hook 'buffer-list-update-hook #'egfx-browser--on-window-buffer-change)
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
         (engine (egfx-browser--engine-symbol))
         (caps (egfx-browser--native-capabilities-list))
         (sqlite-ok (egfx-browser--store-sqlite-p))
         (gui-ok (and (not noninteractive) (display-graphic-p) t))
         (container-ok (and (egfx-available-p 'native-container) t))
         (ready (egfx-browser-available-p))
         (required
          (list
           (list "Graphical Emacs frame"
                 gui-ok
                 "Run inside GUI Emacs (macOS WKWebView, Linux WebKitGTK, or Windows WebView2).")
           (list "egfx native-container host"
                 container-ok
                 "Run in GUI Emacs with the egfx-core native module built (make -C packages/egfx/native).")
           (list "egfx-browser-webview native module"
                 mod-ready
                 "Build the native WebView module with make -C apps/egfx-browser/native.")))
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
                   (if caps (mapconcat #'symbol-name caps ", ") "(none)"))
           (format "Storage backend:        %s (%s)"
                   (if sqlite-ok "sqlite" "memory-fallback")
                   (egfx-browser--store-path))
           (format "Active profile:         %s (%s)"
                   (egfx-browser--active-profile-name)
                   (egfx-browser--active-profile-dir))
           (format "Content blocker:        %s" (if egfx-browser-adblock-enabled "enabled" "disabled"))
           (format "Proxy:                  %s" (or egfx-browser-proxy "system default"))
           (format "egfx native-container:  %s" (if container-ok "ready" "unavailable"))
           (format "Module loaded:          %s" (if mod-loaded "yes" "no"))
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
          (display-buffer (current-buffer)))))
    info))

;; ---------------------------------------------------------------------------
;; Buffer Creation & Navigation API
;; ---------------------------------------------------------------------------

(defun egfx-browser--render-unavailable-notice (url)
  "Insert a clear diagnostic notice when native WebView hosting is unavailable."
  (let ((inhibit-read-only t)
        (pkg-root (directory-file-name
                   (or (egfx-browser--package-root) "apps/egfx-browser"))))
    (erase-buffer)
    (insert "\n  Native WebView backend is not available in this Emacs session.\n\n")
    (insert (format "  Target URL:  %s\n" (or url "")))
    (insert (format "  Display:     %s\n" (if (display-graphic-p) (window-system) "tty")))
    (insert (format "  Engine:      %s\n" (egfx-browser--engine-symbol)))
    (insert (format "  egfx host:   %s\n\n" (if (egfx-available-p 'native-container) "ready" "unavailable")))
    (insert "  To enable native browsing:\n")
    (insert (format "    1. Build native modules locally: make -C %s/native\n" pkg-root))
    (insert "    2. Run inside GUI Emacs (macOS WKWebView, Linux WebKitGTK, or Windows WebView2).\n")
    (insert "    3. Press `&' to open this URL in your external browser, or `q' to close.\n")
    (goto-char (point-min))))

(defun egfx-browser--create-buffer (initial-url other-window &optional background private profile-name)
  "Create and mount a new `egfx-browser-mode' buffer for INITIAL-URL.
When BACKGROUND is non-nil, create a lazy buffer without switching windows.
When PRIVATE is non-nil, mount an ephemeral incognito WebView.
PROFILE-NAME selects the isolated profile (defaults to active profile)."
  (let* ((pname (or (and (stringp profile-name)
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
                   egfx-browser--proxy)))
          (setq egfx-browser--canvas cv)
          (if cv
              (progn
                (egfx-browser--adblock-apply-to-buffer buf)
                (egfx-browser--enhance-sync-buffer buf nil))
            (egfx-browser--render-unavailable-notice initial-url))))
      (egfx-browser--refresh-chrome))
    (egfx-browser--tabs-refresh-buffer)
    buf))

(cl-defun egfx-browser--open-with-options (url-or-query &key other-window background private profile-name)
  "Open URL-OR-QUERY with explicit privacy, profile, and placement options."
  (let* ((target (if (and (consp url-or-query) (eq (car url-or-query) 'buffer))
                     (plist-get (egfx-browser-state (cdr url-or-query)) :url)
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
   (list (read-string "Private URL or search: " nil 'egfx-browser--url-history
                      egfx-browser-home-url)
         current-prefix-arg))
  (egfx-browser--open-with-options url-or-query
                                   :other-window other-window
                                   :private t))

(defun egfx-browser-open (&optional url-or-query other-window)
  "Open URL-OR-QUERY in a new native `egfx-browser' buffer and return it.
When invoked interactively, prompts via the smart Omnibar (open tabs,
bookmarks, frecency history, and search engine prefixes).  Selecting an
already-open tab switches to it directly.  When URL-OR-QUERY is nil or
empty, opens `egfx-browser-home-url'."
  (interactive
   (list (egfx-browser--omnibar-read "Open URL, bookmark, history, or search: "
                                     nil t egfx-browser-home-url)
         current-prefix-arg))
  (if (and (consp url-or-query) (eq (car url-or-query) 'buffer)
           (buffer-live-p (cdr url-or-query)))
      (let ((buf (cdr url-or-query)))
        (if other-window
            (pop-to-buffer buf)
          (switch-to-buffer buf))
        buf)
    (let* ((url (egfx-browser--normalize-target url-or-query))
           (buf (egfx-browser--create-buffer url other-window nil)))
      (with-current-buffer buf
        (setq egfx-browser--last-typed-url url)
        (egfx-browser--record-navigation url "" t)
        (when egfx-browser--canvas
          (egfx-browser--call egfx-browser--canvas 'load-url url)))
      buf)))

(defun egfx-browser-open-background (url-or-query)
  "Open URL-OR-QUERY in a new lazy background `egfx-browser' buffer and return it.
The buffer stays undisplayed and mounts its native WebView lazily when first
selected in a window."
  (interactive
   (list (egfx-browser--omnibar-read "Open in background (URL, bookmark, or search): "
                                     nil nil egfx-browser-home-url)))
  (let* ((target (if (and (consp url-or-query) (eq (car url-or-query) 'buffer))
                     (plist-get (egfx-browser-state (cdr url-or-query)) :url)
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
   (list (egfx-browser--omnibar-read "Go to URL, bookmark, history, or search: "
                                     nil t)))
  (if (and (consp url-or-query) (eq (car url-or-query) 'buffer)
           (buffer-live-p (cdr url-or-query)))
      (progn
        (switch-to-buffer (cdr url-or-query))
        (plist-get (egfx-browser-state (cdr url-or-query)) :url))
    (egfx-browser--ensure-buffer)
    (let ((prev egfx-browser--url)
          (url (egfx-browser--normalize-target url-or-query)))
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
        (egfx-browser--call egfx-browser--canvas 'load-url url))
       ((not egfx-browser--pending-load)
        (egfx-browser--render-unavailable-notice url)))
      (egfx-browser--refresh-chrome)
      (egfx-browser--tabs-refresh-buffer)
      url)))

(defun egfx-browser-edit-url ()
  "Edit the current page's URL in the minibuffer and navigate to it."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((next (read-string "URL: " egfx-browser--url 'egfx-browser--url-history)))
    (unless (string-empty-p (string-trim next))
      (egfx-browser-goto next))))

(defun egfx-browser-back ()
  "Navigate backward in the current browser buffer's history."
  (interactive)
  (egfx-browser--ensure-buffer)
  (setq egfx-browser--error-page-active nil
        egfx-browser--last-error nil
        egfx-browser--error-url nil)
  (egfx-browser--call egfx-browser--canvas 'back))

(defun egfx-browser-forward ()
  "Navigate forward in the current browser buffer's history."
  (interactive)
  (egfx-browser--ensure-buffer)
  (setq egfx-browser--error-page-active nil
        egfx-browser--last-error nil
        egfx-browser--error-url nil)
  (egfx-browser--call egfx-browser--canvas 'forward))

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
  "Grant OS keyboard focus to the native WebView for an active page input."
  (when (and egfx-browser--canvas
             (egfx-browser--call egfx-browser--canvas 'focus t))
    (setq egfx-browser--input-active t
          egfx-browser--web-focused t)
    (egfx-browser--refresh-chrome)
    t))

(defun egfx-browser--release-web-focus ()
  "Return OS keyboard focus to Emacs without disturbing page text selections."
  (setq egfx-browser--input-active nil)
  (when egfx-browser--canvas
    (egfx-browser--call egfx-browser--canvas 'focus nil))
  (setq egfx-browser--web-focused nil)
  (egfx-browser--refresh-chrome)
  t)

(defun egfx-browser-focus-web ()
  "Hand OS keyboard focus to the native WebView (passthrough / direct typing)."
  (interactive)
  (egfx-browser--ensure-buffer)
  (when (egfx-browser--call egfx-browser--canvas 'focus t)
    (setq egfx-browser--passthrough t
          egfx-browser--web-focused t)
    (egfx-browser--refresh-chrome)
    t))

(defun egfx-browser-focus-emacs ()
  "Return OS keyboard focus from the native WebView back to Emacs."
  (interactive)
  (egfx-browser--ensure-buffer)
  (setq egfx-browser--input-active nil
        egfx-browser--passthrough nil)
  (egfx-browser--call egfx-browser--canvas 'focus nil)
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
When CALLBACK is non-nil, call `(funcall CALLBACK OK VALUE)' once done."
  (egfx-browser--ensure-buffer)
  (unless (stringp script)
    (signal 'egfx-browser-error (list (format "Expected JS string: %S" script))))
  (when egfx-browser--canvas
    (let ((id (cl-incf egfx-browser--js-seq)))
      (when (functionp callback)
        (unless (hash-table-p egfx-browser--js-callbacks)
          (setq egfx-browser--js-callbacks (make-hash-table :test #'eql)))
        (puthash id callback egfx-browser--js-callbacks))
      (egfx-browser--call egfx-browser--canvas 'eval-js id script)
      id)))

(defun egfx-browser-scroll-down (&optional pixels)
  "Scroll the current web page or active container down by PIXELS.
Defaults to `egfx-browser-scroll-step'."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let ((dy (if (numberp pixels) (prefix-numeric-value pixels) egfx-browser-scroll-step)))
    (setq egfx-browser--scroll-y (max 0 (+ egfx-browser--scroll-y dy)))
    (egfx-browser-eval-js
     (format "window.__egfxBridge?window.__egfxBridge.scroll(0,%d):window.scrollBy(0,%d);"
             dy dy))))

(defun egfx-browser-scroll-up (&optional pixels)
  "Scroll the current web page or active container up by PIXELS.
Defaults to `egfx-browser-scroll-step'."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let ((dy (if (numberp pixels) (prefix-numeric-value pixels) egfx-browser-scroll-step)))
    (setq egfx-browser--scroll-y (max 0 (- egfx-browser--scroll-y dy)))
    (egfx-browser-eval-js
     (format "window.__egfxBridge?window.__egfxBridge.scroll(0,%d):window.scrollBy(0,%d);"
             (- dy) (- dy)))))

(defun egfx-browser-scroll-page-down ()
  "Scroll the current web page or active container down by one viewport page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser-eval-js
   "(function(){var d=Math.round((window.innerHeight||600)*0.85);if(window.__egfxBridge)window.__egfxBridge.scroll(0,d);else window.scrollBy(0,d);})();"))

(defun egfx-browser-scroll-page-up ()
  "Scroll the current web page or active container up by one viewport page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser-eval-js
   "(function(){var d=-Math.round((window.innerHeight||600)*0.85);if(window.__egfxBridge)window.__egfxBridge.scroll(0,d);else window.scrollBy(0,d);})();"))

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
  "Clamp, apply, and persist per-origin zoom FACTOR for the current buffer."
  (let ((z (max 0.25 (min 5.0 (float factor)))))
    (setq egfx-browser--zoom z)
    (egfx-browser--call egfx-browser--canvas 'set-zoom z)
    (when (and (not egfx-browser--private)
               (egfx-browser--store-trackable-url-p egfx-browser--url))
      (let ((orig (egfx-browser--origin-of egfx-browser--url)))
        (setq egfx-browser--last-origin orig)
        (ignore-errors (egfx-browser--store-site-zoom-set orig z))))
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
   (list (read-string "Find in page: " egfx-browser--find-query 'egfx-browser--find-history)
         nil))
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
   (list (read-string "Find backward in page: "
                      egfx-browser--find-query 'egfx-browser--find-history)))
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

(defun egfx-browser-page-info ()
  "Display security, navigation, audio, and capability info for the current page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let* ((st (egfx-browser-state))
         (err (plist-get st :last-error))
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
                 (format "User-Agent:     %s" (or (plist-get st :user-agent) "engine default"))
                 (format "Proxy:          %s" (or (plist-get st :proxy) "system default"))
                 (format "Bookmarked:     %s" (if (plist-get st :bookmarked) "yes" "no"))
                 (format "Pinned:         %s" (if (plist-get st :pinned) "yes" "no"))
                 (format "Engine:         %s (%s)"
                         (plist-get st :engine) (or (plist-get st :backend) "unmounted"))
                 (format "Zoom:           %d%%" (round (* 100.0 (plist-get st :zoom))))
                 (format "Audio:          %s (muted: %s)"
                         (if (plist-get st :playing-audio) "playing" "idle")
                         (if (plist-get st :muted) "yes" "no"))
                 (format "Dark mode:      %s (global: %s)"
                         (plist-get st :dark-mode) egfx-browser-dark-mode)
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
      (display-buffer (current-buffer)))
    st))

(defun egfx-browser-permissions ()
  "Display remembered per-origin site permissions and return an alist copy."
  (interactive)
  (let ((entries (egfx-browser--store-permissions-all)))
    (when (called-interactively-p 'any)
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
        (display-buffer (current-buffer))))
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
   "(window.getSelection ? window.getSelection().toString() : '')"
   (lambda (ok val)
     (if (and ok (stringp val) (not (string-empty-p val)))
         (progn
           (kill-new val)
           (message "Copied %d chars from web page" (length val)))
       (message "No selection in web page")))))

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
              :web-focused (and egfx-browser--web-focused t)
              :input-active (and egfx-browser--input-active t)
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
              :dark-mode (egfx-browser--dark-mode-effective buf)
              :reader-mode (and egfx-browser--reader-active t)
              :console-count (length egfx-browser--console-logs)
              :last-error (and egfx-browser--last-error
                               (copy-sequence egfx-browser--last-error))
              :pending-load (and egfx-browser--pending-load t)
              :engine (egfx-browser--engine-symbol)
              :capabilities (egfx-browser-capabilities buf)
              :backend (and info (plist-get info :backend))
              :live (and live t))))))

(defun egfx-browser-close ()
  "Close the current `egfx-browser' buffer and release its native WebView."
  (interactive)
  (egfx-browser--ensure-buffer)
  (kill-buffer (current-buffer))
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
