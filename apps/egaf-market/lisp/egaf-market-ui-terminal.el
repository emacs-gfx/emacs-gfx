;;; egaf-market-ui-terminal.el --- Global pulse tape, toolbar, watchlist, F5 order book & chart cockpit -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal UI module for `egaf-market': Global pulse tape, toolbar, watchlist, F5 order book & chart cockpit.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egaf-market-api)
(require 'egaf-market-ui-core)
(require 'egaf-market-chart)
(require 'egaf-market-ui-ai)
(require 'egaf-market-ui-modals)

(declare-function egaf-market-dom-format-watch "egaf-market-dom" (row idx))
(declare-function egaf-market-dom-commit-watch "egaf-market-dom" (app diff &optional rollback))
(declare-function egaf-market-open-note "egaf-market-emacs" (&optional symbol date-anchor))
(declare-function egaf-market-export-report "egaf-market-emacs" (&optional buffer))
(declare-function egaf-market-ui-open-breadth-popover "egaf-market-ui-modals" (app))

;;;; Shared Chrome: Top Global Pulse Tape & Research-First Toolbar

(defvar egaf-market-ui--measure-cache (make-hash-table :test #'equal :size 512)
  "Memoized `(TEXT SIZE FONT WEIGHT)' -> exact rendered dp width cache.")

