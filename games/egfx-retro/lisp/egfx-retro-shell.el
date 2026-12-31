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
 :title '(:en "Retro Console" :zh "复古主机")
 :actions '((up     (:en "Up" :zh "向上") up)
            (down   (:en "Down" :zh "向下") down)
            (left   (:en "Left" :zh "向左") left)
            (right  (:en "Right" :zh "向右") right)
            (b      (:en "B (Jump / Cancel)" :zh "B 键（跳跃 / 取消）") z)
            (a      (:en "A (Confirm / Action)" :zh "A 键（确认 / 动作）") x)
            (x      (:en "X (Secondary)" :zh "X 键（副动作）") c)
            (y      (:en "Y (Secondary)" :zh "Y 键（副动作）") v)
            (l      (:en "L Shoulder (Hold / Left)" :zh "L 肩键（暂存 / 左）") q)
            (r      (:en "R Shoulder (Hold / Right)" :zh "R 肩键（暂存 / 右）") e)
            (start  (:en "Start / Pause" :zh "开始 / 暂停") return)
            (select (:en "Select" :zh "选择") tab)))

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

;; Per-buffer game session state
(defvar-local egfx-retro--canvas nil "Live `egfx-canvas' in this game buffer.")
(defvar-local egfx-retro--core-path nil "Loaded Libretro core path or builtin sentinel.")
(defvar-local egfx-retro--rom-path nil "Loaded ROM file path, or nil for demo.")
(defvar-local egfx-retro--game-id nil "Optional catalog game ID for this session.")
(defvar-local egfx-retro--title "egfx-retro" "Display title shown in header-line.")
(defvar-local egfx-retro--paused nil "Non-nil when emulation is paused.")
(defvar-local egfx-retro--muted nil "Non-nil when audio is muted.")
(defvar-local egfx-retro--speed 1.0 "Current emulation speed multiplier.")
(defvar-local egfx-retro--fit 'contain "Active aspect-fit mode.")
(defvar-local egfx-retro--filter 'nearest "Active pixel sampling filter.")
(defvar-local egfx-retro--shader 'none "Active retro display shader (`none', `crt', or `lcd').")
(defvar-local egfx-retro--core-options nil "Alist of core option overrides applied in this session.")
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
    (user-error "%s" (egfx-game-t
                      "Current buffer is not a live egfx-retro session"
                      "当前缓冲区不是运行中的 egfx-retro 游戏会话"))))

(defun egfx-retro--state-file-path (slot)
  "Return the save-state file path for numeric SLOT in the current game buffer."
  (let* ((base (cond
                ((and (stringp egfx-retro--game-id)
                      (not (string-empty-p egfx-retro--game-id)))
                 egfx-retro--game-id)
                ((and (stringp egfx-retro--rom-path)
                      (not (string-empty-p egfx-retro--rom-path)))
                 (file-name-base egfx-retro--rom-path))
                ((equal egfx-retro--core-path egfx-retro--builtin-demo-core)
                 "builtin-demo")
                (t "session")))
         (safe (replace-regexp-in-string "[^A-Za-z0-9._-]+" "_" base)))
    (expand-file-name (format "%s.state%d" safe slot) egfx-retro-saves-directory)))

(defun egfx-retro--lookup-catalog-meta ()
  "Find catalog metadata matching current `egfx-retro' buffer, or nil."
  (when (boundp 'egfx-retro-game-catalog)
    (let ((gid egfx-retro--game-id)
          (rom-full (and (stringp egfx-retro--rom-path) egfx-retro--rom-path))
          (rom (and (stringp egfx-retro--rom-path)
                    (file-name-nondirectory egfx-retro--rom-path)))
          (ttl (downcase (or egfx-retro--title ""))))
      (cl-find-if
       (lambda (g)
         (or (and gid (equal (plist-get g :id) gid))
             (and rom (equal (plist-get g :filename) rom))
             (and rom-full
                  (stringp (plist-get g :entry-file))
                  (string-suffix-p (plist-get g :entry-file) rom-full))
             (and (stringp (plist-get g :title))
                  (not (string-empty-p (plist-get g :title)))
                  (string-match-p (regexp-quote (downcase (plist-get g :title))) ttl))))
       egfx-retro-game-catalog))))

(defun egfx-retro--focus-canvas ()
  "Grab OS raw keyboard focus for the active `egfx-retro' canvas."
  (when (and egfx-retro--canvas (egfx-live-p egfx-retro--canvas))
    (when (egfx-game-shell-grab-focus egfx-retro--canvas (current-buffer))
      (setq egfx-retro--game-focused t)
      (egfx-retro--refresh-hud)
      t)))

(defun egfx-retro--guide-spec ()
  "Build dynamic `egfx-game-guide-show' spec for current `egfx-retro' buffer."
  (let* ((meta (egfx-retro--lookup-catalog-meta))
         (k (lambda (act) (egfx-game-keys-action-label 'retro act)))
         (buf (current-buffer))
         (title (or (egfx-game-t (plist-get meta :title)) egfx-retro--title "egfx-retro"))
         (goal (or (egfx-game-t (plist-get meta :goal))
                   (egfx-game-t
                    "Use D-Pad to move and Start to begin; supports instant save states and rewind."
                    "方向键控制移动，按 Start 开始游戏；支持实时存档与时光倒带。"))))
    (list :title title
          :goal goal
          :controls (list (cons (format "%s %s %s %s"
                                        (funcall k 'up) (funcall k 'down)
                                        (funcall k 'left) (funcall k 'right))
                                (egfx-game-t "D-Pad / Move" "方向键移动 / 选单"))
                          (cons (funcall k 'b)
                                (egfx-game-t "B (Jump / Cancel / Rotate CCW)"
                                             "B 键（跳跃 / 取消 / 逆时针旋转）"))
                          (cons (funcall k 'a)
                                (egfx-game-t "A (Confirm / Dash / Rotate CW)"
                                             "A 键（确认 / 冲刺 / 顺时针旋转）"))
                          (cons (format "%s / %s" (funcall k 'l) (funcall k 'r))
                                (egfx-game-t "L / R Shoulders (Hold / Switch)"
                                             "L / R 肩键（暂存 / 切换）"))
                          (cons (funcall k 'start)
                                (egfx-game-t "Start / In-game Pause"
                                             "开始 / 游戏内暂停（Start）"))
                          (cons "ESC"
                                (egfx-game-t "Pause & open game menu (Resume / Hub / Quit)"
                                             "暂停并打开游戏菜单（继续 / 回大厅 / 退出）")))
          :gamepad (egfx-game-t
                    "Plug-and-play gamepad: D-Pad/Stick Move · B/A Action · Start"
                    "手柄即插即用：十字键/左摇杆 移动 · B/A 动作 · Start 开始")
          :emacs-keys (list (cons "Enter" (egfx-game-t "Play" "回到游戏"))
                            (cons "p" (egfx-game-t "Pause" "暂停"))
                            (cons "r" (egfx-game-t "Reset" "重开"))
                            (cons "s/l" (egfx-game-t "Save/Load" "存/读档"))
                            (cons "S" (egfx-game-t "Slots" "槽位"))
                            (cons "u" (egfx-game-t "Rewind" "倒带"))
                            (cons "V" (egfx-game-t "Shader" "滤镜"))
                            (cons "K" (egfx-game-t "Keys" "改键"))
                            (cons "M" (egfx-game-t "Menu" "高级菜单"))
                            (cons "?" (egfx-game-t "Help" "隐/显说明"))
                            (cons "b" (egfx-game-t "Hub" "大厅"))
                            (cons "q" (egfx-game-t "Quit" "退出")))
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
                      (egfx-game-t "Paused" "已暂停")
                    (format "%.0f fps" egfx-retro--fps)))
         (focus-badge
          (egfx-game-shell-focus-indicator
           egfx-retro--game-focused
           (lambda () (egfx-retro--focus-canvas))))
         (shader-label (pcase egfx-retro--shader
                         ('crt "CRT")
                         ('lcd "LCD")
                         (_ (egfx-game-t "Raw" "原画")))))
    (concat
     "  "
     (egfx-game-shell-hl-button
      " ≡ " #'egfx-retro-menu
      (egfx-game-t "Advanced menu (M)" "高级菜单 (M)") 'shadow)
     "  "
     (propertize (replace-regexp-in-string "%" "%%" (or egfx-retro--title "egfx-retro"))
                 'face '(:weight bold :foreground "#f8fafc"))
     "  "
     (propertize fps-str 'face (if egfx-retro--paused 'warning 'shadow))
     sep
     focus-badge
     sep
     (egfx-game-shell-hl-button
      (if egfx-retro--paused
          (egfx-game-t " Resume " " 继续 ")
        (egfx-game-t " Pause " " 暂停 "))
      #'egfx-retro-pause
      (egfx-game-t "Pause / Resume (p)" "暂停 / 继续 (p)")
      (if egfx-retro--paused 'warning 'default))
     " "
     (egfx-game-shell-hl-button
      (egfx-game-t " Reset " " 重开 ")
      #'egfx-retro-reset
      (egfx-game-t "Soft reset (r)" "重新开始 (r)") 'default)
     " "
     (egfx-game-shell-hl-button
      (format (egfx-game-t " S%d " " 存%d ") egfx-retro--slot)
      #'egfx-retro-save-state
      (egfx-game-t "Quick save (s)" "快速存档 (s)") 'default)
     " "
     (egfx-game-shell-hl-button
      (format (egfx-game-t " L%d " " 读%d ") egfx-retro--slot)
      #'egfx-retro-load-state
      (egfx-game-t "Quick load (l)" "快速读档 (l)") 'default)
     " "
     (egfx-game-shell-hl-button
      (egfx-game-t " Slots " " 槽位 ")
      #'egfx-retro-save-slots
      (egfx-game-t "Visual save-slot picker (S)" "可视化存档槽位 (S)") 'default)
     " "
     (egfx-game-shell-hl-button
      (egfx-game-t " Rewind " " 倒带 ")
      #'egfx-retro-rewind
      (egfx-game-t "Rewind gameplay (u)" "时光倒带 (u)") 'default)
     " "
     (egfx-game-shell-hl-button
      (format " %s " shader-label)
      #'egfx-retro-cycle-shader
      (egfx-game-t "Cycle display shader: Raw / CRT / LCD (V)"
                   "切换显示滤镜：原画 / CRT / LCD (V)")
      (if (eq egfx-retro--shader 'none) 'default '(:weight medium :foreground "#38bdf8")))
     " "
     (egfx-game-shell-hl-button
      (if egfx-retro--muted
          (egfx-game-t " Muted " " 静音 ")
        (egfx-game-t " Sound " " 声音 "))
      #'egfx-retro-toggle-mute
      (egfx-game-t "Toggle audio mute (m)" "切换静音 (m)")
      (if egfx-retro--muted 'warning 'default))
     sep
     (egfx-game-shell-hl-button
      (egfx-game-t " Keys " " 按键 ")
      #'egfx-retro--open-keybindings
      (egfx-game-t "Customize keybindings (K)" "按键设置 (K)") 'default)
     " "
     (egfx-game-shell-hl-button
      (egfx-game-t " Help " " 说明 ")
      #'egfx-retro--toggle-guide
      (egfx-game-t "Controls guide (?)" "操作说明 (?)") 'default)
     (if (functionp egfx-game-hub-function)
         (concat " " (egfx-game-shell-hl-button
                      (egfx-game-t " Hub " " 返回 ")
                      #'egfx-retro--return-hub
                      (egfx-game-t "Return to game hub (b)" "返回游戏库 (b)") 'shadow))
       "")
     " "
     (egfx-game-shell-hl-button
      (egfx-game-t " Quit " " 退出 ")
      #'egfx-game-shell-quit
      (egfx-game-t "Quit game (q)" "退出游戏 (q)") 'shadow))))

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
      (unless (egfx-game-shell-handle-gamepad buffer ev #'egfx-retro--toggle-guide)
        (pcase (plist-get ev :type)
          ('stats
           (let ((was-paused egfx-retro--paused))
             (setq egfx-retro--fps (float (or (plist-get ev :fps) 0.0))
                   egfx-retro--paused (and (plist-get ev :paused) t)
                   egfx-retro--muted (and (plist-get ev :muted) t)
                   egfx-retro--frame-w (or (plist-get ev :width) egfx-retro--frame-w)
                   egfx-retro--frame-h (or (plist-get ev :height) egfx-retro--frame-h))
             (unless (eq was-paused egfx-retro--paused)
               (egfx-game-shell-set-paused buffer egfx-retro--paused)))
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
           (force-mode-line-update)))))))

(defun egfx-retro--cleanup-buffer ()
  "Close the live `egfx-canvas' cleanly when this `egfx-retro' buffer is killed."
  (when-let* ((sbuf (get-buffer "*egfx-retro-slots*")))
    (when (eq (buffer-local-value 'egfx-retro--slots-owner sbuf) (current-buffer))
      (dolist (win (get-buffer-window-list sbuf nil t))
        (when (and (window-live-p win) (not (one-window-p t (window-frame win))))
          (delete-window win)))
      (kill-buffer sbuf)))
  (when (and egfx-retro--canvas (egfx-live-p egfx-retro--canvas))
    (ignore-errors (egfx-close egfx-retro--canvas)))
  (setq egfx-retro--canvas nil))

(defvar-keymap egfx-retro-mode-map
  :doc "Keymap for `egfx-retro-mode' when Emacs holds keyboard focus."
  "RET" (lambda () (interactive) (egfx-retro--focus-canvas))
  "<escape>" (lambda () (interactive) (egfx-retro--toggle-guide))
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
  "S" #'egfx-retro-save-slots
  "V" #'egfx-retro-cycle-shader
  "O" #'egfx-retro-set-option
  "c" #'egfx-retro-snapshot
  "m" #'egfx-retro-toggle-mute
  "f" #'egfx-retro-cycle-fit
  "n" #'egfx-retro-cycle-filter
  "TAB" #'egfx-retro-toggle-fast-forward
  "g" (lambda () (interactive) (when egfx-retro--canvas (egfx-refresh egfx-retro--canvas)))
  "q" #'egfx-game-shell-quit
  "Q" (lambda () (interactive) (egfx-game-shell-quit t))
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
    (egfx-game-shell-set-paused (current-buffer) want)
    (egfx-retro--refresh-hud)
    want))

(defun egfx-retro-reset ()
  "Soft-reset the active game in the current `egfx-retro' buffer."
  (interactive)
  (egfx-retro--ensure-buffer)
  (egfx-retro--call egfx-retro--canvas 'reset)
  (setq egfx-retro--paused nil)
  (egfx-game-shell-set-paused (current-buffer) nil)
  (egfx-retro--refresh-hud)
  (message "%s" (egfx-game-t "egfx-retro: game reset" "egfx-retro：游戏已重置"))
  t)

(defun egfx-retro-select-slot (slot)
  "Select numeric save-state SLOT (`0' through `9') in the current buffer."
  (interactive (list (read-number (egfx-game-t "Save slot (0-9): " "存档槽位 (0-9): "))))
  (egfx-retro--ensure-buffer)
  (unless (and (integerp slot) (<= 0 slot 9))
    (user-error "%s" (egfx-game-t
                      (format "Save slot must be an integer 0..9: %S" slot)
                      (format "存档槽位须为 0..9 的整数：%S" slot))))
  (setq egfx-retro--slot slot)
  (egfx-retro--refresh-hud)
  (message "%s" (egfx-game-t
                 (format "egfx-retro: active save slot #%d" slot)
                 (format "egfx-retro：当前存档槽位 #%d" slot)))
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
    (message "%s" (egfx-game-t
                   (format "egfx-retro: saved slot #%d -> %s" s (file-name-nondirectory path))
                   (format "egfx-retro：已保存到槽位 #%d -> %s" s (file-name-nondirectory path))))
    path))

(defun egfx-retro-rewind (&optional steps)
  "Rewind gameplay by STEPS snapshots (default 1) in the in-memory ring buffer."
  (interactive "p")
  (egfx-retro--ensure-buffer)
  (let* ((n (max 1 (or steps 1)))
         (rem (egfx-retro--call egfx-retro--canvas 'rewind-step n)))
    (when (integerp rem)
      (message "%s" (egfx-game-t
                     (format "egfx-retro: rewound %d step(s) (%d left)" n rem)
                     (format "egfx-retro：已倒带 %d 步（剩余 %d 步）" n rem))))
    rem))

(defun egfx-retro-load-state (&optional slot)
  "Restore emulator state from SLOT (defaults to current buffer's active slot)."
  (interactive)
  (egfx-retro--ensure-buffer)
  (let* ((s (or slot egfx-retro--slot))
         (path (egfx-retro--state-file-path s)))
    (unless (or (eq (plist-get (egfx-canvas-info egfx-retro--canvas) :backend) 'mock)
                (file-exists-p path))
      (user-error "%s" (egfx-game-t
                        (format "No save state found in slot #%d (%s)" s path)
                        (format "槽位 #%d 尚无存档 (%s)" s path))))
    (egfx-retro--call egfx-retro--canvas 'load-state path)
    (message "%s" (egfx-game-t
                   (format "egfx-retro: loaded slot #%d" s)
                   (format "egfx-retro：已读取槽位 #%d" s)))
    path))

;; ---------------------------------------------------------------------------
;; Visual Save-Slot Picker UI (`*egfx-retro-slots*')
;; ---------------------------------------------------------------------------

(defvar-local egfx-retro--slots-owner nil
  "Live `egfx-retro' game buffer targeted by `*egfx-retro-slots*'.")

(defvar-local egfx-retro--slots-status nil
  "Optional transient feedback message rendered in `*egfx-retro-slots*'.")

(defun egfx-retro--slots-inline-btn (label help fn &optional face)
  "Build clickable inline action button LABEL running FN for `*egfx-retro-slots*'."
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1] (lambda (_ev) (interactive "e") (funcall fn)))
    (define-key map (kbd "RET") (lambda () (interactive) (funcall fn)))
    (propertize label
                'face (or face '(:weight semi-bold :foreground "#e2e8f0" :background "#1c2638"))
                'mouse-face 'highlight
                'pointer 'hand
                'help-echo help
                'keymap map
                'local-map map)))

(defun egfx-retro--slots-close ()
  "Close `*egfx-retro-slots*' cleanly and return to the owner game buffer."
  (let ((owner egfx-retro--slots-owner)
        (buf (get-buffer "*egfx-retro-slots*")))
    (when (buffer-live-p buf)
      (dolist (win (get-buffer-window-list buf nil t))
        (when (window-live-p win)
          (if (not (one-window-p t (window-frame win)))
              (delete-window win)
            (with-selected-window win
              (quit-window))))))
    (when (buffer-live-p owner)
      (when-let* ((owin (get-buffer-window owner t)))
        (select-window owin)))))

(defun egfx-retro--slots-load-action (slot)
  "Load save SLOT in owner buffer, close picker, and return focus to game."
  (let ((owner egfx-retro--slots-owner))
    (unless (buffer-live-p owner)
      (user-error "%s" (egfx-game-t "Game buffer is no longer live" "游戏缓冲区已关闭")))
    (with-current-buffer owner
      (egfx-retro-select-slot slot)
      (egfx-retro-load-state slot))
    (egfx-retro--slots-close)
    (when (buffer-live-p owner)
      (with-current-buffer owner
        (egfx-retro--focus-canvas)))))

(defun egfx-retro--slots-save-action (slot)
  "Save owner buffer state into SLOT and refresh `*egfx-retro-slots*'."
  (let ((owner egfx-retro--slots-owner))
    (unless (buffer-live-p owner)
      (user-error "%s" (egfx-game-t "Game buffer is no longer live" "游戏缓冲区已关闭")))
    (with-current-buffer owner
      (egfx-retro-select-slot slot)
      (egfx-retro-save-state slot))
    (setq egfx-retro--slots-status
          (egfx-game-t
           (format "✓ Saved slot #%d" slot)
           (format "✓ 已保存到槽位 #%d" slot)))
    (egfx-retro--slots-render slot)))

(defun egfx-retro--slots-delete-action (slot)
  "Delete state file and companion thumbnail for SLOT and refresh picker."
  (let ((owner egfx-retro--slots-owner)
        (removed nil))
    (unless (buffer-live-p owner)
      (user-error "%s" (egfx-game-t "Game buffer is no longer live" "游戏缓冲区已关闭")))
    (with-current-buffer owner
      (let ((p (egfx-retro--state-file-path slot))
            (th (egfx-retro--state-thumb-path slot)))
        (when (file-exists-p p)
          (delete-file p)
          (setq removed t))
        (when (file-exists-p th)
          (delete-file th)
          (setq removed t))))
    (setq egfx-retro--slots-status
          (if removed
              (egfx-game-t
               (format "✓ Deleted slot #%d" slot)
               (format "✓ 已删除槽位 #%d" slot))
            (egfx-game-t
             (format "Slot #%d is already empty" slot)
             (format "槽位 #%d 本来就是空的" slot))))
    (egfx-retro--slots-render slot)))

(defun egfx-retro--slots-goto (slot)
  "Move point in `*egfx-retro-slots*' to the row for SLOT."
  (goto-char (point-min))
  (let ((pos (text-property-any (point-min) (point-max) 'egfx-retro-slot slot)))
    (when pos
      (goto-char pos))))

(defun egfx-retro--slots-move (delta)
  "Move cursor to next/previous save slot row by DELTA (+1 or -1)."
  (let* ((cur (or (get-text-property (point) 'egfx-retro-slot) 0))
         (target (max 0 (min 9 (+ cur delta)))))
    (egfx-retro--slots-goto target)))

(defun egfx-retro--slots-render (&optional target-slot)
  "Render slots 0..9 with thumbnails and actions in `*egfx-retro-slots*'.
Optional TARGET-SLOT selects the initial slot row."
  (let* ((owner egfx-retro--slots-owner)
         (cur-slot (or target-slot (get-text-property (point) 'egfx-retro-slot)))
         (inhibit-read-only t))
    (when (buffer-live-p owner)
      (let* ((title (buffer-local-value 'egfx-retro--title owner))
             (active-slot (buffer-local-value 'egfx-retro--slot owner))
             (slots (with-current-buffer owner (egfx-retro-state-slots)))
             (gui-tiff (and (display-graphic-p)
                            (fboundp 'create-image)
                            (fboundp 'image-type-available-p)
                            (image-type-available-p 'tiff)))
             (rule (propertize (make-string 54 ?─) 'face '(:foreground "#1e293b"))))
        (erase-buffer)
        (insert "\n  "
                (propertize (egfx-game-t
                             (format "Save Slots  ·  %s" title)
                             (format "存档槽位  ·  %s" title))
                            'face '(:weight bold :height 1.15 :foreground "#f8fafc"))
                "\n  " rule "\n  "
                (propertize (egfx-game-t
                             "[RET] Load   [s] Save   [d] Delete   [q] Close"
                             "[Enter] 读档   [s] 存档   [d] 删除   [q] 关闭")
                            'face '(:foreground "#94a3b8"))
                "\n\n")
        (dolist (info slots)
          (let* ((s (plist-get info :slot))
                 (exists (plist-get info :exists))
                 (mtime (plist-get info :mtime))
                 (thumb (plist-get info :thumbnail))
                 (is-active (= s active-slot))
                 (img (and thumb gui-tiff (file-readable-p thumb)
                           (ignore-errors
                             (create-image thumb 'tiff nil
                                           :max-width 96 :max-height 60
                                           :ascent 'center))))
                 (thumb-widget
                  (cond
                   (img
                    (propertize " " 'display img
                                'egfx-retro-slot-thumb thumb
                                'help-echo thumb))
                   ((and thumb (file-readable-p thumb))
                    (propertize (egfx-game-t "[IMG]" "[缩略]")
                                'face '(:weight bold :foreground "#38bdf8" :background "#172554")
                                'egfx-retro-slot-thumb thumb
                                'help-echo thumb))
                   (exists
                    (propertize (egfx-game-t "[SAV]" "[已存]")
                                'face '(:weight bold :foreground "#34d399" :background "#064e3b")))
                   (t
                    (propertize (egfx-game-t "[---]" "[空槽]")
                                'face '(:foreground "#64748b" :background "#111827")))))
                 (time-str (if mtime
                               (format-time-string "%Y-%m-%d %H:%M:%S" mtime)
                             (egfx-game-t "Empty" "空")))
                 (bol (point)))
            (insert "  "
                    (propertize (if is-active "▸ " "  ")
                                'face (if is-active '(:weight bold :foreground "#38bdf8") 'shadow))
                    thumb-widget
                    "  "
                    (propertize (egfx-game-t (format "Slot %d" s) (format "槽位 %d" s))
                                'face (if exists
                                          '(:weight bold :foreground "#f8fafc")
                                        '(:foreground "#94a3b8")))
                    (if is-active
                        (propertize (egfx-game-t " (active)" " (当前)")
                                    'face '(:foreground "#38bdf8"))
                      "")
                    "  "
                    (propertize time-str 'face (if exists '(:foreground "#cbd5e1") 'shadow))
                    "\n      ")
            (when exists
              (insert (egfx-retro--slots-inline-btn
                       (egfx-game-t " Load " " 读档 ")
                       (egfx-game-t "Load this slot (RET)" "读取此槽位 (Enter)")
                       (let ((slot-n s))
                         (lambda () (egfx-retro--slots-load-action slot-n)))
                       '(:weight bold :foreground "#0b0f17" :background "#38bdf8"))
                      "  "))
            (insert (egfx-retro--slots-inline-btn
                     (if exists
                         (egfx-game-t " Overwrite " " 覆盖 ")
                       (egfx-game-t " Save " " 存档 "))
                     (egfx-game-t "Save state to this slot (s)" "保存到此槽位 (s)")
                     (let ((slot-n s))
                       (lambda () (egfx-retro--slots-save-action slot-n)))
                     '(:foreground "#e2e8f0" :background "#1e293b")))
            (when exists
              (insert "  "
                      (egfx-retro--slots-inline-btn
                       (egfx-game-t " Delete " " 删除 ")
                       (egfx-game-t "Delete state and thumbnail (d)" "删除存档与缩略图 (d)")
                       (let ((slot-n s))
                         (lambda () (egfx-retro--slots-delete-action slot-n)))
                       '(:foreground "#fda4af" :background "#3b1219"))))
            (insert "\n\n")
            (put-text-property bol (point) 'egfx-retro-slot s)))
        (when (and (stringp egfx-retro--slots-status)
                   (not (string-empty-p egfx-retro--slots-status)))
          (insert "  "
                  (propertize egfx-retro--slots-status
                              'face '(:weight semi-bold :foreground "#34d399"))
                  "\n\n"))
        (insert "  " rule "\n  "
                (egfx-retro--slots-inline-btn
                 (egfx-game-t " Close " " 关闭 ")
                 (egfx-game-t "Close picker (q)" "关闭槽位面板 (q)")
                 #'egfx-retro--slots-close
                 '(:foreground "#cbd5e1" :background "#1e293b"))
                "\n\n")
        (egfx-retro--slots-goto (or cur-slot active-slot 0))))))

(defun egfx-retro-save-slots ()
  "Open visual save-slot picker listing slots 0..9 with `.tiff' thumbnails."
  (interactive)
  (egfx-retro--ensure-buffer)
  (let* ((owner (current-buffer))
         (active-slot egfx-retro--slot)
         (buf (get-buffer-create "*egfx-retro-slots*")))
    (with-current-buffer buf
      (when (bound-and-true-p display-line-numbers-mode)
        (display-line-numbers-mode -1))
      (setq-local buffer-read-only t
                  cursor-type 'box
                  truncate-lines t
                  egfx-retro--slots-owner owner
                  egfx-retro--slots-status nil)
      (let ((map (make-sparse-keymap)))
        (define-key map (kbd "q") (lambda () (interactive) (egfx-retro--slots-close)))
        (define-key map (kbd "<escape>") (lambda () (interactive) (egfx-retro--slots-close)))
        (define-key map (kbd "n") (lambda () (interactive) (egfx-retro--slots-move 1)))
        (define-key map (kbd "<down>") (lambda () (interactive) (egfx-retro--slots-move 1)))
        (define-key map (kbd "p") (lambda () (interactive) (egfx-retro--slots-move -1)))
        (define-key map (kbd "<up>") (lambda () (interactive) (egfx-retro--slots-move -1)))
        (define-key map (kbd "g") (lambda () (interactive) (egfx-retro--slots-render)))
        (define-key map (kbd "RET")
                    (lambda ()
                      (interactive)
                      (when-let* ((s (get-text-property (point) 'egfx-retro-slot)))
                        (egfx-retro--slots-load-action s))))
        (define-key map (kbd "s")
                    (lambda ()
                      (interactive)
                      (when-let* ((s (get-text-property (point) 'egfx-retro-slot)))
                        (egfx-retro--slots-save-action s))))
        (define-key map (kbd "d")
                    (lambda ()
                      (interactive)
                      (when-let* ((s (get-text-property (point) 'egfx-retro-slot)))
                        (egfx-retro--slots-delete-action s))))
        (dotimes (i 10)
          (let ((slot-n i))
            (define-key map (kbd (number-to-string i))
                        (lambda () (interactive) (egfx-retro--slots-goto slot-n)))))
        (use-local-map map))
      (egfx-retro--slots-render active-slot))
    (unless noninteractive
      (let ((win (display-buffer
                  buf
                  '((display-buffer-in-side-window)
                    (side . right)
                    (window-width . 56)))))
        (when (window-live-p win)
          (select-window win))))
    buf))

(defun egfx-retro-set-option (key value)
  "Set Libretro core option KEY to VALUE in the current `egfx-retro' buffer."
  (interactive
   (progn
     (egfx-retro--ensure-buffer)
     (let* ((raw (ignore-errors (egfx-retro--call egfx-retro--canvas 'get-options)))
            (existing
             (when (stringp raw)
               (cl-loop for line in (split-string raw "\n" t)
                        when (string-match "\\`\\([^=]+\\)=\\(.*\\)\\'" line)
                        collect (cons (match-string 1 line) (match-string 2 line)))))
            (k (completing-read
                (egfx-game-t "Core option key: " "核心选项键: ")
                (mapcar #'car existing) nil nil))
            (cur (cdr (assoc k existing)))
            (v (read-string
                (egfx-game-t
                 (format "Value for %s%s: " k (if cur (format " [%s]" cur) ""))
                 (format "选项 %s 的值%s: " k (if cur (format " [%s]" cur) "")))
                cur)))
       (list k v))))
  (egfx-retro--ensure-buffer)
  (let ((k (string-trim (format "%s" key)))
        (v (format "%s" value)))
    (when (string-empty-p k)
      (user-error "%s" (egfx-game-t "Core option key cannot be empty" "核心选项键不能为空")))
    (egfx-retro--call egfx-retro--canvas 'set-option k v)
    (setq egfx-retro--core-options
          (cons (cons k v) (assoc-delete-all k egfx-retro--core-options)))
    (message "%s" (egfx-game-t
                   (format "egfx-retro: option %s = %s" k v)
                   (format "egfx-retro：选项 %s = %s" k v)))
    (cons k v)))

(defun egfx-retro-cycle-shader ()
  "Cycle retro display shader (`none' -> `crt' -> `lcd') on the live surface."
  (interactive)
  (egfx-retro--ensure-buffer)
  (let ((next (pcase egfx-retro--shader
                ('none 'crt)
                ('crt  'lcd)
                (_     'none))))
    (egfx-retro--call egfx-retro--canvas 'set-shader (symbol-name next))
    (setq egfx-retro--shader next)
    (egfx-retro--refresh-hud)
    (message "%s" (egfx-game-t
                   (format "egfx-retro: shader -> %s" next)
                   (format "egfx-retro：显示滤镜 -> %s" next)))
    next))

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
  (interactive (list (read-number (egfx-game-t
                                   "Speed multiplier (e.g. 1, 2, 4): "
                                   "倍速设置（如 1、2、4）: "))))
  (egfx-retro--ensure-buffer)
  (unless (and (numberp multiplier) (>= multiplier 0.25) (<= multiplier 8.0))
    (user-error "%s" (egfx-game-t
                      (format "Speed multiplier must be between 0.25 and 8.0: %S" multiplier)
                      (format "倍速须在 0.25 到 8.0 之间：%S" multiplier))))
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
    (message "%s" (egfx-game-t
                   (format "egfx-retro: fit mode -> %s" next)
                   (format "egfx-retro：缩放模式 -> %s" next)))
    next))

(defun egfx-retro-cycle-filter ()
  "Toggle pixel sampling filter (`nearest' <-> `linear') on the live surface."
  (interactive)
  (egfx-retro--ensure-buffer)
  (let ((next (if (eq egfx-retro--filter 'nearest) 'linear 'nearest)))
    (egfx-configure egfx-retro--canvas :pixel-filter next)
    (setq egfx-retro--filter next)
    (egfx-retro--refresh-hud)
    (message "%s" (egfx-game-t
                   (format "egfx-retro: pixel filter -> %s" next)
                   (format "egfx-retro：像素采样 -> %s" next)))
    next))

(defun egfx-retro-snapshot (&optional file)
  "Capture the current rendered frame.
When FILE is non-nil (or with prefix arg), write a TIFF snapshot to FILE and
return FILE; otherwise return an Emacs image descriptor."
  (interactive (list (when current-prefix-arg
                       (read-file-name (egfx-game-t "Save snapshot TIFF: " "保存截图 TIFF: ")
                                       nil nil nil "egfx-retro-snapshot.tiff"))))
  (egfx-retro--ensure-buffer)
  (if (and (stringp file) (not (string-empty-p file)))
      (let ((tiff (egfx-snapshot egfx-retro--canvas :format 'tiff)))
        (unless tiff
          (signal 'egfx-retro-error '("Snapshot capture unavailable on current backend")))
        (let ((coding-system-for-write 'no-conversion))
          (with-temp-file file
            (set-buffer-multibyte nil)
            (insert tiff)))
        (message "%s" (egfx-game-t
                       (format "egfx-retro: wrote snapshot -> %s" file)
                       (format "egfx-retro：已保存截图 -> %s" file)))
        file)
    (egfx-snapshot egfx-retro--canvas :format 'image)))

(transient-define-prefix egfx-retro-menu ()
  "Control menu for the active `egfx-retro' game session."
  [:description (lambda () (egfx-game-t "egfx-retro Controls" "egfx-retro 控制菜单"))
   [:description (lambda () (egfx-game-t "Playback" "播放控制"))
    ("p" (lambda () (egfx-game-t "Pause / Resume" "暂停 / 继续")) egfx-retro-pause)
    ("r" (lambda () (egfx-game-t "Reset game" "重置游戏")) egfx-retro-reset)
    ("u" (lambda () (egfx-game-t "Rewind one step" "时光倒带")) egfx-retro-rewind)
    ("TAB" (lambda () (egfx-game-t "Toggle 2x fast-forward" "切换 2x 快进")) egfx-retro-toggle-fast-forward)
    ("m" (lambda () (egfx-game-t "Toggle mute" "切换静音")) egfx-retro-toggle-mute)]
   [:description (lambda () (egfx-game-t "Save States" "即时存档"))
    ("s" (lambda () (egfx-game-t "Save state (active slot)" "保存到当前槽位")) egfx-retro-save-state)
    ("l" (lambda () (egfx-game-t "Load state (active slot)" "读取当前槽位")) egfx-retro-load-state)
    ("S" (lambda () (egfx-game-t "Visual save-slot picker" "可视化存档槽位")) egfx-retro-save-slots)
    ("#" (lambda () (egfx-game-t "Select save slot (0-9)" "选择存档槽位 (0-9)")) egfx-retro-select-slot)]
   [:description (lambda () (egfx-game-t "Display & Core" "画面与核心"))
    ("f" (lambda () (egfx-game-t "Cycle fit (contain/integer/fill)" "切换缩放模式")) egfx-retro-cycle-fit)
    ("n" (lambda () (egfx-game-t "Toggle filter (nearest/linear)" "切换像素采样")) egfx-retro-cycle-filter)
    ("V" (lambda () (egfx-game-t "Cycle shader (none/crt/lcd)" "切换显示滤镜 (原画/CRT/LCD)")) egfx-retro-cycle-shader)
    ("O" (lambda () (egfx-game-t "Set core option" "设置核心选项")) egfx-retro-set-option)
    ("c" (lambda () (egfx-game-t "Capture snapshot" "截取画面")) egfx-retro-snapshot)
    ("q" (lambda () (egfx-game-t "Hide window (auto-pauses)" "隐藏窗口（自动暂停）")) egfx-game-shell-quit)]])

(provide 'egfx-retro-shell)
;;; egfx-retro-shell.el ends here
