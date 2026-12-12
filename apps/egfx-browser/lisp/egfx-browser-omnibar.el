;;; egfx-browser-omnibar.el --- Smart completing-read Omnibar and search engines -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Unified Emacs `completing-read' Omnibar aggregating open browser buffers,
;; bookmarks, frecency-ranked history, and multi-engine search prefixes
;; (compatible with default completion, Vertico, Ivy, Helm, Orderless, and
;; Marginalia with zero external dependencies).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-util)
(require 'egfx-browser-store)

(defvar egfx-browser--url-history)
(defvar egfx-browser--url)
(defvar egfx-browser--title)
(defvar egfx-browser--pinned)
(defvar egfx-browser--pending-load)
(declare-function egfx-browser--all-buffers "egfx-browser-app" ())
(declare-function egfx-browser--client-active-remote-dev-ports "egfx-browser-client" ())
(declare-function egfx-browser--client-memory-search-fast "egfx-browser-client"
                  (query &optional limit))

(defcustom egfx-browser-search-engines
  '(("g"   "Google"     "https://www.google.com/search?q=%s")
    ("ddg" "DuckDuckGo" "https://duckduckgo.com/?q=%s")
    ("gh"  "GitHub"     "https://github.com/search?q=%s")
    ("w"   "Wikipedia"  "https://en.wikipedia.org/w/index.php?search=%s")
    ("mdn" "MDN"        "https://developer.mozilla.org/en-US/search?q=%s")
    ("b"   "Bing"       "https://www.bing.com/search?q=%s"))
  "Alist of search engine prefixes `(PREFIX NAME URL-FORMAT)'.
Entering `PREFIX query' in the Omnibar or navigation commands expands
through URL-FORMAT (which must contain `%s')."
  :type '(repeat (list (string :tag "Prefix")
                       (string :tag "Name")
                       (string :tag "URL format")))
  :group 'egfx-browser)

