;;; evoke-actions.el --- Complete category actions, Embark bridges & exporters -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Built-in category action tables (`buffer', `file', `project-file',
;; `command', `symbol', `bookmark', `grep-line', `kill-ring', `org-heading',
;; `git-change', `url', `default') with automatic `embark-*-map' bridging and
;; native Emacs buffer exporters (`ibuffer', `dired', `grep-mode', and
;; `tabulated-list-mode').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'bookmark)
(require 'dired)
(require 'grep)
(require 'ibuffer)
(require 'tabulated-list)
(require 'evoke-core)

;;;; Native Export Buffer Mode (`Full Buffer ↗' Generic Fallback)

(defvar-local evoke--export-items nil
  "List of `evoke-item' structs backing the current `*Evoke Export*' buffer.")

(define-derived-mode evoke--export-mode tabulated-list-mode "Evoke-Export"
  "Internal `tabulated-list-mode' displaying exported Evoke results."
  :interactive nil
  (setq tabulated-list-format [("Title" 38 t)
                               ("Category" 12 t)
                               ("Details" 0 t)]
        tabulated-list-padding 2)
  (tabulated-list-init-header))

(let ((km evoke--export-mode-map))
  (define-key km (kbd "RET")
              (lambda ()
                (interactive)
                (when-let* ((it (tabulated-list-get-id))
                            (prim (plist-get (evoke-actions-for it) :primary))
                            (fn (and prim (evoke--action-def-fn prim))))
                  (funcall fn it)))))

(defun evoke--export-tabulated (items query scope)
  "Promote ITEMS from QUERY/SCOPE into a native `*Evoke Export*' buffer."
  (let ((buf (get-buffer-create (format "*Evoke: %s*" (or scope 'all)))))
    (with-current-buffer buf
      (evoke--export-mode)
      (setq evoke--export-items items
            header-line-format
            (format " Evoke Export (%s)%s · %d items · RET Open · q Quit"
                    (or scope 'all)
                    (if (and (stringp query) (not (string-empty-p query)))
                        (format " · query: %s" query)
                      "")
                    (length items))
            tabulated-list-entries
            (mapcar (lambda (it)
                      (list it (vector (or (evoke-item-title it) "")
                                       (or (evoke-item-badge it)
                                           (symbol-name (or (evoke-item-category it) 'item)))
                                       (or (evoke-item-subtitle it) ""))))
                    items))
      (tabulated-list-print t))
    (pop-to-buffer buf)
    buf))

(defun evoke--export-grep-buffer (items query _scope)
  "Promote `grep-line' ITEMS into a `wgrep'-compatible `grep-mode' buffer."
  (let* ((first-meta (and (car items) (evoke-item-meta (car items))))
         (root (or (plist-get first-meta :root) default-directory))
         (buf (get-buffer-create "*Evoke Grep*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (setq default-directory root)
        (insert (format "-*- mode: grep; default-directory: %S -*-\n" root))
        (insert (format "Evoke search: %s (%d matches)\n\n" (or query "") (length items)))
        (dolist (it items)
          (let* ((m (evoke-item-meta it))
                 (file (or (plist-get m :rel)
                           (and (plist-get m :file)
                                (file-relative-name (plist-get m :file) root))
                           (and (plist-get m :buffer)
                                (buffer-name (plist-get m :buffer)))
                           ""))
                 (ln (or (plist-get m :line) 1))
                 (col (or (plist-get m :col) 1))
                 (txt (or (plist-get m :text) (evoke-item-title it) "")))
            (insert (format "%s:%d:%d:%s\n" file ln col txt))))
        (goto-char (point-min)))
      (grep-mode))
    (pop-to-buffer buf)
    buf))

;;;; Built-in Exporters

(evoke-define-exporter default #'evoke--export-tabulated)

(evoke-define-exporter buffer
  (lambda (items query scope)
    (let ((bufs (cl-remove-if-not #'buffer-live-p
                                  (mapcar (lambda (it)
                                            (let ((v (evoke-item-value it)))
                                              (if (bufferp v) v (get-buffer v))))
                                          items))))
      (if (null bufs)
          (evoke--export-tabulated items query scope)
        (ibuffer nil "*Evoke Buffers*"
                 (list (cons 'predicate
                             `(memq (current-buffer) ',bufs))))))))

(defun evoke--export-files-dired (items query scope)
  "Export file ITEMS into a `dired' buffer."
  (let ((files (cl-remove-if-not (lambda (f) (and (stringp f) (file-exists-p f)))
                                 (mapcar #'evoke-item-value items))))
    (if (null files)
        (evoke--export-tabulated items query scope)
      (dired (cons (format "*Evoke Files: %s*" (or query "all")) files)))))

(evoke-define-exporter file #'evoke--export-files-dired)
(evoke-define-exporter project-file #'evoke--export-files-dired)
(evoke-define-exporter grep-line #'evoke--export-grep-buffer)

;;;; Shared Jump Helpers

(defun evoke--jump-location (it &optional other-window)
  "Jump to buffer/file + line location described by IT's `:meta'."
  (let* ((m (evoke-item-meta it))
         (buf (plist-get m :buffer))
         (file (plist-get m :file))
         (ln (or (plist-get m :line) 1))
         (col (plist-get m :col)))
    (cond
     ((and (bufferp buf) (buffer-live-p buf))
      (if other-window (switch-to-buffer-other-window buf) (switch-to-buffer buf)))
     ((and (stringp file) (file-exists-p file))
      (if other-window (find-file-other-window file) (find-file file))))
    (goto-char (point-min))
    (forward-line (1- (max 1 ln)))
    (when (and (integerp col) (> col 1))
      (forward-char (min (1- col) (- (line-end-position) (point)))))
    (recenter)))

;;;; Built-in Category Actions

(evoke-define-actions default
  :primary ("Select" :key "RET"
            :fn (lambda (it) (message "%s" (or (evoke-item-title it) "")))
            :after 'close)
  :quick   (("Copy" :key "M-w"
             :fn (lambda (it)
                   (kill-new (format "%s" (or (evoke-item-title it) ""))))
             :after 'stay)))

(evoke-define-actions buffer
  :embark-map 'embark-buffer-map
  :primary ("Switch" :key "RET"
            :fn (lambda (it)
                  (let* ((v (evoke-item-value it))
                         (buf (if (bufferp v) v (and (stringp v) (get-buffer v)))))
                    (when (and (bufferp buf) (buffer-live-p buf))
                      (switch-to-buffer buf))))
            :after 'close)
  :quick   (("Split View" :key "C-j"
             :fn (lambda (it)
                   (let* ((v (evoke-item-value it))
                          (buf (if (bufferp v) v (and (stringp v) (get-buffer v)))))
                     (when (and (bufferp buf) (buffer-live-p buf))
                       (switch-to-buffer-other-window buf))))
             :after 'close)
            ("Copy Name" :key "M-w"
             :fn (lambda (it) (kill-new (or (evoke-item-title it) "")))
             :after 'stay)
            ("Kill" :key "M-d" :danger t
             :fn (lambda (it)
                   (let* ((v (evoke-item-value it))
                          (buf (if (bufferp v) v (and (stringp v) (get-buffer v)))))
                     (when (and (bufferp buf) (buffer-live-p buf))
                       (kill-buffer buf))))
             :after 'stay-refresh))
  :more    (("Save Buffer" :key "s"
             :fn (lambda (it)
                   (let* ((v (evoke-item-value it))
                          (buf (if (bufferp v) v (and (stringp v) (get-buffer v)))))
                     (when (and (bufferp buf) (buffer-live-p buf) (buffer-file-name buf))
                       (with-current-buffer buf (save-buffer)))))
             :after 'stay-refresh)
            ("Open File Dir" :key "d"
             :fn (lambda (it)
                   (let* ((v (evoke-item-value it))
                          (buf (if (bufferp v) v (and (stringp v) (get-buffer v))))
                          (f (and (bufferp buf) (buffer-live-p buf) (buffer-file-name buf))))
                     (when f (dired (file-name-directory f)))))
             :after 'close)))

(defun evoke--register-file-actions (cat)
  "Register standard file actions for category CAT."
  (evoke-register-actions
   cat
   :embark-map 'embark-file-map
   :primary (list "Open" :key "RET"
                  :fn (lambda (it)
                        (when-let* ((p (evoke-item-value it)))
                          (find-file p)))
                  :after 'close)
   :quick (list
           (list "Split View" :key "C-j"
                 :fn (lambda (it)
                       (when-let* ((p (evoke-item-value it)))
                         (find-file-other-window p)))
                 :after 'close)
           (list "Copy Path" :key "M-w"
                 :fn (lambda (it)
                       (when-let* ((p (evoke-item-value it)))
                         (kill-new p)))
                 :after 'stay)
           (list "Dired" :key "M-d"
                 :fn (lambda (it)
                       (when-let* ((p (evoke-item-value it)))
                         (dired-jump nil p)))
                 :after 'close))
   :more (list
          (list "Insert Path" :key "i"
                :fn (lambda (it)
                      (when-let* ((p (evoke-item-value it)))
                        (insert p)))
                :after 'close)
          (list "Open Read-Only" :key "r"
                :fn (lambda (it)
                      (when-let* ((p (evoke-item-value it)))
                        (find-file-read-only p)))
                :after 'close))))

(evoke--register-file-actions 'file)
(evoke--register-file-actions 'project-file)

(evoke-define-actions command
  :embark-map 'embark-command-map
  :primary ("Execute" :key "RET"
            :fn (lambda (it)
                  (let* ((v (evoke-item-value it))
                         (sym (if (symbolp v) v (and (stringp v) (intern-soft v)))))
                    (when (commandp sym)
                      (setq this-command sym)
                      (call-interactively sym))))
            :after 'close)
  :quick   (("Describe" :key "C-j"
             :fn (lambda (it)
                   (let* ((v (evoke-item-value it))
                          (sym (if (symbolp v) v (and (stringp v) (intern-soft v)))))
                     (when sym (describe-function sym))))
             :after 'close)
            ("Copy Name" :key "M-w"
             :fn (lambda (it) (kill-new (or (evoke-item-title it) "")))
             :after 'stay))
  :more    (("Goto Source" :key "g"
             :fn (lambda (it)
                   (let* ((v (evoke-item-value it))
                          (sym (if (symbolp v) v (and (stringp v) (intern-soft v)))))
                     (when sym (find-function sym))))
             :after 'close)))

(evoke-define-actions symbol
  :embark-map 'embark-symbol-map
  :primary ("Describe" :key "RET"
            :fn (lambda (it)
                  (let* ((v (evoke-item-value it))
                         (sym (if (symbolp v) v (and (stringp v) (intern-soft v)))))
                    (when sym (describe-symbol sym))))
            :after 'close)
  :quick   (("Goto Source" :key "C-j"
             :fn (lambda (it)
                   (let* ((v (evoke-item-value it))
                          (sym (if (symbolp v) v (and (stringp v) (intern-soft v)))))
                     (cond ((and sym (fboundp sym)) (find-function sym))
                           ((and sym (boundp sym)) (find-variable sym)))))
             :after 'close)
            ("Copy Name" :key "M-w"
             :fn (lambda (it) (kill-new (or (evoke-item-title it) "")))
             :after 'stay))
  :more    (("Insert Symbol" :key "i"
             :fn (lambda (it) (insert (or (evoke-item-title it) "")))
             :after 'close)))

(evoke-define-actions bookmark
  :embark-map 'embark-bookmark-map
  :primary ("Jump" :key "RET"
            :fn (lambda (it) (bookmark-jump (evoke-item-title it)))
            :after 'close)
  :quick   (("Split View" :key "C-j"
             :fn (lambda (it) (bookmark-jump-other-window (evoke-item-title it)))
             :after 'close)
            ("Copy Name" :key "M-w"
             :fn (lambda (it) (kill-new (evoke-item-title it)))
             :after 'stay)
            ("Delete" :key "M-d" :danger t
             :fn (lambda (it) (bookmark-delete (evoke-item-title it)))
             :after 'stay-refresh)))

(evoke-define-actions grep-line
  :primary ("Jump" :key "RET"
            :fn (lambda (it) (evoke--jump-location it nil))
            :after 'close)
  :quick   (("Split View" :key "C-j"
             :fn (lambda (it) (evoke--jump-location it t))
             :after 'close)
            ("Copy Line" :key "M-w"
             :fn (lambda (it)
                   (kill-new (or (plist-get (evoke-item-meta it) :text)
                                 (evoke-item-title it) "")))
             :after 'stay))
  :more    (("Copy File:Line" :key "l"
             :fn (lambda (it)
                   (let ((m (evoke-item-meta it)))
                     (kill-new (format "%s:%d"
                                       (or (plist-get m :file) "")
                                       (or (plist-get m :line) 1)))))
             :after 'stay)))

(evoke-define-actions kill-ring
  :primary ("Yank" :key "RET"
            :fn (lambda (it)
                  (let* ((m (evoke-item-meta it))
                         (img (plist-get m :image))
                         (txt (evoke-item-value it)))
                    (cond
                     ((and (stringp img) (file-exists-p img))
                      (insert (format "[[file:%s]]" img)))
                     ((stringp txt)
                      (insert txt)))))
            :after 'close)
  :quick   (("Copy Top" :key "M-w"
             :fn (lambda (it)
                   (when (stringp (evoke-item-value it))
                     (kill-new (evoke-item-value it))))
             :after 'stay)
            ("Remove" :key "M-d" :danger t
             :fn (lambda (it)
                   (when (stringp (evoke-item-value it))
                     (setq kill-ring (delete (evoke-item-value it) kill-ring))))
             :after 'stay-refresh))
  :more    (("Yank on New Line" :key "o"
             :fn (lambda (it)
                   (when (stringp (evoke-item-value it))
                     (end-of-line)
                     (newline)
                     (insert (evoke-item-value it))))
             :after 'close)))

(evoke-define-actions org-heading
  :primary ("Goto" :key "RET"
            :fn (lambda (it) (evoke--jump-location it nil))
            :after 'close)
  :quick   (("Split View" :key "C-j"
             :fn (lambda (it) (evoke--jump-location it t))
             :after 'close)
            ("Copy Title" :key "M-w"
             :fn (lambda (it) (kill-new (or (evoke-item-title it) "")))
             :after 'stay))
  :more    (("Insert Org Link" :key "i"
             :fn (lambda (it)
                   (let* ((m (evoke-item-meta it))
                          (f (plist-get m :file))
                          (ttl (evoke-item-title it)))
                     (insert (if f
                                 (format "[[file:%s::*%s][%s]]" f ttl ttl)
                               (format "[[*%s][%s]]" ttl ttl)))))
             :after 'close)))

(evoke-define-actions git-change
  :primary ("Open / Checkout" :key "RET"
            :fn (lambda (it)
                  (let* ((m (evoke-item-meta it))
                         (kind (plist-get m :kind))
                         (root (plist-get m :root))
                         (rel (plist-get m :rel))
                         (branch (plist-get m :branch)))
                    (cond
                     ((and (eq kind 'file) root rel)
                      (find-file (expand-file-name rel root)))
                     ((and (eq kind 'branch) root branch)
                      (let ((default-directory root))
                        (call-process "git" nil nil nil "checkout" branch)
                        (message "Checked out branch %s" branch))))))
            :after 'close)
  :quick   (("Split / Diff" :key "C-j"
             :fn (lambda (it)
                   (let* ((m (evoke-item-meta it))
                          (root (plist-get m :root))
                          (rel (plist-get m :rel)))
                     (when (and root rel)
                       (find-file-other-window (expand-file-name rel root)))))
             :after 'close)
            ("Stage" :key "M-s"
             :fn (lambda (it)
                   (let* ((m (evoke-item-meta it))
                          (root (plist-get m :root))
                          (rel (plist-get m :rel)))
                     (when (and (eq (plist-get m :kind) 'file) root rel)
                       (let ((default-directory root))
                         (call-process "git" nil nil nil "add" "--" rel)))))
             :after 'stay-refresh)
            ("Copy Name" :key "M-w"
             :fn (lambda (it) (kill-new (or (evoke-item-title it) "")))
             :after 'stay))
  :more    (("Unstage" :key "u"
             :fn (lambda (it)
                   (let* ((m (evoke-item-meta it))
                          (root (plist-get m :root))
                          (rel (plist-get m :rel)))
                     (when (and (eq (plist-get m :kind) 'file) root rel)
                       (let ((default-directory root))
                         (call-process "git" nil nil nil "reset" "HEAD" "--" rel)))))
             :after 'stay-refresh)))

(evoke-define-actions url
  :embark-map 'embark-url-map
  :primary ("Browse URL" :key "RET"
            :fn (lambda (it)
                  (let ((u (or (and (stringp (evoke-item-value it))
                                    (evoke-item-value it))
                               (evoke-item-title it))))
                    (when (stringp u) (browse-url u))))
            :after 'close)
  :quick   (("Copy URL" :key "M-w"
             :fn (lambda (it)
                   (kill-new (or (and (stringp (evoke-item-value it))
                                      (evoke-item-value it))
                                 (evoke-item-title it) "")))
             :after 'stay))
  :more    (("Insert URL" :key "i"
             :fn (lambda (it)
                   (insert (or (and (stringp (evoke-item-value it))
                                    (evoke-item-value it))
                               (evoke-item-title it) "")))
             :after 'close)))

(provide 'evoke-actions)
;;; evoke-actions.el ends here
