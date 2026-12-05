;;; egfx-retro-shell.el --- Reusable game-host buffer shell, HUD and transient menu -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Generic interactive game-host buffer shell for `egfx-retro' (kept free of
;; Libretro-specific discovery logic so it can cleanly extract into a shared
;; game-shell library once a second native game consumes it).
;;
;; Provides `egfx-retro-mode', a compact clickable `header-line' HUD (leaving
;; the user's `mode-line' intact), raw-keyboard focus indicators, `ESC' return
;; to Emacs, save-slot management, and the `?` `transient' control menu.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'transient)
(require 'egfx)
(require 'egfx-game)
(require 'egfx-retro-backend)

(egfx-game-keys-register
 'retro
 :title "复古主机"
 :actions '((up     "向上"       up)
            (down   "向下"       down)
            (left   "向左"       left)
            (right  "向右"       right)
            (b      "B 键（跳跃 / 取消）" z)
            (a      "A 键（确认 / 动作）" x)
            (x      "X 键（副动作）"     c)
            (y      "Y 键（副动作）"     v)
            (l      "L 肩键（暂存 / 左）" q)
            (r      "R 肩键（暂存 / 右）" e)
            (start  "开始 / 暂停"        return)
            (select "选择"               tab)))

(defgroup egfx-retro nil
  "Hardware-accelerated Libretro retro game console inside Emacs."
  :group 'games
  :prefix "egfx-retro-")

(defcustom egfx-retro-default-fit 'contain
  "Default pixel blitter aspect-fit policy for `egfx-retro' surfaces.
`contain' preserves aspect ratio with dark pillarbox/letterbox bars,
`integer' scales by the largest clean integer multiple, and `fill' stretches."
  :type '(choice (const :tag "Contain (aspect ratio)" contain)
                 (const :tag "Integer (pixel-perfect)" integer)
                 (const :tag "Fill (stretch)" fill))
  :group 'egfx-retro)

(defcustom egfx-retro-default-filter 'nearest
  "Default GPU texture sampling filter for `egfx-retro' surfaces.
`nearest' keeps pixel art crisp; `linear' applies smooth bilinear filtering."
  :type '(choice (const :tag "Nearest (crisp pixels)" nearest)
                 (const :tag "Linear (smooth)" linear))
  :group 'egfx-retro)

(defcustom egfx-retro-default-volume 0.8
  "Default audio volume for `egfx-retro' sessions (0.0 to 1.0)."
  :type 'number
  :group 'egfx-retro)

(defcustom egfx-retro-auto-pause-on-blur nil
  "When non-nil, automatically pause emulation when the game loses raw key focus."
  :type 'boolean
  :group 'egfx-retro)

(defcustom egfx-retro-saves-directory
  (expand-file-name "egfx-retro/saves" user-emacs-directory)
  "Directory storing persistent SRAM files and save-state slots."
  :type 'directory
  :group 'egfx-retro)

(defcustom egfx-retro-system-directory
  (expand-file-name "egfx-retro/system" user-emacs-directory)
  "Directory storing optional Libretro system/BIOS files."
  :type 'directory
  :group 'egfx-retro)

(defcustom egfx-retro-keymap
  '((up . up) (down . down) (left . left) (right . right)
    (z . b) (x . a) (c . x) (v . y)
    (q . l) (e . r)
    (return . start) (tab . select))
  "Default arrow-key-first alist mapping HID key symbols to Libretro buttons."
  :type '(alist :key-type symbol :value-type symbol)
  :group 'egfx-retro)

;; Per-buffer game session state
(defvar-local egfx-retro--canvas nil "Live `egfx-canvas' in this game buffer.")
(defvar-local egfx-retro--core-path nil "Loaded Libretro core path or builtin sentinel.")
(defvar-local egfx-retro--rom-path nil "Loaded ROM file path, or nil for demo.")
(defvar-local egfx-retro--title "egfx-retro" "Display title shown in header-line.")
(defvar-local egfx-retro--paused nil "Non-nil when emulation is paused.")
(defvar-local egfx-retro--muted nil "Non-nil when audio is muted.")
(defvar-local egfx-retro--speed 1.0 "Current emulation speed multiplier.")
(defvar-local egfx-retro--fit 'contain "Active aspect-fit mode.")
(defvar-local egfx-retro--filter 'nearest "Active pixel sampling filter.")
(defvar-local egfx-retro--slot 1 "Active save-state slot (0..9).")
(defvar-local egfx-retro--fps 0.0 "Latest measured FPS.")
(defvar-local egfx-retro--frame-w 0 "Latest core frame width.")
(defvar-local egfx-retro--frame-h 0 "Latest core frame height.")
(defvar-local egfx-retro--game-focused nil
  "Non-nil when OS raw keyboard focus is on the game canvas.")

(defun egfx-retro--effective-keymap ()
  "Build live `(HID-KEY . LIBRETRO-BTN)' alist from `egfx-game-keys' `'retro'."
  (mapcar (lambda (entry) (cons (cdr entry) (car entry)))
          (egfx-game-keys-get 'retro)))

(defun egfx-retro--sync-live-keymaps (profile)
  "Push updated `'retro' keybindings live to all active `egfx-retro' sessions."
  (when (eq profile 'retro)
    (let ((enc (egfx-retro--encode-keymap (egfx-retro--effective-keymap))))
      (dolist (buf (buffer-list))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when (and (derived-mode-p 'egfx-retro-mode)
                       egfx-retro--canvas
                       (egfx-live-p egfx-retro--canvas))
              (ignore-errors (egfx-retro--call egfx-retro--canvas 'set-keymap enc))
              (force-mode-line-update))))))))

(add-hook 'egfx-game-keys-change-hook #'egfx-retro--sync-live-keymaps)

(defun egfx-retro--ensure-buffer ()
  "Signal a `user-error' unless current buffer has a live `egfx-retro' canvas."
  (unless (and (derived-mode-p 'egfx-retro-mode)
               egfx-retro--canvas
               (egfx-live-p egfx-retro--canvas))
    (user-error "Current buffer is not a live egfx-retro session")))

(defun egfx-retro--state-file-path (slot)
  "Return the save-state file path for numeric SLOT in the current game buffer."
  (let* ((base (cond
                ((and (stringp egfx-retro--rom-path)
                      (not (string-empty-p egfx-retro--rom-path)))
                 (file-name-base egfx-retro--rom-path))
                ((equal egfx-retro--core-path egfx-retro--builtin-demo-core)
                 "builtin-demo")
                (t "session")))
         (safe (replace-regexp-in-string "[^A-Za-z0-9._-]+" "_" base)))
    (expand-file-name (format "%s.state%d" safe slot) egfx-retro-saves-directory)))

(defun egfx-retro--hl-button (label help fn &optional face)
  "Construct a clickable `header-line' button LABEL invoking FN."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let ((win (posn-window (event-start ev))))
                    (when (window-live-p win)
                      (with-selected-window win
                        (funcall fn))))))
    (propertize label
                'face (or face 'mode-line-emphasis)
                'mouse-face 'highlight
                'help-echo help
                'local-map map)))

(defun egfx-retro--hl-sep ()
  "Return a subtle muted vertical hairline separator for `header-line'."
  (propertize "  │  " 'face 'shadow))

(defun egfx-retro--lookup-catalog-meta ()
  "Find catalog metadata matching current `egfx-retro' buffer, or nil."
  (when (boundp 'egfx-retro-game-catalog)
    (let ((rom (and (stringp egfx-retro--rom-path)
                    (file-name-nondirectory egfx-retro--rom-path)))
          (ttl (downcase (or egfx-retro--title ""))))
      (cl-find-if
       (lambda (g)
         (or (and rom (equal (plist-get g :filename) rom))
             (string-match-p (regexp-quote (downcase (or (plist-get g :title) ""))) ttl)))
       egfx-retro-game-catalog))))

(defun egfx-retro--focus-canvas (&optional quiet retry)
  "Grab OS raw keyboard focus for the active `egfx-retro' canvas.
When RETRY is non-nil and the immediate grab fails, retry once after 30 ms."
  (when (and egfx-retro--canvas (egfx-live-p egfx-retro--canvas))
    (if (egfx-grab-focus egfx-retro--canvas)
        (progn
          (setq egfx-retro--game-focused t)
          (egfx-retro--refresh-hud)
          t)
      (when retry
        (let ((buf (current-buffer)))
          (run-at-time 0.03 nil
                       (lambda (b)
                         (when (and (buffer-live-p b) (eq (current-buffer) b))
                           (with-current-buffer b
                             (egfx-retro--focus-canvas t nil))))
                       buf)))
      (unless quiet
        (message "点击游戏画面即可切入低延迟操控，按 ESC 返回 Emacs"))
      nil)))

(defun egfx-retro--guide-spec ()
  "Build dynamic `egfx-game-guide-show' spec for current `egfx-retro' buffer."
  (let* ((meta (egfx-retro--lookup-catalog-meta))
         (k (lambda (act) (egfx-game-keys-action-label 'retro act)))
         (buf (current-buffer))
         (title (or (plist-get meta :title) egfx-retro--title "egfx-retro"))
         (goal (or (plist-get meta :goal)
                   "方向键控制移动，按 Start 开始游戏；支持实时存档与时光倒带。")))
    (list :title title
          :goal goal
          :controls (list (cons (format "%s %s %s %s"
                                        (funcall k 'up) (funcall k 'down)
                                        (funcall k 'left) (funcall k 'right))
                                "方向键移动 / 选单")
                          (cons (funcall k 'b) "B 键（跳跃 / 取消 / 逆时针旋转）")
                          (cons (funcall k 'a) "A 键（确认 / 冲刺 / 顺时针旋转）")
                          (cons (format "%s / %s" (funcall k 'l) (funcall k 'r)) "L / R 肩键（暂存 / 切换）")
                          (cons (funcall k 'start) "开始 / 游戏内暂停（Start）")
                          (cons "ESC" "释放游戏焦点，切回 Emacs 控制"))
          :gamepad "手柄即插即用：十字键/左摇杆 移动 · B/A 动作 · Start 开始"
          :emacs-keys '(("Enter" . "回到游戏") ("p" . "暂停") ("r" . "重开")
                        ("s/l" . "存/读档") ("u" . "倒带") ("K" . "改键")
                        ("M" . "高级菜单") ("?" . "隐/显说明") ("b" . "大厅") ("q" . "退出"))
          :key-profile 'retro
          :owner buf
          :focus-fn (lambda ()
                      (when (buffer-live-p buf)
                        (with-current-buffer buf
                          (egfx-retro--focus-canvas)))))))

(defun egfx-retro--toggle-guide ()
  "Toggle centered controls popup for current `egfx-retro'."
  (egfx-retro--ensure-buffer)
  (egfx-game-guide-show (egfx-retro--guide-spec) t))

(defun egfx-retro--open-keybindings ()
  "Open centered keybinding customizer for `egfx-retro'."
  (egfx-game-keys-customize 'retro))

(defun egfx-retro--return-hub ()
  "Return from `egfx-retro' to the registered game hub or close window."
  (egfx-game-open-hub))

(defun egfx-retro--render-header-line ()
  "Render restrained product-grade HUD in `header-line'."
  (let* ((sep (propertize "  │  " 'face 'shadow))
         (fps-str (if egfx-retro--paused
                      "已暂停"
                    (format "%.0f fps" egfx-retro--fps)))
         (focus-badge
          (if egfx-retro--game-focused
              (propertize "● 操控中"
                          'face '(:weight medium :foreground "#34d399")
                          'help-echo "键盘已接管游戏，按 ESC 返回 Emacs")
            (egfx-retro--hl-button
             "○ 点击操控"
             "点击画面或按 Enter 切入游戏操控（按 ESC 返回 Emacs）"
             (lambda () (egfx-retro--focus-canvas nil t))
             '(:weight medium :foreground "#fbbf24")))))
    (concat
     "  "
     (egfx-retro--hl-button "≡" "高级菜单 (M)" #'egfx-retro-menu 'shadow)
     "  "
     (propertize (or egfx-retro--title "egfx-retro") 'face '(:weight bold :foreground "#f8fafc"))
     "  "
     (propertize fps-str 'face (if egfx-retro--paused 'warning 'shadow))
     sep
     focus-badge
     sep
     (egfx-retro--hl-button
      (if egfx-retro--paused "继续" "暂停")
      "暂停 / 继续 (p)" #'egfx-retro-pause
      (if egfx-retro--paused 'warning 'default))
     "  "
     (egfx-retro--hl-button "重开" "重新开始 (r)" #'egfx-retro-reset 'default)
     "  "
     (egfx-retro--hl-button
      (format "存%d" egfx-retro--slot)
      "快速存档 (s)" #'egfx-retro-save-state 'default)
     "  "
     (egfx-retro--hl-button
      (format "读%d" egfx-retro--slot)
      "快速读档 (l)" #'egfx-retro-load-state 'default)
     "  "
     (egfx-retro--hl-button "倒带" "时光倒带 (u)" #'egfx-retro-rewind 'default)
     "  "
     (egfx-retro--hl-button
      (if egfx-retro--muted "静音" "声音")
      "切换静音 (m)" #'egfx-retro-toggle-mute
      (if egfx-retro--muted 'warning 'default))
     sep
     (egfx-retro--hl-button "按键" "按键设置 (K)" #'egfx-retro--open-keybindings 'default)
     "  "
     (egfx-retro--hl-button "说明" "操作说明 (?)" #'egfx-retro--toggle-guide 'default)
     (if (functionp egfx-game-hub-function)
         (concat "  " (egfx-retro--hl-button "返回" "返回游戏库 (b)" #'egfx-retro--return-hub 'shadow))
       ""))))

(defun egfx-retro--refresh-hud (&optional buffer)
  "Force `header-line' redraw in BUFFER (default current buffer)."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (force-mode-line-update)))))

(defun egfx-retro--handle-native-event (buffer ev)
  "Handle native provider event EV for game BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (pcase (plist-get ev :type)
        ('stats
         (setq egfx-retro--fps (float (or (plist-get ev :fps) 0.0))
               egfx-retro--paused (and (plist-get ev :paused) t)
               egfx-retro--muted (and (plist-get ev :muted) t)
               egfx-retro--frame-w (or (plist-get ev :width) egfx-retro--frame-w)
               egfx-retro--frame-h (or (plist-get ev :height) egfx-retro--frame-h))
         (force-mode-line-update))
        ((or 'focus-in 'focus-gained)
         (setq egfx-retro--game-focused t)
         (force-mode-line-update))
        ((or 'focus-out 'focus-lost)
         (setq egfx-retro--game-focused nil)
         (when (and egfx-retro-auto-pause-on-blur
                    (not egfx-retro--paused)
                    egfx-retro--canvas
                    (egfx-live-p egfx-retro--canvas))
           (ignore-errors (egfx-retro-pause t)))
         (force-mode-line-update))))))

(defun egfx-retro--cleanup-buffer ()
  "Close the live `egfx-canvas' cleanly when this `egfx-retro' buffer is killed."
  (when (and egfx-retro--canvas (egfx-live-p egfx-retro--canvas))
    (ignore-errors (egfx-close egfx-retro--canvas)))
  (setq egfx-retro--canvas nil))

(defvar-keymap egfx-retro-mode-map
  :doc "Keymap for `egfx-retro-mode' when Emacs holds keyboard focus."
  "RET" (lambda () (interactive) (egfx-retro--focus-canvas))
  "<up>" (lambda () (interactive) (egfx-retro--focus-canvas))
  "<down>" (lambda () (interactive) (egfx-retro--focus-canvas))
  "<left>" (lambda () (interactive) (egfx-retro--focus-canvas))
  "<right>" (lambda () (interactive) (egfx-retro--focus-canvas))
  "?" (lambda () (interactive) (egfx-retro--toggle-guide))
  "h" (lambda () (interactive) (egfx-retro--toggle-guide))
  "K" (lambda () (interactive) (egfx-retro--open-keybindings))
  "M" #'egfx-retro-menu
  "b" (lambda () (interactive) (egfx-retro--return-hub))
  "p" #'egfx-retro-pause
  "SPC" #'egfx-retro-pause
  "r" #'egfx-retro-reset
  "u" #'egfx-retro-rewind
  "DEL" #'egfx-retro-rewind
  "s" #'egfx-retro-save-state
  "l" #'egfx-retro-load-state
  "m" #'egfx-retro-toggle-mute
  "f" #'egfx-retro-cycle-fit
  "n" #'egfx-retro-cycle-filter
  "TAB" #'egfx-retro-toggle-fast-forward
  "g" (lambda () (interactive) (when egfx-retro--canvas (egfx-refresh egfx-retro--canvas)))
  "q" #'quit-window
  "Q" #'kill-current-buffer
  "0" (lambda () (interactive) (egfx-retro-select-slot 0))
  "1" (lambda () (interactive) (egfx-retro-select-slot 1))
  "2" (lambda () (interactive) (egfx-retro-select-slot 2))
  "3" (lambda () (interactive) (egfx-retro-select-slot 3))
  "4" (lambda () (interactive) (egfx-retro-select-slot 4))
  "5" (lambda () (interactive) (egfx-retro-select-slot 5))
  "6" (lambda () (interactive) (egfx-retro-select-slot 6))
  "7" (lambda () (interactive) (egfx-retro-select-slot 7))
  "8" (lambda () (interactive) (egfx-retro-select-slot 8))
  "9" (lambda () (interactive) (egfx-retro-select-slot 9)))

(define-derived-mode egfx-retro-mode special-mode "Retro"
  "Major mode hosting a hardware-accelerated `egfx-retro' game surface.
Click the game surface to play with zero-latency raw physical keys; press
`ESC' at any time to return focus to Emacs and use `?' for the control menu."
  :group 'egfx-retro
  (setq-local buffer-read-only t
              cursor-type nil
              truncate-lines t
              show-trailing-whitespace nil
              header-line-format '(:eval (egfx-retro--render-header-line)))
  (add-hook 'kill-buffer-hook #'egfx-retro--cleanup-buffer nil t))

;; ---------------------------------------------------------------------------
;; Public session control commands
;; ---------------------------------------------------------------------------

(defun egfx-retro-pause (&optional state)
  "Toggle pause in the current `egfx-retro' buffer, or set explicit STATE."
  (interactive)
  (egfx-retro--ensure-buffer)
  (let* ((want (if (null state) (not egfx-retro--paused) (and state t)))
         (method (if want 'pause 'resume)))
    (egfx-retro--call egfx-retro--canvas method)
    (setq egfx-retro--paused want)
    (egfx-retro--refresh-hud)
    want))

(defun egfx-retro-reset ()
  "Soft-reset the active game in the current `egfx-retro' buffer."
  (interactive)
  (egfx-retro--ensure-buffer)
  (egfx-retro--call egfx-retro--canvas 'reset)
  (setq egfx-retro--paused nil)
  (egfx-retro--refresh-hud)
  (message "egfx-retro: game reset")
  t)

(defun egfx-retro-select-slot (slot)
  "Select numeric save-state SLOT (`0' through `9') in the current buffer."
  (interactive "nSave slot (0-9): ")
  (egfx-retro--ensure-buffer)
  (unless (and (integerp slot) (<= 0 slot 9))
    (user-error "Save slot must be an integer 0..9: %S" slot))
  (setq egfx-retro--slot slot)
  (egfx-retro--refresh-hud)
  (message "egfx-retro: active save slot #%d" slot)
  slot)

(defun egfx-retro--state-thumb-path (slot)
  "Return thumbnail TIFF path matching save-state SLOT."
  (concat (egfx-retro--state-file-path slot) ".tiff"))

(defun egfx-retro-state-slots ()
  "Return a list of plists describing save-state slots 0..9 for this game."
  (egfx-retro--ensure-buffer)
  (cl-loop for s from 0 to 9
           for p = (egfx-retro--state-file-path s)
           for th = (egfx-retro--state-thumb-path s)
           for attrs = (and (file-exists-p p) (file-attributes p))
           collect (list :slot s
                         :exists (and attrs t)
                         :path p
                         :mtime (and attrs (file-attribute-modification-time attrs))
                         :thumbnail (and (file-exists-p th) th))))

(defun egfx-retro-save-state (&optional slot)
  "Save emulator state into SLOT (defaults to current buffer's active slot).
Also writes a companion TIFF thumbnail when running on a real GPU backend."
  (interactive)
  (egfx-retro--ensure-buffer)
  (let* ((s (or slot egfx-retro--slot))
         (path (egfx-retro--state-file-path s))
         (thumb (egfx-retro--state-thumb-path s)))
    (make-directory (file-name-directory path) t)
    (egfx-retro--call egfx-retro--canvas 'save-state path)
    (unless (eq (plist-get (egfx-canvas-info egfx-retro--canvas) :backend) 'mock)
      (when-let* ((tiff (ignore-errors (egfx-snapshot egfx-retro--canvas :format 'tiff))))
        (let ((coding-system-for-write 'no-conversion))
          (ignore-errors
            (with-temp-file thumb
              (set-buffer-multibyte nil)
              (insert tiff))))))
    (message "egfx-retro: saved slot #%d -> %s" s (file-name-nondirectory path))
    path))

(defun egfx-retro-rewind (&optional steps)
  "Rewind gameplay by STEPS snapshots (default 1) in the in-memory ring buffer."
  (interactive "p")
  (egfx-retro--ensure-buffer)
  (let* ((n (max 1 (or steps 1)))
         (rem (egfx-retro--call egfx-retro--canvas 'rewind-step n)))
    (when (integerp rem)
      (message "egfx-retro: rewound %d step(s) (%d left)" n rem))
    rem))

(defun egfx-retro-load-state (&optional slot)
  "Restore emulator state from SLOT (defaults to current buffer's active slot)."
  (interactive)
  (egfx-retro--ensure-buffer)
  (let* ((s (or slot egfx-retro--slot))
         (path (egfx-retro--state-file-path s)))
    (unless (or (eq (plist-get (egfx-canvas-info egfx-retro--canvas) :backend) 'mock)
                (file-exists-p path))
      (user-error "No save state found in slot #%d (%s)" s path))
    (egfx-retro--call egfx-retro--canvas 'load-state path)
    (message "egfx-retro: loaded slot #%d" s)
    path))

(defun egfx-retro-toggle-mute ()
  "Toggle audio mute in the current `egfx-retro' buffer."
  (interactive)
  (egfx-retro--ensure-buffer)
  (let ((next (not egfx-retro--muted)))
    (egfx-retro--call egfx-retro--canvas 'set-mute next)
    (setq egfx-retro--muted next)
    (egfx-retro--refresh-hud)
    next))

(defun egfx-retro--on-global-mute (muted)
  "Apply global Boss Key MUTED state across all live `egfx-retro' buffers."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (and (derived-mode-p 'egfx-retro-mode)
                 egfx-retro--canvas
                 (egfx-live-p egfx-retro--canvas))
        (ignore-errors (egfx-retro--call egfx-retro--canvas 'set-mute (and muted t)))
        (setq egfx-retro--muted (and muted t))
        (egfx-retro--refresh-hud)))))

(with-eval-after-load 'egfx-audio
  (add-hook 'egfx-audio-mute-hook #'egfx-retro--on-global-mute))

(defun egfx-retro-set-speed (multiplier)
  "Set emulation speed MULTIPLIER (0.25 to 8.0) in the current buffer."
  (interactive "nSpeed multiplier (e.g. 1, 2, 4): ")
  (egfx-retro--ensure-buffer)
  (unless (and (numberp multiplier) (>= multiplier 0.25) (<= multiplier 8.0))
    (user-error "Speed multiplier must be between 0.25 and 8.0: %S" multiplier))
  (let ((m (float multiplier)))
    (egfx-retro--call egfx-retro--canvas 'set-speed m)
    (setq egfx-retro--speed m)
    (egfx-retro--refresh-hud)
    m))

(defun egfx-retro-toggle-fast-forward ()
  "Toggle 2x fast-forward speed in the current `egfx-retro' buffer."
  (interactive)
  (egfx-retro--ensure-buffer)
  (egfx-retro-set-speed (if (> egfx-retro--speed 1.05) 1.0 2.0)))

(defun egfx-retro-cycle-fit ()
  "Cycle aspect-fit mode (`contain' -> `integer' -> `fill') on the live surface."
  (interactive)
  (egfx-retro--ensure-buffer)
  (let ((next (pcase egfx-retro--fit
                ('contain 'integer)
                ('integer 'fill)
                (_ 'contain))))
    (egfx-configure egfx-retro--canvas :fit next)
    (ignore-errors (egfx-retro--call egfx-retro--canvas 'set-fit (symbol-name next)))
    (setq egfx-retro--fit next)
    (egfx-retro--refresh-hud)
    (message "egfx-retro: fit mode -> %s" next)
    next))

(defun egfx-retro-cycle-filter ()
  "Toggle pixel sampling filter (`nearest' <-> `linear') on the live surface."
  (interactive)
  (egfx-retro--ensure-buffer)
  (let ((next (if (eq egfx-retro--filter 'nearest) 'linear 'nearest)))
    (egfx-configure egfx-retro--canvas :pixel-filter next)
    (setq egfx-retro--filter next)
    (egfx-retro--refresh-hud)
    (message "egfx-retro: pixel filter -> %s" next)
    next))

(defun egfx-retro-snapshot (&optional file)
  "Capture the current rendered frame.
When FILE is non-nil (or with prefix arg), write a TIFF snapshot to FILE and
return FILE; otherwise return an Emacs image descriptor."
  (interactive (list (when current-prefix-arg
                       (read-file-name "Save snapshot TIFF: " nil nil nil
                                       "egfx-retro-snapshot.tiff"))))
  (egfx-retro--ensure-buffer)
  (if (and (stringp file) (not (string-empty-p file)))
      (let ((tiff (egfx-snapshot egfx-retro--canvas :format 'tiff)))
        (unless tiff
          (signal 'egfx-retro-error '("Snapshot capture unavailable on current backend")))
        (let ((coding-system-for-write 'no-conversion))
          (with-temp-file file
            (set-buffer-multibyte nil)
            (insert tiff)))
        (message "egfx-retro: wrote snapshot -> %s" file)
        file)
    (egfx-snapshot egfx-retro--canvas :format 'image)))

(transient-define-prefix egfx-retro-menu ()
  "Control menu for the active `egfx-retro' game session."
  ["egfx-retro Controls"
   ["Playback"
    ("p" "Pause / Resume" egfx-retro-pause)
    ("r" "Reset game" egfx-retro-reset)
    ("u" "Rewind one step" egfx-retro-rewind)
    ("TAB" "Toggle 2x fast-forward" egfx-retro-toggle-fast-forward)
    ("m" "Toggle mute" egfx-retro-toggle-mute)]
   ["Save States"
    ("s" "Save state (active slot)" egfx-retro-save-state)
    ("l" "Load state (active slot)" egfx-retro-load-state)
    ("#" "Select save slot (0-9)" egfx-retro-select-slot)]
   ["Display & Capture"
    ("f" "Cycle fit (contain/integer/fill)" egfx-retro-cycle-fit)
    ("n" "Toggle filter (nearest/linear)" egfx-retro-cycle-filter)
    ("c" "Capture snapshot" egfx-retro-snapshot)
    ("q" "Hide window (auto-pauses)" quit-window)]])

(provide 'egfx-retro-shell)
;;; egfx-retro-shell.el ends here
