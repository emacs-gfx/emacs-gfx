;;; egfx-bevy-app.el --- Prism Orbit 3D Bevy ECS game host & live ECS editor -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hosts *Prism Orbit*, a zero-copy 60 FPS Bevy 0.15 ECS (`World` + `Schedule`)
;; 3D arcade action game mounted directly on `egfx` via `egfx-wgpu-core`, with
;; interactive 3D orbit camera, WASD/Arrows/Gamepad controls, optional
;; `egfx-audio` synthesized chimes, bilingual `egfx-game-shell` HUD, centered
;; controls guide, and a live clickable `*egfx-bevy-ecs*' ECS level editor.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-game)

(define-error 'egfx-bevy-error "EGFX Bevy error")

(declare-function egfx-bevy--native-available-p "egfx-bevy-native")
(declare-function egfx-bevy--native-register-egfx "egfx-bevy-native" (host-ptr))
(declare-function egfx-audio-available-p "egfx-audio" ())
(declare-function egfx-audio-live-p "egfx-audio" ())
(declare-function egfx-audio-start "egfx-audio" (&optional sample-rate))
(declare-function egfx-audio-play-tone "egfx-audio" (&rest args))

(defvar egfx-bevy--root
  (let* ((f (or (bound-and-true-p byte-compile-current-file)
                load-file-name
                buffer-file-name
                (locate-library "egfx-bevy")))
         (d (and f (file-name-directory f))))
    (if (and d (string= (file-name-nondirectory (directory-file-name d)) "lisp"))
        (file-name-directory (directory-file-name d))
      d)))

(defconst egfx-bevy--buffer-name "*egfx-bevy: Prism Orbit*"
  "Primary buffer name hosting the *Prism Orbit* 3D Bevy ECS game.")

(defconst egfx-bevy--inspector-buffer-name "*egfx-bevy-ecs*"
  "Side-window buffer name for the live Bevy ECS world inspector & editor.")

(defvar egfx-bevy--module-loaded nil)
(defvar egfx-bevy--module-last-error nil)
(defvar egfx-bevy--egfx-registered nil)

(defvar-local egfx-bevy--canvas nil)
(defvar-local egfx-bevy--fps 0.0)
(defvar-local egfx-bevy--entities 14)
(defvar-local egfx-bevy--paused nil)
(defvar-local egfx-bevy--muted nil)
(defvar-local egfx-bevy--focused nil)
(defvar-local egfx-bevy--stage 1)
(defvar-local egfx-bevy--score 0)
(defvar-local egfx-bevy--hearts 3)
(defvar-local egfx-bevy--crystals 7)
(defvar-local egfx-bevy--combo 0)
(defvar-local egfx-bevy--state 'playing)
(defvar-local egfx-bevy--inspector-target-buffer nil)

(defun egfx-bevy--module-path ()
  "Locate compiled `egfx-bevy-native' shared library on disk, or return nil."
  (egfx-native-find-module 'egfx-bevy nil egfx-bevy--root))

(defun egfx-bevy--load-module ()
  "Load `egfx-bevy-native' and register its `egfx-bevy' provider with `egfx'."
  (let ((res (egfx-load-native-module
              'egfx-bevy
              :root-dir egfx-bevy--root
              :check-fn (lambda () (or (featurep 'egfx-bevy-native)
                                       (fboundp 'egfx-bevy--native-available-p)))
              :register-fn #'egfx-bevy--native-register-egfx)))
    (setq egfx-bevy--module-loaded (and (plist-get res :ok) t)
          egfx-bevy--module-last-error (plist-get res :error)
          egfx-bevy--egfx-registered (and (plist-get res :registered) t))
    (and (plist-get res :ok) (or (plist-get res :path) t))))

(defun egfx-bevy--resolve-game-buffer ()
  "Return the active `egfx-bevy-mode' buffer for current or inspector context."
  (cond
   ((and (derived-mode-p 'egfx-bevy-mode)
         egfx-bevy--canvas
         (egfx-live-p egfx-bevy--canvas))
    (current-buffer))
   ((and (buffer-live-p egfx-bevy--inspector-target-buffer)
         (with-current-buffer egfx-bevy--inspector-target-buffer
           (and (derived-mode-p 'egfx-bevy-mode)
                egfx-bevy--canvas
                (egfx-live-p egfx-bevy--canvas))))
    egfx-bevy--inspector-target-buffer)
   (t
    (user-error "%s"
                (egfx-game-t
                 "Current buffer is not a live `egfx-bevy' session"
                 "当前缓冲区不是运行中的 `egfx-bevy' 会话")))))

(defun egfx-bevy--ensure-buffer ()
  "Ensure current buffer is a live `egfx-bevy' 3D session."
  (unless (and (derived-mode-p 'egfx-bevy-mode)
               egfx-bevy--canvas
               (egfx-live-p egfx-bevy--canvas))
    (user-error "%s"
                (egfx-game-t
                 "Current buffer is not a live `egfx-bevy' session"
                 "当前缓冲区不是运行中的 `egfx-bevy' 会话"))))

(defun egfx-bevy--state-symbol (val)
  "Normalize game state string or symbol VAL to `playing', `paused', or `gameover'."
  (cond
   ((memq val '(playing paused gameover)) val)
   ((stringp val)
    (pcase (downcase val)
      ("paused" 'paused)
      ("gameover" 'gameover)
      (_ 'playing)))
   (t 'playing)))

(defun egfx-bevy--mock-inspect ()
  "Produce a realistic multi-role ECS snapshot for headless mock mode."
  (format
   (concat
    "Prism Orbit · Stage %d | State: %s | Score: %d | Hearts: %d/3 | Crystals: %d | Entities: %d\n"
    "--------------------------------------------------------------------------------------------\n"
    "#5   [Player  ] prism_pilot      pos=(+0.00,+0.36,+3.20) size=0.68 rgb=(0.16,0.90,1.00)\n"
    "#6   [Crystal ] crystal_1        pos=(+2.50,+0.72,-0.20) size=0.56 rgb=(1.00,0.82,0.18)\n"
    "#13  [Hazard  ] sentinel_1       pos=(+0.00,+0.38,-1.85) size=0.72 rgb=(0.98,0.18,0.30)\n"
    "#0   [Platform] arena_floor      pos=(+0.00,+0.00,+0.00) size=9.20 rgb=(0.10,0.14,0.26)\n")
   egfx-bevy--stage
   (symbol-name egfx-bevy--state)
   egfx-bevy--score
   egfx-bevy--hearts
   egfx-bevy--crystals
   egfx-bevy--entities))

(defun egfx-bevy--mock-stats ()
  "Produce structured stats string for headless mock mode."
  (format
   "adapter=Mock\nstage=%d\nscore=%d\nhearts=%d\ncrystals=%d\ncombo=%d\nstate=%s\nentities=%d\npaused=%d\nfps=60.0\nframes=1\nwidth=800\nheight=600\n"
   egfx-bevy--stage
   egfx-bevy--score
   egfx-bevy--hearts
   egfx-bevy--crystals
   egfx-bevy--combo
   (symbol-name egfx-bevy--state)
   egfx-bevy--entities
   (if egfx-bevy--paused 1 0)))

(defun egfx-bevy--call (method &rest args)
  "Invoke METHOD with ARGS on the current buffer's `egfx-bevy' canvas."
  (egfx-bevy--ensure-buffer)
  (if (eq (plist-get (egfx-canvas-info egfx-bevy--canvas) :backend) 'mock)
      (pcase method
        ((or 'spawn-box 'spawn-cube) 42)
        ('spawn-crystal 43)
        ('spawn-hazard 44)
        ((or 'inspect 'inspect-world) (egfx-bevy--mock-inspect))
        ('stats (egfx-bevy--mock-stats))
        ('set-paused (and (car args) t))
        ((or 'reset 'reset-world 'reset-camera) t)
        (_ t))
    (apply #'egfx-native-call egfx-bevy--canvas method args)))

;; ---------------------------------------------------------------------------
;; Optional `egfx-audio' Synthesized Chimes & Global Boss Key Mute
;; ---------------------------------------------------------------------------

(defun egfx-bevy--play-chime (wave freq duration &optional volume)
  "Play optional synthesized chime (WAVE, FREQ Hz, DURATION s, VOLUME).
Respects local mute, global Boss Key mute, and headless test silence."
  (when (and (not egfx-bevy--muted)
             (not (bound-and-true-p egfx-audio--global-muted))
             (or (not noninteractive)
                 (eq (bound-and-true-p egfx-audio--backend) 'mock))
             (or (featurep 'egfx-audio)
                 (ignore-errors (require 'egfx-audio nil t)))
             (fboundp 'egfx-audio-available-p)
             (egfx-audio-available-p))
    (unless (and (fboundp 'egfx-audio-live-p) (egfx-audio-live-p))
      (ignore-errors (egfx-audio-start)))
    (when (and (fboundp 'egfx-audio-live-p)
               (egfx-audio-live-p)
               (fboundp 'egfx-audio-play-tone))
      (ignore-errors
        (egfx-audio-play-tone :wave wave
                              :freq (float freq)
                              :duration (float duration)
                              :volume (float (or volume 0.36)))))))

(defun egfx-bevy--play-stage-clear-chime (buf)
  "Play a bright 3-note ascending arpeggio chime for stage clear on BUF."
  (egfx-bevy--play-chime 'triangle 659.25 0.11 0.38)
  (unless noninteractive
    (run-at-time 0.09 nil
                 (lambda (b)
                   (when (buffer-live-p b)
                     (with-current-buffer b
                       (egfx-bevy--play-chime 'triangle 880.0 0.12 0.38))))
                 buf)
    (run-at-time 0.18 nil
                 (lambda (b)
                   (when (buffer-live-p b)
                     (with-current-buffer b
                       (egfx-bevy--play-chime 'sine 1318.5 0.18 0.42))))
                 buf)))

(defun egfx-bevy--on-global-mute (muted)
  "Apply global Boss Key MUTED state across all live `egfx-bevy' buffers."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-bevy-mode)
          (setq egfx-bevy--muted (and muted t))
          (force-mode-line-update))))))

(with-eval-after-load 'egfx-audio
  (add-hook 'egfx-audio-mute-hook #'egfx-bevy--on-global-mute))

;; ---------------------------------------------------------------------------
;; Focus Handoff, Controls Guide & Bilingual Header-Line HUD
;; ---------------------------------------------------------------------------

(defun egfx-bevy--focus-canvas (&optional quiet)
  "Hand OS raw keyboard focus to the live `egfx-bevy' 3D canvas."
  (when (and egfx-bevy--canvas (egfx-live-p egfx-bevy--canvas))
    (if (egfx-game-shell-grab-focus egfx-bevy--canvas (current-buffer))
        (progn
          (setq egfx-bevy--focused t)
          (force-mode-line-update)
          t)
      (unless quiet
        (message "%s"
                 (egfx-game-t
                  "Click the 3D arena to play with WASD/Arrows; press ESC to return to Emacs"
                  "点击 3D 竞技场即可用 WASD/方向键操控，按 ESC 返回 Emacs")))
      nil)))

(defun egfx-bevy--guide-spec ()
  "Build dynamic `egfx-game-guide-show' spec for *Prism Orbit*."
  (let ((buf (current-buffer)))
    (list
     :title (egfx-game-t "Prism Orbit · Bevy 0.15 ECS 3D"
                         "棱镜轨道 · Bevy 0.15 ECS 3D")
     :goal (egfx-game-t
            "Glide across the floating 3D platform, collect every golden & emerald prism crystal to build combos and advance stages, and leap over patrolling crimson sentinels. Edit the live 3D ECS world directly from Emacs!"
            "在悬浮 3D 平台上疾驰，收集全部金色与翡翠棱镜水晶触发连击并晋级下一关，跳跃躲避巡逻的猩红哨兵；还可直接在 Emacs 中实时往 Bevy 世界注入实体。")
     :controls (list (cons "WASD / ↑↓←→"
                           (egfx-game-t "Move (screen-relative to orbit camera)"
                                        "移动（自动对齐当前旋转视角方向）"))
                     (cons "Space"
                           (egfx-game-t "Jump over sentinels (or restart on Game Over)"
                                        "跳跃躲避哨兵（游戏结束时按空格重开）"))
                     (cons (egfx-game-t "Mouse Drag" "鼠标拖拽")
                           (egfx-game-t "Orbit 3D camera around arena"
                                        "自由旋转 3D 轨道视角"))
                     (cons (egfx-game-t "Wheel / Pinch" "滚轮 / 双指")
                           (egfx-game-t "Zoom 3D camera"
                                        "缩放 3D 镜头距离"))
                     (cons "P / R"
                           (egfx-game-t "Pause · Restart Stage 1"
                                        "暂停 · 重置回第 1 关"))
                     (cons "ESC"
                           (egfx-game-t "Return keyboard focus to Emacs"
                                        "释放键盘焦点返回 Emacs")))
     :gamepad (egfx-game-t
               "L-Stick/D-Pad Move · R-Stick Orbit · L/R Zoom · South Jump · North Reset Cam · Home/-++ Menu"
               "左摇杆/方向 移动 · 右摇杆 旋转镜头 · L/R 缩放 · 下键 跳跃 · 上键 重置镜头 · Home/-++ 菜单")
     :emacs-keys (list (cons "Enter" (egfx-game-t "Play / Focus" "切入操控"))
                       (cons "c" (egfx-game-t "+Crystal" "+水晶"))
                       (cons "h" (egfx-game-t "+Hazard" "+哨兵"))
                       (cons "s" (egfx-game-t "+Cube" "+方块"))
                       (cons "i" (egfx-game-t "ECS Inspector" "ECS 检视器"))
                       (cons "p" (egfx-game-t "Pause" "暂停"))
                       (cons "r" (egfx-game-t "Reset" "重置"))
                       (cons "?" (egfx-game-t "Guide" "说明"))
                       (cons "b" (egfx-game-t "Hub" "游戏库"))
                       (cons "q" (egfx-game-t "Quit" "退出")))
     :owner buf
     :focus-fn (lambda ()
                 (when (buffer-live-p buf)
                   (with-current-buffer buf (egfx-bevy--focus-canvas t)))))))

(defun egfx-bevy--hearts-string (hearts)
  "Render shield HEARTS (0..3) as styled `♥ ♥ ♥' indicator."
  (let ((n (max 0 (min 3 (or hearts 0))))
        (parts nil))
    (dotimes (i 3)
      (push (if (< i n)
                (propertize "♥" 'face '(:weight bold :foreground "#fb7185"))
              (propertize "♡" 'face '(:foreground "#475569")))
            parts))
    (mapconcat #'identity (nreverse parts) " ")))

(defun egfx-bevy--render-header-line ()
  "Render bilingual *Prism Orbit* 3D ECS HUD in `header-line'."
  (let* ((sep (propertize " │ " 'face 'shadow))
         (gameover-p (eq egfx-bevy--state 'gameover))
         (fps-str (cond
                   (gameover-p (propertize (egfx-game-t "GAME OVER" "游戏结束")
                                           'face '(:weight bold :foreground "#f87171")))
                   (egfx-bevy--paused (propertize (egfx-game-t "Paused" "已暂停")
                                                  'face 'warning))
                   (t (propertize (format "%.0f fps" egfx-bevy--fps) 'face 'shadow))))
         (badge (egfx-game-shell-focus-indicator
                 egfx-bevy--focused
                 (lambda () (egfx-bevy--focus-canvas)))))
    (concat
     " "
     (propertize "Prism Orbit" 'face '(:weight bold :foreground "#a78bfa"))
     "  "
     (propertize (format (egfx-game-t "Stage %d" "第 %d 关") egfx-bevy--stage)
                 'face '(:weight bold :foreground "#38bdf8"))
     " · "
     (propertize (format (egfx-game-t "Score %d" "得分 %d") egfx-bevy--score)
                 'face '(:weight bold :foreground "#fbbf24"))
     " · "
     (propertize (format (egfx-game-t "Crystals %d" "水晶 %d") egfx-bevy--crystals)
                 'face '(:foreground "#34d399"))
     " · "
     (egfx-bevy--hearts-string egfx-bevy--hearts)
     " · "
     (propertize (format (egfx-game-t "%d ent" "%d 实体") egfx-bevy--entities)
                 'face 'shadow)
     " · "
     fps-str
     sep
     badge
     sep
     (egfx-game-shell-hl-button
      (if egfx-bevy--paused
          (egfx-game-t "Resume" "继续")
        (egfx-game-t "Pause" "暂停"))
      #'egfx-bevy-pause
      (egfx-game-t "Toggle simulation pause (p)" "切换模拟暂停 (p)")
      (if egfx-bevy--paused 'warning 'default))
     " "
     (egfx-game-shell-hl-button
      (egfx-game-t "Reset" "重置")
      #'egfx-bevy-reset
      (egfx-game-t "Reset Prism Orbit to Stage 1 (r)" "重置棱镜轨道至第 1 关 (r)")
      'default)
     " "
     (egfx-game-shell-hl-button
      (egfx-game-t "Inspect ECS" "检视 ECS")
      #'egfx-bevy-inspect
      (egfx-game-t "Open live Bevy ECS world inspector & editor (i)"
                   "打开实时 Bevy ECS 实体检视与编辑器 (i)")
      'default)
     " "
     (egfx-game-shell-hl-button
      (egfx-game-t "+Crystal" "+水晶")
      #'egfx-bevy-spawn-crystal
      (egfx-game-t "Spawn a live collectible golden crystal into the 3D stage (c)"
                   "在当前 3D 关卡中实时生成可收集金色水晶 (c)")
      'success)
     " "
     (egfx-game-shell-hl-button
      "?"
      #'egfx-bevy-guide
      (egfx-game-t "Controls & goal guide (?)" "操作说明与目标 (?)")
      'default)
     (if (functionp egfx-game-hub-function)
         (concat " "
                 (egfx-game-shell-hl-button
                  (egfx-game-t "Hub" "返回")
                  #'egfx-game-open-hub
                  (egfx-game-t "Return to Arcade hub (b)" "返回游戏库 (b)")
                  'shadow))
       "")
     " "
     (egfx-game-shell-hl-button
      (egfx-game-t "Quit" "退出")
      #'egfx-game-shell-quit
      (egfx-game-t "Quit game (q)" "退出游戏 (q)")
      'shadow))))

;; ---------------------------------------------------------------------------
;; Live Native Event Dispatch
;; ---------------------------------------------------------------------------

(defun egfx-bevy--refresh-open-inspector (game-buf)
  "Refresh `*egfx-bevy-ecs*' if it is open and targeting GAME-BUF."
  (when-let* ((ibuf (get-buffer egfx-bevy--inspector-buffer-name)))
    (when (and (buffer-live-p ibuf)
               (eq (buffer-local-value 'egfx-bevy--inspector-target-buffer ibuf) game-buf))
      (egfx-bevy--render-inspector-buffer game-buf ibuf))))

(defun egfx-bevy--handle-event (buf ev)
  "Process native provider event EV emitted for `egfx-bevy' game buffer BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (unless (egfx-game-shell-handle-gamepad buf ev #'egfx-bevy-guide t)
        (pcase (plist-get ev :type)
          ('stats
         (let ((was-paused egfx-bevy--paused))
           (setq egfx-bevy--fps (float (or (plist-get ev :fps) egfx-bevy--fps))
                 egfx-bevy--entities (or (plist-get ev :entities) egfx-bevy--entities)
                 egfx-bevy--paused (and (plist-get ev :paused) t)
                 egfx-bevy--stage (or (plist-get ev :stage) egfx-bevy--stage)
                 egfx-bevy--score (or (plist-get ev :score) egfx-bevy--score)
                 egfx-bevy--hearts (or (plist-get ev :hearts) egfx-bevy--hearts)
                 egfx-bevy--crystals (or (plist-get ev :crystals) egfx-bevy--crystals)
                 egfx-bevy--combo (or (plist-get ev :combo) egfx-bevy--combo)
                 egfx-bevy--state (if (plist-member ev :state)
                                      (egfx-bevy--state-symbol (plist-get ev :state))
                                    (if egfx-bevy--paused 'paused egfx-bevy--state)))
           (unless (eq was-paused egfx-bevy--paused)
             (egfx-game-shell-set-paused buf egfx-bevy--paused)))
         (force-mode-line-update))
        ('crystal-collected
         (let ((combo (max 1 (or (plist-get ev :combo) 1))))
           (setq egfx-bevy--score (or (plist-get ev :score) egfx-bevy--score)
                 egfx-bevy--combo combo
                 egfx-bevy--crystals (or (plist-get ev :crystals) egfx-bevy--crystals)
                 egfx-bevy--stage (or (plist-get ev :stage) egfx-bevy--stage))
           (egfx-bevy--play-chime 'sine (* 587.33 (+ 1.0 (* 0.11 (min 7 (1- combo))))) 0.11 0.36)
           (force-mode-line-update)))
        ('stage-clear
         (setq egfx-bevy--stage (or (plist-get ev :stage) (1+ egfx-bevy--stage))
               egfx-bevy--score (or (plist-get ev :score) egfx-bevy--score)
               egfx-bevy--hearts (or (plist-get ev :hearts) egfx-bevy--hearts)
               egfx-bevy--crystals (or (plist-get ev :crystals) egfx-bevy--crystals)
               egfx-bevy--state 'playing)
         (egfx-bevy--play-stage-clear-chime buf)
         (force-mode-line-update))
        ('player-hurt
         (let ((over (and (plist-get ev :gameover) t)))
           (setq egfx-bevy--hearts (or (plist-get ev :hearts) egfx-bevy--hearts)
                 egfx-bevy--score (or (plist-get ev :score) egfx-bevy--score)
                 egfx-bevy--combo 0
                 egfx-bevy--state (if over 'gameover egfx-bevy--state))
           (egfx-bevy--play-chime 'saw (if over 110.0 175.0) (if over 0.28 0.15) 0.42)
           (force-mode-line-update)))
        ((or 'focus-in 'focus-gained)
         (setq egfx-bevy--focused t)
         (force-mode-line-update))
        ((or 'focus-out 'focus-lost)
         (setq egfx-bevy--focused nil)
         (force-mode-line-update)))))))

(defun egfx-bevy--cleanup-buffer ()
  "Close live Bevy 3D GPU canvas when buffer is killed."
  (when (and egfx-bevy--canvas (egfx-live-p egfx-bevy--canvas))
    (ignore-errors (egfx-close egfx-bevy--canvas)))
  (setq egfx-bevy--canvas nil))

;; ---------------------------------------------------------------------------
;; Major Mode & Keymap
;; ---------------------------------------------------------------------------

(defvar-keymap egfx-bevy-mode-map
  :doc "Keymap for `egfx-bevy-mode'."
  "RET" (lambda () (interactive) (egfx-bevy--focus-canvas))
  "p" #'egfx-bevy-pause
  "SPC" #'egfx-bevy-pause
  "c" #'egfx-bevy-spawn-crystal
  "h" #'egfx-bevy-spawn-hazard
  "s" #'egfx-bevy-spawn-cube
  "i" #'egfx-bevy-inspect
  "r" #'egfx-bevy-reset
  "?" #'egfx-bevy-guide
  "m" (lambda ()
        (interactive)
        (when (derived-mode-p 'egfx-bevy-mode)
          (setq egfx-bevy--muted (not egfx-bevy--muted))
          (force-mode-line-update)))
  "b" (lambda () (interactive) (egfx-game-open-hub))
  "<escape>" #'egfx-bevy-guide
  "q" #'egfx-game-shell-quit
  "Q" (lambda () (interactive) (egfx-game-shell-quit t)))

(define-derived-mode egfx-bevy-mode special-mode "PrismOrbit"
  "Major mode hosting a live zero-copy Bevy 0.15 ECS 3D game over `egfx'."
  :group 'games
  (setq-local buffer-read-only t
              cursor-type nil
              truncate-lines t
              show-trailing-whitespace nil
              header-line-format '(:eval (egfx-bevy--render-header-line)))
  (add-hook 'kill-buffer-hook #'egfx-bevy--cleanup-buffer nil t))

;; ---------------------------------------------------------------------------
;; Live ECS Inspector Buffer (`*egfx-bevy-ecs*')
;; ---------------------------------------------------------------------------

(defun egfx-bevy--inspector-btn (label help fn &optional face)
  "Build clickable inline toolbar button LABEL running FN with tooltip HELP."
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1] (lambda (_ev) (interactive "e") (funcall fn)))
    (define-key map (kbd "RET") (lambda () (interactive) (funcall fn)))
    (propertize label
                'face (or face '(:weight bold :foreground "#f8fafc" :background "#243146"))
                'mouse-face 'highlight
                'pointer 'hand
                'help-echo help
                'keymap map
                'local-map map)))

(defun egfx-bevy--propertize-ecs-dump (dump)
  "Apply role syntax highlighting to Bevy ECS inspector text DUMP."
  (let ((text (copy-sequence (or dump "")))
        (role-faces '(("\\[Player  \\]" . (:weight bold :foreground "#38bdf8"))
                      ("\\[Crystal \\]" . (:weight bold :foreground "#fbbf24"))
                      ("\\[Hazard  \\]" . (:weight bold :foreground "#fb7185"))
                      ("\\[Cube    \\]" . (:weight bold :foreground "#a78bfa"))
                      ("\\[Platform\\]" . (:foreground "#94a3b8"))
                      ("\\[Particle\\]" . (:foreground "#fcd34d")))))
    (dolist (pair role-faces)
      (let ((re (car pair))
            (face (cdr pair))
            (pos 0))
        (while (string-match re text pos)
          (put-text-property (match-beginning 0) (match-end 0) 'face face text)
          (setq pos (match-end 0)))))
    text))

(defun egfx-bevy--render-inspector-buffer (game-buf ibuf)
  "Populate live ECS inspector IBUF from active game buffer GAME-BUF."
  (let ((dump (with-current-buffer game-buf
                (egfx-bevy--call 'inspect))))
    (with-current-buffer ibuf
      (let ((inhibit-read-only t)
            (pt (point)))
        (erase-buffer)
        (insert (propertize
                 (egfx-game-t "Prism Orbit · Live Bevy 0.15 ECS World Editor\n"
                              "棱镜轨道 · Bevy 0.15 ECS 实时世界检视与编辑器\n")
                 'face '(:weight bold :height 1.08 :foreground "#a78bfa")))
        (insert "\n")
        (insert
         (egfx-bevy--inspector-btn
          (egfx-game-t " +Crystal " " +生成水晶 ")
          (egfx-game-t "Spawn a golden crystal into the live 3D stage (c)"
                       "在实时 3D 关卡中生成金色水晶 (c)")
          (lambda ()
            (when (buffer-live-p game-buf)
              (with-current-buffer game-buf (egfx-bevy-spawn-crystal))))
          '(:weight bold :foreground "#0f172a" :background "#fbbf24"))
         "  "
         (egfx-bevy--inspector-btn
          (egfx-game-t " +Hazard " " +生成哨兵 ")
          (egfx-game-t "Spawn a patrolling crimson sentinel into the live 3D stage (h)"
                       "在实时 3D 关卡中生成巡逻猩红哨兵 (h)")
          (lambda ()
            (when (buffer-live-p game-buf)
              (with-current-buffer game-buf (egfx-bevy-spawn-hazard))))
          '(:weight bold :foreground "#f8fafc" :background "#e11d48"))
         "  "
         (egfx-bevy--inspector-btn
          (egfx-game-t " +Cube " " +生成方块 ")
          (egfx-game-t "Spawn a dynamic bouncing 3D cube into the Bevy World (s)"
                       "在 Bevy 世界中生成动态弹跳 3D 方块 (s)")
          (lambda ()
            (when (buffer-live-p game-buf)
              (with-current-buffer game-buf (egfx-bevy-spawn-cube))))
          '(:weight bold :foreground "#0f172a" :background "#38bdf8"))
         "  "
         (egfx-bevy--inspector-btn
          (egfx-game-t " Refresh " " 刷新 ")
          (egfx-game-t "Re-query live Bevy ECS entities (g)" "重新读取实时 Bevy ECS 实体 (g)")
          (lambda ()
            (when (buffer-live-p game-buf)
              (egfx-bevy--render-inspector-buffer game-buf ibuf)))
          '(:weight bold :foreground "#e2e8f0" :background "#334155"))
         "  "
         (egfx-bevy--inspector-btn
          (egfx-game-t " Reset " " 重置 ")
          (egfx-game-t "Reset game world to Stage 1 (r)" "重置游戏世界回第 1 关 (r)")
          (lambda ()
            (when (buffer-live-p game-buf)
              (with-current-buffer game-buf (egfx-bevy-reset))))
          '(:foreground "#cbd5e1" :background "#1e293b")))
        (insert "\n\n")
        (insert (egfx-bevy--propertize-ecs-dump dump))
        (goto-char (min pt (point-max))))
      (special-mode)
      (setq-local egfx-bevy--inspector-target-buffer game-buf
                  truncate-lines t)
      (let ((map (make-sparse-keymap)))
        (set-keymap-parent map special-mode-map)
        (define-key map (kbd "c")
                    (lambda () (interactive)
                      (when (buffer-live-p game-buf)
                        (with-current-buffer game-buf (egfx-bevy-spawn-crystal)))))
        (define-key map (kbd "h")
                    (lambda () (interactive)
                      (when (buffer-live-p game-buf)
                        (with-current-buffer game-buf (egfx-bevy-spawn-hazard)))))
        (define-key map (kbd "s")
                    (lambda () (interactive)
                      (when (buffer-live-p game-buf)
                        (with-current-buffer game-buf (egfx-bevy-spawn-cube)))))
        (define-key map (kbd "g")
                    (lambda () (interactive)
                      (when (buffer-live-p game-buf)
                        (egfx-bevy--render-inspector-buffer game-buf ibuf))))
        (define-key map (kbd "r")
                    (lambda () (interactive)
                      (when (buffer-live-p game-buf)
                        (with-current-buffer game-buf (egfx-bevy-reset)))))
        (use-local-map map)))))

;; ---------------------------------------------------------------------------
;; Public Interactive Commands
;; ---------------------------------------------------------------------------

(defun egfx-bevy-play (&optional start-loop)
  "Launch *Prism Orbit*, a playable 3D Bevy 0.15 ECS game in Emacs.
When START-LOOP is non-nil (default interactively), grabs raw OS keyboard
focus on GUI frames immediately for low-latency WASD/Arrow/Gamepad play."
  (interactive (list t))
  (let* ((use-mock (eq egfx-default-backend 'mock))
         (backend (if use-mock 'mock 'native-gpu))
         (focus-on-start (or start-loop (called-interactively-p 'any))))
    (unless use-mock
      (unless (egfx-bevy--load-module)
        (signal 'egfx-bevy-error
                (list (or egfx-bevy--module-last-error "egfx-bevy native module unavailable"))))
      (unless egfx-bevy--egfx-registered
        (signal 'egfx-bevy-error '("Failed to register `egfx-bevy' provider with `egfx'"))))
    (let* ((buf (get-buffer-create egfx-bevy--buffer-name))
           (win (progn (pop-to-buffer-same-window buf) (selected-window))))
      (with-current-buffer buf
        (when (and egfx-bevy--canvas (egfx-live-p egfx-bevy--canvas))
          (egfx-close egfx-bevy--canvas))
        (egfx-bevy-mode)
        (setq egfx-bevy--paused nil
              egfx-bevy--muted nil
              egfx-bevy--focused nil
              egfx-bevy--stage 1
              egfx-bevy--score 0
              egfx-bevy--hearts 3
              egfx-bevy--crystals 7
              egfx-bevy--combo 0
              egfx-bevy--state 'playing
              egfx-bevy--entities 14
              egfx-bevy--canvas
              (egfx-canvas
               :in win
               :backend backend
               :fallback (if use-mock '(mock) '(ascii))
               :background "#090e1b"
               :pacing 'vsync
               :fps 60
               :key-mode 'raw
               :on-click #'ignore
               :on-drag #'ignore
               :on-wheel #'ignore
               :native-renderer 'egfx-bevy
               :multi-window 'active-only
               :on-native-event (lambda (ev) (egfx-bevy--handle-event buf ev))))
        (egfx-game-shell-register-session
         :buffer buf
         :game-id "bevy/prism-orbit"
         :title "Prism Orbit"
         :pause-fn (lambda ()
                     (when (and (buffer-live-p buf)
                                (with-current-buffer buf
                                  (and egfx-bevy--canvas (egfx-live-p egfx-bevy--canvas))))
                       (with-current-buffer buf (egfx-bevy-pause t))))
         :resume-fn (lambda ()
                      (when (and (buffer-live-p buf)
                                 (with-current-buffer buf
                                   (and egfx-bevy--canvas (egfx-live-p egfx-bevy--canvas))))
                        (with-current-buffer buf (egfx-bevy-pause nil))))
         :mute-fn (lambda (muted)
                    (when (buffer-live-p buf)
                      (with-current-buffer buf
                        (setq egfx-bevy--muted (and muted t))
                        (force-mode-line-update))))
         :focus-fn (lambda ()
                     (when (buffer-live-p buf)
                       (with-current-buffer buf (egfx-bevy--focus-canvas t)))))
        (force-mode-line-update)
        (unless (or noninteractive use-mock (not focus-on-start))
          (if egfx-game-guide-auto-open
              (egfx-game-guide-show (egfx-bevy--guide-spec))
            (egfx-refresh egfx-bevy--canvas)
            (egfx-bevy--focus-canvas t))))
      buf)))

(defun egfx-bevy-demo ()
  "Launch *Prism Orbit* (Bevy 0.15 ECS 3D game & live ECS editor) in Emacs."
  (interactive)
  (egfx-bevy-play t))

(defun egfx-bevy-pause (&optional state)
  "Toggle Bevy ECS simulation pause, or set explicit STATE."
  (interactive)
  (with-current-buffer (egfx-bevy--resolve-game-buffer)
    (let* ((want (if (null state) (not egfx-bevy--paused) (and state t)))
           (actual (and (egfx-bevy--call 'set-paused want) t)))
      (setq egfx-bevy--paused actual)
      (unless (eq egfx-bevy--state 'gameover)
        (setq egfx-bevy--state (if actual 'paused 'playing)))
      (egfx-game-shell-set-paused (current-buffer) actual)
      (force-mode-line-update)
      actual)))

(defun egfx-bevy-spawn-cube (&optional x y z)
  "Spawn a dynamic bouncing 3D cube entity at (X, Y, Z) in the live Bevy World."
  (interactive)
  (with-current-buffer (egfx-bevy--resolve-game-buffer)
    (let* ((rx (float (or x (- (/ (float (random 600)) 100.0) 3.0))))
           (ry (float (or y 3.0)))
           (rz (float (or z (- (/ (float (random 600)) 100.0) 3.0))))
           (palette '((0.25 0.85 0.98) (0.98 0.52 0.25) (0.35 0.92 0.62)
                      (0.98 0.82 0.28) (0.82 0.45 0.98)))
           (col (nth (random (length palette)) palette))
           (id (egfx-bevy--call 'spawn-box rx ry rz 0.28
                                (nth 0 col) (nth 1 col) (nth 2 col))))
      (setq egfx-bevy--entities (1+ egfx-bevy--entities))
      (force-mode-line-update)
      (egfx-bevy--refresh-open-inspector (current-buffer))
      id)))

(defun egfx-bevy-spawn-crystal (&optional x y z)
  "Spawn a collectible golden 3D prism crystal at (X, Y, Z) in the live stage."
  (interactive)
  (with-current-buffer (egfx-bevy--resolve-game-buffer)
    (let* ((rx (float (or x (- (/ (float (random 680)) 100.0) 3.4))))
           (ry (float (or y 0.74)))
           (rz (float (or z (- (/ (float (random 680)) 100.0) 3.4))))
           (id (egfx-bevy--call 'spawn-crystal rx ry rz)))
      (setq egfx-bevy--entities (1+ egfx-bevy--entities)
            egfx-bevy--crystals (1+ egfx-bevy--crystals))
      (force-mode-line-update)
      (egfx-bevy--refresh-open-inspector (current-buffer))
      id)))

(defun egfx-bevy-spawn-hazard (&optional x z)
  "Spawn a patrolling crimson 3D sentinel hazard at (X, Z) in the live stage."
  (interactive)
  (with-current-buffer (egfx-bevy--resolve-game-buffer)
    (let* ((rx (float (or x (- (/ (float (random 500)) 100.0) 2.5))))
           (rz (float (or z (- (/ (float (random 420)) 100.0) 2.6))))
           (id (egfx-bevy--call 'spawn-hazard rx rz 1.5)))
      (setq egfx-bevy--entities (1+ egfx-bevy--entities))
      (force-mode-line-update)
      (egfx-bevy--refresh-open-inspector (current-buffer))
      id)))

(defun egfx-bevy-inspect ()
  "Open `*egfx-bevy-ecs*' live Bevy ECS entity inspector and 3D level editor."
  (interactive)
  (let* ((game-buf (egfx-bevy--resolve-game-buffer))
         (ibuf (get-buffer-create egfx-bevy--inspector-buffer-name)))
    (egfx-bevy--render-inspector-buffer game-buf ibuf)
    (display-buffer ibuf)
    ibuf))

(defun egfx-bevy-reset ()
  "Reset *Prism Orbit* and its Bevy 3D World cleanly back to Stage 1."
  (interactive)
  (with-current-buffer (egfx-bevy--resolve-game-buffer)
    (egfx-bevy--call 'reset)
    (setq egfx-bevy--stage 1
          egfx-bevy--score 0
          egfx-bevy--hearts 3
          egfx-bevy--crystals 7
          egfx-bevy--combo 0
          egfx-bevy--paused nil
          egfx-bevy--state 'playing
          egfx-bevy--entities 14)
    (egfx-game-shell-set-paused (current-buffer) nil)
    (force-mode-line-update)
    (egfx-bevy--refresh-open-inspector (current-buffer))
    t))

(defun egfx-bevy-guide ()
  "Toggle the centered bilingual *Prism Orbit* controls & goal guide modal."
  (interactive)
  (with-current-buffer (egfx-bevy--resolve-game-buffer)
    (egfx-game-guide-show (egfx-bevy--guide-spec) t)))

(provide 'egfx-bevy-app)
;;; egfx-bevy-app.el ends here
