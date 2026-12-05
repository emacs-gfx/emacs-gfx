;;; egfx-arcade-ui.el --- Boutique GPU cover-wall launcher, live controls bar & Boss Key -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Curated GPU-rendered cover-wall game hub for Emacs built atop `egfx''s
;; native retained 2D GPU canvas.  Displays real 16:9 HD gameplay cover art,
;; a persistent bottom controls & gameplay preview bar synced live with
;; `egfx-keys', instant search, favorites, interactive keybinding customizer
;; (`K'), full controls drawer (`?'), keyboard/mouse/gamepad navigation,
;; 1-click install & launch, and a global Boss Key (`B').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-game)
(require 'egfx-arcade-store)
(require 'egfx-arcade-webgame)
(require 'egfx-arcade-manifest)

(defvar-local egfx-arcade--canvas nil)
(defvar-local egfx-arcade--filter 'all)
(defvar-local egfx-arcade--query "")
(defvar-local egfx-arcade--items nil)
(defvar-local egfx-arcade--selected 0)
(defvar-local egfx-arcade--scroll-y 0.0)
(defvar-local egfx-arcade--cols 5)
(defvar-local egfx-arcade--card-rects nil)
(defvar-local egfx-arcade--play-btn-rect nil)
(defvar-local egfx-arcade--aux-btn-rect nil)
(defvar-local egfx-arcade--hover-idx -1)
(defvar-local egfx-arcade--return-buf nil)

(defconst egfx-arcade--filters
  '((all       . "全部精品")
    (offline   . "本地离线")
    (webgame   . "WebGL 精品")
    (favorites . "我的收藏"))
  "Ordered category filter pills shown in the Arcade `header-line'.")

(defun egfx-arcade--ensure-buffer ()
  "Signal `user-error' unless current buffer is a live `egfx-arcade' hub."
  (unless (derived-mode-p 'egfx-arcade-mode)
    (user-error "Not in an `egfx-arcade' buffer")))

(defun egfx-arcade--filtered-items ()
  "Compute currently filtered and sorted game manifests for this hub buffer."
  (let* ((all (egfx-arcade-catalog))
         (q (downcase (string-trim (or egfx-arcade--query ""))))
         (flt egfx-arcade--filter))
    (cl-remove-if-not
     (lambda (g)
       (let* ((eng (plist-get g :engine))
              (st (egfx-arcade-game-stats (plist-get g :id)))
              (ok-flt
               (pcase flt
                 ('all t)
                 ('offline (or (plist-get g :offline) (memq eng '(game retro doom))))
                 ('installed (plist-get g :installed))
                 ('favorites (plist-get st :favorite))
                 ('3d (memq eng '(doom bevy wgpu)))
                 (_ (eq eng flt))))
              (ok-q
               (or (string-empty-p q)
                   (string-match-p (regexp-quote q)
                                   (downcase (concat (plist-get g :title) " "
                                                     (or (plist-get g :genre) "") " "
                                                     (or (plist-get g :badge) "") " "
                                                     (or (plist-get g :goal) "") " "
                                                     (or (plist-get g :summary) "")))))))
         (and ok-flt ok-q)))
     all)))

;; ---------------------------------------------------------------------------
;; GPU Cover-Wall & Bottom Controls Preview Bar Rendering
;; ---------------------------------------------------------------------------

(defun egfx-arcade--truncate (text max-width)
  "Truncate TEXT cleanly to display column width MAX-WIDTH with ellipsis."
  (if (not (stringp text))
      ""
    (if (<= (string-width text) max-width)
        text
      (let ((acc "")
            (w 0)
            (limit (max 2 (- max-width 1))))
        (cl-loop for ch across text
                 for cw = (char-width ch)
                 while (<= (+ w cw) limit)
                 do (setq acc (concat acc (char-to-string ch))
                          w (+ w cw)))
        (concat acc "…")))))

(defun egfx-arcade--controls-hint (game)
  "Return live single-line controls summary for GAME manifest."
  (or (when-let* ((prof (plist-get game :key-profile)))
        (egfx-arcade--controls-for-profile prof (plist-get game :id)))
      (plist-get game :controls-note)
      "方向键移动 · Enter 开始 · ESC 归还焦点"))

(defun egfx-arcade--guide-controls (game)
  "Build `((KEY . DESC) ...)' alist for `egfx-game-guide-show' from GAME."
  (let ((prof (plist-get game :key-profile)))
    (cond
     ((and (eq prof 'game) (memq 'game (egfx-game-keys-profiles)))
      (list (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'game 'left)
                          (egfx-game-keys-action-label 'game 'right))
                  "左右移动")
            (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'game 'jump)
                          (egfx-game-keys-action-label 'game 'jump-alt))
                  "跳跃（长按跳得更高）")
            (cons (egfx-game-keys-action-label 'game 'dash) "冲刺加速")
            (cons (egfx-game-keys-action-label 'game 'pause) "暂停 / 继续")
            '("R" . "重玩当前关卡")
            '("K" . "自定义按键")))
     ((and (eq prof 'doom) (memq 'doom (egfx-game-keys-profiles)))
      (list (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'doom 'forward)
                          (egfx-game-keys-action-label 'doom 'backward))
                  "前进 / 后退")
            (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'doom 'turn-left)
                          (egfx-game-keys-action-label 'doom 'turn-right))
                  "左右转向")
            (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'doom 'strafe-left)
                          (egfx-game-keys-action-label 'doom 'strafe-right))
                  "左右平移")
            (cons (egfx-game-keys-action-label 'doom 'fire) "开火")
            (cons (egfx-game-keys-action-label 'doom 'use) "开门 / 交互")
            (cons (egfx-game-keys-action-label 'doom 'run) "疾跑")
            '("l" . "锁定鼠标转向")
            '("K" . "自定义按键")))
     ((and (eq prof 'retro) (memq 'retro (egfx-game-keys-profiles)))
      (list (cons (format "%s %s %s %s"
                          (egfx-game-keys-action-label 'retro 'up)
                          (egfx-game-keys-action-label 'retro 'down)
                          (egfx-game-keys-action-label 'retro 'left)
                          (egfx-game-keys-action-label 'retro 'right))
                  "方向键")
            (cons (egfx-game-keys-action-label 'retro 'b) "B 键（跳跃 / 逆时针旋转）")
            (cons (egfx-game-keys-action-label 'retro 'a) "A 键（冲刺 / 顺时针旋转）")
            (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'retro 'l)
                          (egfx-game-keys-action-label 'retro 'r))
                  "L / R 肩键（暂存 / 切换）")
            (cons (egfx-game-keys-action-label 'retro 'start) "Start 确认开始")
            '("s / l" . "即时存档 / 读档")
            '("K" . "自定义按键")))
     ((listp (plist-get game :controls))
      (plist-get game :controls))
     (t
      '(("方向键 / 鼠标" . "游戏操控")
        ("ESC" . "归还焦点给 Emacs"))))))

