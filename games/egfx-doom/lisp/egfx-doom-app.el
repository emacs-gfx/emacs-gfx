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
 :title "第一人称射击"
 :actions '((forward      "前进"        up)
            (backward     "后退"        down)
            (turn-left    "左转"        left)
            (turn-right   "右转"        right)
            (strafe-left  "左平移"      comma)
            (strafe-right "右平移"      period)
            (fire         "开火"        lctrl)
            (use          "开门 / 交互" space)
            (run          "奔跑"        lshift)
            (map          "小地图"      tab)
            (menu         "游戏内菜单"  grave)))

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
    (user-error "Current buffer is not a live `egfx-doom' session")))

(defun egfx-doom--hl-btn (label help fn &optional face)
  "Create a clickable `header-line' button LABEL running FN with tooltip HELP.
Optional FACE overrides default button styling."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let ((win (posn-window (event-start ev))))
                    (when (window-live-p win)
                      (with-selected-window win (funcall fn))))))
    (propertize label
                'face (or face 'default)
                'mouse-face 'highlight
                'help-echo help
                'local-map map)))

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

(defun egfx-doom--focus-canvas (&optional quiet retry)
  "Grab OS raw keyboard focus for the active `egfx-doom' canvas.
When RETRY is non-nil and the immediate grab fails, retry once after 30 ms."
  (when (and egfx-doom--canvas (egfx-live-p egfx-doom--canvas))
    (if (egfx-grab-focus egfx-doom--canvas)
        (progn
          (setq egfx-doom--focused t)
          (force-mode-line-update)
          t)
      (when retry
        (let ((buf (current-buffer)))
          (run-at-time 0.03 nil
                       (lambda (b)
                         (when (and (buffer-live-p b) (eq (current-buffer) b))
                           (with-current-buffer b
                             (egfx-doom--focus-canvas t nil))))
                       buf)))
      (unless quiet
        (message "点击游戏画面即可切入低延迟操控，按 ESC 释放鼠标并返回 Emacs"))
      nil)))