(defun egaf-market-ui--text-est-w (text &optional font-size font weight)
  "Return exact rendered dp width of TEXT at FONT-SIZE, FONT, and WEIGHT.
Delegates directly to `egfx-measure-text' (identical to `egaf-layout' in both
native GPU and `'mock' modes) with memoization."
  (let ((s (or text "")))
    (if (string-empty-p s)
        0.0
      (let* ((fsz (float (or font-size 10.5)))
             (wt (or weight 'normal))
             (k (list egfx-default-backend s fsz font wt)))
        (or (gethash k egaf-market-ui--measure-cache)
            (let* ((measured
                    (and (fboundp 'egfx-measure-text)
                         (plist-get (ignore-errors
                                      (egfx-measure-text
                                       s :size fsz :font font :weight wt))
                                    :width)))
                   (w (if (and (numberp measured) (> measured 0.0))
                          (+ (float measured) 0.5)
                        (let ((tw 0.0))
                          (dolist (ch (string-to-list s))
                            (setq tw (+ tw (if (> ch 127)
                                               (* fsz 1.0)
                                             (* fsz 0.60)))))
                          tw))))
              (when (> (hash-table-count egaf-market-ui--measure-cache) 1024)
                (clrhash egaf-market-ui--measure-cache))
              (puthash k w egaf-market-ui--measure-cache)
              w))))))

(defun egaf-market-ui--pulse-item-w (bm tight-p &optional st)
  "Return exact rendered dp width of a single benchmark tape item BM."
  (let* ((sym (or (plist-get bm :symbol) ""))
         (nm (replace-regexp-in-string "指数\\'" "" (or (plist-get bm :name) sym)))
         (px-s (egaf-market-ui--fmt-price (plist-get bm :last)))
         (pct-s (egaf-market-ui--fmt-pct (plist-get bm :change_pct)))
         (sfont (and st (egaf-style-get st :font-sans)))
         (nfont (and st (egaf-market-ui--num-font st)))
         (fsz (if tight-p 10.5 11.0))
         (pfsz (if tight-p 10.0 10.5))
         (pad-x (if tight-p 4.0 7.0))
         (igap (if tight-p 3.0 4.5)))
    (+ (egaf-market-ui--text-est-w nm fsz sfont 'medium)
       (egaf-market-ui--text-est-w px-s fsz nfont 'bold)
       (egaf-market-ui--text-est-w pct-s pfsz nfont 'normal)
       (* 2.0 igap) (* 2.0 pad-x) 2.0)))

(defun egaf-market-ui--pack-pulse-items (bms avail-w tight-p &optional st)
  "Pack BMS into (VISIBLE . OVERFLOW) within AVAIL-W pixels."
  (let* ((gap (if tight-p 2.0 4.0))
         (ws (mapcar (lambda (bm) (egaf-market-ui--pulse-item-w bm tight-p st)) bms))
         (tot (+ (apply #'+ 0.0 ws) (* gap (max 0 (1- (length bms)))))))
    (if (<= tot avail-w)
        (cons bms nil)
      (let ((budget (- avail-w (+ 28.0 gap)))
            (used 0.0)
            (vis nil)
            (ovf nil))
        (cl-loop for bm in bms
                 for w in ws
                 for need = (if vis (+ gap w) w)
                 do (if (or (null vis) (<= (+ used need) budget))
                        (progn
                          (setq used (+ used need))
                          (push bm vis))
                      (push bm ovf)))
        (cons (nreverse vis) (nreverse ovf))))))

(defun egaf-market-ui--render-pulse-tape (app st vw &optional at-bottom)
  "Render 30px adaptive global benchmark tape + A-share breadth thermometer."
  (let* ((bms (egaf-get app :benchmarks))
         (show-br (egaf-get app :show-breadth t))
         (nfont (egaf-market-ui--num-font st))
         (breadth (egaf-get app :breadth))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (up-n (or (plist-get breadth :up) 0))
         (dn-n (or (plist-get breadth :down) 0))
         (fl-n (or (plist-get breadth :flat) 0))
         (tot (max 1 (+ up-n dn-n fl-n)))
         (turn-yi (or (plist-get breadth :turnover_yi) 0))
         (d-yi (plist-get breadth :turnover_delta_yi))
         (d-txt (plist-get breadth :turnover_delta_text))
         (has-delta (and (numberp d-yi)
                         (stringp d-txt)
                         (not (string-empty-p d-txt))))
         (has-br (and show-br (> (+ up-n dn-n) 0)))
         ;; Adaptive breadth density (no abrupt dead-space cliffs at half-screen)
         (br-mode (cond ((not has-br) nil)
                        ((and (>= vw 960.0) (> turn-yi 0) has-delta) 'full)
                        ((and (>= vw 780.0) (> turn-yi 0)) 'turn)
                        ((>= vw 500.0) 'compact)
                        (t nil)))
         (br-bar-w (if (eq br-mode 'compact) 26.0 44.0))
         (br-est-w
          (if (null br-mode)
              0.0
            (+ 18.0 br-bar-w 2.0
               (egaf-market-ui--text-est-w (format "▲%d" up-n) 10.5 nfont)
               (egaf-market-ui--text-est-w (format "▼%d" dn-n) 10.5 nfont)
               (if (memq br-mode '(turn full))
                   (+ 6.0
                      (egaf-market-ui--text-est-w (format "两市 %d亿" (round turn-yi)) 10.5 nfont))
                 0.0)
               (if (eq br-mode 'full)
                   (+ 3.5 (egaf-market-ui--text-est-w d-txt 10.0 nfont 'bold))
                 0.0))))
         ;; Keep a clean separation between benchmark strip and breadth bar
         (min-sep (if (> br-est-w 0.0) 20.0 0.0))
         (avail-norm (- (float vw) 20.0 br-est-w min-sep))
         (avail-tight (- (float vw) 16.0 br-est-w (if (> br-est-w 0.0) 8.0 0.0)))
         (pack-norm (egaf-market-ui--pack-pulse-items bms avail-norm nil st))
         (pack-tight (egaf-market-ui--pack-pulse-items bms avail-tight t st))
         ;; Use tighter spacing automatically whenever it fits more benchmarks cleanly
         (tight-bm (and (cdr pack-norm)
                        (> (length (car pack-tight)) (length (car pack-norm)))))
         (base-pack (if tight-bm pack-tight pack-norm))
         (has-overflow (not (null (cdr base-pack))))
         (bm-count (length bms))
         (scroll-idx (if has-overflow
                         (min (max 0 (1- bm-count))
                              (max 0 (or (egaf-get app :bm-scroll-idx 0) 0)))
                       0))
         (rotated-bms (if (and has-overflow (> scroll-idx 0))
                          (append (nthcdr scroll-idx bms) (seq-take bms scroll-idx))
                        bms))
         (pack (if (and has-overflow (> scroll-idx 0))
                   (egaf-market-ui--pack-pulse-items
                    rotated-bms (if tight-bm avail-tight avail-norm) tight-bm st)
                 base-pack))
         (vis-bms (car pack))
         (ovf-bms (cdr pack))
         (d-col (cond ((and (numberp d-yi) (> d-yi 0.01)) up-col)
                      ((and (numberp d-yi) (< d-yi -0.01)) dn-col)
                      (t (egaf-style-get st :text-muted)))))
    (egaf-hstack
     :key 'mkt-pulse-tape :id 'mkt-pulse-tape
     :width 'fill :height 30.0 :padding (if tight-bm '(0 8) '(0 10))
     :gap (if tight-bm 2.0 4.0) :align 'center
     :bg (egaf-style-get st :surface-chrome)
     :border-top (when at-bottom (list 1.0 (egaf-style-get st :border)))
     :border-bottom (unless at-bottom (list 1.0 (egaf-style-get st :border)))
     :overflow 'hidden :dom-ignore t
     :on-context-menu
     (lambda (ev)
       (egaf-ui-popup-menu
        app ev
        `(,(if at-bottom
               (list "↑ 移回顶部行情栏"
                     (lambda (_e)
                       (egaf-set app :pulse-position 'top)
                       (egaf-market-api-save-settings app)))
             (list "↓ 移至底部状态栏上方"
                   (lambda (_e)
                     (egaf-set app :pulse-position 'bottom)
                     (egaf-market-api-save-settings app))))
          ("隐藏全球指数条 (可在设置恢复)"
           ,(lambda (_e)
              (egaf-set app :pulse-position 'hidden)
              (egaf-market-api-save-settings app)))
          separator
          ("定制常驻指数项…"
           ,(lambda (_e) (egaf-market-ui-toggle-settings app))))))
     :on-wheel
     (when (and has-overflow (> bm-count 1))
       (lambda (ev)
         (let* ((dx (float (or (plist-get ev :dx) 0.0)))
                (dy (float (or (plist-get ev :dy) 0.0)))
                (delta (if (> (abs dx) (abs dy)) dx dy)))
           (when (> (abs delta) 0.05)
             (egaf-set app :bm-scroll-idx
                       (mod (+ scroll-idx (if (> delta 0) 1 -1)) bm-count))))))
     (mapcar
      (lambda (bm)
        (let* ((sym (plist-get bm :symbol))
               (nm (or (plist-get bm :name) sym))
               (px (plist-get bm :last))
               (pct (plist-get bm :change_pct))
               (col (egaf-market-ui--delta-color app st pct))
               (act (equal sym (egaf-get app :selected-symbol))))
          (egaf-hstack
           :key (format "bm-%s" sym)
           :id (intern (format "mkt-bm-%s" sym))
           :height 22.0 :padding (if tight-bm '(0 4) '(0 7))
           :gap (if tight-bm 3.0 4.5) :align 'center :justify 'center :radius 3.5
           :cursor 'hand :flex-shrink 0.0
           :bg (when act (if (egaf-style-get st :dark)
                             (egaf-color-alpha "#ffffff" 0.12)
                           (egaf-color-alpha "#0f172a" 0.08)))
           :hover (list :bg (egaf-style-get st :surface-hover))
           :on-click (lambda (_e)
                       (egaf-set app :tab 'terminal)
                       (egaf-market-api-select-symbol app sym))
           (egaf-text (replace-regexp-in-string "指数\\'" "" nm)
                      :size (if tight-bm 10.5 11.0) :weight (if act 'bold 'medium)
                      :color (if act (egaf-style-get st :text)
                               (egaf-style-get st :text-secondary))
                      :ellipsis nil)
           (egaf-text (egaf-market-ui--fmt-price px)
                      :size (if tight-bm 10.5 11.0) :font nfont :weight 'bold :color col :ellipsis nil)
           (egaf-text (egaf-market-ui--fmt-pct pct)
                      :size (if tight-bm 10.0 10.5) :font nfont :color col :ellipsis nil))))
      vis-bms)
     (when ovf-bms
       (egaf-box :key 'bm-more :id 'mkt-bm-more
                 :height 20.0 :padding '(0 6) :radius 3.5 :flex-shrink 0.0
                 :align 'center :justify 'center :cursor 'hand
                 :hover (list :bg (egaf-style-get st :surface-hover))
                 :tooltip (format "查看其余 %d 项已配置指数" (length ovf-bms))
                 :on-click
                 (lambda (ev)
                   (egaf-ui-popup-menu
                    app ev
                    (mapcar
                     (lambda (bm)
                       (let ((sym (plist-get bm :symbol))
                             (nm (replace-regexp-in-string
                                  "指数\\'" "" (or (plist-get bm :name) "")))
                             (px (egaf-market-ui--fmt-price (plist-get bm :last)))
                             (pct (egaf-market-ui--fmt-pct (plist-get bm :change_pct))))
                         (list (format "%s  %s  %s" nm px pct)
                               (lambda (_e)
                                 (egaf-set app :tab 'terminal)
                                 (egaf-market-api-select-symbol app sym)))))
                     ovf-bms)))
         (egaf-text (format "+%d" (length ovf-bms))
                    :size 10.0 :font nfont :weight 'medium
                    :color (egaf-style-get st :text-muted) :ellipsis nil)))
     (egaf-spacer)
     (when br-mode
       (egaf-hstack
        :id 'mkt-breadth-btn :height 22.0 :padding '(0 6) :radius 3.5
        :gap 6.0 :align 'center :flex-shrink 0.0 :cursor 'hand
        :hover (list :bg (egaf-style-get st :surface-hover))
        :tooltip "点击查看全市场 11 档涨跌分布柱状图与量能对比"
        :on-click (lambda (_e) (egaf-market-ui-open-breadth-popover app))
        (egaf-hstack :gap 3.0 :align 'center
          (egaf-text (format "▲%d" up-n) :size 10.5 :font nfont :color up-col :ellipsis nil)
          (egaf-hstack :width br-bar-w :height 4.0 :radius 2.0 :overflow 'hidden
                       :bg (egaf-style-get st :track)
            (egaf-box :width (* br-bar-w (/ (float up-n) tot)) :height 'fill :bg up-col)
            (egaf-box :width (* br-bar-w (/ (float fl-n) tot)) :height 'fill
                      :bg (egaf-style-get st :text-muted))
            (egaf-box :flex 1.0 :height 'fill :bg dn-col))
          (egaf-text (format "▼%d" dn-n) :size 10.5 :font nfont :color dn-col :ellipsis nil))
        (when (memq br-mode '(turn full))
          (egaf-hstack :gap 3.5 :align 'center
            (egaf-text (format "两市 %d亿" (round turn-yi))
                       :size 10.5 :font nfont
                       :color (egaf-style-get st :text-secondary) :ellipsis nil)
            (when (eq br-mode 'full)
              (egaf-text d-txt :size 10.0 :font nfont :weight 'bold
                         :color d-col :ellipsis nil)))))))))

(defun egaf-market-ui--render-toolbar (app st vw)
  "Render clean research-first toolbar with centered 6-workspace tabs and alerts."
  (let* ((paused (egaf-get app :paused nil))
         (tab (egaf-get app :tab 'terminal))
         (in-settings (eq tab 'settings))
         (watch-open (egaf-get app :watch-open t))
         (f5-open (if (>= vw 1020.0)
                      (egaf-get app :f5-dock-open t)
                    (egaf-get app :f5-drawer-open nil)))
         (alerts (egaf-get app :alerts))
         (act-alerts (cl-count-if (lambda (a) (and (plist-get a :enabled)
                                                   (not (plist-get a :triggered))))
                                  alerts))
         (trig-alerts (cl-count-if (lambda (a) (plist-get a :triggered)) alerts)))
    (egaf-ui-toolbar
     :id 'mkt-toolbar :height 42.0 :breakpoint 1060.0
     :left
     (cond
      (in-settings
       (list
        (egaf-market-ui--chip
         "← 返回看盘" :id 'mkt-btn-settings-back :st st
         :filled-idle t :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
         :tooltip "返回先前工作区 (ESC / S)"
         :on-click (lambda (_e)
                     (egaf-market-ui-switch-tab
                      app (or (egaf-untracked (egaf-get app :prev-tab)) 'terminal))))))
      ((eq tab 'terminal)
       (list
        (egaf-market-ui--chip
         "自选" :id 'mkt-btn-watch :st st
         :active watch-open :dot t
         :height 26.0 :pad-x 8.5 :radius 5.0 :font-size 11.0
         :tooltip "折叠或展开左侧自选列表 (z)"
         :on-click (lambda (_e)
                     (egaf-update app :watch-open #'not)
                     (egaf-market-api-save-settings app)))
        (egaf-market-ui--chip
         "盘口F5" :id 'mkt-btn-f5dock :st st
         :active f5-open :dot t
         :height 26.0 :pad-x 8.5 :radius 5.0 :font-size 11.0
         :tooltip "折叠或展开右侧五档盘口与异动雷达 (p)"
         :on-click (lambda (_e)
                     (if (>= vw 1020.0)
                         (progn
                           (egaf-update app :f5-dock-open #'not)
                           (egaf-market-api-save-settings app))
                       (egaf-update app :f5-drawer-open #'not))))))
      (t nil))
     :center
     (egaf-ui-segmented
      '((terminal "看盘")
        (screener "选股")
        (f9       "F9")
        (boards   "板块")
        (options  "期权")
        (review   "复盘")
        (paper    "持仓"))
      :bind :tab
      :on-change (lambda (next) (egaf-market-ui-switch-tab app next))
      :id 'mkt-tabs :height 26.0
      :item-width (cond ((< vw 520.0) nil)
                        ((< vw 740.0) 48.0)
                        ((< vw 1180.0) 52.0)
                        (t 56.0)))
     :right
     (let ((sim-p (egaf-get app :live-simulating nil)))
       (list
        (egaf-market-ui--chip
         (cond (sim-p "仿真盘中")
               (paused "已暂停")
               ((egaf-get app :is-snapshot nil) "快照同步")
               (t "实时"))
         :id 'mkt-btn-pause :st st
         :active (not paused)
         :gold sim-p
         :dot t :dot-color (cond (sim-p (egaf-style-get st :warning))
                                 (paused (egaf-style-get st :warning))
                                 (t (egaf-style-get st :accent)))
         :height 26.0 :pad-x 8.0 :radius 5.0 :font-size 11.0
         :tooltip "左键暂停/恢复实时行情流 (SPC) · 右键开启高频盘中实时撮合仿真"
         :on-click (lambda (_e)
                     (if (egaf-untracked (egaf-get app :live-simulating))
                         (egaf-market-api-stop-simulation app)
                       (egaf-market-api-set-paused
                        app (not (egaf-untracked (egaf-get app :paused))))))
         :on-context-menu
         (lambda (ev)
           (egaf-ui-popup-menu
            app ev
            (if (egaf-untracked (egaf-get app :live-simulating))
                `(("■ 停止仿真并恢复实盘流"
                   ,(lambda (_e) (egaf-market-api-stop-simulation app))
                   :icon close))
              `(("▶ 开启盘中实时撮合仿真 (12Hz 高频盘口/分时/K线演练)"
                 ,(lambda (_e) (egaf-market-api-simulate-stream app 200 80 6))
                 :icon check)
                ("▶ 开启极速压力撮合仿真 (25Hz 毫秒级脉冲)"
                 ,(lambda (_e) (egaf-market-api-simulate-stream app 250 40 5))
                 :icon plus))))))
        (egaf-market-ui--chip
         (if (> (+ act-alerts trig-alerts) 0)
             (format "预警 %d" (+ act-alerts trig-alerts))
           "预警")
       :id 'mkt-btn-alerts :st st
       :active (> trig-alerts 0) :gold (> trig-alerts 0)
       :dot (> act-alerts 0) :dot-color (if (> trig-alerts 0)
                                            (egaf-style-get st :warning)
                                          (egaf-style-get st :accent))
       :height 26.0 :pad-x 8.0 :radius 5.0 :font-size 11.0
       :tooltip "管理实时到价突破与涨跌幅异动预警 (a)"
       :on-click (lambda (_e) (egaf-market-ui-open-alerts app)))
      (let ((ai-on (egaf-market-ui-ai-visible-p app vw))
            (ai-run (egaf-get app :ai-streaming nil)))
        (egaf-market-ui--chip
         "AI"
         :id 'mkt-btn-ai :st st
         :active ai-on
         :dot ai-run :dot-color (egaf-style-get st :accent)
         :height 26.0 :pad-x 7.5 :radius 5.0 :font-size 11.0
         :tooltip "打开/折叠 AI 投研副驾面板 (单股诊股/多股PK/选股/复盘 · 快捷键 A)"
         :on-click (lambda (_e) (egaf-market-ui-toggle-ai app))))
      (egaf-ui-appearance-button
       :app app :id 'mkt-btn-appearance
       :compact (< vw 1320.0) :radius 5.0 :style st
       :themes egaf-market-ui--themes
       :current-theme (egaf-get app :theme 'emacs)
       :apply-theme (lambda (th) (egaf-market-ui-set-theme app th))
       :presets egaf-market-ui-font-presets
       :current-typography (egaf-get app :font-preset 'quant)
       :apply-typography (lambda (fp) (egaf-market-ui-apply-font-preset app fp))
       :on-open-settings (lambda () (egaf-market-ui-toggle-settings app)))
      (egaf-market-ui--chip
       "设置"
       :id 'mkt-btn-settings :st st
       :active in-settings
       :height 26.0 :pad-x 8.0 :radius 5.0 :font-size 11.0
       :tooltip "界面配色、字体、指数条位置、AI 投研模型、SQLite数据仓与看盘偏好 (S)"
       :on-click (lambda (_e) (egaf-market-ui-toggle-settings app)))
      (when (>= vw 620.0)
        (let ((flt-on (and (egaf-get app :float-open nil)
                           (egaf-market-ui-float-active-p))))
          (egaf-market-ui--chip
           "浮窗"
           :id 'mkt-btn-float :st st
           :active flt-on
           :dot flt-on :dot-color (egaf-style-get st :accent)
           :height 26.0 :pad-x 8.0 :radius 5.0 :font-size 11.0
           :tooltip "切换无模态角落盯盘小浮窗 (写代码零抢焦点 · M-x egaf-market-float)"
           :on-click (lambda (_e) (egaf-market-ui-toggle-float app)))))
      (egaf-ui-search-bar
       :id 'mkt-btn-search :radius 5.0 :height 26.0 :keycap "/"
       :placeholder "搜全市场代码/拼音/名称"
       :width (cond ((< vw 460.0) 98.0)
                    ((< vw 1140.0) 104.0)
                    ((< vw 1360.0) 146.0)
                    (t 186.0))
       :on-search (lambda (_ev) (egaf-market-ui-open-search app))))))))

;;;; Workspace 1 (`terminal'): Adaptive Watchlist + Multi-Period Chart + F5 Dock

(defun egaf-market-ui--watch-cn-p (row)
  "Return non-nil when watchlist ROW belongs to A-share markets."
  (member (plist-get row :market) '("CN" "CN-IDX")))

(defun egaf-market-ui--watch-hkus-p (row)
  "Return non-nil when watchlist ROW belongs to HK/US/FX markets."
  (member (plist-get row :market) '("HK" "US" "FX")))

(defun egaf-market-ui--watch-fut-p (row)
  "Return non-nil when watchlist ROW belongs to futures markets."
  (equal (plist-get row :market) "FUT"))

(defun egaf-market-ui--chip-label-compact (label)
  "Clamp watchlist group tab LABEL to a tidy single-row width."
  (let ((s (or label "")))
    (if (> (string-width s) 10)
        (concat (truncate-string-to-width s 9) "…")
      s)))

(defun egaf-market-ui--chip-est-w (label &optional font-size pad-x st)
  "Return exact upper-bound rendered dp width of filter chip LABEL."
  (+ (egaf-market-ui--text-est-w
      (egaf-market-ui--chip-label-compact label)
      (or font-size 10.5) (and st (egaf-style-get st :font-sans)) 'bold)
     (* 2.0 (float (or pad-x 3.2)))
     2.0))

(defun egaf-market-ui--partition-watch-tabs (items active-id watch-w &optional st)
  "Partition watchlist filter ITEMS into (VISIBLE . OVERFLOW) for WATCH-W.
Keeps the bar on one crisp row aligned with the F5 header, promoting ACTIVE-ID
into VISIBLE without ever exceeding the single-row width budget."
  (let* ((gap 1.5)
         (pad-x 3.2)
         (inner-w (max 110.0 (- (float watch-w) 8.0)))
         ;; Reserve 20dp pinned `+' button + 1.5dp gap
         (budget (- inner-w 21.5))
         (widths (mapcar (lambda (it)
                           (egaf-market-ui--chip-est-w
                            (plist-get it :label) 10.5 pad-x st))
                         items))
         (total-w (+ (apply #'+ 0.0 widths)
                     (* gap (max 0 (1- (length items)))))))
    (if (<= total-w budget)
        (cons items nil)
      ;; Overflow needed: reserve 20dp `⋯' button + 1.5dp gap
      (let ((vis-budget (- budget 21.5))
            (used 0.0)
            (vis nil)
            (ovf nil))
        (cl-loop for it in items
                 for w in widths
                 for need = (if vis (+ gap w) w)
                 do (if (or (null vis) (<= (+ used need) vis-budget))
                        (progn
                          (setq used (+ used need))
                          (push it vis))
                      (push it ovf)))
        (setq vis (nreverse vis)
              ovf (nreverse ovf))
        ;; Promote active filter into VISIBLE, popping enough trailing tabs so
        ;; wider custom labels (e.g. 4-char group names) never clip `⋯' or `+'.
        (when-let* ((act (cl-find active-id ovf :test #'equal
                                  :key (lambda (it) (plist-get it :id)))))
          (let ((act-w (egaf-market-ui--chip-est-w
                        (plist-get act :label) 10.5 pad-x st))
                (demoted nil))
            (while (and vis
                        (> (+ used gap act-w) vis-budget))
              (let* ((d (car (last vis)))
                     (dw (egaf-market-ui--chip-est-w
                          (plist-get d :label) 10.5 pad-x st)))
                (setq vis (butlast vis)
                      used (max 0.0 (- used dw (if vis gap 0.0))))
                (push d demoted)))
            (setq vis (append vis (list act))
                  ovf (append demoted (cl-remove act ovf :test #'eq)))))
        (cons vis ovf)))))

(defun egaf-market-ui--render-watchlist-pane (app st watch-w)
  "Render watchlist table with adaptive single-row group bar for WATCH-W."
  (let* ((mkt-filter (egaf-get app :watch-filter 'all))
         (groups (egaf-get app :watchlist-groups))
         (flashes (egaf-get app :watch-flashes nil))
         (dark-p (egaf-style-get st :dark))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (compact-p (< watch-w 224.0))
         (px-col-w (if compact-p 54.0 62.0))
         (pct-col-w (if compact-p 56.0 64.0))
         (name-min-w (if compact-p 70.0 88.0))
         (rows (egaf-get app :watchlist))
         (active-grp (and (stringp mkt-filter)
                          (cl-find mkt-filter groups :test #'equal
                                   :key (lambda (g) (plist-get g :id)))))
         (all-tabs
          (append
           (mapcar (lambda (p) (list :id (car p) :label (cdr p) :group nil))
                   '((all . "全部") (cn . "沪深") (hkus . "港美") (fut . "期货")))
           (mapcar (lambda (g)
                     (list :id (plist-get g :id)
                           :label (or (plist-get g :name) "分组")
                           :group g))
                   groups)))
         (part (egaf-market-ui--partition-watch-tabs all-tabs mkt-filter watch-w st))
         (vis-tabs (car part))
         (ovf-tabs (cdr part))
         (row-wash-bg
          (lambda (sym)
            (when-let* ((fl (and flashes (assoc sym flashes))))
              (let* ((dir (nth 1 fl))
                     (stage (or (nth 2 fl) 1))
                     (base (if (eq dir 'up) up-col dn-col))
                     (alpha (cond ((and (= stage 2) dark-p) 0.14)
                                  ((= stage 2) 0.11)
                                  (dark-p 0.06)
                                  (t 0.05))))
                (egaf-color-alpha base alpha))))))
    (egaf-vstack :key 'watch-pane :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :surface)
      (egaf-hstack :id 'mkt-watch-filter-bar
                   :width 'fill :height 30.0 :padding '(0 4)
                   :gap 1.5 :align 'center :overflow 'hidden
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (append
         (mapcar
          (lambda (it)
            (let* ((tid (plist-get it :id))
                   (lbl (plist-get it :label))
                   (disp-lbl (egaf-market-ui--chip-label-compact lbl))
                   (grp (plist-get it :group))
                   (act (equal mkt-filter tid))
                   (cid (if grp
                            (intern (format "mkt-wf-grp-%s" tid))
                          (intern (format "mkt-wf-%s" tid)))))
              (egaf-market-ui--chip
               disp-lbl :key (format "wf-%s" tid) :id cid
               :st st :active act
               :height 21.0 :pad-x 3.2 :radius 4.0 :font-size 10.5
               :tooltip (when grp "左键筛选分组 · 右键重命名或删除分组")
               :on-click (lambda (_e) (egaf-set app :watch-filter tid))
               :on-context-menu
               (when grp
                 (lambda (ev)
                   (egaf-ui-popup-menu
                    app ev
                    `((,(format "AI 横向对比「%s」分组标的" lbl)
                       ,(lambda (_e)
                          (let ((gs (seq-take (plist-get grp :symbols) 4)))
                            (if (< (length gs) 2)
                                (egaf-ui-notify app "该分组少于 2 只标的，请先加入至少 2 只标的再做横向对比"
                                                :variant 'info :placement 'top-center)
                              (egaf-batch
                                (egaf-set app :pk-symbols gs)
                                (egaf-set app :f9-mode 'pk)
                                (egaf-set app :tab 'f9))
                              (egaf-market-api-load-pk app gs)
                              (egaf-market-ui-open-ai app "pk" t t)))))
                      (,(format "重命名分组「%s」…" lbl)
                       ,(lambda (_e)
                          (let ((nn (read-string "新分组名称: " lbl)))
                            (unless (string-empty-p (string-trim nn))
                              (egaf-market-api-group-save app nn tid)))))
                      separator
                      (,(format "删除分组「%s」" lbl)
                       ,(lambda (_e) (egaf-market-api-group-delete app tid))
                       :icon close :danger t))))))))
          vis-tabs)
         (list (egaf-spacer))
         (when ovf-tabs
           (list
            (egaf-box :key "wf-more" :id 'mkt-wf-more
                      :width 20.0 :height 20.0 :radius 3.5 :flex-shrink 0.0
                      :align 'center :justify 'center :cursor 'hand
                      :tooltip (format "展开其余 %d 个分组" (length ovf-tabs))
                      :hover (list :bg (egaf-style-get st :surface-hover))
                      :on-click
                      (lambda (ev)
                        (egaf-ui-popup-menu
                         app ev
                         (mapcar
                          (lambda (it)
                            (let ((tid (plist-get it :id))
                                  (lbl (plist-get it :label)))
                              (list (if (equal mkt-filter tid)
                                        (format "✓ %s" lbl)
                                      lbl)
                                    (lambda (_e) (egaf-set app :watch-filter tid)))))
                          ovf-tabs)))
              (egaf-text "⋯" :size 11.0 :color (egaf-style-get st :text-secondary)
                         :ellipsis nil))))
         (list
          (egaf-box :key "wf-add-g" :id 'mkt-wf-add-group
                    :width 21.0 :height 21.0 :radius 4.0 :flex-shrink 0.0
                    :align 'center :justify 'center :cursor 'hand
                    :hover (list :bg (egaf-style-get st :surface-hover))
                    :tooltip "新建自选分组 · 导入东财/通达信自选 (.dat/.blk/.ebk/.csv) · 导出备份"
                    :on-click
                    (lambda (ev)
                      (egaf-ui-popup-menu
                       app ev
                       `(( "+ 新建自定义自选分组…"
                          ,(lambda (_e)
                             (let ((gnm (read-string "新建自选分组名称 (如 持仓 / 科技 / 红利): ")))
                               (unless (string-empty-p (string-trim gnm))
                                 (egaf-market-api-group-save
                                  app gnm nil (egaf-untracked (egaf-get app :selected-symbol))))))
                          :icon plus)
                         ("↓ 导入东财 / 通达信 / 剪贴板自选 (.dat/.blk/.ebk/.csv)…"
                          ,(lambda (_e) (egaf-market-ui-open-watchlist-io app 'import)))
                         ("↑ 导出自选股备份 (.blk/.ebk/.csv/.txt)…"
                          ,(lambda (_e) (egaf-market-ui-open-watchlist-io app 'export))))))
            (egaf-text "+" :size 12.0 :weight 'bold
                       :color (egaf-style-get st :text-secondary) :ellipsis nil)))))
      (egaf-ui-data-table
       :key 'watch-dt :id 'mkt-watch-table :scroll-id 'mkt-watch-scroll
       :flex 1.0 :row-height 35.0
       :row-id :symbol :bind :selected-symbol
       :row-bg (lambda (row _is-sel _ridx _s)
                 (funcall row-wash-bg (plist-get row :symbol)))
       :dom-collection 'watchlist
       :dom-title "Watchlist (C-x C-q reorder / add code / delete)"
       :dom-editable t
       :dom-format-row #'egaf-market-dom-format-watch
       :on-dom-commit (lambda (diff rollback)
                        (egaf-market-dom-commit-watch app diff rollback))
       :where (cond
               (active-grp
                (let ((gsyms (plist-get active-grp :symbols)))
                  (lambda (r) (member (plist-get r :symbol) gsyms))))
               ((eq mkt-filter 'cn)   #'egaf-market-ui--watch-cn-p)
               ((eq mkt-filter 'hkus) #'egaf-market-ui--watch-hkus-p)
               ((eq mkt-filter 'fut)  #'egaf-market-ui--watch-fut-p)
               (t nil))
       :rows rows
       :empty-title "当前分组暂无自选标的"
       :empty-subtitle "按 / 搜索并收藏标的，或右键标的移入分组"
       :on-select (lambda (row _id _idx)
                    (egaf-market-api-select-symbol app (plist-get row :symbol)))
       :on-activate (lambda (row _id _idx)
                      (let ((sym (plist-get row :symbol)))
                        (egaf-market-api-select-symbol app sym)
                        (egaf-market-ui-switch-tab app 'f9)))
       :on-context-menu
       (lambda (ev row _id _idx)
         (let ((sym (plist-get row :symbol))
               (nm (or (plist-get row :name) "")))
           (egaf-ui-popup-menu
            app ev
            (append
             `((,(format "✦ AI 深度诊股 %s" nm)
                ,(lambda (_e)
                   (egaf-market-api-select-symbol app sym)
                   (egaf-market-ui-open-ai app "stock" t t)))
               (,(format "▲ 置顶 %s 到自选首位" nm)
                ,(lambda (_e) (egaf-market-api-watchlist-pin-top app sym)))
               (,(format "%s 底部快捷栏 (%s)"
                         (if (member sym (egaf-untracked (egaf-get app :pinned-symbols)))
                             "✓ 取消钉选"
                           "📌 钉选到")
                         nm)
                ,(lambda (_e)
                   (let ((pinned-now (egaf-market-api-toggle-pin-symbol app sym)))
                     (egaf-ui-notify
                      app (format "%s: %s"
                                  (if pinned-now "📌 已钉选到底部快捷栏" "已取消底部钉选")
                                  nm)
                      :variant 'info :duration 1.6 :placement 'top-center))))
               (,(format "查看 %s F9 深度资料" nm)
                ,(lambda (_e)
                   (egaf-market-api-select-symbol app sym)
                   (egaf-market-ui-switch-tab app 'f9))
                :icon info)
               (,(format "⚡ 设置 %s 到价/异动预警…" nm)
                ,(lambda (_e) (egaf-market-ui-open-alerts app sym))
                :icon plus)
               (,(format "✎ 打开 %s Org 投研笔记" nm)
                ,(lambda (_e)
                   (when (fboundp 'egaf-market-open-note)
                     (egaf-market-open-note sym))))
               (,(format "在模拟盘买入 %s" nm)
                ,(lambda (_e)
                   (egaf-market-ui-open-ticket app :symbol sym :side 'long
                                               :price (plist-get row :last)))))
             (when groups
               (cons 'separator
                     (mapcar
                      (lambda (g)
                        (let* ((gid (plist-get g :id))
                               (gnm (or (plist-get g :name) "分组"))
                               (in-g (member sym (plist-get g :symbols))))
                          (list (format "%s 分组「%s」"
                                        (if in-g "✓ 移出" "+ 移入") gnm)
                                (lambda (_e)
                                  (egaf-market-api-group-toggle-sym app gid sym)))))
                      groups)))
             `(separator
               ("从自选列表移除"
                ,(lambda (_e) (egaf-market-ui-toggle-watchlist app sym))
                :icon close :danger t))))))
       :columns
       `((:key :name :title "标的" :width (:minmax ,name-min-w (:fr 1))
          :render
          ,(lambda (_v row is-sel s)
             (let* ((sym (plist-get row :symbol))
                    (nm (or (plist-get row :name) ""))
                    (code (egaf-market-ui--short-code sym)))
               (egaf-vstack :width 'fill :height 33.0 :padding '(2 4) :gap 1.0
                            :justify 'center :overflow 'hidden
                 (egaf-text nm :size (if compact-p 11.0 11.5)
                            :weight (if is-sel 'bold 'medium)
                            :color (egaf-style-get s :text) :ellipsis t)
                 (egaf-text code :size 9.0 :font (egaf-market-ui--num-font s)
                            :color (egaf-style-get s :text-muted) :ellipsis t)))))
         (:key :last :sort-key last :title "最新" :width ,px-col-w :align right :mono t
          :render
          ,(lambda (v row _sel s)
             (egaf-box :width 'fill :height 33.0 :padding '(0 4)
                       :align 'end :justify 'center
               (egaf-text (egaf-market-ui--fmt-price v (plist-get row :decimals))
                          :size (if compact-p 10.5 11.0)
                          :font (egaf-market-ui--num-font s) :weight 'medium
                          :color (egaf-market-ui--delta-color app st (plist-get row :change_pct))
                          :ellipsis nil))))
         (:key :change_pct :sort-key pct :title "涨跌" :width ,pct-col-w :align right :mono t
          :render
          ,(lambda (v _row _sel s)
             (let* ((n (float (or v 0.0)))
                    (col (cond ((> n 0.001) up-col)
                               ((< n -0.001) dn-col)
                               (t (egaf-style-get s :text-muted)))))
               (egaf-box :width 'fill :height 33.0 :padding '(0 4)
                         :align 'end :justify 'center
                 (egaf-text (egaf-market-ui--fmt-pct n)
                            :size (if compact-p 10.0 10.5)
                            :font (egaf-market-ui--num-font s) :weight 'bold
                            :color col :ellipsis nil)))))))
      (egaf-market-watch-footer
       :key 'watch-footer :compact-p compact-p :id-prefix "mkt-wftr"))))

(defun egaf-market-ui--dir-arrow-cmds (cx cy height up-p color)
  "Return GPU vector arrow commands at (CX, CY) with digit-matching HEIGHT."
  (let* ((half (* 0.5 (float height)))
         (hw (* 0.34 (float height)))
         (hh (* 0.44 (float height)))
         (y-top (- (float cy) half))
         (y-bot (+ (float cy) half))
         (x (float cx)))
    (if up-p
        (list (list :line :x1 x :y1 y-bot :x2 x :y2 (+ y-top hh -0.5)
                    :stroke color :line-width 1.45)
              (list :triangle
                    :p0 (list x y-top)
                    :p1 (list (- x hw) (+ y-top hh))
                    :p2 (list (+ x hw) (+ y-top hh))
                    :fill color))
      (list (list :line :x1 x :y1 y-top :x2 x :y2 (- y-bot hh -0.5)
                  :stroke color :line-width 1.45)
            (list :triangle
                  :p0 (list x y-bot)
                  :p1 (list (- x hw) (- y-bot hh))
                  :p2 (list (+ x hw) (- y-bot hh))
                  :fill color)))))

(defun egaf-market-ui--render-f5-dock (app st &optional in-drawer dock-w)
  "Render Eastmoney-style F5 5-Level Order Book, Ticks, Brief F9 & Capital Flow."
  (let* ((raw-kl (egaf-untracked (egaf-get app :kline)))
         (nfont (egaf-market-ui--num-font st))
         (sym (or (egaf-get app :selected-symbol) (plist-get raw-kl :symbol) "sh601899"))
         (kl (and (equal (plist-get raw-kl :symbol) sym) raw-kl))
         (raw-lq (egaf-get app :live-quote))
         (raw-lf5 (egaf-get app :live-f5))
         (q (or (and (equal (plist-get raw-lq :symbol) sym) raw-lq)
                (and (equal (plist-get (plist-get kl :quote) :symbol) sym) (plist-get kl :quote))
                (cl-find sym (egaf-untracked (egaf-get app :watchlist))
                         :test #'equal :key (lambda (r) (plist-get r :symbol)))))
         (f5 (or (and (equal (plist-get raw-lf5 :symbol) sym) raw-lf5)
                 (and (equal (plist-get (plist-get kl :f5) :symbol) sym) (plist-get kl :f5))
                 '()))
         (tick-dir (egaf-get app :tick-dir))
         (sub (egaf-get app :f5-sub 'orderbook))
         (prev (or (plist-get q :prev_close) (plist-get q :last) 0.0))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (px-col (lambda (p)
                   (cond ((not (and (numberp p) (numberp prev) (> prev 0)))
                          (egaf-style-get st :text))
                         ((> p (+ prev 1e-4)) up-col)
                         ((< p (- prev 1e-4)) dn-col)
                         (t (egaf-style-get st :text)))))
         (asks (plist-get f5 :asks))
         (bids (plist-get f5 :bids))
         (max-book-vol
          (max 1.0 (float (apply #'max 1
                                 (mapcar (lambda (x) (or (plist-get x :vol) 0))
                                         (append asks bids)))))))
    (egaf-vstack
     :key (if in-drawer 'f5-drawer-root 'f5-dock-root)
     :width (if in-drawer 'fill (or dock-w 264.0)) :height 'fill
     :bg (egaf-style-get st :surface)
     :border-left (unless in-drawer (list 1.0 (egaf-style-get st :border)))
     :dom-ignore t
     ;; Sub-Tabs: 五档 | 简况 | 资金 | 异动 | AI (Peer-Bar Scale Parity with Left Watchlist: 30dp bar, 21dp / 10.5px tabs!)
     (egaf-hstack
      :id (if in-drawer 'mkt-f5-dbar 'mkt-f5-bar)
      :width 'fill :height 30.0 :padding '(0 5) :justify 'between :align 'center
      :bg (egaf-style-get st :surface)
      :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
      (egaf-hstack :id (if in-drawer 'mkt-f5-dtabs 'mkt-f5-tabs)
                   :gap 2.0 :align 'center
        (mapcar
         (lambda (pair)
           (let ((k (car pair))
                 (lbl (cadr pair)))
             (egaf-market-ui--chip
              lbl
              :key (format "f5t-%s" k)
              :id (intern (format "%s-%s"
                                  (if in-drawer "mkt-f5-dtabs" "mkt-f5-tabs")
                                  k))
              :st st :active (eq sub k)
              :dot (and (eq k 'ai) (egaf-get app :ai-streaming nil))
              :height 21.0 :pad-x 6.4 :radius 4.0 :font-size 10.5
              :on-click (lambda (_e)
                          (egaf-set app :f5-sub k)
                          (when (and (eq k 'ai)
                                     (null (egaf-untracked (egaf-get app :ai-status))))
                            (egaf-market-api-ai-refresh-status app))
                          (when (and (eq k 'radar)
                                     (null (egaf-untracked (egaf-get app :radar-items))))
                            (egaf-market-api-load-radar app))))))
         '((orderbook "五档")
           (brief     "简况")
           (flow      "资金")
           (radar     "异动")
           (ai        "AI"))))
      (unless in-drawer
        (egaf-box :id 'mkt-f5-close :width 21.0 :height 21.0 :radius 4.0
                  :align 'center :justify 'center :cursor 'hand
                  :hover (list :bg (egaf-style-get st :surface-hover))
                  :on-click (lambda (_e) (egaf-set app :f5-dock-open nil))
          (egaf-text "×" :size 12.0 :color (egaf-style-get st :text-muted)))))
     ;; Body: `ai' mounts isolated streaming AI Copilot; `orderbook' fills 100% height
     ;; with directly scrollable live ticks; `brief' / `flow' / `radar' use standard scroll.
     (cond
      ((eq sub 'ai)
       (egaf-market-ai-panel :key (if in-drawer 'f5-ai-dpanel 'f5-ai-panel)
                             :in-drawer in-drawer))
      ((not (memq sub '(brief flow radar)))
       (let* ((wb (plist-get f5 :weibi))
                (wc (plist-get f5 :weicha))
                (bid-ratio (if (numberp wb) (min 0.95 (max 0.05 (* 0.5 (+ 1.0 (/ wb 100.0))))) 0.5))
                (f5-ticks (egaf-market-api--normalize-newest-ticks (plist-get f5 :ticks)))
                (dock-ticks (and (equal (egaf-get app :dock-ticks-sym) sym)
                                 (egaf-get app :dock-ticks)))
                (all-ticks (if (consp dock-ticks)
                               (egaf-market-api--merge-newest-ticks f5-ticks dock-ticks)
                             f5-ticks))
                (total-ticks (length all-ticks))
                (tick-ord (egaf-get app :tick-order 'bottom))
                (bottom-p (not (eq tick-ord 'top)))
                (tick-off (max 0 (or (egaf-get app :f5-tick-offset 0) 0)))
                (last-px (plist-get q :last))
                (dec (egaf-market-ui--price-decimals (or last-px prev) (plist-get q :decimals)))
                (ask1-px (plist-get (car (last asks)) :price))
                (bid1-px (plist-get (car bids) :price))
                (spread (and (numberp ask1-px) (numberp bid1-px) (>= ask1-px bid1-px)
                             (- ask1-px bid1-px)))
                (muted-col (egaf-style-get st :text-muted))
                (sec-col (egaf-style-get st :text-secondary))
                (txt-col (egaf-style-get st :text))
                (acc-col (egaf-style-get st :accent))
                (track-col (egaf-style-get st :track))
                (bg-sub (egaf-style-get st :bg-subtle))
                (bd-sub (egaf-style-get st :border-subtle))
                (dn-bar (egaf-color-alpha dn-col 0.22))
                (up-bar (egaf-color-alpha up-col 0.22))
                (wb-col (egaf-market-ui--delta-color app st wb))
                (wc-col (egaf-market-ui--delta-color app st wc))
                (mcol (funcall px-col last-px))
                (asks-h (if asks (* 19.0 (length asks)) 22.0))
                (bids-h (* 19.0 (length bids)))
                (book-h (+ 8.0 27.5 asks-h 29.0 bids-h 84.0 6.0))
                (hit-rows-ref (egaf-use-ref :f5-hit-rows nil))
                (tick-px-ref (egaf-use-ref :f5-tick-px 0.0))
                (tick-vis-ref (egaf-use-ref :f5-tick-vis 18)))
           (egaf-vstack :key (if in-drawer 'f5-book-dvbox 'f5-book-vbox)
                        :width 'fill :height 'fill :flex 1.0 :overflow 'hidden
             ;; Top Fixed-Height 5-Level Order Book + 2x4 Internals
             (egaf-vector
              :key (if in-drawer 'f5-book-dvec 'f5-book-vec)
              :id (if in-drawer 'mkt-f5-dorderbook-vec 'mkt-f5-orderbook-vec)
              :width 'fill :height book-h :flex-shrink 0.0 :view-box 'pixel
              :cursor 'hand
              :tooltip "点击五档价位或现价一键带入模拟委托价"
              :on-click
              (lambda (ev)
                (when-let* ((ly (plist-get ev :local-y))
                            (rows (egaf-value hit-rows-ref)))
                  (cl-loop for hr in rows
                           when (and (>= ly (nth 0 hr)) (<= ly (nth 1 hr)))
                           return
                           (let ((tag (nth 3 hr)))
                             (when (and (numberp (nth 2 hr)) (> (nth 2 hr) 0))
                               (let ((px (nth 2 hr))
                                     (side tag))
                                 (egaf-market-ui-open-ticket
                                  app :symbol sym :side side :price px)
                                 (egaf-ui-notify
                                  app (format "已带入盘口价 %s (%s)"
                                              (egaf-market-ui--fmt-price px dec)
                                              (if (eq side 'short) "卖出" "买入"))
                                  :variant 'info :duration 1.8 :placement 'top-center)))))))
              :render
              (lambda (w _h)
                (let* ((pad-x 10.0)
                       (inner-w (max 160.0 (- w (* 2.0 pad-x))))
                       (rx (- w pad-x))
                       (px-x (+ pad-x (min 96.0 (* inner-w 0.40))))
                       (bar-rx (- rx 54.0))
                       (bar-max (max 14.0 (- bar-rx (+ px-x 8.0))))
                       (y 8.0)
                       (hit-rows nil)
                       (cmds nil))
                  ;; 1. Weibi / Weicha Bar
                  (push (list :text :x pad-x :y (+ y 6.5)
                              :text (format "委比 %s" (if (numberp wb) (format "%+.2f%%" wb) "—"))
                              :size 10.0 :font nfont :color wb-col :valign 'middle)
                        cmds)
                  (push (list :text :x rx :y (+ y 6.5)
                              :text (format "委差 %s" (if (numberp wc) (format "%+d" (round wc)) "—"))
                              :size 10.0 :font nfont :color wc-col :align 'right :valign 'middle)
                        cmds)
                  (let ((by (+ y 16.5))
                        (bw-bid (* inner-w bid-ratio)))
                    (push (list :rect :x pad-x :y by :w inner-w :h 4.0 :radius 2.0 :fill track-col) cmds)
                    (push (list :rect :x pad-x :y by :w (max 2.0 bw-bid) :h 4.0 :radius 2.0 :fill up-col) cmds)
                    (push (list :rect :x (+ pad-x bw-bid) :y by
                                :w (max 2.0 (- inner-w bw-bid)) :h 4.0 :radius 2.0 :fill dn-col)
                          cmds))
                  (setq y (+ y 27.5))
                  ;; 2. Asks 卖5..卖1
                  (if (null asks)
                      (progn
                        (push (list :text :x pad-x :y (+ y 9.0) :text "暂无五档委卖盘口"
                                    :size 10.5 :color muted-col :valign 'middle)
                              cmds)
                        (setq y (+ y 22.0)))
                    (dolist (lv asks)
                      (let* ((n (plist-get lv :level))
                             (p (plist-get lv :price))
                             (v (or (plist-get lv :vol) 0))
                             (bw (max 2.0 (* bar-max (/ (float v) max-book-vol))))
                             (cy (+ y 9.5)))
                        (push (list :text :x pad-x :y cy :text (format "卖%d" n)
                                    :size 10.0 :color muted-col :valign 'middle)
                              cmds)
                        (push (list :text :x px-x :y cy
                                    :text (egaf-market-ui--fmt-price p dec)
                                    :size 10.5 :font nfont :weight 'medium
                                    :color (funcall px-col p) :align 'right :valign 'middle)
                              cmds)
                        (push (list :rect :x (- bar-rx bw) :y (- cy 5.0)
                                    :w bw :h 10.0 :radius 1.5 :fill dn-bar)
                              cmds)
                        (push (list :text :x rx :y cy :text (format "%d" (round v))
                                    :size 10.0 :font nfont :color sec-col :align 'right :valign 'middle)
                              cmds)
                        (when (numberp p) (push (list y (+ y 19.0) p 'long) hit-rows))
                        (setq y (+ y 19.0)))))
                  ;; 3. Live Mid-Spread & Last Match Tape Strip
                  (setq y (+ y 3.0))
                  (let* ((cy (+ y 11.0))
                         (px-txt (egaf-market-ui--fmt-price last-px dec))
                         (px-x0 (+ pad-x 32.0))
                         (px-tw (egaf-market-ui--text-est-w px-txt 11.0 nfont 'bold))
                         (arr-x (+ px-x0 px-tw 7.0)))
                    (when (numberp last-px) (push (list y (+ y 22.0) last-px 'long) hit-rows))
                    (push (list :rect :x pad-x :y y :w inner-w :h 22.0 :radius 3.0
                                :fill bg-sub :stroke bd-sub :line-width 1.0)
                          cmds)
                    (push (list :text :x (+ pad-x 6.0) :y cy :text "现价"
                                :size 9.5 :color muted-col :valign 'middle)
                          cmds)
                    (push (list :text :x px-x0 :y cy
                                :text px-txt
                                :size 11.0 :font nfont :weight 'bold :color mcol :valign 'middle)
                          cmds)
                    (when (member tick-dir '("B" "S"))
                      (dolist (ac (egaf-market-ui--dir-arrow-cmds
                                   arr-x cy 9.4 (equal tick-dir "B")
                                   (if (equal tick-dir "B") up-col dn-col)))
                        (push ac cmds)))
                    (push (list :text :x (- rx 6.0) :y cy
                                :text (if (numberp spread)
                                          (format "价差 %s" (egaf-market-ui--fmt-price-prec spread dec))
                                        (egaf-market-ui--fmt-pct (plist-get q :change_pct)))
                                :size 9.5 :font nfont :color muted-col :align 'right :valign 'middle)
                          cmds))
                  (setq y (+ y 26.0))
                  ;; 4. Bids 买1..买5
                  (dolist (lv bids)
                    (let* ((n (plist-get lv :level))
                           (p (plist-get lv :price))
                           (v (or (plist-get lv :vol) 0))
                           (bw (max 2.0 (* bar-max (/ (float v) max-book-vol))))
                           (cy (+ y 9.5)))
                      (push (list :text :x pad-x :y cy :text (format "买%d" n)
                                  :size 10.0 :color muted-col :valign 'middle)
                            cmds)
                      (push (list :text :x px-x :y cy
                                  :text (egaf-market-ui--fmt-price p dec)
                                  :size 10.5 :font nfont :weight 'medium
                                  :color (funcall px-col p) :align 'right :valign 'middle)
                            cmds)
                      (push (list :rect :x (- bar-rx bw) :y (- cy 5.0)
                                  :w bw :h 10.0 :radius 1.5 :fill up-bar)
                            cmds)
                      (push (list :text :x rx :y cy :text (format "%d" (round v))
                                  :size 10.0 :font nfont :color sec-col :align 'right :valign 'middle)
                            cmds)
                      (when (numberp p) (push (list y (+ y 19.0) p 'short) hit-rows))
                      (setq y (+ y 19.0))))
                  ;; 5. Divider 1 + 2x4 Market Internals
                  (setq y (+ y 5.0))
                  (push (list :line :x1 pad-x :y1 y :x2 rx :y2 y :stroke bd-sub :line-width 1.0) cmds)
                  (setq y (+ y 7.0))
                  (let* ((col-gap 12.0)
                         (col-w (* 0.5 (- inner-w col-gap)))
                         (x0r (+ pad-x col-w))
                         (x1 (+ x0r col-gap))
                         (rows
                          `((("均价" ,(egaf-market-ui--fmt-price (plist-get f5 :avg_price) dec) ,txt-col)
                             ("量比" ,(if (plist-get f5 :vol_ratio) (format "%.2f" (plist-get f5 :vol_ratio)) "—") ,txt-col))
                            (("换手" ,(if (plist-get f5 :turnover_pct) (format "%.2f%%" (plist-get f5 :turnover_pct)) "—") ,txt-col)
                             ("振幅" ,(if (plist-get f5 :amplitude_pct) (format "%.2f%%" (plist-get f5 :amplitude_pct)) "—") ,txt-col))
                            (("外盘" ,(egaf-market-ui--fmt-compact (plist-get f5 :outer_vol)) ,up-col)
                             ("内盘" ,(egaf-market-ui--fmt-compact (plist-get f5 :inner_vol)) ,dn-col))
                            (("涨停" ,(let ((lu (plist-get f5 :limit_up)))
                                       (if (and (numberp lu) (> lu 0.0))
                                           (egaf-market-ui--fmt-price lu dec)
                                         "—"))
                              ,up-col)
                             ("跌停" ,(let ((ld (plist-get f5 :limit_down)))
                                       (if (and (numberp ld) (> ld 0.0))
                                           (egaf-market-ui--fmt-price ld dec)
                                         "—"))
                              ,dn-col)))))
                    (dolist (pair rows)
                      (let ((l (car pair)) (r (cadr pair)) (cy (+ y 8.5)))
                        (push (list :text :x pad-x :y cy :text (nth 0 l) :size 10.0 :color muted-col :valign 'middle) cmds)
                        (push (list :text :x x0r :y cy :text (nth 1 l) :size 10.0 :font nfont :color (nth 2 l) :align 'right :valign 'middle) cmds)
                        (push (list :text :x x1 :y cy :text (nth 0 r) :size 10.0 :color muted-col :valign 'middle) cmds)
                        (push (list :text :x rx :y cy :text (nth 1 r) :size 10.0 :font nfont :color (nth 2 r) :align 'right :valign 'middle) cmds)
                        (setq y (+ y 18.0)))))
                  (egaf-untracked (egaf-set-value hit-rows-ref (nreverse hit-rows)))
                  (nreverse cmds))))
             ;; Interactive `逐笔明细' Header with 1-Click `↓最新在下 / ↑最新在上' Toggle Button
             (egaf-hstack
              :key (if in-drawer 'f5-ticks-dhdr 'f5-ticks-hdr)
              :id (if in-drawer 'mkt-f5-dticks-hdr 'mkt-f5-ticks-hdr)
              :width 'fill :height 25.0 :padding '(0 10) :gap 4.5
              :align 'center :flex-shrink 0.0
              :border-top (list 1.0 bd-sub)
              (egaf-text "逐笔明细" :size 10.5 :weight 'bold :color sec-col :ellipsis nil)
              (egaf-market-ui--chip
               (if bottom-p "↓最新在下" "↑最新在上")
               :id (if in-drawer 'mkt-f5-dtick-order 'mkt-f5-tick-order)
               :st st
               :height 18.0 :pad-x 5.5 :radius 3.0 :font-size 9.5
               :tooltip (if bottom-p
                            "当前最新成交在最下方（向上滚动看早盘），点击切换为最新在最上方"
                          "当前最新成交在最上方（向下滚动看早盘），点击切换为最新在最下方")
               :on-click
               (lambda (_e)
                 (let ((nxt (if bottom-p 'top 'bottom)))
                   (egaf-set-value tick-px-ref 0.0)
                   (egaf-batch
                     (egaf-set app :tick-order nxt)
                     (egaf-set app :f5-tick-offset 0))
                   (egaf-market-api-save-settings-async app))))
              (when (> tick-off 0)
                (egaf-market-ui--chip
                 (if bottom-p "回最新↓" "回最新↑")
                 :id (if in-drawer 'mkt-f5-dtick-latest 'mkt-f5-tick-latest)
                 :st st :active t
                 :height 18.0 :pad-x 5.0 :radius 3.0 :font-size 9.0
                 :tooltip "回到最新实时成交位置"
                 :on-click (lambda (_e)
                             (egaf-set-value tick-px-ref 0.0)
                             (egaf-set app :f5-tick-offset 0))))
              (egaf-spacer)
              (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0
                (egaf-box :id (if in-drawer 'mkt-f5-dopen-f1 'mkt-f5-open-f1)
                          :height 18.0 :padding '(0 3) :radius 3.0
                          :align 'center :justify 'center :cursor 'hand
                          :hover (list :bg (egaf-style-get st :surface-hover))
                          :tooltip "打开当日全量逐笔成交明细与大单筛选弹窗 (F1)"
                          :on-click (lambda (_e) (egaf-market-ui-open-ticks-modal app 'ticks))
                  (egaf-text "F1明细" :size 9.5 :font nfont :weight 'medium
                             :color acc-col :ellipsis nil))
                (egaf-text "·" :size 9.5 :color muted-col)
                (egaf-box :id (if in-drawer 'mkt-f5-dopen-f2 'mkt-f5-open-f2)
                          :height 18.0 :padding '(0 3) :radius 3.0
                          :align 'center :justify 'center :cursor 'hand
                          :hover (list :bg (egaf-style-get st :surface-hover))
                          :tooltip "打开当日分价成交筹码分布弹窗 (F2)"
                          :on-click (lambda (_e) (egaf-market-ui-open-ticks-modal app 'levels))
                  (egaf-text "F2分价›" :size 9.5 :font nfont :weight 'medium
                             :color acc-col :ellipsis nil))))
             ;; Bottom Flex-Fill Directly Scrollable Tick-by-Tick Prints (`0' bottom blank gap!)
             (egaf-vector
              :key (if in-drawer 'f5-ticks-dvec 'f5-ticks-vec)
              :id (if in-drawer 'mkt-f5-dticks-vec 'mkt-f5-ticks-vec)
              :width 'fill :height 'fill :min-height 90.0 :flex 1.0 :view-box 'pixel
              :cursor 'hand
              :tooltip "滚轮直接上下翻看全天逐笔分时成交 · 点击任一行带入该笔成交价"
              :on-wheel
              (lambda (ev)
                (let* ((dy (float (or (plist-get ev :dy) 0.0)))
                       (precise (plist-get ev :precise))
                       (raw-step (if precise
                                     (- dy)
                                   (* (- dy) (if (> (abs dy) 12.0) 1.0 54.0))))
                       (step-px (if bottom-p (- raw-step) raw-step))
                       (vis-n (max 1 (or (egaf-value tick-vis-ref) 18)))
                       (max-off (max 0 (- total-ticks vis-n)))
                       (cur-off (min max-off (max 0 (or (egaf-untracked (egaf-get app :f5-tick-offset 0)) 0))))
                       (base-px (let ((p (egaf-value tick-px-ref)))
                                  (if (and (numberp p) (< (abs (- (/ p 18.0) cur-off)) 1.5))
                                      (float p)
                                    (* 18.0 cur-off))))
                       (next-px (min (* 18.0 max-off) (max 0.0 (+ base-px step-px))))
                       (next-off (min max-off (max 0 (round (/ next-px 18.0))))))
                  (egaf-set-value tick-px-ref next-px)
                  (unless (= next-off cur-off)
                    (egaf-set app :f5-tick-offset next-off)
                    (when (and (< (- total-ticks (+ next-off vis-n)) 15)
                               (not (equal (egaf-untracked (egaf-get app :dock-ticks-sym)) sym)))
                      (egaf-market-api-ensure-dock-ticks app sym)))))
              :on-click
              (lambda (ev)
                (when-let* ((ly (plist-get ev :local-y)))
                  (let* ((vis-n (max 1 (or (egaf-value tick-vis-ref) 18)))
                         (eff-off (min (max 0 (- total-ticks vis-n)) tick-off))
                         (slice-len (max 0 (min vis-n (- total-ticks eff-off))))
                         (k (max 0 (floor (/ (- ly 2.0) 18.0))))
                         (ridx (and (< k slice-len)
                                    (if bottom-p
                                        (+ eff-off (- slice-len 1 k))
                                      (+ eff-off k))))
                         (tk (and ridx (< ridx total-ticks) (nth ridx all-ticks)))
                         (tpx (plist-get tk :price)))
                    (when (and (numberp tpx) (> tpx 0))
                      (egaf-market-ui-open-ticket
                       app :symbol sym
                       :side (if (equal (plist-get tk :dir) "S") 'short 'long)
                       :price tpx)
                      (egaf-ui-notify
                       app (format "已带入 %s 逐笔价 %s"
                                   (or (plist-get tk :time) "")
                                   (egaf-market-ui--fmt-price tpx dec))
                       :variant 'info :duration 1.6 :placement 'top-center)))))
              :render
              (lambda (w h)
                (let* ((pad-x 10.0)
                       (inner-w (max 160.0 (- w (* 2.0 pad-x))))
                       (rx (- w pad-x))
                       (row-h 18.0)
                       (vis-rows (max 1 (floor (/ (max row-h (- h 4.0)) row-h))))
                       (max-off (max 0 (- total-ticks vis-rows)))
                       (eff-off (min max-off tick-off))
                       (raw-slice (and all-ticks (seq-take (nthcdr eff-off all-ticks) vis-rows)))
                       (slice (if bottom-p (nreverse raw-slice) raw-slice))
                       (y 2.0)
                       (cmds nil))
                  (egaf-untracked (egaf-set-value tick-vis-ref vis-rows))
                  (if (null slice)
                      (push (list :text :x pad-x :y 12.0 :text "暂无逐笔成交数据"
                                  :size 10.0 :color muted-col :valign 'middle)
                            cmds)
                    (let ((tk-px-x (+ pad-x (* inner-w 0.56)))
                          (tk-arr-x (+ pad-x (* inner-w 0.56) 9.0)))
                      (dolist (tk slice)
                        (let* ((dir (plist-get tk :dir))
                               (vol (round (or (plist-get tk :vol) 0)))
                               (big-lot-p (or (plist-get tk :big) (>= vol 200)))
                               (dcol (cond ((equal dir "B") up-col)
                                           ((equal dir "S") dn-col)
                                           (t muted-col)))
                               (cy (+ y 8.75)))
                          (push (list :text :x pad-x :y cy :text (or (plist-get tk :time) "")
                                      :size 9.5 :font nfont :color muted-col :valign 'middle)
                                cmds)
                          (push (list :text :x tk-px-x :y cy
                                      :text (egaf-market-ui--fmt-price (plist-get tk :price) dec)
                                      :size 10.0 :font nfont
                                      :color (funcall px-col (plist-get tk :price))
                                      :align 'right :valign 'middle)
                                cmds)
                          (when (member dir '("B" "S"))
                            (dolist (ac (egaf-market-ui--dir-arrow-cmds
                                         tk-arr-x cy 8.8 (equal dir "B") dcol))
                              (push ac cmds)))
                          (push (list :text :x rx :y cy
                                      :text (if (>= vol 100000)
                                                (egaf-market-ui--fmt-compact vol)
                                              (format "%d" vol))
                                      :size 10.0 :font nfont
                                      :weight (if big-lot-p 'bold 'normal)
                                      :color (if big-lot-p dcol sec-col)
                                      :align 'right :valign 'middle)
                                cmds)
                          (setq y (+ y row-h))))
                      ;; Subtle proportional scrollbar thumb when total-ticks > vis-rows
                      (when (> total-ticks vis-rows)
                        (let* ((track-h (max 24.0 (- h 6.0)))
                               (thumb-h (max 16.0 (* track-h (/ (float vis-rows) (float total-ticks)))))
                               (ratio (if bottom-p
                                          (/ (float (- max-off eff-off)) (float (max 1 max-off)))
                                        (/ (float eff-off) (float (max 1 max-off)))))
                               (thumb-y (+ 3.0 (* (- track-h thumb-h) ratio))))
                          (push (list :rect :x (- w 3.5) :y thumb-y :w 2.5 :h thumb-h :radius 1.25
                                      :fill (egaf-color-alpha muted-col (if (> eff-off 0) 0.50 0.24)))
                                cmds)))))
                  (nreverse cmds)))))))
      (t
       (egaf-scroll
        :key (if in-drawer 'f5-dscroll 'f5-scroll)
        :scroll-id (if in-drawer 'mkt-f5-dscroll 'mkt-f5-scroll)
        :width 'fill :flex 1.0
        (pcase sub
          ('brief
           (let ((ind-s (plist-get f5 :industry))
                 (reg-s (plist-get f5 :region)))
             (egaf-vstack :width 'fill :padding '(10 10) :gap 8.0
               (when (or (and (stringp ind-s) (not (string-empty-p ind-s)))
                         (and (stringp reg-s) (not (string-empty-p reg-s))))
                 (egaf-hstack :width 'fill :gap 7.0 :wrap t :align 'center
                   (when (and (stringp ind-s) (not (string-empty-p ind-s)))
                     (egaf-market-ui--meta-label ind-s :variant 'accent :size 11.0 :weight 'medium :style st))
                   (when (and (stringp ind-s) (not (string-empty-p ind-s))
                              (stringp reg-s) (not (string-empty-p reg-s)))
                     (egaf-market-ui--meta-sep st 10.0))
                   (when (and (stringp reg-s) (not (string-empty-p reg-s)))
                     (egaf-market-ui--meta-label reg-s :variant 'muted :size 10.5 :style st))))
               (egaf-ui-kv-list
                `(("总市值"     . ,(egaf-market-ui--fmt-compact (plist-get f5 :total_cap)))
                  ("流通市值"   . ,(egaf-market-ui--fmt-compact (plist-get f5 :float_cap)))
                  ("市盈 PE(TTM)" . ,(if (plist-get f5 :pe_ttm) (format "%.2f" (plist-get f5 :pe_ttm)) "—"))
                  ("市盈 PE(动)"  . ,(if (plist-get f5 :pe_dyn) (format "%.2f" (plist-get f5 :pe_dyn)) "—"))
                  ("市净率 PB"    . ,(if (plist-get f5 :pb) (format "%.2f" (plist-get f5 :pb)) "—"))
                  ("净资产 ROE"   . ,(if (plist-get f5 :roe) (format "%.2f%%" (plist-get f5 :roe)) "—"))
                  ("销售毛利率"   . ,(if (plist-get f5 :gross_margin) (format "%.2f%%" (plist-get f5 :gross_margin)) "—"))
                  ("销售净利率"   . ,(if (plist-get f5 :net_margin) (format "%.2f%%" (plist-get f5 :net_margin)) "—"))
                  ("最新营收"     . ,(egaf-market-ui--fmt-compact (plist-get f5 :revenue)))
                  ("营收同比"     . ,(egaf-market-ui--fmt-pct (plist-get f5 :rev_yoy)))
                  ("净利同比"     . ,(egaf-market-ui--fmt-pct (plist-get f5 :profit_yoy)))
                  ("资产负债率"   . ,(if (plist-get f5 :debt_ratio) (format "%.2f%%" (plist-get f5 :debt_ratio)) "—")))
                :row-height 22.0 :font-size 11.0)
               (egaf-ui-button "打开 F9 深度财务与股东投研 ›"
                            :id 'mkt-f5-goto-f9 :variant 'secondary :size 'xs :width 'fill
                            :on-click (lambda (_e) (egaf-market-ui-switch-tab app 'f9))))))
          ('flow
           (let* ((main (or (plist-get f5 :main_inflow) 0.0))
                  (sup (or (plist-get f5 :super_inflow) 0.0))
                  (lrg (or (plist-get f5 :large_inflow) 0.0))
                  (med (or (plist-get f5 :med_inflow) 0.0))
                  (sml (or (plist-get f5 :small_inflow) 0.0))
                  (fmax (max 1.0 (abs main) (abs sup) (abs lrg) (abs med) (abs sml))))
             (egaf-vstack :width 'fill :padding '(10 10) :gap 9.0
               (egaf-vstack :width 'fill :padding '(8 10) :gap 3.0 :radius 4.0
                            :bg (egaf-style-get st :bg-subtle)
                            :border (list 1.0 (egaf-style-get st :border-subtle))
                 (egaf-text "今日主力净流入" :size 10.5 :color (egaf-style-get st :text-muted))
                 (egaf-text (egaf-market-ui--fmt-signed-compact (plist-get f5 :main_inflow))
                            :size 16.0 :font nfont :weight 'bold
                            :color (egaf-market-ui--delta-color app st main)))
               (mapcar
                (lambda (row)
                  (let* ((lbl (car row))
                         (val (cdr row))
                         (vnum (float (or val 0.0)))
                         (col (egaf-market-ui--delta-color app st vnum))
                         (pct-w (* 100.0 (min 1.0 (/ (abs vnum) fmax)))))
                    (egaf-vstack :width 'fill :gap 3.0
                      (egaf-hstack :width 'fill :justify 'between
                        (egaf-text lbl :size 10.5 :color (egaf-style-get st :text-secondary))
                        (egaf-text (egaf-market-ui--fmt-signed-compact val)
                                   :size 10.5 :font nfont :weight 'bold :color col))
                      (egaf-hstack :width 'fill :height 6.0 :radius 2.0 :overflow 'hidden
                                   :bg (egaf-style-get st :track)
                        (egaf-box :width (max 3.0 (* 2.2 pct-w)) :height 'fill :bg col)))))
                `(("超大单净额" . ,(plist-get f5 :super_inflow))
                  ("大单净额"   . ,(plist-get f5 :large_inflow))
                  ("中单净额"   . ,(plist-get f5 :med_inflow))
                  ("小单净额"   . ,(plist-get f5 :small_inflow))))
               (egaf-ui-button "查看近 15 日主力资金趋势 (F9) ›"
                            :variant 'ghost :size 'xs :width 'fill
                            :on-click (lambda (_e) (egaf-market-ui-switch-tab app 'f9))))))
          (_ ;; `radar'
           (let ((ritems (egaf-get app :radar-items)))
             (egaf-vstack :id 'mkt-f5-radar-scroll :width 'fill :padding '(8 10) :gap 6.0
               (egaf-hstack :width 'fill :justify 'between :align 'center
                 (egaf-text "盘口大单与封板异动雷达" :size 10.5 :weight 'bold
                            :color (egaf-style-get st :text-secondary))
                 (egaf-market-ui--chip
                  "刷新" :id 'mkt-f5-radar-refresh :st st :filled-idle t
                  :height 19.0 :pad-x 6.5 :font-size 9.5
                  :on-click (lambda (_e) (egaf-market-api-load-radar app))))
               (if (null ritems)
                   (egaf-text "正在同步全市场盘口实时异动流…"
                              :size 10.5 :color (egaf-style-get st :text-muted))
                 (mapcar
                  (lambda (ri)
                    (let* ((rsym (plist-get ri :symbol))
                           (rnm (or (plist-get ri :name) ""))
                           (rtag (or (plist-get ri :tag) "异动"))
                           (rbull (plist-get ri :bull))
                           (rcol (if rbull up-col dn-col)))
                      (egaf-hstack :width 'fill :height 22.0 :padding '(0 4) :gap 5.0 :radius 3.0
                                   :align 'center :cursor 'hand
                                   :hover (list :bg (egaf-style-get st :surface-hover))
                                   :on-click (lambda (_e) (egaf-market-api-select-symbol app rsym))
                        (egaf-text (or (plist-get ri :time) "") :width 46.0 :size 9.5 :font nfont
                                   :color (egaf-style-get st :text-muted) :flex-shrink 0.0)
                        (egaf-text rnm :width 60.0 :size 10.5 :weight 'medium
                                   :color (egaf-style-get st :text) :ellipsis t :flex-shrink 0.0)
                        (egaf-text rtag :size 9.5 :weight 'bold :color rcol
                                   :flex-shrink 0.0 :ellipsis nil)
                        (egaf-text (or (plist-get ri :detail) "") :flex 1.0 :align 'right
                                   :size 9.5 :font nfont :color rcol :ellipsis t))))
                  (seq-take ritems 28)))))))))))))

(egaf-defcomponent egaf-market-f5-pane (&key in-drawer dock-w)
  "Isolated reactive F5 5-Level Order Book & Tick Stream component."
  (let ((app (egaf-use-app))
        (st (egaf-use-style)))
    (egaf-market-ui--render-f5-dock app st in-drawer dock-w)))

(egaf-defcomponent egaf-market-watchlist-pane (&key watch-w)
  "Isolated reactive Watchlist Dock component."
  (let ((app (egaf-use-app))
        (st (egaf-use-style)))
    (egaf-market-ui--render-watchlist-pane app st (or watch-w 248.0))))

(defun egaf-market-ui--render-multi-chart-grid (app st chart-w layout main-ind sub-ind up-col dn-col)
  "Render `1x2', `2x2', or `mtf' (`分时+日K+周K') multi-chart stage for CHART-W."
  (let* ((nfont (egaf-market-ui--num-font st))
         (focus-slot (or (egaf-get app :grid-focus) 0))
         (gsyms (or (egaf-get app :grid-symbols)
                    '("sh601899" "hk00700" "yh_NVDA" "sh000300")))
         (gklines (or (egaf-get app :grid-klines) (list nil nil nil nil)))
         (main-kl (egaf-get app :kline))
         (main-sym (or (egaf-get app :selected-symbol) "sh601899"))
         (per (or (egaf-get app :period) "1D"))
         (stack-p (< chart-w 560.0))
         (render-cell
          (lambda (slot csym cper badge-lbl)
            (let* ((live-main-p (and (equal csym main-sym) (equal cper per)))
                   (kl (or (nth slot gklines)
                           (and (equal csym (plist-get main-kl :symbol))
                                (equal cper (plist-get main-kl :period))
                                main-kl)))
                   (q (or (and live-main-p (egaf-get app :live-quote))
                          (plist-get kl :quote)))
                   (cnm (or (plist-get q :name) (plist-get kl :name) csym))
                   (cpx (plist-get q :last))
                   (cdec (plist-get q :decimals))
                   (cpct (plist-get q :change_pct))
                   (cdcol (egaf-market-ui--delta-color app st cpct))
                   (focused (and (not (eq layout 'mtf)) (= slot focus-slot))))
              (egaf-vstack
               :key (format "mgrid-cell-%s-%d" layout slot)
               :id (intern (format "mkt-grid-cell-%d" slot))
               :width 'fill :height 'fill :flex 1.0 :cursor 'hand
               :bg (egaf-style-get st :bg)
               :border (list 1.0 (if focused
                                     (egaf-style-get st :accent)
                                   (egaf-style-get st :border)))
               :on-click (lambda (_e)
                           (if (eq layout 'mtf)
                               (progn
                                 (egaf-set app :chart-layout '1x1)
                                 (egaf-market-api-select-symbol app csym cper))
                             (egaf-batch
                               (egaf-set app :grid-focus slot)
                               (egaf-set app :selected-symbol csym))))
               (egaf-hstack
                :id (intern (format "mkt-grid-hdr-%d" slot))
                :width 'fill :height 26.0 :padding '(0 8) :gap 6.0 :align 'center
                :bg (if focused
                        (egaf-style-get st :accent-soft)
                      (egaf-style-get st :surface))
                :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                (egaf-text cnm :size 11.5 :weight 'bold
                           :color (egaf-style-get st :text) :ellipsis t)
                (egaf-market-ui--meta-sep st 10.0)
                (egaf-text badge-lbl :size 10.0 :font nfont
                           :color (egaf-style-get st :text-muted) :ellipsis nil)
                (egaf-spacer)
                (when (numberp cpx)
                  (egaf-text (egaf-market-ui--fmt-price cpx cdec)
                             :size 11.0 :font nfont :weight 'bold :color cdcol :ellipsis nil))
                (when (numberp cpct)
                  (egaf-text (egaf-market-ui--fmt-pct cpct)
                             :size 10.5 :font nfont :color cdcol :ellipsis nil))
                (egaf-box :id (intern (format "mkt-grid-max-%d" slot))
                          :width 20.0 :height 18.0 :radius 3.0 :cursor 'hand
                          :align 'center :justify 'center
                          :tooltip "最大化回单图精研"
                          :hover (list :bg (egaf-style-get st :surface-hover))
                          :on-click (lambda (ev)
                                      (egaf-stop-propagation ev)
                                      (egaf-set app :chart-layout '1x1)
                                      (egaf-market-api-select-symbol app csym cper))
                  (egaf-text "⤢" :size 10.5 :color (egaf-style-get st :text-muted))))
               (egaf-market-kline-chart
                :key (format "mgrid-kl-%s-%d-%s-%s" layout slot csym cper)
                :compact t :live-bars live-main-p :flex 1.0
                :symbol csym :period cper
                :mode (or (plist-get kl :mode)
                          (if (member cper '("1d" "5d")) "intraday" "candle"))
                :prev-close (or (plist-get kl :prev_close) (plist-get q :prev_close))
                :main-ind main-ind :sub-ind sub-ind
                :bars (plist-get kl :bars)
                :up-color up-col :down-color dn-col :decimals cdec))))))
    (pcase layout
      ('1x2
       (if stack-p
           (egaf-vstack :key 'mgrid-1x2-v :id 'mkt-multi-grid
                        :gap 4.0 :padding 4.0 :width 'fill :height 'fill :flex 1.0
                        :bg (egaf-style-get st :bg-subtle)
             (funcall render-cell 0 (or (nth 0 gsyms) main-sym) per per)
             (funcall render-cell 1 (or (nth 1 gsyms) "hk00700") per per))
         (egaf-hstack :key 'mgrid-1x2 :id 'mkt-multi-grid
                      :gap 4.0 :padding 4.0 :width 'fill :height 'fill :flex 1.0
                      :bg (egaf-style-get st :bg-subtle)
           (funcall render-cell 0 (or (nth 0 gsyms) main-sym) per per)
           (funcall render-cell 1 (or (nth 1 gsyms) "hk00700") per per))))
      ('2x2
       (if stack-p
           (egaf-vstack :key 'mgrid-2x2-v :id 'mkt-multi-grid
                        :gap 4.0 :padding 4.0 :width 'fill :height 'fill :flex 1.0
                        :bg (egaf-style-get st :bg-subtle)
             (funcall render-cell 0 (or (nth 0 gsyms) main-sym) per per)
             (funcall render-cell 1 (or (nth 1 gsyms) "hk00700") per per)
             (funcall render-cell 2 (or (nth 2 gsyms) "yh_NVDA") per per)
             (funcall render-cell 3 (or (nth 3 gsyms) "sh000300") per per))
         (egaf-vstack :key 'mgrid-2x2 :id 'mkt-multi-grid
                      :gap 4.0 :padding 4.0 :width 'fill :height 'fill :flex 1.0
                      :bg (egaf-style-get st :bg-subtle)
           (egaf-hstack :gap 4.0 :width 'fill :height 'fill :flex 1.0
             (funcall render-cell 0 (or (nth 0 gsyms) main-sym) per per)
             (funcall render-cell 1 (or (nth 1 gsyms) "hk00700") per per))
           (egaf-hstack :gap 4.0 :width 'fill :height 'fill :flex 1.0
             (funcall render-cell 2 (or (nth 2 gsyms) "yh_NVDA") per per)
             (funcall render-cell 3 (or (nth 3 gsyms) "sh000300") per per)))))
      ('mtf
       (if stack-p
           (egaf-vstack :key 'mgrid-mtf-v :id 'mkt-multi-grid
                        :gap 4.0 :padding 4.0 :width 'fill :height 'fill :flex 1.0
                        :bg (egaf-style-get st :bg-subtle)
             (funcall render-cell 0 main-sym "1d" "分时")
             (funcall render-cell 1 main-sym "1D" "日K")
             (funcall render-cell 2 main-sym "1W" "周K"))
         (egaf-vstack :key 'mgrid-mtf :id 'mkt-multi-grid
                      :width 'fill :height 'fill :flex 1.0 :padding 4.0 :gap 4.0
                      :bg (egaf-style-get st :bg-subtle)
           (funcall render-cell 0 main-sym "1d" "当日分时")
           (egaf-hstack :gap 4.0 :width 'fill :height 'fill :flex 1.15
             (funcall render-cell 1 main-sym "1D" "日K趋势")
             (funcall render-cell 2 main-sym "1W" "周K大周期"))))))))

(egaf-defcomponent egaf-market-quote-hero (&key chart-w key)
  "Isolated reactive Quote Telemetry Hero Header (0ms root cost on live ticks)."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (cw (float (or chart-w 720.0)))
         (raw-kl (egaf-get app :kline))
         (nfont (egaf-market-ui--num-font st))
         (sym (or (egaf-get app :selected-symbol) (plist-get raw-kl :symbol) "sh601899"))
         (kl (and (equal (plist-get raw-kl :symbol) sym) raw-kl))
         (in-wl (egaf-market-ui--in-watchlist-p app sym))
         (raw-lq (egaf-get app :live-quote))
         (raw-lf5 (egaf-get app :live-f5))
         (q (or (and (equal (plist-get raw-lq :symbol) sym) raw-lq)
                (and (equal (plist-get (plist-get kl :quote) :symbol) sym) (plist-get kl :quote))
                (cl-find sym (append (egaf-untracked (egaf-get app :watchlist))
                                     (egaf-untracked (egaf-get app :benchmarks)))
                         :test #'equal :key (lambda (r) (plist-get r :symbol)))))
         (f5 (or (and (equal (plist-get raw-lf5 :symbol) sym) raw-lf5)
                 (and (equal (plist-get (plist-get kl :f5) :symbol) sym) (plist-get kl :f5))
                 '()))
         (sim-p (egaf-get app :live-simulating nil))
         (nm (or (plist-get q :name) (plist-get kl :name) sym))
         (mkt (or (plist-get q :market) "MKT"))
         (ind-tag (plist-get f5 :industry))
         (last (plist-get q :last))
         (dec (egaf-market-ui--price-decimals
               (or last (plist-get q :prev_close))
               (plist-get q :decimals)))
         (chg (plist-get q :change))
         (pct (plist-get q :change_pct))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (dcol (egaf-market-ui--delta-color app st pct))
         (txt-col (egaf-style-get st :text))
         (mut-col (egaf-style-get st :text-muted))
         (sec-col (egaf-style-get st :text-secondary))
         (kv-cell
          (lambda (lbl val &optional vcol)
            (egaf-hstack :justify 'between :gap 4.0 :align 'center
              (egaf-text lbl :size 10.0 :color mut-col :ellipsis nil)
              (egaf-text val :size 10.0 :font nfont :weight 'medium
                         :color (or vcol txt-col) :ellipsis t)))))
    (egaf-vstack
     :key (or key 'quote-hero)
     :width 'fill :padding '(6 12) :gap 5.0
     :bg (egaf-style-get st :bg)
     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
     :dom-ignore t
     ;; Row 1: Stock Identity & Session Status on Left + Stock Quick Actions on Right
     (egaf-hstack :width 'fill :gap 7.0 :row-gap 4.0 :wrap t :align 'center
       (egaf-hstack :gap 7.0 :align 'center
         (egaf-text nm :size 14.5 :weight 'bold :color txt-col :ellipsis nil)
         (egaf-text (format "%s · %s" (egaf-market-ui--short-code sym) mkt)
                    :size 10.5 :font nfont :color mut-col :ellipsis nil)
         (egaf-market-ui--meta-sep st 11.0)
         (let* ((sess (if sim-p
                          '("仿真竞价" . open)
                        (egaf-market-ui--session-status mkt)))
                (slbl (car sess))
                (sst (cdr sess))
                (scol (cond (sim-p (egaf-style-get st :warning))
                            ((eq sst 'open) (egaf-style-get st :success))
                            ((eq sst 'pre)  (egaf-style-get st :warning))
                            (t              mut-col))))
           (egaf-text slbl :id 'mkt-hero-session :size 10.5 :weight 'medium
                      :color scol :ellipsis nil)))
       (egaf-spacer)
       (egaf-hstack :gap 3.5 :align 'center :wrap t
         (when (and (>= cw 480.0) (stringp ind-tag) (not (string-empty-p ind-tag)))
           (let ((bcode (plist-get f5 :industry_code)))
             (egaf-market-ui--chip
              (format "%s ›" ind-tag)
              :id 'mkt-hero-industry :st st
              :height 21.0 :pad-x 7.0 :radius 4.0 :font-size 10.5
              :tooltip "点击查看该行业板块全部成分股"
              :on-click (lambda (_e)
                          (egaf-set app :tab 'screener)
                          (egaf-market-api-load-screener
                           app (list :board_code (and (stringp bcode)
                                                      (not (string-empty-p bcode))
                                                      bcode)
                                     :board_name ind-tag))))))
         (egaf-market-ui--chip
          (if in-wl "★ 已自选" "+ 自选")
          :id 'mkt-hero-star :st st :active in-wl :gold t
          :height 21.0 :pad-x 7.5 :radius 4.0 :font-size 10.5
          :tooltip "收藏或移出自选列表 (f)"
          :on-click (lambda (_e) (egaf-market-ui-toggle-watchlist app sym)))
         (let ((nd-cnt (length (plist-get kl :note_dates))))
           (egaf-market-ui--chip
            (if (> nd-cnt 0) (format "随手记 %d" nd-cnt) "随手记")
            :id 'mkt-hero-note :st st :active (> nd-cnt 0) :gold (> nd-cnt 0)
            :height 21.0 :pad-x 7.5 :radius 4.0 :font-size 10.5
            :tooltip "打开当前标的原生 GPU 盘面随手记与 K 线时间轴 (n)"
            :on-click (lambda (_e) (egaf-market-ui-open-notes app sym))))
         (egaf-market-ui--chip
          "F9 深度 ›"
          :id 'mkt-hero-f9 :st st
          :height 21.0 :pad-x 7.5 :radius 4.0 :font-size 10.5
          :tooltip "打开公司 F9 财务、主营、股东与公告 (3)"
          :on-click (lambda (_e) (egaf-market-ui-switch-tab app 'f9)))
         (egaf-market-ui--chip
          "AI 诊股"
          :id 'mkt-hero-ai :st st
          :active (and (egaf-get app :ai-streaming)
                       (equal (egaf-get app :ai-scope) "stock"))
          :height 21.0 :pad-x 7.0 :radius 4.0 :font-size 10.5
          :tooltip "基于当前标的实时五档、筹码峰与 F9 估值分位执行 AI 深度诊股 (A)"
          :on-click (lambda (_e) (egaf-market-ui-open-ai app "stock" t)))
         (when (>= cw 560.0)
           (egaf-market-ui--chip
            "档案 ▾"
            :id 'mkt-hero-dossier :st st
            :height 21.0 :pad-x 7.0 :radius 4.0 :font-size 10.5
            :tooltip "Org 投研档案、周期深链与高清 SVG 图表内联导出"
            :on-click
            (lambda (ev)
              (egaf-ui-popup-menu
               app ev
               `(("生成完整 Org 投研档案 (*Market Dossier*)"
                  ,(lambda (_e)
                     (when (fboundp 'egaf-market-export-dossier)
                       (funcall 'egaf-market-export-dossier sym))))
                 ("插入 / 复制当前标的 Org 周期深链 ([[market:代码::周期]])"
                  ,(lambda (_e)
                     (when (fboundp 'egaf-market-org-insert-link)
                       (funcall 'egaf-market-org-insert-link))))
                 ("导出高清 SVG 图表并内嵌 Org 文档"
                  ,(lambda (_e)
                     (when (fboundp 'egaf-market-org-insert-chart)
                       (funcall 'egaf-market-org-insert-chart)))))))))))
     ;; Row 2: Live Big Price on Left + Adaptive Full-Width Proportional Metrics Matrix on Right
     (egaf-hstack :width 'fill :gap 14.0 :align 'center
       (egaf-hstack :gap 8.0 :align 'baseline :flex-shrink 0.0
         (egaf-text (egaf-market-ui--fmt-price last dec)
                    :id 'mkt-hero-px
                    :size 19.0 :font nfont :weight 'bold :color dcol :ellipsis nil)
         (egaf-text (egaf-market-ui--fmt-pct pct)
                    :id 'mkt-hero-pct
                    :size 13.0 :font nfont :weight 'bold :color dcol :ellipsis nil)
         (egaf-text (format "(%s)"
                            (egaf-market-ui--fmt-delta chg (or last (plist-get q :prev_close)) dec))
                    :id 'mkt-hero-chg
                    :size 11.0 :font nfont :weight 'medium :color dcol :ellipsis nil))
       (when (>= cw 520.0)
         (egaf-box :width 1.0 :height 26.0 :flex-shrink 0.0
                   :bg (egaf-style-get st :border-subtle)))
       (cond
        ((>= cw 1040.0)
         (egaf-grid :cols (make-list 6 '(:fr 1)) :gap 16.0 :row-gap 4.0 :flex 1.0 :width 'fill
           (funcall kv-cell "今开" (egaf-market-ui--fmt-price (plist-get q :open) dec))
           (funcall kv-cell "最高" (egaf-market-ui--fmt-price (plist-get q :high) dec) up-col)
           (funcall kv-cell "成交额" (egaf-market-ui--fmt-compact (plist-get q :amount)))
           (funcall kv-cell "换手率" (if (plist-get f5 :turnover_pct) (format "%.2f%%" (plist-get f5 :turnover_pct)) "—"))
           (funcall kv-cell "总市值" (egaf-market-ui--fmt-compact (plist-get f5 :total_cap)))
           (funcall kv-cell "市盈TTM" (if (plist-get f5 :pe_ttm) (format "%.2f" (plist-get f5 :pe_ttm)) "—"))
           (funcall kv-cell "昨收" (egaf-market-ui--fmt-price (plist-get q :prev_close) dec) sec-col)
           (funcall kv-cell "最低" (egaf-market-ui--fmt-price (plist-get q :low) dec) dn-col)
           (funcall kv-cell "成交量" (egaf-market-ui--fmt-compact (plist-get q :volume)))
           (funcall kv-cell "量比" (if (plist-get f5 :vol_ratio) (format "%.2f" (plist-get f5 :vol_ratio)) "—"))
           (funcall kv-cell "流通值" (egaf-market-ui--fmt-compact (plist-get f5 :float_cap)))
           (funcall kv-cell "市净PB" (if (plist-get f5 :pb) (format "%.2f" (plist-get f5 :pb)) "—"))))
        ((>= cw 720.0)
         (egaf-grid :cols (make-list 5 '(:fr 1)) :gap 14.0 :row-gap 4.0 :flex 1.0 :width 'fill
           (funcall kv-cell "今开" (egaf-market-ui--fmt-price (plist-get q :open) dec))
           (funcall kv-cell "最高" (egaf-market-ui--fmt-price (plist-get q :high) dec) up-col)
           (funcall kv-cell "成交额" (egaf-market-ui--fmt-compact (plist-get q :amount)))
           (funcall kv-cell "换手率" (if (plist-get f5 :turnover_pct) (format "%.2f%%" (plist-get f5 :turnover_pct)) "—"))
           (funcall kv-cell "总市值" (egaf-market-ui--fmt-compact (plist-get f5 :total_cap)))
           (funcall kv-cell "昨收" (egaf-market-ui--fmt-price (plist-get q :prev_close) dec) sec-col)
           (funcall kv-cell "最低" (egaf-market-ui--fmt-price (plist-get q :low) dec) dn-col)
           (funcall kv-cell "振幅" (if (plist-get f5 :amplitude_pct) (format "%.2f%%" (plist-get f5 :amplitude_pct)) "—"))
           (funcall kv-cell "量比" (if (plist-get f5 :vol_ratio) (format "%.2f" (plist-get f5 :vol_ratio)) "—"))
           (funcall kv-cell "市盈TTM" (if (plist-get f5 :pe_ttm) (format "%.2f" (plist-get f5 :pe_ttm)) "—"))))
        ((>= cw 520.0)
         (egaf-grid :cols (make-list 3 '(:fr 1)) :gap 10.0 :row-gap 4.0 :flex 1.0 :width 'fill
           (funcall kv-cell "最高" (egaf-market-ui--fmt-price (plist-get q :high) dec) up-col)
           (funcall kv-cell "今开" (egaf-market-ui--fmt-price (plist-get q :open) dec))
           (funcall kv-cell "成交额" (egaf-market-ui--fmt-compact (plist-get q :amount)))
           (funcall kv-cell "最低" (egaf-market-ui--fmt-price (plist-get q :low) dec) dn-col)
           (funcall kv-cell "昨收" (egaf-market-ui--fmt-price (plist-get q :prev_close) dec) sec-col)
           (funcall kv-cell "换手/PE"
                    (format "%s/%s"
                            (if (plist-get f5 :turnover_pct) (format "%.1f%%" (plist-get f5 :turnover_pct)) "—")
                            (if (plist-get f5 :pe_ttm) (format "%.1f" (plist-get f5 :pe_ttm)) "—")))))
        (t
         (egaf-spacer)))))))

(egaf-defcomponent egaf-market-statusbar-right (&key vw key)
  "Isolated reactive statusbar ticker and stream clock."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (q (or (egaf-get app :live-quote)
                (plist-get (egaf-untracked (egaf-get app :kline)) :quote)))
         (updated (or (egaf-get app :updated-at) "—"))
         (smode (or (egaf-get app :stream-mode) "poll"))
         (sim-p (egaf-get app :live-simulating nil))
         (mode-tag (cond (sim-p "仿真流")
                         ((equal smode "sse") "SSE实时")
                         ((equal smode "fast-stream") "极速流")
                         (t "更新"))))
    (egaf-hstack :key (or key 'sb-live-right) :gap 10.0 :align 'center :dom-ignore t
      (when (and (>= (float (or vw 1280.0)) 560.0) (plist-get q :name))
        (egaf-text (format "%s %s (%s)"
                           (plist-get q :name)
                           (egaf-market-ui--fmt-price (plist-get q :last) (plist-get q :decimals))
                           (egaf-market-ui--fmt-pct (plist-get q :change_pct)))
                   :size 10.5 :font nfont :weight 'medium
                   :color (egaf-market-ui--delta-color app st (plist-get q :change_pct))
                   :ellipsis nil))
      (egaf-text (format "%s %s" mode-tag updated)
                 :size 10.5 :font nfont
                 :color (egaf-style-get st :text-muted) :ellipsis nil))))

(egaf-defcomponent egaf-market-chart-ribbon (&key sym period adj intra-p ndraw)
  "Single-row period tabs on left & clearly separated chart action tools on right."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (clayout (or (egaf-get app :chart-layout) '1x1))
         (ovl-sym (egaf-get app :overlay-symbol))
         (ovl-kl (egaf-get app :overlay-kline))
         (ovl-nm (or (plist-get ovl-kl :name)
                     (plist-get (plist-get ovl-kl :quote) :name)
                     ovl-sym))
         (ruler-on (or (egaf-get app :ruler-active)
                       (integerp (egaf-get app :ruler-a))))
         (dtool (egaf-get app :draw-tool nil))
         (show-cyq (egaf-get app :show-cyq nil))
         (bt-open (egaf-get app :backtest-open nil))
         (adj-lbl (pcase adj
                    ("none" "不复权 ▾")
                    ("hfq"  "后复权 ▾")
                    (_      "前复权 ▾")))
         (layout-lbl (pcase clayout
                       ('1x2 "双图1×2 ▾")
                       ('2x2 "四图2×2 ▾")
                       ('mtf "三周期 ▾")
                       (_ "多图 ▾"))))
    (egaf-hstack
     :key 'chart-ribbon
     :width 'fill :min-height 30.0 :padding '(2 10)
     :gap 6.0 :row-gap 3.0 :wrap t :align 'center
     :bg (egaf-style-get st :bg)
     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
     :dom-ignore t
     ;; Left Zone: 12 Timeframe Tabs (`分时' .. `年K')
     (egaf-hstack :gap 1.5 :row-gap 2.0 :wrap t :align 'center
       (mapcar
        (lambda (tf)
          (let ((pcode (car tf))
                (lbl (cdr tf)))
            (egaf-market-ui--period-tab
             lbl :key (format "tf-%s" pcode) :id (intern (format "mkt-tf-%s" pcode))
             :st st :active (equal period pcode)
             :height 23.0 :pad-x 5.5 :font-size 10.5 :font nfont
             :on-click (lambda (_e)
                         (let ((cur-sym (or (egaf-untracked (egaf-get app :selected-symbol)) sym))
                               (cur-adj (or (egaf-untracked (egaf-get app :adj)) adj)))
                           (egaf-market-api-select-symbol app cur-sym pcode cur-adj))))))
        '(("1d" . "分时") ("5d" . "5日") ("1m" . "1分") ("5m" . "5分")
          ("15m" . "15分") ("30m" . "30分") ("60m" . "60分")
          ("1D" . "日K") ("1W" . "周K") ("1M" . "月K")
          ("1Q" . "季K") ("1Y" . "年K"))))
     (egaf-spacer)
     ;; Right Zone: Call Auction / Price Adjustment Selector + Interactive Chart Action Tools
     (egaf-hstack :gap 3.0 :row-gap 3.0 :wrap t :align 'center
       (when (and intra-p (egaf-market-api-cn-auction-capable-p sym period))
         (let ((auc-on (egaf-market-api-want-auction-p app sym period)))
           (egaf-market-ui--chip
            "竞价" :id 'mkt-btn-auction :st st
            :active auc-on
            :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0
            :tooltip "展开 / 折叠 A 股 09:15~09:25 早盘集合竞价撮合曲线与成交量"
            :on-click
            (lambda (_e)
              (let ((now-on (egaf-market-api-toggle-auction app)))
                (egaf-ui-notify
                 app (if now-on
                         "已展开 09:15~09:25 集合竞价走势"
                       "已收起集合竞价前导区")
                 :variant 'info :duration 1.6 :placement 'top-center))))))
       (when (and intra-p (egaf-market-api-cn-auction-capable-p sym period))
         (egaf-market-ui--meta-sep st 10.5))
       (unless intra-p
         (egaf-market-ui--chip
          adj-lbl :id 'mkt-adj-menu :st st
          :active (not (equal adj "qfq"))
          :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0
          :tooltip "除权复权方式：默认「前复权」自动消除分红送股价格跳空缺口，适合看均线与趋势"
          :on-click
          (lambda (ev)
            (let ((set-adj
                   (lambda (k)
                     (let ((cur-sym (or (egaf-untracked (egaf-get app :selected-symbol)) sym))
                           (cur-per (or (egaf-untracked (egaf-get app :period)) period)))
                       (egaf-market-api-select-symbol app cur-sym cur-per k))
                     (egaf-market-api-save-settings app))))
              (egaf-ui-popup-menu
               app ev
               `((,(format "%s前复权 — 消除分红送股缺口，看趋势最准 (推荐)"
                           (if (equal adj "qfq") "✓ " "  "))
                  ,(lambda (_e) (funcall set-adj "qfq")))
                 (,(format "%s不复权 — 显示历史当天实际除权成交价"
                           (if (equal adj "none") "✓ " "  "))
                  ,(lambda (_e) (funcall set-adj "none")))
                 (,(format "%s后复权 — 按上市首日基准还原累计真实复利"
                           (if (equal adj "hfq") "✓ " "  "))
                  ,(lambda (_e) (funcall set-adj "hfq")))))))))
       (unless intra-p
         (egaf-market-ui--meta-sep st 10.5))
       (egaf-hstack :gap 2.5 :align 'center :flex-shrink 0.0
         (egaf-market-ui--chip
          layout-lbl :id 'mkt-btn-layout :st st
          :active (not (eq clayout '1x1))
          :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0
          :tooltip "多图同屏布局：切换单图 / 双图对比 / 四图看盘 / 同股三周期共振 (快捷键 v)"
          :on-click
          (lambda (ev)
            (egaf-ui-popup-menu
             app ev
             `(("▣ 单图精研 (1×1)"
                ,(lambda (_e) (egaf-market-ui-set-chart-layout app '1x1)))
               ("◫ 双图同屏对比 (1×2)"
                ,(lambda (_e) (egaf-market-ui-set-chart-layout app '1x2)))
               ("⊞ 四图同屏看盘 (2×2)"
                ,(lambda (_e) (egaf-market-ui-set-chart-layout app '2x2)))
               ("▤ 同股三周期共振 (分时+日K+周K)"
                ,(lambda (_e) (egaf-market-ui-set-chart-layout app 'mtf)))))))
         (when (and (eq clayout '1x1) (not intra-p))
           (egaf-market-ui--chip
            (if ovl-sym (format "对比:%s ×" ovl-nm) "+对比")
            :id 'mkt-btn-overlay :st st
            :active (not (null ovl-sym))
            :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0
            :tooltip "叠加对比：在当前 K 线上叠加沪深300/大盘或同行股票的相对强弱走势"
            :on-click
            (lambda (ev)
              (if ovl-sym
                  (egaf-market-api-load-overlay app nil)
                (egaf-ui-popup-menu
                 app ev
                 `(("叠加 沪深300 (000300.SH)"
                    ,(lambda (_e) (egaf-market-api-load-overlay app "sh000300")))
                   ("叠加 上证指数 (000001.SH)"
                    ,(lambda (_e) (egaf-market-api-load-overlay app "sh000001")))
                   ("叠加 创业板指 (399006.SZ)"
                    ,(lambda (_e) (egaf-market-api-load-overlay app "sz399006")))
                   ("叠加 恒生科技 (HSTECH)"
                    ,(lambda (_e) (egaf-market-api-load-overlay app "hkHSTECH")))
                   ("叠加 纳斯达克 (IXIC)"
                    ,(lambda (_e) (egaf-market-api-load-overlay app "yh_^IXIC")))
                   separator
                   ("输入任意股票/指数代码对比…"
                    ,(lambda (_e)
                       (let ((cs (read-string "对比标的代码 (如 sh600519 / hk00700 / yh_NVDA): ")))
                         (unless (string-empty-p (string-trim cs))
                           (egaf-market-api-load-overlay app (string-trim cs))))))
                   separator
                   ("⊞ 打开 2~4 只多股同屏深度 PK…"
                    ,(lambda (_e)
                       (egaf-set app :f9-mode 'pk)
                       (egaf-market-ui-switch-tab app 'f9)
                       (egaf-market-api-load-pk app)))))))))
         (when (and (eq clayout '1x1) (not intra-p))
           (egaf-market-ui--chip
            (cond ((eq dtool 'trend) "趋势线…")
                  ((eq dtool 'fib)   "黄金分割…")
                  ((eq dtool 'hline) "水平线…")
                  ((> (or ndraw 0) 0) (format "画线 %d ▾" ndraw))
                  (t                 "画线 ▾"))
            :id 'mkt-btn-draw :st st
            :active (not (null dtool))
            :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0
            :tooltip "看盘画线工具：趋势射线 / 黄金分割回撤位 / 水平支撑压力线 (快捷键 d)"
            :on-click
            (lambda (ev)
              (if dtool
                  (egaf-batch
                    (egaf-set app :draw-tool nil)
                    (egaf-set app :draw-anchor nil))
                (egaf-ui-popup-menu
                 app ev
                 `(("╱ 两点趋势射线 (点击两个波段高低点)"
                    ,(lambda (_e)
                       (egaf-batch
                         (egaf-set app :draw-tool 'trend)
                         (egaf-set app :draw-anchor nil))
                       (egaf-ui-notify app "趋势线已开启: 请在 K 线上依次点击起点与终点"
                                    :variant 'info :duration 2.0 :placement 'top-center)))
                   ("黄金分割回撤位 (0% / 38.2% / 50% / 61.8% / 100%)"
                    ,(lambda (_e)
                       (egaf-batch
                         (egaf-set app :draw-tool 'fib)
                         (egaf-set app :draw-anchor nil))
                       (egaf-ui-notify app "黄金分割已开启: 请依次点击波段起点与终点"
                                    :variant 'info :duration 2.0 :placement 'top-center)))
                   ("─ 水平支撑/压力线 (单击任意价位落线)"
                    ,(lambda (_e)
                       (egaf-set app :draw-tool 'hline)
                       (egaf-ui-notify app "水平线已开启: 请在目标价位单击落线"
                                    :variant 'info :duration 1.8 :placement 'top-center)))
                   separator
                   ("撤销上一条画线"
                    ,(lambda (_e) (egaf-market-api-drawing-undo app sym)))
                   ("清空当前标的全部画线"
                    ,(lambda (_e) (egaf-market-api-drawing-clear app sym))
                    :icon close :danger t)))))))
         (when (and (eq clayout '1x1) (not intra-p))
           (egaf-market-ui--chip
            (if ruler-on "测距×" "测距")
            :id 'mkt-btn-ruler :st st
            :active ruler-on
            :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0
            :tooltip "区间测距尺：依次点击两根 K 线测量区间涨跌幅、振幅与累计成交额 (快捷键 r 或 Shift+点击)"
            :on-click (lambda (_e) (egaf-market-ui-toggle-ruler app))))
         (when (and (eq clayout '1x1) (not intra-p))
           (egaf-market-ui--chip
            "筹码峰"
            :id 'mkt-btn-cyq :st st
            :active show-cyq
            :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0
            :tooltip "筹码分布峰：在右侧展示各价位持仓筹码密集峰、获利盘比例与平均持仓成本 (快捷键 y)"
            :on-click (lambda (_e) (egaf-update app :show-cyq #'not))))
         (when (and (eq clayout '1x1) (not intra-p))
           (egaf-market-ui--chip
            "回测"
            :id 'mkt-btn-backtest :st st
            :active bt-open
            :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0
            :tooltip "策略回测：用均线金叉/MACD等经典规则回测历史买卖信号与胜率"
            :on-click
            (lambda (_e)
              (let ((nxt (not (egaf-untracked (egaf-get app :backtest-open nil)))))
                (egaf-set app :backtest-open nxt)
                (when nxt
                  (egaf-market-api-run-backtest app)))))))))))

(egaf-defcomponent egaf-market-backtest-strip (&key up-color down-color)
  "Compact collapsible 32dp inline K-line rule backtest bar."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (preset (or (egaf-get app :backtest-preset) "ma_cross"))
         (loading (egaf-get app :backtest-loading nil))
         (bt (egaf-get app :backtest-data))
         (stats (plist-get bt :stats))
         (ret (or (plist-get stats :total_return_pct) 0.0))
         (bh (or (plist-get stats :buy_hold_pct) 0.0))
         (wr (or (plist-get stats :win_rate_pct) 0.0))
         (mdd (or (plist-get stats :max_drawdown_pct) 0.0))
         (pf (or (plist-get stats :profit_factor) 0.0))
         (cnt (or (plist-get stats :trades_count) 0)))
    (egaf-hstack
     :key 'mkt-bt-strip :id 'mkt-bt-strip
     :width 'fill :min-height 31.0 :padding '(4 10)
     :gap 8.0 :row-gap 4.0 :wrap t :align 'center :justify 'between
     :bg (egaf-style-get st :bg)
     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
     :dom-ignore t
     (egaf-market-ui--control-group
      "规则回测"
      (mapcar
       (lambda (sp)
         (let ((k (car sp)) (lbl (cdr sp)))
           (egaf-market-ui--chip
            lbl :id (intern (format "mkt-bt-p-%s" k)) :st st
            :active (equal preset k)
            :height 20.0 :pad-x 7.0 :radius 3.5 :font-size 10.0
            :on-click (lambda (_e) (egaf-market-api-run-backtest app k)))))
       '(("ma_cross" . "MA金叉")
         ("macd_cross" . "MACD")
         ("rsi_reversion" . "RSI超卖")
         ("boll_break" . "布林回踩")
         ("breakout20" . "20日突破")))
      :st st :label-size 10.0 :label-gap 8.0 :item-gap 3.0 :wrap t)
     (egaf-hstack :gap 10.0 :wrap t :align 'center
       (if loading
           (egaf-text "回测计算中…" :size 10.0 :color (egaf-style-get st :text-muted))
         (egaf-hstack :gap 8.0 :wrap t :align 'center
           (egaf-text (format "策略 %s" (egaf-market-ui--fmt-pct ret))
                      :size 10.5 :font nfont :weight 'bold
                      :color (if (>= ret 0) up-color down-color))
           (egaf-text (format "持有 %s" (egaf-market-ui--fmt-pct bh))
                      :size 10.0 :font nfont :color (egaf-style-get st :text-secondary))
           (egaf-text (format "胜率 %.1f%%" wr)
                      :size 10.0 :font nfont :color (egaf-style-get st :text))
           (egaf-text (format "回撤 %.1f%%" mdd)
                      :size 10.0 :font nfont :color down-color)
           (egaf-text (format "盈亏比 %.2f (%d笔)" pf cnt)
                      :size 10.0 :font nfont :color (egaf-style-get st :text-muted))))
       (egaf-market-ui--chip
        "×" :id 'mkt-bt-close :st st :height 19.0 :pad-x 6.0 :font-size 10.0
        :tooltip "收起回测条并隐藏策略买卖点"
        :on-click (lambda (_e) (egaf-set app :backtest-open nil)))))))

(defun egaf-market-ui--render-chart-stage (app st chart-w)
  "Render Quote Header, 10-Period/Adj/Indicator Ribbon & 60 FPS Chart for CHART-W."
  (let* ((raw-kl (egaf-get app :kline))
         (sym (or (egaf-get app :selected-symbol) (plist-get raw-kl :symbol) "sh601899"))
         (period (or (egaf-get app :period) "1D"))
         (adj (or (egaf-get app :adj) "qfq"))
         (intra-p (member period '("1d" "5d")))
         (kl-sym-ok (and (consp raw-kl) (equal (plist-get raw-kl :symbol) sym)))
         (kl-match-p (and kl-sym-ok (equal (plist-get raw-kl :period) period)))
         (kl (when kl-match-p raw-kl))
         (raw-lq (egaf-untracked (egaf-get app :live-quote)))
         (q (or (and (equal (plist-get (plist-get kl :quote) :symbol) sym)
                     (plist-get kl :quote))
                (and (equal (plist-get raw-lq :symbol) sym) raw-lq)
                (cl-find sym (append (egaf-untracked (egaf-get app :watchlist))
                                     (egaf-untracked (egaf-get app :benchmarks)))
                         :test #'equal :key (lambda (r) (plist-get r :symbol)))))
         (eff-mode (if intra-p "intraday" "candle"))
         (eff-prev-close
          (cond
           ((equal period "5d") (plist-get kl :prev_close))
           (t (or (plist-get kl :prev_close) (plist-get q :prev_close)))))
         (main-ind (egaf-get app :main-ind 'ma))
         (sub-ind (egaf-get app :sub-ind 'vol))
         (sub-inds (or (egaf-get app :sub-inds) (list sub-ind)))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st)))
    (egaf-vstack :key 'chart-stage :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :bg)
      ;; 1. Isolated Quote Telemetry Hero Header (reconciles independently on SSE ticks!)
      (egaf-market-quote-hero :key 'quote-hero :chart-w chart-w)
      ;; 2. Single-Row Period + Action Tools Ribbon (0 layout cost on live ticks!)
      (egaf-market-chart-ribbon
       :key 'chart-ribbon
       :sym sym :period period :adj adj
       :intra-p (not (null intra-p))
       :ndraw (length (and kl-sym-ok (plist-get raw-kl :drawings))))
      ;; 2b. Collapsible Inline K-Line Backtest Strip (visible only when toggled)
      (when (and (egaf-get app :backtest-open nil)
                 (eq (or (egaf-get app :chart-layout) '1x1) '1x1)
                 (not intra-p))
        (egaf-market-backtest-strip :key 'bt-strip :up-color up-col :down-color dn-col))
      ;; 3. Single 60/120 FPS Main Chart OR Multi-Chart Grid (`1x2` / `2x2` / `mtf`)
      (let ((clayout (or (egaf-get app :chart-layout) '1x1)))
        (if (not (eq clayout '1x1))
            (egaf-market-ui--render-multi-chart-grid
             app st chart-w clayout main-ind sub-ind up-col dn-col)
          (let ((ovl-kl (egaf-get app :overlay-kline)))
            (egaf-market-kline-chart
             :key 'main-kline :id 'mkt-main-kline
             :flex 1.0 :chart-w chart-w
             :live-bars kl-match-p
             :symbol sym
             :period period
             :mode eff-mode
             :prev-close eff-prev-close
             :main-ind main-ind
             :sub-ind sub-ind
             :sub-inds sub-inds
             :show-cyq (egaf-get app :show-cyq nil)
             :price-lines (egaf-market-ui--collect-symbol-price-lines app sym up-col dn-col st)
             :drawings (and kl-sym-ok (plist-get raw-kl :drawings))
             :draw-anchor (egaf-get app :draw-anchor nil)
             :note-dates (and kl-sym-ok (plist-get raw-kl :note_dates))
             :trade-markers (egaf-market-ui--collect-symbol-trade-markers app sym)
             :overlay-bars (plist-get ovl-kl :bars)
             :overlay-name (or (plist-get ovl-kl :name)
                               (plist-get (plist-get ovl-kl :quote) :name)
                               (egaf-get app :overlay-symbol))
             :ruler-a (egaf-get app :ruler-a)
             :ruler-b (egaf-get app :ruler-b)
             :bars (plist-get kl :bars)
             :up-color up-col
             :down-color dn-col
             :decimals (plist-get q :decimals))))))))

(defun egaf-market-ui--render-terminal-tab (app st vw)
  "Render responsive `看盘' research cockpit with exact pane width budgets."
  (let* ((watch-open (egaf-get app :watch-open t))
         (f5-dock-open (and (egaf-get app :f5-dock-open t) (>= vw 1020.0)))
         (ai-wide-p (and (eq (egaf-get app :f5-sub) 'ai)
                         (egaf-get app :ai-wide nil)
                         (>= vw 1180.0)))
         (f5-w (cond (ai-wide-p 360.0)
                     ((>= vw 1280.0) 272.0)
                     (t 252.0)))
         (rem-w (- vw (if f5-dock-open f5-w 0.0)))
         (horiz-watch-p (and watch-open (>= rem-w 650.0)))
         (watch-w (if horiz-watch-p
                      (min 264.0 (max 248.0 (round (* rem-w 0.246))))
                    vw))
         (chart-w (if horiz-watch-p (- rem-w watch-w) rem-w)))
    (cond
     ;; Wide & Medium Horizontal Layout (`rem-w >= 650px'): Clamped Watchlist Dock
     ;; (`236..262dp', never shrinks below column sum!) | 1px Flush Chart | F5 Dock
     (horiz-watch-p
      (egaf-hstack :key 'term-horiz :id 'mkt-term-split
                   :width 'fill :height 'fill :flex 1.0
        (egaf-box :key 'term-watch-dock :width watch-w :height 'fill :flex-shrink 0.0
                  :border-right (list 1.0 (egaf-style-get st :border))
          (egaf-market-watchlist-pane :key 'watch-comp :watch-w watch-w))
        (egaf-market-ui--render-chart-stage app st chart-w)
        (when f5-dock-open
          (egaf-market-f5-pane :key 'f5-dock-comp :dock-w f5-w))))
     ;; Watchlist Collapsed by User (`watch-open = nil')
     ((not watch-open)
      (egaf-hstack :key 'term-nowatch :width 'fill :height 'fill :flex 1.0
        (egaf-market-ui--render-chart-stage app st rem-w)
        (when f5-dock-open
          (egaf-market-f5-pane :key 'f5-dock-comp :dock-w f5-w))))
     ;; Narrow Vertical Split (`< 650px`, e.g. 500px side-by-side Emacs split):
     ;; Chart on top | Full-width Watchlist below (zero horizontal clipping!)
     (t
      (egaf-ui-split-pane
       (egaf-market-ui--render-chart-stage app st vw)
       (egaf-market-watchlist-pane :key 'watch-comp-v :watch-w vw)
       :key 'term-vsplit :id 'mkt-term-split
       :ratio 0.57 :orientation 'vertical)))))


(provide 'egaf-market-ui-terminal)
;;; egaf-market-ui-terminal.el ends here
