;;; egfx-game-host.el --- Fixed-timestep game host, scene stack & live hot-reload -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hosts interactive 60 FPS GPU games inside Emacs buffers using `egfx-wgpu'
;; 2D Sprite Batch + `egfx-audio' mixer.  Provides a deterministic fixed
;; timestep loop, push/pop scene stack, live-coding file-save hot-reload,
;; GPU Post-FX toggle (None / CRT / Bloom / Vignette), unified `egfx-game-shell'
;; lifecycle/HUD integration, and global Boss Key mute.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-game-i18n)
(require 'egfx-game-shell)
(require 'egfx-game-guide)
(require 'egfx-game-keys)
(require 'egfx-game-input)
(require 'egfx-game-assets)
(require 'egfx-game-world)
(require 'egfx-game-draw)

(declare-function egfx-wgpu-canvas "egfx-wgpu" (&rest args))
(declare-function egfx-wgpu-set-postfx "egfx-wgpu" (canvas mode &optional strength))
(declare-function egfx-audio-start "egfx-audio" (&optional sample-rate))
(declare-function egfx-audio-stop-all "egfx-audio" ())
(declare-function egfx-audio-set-mute "egfx-audio" (muted &optional global))

(define-error 'egfx-game-error "EGFX Game error")

(cl-defstruct (egfx-game-app (:constructor egfx-game-app--create))
  "Live runtime context for an `egfx-game' session."
  id title buffer canvas audio input camera batch
  (virtual-w 320.0) (virtual-h 180.0)
  (fixed-dt (/ 1.0 60.0))
  (accumulator 0.0)
  (last-time 0.0)
  (elapsed 0.0)
  (ticks 0)
  (fps 0.0)
  (last-disp-fps -1)
  (fps-frames 0)
  (fps-win-start 0.0)
  (paused nil)
  (focused nil)
  (muted nil)
  (postfx 'none)
  (scenes nil)
  (timer nil)
  (watches nil)
  (goal nil)
  (on-restart nil)
  (user-data nil))

(defvar-local egfx-game--app nil "Active `egfx-game-app' for this buffer.")
(defvar egfx-game--live-apps nil "List of currently active `egfx-game-app' instances.")

(defun egfx-game--ensure-app ()
  "Return active `egfx-game-app' for current buffer or signal `user-error'."
  (unless (and egfx-game--app (egfx-game-app-p egfx-game--app))
    (user-error "Current buffer is not a live `egfx-game' session"))
  egfx-game--app)

(defun egfx-game--set-paused (app want &optional now)
  "Apply explicit pause state WANT to APP and synchronize `egfx-game-shell'."
  (let ((flag (and want t))
        (ts (or now (float-time)))
        (buf (egfx-game-app-buffer app)))
    (setf (egfx-game-app-paused app) flag)
    (if flag
        (setf (egfx-game-app-accumulator app) 0.0)
      (setf (egfx-game-app-last-time app) ts
            (egfx-game-app-accumulator app) 0.0
            (egfx-game-app-fps-frames app) 0
            (egfx-game-app-fps-win-start app) ts))
    (when (buffer-live-p buf)
      (egfx-game-shell-set-paused buf flag)
      (with-current-buffer buf
        (force-mode-line-update)))
    flag))

;; ---------------------------------------------------------------------------
;; Scene Stack
;; ---------------------------------------------------------------------------

(defun egfx-game-current-scene (app)
  "Return top scene plist on APP's scene stack, or nil."
  (car (egfx-game-app-scenes app)))

(defun egfx-game-push-scene (app scene)
  "Push SCENE plist onto APP's scene stack and invoke its `:on-enter'."
  (push scene (egfx-game-app-scenes app))
  (when-let* ((fn (plist-get scene :on-enter)))
    (funcall fn app))
  scene)