(defun egfx-doom--guide-spec ()
  "Build dynamic `egfx-game-guide-show' spec for current `egfx-doom' session."
  (let* ((k (lambda (act) (egfx-game-keys-action-label 'doom act)))
         (buf (current-buffer)))
    (list :title "Freedoom: Phase 1 (3D FPS)"
          :goal "经典 36 关第一人称 3D 射击战役：按 Enter 开始新游戏，消灭恶魔、拾取钥匙开门、抵达每关出口。"
          :controls (list (cons (format "%s / %s / %s / %s"
                                        (funcall k 'forward) (funcall k 'backward)
                                        (funcall k 'turn-left) (funcall k 'turn-right))
                                "前进 / 后退 / 左转 / 右转")
                          (cons (format "%s / %s" (funcall k 'strafe-left) (funcall k 'strafe-right))
                                "左右平移（也可点击画面启用鼠标 360° 转向）")
                          (cons (format "鼠标左键 / %s" (funcall k 'fire)) "开火射击")
                          (cons (funcall k 'use) "开门 / 启动机关（Use）")
                          (cons (format "%s · 1-7 · %s" (funcall k 'run) (funcall k 'map))
                                "奔跑 · 切武器 · 开关小地图")
                          (cons (format "%s / ESC" (funcall k 'menu))
                                "游戏内菜单 / 释放鼠标退回 Emacs"))
          :gamepad "手柄：左摇杆移动 · 右摇杆转向 · RT 开火 · A 开门"
          :emacs-keys '(("Enter" . "回到游戏") ("p" . "暂停") ("g" . "游戏菜单")
                        ("l" . "鼠标锁定") ("m" . "静音") ("K" . "改键")
                        ("?" . "隐/显说明") ("b" . "大厅") ("q" . "退出"))
          :key-profile 'doom
          :owner buf
          :focus-fn (lambda ()
                      (when (buffer-live-p buf)
                        (with-current-buffer buf (egfx-doom--focus-canvas)))))))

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
         (fps-str (if egfx-doom--paused "已暂停" (format "%.0f fps" egfx-doom--fps)))
         (badge (if egfx-doom--focused
                    (propertize "● 操控中"
                                'face '(:weight medium :foreground "#34d399")
                                'help-echo "键盘已接管游戏，按 ESC 释放鼠标并返回 Emacs")
                  (egfx-doom--hl-btn
                   "○ 点击操控"
                   "点击画面或按 Enter 切入游戏操控（按 ESC 返回 Emacs）"
                   (lambda () (egfx-doom--focus-canvas nil t))
                   '(:weight medium :foreground "#fbbf24")))))
    (concat
     "  "
     (propertize (or egfx-doom--title "DOOM") 'face '(:weight bold :foreground "#f8fafc"))
     "  "
     (propertize fps-str 'face (if egfx-doom--paused 'warning 'shadow))
     sep
     badge
     sep
     (egfx-doom--hl-btn (if egfx-doom--paused "继续" "暂停")
                        "暂停 / 继续 (p)" #'egfx-doom-pause
                        (if egfx-doom--paused 'warning 'default))
     "  "
     (egfx-doom--hl-btn "菜单" "打开 Doom 内置菜单 (g)"
                        #'egfx-doom-in-game-menu 'default)
     "  "
     (egfx-doom--hl-btn (if egfx-doom--pointer-lock "鼠标转向:开" "鼠标转向:关")
                        "切换鼠标锁定转向 (l)" #'egfx-doom-toggle-pointer-lock
                        (if egfx-doom--pointer-lock 'default 'shadow))
     "  "
     (egfx-doom--hl-btn (if egfx-doom--muted "静音" "声音")
                        "切换静音 (m)" #'egfx-doom-toggle-mute
                        (if egfx-doom--muted 'warning 'default))
     sep
     (egfx-doom--hl-btn "按键" "按键设置 (K)" #'egfx-doom--open-keybindings 'default)
     "  "
     (egfx-doom--hl-btn "说明" "操作说明 (?)" #'egfx-doom--toggle-guide 'default)
     (if (functionp egfx-game-hub-function)
         (concat "  " (egfx-doom--hl-btn "返回" "返回游戏库 (b)" #'egfx-doom--return-hub 'shadow))
       ""))))

(defun egfx-doom--handle-event (buffer ev)
  "Handle native provider event EV for `egfx-doom' BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (pcase (plist-get ev :type)
        ('stats
         (setq egfx-doom--fps (float (or (plist-get ev :fps) 0.0))
               egfx-doom--paused (and (plist-get ev :paused) t)
               egfx-doom--muted (and (plist-get ev :muted) t))
         (force-mode-line-update))
        ((or 'focus-in 'focus-gained)
         (setq egfx-doom--focused t)
         (force-mode-line-update))
        ((or 'focus-out 'focus-lost)
         (setq egfx-doom--focused nil)
         (force-mode-line-update))))))

(defun egfx-doom--cleanup-buffer ()
  "Close live `egfx-doom' canvas cleanly when buffer is killed."
  (when (and egfx-doom--canvas (egfx-live-p egfx-doom--canvas))
    (ignore-errors (egfx-close egfx-doom--canvas)))
  (setq egfx-doom--canvas nil))

(defvar-keymap egfx-doom-mode-map
  :doc "Keymap for `egfx-doom-mode' when Emacs holds keyboard focus."
  "RET" (lambda () (interactive) (egfx-doom--focus-canvas))
  "<up>" (lambda () (interactive) (egfx-doom--focus-canvas))
  "<down>" (lambda () (interactive) (egfx-doom--focus-canvas))
  "<left>" (lambda () (interactive) (egfx-doom--focus-canvas))
  "<right>" (lambda () (interactive) (egfx-doom--focus-canvas))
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
  "q" #'quit-window
  "Q" #'kill-current-buffer)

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

(defun egfx-doom-play (&optional wad)
  "Launch 3D DOOM / Freedoom inside an Emacs buffer.
Optional WAD specifies an IWAD file path.  When nil, uses the first WAD in
`egfx-doom-wads-directory', or offers to install open-source Freedoom Phase 1."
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
                (or (cl-find-if (lambda (p) (string-match-p "freedoom1\\.wad\\'" p)) wads)
                    (car wads))
              (let* ((alist (mapcar (lambda (p) (cons (file-name-nondirectory p) p)) wads))
                     (pick (completing-read "Select DOOM IWAD: " (mapcar #'car alist) nil t)))
                (cdr (assoc pick alist)))))
           ((and (not noninteractive)
                 (y-or-n-p "No DOOM WAD found.  Download free open-source Freedoom Phase 1 (~18 MB)? "))
            (egfx-doom-install-freedoom))
           (t
            (user-error "No WAD found in %s (run M-x egfx-doom-install-freedoom)"
                        egfx-doom-wads-directory)))))
    (unless (or (eq egfx-default-backend 'mock) (file-readable-p chosen))
      (user-error "WAD file not readable: %s" chosen))
    (let* ((title (upcase (file-name-base chosen)))
           (buf (get-buffer-create (format "*egfx-doom: %s*" title)))
           (win (progn (pop-to-buffer-same-window buf) (selected-window))))
      (with-current-buffer buf
        (when (and egfx-doom--canvas (egfx-live-p egfx-doom--canvas))
          (egfx-close egfx-doom--canvas)
          (setq egfx-doom--canvas nil))
        (egfx-doom-mode)
        (setq egfx-doom--wad-path chosen
              egfx-doom--title title
              egfx-doom--fit egfx-doom-default-fit
              egfx-doom--filter egfx-doom-default-filter
              egfx-doom--pointer-lock (and egfx-doom-pointer-lock t)
              egfx-doom--paused nil
              egfx-doom--muted nil)
        (let ((cv (condition-case err
                      (egfx-doom--mount-canvas
                       win egfx-doom--fit egfx-doom--filter egfx-doom--pointer-lock
                       (lambda (ev) (egfx-doom--handle-event buf ev)))
                    (error
                     (kill-buffer buf)
                     (signal (car err) (cdr err))))))
          (setq egfx-doom--canvas cv)
          (unless (eq (plist-get (egfx-canvas-info cv) :backend) 'mock)
            (make-directory egfx-doom-saves-directory t))
          (condition-case err
              (progn
                (ignore-errors (egfx-doom--call cv 'set-keymap (egfx-doom--encode-keymap)))
                (egfx-doom--call cv 'set-volume (float egfx-doom-default-volume))
                (egfx-doom--call cv 'set-mouse-sens (float egfx-doom-mouse-sensitivity))
                (egfx-doom--call cv 'load chosen (expand-file-name egfx-doom-saves-directory)))
            (error
             (egfx-close cv)
             (setq egfx-doom--canvas nil)
             (kill-buffer buf)
             (signal (car err) (cdr err))))
          (force-mode-line-update)
          (unless (or noninteractive (eq (plist-get (egfx-canvas-info cv) :backend) 'mock))
            (if egfx-game-guide-auto-open
                (egfx-game-guide-show (egfx-doom--guide-spec))
              (egfx-refresh cv)
              (egfx-doom--focus-canvas t t)))))
      buf)))

(defun egfx-doom-pause (&optional state)
  "Toggle pause in the active `egfx-doom' buffer, or set explicit STATE."
  (interactive)
  (egfx-doom--ensure-buffer)
  (let ((want (if (null state) (not egfx-doom--paused) (and state t))))
    (egfx-doom--call egfx-doom--canvas (if want 'pause 'resume))
    (setq egfx-doom--paused want)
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
