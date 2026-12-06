;;; egfx-game-keys.el --- Schema-registered keybinding store & centered rebind modal -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Inversion-of-control (IoC) customizable game keybinding registry and
;; centered floating child-frame rebinding UI (`*egfx-keybindings*').
;; Contains zero hardcoded game engine profiles: each runtime registers its
;; own profile schema and arrow-key-first defaults via
;; `egfx-game-keys-register'.  Overrides persist to JSON and broadcast live
;; via `egfx-game-keys-change-hook'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egfx)
(require 'egfx-game-i18n)
(require 'egfx-game-guide)

(defcustom egfx-game-keys-file
  (expand-file-name "egfx-game/keybindings.json" user-emacs-directory)
  "JSON file persisting user-customized game keybindings across sessions."
  :type 'file
  :group 'egfx-game)

(defvar egfx-game-keys-change-hook nil
  "Hook run with `(PROFILE)' whenever keybindings for PROFILE are updated.")

(defvar egfx-game-keys--registry nil
  "Ordered alist of `(PROFILE . (:title LABEL :actions ((ACT LABEL KEY) ...)))'.")

(defvar egfx-game-keys--overrides nil
  "In-memory cache of user key overrides per profile.")

(defvar egfx-game-keys--loaded nil
  "Non-nil once `egfx-game-keys-file' has been loaded.")

(cl-defun egfx-game-keys-register (profile &key title actions)
  "Register customizable keybinding schema PROFILE with TITLE and ACTIONS.
TITLE and each action LABEL may be a plain string or a bilingual plist
`(:en EN :zh ZH)'.  ACTIONS is a list of `(ACTION-SYM LABEL DEFAULT-KEY-SYM)'
entries.  Re-registering PROFILE replaces its schema while preserving overrides."
  (unless (and (symbolp profile) (listp actions) actions)
    (user-error "Invalid key profile registration: %S" profile))
  (let ((entry (cons profile (list :title (or title (symbol-name profile))
                                   :actions actions))))
    (if-let* ((cell (assq profile egfx-game-keys--registry)))
        (setcdr cell (cdr entry))
      (setq egfx-game-keys--registry
            (append egfx-game-keys--registry (list entry)))))
  profile)

(defun egfx-game-keys-profiles ()
  "Return ordered list of registered keybinding profile symbols."
  (mapcar #'car egfx-game-keys--registry))

(defun egfx-game-keys-hid-code (key-sym)
  "Return canonical USB HID code for KEY-SYM, or nil if unknown."
  (egfx-hid-code key-sym))

(defun egfx-game-keys-key-label (key-sym)
  "Return crisp human-readable display string for KEY-SYM."
  (pcase key-sym
    ('up "↑")
    ('down "↓")
    ('left "←")
    ('right "→")
    ('space "Space")
    ('return "Enter")
    ('tab "Tab")
    ('escape "ESC")
    ('backspace "Backspace")
    ('lshift "Shift")
    ('rshift "RShift")
    ('lctrl "Ctrl")
    ('rctrl "RCtrl")
    ('lalt "Alt")
    ('ralt "RAlt")
    ('lsuper "Super")
    ('rsuper "RSuper")
    ('comma ",")
    ('period ".")
    ('slash "/")
    ('backslash "\\")
    ('grave "`")
    ('minus "-")
    ('equal "=")
    ('lbracket "[")
    ('rbracket "]")
    ('semicolon ";")
    ('apostrophe "'")
    ((pred symbolp) (upcase (symbol-name key-sym)))
    (_ (format "%s" key-sym))))

(defun egfx-game-keys--load ()
  "Load saved overrides from `egfx-game-keys-file' once."
  (unless egfx-game-keys--loaded
    (setq egfx-game-keys--loaded t
          egfx-game-keys--overrides nil)
    (when (and (stringp egfx-game-keys-file) (file-readable-p egfx-game-keys-file))
      (condition-case nil
          (let* ((json-object-type 'alist)
                 (json-key-type 'symbol)
                 (data (json-read-file egfx-game-keys-file)))
            (when (listp data)
              (setq egfx-game-keys--overrides
                    (mapcar
                     (lambda (p-entry)
                       (cons (car p-entry)
                             (mapcar (lambda (kv)
                                       (cons (car kv)
                                             (if (stringp (cdr kv))
                                                 (intern (cdr kv))
                                               (cdr kv))))
                                     (cdr p-entry))))
                     data))))
        (error nil)))))

(defun egfx-game-keys--save ()
  "Persist `egfx-game-keys--overrides' to `egfx-game-keys-file'."
  (when (stringp egfx-game-keys-file)
    (make-directory (file-name-directory egfx-game-keys-file) t)
    (let ((payload
           (mapcar
            (lambda (p-entry)
              (cons (symbol-name (car p-entry))
                    (mapcar (lambda (kv)
                              (cons (symbol-name (car kv))
                                    (symbol-name (cdr kv))))
                            (cdr p-entry))))
            egfx-game-keys--overrides)))
      (with-temp-file egfx-game-keys-file
        (insert (json-encode payload) "\n")))))

(defun egfx-game-keys-get (profile)
  "Return effective `((ACTION . KEY-SYM) ...)' bindings alist for PROFILE."
  (egfx-game-keys--load)
  (let* ((meta (cdr (assq profile egfx-game-keys--registry)))
         (actions (plist-get meta :actions))
         (ovr (cdr (assq profile egfx-game-keys--overrides))))
    (mapcar (lambda (spec)
              (let* ((act (nth 0 spec))
                     (def (nth 2 spec))
                     (custom (assq act ovr)))
                (cons act (if custom (cdr custom) def))))
            actions)))

(defun egfx-game-keys-action-label (profile action)
  "Return formatted keycap string for ACTION in PROFILE."
  (let ((k (cdr (assq action (egfx-game-keys-get profile)))))
    (if k
        (egfx-game-keys-key-label k)
      (egfx-game-t "Unbound" "未绑定"))))

(defun egfx-game-keys-set (profile action key-sym)
  "Bind ACTION in PROFILE to KEY-SYM, persist to disk, and notify live games."
  (egfx-game-keys--load)
  (unless (assq profile egfx-game-keys--registry)
    (user-error "Unregistered keybinding profile: %S" profile))
  (unless (egfx-game-keys-hid-code key-sym)
    (user-error "Unsupported key symbol: %S" key-sym))
  (let* ((p-entry (assq profile egfx-game-keys--overrides))
         (alist (if p-entry (cdr p-entry) nil))
         (updated (cons (cons action key-sym)
                        (assq-delete-all action (copy-alist alist)))))
    (if p-entry
        (setcdr p-entry updated)
      (push (cons profile updated) egfx-game-keys--overrides)))
  (egfx-game-keys--save)
  (run-hook-with-args 'egfx-game-keys-change-hook profile)
  key-sym)

(defun egfx-game-keys-reset (profile)
  "Reset PROFILE to registered defaults and notify live games."
  (egfx-game-keys--load)
  (setq egfx-game-keys--overrides (assq-delete-all profile egfx-game-keys--overrides))
  (egfx-game-keys--save)
  (run-hook-with-args 'egfx-game-keys-change-hook profile)
  (egfx-game-keys-get profile))

;; ---------------------------------------------------------------------------
;; Centered Floating Child-Frame Interactive Rebind UI
;; ---------------------------------------------------------------------------

(defun egfx-game-keys--event-to-sym (ev)
  "Convert an Emacs `read-key' event EV into a canonical HID key symbol, or nil."
  (cond
   ((eq ev 'up) 'up)
   ((eq ev 'down) 'down)
   ((eq ev 'left) 'left)
   ((eq ev 'right) 'right)
   ((memq ev '(return 13)) 'return)
   ((memq ev '(tab 9)) 'tab)
   ((memq ev '(backspace 127)) 'backspace)
   ((memq ev '(?\s 32)) 'space)
   ((eq ev ?,) 'comma)
   ((eq ev ?.) 'period)
   ((eq ev ?/) 'slash)
   ((eq ev ?`) 'grave)
   ((eq ev ?-) 'minus)
   ((eq ev ?=) 'equal)
   ((eq ev ?\;) 'semicolon)
   ((eq ev ?') 'apostrophe)
   ((eq ev ?\[) 'lbracket)
   ((eq ev ?\]) 'rbracket)
   ((eq ev ?\\) 'backslash)
   ((and (integerp ev) (<= ?a (downcase ev) ?z))
    (intern (char-to-string (downcase ev))))
   ((and (integerp ev) (<= ?0 ev ?9))
    (intern (char-to-string ev)))
   (t nil)))

(defvar-local egfx-game-keys--ui-profile nil)
(defvar-local egfx-game-keys--ui-title nil)
(defvar-local egfx-game-keys--ui-prompt nil)
(defvar egfx-game-keys--parent-frame nil
  "Top-level parent frame that opened the centered keybinding popup.")

(defun egfx-game-keys--ui-close ()
  "Close the centered `*egfx-keybindings*' popup cleanly."
  (let ((parent egfx-game-keys--parent-frame))
    (egfx-game--modal-hide 'keys parent)
    (when-let* ((buf (get-buffer "*egfx-keybindings*")))
      (dolist (win (get-buffer-window-list buf nil t))
        (when (and (window-live-p win) (not (one-window-p t (window-frame win))))
          (delete-window win))))))

(defun egfx-game-keys--profile-title (profile &optional override)
  "Return localized display title for PROFILE, honoring optional OVERRIDE."
  (let* ((meta (cdr (assq profile egfx-game-keys--registry)))
         (raw (or override (plist-get meta :title) (symbol-name profile))))
    (or (egfx-game-t raw) (symbol-name profile))))

(defun egfx-game-keys--action-desc (profile action)
  "Return localized human-readable label for ACTION in registered PROFILE."
  (let* ((meta (cdr (assq profile egfx-game-keys--registry)))
         (spec (assq action (plist-get meta :actions))))
    (or (egfx-game-t (nth 1 spec)) (symbol-name action))))

(defun egfx-game-keys--ui-rebind-action (profile action)
  "Interactively prompt for a new key for ACTION in PROFILE."
  (let* ((desc (egfx-game-keys--action-desc profile action))
         (prompt (format (egfx-game-t
                          "Press new key for [%s] (arrows, letters, digits, Space, Enter; S=Shift / C=Ctrl, C-g to cancel)"
                          "按下「%s」的新按键（支持方向键、字母、数字、空格、回车；S=Shift / C=Ctrl，C-g 取消）")
                         desc)))
    (setq egfx-game-keys--ui-prompt prompt)
    (egfx-game-keys--ui-render)
    (redisplay t)
    (unwind-protect
        (let* ((ev (read-key prompt))
               (sym (cond
                     ((eq ev ?S) 'lshift)
                     ((eq ev ?C) 'lctrl)
                     (t (egfx-game-keys--event-to-sym ev)))))
          (if (not sym)
              (setq egfx-game-keys--ui-prompt
                    (format (egfx-game-t
                             "✗ Unsupported key %S (use arrows, letters, digits, Space, or Enter)"
                             "✗ 不支持按键 %S，请改用方向键、字母、数字、空格或回车")
                            ev))
            (egfx-game-keys-set profile action sym)
            (setq egfx-game-keys--ui-prompt
                  (format (egfx-game-t
                           "✓ [%s] bound to %s"
                           "✓ 「%s」已设为 %s")
                          desc (egfx-game-keys-key-label sym)))))
      (unless (or (string-prefix-p "✓" (or egfx-game-keys--ui-prompt ""))
                  (string-prefix-p "✗" (or egfx-game-keys--ui-prompt "")))
        (setq egfx-game-keys--ui-prompt nil))
      (egfx-game-keys--ui-render))))

(defun egfx-game-keys--ui-btn (label fn &optional face)
  "Create clickable inline button LABEL running FN with FACE."
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1] (lambda (_e) (interactive "e") (funcall fn)))
    (define-key map (kbd "RET") (lambda () (interactive) (funcall fn)))
    (propertize label
                'face (or face '(:weight bold :foreground "#38bdf8"))
                'mouse-face 'highlight
                'pointer 'hand
                'keymap map
                'local-map map)))

(defun egfx-game-keys--ui-render ()
  "Render the centered `*egfx-keybindings*' modal buffer."
  (let* ((inhibit-read-only t)
         (profile egfx-game-keys--ui-profile)
         (title (egfx-game-keys--profile-title profile egfx-game-keys--ui-title))
         (status egfx-game-keys--ui-prompt)
         (rule (propertize (make-string 54 ?─) 'face '(:foreground "#1e293b")))
         (line (line-number-at-pos))
         (idx 0))
    (erase-buffer)
    (insert "\n"
            (propertize (format (egfx-game-t "Keybindings  ·  %s" "按键设置  ·  %s") title)
                        'face '(:weight bold :height 1.18 :foreground "#f8fafc"))
            "\n" rule "\n"
            (propertize (egfx-game-t
                         "Select an action and press Enter or click Edit. Changes save immediately."
                         "选择操作项后按 Enter 或点击右侧修改，设置实时保存生效。")
                        'face '(:foreground "#94a3b8"))
            "\n\n")
    ;; Dynamic profile tabs from registered runtimes (zero hardcoded profiles!)
    (dolist (reg egfx-game-keys--registry)
      (setq idx (1+ idx))
      (let* ((psym (car reg))
             (ptit (egfx-game-keys--profile-title psym)))
        (when (> idx 1) (insert "   "))
        (insert (egfx-game-keys--ui-btn
                 (format "  %s  " ptit)
                 (let ((p psym))
                   (lambda () (egfx-game-keys-customize p)))
                 (if (eq psym profile)
                     '(:weight bold :foreground "#0b0f17" :background "#e2e8f0")
                   '(:foreground "#94a3b8" :background "#161f30"))))))
    (insert "\n\n")
    (dolist (pair (egfx-game-keys-get profile))
      (let* ((act (car pair))
             (ksym (cdr pair))
             (desc (egfx-game-keys--action-desc profile act))
             (kstr (format " %s " (egfx-game-keys-key-label ksym)))
             (pad (max 2 (- 22 (string-width desc))))
             (kpad (max 2 (- 14 (string-width kstr))))
             (rebind-fn (let ((p profile) (a act))
                          (lambda () (egfx-game-keys--ui-rebind-action p a))))
             (bol (point)))
        (insert "  "
                (propertize desc 'face '(:foreground "#e2e8f0"))
                (make-string pad ?\s)
                (propertize kstr 'face '(:weight semi-bold :foreground "#f8fafc" :background "#243146"))
                (make-string kpad ?\s)
                (egfx-game-keys--ui-btn (egfx-game-t "  Edit  " "  修改  ")
                                        rebind-fn
                                        '(:foreground "#cbd5e1" :background "#1c2638"))
                "\n")
        (put-text-property bol (point) 'egfx-game-keys-action act)))
    (insert "\n")
    (when (and (stringp status) (not (string-empty-p status)))
      (insert (propertize status
                          'face (cond
                                 ((string-prefix-p "✓" status) '(:weight semi-bold :foreground "#34d399"))
                                 ((string-prefix-p "✗" status) '(:weight semi-bold :foreground "#fb7185"))
                                 (t '(:weight semi-bold :foreground "#fbbf24"))))
              "\n"))
    (insert rule "\n\n"
            (egfx-game-keys--ui-btn (egfx-game-t "  Reset Defaults  " "  恢复默认  ")
                                    (lambda ()
                                      (egfx-game-keys-reset profile)
                                      (setq egfx-game-keys--ui-prompt
                                            (egfx-game-t "✓ Restored default keybindings"
                                                         "✓ 已恢复默认按键配置"))
                                      (egfx-game-keys--ui-render))
                                    '(:foreground "#e2e8f0" :background "#1c2638"))
            "   "
            (egfx-game-keys--ui-btn (egfx-game-t "  Done  " "  完成  ")
                                    #'egfx-game-keys--ui-close
                                    '(:weight bold :foreground "#0b0f17" :background "#f1f5f9"))
            "\n\n")
    (indent-rigidly (point-min) (point-max) 3)
    (goto-char (point-min))
    (forward-line (max 6 (min (1- (count-lines (point-min) (point-max))) (1- line))))))

(defun egfx-game-keys-customize (&optional profile title)
  "Open centered keybinding modal for registered PROFILE.
Optional TITLE overrides the profile's registered display title."
  (interactive
   (let ((profs (egfx-game-keys-profiles)))
     (unless profs
       (user-error "No game keybinding profiles registered yet"))
     (list (intern (completing-read
                    (egfx-game-t "Select keybinding profile: "
                                 "选择要改键的游戏类型: ")
                    (mapcar #'symbol-name profs) nil t)))))
  (let* ((profs (egfx-game-keys-profiles))
         (prof (if (and profile (assq profile egfx-game-keys--registry))
                   profile
                 (car profs)))
         (parent (egfx-game--top-frame (selected-frame)))
         (buf (get-buffer-create "*egfx-keybindings*"))
         (cols 72)
         (rows 20))
    (unless prof
      (user-error "No game keybinding profiles registered yet"))
    (setq egfx-game-keys--parent-frame parent)
    (with-current-buffer buf
      (when (bound-and-true-p display-line-numbers-mode)
        (display-line-numbers-mode -1))
      (setq-local buffer-read-only t
                  cursor-type 'box
                  cursor-in-non-selected-windows nil
                  truncate-lines t
                  mode-line-format nil
                  header-line-format nil
                  line-spacing 0.18
                  egfx-game-keys--ui-profile prof
                  egfx-game-keys--ui-title title
                  egfx-game-keys--ui-prompt nil)
      (let ((map (make-sparse-keymap)))
        (define-key map (kbd "q") (lambda () (interactive) (egfx-game-keys--ui-close)))
        (define-key map (kbd "<escape>") (lambda () (interactive) (egfx-game-keys--ui-close)))
        (define-key map (kbd "n") #'next-line)
        (define-key map (kbd "p") #'previous-line)
        (define-key map (kbd "<down>") #'next-line)
        (define-key map (kbd "<up>") #'previous-line)
        (define-key map (kbd "RET")
                    (lambda ()
                      (interactive)
                      (when-let* ((act (get-text-property (point) 'egfx-game-keys-action)))
                        (egfx-game-keys--ui-rebind-action egfx-game-keys--ui-profile act))))
        (cl-loop for i from 1 to 9
                 for reg in egfx-game-keys--registry do
                 (let ((target (car reg)))
                   (define-key map (kbd (number-to-string i))
                               (lambda () (interactive) (egfx-game-keys-customize target)))))
        (define-key map (kbd "R")
                    (lambda ()
                      (interactive)
                      (egfx-game-keys-reset egfx-game-keys--ui-profile)
                      (setq egfx-game-keys--ui-prompt
                            (egfx-game-t "✓ Restored default keybindings"
                                         "✓ 已恢复默认按键配置"))
                      (egfx-game-keys--ui-render)))
        (use-local-map map))
      (egfx-game-keys--ui-render)
      (let ((mw 54)
            (lc 0))
        (save-excursion
          (goto-char (point-min))
          (while (not (eobp))
            (setq mw (max mw (string-width (buffer-substring-no-properties
                                            (line-beginning-position)
                                            (line-end-position))))
                  lc (1+ lc))
            (forward-line 1)))
        (setq cols (min 68 (+ mw 2))
              rows (max 14 lc))))
    (egfx-game--modal-show 'keys buf parent cols rows "#334155" "#0f1522" 'box)
    buf))

(provide 'egfx-game-keys)
;;; egfx-game-keys.el ends here
