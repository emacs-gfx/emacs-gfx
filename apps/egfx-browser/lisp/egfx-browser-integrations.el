;;; egfx-browser-integrations.el --- browse-url, bookmark.el, Org & Edit-with-Emacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Deep Emacs ecosystem integration for `egfx-browser':
;;   - `browse-url' handler with ordered regexp domain routing (open in
;;     `egfx-browser', background tab, private tab, named profile, or external
;;     system browser with recursion protection)
;;   - `bookmark.el' protocol (`bookmark-make-record-function' &
;;     `egfx-browser-bookmark-jump') so `C-x r m' / `C-x r b' jumps cleanly
;;     across source files and web pages
;;   - `org-mode' integration (`org-link-set-parameters' for `org-store-link'
;;     plus `egfx-browser:' links, and one-key Org / Markdown clipping of the
;;     active selection or extracted article)
;;   - Code block copy (`egfx-browser-hint-copy-code'): Link Hints on code
;;     blocks, copied through the clip engine's gutter-aware extractor
;;   - Edit with Emacs (`egfx-browser-edit-field' & `egfx-browser-edit-mode'):
;;     pull any `<textarea>', text `<input>', or `contenteditable' into a native
;;     Emacs editing buffer and push changes back with framework-compatible
;;     `input' / `change' events (`C-c C-c' commit, `C-c C-s' sync, `C-c C-k'
;;     abort)

;;; Code:

(require 'bookmark)
(require 'browse-url)
(require 'egfx-browser-popup)
(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egfx-browser-backend)
(require 'egfx-browser-privacy)
(require 'egfx-browser-enhance)
(require 'egfx-browser-hints)

(defvar egfx-browser-external-browser-function)
(defvar egfx-browser--url)
(defvar egfx-browser--title)
(defvar egfx-browser--canvas)
(defvar egfx-browser--private)
(defvar egfx-browser--profile-name)
(defvar egfx-browser--web-focused)

(defvar org-stored-links)

(declare-function org-link-set-parameters "ol" (type &rest parameters))
(declare-function org-link-store-props "ol" (&rest plist))
(declare-function org-link-make-string "ol" (link &optional description))
(declare-function org-capture "org-capture" (&optional goto keys))
(declare-function org-mode "org" ())
(declare-function dictionary-search "dictionary" (word &optional dictionary))

(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser--all-buffers "egfx-browser-app" ())
(declare-function egfx-browser--canonical-url "egfx-browser-app" (&optional buffer))
(declare-function egfx-browser--normalize-target "egfx-browser-app" (input))
(declare-function egfx-browser-available-p "egfx-browser-app" (&optional frame))
(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))
(declare-function egfx-browser-focus-emacs "egfx-browser-app" ())
(declare-function egfx-browser--enter-input-focus "egfx-browser-app" ())
(declare-function egfx-browser-open "egfx-browser-app" (&optional url-or-query other-window))
(declare-function egfx-browser--open-with-options "egfx-browser-app"
                  (url-or-query &rest opts))

;; ---------------------------------------------------------------------------
;; Customization Variables
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-browse-url-rules nil
  "Ordered alist of `(REGEXP . ACTION)' URL routing rules for `browse-url'.
Each REGEXP is matched against the target URL string.  ACTION may be:
  `egfx-browser'  Open in a foreground `egfx-browser' buffer
  `background'    Open in a lazy background `egfx-browser' buffer
  `private'       Open in an ephemeral private `egfx-browser' buffer
  `external'      Delegate to `egfx-browser-browse-url-fallback'
  (:profile NAME) Open inside named `egfx-browser' profile NAME
  FUNCTION        Custom opener called with `(URL NEW-WINDOW)'"
  :type '(alist :key-type regexp
                :value-type (choice (const :tag "egfx-browser" egfx-browser)
                                    (const :tag "Background tab" background)
                                    (const :tag "Private tab" private)
                                    (const :tag "External browser" external)
                                    (sexp :tag "Profile plist (:profile NAME)")
                                    (function :tag "Custom handler")))
  :group 'egfx-browser)

(defcustom egfx-browser-browse-url-default-action 'egfx-browser
  "Default routing action when no rule in `egfx-browser-browse-url-rules' matches."
  :type '(choice (const :tag "egfx-browser" egfx-browser)
                 (const :tag "Background tab" background)
                 (const :tag "Private tab" private)
                 (const :tag "External browser" external))
  :group 'egfx-browser)

(defcustom egfx-browser-browse-url-fallback nil
  "External browser function used when routing a URL to `external'.
When nil, uses `egfx-browser-external-browser-function' if set, otherwise
`browse-url-default-browser'."
  :type '(choice (const :tag "Default external browser" nil) function)
  :group 'egfx-browser)

(defcustom egfx-browser-clip-org-file nil
  "Optional Org file path where `egfx-browser-clip-org' appends clipped notes.
When nil, clipped Org content opens in a `*Browser Clip*' buffer and is copied
to the kill ring."
  :type '(choice (const :tag "Open in buffer & kill ring" nil)
                 (file :tag "Append to Org file"))
  :group 'egfx-browser)

(defcustom egfx-browser-hint-copy-format 'markdown
  "Default serialization format (`markdown' or `org') for `y T' and `y p' hints.
Prefixing `egfx-browser-hint-copy-table' or `egfx-browser-hint-copy-element'
with `C-u' switches to the alternate format for that invocation."
  :type '(choice (const :tag "Markdown" markdown)
                 (const :tag "Org" org))
  :group 'egfx-browser)

(defcustom egfx-browser-selection-actions
  '(("Lookup definition (Emacs dictionary)" . egfx-browser--selection-dictionary-lookup)
    ("Capture quote with org-capture"       . egfx-browser--selection-org-capture)
    ("Search web in new tab"                . egfx-browser--selection-web-search)
    ("Copy plain selection"                 . egfx-browser--selection-copy))
  "Alist of `(LABEL . FUNCTION)' actions for `egfx-browser-selection-act'.
Each FUNCTION is called with two arguments `(TEXT META-PLIST)', where
META-PLIST contains `:url', `:raw-url', `:title', and `:buffer'."
  :type '(alist :key-type (string :tag "Action label")
                :value-type (function :tag "Handler (TEXT META-PLIST)"))
  :group 'egfx-browser)

(defcustom egfx-browser-edit-default-mode #'text-mode
  "Major mode used in `egfx-browser-edit-field' editing buffers.
May be a mode function symbol (such as `text-mode' or `markdown-mode') or an
alist of `(URL-REGEXP . MODE-FUNCTION)' rules."
  :type '(choice (function :tag "Major mode function")
                 (alist :key-type regexp :value-type function))
  :group 'egfx-browser)

(defcustom egfx-browser-edit-focus-web-on-commit t
  "When non-nil, hand focus back to the edited web field on `C-c C-c'."
  :type 'boolean
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; 1. `browse-url' Native Handler & Domain Routing
;; ---------------------------------------------------------------------------

(defvar egfx-browser--saved-browse-url-function nil
  "Previous `browse-url-browser-function' saved before installing.")

(defun egfx-browser--external-open-url (url &rest args)
  "Open URL in the external OS browser without recursing into `egfx-browser'."
  (let* ((cand (or egfx-browser-browse-url-fallback
                   (and (boundp 'egfx-browser-external-browser-function)
                        egfx-browser-external-browser-function)))
         (fn (cond
              ((and (functionp cand) (not (eq cand #'egfx-browser-browse-url)))
               cand)
              ((and (functionp browse-url-browser-function)
                    (not (eq browse-url-browser-function #'egfx-browser-browse-url)))
               browse-url-browser-function)
              (t #'browse-url-default-browser))))
    (apply fn url args)))

(defun egfx-browser--browse-url-decide (url)
  "Resolve routing action for URL using `egfx-browser-browse-url-rules'."
  (let ((matched
         (cl-loop for (re . act) in egfx-browser-browse-url-rules
                  when (and (stringp re) (string-match-p re (or url "")))
                  return act)))
    (or matched egfx-browser-browse-url-default-action 'egfx-browser)))

(defun egfx-browser-browse-url (url &optional new-window)
  "Open URL according to `egfx-browser-browse-url-rules'.
Suitable for `browse-url-browser-function'.  NEW-WINDOW opens in another
window when routing to `egfx-browser'.  Automatically falls back to the
external OS browser when native `egfx-browser' hosting is unavailable (outside
`mock' backend tests)."
  (interactive (browse-url-interactive-arg "URL: "))
  (let* ((action (egfx-browser--browse-url-decide url))
         (can-embed (or (eq egfx-default-backend 'mock)
                        (egfx-browser-available-p))))
    (cond
     ((and (functionp action)
           (not (memq action '(egfx-browser external background private))))
      (funcall action url new-window))
     ((or (eq action 'external) (not can-embed))
      (egfx-browser--external-open-url url new-window))
     ((eq action 'background)
      (egfx-browser--open-with-options url :background t))
     ((eq action 'private)
      (egfx-browser--open-with-options url :other-window new-window :private t))
     ((and (consp action) (eq (car action) :profile) (stringp (cadr action)))
      (egfx-browser-open-in-profile (cadr action) url))
     ((and (consp action) (equal (car action) "profile") (stringp (cdr action)))
      (egfx-browser-open-in-profile (cdr action) url))
     (t
      (egfx-browser--open-with-options url :other-window new-window)))))

(defun egfx-browser-browse-url-install (&optional disable)
  "Set `browse-url-browser-function' to `egfx-browser-browse-url'.
With prefix arg DISABLE, restore the previously configured browser function."
  (interactive "P")
  (if disable
      (progn
        (setq browse-url-browser-function
              (or egfx-browser--saved-browse-url-function
                  #'browse-url-default-browser))
        (setq egfx-browser--saved-browse-url-function nil)
        (when (called-interactively-p 'any)
          (message "Restored browse-url-browser-function to %S"
                   browse-url-browser-function)))
    (unless (eq browse-url-browser-function #'egfx-browser-browse-url)
      (setq egfx-browser--saved-browse-url-function browse-url-browser-function))
    (setq browse-url-browser-function #'egfx-browser-browse-url)
    (when (called-interactively-p 'any)
      (message "Installed egfx-browser-browse-url as browse-url-browser-function")))
  browse-url-browser-function)

;; ---------------------------------------------------------------------------
;; 2. `bookmark.el' Protocol Integration (`C-x r m' / `C-x r b')
;; ---------------------------------------------------------------------------

(defun egfx-browser--bookmark-make-record ()
  "Build an Emacs `bookmark.el' record for the current `egfx-browser' buffer."
  (egfx-browser--ensure-buffer)
  (let* ((url (if (fboundp 'egfx-browser--canonical-url)
                  (egfx-browser--canonical-url)
                (or egfx-browser--url "")))
         (title (string-trim (or egfx-browser--title "")))
         (name (if (string-empty-p title) url title))
         (prof (or egfx-browser--profile-name "default")))
    `(,name
      (location . ,url)
      (url . ,url)
      (profile . ,prof)
      (handler . egfx-browser-bookmark-jump))))

(defun egfx-browser-bookmark-jump (bookmark)
  "Jump to an `egfx-browser' BOOKMARK created via `bookmark-set' (`C-x r m').
Reuses an already-open buffer for the same URL and profile when present;
otherwise creates a lazy buffer for `bookmark--jump-via' to display and mount."
  (let* ((raw-url (or (bookmark-prop-get bookmark 'location)
                      (bookmark-prop-get bookmark 'url)))
         (url (if (and (stringp raw-url)
                       (not (string-empty-p raw-url))
                       (fboundp 'egfx-browser--normalize-target))
                  (egfx-browser--normalize-target raw-url)
                raw-url))
         (prof (or (bookmark-prop-get bookmark 'profile) "default")))
    (unless (and (stringp url) (not (string-empty-p url)))
      (user-error "Bookmark has no URL"))
    (let ((existing
           (cl-find-if
            (lambda (b)
              (and (buffer-live-p b)
                   (with-current-buffer b
                     (and (derived-mode-p 'egfx-browser-mode)
                          (not egfx-browser--private)
                          (or (equal egfx-browser--url url)
                              (and (fboundp 'egfx-browser--canonical-url)
                                   (equal (egfx-browser--canonical-url b) url)))
                          (equal (or egfx-browser--profile-name "default") prof)))))
            (egfx-browser--all-buffers))))
      (if existing
          (set-buffer existing)
        ;; Create lazily so `bookmark--jump-via''s display-function displays it
        ;; in the target window (supporting both `C-x r b' and `C-x 4 r b')
        ;; before `window-buffer-change-functions' mounts the native WebView.
        (let ((buf (egfx-browser--open-with-options url
                                                    :background t
                                                    :profile-name prof)))
          (set-buffer buf)))
      (current-buffer))))

;; ---------------------------------------------------------------------------
;; 3. `org-mode' Link Storage & Org / Markdown Clipping
;; ---------------------------------------------------------------------------

(defun egfx-browser--org-follow (path &optional _arg)
  "Open an `egfx-browser:' Org link pointing to PATH."
  (egfx-browser-open path))

(defun egfx-browser--org-store-link (&optional _interactive?)
  "Store an Org link for the current `egfx-browser-mode' buffer."
  (when (derived-mode-p 'egfx-browser-mode)
    (let* ((url (if (fboundp 'egfx-browser--canonical-url)
                    (egfx-browser--canonical-url)
                  (or egfx-browser--url "")))
           (title (string-trim (or egfx-browser--title "")))
           (desc (if (string-empty-p title) url title))
           (scheme (if (string-match "\\`\\([a-zA-Z][a-zA-Z0-9+.-]*\\):" url)
                       (downcase (match-string 1 url))
                     "https")))
      (when (not (string-empty-p url))
        (org-link-store-props
         :type scheme
         :link url
         :description desc)
        t))))

(defun egfx-browser--register-org-links ()
  "Register `egfx-browser' link parameters with Org (`ol.el')."
  (when (fboundp 'org-link-set-parameters)
    (org-link-set-parameters
     "egfx-browser"
     :follow #'egfx-browser--org-follow
     :store #'egfx-browser--org-store-link)))

(with-eval-after-load 'ol
  (egfx-browser--register-org-links))
(when (featurep 'ol)
  (egfx-browser--register-org-links))

(defun egfx-browser--format-org-link (url title)
  "Format URL and TITLE into a bracket-safe Org link `[[URL][TITLE]]'."
  (let* ((clean-title (replace-regexp-in-string
                       "[\r\n]+" " "
                       (string-trim (or title ""))))
         (safe-title (if (string-empty-p clean-title)
                         url
                       (replace-regexp-in-string
                        "\\]" ")"
                        (replace-regexp-in-string "\\[" "(" clean-title)))))
    (if (fboundp 'org-link-make-string)
        (org-link-make-string url safe-title)
      (format "[[%s][%s]]" url safe-title))))

(defun egfx-browser--format-markdown-link (url title)
  "Format URL and TITLE into a CommonMark-safe Markdown link `[TITLE](URL)'."
  (let* ((clean-title (replace-regexp-in-string
                       "[\r\n]+" " "
                       (string-trim (or title ""))))
         (safe-title (if (string-empty-p clean-title)
                         url
                       (replace-regexp-in-string
                        "\\([][\\\\]\\)" "\\\\\\1" clean-title)))
         (safe-url (replace-regexp-in-string
                    ")" "%29"
                    (replace-regexp-in-string "(" "%28" url))))
    (format "[%s](%s)" safe-title safe-url)))

(defun egfx-browser-copy-org-link ()
  "Copy current page URL and title as an Org link `[[URL][TITLE]]' (`y O')."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let* ((url (if (fboundp 'egfx-browser--canonical-url)
                  (egfx-browser--canonical-url)
                (or egfx-browser--url "")))
         (_ (when (string-empty-p url)
              (user-error "No URL in current browser buffer")))
         (link (egfx-browser--format-org-link url egfx-browser--title)))
    (kill-new link)
    (when (called-interactively-p 'any)
      (message "Copied Org link: %s" link))
    link))

(defun egfx-browser-copy-markdown-link ()
  "Copy current page URL and title as Markdown `[TITLE](URL)' (`y M')."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let* ((url (if (fboundp 'egfx-browser--canonical-url)
                  (egfx-browser--canonical-url)
                (or egfx-browser--url "")))
         (_ (when (string-empty-p url)
              (user-error "No URL in current browser buffer")))
         (link (egfx-browser--format-markdown-link url egfx-browser--title)))
    (kill-new link)
    (when (called-interactively-p 'any)
      (message "Copied Markdown link: %s" link))
    link))

(defun egfx-browser-org-store-link ()
  "Store an Org link (`[[URL][TITLE]]') for the current page.
Pushes the link to `org-stored-links' (when Org is loaded) and copies it to
the kill ring.  If text is selected on the web page, appends a quote block."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let* ((buf (current-buffer))
         (url (if (fboundp 'egfx-browser--canonical-url)
                  (egfx-browser--canonical-url)
                (or egfx-browser--url "")))
         (title (let ((tl (string-trim (or egfx-browser--title ""))))
                  (if (string-empty-p tl) url tl)))
         (org-link (egfx-browser--format-org-link url title)))
    (when (string-empty-p url)
      (user-error "No URL in current browser buffer"))
    (when (boundp 'org-stored-links)
      (push (list url title) org-stored-links))
    (if (and egfx-browser--canvas
             (not (eq (plist-get (and (egfx-live-p egfx-browser--canvas)
                                      (egfx-canvas-info egfx-browser--canvas))
                                 :backend)
                      'mock)))
        (egfx-browser-eval-js
         "(window.__egfxBridge&&window.__egfxBridge.selectedText?window.__egfxBridge.selectedText().trim():(window.getSelection?window.getSelection().toString().trim():''))"
         (lambda (ok sel)
           (let ((out (if (and ok (stringp sel) (not (string-empty-p sel)))
                          (format "%s\n#+begin_quote\n%s\n#+end_quote\n" org-link sel)
                        org-link)))
             (kill-new out)
             (when (buffer-live-p buf)
               (message "Stored Org link%s: %s"
                        (if (and ok (stringp sel) (not (string-empty-p sel)))
                            " + selection" "")
                        org-link)))))
      (kill-new org-link)
      (when (called-interactively-p 'any)
        (message "Stored Org link: %s" org-link)))
    org-link))

(defun egfx-browser--clip-insert-links (body links fmt-fn)
  "Replace each link in LINKS once in BODY via FMT-FN without re-matching URLs."
  (let ((pos 0)
        (out body))
    (dolist (lk links)
      (let ((lt (plist-get lk :text))
            (lu (plist-get lk :href)))
        (when (and (stringp lt) (not (string-empty-p lt))
                   (stringp lu) (string-prefix-p "http" lu))
          (when-let* ((idx (string-search lt out pos)))
            (let ((rep (funcall fmt-fn lt lu)))
              (setq out (concat (substring out 0 idx) rep (substring out (+ idx (length lt))))
                    pos (+ idx (length rep))))))))
    out))

(defun egfx-browser--clip-str (val &optional default)
  "Return VAL when it is a string, otherwise DEFAULT (or empty string)."
  (if (stringp val) val (or default "")))

(defun egfx-browser--clip-trim-code (text)
  "Normalize line endings and trim outer blank lines of code TEXT.
Preserves leading horizontal indentation on the first non-empty line."
  (let* ((s (replace-regexp-in-string "\r\n?" "\n" (egfx-browser--clip-str text)))
         (s (replace-regexp-in-string "\\`\\(?:[ \t]*\n\\)+" "" s)))
    (replace-regexp-in-string "[ \t\n]+\\'" "" s)))

(defun egfx-browser--clip-code-lang (lang)
  "Return sanitized single-token code language string LANG, or empty string."
  (let ((s (string-trim (egfx-browser--clip-str lang))))
    (if (string-match-p "\\`[A-Za-z0-9_+.#-]+\\'" s) s "")))

(defun egfx-browser--clip-markdown-fence (text)
  "Return a CommonMark backtick fence longer than any backtick run in TEXT."
  (let ((max-run 0)
        (pos 0))
    (while (string-match "`+" text pos)
      (setq max-run (max max-run (- (match-end 0) (match-beginning 0)))
            pos (match-end 0)))
    (make-string (max 3 (1+ max-run)) ?`)))

(defun egfx-browser--clip-buffer-title (raw)
  "Sanitize RAW page title for use in a `*Browser Clip: ...*' buffer name."
  (let* ((clean (string-trim
                 (replace-regexp-in-string
                  "[\r\n\t[:cntrl:]]+" " "
                  (egfx-browser--clip-str raw ""))))
         (clean (replace-regexp-in-string "  +" " " clean)))
    (cond
     ((string-empty-p clean) "Page")
     ((> (length clean) 80) (concat (substring clean 0 77) "..."))
     (t clean))))

(defun egfx-browser--clip-activate-mode (format)
  "Activate Org or Markdown major mode in the current clip buffer safely.
Returns nil on success, or an error description string after falling back."
  (let ((mode-fn (cond
                  ((and (eq format 'org) (fboundp 'org-mode)) #'org-mode)
                  ((and (eq format 'markdown) (fboundp 'markdown-mode)) #'markdown-mode)
                  (t #'text-mode))))
    (condition-case err
        (progn
          (funcall mode-fn)
          nil)
      (error
       (let ((msg (format "%s failed: %s" mode-fn (error-message-string err))))
         (unless (eq mode-fn #'text-mode)
           (condition-case nil
               (text-mode)
             (error (fundamental-mode))))
         msg)))))

(defun egfx-browser--clip-format-table-fallback (blk format)
  "Format fallback structured table block BLK as Org or Markdown lines."
  (let* ((caption (string-trim (egfx-browser--clip-str (plist-get blk :caption))))
         (hdr-cnt (let ((h (plist-get blk :headerCount))) (if (integerp h) h 0)))
         (raw-rows (let ((rs (plist-get blk :rows))) (and (listp rs) rs)))
         (rows (cl-loop for r in raw-rows
                        when (listp r)
                        collect (mapcar (lambda (c) (string-trim (egfx-browser--clip-str c))) r)))
         (ncols (cl-loop for r in rows maximize (length r) into m finally return (or m 0)))
         (lines nil))
    (when (> ncols 0)
      (when (not (string-empty-p caption))
        (push (if (eq format 'org) (concat "#+CAPTION: " caption) caption) lines)
        (when (eq format 'markdown) (push "" lines)))
      (let* ((esc (lambda (s)
                    (let ((flat (replace-regexp-in-string
                                 "[ \t\r\n]+" " "
                                 (egfx-browser--clip-str s))))
                      (if (eq format 'org)
                          (string-replace "|" "\\vert{}" flat)
                        (string-replace "|" "\\|" flat)))))
             (fmt-row (lambda (r)
                        (let ((cells nil))
                          (dotimes (i ncols)
                            (push (funcall esc (or (nth i r) "")) cells))
                          (concat "| " (mapconcat #'identity (nreverse cells) " | ") " |"))))
             (sep (if (eq format 'org)
                      (concat "|" (mapconcat (lambda (_) "---") (make-list ncols nil) "+") "|")
                    (concat "| " (mapconcat (lambda (_) "---") (make-list ncols nil) " | ") " |")))
             (idx 0)
             (total (length rows)))
        (dolist (r rows)
          (push (funcall fmt-row r) lines)
          (cond
           ((and (eq format 'markdown) (= idx 0))
            (push sep lines))
           ((and (eq format 'org) (> hdr-cnt 0) (= idx (1- hdr-cnt)) (< (1+ idx) total))
            (push sep lines)))
          (setq idx (1+ idx))))
      (push "" lines))
    (nreverse lines)))

(defun egfx-browser--clip-format-org (data &optional selection)
  "Format extracted article DATA plist (or SELECTION) as Org syntax."
  (let* ((title (let ((tl (string-trim (egfx-browser--clip-str (plist-get data :title)))))
                  (if (string-empty-p tl) "Untitled" tl)))
         (url (string-trim (egfx-browser--clip-str (plist-get data :url))))
         (byline (string-trim (egfx-browser--clip-str (plist-get data :byline))))
         (published (string-trim (egfx-browser--clip-str (plist-get data :published))))
         (pre-org (string-trim (egfx-browser--clip-str (plist-get data :org))))
         (blocks (let ((bs (plist-get data :blocks))) (and (listp bs) bs)))
         (sel (string-trim (egfx-browser--clip-str selection)))
         (ts (format-time-string "[%Y-%m-%d %a %H:%M]"))
         (lines (list
                 (if (string-empty-p url)
                     (format "* %s" title)
                   (format "* [[%s][%s]]" url title))
                 ":PROPERTIES:"
                 (format ":SOURCE: %s" url)
                 (format ":CLIPPED: %s" ts))))
    (unless (string-empty-p byline)
      (setq lines (append lines (list (format ":AUTHOR: %s" byline)))))
    (unless (string-empty-p published)
      (setq lines (append lines (list (format ":PUBLISHED: %s" published)))))
    (setq lines (append lines (list ":END:" "")))
    (cond
     ((not (string-empty-p pre-org))
      (setq lines (append lines (list pre-org))))
     ((not (string-empty-p sel))
      (setq lines (append lines
                          (list "#+begin_quote"
                                sel
                                "#+end_quote"))))
     (t
      (dolist (blk blocks)
        (when (listp blk)
          (let* ((tag (egfx-browser--clip-str (plist-get blk :tag) "p"))
                 (raw (egfx-browser--clip-str (plist-get blk :text)))
                 (txt (if (string= tag "pre")
                          (egfx-browser--clip-trim-code raw)
                        (string-trim raw)))
                 (links (let ((ls (plist-get blk :links))) (and (listp ls) ls))))
            (cond
             ((string= tag "table")
              (setq lines (append lines (egfx-browser--clip-format-table-fallback blk 'org))))
             ((string= tag "hr")
              (setq lines (append lines (list "-----" ""))))
             ((not (string-blank-p txt))
              (pcase tag
                ("h1" (setq lines (append lines (list (concat "** " txt) ""))))
                ("h2" (setq lines (append lines (list (concat "** " txt) ""))))
                ("h3" (setq lines (append lines (list (concat "*** " txt) ""))))
                ("h4" (setq lines (append lines (list (concat "**** " txt) ""))))
                ("h5" (setq lines (append lines (list (concat "***** " txt) ""))))
                ("h6" (setq lines (append lines (list (concat "****** " txt) ""))))
                ("li" (setq lines (append lines (list (concat "- " txt)))))
                ("blockquote"
                 (setq lines (append lines (list "#+begin_quote" txt "#+end_quote" ""))))
                ("pre"
                 (let* ((lang (egfx-browser--clip-code-lang (plist-get blk :lang)))
                        (hdr (if (string-empty-p lang)
                                 "#+begin_src"
                               (concat "#+begin_src " lang))))
                   (setq lines (append lines (list hdr txt "#+end_src" "")))))
                (_
                 (let ((body (egfx-browser--clip-insert-links
                              txt links (lambda (lt lu) (format "[[%s][%s]]" lu lt)))))
                   (setq lines (append lines (list body "")))))))))))))
    (concat (string-trim-right (mapconcat #'identity lines "\n")) "\n")))

(defun egfx-browser--clip-format-markdown (data &optional selection)
  "Format extracted article DATA plist (or SELECTION) as Markdown syntax."
  (let* ((title (let ((tl (string-trim (egfx-browser--clip-str (plist-get data :title)))))
                  (if (string-empty-p tl) "Untitled" tl)))
         (url (string-trim (egfx-browser--clip-str (plist-get data :url))))
         (byline (string-trim (egfx-browser--clip-str (plist-get data :byline))))
         (published (string-trim (egfx-browser--clip-str (plist-get data :published))))
         (pre-md (string-trim (egfx-browser--clip-str (plist-get data :markdown))))
         (blocks (let ((bs (plist-get data :blocks))) (and (listp bs) bs)))
         (sel (string-trim (egfx-browser--clip-str selection)))
         (ts (format-time-string "%Y-%m-%d %H:%M"))
         (lines (list (format "# %s" title) "")))
    (unless (string-empty-p url)
      (setq lines (append lines (list (format "- Source: <%s>" url)))))
    (unless (string-empty-p byline)
      (setq lines (append lines (list (format "- Author: %s" byline)))))
    (unless (string-empty-p published)
      (setq lines (append lines (list (format "- Published: %s" published)))))
    (setq lines (append lines (list (format "- Clipped: %s" ts) "")))
    (cond
     ((not (string-empty-p pre-md))
      (setq lines (append lines (list pre-md))))
     ((not (string-empty-p sel))
      (setq lines
            (append lines
                    (mapcar (lambda (ln) (concat "> " ln))
                            (split-string sel "\n")))))
     (t
      (dolist (blk blocks)
        (when (listp blk)
          (let* ((tag (egfx-browser--clip-str (plist-get blk :tag) "p"))
                 (raw (egfx-browser--clip-str (plist-get blk :text)))
                 (txt (if (string= tag "pre")
                          (egfx-browser--clip-trim-code raw)
                        (string-trim raw)))
                 (links (let ((ls (plist-get blk :links))) (and (listp ls) ls))))
            (cond
             ((string= tag "table")
              (setq lines (append lines (egfx-browser--clip-format-table-fallback blk 'markdown))))
             ((string= tag "hr")
              (setq lines (append lines (list "---" ""))))
             ((not (string-blank-p txt))
              (pcase tag
                ("h1" (setq lines (append lines (list (concat "## " txt) ""))))
                ("h2" (setq lines (append lines (list (concat "## " txt) ""))))
                ("h3" (setq lines (append lines (list (concat "### " txt) ""))))
                ("h4" (setq lines (append lines (list (concat "#### " txt) ""))))
                ("h5" (setq lines (append lines (list (concat "##### " txt) ""))))
                ("h6" (setq lines (append lines (list (concat "###### " txt) ""))))
                ("li" (setq lines (append lines (list (concat "- " txt)))))
                ("blockquote"
                 (setq lines (append lines
                                     (mapcar (lambda (ln) (concat "> " ln))
                                             (split-string txt "\n"))
                                     (list ""))))
                ("pre"
                 (let* ((lang (egfx-browser--clip-code-lang (plist-get blk :lang)))
                        (fence (egfx-browser--clip-markdown-fence txt)))
                   (setq lines (append lines (list (concat fence lang) txt fence "")))))
                (_
                 (let ((body (egfx-browser--clip-insert-links
                              txt links (lambda (lt lu) (format "[%s](%s)" lt lu)))))
                   (setq lines (append lines (list body "")))))))))))))
    (concat (string-trim-right (mapconcat #'identity lines "\n")) "\n")))

(defun egfx-browser--clip-capture (format full-page)
  "Extract selection or readable article and output in FORMAT.
FORMAT is `org' or `markdown'; FULL-PAGE ignores active selection."
  (egfx-browser--ensure-buffer)
  (let* ((buf (current-buffer))
         (label (if (eq format 'org) "Org" "Markdown"))
         (ext (if (eq format 'org) "org" "md"))
         (fallback-data (list :title (egfx-browser--clip-str
                                      (or egfx-browser--title egfx-browser--url)
                                      "Untitled")
                              :url (egfx-browser--clip-str egfx-browser--url "")
                              :byline ""
                              :published ""
                              :blocks nil))
         (opts (list (cons 'mode (if (eq format 'org) "clip-org" "clip-markdown"))
                     (cons 'fullPage (if full-page t :json-false))))
         (done nil)
         (timer nil)
         (finish
          (lambda (ok val &optional reason)
            (unless done
              (setq done t)
              (when (timerp timer)
                (cancel-timer timer)
                (setq timer nil))
              (when (buffer-live-p buf)
                (let* ((parsed (and ok (stringp val) (not (string-empty-p val))
                                    (ignore-errors
                                      (json-parse-string val
                                                         :object-type 'plist
                                                         :array-type 'list))))
                       (used-fallback (not (and (listp parsed) parsed)))
                       (fail-reason (or reason
                                        (and (not ok) (stringp val) (not (string-empty-p val)) val)))
                       (data (if used-fallback
                                 fallback-data
                               (list :title (let ((t1 (string-trim
                                                       (egfx-browser--clip-str (plist-get parsed :title)))))
                                              (if (string-empty-p t1)
                                                  (plist-get fallback-data :title)
                                                t1))
                                     :url (let ((u1 (string-trim
                                                     (egfx-browser--clip-str (plist-get parsed :url)))))
                                            (if (string-empty-p u1)
                                                (plist-get fallback-data :url)
                                              u1))
                                     :byline (egfx-browser--clip-str (plist-get parsed :byline))
                                     :published (egfx-browser--clip-str (plist-get parsed :published))
                                     :markdown (egfx-browser--clip-str (plist-get parsed :markdown))
                                     :org (egfx-browser--clip-str (plist-get parsed :org))
                                     :is-selection (eq (plist-get parsed :isSelection) t)
                                     :blocks (plist-get parsed :blocks)
                                     :selection (egfx-browser--clip-str (plist-get parsed :selection)))))
                       (sel (and (not full-page) (plist-get data :selection)))
                       (rendered (if (eq format 'org)
                                     (egfx-browser--clip-format-org data sel)
                                   (egfx-browser--clip-format-markdown data sel)))
                       (title (egfx-browser--clip-buffer-title (plist-get data :title)))
                       (sel-note (if (plist-get data :is-selection) " selection" "")))
                  (kill-new rendered)
                  (if (and (eq format 'org)
                           (stringp egfx-browser-clip-org-file)
                           (not (string-empty-p egfx-browser-clip-org-file)))
                      (let ((dest (expand-file-name egfx-browser-clip-org-file)))
                        (make-directory (file-name-directory dest) t)
                        (with-temp-buffer
                          (insert "\n" rendered)
                          (write-region (point-min) (point-max) dest t 'silent))
                        (egfx-browser--notify "Clipped Org%s note to %s (and kill ring)" sel-note dest))
                    (let ((cbuf (get-buffer-create (format "*Browser Clip: %s.%s*" title ext)))
                          (mode-warn nil))
                      (with-current-buffer cbuf
                        (let ((inhibit-read-only t))
                          (erase-buffer)
                          (insert rendered)
                          (goto-char (point-min)))
                        (setq mode-warn (egfx-browser--clip-activate-mode format)))
                      (with-current-buffer buf
                        (when egfx-browser--web-focused
                          (ignore-errors (egfx-browser-focus-emacs))))
                      (pop-to-buffer cbuf)
                      (egfx-browser--notify "Clipped %s%s (%d chars, copied to kill ring%s%s)"
                                            label
                                            sel-note
                                            (length rendered)
                                            (if (and used-fallback fail-reason)
                                                (format "; fallback: %s" fail-reason)
                                              "")
                                            (if mode-warn
                                                (format "; %s" mode-warn)
                                              ""))))))))))
    (unless noninteractive
      (egfx-browser--notify "Clipping %s..." label))
    (let ((req-id (egfx-browser--clip-engine-eval opts finish)))
      (when (and req-id (not done) (not noninteractive))
        (setq timer (run-at-time
                     12 nil
                     (lambda ()
                       (funcall finish nil nil "timed out reading page DOM")))))
      req-id)))

(defun egfx-browser-clip-org (&optional full-page)
  "Clip the current web selection (or extracted article) as Org syntax.
Copies the result to the kill ring and opens `*Browser Clip: <Title>.org*' (or
appends to `egfx-browser-clip-org-file' when set).  With prefix arg FULL-PAGE,
ignores active selection and clips the entire extracted article."
  (interactive "P")
  (egfx-browser--clip-capture 'org full-page))

(defun egfx-browser-clip-markdown (&optional full-page)
  "Clip the current web selection (or extracted article) as Markdown.
Copies the result to the kill ring and opens `*Browser Clip: <Title>.md*'.
With prefix arg FULL-PAGE, clips the entire extracted article."
  (interactive "P")
  (egfx-browser--clip-capture 'markdown full-page))

(defun egfx-browser--effective-hint-copy-format (&optional toggle)
  "Return `markdown' or `org' hint-copy format, inverted when TOGGLE."
  (let ((base (if (eq egfx-browser-hint-copy-format 'org) 'org 'markdown)))
    (if toggle
        (if (eq base 'org) 'markdown 'org)
      base)))

(defun egfx-browser-hint-copy-code ()
  "Show Link Hints on visible code blocks and copy the chosen block's text.
The text comes from the clip engine's extractor, so line-number gutters are
left out.  The engine is sent with the hint script only when the page
answers that it lacks it; Defuddle is not, so the clipper is not marked
ready."
  (interactive)
  (egfx-browser--hints-start
   'code (lambda () (ignore-errors (egfx-browser--clip-engine-source)))))

(defun egfx-browser-hint-copy-table (&optional alternate-format)
  "Show Link Hints on visible HTML tables and copy as Markdown or Org (`y T').
Uses `egfx-browser-hint-copy-format' (`markdown' by default); prefix argument
ALTERNATE-FORMAT (`C-u y T') switches to the other format."
  (interactive "P")
  (let ((mode (if (eq (egfx-browser--effective-hint-copy-format alternate-format) 'org)
                  'table-org
                'table)))
    (egfx-browser--hints-start
     mode (lambda () (ignore-errors (egfx-browser--clip-engine-source))))))

(defun egfx-browser-hint-copy-element (&optional alternate-format)
  "Show Link Hints on paragraphs, quotes, tables, and code blocks (`y p').
Serializes the chosen semantic block through the clip engine in
`egfx-browser-hint-copy-format' (or the alternate format with `C-u y p')."
  (interactive "P")
  (let ((mode (if (eq (egfx-browser--effective-hint-copy-format alternate-format) 'org)
                  'element-org
                'element)))
    (egfx-browser--hints-start
     mode (lambda () (ignore-errors (egfx-browser--clip-engine-source))))))

;; ---------------------------------------------------------------------------
;; 3b. Extensible Selection Actions Hook (`egfx-browser-with-selection' / `y a')
;; ---------------------------------------------------------------------------

(defun egfx-browser-with-selection (callback)
  "Call CALLBACK asynchronously with `(TEXT META-PLIST)' for web selection.
META-PLIST provides `:url', `:raw-url', `:title', and `:buffer'.  Notifies when
no text is selected on the page."
  (egfx-browser--ensure-buffer)
  (let* ((buf (current-buffer))
         (canon (if (fboundp 'egfx-browser--canonical-url)
                    (egfx-browser--canonical-url buf)
                  (or egfx-browser--url "")))
         (raw-u (or egfx-browser--url ""))
         (ttl (or egfx-browser--title "")))
    (egfx-browser-eval-js
     "(window.__egfxBridge&&window.__egfxBridge.selectedText?window.__egfxBridge.selectedText():(window.getSelection?window.getSelection().toString():''))"
     (lambda (ok val)
       (let ((txt (and ok (stringp val) (string-trim val))))
         (if (and txt (not (string-empty-p txt)))
             (funcall callback txt (list :url canon :raw-url raw-u :title ttl :buffer buf))
           (egfx-browser--notify "No selection in web page")))))))

(defun egfx-browser--selection-dictionary-lookup (text _meta)
  "Look up selected TEXT using Emacs's built-in `dictionary-search'."
  (let ((term (car (split-string (string-trim text) "[\r\n]+"))))
    (dictionary-search term)))

(defun egfx-browser--selection-org-capture (text meta)
  "Store Org link + selected TEXT quote and invoke `org-capture'."
  (let* ((url (or (plist-get meta :url) ""))
         (ttl (or (plist-get meta :title) url))
         (link (egfx-browser--format-org-link url ttl))
         (payload (format "%s\n#+begin_quote\n%s\n#+end_quote\n" link text)))
    (when (boundp 'org-stored-links)
      (push (list url ttl) org-stored-links))
    (kill-new payload)
    (require 'org-capture nil t)
    (if (fboundp 'org-capture)
        (org-capture)
      (egfx-browser--notify "Copied Org capture quote to kill ring"))))

(defun egfx-browser--selection-web-search (text _meta)
  "Search the web for selected TEXT in a new browser tab."
  (egfx-browser-open text))

(defun egfx-browser--selection-copy (text _meta)
  "Copy selected TEXT directly to the Emacs kill ring."
  (kill-new text)
  (egfx-browser--notify "Copied %d chars from web page" (length text)))

(defun egfx-browser-selection-act (&optional action-fn)
  "Run an action from `egfx-browser-selection-actions' on selection (`y a')."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((fn (or action-fn
                (let* ((choices (mapcar #'car egfx-browser-selection-actions))
                       (_ (unless choices
                            (user-error "No actions configured in egfx-browser-selection-actions")))
                       (picked (completing-read "Action on selection: " choices nil t)))
                  (cdr (assoc picked egfx-browser-selection-actions))))))
    (unless (functionp fn)
      (user-error "Invalid selection action: %S" fn))
    (egfx-browser-with-selection fn)))

;; ---------------------------------------------------------------------------
;; 4. Edit with Emacs (`egfx-browser-edit-field' & `egfx-browser-edit-mode')
;; ---------------------------------------------------------------------------

(defvar-local egfx-browser-edit--target-buffer nil
  "Source `egfx-browser-mode' buffer owning the edited DOM field.")

(defvar-local egfx-browser-edit--field-id nil
  "Unique token locating the DOM element in `window.__egfxEditTargets'.")

(defvar-local egfx-browser-edit--field-label nil
  "Human-readable label describing the edited web field.")

(defvar egfx-browser-edit-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'egfx-browser-edit-commit)
    (define-key map (kbd "C-c C-s") #'egfx-browser-edit-sync)
    (define-key map (kbd "C-c C-k") #'egfx-browser-edit-abort)
    map)
  "Keymap active in `egfx-browser-edit-mode' buffers.")

(define-minor-mode egfx-browser-edit-mode
  "Minor mode for editing a web page input field inside an Emacs buffer.
Press `C-c C-c' to write changes back and close, `C-c C-s' to push changes
live without closing, or `C-c C-k' to abort without modifying the web page."
  :lighter " WebEdit"
  :keymap egfx-browser-edit-mode-map
  (if egfx-browser-edit-mode
      (setq-local header-line-format
                  (format " Edit with Emacs (%s)  ·  C-c C-c commit  ·  C-c C-s sync  ·  C-c C-k cancel"
                          (string-replace "%" "%%"
                                          (or egfx-browser-edit--field-label "field"))))
    (kill-local-variable 'header-line-format)))

(defun egfx-browser--edit-resolve-mode (url)
  "Choose major mode function for editing a field on URL."
  (cond
   ((functionp egfx-browser-edit-default-mode)
    egfx-browser-edit-default-mode)
   ((listp egfx-browser-edit-default-mode)
    (or (cl-loop for (re . fn) in egfx-browser-edit-default-mode
                 when (and (stringp re) (functionp fn) (string-match-p re (or url "")))
                 return fn)
        #'text-mode))
   (t #'text-mode)))

(defconst egfx-browser--edit-js-helper
  "function inCodeEditor(el){
  try{return !!(el&&el.closest&&(el.closest('.CodeMirror')||el.closest('.cm-editor')));}
  catch(e){return false;}
}
function editorOf(el){
  try{
    if(!el||!el.closest)return null;
    var w=el.closest('.CodeMirror');
    if(w){
      var cm=w.CodeMirror;
      if(!(cm&&typeof cm.getValue==='function'&&typeof cm.setValue==='function'))
        return {kind:'cm5',error:'cm5-noapi'};
      if(typeof cm.getOption==='function'&&cm.getOption('readOnly'))
        return {kind:'cm5',readonly:true};
      return {kind:'cm5',node:w,
        get:function(){return cm.getValue();},
        set:function(t){cm.setValue(t);},
        focus:function(){
          cm.focus();
          var last=(typeof cm.lastLine==='function')?cm.lastLine():Math.max(0,(cm.lineCount?cm.lineCount():1)-1);
          var ch=(typeof cm.getLine==='function')?(cm.getLine(last)||'').length:0;
          if(typeof cm.setCursor==='function')cm.setCursor({line:last,ch:ch});
        }};
    }
    var e=el.closest('.cm-editor');
    if(!e)return null;
    var c=e.querySelector('.cm-content');
    if(c&&c.getAttribute('contenteditable')==='false')
      return {kind:'cm6',readonly:true};
    var v=c&&c.cmView&&c.cmView.view;
    if(!(v&&v.state&&v.state.doc&&typeof v.dispatch==='function'))
      return {kind:'cm6',error:'cm6-noview'};
    if(v.state.readOnly)
      return {kind:'cm6',readonly:true};
    return {kind:'cm6',node:c,
      get:function(){return v.state.doc.toString();},
      set:function(t){v.dispatch({changes:{from:0,to:v.state.doc.length,insert:t}});},
      focus:function(){v.focus();v.dispatch({selection:{anchor:v.state.doc.length}});}};
  }catch(e){return {kind:'error',error:'editor-error'};}
}"
  "Shared JS helper for Edit with Emacs read/write of CodeMirror 5 and 6 editors.
Returns {kind,node,get,set,focus} for a writable editor, {kind,readonly:true}
for a read-only editor, {kind,error} when an editor API is unreachable or
throws, and null for ordinary form/contenteditable elements.")

(defconst egfx-browser--edit-failure-messages
  '(("cm6-noview" . "Code editor's text cannot be reached (no CodeMirror 6 view)")
    ("cm5-noapi" . "Code editor's text cannot be reached (no CodeMirror 5 API)")
    ("readonly" . "Code editor is read-only; text not written")
    ("editor-error" . "Code editor raised an error; text was not read or written"))
  "User-facing messages keyed by Edit with Emacs failure `:reason'.")

(defun egfx-browser--edit-failure-message (res fallback)
  "Return the message for Edit with Emacs failure plist RES, or FALLBACK."
  (or (and (listp res)
           (cdr (assoc (plist-get res :reason) egfx-browser--edit-failure-messages)))
      fallback))

(defun egfx-browser--edit-pick-script ()
  "Build the JS that selects the editable field or CodeMirror editor and reads it."
  (concat
   "(function(){\n" egfx-browser--edit-js-helper "\n"
   "function isEditable(el){
  if(!el||el.nodeType!==1||el.disabled||el.readOnly)return false;
  if(inCodeEditor(el)){var ce=editorOf(el);return !!(ce&&!ce.readonly);}
  if(el.tagName==='TEXTAREA'||el.isContentEditable)return true;
  if(el.tagName==='INPUT'){
    var ty=(el.type||'text').toLowerCase();
    return ty!=='hidden'&&ty!=='button'&&ty!=='submit'&&ty!=='reset'
      &&ty!=='checkbox'&&ty!=='radio'&&ty!=='range'&&ty!=='file'
      &&ty!=='image'&&ty!=='color';
  }
  return false;
}
function deepActive(){
  var a=document.activeElement;
  while(a&&a.shadowRoot&&a.shadowRoot.activeElement)a=a.shadowRoot.activeElement;
  return a;
}
var act=deepActive();
var pick=isEditable(act)?act
  :(isEditable(document.activeElement)?document.activeElement
    :(isEditable(window.__egfxLastEditable)&&window.__egfxLastEditable.isConnected
      ?window.__egfxLastEditable:null));
if(!pick){
  var raw=document.querySelectorAll('textarea,[contenteditable=\"true\"],[contenteditable=\"\"],input:not([type=\"hidden\"]),.CodeMirror,.cm-editor');
  var bestScore=-1e9,firstCodeErr=null;
  for(var i=0;i<raw.length;i++){
    var el=raw[i];
    if(!isEditable(el))continue;
    var ce=editorOf(el);
    var cs=window.getComputedStyle(el);
    if(!cs||cs.display==='none'||cs.visibility==='hidden')continue;
    var r=el.getBoundingClientRect();
    if(r.width<16||r.height<12)continue;
    if(ce&&(ce.error||ce.readonly)){if(ce.error&&!firstCodeErr)firstCodeErr=ce.error;continue;}
    var sc=(el.tagName==='TEXTAREA'||el.isContentEditable||ce?1000:200)+Math.min(500,r.width*r.height/500);
    if(sc>bestScore){bestScore=sc;pick=el;}
  }
}
if(!pick)return JSON.stringify(firstCodeErr?{found:false,reason:firstCodeErr}:{found:false});
var ed=editorOf(pick);
if(ed&&ed.error)return JSON.stringify({found:false,reason:ed.error});
if(ed&&ed.readonly)return JSON.stringify({found:false,reason:'readonly'});
window.__egfxEditTargets=window.__egfxEditTargets||{};
var id='edit_'+Date.now()+'_'+Math.floor(Math.random()*1e6);
var val,lbl;
if(ed){
  pick=ed.node;
  try{val=ed.get();}catch(e){return JSON.stringify({found:false,reason:'editor-error'});}
  lbl=(pick.getAttribute('aria-label')||'code editor').trim().slice(0,40);
}else{
  val=pick.isContentEditable?(pick.innerText||''):(pick.value||'');
  lbl=(pick.getAttribute('aria-label')||pick.placeholder||pick.name||pick.id||pick.tagName.toLowerCase()).trim().slice(0,40);
}
window.__egfxEditTargets[id]=pick;
return JSON.stringify({found:true,editId:id,value:val,label:lbl,tag:pick.tagName.toLowerCase(),contentEditable:!!pick.isContentEditable,editor:ed?ed.kind:null,url:location.href});
})();"))

(defun egfx-browser--edit-push-script (field-id text focus-p cleanup-p)
  "Build framework-compatible JS to write TEXT into tracked FIELD-ID."
  (concat
   "(function(id,val,doFocus,doClean){\n" egfx-browser--edit-js-helper "\n"
   "var map=window.__egfxEditTargets||{};
var el=map[id];
if(!el||!el.isConnected)return JSON.stringify({ok:false,reason:'missing'});
var ed=editorOf(el);
if(ed&&ed.readonly)return JSON.stringify({ok:false,reason:'readonly'});
if(ed&&ed.error)return JSON.stringify({ok:false,reason:ed.error});
if(!ed&&inCodeEditor(el))return JSON.stringify({ok:false,reason:'editor-error'});
if(ed){
  try{ed.set(val);}catch(e){return JSON.stringify({ok:false,reason:'editor-error'});}
  if(doFocus){
    try{el.scrollIntoView({block:'center',inline:'nearest'});}catch(e){}
    try{ed.focus();}catch(e){}
  }
}else{
  if(el.isContentEditable){
    el.innerText=val;
    el.dispatchEvent(new Event('input',{bubbles:true}));
  }else{
    var proto=(el.tagName==='TEXTAREA')
      ?window.HTMLTextAreaElement.prototype
      :window.HTMLInputElement.prototype;
    var desc=proto&&Object.getOwnPropertyDescriptor(proto,'value');
    if(desc&&desc.set)desc.set.call(el,val);
    else el.value=val;
    el.dispatchEvent(new Event('input',{bubbles:true}));
    el.dispatchEvent(new Event('change',{bubbles:true}));
  }
  if(doFocus){
    try{el.scrollIntoView({block:'center',inline:'nearest'});}catch(e){}
    try{el.focus();}catch(e){}
    try{if(typeof el.setSelectionRange==='function'&&el.value)el.setSelectionRange(el.value.length,el.value.length);}catch(e){}
  }
}
if(doClean)delete map[id];
return JSON.stringify({ok:true,len:val.length});
})("
   (json-encode field-id) ","
   (json-encode text) ","
   (if focus-p "true" "false") ","
   (if cleanup-p "true" "false")
   ");"))

(defun egfx-browser--edit-open-buffer (target-buf data)
  "Open an Emacs editing buffer for DOM field DATA from TARGET-BUF."
  (let* ((fid (plist-get data :editId))
         (val (or (plist-get data :value) ""))
         (label (or (plist-get data :label) "field"))
         (url (or (plist-get data :url) ""))
         (mode-fn (egfx-browser--edit-resolve-mode url))
         (ebuf (generate-new-buffer (format "*Browser Edit: %s*" label))))
    (with-current-buffer ebuf
      (insert val)
      (goto-char (point-max))
      (when (functionp mode-fn)
        (funcall mode-fn))
      (setq egfx-browser-edit--target-buffer target-buf
            egfx-browser-edit--field-id fid
            egfx-browser-edit--field-label label)
      (egfx-browser-edit-mode 1)
      (setq-local minor-mode-overriding-map-alist
                  (cons (cons 'egfx-browser-edit-mode egfx-browser-edit-mode-map)
                        (assq-delete-all 'egfx-browser-edit-mode
                                         minor-mode-overriding-map-alist))))
    (egfx-browser--display-workspace-buffer ebuf 'edit t)
    (message "Editing web field \"%s\" (C-c C-c commit, C-c C-s sync, C-c C-k cancel)"
             label)
    ebuf))

(defun egfx-browser-edit-field ()
  "Pull the active (or primary) web page text field into an Emacs buffer.
Supports `<textarea>', `<input>', `[contenteditable]', and CodeMirror 5/6
code editors (full document via editor API).  Press `C-c C-c' to commit back,
`C-c C-s' to sync live, or `C-c C-k' to cancel."
  (interactive)
  (egfx-browser--ensure-buffer)
  (egfx-browser-focus-emacs)
  (let ((buf (current-buffer)))
    (egfx-browser-eval-js
     (egfx-browser--edit-pick-script)
     (lambda (ok val)
       (when (buffer-live-p buf)
         (let ((res (and ok (stringp val) (not (string-empty-p val))
                         (ignore-errors (json-parse-string val :object-type 'plist)))))
           (if (and (listp res) (eq (plist-get res :found) t))
               (egfx-browser--edit-open-buffer buf res)
             (egfx-browser--notify
              "%s" (egfx-browser--edit-failure-message
                    res "No editable textarea or input field found on page")))))))))

(defun egfx-browser-edit-sync ()
  "Push current Emacs edit buffer text to the web field without closing."
  (interactive)
  (unless egfx-browser-edit-mode
    (user-error "Not in an egfx-browser-edit-mode buffer"))
  (let ((target egfx-browser-edit--target-buffer)
        (fid egfx-browser-edit--field-id)
        (text (buffer-substring-no-properties (point-min) (point-max))))
    (unless (and (bufferp target) (buffer-live-p target))
      (user-error "Target browser buffer is no longer open"))
    (with-current-buffer target
      (egfx-browser-eval-js
       (egfx-browser--edit-push-script fid text nil nil)
       (lambda (ok val)
         (let ((res (and ok (stringp val)
                         (ignore-errors (json-parse-string val :object-type 'plist)))))
           (if (and (listp res) (eq (plist-get res :ok) t))
               (egfx-browser--notify "Synced %d chars to web page" (length text))
             (egfx-browser--notify
              "%s" (egfx-browser--edit-failure-message
                    res "Failed to sync text back to web field")))))))))

(defun egfx-browser-edit-commit ()
  "Write edited text back to the web page, close edit buffer, and return."
  (interactive)
  (unless egfx-browser-edit-mode
    (user-error "Not in an egfx-browser-edit-mode buffer"))
  (let ((ebuf (current-buffer))
        (target egfx-browser-edit--target-buffer)
        (fid egfx-browser-edit--field-id)
        (text (buffer-substring-no-properties (point-min) (point-max)))
        (focus-web egfx-browser-edit-focus-web-on-commit))
    (unless (and (bufferp target) (buffer-live-p target))
      (user-error "Target browser buffer is no longer open"))
    (let ((win (selected-window)))
      (when (and (window-live-p win) (not (one-window-p t)))
        (delete-window win)))
    (when (buffer-live-p ebuf)
      (kill-buffer ebuf))
    (pop-to-buffer target)
    (with-current-buffer target
      ;; Hand OS focus to WebView BEFORE invoking DOM el.focus() so anti-hijack
      ;; focus guards never bounce focus back to Emacs.
      (when focus-web
        (egfx-browser--enter-input-focus))
      (egfx-browser-eval-js
       (egfx-browser--edit-push-script fid text focus-web t)
       (lambda (ok val)
         (let ((res (and ok (stringp val)
                         (ignore-errors (json-parse-string val :object-type 'plist)))))
           (if (and (listp res) (eq (plist-get res :ok) t))
               (egfx-browser--notify "Updated web field (%d chars)" (length text))
             (kill-new text)
             (egfx-browser--notify
              "%s; text copied to kill ring"
              (egfx-browser--edit-failure-message
               res "Web field no longer exists in page")))))))))

(defun egfx-browser-edit-abort ()
  "Cancel editing without modifying the web page field and close buffer."
  (interactive)
  (unless egfx-browser-edit-mode
    (user-error "Not in an egfx-browser-edit-mode buffer"))
  (let ((ebuf (current-buffer))
        (target egfx-browser-edit--target-buffer)
        (fid egfx-browser-edit--field-id))
    (when (and (bufferp target) (buffer-live-p target) (stringp fid))
      (with-current-buffer target
        (when egfx-browser--canvas
          (egfx-browser-eval-js
           (format "window.__egfxEditTargets&&delete window.__egfxEditTargets[%s];"
                   (json-encode fid))))))
    (let ((win (selected-window)))
      (when (and (window-live-p win) (not (one-window-p t)))
        (delete-window win)))
    (when (buffer-live-p ebuf)
      (kill-buffer ebuf))
    (when (and (bufferp target) (buffer-live-p target))
      (pop-to-buffer target))
    (message "Canceled Edit with Emacs")))

(provide 'egfx-browser-integrations)
;;; egfx-browser-integrations.el ends here
