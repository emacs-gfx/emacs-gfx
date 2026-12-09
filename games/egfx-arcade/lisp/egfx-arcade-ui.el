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
(defvar-local egfx-arcade--cached-catalog nil)
(defvar-local egfx-arcade--cached-counts nil)
(defvar-local egfx-arcade--cover-ok nil)
(defvar-local egfx-arcade--items nil)
(defvar-local egfx-arcade--selected 0)
(defvar-local egfx-arcade--scroll-y 0.0)
(defvar-local egfx-arcade--cols 5)
(defvar-local egfx-arcade--card-rects nil)
(defvar-local egfx-arcade--ui-hits nil)
(defvar-local egfx-arcade--hover-idx -1)
(defvar-local egfx-arcade--hover-ui nil)
(defvar-local egfx-arcade--gp-axis-dir nil)
(defvar-local egfx-arcade--gp-axis-last-time 0.0)
(defvar-local egfx-arcade--return-buf nil)

(defconst egfx-arcade--gp-axis-deadzone 0.5
  "Analog stick deflection threshold for Arcade grid navigation.")

(defconst egfx-arcade--gp-axis-release 0.25
  "Analog stick re-center threshold resetting repeat direction.")

(defconst egfx-arcade--gp-axis-cooldown 0.18
  "Minimum seconds between repeated analog stick navigation moves.")

(defconst egfx-arcade--filters
  '((all       . (:en "All"   :zh "全部"))
    (offline   . (:en "Local" :zh "本地"))
    (webgame   . (:en "Web"   :zh "网页"))
    (favorites . (:en "Fav"   :zh "收藏")))
  "Ordered category filter tabs shown in the GPU top navigation bar.")

(defun egfx-arcade--searchable-text (val)
  "Extract searchable plain text from string or bilingual plist VAL."
  (cond
   ((stringp val) val)
   ((and (listp val) (or (plist-member val :en) (plist-member val :zh)))
    (concat (or (plist-get val :en) "") " " (or (plist-get val :zh) "")))
   (t "")))

(defun egfx-arcade--format-plays (plays)
  "Format positive play count PLAYS in the active language."
  (if (egfx-game-zh-p)
      (format "%d 次" plays)
    (if (= plays 1) "1 play" (format "%d plays" plays))))

(defun egfx-arcade--format-play-meta (plays secs)
  "Format combined PLAYS and accumulated SECS via `egfx-game-format-duration'."
  (let ((p (and (numberp plays) (> plays 0) (egfx-arcade--format-plays plays)))
        (d (and (numberp secs) (> secs 0) (egfx-game-format-duration secs))))
    (cond
     ((and p d (not (string-empty-p d))) (format "%s · %s" p d))
     (p p)
     ((and d (not (string-empty-p d))) d)
     (t nil))))