(defun egfx-browser--expand-search-prefix (input)
  "Expand a matching search-engine prefix in INPUT, or return nil.
INPUT must start with `<prefix> <query>' where `<prefix>' is in
`egfx-browser-search-engines'."
  (let ((s (string-trim (or input ""))))
    (when (string-match "\\`\\([^ \t\n]+\\)[ \t]+\\(.+\\)\\'" s)
      (let* ((key (downcase (match-string 1 s)))
             (query (string-trim (match-string 2 s)))
             (entry (cl-find key egfx-browser-search-engines
                             :key (lambda (e) (downcase (car e)))
                             :test #'string=)))
        (when (and entry (not (string-empty-p query)))
          (format (nth 2 entry) (url-hexify-string query)))))))

(defun egfx-browser--omnibar-relative-time (ts)
  "Format epoch timestamp TS into a concise relative age string."
  (if (not (numberp ts))
      ""
    (let ((diff (max 0.0 (- (float-time) ts))))
      (cond
       ((< diff 60.0) "just now")
       ((< diff 3600.0) (format "%dm ago" (floor (/ diff 60.0))))
       ((< diff 86400.0) (format "%dh ago" (floor (/ diff 3600.0))))
       ((< diff (* 30.0 86400.0)) (format "%dd ago" (floor (/ diff 86400.0))))
       (t (format-time-string "%Y-%m-%d" (seconds-to-time ts)))))))

(defun egfx-browser--omnibar-candidates (allow-switch-buffer)
  "Build ordered Omnibar candidates and metadata map.
Returns `(CANDIDATES . META-TABLE)' where each entry in META-TABLE is a
plist with `:kind', `:url', `:buffer', and `:annotation'."
  (let ((table (make-hash-table :test #'equal))
        (seen-urls (make-hash-table :test #'equal))
        (order nil))
    (cl-flet ((add-cand (label meta)
                (let ((key label)
                      (idx 2))
                  (while (gethash key table)
                    (setq key (format "%s <%d>" label idx))
                    (cl-incf idx))
                  (puthash key meta table)
                  (push key order))))
      ;; 1. Live open browser buffers
      (when (and allow-switch-buffer (fboundp 'egfx-browser--all-buffers))
        (dolist (buf (egfx-browser--all-buffers))
          (when (buffer-live-p buf)
            (let* ((url (or (buffer-local-value 'egfx-browser--url buf) ""))
                   (ttl (or (buffer-local-value 'egfx-browser--title buf) ""))
                   (pinned (buffer-local-value 'egfx-browser--pinned buf))
                   (pending (buffer-local-value 'egfx-browser--pending-load buf))
                   (label (if (string-empty-p ttl) url (format "%s  %s" ttl url)))
                   (ann (concat (propertize " [OPEN]" 'face 'success)
                                (if pinned
                                    (propertize " PIN" 'face 'warning)
                                  "")
                                (if pending
                                    (propertize " BG" 'face 'shadow)
                                  ""))))
              (when (not (string-empty-p label))
                (when (not (string-empty-p url)) (puthash url t seen-urls))
                (add-cand label (list :kind 'buffer :buffer buf :url url :annotation ann)))))))
      ;; 1b. Live listening dev ports on connected remote Browser Servers
      (when (fboundp 'egfx-browser--client-active-remote-dev-ports)
        (dolist (rp (ignore-errors (egfx-browser--client-active-remote-dev-ports)))
          (let* ((url (or (plist-get rp :url) ""))
                 (host (or (plist-get rp :host) "remote"))
                 (port (or (plist-get rp :port) 0))
                 (proc (or (plist-get rp :process) ""))
                 (proc-sfx (if (string-empty-p proc) "" (concat " · " proc)))
                 (label (format "%s  [%s%s]" url host proc-sfx))
                 (ann (propertize (format " [REMOTE %s:%d%s]" host port proc-sfx)
                                  'face 'font-lock-constant-face)))
            (when (and (not (string-empty-p url)) (> port 0))
              (add-cand label (append (list :kind 'remote-port :annotation ann) rp))))))
      ;; 2. Bookmarks
      (dolist (bm (egfx-browser--store-bookmark-list))
        (let* ((url (or (plist-get bm :url) ""))
               (ttl (or (plist-get bm :title) ""))
               (fld (or (plist-get bm :folder) ""))
               (tgs (or (plist-get bm :tags) ""))
               (label (if (string-empty-p ttl) url (format "%s  %s" ttl url)))
               (extra (string-join
                       (delq nil
                             (list (unless (string-empty-p fld) (concat "/" fld))
                                   (unless (string-empty-p tgs) (concat "#" tgs))))
                       " "))
               (ann (concat (propertize " [★]" 'face 'warning)
                            (if (string-empty-p extra) ""
                              (propertize (concat " " extra) 'face 'shadow)))))
          (when (and (not (string-empty-p url)) (not (gethash url seen-urls)))
            (puthash url t seen-urls)
            (add-cand label (list :kind 'bookmark :url url :annotation ann)))))
      ;; 3. Frecency-ranked browsing history
      (dolist (h (egfx-browser--store-history-frecency nil 120))
        (let* ((url (or (plist-get h :url) ""))
               (ttl (or (plist-get h :title) ""))
               (vc (or (plist-get h :visit-count) 1))
               (age (egfx-browser--omnibar-relative-time (plist-get h :last-visited)))
               (label (if (string-empty-p ttl) url (format "%s  %s" ttl url)))
               (ann (propertize (format " [HIST %dx · %s]" vc age) 'face 'shadow)))
          (when (and (not (string-empty-p url)) (not (gethash url seen-urls)))
            (puthash url t seen-urls)
            (add-cand label (list :kind 'history :url url :annotation ann)))))
      ;; 4. Search engine shortcut hints
      (dolist (eng egfx-browser-search-engines)
        (let ((prefix (nth 0 eng))
              (name (nth 1 eng)))
          (add-cand (concat prefix " ")
                    (list :kind 'search
                          :prefix prefix
                          :name name
                          :url (concat prefix " ")
                          :annotation (propertize (format " [SEARCH %s]" name) 'face 'font-lock-keyword-face))))))
    (cons (nreverse order) table)))

(defun egfx-browser--omnibar-with-memory (string base-cands table)
  "Augment BASE-CANDS and TABLE dynamically with Page Memory hits for STRING."
  (let* ((raw-q (if (and (stringp string)
                         (not (string-empty-p (string-trim string))))
                    string
                  (if (minibufferp)
                      (minibuffer-contents-no-properties)
                    "")))
         (q (string-trim raw-q)))
    (if (or (< (string-bytes q) 3)
            (not (fboundp 'egfx-browser--client-memory-search-fast)))
        base-cands
      (let ((hits (ignore-errors (egfx-browser--client-memory-search-fast q 12)))
            (ql (downcase q))
            (extra nil))
        (dolist (h hits)
          (let* ((url (or (alist-get 'url h) ""))
                 (ttl (or (alist-get 'title h) ""))
                 (already-matched
                  (and (not (string-empty-p url))
                       (string-search ql (downcase (concat ttl " " url))))))
            (when (and (not (string-empty-p url))
                       (or (not already-matched)
                           (not (cl-some
                                 (lambda (c)
                                   (equal (plist-get (gethash c table) :url) url))
                                 base-cands))))
              (let* ((raw-snip (replace-regexp-in-string
                                "[ \t\r\n]+" " "
                                (string-trim (or (alist-get 'snippet h) ""))))
                     (snip (truncate-string-to-width raw-snip 68 nil nil "…"))
                     (head (if (string-empty-p ttl) url ttl))
                     (label (format "%s%s  %s"
                                    head
                                    (if (string-empty-p snip) ""
                                      (concat " · " snip))
                                    url))
                     (age (egfx-browser--omnibar-relative-time
                           (alist-get 'captured_at h)))
                     (ann (propertize
                           (if (string-empty-p age)
                               " [MEMORY]"
                             (format " [MEMORY · %s]" age))
                           'face 'font-lock-doc-face)))
                (puthash label (list :kind 'memory :url url :annotation ann) table)
                (push label extra)))))
        (if extra
            (append base-cands (nreverse extra))
          base-cands)))))

(defun egfx-browser--omnibar-read (prompt &optional initial-input allow-switch-buffer default)
  "Read a URL, search query, bookmark, history, memory hit, or tab via Omnibar.
Returns either `(buffer . BUF)' when an open buffer candidate was selected
and ALLOW-SWITCH-BUFFER is non-nil, or a target string."
  (let* ((built (egfx-browser--omnibar-candidates allow-switch-buffer))
         (cands (car built))
         (table (cdr built))
         (coll (lambda (string pred action)
                 (if (eq action 'metadata)
                     `(metadata
                       (category . egfx-browser-target)
                       (display-sort-function . identity)
                       (cycle-sort-function . identity)
                       (annotation-function
                        . ,(lambda (cand)
                             (or (plist-get (gethash cand table) :annotation) ""))))
                   (let ((all (egfx-browser--omnibar-with-memory string cands table)))
                     (complete-with-action action all string pred)))))
         (hist (when history-add-new-input 'egfx-browser--url-history))
         (pick (completing-read prompt coll nil nil initial-input hist default))
         (meta (gethash pick table)))
    (cond
     ((and meta (eq (plist-get meta :kind) 'buffer)
           allow-switch-buffer
           (buffer-live-p (plist-get meta :buffer)))
      (cons 'buffer (plist-get meta :buffer)))
     ((and meta (eq (plist-get meta :kind) 'remote-port))
      (if allow-switch-buffer
          (cons 'remote-port meta)
        (plist-get meta :url)))
     ((and meta (eq (plist-get meta :kind) 'search))
      (let ((q (string-trim (read-string (format "%s search: " (or (plist-get meta :name) "Web"))))))
        (if (string-empty-p q)
            ""
          (concat (plist-get meta :prefix) " " q))))
     ((and meta (stringp (plist-get meta :url)))
      (plist-get meta :url))
     (t pick))))

(provide 'egfx-browser-omnibar)
;;; egfx-browser-omnibar.el ends here
