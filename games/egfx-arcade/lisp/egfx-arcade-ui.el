;;; egfx-arcade-ui.el --- Boutique GPU cover-wall launcher built on EGAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Curated GPU-rendered cover-wall game hub for Emacs built declaratively on
;; `egaf' (Emacs Graphical Application Framework: Flex/Grid layout +
;; incremental `egfx-scene-apply' retained GPU rendering + O(1) GPU group
;; scrolling + native OS cursors).
;; Displays real 16:9 HD gameplay cover art, a unified GPU top navigation bar,
;; a persistent bottom controls & gameplay preview dock synced live with
;; `egfx-keys', instant search, favorites, interactive keybinding customizer
;; (`K'), full controls drawer (`?'), keyboard/mouse/gamepad navigation,
;; 1-click install & launch, and a global Boss Key (`B').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egaf)
(require 'egfx-game)
(require 'egfx-arcade-store)
(require 'egfx-arcade-webgame)
(require 'egfx-arcade-manifest)

(defvar-local egfx-arcade--app nil)
(defvar-local egfx-arcade--canvas nil)
(defvar-local egfx-arcade--filter 'all)
(defvar-local egfx-arcade--query "")
(defvar-local egfx-arcade--cached-catalog nil)
(defvar-local egfx-arcade--cached-counts nil)
(defvar-local egfx-arcade--items nil)
(defvar-local egfx-arcade--selected 0)
(defvar-local egfx-arcade--cols 5)
(defvar-local egfx-arcade--gp-axis-dir nil)
(defvar-local egfx-arcade--gp-axis-last-time 0.0)
(defvar-local egfx-arcade--gp-trigger-mask 0)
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

(defconst egfx-arcade--style-overrides
  '(:bg "#0b0f17"
    :bg-subtle "#0d131f"
    :surface "#101622"
    :surface-2 "#161f30"
    :surface-hover "#141d2d"
    :surface-active "#1e293b"
    :border "#1b2434"
    :border-subtle "#1b2538"
    :border-strong "#334155")
  "Obsidian Arcade palette overrides passed to `egaf-mount'.")

;;;; Catalog Filtering & Bilingual Metadata Helpers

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
  "Reload `egfx-arcade-catalog' from disk and cache catalog and filter counts."
  (let ((cat (egfx-arcade-catalog)))
    (setq egfx-arcade--cached-catalog cat
          egfx-arcade--cached-counts (egfx-arcade--compute-filter-counts cat))
    cat))

(defun egfx-arcade--filter-counts ()
  "Return cached `(FILTER . COUNT)' alist for the current Arcade buffer."
  (or egfx-arcade--cached-counts
      (setq egfx-arcade--cached-counts
            (egfx-arcade--compute-filter-counts
             (or egfx-arcade--cached-catalog (egfx-arcade--rebuild-catalog))))))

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

;;;; Declarative EGAF View Components