(defun egfx-arcade--ensure-buffer ()
  "Signal `user-error' unless current buffer is a live `egfx-arcade' hub."
  (unless (derived-mode-p 'egfx-arcade-mode)
    (user-error "Not in an `egfx-arcade' buffer")))

(defun egfx-arcade--compute-filter-counts (catalog)
  "Compute `(FILTER . COUNT)' alist from preloaded CATALOG without disk I/O."
  (let ((c-all 0) (c-off 0) (c-web 0) (c-fav 0))
    (dolist (g catalog)
      (let ((eng (plist-get g :engine))
            (st (egfx-arcade-game-stats (plist-get g :id))))
        (setq c-all (1+ c-all))
        (when (or (plist-get g :offline) (memq eng '(game retro doom tyrian)))
          (setq c-off (1+ c-off)))
        (when (eq eng 'webgame)
          (setq c-web (1+ c-web)))
        (when (plist-get st :favorite)
          (setq c-fav (1+ c-fav)))))
    `((all . ,c-all) (offline . ,c-off) (webgame . ,c-web) (favorites . ,c-fav))))

(defun egfx-arcade--rebuild-catalog ()
  "Reload `egfx-arcade-catalog' from disk and cache catalog, counts, and covers."
  (let ((cat (egfx-arcade-catalog))
        (cov (make-hash-table :test #'equal)))
    (dolist (g cat)
      (when-let* ((c (plist-get g :cover)))
        (when (and (stringp c) (file-readable-p c))
          (puthash c t cov))))
    (setq egfx-arcade--cached-catalog cat
          egfx-arcade--cover-ok cov
          egfx-arcade--cached-counts (egfx-arcade--compute-filter-counts cat))
    cat))

(defun egfx-arcade--filtered-items ()
  "Compute filtered game manifests from `egfx-arcade--cached-catalog'."
  (let* ((all (or egfx-arcade--cached-catalog (egfx-arcade--rebuild-catalog)))
         (q (downcase (string-trim (or egfx-arcade--query ""))))
         (flt egfx-arcade--filter))
    (cl-remove-if-not
     (lambda (g)
       (let* ((eng (plist-get g :engine))
              (st (egfx-arcade-game-stats (plist-get g :id)))
              (ok-flt
               (pcase flt
                 ('all t)
                 ('offline (or (plist-get g :offline) (memq eng '(game retro doom tyrian))))
                 ('installed (plist-get g :installed))
                 ('favorites (plist-get st :favorite))
                 ('3d (memq eng '(doom bevy wgpu)))
                 (_ (eq eng flt))))
              (ok-q
               (or (string-empty-p q)
                   (string-match-p
                    (regexp-quote q)
                    (downcase (concat (or (plist-get g :title) "") " "
                                      (egfx-arcade--searchable-text (plist-get g :genre)) " "
                                      (egfx-arcade--searchable-text (plist-get g :badge)) " "
                                      (egfx-arcade--searchable-text (plist-get g :goal)) " "
                                      (egfx-arcade--searchable-text (plist-get g :summary))))))))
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
      (when-let* ((note (plist-get game :controls-note)))
        (egfx-game-t note))
      (when-let* ((controls (plist-get game :controls)))
        (when (and (listp controls) controls)
          (mapconcat (lambda (pair)
                       (format "%s %s"
                               (or (egfx-game-t (car pair)) "")
                               (or (egfx-game-t (cdr pair)) "")))
                     (cl-subseq controls 0 (min 4 (length controls)))
                     "   ")))
      (egfx-game-t
       "Arrows move · Enter start · ESC return focus"
       "方向键移动 · Enter 开始 · ESC 归还焦点")))

(defun egfx-arcade--guide-controls (game)
  "Build `((KEY . DESC) ...)' alist for `egfx-game-guide-show' from GAME."
  (let ((prof (plist-get game :key-profile)))
    (cond
     ((and (eq prof 'game) (memq 'game (egfx-game-keys-profiles)))
      (list (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'game 'left)
                          (egfx-game-keys-action-label 'game 'right))
                  (egfx-game-t "Move Left / Right" "左右移动"))
            (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'game 'jump)
                          (egfx-game-keys-action-label 'game 'jump-alt))
                  (egfx-game-t "Jump (hold for higher jump)" "跳跃（长按跳得更高）"))
            (cons (egfx-game-keys-action-label 'game 'dash)
                  (egfx-game-t "Dash" "冲刺加速"))
            (cons (egfx-game-keys-action-label 'game 'pause)
                  (egfx-game-t "Pause / Resume" "暂停 / 继续"))
            (cons "R" (egfx-game-t "Restart Level" "重玩当前关卡"))
            (cons "K" (egfx-game-t "Customize Keys" "自定义按键"))))
     ((and (eq prof 'doom) (memq 'doom (egfx-game-keys-profiles)))
      (list (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'doom 'forward)
                          (egfx-game-keys-action-label 'doom 'backward))
                  (egfx-game-t "Move Forward / Backward" "前进 / 后退"))
            (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'doom 'turn-left)
                          (egfx-game-keys-action-label 'doom 'turn-right))
                  (egfx-game-t "Turn Left / Right" "左右转向"))
            (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'doom 'strafe-left)
                          (egfx-game-keys-action-label 'doom 'strafe-right))
                  (egfx-game-t "Strafe Left / Right" "左右平移"))
            (cons (egfx-game-keys-action-label 'doom 'fire)
                  (egfx-game-t "Fire" "开火"))
            (cons (egfx-game-keys-action-label 'doom 'use)
                  (egfx-game-t "Open / Use" "开门 / 交互"))
            (cons (egfx-game-keys-action-label 'doom 'run)
                  (egfx-game-t "Run" "疾跑"))
            (cons "l" (egfx-game-t "Toggle Mouse Lock" "锁定鼠标转向"))
            (cons "K" (egfx-game-t "Customize Keys" "自定义按键"))))
     ((and (eq prof 'tyrian) (memq 'tyrian (egfx-game-keys-profiles)))
      (list (cons (format "%s %s %s %s"
                          (egfx-game-keys-action-label 'tyrian 'up)
                          (egfx-game-keys-action-label 'tyrian 'down)
                          (egfx-game-keys-action-label 'tyrian 'left)
                          (egfx-game-keys-action-label 'tyrian 'right))
                  (egfx-game-t "Fly Ship (or move Mouse)" "战机飞行（也可直接移动鼠标）"))
            (cons (egfx-game-keys-action-label 'tyrian 'fire)
                  (egfx-game-t "Fire Weapons" "主炮与后炮开火"))
            (cons (egfx-game-keys-action-label 'tyrian 'change-fire)
                  (egfx-game-t "Switch Rear Mode / Confirm" "切换后炮模式 / 确认"))
            (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'tyrian 'left-sidekick)
                          (egfx-game-keys-action-label 'tyrian 'right-sidekick))
                  (egfx-game-t "Left / Right Sidekick" "发射左 / 右僚机"))
            (cons (egfx-game-keys-action-label 'tyrian 'menu)
                  (egfx-game-t "In-Game Menu" "游戏内菜单"))
            (cons "K" (egfx-game-t "Customize Keys" "自定义按键"))))
     ((and (eq prof 'retro) (memq 'retro (egfx-game-keys-profiles)))
      (list (cons (format "%s %s %s %s"
                          (egfx-game-keys-action-label 'retro 'up)
                          (egfx-game-keys-action-label 'retro 'down)
                          (egfx-game-keys-action-label 'retro 'left)
                          (egfx-game-keys-action-label 'retro 'right))
                  (egfx-game-t "D-Pad" "方向键"))
            (cons (egfx-game-keys-action-label 'retro 'b)
                  (egfx-game-t "B Button (Jump / Rotate CCW)" "B 键（跳跃 / 逆时针旋转）"))
            (cons (egfx-game-keys-action-label 'retro 'a)
                  (egfx-game-t "A Button (Dash / Rotate CW)" "A 键（冲刺 / 顺时针旋转）"))
            (cons (format "%s / %s"
                          (egfx-game-keys-action-label 'retro 'l)
                          (egfx-game-keys-action-label 'retro 'r))
                  (egfx-game-t "L / R Shoulder (Hold / Switch)" "L / R 肩键（暂存 / 切换）"))
            (cons (egfx-game-keys-action-label 'retro 'start)
                  (egfx-game-t "Start / Confirm" "Start 确认开始"))
            (cons "s / l" (egfx-game-t "Save / Load State" "即时存档 / 读档"))
            (cons "K" (egfx-game-t "Customize Keys" "自定义按键"))))
     ((listp (plist-get game :controls))
      (mapcar (lambda (pair)
                (cons (or (egfx-game-t (car pair)) "")
                      (or (egfx-game-t (cdr pair)) "")))
              (plist-get game :controls)))
     (t
      (list (cons (egfx-game-t "Arrows / Mouse" "方向键 / 鼠标")
                  (egfx-game-t "Game Controls" "游戏操控"))
            (cons "ESC"
                  (egfx-game-t "Return focus to Emacs" "归还焦点给 Emacs")))))))