(defun egfx-game-pop-scene (app)
  "Pop top scene from APP's stack, invoking its `:on-exit'."
  (when-let* ((old (pop (egfx-game-app-scenes app))))
    (when-let* ((fn (plist-get old :on-exit)))
      (funcall fn app))
    old))

(defun egfx-game-replace-scene (app scene)
  "Replace top scene of APP with SCENE."
  (egfx-game-pop-scene app)
  (egfx-game-push-scene app scene))

;; ---------------------------------------------------------------------------
;; Live-Coding File-Save Hot-Reload
;; ---------------------------------------------------------------------------

(defun egfx-game-watch-file (app path callback)
  "Register hot-reload CALLBACK when file at PATH is saved in Emacs for APP."
  (let ((abs (file-truename (expand-file-name path))))
    (setf (egfx-game-app-watches app)
          (cons (cons abs callback)
                (assoc-delete-all abs (egfx-game-app-watches app))))
    abs))

(defun egfx-game--on-after-save ()
  "Trigger hot-reload callbacks for any live `egfx-game' watching saved file."
  (when buffer-file-name
    (let ((saved (ignore-errors (file-truename buffer-file-name))))
      (when saved
        (dolist (app egfx-game--live-apps)
          (when (buffer-live-p (egfx-game-app-buffer app))
            (when-let* ((entry (assoc saved (egfx-game-app-watches app))))
              (condition-case err
                  (progn
                    (funcall (cdr entry) app saved)
                    (message "egfx-game [%s]: hot-reloaded %s"
                             (egfx-game-app-title app)
                             (file-name-nondirectory saved)))
                (error
                 (message "egfx-game hot-reload error: %s" (error-message-string err)))))))))))

(add-hook 'after-save-hook #'egfx-game--on-after-save)

;; ---------------------------------------------------------------------------
;; Fixed-Timestep Tick & Render
;; ---------------------------------------------------------------------------

