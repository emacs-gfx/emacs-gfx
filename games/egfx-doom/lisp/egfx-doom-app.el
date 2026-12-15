;;; egfx-doom-app.el --- Interactive 3D Doom FPS buffer host and HUD -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hosts native 3D DOOM / Freedoom inside an Emacs buffer via `egfx''s GPU
;; blitter with Pointer Lock FPS mouse turning, WASD + Arrow keys, native
;; Gamepad, real DMX SFX via shared `egfx-audio', and clickable HUD controls.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-game)
(require 'egfx-doom-backend)
(require 'egfx-doom-iwad)

(egfx-game-keys-register
 'doom
 :title '(:en "First-Person Shooter" :zh "第一人称射击")
 :actions '((forward      (:en "Move Forward"   :zh "前进")        up)
            (backward     (:en "Move Backward"  :zh "后退")        down)
            (turn-left    (:en "Turn Left"      :zh "左转")        left)
            (turn-right   (:en "Turn Right"     :zh "右转")        right)
            (strafe-left  (:en "Strafe Left"    :zh "左平移")      comma)
            (strafe-right (:en "Strafe Right"   :zh "右平移")      period)
            (fire         (:en "Fire"           :zh "开火")        lctrl)
            (use          (:en "Open / Use"     :zh "开门 / 交互") space)
            (run          (:en "Run"            :zh "奔跑")        lshift)
            (map          (:en "Automap"        :zh "小地图")      tab)
            (menu         (:en "In-Game Menu"   :zh "游戏内菜单")  grave)))

(defcustom egfx-doom-default-fit 'contain
  "Default GPU aspect-fit policy for `egfx-doom' surfaces."
  :type '(choice (const :tag "Contain" contain)
                 (const :tag "Integer" integer)
                 (const :tag "Fill" fill))
  :group 'egfx-doom)

(defcustom egfx-doom-default-filter 'nearest
  "Default pixel sampling filter for `egfx-doom' surfaces."
  :type '(choice (const :tag "Nearest (crisp pixels)" nearest)
                 (const :tag "Linear (smooth)" linear))
  :group 'egfx-doom)

(defcustom egfx-doom-default-volume 0.8
  "Default SFX volume (0.0 to 1.0) for `egfx-doom'."
  :type 'number
  :group 'egfx-doom)

(defcustom egfx-doom-mouse-sensitivity 3.5
  "Pointer Lock horizontal turning sensitivity multiplier for `egfx-doom'."
  :type 'number
  :group 'egfx-doom)

(defcustom egfx-doom-pointer-lock t
  "When non-nil, enable OS Pointer Lock on click for 360-degree FPS mouse turning."
  :type 'boolean
  :group 'egfx-doom)

(defvar-local egfx-doom--canvas nil)
(defvar-local egfx-doom--wad-path nil)
(defvar-local egfx-doom--pwads nil)
(defvar-local egfx-doom--title "DOOM")
(defvar-local egfx-doom--paused nil)
(defvar-local egfx-doom--muted nil)
(defvar-local egfx-doom--fit 'contain)
(defvar-local egfx-doom--filter 'nearest)
(defvar-local egfx-doom--pointer-lock t)
(defvar-local egfx-doom--fps 0.0)
(defvar-local egfx-doom--focused nil)

(defun egfx-doom--ensure-buffer ()
  "Signal `user-error' unless current buffer is a live `egfx-doom' session."
  (unless (and (derived-mode-p 'egfx-doom-mode)
               egfx-doom--canvas
               (egfx-live-p egfx-doom--canvas))
    (user-error "%s"
                (egfx-game-t
                 "Current buffer is not a live `egfx-doom' session"
                 "当前缓冲区不是运行中的 `egfx-doom' 会话"))))

(defun egfx-doom--game-id (wad-path)
  "Derive canonical session game-id string for WAD-PATH."
  (let ((base (downcase (file-name-base (or wad-path "doom")))))
    (cond
     ((string= base "freedoom1") "doom/freedoom1")
     ((string= base "freedoom2") "doom/freedoom2")
     (t (concat "doom/" base)))))

(defun egfx-doom--display-title (wad-path &optional pwads)
  "Return human-readable title string for IWAD WAD-PATH and optional PWADS."
  (let* ((base (downcase (file-name-base (or wad-path "doom"))))
         (iwad-title (cond
                      ((string= base "freedoom1") "Freedoom: Phase 1")
                      ((string= base "freedoom2") "Freedoom: Phase 2")
                      (t (upcase base)))))
    (if pwads
        (format "%s + %s"
                iwad-title
                (mapconcat (lambda (p) (upcase (file-name-base p))) pwads " + "))
      iwad-title)))

(defun egfx-doom--encode-keymap ()
  "Encode current `egfx-game-keys' `'doom' bindings into \"HID:ACTION,...\"."
  (mapconcat
   (lambda (pair)
     (let* ((act (car pair))
            (ksym (cdr pair))
            (hid (egfx-game-keys-hid-code ksym)))
       (if hid (format "%d:%s" hid (symbol-name act)) "")))
   (egfx-game-keys-get 'doom)
   ","))

(defun egfx-doom--sync-live-keymaps (profile)
  "Apply updated `'doom' keybindings live to all active `egfx-doom' sessions."
  (when (eq profile 'doom)
    (let ((spec (egfx-doom--encode-keymap)))
      (dolist (buf (buffer-list))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when (and (derived-mode-p 'egfx-doom-mode)
                       egfx-doom--canvas
                       (egfx-live-p egfx-doom--canvas))
              (ignore-errors (egfx-doom--call egfx-doom--canvas 'set-keymap spec))
              (force-mode-line-update))))))))

(add-hook 'egfx-game-keys-change-hook #'egfx-doom--sync-live-keymaps)

(defun egfx-doom--focus-canvas (&optional quiet)
  "Grab OS raw keyboard focus for the active `egfx-doom' canvas."
  (when (and egfx-doom--canvas (egfx-live-p egfx-doom--canvas))
    (if (egfx-game-shell-grab-focus egfx-doom--canvas (current-buffer))
        (progn
          (setq egfx-doom--focused t)
          (force-mode-line-update)
          t)
      (unless quiet
        (message "%s"
                 (egfx-game-t
                  "Click the game canvas for low-latency controls; press ESC to release mouse and return to Emacs"
                  "点击游戏画面即可切入低延迟操控，按 ESC 释放鼠标并返回 Emacs")))
      nil)))

(defun egfx-doom--guide-spec ()
  "Build dynamic `egfx-game-guide-show' spec for current `egfx-doom' session."
  (let* ((k (lambda (act) (egfx-game-keys-action-label 'doom act)))
         (buf (current-buffer))
         (is-p2 (and (stringp egfx-doom--wad-path)
                     (string-match-p "freedoom2\\.wad\\'" (downcase egfx-doom--wad-path)))))
    (list :title (format "%s (3D FPS)" (or egfx-doom--title "DOOM"))
          :goal (if is-p2
                    (egfx-game-t
                     "Classic 32-level Doom II compatible 3D FPS campaign with OPL/FM music & DMX SFX: press Enter to start, collect weapons and keys, and reach each exit."
                     "经典 32 关 Doom II 兼容第一人称 3D 射击战役，内置 OPL/FM 背景音乐与 DMX 音效：按 Enter 开始游戏，收集武器与钥匙卡抵达每关出口。")
                  (egfx-game-t
                   "Classic 36-level first-person 3D shooter campaign with OPL/FM music & DMX SFX: press Enter to start, defeat demons, collect keys, and reach each exit."
                   "经典 36 关第一人称 3D 射击战役，内置 OPL/FM 背景音乐与 DMX 音效：按 Enter 开始新游戏，消灭恶魔、拾取钥匙开门、抵达每关出口。"))
          :controls (list (cons (format "%s / %s / %s / %s"
                                        (funcall k 'forward) (funcall k 'backward)
                                        (funcall k 'turn-left) (funcall k 'turn-right))
                                (egfx-game-t "Move Forward / Backward / Turn Left / Turn Right"
                                             "前进 / 后退 / 左转 / 右转"))
                          (cons (format "%s / %s" (funcall k 'strafe-left) (funcall k 'strafe-right))
                                (egfx-game-t "Strafe Left / Right (or click canvas for 360° mouse look)"
                                             "左右平移（也可点击画面启用鼠标 360° 转向）"))
                          (cons (format "%s / %s"
                                        (egfx-game-t "Left Click" "鼠标左键")
                                        (funcall k 'fire))
                                (egfx-game-t "Fire Weapon" "开火射击"))
                          (cons (funcall k 'use)
                                (egfx-game-t "Open Door / Activate Switch (Use)"
                                             "开门 / 启动机关（Use）"))
                          (cons (format "%s · 1-7 · %s" (funcall k 'run) (funcall k 'map))
                                (egfx-game-t "Run · Switch Weapons · Toggle Automap"
                                             "奔跑 · 切武器 · 开关小地图"))
                          (cons (format "%s / ESC" (funcall k 'menu))
                                (egfx-game-t "In-Game Menu / Release Mouse & Return to Emacs"
                                             "游戏内菜单 / 释放鼠标退回 Emacs")))
          :gamepad (if (egfx-game-gamepad-nintendo-p)
                       (egfx-game-t
                        "Menu: Stick/D-Pad Move · A/+ Confirm · B/ZL Back | Play: L-Stick Move · R-Stick Turn · ZR/A Fire · B Use · X Weapon · Home/-++ Hub"
                        "菜单: 左摇杆/方向 选择 · A/+ 确认 · B/ZL 返回 | 战斗: 左摇杆移动 · 右摇杆转向 · ZR/A 开火 · B 开门 · X 切武器 · Home/-++ 菜单")
                     (egfx-game-t
                      "Menu: Stick/D-Pad Move · A/+ Confirm · B/LT Back | Play: L-Stick Move · R-Stick Turn · RT Fire · A Use · Y Weapon · Home/Menu"
                      "菜单: 左摇杆/方向 选择 · 下键/+ 确认 · 右键/LT 返回 | 战斗: 左摇杆移动 · 右摇杆转向 · RT 开火 · 下键 开门 · 上键 切武器"))
          :emacs-keys (list (cons "Enter" (egfx-game-t "Focus Game" "回到游戏"))
                            (cons "p" (egfx-game-t "Pause" "暂停"))
                            (cons "g" (egfx-game-t "Game Menu" "游戏菜单"))
                            (cons "l" (egfx-game-t "Mouse Lock" "鼠标锁定"))
                            (cons "m" (egfx-game-t "Mute" "静音"))
                            (cons "K" (egfx-game-t "Keys" "改键"))
                            (cons "?" (egfx-game-t "Controls" "隐/显说明"))
                            (cons "b" (egfx-game-t "Arcade" "大厅"))
                            (cons "q" (egfx-game-t "Quit" "退出")))
          :key-profile 'doom
          :owner buf
          :focus-fn (lambda ()
                      (when (buffer-live-p buf)
                        (with-current-buffer buf (egfx-doom--focus-canvas t)))))))

(defun egfx-doom--toggle-guide ()
  "Toggle centered controls popup for `egfx-doom'."
  (egfx-doom--ensure-buffer)
  (egfx-game-guide-show (egfx-doom--guide-spec) t))

(defun egfx-doom--open-keybindings ()
  "Open centered keybinding customizer for `egfx-doom'."
  (egfx-game-keys-customize 'doom))

(defun egfx-doom--return-hub ()
  "Return from `egfx-doom' to the registered game hub or close window."
  (egfx-game-open-hub))

(defun egfx-doom--render-header-line ()
  "Render restrained product-grade FPS HUD in `header-line'."
  (let* ((sep (propertize "  │  " 'face 'shadow))
         (fps-str (if egfx-doom--paused
                      (egfx-game-t "Paused" "已暂停")
                    (format "%.0f fps" egfx-doom--fps)))
         (badge (egfx-game-shell-focus-indicator
                 egfx-doom--focused
                 (lambda () (egfx-doom--focus-canvas)))))
    (concat
     "  "
     (propertize (or egfx-doom--title "DOOM") 'face '(:weight bold :foreground "#f8fafc"))
     "  "
     (propertize fps-str 'face (if egfx-doom--paused 'warning 'shadow))
     sep
     badge
     sep
     (egfx-game-shell-hl-button
      (if egfx-doom--paused
          (egfx-game-t "Resume" "继续")
        (egfx-game-t "Pause" "暂停"))
      #'egfx-doom-pause
      (egfx-game-t "Pause / Resume (p)" "暂停 / 继续 (p)")
      (if egfx-doom--paused 'warning 'default))
     "  "
     (egfx-game-shell-hl-button
      (egfx-game-t "Menu" "菜单")
      #'egfx-doom-in-game-menu
      (egfx-game-t "Open Doom in-game menu (g)" "打开 Doom 内置菜单 (g)")
      'default)
     "  "
     (egfx-game-shell-hl-button
      (if egfx-doom--pointer-lock
          (egfx-game-t "Mouse:On" "鼠标转向:开")
        (egfx-game-t "Mouse:Off" "鼠标转向:关"))
      #'egfx-doom-toggle-pointer-lock
      (egfx-game-t "Toggle mouse pointer lock (l)" "切换鼠标锁定转向 (l)")
      (if egfx-doom--pointer-lock 'default 'shadow))
     "  "
     (egfx-game-shell-hl-button
      (if egfx-doom--muted
          (egfx-game-t "Muted" "静音")
        (egfx-game-t "Audio" "声音"))
      #'egfx-doom-toggle-mute
      (egfx-game-t "Toggle audio mute (m)" "切换静音 (m)")
      (if egfx-doom--muted 'warning 'default))
     sep
     (egfx-game-shell-hl-button
      (egfx-game-t "Keys" "按键")
      #'egfx-doom--open-keybindings
      (egfx-game-t "Keybindings (K)" "按键设置 (K)")
      'default)
     "  "
     (egfx-game-shell-hl-button
      (egfx-game-t "Guide" "说明")
      #'egfx-doom--toggle-guide
      (egfx-game-t "Controls guide (?)" "操作说明 (?)")
      'default)
     (if (functionp egfx-game-hub-function)
         (concat "  "
                 (egfx-game-shell-hl-button
                  (egfx-game-t "Hub" "返回")
                  #'egfx-doom--return-hub
                  (egfx-game-t "Return to Arcade hub (b)" "返回游戏库 (b)")
                  'shadow))
       "")
     "  "
     (egfx-game-shell-hl-button
      (egfx-game-t "Quit" "退出")
      #'egfx-game-shell-quit
      (egfx-game-t "Quit game (q)" "退出游戏 (q)")
      'shadow))))

(defun egfx-doom--handle-event (buffer ev)
  "Handle native provider event EV for `egfx-doom' BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (unless (egfx-game-shell-handle-gamepad buffer ev #'egfx-doom--toggle-guide)
        (pcase (plist-get ev :type)
          ('stats
           (let ((was-paused egfx-doom--paused))
             (setq egfx-doom--fps (float (or (plist-get ev :fps) 0.0))
                   egfx-doom--paused (and (plist-get ev :paused) t)
                   egfx-doom--muted (and (plist-get ev :muted) t))
             (unless (eq was-paused egfx-doom--paused)
               (egfx-game-shell-set-paused buffer egfx-doom--paused)))
           (force-mode-line-update))
          ('doom-quit
           (message "%s" (egfx-game-t "DOOM exited cleanly" "DOOM 已正常退出"))
           (egfx-game-shell-quit))
          ((or 'focus-in 'focus-gained)
           (setq egfx-doom--focused t)
           (force-mode-line-update))
          ((or 'focus-out 'focus-lost)
           (setq egfx-doom--focused nil)
           (force-mode-line-update)))))))

(defun egfx-doom--cleanup-buffer ()
  "Close live `egfx-doom' canvas cleanly when buffer is killed."
  (when (and egfx-doom--canvas (egfx-live-p egfx-doom--canvas))
    (ignore-errors (egfx-close egfx-doom--canvas)))
  (setq egfx-doom--canvas nil))

(defvar-keymap egfx-doom-mode-map
  :doc "Keymap for `egfx-doom-mode' when Emacs holds keyboard focus."
  "RET" (lambda () (interactive) (egfx-doom--focus-canvas))
  "<escape>" (lambda () (interactive) (egfx-doom--toggle-guide))
  "?" (lambda () (interactive) (egfx-doom--toggle-guide))
  "h" (lambda () (interactive) (egfx-doom--toggle-guide))
  "K" (lambda () (interactive) (egfx-doom--open-keybindings))
  "b" (lambda () (interactive) (egfx-doom--return-hub))
  "p" #'egfx-doom-pause
  "SPC" #'egfx-doom-pause
  "g" #'egfx-doom-in-game-menu
  "l" #'egfx-doom-toggle-pointer-lock
  "m" #'egfx-doom-toggle-mute
  "f" #'egfx-doom-cycle-fit
  "n" #'egfx-doom-cycle-filter
  "c" #'egfx-doom-snapshot
  "q" #'egfx-game-shell-quit
  "Q" (lambda () (interactive) (egfx-game-shell-quit t)))

(define-derived-mode egfx-doom-mode special-mode "Doom"
  "Major mode hosting native 3D DOOM / Freedoom over `egfx'."
  :group 'egfx-doom
  (setq-local buffer-read-only t
              cursor-type nil
              truncate-lines t
              show-trailing-whitespace nil
              header-line-format '(:eval (egfx-doom--render-header-line)))
  (add-hook 'kill-buffer-hook #'egfx-doom--cleanup-buffer nil t))

(defun egfx-doom--on-global-mute (muted)
  "Apply global Boss Key MUTED state across all live `egfx-doom' buffers."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (and (derived-mode-p 'egfx-doom-mode)
                   egfx-doom--canvas
                   (egfx-live-p egfx-doom--canvas))
          (ignore-errors (egfx-doom--call egfx-doom--canvas 'set-mute (and muted t)))
          (setq egfx-doom--muted (and muted t))
          (force-mode-line-update))))))

(with-eval-after-load 'egfx-audio
  (add-hook 'egfx-audio-mute-hook #'egfx-doom--on-global-mute))

(defun egfx-doom-play (&optional wad pwads)
  "Launch 3D DOOM / Freedoom inside an Emacs buffer.
Optional WAD specifies an IWAD file path.  When nil, uses the first WAD in
`egfx-doom-wads-directory', or offers to install Freedoom Phase 1 & 2.
Optional PWADS specifies a PWAD file path string or list of PWAD paths loaded
via Doom's `-file' flag."
  (interactive)
  (let* ((wads (egfx-doom-discover-wads))
         (chosen
          (cond
           ((and (stringp wad) (not (string-empty-p wad)))
            (expand-file-name wad))
           ((eq egfx-default-backend 'mock)
            (expand-file-name "freedoom1.wad" egfx-doom-wads-directory))
           (wads
            (if (or (= (length wads) 1) (not (called-interactively-p 'any)))
                (or (cl-find-if (lambda (p) (string-match-p "freedoom1\\.wad\\'" (downcase p))) wads)
                    (car wads))
              (let* ((alist (mapcar (lambda (p) (cons (file-name-nondirectory p) p)) wads))
                     (pick (completing-read
                            (egfx-game-t "Select DOOM IWAD: " "选择 DOOM IWAD: ")
                            (mapcar #'car alist) nil t)))
                (cdr (assoc pick alist)))))
           ((and (not noninteractive)
                 (y-or-n-p
                  (egfx-game-t
                   "No DOOM WAD found.  Download free open-source Freedoom Phase 1 & 2 (~18 MB)? "
                   "未找到 DOOM WAD，是否下载免费开源的 Freedoom 第一、二部（约 18 MB）？")))
            (egfx-doom-install-freedoom))
           (t
            (user-error "%s"
                        (format (egfx-game-t
                                 "No WAD found in %s (run M-x egfx-doom-install-freedoom)"
                                 "目录 %s 中未找到 WAD（请运行 M-x egfx-doom-install-freedoom）")
                                egfx-doom-wads-directory)))))
         (pwad-list
          (cl-loop for p in (cond
                             ((null pwads) nil)
                             ((stringp pwads) (list pwads))
                             ((listp pwads) pwads)
                             (t nil))
                   when (and (stringp p) (not (string-empty-p (string-trim p))))
                   collect (expand-file-name (string-trim p))))
         (pwad-args (egfx-doom--encode-pwad-args pwad-list)))
    (unless (or (eq egfx-default-backend 'mock) (file-readable-p chosen))
      (user-error "%s"
                  (format (egfx-game-t "WAD file not readable: %s" "无法读取 WAD 文件: %s")
                          chosen)))
    (unless (eq egfx-default-backend 'mock)
      (dolist (pw pwad-list)
        (unless (file-readable-p pw)
          (user-error "%s"
                      (format (egfx-game-t "PWAD file not readable: %s" "无法读取 PWAD 文件: %s")
                              pw)))))
    (let* ((title (egfx-doom--display-title chosen pwad-list))
           (game-id (egfx-doom--game-id chosen))
           (buf (get-buffer-create (format "*egfx-doom: %s*" title)))
           (win (progn (pop-to-buffer-same-window buf) (selected-window))))
      (with-current-buffer buf
        (when (and egfx-doom--canvas (egfx-live-p egfx-doom--canvas))
          (egfx-close egfx-doom--canvas)
          (setq egfx-doom--canvas nil))
        (egfx-doom-mode)
        (setq egfx-doom--wad-path chosen
              egfx-doom--pwads pwad-list
              egfx-doom--title title
              egfx-doom--fit egfx-doom-default-fit
              egfx-doom--filter egfx-doom-default-filter
              egfx-doom--pointer-lock (and egfx-doom-pointer-lock t)
              egfx-doom--paused nil
              egfx-doom--muted nil)
        (let ((cv (condition-case err
                      (egfx-doom--mount-canvas
                       win egfx-doom--fit egfx-doom--filter egfx-doom--pointer-lock
                       (lambda (ev) (egfx-doom--handle-event buf ev))
                       pwad-args)
                    (error
                     (kill-buffer buf)
                     (signal (car err) (cdr err))))))
          (setq egfx-doom--canvas cv)
          (unless (eq (plist-get (egfx-canvas-info cv) :backend) 'mock)
            (make-directory egfx-doom-saves-directory t))
          (condition-case err
              (progn
                (ignore-errors (egfx-doom--call cv 'set-keymap (egfx-doom--encode-keymap)))
                (ignore-errors
                  (egfx-doom--call cv 'set-confirm-style
                                   (symbol-name egfx-game-gamepad-confirm-style)
                                   (and (egfx-game-gamepad-nintendo-p) t)))
                (egfx-doom--call cv 'set-volume (float egfx-doom-default-volume))
                (egfx-doom--call cv 'set-mouse-sens (float egfx-doom-mouse-sensitivity))
                (apply #'egfx-doom--call cv 'load chosen
                       (expand-file-name egfx-doom-saves-directory)
                       (when pwad-args (list pwad-args))))
            (error
             (egfx-close cv)
             (setq egfx-doom--canvas nil)
             (kill-buffer buf)
             (signal (car err) (cdr err))))
          (egfx-game-shell-register-session
           :buffer buf
           :game-id game-id
           :title title
           :pause-fn (lambda ()
                       (when (and (buffer-live-p buf)
                                  (with-current-buffer buf
                                    (and egfx-doom--canvas (egfx-live-p egfx-doom--canvas))))
                         (with-current-buffer buf (egfx-doom-pause t))))
           :resume-fn (lambda ()
                        (when (and (buffer-live-p buf)
                                   (with-current-buffer buf
                                     (and egfx-doom--canvas (egfx-live-p egfx-doom--canvas))))
                          (with-current-buffer buf (egfx-doom-pause nil))))
           :mute-fn (lambda (muted)
                      (when (and (buffer-live-p buf)
                                 (with-current-buffer buf
                                   (and egfx-doom--canvas (egfx-live-p egfx-doom--canvas))))
                        (with-current-buffer buf
                          (ignore-errors (egfx-doom--call egfx-doom--canvas 'set-mute (and muted t)))
                          (setq egfx-doom--muted (and muted t))
                          (force-mode-line-update))))
           :focus-fn (lambda ()
                       (when (buffer-live-p buf)
                         (with-current-buffer buf (egfx-doom--focus-canvas t)))))
          (force-mode-line-update)
          (unless (or noninteractive (eq (plist-get (egfx-canvas-info cv) :backend) 'mock))
            (if egfx-game-guide-auto-open
                (egfx-game-guide-show (egfx-doom--guide-spec))
              (egfx-refresh cv)
              (egfx-doom--focus-canvas t)))))
      buf)))

(defun egfx-doom-play-pwad (pwad &optional iwad)
  "Launch 3D DOOM / Freedoom loading custom PWAD file(s) over optional IWAD.
PWAD may be a single `.wad' path string or a list of `.wad' paths.
When IWAD is nil, prefers `freedoom2.wad' (if installed), then `freedoom1.wad',
or falls back to `egfx-doom-play' WAD selection."
  (interactive
   (let* ((pw (read-file-name
               (egfx-game-t "Select DOOM PWAD (.wad): " "选择 DOOM PWAD 模组 (.wad): ")
               nil nil t))
          (iw (when current-prefix-arg
                (let ((wads (egfx-doom-discover-wads)))
                  (if wads
                      (let* ((alist (mapcar (lambda (p) (cons (file-name-nondirectory p) p)) wads))
                             (pick (completing-read
                                    (egfx-game-t "Select base IWAD: " "选择基础 IWAD: ")
                                    (mapcar #'car alist) nil t)))
                        (cdr (assoc pick alist)))
                    (read-file-name
                     (egfx-game-t "Select base IWAD (.wad): " "选择基础 IWAD (.wad): ")
                     nil nil t))))))
     (list pw iw)))
  (let* ((wads (unless iwad (egfx-doom-discover-wads)))
         (base-iwad
          (or iwad
              (cl-find-if (lambda (p) (string-match-p "freedoom2\\.wad\\'" (downcase p))) wads)
              (cl-find-if (lambda (p) (string-match-p "freedoom1\\.wad\\'" (downcase p))) wads)
              (car wads))))
    (egfx-doom-play base-iwad (if (listp pwad) pwad (list pwad)))))

(defun egfx-doom-pause (&optional state)
  "Toggle pause in the active `egfx-doom' buffer, or set explicit STATE."
  (interactive)
  (egfx-doom--ensure-buffer)
  (let ((want (if (null state) (not egfx-doom--paused) (and state t))))
    (egfx-doom--call egfx-doom--canvas (if want 'pause 'resume))
    (setq egfx-doom--paused want)
    (egfx-game-shell-set-paused (current-buffer) want)
    (force-mode-line-update)
    want))

(defun egfx-doom-in-game-menu ()
  "Toggle Doom's own in-game menu (sends `KEY_ESCAPE' into Doom)."
  (interactive)
  (egfx-doom--ensure-buffer)
  (egfx-doom--call egfx-doom--canvas 'menu-key))

(defun egfx-doom-toggle-pointer-lock ()
  "Toggle OS Pointer Lock (360-degree FPS mouse turning) on the Doom canvas."
  (interactive)
  (egfx-doom--ensure-buffer)
  (let ((next (not egfx-doom--pointer-lock)))
    (egfx-configure egfx-doom--canvas :pointer-lock next)
    (setq egfx-doom--pointer-lock next)
    (force-mode-line-update)
    next))

(defun egfx-doom-toggle-mute ()
  "Toggle SFX mute in the current `egfx-doom' buffer."
  (interactive)
  (egfx-doom--ensure-buffer)
  (let ((next (not egfx-doom--muted)))
    (egfx-doom--call egfx-doom--canvas 'set-mute next)
    (setq egfx-doom--muted next)
    (force-mode-line-update)
    next))

(defun egfx-doom-cycle-fit ()
  "Cycle aspect-fit mode (`contain' -> `integer' -> `fill')."
  (interactive)
  (egfx-doom--ensure-buffer)
  (let ((next (pcase egfx-doom--fit
                ('contain 'integer)
                ('integer 'fill)
                (_ 'contain))))
    (egfx-configure egfx-doom--canvas :fit next)
    (setq egfx-doom--fit next)
    (force-mode-line-update)
    next))

(defun egfx-doom-cycle-filter ()
  "Toggle pixel sampling filter (`nearest' <-> `linear')."
  (interactive)
  (egfx-doom--ensure-buffer)
  (let ((next (if (eq egfx-doom--filter 'nearest) 'linear 'nearest)))
    (egfx-configure egfx-doom--canvas :pixel-filter next)
    (setq egfx-doom--filter next)
    (force-mode-line-update)
    next))

(defun egfx-doom-snapshot (&optional file)
  "Capture current rendered 3D Doom frame as an Emacs image or write TIFF to FILE."
  (interactive (list (when current-prefix-arg
                       (read-file-name "Save Doom snapshot TIFF: " nil nil nil
                                       "egfx-doom.tiff"))))
  (egfx-doom--ensure-buffer)
  (if (and (stringp file) (not (string-empty-p file)))
      (let ((tiff (egfx-snapshot egfx-doom--canvas :format 'tiff)))
        (unless tiff
          (signal 'egfx-doom-error '("Snapshot unavailable on current backend")))
        (let ((coding-system-for-write 'no-conversion))
          (with-temp-file file
            (set-buffer-multibyte nil)
            (insert tiff)))
        file)
    (egfx-snapshot egfx-doom--canvas :format 'image)))

(defun egfx-doom-doctor ()
  "Return and display a diagnostic report for `egfx-doom'."
  (interactive)
  (let* ((caps (egfx-capabilities))
         (mod (egfx-doom--load-module))
         (wads (egfx-doom-discover-wads))
         (report (list :gpu (plist-get caps :gpu)
                       :pointer-lock (plist-get caps :pointer-lock)
                       :gamepad (plist-get caps :gamepad)
                       :native-module (and mod t)
                       :native-module-path (and (stringp mod) mod)
                       :provider-registered (and egfx-doom--egfx-registered t)
                       :wads-count (length wads)
                       :wads wads)))
    (when (called-interactively-p 'any)
      (message "egfx-doom: gpu=%s module=%s pointer-lock=%s gamepad=%s wads=%d"
               (plist-get report :gpu)
               (plist-get report :native-module)
               (plist-get report :pointer-lock)
               (plist-get report :gamepad)
               (length wads)))
    report))

(provide 'egfx-doom-app)
;;; egfx-doom-app.el ends here