(defun egfx-arcade--filter-counts ()
  "Return cached `(FILTER . COUNT)' alist for the current Arcade buffer."
  (or egfx-arcade--cached-counts
      (setq egfx-arcade--cached-counts
            (egfx-arcade--compute-filter-counts
             (or egfx-arcade--cached-catalog (egfx-arcade--rebuild-catalog))))))

(defun egfx-arcade--redraw ()
  "Redraw the unified GPU top bar, 16:9 cover gallery, and bottom inspector."
  (when (and egfx-arcade--canvas (egfx-live-p egfx-arcade--canvas))
    (let* ((cv egfx-arcade--canvas)
           (sz (or (egfx-canvas-size cv) '(1200 . 720)))
           (vw (float (max 520 (or (car-safe sz) 1200))))
           (vh (float (max 360 (or (cdr-safe sz) 720))))
           (top-h 62.0)
           (bar-h 104.0)
           (grid-h (max 160.0 (- vh top-h bar-h)))
           (pad 28.0)
           (gap 18.0)
           (cols (cond ((>= vw 1200.0) 5)
                       ((>= vw 920.0)  4)
                       ((>= vw 680.0)  3)
                       (t 2)))
           (card-w (/ (- vw (* 2.0 pad) (* (1- cols) gap)) (float cols)))
           (img-pad 6.0)
           (img-w (- card-w (* 2.0 img-pad)))
           (img-h (round (* img-w (/ 9.0 16.0))))
           (footer-h 58.0)
           (card-h (+ img-pad img-h footer-h))
           (items egfx-arcade--items)
           (n (length items))
           (sel (if (> n 0) (max 0 (min (1- n) egfx-arcade--selected)) -1))
           (sel-game (and (>= sel 0) (nth sel items)))
           (total-rows (if (> n 0) (ceiling (/ (float n) (float cols))) 0))
           (rows-h (if (> total-rows 0)
                       (+ (* total-rows card-h) (* (1- total-rows) gap))
                     0.0))
           ;; Center multi-row gallery vertically; anchor single-row filter/search near top
           (top-pad (if (and (> total-rows 1) (<= (+ rows-h 40.0) grid-h))
                        (max 24.0 (floor (* (- grid-h rows-h) 0.42)))
                      28.0))
           (content-h (+ top-pad rows-h 24.0))
           (max-scroll (max 0.0 (- content-h grid-h)))
           (counts (egfx-arcade--filter-counts))
           (has-query (not (string-empty-p (string-trim (or egfx-arcade--query "")))))
           (rects nil)
           (hits nil)
           (cmds nil))
      (setq egfx-arcade--cols cols
            egfx-arcade--selected (max 0 sel)
            egfx-arcade--scroll-y (max 0.0 (min max-scroll egfx-arcade--scroll-y)))
      ;; Keep selected card comfortably visible inside scrollable grid viewport
      (when (and (>= sel 0) (> max-scroll 0.0))
        (let* ((sel-row (/ sel cols))
               (rel-top (+ top-pad (* sel-row (+ card-h gap))))
               (rel-bot (+ rel-top card-h 16.0)))
          (when (< (- rel-top egfx-arcade--scroll-y) 10.0)
            (setq egfx-arcade--scroll-y (max 0.0 (- rel-top 16.0))))
          (when (> (- rel-bot egfx-arcade--scroll-y) grid-h)
            (setq egfx-arcade--scroll-y (min max-scroll (max 0.0 (- rel-bot grid-h)))))))
      ;; Deep calm obsidian canvas
      (push '(clear :color "#0b0f17") cmds)
      ;; Unified 62px GPU Top Navigation Bar
      (push `(rect :x 0 :y 0 :w ,vw :h ,top-h :fill "#0d131f") cmds)
      (push `(rect :x 0 :y ,(- top-h 1.0) :w ,vw :h 1 :fill "#1b2538") cmds)
      ;; Left Brand Mark + "EGFX ARCADE"
      (let* ((mid-y (/ top-h 2.0))
             (bx pad)
             (by (- mid-y 11.0))
             (brand-txt "EGFX ARCADE")
             (brand-w (let ((m (ignore-errors (egfx-measure-text brand-txt :size 15 :weight 'bold))))
                        (if (and m (numberp (plist-get m :width)))
                            (float (plist-get m :width))
                          118.0)))
             (brand-end (+ bx 32.0 brand-w))
             ;; Right utility controls: [Search] [按键] [隐藏]
             (pill-h 34.0)
             (pill-y (- mid-y (/ pill-h 2.0)))
             (util-w 58.0)
             (util-gap 8.0)
             (hide-x (- vw pad util-w))
             (keys-x (- hide-x util-gap util-w))
             (search-w (cond ((>= vw 1120.0) 196.0)
                             ((>= vw 860.0)  146.0)
                             (t 112.0)))
             (search-x (- keys-x util-gap search-w))
             ;; Center Segmented Category Bar
             (seg-pad 3.0)
             (seg-gap 2.0)
             (seg-item-w (if (>= vw 980.0) 74.0 64.0))
             (seg-n (length egfx-arcade--filters))
             (seg-w (+ (* 2.0 seg-pad) (* seg-n seg-item-w) (* (1- seg-n) seg-gap)))
             (seg-ideal (/ (- vw seg-w) 2.0))
             (seg-x (max (+ brand-end 18.0) (min (- search-x seg-w 16.0) seg-ideal))))
        ;; Geometric 2x2 Arcade Grid Emblem
        (push `(rrect :x ,bx :y ,by :w 22.0 :h 22.0 :radius 6
                      :fill "#132035" :stroke "#2b4266" :line-width 1.0)
              cmds)
        (push `(rrect :x ,(+ bx 5.5)  :y ,(+ by 5.5)  :w 4.5 :h 4.5 :radius 1.2 :fill "#60a5fa") cmds)
        (push `(rrect :x ,(+ bx 12.0) :y ,(+ by 5.5)  :w 4.5 :h 4.5 :radius 1.2 :fill "#93c5fd") cmds)
        (push `(rrect :x ,(+ bx 5.5)  :y ,(+ by 12.0) :w 4.5 :h 4.5 :radius 1.2 :fill "#93c5fd") cmds)
        (push `(rrect :x ,(+ bx 12.0) :y ,(+ by 12.0) :w 4.5 :h 4.5 :radius 1.2 :fill "#38bdf8") cmds)
        (push `(text :x ,(+ bx 31.0) :y ,mid-y :valign middle
                     :text ,brand-txt :color "#f8fafc" :size 15 :weight bold)
              cmds)
        ;; Segmented Filter Capsule (rendered when viewport has room)
        (when (<= (+ seg-x seg-w) (- search-x 8.0))
          (push `(rrect :x ,seg-x :y ,pill-y :w ,seg-w :h ,pill-h :radius 9
                        :fill "#080c14" :stroke "#1b2436" :line-width 1.0)
                cmds)
          (cl-loop for i from 0
                   for pair in egfx-arcade--filters do
                   (let* ((sym (car pair))
                          (lbl (or (egfx-game-t (cdr pair)) ""))
                          (cnt (or (cdr (assq sym counts)) 0))
                          (active (eq egfx-arcade--filter sym))
                          (hid (cons 'filter sym))
                          (hovered (and (not active) (equal egfx-arcade--hover-ui hid)))
                          (ix (+ seg-x seg-pad (* i (+ seg-item-w seg-gap))))
                          (iy (+ pill-y seg-pad))
                          (ih (- pill-h (* 2.0 seg-pad)))
                          (imy (+ iy (/ ih 2.0))))
                     (push (list hid ix iy seg-item-w ih) hits)
                     (when (or active hovered)
                       (push `(rrect :x ,ix :y ,iy :w ,seg-item-w :h ,ih :radius 6.5
                                     :fill ,(if active "#1e293b" "#131b2b")
                                     :stroke ,(if active "#334155" "#1c2638")
                                     :line-width 1.0)
                             cmds))
                     (push `(text :x ,(+ ix 11.0) :y ,imy :valign middle
                                  :text ,lbl
                                  :color ,(cond (active "#f8fafc")
                                                (hovered "#cbd5e1")
                                                (t "#7e8ea8"))
                                  :size 12
                                  :weight ,(if active 'bold 'normal))
                           cmds)
                     (push `(text :x ,(- (+ ix seg-item-w) 10.0) :y ,imy :valign middle
                                  :align right
                                  :text ,(number-to-string cnt)
                                  :color ,(cond (active "#94a3b8")
                                                (hovered "#64748b")
                                                (t "#4c5b73"))
                                  :size 11)
                           cmds))))
        ;; Interactive Search Pill + Magnifier Icon + '/' Keycap or Clear '×'
        (let* ((s-hov (eq egfx-arcade--hover-ui 'search))
               (c-hov (eq egfx-arcade--hover-ui 'search-clear))
               (icon-col (cond (has-query "#93c5fd") (s-hov "#94a3b8") (t "#64748b")))
               (cx (+ search-x 15.0))
               (cy (- mid-y 1.0))
               (badge-sz 20.0)
               (badge-x (- (+ search-x search-w) badge-sz 7.0))
               (badge-y (- mid-y (/ badge-sz 2.0))))
          (when has-query
            ;; Register clear button BEFORE search box so hit-testing picks it first
            (push (list 'search-clear badge-x badge-y badge-sz badge-sz) hits))
          (push (list 'search search-x pill-y search-w pill-h) hits)
          (push `(rrect :x ,search-x :y ,pill-y :w ,search-w :h ,pill-h :radius 8
                        :fill ,(cond (has-query "#131e30")
                                     (s-hov "#111827")
                                     (t "#080c14"))
                        :stroke ,(cond (has-query "#3b5278")
                                       (s-hov "#334155")
                                       (t "#1c2638"))
                        :line-width 1.0)
                cmds)
          (push `(circle :cx ,cx :cy ,cy :r 4.2 :stroke ,icon-col :line-width 1.4) cmds)
          (push `(line :x1 ,(+ cx 3.1) :y1 ,(+ cy 3.1)
                       :x2 ,(+ cx 6.2) :y2 ,(+ cy 6.2)
                       :stroke ,icon-col :line-width 1.4)
                cmds)
          (push `(text :x ,(+ search-x 28.0) :y ,mid-y :valign middle
                       :text ,(if has-query
                                  (egfx-arcade--truncate egfx-arcade--query
                                                         (max 6 (floor (/ (- search-w 62.0) 7.5))))
                                (egfx-game-t "Search games…" "搜索游戏…"))
                       :color ,(if has-query "#f8fafc" "#64748b")
                       :size 12)
                cmds)
          (if has-query
              (progn
                (push `(rrect :x ,badge-x :y ,badge-y :w ,badge-sz :h ,badge-sz :radius 5
                              :fill ,(if c-hov "#293750" "#1b263b"))
                      cmds)
                (push `(text :x ,(+ badge-x (/ badge-sz 2.0)) :y ,mid-y
                             :align center :valign middle
                             :text "×" :color "#cbd5e1" :size 13 :weight bold)
                      cmds))
            (push `(rrect :x ,badge-x :y ,badge-y :w ,badge-sz :h ,badge-sz :radius 5
                          :fill "#121a29" :stroke "#233044" :line-width 1.0)
                  cmds)
            (push `(text :x ,(+ badge-x (/ badge-sz 2.0)) :y ,mid-y
                         :align center :valign middle
                         :text "/" :color "#64748b" :size 11)
                  cmds)))
        ;; Utility Pill: Keys (按键)
        (let ((kh (eq egfx-arcade--hover-ui 'keys)))
          (push (list 'keys keys-x pill-y util-w pill-h) hits)
          (push `(rrect :x ,keys-x :y ,pill-y :w ,util-w :h ,pill-h :radius 8
                        :fill ,(if kh "#1a2538" "#121a28")
                        :stroke ,(if kh "#334155" "#1e293b")
                        :line-width 1.0)
                cmds)
          (push `(text :x ,(+ keys-x (/ util-w 2.0)) :y ,mid-y
                       :align center :valign middle
                       :text ,(egfx-game-t "Keys" "按键")
                       :color ,(if kh "#f8fafc" "#cbd5e1") :size 12)
                cmds))
        ;; Utility Pill: Hide / Mute All (隐藏)
        (let ((hh (eq egfx-arcade--hover-ui 'hide)))
          (push (list 'hide hide-x pill-y util-w pill-h) hits)
          (push `(rrect :x ,hide-x :y ,pill-y :w ,util-w :h ,pill-h :radius 8
                        :fill ,(if hh "#1a2538" "#121a28")
                        :stroke ,(if hh "#334155" "#1e293b")
                        :line-width 1.0)
                cmds)
          (push `(text :x ,(+ hide-x (/ util-w 2.0)) :y ,mid-y
                       :align center :valign middle
                       :text ,(egfx-game-t "Hide" "隐藏")
                       :color ,(if hh "#e2e8f0" "#94a3b8") :size 12)
                cmds)))
      ;; Clipped scrollable 16:9 cover gallery
      (push '(save) cmds)
      (push `(clip :x 0 :y ,top-h :w ,vw :h ,grid-h) cmds)
      (cl-loop for idx from 0 below n
               for g in items do
               (let* ((col (mod idx cols))
                      (row (/ idx cols))
                      (x (+ pad (* col (+ card-w gap))))
                      (y (- (+ top-h top-pad (* row (+ card-h gap))) egfx-arcade--scroll-y))
                      (selected (= idx sel))
                      (hovered (= idx egfx-arcade--hover-idx))
                      (accent (or (plist-get g :accent) "#38bdf8"))
                      (accent2 (or (plist-get g :accent2) "#0f172a"))
                      (cover (plist-get g :cover))
                      (title-max (max 14 (floor (/ (- card-w 34.0) 8.2))))
                      (title (egfx-arcade--truncate (plist-get g :title) title-max))
                      (genre (or (egfx-game-t (plist-get g :genre))
                                 (egfx-game-t "Game" "游戏")))
                      (inst (plist-get g :installed))
                      (st (egfx-arcade-game-stats (plist-get g :id)))
                      (fav (plist-get st :favorite))
                      (plays (plist-get st :plays))
                      (secs (plist-get st :seconds))
                      (fy (+ y img-pad img-h)))
                 (push (list idx x y card-w card-h) rects)
                 (when (and (> (+ y card-h) (- top-h 4.0)) (< y (+ top-h grid-h 4.0)))
                   ;; Card container with quiet elevation and cohesive selection ring
                   (push `(rrect :x ,x :y ,y :w ,card-w :h ,card-h :radius 10
                                 :fill ,(cond (selected "#161f30")
                                              (hovered  "#131b29")
                                              (t        "#101622"))
                                 :stroke ,(cond (selected "#cbd5e1")
                                                (hovered  "#334155")
                                                (t        "#1b2434"))
                                 :line-width ,(if selected 1.8 1.0))
                         cmds)
                   ;; 16:9 cover artwork framed with subtle hairline
                   (if (and (stringp cover)
                            (if (hash-table-p egfx-arcade--cover-ok)
                                (gethash cover egfx-arcade--cover-ok)
                              (file-readable-p cover)))
                       (progn
                         (push `(image :x ,(+ x img-pad) :y ,(+ y img-pad)
                                       :w ,img-w :h ,img-h :radius 6
                                       :file ,cover)
                               cmds)
                         (push `(rrect :x ,(+ x img-pad) :y ,(+ y img-pad)
                                       :w ,img-w :h ,img-h :radius 6
                                       :stroke "#243044" :line-width 1.0 :opacity 0.55)
                               cmds))
                     (push `(rrect :x ,(+ x img-pad) :y ,(+ y img-pad)
                                   :w ,img-w :h ,img-h :radius 6
                                   :fill ,accent2
                                   :gradient (:linear (,(+ x img-pad) ,(+ y img-pad)
                                                       ,(+ x img-pad img-w) ,(+ y img-pad img-h))
                                                      :to ,accent))
                           cmds))
                   ;; Footer Row 1: Crisp title + optional favorite star
                   (push `(text :x ,(+ x 12) :y ,(+ fy 10)
                                :text ,title
                                :color ,(if selected "#ffffff" "#e2e8f0")
                                :size 13 :weight bold)
                         cmds)
                   (when fav
                     (push `(text :x ,(- (+ x card-w) 22) :y ,(+ fy 10)
                                  :text "★" :color "#facc15" :size 12 :weight bold)
                           cmds))
                   ;; Footer Row 2: Quiet genre + meaningful status only
                   (let* ((meta-txt (cond
                                     ((not inst) (egfx-game-t "Install" "待下载"))
                                     (t (egfx-arcade--format-play-meta plays secs))))
                          (meta-col (if (not inst) "#f59e0b" "#5c6b82")))
                     (push `(text :x ,(+ x 12) :y ,(+ fy 33)
                                  :text ,(egfx-arcade--truncate genre (max 8 (floor (/ (- card-w 76.0) 6.5))))
                                  :color "#7e8ea8" :size 11)
                           cmds)
                     (when meta-txt
                       (push `(text :x ,(- (+ x card-w) 12) :y ,(+ fy 33)
                                    :text ,meta-txt
                                    :color ,meta-col :size 10 :align right)
                             cmds))))))
      (when (= n 0)
        (push `(text :x ,(/ vw 2.0) :y ,(+ top-h (/ grid-h 2.0) -10.0)
                     :text ,(egfx-game-t "No matching games" "没有匹配的游戏")
                     :color "#94a3b8" :size 14 :weight bold :align center)
              cmds)
        (push `(text :x ,(/ vw 2.0) :y ,(+ top-h (/ grid-h 2.0) 14.0)
                     :text ,(egfx-game-t
                             "Press a to show all, or / to clear search"
                             "按 a 返回全部列表，或按 / 清除搜索")
                     :color "#64748b" :size 11 :align center)
              cmds))
      (push '(restore) cmds)
      ;; Refined Bottom Inspector Dock
      (let* ((bar-y (- vh bar-h))
             (play-w 124.0)
             (play-h 38.0)
             (aux-w 104.0)
             (aux-h 38.0)
             (fav-w 38.0)
             (btn-gap 10.0)
             (play-x (- vw pad play-w))
             (play-y (+ bar-y (/ (- bar-h play-h) 2.0)))
             (play-my (+ play-y (/ play-h 2.0)))
             (aux-x (- play-x btn-gap aux-w))
             (aux-y play-y)
             (fav-x (- aux-x btn-gap fav-w))
             (fav-y play-y)
             (text-max-w (max 240.0 (- fav-x pad 24.0)))
             (text-chars (max 30 (floor (/ text-max-w 7.4)))))
        (push `(rect :x 0 :y ,bar-y :w ,vw :h ,bar-h :fill "#0e1420") cmds)
        (push `(rect :x 0 :y ,bar-y :w ,vw :h 1 :fill "#1d2738") cmds)
        (when sel-game
          (let* ((st (egfx-arcade-game-stats (plist-get sel-game :id)))
                 (plays (plist-get st :plays))
                 (secs (plist-get st :seconds))
                 (fav (plist-get st :favorite))
                 (inst (plist-get sel-game :installed))
                 (prof (plist-get sel-game :key-profile))
                 (title (plist-get sel-game :title))
                 (badge (or (egfx-game-t (plist-get sel-game :badge))
                            (egfx-game-t (plist-get sel-game :genre))
                            ""))
                 (play-meta (egfx-arcade--format-play-meta plays secs))
                 (meta (if play-meta
                           (if (string-empty-p badge)
                               play-meta
                             (concat badge "  ·  " play-meta))
                         badge))
                 (desc (or (egfx-game-t (plist-get sel-game :summary))
                           (egfx-game-t (plist-get sel-game :goal))
                           ""))
                 (ctrl (egfx-arcade--controls-hint sel-game))
                 (fav-hov (eq egfx-arcade--hover-ui 'fav))
                 (aux-hov (eq egfx-arcade--hover-ui 'aux))
                 (play-hov (eq egfx-arcade--hover-ui 'play))
                 (title-w (let ((m (ignore-errors (egfx-measure-text title :size 16 :weight 'bold))))
                            (if (and m (numberp (plist-get m :width)))
                                (float (plist-get m :width))
                              (* (float (string-width title)) 9.5)))))
            (push (list 'fav fav-x fav-y fav-w play-h) hits)
            (push (list 'aux aux-x aux-y aux-w aux-h) hits)
            (push (list 'play play-x play-y play-w play-h) hits)
            (push `(text :x ,pad :y ,(+ bar-y 16.0)
                         :text ,title
                         :color "#f8fafc" :size 16 :weight bold)
                  cmds)
            (push `(text :x ,(+ pad title-w 16.0) :y ,(+ bar-y 19.0)
                         :text ,meta
                         :color "#64748b" :size 11)
                  cmds)
            (push `(text :x ,pad :y ,(+ bar-y 45.0)
                         :text ,(egfx-arcade--truncate desc text-chars)
                         :color "#cbd5e1" :size 12)
                  cmds)
            (push `(text :x ,pad :y ,(+ bar-y 72.0)
                         :text ,(egfx-arcade--truncate ctrl (+ text-chars 8))
                         :color "#64748b" :size 11)
                  cmds)
            ;; Favorite Toggle Square Pill
            (push `(rrect :x ,fav-x :y ,fav-y :w ,fav-w :h ,play-h :radius 8
                          :fill ,(if fav-hov "#1d293e" "#161f30")
                          :stroke ,(cond (fav "#594b21") (fav-hov "#384966") (t "#293548"))
                          :line-width 1.0)
                  cmds)
            (push `(text :x ,(+ fav-x (/ fav-w 2.0)) :y ,play-my
                         :align center :valign middle
                         :text ,(if fav "★" "☆")
                         :color ,(if fav "#facc15" (if fav-hov "#e2e8f0" "#94a3b8"))
                         :size 15)
                  cmds)
            ;; Secondary Ghost Button: Keys / Guide
            (push `(rrect :x ,aux-x :y ,aux-y :w ,aux-w :h ,aux-h :radius 8
                          :fill ,(if aux-hov "#1d293e" "#161f30")
                          :stroke ,(if aux-hov "#3b4c68" "#293548")
                          :line-width 1.0)
                  cmds)
            (push `(text :x ,(+ aux-x (/ aux-w 2.0)) :y ,play-my
                         :align center :valign middle
                         :text ,(if prof
                                    (egfx-game-t "Keybindings" "按键设置")
                                  (egfx-game-t "Controls" "操作说明"))
                         :color ,(if aux-hov "#f8fafc" "#cbd5e1") :size 12)
                  cmds)
            ;; Primary High-Contrast Product CTA: Start / Install
            (push `(rrect :x ,play-x :y ,play-y :w ,play-w :h ,play-h :radius 8
                          :fill ,(if play-hov "#ffffff" "#f1f5f9"))
                  cmds)
            (push `(text :x ,(+ play-x (/ play-w 2.0)) :y ,play-my
                         :align center :valign middle
                         :text ,(if inst
                                    (egfx-game-t "Play" "开始游戏")
                                  (egfx-game-t "Install" "安装并运行"))
                         :color "#0b0f17" :size 13 :weight bold)
                  cmds))))
      (setq egfx-arcade--card-rects (nreverse rects)
            egfx-arcade--ui-hits (nreverse hits))
      (egfx-draw cv (nreverse cmds)))))

;; ---------------------------------------------------------------------------
;; Interaction, Hit-Testing & Gamepad Navigation
;; ---------------------------------------------------------------------------

(defun egfx-arcade--hit-ui (x y)
  "Return UI control id at canvas point (X, Y), or nil."
  (cl-loop for item in egfx-arcade--ui-hits
           for id = (nth 0 item)
           for rx = (nth 1 item)
           for ry = (nth 2 item)
           for rw = (nth 3 item)
           for rh = (nth 4 item)
           when (and (>= x rx) (<= x (+ rx rw))
                     (>= y ry) (<= y (+ ry rh)))
           return id))

(defun egfx-arcade--dispatch-ui-hit (id)
  "Invoke action associated with clickable GPU control ID."
  (pcase id
    (`(filter . ,sym)
     (egfx-arcade-set-filter sym))
    ('search-clear
     (egfx-arcade-search ""))
    ('search
     (call-interactively #'egfx-arcade-search))
    ('keys
     (egfx-arcade--open-keys))
    ('hide
     (egfx-arcade-boss-key))
    ('fav
     (egfx-arcade-favorite-selected))
    ('aux
     (let ((g (nth egfx-arcade--selected egfx-arcade--items)))
       (if (and g (plist-get g :key-profile))
           (egfx-arcade--open-keys)
         (egfx-arcade--show-selected-guide))))
    ('play
     (egfx-arcade-launch-selected))))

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

(defun egfx-arcade--refresh (&optional reload)
  "Recompute filtered manifest list and redraw the GPU cover-wall.
When RELOAD is non-nil (or the cache is empty), rescan `egfx-arcade-catalog'
from disk; otherwise reuse `egfx-arcade--cached-catalog' with zero disk I/O."
  (if (or reload (null egfx-arcade--cached-catalog))
      (egfx-arcade--rebuild-catalog)
    (setq egfx-arcade--cached-counts
          (egfx-arcade--compute-filter-counts egfx-arcade--cached-catalog)))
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
           :goal (or (egfx-game-t (plist-get game :goal))
                     (egfx-game-t (plist-get game :summary)))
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

(defun egfx-arcade--on-playtime-recorded (_game-id _elapsed)
  "Redraw visible `*egfx-arcade*' buffers when playtime metrics update."
  (dolist (buf (buffer-list))
    (when (and (buffer-live-p buf) (get-buffer-window buf t))
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-arcade-mode)
          (egfx-arcade--redraw))))))

(add-hook 'egfx-game-playtime-hook #'egfx-arcade--on-playtime-recorded t)

(defun egfx-arcade-set-filter (filter)
  "Set active category FILTER for the `egfx-arcade' cover-wall.
Valid values are `all', `offline', `webgame', `favorites', plus compatibility
filters `installed', `game', `retro', and `3d'."
  (interactive
   (list (intern (completing-read
                  (egfx-game-t "Arcade filter: " "选择分类筛选: ")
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
  (interactive
   (list (read-string
          (egfx-game-t "Search games (empty to clear): "
                       "搜索游戏（留空清除）: "))))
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
      (user-error "%s" (egfx-game-t "No game selected" "未选中任何游戏")))
    (let ((buf (current-buffer))
          (id (plist-get game :id))
          (fn (plist-get game :launch-fn)))
      (egfx-arcade-record-launch id)
      (unwind-protect
          (funcall fn)
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when (derived-mode-p 'egfx-arcade-mode)
              (egfx-arcade--rebuild-catalog)
              (setq egfx-arcade--items (egfx-arcade--filtered-items))
              (when (get-buffer-window buf t)
                (egfx-arcade--redraw)))))))))

(defun egfx-arcade-favorite-selected ()
  "Toggle favorite star on the currently selected game poster."
  (interactive)
  (egfx-arcade--ensure-buffer)
  (when-let* ((game (nth egfx-arcade--selected egfx-arcade--items)))
    (let ((fav (egfx-arcade-toggle-favorite (plist-get game :id))))
      (egfx-arcade--refresh)
      (message "egfx-arcade: %s %s"
               (plist-get game :title)
               (if fav
                   (egfx-game-t "added to favorites ★" "已加入收藏 ★")
                 (egfx-game-t "removed from favorites" "已取消收藏")))
      fav)))

(defun egfx-arcade-boss-key ()
  "Globally mute all audio, pause all active games, and switch back to code."
  (interactive)
  (let ((return-buf (and (derived-mode-p 'egfx-arcade-mode)
                         (buffer-live-p egfx-arcade--return-buf)
                         (with-current-buffer egfx-arcade--return-buf
                           (not (derived-mode-p 'egfx-arcade-mode)))
                         egfx-arcade--return-buf)))
    (dolist (buf (buffer-list))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when (derived-mode-p 'egfx-arcade-mode)
            (let ((wins (get-buffer-window-list buf nil t)))
              (if wins
                  (dolist (win wins)
                    (when (and (window-live-p win) (eq (window-buffer win) buf))
                      (with-selected-window win (bury-buffer))))
                (bury-buffer buf)))))))
    (let ((paused (egfx-game-shell-boss-key t)))
      (when (derived-mode-p 'egfx-arcade-mode)
        (if (and return-buf (buffer-live-p return-buf))
            (switch-to-buffer return-buf)
          (bury-buffer)))
      (message "%s"
               (format (egfx-game-t
                        "Muted audio and paused %d active game(s)"
                        "已静音并暂停 %d 个游戏")
                       paused))
      paused)))

(defun egfx-arcade--gamepad-back ()
  "Handle Gamepad East (B / Circle) back action inside `egfx-arcade'."
  (cond
   ((not (string-empty-p (string-trim (or egfx-arcade--query ""))))
    (egfx-arcade-search ""))
   ((not (eq egfx-arcade--filter 'all))
    (egfx-arcade-set-filter 'all))
   (t
    (quit-window))))

(defun egfx-arcade--handle-gamepad (buf ev)
  "Handle L0 native Gamepad button and left-stick events inside `egfx-arcade' BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when (derived-mode-p 'egfx-arcade-mode)
        (pcase (plist-get ev :type)
          ('gamepad-button-down
           (pcase (plist-get ev :button)
             ('dpad-left  (egfx-arcade-move -1))
             ('dpad-right (egfx-arcade-move 1))
             ('dpad-up    (egfx-arcade-move (- egfx-arcade--cols)))
             ('dpad-down  (egfx-arcade-move egfx-arcade--cols))
             ((or 'south 'start) (egfx-arcade-launch-selected))
             ('east       (egfx-arcade--gamepad-back))
             ('north      (egfx-arcade-favorite-selected))))
          ('gamepad-axis
           (let* ((axis (or (plist-get ev :axis)
                            (pcase (plist-get ev :code)
                              (0 'left-x)
                              (1 'left-y)
                              (_ nil))))
                  (val (float (or (plist-get ev :value) 0.0)))
                  (dir nil)
                  (delta 0))
             (cond
              ((eq axis 'left-x)
               (cond
                ((< val (- egfx-arcade--gp-axis-deadzone))
                 (setq dir 'left delta -1))
                ((> val egfx-arcade--gp-axis-deadzone)
                 (setq dir 'right delta 1))
                ((and (< (abs val) egfx-arcade--gp-axis-release)
                      (memq egfx-arcade--gp-axis-dir '(left right)))
                 (setq egfx-arcade--gp-axis-dir nil))))
              ((eq axis 'left-y)
               (cond
                ((< val (- egfx-arcade--gp-axis-deadzone))
                 (setq dir 'up delta (- egfx-arcade--cols)))
                ((> val egfx-arcade--gp-axis-deadzone)
                 (setq dir 'down delta egfx-arcade--cols))
                ((and (< (abs val) egfx-arcade--gp-axis-release)
                      (memq egfx-arcade--gp-axis-dir '(up down)))
                 (setq egfx-arcade--gp-axis-dir nil)))))
             (when dir
               (let ((now (float-time)))
                 (when (or (not (eq dir egfx-arcade--gp-axis-dir))
                           (>= (- now egfx-arcade--gp-axis-last-time)
                               egfx-arcade--gp-axis-cooldown))
                   (setq egfx-arcade--gp-axis-dir dir
                         egfx-arcade--gp-axis-last-time now)
                   (egfx-arcade-move delta)))))))))))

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
  "g"       (lambda () (interactive) (egfx-arcade--refresh t))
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
              header-line-format nil)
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
            egfx-arcade--cached-catalog nil
            egfx-arcade--cached-counts nil
            egfx-arcade--cover-ok nil
            egfx-arcade--selected 0
            egfx-arcade--scroll-y 0.0
            egfx-arcade--hover-idx -1
            egfx-arcade--hover-ui nil
            egfx-arcade--gp-axis-dir nil
            egfx-arcade--gp-axis-last-time 0.0
            egfx-arcade--canvas
            (egfx-canvas
             :in win
             :backend (if use-mock 'mock 'native-gpu)
             :fallback (if use-mock '(mock) '(ascii))
             :background "#0b0f17"
             :multi-window 'active-only
             :on-click (lambda (ev)
                         (when (buffer-live-p buf)
                           (with-current-buffer buf
                             (let* ((px (float (or (plist-get ev :x) -1)))
                                    (py (float (or (plist-get ev :y) -1)))
                                    (ui-hit (egfx-arcade--hit-ui px py)))
                               (if ui-hit
                                   (egfx-arcade--dispatch-ui-hit ui-hit)
                                 (let ((hit (egfx-arcade--hit-card px py)))
                                   (when (>= hit 0)
                                     (if (= hit egfx-arcade--selected)
                                         (egfx-arcade-launch-selected)
                                       (setq egfx-arcade--selected hit)
                                       (egfx-arcade--redraw)))))))))
             :on-hover (lambda (ev)
                         (when (buffer-live-p buf)
                           (with-current-buffer buf
                             (let* ((px (float (or (plist-get ev :x) -1)))
                                    (py (float (or (plist-get ev :y) -1)))
                                    (ui-hit (egfx-arcade--hit-ui px py))
                                    (card-hit (if ui-hit -1 (egfx-arcade--hit-card px py))))
                               (when (or (not (equal ui-hit egfx-arcade--hover-ui))
                                         (/= card-hit egfx-arcade--hover-idx))
                                 (setq egfx-arcade--hover-ui ui-hit
                                       egfx-arcade--hover-idx card-hit)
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
      (egfx-arcade--refresh t))
    buf))

(provide 'egfx-arcade-ui)
;;; egfx-arcade-ui.el ends here