(defun egfx-arcade--redraw ()
  "Redraw the boutique 16:9 HD cover wall and bottom controls preview bar."
  (when (and egfx-arcade--canvas (egfx-live-p egfx-arcade--canvas))
    (let* ((cv egfx-arcade--canvas)
           (sz (or (egfx-canvas-size cv) '(1200 . 720)))
           (vw (float (max 520 (or (car-safe sz) 1200))))
           (vh (float (max 360 (or (cdr-safe sz) 720))))
           (top-h 56.0)
           (bar-h 94.0)
           (grid-h (max 160.0 (- vh top-h bar-h)))
           (pad 24.0)
           (gap 16.0)
           ;; 5 columns on wide screens (>= 1240pt) fits all 10 boutique games in a clean 5x2 gallery!
           (cols (cond ((>= vw 1220.0) 5)
                       ((>= vw 940.0)  4)
                       ((>= vw 680.0)  3)
                       (t 2)))
           (card-w (/ (- vw (* 2.0 pad) (* (1- cols) gap)) (float cols)))
           (img-pad 6.0)
           (img-w (- card-w (* 2.0 img-pad)))
           (img-h (round (* img-w (/ 9.0 16.0))))
           (footer-h 62.0)
           (card-h (+ img-pad img-h footer-h))
           (items egfx-arcade--items)
           (n (length items))
           (sel (if (> n 0) (max 0 (min (1- n) egfx-arcade--selected)) -1))
           (sel-game (and (>= sel 0) (nth sel items)))
           (total-rows (if (> n 0) (ceiling (/ (float n) (float cols))) 0))
           (content-h (+ 20.0 (* total-rows (+ card-h gap)) 12.0))
           (max-scroll (max 0.0 (- content-h grid-h)))
           (rects nil)
           (cmds nil))
      (setq egfx-arcade--cols cols
            egfx-arcade--selected (max 0 sel)
            egfx-arcade--scroll-y (max 0.0 (min max-scroll egfx-arcade--scroll-y)))
      ;; Keep selected card comfortably visible inside scrollable grid viewport
      (when (>= sel 0)
        (let* ((sel-row (/ sel cols))
               (rel-top (+ 16.0 (* sel-row (+ card-h gap))))
               (rel-bot (+ rel-top card-h 16.0)))
          (when (< (- rel-top egfx-arcade--scroll-y) 10.0)
            (setq egfx-arcade--scroll-y (max 0.0 (- rel-top 16.0))))
          (when (> (- rel-bot egfx-arcade--scroll-y) grid-h)
            (setq egfx-arcade--scroll-y (min max-scroll (max 0.0 (- rel-bot grid-h)))))))
      ;; Deep slate backdrop
      (push `(clear :color "#090d16") cmds)
      ;; Top hero strip
      (push `(rect :x 0 :y 0 :w ,vw :h ,top-h :fill "#0d1322") cmds)
      (push `(rect :x 0 :y ,(- top-h 1.0) :w ,vw :h 1 :fill "#1e293b") cmds)
      (push `(text :x ,pad :y 17 :text "EMACS GFX 精品游戏厅"
                   :color "#f8fafc" :size 16 :weight bold)
            cmds)
      (push `(text :x ,(+ pad 216) :y 21
                   :text ,(format "%d 款精选  ·  方向键选游戏  ·  Enter 立即开玩  ·  K 自定义按键  ·  ? 查看玩法" n)
                   :color "#94a3b8" :size 11)
            cmds)
      ;; Clipped scrollable 16:9 poster gallery
      (push '(save) cmds)
      (push `(clip :x 0 :y ,top-h :w ,vw :h ,grid-h) cmds)
      (cl-loop for idx from 0 below n
               for g in items do
               (let* ((col (mod idx cols))
                      (row (/ idx cols))
                      (x (+ pad (* col (+ card-w gap))))
                      (y (- (+ top-h 16.0 (* row (+ card-h gap))) egfx-arcade--scroll-y))
                      (selected (= idx sel))
                      (hovered (= idx egfx-arcade--hover-idx))
                      (accent (or (plist-get g :accent) "#38bdf8"))
                      (accent2 (or (plist-get g :accent2) "#0f172a"))
                      (cover (plist-get g :cover))
                      (title-max (max 14 (floor (/ (- card-w 34.0) 8.2))))
                      (title (egfx-arcade--truncate (plist-get g :title) title-max))
                      (genre (or (plist-get g :genre) "精选游戏"))
                      (offline (plist-get g :offline))
                      (inst (plist-get g :installed))
                      (st (egfx-arcade-game-stats (plist-get g :id)))
                      (fav (plist-get st :favorite))
                      (plays (plist-get st :plays))
                      (fy (+ y img-pad img-h)))
                 (push (list idx x y card-w card-h) rects)
                 (when (and (> (+ y card-h) (- top-h 4.0)) (< y (+ top-h grid-h 4.0)))
                   ;; Card container
                   (push `(rrect :x ,x :y ,y :w ,card-w :h ,card-h :radius 12
                                 :fill ,(if selected "#162033" "#111827")
                                 :stroke ,(cond (selected accent)
                                                (hovered "#475569")
                                                (t "#1f2937"))
                                 :line-width ,(if selected 2.5 1.0))
                         cmds)
                   ;; Pure unobstructed 16:9 HD gameplay cover art (or gradient fallback for custom games)
                   (if (and (stringp cover) (file-readable-p cover))
                       (push `(image :x ,(+ x img-pad) :y ,(+ y img-pad)
                                     :w ,img-w :h ,img-h :radius 8
                                     :file ,cover)
                             cmds)
                     (push `(rrect :x ,(+ x img-pad) :y ,(+ y img-pad)
                                   :w ,img-w :h ,img-h :radius 8
                                   :fill ,accent2
                                   :gradient (:linear (,(+ x img-pad) ,(+ y img-pad)
                                                       ,(+ x img-pad img-w) ,(+ y img-pad img-h))
                                                      :to ,accent))
                           cmds))
                   ;; Card footer Row 1: Title + optional favorite star
                   (push `(text :x ,(+ x 12) :y ,(+ fy 11)
                                :text ,title
                                :color "#f8fafc" :size 13 :weight bold)
                         cmds)
                   (when fav
                     (push `(text :x ,(- (+ x card-w) 24) :y ,(+ fy 10)
                                  :text "★" :color "#fde047" :size 13 :weight bold)
                           cmds))
                   ;; Card footer Row 2: Offline/Web tag · Genre + status
                   (let* ((kind-lbl (if offline "离线" "WebGL"))
                          (kind-col (if offline "#34d399" "#38bdf8"))
                          (status-txt (cond
                                       ((not inst) "一键下载")
                                       ((> plays 0) (format "已玩 %d 次" plays))
                                       (t "即点即玩")))
                          (status-col (cond
                                       ((not inst) "#fbbf24")
                                       ((> plays 0) "#94a3b8")
                                       (t "#6ee7b7"))))
                     (push `(text :x ,(+ x 12) :y ,(+ fy 35)
                                  :text ,kind-lbl
                                  :color ,kind-col :size 10 :weight bold)
                           cmds)
                     (push `(text :x ,(+ x (if offline 42 52)) :y ,(+ fy 35)
                                  :text ,(egfx-arcade--truncate (format "· %s" genre)
                                                                (max 8 (floor (/ (- card-w 120.0) 6.5))))
                                  :color "#94a3b8" :size 10)
                           cmds)
                     (push `(text :x ,(- (+ x card-w) 12) :y ,(+ fy 35)
                                  :text ,status-txt
                                  :color ,status-col :size 10 :align right)
                           cmds)))))
      (when (= n 0)
        (push `(text :x ,pad :y ,(+ top-h 48.0)
                     :text "当前筛选条件下没有游戏。按 `a' 显示全部精品，或按 `/' 清除搜索。"
                     :color "#94a3b8" :size 14)
              cmds))
      (push '(restore) cmds)
      ;; Persistent Bottom Selected-Game Preview & Controls Bar
      (let* ((bar-y (- vh bar-h))
             (accent (or (and sel-game (plist-get sel-game :accent)) "#38bdf8"))
             (play-w 138.0)
             (play-h 38.0)
             (play-x (- vw pad play-w))
             (play-y (+ bar-y 12.0))
             (aux-w 138.0)
             (aux-h 28.0)
             (aux-x play-x)
             (aux-y (+ play-y play-h 8.0))
             (text-max-w (max 240.0 (- play-x pad 28.0)))
             (text-chars (max 30 (floor (/ text-max-w 7.2)))))
        (push `(rect :x 0 :y ,bar-y :w ,vw :h ,bar-h :fill "#0d1424") cmds)
        (push `(rect :x 0 :y ,bar-y :w ,vw :h 1 :fill "#26334d") cmds)
        (push `(rect :x 0 :y ,bar-y :w 4 :h ,bar-h :fill ,accent) cmds)
        (if sel-game
            (let* ((st (egfx-arcade-game-stats (plist-get sel-game :id)))
                   (plays (plist-get st :plays))
                   (inst (plist-get sel-game :installed))
                   (prof (plist-get sel-game :key-profile))
                   (goal (or (plist-get sel-game :goal) (plist-get sel-game :summary) ""))
                   (ctrl (egfx-arcade--controls-hint sel-game)))
              (setq egfx-arcade--play-btn-rect (list play-x play-y play-w play-h)
                    egfx-arcade--aux-btn-rect  (list aux-x aux-y aux-w aux-h))
              (push `(text :x ,pad :y ,(+ bar-y 13.0)
                           :text ,(format "%s   ·   %s%s"
                                          (plist-get sel-game :title)
                                          (or (plist-get sel-game :badge) "精品游戏")
                                          (if (> plays 0) (format "   ·   已玩 %d 次" plays) ""))
                           :color "#f8fafc" :size 14 :weight bold)
                    cmds)
              (push `(text :x ,pad :y ,(+ bar-y 39.0)
                           :text ,(egfx-arcade--truncate (format "玩法：%s" goal) text-chars)
                           :color "#cbd5e1" :size 11)
                    cmds)
              (push `(text :x ,pad :y ,(+ bar-y 62.0)
                           :text ,(egfx-arcade--truncate
                                   (format "按键：%s%s"
                                           ctrl
                                           (if prof "   （按 K 可自定义）" ""))
                                   (+ text-chars 6))
                           :color "#94a3b8" :size 11)
                    cmds)
              ;; Primary CTA: Play / 1-Click Install
              (push `(rrect :x ,play-x :y ,play-y :w ,play-w :h ,play-h :radius 9
                            :fill ,accent :opacity 0.92)
                    cmds)
              (push `(text :x ,(+ play-x (/ play-w 2.0)) :y ,(+ play-y 11.0)
                           :text ,(if inst "▶ 立即开玩" "⬇ 一键下载开玩")
                           :color "#080c17" :size 13 :weight bold :align center)
                    cmds)
              ;; Secondary CTA: Customize Keys (for local games) or Controls Guide (for web)
              (push `(rrect :x ,aux-x :y ,aux-y :w ,aux-w :h ,aux-h :radius 7
                            :fill "#1e293b" :stroke "#334155" :line-width 1)
                    cmds)
              (push `(text :x ,(+ aux-x (/ aux-w 2.0)) :y ,(+ aux-y 7.0)
                           :text ,(if prof "⚙ 自定义按键 (K)" "? 完整玩法说明")
                           :color "#e2e8f0" :size 11 :align center)
                    cmds))
          (setq egfx-arcade--play-btn-rect nil
                egfx-arcade--aux-btn-rect nil)))
      (setq egfx-arcade--card-rects (nreverse rects))
      (egfx-draw cv (nreverse cmds)))))

