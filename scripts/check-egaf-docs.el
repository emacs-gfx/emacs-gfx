;;; check-egaf-docs.el --- Verify EGAF Markdown docs against live Public API -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Mechanical drift gate for EGAF documentation (`docs/building-egaf-apps.md',
;; `packages/egaf/README.md', and `apps/egaf-monitor/README.md'):
;; 1. Parses the live Public API inventory from `packages/egaf/egaf.el'.
;; 2. Verifies 1:1 set equality between `egaf-defapp'/`egaf-app-open' live
;;    `&key' parameters and the `Supported Shell Keywords' table in
;;    `docs/building-egaf-apps.md'.
;; 3. Verifies every backticked `egaf-*' symbol across Markdown docs exists in
;;    `egaf.el''s Public API (or is a loaded subfeature / bound internal sym).
;; 4. Byte-compiles (`byte-compile-error-on-warn') and headlessly mounts every
;;    complete ```elisp block, and validates AST call heads & `&key' arguments
;;    of partial `...' snippets against live function arglists.

;;; Code:

(require 'cl-lib)
(require 'bytecomp)
(require 'help-fns)
(require 'subr-x)
(require 'egfx)
(require 'egaf)

(defun egaf-doccheck--repo-root ()
  "Locate monorepo root containing `workspace.json'."
  (let* ((egaf-lib (or (locate-library "egaf") default-directory))
         (root (locate-dominating-file egaf-lib "workspace.json")))
    (unless root
      (error "check-egaf-docs: could not locate workspace.json from %s" egaf-lib))
    (expand-file-name root)))

