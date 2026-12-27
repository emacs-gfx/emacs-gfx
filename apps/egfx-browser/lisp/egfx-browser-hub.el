;;; egfx-browser-hub.el --- Unified centered floating Hub (Tabs/Bookmarks/History/Downloads) -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Implements the unified centered floating `child-frame' Browser Hub
;; (`egfx-browser-hub') consolidating Tabs (`v'), Bookmarks (`B'), History
;; (`H'), and Downloads (`D') into one visually and ergonomically consistent
;; surface that never splits or resizes the underlying native WebView.
;;
;; Features:
;;   - Top clickable section bar (`Tabs' / `Bookmarks' / `History' / `Downloads')
;;     with `TAB' / `S-TAB' cross-section switching that preserves live search
;;   - Orderless CJK/Latin fuzzy search with native OS IME support
;;   - Consistent per-row favicons, status icons, keyboard navigation, quick
;;     actions (open, background/Dired, copy URL, delete/close/cancel), and
;;     one-key promotion (`E' / `M-e') to the full Emacs manager buffer

;;; Code:

(require 'cl-lib)
(require 'dired)
(require 'subr-x)
(require 'egfx)
(require 'egfx-browser-store)
(require 'egfx-browser-popup)
(require 'egfx-browser-favicon)
(require 'egfx-browser-downloads)
(require 'egfx-browser-library)
(require 'egfx-browser-tabs)

(declare-function egfx-browser--chrome-palette "egfx-browser-app" ())
(declare-function egfx-browser--short-host "egfx-browser-app" (url))
(declare-function egfx-browser--close-buffer "egfx-browser-app" (buf))
(declare-function egfx-browser--toggle-pin-buffer "egfx-browser-app" (buf))
(declare-function egfx-browser--switch-browser-window-to "egfx-browser-app" (buf))
(declare-function egfx-browser--active-browser-buffer "egfx-browser-app" ())
(declare-function egfx-browser--target-browser-window "egfx-browser-app" ())
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--notify "egfx-browser-app" (fmt &rest args))
(declare-function egfx-browser-open "egfx-browser-app" (&optional url-or-query other-window))
(declare-function egfx-browser-open-background "egfx-browser-app" (url-or-query))
(declare-function egfx-browser-toggle-mute "egfx-browser-app" ())
(declare-function egfx-browser--client-memory-search-fast "egfx-browser-client"
                  (query &optional limit))

(defconst egfx-browser--hub-sections '(tabs bookmarks history downloads)
  "Ordered sections displayed in the unified floating Browser Hub.")

(defconst egfx-browser--hub-section-meta
  '((tabs      :label "Tabs"      :key "v" :placeholder "tabs (title, host, URL)"
               :empty "No open tabs (press t to open a page)")
    (bookmarks :label "Bookmarks" :key "B" :placeholder "bookmarks (title, folder, tag)"
               :empty "No bookmarks yet (press b on any page to bookmark)")
    (history   :label "History"   :key "H" :placeholder "history & page memory (title, text, URL)"
               :empty "No browsing history yet")
    (downloads :label "Downloads" :key "D" :placeholder "downloads (file, state, URL)"
               :empty "No downloads yet"))
  "Display metadata for each section of `egfx-browser-hub'.")

(defconst egfx-browser--popover-buffer-name " *Browser Hub*"
  "Hidden buffer rendered inside the floating Browser Hub child frame.")

(defvar egfx-browser--popover-frame nil
  "Active floating `child-frame' displaying the Browser Hub, or nil.")

(defvar egfx-browser--hub-section 'tabs
  "Currently active section symbol inside the Browser Hub.")

(defvar egfx-browser--popover-index 0
  "0-based highlighted item index inside the active Browser Hub section.")

(defvar egfx-browser--popover-source-window nil
  "Browser window targeted when opening or switching items from the Hub.")

(defvar egfx-browser--popover-exit-fn nil
  "Transient-map exit function for the currently open Browser Hub.")

(defvar egfx-browser--popover-frame-state nil
  "Cached `(CARD-W SLOT-ROWS BG SEP)' layout key for `egfx-browser--popover-frame'.
Used to skip frame resize/reposition during selection moves and live fuzzy
filtering so the card never flickers.")

(defvar egfx-browser--popover-query ""
  "Active fuzzy search query inside the floating Browser Hub.")

(defvar egfx-browser--popover-search-active nil
  "Non-nil while the floating Browser Hub is driven by live minibuffer search.")

(defvar egfx-browser--popover-win-start 0
  "Top visible row offset in the floating Browser Hub when scrolled.")

(defvar egfx-browser--hub-items-cache nil
  "Cached `(SECTION . RAW-ITEMS)' snapshot so live typing never hits SQLite.")

;; ---------------------------------------------------------------------------
;; Fuzzy Matching Engine (Orderless CJK / Latin Subsequence + Boundary Score)
;; ---------------------------------------------------------------------------

(defun egfx-browser--popover-token-score (token text)
  "Return positive fuzzy match score for lowercase TOKEN in lowercase TEXT, or nil."
  (let ((tlen (length token)))
    (cond
     ((= tlen 0) 0)
     ((string-prefix-p token text) (+ 60 (* 2 tlen)))
     ((let ((pos (string-search token text)))
        (when pos
          (let ((boundary (or (= pos 0)
                              (memq (aref text (1- pos)) '(?\s ?/ ?- ?_ ?. ?:)))))
            (+ (if boundary 45 30) (max 0 (- 15 (min 15 pos))))))))
     (t
      ;; Ordered character subsequence match (e.g., "emch" -> "emacs china")
      (let ((ti 0) (si 0) (slen (length text))
            (first-pos nil) (last-pos 0) (consec 0) (prev -2))
        (while (and (< ti tlen) (< si slen))
          (when (= (aref token ti) (aref text si))
            (unless first-pos (setq first-pos si))
            (when (= si (1+ prev)) (setq consec (1+ consec)))
            (setq prev si last-pos si ti (1+ ti)))
          (setq si (1+ si)))
        (when (= ti tlen)
          (let ((spread (max 0 (- (- last-pos first-pos) tlen))))
            (max 1 (+ 12 (* 3 consec) (- (min 10 spread)))))))))))

(defun egfx-browser--popover-fuzzy-score (query text)
  "Return aggregate orderless fuzzy score for QUERY against TEXT, or nil."
  (let* ((q (downcase (string-trim (or query ""))))
         (hay (downcase (or text ""))))
    (if (string-empty-p q)
        1
      (let ((tokens (split-string q "[ \t]+" t))
            (total 0)
            (ok t))
        (while (and ok tokens)
          (let ((sc (egfx-browser--popover-token-score (pop tokens) hay)))
            (if sc
                (setq total (+ total sc))
              (setq ok nil))))
        (when ok total)))))

(defun egfx-browser--hub-score-pair (query primary extra)
  "Score QUERY favoring PRIMARY match over PRIMARY + EXTRA combined text."
  (let* ((sc-pri (egfx-browser--popover-fuzzy-score query primary))
         (sc-all (egfx-browser--popover-fuzzy-score query (concat primary " " extra))))
    (cond
     ((and sc-pri sc-all) (max (+ sc-pri 20) sc-all))
     (sc-pri (+ sc-pri 20))
     (t sc-all))))

(defun egfx-browser--popover-filter-tabs (tabs query)
  "Filter and rank TABS by fuzzy QUERY over title, host, and URL."
  (let ((q (string-trim (or query ""))))
    (if (string-empty-p q)
        tabs
      (let ((scored nil))
        (dolist (tb tabs)
          (let* ((st (egfx-browser--tabs-buffer-snapshot tb))
                 (title (egfx-browser--tab-display-title st))
                 (url (or (plist-get st :url) ""))
                 (host (egfx-browser--short-host url))
                 (tags (concat (if (plist-get st :need-human) "blocked human attention " "")
                               (if (not (equal (or (plist-get st :host-mode) "embedded") "embedded"))
                                   (concat "detached " (plist-get st :host-mode) " ")
                                 "")
                               (or (plist-get st :act-msg) "")))
                 (sc (egfx-browser--hub-score-pair q title (concat tags " " host " " url))))
            (when sc
              (push (cons sc tb) scored))))
        (mapcar #'cdr (sort (nreverse scored)
                            (lambda (a b) (> (car a) (car b)))))))))

(defun egfx-browser--hub-filter-items (section items query)
  "Filter and rank raw ITEMS for SECTION using fuzzy QUERY."
  (let ((q (string-trim (or query ""))))
    (cond
     ((eq section 'tabs)
      (egfx-browser--popover-filter-tabs items q))
     ((string-empty-p q)
      items)
     (t
      (let ((scored nil))
        (dolist (it items)
          (let ((sc
                 (pcase section
                   ('bookmarks
                    (let* ((url (or (plist-get it :url) ""))
                           (ttl (or (plist-get it :title) ""))
                           (fld (or (plist-get it :folder) ""))
                           (tgs (or (plist-get it :tags) ""))
                           (host (egfx-browser--short-host url)))
                      (egfx-browser--hub-score-pair
                       q (if (string-empty-p ttl) url ttl)
                       (concat fld " " tgs " " host " " url))))
                   ('history
                    (let* ((url (or (plist-get it :url) ""))
                           (ttl (or (plist-get it :title) ""))
                           (host (egfx-browser--short-host url)))
                      (egfx-browser--hub-score-pair
                       q (if (string-empty-p ttl) url ttl)
                       (concat host " " url))))
                   ('downloads
                    (let* ((fname (or (plist-get it :filename) ""))
                           (path (or (plist-get it :path) ""))
                           (url (or (plist-get it :url) ""))
                           (state (symbol-name (or (plist-get it :state) 'started))))
                      (egfx-browser--hub-score-pair
                       q (if (string-empty-p fname) path fname)
                       (concat state " " path " " url)))))))
            (when sc
              (push (cons sc it) scored))))
        (when (and (eq section 'history)
                   (>= (string-bytes q) 3)
                   (fboundp 'egfx-browser--client-memory-search-fast))
          (let ((seen (make-hash-table :test #'equal)))
            (dolist (pair scored)
              (when-let* ((u (plist-get (cdr pair) :url)))
                (puthash u t seen)))
            (dolist (h (ignore-errors (egfx-browser--client-memory-search-fast q 15)))
              (let ((u (or (alist-get 'url h) "")))
                (when (and (not (string-empty-p u))
                           (not (gethash u seen)))
                  (puthash u t seen)
                  (let* ((ttl (or (alist-get 'title h) u))
                         (snip (truncate-string-to-width
                                (replace-regexp-in-string
                                 "[ \t\r\n]+" " "
                                 (string-trim (or (alist-get 'snippet h) "")))
                                56 nil nil "…")))
                    (push (cons 250
                                (list :url u
                                      :title (if (string-empty-p snip)
                                                 (format "[Memory] %s" ttl)
                                               (format "[Memory] %s · %s" ttl snip))
                                      :visit-count 1
                                      :last-visited (or (alist-get 'captured_at h)
                                                        (float-time))))
                          scored)))))))
        (mapcar #'cdr (sort (nreverse scored)
                            (lambda (a b) (> (car a) (car b))))))))))

;; ---------------------------------------------------------------------------
;; Section Data Loading & Cache Invalidation
;; ---------------------------------------------------------------------------

(defun egfx-browser--hub-invalidate-cache (&optional section)
  "Drop cached Hub items when SECTION matches (or unconditionally when nil)."
  (when (or (null section)
            (eq (car-safe egfx-browser--hub-items-cache) section))
    (setq egfx-browser--hub-items-cache nil)))

(defun egfx-browser--hub-raw-items (section)
  "Return raw item list for SECTION, caching SQLite queries across keystrokes."
  (if (eq section 'tabs)
      (egfx-browser--ordered-tabs)
    (if (eq (car-safe egfx-browser--hub-items-cache) section)
        (cdr egfx-browser--hub-items-cache)
      (let ((items
             (pcase section
               ('bookmarks (egfx-browser--store-bookmark-list))
               ('history   (egfx-browser--store-history-list nil 300))
               ('downloads (egfx-browser-download-list))
               (_ nil))))
        (setq egfx-browser--hub-items-cache (cons section items))
        items))))

(defun egfx-browser--hub-visible-items (&optional section)
  "Return filtered items for SECTION (defaults to `egfx-browser--hub-section')."
  (let ((sec (or section egfx-browser--hub-section)))
    (egfx-browser--hub-filter-items sec
                                    (egfx-browser--hub-raw-items sec)
                                    egfx-browser--popover-query)))

(defun egfx-browser--popover-live-p ()
  "Return non-nil when the floating Browser Hub (EGAF or fallback) is visible."
  (or (bound-and-true-p egfx-browser--omni-open-p)
      (and (framep egfx-browser--popover-frame)
           (frame-live-p egfx-browser--popover-frame)
           (frame-visible-p egfx-browser--popover-frame))))

(defun egfx-browser--hub-notify-changed (section)
  "Refresh the open floating Hub in place if it is currently showing SECTION."
  (egfx-browser--hub-invalidate-cache section)
  (when (and (bound-and-true-p egfx-browser--omni-open-p)
             (fboundp 'egfx-browser--shell-bump))
    (egfx-browser--shell-bump))
  (when (and (framep egfx-browser--popover-frame)
             (frame-live-p egfx-browser--popover-frame)
             (frame-visible-p egfx-browser--popover-frame)
             (eq egfx-browser--hub-section section))
    (egfx-browser--popover-render t)))

;; ---------------------------------------------------------------------------
;; Lifecycle, Section Switching & Action Dispatch
;; ---------------------------------------------------------------------------

(defun egfx-browser--popover-close ()
  "Hide the floating Browser Hub (EGAF or fallback) and clear `egfx' occlusion."
  (when (and (bound-and-true-p egfx-browser--omni-open-p)
             (fboundp 'egfx-browser--omni-close))
    (egfx-browser--omni-close))
  (let ((exit-fn egfx-browser--popover-exit-fn)
        (frame egfx-browser--popover-frame)
        (sw egfx-browser--popover-source-window))
    (setq egfx-browser--popover-exit-fn nil
          egfx-browser--popover-source-window nil
          egfx-browser--popover-frame-state nil
          egfx-browser--popover-query ""
          egfx-browser--popover-search-active nil
          egfx-browser--hub-items-cache nil)
    (when (functionp exit-fn)
      (funcall exit-fn))
    (egfx-browser--popup-hide-frame frame sw)))

(defun egfx-browser--popover-center-frame ()
  "Center `egfx-browser--popover-frame' over its source browser window."
  (egfx-browser--popup-center-frame
   egfx-browser--popover-frame egfx-browser--popover-source-window 12))

(defun egfx-browser--hub-switch-section (section)
  "Switch the active Browser Hub view to SECTION while preserving search."
  (when (memq section egfx-browser--hub-sections)
    (unless (eq section egfx-browser--hub-section)
      (setq egfx-browser--hub-section section
            egfx-browser--popover-index 0
            egfx-browser--popover-win-start 0
            egfx-browser--hub-items-cache nil)
      (when (eq section 'tabs)
        (let ((cur (egfx-browser--active-browser-buffer)))
          (when cur
            (setq egfx-browser--popover-index
                  (or (cl-position cur (egfx-browser--hub-visible-items 'tabs)) 0)))))
      (egfx-browser--popover-render t))))

(defun egfx-browser--hub-cycle-section (delta)
  "Cycle the active Browser Hub section by DELTA (+1 or -1)."
  (let* ((pos (or (cl-position egfx-browser--hub-section egfx-browser--hub-sections) 0))
         (n (length egfx-browser--hub-sections))
         (next (nth (mod (+ pos delta) n) egfx-browser--hub-sections)))
    (egfx-browser--hub-switch-section next)))

(defun egfx-browser--hub-dispatch (action)
  "Execute Hub ACTION either by exiting live search or closing single-key Hub."
  (if egfx-browser--popover-search-active
      (throw 'egfx-browser--popover-action action)
    (let ((sw egfx-browser--popover-source-window))
      (egfx-browser--popover-close)
      (egfx-browser--hub-perform-action action sw))))

(defun egfx-browser--hub-perform-action (action sw)
  "Execute completed Hub ACTION targeting source window SW."
  (pcase action
    (`(switch-tab . ,buf)
     (when (buffer-live-p buf)
       (when (window-live-p sw) (select-window sw))
       (egfx-browser--switch-browser-window-to buf)))
    (`(open-url . ,url)
     (when (and (stringp url) (not (string-empty-p url)))
       (when (window-live-p sw) (select-window sw))
       (egfx-browser-open url)))
    (`(open-bg . ,url)
     (when (and (stringp url) (not (string-empty-p url)))
       (when (window-live-p sw) (select-window sw))
       (egfx-browser-open-background url)))
    (`(new-tab)
     (when (window-live-p sw) (select-window sw))
     (call-interactively #'egfx-browser-open))
    (`(edit-bookmark . ,bm)
     (let ((url (plist-get bm :url)))
       (when (and (stringp url) (not (string-empty-p url)))
         (when (window-live-p sw) (select-window sw))
         (egfx-browser-bookmark-add
          url
          (read-string "Title: " (or (plist-get bm :title) ""))
          (read-string "Folder: " (or (plist-get bm :folder) ""))
          (read-string "Tags (comma-separated): " (or (plist-get bm :tags) ""))
          (read-string "Notes: " (or (plist-get bm :notes) ""))))))
    (`(add-bookmark)
     (when (window-live-p sw) (select-window sw))
     (call-interactively #'egfx-browser-bookmark-add))
    (`(open-file . ,target)
     (let ((rec (if (listp target)
                    target
                  (list :path target :state 'completed))))
       (when (window-live-p sw) (select-window sw))
       (egfx-browser--download-open-record rec)))
    (`(open-emacs . ,target)
     (let ((rec (if (listp target)
                    target
                  (list :path target :state 'completed))))
       (when (window-live-p sw) (select-window sw))
       (egfx-browser--download-open-record rec 'emacs)))
    (`(reveal-file . ,target)
     (let ((rec (if (listp target)
                    target
                  (list :path target :state 'completed))))
       (when (window-live-p sw) (select-window sw))
       (egfx-browser--download-reveal-record rec)))
    (`(open-dired . ,path)
     (let ((dir (and (stringp path) (file-name-directory path))))
       (unless (and dir (file-directory-p dir))
         (user-error "Directory does not exist: %s" (or dir path "")))
       (when (window-live-p sw) (select-window sw))
       (dired dir)
       (when (file-exists-p path)
         (dired-goto-file path))))
    (`(expand . ,sec)
     (when (window-live-p sw) (select-window sw))
     (pcase sec
       ('tabs      (egfx-browser-sidebar-toggle t))
       ('bookmarks (egfx-browser-bookmarks t))
       ('history   (egfx-browser-history t))
       ('downloads (egfx-browser-downloads t))))))

(defun egfx-browser--hub-primary-action (section item)
  "Return primary ACTION pair for ITEM in SECTION, or nil."
  (when item
    (pcase section
      ('tabs      (cons 'switch-tab item))
      ('bookmarks (cons 'open-url (plist-get item :url)))
      ('history   (cons 'open-url (plist-get item :url)))
      ('downloads (cons 'open-file item)))))

(defun egfx-browser--hub-secondary-action (section item)
  "Return secondary (`o' / `M-o') ACTION pair for ITEM in SECTION, or nil."
  (when item
    (pcase section
      ('tabs      (cons 'switch-tab item))
      ('bookmarks (cons 'open-bg (plist-get item :url)))
      ('history   (cons 'open-bg (plist-get item :url)))
      ('downloads (cons 'reveal-file item)))))

(defun egfx-browser--hub-item-url (section item)
  "Extract URL string from ITEM in SECTION, or nil."
  (when item
    (if (eq section 'tabs)
        (and (buffer-live-p item) (buffer-local-value 'egfx-browser--url item))
      (plist-get item :url))))

(defun egfx-browser--hub-copy-item (section item)
  "Copy URL of ITEM in SECTION to the kill ring."
  (let ((url (egfx-browser--hub-item-url section item)))
    (when (and (stringp url) (not (string-empty-p url)))
      (kill-new url)
      (egfx-browser--notify "Copied URL: %s" url))))

(defun egfx-browser--hub-delete-item (section item)
  "Close, delete, or cancel ITEM in SECTION in place and refresh the Hub."
  (when item
    (pcase section
      ('tabs
       (cond
        ((not (buffer-live-p item)) nil)
        ((buffer-local-value 'egfx-browser--pinned item)
         (egfx-browser--notify "Tab is pinned (unpin first)"))
        (t
         (egfx-browser--close-buffer item)
         (egfx-browser--popover-render t))))
      ('bookmarks
       (let ((url (plist-get item :url)))
         (when (and (stringp url) (not (string-empty-p url)))
           (egfx-browser--store-bookmark-delete url)
           (egfx-browser--hub-invalidate-cache 'bookmarks)
           (when (fboundp 'egfx-browser--refresh-all-chrome)
             (egfx-browser--refresh-all-chrome))
           (egfx-browser--bookmarks-refresh-buffer)
           (egfx-browser--popover-render t))))
      ('history
       (let ((url (plist-get item :url)))
         (when (and (stringp url) (not (string-empty-p url)))
           (egfx-browser--store-history-delete url)
           (egfx-browser--hub-invalidate-cache 'history)
           (egfx-browser--history-refresh-buffer)
           (egfx-browser--popover-render t))))
      ('downloads
       (let ((id (plist-get item :id))
             (st (plist-get item :state)))
         (if (memq st '(started progress))
             (progn
               (ignore-errors (egfx-browser-download-cancel id))
               (egfx-browser--hub-invalidate-cache 'downloads)
               (egfx-browser--popover-render t))
           (egfx-browser--notify "Download already %s (press C to clear finished)" st)))))))

;; ---------------------------------------------------------------------------
;; Row & Chrome Rendering
;; ---------------------------------------------------------------------------

(defun egfx-browser--hub-format-time (ts)
  "Format epoch timestamp TS compactly (HH:MM today, else Mon DD)."
  (let* ((secs (or ts 0.0))
         (today (format-time-string "%Y-%m-%d"))
         (day (format-time-string "%Y-%m-%d" (seconds-to-time secs))))
    (if (string= day today)
        (format-time-string "%H:%M" (seconds-to-time secs))
      (format-time-string "%b %d" (seconds-to-time secs)))))

(defun egfx-browser--hub-url-icon (url pal rbg)
  "Build `(COLS . STRING)' 16x16 favicon prefix for URL on background RBG."
  (if (and egfx-browser-show-favicons (display-graphic-p))
      (let* ((host (egfx-browser--short-host (or url "")))
             (fav (egfx-browser--favicon-str host pal nil " ")))
        (if (string-empty-p fav)
            (cons 0 "")
          (cons 2 (concat
                   (propertize fav 'face `(:background ,rbg :box (:line-width (0 . 4) :color ,rbg)))
                   (egfx-browser--px-space 4 rbg 4)))))
    (cons 0 "")))

(defun egfx-browser--hub-download-icon (state pal rbg)
  "Build `(COLS . STRING)' status glyph prefix for download STATE."
  (let* ((ok-c (or (face-foreground 'success nil t) (plist-get pal :accent)))
         (err-c (plist-get pal :err))
         (acc (plist-get pal :accent))
         (fgd (plist-get pal :fg-dim))
         (spec (pcase state
                 ('completed (cons "✓ " ok-c))
                 ('failed    (cons "✕ " err-c))
                 ('canceled  (cons "⊘ " fgd))
                 (_          (cons "↓ " acc)))))
    (cons 2 (propertize (car spec)
                        'face `(:background ,rbg :foreground ,(cdr spec) :weight bold
                                            :box (:line-width (0 . 4) :color ,rbg))))))

(defun egfx-browser--hub-render-row (section item idx win-start sel card-w pal)
  "Insert one formatted interactive row for ITEM in SECTION."
  (let* ((bg (plist-get pal :toolbar-bg))
         (sel-bg (plist-get pal :hover-bg))
         (hov-bg (plist-get pal :tab-hover))
         (fg (plist-get pal :fg))
         (fgm (plist-get pal :fg-muted))
         (fgd (plist-get pal :fg-dim))
         (acc (plist-get pal :accent))
         (err (plist-get pal :err))
         (rbg (if sel sel-bg bg))
         (rhov (if sel sel-bg hov-bg))
         (rfg (if sel fg fgm))
         (rface `(:background ,rbg :foreground ,rfg
                              :weight ,(if sel 'semibold 'normal)
                              :box (:line-width (0 . 4) :color ,rbg)
                              :extend t))
         (hface (unless sel
                  `(:background ,rhov :foreground ,fg
                                :box (:line-width (0 . 4) :color ,rhov)
                                :extend t)))
         (disp-num (1+ (- idx win-start)))
         (num-str (propertize
                   (if (<= disp-num 9) (format "%d " disp-num) "· ")
                   'face `(:background ,rbg :foreground ,(if sel acc fgd)
                                       :weight ,(if sel 'bold 'normal)
                                       :box (:line-width (0 . 4) :color ,rbg))))
         (bar (propertize (if sel "▎" " ")
                          'face `(:background ,rbg :foreground ,acc
                                              :box (:line-width (0 . 4) :color ,rbg))))
         icon-pair raw-title meta-str help-str can-delete del-tip)
    (pcase section
      ('tabs
       (let* ((st (egfx-browser--tabs-buffer-snapshot item))
              (url (or (plist-get st :url) ""))
              (host (egfx-browser--short-host url))
              (pinned (plist-get st :pinned))
              (nhuman (plist-get st :need-human))
              (hmode (or (plist-get st :host-mode) "embedded"))
              (status-tag (cond
                           (nhuman "HUMAN")
                           ((equal hmode "floating") "DETACHED")
                           ((equal hmode "headless") "HEADLESS")
                           (t nil)))
              (m-raw (cond
                      ((and status-tag (not (string-empty-p host)))
                       (format "%s · %s" status-tag host))
                      (status-tag status-tag)
                      ((and (not (string-empty-p host))
                            (not (string= host (egfx-browser--tab-display-title st))))
                       host)
                      (t ""))))
         (setq icon-pair (egfx-browser--tab-status-icon st pal rbg 4)
               raw-title (egfx-browser--tab-display-title st)
               meta-str (if (string-empty-p m-raw)
                            ""
                          (truncate-string-to-width m-raw 22 nil nil "…"))
               help-str (format "%s\n%s" raw-title url)
               can-delete (not pinned)
               del-tip "Close tab (d)")))
      ('bookmarks
       (let* ((url (or (plist-get item :url) ""))
              (ttl (or (plist-get item :title) ""))
              (fld (string-trim (or (plist-get item :folder) "")))
              (tgs (string-trim (or (plist-get item :tags) "")))
              (host (egfx-browser--short-host url))
              (tag-part (cond
                         ((and (not (string-empty-p fld)) (not (string-empty-p tgs)))
                          (format "[%s] #%s" fld tgs))
                         ((not (string-empty-p fld)) (format "[%s]" fld))
                         ((not (string-empty-p tgs)) (format "#%s" tgs))
                         (t host))))
         (setq icon-pair (egfx-browser--hub-url-icon url pal rbg)
               raw-title (if (string-empty-p ttl) url ttl)
               meta-str (if (and (not (string-empty-p tag-part))
                                 (not (string= tag-part raw-title)))
                            (truncate-string-to-width tag-part 18 nil nil "…")
                          "")
               help-str (format "%s\n%s" raw-title url)
               can-delete t
               del-tip "Delete bookmark (d)")))
      ('history
       (let* ((url (or (plist-get item :url) ""))
              (ttl (or (plist-get item :title) ""))
              (ttl-clean (if (string-empty-p ttl) url ttl))
              (host (egfx-browser--short-host url))
              (tstr (egfx-browser--hub-format-time (plist-get item :last-visited)))
              (m (if (and (not (string-empty-p host)) (not (string= host ttl-clean)))
                     (format "%s · %s" tstr (truncate-string-to-width host 12 nil nil "…"))
                   tstr)))
         (setq icon-pair (egfx-browser--hub-url-icon url pal rbg)
               raw-title ttl-clean
               meta-str (truncate-string-to-width m 20 nil nil "…")
               help-str (format "%s\n%s" raw-title url)
               can-delete t
               del-tip "Delete history entry (d)")))
      ('downloads
       (let* ((fname (or (plist-get item :filename) ""))
              (path (or (plist-get item :path) ""))
              (url (or (plist-get item :url) ""))
              (state (or (plist-get item :state) 'started))
              (rcv (or (plist-get item :received) 0))
              (tot (or (plist-get item :total) -1))
              (prog (cond
                     ((eq state 'completed) (egfx-browser--downloads-format-bytes (if (> tot 0) tot rcv)))
                     ((and (memq state '(started progress)) (> tot 0))
                      (format "%d%% · %s"
                              (min 100 (max 0 (round (* 100.0 (/ (float rcv) (float tot))))))
                              (egfx-browser--downloads-format-bytes rcv)))
                     (t (format "%s · %s" (egfx-browser--downloads-format-bytes rcv) state))))
              (active (memq state '(started progress))))
         (setq icon-pair (egfx-browser--hub-download-icon state pal rbg)
               raw-title (if (string-empty-p fname) "(pending)" fname)
               meta-str (truncate-string-to-width prog 20 nil nil "…")
               help-str (format "%s\n%s\n%s" raw-title path url)
               can-delete active
               del-tip "Cancel download (d)"))))
    (let* ((icon-cols (car icon-pair))
           (icon-str (cdr icon-pair))
           (show-meta (and (stringp meta-str) (not (string-empty-p meta-str))))
           (title-budget (max 10 (- card-w 12 icon-cols
                                    (if show-meta (+ 2 (string-width meta-str)) 0))))
           (short-title (truncate-string-to-width raw-title title-budget nil nil "…"))
           (meta-tail (if show-meta
                          (propertize
                           (concat "  " meta-str)
                           'face `(:background ,rbg :foreground ,fgd
                                               :box (:line-width (0 . 4) :color ,rbg)))
                        ""))
           (sec section)
           (target item)
           (rmap (let ((m (make-sparse-keymap)))
                   (define-key m [down-mouse-1] #'ignore)
                   (define-key m [mouse-1]
                               (lambda (_e)
                                 (interactive "e")
                                 (when-let* ((act (egfx-browser--hub-primary-action sec target)))
                                   (egfx-browser--hub-dispatch act))))
                   (define-key m [down-mouse-2] #'ignore)
                   (define-key m [mouse-2]
                               (lambda (_e)
                                 (interactive "e")
                                 (if (eq sec 'tabs)
                                     (egfx-browser--hub-delete-item sec target)
                                   (when-let* ((act (egfx-browser--hub-secondary-action sec target)))
                                     (egfx-browser--hub-dispatch act)))))
                   m))
           (cmap (let ((m (make-sparse-keymap)))
                   (define-key m [down-mouse-1] #'ignore)
                   (define-key m [mouse-1]
                               (lambda (_e)
                                 (interactive "e")
                                 (egfx-browser--hub-delete-item sec target)))
                   m))
           (cbtn (if (not can-delete)
                     ""
                   (propertize
                    (egfx-browser--icon-str "×" 'close fgd 18 18)
                    'face `(:background ,rbg :foreground ,fgd
                                        :box (:line-width (0 . 4) :color ,rbg))
                    'mouse-face `(:background ,rhov :foreground ,err :weight bold
                                              :box (:line-width (0 . 4) :color ,rhov))
                    'help-echo del-tip
                    'keymap cmap)))
           (pad (propertize " "
                            'display (egfx-browser--align-right-buffer-spec cbtn 6)
                            'face rface))
           (row-s (let ((s (concat bar num-str icon-str
                                   (propertize short-title 'face rface)
                                   meta-tail pad)))
                    (add-text-properties
                     0 (length s)
                     (list 'mouse-face hface
                           'help-echo help-str
                           'keymap rmap)
                     s)
                    s)))
      (insert row-s
              cbtn
              (propertize "\n" 'face `(:background ,rbg :extend t))))))

(defun egfx-browser--hub-footer-text (section search-active)
  "Return compact footer key hint string for SECTION and SEARCH-ACTIVE."
  (if search-active
      (pcase section
        ('tabs      " ↑↓ move · TAB view · RET open · M-1..9 · M-d close · M-p pin")
        ('bookmarks " ↑↓ move · TAB view · RET open · M-o bg · M-d del · M-e full")
        ('history   " ↑↓ move · TAB view · RET open · M-o bg · M-d del · M-e full")
        ('downloads " ↑↓ move · TAB view · RET open · M-o reveal · M-d stop · M-e full"))
    (pcase section
      ('tabs      " 1-9/jk RET · TAB view · / search · d close · x pin · t new")
      ('bookmarks " 1-9/jk RET · TAB view · / search · o bg · e edit · d del · E full")
      ('history   " 1-9/jk RET · TAB view · / search · o bg · w copy · d del · E full")
      ('downloads " 1-9/jk RET · TAB · / search · o reveal · e emacs · d stop · C clear · E full"))))

(defun egfx-browser--popover-render (&optional refit)
  "Render the active Browser Hub view inside the floating child-frame buffer.
When REFIT is non-nil (or when row count or theme colors changed), refit and
re-center `egfx-browser--popover-frame'; selection moves and live fuzzy
filtering update only buffer text in place with zero frame resizing or flicker."
  (let* ((sec egfx-browser--hub-section)
         (meta (cdr (assq sec egfx-browser--hub-section-meta)))
         (all-items (egfx-browser--hub-raw-items sec))
         (total-n (length all-items))
         (query (or egfx-browser--popover-query ""))
         (filtering (not (string-empty-p (string-trim query))))
         (items (egfx-browser--hub-filter-items sec all-items query))
         (n (length items))
         (max-rows 12)
         (pal (egfx-browser--chrome-palette))
         (bg (plist-get pal :toolbar-bg))
         (pill-bg (plist-get pal :pill-bg))
         (sel-bg (plist-get pal :hover-bg))
         (hov-bg (plist-get pal :tab-hover))
         (fg (plist-get pal :fg))
         (fgm (plist-get pal :fg-muted))
         (fgd (plist-get pal :fg-dim))
         (acc (plist-get pal :accent))
         (sep (plist-get pal :sep))
         (parent-fr (or (and (framep egfx-browser--popover-frame)
                             (frame-live-p egfx-browser--popover-frame)
                             (frame-parent egfx-browser--popover-frame))
                        (selected-frame)))
         (card-w (min 68 (max 44 (- (frame-width parent-fr) 6))))
         (buf (get-buffer-create egfx-browser--popover-buffer-name))
         (slot-rows (min max-rows (max 1 total-n)))
         (state-key (list card-w slot-rows bg sep))
         (need-layout (or refit
                          (not (equal state-key egfx-browser--popover-frame-state)))))
    (setq egfx-browser--popover-index
          (if (> n 0)
              (max 0 (min egfx-browser--popover-index (1- n)))
            0))
    (let* ((win-start (if (<= n max-rows)
                          0
                        (max 0 (min (- n max-rows)
                                    (- egfx-browser--popover-index (/ max-rows 2))))))
           (visible (cl-subseq items win-start (min n (+ win-start max-rows)))))
      (setq egfx-browser--popover-win-start win-start)
      (with-current-buffer buf
        (let ((inhibit-read-only t))
          (when need-layout
            (setq-local mode-line-format nil)
            (setq-local header-line-format nil)
            (setq-local cursor-type nil)
            (setq-local cursor-in-non-selected-windows nil)
            (setq-local truncate-lines t)
            (setq-local fringe-indicator-alist '((truncation nil nil)))
            (when (boundp 'display-line-numbers)
              (setq-local display-line-numbers nil))
            (setq-local face-remapping-alist `((default (:background ,bg :foreground ,fg)))))
          (erase-buffer)
          ;; Row 1: Unified Section Switcher Bar + contextual right action button
          (let* ((act-map (let ((m (make-sparse-keymap))
                                (cur-sec sec))
                            (define-key m [down-mouse-1] #'ignore)
                            (define-key m [mouse-1]
                                        (lambda (_e)
                                          (interactive "e")
                                          (egfx-browser--hub-dispatch
                                           (if (eq cur-sec 'tabs)
                                               '(new-tab)
                                             (cons 'expand cur-sec)))))
                            m))
                 (act-btn (propertize
                           (if (eq sec 'tabs)
                               (concat (egfx-browser--icon-str "+" 'plus acc 16 16) " New")
                             "↗ Full")
                           'face `(:background ,bg :foreground ,acc :weight semibold
                                               :box (:line-width (0 . 4) :color ,bg))
                           'mouse-face `(:background ,sel-bg :foreground ,fg :weight semibold
                                                     :box (:line-width (0 . 4) :color ,sel-bg))
                           'help-echo (if (eq sec 'tabs)
                                          "Open new tab (C-t / t)"
                                        "Expand to full Emacs buffer (E / M-e)")
                           'keymap act-map)))
            (insert (propertize " " 'face `(:background ,bg :box (:line-width (0 . 4) :color ,bg))))
            (dolist (s egfx-browser--hub-sections)
              (let* ((smeta (cdr (assq s egfx-browser--hub-section-meta)))
                     (lbl (plist-get smeta :label))
                     (skey (plist-get smeta :key))
                     (active (eq s sec))
                     (target-sec s)
                     (pmap (let ((m (make-sparse-keymap)))
                             (define-key m [down-mouse-1] #'ignore)
                             (define-key m [mouse-1]
                                         (lambda (_e)
                                           (interactive "e")
                                           (egfx-browser--hub-switch-section target-sec)))
                             m))
                     (pbg (if active pill-bg bg))
                     (pfg (if active fg fgm)))
                (insert
                 (propertize
                  (format " %s " lbl)
                  'face `(:background ,pbg :foreground ,pfg
                                      :weight ,(if active 'semibold 'normal)
                                      :box (:line-width (0 . 4) :color ,pbg))
                  'mouse-face (unless active
                                `(:background ,hov-bg :foreground ,fg
                                              :box (:line-width (0 . 4) :color ,hov-bg)))
                  'help-echo (format "Switch to %s (%s / TAB)" lbl skey)
                  'keymap pmap)
                 (propertize " " 'face `(:background ,bg :box (:line-width (0 . 4) :color ,bg))))))
            (insert
             (propertize " " 'display (egfx-browser--align-right-buffer-spec act-btn 6)
                         'face `(:background ,bg :box (:line-width (0 . 4) :color ,bg)))
             act-btn
             (propertize "\n" 'face `(:background ,bg :extend t))))
          ;; Row 2: Inline fuzzy search bar + match counter
          (let* ((smap (let ((m (make-sparse-keymap)))
                         (define-key m [down-mouse-1] #'ignore)
                         (define-key m [mouse-1]
                                     (lambda (_e)
                                       (interactive "e")
                                       (unless egfx-browser--popover-search-active
                                         (egfx-browser--popover-start-search-from-transient))))
                         m))
                 (sface `(:background ,pill-bg :foreground ,(if filtering fg fgd)
                                      :box (:line-width (0 . 4) :color ,pill-bg)
                                      :extend t))
                 (prompt-icon (propertize " / "
                                          'face `(:background ,pill-bg
                                                              :foreground ,(if egfx-browser--popover-search-active acc fgd)
                                                              :weight bold
                                                              :box (:line-width (0 . 4) :color ,pill-bg))))
                 (count-badge (propertize
                               (if filtering
                                   (format "%d/%d " n total-n)
                                 (format "%d " total-n))
                               'face `(:background ,pill-bg :foreground ,fgd
                                                   :box (:line-width (0 . 4) :color ,pill-bg))))
                 (ph (plist-get meta :placeholder))
                 (qmax (max 12 (- card-w 12 (string-width count-badge))))
                 (qtext (cond
                         (filtering
                          (concat (truncate-string-to-width query qmax nil nil "…")
                                  (if egfx-browser--popover-search-active "▎" "")))
                         (egfx-browser--popover-search-active
                          (truncate-string-to-width (format "Search %s..." ph) qmax nil nil "…"))
                         (t
                          (truncate-string-to-width (format "Press / to search %s..." ph) qmax nil nil "…"))))
                 (spad (propertize " "
                                   'display (egfx-browser--align-right-buffer-spec count-badge 6)
                                   'face `(:background ,pill-bg :box (:line-width (0 . 4) :color ,pill-bg))))
                 (sline (let ((s (concat prompt-icon (propertize qtext 'face sface) spad count-badge)))
                          (add-text-properties 0 (length s) (list 'keymap smap) s)
                          s)))
            (insert sline
                    (propertize "\n" 'face `(:background ,pill-bg :extend t))))
          (insert (propertize (concat (make-string (- card-w 2) ?─) "\n")
                              'face `(:background ,bg :foreground ,sep :extend t)))
          ;; Item rows or empty state
          (if (null visible)
              (insert (propertize
                       (concat "  "
                               (if filtering
                                   (format "No matching %s" (downcase (plist-get meta :label)))
                                 (plist-get meta :empty)))
                       'face `(:background ,bg :foreground ,fgd
                                           :box (:line-width (0 . 4) :color ,bg)
                                           :extend t))
                      (propertize "\n" 'face `(:background ,bg :extend t)))
            (let ((idx win-start))
              (dolist (it visible)
                (egfx-browser--hub-render-row
                 sec it idx win-start (= idx egfx-browser--popover-index) card-w pal)
                (setq idx (1+ idx)))))
          (insert (propertize (concat (make-string (- card-w 2) ?─) "\n")
                              'face `(:background ,bg :foreground ,sep :extend t)))
          (insert (propertize
                   (truncate-string-to-width
                    (egfx-browser--hub-footer-text sec egfx-browser--popover-search-active)
                    (max 24 (- card-w 1)) nil nil "…")
                   'face `(:background ,bg :foreground ,fgd
                                       :box (:line-width (0 . 4) :color ,bg)
                                       :extend t)))
          (goto-char (point-min)))))
    ;; Fit child-frame height and sync frame colors ONLY when layout or theme changed
    (when (and need-layout
               (framep egfx-browser--popover-frame)
               (frame-live-p egfx-browser--popover-frame))
      (let* ((f egfx-browser--popover-frame)
             (cw (frame-char-width f))
             (ch (frame-char-height f))
             (px-w (+ (* card-w cw) 20))
             (fallback-h (+ (* (+ slot-rows 3) (+ ch 8)) (* 2 ch) 12))
             (sz (egfx-browser--popup-measure-size f :ignore-eol t))
             (content-h (if (and (consp sz) (> (cdr sz) 0))
                            (+ (cdr sz) (max 8 (/ ch 2)))
                          fallback-h))
             (px-h (min (* 26 ch) content-h))
             (first-fit (null egfx-browser--popover-frame-state)))
        (setq egfx-browser--popover-frame-state state-key)
        (egfx-browser--popup-apply-theme f bg sep)
        (egfx-browser--popup-apply-geometry
         f px-w px-h
         :anchor-window egfx-browser--popover-source-window
         :margin 12
         :tolerance 2
         :force first-fit
         :use-pixel-size t)))))

;; ---------------------------------------------------------------------------
;; Live Fuzzy Search Driver (Minibuffer + Native OS IME)
;; ---------------------------------------------------------------------------

(defun egfx-browser--popover-on-search-change (&rest _args)
  "Update floating Browser Hub live when minibuffer fuzzy search input changes."
  (when (and egfx-browser--popover-search-active
             (minibufferp))
    (let ((q (minibuffer-contents-no-properties)))
      (unless (equal q egfx-browser--popover-query)
        (setq egfx-browser--popover-query q
              egfx-browser--popover-index 0)
        (egfx-browser--popover-render nil)))))

(defun egfx-browser--popover-run-search ()
  "Drive the live floating Browser Hub with minibuffer fuzzy search + IME."
  (let* ((sw egfx-browser--popover-source-window)
         (smap (let ((m (make-sparse-keymap)))
                 (set-keymap-parent m minibuffer-local-map)
                 (let ((move (lambda (delta &optional absolute-p)
                               (lambda ()
                                 (interactive)
                                 (let ((cnt (length (egfx-browser--hub-visible-items))))
                                   (when (> cnt 0)
                                     (setq egfx-browser--popover-index
                                           (cond
                                            (absolute-p (max 0 (min (1- cnt) delta)))
                                            ((> (abs delta) 1)
                                             (max 0 (min (1- cnt) (+ egfx-browser--popover-index delta))))
                                            (t (mod (+ egfx-browser--popover-index delta) cnt))))
                                     (egfx-browser--popover-render nil)))))))
                   (define-key m (kbd "C-n") (funcall move 1))
                   (define-key m (kbd "<down>") (funcall move 1))
                   (define-key m (kbd "C-p") (funcall move -1))
                   (define-key m (kbd "<up>") (funcall move -1))
                   (define-key m (kbd "<next>") (funcall move 6))
                   (define-key m (kbd "C-v") (funcall move 6))
                   (define-key m (kbd "<prior>") (funcall move -6))
                   (define-key m (kbd "M-v") (funcall move -6))
                   (define-key m (kbd "<home>") (funcall move 0 t))
                   (define-key m (kbd "M-<") (funcall move 0 t))
                   (define-key m (kbd "<end>") (funcall move 999999 t))
                   (define-key m (kbd "M->") (funcall move 999999 t)))
                 ;; Cross-section switching (`TAB' / `S-TAB' / `M-<left>' / `M-<right>')
                 (let ((next-sec (lambda () (interactive) (egfx-browser--hub-cycle-section 1)))
                       (prev-sec (lambda () (interactive) (egfx-browser--hub-cycle-section -1))))
                   (define-key m (kbd "TAB") next-sec)
                   (define-key m (kbd "<tab>") next-sec)
                   (define-key m (kbd "M-<right>") next-sec)
                   (define-key m (kbd "C-<tab>") next-sec)
                   (define-key m (kbd "<backtab>") prev-sec)
                   (define-key m (kbd "S-TAB") prev-sec)
                   (define-key m (kbd "M-<left>") prev-sec)
                   (define-key m (kbd "C-S-<tab>") prev-sec))
                 (let ((choose (lambda ()
                                 (interactive)
                                 (let* ((sec egfx-browser--hub-section)
                                        (it (nth egfx-browser--popover-index
                                                 (egfx-browser--hub-visible-items sec)))
                                        (act (egfx-browser--hub-primary-action sec it)))
                                   (when act
                                     (throw 'egfx-browser--popover-action act))))))
                   (define-key m (kbd "RET") choose)
                   (define-key m (kbd "<return>") choose))
                 (define-key m (kbd "M-o")
                             (lambda ()
                               (interactive)
                               (let* ((sec egfx-browser--hub-section)
                                      (it (nth egfx-browser--popover-index
                                               (egfx-browser--hub-visible-items sec)))
                                      (act (egfx-browser--hub-secondary-action sec it)))
                                 (when act
                                   (throw 'egfx-browser--popover-action act)))))
                 (dotimes (i 9)
                   (let ((slot i))
                     (define-key m (kbd (format "M-%d" (1+ slot)))
                                 (lambda ()
                                   (interactive)
                                   (let* ((sec egfx-browser--hub-section)
                                          (abs-idx (+ (or egfx-browser--popover-win-start 0) slot))
                                          (it (nth abs-idx (egfx-browser--hub-visible-items sec)))
                                          (act (egfx-browser--hub-primary-action sec it)))
                                     (when act
                                       (throw 'egfx-browser--popover-action act)))))))
                 (let ((del-cur
                        (lambda ()
                          (interactive)
                          (let* ((sec egfx-browser--hub-section)
                                 (it (nth egfx-browser--popover-index
                                          (egfx-browser--hub-visible-items sec))))
                            (egfx-browser--hub-delete-item sec it)))))
                   (define-key m (kbd "M-d") del-cur)
                   (define-key m (kbd "C-S-k") del-cur))
                 (define-key m (kbd "M-w")
                             (lambda ()
                               (interactive)
                               (let* ((sec egfx-browser--hub-section)
                                      (it (nth egfx-browser--popover-index
                                               (egfx-browser--hub-visible-items sec))))
                                 (egfx-browser--hub-copy-item sec it))))
                 (define-key m (kbd "M-e")
                             (lambda ()
                               (interactive)
                               (throw 'egfx-browser--popover-action
                                      (cons 'expand egfx-browser--hub-section))))
                 (define-key m (kbd "M-p")
                             (lambda ()
                               (interactive)
                               (when (eq egfx-browser--hub-section 'tabs)
                                 (let ((tb (nth egfx-browser--popover-index
                                                (egfx-browser--hub-visible-items 'tabs))))
                                   (when (buffer-live-p tb)
                                     (egfx-browser--toggle-pin-buffer tb)
                                     (setq egfx-browser--popover-index
                                           (or (cl-position tb (egfx-browser--hub-visible-items 'tabs))
                                               egfx-browser--popover-index))
                                     (egfx-browser--popover-render nil))))))
                 (define-key m (kbd "M-m")
                             (lambda ()
                               (interactive)
                               (when (eq egfx-browser--hub-section 'tabs)
                                 (let ((tb (nth egfx-browser--popover-index
                                                (egfx-browser--hub-visible-items 'tabs))))
                                   (when (buffer-live-p tb)
                                     (with-current-buffer tb (egfx-browser-toggle-mute))
                                     (egfx-browser--popover-render nil))))))
                 (define-key m (kbd "C-t")
                             (lambda ()
                               (interactive)
                               (throw 'egfx-browser--popover-action '(new-tab))))
                 (define-key m (kbd "<escape>")
                             (lambda ()
                               (interactive)
                               (throw 'egfx-browser--popover-action nil)))
                 m))
         (action
          (let ((egfx-browser--popover-search-active t))
            (egfx-browser--popover-render nil)
            (catch 'egfx-browser--popover-action
              (unwind-protect
                  (minibuffer-with-setup-hook
                      (lambda ()
                        (add-hook 'after-change-functions
                                  #'egfx-browser--popover-on-search-change nil t))
                    (read-from-minibuffer "Browser Hub (TAB switch view): "
                                          egfx-browser--popover-query smap))
                (egfx-browser--popover-close))))))
    (egfx-browser--popover-close)
    (when action
      (egfx-browser--hub-perform-action action sw))))

(defun egfx-browser--popover-start-search-from-transient ()
  "Transition an open single-key Hub cleanly into live fuzzy search."
  (let ((exit-fn egfx-browser--popover-exit-fn))
    (setq egfx-browser--popover-search-active t
          egfx-browser--popover-exit-fn nil)
    (when (functionp exit-fn)
      (funcall exit-fn)))
  (if (egfx-browser--popover-live-p)
      (egfx-browser--popover-run-search)
    (setq egfx-browser--popover-search-active nil)))

;; ---------------------------------------------------------------------------
;; Public Commands (`egfx-browser-hub' and `egfx-browser-tabs-popover')
;; ---------------------------------------------------------------------------

(defun egfx-browser--hub-open (section &optional interactive-p)
  "Internal driver for `egfx-browser-hub' on SECTION.
When INTERACTIVE-P is non-nil and `egfx-browser-popover-auto-search' is
enabled, enters live minibuffer fuzzy search immediately."
  (when (and (fboundp 'egfx-browser--info-card-live-p)
             (egfx-browser--info-card-live-p)
             (fboundp 'egfx-browser--info-card-close))
    (egfx-browser--info-card-close))
  (when (and (fboundp 'egfx-browser--session-toast-live-p)
             (egfx-browser--session-toast-live-p)
             (fboundp 'egfx-browser--session-toast-close))
    (egfx-browser--session-toast-close))
  (let ((sec (if (memq section '(all tabs bookmarks history downloads memory))
                 section
               'tabs)))
    (cond
     ((and (fboundp 'egfx-browser--shell-active-p)
           (fboundp 'egfx-browser--hub-egaf-open)
           (egfx-browser--shell-active-p))
      (egfx-browser--hub-egaf-open sec))
     ((egfx-browser--popover-live-p)
      (if (eq egfx-browser--hub-section sec)
          (progn
            (egfx-browser--popover-close)
            nil)
        (egfx-browser--hub-switch-section sec)
        egfx-browser--popover-frame))
     ((not (display-graphic-p))
      (pcase sec
        ('tabs      (call-interactively #'egfx-browser-switch-tab))
        ('bookmarks (egfx-browser-bookmarks t))
        ('history   (egfx-browser-history t))
        ('downloads (egfx-browser-downloads t))))
     (t
      (let* ((parent (selected-frame))
             (sw (egfx-browser--target-browser-window))
             (cur (egfx-browser--active-browser-buffer))
             (pal (egfx-browser--chrome-palette))
             (bg (plist-get pal :toolbar-bg))
             (fg (plist-get pal :fg))
             (border (plist-get pal :sep))
             (card-w (min 68 (max 44 (- (frame-width parent) 6))))
             (buf (get-buffer-create egfx-browser--popover-buffer-name))
             (want-search (and (with-suppressed-warnings
                                   ((obsolete egfx-browser-popover-auto-search))
                                 egfx-browser-popover-auto-search)
                               interactive-p
                               (not noninteractive))))
        (setq egfx-browser--hub-section sec
              egfx-browser--popover-source-window sw
              egfx-browser--popover-query ""
              egfx-browser--popover-search-active want-search
              egfx-browser--popover-frame-state nil
              egfx-browser--hub-items-cache nil)
        (let* ((raw (egfx-browser--hub-raw-items sec))
               (rows (min 24 (+ (min 12 (max 1 (length raw))) 6))))
          (setq egfx-browser--popover-index
                (if (and (eq sec 'tabs) cur)
                    (or (cl-position cur raw) 0)
                  0))
          (egfx-browser--popover-render t)
          (if (and (framep egfx-browser--popover-frame)
                   (frame-live-p egfx-browser--popover-frame))
              (progn
                (unless (eq (frame-parent egfx-browser--popover-frame) parent)
                  (set-frame-parameter egfx-browser--popover-frame 'parent-frame parent))
                (egfx-browser--popup-apply-theme egfx-browser--popover-frame bg border))
            (setq egfx-browser--popover-frame
                  (egfx-browser--popup-make-frame
                   parent
                   :width card-w
                   :height rows
                   :bg bg
                   :fg fg
                   :border-color border
                   :fringe 10
                   :minibuffer nil)))
          (let ((pwin (frame-root-window egfx-browser--popover-frame)))
            (set-window-dedicated-p pwin nil)
            (set-window-buffer pwin buf)
            (set-window-dedicated-p pwin t))
          (egfx-browser--popover-render t)
          (make-frame-visible egfx-browser--popover-frame)
          (unless (eq system-type 'darwin)
            (ignore-errors (raise-frame egfx-browser--popover-frame)))
          (select-frame parent)
          (when (window-live-p sw)
            (select-window sw))
          (egfx-browser--popover-center-frame)
          (if want-search
              (progn
                (redisplay t)
                (egfx-browser--popover-render t)
                (egfx-browser--popover-run-search))
            (run-at-time 0 nil (lambda ()
                                 (when (egfx-browser--popover-live-p)
                                   (egfx-browser--popover-render t))))
            (let ((kmap (make-sparse-keymap)))
              (let ((move (lambda (delta &optional absolute-p)
                            (lambda ()
                              (interactive)
                              (let ((cnt (length (egfx-browser--hub-visible-items))))
                                (when (> cnt 0)
                                  (setq egfx-browser--popover-index
                                        (cond
                                         (absolute-p (max 0 (min (1- cnt) delta)))
                                         ((> (abs delta) 1)
                                          (max 0 (min (1- cnt) (+ egfx-browser--popover-index delta))))
                                         (t (mod (+ egfx-browser--popover-index delta) cnt))))
                                  (egfx-browser--popover-render nil)))))))
                (define-key kmap (kbd "j") (funcall move 1))
                (define-key kmap (kbd "n") (funcall move 1))
                (define-key kmap (kbd "C-n") (funcall move 1))
                (define-key kmap (kbd "M-n") (funcall move 1))
                (define-key kmap (kbd "<down>") (funcall move 1))
                (define-key kmap (kbd "k") (funcall move -1))
                (define-key kmap (kbd "p") (funcall move -1))
                (define-key kmap (kbd "C-p") (funcall move -1))
                (define-key kmap (kbd "M-p") (funcall move -1))
                (define-key kmap (kbd "<up>") (funcall move -1))
                (define-key kmap (kbd "<next>") (funcall move 6))
                (define-key kmap (kbd "C-v") (funcall move 6))
                (define-key kmap (kbd "<prior>") (funcall move -6))
                (define-key kmap (kbd "M-v") (funcall move -6))
                (define-key kmap (kbd "<home>") (funcall move 0 t))
                (define-key kmap (kbd "M-<") (funcall move 0 t))
                (define-key kmap (kbd "<end>") (funcall move 999999 t))
                (define-key kmap (kbd "M->") (funcall move 999999 t))
                (define-key kmap [wheel-down] (funcall move 1))
                (define-key kmap [wheel-up] (funcall move -1)))
              ;; Section cycling & direct section keys (toggle closed on same key)
              (let ((next-sec (lambda () (interactive) (egfx-browser--hub-cycle-section 1)))
                    (prev-sec (lambda () (interactive) (egfx-browser--hub-cycle-section -1))))
                (define-key kmap (kbd "TAB") next-sec)
                (define-key kmap (kbd "<tab>") next-sec)
                (define-key kmap (kbd "<right>") next-sec)
                (define-key kmap (kbd "l") next-sec)
                (define-key kmap (kbd "<backtab>") prev-sec)
                (define-key kmap (kbd "S-TAB") prev-sec)
                (define-key kmap (kbd "<left>") prev-sec)
                (define-key kmap (kbd "h") prev-sec))
              (dolist (pair '((tabs . "v") (bookmarks . "B") (history . "H") (downloads . "D")))
                (let ((target-sec (car pair)))
                  (define-key kmap (kbd (cdr pair))
                              (lambda ()
                                (interactive)
                                (if (eq egfx-browser--hub-section target-sec)
                                    (egfx-browser--popover-close)
                                  (egfx-browser--hub-switch-section target-sec))))))
              ;; Primary & secondary open
              (let ((choose (lambda ()
                              (interactive)
                              (let* ((s egfx-browser--hub-section)
                                     (it (nth egfx-browser--popover-index
                                              (egfx-browser--hub-visible-items s)))
                                     (act (egfx-browser--hub-primary-action s it)))
                                (when act
                                  (egfx-browser--hub-dispatch act))))))
                (define-key kmap (kbd "RET") choose)
                (define-key kmap (kbd "<return>") choose)
                (define-key kmap (kbd "SPC") choose))
              (define-key kmap (kbd "o")
                          (lambda ()
                            (interactive)
                            (let* ((s egfx-browser--hub-section)
                                   (it (nth egfx-browser--popover-index
                                            (egfx-browser--hub-visible-items s)))
                                   (act (egfx-browser--hub-secondary-action s it)))
                              (when act
                                (egfx-browser--hub-dispatch act)))))
              ;; Number slots 1..9
              (dotimes (i 9)
                (let ((slot i))
                  (define-key kmap (kbd (number-to-string (1+ slot)))
                              (lambda ()
                                (interactive)
                                (let* ((s egfx-browser--hub-section)
                                       (abs-idx (+ (or egfx-browser--popover-win-start 0) slot))
                                       (it (nth abs-idx (egfx-browser--hub-visible-items s)))
                                       (act (egfx-browser--hub-primary-action s it)))
                                  (when act
                                    (egfx-browser--hub-dispatch act)))))))
              ;; Search transition
              (dolist (skey '("/" "s" "C-s"))
                (define-key kmap (kbd skey)
                            (lambda ()
                              (interactive)
                              (egfx-browser--popover-start-search-from-transient))))
              ;; Item management
              (define-key kmap (kbd "d")
                          (lambda ()
                            (interactive)
                            (let* ((s egfx-browser--hub-section)
                                   (it (nth egfx-browser--popover-index
                                            (egfx-browser--hub-visible-items s))))
                              (egfx-browser--hub-delete-item s it))))
              (dolist (ckey '("w" "y"))
                (define-key kmap (kbd ckey)
                            (lambda ()
                              (interactive)
                              (let* ((s egfx-browser--hub-section)
                                     (it (nth egfx-browser--popover-index
                                              (egfx-browser--hub-visible-items s))))
                                (egfx-browser--hub-copy-item s it)))))
              (define-key kmap (kbd "e")
                          (lambda ()
                            (interactive)
                            (pcase egfx-browser--hub-section
                              ('bookmarks
                               (let ((bm (nth egfx-browser--popover-index
                                              (egfx-browser--hub-visible-items 'bookmarks))))
                                 (when bm
                                   (egfx-browser--hub-dispatch (cons 'edit-bookmark bm)))))
                              ('downloads
                               (let ((dl (nth egfx-browser--popover-index
                                              (egfx-browser--hub-visible-items 'downloads))))
                                 (when dl
                                   (egfx-browser--hub-dispatch (cons 'open-emacs dl))))))))
              (define-key kmap (kbd "a")
                          (lambda ()
                            (interactive)
                            (when (eq egfx-browser--hub-section 'bookmarks)
                              (egfx-browser--hub-dispatch '(add-bookmark)))))
              (define-key kmap (kbd "C")
                          (lambda ()
                            (interactive)
                            (when (eq egfx-browser--hub-section 'downloads)
                              (egfx-browser-download-clear)
                              (egfx-browser--hub-invalidate-cache 'downloads)
                              (egfx-browser--popover-render t))))
              (define-key kmap (kbd "x")
                          (lambda ()
                            (interactive)
                            (when (eq egfx-browser--hub-section 'tabs)
                              (let ((tb (nth egfx-browser--popover-index
                                             (egfx-browser--hub-visible-items 'tabs))))
                                (when (buffer-live-p tb)
                                  (egfx-browser--toggle-pin-buffer tb)
                                  (setq egfx-browser--popover-index
                                        (or (cl-position tb (egfx-browser--hub-visible-items 'tabs))
                                            egfx-browser--popover-index))
                                  (egfx-browser--popover-render nil))))))
              (define-key kmap (kbd "m")
                          (lambda ()
                            (interactive)
                            (when (eq egfx-browser--hub-section 'tabs)
                              (let ((tb (nth egfx-browser--popover-index
                                             (egfx-browser--hub-visible-items 'tabs))))
                                (when (buffer-live-p tb)
                                  (with-current-buffer tb (egfx-browser-toggle-mute))
                                  (egfx-browser--popover-render nil))))))
              (define-key kmap (kbd "t")
                          (lambda ()
                            (interactive)
                            (egfx-browser--hub-dispatch '(new-tab))))
              (define-key kmap (kbd "E")
                          (lambda ()
                            (interactive)
                            (egfx-browser--hub-dispatch
                             (cons 'expand egfx-browser--hub-section))))
              (dolist (qkey '("q" "<escape>" "C-g" "s-b"))
                (define-key kmap (kbd qkey)
                            (lambda ()
                              (interactive)
                              (egfx-browser--popover-close))))
              (setq egfx-browser--popover-exit-fn
                    (set-transient-map
                     kmap
                     (lambda ()
                       (and (egfx-browser--popover-live-p)
                            (or (eq (lookup-key kmap (this-command-keys-vector)) this-command)
                                (let ((ev last-input-event))
                                  (and (listp ev)
                                       (let* ((pos (event-start ev))
                                              (w (and (consp pos) (posn-window pos))))
                                         (and (window-live-p w)
                                              (eq (window-frame w) egfx-browser--popover-frame))))))))
                     (lambda ()
                       (unless egfx-browser--popover-search-active
                         (egfx-browser--popover-close))))))
            egfx-browser--popover-frame)))))))

(defun egfx-browser-hub (&optional section)
  "Toggle or switch the unified floating Browser Hub on SECTION.
SECTION is one of `tabs' (default), `bookmarks', `history', or `downloads'.
If the Hub is already visible on SECTION, closes it; if visible on another
section, switches directly to SECTION.  On non-GUI frames, falls back to the
corresponding manager buffer or completion command."
  (interactive)
  (egfx-browser--hub-open section (called-interactively-p 'any)))

(defun egfx-browser-tabs-popover ()
  "Toggle the centered floating Browser Hub on the `tabs' section.
Supports live fuzzy search (`egfx-browser-popover-auto-search'), `TAB' section
switching across Tabs/Bookmarks/History/Downloads, and single-key navigation."
  (interactive)
  (egfx-browser--hub-open 'tabs (called-interactively-p 'any)))

(provide 'egfx-browser-hub)
;;; egfx-browser-hub.el ends here
