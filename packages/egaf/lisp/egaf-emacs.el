;;; egaf-emacs.el --- Deep Emacs ecosystem bridges, programmability & transient menus -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; First-class Emacs ecosystem integration primitives for EGAF:
;; - `egaf-app-execute-action': annotated `completing-read' command palette
;;   over any EGAF app's programmable actions (`C-c C-a').
;; - `egaf-ui-define-transient': zero-leak declarative centered EGAF GPU Command
;;   & Shortcuts panel builder wired to `egaf-app-call' + user custom actions.
;; - `egaf-open-text-view': project structured EGAF data (lyrics, logs, tables,
;;   reports) into a native Emacs `special-mode' or `org-mode' buffer.
;; - `egaf-ui-command-button': bind any Emacs interactive command with live
;;   keybinding keycap discovery (`where-is-internal').
;; - `egaf-mount-sidebar' / `egaf-mount-inline' / `egaf-workspace-sidebar'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'transient)
(require 'egaf-signal)
(require 'egaf-style)
(require 'egaf-node)
(require 'egaf-component)
(require 'egaf-runtime)
(require 'egaf-popup)
(require 'egaf-ui)
(require 'egaf-dom)

(defvar org-ctrl-c-ctrl-c-hook)

;;;; Interactive Action Palette (`M-x egaf-app-execute-action` / `C-c C-a`)

(defun egaf--format-action-keys (keys)
  "Format `:keys' spec KEYS (string or list of strings) for display."
  (cond
   ((and (stringp keys) (not (string-empty-p keys))) keys)
   ((consp keys) (string-join (cl-remove-if-not #'stringp keys) ", "))
   (t nil)))

(defun egaf-app-execute-action (&optional app-or-name)
  "Interactively choose and invoke a programmable action on APP-OR-NAME.
Inside an `egaf-mode' buffer (`C-c C-a'), targets the active buffer's app;
from any other Emacs buffer, prompts across registered EGAF applications."
  (interactive)
  (let* ((target
          (or app-or-name
              (egaf-buffer-app)
              (let ((apps (egaf-registered-apps)))
                (cond
                 ((null apps)
                  (user-error "No EGAF applications are currently registered"))
                 ((= (length apps) 1)
                  (car apps))
                 (t
                  (intern (completing-read
                           "EGAF application: "
                           (mapcar #'symbol-name apps) nil t)))))))
         (catalog (egaf-app-actions target)))
    (unless catalog
      (user-error "Application `%S' defines no programmable actions" target))
    (let* ((by-name (make-hash-table :test #'equal))
           (cands nil))
      (dolist (ent catalog)
        (let* ((id (car ent))
               (name (string-remove-prefix ":" (symbol-name id))))
          (puthash name ent by-name)
          (push name cands)))
      (setq cands (nreverse cands))
      (let* ((completion-extra-properties
              (list :annotation-function
                    (lambda (cand)
                      (when-let* ((ent (gethash cand by-name)))
                        (let* ((pl (cdr ent))
                               (kstr (egaf--format-action-keys (plist-get pl :keys)))
                               (doc (or (plist-get pl :doc) ""))
                               (cust (plist-get pl :custom)))
                          (concat
                           (make-string (max 2 (- 24 (length cand))) ?\s)
                           (if kstr (format "[%s] " kstr) "")
                           (if cust "[custom] " "")
                           doc))))))
             (label (if (egaf-app-p target)
                        (or (egaf-app-name target)
                            (buffer-name (egaf-app-buffer target)))
                      target))
             (choice (completing-read (format "%s action: " label) cands nil t))
             (picked (gethash choice by-name)))
        (when picked
          (egaf-app-call target (car picked)))))))

;;;; Centered EGAF GPU Command & Help Panel (`egaf-ui-define-transient')

(defun egaf--compile-transient-item (app-name item)
  "Convert declarative item spec ITEM for APP-NAME into a `transient' suffix."
  (let* ((key (nth 0 item))
         (desc (nth 1 item))
         (rest (nthcdr 2 item)))
    (if (eq (car rest) :action)
        (let* ((act (cadr rest))
               (opts (cddr rest))
               (args (plist-get opts :args))
               (stay (plist-get opts :transient)))
          (append (list key desc
                        (lambda ()
                          (interactive)
                          (apply #'egaf-app-call app-name act args)))
                  (when stay (list :transient t))))
      (let* ((raw-cmd (car rest))
             (cmd (if (and (consp raw-cmd)
                           (memq (car raw-cmd) '(function quote)))
                      (cadr raw-cmd)
                    raw-cmd))
             (opts (cdr rest))
             (stay (plist-get opts :transient)))
        (append (list key desc cmd)
                (when stay (list :transient t)))))))

(defun egaf--build-transient-subgroups (prefix-sym app-name rows)
  "Build `transient' subgroup objects for PREFIX-SYM, APP-NAME, and ROWS.
Retained for headless introspection tests; GUI sessions render via EGAF GPU."
  (let ((listed-actions (make-hash-table :test #'eq))
        (subgroups nil))
    (dolist (row rows)
      (let ((cols nil))
        (dolist (grp row)
          (let ((title (car grp))
                (items nil))
            (dolist (it (cdr grp))
              (when (and (consp it) (eq (nth 2 it) :action))
                (puthash (egaf--norm-id (nth 3 it)) t listed-actions))
              (push (egaf--compile-transient-item app-name it) items))
            (push (apply #'vector :pad-keys t :description title (nreverse items)) cols)))
        (push (apply #'vector :class 'transient-columns (nreverse cols))
              subgroups)))
    (let ((custom-items nil)
          (idx 0))
      (dolist (ent (egaf-app-actions app-name))
        (let ((id (car ent))
              (pl (cdr ent)))
          (when (and (plist-get pl :custom)
                     (not (gethash id listed-actions)))
            (setq idx (1+ idx))
            (let* ((key (format "u %d" idx))
                   (nm (string-remove-prefix ":" (symbol-name id)))
                   (doc (plist-get pl :doc))
                   (lbl (if (and (stringp doc) (not (string-empty-p doc)))
                            doc
                          nm))
                   (act-id id))
              (push (list key lbl
                          (lambda ()
                            (interactive)
                            (egaf-app-call app-name act-id)))
                    custom-items)))))
      (when custom-items
        (push (vector :class 'transient-columns
                      (apply #'vector :pad-keys t :description "Custom (User)"
                             (nreverse custom-items)))
              subgroups)))
    (transient-parse-suffixes prefix-sym (apply #'vector (nreverse subgroups)))))

(defun egaf--collect-panel-columns (app-name rows)
  "Compile ROWS and user custom actions on APP-NAME into normalized column plists."
  (let ((listed-actions (make-hash-table :test #'eq))
        (columns nil)
        (flat nil)
        (seq-idx 0))
    (dolist (row rows)
      (dolist (grp row)
        (let ((title (or (car grp) "Actions"))
              (col-items nil))
          (dolist (it (cdr grp))
            (when (consp it)
              (setq seq-idx (1+ seq-idx))
              (let* ((key (or (nth 0 it) ""))
                     (desc (or (nth 1 it) ""))
                     (rest (nthcdr 2 it))
                     (is-act (eq (car rest) :action))
                     (act (when is-act (cadr rest)))
                     (opts (if is-act (cddr rest) (cdr rest)))
                     (args (plist-get opts :args))
                     (stay (plist-get opts :transient))
                     (raw-cmd (unless is-act (car rest)))
                     (cmd (if (and (consp raw-cmd)
                                   (memq (car raw-cmd) '(function quote)))
                              (cadr raw-cmd)
                            raw-cmd))
                     (item-id (intern (format "egaf-cmd-item-%d" seq-idx)))
                     (runner
                      (if is-act
                          (lambda ()
                            (let* ((ba (egaf-buffer-app))
                                   (aid (egaf--norm-id act))
                                   (target (if (and ba (gethash aid (egaf-app-action-table ba)))
                                               ba
                                             app-name)))
                              (apply #'egaf-app-call target act args)))
                        (lambda ()
                          (cond
                           ((commandp cmd) (call-interactively cmd))
                           ((functionp cmd) (funcall cmd))))))
                     (rec (list :id item-id
                                :section title
                                :key key
                                :label desc
                                :transient (not (null stay))
                                :fn runner)))
                (when is-act
                  (puthash (egaf--norm-id act) t listed-actions))
                (push rec col-items)
                (push rec flat))))
          (when col-items
            (push (cons title (nreverse col-items)) columns)))))
    (let ((custom-items nil)
          (cidx 0))
      (dolist (ent (egaf-app-actions app-name))
        (let ((id (car ent))
              (pl (cdr ent)))
          (when (and (plist-get pl :custom)
                     (not (gethash id listed-actions)))
            (setq cidx (1+ cidx)
                  seq-idx (1+ seq-idx))
            (let* ((key (or (egaf--format-action-keys (plist-get pl :keys))
                            (format "u %d" cidx)))
                   (nm (string-remove-prefix ":" (symbol-name id)))
                   (doc (plist-get pl :doc))
                   (lbl (if (and (stringp doc) (not (string-empty-p doc))) doc nm))
                   (act-id id)
                   (rec (list :id (intern (format "egaf-cmd-item-%d" seq-idx))
                              :section "Custom (User)"
                              :key key
                              :label lbl
                              :transient nil
                              :fn (lambda () (egaf-app-call app-name act-id)))))
              (push rec custom-items)
              (push rec flat)))))
      (when custom-items
        (push (cons "Custom (User)" (nreverse custom-items)) columns)))
    (list :columns (nreverse columns) :items (nreverse flat))))

(defun egaf--filter-panel-items (items query)
  "Filter command panel ITEMS matching substring tokens in QUERY."
  (let ((q (downcase (string-trim (or query "")))))
    (if (string-empty-p q)
        items
      (let ((tokens (split-string q "[ \t]+" t)))
        (cl-remove-if-not
         (lambda (it)
           (let ((hay (downcase (format "%s %s %s"
                                        (or (plist-get it :key) "")
                                        (or (plist-get it :label) "")
                                        (or (plist-get it :section) "")))))
             (cl-every (lambda (tk) (string-match-p (regexp-quote tk) hay)) tokens)))
         items)))))

(defun egaf--panel-prefix-continuations (items pfx)
  "Return continuation items matching multi-key prefix PFX in ITEMS."
  (let ((out nil))
    (dolist (it items)
      (let* ((k (or (plist-get it :key) ""))
             (parts (split-string k " " t)))
        (when (and (>= (length parts) 2)
                   (string= (car parts) pfx))
          (push (append (list :subkey (mapconcat #'identity (cdr parts) " ")) it)
                out))))
    (nreverse out)))

(defvar egaf--remote-text-view-runner nil
  "Optional `(lambda (session title buffer))' projecting text views remotely.")

(defun egaf--open-command-panel (panel-sym app-name banner-fn rows)
  "Open or toggle centered EGAF GPU Command & Help Palette for APP-NAME."
  (let* ((pool-name (intern (format "egaf-cmd-%s" panel-sym)))
         (active (egaf-popup-active)))
    (if (and active (eq (egaf-popup-name active) pool-name))
        (egaf-popup-close active)
      (if (and (not noninteractive)
               (null egaf--active-remote-session)
               (not (eq egfx-default-backend 'mock))
               (not (display-graphic-p)))
          (egaf-app-execute-action app-name)
        (let* ((src-win (selected-window))
               (src-buf (current-buffer))
               (target-app (egaf-app-find app-name))
               (scrim-app (and (egaf-live-p target-app)
                               (or (not (egaf-headless-p target-app))
                                   egaf--active-remote-session)
                               target-app))
               (pal (or (and (egaf-live-p target-app)
                             (or (egaf-app-palette-spec target-app)
                                 (egaf-style-get (egaf-style target-app) :palette)))
                        egaf-default-palette
                        'emacs))
               (aes (or (and (egaf-live-p target-app)
                             (or (egaf-app-aesthetic-spec target-app)
                                 (egaf-style-get (egaf-style target-app) :aesthetic)))
                        egaf-default-aesthetic
                        'modern))
               (typo (and (egaf-live-p target-app)
                          (or (egaf-app-typography-spec target-app)
                              (egaf-style-get (egaf-style target-app) :typography))))
               (ovr (and (egaf-live-p target-app)
                         (copy-sequence (egaf-app-style-overrides target-app))))
               (spec (egaf--collect-panel-columns app-name rows))
               (columns (plist-get spec :columns))
               (all-items (plist-get spec :items))
               (ncols (min 3 (max 1 (length columns))))
               (row-groups (max 1 (ceiling (length columns) 3.0)))
               (max-col-len (if columns
                                (cl-loop for c in columns maximize (length (cdr c)))
                              4))
               (card-w (pcase ncols (1 500) (2 680) (_ 820)))
               (card-h (min 560 (max 252 (+ 102 (* row-groups (+ 44 (* max-col-len 28)))))))
               (popup-box (list nil))
               (open-mode nil)
               (exec-item nil))
          (setq exec-item
                (lambda (it)
                  (let ((stay (plist-get it :transient))
                        (fn (plist-get it :fn))
                        (pop (car popup-box)))
                    (if stay
                        (progn
                          (if (buffer-live-p src-buf)
                              (with-current-buffer src-buf (funcall fn))
                            (funcall fn))
                          (when (and pop (egaf-popup-live-p pop))
                            (egaf-update (egaf-popup-app pop) :rev #'1+)))
                      (when (and pop (egaf-popup-live-p pop))
                        (egaf-popup-close pop))
                      (if (window-live-p src-win)
                          (with-selected-window src-win
                            (if (buffer-live-p src-buf)
                                (with-current-buffer src-buf (funcall fn))
                              (funcall fn)))
                        (funcall fn))))))
          (setq open-mode
                (lambda (search-p key-pfx)
                  (let ((pop
                         (egaf-popup-open
                          :name pool-name
                          :scrim-app scrim-app
                          :palette pal
                          :aesthetic aes
                          :typography typo
                          :style-overrides ovr
                          :placement 'center
                          :anchor-window src-win
                          :width card-w
                          :height (if search-p (max 380 card-h) card-h)
                          :input-id (when search-p 'egaf-cmd-search-input)
                          :state (list :search-mode search-p
                                       :key-prefix (or key-pfx "")
                                       :query ""
                                       :selected-idx 0
                                       :rev 0)
                          :keymap
                          (lambda (papp popup)
                            (let ((km (make-sparse-keymap)))
                              (if search-p
                                  (let ((step-sel
                                         (lambda (delta)
                                           (let* ((q (egaf-untracked (egaf-get papp :query "")))
                                                  (n (length (egaf--filter-panel-items all-items q)))
                                                  (cur (egaf-untracked (egaf-get papp :selected-idx 0))))
                                             (when (> n 0)
                                               (egaf-set papp :selected-idx
                                                         (min (1- n) (max 0 (+ cur delta)))))))))
                                    (dolist (k '("<down>" "C-n"))
                                      (define-key km (kbd k) (lambda () (interactive) (funcall step-sel 1))))
                                    (dolist (k '("<up>" "C-p"))
                                      (define-key km (kbd k) (lambda () (interactive) (funcall step-sel -1))))
                                    (dolist (k '("<next>" "C-v"))
                                      (define-key km (kbd k) (lambda () (interactive) (funcall step-sel 8))))
                                    (dolist (k '("<prior>" "M-v"))
                                      (define-key km (kbd k) (lambda () (interactive) (funcall step-sel -8))))
                                    (dolist (k '("RET" "<return>"))
                                      (define-key km (kbd k)
                                                  (lambda ()
                                                    (interactive)
                                                    (let* ((q (egaf-untracked (egaf-get papp :query "")))
                                                           (cands (egaf--filter-panel-items all-items q))
                                                           (idx (egaf-untracked (egaf-get papp :selected-idx 0)))
                                                           (hit (and cands (nth (min (1- (length cands)) (max 0 idx)) cands))))
                                                      (when hit (funcall exec-item hit))))))
                                    (define-key km (kbd "<escape>")
                                                (lambda () (interactive) (funcall open-mode nil "")))
                                    (define-key km (kbd "C-g")
                                                (lambda () (interactive) (egaf-popup-close popup))))
                                (dolist (k '("?" "q" "C-g"))
                                  (define-key km (kbd k)
                                              (lambda () (interactive) (egaf-popup-close popup))))
                                (if (not (string-empty-p (or key-pfx "")))
                                    (progn
                                      (dolist (k '("<escape>" "DEL" "<backspace>"))
                                        (define-key km (kbd k)
                                                    (lambda () (interactive) (funcall open-mode nil ""))))
                                      (dolist (cit (egaf--panel-prefix-continuations all-items key-pfx))
                                        (when-let* ((vec (ignore-errors (kbd (plist-get cit :subkey)))))
                                          (when (> (length vec) 0)
                                            (let ((target-it cit))
                                              (define-key km vec
                                                          (lambda ()
                                                            (interactive)
                                                            (funcall exec-item target-it))))))))
                                  (define-key km (kbd "<escape>")
                                              (lambda () (interactive) (egaf-popup-close popup)))
                                  (dolist (sk '("SPC" "C-s" "/"))
                                    (unless (cl-find sk all-items :test #'equal
                                                     :key (lambda (x) (plist-get x :key)))
                                      (define-key km (kbd sk)
                                                  (lambda () (interactive) (funcall open-mode t "")))))
                                  (let ((prefixes (make-hash-table :test #'equal)))
                                    (dolist (it all-items)
                                      (let* ((k (or (plist-get it :key) ""))
                                             (parts (split-string k " " t)))
                                        (cond
                                         ((= (length parts) 1)
                                          (when-let* ((vec (ignore-errors (kbd k))))
                                            (when (> (length vec) 0)
                                              (let ((target-it it))
                                                (define-key km vec
                                                            (lambda ()
                                                              (interactive)
                                                              (funcall exec-item target-it)))))))
                                         ((>= (length parts) 2)
                                          (let ((p1 (car parts)))
                                            (unless (gethash p1 prefixes)
                                              (puthash p1 t prefixes)
                                              (when-let* ((vec (ignore-errors (kbd p1))))
                                                (when (> (length vec) 0)
                                                  (define-key km vec
                                                              (lambda ()
                                                                (interactive)
                                                                (funcall open-mode nil p1))))))))))))))
                              km))
                          :render
                          (lambda (papp st _vw _vh)
                            (let* ((_rev (egaf-get papp :rev 0))
                                   (sp (egaf-get papp :search-mode nil))
                                   (kpfx (or (egaf-get papp :key-prefix) ""))
                                   (q (or (egaf-get papp :query) ""))
                                   (sidx (or (egaf-get papp :selected-idx) 0))
                                   (surf (or (egaf-style-get st :surface-chrome) (egaf-style-get st :surface)))
                                   (elev (egaf-style-get st :surface-elevated))
                                   (surf2 (egaf-style-get st :surface-2))
                                   (in-bg (egaf-style-get st :input-bg))
                                   (hov (egaf-style-get st :surface-hover))
                                   (bdr (egaf-style-get st :border-strong))
                                   (bdr-sub (egaf-style-get st :border-subtle))
                                   (fg (egaf-style-get st :text))
                                   (fg-sec (egaf-style-get st :text-secondary))
                                   (fg-mut (egaf-style-get st :text-muted))
                                   (acc (egaf-style-get st :accent))
                                   (banner-str
                                    (or (and (functionp banner-fn)
                                             (ignore-errors (funcall banner-fn (egaf-app-find app-name))))
                                        (format "%s Commands" app-name)))
                                   (conts (unless (string-empty-p kpfx)
                                            (egaf--panel-prefix-continuations all-items kpfx))))
                              (cl-flet ((keycap-node (k &optional active-p)
                                          (egaf-box :height 20.0 :min-width 22.0 :padding '(0 5) :radius 3.0
                                                    :align 'center :justify 'center :flex-shrink 0.0
                                                    :bg (if active-p (egaf-color-alpha acc 0.20) surf2)
                                                    :border (list 1.0 (if active-p (egaf-color-alpha acc 0.55) bdr-sub))
                                            (egaf-text (or k "") :size 10.5 :weight 'bold
                                                       :font (egaf-style-get st :font-mono)
                                                       :color (if active-p acc fg) :ellipsis nil))))
                                (egaf-vstack :width 'fill :height 'fill :bg surf
                                             :border (list 1.0 bdr) :radius 6.0
                                  ;; 1. Architectural Header Bar
                                  (egaf-hstack :width 'fill :height 42.0 :padding '(0 12) :gap 8.0 :align 'center
                                               :border-bottom (list 1.0 bdr-sub)
                                    (if sp
                                        (list
                                         (egaf-ui-search-bar
                                          :bind :query :id 'egaf-cmd-search :input-id 'egaf-cmd-search-input
                                          :keycap nil :height 28.0 :radius 3.0 :flex 1.0
                                          :placeholder "搜索快捷键、功能或分组…"
                                          :on-change (lambda (_v) (egaf-set papp :selected-idx 0))
                                          :on-submit
                                          (lambda (_v)
                                            (let* ((cands (egaf--filter-panel-items
                                                           all-items (egaf-untracked (egaf-get papp :query ""))))
                                                   (hit (and cands (nth (min (1- (length cands))
                                                                             (max 0 (egaf-untracked (egaf-get papp :selected-idx 0))))
                                                                        cands))))
                                              (when hit (funcall exec-item hit)))))
                                         (egaf-box :id 'egaf-cmd-exit-search :height 24.0 :padding '(0 8) :radius 3.0
                                                   :align 'center :justify 'center :cursor 'hand
                                                   :bg surf2 :border (list 1.0 bdr-sub) :hover (list :bg hov)
                                                   :on-click (lambda (_e) (funcall open-mode nil ""))
                                           (egaf-text "ESC 返回" :size 10.5 :color fg-sec :ellipsis nil)))
                                      (list
                                       (egaf-text banner-str :size 12.5 :weight 'bold :color fg
                                                  :flex 1.0 :ellipsis t)
                                       (egaf-hstack :id 'egaf-cmd-enter-search :height 25.0 :padding '(0 8) :gap 5.0
                                                    :radius 3.0 :align 'center :cursor 'hand :flex-shrink 0.0
                                                    :bg in-bg :border (list 1.0 bdr-sub) :hover (list :bg hov)
                                                    :on-click (lambda (_e) (funcall open-mode t ""))
                                         (egaf-icon 'search :size 11.5 :color fg-mut)
                                         (egaf-text "搜索命令…" :size 11.0 :color fg-mut :ellipsis nil)
                                         (egaf-box :height 16.0 :padding '(0 4) :radius 2.0
                                                   :align 'center :justify 'center :bg surf2
                                           (egaf-text "C-s" :size 9.5 :font (egaf-style-get st :font-mono)
                                                      :color fg-mut :ellipsis nil)))
                                       (egaf-box :id 'egaf-cmd-close :width 24.0 :height 24.0 :radius 3.0
                                                 :align 'center :justify 'center :cursor 'hand :flex-shrink 0.0
                                                 :hover (list :bg hov)
                                                 :on-click (lambda (_e)
                                                             (when (car popup-box)
                                                               (egaf-popup-close (car popup-box))))
                                         (egaf-text "×" :size 14.0 :weight 'bold :color fg-sec :ellipsis nil)))))
                                  ;; 2. Optional Prefix Strip
                                  (when (and (not sp) conts)
                                    (egaf-hstack :width 'fill :padding '(6 12) :gap 8.0 :align 'center :wrap t
                                                 :bg (egaf-color-alpha acc 0.12)
                                                 :border-bottom (list 1.0 (egaf-color-alpha acc 0.35))
                                      (egaf-text (format "前缀 %s ›" kpfx) :size 11.0 :weight 'bold
                                                 :color acc :flex-shrink 0.0)
                                      (mapcar
                                       (lambda (cit)
                                         (let ((target-it cit))
                                           (egaf-hstack :height 24.0 :padding '(0 6) :gap 5.0 :radius 3.0
                                                        :align 'center :cursor 'hand :bg elev
                                                        :border (list 1.0 bdr-sub) :hover (list :bg hov)
                                                        :on-click (lambda (_e) (funcall exec-item target-it))
                                             (keycap-node (plist-get cit :subkey) t)
                                             (egaf-text (plist-get cit :label) :size 11.0 :color fg :ellipsis nil))))
                                       conts)))
                                  ;; 3. Body: Fuzzy Search Results OR Multi-Column Keycap Action Grid
                                  (if sp
                                      (let* ((cands (egaf--filter-panel-items all-items q))
                                             (nc (length cands))
                                             (eff-idx (if (> nc 0) (min (1- nc) (max 0 sidx)) 0))
                                             (vis-id (and (> nc 0)
                                                          (intern (format "egaf-cmd-sres-%d" eff-idx)))))
                                        (egaf-scroll :scroll-id 'egaf-cmd-search-scroll
                                                     :ensure-visible vis-id :ensure-margin 6.0
                                                     :flex 1.0 :width 'fill :padding '(8 12)
                                          (if (null cands)
                                              (egaf-box :width 'fill :height 180.0 :align 'center :justify 'center
                                                (egaf-text "无匹配命令" :size 12.0 :color fg-mut))
                                            (cl-loop
                                             for cit in cands
                                             for ri from 0
                                             for is-sel = (= ri eff-idx)
                                             collect
                                             (let ((target-it cit)
                                                   (r-idx ri))
                                               (egaf-hstack
                                                :key (format "sres-%d" ri)
                                                :id (intern (format "egaf-cmd-sres-%d" ri))
                                                :width 'fill :height 30.0 :padding '(0 8) :gap 8.0 :radius 3.0
                                                :align 'center :cursor 'hand
                                                :bg (when is-sel elev)
                                                :border (when is-sel (list 1.0 bdr-sub))
                                                :hover (unless is-sel (list :bg hov))
                                                :on-click (lambda (_e)
                                                            (egaf-set papp :selected-idx r-idx)
                                                            (funcall exec-item target-it))
                                                (egaf-box :height 18.0 :min-width 56.0 :padding '(0 5) :radius 2.0
                                                          :align 'center :justify 'center :bg surf2 :flex-shrink 0.0
                                                  (egaf-text (plist-get cit :section) :size 10.0 :color fg-mut :ellipsis nil))
                                                (keycap-node (plist-get cit :key) is-sel)
                                                (egaf-text (plist-get cit :label) :size 12.0
                                                           :weight (if is-sel 'bold 'normal)
                                                           :color (if is-sel fg fg-sec) :flex 1.0 :ellipsis t)))))))
                                    (egaf-scroll :scroll-id 'egaf-cmd-grid-scroll :flex 1.0 :width 'fill
                                                 :padding '(10 12 8 12)
                                      (egaf-grid
                                       :cols (make-list ncols '(:fr 1))
                                       :gap 10.0 :width 'fill
                                       (cl-loop
                                        for col in columns
                                        for ci from 0
                                        collect
                                        (let ((ctitle (car col))
                                              (citems (cdr col)))
                                          (egaf-vstack :key (format "ccol-%d" ci)
                                                       :padding '(8 8) :gap 2.0 :radius 4.0
                                                       :bg elev :border (list 1.0 bdr-sub)
                                            (egaf-text (upcase ctitle) :size 10.0 :weight 'bold
                                                       :color fg-mut :padding '(0 4 4 4) :ellipsis t)
                                            (mapcar
                                             (lambda (it)
                                               (let ((target-it it)
                                                     (k (plist-get it :key)))
                                                 (egaf-hstack
                                                  :key (plist-get it :id) :id (plist-get it :id)
                                                  :width 'fill :height 26.0 :padding '(0 5) :gap 7.0
                                                  :radius 3.0 :align 'center :cursor 'hand :overflow 'hidden
                                                  :hover (list :bg hov)
                                                  :on-click (lambda (_e) (funcall exec-item target-it))
                                                  (keycap-node k (and (not (string-empty-p kpfx))
                                                                      (string-prefix-p (concat kpfx " ") (or k ""))))
                                                  (egaf-text (plist-get it :label) :size 11.5 :color fg-sec
                                                             :flex 1.0 :ellipsis t)
                                                  (when (plist-get it :transient)
                                                    (egaf-text "↻" :size 10.0 :color fg-mut :flex-shrink 0.0)))))
                                             citems)))))))
                                  ;; 4. Footer Bar
                                  (egaf-hstack :width 'fill :height 26.0 :padding '(0 12) :justify 'between :align 'center
                                               :bg (egaf-style-get st :bg-subtle)
                                               :border-top (list 1.0 bdr-sub)
                                    (egaf-text "直按快捷键或点击条目立即执行 · ↻ 保持面板常驻"
                                               :size 10.5 :color fg-mut :ellipsis t)
                                    (egaf-text "? / ESC 关闭" :size 10.5 :font (egaf-style-get st :font-mono)
                                               :color fg-mut :flex-shrink 0.0)))))))))
                    (setcar popup-box pop)
                    pop)))
          (funcall open-mode nil ""))))))

(defmacro egaf-ui-define-transient (name app-name doc &rest body)
  "Define a centered EGAF GPU Command & Help Palette NAME controlling APP-NAME.
DOC is the interactive command docstring.  BODY may begin with `:banner FN'
where FN is `(lambda (live-app-or-nil) -> string)', followed by one or more
row lists `((\"Group\" (\"k\" \"Label\" :action :id :transient t) ...) ...)'.
Renders as a browser-style centered EGAF GPU modal card (`egaf-popup-open')
with keycap columns, live `:banner' telemetry, fuzzy command search, and
dynamic user custom actions registered via `egaf-register-action'."
  (declare (indent 2) (doc-string 3))
  (let* ((banner-fn (when (eq (car body) :banner) (cadr body)))
         (rows (if (eq (car body) :banner) (cddr body) body)))
    `(progn
       (defun ,name ()
         ,doc
         (interactive)
         (egaf--open-command-panel ',name ',app-name ,banner-fn ',rows))
       (egaf--register-app-transient ',app-name ',name ,banner-fn ',rows)
       ',name)))

;;;; Native Emacs Text / Org Buffer Projection (`egaf-open-text-view')

(cl-defun egaf-open-text-view (buffer-name content &key mode keymap
                                           header-line (pop t) line)
  "Project EGAF data CONTENT into native Emacs BUFFER-NAME and return buffer.
CONTENT is a string or `(lambda () ...)' inserting into current buffer.
MODE defaults to `special-mode' (use `org-mode' for Org exports).
KEYMAP is composed above MODE's local map for custom interactive bindings."
  (let ((buf (get-buffer-create buffer-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (funcall (or mode #'special-mode))
        (if (functionp content)
            (funcall content)
          (insert (or content "")))
        (goto-char (point-min))
        (when (and (integerp line) (> line 1))
          (forward-line (1- line)))
        (when header-line
          (setq-local header-line-format header-line))
        (when (keymapp keymap)
          (use-local-map
           (make-composed-keymap keymap (current-local-map))))
        (when (derived-mode-p 'special-mode)
          (setq-local buffer-read-only t))))
    (when pop
      (if (and egaf--active-remote-session
               (functionp egaf--remote-text-view-runner))
          (funcall egaf--remote-text-view-runner
                   egaf--active-remote-session buffer-name buf)
        (pop-to-buffer buf)))
    buf))

;;;; First-Class Emacs Command Binding

(defun egaf-command-keys (command)
  "Return human-readable primary keybinding string for Emacs COMMAND, or nil.
Prefers standard chord bindings (`C-x C-f', `M-x') over special keysyms
such as `<open>', `<menu>', `<find>', or `<help>'."
  (when (and (symbolp command) (fboundp command))
    (let* ((all (where-is-internal command nil nil))
           (descs (mapcar #'key-description all))
           (clean (cl-remove-if
                   (lambda (s)
                     (or (string-match-p "<\\(open\\|menu\\|find\\|help\\|f1\\|mouse\\|tool-bar\\|menu-bar\\)" s)
                         (string-prefix-p "<menu-bar>" s)))
                   descs)))
      (car (or clean descs)))))

(cl-defun egaf-ui-command-button (command &key label icon (variant 'secondary)
                                          (size 'md) width key id style)
  "Create a button bound to Emacs interactive COMMAND with live keycap hint."
  (let* ((lbl (or label (symbol-name command)))
         (kstr (egaf-command-keys command)))
    (egaf-ui-button lbl
                    :variant variant :size size :icon icon
                    :keycap kstr :width width :key (or key command) :id id
                    :style style
                    :on-click (lambda (_ev)
                                (when (commandp command)
                                  (call-interactively command))))))

;;;; Multi-Surface Mounting: Side-Window & Inline Document Embedding

(cl-defun egaf-mount-sidebar (&key (buffer "*egaf-sidebar*") render
                                   (side 'right) (width 38) state
                                   palette aesthetic style-overrides)
  "Mount an EGAF app in a dedicated Emacs side-window beside normal code windows."
  (let* ((buf (if (bufferp buffer) buffer (get-buffer-create buffer)))
         (win (display-buffer-in-side-window
               buf `((side . ,side)
                     (slot . 0)
                     (window-width . ,width)
                     (window-parameters . ((no-delete-other-windows . t)))))))
    (with-current-buffer buf
      (egaf-mode)
      (egaf-mount :buffer buf :window win :render render :state state
                  :palette palette :aesthetic aesthetic
                  :style-overrides style-overrides
                  :width (* width 8) :height 720))))

(cl-defun egaf-mount-inline (&key buffer render (columns 58) (rows 10)
                                  state palette aesthetic style-overrides)
  "Mount a live interactive EGAF component inline at point in BUFFER.
Ideal for embedding live cards, charts, or controls inside Org or Markdown."
  (let ((buf (or buffer (current-buffer))))
    (with-current-buffer buf
      (let ((cw (if (display-graphic-p) (max 4 (frame-char-width)) 9))
            (lh (if (display-graphic-p) (max 8 (frame-char-height)) 18)))
        (egaf-mount :buffer buf :in 'point
                    :columns columns :rows rows
                    :width (* columns cw) :height (* rows lh)
                    :render render :state state
                    :palette palette :aesthetic aesthetic
                    :style-overrides style-overrides)))))

;;;; Built-in Live Emacs Workspace Sidebar (`M-x egaf-workspace-sidebar')

(defun egaf--visible-user-buffers (&optional limit)
  "Return up to LIMIT non-internal live user buffers in Emacs."
  (let ((out nil)
        (cap (or limit 16)))
    (dolist (b (buffer-list))
      (when (and (< (length out) cap)
                 (buffer-live-p b)
                 (not (string-prefix-p " " (buffer-name b)))
                 (not (string-prefix-p "*egaf-" (buffer-name b)))
                 (not (string= (buffer-name b) "egfx-events")))
        (push b out)))
    (nreverse out)))

(egaf-defcomponent egaf--sidebar-panel ()
  "Stateful live Emacs Workspace Sidebar subscribing cleanly to Emacs hooks."
  (let* ((st (egaf-use-style))
         (app (egaf-use-app))
         (tick (egaf-use-signal :tick 0))
         (_ (egaf-sig-get tick))
         (bump (lambda (&rest _)
                 (when (egaf-live-p app)
                   (egaf-sig-update tick #'1+))))
         (bufs (egaf--visible-user-buffers 12)))
    (egaf-use-subscribe :bufs 'buffer-list-update-hook bump)
    (egaf-use-subscribe :save 'after-save-hook bump)
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
      (egaf-hstack :width 'fill :height 46.0 :padding '(0 14) :align 'center
                   :justify 'between :bg (egaf-style-get st :bg-subtle)
        (egaf-hstack :gap 8.0 :align 'center
          (egaf-icon 'sidebar :size 14.0 :color (egaf-style-get st :accent))
          (egaf-text "Emacs Workspace" :size 13.0 :weight 'bold))
        (egaf-ui-badge (format "%d bufs" (length bufs)) :variant 'accent :size 'xs))
      (egaf-divider)
      (egaf-scroll :scroll-id 'egaf-sb-scroll :flex 1.0 :width 'fill :padding 12.0
        (egaf-vstack :width 'fill :gap 12.0
          ;; Quick Emacs Commands
          (egaf-vstack :width 'fill :gap 6.0
            (egaf-text "EMACS COMMANDS" :size 10.0 :weight 'bold
                       :color (egaf-style-get st :text-subtle))
            (egaf-hstack :width 'fill :gap 6.0 :wrap t
              (egaf-ui-command-button #'find-file :label "Find File" :size 'sm)
              (egaf-ui-command-button #'switch-to-buffer :label "Buffers" :size 'sm)
              (egaf-ui-command-button #'save-some-buffers :label "Save All" :size 'sm)))
          (egaf-divider :color (egaf-style-get st :border-subtle))
          ;; Live Open Buffers List
          (egaf-vstack :width 'fill :gap 4.0
            (egaf-text "OPEN BUFFERS" :size 10.0 :weight 'bold
                       :color (egaf-style-get st :text-subtle))
            (mapcar
             (lambda (b)
               (let* ((bname (buffer-name b))
                      (mod (and (buffer-file-name b) (buffer-modified-p b)))
                      (mm (with-current-buffer b
                            (replace-regexp-in-string "-mode\\'" "" (symbol-name major-mode)))))
                 (egaf-hstack
                  :key bname :width 'fill :padding '(7 10) :gap 8.0 :align 'center
                  :radius (egaf-style-get st :radius-control)
                  :bg (egaf-style-get st :surface)
                  :border (egaf-style-get st :border-subtle) :border-width 1.0
                  :cursor 'hand
                  :hover-style (list :bg (egaf-style-get st :surface-hover)
                                     :border (egaf-style-get st :border-strong))
                  :on-click (lambda (_ev)
                              (when (buffer-live-p b)
                                (pop-to-buffer b)))
                  (when mod
                    (egaf-shape 'circle :width 6.0 :height 6.0 :r 3.0
                                :fill (egaf-style-get st :warning)))
                  (egaf-text bname :flex 1.0 :size 12.0 :weight (if mod 'bold 'normal)
                             :ellipsis t)
                  (egaf-text mm :size 10.0 :font (egaf-style-get st :font-mono)
                             :color (egaf-style-get st :text-subtle) :ellipsis nil))))
             bufs)))))))

(defun egaf-workspace-sidebar ()
  "Toggle or open the live GPU Emacs Workspace Sidebar beside code windows."
  (interactive)
  (let ((existing (get-buffer "*egaf-workspace-sidebar*")))
    (if (and existing (get-buffer-window existing))
        (delete-window (get-buffer-window existing))
      (egaf-mount-sidebar
       :buffer "*egaf-workspace-sidebar*"
       :side 'right :width 38
       :palette 'emacs
       :render (lambda (_app _st _vw _vh)
                 (egaf--sidebar-panel :key 'sb-root))))))

(provide 'egaf-emacs)
;;; egaf-emacs.el ends here
