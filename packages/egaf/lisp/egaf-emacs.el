;;; egaf-emacs.el --- Deep Emacs ecosystem bridges, programmability & transient menus -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; First-class Emacs ecosystem integration primitives for EGAF:
;; - `egaf-app-execute-action': annotated `completing-read' command palette
;;   over any EGAF app's programmable actions (`C-c C-a').
;; - `egaf-define-transient': zero-leak declarative Magit-style `transient'
;;   control panel builder wired to `egaf-app-call' + user custom actions.
;; - `egaf-open-text-view': project structured EGAF data (lyrics, logs, tables,
;;   reports) into a native Emacs `special-mode' or `org-mode' buffer.
;; - `egaf-command-button': bind any Emacs interactive command with live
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
(require 'egaf-widgets)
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

;;;; Declarative Magit-Style `transient' Builder (`egaf-define-transient')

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
Automatically appends a `Custom' column when the user has registered custom
actions on APP-NAME via `egaf-register-action'."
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
    ;; Append dynamic column for user-registered custom actions!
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

(defmacro egaf-define-transient (name app-name doc &rest body)
  "Define a Magit-style `transient' panel NAME controlling APP-NAME.
DOC is the interactive command docstring.  BODY may begin with `:banner FN'
where FN is `(lambda (live-app-or-nil) -> string)', followed by one or more
row lists `((\"Group\" (\"k\" \"Label\" :action :id :transient t) ...) ...)'.
Generates zero synthetic load-time helper commands and automatically surfaces
user actions added via `egaf-register-action'."
  (declare (indent 2) (doc-string 3))
  (let* ((banner-fn (when (eq (car body) :banner) (cadr body)))
         (rows (if (eq (car body) :banner) (cddr body) body)))
    `(transient-define-prefix ,name ()
       ,doc
       [:class transient-subgroups
        ,@(when banner-fn
            (list :description
                  `(lambda ()
                     (or (funcall ,banner-fn (egaf-app-find ',app-name))
                         ,(format "%s Control Panel" app-name)))))
        :setup-children
        (lambda (_)
          (egaf--build-transient-subgroups ',name ',app-name ',rows))])))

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
      (pop-to-buffer buf))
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

(cl-defun egaf-command-button (command &key label icon (variant 'secondary)
                                       (size 'md) width key id style)
  "Create a button bound to Emacs interactive COMMAND with live keycap hint."
  (let* ((lbl (or label (symbol-name command)))
         (kstr (egaf-command-keys command)))
    (egaf-button lbl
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
      (let ((cw (if (display-graphic-p) (max 6 (frame-char-width)) 9))
            (lh (if (display-graphic-p) (max 12 (line-pixel-height)) 18)))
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
        (egaf-badge (format "%d bufs" (length bufs)) :variant 'accent :size 'xs))
      (egaf-divider)
      (egaf-scroll :scroll-id 'egaf-sb-scroll :flex 1.0 :width 'fill :padding 12.0
        (egaf-vstack :width 'fill :gap 12.0
          ;; Quick Emacs Commands
          (egaf-vstack :width 'fill :gap 6.0
            (egaf-text "EMACS COMMANDS" :size 10.0 :weight 'bold
                       :color (egaf-style-get st :text-subtle))
            (egaf-hstack :width 'fill :gap 6.0 :wrap t
              (egaf-command-button #'find-file :label "Find File" :size 'sm)
              (egaf-command-button #'switch-to-buffer :label "Buffers" :size 'sm)
              (egaf-command-button #'save-some-buffers :label "Save All" :size 'sm)))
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
