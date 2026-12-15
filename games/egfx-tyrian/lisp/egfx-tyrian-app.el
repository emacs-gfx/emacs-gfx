;;; egfx-tyrian-app.el --- Interactive OpenTyrian shoot-'em-up host and HUD -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hosts native OpenTyrian (Tyrian 2.1 vertical scrolling shoot-'em-up) inside
;; an Emacs buffer via `egfx''s GPU blitter with authentic OPL2 FM music & SFX,
;; customizable arrow-first keybindings, mouse + Gamepad support, bilingual HUD,
;; and `egfx-game-shell' session & Boss Key integration.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-game)
(require 'egfx-tyrian-backend)
(require 'egfx-tyrian-data)

(egfx-game-keys-register
 'tyrian
 :title '(:en "OpenTyrian Shoot-'Em-Up" :zh "OpenTyrian 纵版空战射击")
 :actions '((up             (:en "Fly Up"            :zh "向上飞行")    up)
            (down           (:en "Fly Down"          :zh "向下飞行")    down)
            (left           (:en "Fly Left"          :zh "向左飞行")    left)
            (right          (:en "Fly Right"         :zh "向右飞行")    right)
            (fire           (:en "Fire Weapons"      :zh "开火射击")    space)
            (change-fire    (:en "Change Rear Mode"  :zh "切换后炮模式") enter)
            (left-sidekick  (:en "Left Sidekick"     :zh "左侧僚机")    lctrl)
            (right-sidekick (:en "Right Sidekick"    :zh "右侧僚机")    lalt)
            (menu           (:en "In-Game Menu"      :zh "游戏内菜单")  grave)))

(defcustom egfx-tyrian-default-fit 'contain
  "Default GPU aspect-fit policy for `egfx-tyrian' surfaces."
  :type '(choice (const :tag "Contain" contain)
                 (const :tag "Integer" integer)
                 (const :tag "Fill" fill))
  :group 'egfx-tyrian)

(defcustom egfx-tyrian-default-filter 'nearest
  "Default pixel sampling filter for `egfx-tyrian' surfaces."
  :type '(choice (const :tag "Nearest (crisp VGA pixels)" nearest)
                 (const :tag "Linear (smooth)" linear))
  :group 'egfx-tyrian)

(defcustom egfx-tyrian-default-volume 0.8
  "Default audio volume (0.0 to 1.0) for `egfx-tyrian'."
  :type 'number
  :group 'egfx-tyrian)

(defvar-local egfx-tyrian--canvas nil)
(defvar-local egfx-tyrian--data-dir nil)
(defvar-local egfx-tyrian--paused nil)
(defvar-local egfx-tyrian--muted nil)
(defvar-local egfx-tyrian--fit 'contain)
(defvar-local egfx-tyrian--filter 'nearest)
(defvar-local egfx-tyrian--fps 0.0)
(defvar-local egfx-tyrian--focused nil)

(defun egfx-tyrian--ensure-buffer ()
  "Signal `user-error' unless current buffer is a live `egfx-tyrian' session."
  (unless (and (derived-mode-p 'egfx-tyrian-mode)
               egfx-tyrian--canvas
               (egfx-live-p egfx-tyrian--canvas))
    (user-error "%s"
                (egfx-game-t
                 "Current buffer is not a live `egfx-tyrian' session"
                 "当前缓冲区不是运行中的 `egfx-tyrian' 会话"))))

(defun egfx-tyrian--encode-keymap ()
  "Encode current `egfx-game-keys' `'tyrian' bindings into \"HID:ACTION,...\"."
  (mapconcat
   (lambda (pair)
     (let* ((act (car pair))
            (ksym (cdr pair))
            (hid (egfx-game-keys-hid-code ksym)))
       (if hid (format "%d:%s" hid (symbol-name act)) "")))
   (egfx-game-keys-get 'tyrian)
   ","))

(defun egfx-tyrian--sync-live-keymaps (profile)
  "Apply updated `'tyrian' keybindings live to all active `egfx-tyrian' sessions."
  (when (eq profile 'tyrian)
    (let ((spec (egfx-tyrian--encode-keymap)))
      (dolist (buf (buffer-list))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when (and (derived-mode-p 'egfx-tyrian-mode)
                       egfx-tyrian--canvas
                       (egfx-live-p egfx-tyrian--canvas))
              (ignore-errors (egfx-tyrian--call egfx-tyrian--canvas 'set-keymap spec))
              (force-mode-line-update))))))))

(add-hook 'egfx-game-keys-change-hook #'egfx-tyrian--sync-live-keymaps)

(defun egfx-tyrian--focus-canvas (&optional quiet)
  "Grab OS raw keyboard focus for the active `egfx-tyrian' canvas."
  (when (and egfx-tyrian--canvas (egfx-live-p egfx-tyrian--canvas))
    (if (egfx-game-shell-grab-focus egfx-tyrian--canvas (current-buffer))
        (progn
          (setq egfx-tyrian--focused t)
          (force-mode-line-update)
          t)
      (unless quiet
        (message "%s"
                 (egfx-game-t
                  "Click the game canvas for low-latency controls; press ESC to return to Emacs"
                  "点击游戏画面即可切入低延迟操控，按 ESC 归还焦点给 Emacs")))
      nil)))

(defun egfx-tyrian--guide-spec ()
  "Build dynamic `egfx-game-guide-show' spec for current `egfx-tyrian' session."
  (let* ((k (lambda (act) (egfx-game-keys-action-label 'tyrian act)))
         (buf (current-buffer)))
    (list :title (egfx-game-t "OpenTyrian (Classic Vertical Shmup)"
                              "OpenTyrian（经典纵版空战射击）")
          :goal (egfx-game-t
                 "Classic 1995 arcade vertical scrolling shoot-'em-up across 4 episodes with deep ship/weapon upgrades and authentic AdLib OPL2 FM soundtrack.  Press Enter or click New Game to launch!"
                 "1995 年经典纵版卷轴空战射击名作，含 4 大战役、丰富战机与武器改装商店以及原汁原味 AdLib OPL2 FM 合成配乐。按 Enter 或鼠标点击 New Game 立即起飞！")
          :controls (list (cons (format "%s / %s / %s / %s"
                                        (funcall k 'up) (funcall k 'down)
                                        (funcall k 'left) (funcall k 'right))
                                (egfx-game-t "Pilot Ship (or move Mouse directly)"
                                             "操控战机飞行（也可直接移动鼠标）"))
                          (cons (format "%s / %s"
                                        (funcall k 'fire)
                                        (egfx-game-t "Left Click" "鼠标左键"))
                                (egfx-game-t "Fire Front & Rear Weapons" "主炮与后炮开火"))
                          (cons (funcall k 'change-fire)
                                (egfx-game-t "Switch Rear Weapon Mode / Confirm" "切换后炮模式 / 确认"))
                          (cons (format "%s / %s"
                                        (funcall k 'left-sidekick)
                                        (funcall k 'right-sidekick))
                                (egfx-game-t "Fire Left / Right Sidekick" "发射左 / 右僚机武器"))
                          (cons (format "%s / ESC" (funcall k 'menu))
                                (egfx-game-t "In-Game Menu / Return Focus to Emacs"
                                             "游戏内菜单 / 归还焦点给 Emacs")))
          :gamepad (egfx-game-t
                    "Gamepad: D-Pad / Left Stick Fly · A/RT Fire · B Rear Mode · X/Y Sidekicks"
                    "手柄：十字键 / 左摇杆飞行 · A/RT 开火 · B 切换后炮 · X/Y 僚机")
          :emacs-keys (list (cons "Enter" (egfx-game-t "Focus Game" "回到游戏"))
                            (cons "p" (egfx-game-t "Pause" "暂停"))
                            (cons "g" (egfx-game-t "Game Menu" "游戏菜单"))
                            (cons "m" (egfx-game-t "Mute" "静音"))
                            (cons "K" (egfx-game-t "Keys" "改键"))
                            (cons "?" (egfx-game-t "Controls" "隐/显说明"))
                            (cons "b" (egfx-game-t "Arcade" "大厅"))
                            (cons "q" (egfx-game-t "Quit" "退出")))
          :key-profile 'tyrian
          :owner buf
          :focus-fn (lambda ()
                      (when (buffer-live-p buf)
                        (with-current-buffer buf (egfx-tyrian--focus-canvas t)))))))

(defun egfx-tyrian--toggle-guide ()
  "Toggle centered controls popup for `egfx-tyrian'."
  (egfx-tyrian--ensure-buffer)
  (egfx-game-guide-show (egfx-tyrian--guide-spec) t))

(defun egfx-tyrian--open-keybindings ()
  "Open centered keybinding customizer for `egfx-tyrian'."
  (egfx-game-keys-customize 'tyrian))

(defun egfx-tyrian--return-hub ()
  "Return from `egfx-tyrian' to the registered game hub or close window."
  (egfx-game-open-hub))

(defun egfx-tyrian--render-header-line ()
  "Render restrained product-grade HUD in `header-line'."
  (let* ((sep (propertize "  │  " 'face 'shadow))
         (fps-str (if egfx-tyrian--paused
                      (egfx-game-t "Paused" "已暂停")
                    (if (> egfx-tyrian--fps 0.0)
                        (format "%.0f fps" egfx-tyrian--fps)
                      "VGA 320×200")))
         (badge (egfx-game-shell-focus-indicator
                 egfx-tyrian--focused
                 (lambda () (egfx-tyrian--focus-canvas)))))
    (concat
     "  "
     (propertize "OpenTyrian" 'face '(:weight bold :foreground "#f8fafc"))
     "  "
     (propertize fps-str 'face (if egfx-tyrian--paused 'warning 'shadow))
     sep
     badge
     sep
     (egfx-game-shell-hl-button
      (if egfx-tyrian--paused
          (egfx-game-t "Resume" "继续")
        (egfx-game-t "Pause" "暂停"))
      #'egfx-tyrian-pause
      (egfx-game-t "Pause / Resume (p)" "暂停 / 继续 (p)")
      (if egfx-tyrian--paused 'warning 'default))
     "  "
     (egfx-game-shell-hl-button
      (egfx-game-t "Menu" "菜单")
      #'egfx-tyrian-in-game-menu
      (egfx-game-t "Open Tyrian in-game menu (g)" "打开 Tyrian 游戏内菜单 (g)")
      'default)
     "  "
     (egfx-game-shell-hl-button
      (if egfx-tyrian--muted
          (egfx-game-t "Muted" "静音")
        (egfx-game-t "Audio" "声音"))
      #'egfx-tyrian-toggle-mute
      (egfx-game-t "Toggle audio mute (m)" "切换静音 (m)")
      (if egfx-tyrian--muted 'warning 'default))
     sep
     (egfx-game-shell-hl-button
      (egfx-game-t "Keys" "按键")
      #'egfx-tyrian--open-keybindings
      (egfx-game-t "Keybindings (K)" "按键设置 (K)")
      'default)
     "  "
     (egfx-game-shell-hl-button
      (egfx-game-t "Guide" "说明")
      #'egfx-tyrian--toggle-guide
      (egfx-game-t "Controls guide (?)" "操作说明 (?)")
      'default)
     (if (functionp egfx-game-hub-function)
         (concat "  "
                 (egfx-game-shell-hl-button
                  (egfx-game-t "Hub" "返回")
                  #'egfx-tyrian--return-hub
                  (egfx-game-t "Return to Arcade hub (b)" "返回游戏库 (b)")
                  'shadow))
       "")
     "  "
     (egfx-game-shell-hl-button
      (egfx-game-t "Quit" "退出")
      #'egfx-game-shell-quit
      (egfx-game-t "Quit game (q)" "退出游戏 (q)")
      'shadow))))

(defun egfx-tyrian--handle-event (buffer ev)
  "Handle native provider event EV for `egfx-tyrian' BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (unless (egfx-game-shell-handle-gamepad buffer ev #'egfx-tyrian--toggle-guide t)
        (pcase (plist-get ev :type)
          ('stats
           (let ((was-paused egfx-tyrian--paused))
             (setq egfx-tyrian--fps (float (or (plist-get ev :fps) 0.0))
                   egfx-tyrian--paused (and (plist-get ev :paused) t)
                   egfx-tyrian--muted (and (plist-get ev :muted) t))
             (unless (eq was-paused egfx-tyrian--paused)
               (egfx-game-shell-set-paused buffer egfx-tyrian--paused)))
           (force-mode-line-update))
          ('tyrian-quit
           (message "%s" (egfx-game-t "OpenTyrian exited cleanly" "OpenTyrian 已正常退出"))
           (egfx-game-shell-quit))
          ((or 'focus-in 'focus-gained)
           (setq egfx-tyrian--focused t)
           (force-mode-line-update))
          ((or 'focus-out 'focus-lost)
           (setq egfx-tyrian--focused nil)
           (force-mode-line-update)))))))

(defun egfx-tyrian--cleanup-buffer ()
  "Close live `egfx-tyrian' canvas cleanly when buffer is killed."
  (when (and egfx-tyrian--canvas (egfx-live-p egfx-tyrian--canvas))
    (ignore-errors (egfx-close egfx-tyrian--canvas)))
  (setq egfx-tyrian--canvas nil))

(defvar-keymap egfx-tyrian-mode-map
  :doc "Keymap for `egfx-tyrian-mode' when Emacs holds keyboard focus."
  "RET" (lambda () (interactive) (egfx-tyrian--focus-canvas))
  "<escape>" (lambda () (interactive) (egfx-tyrian--toggle-guide))
  "?" (lambda () (interactive) (egfx-tyrian--toggle-guide))
  "h" (lambda () (interactive) (egfx-tyrian--toggle-guide))
  "K" (lambda () (interactive) (egfx-tyrian--open-keybindings))
  "b" (lambda () (interactive) (egfx-tyrian--return-hub))
  "p" #'egfx-tyrian-pause
  "SPC" #'egfx-tyrian-pause
  "g" #'egfx-tyrian-in-game-menu
  "m" #'egfx-tyrian-toggle-mute
  "f" #'egfx-tyrian-cycle-fit
  "n" #'egfx-tyrian-cycle-filter
  "c" #'egfx-tyrian-snapshot
  "q" #'egfx-game-shell-quit
  "Q" (lambda () (interactive) (egfx-game-shell-quit t)))

(define-derived-mode egfx-tyrian-mode special-mode "OpenTyrian"
  "Major mode hosting native OpenTyrian vertical shoot-'em-up over `egfx'."
  :group 'egfx-tyrian
  (setq-local buffer-read-only t
              cursor-type nil
              truncate-lines t
              show-trailing-whitespace nil
              header-line-format '(:eval (egfx-tyrian--render-header-line)))
  (add-hook 'kill-buffer-hook #'egfx-tyrian--cleanup-buffer nil t))

(defun egfx-tyrian--on-global-mute (muted)
  "Apply global Boss Key MUTED state across all live `egfx-tyrian' buffers."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (and (derived-mode-p 'egfx-tyrian-mode)
                   egfx-tyrian--canvas
                   (egfx-live-p egfx-tyrian--canvas))
          (ignore-errors (egfx-tyrian--call egfx-tyrian--canvas 'set-mute (and muted t)))
          (setq egfx-tyrian--muted (and muted t))
          (force-mode-line-update))))))

(with-eval-after-load 'egfx-audio
  (add-hook 'egfx-audio-mute-hook #'egfx-tyrian--on-global-mute))

(defun egfx-tyrian-play (&optional data-dir)
  "Launch native OpenTyrian inside an Emacs buffer.
Optional DATA-DIR overrides `egfx-tyrian-data-directory'.  When Tyrian 2.1
data files are missing, interactively offers 1-click download."
  (interactive)
  (let* ((dir (expand-file-name (or data-dir egfx-tyrian-data-directory)))
         (chosen
          (cond
           ((eq egfx-default-backend 'mock) dir)
           ((egfx-tyrian-data-ready-p dir) dir)
           ((and (not noninteractive)
                 (y-or-n-p
                  (egfx-game-t
                   "Tyrian 2.1 data not found.  Download freeware Tyrian 2.1 (~4.6 MB)? "
                   "未找到 Tyrian 2.1 数据包，是否下载免费版 Tyrian 2.1（约 4.6 MB）？")))
            (egfx-tyrian-install-data))
           (t
            (user-error "%s"
                        (format (egfx-game-t
                                 "Tyrian 2.1 data not found in %s (run M-x egfx-tyrian-install-data)"
                                 "目录 %s 中未找到 Tyrian 2.1 数据包（请运行 M-x egfx-tyrian-install-data）")
                                dir)))))
         (buf (get-buffer-create "*egfx-tyrian: OpenTyrian*"))
         (win (progn (pop-to-buffer-same-window buf) (selected-window))))
    (with-current-buffer buf
      (when (and egfx-tyrian--canvas (egfx-live-p egfx-tyrian--canvas))
        (egfx-close egfx-tyrian--canvas)
        (setq egfx-tyrian--canvas nil))
      (egfx-tyrian-mode)
      (setq egfx-tyrian--data-dir chosen
            egfx-tyrian--fit egfx-tyrian-default-fit
            egfx-tyrian--filter egfx-tyrian-default-filter
            egfx-tyrian--paused nil
            egfx-tyrian--muted nil)
      (let ((cv (condition-case err
                    (egfx-tyrian--mount-canvas
                     win egfx-tyrian--fit egfx-tyrian--filter
                     (lambda (ev) (egfx-tyrian--handle-event buf ev)))
                  (error
                   (kill-buffer buf)
                   (signal (car err) (cdr err))))))
        (setq egfx-tyrian--canvas cv)
        (unless (eq (plist-get (egfx-canvas-info cv) :backend) 'mock)
          (make-directory egfx-tyrian-saves-directory t))
        (condition-case err
            (progn
              (ignore-errors (egfx-tyrian--call cv 'set-keymap (egfx-tyrian--encode-keymap)))
              (egfx-tyrian--call cv 'set-volume (float egfx-tyrian-default-volume))
              (egfx-tyrian--call cv 'load chosen (expand-file-name egfx-tyrian-saves-directory)))
          (error
           (egfx-close cv)
           (setq egfx-tyrian--canvas nil)
           (kill-buffer buf)
           (signal (car err) (cdr err))))
        (egfx-game-shell-register-session
         :buffer buf
         :game-id "tyrian/opentyrian"
         :title "OpenTyrian"
         :pause-fn (lambda ()
                     (when (and (buffer-live-p buf)
                                (with-current-buffer buf
                                  (and egfx-tyrian--canvas (egfx-live-p egfx-tyrian--canvas))))
                       (with-current-buffer buf (egfx-tyrian-pause t))))
         :resume-fn (lambda ()
                      (when (and (buffer-live-p buf)
                                 (with-current-buffer buf
                                   (and egfx-tyrian--canvas (egfx-live-p egfx-tyrian--canvas))))
                        (with-current-buffer buf (egfx-tyrian-pause nil))))
         :mute-fn (lambda (muted)
                    (when (and (buffer-live-p buf)
                               (with-current-buffer buf
                                 (and egfx-tyrian--canvas (egfx-live-p egfx-tyrian--canvas))))
                      (with-current-buffer buf
                        (ignore-errors (egfx-tyrian--call egfx-tyrian--canvas 'set-mute (and muted t)))
                        (setq egfx-tyrian--muted (and muted t))
                        (force-mode-line-update))))
         :focus-fn (lambda ()
                     (when (buffer-live-p buf)
                       (with-current-buffer buf (egfx-tyrian--focus-canvas t)))))
        (force-mode-line-update)
        (unless (or noninteractive (eq (plist-get (egfx-canvas-info cv) :backend) 'mock))
          (if egfx-game-guide-auto-open
              (egfx-game-guide-show (egfx-tyrian--guide-spec))
            (egfx-refresh cv)
            (egfx-tyrian--focus-canvas t)))))
    buf))

(defun egfx-tyrian-pause (&optional state)
  "Toggle pause in the active `egfx-tyrian' buffer, or set explicit STATE."
  (interactive)
  (egfx-tyrian--ensure-buffer)
  (let ((want (if (null state) (not egfx-tyrian--paused) (and state t))))
    (egfx-tyrian--call egfx-tyrian--canvas (if want 'pause 'resume))
    (setq egfx-tyrian--paused want)
    (egfx-game-shell-set-paused (current-buffer) want)
    (force-mode-line-update)
    want))

(defun egfx-tyrian-in-game-menu ()
  "Toggle OpenTyrian's own in-game menu (sends Escape into OpenTyrian)."
  (interactive)
  (egfx-tyrian--ensure-buffer)
  (egfx-tyrian--call egfx-tyrian--canvas 'menu-key))

(defun egfx-tyrian-toggle-mute ()
  "Toggle audio mute in the current `egfx-tyrian' buffer."
  (interactive)
  (egfx-tyrian--ensure-buffer)
  (let ((next (not egfx-tyrian--muted)))
    (egfx-tyrian--call egfx-tyrian--canvas 'set-mute next)
    (setq egfx-tyrian--muted next)
    (force-mode-line-update)
    next))

(defun egfx-tyrian-cycle-fit ()
  "Cycle aspect-fit mode (`contain' -> `integer' -> `fill')."
  (interactive)
  (egfx-tyrian--ensure-buffer)
  (let ((next (pcase egfx-tyrian--fit
                ('contain 'integer)
                ('integer 'fill)
                (_ 'contain))))
    (egfx-configure egfx-tyrian--canvas :fit next)
    (setq egfx-tyrian--fit next)
    (force-mode-line-update)
    next))

(defun egfx-tyrian-cycle-filter ()
  "Toggle pixel sampling filter (`nearest' <-> `linear')."
  (interactive)
  (egfx-tyrian--ensure-buffer)
  (let ((next (if (eq egfx-tyrian--filter 'nearest) 'linear 'nearest)))
    (egfx-configure egfx-tyrian--canvas :pixel-filter next)
    (setq egfx-tyrian--filter next)
    (force-mode-line-update)
    next))

(defun egfx-tyrian-snapshot (&optional file)
  "Capture current rendered OpenTyrian frame as an Emacs image or write TIFF."
  (interactive (list (when current-prefix-arg
                       (read-file-name "Save OpenTyrian snapshot TIFF: " nil nil nil
                                       "egfx-tyrian.tiff"))))
  (egfx-tyrian--ensure-buffer)
  (if (and (stringp file) (not (string-empty-p file)))
      (let ((tiff (egfx-snapshot egfx-tyrian--canvas :format 'tiff)))
        (unless tiff
          (signal 'egfx-tyrian-error '("Snapshot unavailable on current backend")))
        (let ((coding-system-for-write 'no-conversion))
          (with-temp-file file
            (set-buffer-multibyte nil)
            (insert tiff)))
        file)
    (egfx-snapshot egfx-tyrian--canvas :format 'image)))

(defun egfx-tyrian-doctor ()
  "Return and display a diagnostic report for `egfx-tyrian'."
  (interactive)
  (let* ((caps (egfx-capabilities))
         (mod (egfx-tyrian--load-module))
         (data-ok (egfx-tyrian-data-ready-p))
         (report (list :gpu (plist-get caps :gpu)
                       :gamepad (plist-get caps :gamepad)
                       :native-module (and mod t)
                       :native-module-path (and (stringp mod) mod)
                       :provider-registered (and egfx-tyrian--egfx-registered t)
                       :data-ready (and data-ok t)
                       :data-directory (expand-file-name egfx-tyrian-data-directory))))
    (when (called-interactively-p 'any)
      (message "egfx-tyrian: gpu=%s module=%s data-ready=%s gamepad=%s"
               (plist-get report :gpu)
               (plist-get report :native-module)
               (plist-get report :data-ready)
               (plist-get report :gamepad)))
    report))

(provide 'egfx-tyrian-app)
;;; egfx-tyrian-app.el ends here