;; ---------------------------------------------------------------------------
;; Interaction, Header-Line & Gamepad Navigation
;; ---------------------------------------------------------------------------

(defun egfx-arcade--hl-btn (label help fn &optional active)
  "Build header-line filter button LABEL running FN with tooltip HELP.
Highlight when ACTIVE is non-nil."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let ((win (posn-window (event-start ev))))
                    (when (window-live-p win)
                      (with-selected-window win (funcall fn))))))
    (propertize label
                'face (if active '(:weight bold :foreground "#38bdf8") 'default)
                'mouse-face 'highlight
                'help-echo help
                'local-map map)))

(defun egfx-arcade--render-header-line ()
  "Render clickable filter, keybind, and Boss Key bar in `header-line'."
  (let ((sep (propertize "  │  " 'face 'shadow)))
    (concat
     "  "
     (mapconcat
      (lambda (pair)
        (let ((sym (car pair))
              (lbl (cdr pair)))
          (egfx-arcade--hl-btn lbl (format "筛选：%s" lbl)
                               (lambda () (egfx-arcade-set-filter sym))
                               (eq egfx-arcade--filter sym))))
      egfx-arcade--filters
      "   ")
     sep
     (egfx-arcade--hl-btn
      (if (string-empty-p egfx-arcade--query) "搜索 (/)" (format "搜索: %s" egfx-arcade--query))
      "按名称或玩法搜索 (/)" #'egfx-arcade-search (not (string-empty-p egfx-arcade--query)))
     "   "
     (egfx-arcade--hl-btn "⚙ 按键设置 (K)" "自定义方向键与功能键 (K)"
                          #'egfx-arcade--open-keys nil)
     "   "
     (egfx-arcade--hl-btn "老板键 (B)" "一键静音并暂停全部运行中的游戏 (B)"
                          #'egfx-arcade-boss-key nil))))

(defun egfx-arcade--rect-hit-p (rect x y)
  "Return non-nil when point (X, Y) lies inside RECT `(RX RY RW RH)'."
  (and rect
       (>= x (nth 0 rect)) (<= x (+ (nth 0 rect) (nth 2 rect)))
       (>= y (nth 1 rect)) (<= y (+ (nth 1 rect) (nth 3 rect)))))

(defun egfx-arcade--hit-card (x y)
  "Return index of card containing canvas point (X, Y), or -1."
  (or (cl-loop for rect in egfx-arcade--card-rects
               for idx = (nth 0 rect)
               for rx = (nth 1 rect)
               for ry = (nth 2 rect)
               for rw = (nth 3 rect)
               for rh = (nth 4 rect)
               when (and (>= x rx) (<= x (+ rx rw))
                         (>= y ry) (<= y (+ ry rh)))
               return idx)
      -1))

(defun egfx-arcade--refresh ()
  "Recompute filtered manifest list and redraw the GPU cover-wall."
  (setq egfx-arcade--items (egfx-arcade--filtered-items))
  (force-mode-line-update)
  (egfx-arcade--redraw))

(defun egfx-arcade--open-keys ()
  "Open centered `egfx-game-keys-customize' pre-focused on selected profile."
  (let* ((game (and (derived-mode-p 'egfx-arcade-mode)
                    (nth egfx-arcade--selected egfx-arcade--items)))
         (prof (or (and game (plist-get game :key-profile)) 'game)))
    ;; Ensure optional backends are loaded so all installed key profiles appear.
    (egfx-arcade--safe-require 'egfx-retro)
    (egfx-arcade--safe-require 'egfx-doom)
    (egfx-game-keys-customize prof)))

(defun egfx-arcade--show-selected-guide ()
  "Display centered full controls & gameplay popup for the selected game."
  (when-let* ((game (nth egfx-arcade--selected egfx-arcade--items)))
    (egfx-game-guide-show
     (list :title (plist-get game :title)
           :goal (or (plist-get game :goal) (plist-get game :summary))
           :controls (egfx-arcade--guide-controls game)
           :key-profile (plist-get game :key-profile)
           :owner (current-buffer))
     t)))

(defun egfx-arcade--on-keys-changed (_profile)
  "Redraw all live `*egfx-arcade*' buffers after keybindings change."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-arcade-mode)
          (egfx-arcade--redraw))))))

(defun egfx-arcade-set-filter (filter)
  "Set active category FILTER for the `egfx-arcade' cover-wall.
Valid values are `all', `offline', `webgame', `favorites', plus compatibility
filters `installed', `game', `retro', and `3d'."
  (interactive
   (list (intern (completing-read "Arcade filter: "
                                  (mapcar (lambda (p) (symbol-name (car p))) egfx-arcade--filters)
                                  nil t))))
  (egfx-arcade--ensure-buffer)
  (setq egfx-arcade--filter filter
        egfx-arcade--selected 0
        egfx-arcade--scroll-y 0.0)
  (egfx-arcade--refresh)
  filter)

(defun egfx-arcade-search (query)
  "Filter `egfx-arcade' cover-wall by substring QUERY (empty clears search)."
  (interactive "s搜索游戏（留空清除）: ")
  (egfx-arcade--ensure-buffer)
  (setq egfx-arcade--query (or query "")
        egfx-arcade--selected 0
        egfx-arcade--scroll-y 0.0)
  (egfx-arcade--refresh)
  egfx-arcade--query)

(defun egfx-arcade-move (delta)
  "Move selected poster cursor by DELTA cards."
  (egfx-arcade--ensure-buffer)
  (let ((n (length egfx-arcade--items)))
    (when (> n 0)
      (setq egfx-arcade--selected (max 0 (min (1- n) (+ egfx-arcade--selected delta))))
      (egfx-arcade--redraw)))
  egfx-arcade--selected)

(defun egfx-arcade-launch-selected ()
  "Launch (installing first if needed) the currently selected game poster."
  (interactive)
  (egfx-arcade--ensure-buffer)
  (let ((game (nth egfx-arcade--selected egfx-arcade--items)))
    (unless game
      (user-error "No game selected"))
    (let ((id (plist-get game :id))
          (fn (plist-get game :launch-fn)))
      (egfx-arcade-record-launch id)
      (funcall fn))))

(defun egfx-arcade-favorite-selected ()
  "Toggle favorite star on the currently selected game poster."
  (interactive)
  (egfx-arcade--ensure-buffer)
  (when-let* ((game (nth egfx-arcade--selected egfx-arcade--items)))
    (let ((fav (egfx-arcade-toggle-favorite (plist-get game :id))))
      (egfx-arcade--refresh)
      (message "egfx-arcade: %s %s"
               (plist-get game :title)
               (if fav "已加入收藏 ★" "已取消收藏"))
      fav)))

(defun egfx-arcade-boss-key ()
  "Globally mute all audio, pause all active games, and switch back to code."
  (interactive)
  (when (fboundp 'egfx-audio-set-mute)
    (ignore-errors (egfx-audio-set-mute t t)))
  (let ((paused 0))
    (dolist (buf (buffer-list))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (cond
           ((and (derived-mode-p 'egfx-retro-mode) (fboundp 'egfx-retro-pause))
            (ignore-errors (egfx-retro-pause t))
            (setq paused (1+ paused)))
           ((and (derived-mode-p 'egfx-doom-mode) (fboundp 'egfx-doom-pause))
            (ignore-errors (egfx-doom-pause t))
            (setq paused (1+ paused)))
           ((and (derived-mode-p 'egfx-game-mode) (fboundp 'egfx-game-toggle-pause))
            (ignore-errors (egfx-game-toggle-pause t))
            (setq paused (1+ paused)))
           ((and (derived-mode-p 'egfx-bevy-mode) (fboundp 'egfx-bevy-pause))
            (ignore-errors (egfx-bevy-pause t))
            (setq paused (1+ paused)))
           ((and (derived-mode-p 'egfx-wgpu-mode) (fboundp 'egfx-wgpu-pause))
            (ignore-errors (egfx-wgpu-pause t))
            (setq paused (1+ paused)))
           ((bound-and-true-p egfx-arcade-webgame-mode)
            (ignore-errors (egfx-arcade--wg-sync-mute t))
            (setq paused (1+ paused)))))))
    (let ((target (cl-find-if
                   (lambda (b)
                     (and (buffer-live-p b)
                          (not (string-prefix-p " " (buffer-name b)))
                          (with-current-buffer b
                            (not (or (derived-mode-p 'egfx-arcade-mode)
                                     (derived-mode-p 'egfx-retro-mode)
                                     (derived-mode-p 'egfx-doom-mode)
                                     (derived-mode-p 'egfx-game-mode)
                                     (derived-mode-p 'egfx-bevy-mode)
                                     (derived-mode-p 'egfx-wgpu-mode)
                                     (bound-and-true-p egfx-arcade-webgame-mode))))))
                   (buffer-list))))
      (when target
        (switch-to-buffer target)))
    (message "老板键已触发：已静音并暂停 %d 个运行中的游戏" paused)
    paused))

(defun egfx-arcade--handle-gamepad (buf ev)
  "Handle native Gamepad D-Pad & South button inside `egfx-arcade' BUF."
  (when (and (buffer-live-p buf) (eq (plist-get ev :type) 'gamepad-button) (plist-get ev :down))
    (with-current-buffer buf
      (pcase (plist-get ev :button)
        ('dpad-left  (egfx-arcade-move -1))
        ('dpad-right (egfx-arcade-move 1))
        ('dpad-up    (egfx-arcade-move (- egfx-arcade--cols)))
        ('dpad-down  (egfx-arcade-move egfx-arcade--cols))
        ((or 'south 'start) (egfx-arcade-launch-selected))
        ('north      (egfx-arcade-favorite-selected))))))

(defun egfx-arcade--cleanup-buffer ()
  "Close live GPU canvas when `egfx-arcade' buffer is killed."
  (when (and egfx-arcade--canvas (egfx-live-p egfx-arcade--canvas))
    (ignore-errors (egfx-close egfx-arcade--canvas)))
  (setq egfx-arcade--canvas nil))

(defvar-keymap egfx-arcade-mode-map
  :doc "Keymap for `egfx-arcade-mode' cover-wall launcher."
  "RET"     #'egfx-arcade-launch-selected
  "SPC"     #'egfx-arcade-launch-selected
  "f"       #'egfx-arcade-favorite-selected
  "/"       #'egfx-arcade-search
  "B"       #'egfx-arcade-boss-key
  "K"       (lambda () (interactive) (egfx-arcade--open-keys))
  "?"       (lambda () (interactive) (egfx-arcade--show-selected-guide))
  "H"       (lambda () (interactive) (egfx-arcade--show-selected-guide))
  "g"       (lambda () (interactive) (egfx-arcade--refresh))
  "a"       (lambda () (interactive) (egfx-arcade-set-filter 'all))
  "<right>" (lambda () (interactive) (egfx-arcade-move 1))
  "l"       (lambda () (interactive) (egfx-arcade-move 1))
  "<left>"  (lambda () (interactive) (egfx-arcade-move -1))
  "h"       (lambda () (interactive) (egfx-arcade-move -1))
  "<down>"  (lambda () (interactive) (egfx-arcade-move egfx-arcade--cols))
  "j"       (lambda () (interactive) (egfx-arcade-move egfx-arcade--cols))
  "<up>"    (lambda () (interactive) (egfx-arcade-move (- egfx-arcade--cols)))
  "k"       (lambda () (interactive) (egfx-arcade-move (- egfx-arcade--cols)))
  "q"       #'quit-window
  "Q"       #'kill-current-buffer)

(define-derived-mode egfx-arcade-mode special-mode "Arcade"
  "Major mode hosting the `egfx-arcade' GPU cover-wall game launcher."
  :group 'egfx-arcade
  (setq-local buffer-read-only t
              cursor-type nil
              truncate-lines t
              show-trailing-whitespace nil
              header-line-format '(:eval (egfx-arcade--render-header-line)))
  (add-hook 'kill-buffer-hook #'egfx-arcade--cleanup-buffer nil t)
  (add-hook 'egfx-game-keys-change-hook #'egfx-arcade--on-keys-changed))

;; Register `egfx-arcade' into L1 `egfx-game' via IoC callback (zero L1->L3 dep).
(setq egfx-game-hub-function #'egfx-arcade)

(defun egfx-arcade ()
  "Open the unified `egfx-arcade' GPU cover-wall game hub."
  (interactive)
  (let* ((prev (current-buffer))
         (buf (get-buffer-create "*egfx-arcade*"))
         (win (progn (pop-to-buffer-same-window buf) (selected-window)))
         (use-mock (eq egfx-default-backend 'mock)))
    (with-current-buffer buf
      (when (and egfx-arcade--canvas (egfx-live-p egfx-arcade--canvas))
        (egfx-close egfx-arcade--canvas))
      (egfx-arcade-mode)
      (setq egfx-arcade--return-buf (and (buffer-live-p prev) prev)
            egfx-arcade--filter 'all
            egfx-arcade--query ""
            egfx-arcade--selected 0
            egfx-arcade--scroll-y 0.0
            egfx-arcade--hover-idx -1
            egfx-arcade--canvas
            (egfx-canvas
             :in win
             :backend (if use-mock 'mock 'native-gpu)
             :fallback (if use-mock '(mock) '(ascii))
             :background "#090d16"
             :multi-window 'active-only
             :on-click (lambda (ev)
                         (when (buffer-live-p buf)
                           (with-current-buffer buf
                             (let ((px (float (or (plist-get ev :x) -1)))
                                   (py (float (or (plist-get ev :y) -1))))
                               (cond
                                ((egfx-arcade--rect-hit-p egfx-arcade--play-btn-rect px py)
                                 (egfx-arcade-launch-selected))
                                ((egfx-arcade--rect-hit-p egfx-arcade--aux-btn-rect px py)
                                 (let ((g (nth egfx-arcade--selected egfx-arcade--items)))
                                   (if (and g (plist-get g :key-profile))
                                       (egfx-arcade--open-keys)
                                     (egfx-arcade--show-selected-guide))))
                                (t
                                 (let ((hit (egfx-arcade--hit-card px py)))
                                   (when (>= hit 0)
                                     (if (= hit egfx-arcade--selected)
                                         (egfx-arcade-launch-selected)
                                       (setq egfx-arcade--selected hit)
                                       (egfx-arcade--redraw))))))))))
             :on-hover (lambda (ev)
                         (when (buffer-live-p buf)
                           (with-current-buffer buf
                             (let ((hit (egfx-arcade--hit-card
                                         (float (or (plist-get ev :x) -1))
                                         (float (or (plist-get ev :y) -1)))))
                               (unless (= hit egfx-arcade--hover-idx)
                                 (setq egfx-arcade--hover-idx hit)
                                 (egfx-arcade--redraw))))))
             :on-wheel (lambda (ev)
                         (when (buffer-live-p buf)
                           (with-current-buffer buf
                             (let ((dy (float (or (plist-get ev :dy) 0.0))))
                               (setq egfx-arcade--scroll-y
                                     (max 0.0 (+ egfx-arcade--scroll-y (* dy 28.0))))
                               (egfx-arcade--redraw)))))
             :on-resize (lambda (&rest _)
                          (when (buffer-live-p buf)
                            (with-current-buffer buf (egfx-arcade--redraw))))
             :on-gamepad (lambda (ev) (egfx-arcade--handle-gamepad buf ev))))
      (egfx-arcade--refresh))
    buf))

(provide 'egfx-arcade-ui)
;;; egfx-arcade-ui.el ends here
