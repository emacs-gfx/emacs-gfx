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
(declare-function egaf-market-ui-open-data-download "egaf-market-ui-modals" (app))
(declare-function egaf-market-f9-val-band-chart "egaf-market-ui-research" (&rest args))
(declare-function egaf-market-f9-bar-chart "egaf-market-ui-research" (&rest args))

(defvar egaf-market-ui--ann-filter 'all
  "Active announcement category filter (`all', `fin', `div', `holder', `major').")

(defun egaf-market-ui-expand-to-f9 (app &optional target)
  "Switch APP to wide `F9' workspace on orthogonal domain TARGET."
  (let* ((f9-target (if (memq target '(profile finance news ann reports))
                        target
                      'profile))
         (sym (egaf-untracked (egaf-get app :selected-symbol))))
    (egaf-batch
      (egaf-set app :f9-mode 'single)
      (egaf-set app :f9-sub f9-target)
      (egaf-set app :tab 'f9))
    (egaf-market-api-load-f9 app sym)
    (egaf-market-api-load-stock-brief app sym)))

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
         (px-s (egaf-market-ui--fmt-price (plist-get bm :last) (plist-get bm :decimals)))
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

(defun egaf-market-ui-jump-to-symbol (app sym)
  "Switch APP to `terminal' (`看盘') workspace and select SYM immediately."
  (when (and (egaf-live-p app) (stringp sym) (not (string-empty-p sym)))
    (unless (eq (egaf-untracked (egaf-get app :tab)) 'terminal)
      (egaf-set app :tab 'terminal))
    (egaf-market-api-select-symbol app sym)))

(defvar egaf-market-ui--ovf-close-timer nil
  "Delayed hover-leave close timer for anchored `+N' quote overflow popovers.")

(defvar egaf-market-ui--ovf-open-anchor nil
  "Active `+N' overflow anchor (`mkt-bm-more' or `mkt-sb-pin-more'), or nil.")

(defun egaf-market-ui--cancel-ovf-close-timer ()
  "Cancel any pending `+N' overflow popover close timer."
  (when (timerp egaf-market-ui--ovf-close-timer)
    (cancel-timer egaf-market-ui--ovf-close-timer)
    (setq egaf-market-ui--ovf-close-timer nil)))

(defun egaf-market-ui--close-quote-overflow-popover (app &optional anchor-only)
  "Dismiss active `+N' quote overflow popover on APP."
  (egaf-market-ui--cancel-ovf-close-timer)
  (when (or (null anchor-only) (eq egaf-market-ui--ovf-open-anchor anchor-only))
    (setq egaf-market-ui--ovf-open-anchor nil)
    (when (egaf-live-p app)
      (egaf-overlay-clear app :popup))))

(defun egaf-market-ui--schedule-ovf-close (app anchor-id &optional delay)
  "Schedule smooth hover-leave close of `+N' overflow ANCHOR-ID on APP."
  (egaf-market-ui--cancel-ovf-close-timer)
  (setq egaf-market-ui--ovf-close-timer
        (run-at-time
         (float (or delay 0.20)) nil
         (lambda ()
           (setq egaf-market-ui--ovf-close-timer nil)
           (egaf-market-ui--close-quote-overflow-popover app anchor-id)))))

(defun egaf-market-ui--open-quote-overflow-popover (app anchor-id rows &optional placement via-hover)
  "Open semantic red/green quote overflow popover anchored to ANCHOR-ID on APP.
When VIA-HOVER is non-nil, omits full-viewport backdrop so pointer hover never
flickers and smooth travel from `+N' into `mkt-ovf-card' stays open."
  (when (and (egaf-live-p app) (consp rows))
    (egaf-market-ui--cancel-ovf-close-timer)
    (if (and (not via-hover)
             (eq egaf-market-ui--ovf-open-anchor anchor-id)
             (assq :popup (egaf-app-overlays app)))
        (egaf-market-ui--close-quote-overflow-popover app)
      (setq egaf-market-ui--ovf-open-anchor anchor-id)
      (egaf-overlay-set
       app :popup
       (lambda (ov-st _vw _vh)
         (let ((nfont (egaf-market-ui--num-font ov-st))
               (sel-sym (egaf-untracked (egaf-get app :selected-symbol))))
           (egaf-portal
            :key (format "mkt-ovf-%s" anchor-id)
            :anchor anchor-id
            :placement (or placement 'bottom-start)
            :offset 5.0 :flip t :z 165
            :on-dismiss (unless via-hover
                          (lambda (_ev)
                            (egaf-market-ui--close-quote-overflow-popover app)))
            (egaf-vstack
             :id 'mkt-ovf-card
             :width 248.0 :padding 5.0 :gap 2.0
             :bg (plist-get ov-st :surface-elevated)
             :border (list 1.0 (plist-get ov-st :border-strong))
             :radius 7.0
             :shadow (or (plist-get ov-st :shadow-popover) 'md)
             :on-click #'ignore
             :on-hover
             (when via-hover
               (lambda (hev)
                 (if (eq (plist-get hev :type) 'hover-enter)
                     (egaf-market-ui--cancel-ovf-close-timer)
                   (egaf-market-ui--schedule-ovf-close app anchor-id 0.18))))
             (cl-loop
              for r in rows
              for idx from 0
              collect
              (let* ((sym (plist-get r :symbol))
                     (nm (replace-regexp-in-string
                          "指数\\'" "" (or (plist-get r :name) sym "")))
                     (px (plist-get r :last))
                     (dec (plist-get r :decimals))
                     (pct (plist-get r :change_pct))
                     (dcol (egaf-market-ui--delta-color app ov-st pct))
                     (act (equal sym sel-sym)))
                (egaf-hstack
                 :key (format "ovf-r-%s" sym)
                 :id (intern (format "mkt-ovf-row-%d" idx))
                 :width 'fill :height 27.0 :padding '(0 9) :gap 8.0
                 :align 'center :radius 5.0 :cursor 'hand
                 :bg (when act (plist-get ov-st :accent-soft))
                 :hover (list :bg (plist-get ov-st :surface-hover))
                 :on-hover
                 (lambda (hev)
                   (egaf-market-ui-handle-item-hover
                    app sym (eq (plist-get hev :type) 'hover-enter) hev
                    (list :allow-unshifted 'preview-only
                          :anchor-id (intern (format "mkt-ovf-row-%d" idx))
                          :placement 'bottom-end
                          :row r
                          :on-select-fn (lambda (s) (egaf-market-ui-jump-to-symbol app s)))))
                 :on-click (lambda (_e)
                             (egaf-market-ui-commit-shift-preview app)
                             (egaf-market-ui--close-quote-overflow-popover app)
                             (egaf-market-ui-jump-to-symbol app sym))
                 (egaf-text nm
                            :id (intern (format "mkt-ovf-nm-%d" idx))
                            :flex 1.0 :size 11.5
                            :weight (if act 'bold 'medium)
                            :color (plist-get ov-st :text)
                            :ellipsis t)
                 (egaf-text (egaf-market-ui--fmt-price px dec)
                            :id (intern (format "mkt-ovf-px-%d" idx))
                            :size 11.5 :font nfont :weight 'bold
                            :color dcol :ellipsis nil)
                 (egaf-box :width 60.0 :align 'end :justify 'center
                   (egaf-text (egaf-market-ui--fmt-pct pct)
                              :id (intern (format "mkt-ovf-pct-%d" idx))
                              :size 11.0 :font nfont :weight 'bold
                              :color dcol :ellipsis nil)))))))))))))

(defun egaf-market-ui-prompt-add-benchmark (app)
  "Open native GPU prompt to add any ETF, stock, index, or futures to top bar."
  (egaf-ui-prompt
   app
   :title "添加自定义 ETF / 股票 / 指数到顶部行情栏"
   :subtitle "支持输入任意场内 ETF、A 股、港美股、全球指数代码或名称，也可点击常用 ETF 一键添加"
   :placeholder "如 588000 / 510300 / 159915 / 512880 / 00700 / NVDA / 科创50ETF…"
   :choices '("510300 沪深300ETF"
              "588000 科创50ETF"
              "159915 创业板ETF"
              "512880 证券ETF"
              "518880 黄金ETF"
              "513050 中概互联ETF")
   :confirm-label "添加到行情栏"
   :on-submit (lambda (val)
                (egaf-market-api-add-benchmark app val))))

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
                      (egaf-market-ui--text-est-w (format "三市 %d亿" (round turn-yi)) 10.5 nfont))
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
        `(("+ 添加任意 ETF / 股票 / 指数…"
           ,(lambda (_e) (egaf-market-ui-prompt-add-benchmark app))
           :icon plus)
          ("定制顶部行情栏与顺序…"
           ,(lambda (_e) (egaf-market-ui-toggle-settings app)))
          separator
          ,(if at-bottom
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
              (egaf-market-api-save-settings app))))))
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
               (short-nm (replace-regexp-in-string "指数\\'" "" nm))
               (px (plist-get bm :last))
               (dec (plist-get bm :decimals))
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
           :on-hover
           (lambda (hev)
             (egaf-market-ui-handle-item-hover
              app sym (eq (plist-get hev :type) 'hover-enter) hev
              (list :allow-unshifted 'preview-only
                    :anchor-id (intern (format "mkt-bm-%s" sym))
                    :placement (if at-bottom 'top-start 'bottom-start)
                    :row bm
                    :on-select-fn (lambda (s) (egaf-market-ui-jump-to-symbol app s)))))
           :on-click (lambda (_e)
                       (egaf-market-ui-commit-shift-preview app)
                       (egaf-market-ui-jump-to-symbol app sym))
           :on-context-menu
           (lambda (ev)
             (egaf-stop-propagation ev)
             (egaf-ui-popup-menu
              app ev
              `((,(format "切换盘面到 %s" short-nm)
                 ,(lambda (_e) (egaf-market-ui-jump-to-symbol app sym)))
                ("拖拽调整行情栏顺序与管理…"
                 ,(lambda (_e) (egaf-market-ui-open-strip-manager app 'benchmarks))
                 :icon sliders)
                (,(format "从顶部行情栏移除「%s」" short-nm)
                 ,(lambda (_e) (egaf-market-api-remove-benchmark app sym))
                 :icon close :danger t)
                separator
                ("添加任意 ETF / 股票 / 指数…"
                 ,(lambda (_e) (egaf-market-ui-prompt-add-benchmark app))
                 :icon plus)
                ("偏好设置…"
                 ,(lambda (_e) (egaf-market-ui-toggle-settings app))))))
           (egaf-text short-nm
                      :size (if tight-bm 10.5 11.0) :weight (if act 'bold 'medium)
                      :color (if act (egaf-style-get st :text)
                               (egaf-style-get st :text-secondary))
                      :ellipsis nil)
           (egaf-text (egaf-market-ui--fmt-price px dec)
                      :size (if tight-bm 10.5 11.0) :font nfont :weight 'bold :color col :ellipsis nil)
           (egaf-text (egaf-market-ui--fmt-pct pct)
                      :size (if tight-bm 10.0 10.5) :font nfont :color col :ellipsis nil))))
      vis-bms)
     (when ovf-bms
       (let ((ovf-plc (if at-bottom 'top-end 'bottom-start)))
         (egaf-box :key 'bm-more :id 'mkt-bm-more
                   :height 20.0 :padding '(0 6) :radius 3.5 :flex-shrink 0.0
                   :align 'center :justify 'center :cursor 'hand
                   :hover (list :bg (egaf-style-get st :surface-hover))
                   :tooltip (format "查看其余 %d 项已配置指数/ETF" (length ovf-bms))
                   :on-hover
                   (lambda (hev)
                     (when (egaf-untracked (egaf-get app :hover-open-overflow nil))
                       (if (eq (plist-get hev :type) 'hover-enter)
                           (egaf-market-ui--open-quote-overflow-popover
                            app 'mkt-bm-more ovf-bms ovf-plc t)
                         (egaf-market-ui--schedule-ovf-close app 'mkt-bm-more 0.22))))
                   :on-click
                   (lambda (_ev)
                     (egaf-market-ui--open-quote-overflow-popover
                      app 'mkt-bm-more ovf-bms ovf-plc nil))
           (egaf-text (format "+%d" (length ovf-bms))
                      :size 10.0 :font nfont :weight 'medium
                      :color (egaf-style-get st :text-muted) :ellipsis nil))))
     (egaf-spacer)
     (when br-mode
       (egaf-hstack
        :id 'mkt-breadth-btn :height 22.0 :padding '(0 6) :radius 3.5
        :gap 6.0 :align 'center :flex-shrink 0.0 :cursor 'hand
        :hover (list :bg (egaf-style-get st :surface-hover))
        :tooltip "点击查看东方财富标准沪深京三市 9 档涨跌分布与量能对比"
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
            (egaf-text (format "三市 %d亿" (round turn-yi))
                       :size 10.5 :font nfont
                       :color (egaf-style-get st :text-secondary) :ellipsis nil)
            (when (eq br-mode 'full)
              (egaf-text d-txt :size 10.0 :font nfont :weight 'bold
                         :color d-col :ellipsis nil)))))))))

(defun egaf-market-ui--render-toolbar (app st vw)
  "Render responsive toolbar keeping a clean single row across split windows."
  (let* ((tab (egaf-get app :tab 'terminal))
         (in-settings (eq tab 'settings))
         (watch-open (egaf-get app :watch-open t))
         (f5-open (egaf-get app :f5-dock-open t))
         (alerts (egaf-get app :alerts))
         (act-alerts (cl-count-if (lambda (a) (and (plist-get a :enabled)
                                                   (not (plist-get a :triggered))))
                                  alerts))
         (trig-alerts (cl-count-if (lambda (a) (plist-get a :triggered)) alerts))
         (tight-p (< vw 860.0))
         (left-items
          (cond
           (in-settings
            (list
             (egaf-market-ui--chip
              (if (< vw 760.0) "← 返回" "← 返回看盘")
              :id 'mkt-btn-settings-back :st st
              :filled-idle t :height 26.0 :pad-x (if tight-p 8.0 10.0)
              :radius 5.0 :font-size 11.0
              :tooltip "返回先前工作区 (ESC / S)"
              :on-click (lambda (_e)
                          (egaf-market-ui-switch-tab
                           app (or (egaf-untracked (egaf-get app :prev-tab)) 'terminal))))))
           ((eq tab 'terminal)
            (list
             (egaf-market-ui--chip
              "自选" :id 'mkt-btn-watch :st st
              :active watch-open :dot t
              :height 26.0 :pad-x (if tight-p 7.0 8.5) :radius 5.0 :font-size 11.0
              :tooltip "左键折叠/展开自选列表 (z) · 右键切换停靠位置（靠左 / K线下方 / 全屏多列）"
              :on-click (lambda (_e)
                          (let ((nxt (not (egaf-untracked (egaf-get app :watch-open t)))))
                            (egaf-batch
                              (egaf-set app :watch-open nxt)
                              (when (and nxt (< vw 740.0))
                                (egaf-set app :narrow-bottom-tab 'watch))))
                          (egaf-market-api-save-settings app))
              :on-context-menu
              (lambda (ev)
                (egaf-stop-propagation ev)
                (egaf-market-ui--open-watch-dock-menu app ev)))
             (egaf-market-ui--chip
              (if (< vw 780.0) "盘口" "盘口F5")
              :id 'mkt-btn-f5dock :st st
              :active f5-open :dot t
              :height 26.0 :pad-x (if tight-p 7.0 8.5) :radius 5.0 :font-size 11.0
              :tooltip "折叠或展开五档盘口与实时盯盘栏（窄屏直接显示于 K 线下方 · p）"
              :on-click (lambda (_e)
                          (let ((nxt (not (egaf-untracked (egaf-get app :f5-dock-open t)))))
                            (egaf-batch
                              (egaf-set app :f5-dock-open nxt)
                              (when (and nxt (< vw 740.0))
                                (egaf-set app :narrow-bottom-tab 'f5))))
                          (egaf-market-api-save-settings app)))))
           (t nil))))
    (egaf-ui-toolbar
     :id 'mkt-toolbar :height 42.0
     :breakpoint 660.0
     :left left-items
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
                        ((< vw 820.0) 43.0)
                        ((< vw 1180.0) 50.0)
                        (t 56.0)))
     :right
     (list
      (egaf-market-ui--chip
       (if (> (+ act-alerts trig-alerts) 0)
           (format "预警 %d" (+ act-alerts trig-alerts))
         "预警")
       :id 'mkt-btn-alerts :st st
       :active (> trig-alerts 0) :gold (> trig-alerts 0)
       :dot (> act-alerts 0) :dot-color (if (> trig-alerts 0)
                                            (egaf-style-get st :warning)
                                          (egaf-style-get st :accent))
       :height 26.0 :pad-x (if tight-p 6.5 8.0) :radius 5.0 :font-size 11.0
       :tooltip "到价与异动预警 (a)"
       :on-click (lambda (_e) (egaf-market-ui-open-alerts app)))
      (let ((ai-on (egaf-market-ui-ai-visible-p app vw))
            (ai-run (egaf-get app :ai-streaming nil)))
        (egaf-market-ui--chip
         "AI"
         :id 'mkt-btn-ai :st st
         :active ai-on
         :dot ai-run :dot-color (egaf-style-get st :accent)
         :height 26.0 :pad-x (if tight-p 6.5 7.5) :radius 5.0 :font-size 11.0
         :tooltip "AI 投研副驾 (A)"
         :on-click (lambda (_e) (egaf-market-ui-toggle-ai app))))
      (when (>= vw 640.0)
        (let ((flt-on (and (egaf-get app :float-open nil)
                           (egaf-market-ui-float-active-p))))
          (egaf-market-ui--chip
           "浮窗"
           :id 'mkt-btn-float :st st
           :active flt-on
           :dot flt-on :dot-color (egaf-style-get st :accent)
           :height 26.0 :pad-x (if tight-p 6.5 8.0) :radius 5.0 :font-size 11.0
           :tooltip "桌面盯盘小浮窗"
           :on-click (lambda (_e) (egaf-market-ui-toggle-float app)))))
      (egaf-market-ui--chip
       "设置"
       :id 'mkt-btn-settings :st st
       :active in-settings
       :height 26.0 :pad-x (if tight-p 6.5 8.0) :radius 5.0 :font-size 11.0
       :tooltip "系统设置与数据仓 (S)"
       :on-click (lambda (_e) (egaf-market-ui-toggle-settings app)))
      (if (< vw 820.0)
          (egaf-hstack
           :id 'mkt-btn-search :height 26.0 :padding '(0 8) :gap 4.0 :radius 5.0
           :align 'center :justify 'center :cursor 'hand :flex-shrink 0.0
           :bg (egaf-style-get st :bg-subtle)
           :border (list 1.0 (egaf-style-get st :border))
           :hover (list :bg (egaf-style-get st :surface-hover))
           :tooltip "搜索全市场股票 / ETF / 指数 / 期货 (快捷键 /)"
           :on-click (lambda (_ev) (egaf-market-ui-open-search app))
           (egaf-icon 'search :size 12.0 :color (egaf-style-get st :text-muted))
           (egaf-text "/" :size 10.0 :font (egaf-market-ui--num-font st)
                      :color (egaf-style-get st :text-subtle) :ellipsis nil))
        (egaf-ui-search-bar
         :id 'mkt-btn-search :radius 5.0 :height 26.0 :keycap "/"
         :placeholder (if (< vw 1140.0) "搜代码/名称" "搜全市场代码/拼音/名称")
         :width (cond ((< vw 1020.0) 108.0)
                      ((< vw 1240.0) 136.0)
                      ((< vw 1380.0) 164.0)
                      (t 198.0))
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

(defun egaf-market-ui--chip-est-w (label &optional font-size pad-x st active-p)
  "Return rendered dp width estimate of watchlist filter chip LABEL."
  (+ (egaf-market-ui--text-est-w
      (egaf-market-ui--chip-label-compact label)
      (or font-size 10.3) (and st (egaf-style-get st :font-sans))
      (if active-p 'bold 'normal))
     (* 2.0 (float (or pad-x 2.2)))
     0.8))

(defun egaf-market-ui--partition-watch-tabs-multirow
    (items active-id row1-budget full-row-budget &optional st max-extra-rows)
  "Pack watchlist filter ITEMS across Row 1 and up to MAX-EXTRA-ROWS rows.
Returns `(list ROW1-ITEMS EXTRA-ROWS OVERFLOW-ITEMS)' where:
- When all ITEMS fit within ROW1-BUDGET, EXTRA-ROWS and OVERFLOW-ITEMS are nil
  (preserving a single crisp `30dp' header bar aligned with F5!).
- When ITEMS exceed ROW1-BUDGET, Row 1 packs up to ROW1-BUDGET without wasting
  space on `⋯', and subsequent items flow onto up to MAX-EXTRA-ROWS (`2' by
  default = 3 rows total, displaying 15-24+ groups directly!) before folding
  any surplus into `⋯', guaranteeing ACTIVE-ID is always visible."
  (let* ((gap 1.0)
         (pad-x 2.2)
         (max-extra (or max-extra-rows 2))
         (w-of (lambda (it)
                 (egaf-market-ui--chip-est-w
                  (plist-get it :label) 10.3 pad-x st
                  (equal (plist-get it :id) active-id))))
         (pack-one-row
          (lambda (rem budget reserve-more-p)
            (let ((eff-b (max 48.0 (- (float budget) (if reserve-more-p 19.0 0.0))))
                  (used 0.0)
                  (taken nil)
                  (rest rem))
              (while (and rest
                          (let* ((w (funcall w-of (car rest)))
                                 (need (if taken (+ gap w) w)))
                            (or (null taken) (<= (+ used need) eff-b))))
                (let* ((it (pop rest))
                       (w (funcall w-of it)))
                  (setq used (+ used (if taken gap 0.0) w))
                  (push it taken)))
              (cons (nreverse taken) rest))))
         (r1-res (funcall pack-one-row items row1-budget nil))
         (row1 (car r1-res))
         (rem (cdr r1-res)))
    (if (null rem)
        (list row1 nil nil)
      (let ((extra-rows nil)
            (row-idx 0))
        (while (and rem (< row-idx max-extra))
          (let* ((last-extra-p (= row-idx (1- max-extra)))
                 (try-full (funcall pack-one-row rem full-row-budget nil)))
            (if (or (not last-extra-p) (null (cdr try-full)))
                (progn
                  (push (car try-full) extra-rows)
                  (setq rem (cdr try-full)))
              (let ((with-more (funcall pack-one-row rem full-row-budget t)))
                (push (car with-more) extra-rows)
                (setq rem (cdr with-more)))))
          (setq row-idx (1+ row-idx)))
        (setq extra-rows (nreverse extra-rows))
        ;; If active-id landed in remaining overflow (> 3 rows), promote it into last extra row
        (when-let* ((act (and rem
                              (cl-find active-id rem :test #'equal
                                       :key (lambda (it) (plist-get it :id))))))
          (let* ((act-w (funcall w-of act))
                 (target-row (or (car (last extra-rows)) row1))
                 (target-b (if extra-rows (- full-row-budget 19.0) (- row1-budget 19.0)))
                 (demoted nil))
            (while (and target-row
                        (> (+ (apply #'+ 0.0 (mapcar w-of target-row))
                              (* gap (length target-row))
                              act-w)
                           target-b))
              (push (car (last target-row)) demoted)
              (setq target-row (butlast target-row)))
            (setq target-row (append target-row (list act))
                  rem (append demoted (cl-remove act rem :test #'eq)))
            (if extra-rows
                (setf (car (last extra-rows)) target-row)
              (setq row1 target-row))))
        (list row1 extra-rows rem)))))

(defconst egaf-market-ui--watch-column-catalog
  '((code          :title "代码"     :w 62.0  :align left  :prio 4)
    (name          :title "名称"     :w (:minmax 86.0 (:fr 1.2)) :align left :prio 1)
    (change_pct    :title "涨幅"     :w 66.0  :align right :prio 2  :sort :change_pct)
    (last          :title "现价"     :w 66.0  :align right :prio 3  :sort :last)
    (change        :title "涨跌"     :w 60.0  :align right :prio 9  :sort :change)
    (speed_pct     :title "涨速"     :w 60.0  :align right :prio 8  :sort :speed_pct)
    (turnover_pct  :title "换手%"    :w 62.0  :align right :prio 6  :sort :turnover_pct)
    (vol_ratio     :title "量比"     :w 56.0  :align right :prio 7  :sort :vol_ratio)
    (main_inflow   :title "主力净额" :w 74.0  :align right :prio 5  :sort :main_inflow)
    (amount        :title "成交额"   :w 72.0  :align right :prio 10 :sort :amount)
    (volume        :title "总手"     :w 70.0  :align right :prio 21 :sort :volume)
    (amplitude_pct :title "振幅%"    :w 60.0  :align right :prio 14 :sort :amplitude_pct)
    (open          :title "今开"     :w 62.0  :align right :prio 18 :sort :open)
    (high          :title "最高"     :w 62.0  :align right :prio 19 :sort :high)
    (low           :title "最低"     :w 62.0  :align right :prio 20 :sort :low)
    (prev_close    :title "昨收"     :w 62.0  :align right :prio 22 :sort :prev_close)
    (pe_dyn        :title "市盈(动)" :w 66.0  :align right :prio 13 :sort :pe_dyn)
    (float_cap     :title "流通值"   :w 72.0  :align right :prio 15 :sort :float_cap)
    (total_cap     :title "总市值"   :w 74.0  :align right :prio 11 :sort :total_cap)
    (chg_5d        :title "5日%"     :w 62.0  :align right :prio 16 :sort :chg_5d)
    (chg_10d       :title "10日%"    :w 62.0  :align right :prio 23 :sort :chg_10d)
    (chg_20d       :title "20日%"    :w 62.0  :align right :prio 24 :sort :chg_20d)
    (chg_60d       :title "60日%"    :w 62.0  :align right :prio 25 :sort :chg_60d)
    (chg_mtd       :title "本月%"    :w 62.0  :align right :prio 26 :sort :chg_mtd)
    (chg_ytd       :title "年内%"    :w 64.0  :align right :prio 17 :sort :chg_ytd)
    (chg_1y        :title "近1年%"   :w 66.0  :align right :prio 27 :sort :chg_1y)
    (dd_52w_pct    :title "高点回撤" :w 68.0  :align right :prio 28 :sort :dd_52w_pct)
    (amp_1y_pct    :title "年振幅%"  :w 66.0  :align right :prio 29 :sort :amp_1y_pct)
    (zt_days_1y    :title "年涨停天" :w 64.0  :align right :prio 30 :sort :zt_days_1y)
    (industry      :title "所属行业" :w (:minmax 74.0 (:fr 0.9)) :align left :prio 12 :sort :industry))
  "30-column Tongdaxin real-time & multi-period quote catalog for watchlist.")

(defun egaf-market-ui--open-watch-dock-menu (app ev)
  "Open EGAF dock placement menu for the Watchlist panel."
  (let* ((max-p (egaf-untracked (egaf-get app :watch-maximized nil)))
         (w-open (egaf-untracked (egaf-get app :watch-open t)))
         (wdock (egaf-untracked (egaf-get app :watch-dock 'left)))
         (cur-slot (cond (max-p 'maximized)
                         ((not w-open) 'hidden)
                         ((eq wdock 'bottom) 'bottom)
                         (t 'left))))
    (egaf-ui-dock-slot-menu
     app ev cur-slot
     (lambda (slot)
       (pcase slot
         ('maximized
          (egaf-batch
            (egaf-set app :watch-open t)
            (egaf-set app :watch-maximized t)))
         ('hidden
          (egaf-batch
            (egaf-set app :watch-maximized nil)
            (egaf-set app :watch-open nil))
          (egaf-market-api-save-settings-async app))
         ((or 'left 'bottom)
          (egaf-batch
            (egaf-set app :watch-maximized nil)
            (egaf-set app :watch-open t)
            (egaf-set app :watch-dock slot))
          (egaf-market-api-save-settings-async app))))
     :slots '(left bottom maximized hidden))))

(defun egaf-market-ui--open-watch-columns-menu (app _ev)
  "Open drag-to-reorder & multi-select column manager for expanded watchlist."
  (let* ((default-cols '(code name change_pct last change speed_pct
                         turnover_pct vol_ratio main_inflow amount volume
                         open high low amplitude_pct pe_dyn float_cap
                         total_cap chg_5d chg_ytd industry))
         (cur (or (egaf-untracked (egaf-get app :watch-full-cols)) default-cols)))
    (egaf-market-ui-open-column-manager
     app "自选宽表字段显示与拖拽排序"
     egaf-market-ui--watch-column-catalog cur '(name change_pct last)
     (lambda (next-cols)
       (egaf-set app :watch-full-cols next-cols)
       (egaf-market-api-save-settings-async app))
     default-cols)))

(defun egaf-market-ui--build-wide-watch-columns (app st watch-w up-col dn-col)
  "Build responsive Tongdaxin multi-column descriptors fitting WATCH-W."
  (let* ((nfont (egaf-market-ui--num-font st))
         (txt-col (egaf-style-get st :text))
         (sec-col (egaf-style-get st :text-secondary))
         (mut-col (egaf-style-get st :text-muted))
         (enabled (or (egaf-get app :watch-full-cols)
                      '(code name change_pct last change speed_pct
                        turnover_pct vol_ratio main_inflow amount volume
                        open high low amplitude_pct pe_dyn float_cap
                        total_cap chg_5d chg_ytd industry)))
         (ordered-catalog
          (let ((acc nil))
            (dolist (ck enabled)
              (when-let* ((ent (assq ck egaf-market-ui--watch-column-catalog)))
                (push ent acc)))
            (dolist (req '(name change_pct last))
              (unless (assq req acc)
                (when-let* ((ent (assq req egaf-market-ui--watch-column-catalog)))
                  (push ent acc))))
            (nreverse acc)))
         (col-min-w
          (lambda (w)
            (cond ((numberp w) (float w))
                  ((and (consp w) (eq (car w) :minmax) (numberp (nth 1 w)))
                   (float (nth 1 w)))
                  (t 64.0))))
         (budget (max 220.0 (- (float watch-w) 18.0)))
         (used-w 0.0)
         (fitted-keys
          (let ((acc nil))
            (dolist (req '(name change_pct last))
              (when-let* ((ent (assq req ordered-catalog)))
                (setq used-w (+ used-w (funcall col-min-w (plist-get (cdr ent) :w))))
                (push req acc)))
            (dolist (ent ordered-catalog)
              (let* ((ck (car ent))
                     (mw (funcall col-min-w (plist-get (cdr ent) :w))))
                (when (and (not (memq ck acc))
                           (<= (+ used-w mw) budget))
                  (setq used-w (+ used-w mw))
                  (push ck acc))))
            acc))
         (cell-box
          (lambda (txt col &optional align bold-p sans-p)
            (egaf-box :width 'fill :height 29.0 :padding '(0 5)
                      :align (if (eq align 'left) 'start 'end) :justify 'center
                      :overflow 'hidden
              (egaf-text txt :size 11.0
                         :font (unless sans-p nfont)
                         :weight (if bold-p 'bold 'normal)
                         :color col :ellipsis (eq align 'left)))))
         (px-col-fn
          (lambda (val row)
            (let ((prev (plist-get row :prev_close)))
              (cond ((not (and (numberp val) (numberp prev) (> prev 0))) txt-col)
                    ((> val (+ prev 1e-4)) up-col)
                    ((< val (- prev 1e-4)) dn-col)
                    (t txt-col))))))
    (delq
     nil
     (mapcar
      (lambda (ent)
        (let* ((ck (car ent))
               (pl (cdr ent)))
          (when (memq ck fitted-keys)
            (let ((kw (intern (concat ":" (symbol-name ck))))
                  (ttl (plist-get pl :title))
                  (w (plist-get pl :w))
                  (al (plist-get pl :align))
                  (sk (or (plist-get pl :sort) ck)))
              (list
               :key kw :sort-key sk :title ttl :width w :align al :mono (eq al 'right)
               :sort-value
               (when (eq ck 'code)
                 (lambda (r) (egaf-market-ui--short-code (plist-get r :symbol))))
               :render
               (pcase ck
                 ('code
                  (lambda (_v row _sel _s)
                    (funcall cell-box
                             (egaf-market-ui--short-code (plist-get row :symbol))
                             sec-col 'left nil nil)))
                 ('name
                  (lambda (v row is-sel _s)
                    (let ((top-p (member (plist-get row :symbol)
                                         (egaf-untracked (egaf-get app :pinned-top)))))
                      (if (not top-p)
                          (funcall cell-box (or v "—") txt-col 'left is-sel t)
                        (egaf-hstack :width 'fill :height 29.0 :padding '(0 5) :gap 3.0
                                     :align 'center :overflow 'hidden
                          (egaf-icon 'pin-top :size 9.5
                                     :color (egaf-style-get st :accent))
                          (egaf-text (or v "—") :size 11.0
                                     :weight (if is-sel 'bold 'medium)
                                     :color txt-col :ellipsis t))))))
                 ('change_pct
                  (lambda (v _row _sel _s)
                    (funcall cell-box (egaf-market-ui--fmt-pct v)
                             (egaf-market-ui--delta-color app st v) 'right t)))
                 ('last
                  (lambda (v row _sel _s)
                    (funcall cell-box
                             (egaf-market-ui--fmt-price v (plist-get row :decimals))
                             (egaf-market-ui--delta-color app st (plist-get row :change_pct))
                             'right t)))
                 ('change
                  (lambda (v row _sel _s)
                    (let ((dec (egaf-market-ui--price-decimals
                                (or (plist-get row :last) (plist-get row :prev_close))
                                (plist-get row :decimals))))
                      (funcall cell-box
                               (if (numberp v)
                                   (egaf-market-ui--fmt-delta v (plist-get row :last) dec)
                                 "—")
                               (egaf-market-ui--delta-color app st v) 'right))))
                 ((or 'speed_pct 'chg_5d 'chg_10d 'chg_20d 'chg_60d 'chg_mtd 'chg_ytd 'chg_1y 'dd_52w_pct)
                  (lambda (v _row _sel _s)
                    (funcall cell-box
                             (if (numberp v) (egaf-market-ui--fmt-pct v) "—")
                             (if (numberp v)
                                 (egaf-market-ui--delta-color app st v)
                               mut-col)
                             'right (and (eq ck 'speed_pct) (numberp v) (>= (abs v) 1.0)))))
                 ((or 'turnover_pct 'amplitude_pct 'amp_1y_pct)
                  (lambda (v _row _sel _s)
                    (funcall cell-box
                             (if (numberp v) (format "%.2f%%" v) "—")
                             (if (numberp v) txt-col mut-col) 'right)))
                 ('zt_days_1y
                  (lambda (v _row _sel _s)
                    (funcall cell-box
                             (if (numberp v) (format "%d" (round v)) "—")
                             (cond ((not (numberp v)) mut-col)
                                   ((>= v 3) up-col)
                                   (t sec-col))
                             'right)))
                 ('vol_ratio
                  (lambda (v _row _sel _s)
                    (funcall cell-box
                             (if (numberp v) (format "%.2f" v) "—")
                             (cond ((not (numberp v)) mut-col)
                                   ((>= v 2.0) up-col)
                                   (t txt-col))
                             'right)))
                 ('main_inflow
                  (lambda (v _row _sel _s)
                    (funcall cell-box
                             (if (numberp v) (egaf-market-ui--fmt-signed-compact v) "—")
                             (if (numberp v)
                                 (egaf-market-ui--delta-color app st v)
                               mut-col)
                             'right (and (numberp v) (>= (abs v) 1e8)))))
                 ((or 'amount 'volume 'float_cap 'total_cap)
                  (lambda (v _row _sel _s)
                    (funcall cell-box
                             (if (and (numberp v) (> v 0))
                                 (egaf-market-ui--fmt-compact v)
                               "—")
                             (if (and (numberp v) (> v 0)) sec-col mut-col) 'right)))
                 ((or 'open 'high 'low 'prev_close)
                  (lambda (v row _sel _s)
                    (funcall cell-box
                             (if (and (numberp v) (> v 0))
                                 (egaf-market-ui--fmt-price v (plist-get row :decimals))
                               "—")
                             (if (eq ck 'prev_close)
                                 sec-col
                               (funcall px-col-fn v row))
                             'right)))
                 ('pe_dyn
                  (lambda (v _row _sel _s)
                    (funcall cell-box
                             (if (numberp v) (format "%.1f" v) "—")
                             (cond ((not (numberp v)) mut-col)
                                   ((< v 0) dn-col)
                                   (t sec-col))
                             'right)))
                 ('industry
                  (lambda (v _row _sel _s)
                    (funcall cell-box (if (and (stringp v) (not (string-empty-p v))) v "—")
                             sec-col 'left nil t)))))))))
      ordered-catalog))))

(defun egaf-market-ui--watch-layout-icon (kind stroke-col &optional fill-col size)
  "Render crisp `12x12' GPU vector layout icon KIND (`cols', `dock-left',
`dock-bottom', `expand', `collapse') using consistent stroke geometry."
  (let ((sz (float (or size 12.0)))
        (fc (or fill-col stroke-col)))
    (egaf-vector
     :width sz :height sz :view-box 'pixel :pointer-events 'none
     :render
     (lambda (_w _h)
       (let ((s (/ sz 12.0)))
         (cl-labels ((sc (v) (* (float v) s)))
           (pcase kind
             ('cols
              (list (list :rect :x (sc 1.2) :y (sc 1.6) :w (sc 9.6) :h (sc 8.8)
                          :radius (sc 1.4) :stroke stroke-col :line-width 1.15)
                    (list :line :x1 (sc 4.4) :y1 (sc 1.8) :x2 (sc 4.4) :y2 (sc 10.2)
                          :stroke stroke-col :line-width 1.05)
                    (list :line :x1 (sc 7.6) :y1 (sc 1.8) :x2 (sc 7.6) :y2 (sc 10.2)
                          :stroke stroke-col :line-width 1.05)))
             ('dock-left
              (list (list :rect :x (sc 1.1) :y (sc 1.5) :w (sc 9.8) :h (sc 9.0)
                          :radius (sc 1.5) :stroke stroke-col :line-width 1.15)
                    (list :rect :x (sc 2.1) :y (sc 2.5) :w (sc 3.1) :h (sc 7.0)
                          :radius (sc 0.7) :fill fc)))
             ('dock-bottom
              (list (list :rect :x (sc 1.1) :y (sc 1.5) :w (sc 9.8) :h (sc 9.0)
                          :radius (sc 1.5) :stroke stroke-col :line-width 1.15)
                    (list :rect :x (sc 2.1) :y (sc 6.4) :w (sc 7.8) :h (sc 3.1)
                          :radius (sc 0.7) :fill fc)))
             ('collapse
              (list (list :line :x1 (sc 10.3) :y1 (sc 1.7) :x2 (sc 6.9) :y2 (sc 5.1)
                          :stroke fc :line-width 1.3)
                    (list :line :x1 (sc 6.9) :y1 (sc 2.3) :x2 (sc 6.9) :y2 (sc 5.1)
                          :stroke fc :line-width 1.3)
                    (list :line :x1 (sc 6.9) :y1 (sc 5.1) :x2 (sc 9.7) :y2 (sc 5.1)
                          :stroke fc :line-width 1.3)
                    (list :line :x1 (sc 1.7) :y1 (sc 10.3) :x2 (sc 5.1) :y2 (sc 6.9)
                          :stroke fc :line-width 1.3)
                    (list :line :x1 (sc 5.1) :y1 (sc 9.7) :x2 (sc 5.1) :y2 (sc 6.9)
                          :stroke fc :line-width 1.3)
                    (list :line :x1 (sc 5.1) :y1 (sc 6.9) :x2 (sc 2.3) :y2 (sc 6.9)
                          :stroke fc :line-width 1.3)))
             (_ ;; `expand'
              (list (list :line :x1 (sc 7.2) :y1 (sc 1.7) :x2 (sc 10.3) :y2 (sc 1.7)
                          :stroke stroke-col :line-width 1.25)
                    (list :line :x1 (sc 10.3) :y1 (sc 1.7) :x2 (sc 10.3) :y2 (sc 4.8)
                          :stroke stroke-col :line-width 1.25)
                    (list :line :x1 (sc 10.1) :y1 (sc 1.9) :x2 (sc 6.7) :y2 (sc 5.3)
                          :stroke stroke-col :line-width 1.25)
                    (list :line :x1 (sc 4.8) :y1 (sc 10.3) :x2 (sc 1.7) :y2 (sc 10.3)
                          :stroke stroke-col :line-width 1.25)
                    (list :line :x1 (sc 1.7) :y1 (sc 10.3) :x2 (sc 1.7) :y2 (sc 7.2)
                          :stroke stroke-col :line-width 1.25)
                    (list :line :x1 (sc 1.9) :y1 (sc 10.1) :x2 (sc 5.3) :y2 (sc 6.7)
                          :stroke stroke-col :line-width 1.25))))))))))

(defun egaf-market-ui--render-watch-layout-icons (app st eff-mode wide-grid-p)
  "Render unified pure-icon dock & fullscreen strip on the watchlist group bar.
Identical 1-click direct actions across `sidebar', `bottom', and `fullscreen'."
  (let* ((full-p (eq eff-mode 'fullscreen))
         (left-act (eq eff-mode 'sidebar))
         (bot-act (eq eff-mode 'bottom))
         (btn-w (if wide-grid-p 20.0 16.5))
         (btn-h (if wide-grid-p 20.0 18.0))
         (ic-sz (if wide-grid-p 12.0 11.0))
         (idle-col (egaf-style-get st :text-muted))
         (act-col (egaf-style-get st :accent))
         (act-bg (egaf-style-get st :surface-selected))
         (hov-bg (egaf-style-get st :surface-hover))
         (ctx-fn (lambda (ev)
                   (egaf-stop-propagation ev)
                   (egaf-market-ui--open-watch-dock-menu app ev)))
         (mk-btn
          (lambda (id key kind act-p tip on-click &optional on-ctx)
            (egaf-box :key key :id id
                      :width btn-w :height btn-h :radius 3.5 :flex-shrink 0.0
                      :align 'center :justify 'center :cursor 'hand
                      :bg (when act-p act-bg)
                      :hover (list :bg (if act-p act-bg hov-bg))
                      :tooltip tip
                      :on-click on-click
                      :on-context-menu on-ctx
              (egaf-market-ui--watch-layout-icon
               kind (if act-p act-col idle-col) (if act-p act-col idle-col) ic-sz)))))
    (egaf-hstack :id 'mkt-watch-layout-strip
                 :gap (if wide-grid-p 2.5 1.5) :align 'center :flex-shrink 0.0
      (append
       (when wide-grid-p
         (list
          (funcall mk-btn 'mkt-watch-cols-btn "wl-ic-cols" 'cols nil "定制显示列"
                   (lambda (ev)
                     (egaf-stop-propagation ev)
                     (egaf-market-ui--open-watch-columns-menu app ev)))
          (egaf-market-ui--meta-sep st 10.0)))
       (list
        (funcall mk-btn 'mkt-watch-dock-left-btn "wl-ic-left" 'dock-left left-act "靠左停靠"
                 (lambda (ev)
                   (egaf-stop-propagation ev)
                   (egaf-batch
                     (egaf-set app :watch-maximized nil)
                     (egaf-set app :watch-open t)
                     (egaf-set app :watch-dock 'left))
                   (egaf-market-api-save-settings-async app))
                 ctx-fn)
        (funcall mk-btn 'mkt-watch-dock-bottom-btn "wl-ic-bot" 'dock-bottom bot-act "靠底停靠"
                 (lambda (ev)
                   (egaf-stop-propagation ev)
                   (egaf-batch
                     (egaf-set app :watch-maximized nil)
                     (egaf-set app :watch-open t)
                     (egaf-set app :watch-dock 'bottom))
                   (egaf-market-api-save-settings-async app))
                 ctx-fn)
        (funcall mk-btn
                 (if full-p 'mkt-watch-collapse-btn 'mkt-watch-expand-btn)
                 "wl-ic-full"
                 (if full-p 'collapse 'expand)
                 full-p
                 (if full-p "退出全屏" "全屏自选")
                 (lambda (ev)
                   (egaf-stop-propagation ev)
                   (egaf-batch
                     (egaf-set app :watch-open t)
                     (egaf-set app :watch-maximized (not full-p))))
                 ctx-fn))))))

(defun egaf-market-ui--render-watchlist-pane (app st watch-w &optional mode)
  "Render watchlist table (`sidebar' 3-col or `bottom'/`fullscreen' grid)."
  (let* ((eff-mode (or mode (if (>= watch-w 520.0) 'bottom 'sidebar)))
         (wide-grid-p (memq eff-mode '(bottom fullscreen)))
         (full-p (eq eff-mode 'fullscreen))
         (vis-builtins (let ((raw (egaf-get app :watch-builtin-tabs)))
                         (if (listp raw) raw '(cn hkus fut))))
         (mkt-filter (let ((mf (egaf-get app :watch-filter 'all)))
                       (if (and (memq mf '(cn hkus fut))
                                (not (memq mf vis-builtins)))
                           'all
                         mf)))
         (groups (egaf-get app :watchlist-groups))
         (pinned-top (egaf-get app :pinned-top))
         (scroll-wrap (egaf-get app :scroll-wrap nil))
         (bqueue (egaf-get app :browse-queue))
         (bq-rows (and (consp bqueue) (plist-get bqueue :rows)))
         (bq-active (and (consp bq-rows) (not wide-grid-p)))
         (flashes (egaf-get app :watch-flashes nil))
         (dark-p (egaf-style-get st :dark))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (compact-p (< watch-w 224.0))
         (px-col-w (if compact-p 50.0 56.0))
         (pct-col-w (if compact-p 64.0 74.0))
         (name-min-w (if compact-p 66.0 80.0))
         (rows (if bq-active bq-rows (egaf-get app :watchlist)))
         (active-grp (and (not bq-active)
                          (stringp mkt-filter)
                          (cl-find mkt-filter groups :test #'equal
                                   :key (lambda (g) (plist-get g :id)))))
         (grp-empty-p (and active-grp
                           (null (let ((gsyms (plist-get active-grp :symbols)))
                                   (cl-find-if (lambda (r) (member (plist-get r :symbol) gsyms))
                                               rows)))))
         (all-tabs
          (append
           (list (list :id 'all :label "全部" :group nil))
           (delq nil
                 (mapcar (lambda (bk)
                           (when-let* ((lbl (cdr (assq bk '((cn . "沪深")
                                                            (hkus . "港美")
                                                            (fut . "期货"))))))
                             (list :id bk :label lbl :group nil)))
                         vis-builtins))
           (mapcar (lambda (g)
                     (list :id (plist-get g :id)
                           :label (or (plist-get g :name) "分组")
                           :group g))
                   groups)))
         ;; Exact width budget without double-subtracting `sliders' (`19dp')!
         ;; Right dock controls = `52dp' (`sidebar` / `bottom`) or `98dp' (`wide-grid-p`),
         ;; plus `20dp' `sliders' button + `6dp' horizontal bar padding.
         (right-controls-w (+ (if wide-grid-p 98.0 52.0) 20.0 6.0))
         (row1-budget (max 96.0 (- (float watch-w) right-controls-w)))
         (full-row-budget (max 120.0 (- (float watch-w) 8.0)))
         (part (egaf-market-ui--partition-watch-tabs-multirow
                all-tabs mkt-filter row1-budget full-row-budget st (if wide-grid-p 1 2)))
         (vis-tabs (nth 0 part))
         (extra-tab-rows (nth 1 part))
         (ovf-tabs (nth 2 part))
         (cycle-watch-tab
          (lambda (ev)
            (let* ((dx (float (or (plist-get ev :dx) 0.0)))
                   (dy (float (or (plist-get ev :dy) 0.0)))
                   (delta (if (> (abs dx) (abs dy)) dx dy))
                   (n-tabs (length all-tabs)))
              (when (and (> n-tabs 1) (> (abs delta) 0.05))
                (let* ((cur-i (or (cl-position mkt-filter all-tabs :test #'equal
                                               :key (lambda (it) (plist-get it :id)))
                                  0))
                       (nxt-i (mod (+ cur-i (if (> delta 0) 1 -1)) n-tabs))
                       (nxt-id (plist-get (nth nxt-i all-tabs) :id)))
                  (egaf-batch
                    (when bq-active (egaf-set app :browse-queue nil))
                    (egaf-set app :watch-filter nxt-id)))))))
         (render-tab-chip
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
               :height 21.0 :pad-x 2.2 :radius 4.0 :font-size 10.3
               :tooltip (if grp
                            "左键筛选分组 · 滚轮切换分组 · 右键管理成分、排序、重命名或删除"
                          "左键筛选分类 · 滚轮切换分组 · 右键打开自选分组管理或隐藏分类标签")
               :on-click (lambda (_e)
                           (egaf-batch
                             (when bq-active (egaf-set app :browse-queue nil))
                             (egaf-set app :watch-filter tid)))
               :on-context-menu
               (if grp
                   (lambda (ev)
                     (egaf-ui-popup-menu
                      app ev
                      `((,(format "管理「%s」成分与拖拽排序…" lbl)
                         ,(lambda (_e)
                            (when (fboundp 'egaf-market-ui-open-group-manager)
                              (egaf-market-ui-open-group-manager app tid)))
                         :icon sliders)
                        (,(format "导入外部列表到「%s」…" lbl)
                         ,(lambda (_e)
                            (egaf-market-ui-open-watchlist-io app 'import lbl))
                         :icon download)
                        (,(format "AI 横向对比「%s」分组标的" lbl)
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
                            (egaf-ui-prompt
                             app
                             :title (format "重命名自选分组「%s」" lbl)
                             :placeholder "输入新分组名称 (建议 2-4 字，如 持仓 / 科技)"
                             :initial lbl
                             :confirm-label "保存"
                             :on-submit
                             (lambda (nn)
                               (unless (string-empty-p (string-trim nn))
                                 (egaf-market-api-group-save app nn tid))))))
                        separator
                        (,(format "删除分组「%s」" lbl)
                         ,(lambda (_e) (egaf-market-api-group-delete app tid))
                         :icon close :danger t))))
                 (lambda (ev)
                   (egaf-ui-popup-menu
                    app ev
                    (append
                     (when (fboundp 'egaf-market-ui-open-group-manager)
                       `((,(format "⊞ 自选分组管理（查看「%s」）…" lbl)
                          ,(lambda (_e)
                             (egaf-market-ui-open-group-manager app tid)))))
                     (when (memq tid '(cn hkus fut))
                       `((,(format "在自选顶栏隐藏「%s」标签" lbl)
                          ,(lambda (_e)
                             (let ((nxt (delq tid (copy-sequence vis-builtins))))
                               (egaf-batch
                                 (egaf-set app :watch-builtin-tabs nxt)
                                 (when (eq (egaf-untracked (egaf-get app :watch-filter)) tid)
                                   (egaf-set app :watch-filter 'all)))
                               (egaf-market-api-save-settings-async app))))))
                     `(separator
                       ("↓ 导入外部自选列表 (.dat/.blk/.ebk/.csv)…"
                        ,(lambda (_e) (egaf-market-ui-open-watchlist-io app 'import)))
                       ("↑ 导出自选股备份 (.blk/.ebk/.csv/.txt)…"
                        ,(lambda (_e) (egaf-market-ui-open-watchlist-io app 'export))))))))))))
         (render-more-btn
          (lambda ()
            (egaf-box :key "wf-more" :id 'mkt-wf-more
                      :width 18.0 :height 20.0 :radius 3.5 :flex-shrink 0.0
                      :align 'center :justify 'center :cursor 'hand
                      :tooltip (format "更多分组 (%d)" (length ovf-tabs))
                      :hover (list :bg (egaf-style-get st :surface-hover))
                      :on-click
                      (lambda (ev)
                        (egaf-ui-popup-menu
                         app ev
                         (append
                          (mapcar
                           (lambda (it)
                             (let ((tid (plist-get it :id))
                                   (lbl (plist-get it :label)))
                               (list (if (equal mkt-filter tid)
                                         (format "✓ %s" lbl)
                                       lbl)
                                     (lambda (_e)
                                       (egaf-batch
                                         (when bq-active (egaf-set app :browse-queue nil))
                                         (egaf-set app :watch-filter tid))))))
                           ovf-tabs)
                          (when (fboundp 'egaf-market-ui-open-group-manager)
                            `(separator
                              ("管理全部自选分类与拖拽排序…"
                               ,(lambda (_e)
                                  (egaf-market-ui-open-group-manager app))
                               :icon sliders))))))
              (egaf-icon 'more-horiz :size 11.0
                         :color (egaf-style-get st :text-secondary)))))
         (row-wash-bg
          (lambda (sym)
            (or (when-let* ((fl (and flashes (assoc sym flashes))))
                  (let* ((dir (nth 1 fl))
                         (stage (or (nth 2 fl) 1))
                         (base (if (eq dir 'up) up-col dn-col))
                         (alpha (cond ((and (= stage 2) dark-p) 0.14)
                                      ((= stage 2) 0.11)
                                      (dark-p 0.06)
                                      (t 0.05))))
                    (egaf-color-alpha base alpha)))
                (when (and (not bq-active) pinned-top (member sym pinned-top))
                  (egaf-color-alpha (egaf-style-get st :accent)
                                    (if dark-p 0.052 0.036)))))))
    (egaf-vstack :key 'watch-pane :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :surface)
      (apply
       #'egaf-hstack
       (append
        (list :id 'mkt-watch-filter-bar
              :width 'fill :height 30.0 :padding '(0 3)
              :gap 1.0 :align 'center :overflow 'hidden
              :bg (egaf-style-get st :surface)
              :border-bottom (unless extra-tab-rows
                               (list 1.0 (egaf-style-get st :border-subtle)))
              :on-wheel cycle-watch-tab)
        (unless full-p
          (let ((dprops (copy-sequence
                         (egaf-ui-dock-drag-props
                          app 'watch
                          :current-slot (if (eq eff-mode 'bottom) 'bottom 'left)
                          :slots '(left bottom)
                          :host-id 'mkt-term-split
                          :on-drop
                          (lambda (slot)
                            (when (memq slot '(left bottom))
                              (egaf-batch
                                (egaf-set app :watch-maximized nil)
                                (egaf-set app :watch-open t)
                                (egaf-set app :watch-dock slot))
                              (egaf-market-api-save-settings-async app)))))))
            (plist-put dprops :cursor nil)))
        (append
         (mapcar render-tab-chip vis-tabs)
         (when (and ovf-tabs (null extra-tab-rows))
           (list (funcall render-more-btn)))
         ;; Semantically honest group & category settings trigger (`sliders' vector icon)
         ;; immediately after the rightmost Row-1 tab, opening Group Manager directly in 1 click!
         (list
          (egaf-box :key "wf-add-g" :id 'mkt-wf-add-group
                    :width 19.0 :height 20.0 :radius 4.0 :flex-shrink 0.0
                    :align 'center :justify 'center :cursor 'hand
                    :hover (list :bg (egaf-style-get st :surface-hover))
                    :tooltip "自选分类与分组管理（新建 · 拖拽排序 · 批量归组 · 导入导出）"
                    :on-click
                    (lambda (_ev)
                      (egaf-market-ui-open-group-manager
                       app (and active-grp (plist-get active-grp :id))))
            (egaf-icon 'sliders :size 11.0
                       :color (egaf-style-get st :text-secondary)))
          (egaf-spacer)
          (egaf-market-ui--render-watch-layout-icons app st eff-mode wide-grid-p)))))
      (when extra-tab-rows
        (egaf-vstack :id 'mkt-watch-filter-extra-rows
                     :width 'fill :padding '(0 3 3 3) :gap 1.5
                     :bg (egaf-style-get st :surface)
                     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                     :on-wheel cycle-watch-tab
          (cl-loop for erow in extra-tab-rows
                   for ridx from 0
                   for last-r = (= ridx (1- (length extra-tab-rows)))
                   collect
                   (egaf-hstack :key (format "wf-erow-%d" ridx)
                                :width 'fill :height 21.0 :gap 1.0
                                :align 'center :overflow 'hidden
                     (append
                      (mapcar render-tab-chip erow)
                      (when (and last-r ovf-tabs)
                        (list (funcall render-more-btn))))))))
      (when bq-active
        (let* ((qttl (or (plist-get bqueue :title) "列表浏览"))
               (sel-sym (egaf-get app :selected-symbol))
               (qidx (cl-position sel-sym bq-rows :test #'equal
                                  :key (lambda (r) (plist-get r :symbol))))
               (pos-txt (if qidx
                            (format "%d/%d" (1+ qidx) (length bq-rows))
                          (format "%d只" (length bq-rows)))))
          (egaf-hstack :id 'mkt-browse-queue-bar
                       :width 'fill :height 25.0 :padding '(0 6)
                       :justify 'between :align 'center
                       :bg (egaf-style-get st :bg-subtle)
                       :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
            (egaf-text (format "%s (%s)" qttl pos-txt)
                       :size 10.2 :weight 'medium
                       :color (egaf-style-get st :accent) :ellipsis t)
            (egaf-market-ui--chip
             "回自选 ×" :id 'mkt-browse-queue-clear :st st
             :height 18.0 :pad-x 5.0 :radius 3.5 :font-size 9.5
             :on-click (lambda (_e) (egaf-set app :browse-queue nil))))))
      (if grp-empty-p
          (let ((gid (plist-get active-grp :id))
                (gnm (or (plist-get active-grp :name) "当前分组")))
            (egaf-vstack :id 'mkt-watch-grp-empty
                         :width 'fill :flex 1.0 :padding '(18 12) :gap 10.0
                         :align 'center :justify 'center
              (egaf-text (format "「%s」暂无成分股" gnm)
                         :size 12.0 :weight 'bold :color (egaf-style-get st :text-secondary))
              (egaf-text "可从全部自选批量勾选移入，或直接导入外部列表到此分组"
                         :size 10.5 :color (egaf-style-get st :text-muted)
                         :align 'center :wrap t)
              (egaf-vstack :gap 6.0 :align 'center
                (egaf-ui-button "从全部自选勾选移入…" :id 'mkt-wf-empty-pick
                                :variant 'secondary :size 'xs :style st
                                :on-click (lambda (_e)
                                            (when (fboundp 'egaf-market-ui-open-group-manager)
                                              (egaf-market-ui-open-group-manager app gid))))
                (egaf-ui-button "导入文件 / 剪贴板到此组…" :id 'mkt-wf-empty-import
                                :variant 'ghost :size 'xs :style st
                                :on-click (lambda (_e)
                                            (egaf-market-ui-open-watchlist-io app 'import gnm))))))
        (egaf-ui-data-table
         :key (if bq-active 'watch-dt-queue (if full-p 'watch-dt-full (if wide-grid-p 'watch-dt-wide 'watch-dt)))
         :id 'mkt-watch-table :scroll-id 'mkt-watch-scroll
         :flex 1.0 :row-height (if wide-grid-p 31.0 35.0)
         :resizable wide-grid-p
         :scroll-wrap scroll-wrap
         :pinned-p (when (and (not bq-active) (consp pinned-top))
                     (lambda (r) (not (null (member (plist-get r :symbol) pinned-top)))))
         :row-id :symbol :bind :selected-symbol
         :row-bg (lambda (row _is-sel _ridx _s)
                   (funcall row-wash-bg (plist-get row :symbol)))
         :dom-collection 'watchlist
         :dom-title "Watchlist (C-x C-q reorder / add code / delete)"
         :dom-editable (not bq-active)
         :dom-format-row #'egaf-market-dom-format-watch
         :on-dom-commit (lambda (diff rollback)
                          (egaf-market-dom-commit-watch app diff rollback))
         :where (cond
                 (bq-active nil)
                 (active-grp
                  (let ((gsyms (plist-get active-grp :symbols)))
                    (lambda (r) (member (plist-get r :symbol) gsyms))))
                 ((eq mkt-filter 'cn)   #'egaf-market-ui--watch-cn-p)
                 ((eq mkt-filter 'hkus) #'egaf-market-ui--watch-hkus-p)
                 ((eq mkt-filter 'fut)  #'egaf-market-ui--watch-fut-p)
                 (t nil))
         :rows rows
         :empty-title "当前分组暂无自选标的"
         :empty-subtitle "按 / 搜索并收藏标的，或点 + 管理分组"
         :on-scroll (lambda (&rest _)
                      (egaf-market-ui-note-table-scroll app))
         :on-select (lambda (row _id _idx)
                      (egaf-market-ui-commit-shift-preview app)
                      (when (fboundp 'egaf-market-ui-close-hover-preview-card)
                        (egaf-market-ui-close-hover-preview-card app t))
                      (egaf-market-api-select-symbol app (plist-get row :symbol)))
         :on-row-hover
         (lambda (row _id ridx entered-p &optional ev)
           (egaf-market-ui-handle-item-hover
            app (plist-get row :symbol) entered-p ev
            (list :allow-unshifted t
                  :anchor-id (intern (format "mkt-watch-table-row-%d" ridx))
                  :placement (if (or full-p (eq eff-mode 'bottom))
                                 'top-start
                               'right-start)
                  :row row)))
         :on-activate (lambda (row _id _idx)
                        (let ((sym (plist-get row :symbol)))
                          (egaf-market-ui-commit-shift-preview app)
                          (when (fboundp 'egaf-market-ui-close-hover-preview-card)
                            (egaf-market-ui-close-hover-preview-card app t))
                          (egaf-market-api-select-symbol app sym)
                          (if full-p
                              (egaf-set app :watch-maximized nil)
                            (egaf-market-ui-switch-tab app 'f9))))
         :on-context-menu
         (lambda (ev row _id _idx)
           (egaf-market-ui-cancel-hover-select)
           (when (fboundp 'egaf-market-ui-close-hover-preview-card)
             (egaf-market-ui-close-hover-preview-card app t))
           (let ((sym (plist-get row :symbol))
                 (nm (or (plist-get row :name) "")))
             (egaf-ui-popup-menu
              app ev
              (egaf-market-ui-stock-action-menu-items app sym nm row))))
         :columns
         (if wide-grid-p
             (egaf-market-ui--build-wide-watch-columns app st watch-w up-col dn-col)
           `((:key :name :title "标的" :width (:minmax ,name-min-w (:fr 1))
              :render
              ,(lambda (_v row is-sel s)
                 (let* ((sym (plist-get row :symbol))
                        (nm (or (plist-get row :name) ""))
                        (code (egaf-market-ui--short-code sym))
                        (top-p (and (not bq-active) pinned-top (member sym pinned-top))))
                   (egaf-vstack :width 'fill :height 33.0 :padding '(2 4) :gap 1.0
                                :justify 'center :overflow 'hidden
                     (if top-p
                         (egaf-hstack :width 'fill :gap 3.0 :align 'center :overflow 'hidden
                           (egaf-icon 'pin-top :size 9.5
                                      :color (egaf-style-get s :accent))
                           (egaf-text nm :size (if compact-p 11.0 11.5)
                                      :weight (if is-sel 'bold 'medium)
                                      :color (egaf-style-get s :text) :ellipsis t))
                       (egaf-text nm :size (if compact-p 11.0 11.5)
                                  :weight (if is-sel 'bold 'medium)
                                  :color (egaf-style-get s :text) :ellipsis t))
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
                 (let ((col (cond ((not (numberp v)) (egaf-style-get s :text-muted))
                                  ((> v 0.001) up-col)
                                  ((< v -0.001) dn-col)
                                  (t (egaf-style-get s :text-muted)))))
                   (egaf-box :width 'fill :height 33.0 :padding '(0 4)
                             :align 'end :justify 'center
                     (egaf-text (egaf-market-ui--fmt-pct v)
                                :size (if compact-p 10.0 10.5)
                                :font (egaf-market-ui--num-font s) :weight 'bold
                                :color col :ellipsis nil))))))))))))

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

(defun egaf-market-ui--render-f5-dock (app st &optional in-bottom dock-w)
  "Render crisp 264dp live F5 Order Book, 4-Module `盘口' & AI (or inline bottom)."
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
         (raw-sub (egaf-get app :f5-sub 'orderbook))
         (sub (if (memq raw-sub '(orderbook brief flow radar ai)) raw-sub 'brief))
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
     :key (if in-bottom 'f5-bottom-root 'f5-dock-root)
     :id 'mkt-f5-dock
     :width (if in-bottom 'fill (or dock-w 264.0)) :height 'fill
     :flex (when in-bottom 1.0)
     :flex-shrink (unless in-bottom 0.0)
     :overflow 'hidden
     :bg (egaf-style-get st :surface)
     :border-left (unless in-bottom (list 1.0 (egaf-style-get st :border)))
     :dom-ignore t
     ;; Crisp 3-Tab Real-Time Trading Header: 五档 | 盘口 | AI  +  F9›  ×
     (let ((norm-sub (pcase sub
                       ((or 'flow 'radar) 'brief)
                       (_ sub))))
       (egaf-hstack
        :id 'mkt-f5-bar
        :width 'fill :height 30.0 :padding '(0 6) :justify 'between :align 'center
        :overflow 'hidden
        :bg (egaf-style-get st :surface)
        :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (egaf-hstack :id 'mkt-f5-tabs :gap 3.0 :align 'center
          (mapcar
           (lambda (pair)
             (let ((k (car pair))
                   (lbl (cadr pair)))
               (egaf-market-ui--chip
                lbl
                :key (format "f5t-%s" k)
                :id (intern (format "mkt-f5-tabs-%s" k))
                :st st :active (eq norm-sub k)
                :dot (and (eq k 'ai) (egaf-get app :ai-streaming nil))
                :height 21.0 :pad-x 9.5 :radius 3.5 :font-size 10.5
                :on-click (lambda (_e)
                            (egaf-set app :f5-sub k)
                            (when (eq k 'brief)
                              (egaf-market-api-load-stock-brief app sym))
                            (when (eq k 'ai)
                              (when (or (not (equal (egaf-untracked (egaf-get app :ai-scope)) "stock"))
                                        (not (equal (egaf-untracked (egaf-get app :ai-symbols-key)) sym)))
                                (egaf-market-api-ai-on-symbol-switch app sym))
                              (when (null (egaf-untracked (egaf-get app :ai-status)))
                                (egaf-market-api-ai-refresh-status app)))))))
           '((orderbook "五档")
             (brief     "盘口")
             (ai        "AI"))))
        (egaf-hstack :gap 3.0 :align 'center :flex-shrink 0.0
          (let ((sb-hero-p (eq (egaf-get app :hero-layout 'standard) 'sidebar)))
            (egaf-box :id 'mkt-f5-hero-layout :height 20.0 :padding '(0 5) :radius 3.5
                      :align 'center :justify 'center :cursor 'hand
                      :bg (when sb-hero-p (egaf-style-get st :accent-soft))
                      :hover (list :bg (egaf-style-get st :surface-hover))
                      :tooltip (if sb-hero-p
                                   "当前为右侧集中盘口模式（顶部已收起开高低收释放 K 线高度）· 点击恢复顶部双行报价头"
                                 "将顶部开高低收/换手/市值收拢至右侧五档集中查看（释放 K 线高度，同屏零重复）")
                      :on-click (lambda (_e)
                                  (let ((nxt (if sb-hero-p 'standard 'sidebar)))
                                    (egaf-batch
                                      (egaf-set app :hero-layout nxt)
                                      (when (eq nxt 'sidebar)
                                        (egaf-set app :f5-sub 'orderbook)))
                                    (egaf-market-api-save-settings-async app)))
              (egaf-text (if sb-hero-p "已收拢" "收拢") :size 9.5 :weight 'medium
                         :color (if sb-hero-p
                                    (egaf-style-get st :accent)
                                  (egaf-style-get st :text-muted))
                         :ellipsis nil)))
          (egaf-box :id 'mkt-f5-expand-f9 :height 20.0 :padding '(0 6) :radius 3.5
                    :align 'center :justify 'center :cursor 'hand
                    :hover (list :bg (egaf-style-get st :surface-hover))
                    :tooltip "跳转 F9 个股深度基本面：资料 / 财务 / 资讯 / 公告 / 研报 (3)"
                    :on-click (lambda (_e) (egaf-market-ui-expand-to-f9 app 'profile))
            (egaf-text "F9深度›" :size 9.8 :weight 'medium
                       :color (egaf-style-get st :text-secondary) :ellipsis nil))
          (egaf-box :id 'mkt-f5-close :width 18.0 :height 20.0 :radius 3.5
                    :align 'center :justify 'center :cursor 'hand
                    :hover (list :bg (egaf-style-get st :surface-hover))
                    :tooltip "收起五档盘口面板 (p)"
                    :on-click (lambda (_e)
                                (egaf-set app :f5-dock-open nil)
                                (egaf-market-api-save-settings-async app))
            (egaf-icon 'close :size 10.0 :color (egaf-style-get st :text-muted))))))
     ;; Body: `ai' mounts isolated streaming AI Copilot; `orderbook' renders vertical in
     ;; right sidebar or horizontal 2-column (orderbook | live ticks) when inline below chart!
     (cond
      ((eq sub 'ai)
       (egaf-market-ai-panel :key (if in-bottom 'f5-ai-bpanel 'f5-ai-panel)
                             :symbol sym :in-drawer nil))
      ((eq sub 'orderbook)
       (let* ((wb (plist-get f5 :weibi))
              (wc (plist-get f5 :weicha))
              (bid-ratio (if (numberp wb) (min 0.95 (max 0.05 (* 0.5 (+ 1.0 (/ wb 100.0))))) 0.5))
              (f5-ticks (egaf-market-api--normalize-newest-ticks
                         (egaf-market-api--sanitize-cn-ticks sym (plist-get f5 :ticks) t)))
              (dock-ticks (and (equal (egaf-get app :dock-ticks-sym) sym)
                               (egaf-market-api--sanitize-cn-ticks sym (egaf-get app :dock-ticks) nil)))
              (all-ticks (if (consp dock-ticks)
                             (egaf-market-api--merge-newest-ticks f5-ticks dock-ticks)
                           f5-ticks))
              (total-ticks (length all-ticks))
              (tick-ord (egaf-get app :tick-order 'bottom))
              (bottom-p (not (eq tick-ord 'top)))
              (tick-off (max 0 (or (egaf-get app :f5-tick-offset 0) 0)))
              (last-px (plist-get q :last))
              (pct (plist-get q :change_pct))
              (dec (egaf-market-ui--price-decimals (or last-px prev) (plist-get q :decimals)))
              (lim-up (plist-get f5 :limit_up))
              (lim-dn (plist-get f5 :limit_down))
              (px-eps (+ 0.006 (* 0.5 (expt 10.0 (- dec)))))
              (at-limit-up-p
               (and (null asks) (consp bids)
                    (or (and (numberp lim-up) (> lim-up 0) (numberp last-px)
                             (<= (abs (- (float last-px) (float lim-up))) px-eps))
                        (and (numberp pct) (>= pct 9.6)))))
              (at-limit-dn-p
               (and (null bids) (consp asks)
                    (or (and (numberp lim-dn) (> lim-dn 0) (numberp last-px)
                             (<= (abs (- (float last-px) (float lim-dn))) px-eps))
                        (and (numberp pct) (<= pct -9.6)))))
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
              (f5-loading (egaf-get app :f5-loading nil))
              (kl-loading (egaf-get app :loading nil))
              (ticks-loading (egaf-get app :dock-ticks-loading nil))
              (sidebar-hero-p (and (not in-bottom)
                                   (eq (egaf-get app :hero-layout 'standard) 'sidebar)))
              (asks-h (if asks (* 19.0 (length asks)) 22.0))
              (bids-h (if bids (* 19.0 (length bids)) 22.0))
              (micro-h (if sidebar-hero-p 156.0 84.0))
              (book-h (+ 8.0 27.5 asks-h 29.0 bids-h micro-h 6.0))
              (hit-rows-ref (egaf-use-ref :f5-hit-rows nil))
              (tick-px-ref (egaf-use-ref :f5-tick-px 0.0))
              (tick-vis-ref (egaf-use-ref :f5-tick-vis 18))
              (book-click-fn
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
                                   :variant 'info :duration 1.8 :placement 'top-center))))))))
              (ticks-hdr-node
               (egaf-hstack
                :key (if in-bottom 'f5-ticks-bhdr 'f5-ticks-hdr)
                :id 'mkt-f5-ticks-hdr
                :width 'fill :height 25.0 :padding '(0 10) :gap 4.5
                :align 'center :flex-shrink 0.0
                :border-top (unless in-bottom (list 1.0 bd-sub))
                :border-bottom (when in-bottom (list 1.0 bd-sub))
                (egaf-text "逐笔明细" :size 10.5 :weight 'bold :color sec-col :ellipsis nil)
                (egaf-market-ui--chip
                 (if bottom-p "↓最新在下" "↑最新在上")
                 :id 'mkt-f5-tick-order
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
                   :id 'mkt-f5-tick-latest
                   :st st :active t
                   :height 18.0 :pad-x 5.0 :radius 3.0 :font-size 9.0
                   :tooltip "回到最新实时成交位置"
                   :on-click (lambda (_e)
                               (egaf-set-value tick-px-ref 0.0)
                               (egaf-set app :f5-tick-offset 0))))
                (egaf-spacer)
                (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0
                  (egaf-box :id 'mkt-f5-open-f1
                            :height 18.0 :padding '(0 3) :radius 3.0
                            :align 'center :justify 'center :cursor 'hand
                            :hover (list :bg (egaf-style-get st :surface-hover))
                            :tooltip "打开当日全量逐笔成交明细与大单筛选弹窗 (F1)"
                            :on-click (lambda (_e) (egaf-market-ui-open-ticks-modal app 'ticks))
                    (egaf-text "F1明细" :size 9.5 :font nfont :weight 'medium
                               :color acc-col :ellipsis nil))
                  (egaf-text "·" :size 9.5 :color muted-col)
                  (egaf-box :id 'mkt-f5-open-f2
                            :height 18.0 :padding '(0 3) :radius 3.0
                            :align 'center :justify 'center :cursor 'hand
                            :hover (list :bg (egaf-style-get st :surface-hover))
                            :tooltip "打开当日分价成交筹码分布弹窗 (F2)"
                            :on-click (lambda (_e) (egaf-market-ui-open-ticks-modal app 'levels))
                    (egaf-text "F2分价›" :size 9.5 :font nfont :weight 'medium
                               :color acc-col :ellipsis nil)))))
              (ticks-vec-node
               (egaf-vector
                :key (if in-bottom 'f5-ticks-bvec 'f5-ticks-vec)
                :id 'mkt-f5-ticks-vec
                :width 'fill :height 'fill :min-height 72.0 :flex 1.0 :view-box 'pixel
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
                         (inner-w (max 150.0 (- w (* 2.0 pad-x))))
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
                        (push (list :text :x pad-x :y 12.0
                                    :text (if (or ticks-loading f5-loading kl-loading)
                                              "正在同步今日逐笔成交明细…"
                                            "等待今日实时成交明细…")
                                    :size 10.0 :color (if (or ticks-loading f5-loading kl-loading) acc-col muted-col)
                                    :valign 'middle)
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
                    (nreverse cmds))))))
         (if in-bottom
             ;; Narrow-Screen Inline Bottom Deck: Side-by-Side [Left: 5-Level Book | Right: Ticks]
             (egaf-hstack :key 'f5-book-hbox :width 'fill :height 'fill :flex 1.0 :overflow 'hidden
               (egaf-vector
                :key 'f5-book-bvec :id 'mkt-f5-orderbook-vec
                :flex 1.04 :height 'fill :view-box 'pixel :cursor 'hand
                :border-right (list 1.0 bd-sub)
                :tooltip "点击五档价位或现价一键带入模拟委托价"
                :on-click book-click-fn
                :render
                (lambda (w h)
                  (let* ((pad-x 10.0)
                         (inner-w (max 140.0 (- w (* 2.0 pad-x))))
                         (rx (- w pad-x))
                         (px-x (+ pad-x (min 92.0 (* inner-w 0.42))))
                         (bar-rx (- rx 48.0))
                         (bar-max (max 12.0 (- bar-rx (+ px-x 8.0))))
                         (n-lv (+ (max 1 (length asks)) (max 1 (length bids))))
                         (row-h (min 18.0 (max 12.5 (/ (max 110.0 (- h 48.0)) (float (max 1 n-lv))))))
                         (y 5.0)
                         (hit-rows nil)
                         (cmds nil))
                    (push (list :text :x pad-x :y (+ y 5.5)
                                :text (format "委比 %s" (if (numberp wb) (format "%+.2f%%" wb) "—"))
                                :size 9.5 :font nfont :color wb-col :valign 'middle)
                          cmds)
                    (push (list :text :x rx :y (+ y 5.5)
                                :text (format "委差 %s" (if (numberp wc) (format "%+d" (round wc)) "—"))
                                :size 9.5 :font nfont :color wc-col :align 'right :valign 'middle)
                          cmds)
                    (let ((by (+ y 13.5))
                          (bw-bid (* inner-w bid-ratio)))
                      (push (list :rect :x pad-x :y by :w inner-w :h 3.5 :radius 1.75 :fill track-col) cmds)
                      (push (list :rect :x pad-x :y by :w (max 2.0 bw-bid) :h 3.5 :radius 1.75 :fill up-col) cmds)
                      (push (list :rect :x (+ pad-x bw-bid) :y by
                                  :w (max 2.0 (- inner-w bw-bid)) :h 3.5 :radius 1.75 :fill dn-col)
                            cmds))
                    (setq y (+ y 21.0))
                    (if (null asks)
                        (progn
                          (push (list :text :x pad-x :y (+ y 8.0)
                                      :text (cond (at-limit-up-p "涨停封板 · 五档卖盘已清空")
                                                  ((and (null bids) (or f5-loading kl-loading)) "正在同步五档买卖盘口…")
                                                  (t "暂无五档委卖盘口"))
                                      :size 9.8
                                      :weight (if at-limit-up-p 'medium 'normal)
                                      :color (cond (at-limit-up-p up-col)
                                                   ((and (null bids) (or f5-loading kl-loading)) acc-col)
                                                   (t muted-col))
                                      :valign 'middle)
                                cmds)
                          (setq y (+ y row-h)))
                      (dolist (lv asks)
                        (let* ((n (plist-get lv :level))
                               (p (plist-get lv :price))
                               (v (or (plist-get lv :vol) 0))
                               (bw (max 2.0 (* bar-max (/ (float v) max-book-vol))))
                               (cy (+ y (* 0.5 row-h))))
                          (push (list :text :x pad-x :y cy :text (format "卖%d" n)
                                      :size 9.5 :color muted-col :valign 'middle)
                                cmds)
                          (push (list :text :x px-x :y cy :text (egaf-market-ui--fmt-price p dec)
                                      :size 10.0 :font nfont :weight 'medium
                                      :color (funcall px-col p) :align 'right :valign 'middle)
                                cmds)
                          (push (list :rect :x (- bar-rx bw) :y (- cy 4.0) :w bw :h 8.0 :radius 1.5 :fill dn-bar) cmds)
                          (push (list :text :x rx :y cy :text (format "%d" (round v))
                                      :size 9.5 :font nfont :color sec-col :align 'right :valign 'middle)
                                cmds)
                          (when (numberp p) (push (list y (+ y row-h) p 'long) hit-rows))
                          (setq y (+ y row-h)))))
                    (let ((cy (+ y 10.0))
                          (px-txt (egaf-market-ui--fmt-price last-px dec)))
                      (when (numberp last-px) (push (list y (+ y 20.0) last-px 'long) hit-rows))
                      (push (list :rect :x pad-x :y (+ y 1.0) :w inner-w :h 18.0 :radius 3.0
                                  :fill bg-sub :stroke bd-sub :line-width 1.0)
                            cmds)
                      (push (list :text :x (+ pad-x 6.0) :y cy :text "现价" :size 9.2 :color muted-col :valign 'middle) cmds)
                      (push (list :text :x (+ pad-x 32.0) :y cy :text px-txt
                                  :size 10.5 :font nfont :weight 'bold :color mcol :valign 'middle)
                            cmds)
                      (push (list :text :x (- rx 6.0) :y cy
                                  :text (format "外%s/内%s"
                                                (egaf-market-ui--fmt-compact (plist-get f5 :outer_vol))
                                                (egaf-market-ui--fmt-compact (plist-get f5 :inner_vol)))
                                  :size 9.0 :font nfont :color muted-col :align 'right :valign 'middle)
                            cmds))
                    (setq y (+ y 21.0))
                    (if (null bids)
                        (progn
                          (push (list :text :x pad-x :y (+ y 8.0)
                                      :text (cond (at-limit-dn-p "跌停封板 · 五档买盘已清空")
                                                  ((and (null asks) (or f5-loading kl-loading)) "正在同步五档委买盘口…")
                                                  (t "暂无五档委买盘口"))
                                      :size 9.8
                                      :weight (if at-limit-dn-p 'medium 'normal)
                                      :color (cond (at-limit-dn-p dn-col)
                                                   ((and (null asks) (or f5-loading kl-loading)) acc-col)
                                                   (t muted-col))
                                      :valign 'middle)
                                cmds)
                          (setq y (+ y row-h)))
                      (dolist (lv bids)
                        (let* ((n (plist-get lv :level))
                               (p (plist-get lv :price))
                               (v (or (plist-get lv :vol) 0))
                               (bw (max 2.0 (* bar-max (/ (float v) max-book-vol))))
                               (cy (+ y (* 0.5 row-h))))
                          (push (list :text :x pad-x :y cy :text (format "买%d" n)
                                      :size 9.5 :color muted-col :valign 'middle)
                                cmds)
                          (push (list :text :x px-x :y cy :text (egaf-market-ui--fmt-price p dec)
                                      :size 10.0 :font nfont :weight 'medium
                                      :color (funcall px-col p) :align 'right :valign 'middle)
                                cmds)
                          (push (list :rect :x (- bar-rx bw) :y (- cy 4.0) :w bw :h 8.0 :radius 1.5 :fill up-bar) cmds)
                          (push (list :text :x rx :y cy :text (format "%d" (round v))
                                      :size 9.5 :font nfont :color sec-col :align 'right :valign 'middle)
                                cmds)
                          (when (numberp p) (push (list y (+ y row-h) p 'short) hit-rows))
                          (setq y (+ y row-h)))))
                    (egaf-untracked (egaf-set-value hit-rows-ref (nreverse hit-rows)))
                    (nreverse cmds))))
               (egaf-vstack :flex 1.0 :height 'fill :overflow 'hidden
                 ticks-hdr-node
                 ticks-vec-node))
           ;; Standard Vertical Right Sidebar (`264dp'): Top Orderbook+2x4 | Bottom Scrollable Ticks
           (egaf-vstack :key 'f5-book-vbox :width 'fill :height 'fill :flex 1.0 :overflow 'hidden
             (egaf-vector
              :key 'f5-book-vec :id 'mkt-f5-orderbook-vec
              :width 'fill :height book-h :flex-shrink 0.0 :view-box 'pixel
              :cursor 'hand
              :tooltip "点击五档价位或现价一键带入模拟委托价"
              :on-click book-click-fn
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
                        (push (list :text :x pad-x :y (+ y 9.0)
                                    :text (cond (at-limit-up-p "涨停封板 · 五档卖盘已清空")
                                                ((and (null bids) (or f5-loading kl-loading)) "正在同步五档买卖盘口…")
                                                (t "暂无五档委卖盘口"))
                                    :size 10.3
                                    :weight (if at-limit-up-p 'medium 'normal)
                                    :color (cond (at-limit-up-p up-col)
                                                 ((and (null bids) (or f5-loading kl-loading)) acc-col)
                                                 (t muted-col))
                                    :valign 'middle)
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
                  (if (null bids)
                      (progn
                        (push (list :text :x pad-x :y (+ y 9.0)
                                    :text (cond (at-limit-dn-p "跌停封板 · 五档买盘已清空")
                                                ((and (null asks) (or f5-loading kl-loading)) "正在同步五档委买盘口…")
                                                (t "暂无五档委买盘口"))
                                    :size 10.3
                                    :weight (if at-limit-dn-p 'medium 'normal)
                                    :color (cond (at-limit-dn-p dn-col)
                                                 ((and (null asks) (or f5-loading kl-loading)) acc-col)
                                                 (t muted-col))
                                    :valign 'middle)
                              cmds)
                        (setq y (+ y 22.0)))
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
                        (setq y (+ y 19.0)))))
                  ;; 5. Divider 1 + 2x4 Microstructure (18dp inter-column gap -> crisp Gestalt separation!)
                  (setq y (+ y 5.0))
                  (push (list :line :x1 pad-x :y1 y :x2 rx :y2 y :stroke bd-sub :line-width 1.0) cmds)
                  (setq y (+ y 7.0))
                  (let* ((col-gap 18.0)
                         (col-w (* 0.5 (- inner-w col-gap)))
                         (x0r (+ pad-x col-w))
                         (x1 (+ x0r col-gap))
                         (latest-tk (car all-ticks))
                         (cur-lot (or (plist-get f5 :cur_lots) (plist-get latest-tk :vol)))
                         (cur-dir (plist-get latest-tk :dir))
                         (cur-lot-col (cond ((equal cur-dir "B") up-col)
                                            ((equal cur-dir "S") dn-col)
                                            (t txt-col)))
                         (minflow (plist-get f5 :main_inflow))
                         (minflow-col (if (numberp minflow)
                                          (egaf-market-ui--delta-color app st minflow)
                                        txt-col))
                         (hero-rows
                          (when sidebar-hero-p
                            `((("今开" ,(egaf-market-ui--fmt-price (plist-get q :open) dec)
                                ,(funcall px-col (plist-get q :open)))
                               ("昨收" ,(egaf-market-ui--fmt-price (plist-get q :prev_close) dec)
                                ,sec-col))
                              (("最高" ,(egaf-market-ui--fmt-price (plist-get q :high) dec)
                                ,up-col)
                               ("最低" ,(egaf-market-ui--fmt-price (plist-get q :low) dec)
                                ,dn-col))
                              (("总额" ,(egaf-market-ui--fmt-compact (plist-get q :amount))
                                ,txt-col)
                               ("换手" ,(if (plist-get f5 :turnover_pct)
                                            (format "%.2f%%" (plist-get f5 :turnover_pct))
                                          "—")
                                ,txt-col))
                              (("振幅" ,(if (plist-get f5 :amplitude_pct)
                                            (format "%.2f%%" (plist-get f5 :amplitude_pct))
                                          "—")
                                ,txt-col)
                               ("总值" ,(egaf-market-ui--fmt-compact (plist-get f5 :total_cap))
                                ,txt-col)))))
                         (rows
                          (append
                           hero-rows
                           `((("均价" ,(egaf-market-ui--fmt-price
                                        (or (plist-get f5 :avg_price) (plist-get q :avg_price)) dec)
                               ,txt-col)
                              ("量比" ,(if (plist-get f5 :vol_ratio)
                                           (format "%.2f" (plist-get f5 :vol_ratio))
                                         "—")
                               ,txt-col))
                             (("外盘" ,(egaf-market-ui--fmt-compact (plist-get f5 :outer_vol)) ,up-col)
                              ("内盘" ,(egaf-market-ui--fmt-compact (plist-get f5 :inner_vol)) ,dn-col))
                             (("现手" ,(if (and (numberp cur-lot) (> cur-lot 0))
                                           (if (>= cur-lot 100000)
                                               (egaf-market-ui--fmt-compact cur-lot)
                                             (format "%d" (round cur-lot)))
                                         "—")
                               ,cur-lot-col)
                              ("主力" ,(if (numberp minflow)
                                           (concat (if (> minflow 0) "+" "")
                                                   (egaf-market-ui--fmt-compact minflow))
                                         "—")
                               ,minflow-col))
                             (("涨停" ,(let ((lu (plist-get f5 :limit_up)))
                                        (if (and (numberp lu) (> lu 0.0))
                                            (egaf-market-ui--fmt-price lu dec)
                                          "—"))
                               ,up-col)
                              ("跌停" ,(let ((ld (plist-get f5 :limit_down)))
                                        (if (and (numberp ld) (> ld 0.0))
                                            (egaf-market-ui--fmt-price ld dec)
                                          "—"))
                               ,dn-col))))))
                    (dolist (pair rows)
                      (let ((l (car pair)) (r (cadr pair)) (cy (+ y 8.5)))
                        (push (list :text :x pad-x :y cy :text (nth 0 l) :size 10.0 :color muted-col :valign 'middle) cmds)
                        (push (list :text :x x0r :y cy :text (nth 1 l) :size 10.0 :font nfont :color (nth 2 l) :align 'right :valign 'middle) cmds)
                        (push (list :text :x x1 :y cy :text (nth 0 r) :size 10.0 :color muted-col :valign 'middle) cmds)
                        (push (list :text :x rx :y cy :text (nth 1 r) :size 10.0 :font nfont :color (nth 2 r) :align 'right :valign 'middle) cmds)
                        (setq y (+ y 18.0)))))
                  (egaf-untracked (egaf-set-value hit-rows-ref (nreverse hit-rows)))
                  (nreverse cmds))))
             ticks-hdr-node
             ticks-vec-node))))
      (t
       (let ((eff-pk-sub (cond ((eq sub 'flow) 'capital)
                               ((eq sub 'radar) 'shortterm)
                               (t (egaf-get app :pankou-sub 'mustread)))))
         (egaf-vstack :key (if in-bottom 'f5-bsub-wrap 'f5-sub-wrap)
                      :width 'fill :height 'fill :flex 1.0 :overflow 'hidden
           ;; Sticky 4-Module Switcher inside `盘口': 盘口必读 · 短线盯盘 · 主力资金 · 涨停雷达
           (egaf-grid :id 'mkt-pankou-subbar
                      :cols '((:fr 1) (:fr 1) (:fr 1) (:fr 1))
                      :gap 3.5 :width 'fill :padding '(5 6)
                      :bg (egaf-style-get st :bg)
                      :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
             (mapcar
              (lambda (it)
                (let* ((pk (car it))
                       (plbl (cdr it))
                       (act (eq eff-pk-sub pk)))
                  (egaf-box :key (format "pk-%s" pk)
                            :id (intern (format "mkt-pankou-%s" pk))
                            :width 'fill :height 21.0 :radius 3.5
                            :align 'center :justify 'center :cursor 'hand
                            :bg (if act
                                    (egaf-style-get st :accent-soft)
                                  (egaf-style-get st :bg-subtle))
                            :border (list 1.0 (if act
                                                  (egaf-style-get st :accent-border)
                                                (egaf-style-get st :border-subtle)))
                            :hover (unless act (list :bg (egaf-style-get st :surface-hover)))
                            :on-click
                            (lambda (_e)
                              (egaf-batch
                                (egaf-set app :f5-sub 'brief)
                                (egaf-set app :pankou-sub pk))
                              (egaf-market-api-load-stock-brief app sym)
                              (when (and (eq pk 'shortterm)
                                         (null (egaf-untracked (egaf-get app :radar-items))))
                                (egaf-market-api-load-radar app)))
                    (egaf-text plbl :size 9.4 :weight (if act 'bold 'medium)
                               :color (if act
                                          (egaf-style-get st :accent)
                                        (egaf-style-get st :text-secondary))
                               :ellipsis nil))))
              '((mustread   . "盘口必读")
                (shortterm  . "短线盯盘")
                (capital    . "主力资金")
                (limitradar . "涨停雷达"))))
           (egaf-scroll
            :key (if in-bottom 'f5-bscroll 'f5-scroll)
            :scroll-id 'mkt-f5-scroll
            :width 'fill :flex 1.0
            (pcase eff-pk-sub
              ('shortterm  (egaf-market-ui--render-f5-shortterm-sub app st sym q f5))
              ('capital    (egaf-market-ui--render-f5-flow-sub app st sym q f5))
              ('limitradar (egaf-market-ui--render-f5-limitradar-sub app st sym q f5))
              (_           (egaf-market-ui--render-f5-brief-sub app st sym q f5)))))))))))

(defun egaf-market-ui--sec-hdr (title st &optional right-text syncing-p)
  "Render calm, non-button section header for right-dock `盘口' cards."
  (egaf-hstack :width 'fill :justify 'between :align 'center
    (egaf-text title :size 10.5 :weight 'bold :color (egaf-style-get st :text))
    (when (and (stringp right-text) (not (string-empty-p right-text)))
      (egaf-text right-text :size 9.5
                 :color (egaf-style-get st (if syncing-p :accent :text-muted))))))

(defun egaf-market-ui--two-col-kv-grid (pairs st nfont)
  "Render compact 2-column `(LABEL VALUE COLOR)' matrix with Gestalt separation."
  (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 18.0 :row-gap 5.0 :width 'fill
    (mapcar
     (lambda (cell)
       (let ((lbl (nth 0 cell))
             (val (or (nth 1 cell) "—"))
             (col (or (nth 2 cell) (egaf-style-get st :text))))
         (egaf-hstack :width 'fill :max-width 138.0 :justify 'between :align 'center :gap 6.0
           (egaf-text lbl :size 9.6 :color (egaf-style-get st :text-muted)
                      :flex-shrink 0.0 :ellipsis nil)
           (egaf-text val :size 10.0 :font nfont :weight 'medium :color col
                      :align 'right :ellipsis t))))
     pairs)))

(defun egaf-market-ui--board-grid-card (app st nfont bd &optional show-sub card-id)
  "Render one flush-aligned equal-width clickable board card for BD."
  (let* ((bcode (or (plist-get bd :code) ""))
         (bnm (replace-regexp-in-string "_+\\'" "" (or (plist-get bd :name) "")))
         (bpct (plist-get bd :change_pct))
         (sub-lbl (and show-sub
                       (let ((lv (or (plist-get bd :level_label) "")))
                         (if (not (string-empty-p lv))
                             lv
                           (or (plist-get bd :tag) "")))))
         (has-sub (and (stringp sub-lbl) (not (string-empty-p sub-lbl))))
         (txt-col (egaf-style-get st :text))
         (muted-col (egaf-style-get st :text-muted))
         (bcol (if (numberp bpct)
                   (egaf-market-ui--delta-color app st bpct)
                 (egaf-style-get st :text-secondary))))
    (egaf-hstack
     :key (format "bd-card-%s-%s" bcode bnm)
     :id card-id
     :width 'fill :height (if has-sub 36.0 27.0) :padding '(0 8) :gap 6.0 :radius 4.0
     :justify 'between :align 'center :cursor 'hand :overflow 'hidden
     :bg (egaf-style-get st :bg-subtle)
     :border (list 1.0 (egaf-style-get st :border-subtle))
     :hover (list :bg (egaf-style-get st :surface-hover))
     :tooltip (format "%s%s%s · 点击穿透查看板块成分股"
                      bnm
                      (if has-sub (concat " (" sub-lbl ")") "")
                      (if (and (stringp (plist-get bd :leader))
                               (not (string-empty-p (plist-get bd :leader))))
                          (concat " · 领涨: " (plist-get bd :leader))
                        ""))
     :on-click
     (lambda (_e)
       (egaf-set app :tab 'screener)
       (egaf-market-api-load-screener
        app (list :board_code (and (not (equal bcode bnm)) bcode)
                  :board_name bnm)))
     (if has-sub
         (egaf-vstack :flex 1.0 :gap 1.0 :justify 'center :overflow 'hidden
           (egaf-text bnm :size 10.2 :weight 'medium :color txt-col :ellipsis t)
           (egaf-text sub-lbl :size 8.8 :color muted-col :ellipsis t))
       (egaf-text bnm :size 10.0 :weight 'medium :color txt-col :flex 1.0 :ellipsis t))
     (egaf-text (if (numberp bpct) (egaf-market-ui--fmt-pct bpct) "—")
                :size 10.0 :font nfont :weight 'bold :color bcol
                :flex-shrink 0.0 :align 'right :ellipsis nil))))

(defun egaf-market-ui-render-board-hierarchy (app st br f5 &optional cols)
  "Render zero-notch flush `所属板块' (`行业 / 地域 / 概念') + `所属指数'."
  (let* ((nfont (egaf-market-ui--num-font st))
         (muted-col (egaf-style-get st :text-muted))
         (ncols (max 2 (or cols 2)))
         (all-bds (plist-get br :boards))
         (ind-bds (or (plist-get br :industry_boards)
                      (cl-remove-if-not (lambda (b) (equal (plist-get b :kind) "industry")) all-bds)
                      (when (and (stringp (plist-get f5 :industry))
                                 (not (string-empty-p (plist-get f5 :industry))))
                        (list (list :code (or (plist-get f5 :industry_code) "")
                                    :name (plist-get f5 :industry)
                                    :kind "industry"
                                    :level_label "一级行业")))))
         (reg-bds (or (plist-get br :region_boards)
                      (cl-remove-if-not (lambda (b) (equal (plist-get b :kind) "region")) all-bds)
                      (when (and (stringp (plist-get f5 :region))
                                 (not (string-empty-p (plist-get f5 :region))))
                        (let ((rg (plist-get f5 :region)))
                          (list (list :code ""
                                      :name (if (string-suffix-p "板块" rg) rg (concat rg "板块"))
                                      :kind "region"))))))
         (idx-bds (or (plist-get br :index_boards)
                      (cl-remove-if-not (lambda (b) (equal (plist-get b :kind) "index")) all-bds)))
         (con-bds (or (plist-get br :concept_boards)
                      (cl-remove-if-not (lambda (b) (equal (plist-get b :kind) "concept")) all-bds)
                      (mapcar (lambda (c) (list :code "" :name c :kind "concept"))
                              (plist-get f5 :concepts))))
         (con-exp (egaf-get app :concepts-expanded nil))
         (con-cap (* ncols 3))
         (vis-cons (if con-exp con-bds (seq-take con-bds con-cap)))
         (has-more-cons (> (length con-bds) con-cap))
         (render-flush-rows
          (lambda (items show-sub id-prefix &optional row-cols)
            (let* ((ecols (max 1 (or row-cols ncols)))
                   (rest items)
                   (idx 0)
                   (rows-acc nil))
              (while rest
                (let* ((chunk (seq-take rest ecols))
                       (cn (length chunk)))
                  (setq rest (nthcdr ecols rest))
                  (push
                   (egaf-grid :cols (make-list cn '(:fr 1)) :gap 6.0 :width 'fill
                     (mapcar (lambda (bd)
                               (prog1
                                   (egaf-market-ui--board-grid-card
                                    app st nfont bd show-sub
                                    (when id-prefix
                                      (intern (format "%s-%d" id-prefix idx))))
                                 (setq idx (1+ idx))))
                             chunk))
                   rows-acc)))
              (egaf-vstack :width 'fill :gap 5.0 (nreverse rows-acc)))))
         (inline-ind-reg-p
          (and (>= ncols 3)
               (consp ind-bds)
               (consp reg-bds)
               (<= (+ (length ind-bds) (length reg-bds)) ncols))))
    (egaf-vstack :width 'fill :gap 10.0
      ;; Block A: `所属板块` (`行业` + `地域` + `概念` with 0 orphan half-row notches!)
      (when (or (consp ind-bds) (consp reg-bds) (consp con-bds))
        (egaf-vstack :width 'fill :gap 7.0 :padding '(0 0 8 0)
                     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
          (egaf-market-ui--sec-hdr "所属板块" st "点击卡片穿透成分股")
          (if inline-ind-reg-p
              (egaf-grid :cols (list (list :fr (float (length ind-bds)))
                                     (list :fr (float (length reg-bds))))
                         :gap 6.0 :width 'fill
                (egaf-vstack :width 'fill :gap 4.0
                  (egaf-text "行业" :size 9.5 :color muted-col)
                  (funcall render-flush-rows ind-bds t "mkt-f9-board" (length ind-bds)))
                (egaf-vstack :width 'fill :gap 4.0
                  (egaf-text "地域" :size 9.5 :color muted-col)
                  (funcall render-flush-rows reg-bds t nil (length reg-bds))))
            (egaf-vstack :width 'fill :gap 7.0
              (when (consp ind-bds)
                (egaf-vstack :width 'fill :gap 4.0
                  (egaf-text "行业" :size 9.5 :color muted-col)
                  (funcall render-flush-rows ind-bds t "mkt-f9-board")))
              (when (consp reg-bds)
                (egaf-vstack :width 'fill :gap 4.0
                  (egaf-text "地域" :size 9.5 :color muted-col)
                  (funcall render-flush-rows reg-bds nil nil)))))
          (when (consp vis-cons)
            (egaf-vstack :width 'fill :gap 4.0
              (egaf-hstack :width 'fill :justify 'between :align 'center
                (egaf-text "概念" :size 9.5 :color muted-col)
                (egaf-text (format "共 %d 项" (length con-bds)) :size 9.0 :color muted-col))
              (funcall render-flush-rows vis-cons nil nil)
              (when has-more-cons
                (egaf-box :id 'mkt-concepts-toggle
                          :width 'fill :height 22.0 :radius 3.5 :cursor 'hand
                          :align 'center :justify 'center
                          :hover (list :bg (egaf-style-get st :surface-hover))
                          :on-click (lambda (_e) (egaf-update app :concepts-expanded #'not))
                  (egaf-text (if con-exp
                                 "收起更多概念 ▴"
                               (format "展开全部 %d 个概念 ▾" (length con-bds)))
                             :size 9.5 :color (egaf-style-get st :accent))))))))
      ;; Block B: `所属指数` (Flush equal-width rows with zero empty notches!)
      (when (consp idx-bds)
        (egaf-vstack :width 'fill :gap 5.0
          (egaf-market-ui--sec-hdr "所属指数" st (format "%d 个核心指数成分" (length idx-bds)))
          (funcall render-flush-rows (seq-take idx-bds (* ncols 4)) nil nil))))))

(defun egaf-market-ui--render-f5-brief-sub (app st sym q f5)
  "Render real-time `盘口必读' (0 duplication with Quote Hero or F9)."
  (let* ((nfont (egaf-market-ui--num-font st))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (txt-col (egaf-style-get st :text))
         (sec-col (egaf-style-get st :text-secondary))
         (muted-col (egaf-style-get st :text-muted))
         (f5-loading (egaf-get app :f5-loading nil))
         (kl-loading (egaf-get app :loading nil))
         (brief-loading (egaf-get app :brief-loading nil))
         (pending-str (if (or f5-loading kl-loading) "同步中" "—"))
         (raw-br (egaf-get app :stock-brief))
         (br (and (consp raw-br) (equal (plist-get raw-br :symbol) sym) raw-br))
         (last-px (plist-get q :last))
         (dec (egaf-market-ui--price-decimals last-px (plist-get q :decimals)))
         (has-stage (or (numberp (plist-get f5 :chg_3d))
                        (numberp (plist-get f5 :chg_5d))
                        (numberp (plist-get f5 :high_52w))
                        (numberp (plist-get f5 :hist_high))))
         (pct-cell
          (lambda (lbl val)
            (list lbl
                  (if (numberp val) (egaf-market-ui--fmt-pct val) pending-str)
                  (if (numberp val)
                      (egaf-market-ui--delta-color app st val)
                    muted-col))))
         (px-cell
          (lambda (lbl val col)
            (list lbl
                  (if (and (numberp val) (> val 0))
                      (egaf-market-ui--fmt-price val dec)
                    pending-str)
                  (if (and (numberp val) (> val 0)) col muted-col))))
         (peers (plist-get br :live_peers))
         (top-bds (let* ((inds (plist-get br :industry_boards))
                         (cons (plist-get br :concept_boards))
                         (pick-live (lambda (lst n)
                                      (let ((with-pct (cl-remove-if-not
                                                       (lambda (b) (numberp (plist-get b :change_pct)))
                                                       lst))
                                            (no-pct (cl-remove-if
                                                     (lambda (b) (numberp (plist-get b :change_pct)))
                                                     lst)))
                                        (seq-take (append with-pct no-pct) n)))))
                    (seq-take
                     (or (append (funcall pick-live (reverse inds) 2)
                                 (funcall pick-live cons 2))
                         (funcall pick-live (plist-get br :boards) 4)
                         (append
                          (when (and (stringp (plist-get f5 :industry))
                                     (not (string-empty-p (plist-get f5 :industry))))
                            (list (list :code (or (plist-get f5 :industry_code) "")
                                        :name (plist-get f5 :industry)
                                        :kind "industry")))
                          (mapcar (lambda (c) (list :code "" :name c :kind "concept"))
                                  (seq-take (plist-get f5 :concepts) 3))))
                     4)))
         (float-sh (plist-get f5 :float_shares))
         (tot-sh (plist-get f5 :total_shares))
         (has-cap-val (or (and (numberp float-sh) (> float-sh 0))
                          (and (numberp tot-sh) (> tot-sh 0))
                          (numberp (plist-get f5 :pe_dyn))
                          (numberp (plist-get f5 :pe_static))))
         (strat-sh (plist-get br :strategic_shares))
         (free-sh (and (numberp float-sh) (> float-sh 0)
                       (max (* 0.15 float-sh)
                            (- float-sh (or (and (numberp strat-sh) strat-sh) 0.0)))))
         (turn-pct (plist-get f5 :turnover_pct))
         (vol-raw (plist-get q :volume))
         (lot-mult (if (and (stringp sym)
                            (string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" sym))
                       (float (or (plist-get f5 :lot_size) 100))
                     1.0))
         (real-turn (cond
                     ((and (numberp turn-pct) (> turn-pct 0)
                           free-sh (> free-sh 0) (numberp float-sh) (> float-sh 0))
                      (* (float turn-pct) (/ (float float-sh) (float free-sh))))
                     ((and free-sh (> free-sh 0) (numberp vol-raw) (> vol-raw 0))
                      (* 100.0 (/ (* (float vol-raw) lot-mult) (float free-sh))))
                     (t nil)))
         (eq-like-p (and (stringp sym)
                         (not (string-match-p "\\`\\(sh000\\|sz399\\|bj899\\|fx_\\|nf_\\)" (downcase sym)))))
         (hk-peer (plist-get f5 :hk_peer_code)))
    (egaf-vstack :id 'mkt-f5-brief-root :width 'fill :padding '(8 10) :gap 10.0
      ;; 1. Multi-Horizon Stage Returns & 52-Week / All-Time Extremes (`阶段表现与历史极值')
      (egaf-vstack :width 'fill :gap 6.0 :padding '(0 0 8 0)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (egaf-market-ui--sec-hdr
         "阶段表现与历史极值" st
         (if (or f5-loading kl-loading) "正在同步最新…" "前复权")
         (or f5-loading kl-loading))
        (if (and (not has-stage) (or f5-loading kl-loading))
            (egaf-text "正在同步阶段涨幅与历史极值…" :size 10.0 :color muted-col)
          (egaf-market-ui--two-col-kv-grid
           (list (funcall pct-cell "3日涨幅"  (plist-get f5 :chg_3d))
                 (funcall pct-cell "5日涨幅"  (plist-get f5 :chg_5d))
                 (funcall pct-cell "10日涨幅" (plist-get f5 :chg_10d))
                 (funcall pct-cell "20日涨幅" (plist-get f5 :chg_20d))
                 (funcall pct-cell "60日涨幅" (plist-get f5 :chg_60d))
                 (funcall pct-cell "近半年"   (plist-get f5 :chg_120d))
                 (funcall pct-cell "近1年"    (plist-get f5 :chg_1y))
                 (funcall pct-cell "今年以来" (plist-get f5 :chg_ytd))
                 (funcall px-cell "52周最高" (plist-get f5 :high_52w) up-col)
                 (funcall px-cell "52周最低" (plist-get f5 :low_52w) dn-col)
                 (funcall px-cell "历史最高" (plist-get f5 :hist_high) txt-col)
                 (funcall px-cell "历史最低" (plist-get f5 :hist_low) sec-col))
           st nfont)))

      ;; 2. Float Liquidity, Real Free-Float Turnover & Trading Regime (`盘口换手与交易制度')
      (egaf-vstack :width 'fill :gap 6.0 :padding '(0 0 8 0)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (egaf-market-ui--sec-hdr
         "流通盘口与交易属性" st
         (when (or f5-loading kl-loading)
           (if has-cap-val "正在同步最新…" "正在同步股本与估值…"))
         (or f5-loading kl-loading))
        (egaf-market-ui--two-col-kv-grid
         (delq nil
               (list (list "自由流通" (if free-sh (egaf-market-ui--fmt-compact free-sh) pending-str)
                           (if free-sh txt-col muted-col))
                     (list "换手(实)" (if real-turn (format "%.2f%%" real-turn) pending-str)
                           (if real-turn txt-col muted-col))
                     (list "总股本"   (if (and (numberp tot-sh) (> tot-sh 0))
                                          (egaf-market-ui--fmt-compact tot-sh)
                                        pending-str)
                           (if (and (numberp tot-sh) (> tot-sh 0)) txt-col muted-col))
                     (list "流通股"   (if (and (numberp float-sh) (> float-sh 0))
                                          (egaf-market-ui--fmt-compact float-sh)
                                        pending-str)
                           (if (and (numberp float-sh) (> float-sh 0)) txt-col muted-col))
                     (funcall pct-cell "实体涨幅" (plist-get f5 :entity_pct))
                     (list "涨跌限制" (if (and (stringp (plist-get f5 :limit_rule))
                                               (not (string-empty-p (plist-get f5 :limit_rule))))
                                          (plist-get f5 :limit_rule)
                                        pending-str)
                           sec-col)
                     (list "市盈(动)" (if (plist-get f5 :pe_dyn) (format "%.2f" (plist-get f5 :pe_dyn)) pending-str)
                           (if (plist-get f5 :pe_dyn) txt-col muted-col))
                     (list "市盈(静)" (if (plist-get f5 :pe_static) (format "%.2f" (plist-get f5 :pe_static)) pending-str)
                           (if (plist-get f5 :pe_static) txt-col muted-col))
                     (when (plist-get f5 :after_vol)
                       (list "盘后成交" (format "%s手" (egaf-market-ui--fmt-compact (plist-get f5 :after_vol))) sec-col))
                     (when (plist-get f5 :after_amt)
                       (list "盘后金额" (egaf-market-ui--fmt-compact (plist-get f5 :after_amt)) sec-col))))
         st nfont)
        (when (and (stringp hk-peer) (not (string-empty-p hk-peer)))
          (egaf-hstack :width 'fill :height 22.0 :padding '(0 6) :radius 3.5
                       :justify 'between :align 'center :cursor 'hand
                       :bg (egaf-style-get st :bg-subtle)
                       :hover (list :bg (egaf-style-get st :surface-hover))
                       :on-click (lambda (_e) (egaf-market-api-select-symbol app hk-peer))
            (egaf-text "关联 H 股同时上市标的" :size 9.8 :color muted-col)
            (egaf-text (format "%s ›" (egaf-market-ui--short-code hk-peer))
                       :size 10.0 :font nfont :weight 'bold
                       :color (egaf-style-get st :accent)))))

      ;; 3. Compact 4-Chip Active Theme Quick Drill (Full Hierarchy Lives Exclusively in `F9 资料')
      (when (or (consp top-bds) (and eq-like-p brief-loading))
        (egaf-vstack :width 'fill :gap 5.0 :padding '(0 0 8 0)
                     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
          (egaf-hstack :width 'fill :justify 'between :align 'center
            (egaf-text "主线板块快切" :size 10.5 :weight 'bold :color txt-col)
            (egaf-box :height 18.0 :padding '(0 4) :radius 3.0 :cursor 'hand
                      :align 'center :justify 'center
                      :hover (list :bg (egaf-style-get st :surface-hover))
                      :on-click (lambda (_e) (egaf-market-ui-expand-to-f9 app 'profile))
              (egaf-text "完整板块与指数 ›" :size 9.2 :color (egaf-style-get st :accent))))
          (if (consp top-bds)
              (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 6.0 :row-gap 5.0 :width 'fill
                (cl-loop for bd in top-bds for i from 0
                         collect (egaf-market-ui--board-grid-card
                                  app st nfont bd nil
                                  (intern (format "mkt-pk-board-%d" i)))))
            (egaf-text "正在同步所属行业与概念板块…" :size 9.8 :color muted-col))))

      ;; 4. Live Comparable Industry Peers (`同业可比', clickable 2-column aligned grid!)
      (when (or (consp peers) (and eq-like-p brief-loading))
        (egaf-vstack :width 'fill :gap 5.0
          (egaf-market-ui--sec-hdr "同业可比实时盘面" st
                                   (if (and (null peers) brief-loading) "正在同步…" "点击快切")
                                   (and (null peers) brief-loading))
          (if (consp peers)
              (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 6.0 :row-gap 5.0 :width 'fill
                (mapcar
                 (lambda (pr)
                   (let* ((psym (plist-get pr :symbol))
                          (pnm (or (plist-get pr :name) psym))
                          (ppct (plist-get pr :change_pct))
                          (pcol (if (numberp ppct) (egaf-market-ui--delta-color app st ppct) sec-col)))
                     (egaf-hstack :key (format "br-pr-%s" psym)
                                  :width 'fill :height 26.0 :padding '(0 8) :gap 4.0 :radius 3.5
                                  :justify 'between :align 'center :cursor 'hand
                                  :bg (egaf-style-get st :bg-subtle)
                                  :border (list 1.0 (egaf-style-get st :border-subtle))
                                  :hover (list :bg (egaf-style-get st :surface-hover))
                                  :on-click (lambda (_e) (egaf-market-api-select-symbol app psym))
                       (egaf-text pnm :size 10.0 :color txt-col :flex 1.0 :ellipsis t)
                       (egaf-text (if (numberp ppct) (egaf-market-ui--fmt-pct ppct) "—")
                                  :size 9.8 :font nfont :weight 'bold :color pcol
                                  :flex-shrink 0.0 :ellipsis nil))))
                 (seq-take peers 6)))
            (egaf-text "正在同步同业可比标的实时涨跌…" :size 9.8 :color muted-col))))

      (egaf-ui-button "打开 F9 基本面：资料 · 财务 · 资讯 · 公告 · 研报 ›"
                   :id 'mkt-f5-goto-f9 :variant 'secondary :size 'xs :width 'fill
                   :on-click (lambda (_e) (egaf-market-ui-expand-to-f9 app 'profile))))))

(defun egaf-market-ui--render-f5-shortterm-sub (app st sym q f5)
  "Render Eastmoney `短线盯盘': buy/sell balance, key levels & big prints."
  (let* ((nfont (egaf-market-ui--num-font st))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (txt-col (egaf-style-get st :text))
         (sec-col (egaf-style-get st :text-secondary))
         (muted-col (egaf-style-get st :text-muted))
         (raw-br (egaf-get app :stock-brief))
         (br (and (consp raw-br) (equal (plist-get raw-br :symbol) sym) raw-br))
         (f5-loading (egaf-get app :f5-loading nil))
         (brief-loading (egaf-get app :brief-loading nil))
         (st-pl (plist-get br :short_term))
         (has-oi (or (numberp (plist-get f5 :outer_vol))
                     (numberp (plist-get f5 :inner_vol))))
         (outer-v (float (or (plist-get f5 :outer_vol) 0.0)))
         (inner-v (float (or (plist-get f5 :inner_vol) 0.0)))
         (tot-oi (max 1.0 (+ outer-v inner-v)))
         (outer-pct (* 100.0 (/ outer-v tot-oi)))
         (bb-cnt (or (plist-get st-pl :big_buy_count) 0))
         (bs-cnt (or (plist-get st-pl :big_sell_count) 0))
         (bb-wan (or (plist-get st-pl :big_buy_wan) 0))
         (bs-wan (or (plist-get st-pl :big_sell_wan) 0))
         (bnet-wan (or (plist-get st-pl :big_net_wan) 0))
         (th-wan (or (plist-get st-pl :threshold_wan) 25))
         (klevels (plist-get st-pl :key_levels))
         (evs (plist-get st-pl :events))
         (ritems (egaf-get app :radar-items))
         (dec (egaf-market-ui--price-decimals (plist-get q :last) (plist-get q :decimals))))
    (egaf-vstack :id 'mkt-f5-radar-scroll :width 'fill :padding '(8 10) :gap 10.0
      ;; 1. Active Outer/Inner Tug-of-War & Big-Order Buy/Sell Summary
      (egaf-vstack :width 'fill :gap 6.0 :padding '(0 0 8 0)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (egaf-market-ui--sec-hdr
         "盘口主动买卖与大单博弈" st
         (if (and (null st-pl) brief-loading)
             "正在同步…"
           (format "单笔≥%d万" th-wan))
         (and (null st-pl) brief-loading))
        (if (and (not has-oi) f5-loading)
            (egaf-text "正在同步主动外盘与内盘成交占比…" :size 9.8 :color muted-col)
          (list
           (egaf-hstack :width 'fill :justify 'between :align 'center
             (egaf-text (format "主动外盘 %.1f%% (%s)" outer-pct
                                (egaf-market-ui--fmt-compact (plist-get f5 :outer_vol)))
                        :size 9.8 :font nfont :weight 'medium :color up-col)
             (egaf-text (format "主动内盘 %.1f%% (%s)" (- 100.0 outer-pct)
                                (egaf-market-ui--fmt-compact (plist-get f5 :inner_vol)))
                        :size 9.8 :font nfont :weight 'medium :color dn-col))
           (egaf-hstack :width 'fill :height 5.0 :radius 2.5 :overflow 'hidden
                        :bg (egaf-style-get st :track)
             (egaf-box :flex (max 0.05 (/ outer-v tot-oi)) :height 'fill :bg up-col)
             (egaf-box :flex (max 0.05 (/ inner-v tot-oi)) :height 'fill :bg dn-col))))
        (if (and (null st-pl) (or brief-loading f5-loading))
            (egaf-text "正在同步盘中大单主买主卖与分价筹码…" :size 9.8 :color muted-col)
          (list
           (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 6.0 :width 'fill
             (egaf-vstack :padding '(6 8) :gap 2.0 :radius 4.0 :bg (egaf-style-get st :bg-subtle)
               (egaf-text (format "大单主买 (%d笔)" bb-cnt) :size 9.5 :color muted-col)
               (egaf-text (format "%s万" (round bb-wan)) :size 11.5 :font nfont :weight 'bold :color up-col))
             (egaf-vstack :padding '(6 8) :gap 2.0 :radius 4.0 :bg (egaf-style-get st :bg-subtle)
               (egaf-text (format "大单主卖 (%d笔)" bs-cnt) :size 9.5 :color muted-col)
               (egaf-text (format "%s万" (round bs-wan)) :size 11.5 :font nfont :weight 'bold :color dn-col)))
           (egaf-hstack :width 'fill :justify 'between :align 'center :padding '(3 6)
                        :radius 3.5 :bg (egaf-style-get st :bg-subtle)
             (egaf-text "当日大单主动净差额" :size 9.8 :color muted-col)
             (egaf-text (format "%+d万" (round bnet-wan))
                        :size 10.5 :font nfont :weight 'bold
                        :color (egaf-market-ui--delta-color app st bnet-wan))))))

      ;; 2. Key Intraday Volume-at-Price Support / Resistance Clusters (`分价筹码密集位')
      (when (consp klevels)
        (egaf-vstack :width 'fill :gap 5.0 :padding '(0 0 8 0)
                     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
          (egaf-market-ui--sec-hdr "日内分价筹码关键支撑与压力" st "点击带入委托价")
          (mapcar
           (lambda (lv)
             (let* ((lpx (plist-get lv :price))
                    (role (or (plist-get lv :role) "密集"))
                    (sup-p (equal role "支撑"))
                    (rcol (if sup-p up-col dn-col))
                    (bvol (float (or (plist-get lv :buy_vol) 0.0)))
                    (svol (float (or (plist-get lv :sell_vol) 0.0)))
                    (tvol (max 1.0 (+ bvol svol)))
                    (rpct (or (plist-get lv :ratio_pct) 0.0)))
               (egaf-hstack :width 'fill :height 23.0 :padding '(0 6) :gap 6.0 :radius 3.5
                            :align 'center :cursor 'hand
                            :bg (egaf-style-get st :bg-subtle)
                            :hover (list :bg (egaf-style-get st :surface-hover))
                            :on-click (lambda (_e)
                                        (when (numberp lpx)
                                          (egaf-market-ui-open-ticket
                                           app :symbol sym :side (if sup-p 'long 'short) :price lpx)))
                 (egaf-text role :width 28.0 :size 9.5 :weight 'bold :color rcol :flex-shrink 0.0)
                 (egaf-text (egaf-market-ui--fmt-price lpx dec)
                            :width 52.0 :size 10.2 :font nfont :weight 'bold :color txt-col :flex-shrink 0.0)
                 (egaf-hstack :flex 1.0 :height 5.0 :radius 2.0 :overflow 'hidden
                              :bg (egaf-style-get st :track)
                   (egaf-box :flex (max 0.04 (/ bvol tvol)) :height 'fill :bg up-col)
                   (egaf-box :flex (max 0.04 (/ svol tvol)) :height 'fill :bg dn-col))
                 (egaf-text (format "%.1f%%" rpct)
                            :width 38.0 :align 'right :size 9.5 :font nfont :color sec-col :flex-shrink 0.0))))
           klevels)))

      ;; 3. Live `主力监控精灵' (Single-Stock / Watchlist / Full-Market + Category Filter)
      (let* ((rscope (egaf-get app :radar-scope "all"))
             (rcat (egaf-get app :radar-category "all"))
             (match-cat-p
              (lambda (tag cat-field)
                (cond
                 ((equal rcat "all") t)
                 ((and (stringp cat-field) (not (string-empty-p cat-field)))
                  (equal cat-field rcat))
                 ((equal rcat "big_order")
                  (string-match-p "大笔\\|大买\\|大卖\\|主买\\|主卖\\|主力" (or tag "")))
                 ((equal rcat "limit")
                  (string-match-p "涨停\\|跌停" (or tag "")))
                 (t
                  (not (string-match-p "大笔\\|大买\\|大卖\\|涨停\\|跌停" (or tag "")))))))
             (sym-evs
              (cl-remove-if-not
               (lambda (ev)
                 (funcall match-cat-p (plist-get ev :tag) (plist-get ev :category)))
               evs))
             (vis-ritems
              (cl-remove-if-not
               (lambda (ri)
                 (and (funcall match-cat-p (plist-get ri :tag) (plist-get ri :category))
                      (cond
                       ((equal rscope "symbol")
                        (equal (downcase (or (plist-get ri :symbol) "")) (downcase (or sym ""))))
                       ((equal rscope "watchlist")
                        (or (plist-get ri :in_watchlist)
                            (egaf-market-ui--in-watchlist-p app (plist-get ri :symbol))))
                       (t t))))
               ritems)))
        (egaf-vstack :width 'fill :gap 6.0
          (egaf-hstack :width 'fill :justify 'between :align 'center
            (egaf-text "主力监控精灵" :size 10.5 :weight 'bold :color txt-col)
            (egaf-market-ui--chip
             "刷新" :id 'mkt-f5-radar-refresh :st st :filled-idle t
             :height 19.0 :pad-x 6.5 :font-size 9.5
             :on-click (lambda (_e)
                         (egaf-market-api-load-stock-brief app sym)
                         (egaf-market-api-load-radar app rscope rcat))))
          (egaf-hstack :width 'fill :gap 4.0 :wrap t :align 'center
            (let* ((wgrps (egaf-get app :watchlist-groups))
                   (inline-grps (seq-take wgrps 2))
                   (more-grps (nthcdr 2 wgrps)))
              (append
               (cl-loop
                for pair in '(("symbol"    . "个股")
                              ("watchlist" . "自选")
                              ("holdings"  . "持仓"))
                collect
                (let ((sk (car pair))
                      (slbl (cdr pair)))
                  (egaf-market-ui--chip
                   slbl :id (intern (format "mkt-f5-rscope-%s" sk))
                   :st st :active (equal rscope sk)
                   :height 19.0 :pad-x 6.0 :radius 3.5 :font-size 9.4
                   :on-click (lambda (_e)
                               (egaf-market-api-load-radar app sk rcat)))))
               (mapcar
                (lambda (g)
                  (let* ((gid (plist-get g :id))
                         (gnm (or (plist-get g :name) "分组"))
                         (gsk (format "group:%s" gid)))
                    (egaf-market-ui--chip
                     gnm :id (intern (format "mkt-f5-rscope-g-%s" gid))
                     :st st :active (equal rscope gsk)
                     :height 19.0 :pad-x 6.0 :radius 3.5 :font-size 9.4
                     :on-click (lambda (_e)
                                 (egaf-market-api-load-radar app gsk rcat)))))
                inline-grps)
               (when more-grps
                 (let* ((act-mg (cl-find-if
                                 (lambda (g)
                                   (equal rscope (format "group:%s" (plist-get g :id))))
                                 more-grps))
                        (mlbl (if act-mg
                                  (format "%s ▾" (plist-get act-mg :name))
                                "分组 ▾")))
                   (list
                    (egaf-market-ui--chip
                     mlbl :id 'mkt-f5-rscope-more
                     :st st :active (not (null act-mg))
                     :height 19.0 :pad-x 6.0 :radius 3.5 :font-size 9.4
                     :on-click
                     (lambda (ev)
                       (egaf-ui-popup-menu
                        app ev
                        (mapcar
                         (lambda (g)
                           (let* ((gid (plist-get g :id))
                                  (gnm (or (plist-get g :name) "分组"))
                                  (gsk (format "group:%s" gid)))
                             (list (if (equal rscope gsk) (format "✓ %s" gnm) gnm)
                                   (lambda (_e)
                                     (egaf-market-api-load-radar app gsk rcat)))))
                         more-grps)))))))
               (list
                (egaf-market-ui--chip
                 "全市场" :id 'mkt-f5-rscope-all
                 :st st :active (equal rscope "all")
                 :height 19.0 :pad-x 6.0 :radius 3.5 :font-size 9.4
                 :on-click (lambda (_e)
                             (egaf-market-api-load-radar app "all" rcat))))))
            (egaf-market-ui--meta-sep st 9.5)
            (cl-loop
             for pair in '(("all"       . "全部")
                           ("big_order" . "大单")
                           ("surge"     . "拉升")
                           ("limit"     . "涨跌停"))
             collect
             (let ((ck (car pair))
                   (clbl (cdr pair)))
               (egaf-market-ui--chip
                clbl :id (intern (format "mkt-f5-rcat-%s" ck))
                :st st :active (equal rcat ck)
                :height 19.0 :pad-x 6.0 :radius 3.5 :font-size 9.3
                :on-click (lambda (_e)
                            (egaf-market-api-load-radar app rscope ck))))))
          (if (and (equal rscope "symbol") (consp sym-evs))
              (mapcar
               (lambda (ev)
                 (let* ((bull (plist-get ev :bull))
                        (ecol (if bull up-col dn-col))
                        (epx (plist-get ev :price)))
                   (egaf-hstack :width 'fill :height 23.0 :padding '(0 6) :gap 6.0 :radius 3.5
                                :align 'center :cursor 'hand
                                :bg (egaf-style-get st :bg-subtle)
                                :hover (list :bg (egaf-style-get st :surface-hover))
                                :on-click (lambda (_e)
                                            (when (numberp epx)
                                              (egaf-market-ui-open-ticket
                                               app :symbol sym :side (if bull 'long 'short) :price epx)))
                     (egaf-text (or (plist-get ev :time) "") :width 50.0 :size 9.5 :font nfont
                                :color muted-col :flex-shrink 0.0)
                     (egaf-text (or (plist-get ev :tag) "异动") :width 54.0 :size 9.8 :weight 'bold
                                :color ecol :flex-shrink 0.0)
                     (egaf-text (if (numberp epx) (egaf-market-ui--fmt-price epx dec) "")
                                :width 46.0 :size 9.8 :font nfont :color txt-col :flex-shrink 0.0)
                     (egaf-text (or (plist-get ev :detail) "") :flex 1.0 :align 'right
                                :size 9.5 :font nfont :color ecol :ellipsis t))))
               (seq-take sym-evs 16))
            (if (null vis-ritems)
                (egaf-text (if (equal rscope "watchlist")
                               "当前自选股暂无匹配大单/急拉异动，可切至「全市场」实时盯盘"
                             "当前暂无匹配异动，盘中触发大笔主买/主卖或急拉跳水将实时推送")
                           :size 10.0 :color muted-col :wrap t)
              (mapcar
               (lambda (ri)
                 (let* ((rsym (plist-get ri :symbol))
                        (rcol (if (plist-get ri :bull) up-col dn-col)))
                   (egaf-hstack :width 'fill :height 22.0 :padding '(0 4) :gap 5.0 :radius 3.0
                                :align 'center :cursor 'hand
                                :hover (list :bg (egaf-style-get st :surface-hover))
                                :on-click (lambda (_e) (egaf-market-api-select-symbol app rsym))
                     (egaf-text (or (plist-get ri :time) "") :width 46.0 :size 9.5 :font nfont
                                :color muted-col :flex-shrink 0.0)
                     (egaf-text (or (plist-get ri :name) "") :width 58.0 :size 10.0 :weight 'medium
                                :color txt-col :ellipsis t :flex-shrink 0.0)
                     (egaf-text (or (plist-get ri :tag) "") :size 9.5 :weight 'bold :color rcol :flex-shrink 0.0)
                     (egaf-text (or (plist-get ri :detail) "") :flex 1.0 :align 'right
                                :size 9.5 :font nfont :color rcol :ellipsis t))))
               (seq-take vis-ritems 20)))))))))

(defun egaf-market-ui--render-f5-limitradar-sub (app st sym q f5)
  "Render Eastmoney `涨停雷达': limit space, seal strength & 1Y limit gene."
  (let* ((nfont (egaf-market-ui--num-font st))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (txt-col (egaf-style-get st :text))
         (sec-col (egaf-style-get st :text-secondary))
         (muted-col (egaf-style-get st :text-muted))
         (raw-br (egaf-get app :stock-brief))
         (br (and (consp raw-br) (equal (plist-get raw-br :symbol) sym) raw-br))
         (f5-loading (egaf-get app :f5-loading nil))
         (brief-loading (egaf-get app :brief-loading nil))
         (lr (plist-get br :limit_radar))
         (last-px (plist-get q :last))
         (lu (or (plist-get lr :limit_up) (plist-get f5 :limit_up)))
         (ld (or (plist-get lr :limit_down) (plist-get f5 :limit_down)))
         (lrule (or (plist-get lr :limit_rule) (plist-get f5 :limit_rule) "±10%"))
         (dist-up (or (plist-get lr :dist_up_pct)
                      (and (numberp lu) (> lu 0) (numberp last-px) (> last-px 0)
                           (max 0.0 (/ (* (- (float lu) (float last-px)) 100.0) (float last-px))))))
         (dist-dn (or (plist-get lr :dist_down_pct)
                      (and (numberp ld) (> ld 0) (numberp last-px) (> last-px 0)
                           (max 0.0 (/ (* (- (float last-px) (float ld)) 100.0) (float last-px))))))
         (zt-now (or (plist-get lr :is_zt_now)
                     (and (numberp lu) (> lu 0) (numberp last-px) (>= last-px (- lu 0.001)))))
         (seal-wan (or (plist-get lr :seal_wan) 0))
         (seal-lots (or (plist-get lr :seal_lots) 0))
         (zt-1y (or (plist-get lr :zt_count_1y) 0))
         (zb-1y (or (plist-get lr :zb_count_1y) 0))
         (srate (plist-get lr :seal_rate_pct))
         (mstreak (or (plist-get lr :max_streak_1y) 0))
         (last-zt (or (plist-get lr :last_zt_date) "近一年无"))
         (amp20 (plist-get lr :avg_amp_20d))
         (mgain20 (plist-get lr :max_gain_20d))
         (hot-bds (plist-get lr :hot_boards))
         (dec (egaf-market-ui--price-decimals last-px (plist-get q :decimals))))
    (egaf-vstack :id 'mkt-f5-limitradar-root :width 'fill :padding '(8 10) :gap 10.0
      ;; 1. Today's Limit-Up / Limit-Down Distance & Seal Monitor
      (egaf-vstack :width 'fill :gap 6.0 :padding '(0 0 8 0)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (egaf-market-ui--sec-hdr "涨跌停空间与封板监测" st (format "制度 %s" lrule))
        (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 6.0 :width 'fill
          (egaf-vstack :padding '(7 8) :gap 2.0 :radius 4.0 :bg (egaf-style-get st :bg-subtle)
                       :border (list 1.0 (if zt-now up-col (egaf-style-get st :border-subtle)))
            (egaf-text (if zt-now "当前已封涨停" "今日涨停价 / 距涨停") :size 9.5 :color muted-col)
            (egaf-hstack :width 'fill :justify 'between :align 'baseline
              (egaf-text (if (and (numberp lu) (> lu 0)) (egaf-market-ui--fmt-price lu dec)
                           (if f5-loading "同步中" "—"))
                         :size 12.5 :font nfont :weight 'bold :color up-col)
              (egaf-text (cond (zt-now (format "封单 %d万" (round seal-wan)))
                               ((numberp dist-up) (format "差 %.2f%%" dist-up))
                               (f5-loading "同步中")
                               (t "—"))
                         :size 9.8 :font nfont :weight 'medium :color up-col)))
          (egaf-vstack :padding '(7 8) :gap 2.0 :radius 4.0 :bg (egaf-style-get st :bg-subtle)
                       :border (list 1.0 (egaf-style-get st :border-subtle))
            (egaf-text "今日跌停价 / 安全垫" :size 9.5 :color muted-col)
            (egaf-hstack :width 'fill :justify 'between :align 'baseline
              (egaf-text (if (and (numberp ld) (> ld 0)) (egaf-market-ui--fmt-price ld dec)
                           (if f5-loading "同步中" "—"))
                         :size 12.5 :font nfont :weight 'bold :color dn-col)
              (egaf-text (cond ((numberp dist-dn) (format "距 -%.2f%%" dist-dn))
                               (f5-loading "同步中")
                               (t "—"))
                         :size 9.8 :font nfont :color sec-col))))
        (when (and zt-now (> seal-lots 0))
          (egaf-hstack :width 'fill :justify 'between :padding '(4 8) :radius 3.5
                       :bg (egaf-color-alpha up-col 0.12)
            (egaf-text "买一封板挂单强度" :size 9.8 :weight 'medium :color up-col)
            (egaf-text (format "%d手 · 约 %d万元" (round seal-lots) (round seal-wan))
                       :size 10.0 :font nfont :weight 'bold :color up-col))))

      ;; 2. 1-Year Limit-Up Gene & Stock Elasticity (`股性与封板基因')
      (egaf-vstack :width 'fill :gap 6.0 :padding '(0 0 8 0)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (egaf-market-ui--sec-hdr
         "近一年封板基因与股性活跃度" st
         (if (and (null lr) brief-loading) "正在同步…" "近250交易日统计")
         (and (null lr) brief-loading))
        (if (and (null lr) brief-loading)
            (egaf-text "正在统计近一年封板基因与股性活跃度…" :size 9.8 :color muted-col)
          (egaf-market-ui--two-col-kv-grid
           (list (list "近1年涨停" (format "%d 次" zt-1y) (if (> zt-1y 0) up-col txt-col))
                 (list "近1年炸板" (format "%d 次" zb-1y) (if (> zb-1y 0) dn-col sec-col))
                 (list "封板成功率" (if (numberp srate) (format "%.1f%%" srate) "—")
                       (if (and (numberp srate) (>= srate 70.0)) up-col txt-col))
                 (list "最高连板数" (if (> mstreak 0) (format "%d 连板" mstreak) "首板/无")
                       (if (>= mstreak 2) up-col txt-col))
                 (list "最近涨停日" last-zt sec-col)
                 (list "20日均振幅" (if (numberp amp20) (format "%.2f%%" amp20) "—") txt-col)
                 (list "20日最大涨" (if (numberp mgain20) (egaf-market-ui--fmt-pct mgain20) "—")
                       (if (numberp mgain20) (egaf-market-ui--delta-color app st mgain20) txt-col))
                 (list "换手活跃度" (if (plist-get f5 :turnover_pct)
                                        (format "%.2f%%" (plist-get f5 :turnover_pct))
                                      (if f5-loading "同步中" "—"))
                       txt-col))
           st nfont)))

      ;; 3. Strongest Assisting Theme Boards Today (`最强联动题材助攻')
      (when (consp hot-bds)
        (egaf-vstack :width 'fill :gap 5.0
          (egaf-market-ui--sec-hdr "今日最强联动题材助攻" st "点击穿透板块")
          (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 6.0 :row-gap 5.0 :width 'fill
            (mapcar (lambda (bd)
                      (egaf-market-ui--board-grid-card app st nfont bd t))
                    hot-bds)))))))

(defun egaf-market-ui-render-stock-news-panel (app st sym &optional wide-p)
  "Render single-stock `资讯' live news feed (compact dock or 2-col WIDE-P)."
  (let* ((nfont (egaf-market-ui--num-font st))
         (txt-col (egaf-style-get st :text))
         (sec-col (egaf-style-get st :text-secondary))
         (muted-col (egaf-style-get st :text-muted))
         (raw-f9 (egaf-get app :f9-data))
         (f9 (and (consp raw-f9) (equal (plist-get raw-f9 :symbol) sym) raw-f9))
         (loading (egaf-get app :f9-loading nil))
         (news (plist-get f9 :news)))
    (egaf-vstack :id 'mkt-f5-news-root :width 'fill :padding (if wide-p '(4 0) '(8 10)) :gap 8.0
      (egaf-market-ui--sec-hdr "个股实时资讯与深度报道" st "点击原生阅读全文")
      (cond
       ((and (null news) loading)
        (egaf-text "正在同步该股最新财经资讯…" :size 10.5 :color muted-col))
       ((null news)
        (egaf-text "近期暂无该股关联财经资讯披露" :size 10.5 :color muted-col))
       (t
        (egaf-grid :cols (if wide-p '((:fr 1) (:fr 1)) '((:fr 1)))
                   :gap 8.0 :row-gap 6.0 :width 'fill
          (mapcar
           (lambda (n)
             (let ((ntit (or (plist-get n :title) ""))
                   (nsum (or (plist-get n :summary) ""))
                   (nmed (or (plist-get n :media) "资讯"))
                   (ndt (or (plist-get n :date) "")))
               (egaf-vstack :width 'fill :padding '(8 9) :gap 4.0 :radius 4.0 :cursor 'hand
                            :bg (egaf-style-get st :bg-subtle)
                            :border (list 1.0 (egaf-style-get st :border-subtle))
                            :hover (list :bg (egaf-style-get st :surface-hover))
                            :on-click (lambda (_e) (egaf-market-api-open-announcement app n))
                 (egaf-text ntit :size (if wide-p 11.5 10.5) :weight 'bold :color txt-col
                            :max-lines 2 :wrap t)
                 (when (and wide-p (not (string-empty-p nsum)))
                   (egaf-text nsum :size 9.8 :color sec-col :max-lines 2 :wrap t))
                 (egaf-hstack :width 'fill :justify 'between :align 'center
                   (egaf-text nmed :size 9.2 :color (egaf-style-get st :accent))
                   (egaf-text ndt :size 9.2 :font nfont :color muted-col)))))
           news)))))))

(defun egaf-market-ui-render-stock-ann-panel (app st sym &optional wide-p)
  "Render single-stock `公告' filings with category filter & full-text modal."
  (let* ((nfont (egaf-market-ui--num-font st))
         (txt-col (egaf-style-get st :text))
         (muted-col (egaf-style-get st :text-muted))
         (raw-f9 (egaf-get app :f9-data))
         (f9 (and (consp raw-f9) (equal (plist-get raw-f9 :symbol) sym) raw-f9))
         (loading (egaf-get app :f9-loading nil))
         (anns (plist-get f9 :announcements))
         (cur-flt egaf-market-ui--ann-filter)
         (filtered
          (cl-remove-if-not
           (lambda (a)
             (let ((s (concat (or (plist-get a :title) "") " " (or (plist-get a :column) ""))))
               (pcase cur-flt
                 ('fin    (string-match-p "报告\\|年报\\|季报\\|中报\\|业绩\\|审计" s))
                 ('div    (string-match-p "分红\\|派息\\|权益分派\\|利润分配\\|回购\\|注销" s))
                 ('holder (string-match-p "股东\\|增持\\|减持\\|质押\\|解禁\\|股权" s))
                 ('major  (string-match-p "合同\\|中标\\|投资\\|收购\\|重组\\|诉讼\\|停牌\\|异常" s))
                 (_       t))))
           anns)))
    (egaf-vstack :id 'mkt-f5-ann-root :width 'fill :padding (if wide-p '(4 0) '(8 10)) :gap 8.0
      (egaf-market-ui--sec-hdr "交易所公司公告全文" st "点击阅读全文与PDF")
      (egaf-hstack :width 'fill :gap 3.0 :wrap t :align 'center
        (mapcar
         (lambda (fp)
           (let ((fk (car fp)) (flbl (cdr fp)))
             (egaf-market-ui--chip
              flbl :st st :active (eq cur-flt fk)
              :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 9.5
              :on-click (lambda (_e)
                          (setq egaf-market-ui--ann-filter fk)
                          (egaf-refresh app)))))
         '((all . "全部") (fin . "定期财报") (div . "分红回购") (holder . "股东股本") (major . "重大事项"))))
      (cond
       ((and (null anns) loading)
        (egaf-text "正在同步交易所最新公告…" :size 10.5 :color muted-col))
       ((null filtered)
        (egaf-text "该分类下近期暂无公告披露" :size 10.5 :color muted-col))
       (t
        (egaf-grid :cols (if wide-p '((:fr 1) (:fr 1)) '((:fr 1)))
                   :gap 8.0 :row-gap 6.0 :width 'fill
          (mapcar
           (lambda (a)
             (let ((atit (or (plist-get a :title) ""))
                   (adt (or (plist-get a :date) ""))
                   (acol (or (plist-get a :column) "公告")))
               (egaf-vstack :width 'fill :padding '(7 9) :gap 3.0 :radius 4.0 :cursor 'hand
                            :bg (egaf-style-get st :bg-subtle)
                            :border (list 1.0 (egaf-style-get st :border-subtle))
                            :hover (list :bg (egaf-style-get st :surface-hover))
                            :on-click (lambda (_e) (egaf-market-api-open-announcement app a))
                 (egaf-text atit :size (if wide-p 11.2 10.3) :weight 'medium :color txt-col
                            :max-lines 2 :wrap t)
                 (egaf-hstack :width 'fill :justify 'between :align 'center
                   (egaf-text acol :size 9.2 :color (egaf-style-get st :text-secondary))
                   (egaf-text adt :size 9.2 :font nfont :color muted-col)))))
           filtered)))))))

(defun egaf-market-ui-render-stock-reports-panel (app st sym &optional wide-p)
  "Render single-stock `研报' consensus & sell-side analyst reports."
  (let* ((nfont (egaf-market-ui--num-font st))
         (up-col (egaf-market-ui--up-color app st))
         (txt-col (egaf-style-get st :text))
         (sec-col (egaf-style-get st :text-secondary))
         (muted-col (egaf-style-get st :text-muted))
         (raw-f9 (egaf-get app :f9-data))
         (f9 (and (consp raw-f9) (equal (plist-get raw-f9 :symbol) sym) raw-f9))
         (loading (egaf-get app :f9-loading nil))
         (reps (plist-get f9 :reports))
         (cons-pl (plist-get f9 :report_consensus)))
    (egaf-vstack :id 'mkt-f5-reports-root :width 'fill :padding (if wide-p '(4 0) '(8 10)) :gap 8.0
      (egaf-market-ui--sec-hdr "券商卖方研报与盈利一致预期" st "点击阅读研报正文")
      ;; 1. Compact Gestalt-Paired Institutional Rating & EPS/PE Consensus Strip
      (when cons-pl
        (egaf-hstack :width 'fill :padding '(8 12) :gap 20.0 :row-gap 6.0 :wrap t :align 'center
                     :radius 4.0 :bg (egaf-style-get st :bg-subtle)
                     :border (list 1.0 (egaf-style-get st :border-subtle))
          (egaf-hstack :gap 8.0 :align 'center
            (egaf-text (format "机构覆盖 %d 篇" (or (plist-get cons-pl :total) (length reps)))
                       :size 10.2 :weight 'bold :color txt-col)
            (egaf-text (format "买入 %d" (or (plist-get cons-pl :buy_count) 0))
                       :size 10.0 :font nfont :weight 'bold :color up-col)
            (egaf-text (format "增持 %d" (or (plist-get cons-pl :add_count) 0))
                       :size 10.0 :font nfont :weight 'medium :color (egaf-style-get st :accent))
            (when (> (or (plist-get cons-pl :neutral_count) 0) 0)
              (egaf-text (format "中性 %d" (plist-get cons-pl :neutral_count))
                         :size 10.0 :font nfont :color muted-col)))
          (egaf-hstack :gap 18.0 :row-gap 4.0 :wrap t :align 'center
            (mapcar
             (lambda (m)
               (egaf-hstack :gap 6.0 :align 'center
                 (egaf-text (nth 0 m) :size 9.8 :color muted-col :ellipsis nil)
                 (egaf-text (nth 1 m) :size 10.5 :font nfont :weight 'bold :color (nth 2 m) :ellipsis nil)))
             (list (list "今年预测EPS" (if (plist-get cons-pl :avg_eps_this) (format "%.2f" (plist-get cons-pl :avg_eps_this)) "—") txt-col)
                   (list "今年预测PE"  (if (plist-get cons-pl :avg_pe_this)  (format "%.1f" (plist-get cons-pl :avg_pe_this))  "—") txt-col)
                   (list "明年预测EPS" (if (plist-get cons-pl :avg_eps_next) (format "%.2f" (plist-get cons-pl :avg_eps_next)) "—") up-col)
                   (list "明年预测PE"  (if (plist-get cons-pl :avg_pe_next)  (format "%.1f" (plist-get cons-pl :avg_pe_next))  "—") up-col))))))
      ;; 2. Sell-Side Research Report Cards
      (cond
       ((and (null reps) loading)
        (egaf-text "正在拉取券商卖方研报与盈利预测…" :size 10.5 :color muted-col))
       ((null reps)
        (egaf-text "近期暂无卖方机构研报覆盖" :size 10.5 :color muted-col))
       (t
        (egaf-grid :cols (if wide-p '((:fr 1) (:fr 1)) '((:fr 1)))
                   :gap 8.0 :row-gap 5.0 :width 'fill
          (mapcar
           (lambda (rp)
             (let* ((rtit (or (plist-get rp :title) ""))
                    (rorg (or (plist-get rp :org) "券商"))
                    (rrat (or (plist-get rp :rating) "评级"))
                    (rdt (or (plist-get rp :date) ""))
                    (rres (or (plist-get rp :researcher) ""))
                    (eps1 (plist-get rp :eps_next))
                    (pe1 (plist-get rp :pe_next))
                    (buy-p (string-match-p "买入\\|强推" rrat)))
               (egaf-vstack :width 'fill :padding '(7 9) :gap 4.0 :radius 4.0 :cursor 'hand
                            :bg (egaf-style-get st :bg-subtle)
                            :border (list 1.0 (egaf-style-get st :border-subtle))
                            :hover (list :bg (egaf-style-get st :surface-hover))
                            :on-click (lambda (_e) (egaf-market-api-open-announcement app rp))
                 (egaf-text rtit :size (if wide-p 11.2 10.3) :weight 'medium :color txt-col
                            :max-lines 2 :wrap t)
                 (egaf-hstack :width 'fill :justify 'between :align 'center
                   (egaf-hstack :gap 6.0 :align 'center
                     (egaf-text rorg :size 9.5 :weight 'bold :color (egaf-style-get st :accent))
                     (egaf-text rrat :size 9.5 :weight 'bold :color (if buy-p up-col sec-col))
                     (when (not (string-empty-p rres))
                       (egaf-text rres :size 9.0 :color muted-col)))
                   (egaf-hstack :gap 6.0 :align 'center
                     (when (numberp eps1)
                       (egaf-text (format "EPS %.2f%s" eps1 (if (numberp pe1) (format "·PE %.1f" pe1) ""))
                                  :size 9.0 :font nfont :color sec-col))
                     (egaf-text rdt :size 9.0 :font nfont :color muted-col))))))
           reps)))))))

(defun egaf-market-ui--render-f5-flow-sub (app st sym q f5)
  "Render Eastmoney-style `资金' cockpit: In/Out table, bars & intraday trend."
  (let* ((nfont (egaf-market-ui--num-font st))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (sec-col (egaf-style-get st :text-secondary))
         (muted-col (egaf-style-get st :text-muted))
         (grid-col (egaf-style-get st :border-subtle))
         (acc-col (egaf-style-get st :accent))
         (price-line-col (egaf-color-legible "#eab308" (egaf-style-get st :bg) 3.6))
         (raw-br (egaf-get app :stock-brief))
         (br (and (consp raw-br) (equal (plist-get raw-br :symbol) sym) raw-br))
         (f5-loading (egaf-get app :f5-loading nil))
         (brief-loading (egaf-get app :brief-loading nil))
         (main-in (plist-get f5 :main_in))
         (main-out (plist-get f5 :main_out))
         (main-net (plist-get f5 :main_inflow))
         (has-flow (or (numberp main-in) (numberp main-out) (numberp main-net)))
         (main-pct (plist-get f5 :main_net_pct))
         (sup (or (plist-get f5 :super_inflow) 0.0))
         (lrg (or (plist-get f5 :large_inflow) 0.0))
         (med (or (plist-get f5 :med_inflow) 0.0))
         (sml (or (plist-get f5 :small_inflow) 0.0))
         (tiers (list (list "超大单" (plist-get f5 :super_in) (plist-get f5 :super_out) sup "净超大")
                      (list "大单"   (plist-get f5 :large_in) (plist-get f5 :large_out) lrg "净大单")
                      (list "中单"   (plist-get f5 :med_in)   (plist-get f5 :med_out)   med "净中单")
                      (list "小单"   (plist-get f5 :small_in) (plist-get f5 :small_out) sml "净小单")))
         (net-5d (or (plist-get f5 :net_5d) (plist-get br :net_5d)))
         (net-20d (or (plist-get f5 :net_20d) (plist-get br :net_20d)))
         (net-60d (plist-get br :net_60d))
         (iflow (plist-get br :intraday_flow))
         (dec (egaf-market-ui--price-decimals (plist-get q :last) (plist-get q :decimals))))
    (egaf-vstack :id 'mkt-f5-flow-root :width 'fill :padding '(8 10) :gap 10.0
      (egaf-market-ui--sec-hdr
       "今日主力与四档资金流向" st
       (when f5-loading (if has-flow "正在同步最新…" "正在同步…"))
       f5-loading)
      (if (not has-flow)
          (egaf-vstack :width 'fill :padding '(10 10) :radius 4.0
                       :bg (egaf-style-get st :bg-subtle)
                       :border (list 1.0 grid-col)
            (egaf-text (if (or f5-loading brief-loading)
                           "正在同步今日四档主力资金流入流出…"
                         "当前标的暂无四档主力资金分档披露")
                       :size 10.0 :color muted-col))
        (list
         ;; 1. Today's Main Capital 3-Column Header (`主力流入 | 主力流出 | 主力净流入')
         (egaf-grid :cols '((:fr 0.92) (:fr 0.92) (:fr 1.24)) :gap 4.0 :width 'fill
                    :padding '(7 8) :radius 4.0
                    :bg (egaf-style-get st :bg-subtle)
                    :border (list 1.0 grid-col)
           (egaf-vstack :gap 2.0 :align 'center
             (egaf-text "主力流入" :size 9.5 :color muted-col)
             (egaf-text (egaf-market-ui--fmt-compact main-in)
                        :size 11.5 :font nfont :weight 'bold :color up-col))
           (egaf-vstack :gap 2.0 :align 'center
             (egaf-text "主力流出" :size 9.5 :color muted-col)
             (egaf-text (egaf-market-ui--fmt-compact main-out)
                        :size 11.5 :font nfont :weight 'bold :color dn-col))
           (egaf-vstack :gap 2.0 :align 'center
             (egaf-text (if (numberp main-pct)
                            (format "净额(%+.1f%%)" main-pct)
                          "主力净流入")
                        :size 9.5 :color muted-col :ellipsis t)
             (egaf-text (egaf-market-ui--fmt-signed-compact main-net)
                        :size 12.0 :font nfont :weight 'bold
                        :color (egaf-market-ui--delta-color app st (or main-net 0.0)))))

         ;; 2. 4-Tier Inflow vs Outflow Table (`超大单 / 大单 / 中单 / 小单')
         (egaf-vstack :width 'fill :gap 3.0 :padding '(6 8) :radius 4.0
                      :bg (egaf-style-get st :bg-subtle)
           (egaf-grid :cols '((:fr 0.9) (:fr 1) (:fr 1) (:fr 1.05)) :gap 4.0 :width 'fill
             (egaf-text "分档" :size 9.5 :color muted-col)
             (egaf-text "流入" :size 9.5 :color muted-col :align 'right)
             (egaf-text "流出" :size 9.5 :color muted-col :align 'right)
             (egaf-text "净流入" :size 9.5 :color muted-col :align 'right))
           (mapcar
            (lambda (tr)
              (let* ((tlbl (nth 0 tr))
                     (tin (nth 1 tr))
                     (tout (nth 2 tr))
                     (tnet (nth 3 tr))
                     (ncol (egaf-market-ui--delta-color app st tnet)))
                (egaf-grid :cols '((:fr 0.9) (:fr 1) (:fr 1) (:fr 1.05))
                           :gap 4.0 :width 'fill :height 20.0 :align 'center
                  (egaf-text tlbl :size 10.0 :color sec-col)
                  (egaf-text (egaf-market-ui--fmt-compact tin)
                             :size 10.0 :font nfont :color up-col :align 'right)
                  (egaf-text (egaf-market-ui--fmt-compact tout)
                             :size 10.0 :font nfont :color dn-col :align 'right)
                  (egaf-text (egaf-market-ui--fmt-signed-compact tnet)
                             :size 10.0 :font nfont :weight 'bold :color ncol :align 'right))))
            tiers))

         ;; 3. GPU Zero-Baseline Vertical Net Flow Bar Chart (`净超大 / 净大单 / 净中单 / 净小单')
         (egaf-vector
          :key 'f5-flow-bars :id 'mkt-f5-flow-bars
          :width 'fill :height 108.0 :view-box 'pixel
          :render
          (lambda (w h)
            (let* ((mabs (max 1.0 (abs sup) (abs lrg) (abs med) (abs sml)))
                   (zy (* 0.44 h))
                   (max-bh (* 0.25 h))
                   (col-w (/ w 4.0))
                   (cmds (list (list :line :x1 6.0 :y1 zy :x2 (- w 6.0) :y2 zy
                                     :stroke grid-col :line-width 1.0))))
              (cl-loop
               for tr in tiers for i from 0
               for v = (float (or (nth 3 tr) 0.0))
               for blbl = (nth 4 tr)
               for cx = (* (+ i 0.5) col-w)
               for bw = (min 22.0 (* col-w 0.42))
               for bh = (max 2.0 (* max-bh (/ (abs v) mabs)))
               for bcol = (if (>= v 0.0) up-col dn-col)
               for by = (if (>= v 0.0) (- zy bh) zy)
               for vy = (if (>= v 0.0) (- by 7.0) (+ by bh 8.0)) do
               (push (list :rect :x (- cx (* 0.5 bw)) :y by :w bw :h bh :radius 2.0
                           :fill bcol)
                     cmds)
               (push (list :text :x cx :y vy
                           :text (egaf-market-ui--fmt-signed-compact v)
                           :size 9.0 :font nfont :weight 'bold :color bcol
                           :align 'center :valign 'middle)
                     cmds)
               (push (list :text :x cx :y (- h 7.0) :text blbl
                           :size 9.2 :color muted-col :align 'center :valign 'middle)
                     cmds))
              (nreverse cmds))))))

      ;; 4. Multi-Horizon Main Capital Trend (`当日 / 5日 / 20日 / 60日' + Intraday Dual-Axis Chart)
      (egaf-vstack :width 'fill :gap 6.0 :padding '(4 0 0 0)
                   :border-top (list 1.0 grid-col)
        (egaf-market-ui--sec-hdr
         "主力资金趋势" st
         (if brief-loading "正在同步趋势…" "盘中净额 vs 股价")
         brief-loading)
        (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 5.0 :row-gap 5.0 :width 'fill
          (mapcar
           (lambda (item)
             (let* ((lbl (car item))
                    (val (cdr item))
                    (sync-cell-p (and (null val) (or f5-loading brief-loading))))
               (egaf-hstack :padding '(5 7) :radius 3.5 :justify 'between :align 'center
                            :bg (egaf-style-get st :bg-subtle)
                 (egaf-text lbl :size 9.5 :color muted-col)
                 (egaf-text (if sync-cell-p
                                "同步中"
                              (egaf-market-ui--fmt-signed-compact val))
                            :size 10.2 :font nfont :weight (if sync-cell-p 'normal 'bold)
                            :color (if (numberp val)
                                       (egaf-market-ui--delta-color app st val)
                                     muted-col)))))
           `(("当日净额" . ,main-net)
             ("5日净额"  . ,net-5d)
             ("20日净额" . ,net-20d)
             ("60日净额" . ,net-60d))))
        (cond
         ((>= (length iflow) 2)
          (egaf-vstack :width 'fill :gap 3.0
            (egaf-hstack :width 'fill :justify 'between :align 'center
              (egaf-text "— 主力净流入(万)" :size 9.2 :color acc-col)
              (egaf-text "— 股价走势" :size 9.2 :color price-line-col))
            (egaf-vector
             :key 'f5-intraday-flow :id 'mkt-f5-intraday-flow
             :width 'fill :height 118.0 :view-box 'pixel
             :render
             (lambda (w h)
               (let* ((n (length iflow))
                      (pad-l 6.0) (pad-r 6.0) (pad-t 10.0) (pad-b 16.0)
                      (pw (max 40.0 (- w pad-l pad-r)))
                      (ph (max 30.0 (- h pad-t pad-b)))
                      (fmin 0.0) (fmax 0.0)
                      (pmin 1e18) (pmax -1e18)
                      (fpts nil) (ppts nil)
                      (cmds nil))
                 (dolist (pt iflow)
                   (let ((fv (float (or (plist-get pt :main_wan) 0.0)))
                         (pv (plist-get pt :price)))
                     (setq fmin (min fmin fv) fmax (max fmax fv))
                     (when (and (numberp pv) (> pv 0))
                       (setq pmin (min pmin (float pv)) pmax (max pmax (float pv))))))
                 (let* ((fspan (max 1.0 (- fmax fmin)))
                        (pspan (max 1e-4 (- pmax pmin)))
                        (fy (lambda (v) (+ pad-t (* ph (- 1.0 (/ (- (float v) fmin) fspan))))))
                        (py (lambda (v) (+ pad-t (* ph (- 1.0 (/ (- (float v) pmin) pspan))))))
                        (y0 (funcall fy 0.0)))
                   (push (list :rect :x pad-l :y pad-t :w pw :h ph :radius 3.0
                               :fill (egaf-style-get st :bg-subtle))
                         cmds)
                   (push (list :line :x1 pad-l :y1 y0 :x2 (+ pad-l pw) :y2 y0
                               :stroke grid-col :line-width 1.0)
                         cmds)
                   (cl-loop
                    for pt in iflow for i from 0
                    for x = (+ pad-l (* pw (/ (float i) (float (max 1 (1- n))))))
                    for fv = (float (or (plist-get pt :main_wan) 0.0))
                    for pv = (plist-get pt :price) do
                    (push (list x (funcall fy fv)) fpts)
                    (when (and (numberp pv) (> pv 0))
                      (push (list x (funcall py pv)) ppts)))
                   (setq fpts (nreverse fpts) ppts (nreverse ppts))
                   (when (>= (length ppts) 2)
                     (push (list :polyline :points ppts :stroke price-line-col :line-width 1.25) cmds))
                   (when (>= (length fpts) 2)
                     (push (list :polyline :points fpts :stroke acc-col :line-width 1.55) cmds))
                   (when (<= pmin pmax)
                     (push (list :text :x (+ pad-l 3.0) :y (+ pad-t 6.0)
                                 :text (egaf-market-ui--fmt-price pmax dec)
                                 :size 8.5 :font nfont :color muted-col :valign 'middle)
                           cmds)
                     (push (list :text :x (+ pad-l 3.0) :y (- (+ pad-t ph) 6.0)
                                 :text (egaf-market-ui--fmt-price pmin dec)
                                 :size 8.5 :font nfont :color muted-col :valign 'middle)
                           cmds))
                   (push (list :text :x (- (+ pad-l pw) 3.0) :y (+ pad-t 6.0)
                               :text (format "%+.0f万" fmax)
                               :size 8.5 :font nfont :color acc-col :align 'right :valign 'middle)
                         cmds)
                   (push (list :text :x (- (+ pad-l pw) 3.0) :y (- (+ pad-t ph) 6.0)
                               :text (format "%+.0f万" fmin)
                               :size 8.5 :font nfont :color acc-col :align 'right :valign 'middle)
                         cmds)
                   (push (list :text :x pad-l :y (- h 5.0)
                               :text (or (plist-get (car iflow) :time) "09:30")
                               :size 8.8 :font nfont :color muted-col)
                         cmds)
                   (push (list :text :x (+ pad-l pw) :y (- h 5.0)
                               :text (or (plist-get (car (last iflow)) :time) "15:00")
                               :size 8.8 :font nfont :color muted-col :align 'right)
                         cmds))
                 (nreverse cmds))))))
         (brief-loading
          (egaf-text "正在同步盘中分时主力资金曲线…" :size 9.8 :color muted-col))))

      (egaf-ui-button "查看近 15 日主力资金历史明细 (F9) ›"
                   :variant 'ghost :size 'xs :width 'fill
                   :on-click (lambda (_e) (egaf-market-ui-switch-tab app 'f9))))))

(egaf-defcomponent egaf-market-f5-pane (&key in-bottom dock-w)
  "Isolated reactive F5 5-Level Order Book & Tick Stream component."
  (let ((app (egaf-use-app))
        (st (egaf-use-style)))
    (egaf-market-ui--render-f5-dock app st in-bottom dock-w)))

(egaf-defcomponent egaf-market-watchlist-pane (&key watch-w mode)
  "Isolated reactive Watchlist Dock / Fullscreen Tongdaxin Table component."
  (let ((app (egaf-use-app))
        (st (egaf-use-style)))
    (egaf-market-ui--render-watchlist-pane app st (or watch-w 248.0) mode)))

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
         (raw-br (egaf-get app :stock-brief))
         (br (and (equal (plist-get raw-br :symbol) sym) raw-br))
         (hist-d (and (equal (egaf-get app :period) "1d")
                      (egaf-get app :intraday-date)))
         (q (or (and hist-d
                     (equal (plist-get (plist-get kl :quote) :symbol) sym)
                     (plist-get kl :quote))
                (and (equal (plist-get raw-lq :symbol) sym) raw-lq)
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
         (ind-tag (or (plist-get f5 :industry)
                      (plist-get (car (plist-get br :industry_boards)) :name)))
         (ind-bcode (or (plist-get f5 :industry_code)
                        (plist-get (car (plist-get br :industry_boards)) :code)))
         (risk-hints (seq-take (plist-get br :risk_hints) 2))
         (ext-lbl (plist-get q :ext_label))
         (ext-px (plist-get q :ext_price))
         (ext-pct (plist-get q :ext_change_pct))
         (has-ext (and (stringp ext-lbl) (not (string-empty-p ext-lbl))
                       (numberp ext-px) (> ext-px 0)))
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
         (sidebar-hero-p (and (eq (egaf-get app :hero-layout 'standard) 'sidebar)
                              (egaf-get app :f5-dock-open t)))
         (kv-pair
          (lambda (lbl val lbl-w &optional vcol)
            (egaf-hstack :gap 6.0 :align 'center :overflow 'hidden
              (egaf-text lbl :width lbl-w :size 10.0 :color mut-col
                         :flex-shrink 0.0 :ellipsis nil)
              (egaf-text val :size 10.5 :font nfont :weight 'medium
                         :color (or vcol txt-col) :ellipsis t)))))
    (egaf-vstack
     :key (or key 'quote-hero)
     :width 'fill :padding (if sidebar-hero-p '(5 12) '(6 12)) :gap 5.0
     :bg (egaf-style-get st :bg)
     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
     :dom-ignore t
     ;; Row 1: Stock Identity & Session Status (+ Inline Live Price in `sidebar' mode) on Left + Quick Actions on Right
     (egaf-hstack :width 'fill :gap 7.0 :row-gap 4.0 :wrap t :align 'center
       (egaf-hstack :gap 7.0 :align 'center
         (egaf-text nm :size 14.5 :weight 'bold :color txt-col :ellipsis nil)
         (when sidebar-hero-p
           (egaf-hstack :gap 5.5 :align 'baseline :flex-shrink 0.0
             (egaf-text (egaf-market-ui--fmt-price last dec)
                        :id 'mkt-hero-px
                        :size 15.0 :font nfont :weight 'bold :color dcol :ellipsis nil)
             (egaf-text (egaf-market-ui--fmt-pct pct)
                        :id 'mkt-hero-pct
                        :size 11.5 :font nfont :weight 'bold :color dcol :ellipsis nil)
             (when (>= cw 460.0)
               (egaf-text (format "(%s)"
                                  (egaf-market-ui--fmt-delta chg (or last (plist-get q :prev_close)) dec))
                          :id 'mkt-hero-chg
                          :size 10.5 :font nfont :weight 'medium :color dcol :ellipsis nil))))
         (egaf-text (format "%s · %s" (egaf-market-ui--short-code sym) mkt)
                    :size 10.5 :font nfont :color mut-col :ellipsis nil)
         (egaf-market-ui--meta-sep st 11.0)
         (let* ((sess (cond
                       (hist-d (cons (format "历史分时 %s" hist-d) 'hist))
                       (sim-p '("仿真竞价" . open))
                       (t (egaf-market-ui--session-status mkt))))
                (slbl (car sess))
                (sst (cdr sess))
                (scol (cond ((eq sst 'hist) (egaf-style-get st :accent))
                            (sim-p (egaf-style-get st :warning))
                            ((eq sst 'open) (egaf-style-get st :success))
                            ((eq sst 'pre)  (egaf-style-get st :warning))
                            (t              mut-col)))
                (hero-sync-p (or (egaf-get app :loading nil)
                                 (and (null (plist-get f5 :total_cap))
                                      (null (plist-get f5 :pe_ttm))
                                      (egaf-get app :f5-loading nil)))))
           (append
            (list
             (egaf-text slbl :id 'mkt-hero-session :size 10.5 :weight 'medium
                        :color scol :ellipsis nil))
            (when (and has-ext sidebar-hero-p)
              (let ((ecol (egaf-market-ui--delta-color app st ext-pct)))
                (list
                 (egaf-market-ui--meta-sep st 10.0)
                 (egaf-hstack :id 'mkt-hero-ext-quote :gap 4.0 :align 'baseline
                   (egaf-text ext-lbl :size 10.0 :color mut-col :ellipsis nil)
                   (egaf-text (egaf-market-ui--fmt-price ext-px dec)
                              :size 10.8 :font nfont :weight 'bold :color ecol :ellipsis nil)
                   (egaf-text (egaf-market-ui--fmt-pct ext-pct)
                              :size 10.2 :font nfont :weight 'medium :color ecol :ellipsis nil)))))
            (cl-loop
             for rh in risk-hints
             for ridx from 0
             for rlbl = (plist-get rh :label)
             for rkind = (plist-get rh :kind)
             for rcol = (if (member rkind '("unlock" "st"))
                            (egaf-style-get st :warning)
                          sec-col)
             when (and (stringp rlbl) (not (string-empty-p rlbl)))
             append
             (list
              (egaf-market-ui--meta-sep st 10.0)
              (egaf-text rlbl :id (intern (format "mkt-hero-risk-%d" ridx))
                         :size 10.0 :weight 'medium :color rcol :cursor 'hand
                         :tooltip (or (plist-get rh :detail) "点击查看 F9 深度资料与财务排雷")
                         :on-click (lambda (_e) (egaf-market-ui-switch-tab app 'f9))
                         :ellipsis nil)))
            (when-let* ((orig-nm (egaf-get app :shift-origin-name)))
              (list
               (egaf-market-ui--meta-sep st 10.0)
               (egaf-text (format "Shift快览 · 点击锁定 / 松开回%s" orig-nm)
                          :id 'mkt-hero-shift-hint :size 10.0
                          :color (egaf-style-get st :accent) :ellipsis nil)))
            (when hero-sync-p
              (list
               (egaf-market-ui--meta-sep st 10.0)
               (egaf-text "正在同步…" :id 'mkt-hero-sync :size 10.0
                          :color (egaf-style-get st :accent) :ellipsis nil))))))
       (egaf-spacer)
       (egaf-hstack :gap 3.5 :align 'center :wrap t
         (when (and (>= cw 460.0) (stringp ind-tag) (not (string-empty-p ind-tag)))
           (let ((bcode ind-bcode))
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
         (when (>= cw 440.0)
           (egaf-market-ui--chip
            "档案 ▾"
            :id 'mkt-hero-dossier :st st
            :height 21.0 :pad-x 7.0 :radius 4.0 :font-size 10.5
            :tooltip "钉选管理、F9 深度资料与 Org 投研档案导出"
            :on-click
            (lambda (ev)
              (egaf-ui-popup-menu
               app ev
               `((,(if (member sym (egaf-untracked (egaf-get app :pinned-symbols)))
                       "✓ 取消底栏钉选当前标的"
                     "📌 钉选当前标的到底栏右侧")
                  ,(lambda (_e)
                     (let ((on (egaf-market-api-toggle-pin-symbol app sym)))
                       (egaf-ui-notify
                        app (format "%s: %s"
                                    (if on "📌 已钉选到底栏右侧" "已取消底栏钉选")
                                    (or (plist-get q :name) sym))
                        :variant 'info :duration 1.6 :placement 'top-center))))
                 (,(if (member sym (egaf-untracked (egaf-get app :benchmark-symbols)))
                       "✓ 从顶部行情栏移出当前标的"
                     "📌 固定当前标的到顶部行情栏")
                  ,(lambda (_e)
                     (if (member sym (egaf-untracked (egaf-get app :benchmark-symbols)))
                         (egaf-market-api-remove-benchmark app sym)
                       (egaf-market-api-add-benchmark app sym))))
                 separator
                 ("打开 F9 深度基本面与同屏 PK (3)"
                  ,(lambda (_e) (egaf-market-ui-switch-tab app 'f9)))
                 ("生成完整 Org 投研档案 (*Market Dossier*)"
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
     ;; (Omitted completely when `:hero-layout' is `'sidebar' so OHLC/turnover live exclusively in right `五档' with 0% duplication!)
     (unless sidebar-hero-p
       (egaf-hstack :width 'fill :gap (if (< cw 520.0) 10.0 14.0) :align 'center
       (egaf-vstack :gap 2.0 :flex-shrink 0.0
         (egaf-hstack :gap (if (< cw 460.0) 5.0 8.0) :align 'baseline :flex-shrink 0.0
           (egaf-text (egaf-market-ui--fmt-price last dec)
                      :id 'mkt-hero-px
                      :size (if (< cw 440.0) 16.5 19.0) :font nfont :weight 'bold :color dcol :ellipsis nil)
           (egaf-text (egaf-market-ui--fmt-pct pct)
                      :id 'mkt-hero-pct
                      :size (if (< cw 440.0) 12.0 13.0) :font nfont :weight 'bold :color dcol :ellipsis nil)
           (when (>= cw 380.0)
             (egaf-text (format "(%s)"
                                (egaf-market-ui--fmt-delta chg (or last (plist-get q :prev_close)) dec))
                        :id 'mkt-hero-chg
                        :size 11.0 :font nfont :weight 'medium :color dcol :ellipsis nil)))
         (when has-ext
           (let ((ecol (egaf-market-ui--delta-color app st ext-pct))
                 (etm (plist-get q :ext_time)))
             (egaf-hstack :id 'mkt-hero-ext-quote :gap 4.5 :align 'baseline
               (egaf-text ext-lbl :size 9.8 :color mut-col :ellipsis nil)
               (egaf-text (egaf-market-ui--fmt-price ext-px dec)
                          :size 10.5 :font nfont :weight 'bold :color ecol :ellipsis nil)
               (egaf-text (egaf-market-ui--fmt-pct ext-pct)
                          :size 10.0 :font nfont :weight 'medium :color ecol :ellipsis nil)
               (when (and (stringp etm) (not (string-empty-p etm)))
                 (egaf-text etm :size 9.5 :font nfont :color mut-col :ellipsis nil))))))
       (when (>= cw 320.0)
         (egaf-box :width 1.0 :height 26.0 :flex-shrink 0.0
                   :bg (egaf-style-get st :border-subtle)))
       (cond
        ((>= cw 1120.0)
         (egaf-grid :cols '((:fr 0.88) (:fr 0.88) (:fr 1.02) (:fr 0.96) (:fr 1.22) (:fr 1.04))
                    :gap 22.0 :row-gap 4.0 :flex 1.0 :width 'fill
           (funcall kv-pair "今开" (egaf-market-ui--fmt-price (plist-get q :open) dec) 24.0)
           (funcall kv-pair "最高" (egaf-market-ui--fmt-price (plist-get q :high) dec) 24.0 up-col)
           (funcall kv-pair "成交额" (egaf-market-ui--fmt-compact (plist-get q :amount)) 34.0)
           (funcall kv-pair "换手率" (if (plist-get f5 :turnover_pct) (format "%.2f%%" (plist-get f5 :turnover_pct)) "—") 34.0)
           (funcall kv-pair "总市值" (egaf-market-ui--fmt-compact (plist-get f5 :total_cap)) 34.0)
           (funcall kv-pair "市盈TTM" (if (plist-get f5 :pe_ttm) (format "%.2f" (plist-get f5 :pe_ttm)) "—") 44.0)
           (funcall kv-pair "昨收" (egaf-market-ui--fmt-price (plist-get q :prev_close) dec) 24.0 sec-col)
           (funcall kv-pair "最低" (egaf-market-ui--fmt-price (plist-get q :low) dec) 24.0 dn-col)
           (funcall kv-pair "成交量" (egaf-market-ui--fmt-compact (plist-get q :volume)) 34.0)
           (funcall kv-pair "振幅" (if (plist-get f5 :amplitude_pct) (format "%.2f%%" (plist-get f5 :amplitude_pct)) "—") 34.0)
           (funcall kv-pair "流通值" (egaf-market-ui--fmt-compact (plist-get f5 :float_cap)) 34.0)
           (funcall kv-pair "市净PB" (if (plist-get f5 :pb) (format "%.2f" (plist-get f5 :pb)) "—") 44.0)))
        ((>= cw 880.0)
         (egaf-grid :cols '((:fr 0.88) (:fr 0.88) (:fr 1.02) (:fr 0.96) (:fr 1.26))
                    :gap 20.0 :row-gap 4.0 :flex 1.0 :width 'fill
           (funcall kv-pair "今开" (egaf-market-ui--fmt-price (plist-get q :open) dec) 24.0)
           (funcall kv-pair "最高" (egaf-market-ui--fmt-price (plist-get q :high) dec) 24.0 up-col)
           (funcall kv-pair "成交额" (egaf-market-ui--fmt-compact (plist-get q :amount)) 34.0)
           (funcall kv-pair "换手率" (if (plist-get f5 :turnover_pct) (format "%.2f%%" (plist-get f5 :turnover_pct)) "—") 34.0)
           (funcall kv-pair "总市值" (egaf-market-ui--fmt-compact (plist-get f5 :total_cap)) 44.0)
           (funcall kv-pair "昨收" (egaf-market-ui--fmt-price (plist-get q :prev_close) dec) 24.0 sec-col)
           (funcall kv-pair "最低" (egaf-market-ui--fmt-price (plist-get q :low) dec) 24.0 dn-col)
           (funcall kv-pair "成交量" (egaf-market-ui--fmt-compact (plist-get q :volume)) 34.0)
           (funcall kv-pair "振幅" (if (plist-get f5 :amplitude_pct) (format "%.2f%%" (plist-get f5 :amplitude_pct)) "—") 34.0)
           (funcall kv-pair "市盈TTM" (if (plist-get f5 :pe_ttm) (format "%.2f" (plist-get f5 :pe_ttm)) "—") 44.0)))
        ((>= cw 700.0)
         (egaf-grid :cols '((:fr 0.88) (:fr 0.88) (:fr 1.02) (:fr 1.26))
                    :gap 18.0 :row-gap 4.0 :flex 1.0 :width 'fill
           (funcall kv-pair "今开" (egaf-market-ui--fmt-price (plist-get q :open) dec) 24.0)
           (funcall kv-pair "最高" (egaf-market-ui--fmt-price (plist-get q :high) dec) 24.0 up-col)
           (funcall kv-pair "成交额" (egaf-market-ui--fmt-compact (plist-get q :amount)) 34.0)
           (funcall kv-pair "总市值" (egaf-market-ui--fmt-compact (plist-get f5 :total_cap)) 44.0)
           (funcall kv-pair "昨收" (egaf-market-ui--fmt-price (plist-get q :prev_close) dec) 24.0 sec-col)
           (funcall kv-pair "最低" (egaf-market-ui--fmt-price (plist-get q :low) dec) 24.0 dn-col)
           (funcall kv-pair "换手率" (if (plist-get f5 :turnover_pct) (format "%.2f%%" (plist-get f5 :turnover_pct)) "—") 34.0)
           (funcall kv-pair "市盈TTM" (if (plist-get f5 :pe_ttm) (format "%.2f" (plist-get f5 :pe_ttm)) "—") 44.0)))
        ((>= cw 540.0)
         (egaf-grid :cols '((:fr 0.90) (:fr 0.90) (:fr 1.20))
                    :gap 14.0 :row-gap 4.0 :flex 1.0 :width 'fill
           (funcall kv-pair "最高" (egaf-market-ui--fmt-price (plist-get q :high) dec) 24.0 up-col)
           (funcall kv-pair "今开" (egaf-market-ui--fmt-price (plist-get q :open) dec) 24.0)
           (funcall kv-pair "成交额" (egaf-market-ui--fmt-compact (plist-get q :amount)) 36.0)
           (funcall kv-pair "最低" (egaf-market-ui--fmt-price (plist-get q :low) dec) 24.0 dn-col)
           (funcall kv-pair "昨收" (egaf-market-ui--fmt-price (plist-get q :prev_close) dec) 24.0 sec-col)
           (funcall kv-pair "换手PE"
                    (format "%s/%s"
                            (if (plist-get f5 :turnover_pct) (format "%.1f%%" (plist-get f5 :turnover_pct)) "—")
                            (if (plist-get f5 :pe_ttm) (format "%.1f" (plist-get f5 :pe_ttm)) "—"))
                    36.0)))
        ((>= cw 390.0)
         (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 16.0 :row-gap 4.0 :flex 1.0 :width 'fill
           (funcall kv-pair "最高" (egaf-market-ui--fmt-price (plist-get q :high) dec) 24.0 up-col)
           (funcall kv-pair "今开" (egaf-market-ui--fmt-price (plist-get q :open) dec) 24.0)
           (funcall kv-pair "最低" (egaf-market-ui--fmt-price (plist-get q :low) dec) 24.0 dn-col)
           (funcall kv-pair "成交额" (egaf-market-ui--fmt-compact (plist-get q :amount)) 34.0)))
        (t
         (egaf-grid :cols '((:fr 1)) :row-gap 3.0 :flex 1.0 :width 'fill
           (funcall kv-pair "最高" (egaf-market-ui--fmt-price (plist-get q :high) dec) 24.0 up-col)
           (funcall kv-pair "最低" (egaf-market-ui--fmt-price (plist-get q :low) dec) 24.0 dn-col)))))))))

(defun egaf-market-ui--open-pin-menu (app ev)
  "Open quick multi-source pin/unpin menu anchored to bottom statusbar EV."
  (let* ((pinned (egaf-untracked (egaf-get app :pinned-symbols)))
         (sel-sym (egaf-untracked (egaf-get app :selected-symbol)))
         (wl (egaf-untracked (egaf-get app :watchlist)))
         (rh-items (plist-get (egaf-untracked (egaf-get app :real-holdings)) :items))
         (lq (egaf-untracked (egaf-get app :live-quote)))
         (seen (make-hash-table :test #'equal))
         (entries nil))
    (cl-labels
        ((add-cand (sym nm)
           (when (and (stringp sym) (not (string-empty-p sym)) (not (gethash sym seen)))
             (puthash sym t seen)
             (let* ((in-p (member sym pinned))
                    (disp (or (and (stringp nm) (not (string-empty-p nm)) nm)
                              (egaf-market-ui--short-code sym))))
               (push (list (format "%s %s (%s)"
                                   (if in-p "✓" "  ")
                                   disp
                                   (egaf-market-ui--short-code sym))
                           (lambda (_e)
                             (egaf-market-api-toggle-pin-symbol app sym)))
                     entries)))))
      (when sel-sym
        (let ((snm (or (and (equal (plist-get lq :symbol) sel-sym) (plist-get lq :name))
                       (plist-get (cl-find sel-sym wl :test #'equal
                                           :key (lambda (r) (plist-get r :symbol)))
                                  :name))))
          (add-cand sel-sym (if snm (format "%s · 当前" snm) nil))))
      (dolist (s pinned)
        (let ((row (or (cl-find s wl :test #'equal :key (lambda (r) (plist-get r :symbol)))
                       (cl-find s rh-items :test #'equal :key (lambda (r) (plist-get r :symbol))))))
          (add-cand s (plist-get row :name))))
      (dolist (it rh-items)
        (add-cand (plist-get it :symbol) (plist-get it :name)))
      (dolist (r wl)
        (add-cand (plist-get r :symbol) (plist-get r :name))))
    (setq entries
          (cons `("拖拽调整钉选顺序与管理…"
                  ,(lambda (_e)
                     (egaf-market-ui-open-strip-manager app 'pinned))
                  :icon sliders)
                (cons 'separator (nreverse entries))))
    (when pinned
      (setq entries
            (append entries
                    `(separator
                      ("清空全部底栏钉选"
                       ,(lambda (_e)
                          (egaf-set app :pinned-symbols nil)
                          (egaf-market-api-save-settings-async app))
                       :danger t)))))
    (egaf-ui-popup-menu
     app ev
     (or entries '(("暂无可钉选标的 (先搜索或添加自选)" ignore))))))

(egaf-defcomponent egaf-market-statusbar-right (&key vw key)
  "Isolated reactive bottom statusbar: pinned/holdings strip and stream clock.
Never duplicates the currently selected stock as a fallback; only displays
user-pinned tickers (`:pinned-symbols') or real holdings (`:real-holdings')."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (eff-vw (float (or vw 1280.0)))
         (pinned (egaf-get app :pinned-symbols))
         (real-h (egaf-get app :real-holdings))
         (rh-items (plist-get real-h :items))
         (has-pins (consp pinned))
         (raw-syms (cond (has-pins pinned)
                         ((consp rh-items)
                          (delq nil (mapcar (lambda (it) (plist-get it :symbol)) rh-items)))
                         (t nil)))
         (wl (when raw-syms (egaf-get app :watchlist)))
         (pquotes (when raw-syms (egaf-get app :pinned-quotes)))
         (bms (when raw-syms (egaf-untracked (egaf-get app :benchmarks))))
         (sel-sym (if raw-syms
                      (egaf-get app :selected-symbol)
                    (egaf-untracked (egaf-get app :selected-symbol))))
         (lq (if (and raw-syms (member sel-sym raw-syms))
                 (egaf-get app :live-quote)
               (egaf-untracked (egaf-get app :live-quote))))
         (resolve-row
          (lambda (sym)
            (let ((rh (cl-find sym rh-items :test #'equal
                               :key (lambda (it) (plist-get it :symbol)))))
              (or (and lq (equal (plist-get lq :symbol) sym) lq)
                  (cl-find sym wl :test #'equal :key (lambda (r) (plist-get r :symbol)))
                  (cl-find sym pquotes :test #'equal :key (lambda (r) (plist-get r :symbol)))
                  (cl-find sym bms :test #'equal :key (lambda (r) (plist-get r :symbol)))
                  (and rh (list :symbol sym
                                :name (or (plist-get rh :name)
                                          (egaf-market-api-lookup-symbol-name sym)
                                          (egaf-market-ui--short-code sym))
                                :last (plist-get rh :last)
                                :change_pct (or (plist-get rh :today_pct) 0.0)))
                  (list :symbol sym
                        :name (or (egaf-market-api-lookup-symbol-name sym)
                                  (egaf-market-ui--short-code sym))
                        :last nil
                        :change_pct 0.0)))))
         (all-rows (mapcar resolve-row raw-syms))
         ;; Adaptive single-row width budget so pinned tickers fill available bottom space
         ;; cleanly without crowding left shortcut hints or right data/stream status.
         (strip-budget
          (max 0.0
               (- (* eff-vw (cond ((>= eff-vw 1400.0) 0.58)
                                  ((>= eff-vw 1100.0) 0.52)
                                  ((>= eff-vw 800.0)  0.46)
                                  ((>= eff-vw 540.0)  0.40)
                                  (t 0.0)))
                  172.0)))
         (vis-rows nil)
         (ovf-rows nil)
         (used-w 0.0)
         (_ (dolist (r all-rows)
              (let* ((nm (or (plist-get r :name) ""))
                     (px-s (egaf-market-ui--fmt-price (plist-get r :last) (plist-get r :decimals)))
                     (pct-s (egaf-market-ui--fmt-pct (plist-get r :change_pct)))
                     (est (+ (egaf-market-ui--text-est-w nm 10.5)
                             (* (+ (length px-s) (length pct-s)) 6.4)
                             24.0)))
                (if (and (null ovf-rows)
                         (<= (+ used-w est) strip-budget))
                    (progn
                      (setq used-w (+ used-w est))
                      (push r vis-rows))
                  (push r ovf-rows)))))
         (_ (setq vis-rows (nreverse vis-rows)
                  ovf-rows (nreverse ovf-rows)))
         (updated (or (egaf-get app :updated-at) "—"))
         (smode (or (egaf-get app :stream-mode) "poll"))
         (sim-p (egaf-get app :live-simulating nil))
         (mode-tag (cond (sim-p "仿真流")
                         ((equal smode "sse") "SSE实时")
                         ((equal smode "fast-stream") "极速流")
                         (t "更新"))))
    (egaf-hstack :key (or key 'sb-live-right) :gap 6.0 :align 'center :dom-ignore t
      (when (consp vis-rows)
        (egaf-hstack :id 'mkt-sb-pin-strip :gap 3.0 :align 'center
          (append
           (cl-loop
            for r0 in vis-rows
            for idx0 from 0
            append
            (let* ((r r0)
                   (idx idx0)
                   (pin-id (intern (format "mkt-sb-pin-%d" idx)))
                   (rsym (plist-get r :symbol))
                   (rnm (or (plist-get r :name) rsym))
                   (rpx (plist-get r :last))
                   (rpct (or (plist-get r :change_pct) 0.0))
                   (rcol (egaf-market-ui--delta-color app st rpct))
                   (act-p (equal rsym sel-sym)))
              (append
               (when (> idx 0)
                 (list (egaf-market-ui--meta-sep st 9.5)))
               (list
                (egaf-hstack
                 :key (format "sb-pin-%s" rsym)
                 :id pin-id
                 :height 20.0 :padding '(0 5) :gap 4.0 :radius 3.5
                 :align 'center :cursor 'hand
                 :hover (list :bg (egaf-style-get st :surface-hover))
                 :tooltip (format "%s (%s) · 左键切换盘面 · 右键取消钉选或拖拽排序"
                                  rnm (egaf-market-ui--short-code rsym))
                 :on-hover
                 (lambda (hev)
                   (egaf-market-ui-handle-item-hover
                    app rsym (eq (plist-get hev :type) 'hover-enter) hev
                    (list :allow-unshifted 'preview-only
                          :anchor-id pin-id
                          :placement 'top-end
                          :row r
                          :on-select-fn (lambda (s) (egaf-market-ui-jump-to-symbol app s)))))
                 :on-click (lambda (_e)
                             (egaf-market-ui-commit-shift-preview app)
                             (egaf-market-ui-jump-to-symbol app rsym))
                 :on-context-menu
                 (lambda (ev)
                   (egaf-ui-popup-menu
                    app ev
                    `((,(format "切换盘面到 %s" rnm)
                       ,(lambda (_e) (egaf-market-ui-jump-to-symbol app rsym)))
                      ("拖拽调整底栏钉选顺序…"
                       ,(lambda (_e) (egaf-market-ui-open-strip-manager app 'pinned))
                       :icon sliders)
                      ,@(when (member rsym (egaf-untracked (egaf-get app :pinned-symbols)))
                          `((,(format "取消底栏钉选 %s" rnm)
                             ,(lambda (_e) (egaf-market-api-toggle-pin-symbol app rsym))
                             :icon close)))
                      separator
                      ("快速勾选钉选标的…"
                       ,(lambda (e2) (egaf-market-ui--open-pin-menu app (or e2 ev)))))))
                 (egaf-text rnm :size 10.5 :weight (if act-p 'bold 'normal)
                            :color (if act-p
                                       (egaf-style-get st :text)
                                     (egaf-style-get st :text-secondary))
                            :ellipsis nil)
                 (egaf-text (egaf-market-ui--fmt-price rpx (plist-get r :decimals))
                            :size 10.5 :font nfont :weight 'medium :color rcol :ellipsis nil)
                 (egaf-text (egaf-market-ui--fmt-pct rpct)
                            :size 10.0 :font nfont :weight 'bold :color rcol :ellipsis nil))))))
           (when ovf-rows
             (list
              (egaf-box
               :id 'mkt-sb-pin-more
               :height 19.0 :padding '(0 4) :radius 3.0
               :align 'center :justify 'center :cursor 'hand
               :hover (list :bg (egaf-style-get st :surface-hover))
               :tooltip (format "查看其余 %d 只钉选/持仓标的" (length ovf-rows))
               :on-hover
               (lambda (hev)
                 (when (egaf-untracked (egaf-get app :hover-open-overflow nil))
                   (if (eq (plist-get hev :type) 'hover-enter)
                       (egaf-market-ui--open-quote-overflow-popover
                        app 'mkt-sb-pin-more ovf-rows 'top-end t)
                     (egaf-market-ui--schedule-ovf-close app 'mkt-sb-pin-more 0.22))))
               :on-click
               (lambda (_ev)
                 (egaf-market-ui--open-quote-overflow-popover
                  app 'mkt-sb-pin-more ovf-rows 'top-end nil))
               (egaf-text (format "+%d" (length ovf-rows))
                          :size 10.0 :font nfont :weight 'medium
                          :color (egaf-style-get st :text-muted) :ellipsis nil)))))))
      (when (>= eff-vw 540.0)
        (egaf-hstack
         :id 'mkt-sb-pin-btn
         :height 20.0 :padding '(0 5) :gap 3.0 :radius 3.5
         :align 'center :justify 'center :cursor 'hand
         :hover (list :bg (egaf-style-get st :surface-hover))
         :tooltip "左键管理底栏钉选与拖拽排序 · 右键快速勾选当前标的"
         :on-click (lambda (_ev) (egaf-market-ui-open-strip-manager app 'pinned))
         :on-context-menu (lambda (ev) (egaf-market-ui--open-pin-menu app ev))
         (egaf-icon 'pin :size 9.5 :color (egaf-style-get st :text-muted))
         (egaf-text "钉选" :size 10.0
                    :color (egaf-style-get st :text-muted) :ellipsis nil)))
      (when (>= eff-vw 640.0)
        (let* ((dl-run (egaf-get app :data-sync-running nil))
               (dl-prog (egaf-get app :data-sync-progress))
               (dl-pct (and dl-run dl-prog
                            (min 100 (max 0 (or (plist-get dl-prog :pct) 0)))))
               (sync-st (egaf-get app :data-sync-status))
               (dbs (egaf-get app :db-stats))
               (needs-sync (plist-get sync-st :needs_sync))
               (miss-d (or (plist-get sync-st :missing_trade_days) 0))
               (last-ymd (or (plist-get sync-st :last_sync_date)
                             (plist-get dbs :last_sync_date)
                             (plist-get dbs :coverage_to) ""))
               (short-ymd (if (>= (length last-ymd) 10)
                              (substring last-ymd 5 10)
                            ""))
               (dl-lbl (cond (dl-run
                              (if (numberp dl-pct)
                                  (format "↓同步中 %d%%" dl-pct)
                                "↓数据同步中"))
                             (needs-sync
                              (if (> miss-d 0)
                                  (format "↓盘后待补(%d日)" miss-d)
                                "↓盘后待同步"))
                             ((not (string-empty-p short-ymd))
                              (format "盘后✓%s" short-ymd))
                             (t "盘后数据")))
               (dl-col (cond (dl-run (egaf-style-get st :accent))
                             (needs-sync (egaf-style-get st :warning))
                             ((not (string-empty-p short-ymd))
                              (egaf-style-get st :text-secondary))
                             (t (egaf-style-get st :text-muted)))))
          (list
           (egaf-market-ui--meta-sep st 9.5)
           (egaf-box
            :id 'mkt-sb-data-btn
            :height 20.0 :padding '(0 5) :radius 3.5
            :align 'center :justify 'center :cursor 'hand
            :hover (list :bg (egaf-style-get st :surface-hover))
            :tooltip "打开盘后数据下载与维护中心 (快捷键 b)"
            :on-click (lambda (_e) (egaf-market-ui-open-data-download app))
            (egaf-text dl-lbl :size 10.0 :font nfont
                       :weight (if (or dl-run needs-sync) 'medium 'normal)
                       :color dl-col :ellipsis nil)))))
      (when (>= eff-vw 540.0)
        (egaf-market-ui--meta-sep st 9.5))
      (let* ((paused (egaf-get app :paused nil))
             (st-txt (cond (sim-p (format "仿真流 %s" updated))
                           (paused (format "已暂停 %s" updated))
                           (t (format "%s %s" mode-tag updated))))
             (st-col (cond ((or sim-p paused) (egaf-style-get st :warning))
                           (t (egaf-style-get st :text-muted)))))
        (egaf-box
         :id 'mkt-sb-stream-btn
         :height 20.0 :padding '(0 4) :radius 3.5
         :align 'center :justify 'center :cursor 'hand
         :hover (list :bg (egaf-style-get st :surface-hover))
         :tooltip "左键行情源体检 · 右键通道与撮合演练"
         :on-click (lambda (_e) (egaf-market-ui-open-env-check app))
         :on-context-menu
         (lambda (ev)
           (egaf-ui-popup-menu
            app ev
            (append
             `(("盘后数据下载与本地维护中心… (b)"
                ,(lambda (_e) (egaf-market-ui-open-data-download app)))
               ("运行环境与多源行情延迟体检…"
                ,(lambda (_e) (egaf-market-ui-open-env-check app)))
               separator)
             (if (egaf-untracked (egaf-get app :live-simulating))
                 `(("■ 停止撮合仿真并恢复实盘流"
                    ,(lambda (_e) (egaf-market-api-stop-simulation app))
                    :icon close))
               `((,(if (egaf-untracked (egaf-get app :paused))
                       "▶ 恢复实时行情流 (SPC)"
                     "⏸ 暂停实时行情流 (SPC)")
                  ,(lambda (_e)
                     (egaf-market-api-set-paused
                      app (not (egaf-untracked (egaf-get app :paused))))))
                 ("▶ 开启盘中高频撮合仿真演练 (12Hz)"
                  ,(lambda (_e) (egaf-market-api-simulate-stream app 200 80 6))))))))
         (egaf-text st-txt :size 10.5 :font nfont :color st-col :ellipsis nil))))))

(egaf-defcomponent egaf-market-chart-ribbon (&key sym period adj intra-p ndraw)
  "Single-row period tabs on left & clearly separated chart action tools on right."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (clayout (or (egaf-get app :chart-layout) '1x1))
         (cfg-periods (or (egaf-get app :chart-periods)
                          egaf-market-api-default-chart-periods))
         (ov-owner (egaf-get app :overlays-owner))
         (ov-ok (or (null ov-owner) (equal ov-owner sym)))
         (ovls (and ov-ok (egaf-get app :overlays)))
         (ovl-cnt (length ovls))
         (ovl-sym (and ov-ok
                       (or (plist-get (car ovls) :symbol)
                           (egaf-get app :overlay-symbol))))
         (ovl-kl (and ov-ok
                      (or (plist-get (car ovls) :kline)
                          (egaf-get app :overlay-kline))))
         (ovl-nm (and ov-ok
                      (or (plist-get (car ovls) :label)
                          (egaf-get app :overlay-label)
                          (plist-get ovl-kl :name)
                          (plist-get (plist-get ovl-kl :quote) :name)
                          ovl-sym)))
         (ovl-chip-lbl
          (cond ((>= ovl-cnt 2) (format "对比(%d):%s+%d ▾" ovl-cnt ovl-nm (1- ovl-cnt)))
                ((or (= ovl-cnt 1) ovl-sym) (format "对比:%s ▾" ovl-nm))
                (t "+对比")))
         (ruler-on (or (egaf-get app :ruler-active)
                       (integerp (egaf-get app :ruler-a))))
         (dtool (egaf-get app :draw-tool nil))
         (show-cyq (egaf-get app :show-cyq nil))
         (bt-open (egaf-get app :backtest-open nil))
         (hist-d (and (equal period "1d") (egaf-get app :intraday-date)))
         (kl-date (and (equal period "1d")
                       (let* ((kl (egaf-get app :kline))
                              (d (or (plist-get kl :date)
                                     (plist-get (car (last (plist-get kl :bars))) :full_time)
                                     "")))
                         (and (stringp d) (>= (length d) 10)
                              (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}" d)
                              (substring d 0 10)))))
         (disp-1d-date (or hist-d kl-date (egaf-market-api--expected-trade-date sym)))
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
     ;; Left Zone: User-Configurable Timeframe Tabs + Folded `更多 ▾' + Period Manager (`egaf-market-chart-periods')
     (let* ((all-p-codes (mapcar #'car egaf-market-api-period-labels))
            (folded-codes (cl-remove-if (lambda (c) (member c cfg-periods))
                                        all-p-codes))
            (folded-act (and (member period folded-codes)
                             (or (cdr (assoc period egaf-market-api-period-labels))
                                 period))))
       (egaf-hstack :gap 1.5 :row-gap 2.0 :wrap t :align 'center
         (append
          (mapcar
           (lambda (pcode)
             (let ((lbl (or (cdr (assoc pcode egaf-market-api-period-labels)) pcode)))
               (egaf-market-ui--period-tab
                lbl :key (format "tf-%s" pcode) :id (intern (format "mkt-tf-%s" pcode))
                :st st :active (equal period pcode)
                :height 23.0 :pad-x 5.5 :font-size 10.5 :font nfont
                :on-click (lambda (_e)
                            (let ((cur-sym (or (egaf-untracked (egaf-get app :selected-symbol)) sym))
                                  (cur-adj (or (egaf-untracked (egaf-get app :adj)) adj)))
                              (egaf-market-api-select-symbol app cur-sym pcode cur-adj))))))
           cfg-periods)
          (when folded-codes
            (list
             (egaf-market-ui--period-tab
              (if folded-act (format "%s ▾" folded-act) "更多 ▾")
              :key "tf-more" :id 'mkt-tf-more
              :st st :active (not (null folded-act))
              :height 23.0 :pad-x 6.0 :font-size 10.3 :font nfont
              :on-click
              (lambda (ev)
                (egaf-ui-popup-menu
                 app ev
                 (append
                  (mapcar
                   (lambda (fc)
                     (let ((flbl (or (cdr (assoc fc egaf-market-api-period-labels)) fc)))
                       (list (if (equal period fc) (format "✓ %s" flbl) flbl)
                             (lambda (_e)
                               (let ((cur-sym (or (egaf-untracked (egaf-get app :selected-symbol)) sym))
                                     (cur-adj (or (egaf-untracked (egaf-get app :adj)) adj)))
                                 (egaf-market-api-select-symbol app cur-sym fc cur-adj))))))
                   folded-codes)
                  `(separator
                    ("自定义周期顺序与直显范围…"
                     ,(lambda (_e) (egaf-market-ui-open-period-manager app))
                     :icon sliders))))))))
          (list
           (egaf-box :key "tf-mgr" :id 'mkt-tf-manage-btn
                     :width 22.0 :height 22.0 :radius 4.0 :flex-shrink 0.0
                     :align 'center :justify 'center :cursor 'hand
                     :hover (list :bg (egaf-style-get st :surface-hover))
                     :tooltip "自定义 K 线周期栏直显范围与拖拽排序"
                     :on-click (lambda (_e) (egaf-market-ui-open-period-manager app))
             (egaf-icon 'sliders :size 11.0
                        :color (egaf-style-get st :text-muted)))))))
     (egaf-spacer)
     ;; Right Zone: Historical Intraday Switcher / Call Auction / Price Adjustment + Chart Action Tools
     (egaf-hstack :gap 3.0 :row-gap 3.0 :wrap t :align 'center
       (when (and (equal period "1d") (eq clayout '1x1))
         (egaf-hstack :id 'mkt-intra-date-bar :gap 2.0 :align 'center
           (egaf-market-ui--chip
            "‹" :id 'mkt-intra-prev-day :st st
            :height 21.0 :pad-x 5.5 :radius 4.0 :font-size 10.5 :font nfont
            :tooltip "切换到前一个交易日历史分时 (快捷键 ,)"
            :on-click (lambda (_e) (egaf-market-api-step-intraday-date app -1)))
           (egaf-market-ui--chip
            (if hist-d
                (format "历史 %s ▾" hist-d)
              (format "%s ▾" (or disp-1d-date "当日分时")))
            :id 'mkt-intra-date-menu :st st
            :active (not (null hist-d))
            :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0 :font nfont
            :tooltip "切换任意历史交易日分时走势（本地已缓存分钟线毫秒级直出）"
            :on-click
            (lambda (ev)
              (let* ((live-sym (or (egaf-untracked (egaf-get app :selected-symbol)) sym))
                     (dinfo (egaf-market-api-list-intraday-dates app live-sym))
                     (all-dates (plist-get dinfo :dates))
                     (local-set (plist-get dinfo :local-dates))
                     (latest-d (or (plist-get dinfo :latest) disp-1d-date))
                     (hist-cands (seq-take (cdr (reverse all-dates)) 14)))
                (egaf-ui-popup-menu
                 app ev
                 (append
                  (list
                   (list (format "%s最新交易日分时 (%s)"
                                 (if (null hist-d) "✓ " "  ")
                                 (or latest-d "最新"))
                         (lambda (_e) (egaf-market-api-set-intraday-date app nil))))
                  (when hist-cands
                    (cons
                     'separator
                     (cl-loop
                      for d in hist-cands
                      for idx from 0
                      for tag = (cond ((= idx 0) "昨日")
                                      ((= idx 1) "前日")
                                      (t nil))
                      for loc-p = (member d local-set)
                      collect
                      (let ((target-d d))
                        (list (format "%s%s%s%s"
                                      (if (equal hist-d target-d) "✓ " "  ")
                                      target-d
                                      (if tag (format " (%s)" tag) "")
                                      (if loc-p " · 本地秒开" ""))
                              (lambda (_e)
                                (egaf-market-api-set-intraday-date app target-d)))))))
                  `(separator
                    ("输入任意历史交易日 (YYYY-MM-DD)…"
                     ,(lambda (_e)
                        (egaf-call-with-minibuffer
                         app
                         (lambda ()
                           (let ((inp (ignore-errors
                                        (read-string "查看历史分时日期 (YYYY-MM-DD，留空回最新): "
                                                     (or hist-d "")))))
                             (when (stringp inp)
                               (let ((tr (string-trim inp)))
                                 (if (string-empty-p tr)
                                     (egaf-market-api-set-intraday-date app nil)
                                   (if (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'" tr)
                                       (egaf-market-api-set-intraday-date app tr)
                                     (egaf-ui-notify app "日期格式应为 YYYY-MM-DD，例如 2026-12-30"
                                                     :variant 'warning :placement 'top-center)))))))))
                    ("独立弹窗打开历史分时回溯…"
                     ,(lambda (_e)
                        (egaf-market-ui-open-hist-intraday-modal
                         app live-sym (or hist-d disp-1d-date latest-d)))))))))))
           (egaf-market-ui--chip
            "›" :id 'mkt-intra-next-day :st st
            :height 21.0 :pad-x 5.5 :radius 4.0 :font-size 10.5 :font nfont
            :tooltip (if hist-d
                         "切换到后一个交易日分时 (快捷键 .)"
                       "当前已是最新交易日分时")
            :on-click (lambda (_e)
                        (when hist-d
                          (egaf-market-api-step-intraday-date app 1))))
           (when hist-d
             (egaf-market-ui--chip
              "回最新" :id 'mkt-intra-reset-day :st st
              :active t
              :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0
              :tooltip "退出历史分时，回到最新交易日分时 (快捷键 0 或 ESC)"
              :on-click (lambda (_e) (egaf-market-api-set-intraday-date app nil))))))
       (when (and (equal period "1d") (eq clayout '1x1))
         (egaf-market-ui--meta-sep st 10.5))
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
       (when (and intra-p (egaf-market-api-us-prepost-capable-p sym period))
         (let ((pp-on (egaf-market-api-want-us-prepost-p app sym period)))
           (egaf-market-ui--chip
            "盘前盘后" :id 'mkt-btn-us-prepost :st st
            :active pp-on
            :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0
            :tooltip "展开 / 折叠美股 04:00~20:00 ET 盘前与盘后全时段分时曲线"
            :on-click
            (lambda (_e)
              (let ((nxt (not (egaf-untracked (egaf-get app :show-us-prepost nil)))))
                (egaf-set app :show-us-prepost nxt)
                (egaf-market-api-save-settings app)
                (egaf-market-api-select-symbol app sym period adj t)
                (egaf-ui-notify
                 app (if nxt
                         "已展开美股 04:00~20:00 ET 盘前盘后走势"
                       "已切换为美股 09:30~16:00 常规时段分时")
                 :variant 'info :duration 1.6 :placement 'top-center))))))
       (when (and intra-p (egaf-market-api-us-prepost-capable-p sym period))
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
       (egaf-hstack :gap 2.5 :row-gap 2.5 :wrap t :align 'center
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
         (when (eq clayout '1x1)
           (egaf-market-ui--chip
            ovl-chip-lbl
            :id 'mkt-btn-overlay :st st
            :active (not (null ovl-sym))
            :height 21.0 :pad-x 6.5 :radius 4.0 :font-size 10.0
            :tooltip "多标的叠加对比：左键勾选/增删多条行业指数、大盘或同行个股曲线 · 右键一键清空"
            :on-context-menu
            (lambda (ev)
              (egaf-stop-propagation ev)
              (when (or ovls ovl-sym)
                (egaf-market-api-load-overlay app nil)))
            :on-click
            (lambda (ev)
              (let ((live-sym (or (egaf-untracked (egaf-get app :selected-symbol)) sym)))
                (egaf-ui-popup-menu
                 app ev
                 (append
                  (egaf-market-ui-build-overlay-menu-items app live-sym)
                  `(separator
                    ("⊞ 打开 2~4 只多股同屏深度 PK…"
                     ,(lambda (_e)
                        (egaf-set app :f9-mode 'pk)
                        (egaf-market-ui-switch-tab app 'f9)
                        (egaf-market-api-load-pk app))))))))))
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
       (egaf-ui-icon-button
        'close :id 'mkt-bt-close :size 20.0 :radius 4.0 :variant 'ghost :style st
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
          (let* ((ov-owner (egaf-get app :overlays-owner))
                 (ov-ok (or (null ov-owner) (equal ov-owner sym)))
                 (ovls (and ov-ok (egaf-get app :overlays)))
                 (ovl-kl (and ov-ok (egaf-get app :overlay-kline)))
                 (chart-overlays
                  (delq nil
                        (mapcar (lambda (o)
                                  (let* ((okl (plist-get o :kline))
                                         (obars (plist-get okl :bars)))
                                    (when (consp obars)
                                      (list :symbol (plist-get o :symbol)
                                            :label (or (plist-get o :label)
                                                       (plist-get okl :name)
                                                       (plist-get (plist-get okl :quote) :name)
                                                       (plist-get o :symbol))
                                            :color (plist-get o :color)
                                            :prev-close (or (plist-get okl :prev_close)
                                                            (plist-get (plist-get okl :quote) :prev_close))
                                            :bars obars))))
                                ovls))))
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
             :overlays chart-overlays
             :overlay-align (egaf-get app :overlay-align 'locked)
             :overlay-anchor-day (and ov-ok (egaf-get app :overlay-anchor-day))
             :overlay-bars (and ov-ok (plist-get ovl-kl :bars))
             :overlay-name (and ov-ok
                                (or (egaf-get app :overlay-label)
                                    (plist-get ovl-kl :name)
                                    (plist-get (plist-get ovl-kl :quote) :name)
                                    (egaf-get app :overlay-symbol)))
             :ruler-a (egaf-get app :ruler-a)
             :ruler-b (egaf-get app :ruler-b)
             :bars (plist-get kl :bars)
             :up-color up-col
             :down-color dn-col
             :decimals (plist-get q :decimals))))))))

(defun egaf-market-ui--render-terminal-tab (app st vw &optional vh)
  "Render responsive `看盘' cockpit powered by `egaf-ui-dock-layout'.
Supports Watchlist docked on `'left' (default), `'bottom' (Tongdaxin `上图下表'),
or `'maximized' (fullscreen 18-column Tongdaxin quote grid), and guarantees a
readable minimum chart stage height across all window heights and HiDPI scales."
  (let* ((watch-open (egaf-get app :watch-open t))
         (watch-max (egaf-get app :watch-maximized nil))
         (watch-dock (egaf-get app :watch-dock 'left))
         (watch-bottom-p (and watch-open (not watch-max) (eq watch-dock 'bottom)))
         (f5-open (egaf-get app :f5-dock-open t))
         (f5-side-p (and f5-open (>= vw 1020.0)))
         (f5-bottom-p (and f5-open (< vw 1020.0)))
         (custom-f5-w (egaf-get app :f5-custom-w nil))
         (f5-w (if (and (numberp custom-f5-w) (> custom-f5-w 0))
                   (min 460.0 (max 228.0 (float custom-f5-w)))
                 (if (and (eq (egaf-get app :f5-sub) 'ai)
                          (egaf-get app :ai-wide nil))
                     352.0
                   264.0)))
         (rem-w (- vw (if f5-side-p f5-w 0.0)))
         (horiz-watch-p (and watch-open (not watch-max) (not watch-bottom-p) (>= vw 740.0)))
         (custom-watch-w (egaf-get app :watch-custom-w nil))
         (watch-max-w (min 440.0 (max 260.0 (* rem-w 0.44))))
         (watch-w (if horiz-watch-p
                      (if (and (numberp custom-watch-w) (> custom-watch-w 0))
                          (min watch-max-w (max 200.0 (float custom-watch-w)))
                        (if (>= vw 1020.0)
                            (min 270.0 (max 258.0 (round (* rem-w 0.244))))
                          244.0))
                    rem-w))
         (chart-w (if horiz-watch-p (- rem-w watch-w) rem-w))
         (chrome-h (if (< vw 1060.0) 128.0 88.0))
         (body-h (max 160.0 (- (float (or vh 820.0)) chrome-h)))
         (intra-p (member (or (egaf-get app :period) "1D") '("1d" "5d")))
         (min-chart-h (if intra-p 276.0 318.0))
         (guard-chart
          (lambda (cnode)
            (if (< body-h min-chart-h)
                (egaf-scroll :key 'term-cscroll :id 'mkt-term-short-scroll
                             :scroll-id 'mkt-term-short-scroll
                             :width 'fill :flex 1.0
                  (egaf-box :key 'term-cscroll-box :width 'fill
                            :height min-chart-h :flex-shrink 0.0
                    cnode))
              cnode)))
         (stack-vertical
          (lambda (cnode bnode split-key split-id base-ratio)
            (if (>= body-h (+ min-chart-h 176.0))
                (egaf-ui-split-pane
                 cnode bnode
                 :key split-key :id split-id
                 :ratio (min 0.72 (max base-ratio (/ min-chart-h body-h)))
                 :orientation 'vertical)
              (egaf-scroll :key split-key :id split-id
                           :scroll-id 'mkt-term-short-scroll
                           :width 'fill :flex 1.0
                (egaf-vstack :width 'fill :gap 0.0
                  (egaf-box :key 'term-short-chart :width 'fill
                            :height (max min-chart-h (round (* body-h 0.88)))
                            :flex-shrink 0.0
                            :border-bottom (list 1.0 (egaf-style-get st :border))
                    cnode)
                  (egaf-box :key 'term-short-bottom :width 'fill
                            :height 256.0 :flex-shrink 0.0
                    bnode)))))))
    (cond
     ;; 0. Fullscreen 18-Column Tongdaxin Watchlist Grid (`⤢' or `Z')
     (watch-max
      (egaf-ui-dock-layout
       (egaf-box :width 'fill :height 'fill)
       :key 'term-dock-max :id 'mkt-term-split
       :layout '(:watch maximized)
       :panels (list (list :id 'watch :slot 'maximized
                           :node (egaf-market-watchlist-pane
                                  :key 'watch-full-comp :watch-w vw :mode 'fullscreen)))))
     ;; 1. Desktop Wide (`vw >= 1020dp'): Declarative `egaf-ui-dock-layout'
     ;;    Watchlist docks on `'left' (`246..260dp', resizable when `'bottom'!) or `'bottom' (`上图下表'!)
     ((>= vw 1020.0)
      (let ((w-slot (cond ((not watch-open) 'hidden)
                          (watch-bottom-p 'bottom)
                          (t 'left)))
            (f5-slot (if f5-side-p 'right 'hidden)))
        (egaf-ui-dock-layout
         (funcall guard-chart (egaf-market-ui--render-chart-stage app st chart-w))
         :key 'term-dock-wide :id 'mkt-term-split
         :bottom-ratio (min 0.42 (max 0.28 (- 1.0 (max 0.58 (/ min-chart-h body-h)))))
         :layout (list :watch w-slot :f5 f5-slot)
         :panels
         (list (list :id 'watch :slot w-slot
                     :width (unless watch-bottom-p watch-w)
                     :min-width 200.0
                     :max-width watch-max-w
                     :resizable (or watch-bottom-p horiz-watch-p)
                     :on-width-change
                     (unless watch-bottom-p
                       (lambda (nw)
                         (egaf-set app :watch-custom-w (round nw))))
                     :node (egaf-market-watchlist-pane
                            :key (if watch-bottom-p 'watch-bot-comp 'watch-comp)
                            :watch-w (if watch-bottom-p rem-w watch-w)
                            :mode (if watch-bottom-p 'bottom 'sidebar)))
               (list :id 'f5 :slot f5-slot
                     :width f5-w
                     :min-width 228.0
                     :max-width 460.0
                     :resizable f5-side-p
                     :on-width-change
                     (when f5-side-p
                       (lambda (nw)
                         (egaf-set app :f5-custom-w (round nw))))
                     :node (egaf-market-f5-pane :key 'f5-dock-comp :dock-w f5-w))))))
     ;; 2. Medium-Narrow (`740dp <= vw < 1020dp'):
     ;;    Supports either Left Watchlist (`236dp') or Bottom Watchlist (`上图下表')!
     ((>= vw 740.0)
      (cond
       (watch-bottom-p
        (funcall stack-vertical
                 (egaf-market-ui--render-chart-stage app st vw)
                 (egaf-market-watchlist-pane :key 'watch-bot-med :watch-w vw :mode 'bottom)
                 'term-wbot-vsplit 'mkt-term-split 0.58))
       (t
        (let ((main-col
               (if f5-bottom-p
                   (funcall stack-vertical
                            (egaf-market-ui--render-chart-stage app st chart-w)
                            (egaf-market-f5-pane :key 'f5-bottom-comp :in-bottom t)
                            'term-f5-vsplit 'mkt-term-f5-vsplit 0.58)
                 (funcall guard-chart (egaf-market-ui--render-chart-stage app st chart-w)))))
          (if watch-open
              (egaf-hstack :key 'term-med :id 'mkt-term-split
                           :width 'fill :height 'fill :flex 1.0
                (egaf-box :key 'term-watch-dock :width watch-w :height 'fill :flex-shrink 0.0
                          :border-right (list 1.0 (egaf-style-get st :border))
                  (egaf-market-watchlist-pane :key 'watch-comp :watch-w watch-w :mode 'sidebar))
                main-col)
            main-col)))))
     ;; 3. Compact Narrow (`vw < 740dp', Eastmoney App Style):
     ;;    Full-Width Chart on Top | Inline Bottom Deck (`自选' <-> `五档 / 盘口 / AI', 0 popups!)
     ((not (or watch-open f5-open))
      (funcall guard-chart (egaf-market-ui--render-chart-stage app st vw)))
     (t
      (let* ((nb-mode (cond ((not watch-open) 'f5)
                            ((not f5-open) 'watch)
                            (t (egaf-get app :narrow-bottom-tab 'watch))))
             (both-p (and watch-open f5-open))
             (bottom-deck
              (if (not both-p)
                  (if (eq nb-mode 'f5)
                      (egaf-market-f5-pane :key 'f5-bottom-comp :in-bottom t)
                    (egaf-market-watchlist-pane :key 'watch-comp-v :watch-w vw :mode 'sidebar))
                (egaf-vstack :key 'narrow-bdeck :id 'mkt-narrow-bottom-deck
                             :width 'fill :height 'fill :flex 1.0 :overflow 'hidden
                  (egaf-hstack :id 'mkt-narrow-deck-bar
                               :width 'fill :height 27.0 :padding '(0 8) :gap 5.0 :align 'center
                               :bg (egaf-style-get st :bg-subtle)
                               :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                    (egaf-market-ui--chip
                     "自选" :id 'mkt-nbot-watch :st st :active (eq nb-mode 'watch)
                     :height 20.0 :pad-x 8.0 :radius 3.5 :font-size 10.0
                     :on-click (lambda (_e) (egaf-set app :narrow-bottom-tab 'watch)))
                    (egaf-market-ui--chip
                     "五档" :id 'mkt-nbot-f5 :st st
                     :active (and (eq nb-mode 'f5) (eq (egaf-get app :f5-sub 'orderbook) 'orderbook))
                     :height 20.0 :pad-x 8.0 :radius 3.5 :font-size 10.0
                     :on-click (lambda (_e)
                                 (egaf-batch
                                   (egaf-set app :narrow-bottom-tab 'f5)
                                   (egaf-set app :f5-sub 'orderbook))))
                    (egaf-market-ui--chip
                     "盘口" :id 'mkt-nbot-brief :st st
                     :active (and (eq nb-mode 'f5) (eq (egaf-get app :f5-sub 'orderbook) 'brief))
                     :height 20.0 :pad-x 8.0 :radius 3.5 :font-size 10.0
                     :on-click (lambda (_e)
                                 (egaf-batch
                                   (egaf-set app :narrow-bottom-tab 'f5)
                                   (egaf-set app :f5-sub 'brief))
                                 (egaf-market-api-load-stock-brief
                                  app (egaf-untracked (egaf-get app :selected-symbol)))))
                    (egaf-market-ui--chip
                     "AI" :id 'mkt-nbot-ai :st st
                     :active (and (eq nb-mode 'f5) (eq (egaf-get app :f5-sub 'orderbook) 'ai))
                     :height 20.0 :pad-x 8.0 :radius 3.5 :font-size 10.0
                     :on-click (lambda (_e)
                                 (egaf-batch
                                   (egaf-set app :narrow-bottom-tab 'f5)
                                   (egaf-set app :f5-sub 'ai))
                                 (when (null (egaf-untracked (egaf-get app :ai-status)))
                                   (egaf-market-api-ai-refresh-status app))))
                    (egaf-spacer)
                    (egaf-box :height 20.0 :padding '(0 5) :radius 3.0 :cursor 'hand
                              :align 'center :justify 'center
                              :hover (list :bg (egaf-style-get st :surface-hover))
                              :on-click (lambda (_e) (egaf-market-ui-expand-to-f9 app 'profile))
                      (egaf-text "F9基本面›" :size 9.5 :color (egaf-style-get st :accent))))
                  (if (eq nb-mode 'f5)
                      (egaf-market-f5-pane :key 'f5-bottom-comp :in-bottom t)
                    (egaf-market-watchlist-pane :key 'watch-comp-v :watch-w vw :mode 'sidebar))))))
        (funcall stack-vertical
                 (egaf-market-ui--render-chart-stage app st vw)
                 bottom-deck
                 'term-vsplit 'mkt-term-split 0.54))))))


(provide 'egaf-market-ui-terminal)
;;; egaf-market-ui-terminal.el ends here