(defun egfx-arcade--render-brand ()
  "Render geometric 2x2 Arcade emblem + title."
  (egaf-hstack :key 'brand :gap 10.0 :align 'center
    (egaf-zstack :width 22.0 :height 22.0 :radius 6.0
                 :bg "#132035" :border "#2b4266" :border-width 1.0
      (egaf-box :position 'absolute :left 5.5  :top 5.5  :width 4.5 :height 4.5 :radius 1.2 :bg "#60a5fa")
      (egaf-box :position 'absolute :left 12.0 :top 5.5  :width 4.5 :height 4.5 :radius 1.2 :bg "#93c5fd")
      (egaf-box :position 'absolute :left 5.5  :top 12.0 :width 4.5 :height 4.5 :radius 1.2 :bg "#93c5fd")
      (egaf-box :position 'absolute :left 12.0 :top 12.0 :width 4.5 :height 4.5 :radius 1.2 :bg "#38bdf8"))
    (egaf-text "EGFX ARCADE" :size 15.0 :weight 'bold :color "#f8fafc" :ellipsis nil)))

(defun egfx-arcade--render-topbar (style vw)
  "Render unified 62px GPU top navigation bar for viewport width VW."
  (let* ((counts (egfx-arcade--filter-counts))
         (seg-items (mapcar (lambda (pair)
                              (let ((sym (car pair)))
                                (list sym
                                      (or (egfx-game-t (cdr pair)) "")
                                      (or (cdr (assq sym counts)) 0))))
                            egfx-arcade--filters))
         (pad-x (if (>= vw 620.0) 28 16))
         (btn-w (if (>= vw 860.0) 58.0 52.0))
         (search-w (cond ((>= vw 1120.0) 196.0)
                         ((>= vw 860.0)  146.0)
                         ((>= vw 620.0)  112.0)
                         (t 96.0)))
         (seg-w (if (>= vw 980.0) 74.0 64.0)))
    (egaf-hstack :key 'topbar :width 'fill :height 62.0 :padding (list 0 pad-x)
                 :align 'center :justify 'between
                 :bg (egaf-style-get style :bg-subtle) :z 20
      (egfx-arcade--render-brand)
      (when (>= vw 800.0)
        (egaf-ui-segmented seg-items egfx-arcade--filter
                        :key 'filter-seg :item-width seg-w :height 34.0
                        :on-change (lambda (sym) (egfx-arcade-set-filter sym))))
      (egaf-hstack :gap 8.0 :align 'center
        (egaf-ui-search-bar
         egfx-arcade--query
         :key 'search-bar :id 'arcade-search :width search-w :height 34.0
         :placeholder (egfx-game-t "Search games…" "搜索游戏…")
         :on-search (lambda (_ev) (call-interactively #'egfx-arcade-search))
         :on-clear (lambda (_ev) (egfx-arcade-search "")))
        (egaf-ui-button (egfx-game-t "Keys" "按键")
                     :key 'btn-keys :id 'arcade-keys :variant 'secondary
                     :width btn-w :focusable nil
                     :on-click (lambda (_ev) (egfx-arcade--open-keys)))
        (egaf-ui-button (egfx-game-t "Hide" "隐藏")
                     :key 'btn-hide :id 'arcade-hide :variant 'secondary
                     :width btn-w :focusable nil
                     :on-click (lambda (_ev) (egfx-arcade-boss-key)))
        (egaf-ui-button (egfx-game-t "Quit" "退出")
                     :key 'btn-quit :id 'arcade-quit :variant 'secondary
                     :width btn-w :focusable nil
                     :on-click (lambda (_ev) (egfx-arcade-quit)))))))

(defun egfx-arcade--render-card (g idx selected)
  "Render one responsive 16:9 game poster card for manifest G at IDX."
  (let* ((gid (plist-get g :id))
         (title (or (plist-get g :title) ""))
         (genre (or (egfx-game-t (plist-get g :genre))
                    (egfx-game-t "Game" "游戏")))
         (accent (or (plist-get g :accent) "#38bdf8"))
         (accent2 (or (plist-get g :accent2) "#0f172a"))
         (cover (plist-get g :cover))
         (inst (plist-get g :installed))
         (is-demo (plist-get g :demo))
         (st (egfx-arcade-game-stats gid))
         (fav (plist-get st :favorite))
         (play-meta (egfx-arcade--format-play-meta (plist-get st :plays)
                                                   (plist-get st :seconds)))
         (meta-txt (cond
                    ((not inst) (egfx-game-t "Install" "待下载"))
                    ((and is-demo play-meta)
                     (concat (egfx-game-t "Demo" "试玩") " · " play-meta))
                    (is-demo (egfx-game-t "Web Demo" "网页试玩"))
                    (t play-meta)))
         (meta-col (cond
                    ((not inst) "#f59e0b")
                    (is-demo "#7dd3fc")
                    (t "#5c6b82")))
         (card-idx idx))
    (egaf-ui-card
     :key (format "card-%s" gid) :id (cons 'card idx)
     :selected selected :padding 6.0 :gap 0.0 :radius 10.0
     :on-click (lambda (_ev)
                 (if (= card-idx egfx-arcade--selected)
                     (egfx-arcade-launch-selected)
                   (setq egfx-arcade--selected card-idx)
                   (egfx-arcade--redraw)))
     :on-double-click (lambda (_ev)
                        (setq egfx-arcade--selected card-idx)
                        (egfx-arcade-launch-selected))
     ;; 16:9 HD Cover Artwork with subtle hairline frame & gradient fallback
     (egaf-image cover :key (format "cov-%s" gid)
                 :width 'fill :aspect-ratio (/ 16.0 9.0) :radius 6.0
                 :border "#243044" :border-width 1.0 :border-opacity 0.55
                 :fallback-bg accent2 :fallback-gradient accent)
     ;; Crisp 2-row Card Footer
     (egaf-vstack :width 'fill :height 58.0 :padding '(10 6 8 6) :gap 6.0 :justify 'center
       (egaf-hstack :width 'fill :gap 6.0 :align 'center
         (egaf-text title :flex 1.0 :size 13.0 :weight 'bold
                    :color (if selected "#ffffff" "#e2e8f0") :ellipsis t)
         (when fav
           (egaf-text "★" :size 12.0 :weight 'bold :color "#facc15" :ellipsis nil)))
       (egaf-hstack :width 'fill :gap 8.0 :align 'center
         (egaf-text genre :flex 1.0 :size 11.0 :color "#7e8ea8" :ellipsis t)
         (when meta-txt
           (egaf-text meta-txt :size 10.0 :color meta-col :align 'right :ellipsis nil)))))))

(defun egfx-arcade--render-gallery (items sel)
  "Render clipped scrollable 16:9 cover grid or empty state."
  (egaf-scroll :key 'arcade-scroll :id 'arcade-scroll :scroll-id 'arcade-scroll
               :flex 1.0 :width 'fill :padding '(24 28) :center-if-fits t
    (if (null items)
        (egaf-ui-empty-state
         (egfx-game-t "No matching games" "没有匹配的游戏")
         :key 'empty-arcade :icon 'search
         :subtitle (egfx-game-t
                    "Press a to show all, or / to clear search"
                    "按 a 返回全部列表，或按 / 清除搜索")
         :action (egaf-ui-button (egfx-game-t "Show All Games" "显示全部游戏")
                              :variant 'secondary
                              :on-click (lambda (_ev)
                                          (setq egfx-arcade--query "")
                                          (egfx-arcade-set-filter 'all))))
      (egaf-grid :key 'arcade-grid :id 'arcade-grid :width 'fill :gap 18.0
                 :columns-fn (lambda (w)
                               (cond ((>= w 1140.0) 5)
                                     ((>= w 860.0)  4)
                                     ((>= w 620.0)  3)
                                     (t 2)))
        (cl-loop for idx from 0
                 for g in items
                 collect (egfx-arcade--render-card g idx (= idx sel)))))))

(defun egfx-arcade--render-dock (sel-game)
  "Render persistent 104px bottom inspector & live controls preview dock."
  (egaf-hstack :key 'bottom-dock :width 'fill :height 104.0 :padding '(0 28)
               :gap 20.0 :align 'center :justify 'between
               :bg "#0e1420" :z 20
    (if (not sel-game)
        (egaf-spacer)
      (let* ((st (egfx-arcade-game-stats (plist-get sel-game :id)))
             (fav (plist-get st :favorite))
             (inst (plist-get sel-game :installed))
             (is-demo (plist-get sel-game :demo))
             (prof (plist-get sel-game :key-profile))
             (title (or (plist-get sel-game :title) ""))
             (badge (or (egfx-game-t (plist-get sel-game :badge))
                        (egfx-game-t (plist-get sel-game :genre))
                        ""))
             (play-meta (egfx-arcade--format-play-meta (plist-get st :plays)
                                                       (plist-get st :seconds)))
             (meta (if play-meta
                       (if (string-empty-p badge) play-meta
                         (concat badge "  ·  " play-meta))
                     badge))
             (desc (or (egfx-game-t (plist-get sel-game :summary))
                       (egfx-game-t (plist-get sel-game :goal))
                       ""))
             (ctrl (egfx-arcade--controls-hint sel-game)))
        (list
         ;; Left Metadata & Live Controls Preview
         (egaf-vstack :key 'dock-meta :flex 1.0 :gap 6.0 :justify 'center
           (egaf-hstack :width 'fill :gap 14.0 :align 'center
             (egaf-text title :size 16.0 :weight 'bold :color "#f8fafc" :ellipsis nil)
             (egaf-text meta :flex 1.0 :size 11.0 :color "#64748b" :ellipsis t))
           (egaf-text desc :size 12.0 :color "#cbd5e1" :ellipsis t)
           (egaf-text ctrl :size 11.0 :color "#64748b" :ellipsis t))
         ;; Right Action Buttons: Favorite + Keybindings/Controls + Primary CTA
         (egaf-hstack :key 'dock-actions :gap 10.0 :align 'center
           (egaf-ui-icon-button
            (if fav 'star-filled 'star)
            :key 'dock-fav :id 'arcade-fav :size 38.0
            :active fav :active-color "#facc15" :focusable nil
            :on-click (lambda (_ev) (egfx-arcade-favorite-selected)))
           (egaf-ui-button
            (if prof
                (egfx-game-t "Keybindings" "按键设置")
              (egfx-game-t "Controls" "操作说明"))
            :key 'dock-aux :id 'arcade-aux :variant 'secondary
            :width 104.0 :size 'lg :focusable nil
            :on-click (lambda (_ev)
                        (if prof
                            (egfx-arcade--open-keys)
                          (egfx-arcade--show-selected-guide))))
           (egaf-ui-button
            (cond
             ((not inst) (egfx-game-t "Install" "安装并运行"))
             (is-demo (egfx-game-t "Play Demo" "打开试玩"))
             (t (egfx-game-t "Play" "开始游戏")))
            :key 'dock-play :id 'arcade-play :variant 'cta
            :width 124.0 :size 'lg :focusable nil
            :on-click (lambda (_ev) (egfx-arcade-launch-selected)))))))))

(defun egfx-arcade--render-root (_app style vw _vh)
  "Root declarative `egaf' render function for `*egfx-arcade*'."
  (let* ((items egfx-arcade--items)
         (n (length items))
         (sel (if (> n 0) (max 0 (min (1- n) egfx-arcade--selected)) -1))
         (sel-game (and (>= sel 0) (nth sel items))))
    (setq egfx-arcade--selected (max 0 sel))
    (egaf-vstack :key 'arcade-root :width 'fill :height 'fill
                 :bg (egaf-style-get style :bg)
      (egfx-arcade--render-topbar style vw)
      (egaf-divider :color "#1b2538")
      (egfx-arcade--render-gallery items sel)
      (egaf-divider :color "#1d2738")
      (egfx-arcade--render-dock sel-game))))

(defun egfx-arcade--redraw ()
  "Reconcile the retained `egaf' scene and sync responsive grid column count."
  (when (and egfx-arcade--app (egaf-live-p egfx-arcade--app))
    (egaf-refresh egfx-arcade--app)
    (let ((cols (egaf-layout-cols egfx-arcade--app 'arcade-grid)))
      (when (and (integerp cols) (> cols 0))
        (setq egfx-arcade--cols cols)))))

(defun egfx-arcade--refresh (&optional reload)
  "Recompute filtered manifest list and update the retained GPU cover-wall.
When RELOAD is non-nil (or the cache is empty), rescan `egfx-arcade-catalog'
from disk; otherwise reuse `egfx-arcade--cached-catalog' with zero disk I/O."
  (if (or reload (null egfx-arcade--cached-catalog))
      (egfx-arcade--rebuild-catalog)
    (setq egfx-arcade--cached-counts
          (egfx-arcade--compute-filter-counts egfx-arcade--cached-catalog)))
  (setq egfx-arcade--items (egfx-arcade--filtered-items))
  (force-mode-line-update)
  (egfx-arcade--redraw))

;;;; Interactive Actions, Hooks & Gamepad Navigation

(defun egfx-arcade--open-keys ()
  "Open centered `egfx-game-keys-customize' pre-focused on selected profile."
  (let* ((game (and (derived-mode-p 'egfx-arcade-mode)
                    (nth egfx-arcade--selected egfx-arcade--items)))
         (prof (or (and game (plist-get game :key-profile)) 'game)))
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
           :gamepad (if (egfx-game-gamepad-nintendo-p)
                        (egfx-game-t
                         "Stick/D-Pad Move · L/R Tabs · A/+ Play · B Back · X Fav · Home/-++ Menu"
                         "摇杆/方向 选游戏 · L/R 切分类 · A/+ 启动 · B 返回 · X 收藏 · Home/-++ 游戏菜单")
                      (egfx-game-t
                       "Stick/D-Pad Move · L/R Tabs · South/+ Play · East Back · North Fav · Home/-++ Menu"
                       "摇杆/方向 选游戏 · L/R 切分类 · 下键/+ 启动 · 右键 返回 · 上键 收藏 · Home/-++ 游戏菜单"))
           :key-profile (plist-get game :key-profile)
           :hide-hub t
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
        egfx-arcade--selected 0)
  (when (and egfx-arcade--app (egaf-live-p egfx-arcade--app))
    (egaf-scroll-to egfx-arcade--app 'arcade-scroll 0.0 nil))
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
        egfx-arcade--selected 0)
  (when (and egfx-arcade--app (egaf-live-p egfx-arcade--app))
    (egaf-scroll-to egfx-arcade--app 'arcade-scroll 0.0 nil))
  (egfx-arcade--refresh)
  egfx-arcade--query)

(defun egfx-arcade-move (delta)
  "Move selected poster cursor by DELTA cards and scroll into view."
  (egfx-arcade--ensure-buffer)
  (let ((n (length egfx-arcade--items)))
    (when (> n 0)
      (setq egfx-arcade--selected (max 0 (min (1- n) (+ egfx-arcade--selected delta))))
      (egfx-arcade--redraw)
      (when (and egfx-arcade--app (egaf-live-p egfx-arcade--app))
        (egaf-scroll-into-view egfx-arcade--app 'arcade-scroll
                               (cons 'card egfx-arcade--selected) 20.0 t))))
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
      ;; Cleanly close any previously left-open game session so two games never
      ;; compete for audio or background threads simultaneously.
      (dolist (sess (egfx-game-shell-active-sessions))
        (let ((sbuf (plist-get sess :buffer)))
          (when (and (buffer-live-p sbuf) (not (eq sbuf buf)))
            (kill-buffer sbuf))))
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

(defun egfx-arcade-quit ()
  "Close all active games and `*egfx-arcade*', returning to previous buffer."
  (interactive)
  (when (fboundp 'egfx-game-guide-hide)
    (ignore-errors (egfx-game-guide-hide)))
  (dolist (sess (egfx-game-shell-active-sessions))
    (let ((sbuf (plist-get sess :buffer)))
      (when (buffer-live-p sbuf)
        (kill-buffer sbuf))))
  (when (fboundp 'egfx-audio-stop-all)
    (ignore-errors (egfx-audio-stop-all)))
  (let* ((arcade-buf (or (and (derived-mode-p 'egfx-arcade-mode)
                              (current-buffer))
                         (get-buffer "*egfx-arcade*")))
         (return-buf (and arcade-buf
                          (buffer-live-p arcade-buf)
                          (with-current-buffer arcade-buf
                            (and (buffer-live-p egfx-arcade--return-buf)
                                 (not (eq egfx-arcade--return-buf arcade-buf))
                                 egfx-arcade--return-buf)))))
    (when (and arcade-buf (buffer-live-p arcade-buf))
      (kill-buffer arcade-buf))
    (when (and return-buf (buffer-live-p return-buf))
      (switch-to-buffer return-buf))
    t))

(defun egfx-arcade--cycle-filter (delta)
  "Cycle active Arcade category tab by DELTA (+1 next, -1 previous)."
  (let* ((tabs (mapcar #'car egfx-arcade--filters))
         (n (length tabs))
         (cur (or (cl-position egfx-arcade--filter tabs) 0))
         (next (nth (mod (+ cur delta) n) tabs)))
    (egfx-arcade-set-filter next)))

(defun egfx-arcade--gamepad-back ()
  "Handle Gamepad back action (Switch B / Xbox East) inside `egfx-arcade'."
  (cond
   ((not (string-empty-p (string-trim (or egfx-arcade--query ""))))
    (egfx-arcade-search ""))
   ((not (eq egfx-arcade--filter 'all))
    (egfx-arcade-set-filter 'all))
   (t
    (egfx-arcade-quit))))

(defun egfx-arcade--handle-gamepad (buf ev)
  "Handle L0 native Gamepad button and left-stick events inside `egfx-arcade' BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when (derived-mode-p 'egfx-arcade-mode)
        (if (and (fboundp 'egfx-game-guide-visible-p)
                 (egfx-game-guide-visible-p))
            (egfx-game-guide-handle-gamepad ev)
          (pcase (plist-get ev :type)
            ('gamepad-disconnected
             (setq egfx-arcade--gp-trigger-mask 0
                   egfx-arcade--gp-axis-dir nil))
            ('gamepad-button-up
             (pcase (plist-get ev :button)
               ('l2 (setq egfx-arcade--gp-trigger-mask
                          (logand egfx-arcade--gp-trigger-mask (lognot 1))))
               ('r2 (setq egfx-arcade--gp-trigger-mask
                          (logand egfx-arcade--gp-trigger-mask (lognot 2))))))
            ('gamepad-button-down
             (pcase (egfx-game-gamepad-ui-role (plist-get ev :button) (plist-get ev :pad))
               ('dpad-left  (egfx-arcade-move -1))
               ('dpad-right (egfx-arcade-move 1))
               ('dpad-up    (egfx-arcade-move (- egfx-arcade--cols)))
               ('dpad-down  (egfx-arcade-move egfx-arcade--cols))
               ('l1         (egfx-arcade--cycle-filter -1))
               ('r1         (egfx-arcade--cycle-filter 1))
               ('l2
                (setq egfx-arcade--gp-trigger-mask (logior egfx-arcade--gp-trigger-mask 1))
                (when (= egfx-arcade--gp-trigger-mask 3)
                  (setq egfx-arcade--gp-trigger-mask 0)
                  (egfx-arcade-boss-key)))
               ('r2
                (setq egfx-arcade--gp-trigger-mask (logior egfx-arcade--gp-trigger-mask 2))
                (when (= egfx-arcade--gp-trigger-mask 3)
                  (setq egfx-arcade--gp-trigger-mask 0)
                  (egfx-arcade-boss-key)))
               ((or 'confirm 'start) (egfx-arcade-launch-selected))
               ('back       (egfx-arcade--gamepad-back))
               ('north      (egfx-arcade-favorite-selected))
               ((or 'west 'select) (egfx-arcade--show-selected-guide))))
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
                     (egfx-arcade-move delta))))))))))))

(defun egfx-arcade--cleanup-buffer ()
  "Unmount `egaf' app and close GPU canvas when `egfx-arcade' buffer dies."
  (when egfx-arcade--app
    (ignore-errors (egaf-unmount egfx-arcade--app)))
  (setq egfx-arcade--app nil
        egfx-arcade--canvas nil))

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
  "<up>"     (lambda () (interactive) (egfx-arcade-move (- egfx-arcade--cols)))
  "k"        (lambda () (interactive) (egfx-arcade-move (- egfx-arcade--cols)))
  "<escape>" (lambda ()
               (interactive)
               (if (and (fboundp 'egfx-game-guide-visible-p)
                        (egfx-game-guide-visible-p))
                   (egfx-game-guide-hide)
                 (egfx-arcade-quit)))
  "q"        #'egfx-arcade-quit
  "Q"        #'egfx-arcade-quit)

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
         (existing (get-buffer "*egfx-arcade*"))
         (reentering (and existing
                          (buffer-live-p existing)
                          (with-current-buffer existing
                            (derived-mode-p 'egfx-arcade-mode))))
         (buf (or existing (get-buffer-create "*egfx-arcade*")))
         (saved-ret (and reentering
                         (buffer-local-value 'egfx-arcade--return-buf buf)))
         (saved-flt (if reentering
                        (buffer-local-value 'egfx-arcade--filter buf)
                      'all))
         (saved-q (if reentering
                      (buffer-local-value 'egfx-arcade--query buf)
                    ""))
         (saved-sel (if reentering
                        (buffer-local-value 'egfx-arcade--selected buf)
                      0))
         (valid-prev (and (buffer-live-p prev)
                          (not (eq prev buf))
                          (not (string-match-p "\\`\\s-*\\*egfx-"
                                               (buffer-name prev)))
                          prev))
         (win (progn (pop-to-buffer-same-window buf) (selected-window)))
         (use-mock (eq egfx-default-backend 'mock)))
    (with-current-buffer buf
      (when egfx-arcade--app
        (egaf-unmount egfx-arcade--app))
      (egfx-arcade-mode)
      (setq egfx-arcade--return-buf (or valid-prev
                                        (and (buffer-live-p saved-ret) saved-ret))
            egfx-arcade--filter (or saved-flt 'all)
            egfx-arcade--query (or saved-q "")
            egfx-arcade--cached-catalog nil
            egfx-arcade--cached-counts nil
            egfx-arcade--selected (max 0 (or saved-sel 0))
            egfx-arcade--gp-axis-dir nil
            egfx-arcade--gp-axis-last-time 0.0
            egfx-arcade--gp-trigger-mask 0)
      (egfx-arcade--rebuild-catalog)
      (setq egfx-arcade--items (egfx-arcade--filtered-items))
      (when (> (length egfx-arcade--items) 0)
        (setq egfx-arcade--selected
              (max 0 (min (1- (length egfx-arcade--items))
                          egfx-arcade--selected))))
      (setq egfx-arcade--app
            (egaf-mount
             :buffer buf
             :window win
             :render #'egfx-arcade--render-root
             :palette 'dark
             :aesthetic 'modern
             :style-overrides egfx-arcade--style-overrides
             :backend (if use-mock 'mock 'native-gpu)
             :fallback (if use-mock '(mock) '(ascii))
             :width 1200 :height 720
             :multi-window 'active-only
             :on-gamepad (lambda (ev) (egfx-arcade--handle-gamepad buf ev)))
            egfx-arcade--canvas (egaf-canvas-of egfx-arcade--app))
      (let ((cols (egaf-layout-cols egfx-arcade--app 'arcade-grid)))
        (when (and (integerp cols) (> cols 0))
          (setq egfx-arcade--cols cols)))
      (when (and reentering (> egfx-arcade--selected 0)
                 egfx-arcade--app (egaf-live-p egfx-arcade--app))
        (ignore-errors
          (egaf-scroll-into-view egfx-arcade--app 'arcade-scroll
                                 (cons 'card egfx-arcade--selected) 20.0 nil))))
    buf))

(provide 'egfx-arcade-ui)
;;; egfx-arcade-ui.el ends here