(defun egfx-game--poll-paused-toggle (app &optional now)
  "Poll input while APP is paused and resume cleanly on a `pause' press edge."
  (let ((ts (or now (float-time))))
    (setf (egfx-game-app-last-time app) ts
          (egfx-game-app-accumulator app) 0.0)
    (egfx-game-input-step (egfx-game-app-input app))
    (when (egfx-game-action-pressed-p (egfx-game-app-input app) 'pause)
      (egfx-game--set-paused app nil ts)
      t)))

(defun egfx-game-step-once (app &optional dt)
  "Run one deterministic simulation step (default `fixed-dt') and draw APP."
  (let* ((step-dt (float (or dt (egfx-game-app-fixed-dt app))))
         (scene (egfx-game-current-scene app)))
    (egfx-game-input-step (egfx-game-app-input app))
    (when (egfx-game-action-pressed-p (egfx-game-app-input app) 'pause)
      (egfx-game--set-paused app (not (egfx-game-app-paused app))))
    (unless (egfx-game-app-paused app)
      (cl-incf (egfx-game-app-ticks app))
      (cl-incf (egfx-game-app-elapsed app) step-dt)
      (when-let* ((upd (and scene (plist-get scene :on-update))))
        (funcall upd app step-dt)))
    (when (and (egfx-game-app-canvas app) (egfx-live-p (egfx-game-app-canvas app)))
      (let ((batch (egfx-game-app-batch app)))
        (egfx-game-batch-begin batch)
        (when-let* ((drw (and scene (plist-get scene :on-draw))))
          (funcall drw app batch))
        (egfx-game-flush-frame (egfx-game-app-canvas app)
                               batch
                               (egfx-game-app-camera app))))))

(defun egfx-game--schedule-next-tick (app &optional work-dt)
  "Schedule the next 1-shot frame tick for APP without timer pile-up.
Optional WORK-DT subtracts the tick's execution duration to maintain 60 FPS."
  (let ((buf (egfx-game-app-buffer app)))
    (if (not (and (buffer-live-p buf)
                  (egfx-game-app-canvas app)
                  (egfx-live-p (egfx-game-app-canvas app))))
        (egfx-game--stop-timer app)
      (let ((delay (cond
                    ((not (get-buffer-window buf t)) 0.15)
                    ((egfx-game-app-paused app) 0.10)
                    (t (max 0.004 (- (egfx-game-app-fixed-dt app)
                                     (or work-dt 0.0)))))))
        (setf (egfx-game-app-timer app)
              (run-at-time delay nil #'egfx-game--timer-tick app))))))

(defun egfx-game--timer-tick (app)
  "Fixed-timestep accumulator tick driven by 1-shot timer for APP."
  (setf (egfx-game-app-timer app) nil)
  (let ((buf (egfx-game-app-buffer app))
        (tick-start (float-time)))
    (if (not (and (buffer-live-p buf)
                  (egfx-game-app-canvas app)
                  (egfx-live-p (egfx-game-app-canvas app))))
        (egfx-game--stop-timer app)
      (unwind-protect
          ;; Auto-idle at ~0% CPU when buffer is hidden; when paused, still
          ;; poll input edges so pressing the raw pause key again unpauses.
          (when (get-buffer-window buf t)
            (if (egfx-game-app-paused app)
                (egfx-game--poll-paused-toggle app tick-start)
              (let* ((now tick-start)
                     (raw-dt (min 0.05 (max 0.0 (- now (egfx-game-app-last-time app)))))
                     (fdt (egfx-game-app-fixed-dt app))
                     (steps 0))
                (setf (egfx-game-app-last-time app) now)
                (cl-incf (egfx-game-app-accumulator app) raw-dt)
                (while (and (>= (egfx-game-app-accumulator app) fdt)
                            (< steps 2)
                            (not (egfx-game-app-paused app)))
                  (cl-decf (egfx-game-app-accumulator app) fdt)
                  (setq steps (1+ steps))
                  (let ((scene (egfx-game-current-scene app)))
                    (egfx-game-input-step (egfx-game-app-input app))
                    (when (egfx-game-action-pressed-p (egfx-game-app-input app) 'pause)
                      (egfx-game--set-paused app t now))
                    (unless (egfx-game-app-paused app)
                      (cl-incf (egfx-game-app-ticks app))
                      (cl-incf (egfx-game-app-elapsed app) fdt)
                      (when-let* ((upd (and scene (plist-get scene :on-update))))
                        (funcall upd app fdt)))))
                (when (and (> steps 0) (not (egfx-game-app-paused app)))
                  (let ((scene (egfx-game-current-scene app))
                        (batch (egfx-game-app-batch app)))
                    (egfx-game-batch-begin batch)
                    (when-let* ((drw (and scene (plist-get scene :on-draw))))
                      (funcall drw app batch))
                    (egfx-game-flush-frame (egfx-game-app-canvas app)
                                           batch
                                           (egfx-game-app-camera app)))
                  (cl-incf (egfx-game-app-fps-frames app))
                  (let ((wdt (- now (egfx-game-app-fps-win-start app))))
                    (when (>= wdt 0.5)
                      (let* ((fps (/ (float (egfx-game-app-fps-frames app)) wdt))
                             (disp (round fps)))
                        (setf (egfx-game-app-fps app) fps
                              (egfx-game-app-fps-frames app) 0
                              (egfx-game-app-fps-win-start app) now)
                        (unless (eql disp (egfx-game-app-last-disp-fps app))
                          (setf (egfx-game-app-last-disp-fps app) disp)
                          (with-current-buffer buf (force-mode-line-update))))))))))
        (egfx-game--schedule-next-tick app (- (float-time) tick-start))))))

(defun egfx-game--stop-timer (app)
  "Cancel APP's frame timer cleanly."
  (when (timerp (egfx-game-app-timer app))
    (cancel-timer (egfx-game-app-timer app))
    (setf (egfx-game-app-timer app) nil)))

;; ---------------------------------------------------------------------------
;; Buffer Mode, Header-Line HUD & Boss Key
;; ---------------------------------------------------------------------------

(defun egfx-game--guide-spec (app)
  "Build dynamic `egfx-game-guide-show' spec plist for live APP."
  (let* ((k (lambda (act) (egfx-game-keys-action-label 'game act)))
         (buf (egfx-game-app-buffer app)))
    (list :title (egfx-game-app-title app)
          :goal (egfx-game-t
                 (or (egfx-game-app-goal app)
                     '(:en "Use arrow keys to move and Space to jump in 60 FPS GPU gameplay."
                       :zh "使用方向键移动、空格跳跃，畅玩 60 FPS GPU 游戏。")))
          :controls (list (cons (format "%s / %s" (funcall k 'left) (funcall k 'right))
                                (egfx-game-t "Move left / right" "左右移动"))
                          (cons (format "%s / %s" (funcall k 'jump) (funcall k 'jump-alt))
                                (egfx-game-t "Jump (tap low, hold high)" "跳跃（轻按小跳，长按高跳）"))
                          (cons (funcall k 'fire)
                                (egfx-game-t "Interact / Attack" "互动 / 攻击"))
                          (cons (funcall k 'dash)
                                (egfx-game-t "Dash / Sprint" "冲刺 / 加速"))
                          (cons "ESC"
                                (egfx-game-t "Release game keyboard focus back to Emacs"
                                             "释放游戏键盘焦点，切回 Emacs 控制")))
          :gamepad (egfx-game-t
                    "D-Pad / Left Stick Move · A Jump · B Dash · Start Pause"
                    "十字键/左摇杆 移动 · A 跳跃 · B 冲刺 · Start 暂停")
          :emacs-keys (list (cons "Enter" (egfx-game-t "Focus game" "回到游戏"))
                            (cons "p" (egfx-game-t "Pause" "暂停"))
                            (cons "r" (egfx-game-t "Restart" "重开"))
                            (cons "x" (egfx-game-t "Post-FX" "切滤镜"))
                            (cons "m" (egfx-game-t "Mute" "静音"))
                            (cons "K" (egfx-game-t "Keys" "改键"))
                            (cons "?" (egfx-game-t "Guide" "隐/显说明"))
                            (cons "b" (egfx-game-t "Hub" "大厅"))
                            (cons "q" (egfx-game-t "Quit" "退出")))
          :key-profile 'game
          :owner buf
          :focus-fn (lambda ()
                      (when (buffer-live-p buf)
                        (with-current-buffer buf
                          (egfx-game--focus-canvas t)))))))

(defun egfx-game--focus-canvas (&optional quiet)
  "Grab OS raw keyboard focus for the active `egfx-game' canvas."
  (when (and egfx-game--app
             (egfx-game-app-canvas egfx-game--app)
             (egfx-live-p (egfx-game-app-canvas egfx-game--app)))
    (if (egfx-game-shell-grab-focus (egfx-game-app-canvas egfx-game--app) (current-buffer))
        (progn
          (setf (egfx-game-app-focused egfx-game--app) t)
          (force-mode-line-update)
          t)
      (unless quiet
        (message "%s"
                 (egfx-game-t
                  "Click canvas to enter low-latency focus (ESC returns to Emacs)"
                  "点击游戏画面即可切入低延迟操控，按 ESC 返回 Emacs")))
      nil)))

(defun egfx-game--emacs-key-pulse (key-sym &optional duration)
  "Handle Emacs-side gameplay KEY-SYM by grabbing raw focus and pulsing input."
  (when (and egfx-game--app (egfx-game-app-p egfx-game--app))
    (egfx-game--input-pulse-key (egfx-game-app-input egfx-game--app) key-sym (or duration 0.16))
    (egfx-game--focus-canvas t)))

(defun egfx-game--toggle-guide ()
  "Toggle the centered controls & gameplay popup for current `egfx-game'."
  (let ((app (egfx-game--ensure-app)))
    (egfx-game-guide-show (egfx-game--guide-spec app) t)))

(defun egfx-game--open-keybindings ()
  "Open centered keybinding customizer for `egfx-game'."
  (egfx-game-keys-customize 'game))

(defun egfx-game--restart-current ()
  "Restart current `egfx-game' session if it provides `:on-restart'."
  (let ((app (egfx-game--ensure-app)))
    (when (functionp (egfx-game-app-on-restart app))
      (funcall (egfx-game-app-on-restart app) app)
      (message (egfx-game-t "%s: restarted current stage" "%s：已重新开始当前关卡")
               (egfx-game-app-title app)))))

(defun egfx-game--return-hub ()
  "Return from `egfx-game' to the registered hub or close window."
  (egfx-game-open-hub))

(defun egfx-game--render-header-line ()
  "Render restrained product-grade game HUD in `header-line'."
  (if (not (egfx-game-app-p egfx-game--app))
      " egfx-game"
    (let* ((app egfx-game--app)
           (sep (propertize "  │  " 'face 'shadow))
           (fps-str (if (egfx-game-app-paused app)
                        (egfx-game-t "Paused" "已暂停")
                      (format "%.0f fps" (egfx-game-app-fps app))))
           (fx (pcase (egfx-game-app-postfx app)
                 ('none (egfx-game-t "Off" "关"))
                 ('crt "CRT")
                 ('bloom (egfx-game-t "Bloom" "辉光"))
                 ('vignette (egfx-game-t "Vignette" "暗角"))
                 (_ (egfx-game-t "Off" "关"))))
           (badge (egfx-game-shell-focus-indicator
                   (egfx-game-app-focused app)
                   #'egfx-game--focus-canvas)))
      (concat
       "  "
       (propertize (egfx-game-app-title app) 'face '(:weight bold :foreground "#f8fafc"))
       "  "
       (propertize fps-str 'face (if (egfx-game-app-paused app) 'warning 'shadow))
       sep
       badge
       sep
       (egfx-game-shell-hl-button
        (if (egfx-game-app-paused app)
            (egfx-game-t "Resume" "继续")
          (egfx-game-t "Pause" "暂停"))
        #'egfx-game-toggle-pause
        (egfx-game-t "Pause / Resume (p)" "暂停 / 继续 (p)")
        (if (egfx-game-app-paused app) 'warning 'default))
       "  "
       (egfx-game-shell-hl-button
        (egfx-game-t "Restart" "重开")
        #'egfx-game--restart-current
        (egfx-game-t "Restart current stage (r)" "重新开始当前关卡 (r)")
        'default)
       "  "
       (egfx-game-shell-hl-button
        (format (egfx-game-t "FX:%s" "滤镜:%s") fx)
        #'egfx-game-cycle-postfx
        (egfx-game-t "Cycle GPU Post-FX (x)" "切换画面滤镜 (x)")
        'shadow)
       "  "
       (egfx-game-shell-hl-button
        (if (egfx-game-app-muted app)
            (egfx-game-t "Muted" "静音")
          (egfx-game-t "Audio" "声音"))
        #'egfx-game-toggle-mute
        (egfx-game-t "Toggle mute (m)" "切换静音 (m)")
        (if (egfx-game-app-muted app) 'warning 'default))
       sep
       (egfx-game-shell-hl-button
        (egfx-game-t "Keys" "按键")
        #'egfx-game--open-keybindings
        (egfx-game-t "Keybindings (K)" "按键设置 (K)")
        'default)
       "  "
       (egfx-game-shell-hl-button
        (egfx-game-t "Guide" "说明")
        #'egfx-game--toggle-guide
        (egfx-game-t "Controls guide (?)" "操作说明 (?)")
        'default)
       (if (functionp egfx-game-hub-function)
           (concat "  "
                   (egfx-game-shell-hl-button
                    (egfx-game-t "Hub" "返回")
                    #'egfx-game--return-hub
                    (egfx-game-t "Return to game hub (b)" "返回游戏库 (b)")
                    'shadow))
         "")
       "  "
       (egfx-game-shell-hl-button
        (egfx-game-t "Quit" "退出")
        #'egfx-game-shell-quit
        (egfx-game-t "Quit game (q)" "退出游戏 (q)")
        'shadow)))))

(defun egfx-game--cleanup-buffer ()
  "Tear down session, timer, audio mixer, and GPU canvas when game buffer closes."
  (when-let* ((app egfx-game--app))
    (egfx-game-shell-unregister-session (current-buffer))
    (egfx-game--stop-timer app)
    (while (egfx-game-app-scenes app)
      (egfx-game-pop-scene app))
    (when (egfx-game-app-audio app)
      (ignore-errors (egfx-audio-stop-all))
      (setf (egfx-game-app-audio app) nil))
    (when (and (egfx-game-app-canvas app) (egfx-live-p (egfx-game-app-canvas app)))
      (ignore-errors (egfx-close (egfx-game-app-canvas app)))
      (setf (egfx-game-app-canvas app) nil))
    (setq egfx-game--live-apps (delq app egfx-game--live-apps))
    (setq egfx-game--app nil)))

(defvar-keymap egfx-game-mode-map
  :doc "Keymap for `egfx-game-mode' when Emacs holds focus."
  "RET" (lambda () (interactive) (egfx-game--focus-canvas))
  "<left>" (lambda () (interactive) (egfx-game--emacs-key-pulse 'left 0.18))
  "<right>" (lambda () (interactive) (egfx-game--emacs-key-pulse 'right 0.18))
  "<up>" (lambda () (interactive) (egfx-game--emacs-key-pulse 'up 0.16))
  "<down>" (lambda () (interactive) (egfx-game--emacs-key-pulse 'down 0.16))
  "SPC" (lambda () (interactive) (egfx-game--emacs-key-pulse 'space 0.16))
  "z" (lambda () (interactive) (egfx-game--emacs-key-pulse 'z 0.14))
  "?" (lambda () (interactive) (egfx-game--toggle-guide))
  "h" (lambda () (interactive) (egfx-game--toggle-guide))
  "K" (lambda () (interactive) (egfx-game--open-keybindings))
  "r" (lambda () (interactive) (egfx-game--restart-current))
  "b" (lambda () (interactive) (egfx-game--return-hub))
  "p" #'egfx-game-toggle-pause
  "x" #'egfx-game-cycle-postfx
  "m" #'egfx-game-toggle-mute
  "<escape>" (lambda () (interactive) (egfx-game--toggle-guide))
  "q" #'egfx-game-shell-quit
  "Q" (lambda () (interactive) (egfx-game-shell-quit t)))

(define-derived-mode egfx-game-mode special-mode "EGFX-Game"
  "Major mode hosting an `egfx-game' 60 FPS GPU game."
  :group 'egfx-game
  (setq-local buffer-read-only t
              cursor-type nil
              truncate-lines t
              show-trailing-whitespace nil
              header-line-format '(:eval (egfx-game--render-header-line)))
  (add-hook 'kill-buffer-hook #'egfx-game--cleanup-buffer nil t))

(defun egfx-game--on-global-mute (muted)
  "Apply global Boss Key MUTED state across all live `egfx-game' buffers."
  (dolist (app egfx-game--live-apps)
    (setf (egfx-game-app-muted app) (and muted t))
    (when (egfx-game-app-audio app)
      (ignore-errors (egfx-audio-set-mute (and muted t))))
    (when (buffer-live-p (egfx-game-app-buffer app))
      (with-current-buffer (egfx-game-app-buffer app)
        (force-mode-line-update)))))

(with-eval-after-load 'egfx-audio
  (add-hook 'egfx-audio-mute-hook #'egfx-game--on-global-mute))

(defun egfx-game--on-keys-changed (profile)
  "Apply updated `'game' keybindings live to all active `egfx-game' sessions."
  (when (eq profile 'game)
    (let ((eff (egfx-game--effective-bindings)))
      (dolist (app egfx-game--live-apps)
        (setf (egfx-game-input-bindings (egfx-game-app-input app)) (copy-tree eff))
        (when (buffer-live-p (egfx-game-app-buffer app))
          (with-current-buffer (egfx-game-app-buffer app)
            (force-mode-line-update)))))))

(add-hook 'egfx-game-keys-change-hook #'egfx-game--on-keys-changed)

(cl-defun egfx-game-start
    (&key id title (virtual-w 320) (virtual-h 180) (fps 60)
          (postfx 'none) (bindings nil) initial-scene (start-loop t)
          (goal nil) (on-restart nil))
  "Launch a new `egfx-game' buffer and return its `egfx-game-app' instance.
ID identifies save slots and playtime metrics; TITLE names the buffer;
VIRTUAL-W x VIRTUAL-H sets logical canvas resolution; INITIAL-SCENE is pushed
immediately."
  (require 'egfx-wgpu)
  (require 'egfx-audio nil t)
  (let* ((gid (or id "game"))
         (gtitle (or (egfx-game-t title) (format "%s" gid)))
         (buf (get-buffer-create (generate-new-buffer-name (format "*egfx-game: %s*" gtitle))))
         (win (progn (pop-to-buffer-same-window buf) (selected-window)))
         (use-mock (eq egfx-default-backend 'mock))
         (audio (unless use-mock
                  (when (fboundp 'egfx-audio-start)
                    (ignore-errors (egfx-audio-start 48000)))))
         (inp (egfx-game-input-make bindings))
         (cam (egfx-game-camera-make virtual-w virtual-h))
         (batch (egfx-game-batch-make))
         (app (egfx-game-app--create
               :id gid :title gtitle :buffer buf :audio audio :input inp
               :camera cam :batch batch
               :virtual-w (float virtual-w) :virtual-h (float virtual-h)
               :fixed-dt (/ 1.0 (float (max 15 fps)))
               :last-time (float-time) :fps-win-start (float-time)
               :postfx postfx :goal goal :on-restart on-restart)))
    (with-current-buffer buf
      (egfx-game-mode)
      (setq egfx-game--app app)
      (let ((cv (condition-case err
                    (egfx-wgpu-canvas
                     :in win
                     :preset 'sprite2d
                     :key-mode 'raw
                     :pacing 'on-demand
                     :fps fps
                     :background "#0d1322"
                     :on-key (lambda (ev)
                               (if (egfx-game-shell-handle-gamepad
                                    buf ev #'egfx-game--toggle-guide t)
                                   (egfx-game-input-reset (egfx-game-app-input app))
                                 (egfx-game-input-feed-event (egfx-game-app-input app) ev)
                                 (when (egfx-game-app-paused app)
                                   (egfx-game--poll-paused-toggle app))))
                     :on-event (lambda (ev)
                                 (if (egfx-game-shell-handle-gamepad
                                      buf ev #'egfx-game--toggle-guide t)
                                     (egfx-game-input-reset (egfx-game-app-input app))
                                   (egfx-game-input-feed-event (egfx-game-app-input app) ev)
                                   (let ((ty (plist-get ev :type)))
                                     (when (and (egfx-game-app-paused app)
                                                (memq ty '(gamepad-button-down gamepad-button-up
                                                           gamepad-button key key-down key-up)))
                                       (egfx-game--poll-paused-toggle app))
                                     (pcase ty
                                       ((or 'focus-gained 'focus-in)
                                        (setf (egfx-game-app-focused app) t)
                                        (when (buffer-live-p buf)
                                          (with-current-buffer buf (force-mode-line-update))))
                                       ((or 'focus-lost 'focus-out)
                                        (setf (egfx-game-app-focused app) nil)
                                        (when (buffer-live-p buf)
                                          (with-current-buffer buf (force-mode-line-update)))))))))
                  (error
                   (when (and audio (fboundp 'egfx-audio-stop-all))
                     (ignore-errors (egfx-audio-stop-all)))
                   (kill-buffer buf)
                   (signal (car err) (cdr err))))))
        (setf (egfx-game-app-canvas app) cv)
        (unless (eq postfx 'none)
          (ignore-errors (egfx-wgpu-set-postfx cv postfx 0.65)))
        (push app egfx-game--live-apps)
        (egfx-game-shell-register-session
         :buffer buf
         :game-id gid
         :title gtitle
         :pause-fn (lambda ()
                     (when (buffer-live-p buf)
                       (with-current-buffer buf
                         (when egfx-game--app
                           (egfx-game--set-paused egfx-game--app t)))))
         :resume-fn (lambda ()
                      (when (buffer-live-p buf)
                        (with-current-buffer buf
                          (when egfx-game--app
                            (egfx-game--set-paused egfx-game--app nil)))))
         :mute-fn (lambda (muted)
                    (when (buffer-live-p buf)
                      (with-current-buffer buf
                        (when egfx-game--app
                          (setf (egfx-game-app-muted egfx-game--app) (and muted t))
                          (when (egfx-game-app-audio egfx-game--app)
                            (ignore-errors (egfx-audio-set-mute (and muted t))))
                          (force-mode-line-update)))))
         :focus-fn (lambda ()
                     (when (buffer-live-p buf)
                       (with-current-buffer buf
                         (egfx-game--focus-canvas t)))))
        (when initial-scene
          (egfx-game-push-scene app initial-scene))
        (egfx-game-step-once app 0.0)
        (when (and start-loop (not noninteractive))
          (egfx-game--schedule-next-tick app)
          (if (and (not use-mock) egfx-game-guide-auto-open)
              (egfx-game-guide-show (egfx-game--guide-spec app))
            (unless use-mock
              (egfx-refresh cv)
              (egfx-game--focus-canvas t))))
        (force-mode-line-update)))
    app))

(defun egfx-game-toggle-pause (&optional state)
  "Toggle pause in the current `egfx-game' buffer, or set explicit STATE."
  (interactive)
  (require 'egfx-wgpu)
  (let* ((app (egfx-game--ensure-app))
         (want (if (null state) (not (egfx-game-app-paused app)) (and state t))))
    (egfx-game--set-paused app want)))

(defun egfx-game-toggle-mute ()
  "Toggle audio mute in the current `egfx-game' buffer."
  (interactive)
  (require 'egfx-wgpu)
  (let* ((app (egfx-game--ensure-app))
         (next (not (egfx-game-app-muted app))))
    (setf (egfx-game-app-muted app) next)
    (when (egfx-game-app-audio app)
      (ignore-errors (egfx-audio-set-mute next)))
    (force-mode-line-update)
    next))

(defun egfx-game-cycle-postfx ()
  "Cycle GPU Post-FX (`none' -> `crt' -> `bloom' -> `vignette') in current game."
  (interactive)
  (require 'egfx-wgpu)
  (let* ((app (egfx-game--ensure-app))
         (ring '(none crt bloom vignette))
         (idx (or (cl-position (egfx-game-app-postfx app) ring) 0))
         (next (nth (mod (1+ idx) (length ring)) ring)))
    (egfx-wgpu-set-postfx (egfx-game-app-canvas app) next 0.65)
    (setf (egfx-game-app-postfx app) next)
    (force-mode-line-update)
    next))

(provide 'egfx-game-host)
;;; egfx-game-host.el ends here
