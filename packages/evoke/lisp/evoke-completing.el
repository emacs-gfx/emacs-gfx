;;; evoke-completing.el --- Transparent completing-read adapter for Evoke -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Thin adapter connecting Emacs's standard `completing-read-function' protocol
;; directly into Evoke's single unified session/UI/preview/action kernel:
;; - `evoke-completing-read': respects `completion-metadata' (`category',
;;   `annotation-function', `affixation-function', `group-function',
;;   `display-sort-function'), adapts between `rich' two-pane and `compact'
;;   single-pane layouts, supports `find-file' path-segment completion (`TAB',
;;   `DEL' dir-up, `~/', `//', `C-RET' raw submit), and nests cleanly via
;;   `egaf-popup-read' re-entrant stack.
;; - `evoke-completing-read-mode': optional global minor mode wiring
;;   `completing-read-function'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'evoke-core)
(require 'evoke-match)
(require 'evoke-session)
(require 'evoke-ui)
(require 'evoke-input)

(defvar evoke--completing-depth 0
  "Current nesting depth of active `evoke-completing-read' calls.")

(defvar evoke--completing-prev-fn nil
  "Saved `completing-read-function' restored on disabling the minor mode.")

(defun evoke--completing-normalize-category (cat)
  "Normalize Emacs completion metadata category CAT to an Evoke category."
  (pcase cat
    ('consult-location 'grep-line)
    ('consult-grep 'grep-line)
    ('function 'symbol)
    ('variable 'symbol)
    ('face 'symbol)
    ('imenu 'grep-line)
    (_ (or cat 'default))))

(defun evoke--completing-unwrap-all-completions (raw)
  "Convert `completion-all-completions' improper list RAW into a proper list."
  (let (out)
    (while (consp raw)
      (when (stringp (car raw))
        (push (car raw) out))
      (setq raw (cdr raw)))
    (nreverse out)))

(defun evoke--completing-strip-file-dir (query)
  "Return `(DIR-PREFIX . BASE-FILTER)' for path completion QUERY."
  (let* ((q (or query ""))
         (dir (file-name-directory q))
         (base (file-name-nondirectory q)))
    (cons (or dir "") (or base ""))))

(defun evoke--completing-make-items
    (cands query category meta path-mode-p dir-prefix)
  "Project candidate strings CANDS into `evoke-item' structs using META."
  (let* ((eff-cat (evoke--completing-normalize-category category))
         (aff-fn (completion-metadata-get meta 'affixation-function))
         (ann-fn (completion-metadata-get meta 'annotation-function))
         (grp-fn (completion-metadata-get meta 'group-function))
         (sort-fn (completion-metadata-get meta 'display-sort-function))
         (ordered (if (functionp sort-fn)
                      (or (ignore-errors (funcall sort-fn cands)) cands)
                    cands))
         (aff-tbl (when (functionp aff-fn)
                    (let ((h (make-hash-table :test #'equal))
                          (res (ignore-errors (funcall aff-fn ordered))))
                      (dolist (row res)
                        (when (consp row)
                          (puthash (car row) row h)))
                      h)))
         (out nil))
    (dolist (cand ordered)
      (when (stringp cand)
        (let* ((plain (substring-no-properties cand))
               (full-val (if (and path-mode-p dir-prefix (not (string-empty-p dir-prefix))
                                  (not (file-name-absolute-p plain))
                                  (not (string-prefix-p dir-prefix plain)))
                             (concat dir-prefix plain)
                           plain))
               (abs-path (when path-mode-p
                           (ignore-errors (expand-file-name full-val))))
               (aff (and aff-tbl (gethash cand aff-tbl)))
               (suffix (cond
                        ((and aff (stringp (nth 2 aff)))
                         (string-trim (substring-no-properties (nth 2 aff))))
                        ((functionp ann-fn)
                         (let ((a (ignore-errors (funcall ann-fn cand))))
                           (if (stringp a) (string-trim (substring-no-properties a)) "")))
                        (t "")))
               (grp (when (functionp grp-fn)
                      (let ((g (ignore-errors (funcall grp-fn cand nil))))
                        (and (stringp g) (substring-no-properties g)))))
               (dir-p (and path-mode-p (string-suffix-p "/" plain)))
               (badge (cond
                       (dir-p "Dir")
                       ((and (not (string-empty-p suffix)) (<= (length suffix) 18))
                        suffix)
                       ((eq eff-cat 'buffer) "Buffer")
                       ((eq eff-cat 'command) "Cmd")
                       (t "")))
               (subtitle (cond
                          ((and (not (string-empty-p suffix)) (> (length suffix) 18))
                           suffix)
                          ((and path-mode-p dir-prefix (not (string-empty-p dir-prefix)))
                           dir-prefix)
                          (t ""))))
          (push (evoke-item-create
                 :id (format "cr:%s" full-val)
                 :title plain
                 :subtitle subtitle
                 :category eff-cat
                 :source 'completing-read
                 :group grp
                 :value (if path-mode-p (or abs-path full-val) plain)
                 :match-text (if (string-empty-p subtitle) plain (concat plain " " subtitle))
                 :icon (when dir-p 'folder)
                 :badge badge
                 :meta (list :raw full-val :query query))
                out))))
    (nreverse out)))

(defun evoke--completing-build-adapter (collection predicate init-meta path-mode-p)
  "Build dynamic item collector `(lambda (query) -> items)' for COLLECTION."
  (let* ((static-p (and (not path-mode-p) (not (functionp collection))))
         (static-cands (when static-p
                         (ignore-errors (all-completions "" collection predicate))))
         (cat (completion-metadata-get init-meta 'category))
         (has-sort (functionp (completion-metadata-get init-meta 'display-sort-function))))
    (lambda (query)
      (let* ((q (or query ""))
             (meta (or (ignore-errors (completion-metadata q collection predicate))
                       init-meta))
             (cur-cat (or (completion-metadata-get meta 'category) cat)))
        (if path-mode-p
            (let* ((split (evoke--completing-strip-file-dir q))
                   (dir-prefix (car split))
                   (base-filter (cdr split))
                   (completion-ignore-case t)
                   (raw-all (ignore-errors
                              (all-completions dir-prefix collection predicate)))
                   (filtered (cl-remove-if (lambda (s) (member s '("./" "../")))
                                           raw-all))
                   (items (evoke--completing-make-items
                           filtered q cur-cat meta t dir-prefix)))
              (evoke-match-items items base-filter
                                 :match-mode 'emacs :frecency-p t))
          (let* ((cands (if static-p
                            static-cands
                          (let ((completion-ignore-case t))
                            (or (evoke--completing-unwrap-all-completions
                                 (ignore-errors
                                   (completion-all-completions
                                    q collection predicate (length q))))
                                (ignore-errors
                                  (all-completions "" collection predicate))))))
                 (items (evoke--completing-make-items
                         cands q cur-cat meta nil nil)))
            (if static-p
                (evoke-match-items items q :match-mode 'emacs
                                   :frecency-p (not has-sort))
              (evoke-match-items items q
                                 :match-mode (if (functionp collection) 'passthrough 'emacs)
                                 :frecency-p (not has-sort)))))))))

(defun evoke--completing-path-complete (collection predicate session)
  "Complete directory or longest common prefix on `TAB' in path mode."
  (let* ((q (or (evoke-session-query session) ""))
         (sel (evoke--session-selected-item session))
         (sel-raw (and sel (plist-get (evoke-item-meta sel) :raw)))
         (tried (ignore-errors (try-completion q collection predicate))))
    (cond
     ((and (stringp tried) (> (length tried) (length q)))
      (evoke--session-set-query-text session tried)
      (evoke--session-on-query-change session tried))
     ((and (stringp sel-raw) (string-suffix-p "/" sel-raw)
           (not (equal sel-raw q)))
      (evoke--session-set-query-text session sel-raw)
      (evoke--session-on-query-change session sel-raw))
     ((and (stringp sel-raw) (not (equal sel-raw q)))
      (evoke--session-set-query-text session sel-raw)
      (evoke--session-on-query-change session sel-raw)))))

(defun evoke--completing-path-up (session)
  "Delete one directory segment on `DEL' when query ends with `/'."
  (let ((q (or (evoke-session-query session) "")))
    (when (and (> (length q) 1) (string-suffix-p "/" q))
      (let* ((trimmed (substring q 0 (1- (length q))))
             (parent (file-name-directory trimmed)))
        (evoke--session-set-query-text session (or parent ""))
        (evoke--session-on-query-change session (or parent ""))
        t))))

(defun evoke--completing-record-hist (hist val)
  "Append returned VAL into Emacs history spec HIST when applicable."
  (let ((sym (cond ((and (symbolp hist) (not (memq hist '(nil t)))) hist)
                   ((and (consp hist) (symbolp (car hist))) (car hist))
                   (t nil))))
    (when (and sym (stringp val) (not (string-empty-p val)))
      (let ((cur (and (boundp sym) (symbol-value sym))))
        (when (listp cur)
          (set sym (cons val (delete val cur))))))))

(defun evoke--completing-bypass-p (collection require-match)
  "Return non-nil when `evoke-completing-read' should pass through to minibuffer."
  (or (and (not (eq egfx-default-backend 'mock))
           (or noninteractive (not (display-graphic-p))))
      (memq this-command evoke-completing-read-exclude-commands)
      (>= evoke--completing-depth evoke-completing-read-max-depth)
      (and (null collection) (null require-match))))

(defun evoke-completing-read
    (prompt collection &optional predicate require-match initial-input hist def
            inherit-input-method)
  "GPU-accelerated `completing-read-function' backed by Evoke's unified kernel.
PROMPT, COLLECTION, PREDICATE, REQUIRE-MATCH, INITIAL-INPUT, HIST, DEF,
and INHERIT-INPUT-METHOD follow standard Emacs `completing-read' semantics."
  (if (evoke--completing-bypass-p collection require-match)
      (completing-read-default
       prompt collection predicate require-match initial-input hist def
       inherit-input-method)
    (let* ((evoke--completing-depth (1+ evoke--completing-depth))
           (init-str (cond ((stringp initial-input) initial-input)
                           ((consp initial-input) (or (car initial-input) ""))
                           (t "")))
           (init-meta (ignore-errors (completion-metadata init-str collection predicate)))
           (raw-cat (completion-metadata-get init-meta 'category))
           (eff-cat (evoke--completing-normalize-category raw-cat))
           (path-mode-p (memq raw-cat '(file project-file)))
           (rich-p (evoke-has-rich-previewer-p eff-cat))
           (layout (if rich-p 'rich 'compact))
           (w (if rich-p evoke-default-width evoke-compact-width))
           (h (if rich-p evoke-default-height evoke-compact-height))
           (win (selected-window))
           (buf (window-buffer win))
           (parent (window-frame win))
           (pop-name (intern (format "evoke-cr-%d" evoke--completing-depth)))
           (adapter (evoke--completing-build-adapter
                     collection predicate init-meta path-mode-p))
           (session (evoke--session-make
                     :id (cl-incf evoke--session-seq)
                     :name pop-name
                     :profile (or this-command 'completing-read)
                     :mode 'completing
                     :outcome 'return
                     :prompt (or prompt "Select:")
                     :caller-buffer buf
                     :caller-window win
                     :parent-frame parent
                     :dynamic-items-fn adapter
                     :path-mode-p path-mode-p
                     :path-complete-fn
                     (when path-mode-p
                       (lambda (s) (evoke--completing-path-complete collection predicate s)))
                     :path-up-fn (when path-mode-p #'evoke--completing-path-up)
                     :require-match require-match
                     :default-value def
                     :query init-str
                     :layout-mode layout)))
      (evoke--session-rebuild-sections session)
      (let ((result
             (unwind-protect
                 (progn
                   (push session evoke--session-stack)
                   ;; Prime initial items before first paint so frame 1 is populated.
                   (evoke--session-recompute-visible session nil)
                   (egaf-popup-read
                    :name pop-name
                    :parent-frame parent
                    :anchor-window win
                    :width w
                    :height h
                    :placement evoke-placement
                    :palette evoke-default-palette
                    :backend (when (eq egfx-default-backend 'mock) 'mock)
                    :state (list :rev 0 :query init-str)
                    :input-id 'evoke-search-input
                    :on-self-insert (lambda (ch) (evoke--input-self-insert session ch))
                    :keymap (lambda (_app pop)
                              (setf (evoke-session-popup session) pop)
                              (evoke--session-schedule-preview session)
                              (evoke--input-build-keymap session))
                    :render (lambda (app st vw vh)
                              (evoke--ui-render session app st vw vh))
                    :on-close (lambda (_pop _aborted)
                                (evoke--session-cleanup session))))
               (evoke--session-cleanup session))))
        (evoke--completing-record-hist hist result)
        result))))

(define-minor-mode evoke-completing-read-mode
  "Global minor mode routing `completing-read' through Evoke's GPU popup."
  :global t
  :group 'evoke
  (if evoke-completing-read-mode
      (progn
        (unless (eq completing-read-function #'evoke-completing-read)
          (setq evoke--completing-prev-fn completing-read-function))
        (setq completing-read-function #'evoke-completing-read))
    (when (eq completing-read-function #'evoke-completing-read)
      (setq completing-read-function
            (or evoke--completing-prev-fn #'completing-read-default)))))

(provide 'evoke-completing)
;;; evoke-completing.el ends here