(defun egaf-doccheck--public-symbols (egaf-entry)
  "Parse declared public symbols hash-table from EGAF-ENTRY Commentary."
  (let ((tbl (make-hash-table :test #'eq)))
    (puthash 'egaf t tbl)
    (with-temp-buffer
      (insert-file-contents egaf-entry)
      (goto-char (point-min))
      (let ((end (save-excursion (search-forward ";;; Code:"))))
        (while (re-search-forward
                "^;; \\(?:Function\\|Macro\\|Variable\\|Hook\\|Error\\): \\([^ ()\n]+\\)"
                end t)
          (puthash (intern (match-string 1)) t tbl))))
    tbl))

(defun egaf-doccheck--arglist-keywords (fn-sym)
  "Return `(POS-COUNT . ALLOWED-KEYWORDS)' for FN-SYM, or nil if open."
  (let* ((comp-impl (intern-soft (format "%s--egaf-render" fn-sym)))
         (target (if (and comp-impl (fboundp comp-impl)) comp-impl fn-sym))
         (usage-str (and (fboundp target)
                         (car-safe (help-split-fundoc (documentation target t) target))))
         (arglist (cond
                   ((and (stringp usage-str) (string-prefix-p "(" usage-str))
                    (cdr-safe (ignore-errors (read usage-str))))
                   ((fboundp target)
                    (help-function-arglist target t)))))
    (when (and (listp arglist) (memq '&key arglist))
      (let ((pos-count (cl-position '&key arglist))
            (after (cdr (memq '&key arglist)))
            (allow-other (memq '&allow-other-keys arglist))
            (kws nil))
        ;; `egaf-defcomponent' appends `&allow-other-keys' internally for `:children';
        ;; treat component renderers without `&rest' as strict on declared keys + `:key'/`:id'/`:children'.
        (when (and allow-other (not comp-impl))
          (setq after nil))
        (when after
          (dolist (spec after)
            (unless (memq spec '(&optional &rest &allow-other-keys &aux))
              (let* ((var (if (consp spec) (car spec) spec))
                     (kw-name (if (consp var)
                                  (intern (downcase (symbol-name (car var))))
                                (intern (concat ":" (downcase (symbol-name var)))))))
                (push kw-name kws))))
          (when comp-impl
            (dolist (extra '(:key :id :children :slots))
              (cl-pushnew extra kws)))
          (cons (or pos-count 0) kws))))))

(defun egaf-doccheck--check-shell-keyword-table (md-file)
  "Verify `Supported Shell Keywords' table in MD-FILE matches `egaf-app-open'."
  (let* ((info (egaf-doccheck--arglist-keywords 'egaf-app-open))
         (live-kws (cl-sort (copy-sequence (cons :doc (cdr info)))
                            #'string< :key #'symbol-name))
         (doc-kws nil))
    (with-temp-buffer
      (insert-file-contents md-file)
      (goto-char (point-min))
      (unless (search-forward "### Supported Shell Keywords" nil t)
        (error "%s: missing `### Supported Shell Keywords' section" md-file))
      (let ((sec-end (save-excursion
                       (if (re-search-forward "^###? " nil t)
                           (point)
                         (point-max)))))
        (while (re-search-forward "^| \\([^|\n]+\\) |" sec-end t)
          (let ((col1 (match-string 1)))
            (save-match-data
              (let ((pos 0))
                (while (string-match "`:\\([a-z0-9-]+\\)`" col1 pos)
                  (cl-pushnew (intern (concat ":" (match-string 1 col1))) doc-kws)
                  (setq pos (match-end 0)))))))))
    (setq doc-kws (cl-sort doc-kws #'string< :key #'symbol-name))
    (let ((missing (cl-set-difference live-kws doc-kws))
          (stale (cl-set-difference doc-kws live-kws)))
      (when (or missing stale)
        (error "%s: `Supported Shell Keywords' drift! missing=%S stale=%S"
               (file-name-nondirectory md-file) missing stale)))))

(defun egaf-doccheck--ignored-sym-name-p (name)
  "Return non-nil when `egaf-*' token NAME is an app slug, ID, or file stem."
  (or (string-prefix-p "egaf-monitor" name)
      (string-prefix-p "egaf-ncm" name)
      (string-prefix-p "egaf-podcast" name)
      (string-prefix-p "egaf-market" name)
      (string-prefix-p "egaf-telegram" name)
      (string-prefix-p "egaf-mesh" name)
      (string-prefix-p "egaf-web" name)
      (string-prefix-p "egaf-notes" name)
      (string-prefix-p "egaf-sample" name)
      (string-prefix-p "egaf-verify" name)
      (string-prefix-p "egaf-rt-" name)
      (string-prefix-p "egaf-proc-" name)
      (string-prefix-p "egaf-confirm-" name)
      (string-prefix-p "egaf-search-" name)
      (member name '("egaf-app" "egaf-node" "egaf-lbox" "egaf-store"
                     "egaf-sidebar" "egaf-textarea" "egaf-table" "egaf-tbl"
                     "egaf-toolbar" "egaf-scope-bar" "egaf-statusbar"
                     "egaf-data-table" "egaf-chart"
                     "egaf-object" "egaf-collection" "egaf-item-id"
                     "egaf-on-activate" "egaf-role" "egaf-field" "egaf-pane"
                     "egaf-dom"))))

(defun egaf-doccheck--check-inline-symbols (md-file pub-tbl)
  "Verify every backticked `egaf-*' symbol in MD-FILE against PUB-TBL."
  (with-temp-buffer
    (insert-file-contents md-file)
    ;; Strip fenced code blocks first (checked separately by AST/bytecomp).
    (goto-char (point-min))
    (while (re-search-forward "^```[^\n]*\n\\(?:.*\n\\)*?```" nil t)
      (replace-match ""))
    (goto-char (point-min))
    (while (re-search-forward "`\\([^`\n]+\\)`" nil t)
      (let ((span (match-string 1))
            (pos 0))
        (unless (or (string-match-p "\\.\\(el\\|elc\\|tar\\|md\\)\\b" span)
                    (string-match-p "\\*" span)
                    (string-match-p "{" span)
                    (string-prefix-p "--egaf-" span)
                    (string-prefix-p "M-x " span))
          (while (string-match "\\begaf--?[a-z0-9-]+" span pos)
            (let* ((tok (match-string 0 span))
                   (after-idx (match-end 0))
                   (prev-ch (and (> (match-beginning 0) 0)
                                 (aref span (1- (match-beginning 0)))))
                   (next-ch (and (< after-idx (length span))
                                 (aref span after-idx))))
              (setq pos after-idx)
              (unless (or (eq prev-ch ?-)
                          (eq prev-ch ?/)
                          (eq next-ch ?*)
                          (eq next-ch ?/)
                          (string-suffix-p "-" tok)
                          (egaf-doccheck--ignored-sym-name-p tok))
                (let ((sym (intern tok)))
                  (if (string-match-p "--" tok)
                      (unless (or (fboundp sym) (boundp sym))
                        (error "%s: backticked internal symbol `%s' does not exist"
                               (file-name-nondirectory md-file) tok))
                    (unless (or (gethash sym pub-tbl)
                                (featurep sym))
                      (error "%s: backticked symbol `%s' is not in egaf.el Public API"
                             (file-name-nondirectory md-file) tok))))))))))))

(defconst egaf-doccheck--reserved-text-ui-keys
  '("<left>" "<right>" "<up>" "<down>"
    "C-b" "C-f" "C-p" "C-n" "C-a" "C-e"
    "<home>" "<end>" "M-<" "M->"
    "C-v" "M-v" "<next>" "<prior>" "C-l" "q")
  "Native Emacs text-UI keys that app `:shortcuts' must not hijack.")

(defun egaf-doccheck--extract-shortcut-keys (form)
  "Return list of string keys bound inside shortcut alist FORM."
  (let ((keys nil))
    (cl-labels
        ((walk (f)
           (when (consp f)
             (cond
              ((and (eq (car f) 'cons) (stringp (cadr f)))
               (push (cadr f) keys))
              ((and (eq (car f) 'quote) (consp (cadr f)))
               (dolist (pair (cadr f))
                 (when (and (consp pair) (stringp (car pair)))
                   (push (car pair) keys))))
              (t
               (dolist (item f)
                 (when (consp item) (walk item))))))))
      (walk form))
    (nreverse keys)))

(defun egaf-doccheck--check-shortcuts-form (form label)
  "Assert shortcut alist FORM under LABEL does not hijack reserved Emacs keys."
  (dolist (k (egaf-doccheck--extract-shortcut-keys form))
    (when (member k egaf-doccheck--reserved-text-ui-keys)
      (error "%s: `:shortcuts' hijacks native Emacs key `%s' (use `:on-escape' for `q' or non-motion keys like `['/`]')"
             label k))))

(defun egaf-doccheck--egaf-app-dirs (root)
  "Return sorted `apps/*' directories in ROOT whose entry declares `egaf'."
  (let ((out nil))
    (dolist (dir (file-expand-wildcards (expand-file-name "apps/*" root)))
      (when (file-directory-p dir)
        (let* ((slug (file-name-nondirectory (directory-file-name dir)))
               (entry (expand-file-name (concat slug ".el") dir)))
          (when (and (not (string-prefix-p "egfx-" slug))
                     (file-readable-p entry))
            (with-temp-buffer
              (insert-file-contents entry nil 0 2048)
              (goto-char (point-min))
              (when (or (string-prefix-p "egaf-" slug)
                        (re-search-forward "Package-Requires:.*(\\s-*egaf\\b" nil t))
                (push dir out)))))))
    (sort out #'string<)))

(defun egaf-doccheck--check-app-shortcuts (root)
  "Scan all EGAF `apps/*/*.el' `:shortcuts' definitions for reserved Emacs keys."
  (let ((checked 0))
    (dolist (dir (egaf-doccheck--egaf-app-dirs root))
      (dolist (file (file-expand-wildcards (expand-file-name "*.el" dir)))
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (let ((defuns (make-hash-table :test #'eq))
              (apps nil))
          (condition-case nil
              (while t
                (let ((f (read (current-buffer))))
                  (when (consp f)
                    (cond
                     ((and (eq (car f) 'defun) (symbolp (cadr f)))
                      (puthash (cadr f) f defuns))
                     ((eq (car f) 'egaf-defapp)
                      (push f apps))))))
            (end-of-file nil))
          (dolist (app-form apps)
            (setq checked (1+ checked))
            (let ((p (cddr app-form)))
              (while (and (consp p) (keywordp (car p)))
                (when (eq (car p) :shortcuts)
                  (let* ((val (cadr p))
                         (src (if (and (consp val) (symbolp (car val))
                                       (gethash (car val) defuns))
                                  (gethash (car val) defuns)
                                val)))
                    (egaf-doccheck--check-shortcuts-form
                     src (format "%s (%s)" (file-name-nondirectory file) (cadr app-form)))))
                (setq p (cddr p)))))))))
    checked))

(defun egaf-doccheck--collect-keymap-leaves (km &optional prefix-vec acc)
  "Collect `(NORM-KEY . BINDING)' pairs for all non-menu leaf bindings in KM."
  (let ((tbl (or acc (make-hash-table :test #'equal)))
        (pfx (or prefix-vec [])))
    (when (keymapp km)
      (map-keymap
       (lambda (ev def)
         (unless (memq ev '(menu-bar tool-bar tab-bar mode-line header-line
                            vertical-line vertical-scroll-bar horizontal-scroll-bar))
           (let ((full (vconcat pfx (vector ev))))
             (cond
              ((keymapp def)
               (egaf-doccheck--collect-keymap-leaves def full tbl))
              ((and def (not (integerp def)))
               (let ((desc (key-description full)))
                 (unless (gethash desc tbl)
                   (puthash desc def tbl))))))))
       km))
    tbl))

(defun egaf-doccheck--norm-key (kstr label)
  "Normalize key string KSTR under LABEL to canonical `key-description'."
  (unless (and (stringp kstr) (not (string-empty-p (string-trim kstr))))
    (error "%s: empty or non-string key `%S'" label kstr))
  (let ((vec (condition-case err
                 (kbd kstr)
               (error (error "%s: invalid key `%S': %S" label kstr err)))))
    (when (= (length vec) 0)
      (error "%s: key `%S' expands to empty vector" label kstr))
    (key-description vec)))

(defun egaf-doccheck--alias-covered-p (nk disp-by-key act-by-key)
  "Return non-nil if buffer key NK is an intentional ergonomic alias in DISP-BY-KEY."
  (or (member nk '("?" "RET" "<return>"))
      (and (equal nk "+") (gethash "=" disp-by-key))
      (and (equal nk "<") (gethash "{" disp-by-key))
      (and (equal nk ">") (gethash "}" disp-by-key))
      (and (equal nk "<f10>") (gethash "<f9>" disp-by-key))
      (and (equal nk "C-,")
           (or (gethash "," disp-by-key)
               (gethash "S" disp-by-key)))
      (and (equal nk "S")
           (when-let* ((dent (gethash "," disp-by-key))
                       (aent (gethash "S" act-by-key)))
             (and (plist-get dent :is-act)
                  (eq (plist-get dent :act) (plist-get aent :id)))))
      (and (member nk '("j" "k"))
           (when-let* ((aent (gethash nk act-by-key)))
             (memq (plist-get aent :id) '(:list-next :list-prev))))))

(defun egaf-doccheck--check-app-transients (root)
  "Enforce 1:1 bidirectional keybinding parity between main UI and `?` panels."
  (let ((checked 0)
        (load-prefer-newer t))
    (dolist (dir (egaf-doccheck--egaf-app-dirs root))
      (let* ((slug (file-name-nondirectory (directory-file-name dir)))
             (app-sym (intern slug)))
        (require app-sym)
        (let* ((spec (gethash app-sym egaf--app-specs))
               (tr (gethash app-sym egaf--app-transients)))
          (unless spec
            (error "%s: `%s' did not register an `egaf-defapp' spec" slug app-sym))
          (unless (plist-get spec :side)
            (setq checked (1+ checked))
            (unless tr
              (error "%s: primary EGAF app `%s' must define a GPU `?` command panel via `egaf-ui-define-transient'"
                     slug app-sym))
            (let* ((panel-sym (plist-get tr :panel))
                   (rows (plist-get tr :rows))
                   (km-fn (plist-get spec :keymap))
                   (user-km (egaf--resolve-user-keymap
                             (and (functionp km-fn) (funcall km-fn))))
                   (act-fn (plist-get spec :actions))
                   (act-specs (delq nil (mapcar #'egaf--parse-action-spec
                                                (and (functionp act-fn) (funcall act-fn)))))
                   (sc-fn (plist-get spec :shortcuts))
                   (sc-pairs (and (functionp sc-fn) (funcall sc-fn)))
                   (user-by-key (egaf-doccheck--collect-keymap-leaves user-km))
                   (act-by-key (make-hash-table :test #'equal))
                   (sc-by-key (make-hash-table :test #'equal))
                   (disp-by-key (make-hash-table :test #'equal)))
              (unless (commandp panel-sym)
                (error "%s: transient panel `%s' is not an interactive command"
                       slug panel-sym))
              ;; 1. Collect `:actions' `:keys' and detect duplicate action bindings.
              (dolist (ent act-specs)
                (when-let* ((ks (plist-get ent :keys)))
                  (dolist (kstr (if (listp ks) ks (list ks)))
                    (when (and (stringp kstr) (not (string-empty-p kstr)))
                      (let ((nk (egaf-doccheck--norm-key
                                 kstr (format "%s (:actions %s)" slug (plist-get ent :id)))))
                        (when-let* ((prev (gethash nk act-by-key)))
                          (unless (eq (plist-get prev :id) (plist-get ent :id))
                            (error "%s: duplicate key `%s' in `:actions' (`%s' vs `%s')"
                                   slug nk (plist-get prev :id) (plist-get ent :id))))
                        (puthash nk ent act-by-key))))))
              ;; 2. Collect `:shortcuts' and detect duplicate/shadowed keys.
              (dolist (pair sc-pairs)
                (when (and (consp pair) (stringp (car pair)))
                  (let ((nk (egaf-doccheck--norm-key
                             (car pair) (format "%s (:shortcuts)" slug))))
                    (when (gethash nk act-by-key)
                      (error "%s: key `%s' is bound in both `:actions' (`%s') and `:shortcuts' (keep one canonical source)"
                             slug nk (plist-get (gethash nk act-by-key) :id)))
                    (puthash nk (cdr pair) sc-by-key))))
              ;; 3. Parse `egaf-ui-define-transient' rows: ban duplicates & reserved Emacs keys.
              (dolist (row rows)
                (dolist (grp row)
                  (dolist (it (cdr grp))
                    (when (consp it)
                      (let* ((raw-k (nth 0 it))
                             (lbl (nth 1 it))
                             (nk (egaf-doccheck--norm-key
                                  raw-k (format "%s (%s)" slug panel-sym)))
                             (rest (nthcdr 2 it))
                             (is-act (eq (car rest) :action))
                             (act (when is-act (egaf--norm-id (cadr rest))))
                             (raw-cmd (unless is-act (car rest)))
                             (cmd (if (and (consp raw-cmd)
                                           (memq (car raw-cmd) '(function quote)))
                                      (cadr raw-cmd)
                                    raw-cmd)))
                        (when (or (member raw-k egaf-doccheck--reserved-text-ui-keys)
                                  (member nk egaf-doccheck--reserved-text-ui-keys))
                          (error "%s (%s): hijacks reserved Emacs motion/quit key `%s'"
                                 slug panel-sym raw-k))
                        (when-let* ((prev (gethash nk disp-by-key)))
                          (error "%s (%s): duplicate key `%s' (`%s' vs `%s')"
                                 slug panel-sym nk (plist-get prev :label) lbl))
                        (puthash nk (list :key raw-k :norm nk :label lbl
                                          :is-act is-act :act act :cmd cmd)
                                 disp-by-key))))))
              ;; 4. Verify zero conflict between `?` panel and buffer keymaps!
              (maphash
               (lambda (nk dit)
                 (let ((is-act (plist-get dit :is-act))
                       (d-act (plist-get dit :act))
                       (d-cmd (plist-get dit :cmd))
                       (u-cmd (gethash nk user-by-key))
                       (a-ent (gethash nk act-by-key))
                       (s-fn (gethash nk sc-by-key)))
                   ;; `j'/`k' in dispatch must not silently clobber `egaf-mode-map' row nav.
                   (when (and (member nk '("j" "k")) (null a-ent) (null s-fn))
                     (error "%s (%s): key `%s' (`%s') conflicts with `egaf-mode-map' row navigation"
                            slug panel-sym nk (plist-get dit :label)))
                   ;; If `:actions' binds `nk', dispatch MUST invoke that exact `:action'.
                   (when a-ent
                     (unless (and is-act (eq d-act (plist-get a-ent :id)))
                       (error "%s (%s): key `%s' is bound to `:action %s' in main UI, but `%s' in `?` panel"
                              slug panel-sym nk (plist-get a-ent :id)
                              (if is-act d-act d-cmd))))
                   ;; If `:shortcuts' binds `nk', dispatch MUST route via `:action' (never a divergent raw cmd).
                   (when (and s-fn (not is-act))
                     (error "%s (%s): key `%s' is bound in `:shortcuts' in main UI, but raw command `%S' in `?` panel (use `:actions' + `:action' to unify)"
                            slug panel-sym nk d-cmd))
                   ;; If `<app>-map' binds `nk', it must match dispatch!
                   (when u-cmd
                     (cond
                      ((not is-act)
                       (unless (equal u-cmd d-cmd)
                         (error "%s (%s): key `%s' is bound to `%S' in `%s-map', but `%S' in `?` panel"
                                slug panel-sym nk u-cmd slug d-cmd)))
                      ((null a-ent)
                       (error "%s (%s): key `%s' is bound to `%S' in `%s-map', shadowing `:action %s' in `?` panel"
                              slug panel-sym nk u-cmd slug d-act))))))
               disp-by-key)
              ;; 5. Verify every buffer shortcut / action key / map key appears in `?` panel!
              (maphash
               (lambda (nk u-cmd)
                 (unless (or (gethash nk disp-by-key)
                             (egaf-doccheck--alias-covered-p nk disp-by-key act-by-key))
                   (error "%s: `%s-map' key `%s' (`%S') is missing from `%s'"
                          slug slug nk u-cmd panel-sym)))
               user-by-key)
              (maphash
               (lambda (nk a-ent)
                 (unless (or (gethash nk disp-by-key)
                             (egaf-doccheck--alias-covered-p nk disp-by-key act-by-key))
                   (error "%s: `:actions' key `%s' (`%s') is missing from `%s'"
                          slug nk (plist-get a-ent :id) panel-sym)))
               act-by-key)
              (maphash
               (lambda (nk _fn)
                 (unless (or (gethash nk disp-by-key)
                             (egaf-doccheck--alias-covered-p nk disp-by-key act-by-key))
                   (error "%s: `:shortcuts' key `%s' is missing from `%s'"
                          slug nk panel-sym)))
               sc-by-key)
              ;; 6. Verify live buffer keymap composition binds `?` and every dispatch key!
              (with-temp-buffer
                (egaf-mode)
                (let ((dummy (egaf--app-make
                              :name app-sym
                              :buffer (current-buffer)
                              :keymap user-km
                              :shortcuts sc-pairs
                              :action-table (make-hash-table :test #'eq)
                              :query-table (make-hash-table :test #'eq))))
                  (egaf--install-actions-on-app dummy act-specs nil)
                  (egaf--install-app-keymaps (current-buffer) dummy)
                  (let ((q-cmd (lookup-key (current-local-map) (kbd "?"))))
                    (unless (eq q-cmd panel-sym)
                      (error "%s: `?` in buffer resolves to `%S' instead of `%s'"
                             slug q-cmd panel-sym)))
                  (maphash
                   (lambda (nk dit)
                     (let* ((vec (kbd (plist-get dit :key)))
                            (b (lookup-key (current-local-map) vec)))
                       (unless (and b (not (integerp b)))
                         (error "%s: `%s' key `%s' (`%s') is unbound in main buffer"
                                slug panel-sym nk (plist-get dit :label)))))
                   disp-by-key))))))))
    checked))

(defun egaf-doccheck--form-clears-mode-line-p (form)
  "Return offending subform if FORM clears `mode-line-format' on an app buffer."
  (when (consp form)
    (let ((head (car form)))
      (cond
       ((memq head '(setq setq-local))
        (let ((pairs (cdr form))
              (hit nil))
          (while (and (consp pairs) (consp (cdr pairs)) (not hit))
            (when (and (eq (car pairs) 'mode-line-format)
                       (null (cadr pairs)))
              (setq hit form))
            (setq pairs (cddr pairs)))
          hit))
       ((and (eq head 'set-window-parameter)
             (equal (nth 2 form) ''mode-line-format)
             (equal (nth 3 form) ''none))
        form)
       ((eq head 'quote) nil)
       (t
        (let ((tail (cdr form))
              (hit nil))
          (while (and (consp tail) (not hit))
            (setq hit (egaf-doccheck--form-clears-mode-line-p (car tail)))
            (setq tail (cdr tail)))
          hit))))))

(defconst egaf-doccheck--banned-appearance-regexps
  '(("\\b\\(?:SimSun\\|SimHei\\|STKaiti\\|Kaiti SC\\|Hiragino Maru Gothic\\)\\b"
     . "banned legacy print/bitmap font fallback (use curated screen fonts in `egaf-typography-presets')")
    ("\"[^\"\n]*宿主[^\"\n]*\""
     . "legacy `宿主' UI label (use `原生' / `原生（跟随 Emacs）' via `egaf-theme-label')")
    (":prefix[ \t\n]+\"字[ \t]*\""
     . "legacy text prefix `\"字\"' on typography button (use `:icon 'typography')"))
  "Banned appearance & typography anti-patterns in EGAF framework/app sources.")

(defun egaf-doccheck--check-app-appearance (root)
  "Enforce `:palette' + `:typography' on all EGAF apps and ban legacy font/UI strings."
  (let ((app-count 0)
        (sources (append
                  (file-expand-wildcards (expand-file-name "packages/egaf/*.el" root))
                  (file-expand-wildcards (expand-file-name "packages/egaf/lisp/*.el" root))
                  (cl-loop for dir in (egaf-doccheck--egaf-app-dirs root)
                           append (append
                                   (file-expand-wildcards (expand-file-name "*.el" dir))
                                   (file-expand-wildcards (expand-file-name "lisp/*.el" dir)))))))
    ;; 1. Every `egaf-defapp' in `apps/*' must wire both `:palette' and `:typography'.
    (dolist (dir (egaf-doccheck--egaf-app-dirs root))
      (dolist (file (file-expand-wildcards (expand-file-name "*.el" dir)))
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (condition-case nil
              (while t
                (let ((f (read (current-buffer))))
                  (when (and (consp f) (eq (car f) 'egaf-defapp) (symbolp (cadr f)))
                    (setq app-count (1+ app-count))
                    (let ((props (cddr f)))
                      (unless (plist-member props :palette)
                        (error "%s: `egaf-defapp' `%s' must declare `:palette'"
                               (file-name-nondirectory file) (cadr f)))
                      (unless (plist-member props :typography)
                        (error "%s: `egaf-defapp' `%s' must declare `:typography'"
                               (file-name-nondirectory file) (cadr f)))))))
            (end-of-file nil)))))
    ;; 2. No framework or app `.el' file may use banned fonts, `"宿主"', or `:prefix "字"'.
    (dolist (file sources)
      (with-temp-buffer
        (insert-file-contents file)
        (dolist (rule egaf-doccheck--banned-appearance-regexps)
          (goto-char (point-min))
          (while (re-search-forward (car rule) nil t)
            (let ((p (match-beginning 0)))
              (unless (nth 4 (syntax-ppss p)) ;; ignore comments
                (error "%s:%d: %s: %s"
                       (file-relative-name file root)
                       (line-number-at-pos p)
                       (cdr rule)
                       (match-string 0))))))))
    app-count))

(defun egaf-doccheck--check-app-mode-lines (root)
  "Enforce that all EGAF applications preserve Emacs `mode-line-format'."
  (let ((sources (append
                  (cl-loop for dir in (egaf-doccheck--egaf-app-dirs root)
                           append (append
                                   (file-expand-wildcards (expand-file-name "*.el" dir))
                                   (file-expand-wildcards (expand-file-name "lisp/*.el" dir))))
                  (file-expand-wildcards (expand-file-name "games/egfx-arcade/*.el" root))
                  (file-expand-wildcards (expand-file-name "games/egfx-arcade/lisp/*.el" root))))
        (checked-files 0))
    (dolist (file sources)
      (setq checked-files (1+ checked-files))
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (condition-case nil
            (while t
              (let* ((f (read (current-buffer)))
                     (bad (egaf-doccheck--form-clears-mode-line-p f)))
                (when bad
                  (error "%s: clears `mode-line-format' (`%S'); all EGAF app buffers must preserve native Emacs mode-line"
                         (file-relative-name file root) bad))))
          (end-of-file nil))))
    checked-files))

(defun egaf-doccheck--walk-ast (form md-file pub-tbl local-defs)
  "Recursively validate `egaf-*' calls and `&key' keywords in FORM."
  (when (consp form)
    (let ((head (car form)))
      (when (memq head '(defun cl-defun defmacro defvar defconst defcustom egaf-defapp egaf-defcomponent))
        (when (symbolp (cadr form))
          (puthash (cadr form) t local-defs)))
      (when (and (symbolp head)
                 (not (memq head '(quote function \`)))
                 (string-prefix-p "egaf-" (symbol-name head)))
        (let ((hname (symbol-name head)))
          (unless (or (gethash head local-defs)
                      (egaf-doccheck--ignored-sym-name-p hname)
                      (gethash head pub-tbl)
                      (and (string-prefix-p "egaf--" hname) (fboundp head)))
            (error "%s: code block calls undeclared public API `(%s ...)'"
                   (file-name-nondirectory md-file) hname))
          ;; Validate keyword arguments on `egaf-defapp' and `&key' functions!
          (cond
           ((eq head 'egaf-defapp)
            (let* ((allowed (cons :doc (cdr (egaf-doccheck--arglist-keywords 'egaf-app-open))))
                   (p (cddr form)))
              (when (and p (listp (car p)) (null (car p)))
                (error "%s: `(egaf-defapp %s () ...)' must not have `()' arglist"
                       (file-name-nondirectory md-file) (cadr form)))
              (while (and (consp p) (keywordp (car p)))
                (unless (memq (car p) allowed)
                  (error "%s: `(egaf-defapp %s ...)' uses invalid keyword `%s'"
                         (file-name-nondirectory md-file) (cadr form) (car p)))
                (when (eq (car p) :shortcuts)
                  (egaf-doccheck--check-shortcuts-form
                   (cadr p) (format "%s (`egaf-defapp %s')"
                                    (file-name-nondirectory md-file) (cadr form))))
                (setq p (cddr p)))))
           (t
            (when-let* ((kw-info (egaf-doccheck--arglist-keywords head))
                        (pos-n (car kw-info))
                        (allowed (cdr kw-info)))
              (let ((args (nthcdr pos-n (cdr form))))
                ;; Skip any remaining non-keyword optional positional args
                (while (and (consp args) (not (keywordp (car args))))
                  (setq args (cdr args)))
                (while (and (consp args) (keywordp (car args)))
                  (unless (memq (car args) allowed)
                    (error "%s: `(%s ...)' uses invalid keyword `%s' (allowed: %S)"
                           (file-name-nondirectory md-file) hname (car args) allowed))
                  (setq args (cddr args)))))))))
      (unless (eq head 'quote)
        (let ((tail (cdr form)))
          (while (consp tail)
            (egaf-doccheck--walk-ast (car tail) md-file pub-tbl local-defs)
            (setq tail (cdr tail))))))))

(defun egaf-doccheck--compile-and-smoke-block (code md-file idx)
  "Byte-compile complete Elisp block CODE from MD-FILE (#IDX) with 0 warnings."
  (let* ((tmp-dir (make-temp-file "egaf-doc-compile-" t))
         (full-pkg-p (string-match-p "\\`;;; \\([a-z0-9-]+\\)\\.el" (string-trim-left code)))
         (fname (if (and full-pkg-p
                         (string-match "\\`;;; \\([a-z0-9-]+\\.el\\)" (string-trim-left code)))
                    (match-string 1 (string-trim-left code))
                  (format "egaf-doc-snippet-%d.el" idx)))
         (el-path (expand-file-name fname tmp-dir))
         (defined-apps nil))
    (unwind-protect
        (progn
          (with-temp-file el-path
            (if full-pkg-p
                (insert code "\n")
              (insert ";;; -*- lexical-binding: t; -*-\n"
                      "(require 'cl-lib)\n(require 'egfx)\n(require 'egaf)\n\n"
                      code "\n")))
          ;; Collect any `egaf-defapp' commands defined in this block for headless smoke mount.
          (with-temp-buffer
            (insert-file-contents el-path)
            (goto-char (point-min))
            (condition-case err
                (while t
                  (let ((f (read (current-buffer))))
                    (when (and (consp f) (eq (car f) 'egaf-defapp) (symbolp (cadr f)))
                      (push (cadr f) defined-apps))))
              (end-of-file nil)
              (error (error "%s (block #%d): Lisp read error: %S"
                            (file-name-nondirectory md-file) idx err))))
          (let ((byte-compile-error-on-warn t)
                (load-prefer-newer t))
            (unless (byte-compile-file el-path)
              (error "%s (block #%d): byte-compilation failed"
                     (file-name-nondirectory md-file) idx)))
          ;; Smoke-mount any defined `egaf-defapp' command under `mock' backend!
          (when defined-apps
            (load (byte-compile-dest-file el-path) nil t)
            (let ((egfx-default-backend 'mock)
                  (egaf-motion-enabled nil))
              (save-window-excursion
                (dolist (cmd (nreverse defined-apps))
                  (let ((buf (funcall cmd)))
                    (unwind-protect
                        (unless (and (buffer-live-p buf)
                                     (egaf-live-p (egaf-buffer-app buf)))
                          (error "%s (block #%d): `egaf-defapp' `%s' failed headless mount"
                                 (file-name-nondirectory md-file) idx cmd))
                      (when (buffer-live-p buf)
                        (when-let* ((a (egaf-buffer-app buf)))
                          (egaf-unmount a))
                        (kill-buffer buf)))))))))
      (ignore-errors (delete-directory tmp-dir t)))))

(defun egaf-doccheck--check-code-blocks (md-file pub-tbl)
  "Validate all ```elisp fenced blocks in MD-FILE against PUB-TBL and compiler."
  (let ((blocks nil))
    (with-temp-buffer
      (insert-file-contents md-file)
      (goto-char (point-min))
      (while (re-search-forward "^```elisp[ \t]*\n\\(\\(?:.*\n\\)*?\\)```" nil t)
        (push (match-string 1) blocks)))
    (setq blocks (nreverse blocks))
    (cl-loop
     for idx from 1
     for raw in blocks
     for has-ellipsis = (string-match-p "\\.\\{3\\}" raw)
     for sanitized = (replace-regexp-in-string "\\.\\{3\\}" "nil" raw)
     for local-defs = (make-hash-table :test #'eq)
     do
     ;; Skip pure M-x comment-only quick-start blocks if they contain no S-exps,
     ;; otherwise parse & AST-check every block!
     (with-temp-buffer
       (insert sanitized)
       (goto-char (point-min))
       (condition-case err
           (while t
             (let ((form (read (current-buffer))))
               (egaf-doccheck--walk-ast form md-file pub-tbl local-defs)))
         (end-of-file nil)
         (error (error "%s (elisp block #%d): read/AST error: %S"
                       (file-name-nondirectory md-file) idx err))))
     ;; Complete blocks without `...' and without free partial placeholders
     ;; must also byte-compile with zero warnings!
     (unless (or has-ellipsis
                 (string-match-p "\\bcap-down\\b" raw))
       (egaf-doccheck--compile-and-smoke-block raw md-file idx)))
    (length blocks)))

(let* ((root (egaf-doccheck--repo-root))
       (app-dirs (egaf-doccheck--egaf-app-dirs root))
       (_ (dolist (dir (append (file-expand-wildcards (expand-file-name "packages/*" root))
                               app-dirs))
            (when (file-directory-p dir)
              (add-to-list 'load-path dir))))
       (egaf-entry (expand-file-name "packages/egaf/egaf.el" root))
       (pub-tbl (egaf-doccheck--public-symbols egaf-entry))
       (guide-md (expand-file-name "docs/building-egaf-apps.md" root))
       (egaf-md (expand-file-name "packages/egaf/README.md" root))
       (app-mds (mapcar (lambda (d) (expand-file-name "README.md" d)) app-dirs))
       (doc-files (cl-remove-if-not #'file-readable-p
                                    (append (list guide-md egaf-md) app-mds)))
       (total-blocks 0))
  (let ((app-count (egaf-doccheck--check-app-shortcuts root))
        (tr-apps (egaf-doccheck--check-app-transients root))
        (typo-apps (egaf-doccheck--check-app-appearance root))
        (ml-files (egaf-doccheck--check-app-mode-lines root)))
    (egaf-doccheck--check-shell-keyword-table guide-md)
    (dolist (f doc-files)
      (egaf-doccheck--check-inline-symbols f pub-tbl)
      (setq total-blocks (+ total-blocks (egaf-doccheck--check-code-blocks f pub-tbl))))
    (princ (format "EGAF docs verified: %d files, %d elisp blocks, %d app shortcuts, %d app ? panels 1:1, %d apps typography/appearance clean, %d files mode-line preserved, shell keywords 1:1\n"
                   (length doc-files) total-blocks app-count tr-apps typo-apps ml-files))))

;;; check-egaf-docs.el ends here
