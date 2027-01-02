;;; egaf-market-ui-portfolio.el --- Real broker holdings portfolio center & isolated paper trading desk -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal UI module for `egaf-market': Real broker holdings portfolio center & isolated paper trading desk.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egaf-market-api)
(require 'egaf-market-ui-core)
(require 'egaf-market-ui-ai)
(require 'egaf-market-ui-modals)

(declare-function egaf-market-dom-format-plan "egaf-market-dom" (row idx))
(declare-function egaf-market-dom-commit-plans "egaf-market-dom" (app diff &optional rollback))
(declare-function egaf-market-dom-format-real-holding "egaf-market-dom" (row idx))
(declare-function egaf-market-dom-commit-real-holdings "egaf-market-dom" (app diff &optional rollback))

;;;; Workspace 6 (`paper'): Isolated Paper Trading, Plans & Portfolio Ledger

(defun egaf-market-ui--ticket-lot-size (sym)
  "Return board lot step and minimum buy quantity `(LOT . MIN)' for SYM."
  (let ((s (or sym "")))
    (cond
     ((string-match-p "\\`sh688[0-9]\\{3\\}\\'" s) (cons 1 200))
     ((string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" s) (cons 100 100))
     ((string-match-p "\\`hk[0-9]\\{5\\}\\'" s) (cons 100 100))
     (t (cons 1 1)))))

(defun egaf-market-ui--estimate-ticket-fee (sym side notional)
  "Estimate commission, transfer fee, and stamp duty for SYM, SIDE, NOTIONAL."
  (let* ((s (or sym ""))
         (n (max 0.0 (float (or notional 0.0))))
         (sell-p (eq side 'short))
         (cn-etf (string-match-p "\\`\\(sh51\\|sh56\\|sh58\\|sz15\\|sz16\\)" s))
         (cn-eq (and (not cn-etf)
                     (string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" s)))
         (hk-eq (string-match-p "\\`hk[0-9]\\{5\\}\\'" s)))
    (cond
     ((<= n 0.0) 0.0)
     (cn-eq (+ (max 5.0 (* n 0.00025))
               (* n 0.00001)
               (if sell-p (* n 0.0005) 0.0)))
     (cn-etf (max 5.0 (* n 0.00025)))
     (hk-eq (+ (max 15.0 (* n 0.0003)) (if sell-p (* n 0.001) 0.0)))
     (t (max 1.0 (* n 0.0002))))))

(defun egaf-market-ui--render-order-ticket (app st &optional in-drawer)
  "Render Buy/Sell order & conditional plan ticket inside isolated `模拟盘'."
  (let* ((sym (or (egaf-get app :ticket-symbol) (egaf-get app :selected-symbol) "sh601899"))
         (nfont (egaf-market-ui--num-font st))
         (kl (egaf-get app :kline))
         (live-q (egaf-get app :live-quote))
         (live-f5 (egaf-get app :live-f5))
         (pf (egaf-get app :portfolio))
         (cash (float (or (plist-get pf :cash) 1000000.0)))
         (q (cond ((and live-q (equal sym (plist-get live-q :symbol))) live-q)
                  ((equal sym (plist-get kl :symbol)) (plist-get kl :quote))
                  (t nil)))
         (f5 (if (and live-f5 (equal sym (plist-get live-f5 :symbol)))
                 live-f5
               (and (equal sym (plist-get kl :symbol)) (plist-get kl :f5))))
         (side (egaf-get app :ticket-side 'long))
         (kind (egaf-get app :ticket-kind 'paper))
         (px-str (or (egaf-get app :ticket-price) ""))
         (qty-str (or (egaf-get app :ticket-qty) "100"))
         (stop-str (or (egaf-get app :ticket-stop) ""))
         (tgt-str (or (egaf-get app :ticket-target) ""))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (side-col (if (eq side 'short) dn-col up-col))
         (last-px (or (plist-get q :last) 0.0))
         (dec (egaf-market-ui--price-decimals last-px (plist-get q :decimals)))
         (bid-px (or (plist-get (car (plist-get f5 :bids)) :price)
                     (plist-get q :bid) last-px))
         (ask-px (or (plist-get (car (last (plist-get f5 :asks))) :price)
                     (plist-get q :ask) last-px))
         (eff-px (let ((n (string-to-number px-str)))
                   (if (> n 0) n last-px)))
         (qty-n (max 0.0 (string-to-number qty-str)))
         (stop-n (string-to-number stop-str))
         (tgt-n (string-to-number tgt-str))
         (lot-info (egaf-market-ui--ticket-lot-size sym))
         (lot-step (car lot-info))
         (lot-min (cdr lot-info))
         (notional (* eff-px qty-n))
         (est-fee (egaf-market-ui--estimate-ticket-fee sym side notional))
         (risk-amt (when (and (> stop-n 0) (> eff-px 0) (> qty-n 0))
                     (* (- stop-n eff-px) qty-n (if (eq side 'short) -1.0 1.0))))
         (reward-amt (when (and (> tgt-n 0) (> eff-px 0) (> qty-n 0))
                       (* (- tgt-n eff-px) qty-n (if (eq side 'short) -1.0 1.0))))
         (rr-ratio (when (and risk-amt (< risk-amt -0.01) reward-amt (> reward-amt 0))
                     (/ reward-amt (abs risk-amt)))))
    (egaf-scroll
     :key (if in-drawer 'ticket-drawer-scroll 'ticket-dock-scroll)
     :scroll-id (if in-drawer 'mkt-ticket-dscroll 'mkt-ticket-scroll)
     :width (if in-drawer 'fill 268.0) :height 'fill
     :bg (egaf-style-get st :surface)
     :border-right (unless in-drawer (list 1.0 (egaf-style-get st :border)))
     (egaf-vstack :width 'fill :padding '(10 12) :gap 8.0
       (egaf-hstack :width 'fill :justify 'between :align 'center
         (egaf-hstack :gap 6.0 :align 'center
           (egaf-text (egaf-market-ui--short-code sym)
                      :size 12.0 :weight 'bold :font nfont :color (egaf-style-get st :text))
           (egaf-text (or (plist-get q :name) "")
                      :size 11.5 :color (egaf-style-get st :text-secondary) :ellipsis t))
         (egaf-ui-button "通道" :id 'mkt-btn-broker :variant 'ghost :size 'xs
                      :on-click (lambda (_e)
                                  (when (fboundp 'egaf-market-configure-broker)
                                    (call-interactively #'egaf-market-configure-broker)))))
       (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 4.0 :width 'fill
         (egaf-box :id 'mkt-side-long :height 28.0 :radius 3.0 :cursor 'hand
                   :align 'center :justify 'center
                   :bg (if (eq side 'long) up-col (egaf-style-get st :surface-2))
                   :border (list 1.0 (if (eq side 'long) up-col (egaf-style-get st :border)))
                   :on-click (lambda (_e) (egaf-set app :ticket-side 'long))
           (egaf-text "买入 / 做多" :size 11.5 :weight 'bold
                      :color (if (eq side 'long) "#ffffff" (egaf-style-get st :text-secondary))))
         (egaf-box :id 'mkt-side-short :height 28.0 :radius 3.0 :cursor 'hand
                   :align 'center :justify 'center
                   :bg (if (eq side 'short) dn-col (egaf-style-get st :surface-2))
                   :border (list 1.0 (if (eq side 'short) dn-col (egaf-style-get st :border)))
                   :on-click (lambda (_e) (egaf-set app :ticket-side 'short))
           (egaf-text "卖出 / 做空" :size 11.5 :weight 'bold
                      :color (if (eq side 'short) "#ffffff" (egaf-style-get st :text-secondary)))))
       (egaf-ui-segmented '((paper "模拟") (plan "计划") (longport "长桥"))
                       :bind :ticket-kind :id 'mkt-ticket-kind :height 26.0 :item-width 68.0)
       (when (> last-px 0)
         (egaf-grid :cols '((:fr 1) (:fr 1) (:fr 1)) :gap 4.0 :width 'fill
           (egaf-box :id 'mkt-tk-bid :height 23.0 :radius 3.0 :cursor 'hand :align 'center :justify 'center
                     :bg (egaf-style-get st :bg-subtle)
                     :on-click (lambda (_e) (egaf-set app :ticket-price (egaf-market-ui--fmt-price bid-px dec)))
             (egaf-text (format "买 %s" (egaf-market-ui--fmt-price bid-px dec)) :size 10.0 :font nfont :color up-col))
           (egaf-box :id 'mkt-tk-last :height 23.0 :radius 3.0 :cursor 'hand :align 'center :justify 'center
                     :bg (egaf-style-get st :bg-subtle)
                     :on-click (lambda (_e) (egaf-set app :ticket-price (egaf-market-ui--fmt-price last-px dec)))
             (egaf-text (format "现 %s" (egaf-market-ui--fmt-price last-px dec)) :size 10.0 :font nfont :color (egaf-style-get st :text)))
           (egaf-box :id 'mkt-tk-ask :height 23.0 :radius 3.0 :cursor 'hand :align 'center :justify 'center
                     :bg (egaf-style-get st :bg-subtle)
                     :on-click (lambda (_e) (egaf-set app :ticket-price (egaf-market-ui--fmt-price ask-px dec)))
             (egaf-text (format "卖 %s" (egaf-market-ui--fmt-price ask-px dec)) :size 10.0 :font nfont :color dn-col))))
       (egaf-ui-input :label (if (eq kind 'plan) "触发价 Trigger" "委托价 Price (空=市价)")
                   :bind :ticket-price :id 'mkt-in-price :placeholder "市价最新")
       (egaf-ui-input :label (format "数量 Quantity (最小%d/步进%d)" lot-min lot-step)
                   :bind :ticket-qty :id 'mkt-in-qty :placeholder (number-to-string lot-min))
       (egaf-grid :cols '((:fr 1) (:fr 1) (:fr 1)) :gap 4.0 :width 'fill
         (mapcar
          (lambda (ratio-spec)
            (let* ((rk (nth 0 ratio-spec))
                   (rlbl (nth 1 ratio-spec))
                   (frac (nth 2 ratio-spec)))
              (egaf-box :id (intern (format "mkt-tk-pos-%s" rk))
                        :height 21.0 :radius 3.0 :cursor 'hand
                        :align 'center :justify 'center
                        :bg (egaf-style-get st :bg-subtle)
                        :hover (list :bg (egaf-style-get st :surface-hover))
                        :on-click
                        (lambda (_e)
                          (when (> eff-px 0.0)
                            (let* ((budget (* cash frac))
                                   (raw (floor (/ budget (* eff-px 1.001))))
                                   (aligned (* (floor (/ raw (max 1 lot-step))) (max 1 lot-step)))
                                   (final-q (max lot-min aligned)))
                              (egaf-set app :ticket-qty (number-to-string final-q)))))
                (egaf-text rlbl :size 10.0 :color (egaf-style-get st :text-secondary)))))
          '(("q1" "1/4仓" 0.25) ("q2" "1/2仓" 0.50) ("full" "全仓" 0.99))))
       (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 6.0 :width 'fill
         (egaf-ui-input :label "止损 Stop" :bind :ticket-stop :id 'mkt-in-stop :placeholder "选填")
         (egaf-ui-input :label "目标 Target" :bind :ticket-target :id 'mkt-in-target :placeholder "选填"))
       (let ((rpct (float (or (egaf-get app :ai-risk-pct) 1.0)))
             (eq-val (float (or (plist-get pf :equity) cash 1000000.0))))
         (egaf-box :id 'mkt-tk-risk-size :width 'fill :height 23.0 :radius 3.5 :cursor 'hand
                   :align 'center :justify 'center
                   :bg (egaf-style-get st :surface-2)
                   :border (list 1.0 (egaf-style-get st :border-subtle))
                   :hover (list :bg (egaf-style-get st :surface-hover))
                   :on-click
                   (lambda (_e)
                     (let* ((cur-stop (string-to-number
                                       (or (egaf-untracked (egaf-get app :ticket-stop)) "")))
                            (cur-px (let ((n (string-to-number
                                              (or (egaf-untracked (egaf-get app :ticket-price)) ""))))
                                      (if (> n 0) n last-px)))
                            (per-sh (abs (- cur-px cur-stop))))
                       (cond
                        ((<= cur-px 0)
                         (egaf-ui-notify app "当前标的暂无有效委托价，无法计算定仓股数"
                                         :variant 'warning :placement 'top-center))
                        ((or (<= cur-stop 0) (< per-sh 1e-4))
                         (egaf-ui-notify app "请先填写「止损 Stop」价位，再按单笔风控预算自动反推股数"
                                         :variant 'info :placement 'top-center))
                        (t
                         (let* ((budget-loss (* eq-val (/ rpct 100.0)))
                                (raw-q (floor (/ budget-loss per-sh)))
                                (cash-cap (floor (/ cash (* cur-px 1.001))))
                                (capped-q (min raw-q (max lot-min cash-cap)))
                                (aligned (* (floor (/ capped-q (max 1 lot-step))) (max 1 lot-step)))
                                (final-q (max lot-min aligned)))
                           (egaf-set app :ticket-qty (number-to-string final-q))
                           (egaf-ui-notify
                            app (format "✓ 已按 %.1f%% 风控预算以损定仓：%d 股 (触及止损预计亏损 %s)"
                                        rpct final-q
                                        (egaf-market-ui--fmt-money (* final-q per-sh)))
                            :variant 'success :duration 2.6 :placement 'top-center))))))
           (egaf-text (format "按 %.1f%% 权益风控以损定仓 (根据止损价反推股数)" rpct)
                      :size 10.0 :weight 'medium :color (egaf-style-get st :accent))))
       (egaf-ui-input :label "交易逻辑 Thesis" :bind :ticket-reason :id 'mkt-in-reason
                   :placeholder "突破 / 均线回踩 / 对冲")
       (egaf-vstack :width 'fill :padding '(7 9) :gap 4.0 :radius 3.0
                    :bg (egaf-style-get st :bg-subtle)
                    :border (list 1.0 (egaf-style-get st :border-subtle))
         (egaf-hstack :width 'fill :justify 'between
           (egaf-text "预估金额" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (if (> notional 0) (egaf-market-ui--fmt-money notional) "—")
                      :size 11.0 :font nfont :weight 'medium :color (egaf-style-get st :text)))
         (egaf-hstack :width 'fill :justify 'between
           (egaf-text "预估税费" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (if (> est-fee 0) (egaf-market-ui--fmt-money est-fee) "—")
                      :size 10.5 :font nfont :color (egaf-style-get st :text-secondary)))
         (egaf-hstack :width 'fill :justify 'between
           (egaf-text "止损风险" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (if risk-amt (egaf-market-ui--fmt-money risk-amt t) "未设止损")
                      :size 11.0 :font nfont
                      :color (if (and risk-amt (< risk-amt 0))
                                 (egaf-style-get st :warning)
                               (egaf-style-get st :text-muted))))
         (egaf-hstack :width 'fill :justify 'between
           (egaf-text "盈亏比 R:R" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (if rr-ratio (format "1 : %.2f R" rr-ratio) "—")
                      :size 11.0 :font nfont :weight 'bold
                      :color (if (and rr-ratio (>= rr-ratio 2.0))
                                 (egaf-style-get st :accent)
                               (egaf-style-get st :text-secondary)))))
       (egaf-box :id 'mkt-btn-submit-order :width 'fill :height 32.0 :radius 3.0
                 :cursor 'hand :align 'center :justify 'center :bg side-col
                 :on-click (lambda (_e) (egaf-market-ui-submit-order app))
         (egaf-text (format "%s %s"
                            (cond ((eq kind 'plan) "提交计划单")
                                  ((eq side 'short) "卖出下单")
                                  (t "买入下单"))
                            (egaf-market-ui--short-code sym))
                    :size 12.0 :weight 'bold :color "#ffffff"))))))

(egaf-defcomponent egaf-market-nav-chart (&key series up-color down-color (height 186.0) key)
  "Portfolio NAV curve vs normalized HS300/SP500 benchmarks with hover tooltip."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (hover-sig (egaf-use-signal :hover-x nil))
         (hover-x (egaf-value hover-sig))
         (pts (vconcat series))
         (n (length pts))
         (bg (egaf-style-get st :surface))
         (c-nav (egaf-style-get st :accent))
         (c-hs (egaf-color-legible "#f59e0b" bg 3.6))
         (c-sp (egaf-color-legible "#10b981" bg 3.6)))
    (egaf-vstack
     :key (or key 'real-nav-chart) :width 'fill :height height
     :bg bg :border (list 1.0 (egaf-style-get st :border)) :radius 4.0 :overflow 'hidden
     (egaf-hstack :width 'fill :height 26.0 :padding '(0 10) :align 'center :justify 'between
                  :bg (egaf-style-get st :bg-subtle)
                  :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
       (egaf-text "组合净值曲线 (NAV) vs 沪深300 / 标普500" :size 11.0 :weight 'bold
                  :color (egaf-style-get st :text))
       (egaf-hstack :gap 10.0 :align 'center
         (egaf-text "━ 实盘净值" :size 9.5 :font nfont :weight 'bold :color c-nav)
         (egaf-text "━ 沪深300" :size 9.5 :font nfont :color c-hs)
         (egaf-text "━ 标普500" :size 9.5 :font nfont :color c-sp)))
     (if (< n 2)
         (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
           (egaf-text "每日实盘估值快照将自动累计绘制净值与基准超额收益曲线 (需 ≥ 2 个交易日)"
                      :size 11.0 :color (egaf-style-get st :text-muted)))
       (egaf-vector
        :width 'fill :flex 1.0 :view-box 'pixel :cursor 'crosshair
        :on-pointer-move
        (lambda (ev)
          (let ((lx (plist-get ev :local-x)))
            (when (numberp lx) (egaf-set-value hover-sig (float lx)))))
        :on-hover
        (lambda (ev)
          (when (eq (plist-get ev :type) 'hover-leave)
            (egaf-set-value hover-sig nil)))
        :render
        (lambda (w h)
          (let* ((pl 42.0) (pr 14.0) (pt 12.0) (pb 22.0)
                 (pw (max 10.0 (- w pl pr)))
                 (ph (max 10.0 (- h pt pb)))
                 (base-hs (cl-loop for i from 0 below n
                                   for v = (plist-get (aref pts i) :bench_hs300)
                                   when (and (numberp v) (> v 0)) return (float v)))
                 (base-sp (cl-loop for i from 0 below n
                                   for v = (plist-get (aref pts i) :bench_sp500)
                                   when (and (numberp v) (> v 0)) return (float v)))
                 (vals (list 1.0))
                 (cmds nil))
            (dotimes (i n)
              (let* ((r (aref pts i))
                     (nv (float (or (plist-get r :nav) 1.0)))
                     (hs (plist-get r :bench_hs300))
                     (sp (plist-get r :bench_sp500)))
                (push nv vals)
                (when (and base-hs (numberp hs) (> hs 0)) (push (/ (float hs) base-hs) vals))
                (when (and base-sp (numberp sp) (> sp 0)) (push (/ (float sp) base-sp) vals))))
            (let* ((lo (apply #'min vals))
                   (hi (apply #'max vals))
                   (pad (max 0.015 (* 0.14 (- hi lo))))
                   (ylo (- lo pad))
                   (yhi (+ hi pad))
                   (yspan (max 1e-4 (- yhi ylo)))
                   (y-of (lambda (v) (+ pt (* ph (- 1.0 (/ (- (float v) ylo) yspan))))))
                   (x-of (lambda (i) (+ pl (* pw (/ (float i) (max 1.0 (float (1- n))))))))
                   (y1 (funcall y-of 1.0))
                   (nav-pts nil) (hs-pts nil) (sp-pts nil))
              ;; Baseline 1.00 + Y labels
              (push (list :line :x1 pl :y1 y1 :x2 (- w pr) :y2 y1
                          :stroke (egaf-style-get st :border-strong) :line-width 1.0 :dash '(3.0 3.0))
                    cmds)
              (dolist (yv (list ylo (+ ylo (* 0.5 yspan)) yhi))
                (let ((yy (funcall y-of yv)))
                  (push (list :line :x1 pl :y1 yy :x2 (- w pr) :y2 yy
                              :stroke (egaf-style-get st :border-subtle) :line-width 0.8)
                        cmds)
                  (push (list :text :x (- pl 5.0) :y yy :text (format "%.2f" yv)
                              :size 9.0 :font nfont :align 'right :valign 'middle
                              :color (egaf-style-get st :text-muted))
                        cmds)))
              (dotimes (i n)
                (let* ((r (aref pts i))
                       (xx (funcall x-of i))
                       (nv (float (or (plist-get r :nav) 1.0)))
                       (hs (plist-get r :bench_hs300))
                       (sp (plist-get r :bench_sp500)))
                  (push (cons xx (funcall y-of nv)) nav-pts)
                  (when (and base-hs (numberp hs) (> hs 0))
                    (push (cons xx (funcall y-of (/ (float hs) base-hs))) hs-pts))
                  (when (and base-sp (numberp sp) (> sp 0))
                    (push (cons xx (funcall y-of (/ (float sp) base-sp))) sp-pts))))
              (when (>= (length sp-pts) 2)
                (push (list :polyline :points (nreverse sp-pts) :stroke c-sp :line-width 1.3 :opacity 0.78) cmds))
              (when (>= (length hs-pts) 2)
                (push (list :polyline :points (nreverse hs-pts) :stroke c-hs :line-width 1.4 :opacity 0.85) cmds))
              (when (>= (length nav-pts) 2)
                (push (list :polyline :points (nreverse nav-pts) :stroke c-nav :line-width 2.2) cmds))
              (dolist (xi (list 0 (/ n 2) (1- n)))
                (let ((dt (or (plist-get (aref pts xi) :date) "")))
                  (push (list :text :x (funcall x-of xi) :y (- h 7.0)
                              :text (if (>= (length dt) 10) (substring dt 5 10) dt)
                              :size 9.0 :font nfont :align 'center :valign 'middle
                              :color (egaf-style-get st :text-muted))
                        cmds)))
              (when (and (numberp hover-x) (>= hover-x pl) (<= hover-x (- w pr)))
                (let* ((hi (min (1- n) (max 0 (round (* (/ (- hover-x pl) pw) (1- n))))))
                       (hr (aref pts hi))
                       (hx (funcall x-of hi))
                       (nv (float (or (plist-get hr :nav) 1.0)))
                       (hy (funcall y-of nv))
                       (ret (* 100.0 (- nv 1.0)))
                       (hs (plist-get hr :bench_hs300))
                       (sp (plist-get hr :bench_sp500))
                       (lines (delq nil
                                    (list (list (or (plist-get hr :date) "") (egaf-style-get st :text) 'bold)
                                          (list (format "净值 %.4f (%+.2f%%)" nv ret)
                                                (if (>= ret 0) up-color down-color) 'bold)
                                          (when (and base-hs (numberp hs) (> hs 0))
                                            (list (format "沪深300 %+.2f%%" (* 100.0 (- (/ (float hs) base-hs) 1.0))) c-hs 'normal))
                                          (when (and base-sp (numberp sp) (> sp 0))
                                            (list (format "标普500 %+.2f%%" (* 100.0 (- (/ (float sp) base-sp) 1.0))) c-sp 'normal))))))
                  (push (list :circle :cx hx :cy hy :r 3.5 :fill c-nav :stroke bg :line-width 1.4) cmds)
                  (dolist (c (egaf-market-ui--hover-tooltip-cmds st hx hy w h lines hx pt (- h pb)))
                    (push c cmds))))
              (nreverse cmds)))))))))

(defun egaf-market-ui--render-real-holdings-body (app st vw)
  "Render Real Broker Portfolio Center (holdings, NAV/attribution & txns) on APP."
  (let* ((rh (egaf-get app :real-holdings))
         (rsub (egaf-get app :real-sub 'holdings))
         (nfont (egaf-market-ui--num-font st))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (tot-val (or (plist-get rh :total_value_cny) 0.0))
         (tot-cost (or (plist-get rh :total_cost_cny) 0.0))
         (day-pnl (or (plist-get rh :today_pnl_cny) 0.0))
         (day-pct (or (plist-get rh :today_pct) 0.0))
         (tot-pnl (or (plist-get rh :total_pnl_cny) 0.0))
         (tot-pct (or (plist-get rh :total_return_pct) 0.0))
         (rpnl (or (plist-get rh :realized_pnl_cny) 0.0))
         (nav (or (plist-get rh :nav) 1.0))
         (mdd (or (plist-get rh :max_drawdown_pct) 0.0))
         (sharpe (plist-get rh :sharpe_ratio))
         (fees (or (plist-get rh :total_fees_cny) 0.0))
         (cash-cny (or (plist-get rh :cash_cny) 0.0))
         (top-wt (or (plist-get rh :top_weight_pct) 0.0))
         (conc-warn (plist-get rh :concentration_warning))
         (items (plist-get rh :items))
         (inds (plist-get rh :industries))
         (ccys (plist-get rh :currencies))
         (nav-ser (plist-get rh :nav_series))
         (txns (plist-get rh :txns))
         (bar-cols (list (egaf-style-get st :accent)
                         (egaf-color-legible "#f59e0b" (egaf-style-get st :bg) 3.6)
                         (egaf-color-legible "#10b981" (egaf-style-get st :bg) 3.6))))
    (egaf-vstack :key 'real-holdings-body :width 'fill :height 'fill :flex 1.0
      ;; 1. 4 Real Portfolio CNY-Converted Summary KPIs
      (egaf-grid
       :cols (if (< vw 640.0) '((:fr 1) (:fr 1)) '((:fr 1) (:fr 1) (:fr 1) (:fr 1)))
       :width 'fill :bg (egaf-style-get st :surface)
       :border-bottom (list 1.0 (egaf-style-get st :border))
       (egaf-vstack :padding '(10 14) :gap 3.0
                    :border-right (list 1.0 (egaf-style-get st :border-subtle))
         (egaf-text "实盘持仓总市值 (折合¥)" :size 10.5 :color (egaf-style-get st :text-muted))
         (egaf-text (format "¥%s" (egaf-market-ui--fmt-money tot-val)) :size 15.5 :font nfont :weight 'bold
                    :color (egaf-style-get st :text))
         (egaf-text (format "总成本 ¥%s · 净值 %.4f" (egaf-market-ui--fmt-money tot-cost) nav)
                    :size 10.0 :font nfont :color (egaf-style-get st :text-muted)))
       (egaf-vstack :padding '(10 14) :gap 3.0
                    :border-right (when (>= vw 640.0) (list 1.0 (egaf-style-get st :border-subtle)))
         (egaf-text "今日持仓盈亏 (实时估测)" :size 10.5 :color (egaf-style-get st :text-muted))
         (egaf-text (egaf-market-ui--fmt-money day-pnl t) :size 15.5 :font nfont :weight 'bold
                    :color (egaf-market-ui--delta-color app st day-pnl))
         (egaf-text (format "今日组合涨跌 %s" (egaf-market-ui--fmt-pct day-pct))
                    :size 10.0 :font nfont :color (egaf-market-ui--delta-color app st day-pct)))
       (when (>= vw 640.0)
         (egaf-vstack :padding '(10 14) :gap 3.0
                      :border-right (list 1.0 (egaf-style-get st :border-subtle))
           (egaf-text "浮动盈亏 & 已实现盈亏" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (egaf-market-ui--fmt-money tot-pnl t) :size 15.5 :font nfont :weight 'bold
                      :color (egaf-market-ui--delta-color app st tot-pnl))
           (egaf-text (format "浮盈 %s · 已实现 %s"
                              (egaf-market-ui--fmt-pct tot-pct)
                              (egaf-market-ui--fmt-money rpnl t))
                      :size 10.0 :font nfont :color (egaf-market-ui--delta-color app st tot-pnl))))
       (when (>= vw 640.0)
         (egaf-vstack :padding '(10 14) :gap 3.0
           (egaf-text "风险集中度与汇率基准" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (format "%d 只 · 首仓 %.1f%%" (length items) top-wt)
                      :size 14.5 :font nfont :weight 'bold
                      :color (if conc-warn (egaf-style-get st :warning) (egaf-style-get st :text)))
           (egaf-text (format "USD %.2f · HKD %.3f"
                              (or (plist-get rh :fx_usdcny) 7.18)
                              (or (plist-get rh :fx_hkdcny) 0.92))
                      :size 10.0 :font nfont :color (egaf-style-get st :text-muted)))))

      ;; 2. Sub-View Scope Bar + Quick Txn / CSV / Holding Actions
      (egaf-hstack :width 'fill :min-height 36.0 :padding '(5 12)
                   :gap 8.0 :row-gap 5.0 :wrap t :align 'center :justify 'between
                   :bg (egaf-style-get st :bg-subtle)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-hstack :gap 8.0 :wrap t :align 'center
          (egaf-ui-segmented
           `((holdings  ,(format "持仓 (%d)" (length items)))
             (analytics "归因")
             (txns      ,(format "流水 (%d)" (length txns))))
           :bind :real-sub :id 'mkt-real-sub-tabs :height 26.0
           :item-width (if (< vw 540.0) 68.0 76.0))
          (when (and conc-warn (>= vw 760.0))
            (egaf-market-ui--meta-label (format "⚠ 单股集中 %.1f%%" top-wt)
                                        :variant 'warning :size 10.5 :font nfont :weight 'bold :style st)))
        (egaf-hstack :gap 5.0 :wrap t :align 'center
          (egaf-ui-button "+ 记流水" :id 'mkt-btn-add-real-txn
                       :variant 'primary :size 'xs
                       :on-click (lambda (_e) (egaf-market-ui-open-real-txn-editor app)))
          (egaf-ui-button "CSV 导入/导出" :id 'mkt-btn-real-csv
                       :variant 'secondary :size 'xs
                       :on-click (lambda (_e) (egaf-market-ui-open-real-csv-modal app)))
          (egaf-ui-button "+ 快速持仓" :id 'mkt-btn-add-real-holding
                       :variant 'ghost :size 'xs
                       :on-click (lambda (_e) (egaf-market-ui-open-real-holding-editor app)))))

      ;; 3. Sub-View Body
      (pcase rsub
        ('analytics
         (egaf-scroll :key 'real-analytics-scroll :id 'mkt-real-analytics-scroll
                      :scroll-id 'mkt-real-analytics-scroll
                      :width 'fill :flex 1.0 :padding '(10 12)
           (egaf-vstack :width 'fill :gap 10.0
             (egaf-grid
              :cols (if (< vw 640.0) '((:fr 1) (:fr 1)) '((:fr 1) (:fr 1) (:fr 1) (:fr 1)))
              :gap 8.0 :width 'fill
              (egaf-vstack :padding '(8 12) :gap 2.0 :radius 4.0
                           :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "组合最新净值 NAV" :size 10.0 :color (egaf-style-get st :text-muted))
                (egaf-text (format "%.4f" nav) :size 15.0 :font nfont :weight 'bold :color (egaf-style-get st :accent)))
              (egaf-vstack :padding '(8 12) :gap 2.0 :radius 4.0
                           :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "区间最大回撤 MDD" :size 10.0 :color (egaf-style-get st :text-muted))
                (egaf-text (format "%.2f%%" mdd) :size 15.0 :font nfont :weight 'bold :color dn-col))
              (egaf-vstack :padding '(8 12) :gap 2.0 :radius 4.0
                           :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "年化夏普 / 已实现盈亏" :size 10.0 :color (egaf-style-get st :text-muted))
                (egaf-text (if (numberp sharpe) (format "SR %.2f" sharpe) (egaf-market-ui--fmt-money rpnl t))
                           :size 15.0 :font nfont :weight 'bold :color (egaf-market-ui--delta-color app st rpnl)))
              (egaf-vstack :padding '(8 12) :gap 2.0 :radius 4.0
                           :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "累计费用 / 流水净现金" :size 10.0 :color (egaf-style-get st :text-muted))
                (egaf-text (format "费 ¥%s · 现 ¥%s"
                                   (egaf-market-ui--fmt-money fees)
                                   (egaf-market-ui--fmt-money cash-cny))
                           :size 12.0 :font nfont :weight 'bold :color (egaf-style-get st :text))))
             (egaf-market-nav-chart
              :key 'real-nav-chart :series nav-ser
              :up-color up-col :down-color dn-col :height 204.0)
             (egaf-grid
              :cols (if (< vw 720.0) '((:fr 1)) '((:fr 1) (:fr 1)))
              :gap 10.0 :width 'fill
              (egaf-vstack :padding '(10 12) :gap 8.0 :radius 4.0
                           :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "跨市场资产配置归因" :size 11.5 :weight 'bold :color (egaf-style-get st :text))
                (if (null inds)
                    (egaf-text "暂无持仓分布" :size 11.0 :color (egaf-style-get st :text-muted))
                  (egaf-vstack :width 'fill :gap 6.0
                    (cl-loop for b in inds for bi from 0 collect
                             (let ((wt (or (plist-get b :weight_pct) 0.0)))
                               (egaf-vstack :key (format "ind-b-%d" bi) :width 'fill :gap 3.0
                                 (egaf-hstack :width 'fill :justify 'between
                                   (egaf-text (or (plist-get b :name) "") :size 10.5 :color (egaf-style-get st :text))
                                   (egaf-text (format "¥%s (%.1f%%)"
                                                      (egaf-market-ui--fmt-money (or (plist-get b :value_cny) 0.0)) wt)
                                              :size 10.5 :font nfont :color (egaf-style-get st :text-secondary)))
                                 (egaf-hstack :width 'fill :height 6.0 :radius 3.0 :bg (egaf-style-get st :track) :overflow 'hidden
                                   (egaf-box :flex (max 0.01 wt) :height 'fill :bg (nth (mod bi 3) bar-cols))
                                   (egaf-box :flex (max 0.0 (- 100.0 wt)) :height 'fill))))))))
              (egaf-vstack :padding '(10 12) :gap 8.0 :radius 4.0
                           :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "币种敞口与单股权重 TOP" :size 11.5 :weight 'bold :color (egaf-style-get st :text))
                (if (null ccys)
                    (egaf-text "暂无币种敞口" :size 11.0 :color (egaf-style-get st :text-muted))
                  (egaf-vstack :width 'fill :gap 6.0
                    (cl-loop for c in ccys for ci from 0 collect
                             (let ((wt (or (plist-get c :weight_pct) 0.0)))
                               (egaf-hstack :key (format "ccy-b-%d" ci) :width 'fill :justify 'between :align 'center
                                 (egaf-market-ui--meta-label (or (plist-get c :name) "CNY")
                                                             :variant 'neutral :size 10.5 :font nfont :weight 'bold :style st)
                                 (egaf-text (format "¥%s · %.1f%%"
                                                    (egaf-market-ui--fmt-money (or (plist-get c :value_cny) 0.0)) wt)
                                            :size 10.5 :font nfont :color (egaf-style-get st :text-secondary)))))
                    (egaf-divider)
                    (cl-loop for it in (seq-take items 5) for ii from 0 collect
                             (let ((wt (or (plist-get it :weight_pct) 0.0)))
                               (egaf-hstack :key (format "top-w-%d" ii) :width 'fill :justify 'between :align 'center
                                 (egaf-text (or (plist-get it :name) "") :size 10.5 :weight 'medium :color (egaf-style-get st :text))
                                 (egaf-text (format "%.1f%%" wt) :size 10.5 :font nfont :weight 'bold
                                            :color (if (> wt 35.0) (egaf-style-get st :warning) (egaf-style-get st :text-secondary)))))))))))))
        ('txns
         (egaf-ui-data-table
          :key 'real-txns-dt :id 'mkt-real-txns-table :scroll-id 'mkt-real-txns-scroll
          :flex 1.0 :row-height 31.0 :row-id :id :rows txns
          :empty-title "暂无实盘交割流水"
          :empty-subtitle "点击右上角「+ 记流水」或「CSV 导入/导出」录入真实成交、分红与拆送股"
          :on-activate (lambda (row _id _idx)
                         (let ((sym (plist-get row :symbol)))
                           (when (and (stringp sym) (not (string-empty-p sym)))
                             (egaf-set app :tab 'terminal)
                             (egaf-market-api-select-symbol app sym))))
          :columns
          `((:key :date :title "日期" :width (:minmax 84.0 (:fr 0.95)) :mono t)
            (:key :name :title "标的" :width (:minmax 92.0 (:fr 1.15)) :weight bold
             :format ,(lambda (v r) (if (and (stringp v) (not (string-empty-p v))) v (or (plist-get r :symbol) "现金"))))
            (:key :action :title "类型" :width (:minmax 62.0 (:fr 0.72)) :align center :weight bold
             :format ,(lambda (v _r)
                        (pcase v
                          ("buy" "买入") ("sell" "卖出") ("init" "期初")
                          ("dividend" "分红") ("split" "拆送股")
                          ("deposit" "入金") ("withdraw" "出金") (_ (or v ""))))
             :color ,(lambda (v _r s)
                       (pcase v
                         ("buy" up-col) ("sell" dn-col) ("dividend" (egaf-style-get s :accent))
                         (_ (egaf-style-get s :text-secondary)))))
            (:key :qty :title "数量" :width (:minmax 72.0 (:fr 0.86)) :align right :mono t :format "%g")
            (:key :price :title "价格/金额" :width (:minmax 78.0 (:fr 0.92)) :align right :mono t
             :format ,(lambda (v r)
                        (if (member (plist-get r :action) '("dividend" "deposit" "withdraw"))
                            (let ((cd (or (plist-get r :cash_delta) 0)))
                              (egaf-market-ui--fmt-money (if (> (abs cd) 0) cd (or v 0.0))))
                          (egaf-market-ui--fmt-price v))))
            (:key :fee :title "税费" :width (:minmax 64.0 (:fr 0.74)) :align right :mono t :hide-below 620
             :format ,(lambda (v _r) (if (and (numberp v) (> v 0)) (format "%.2f" v) "0")))
            (:key :note :title "备注 / 操作" :width (:minmax 112.0 (:fr 1.35)) :hide-below 760
             :render
             ,(lambda (v r _sel s)
                (egaf-hstack :width 'fill :height 'fill :padding '(0 6) :justify 'between :align 'center
                  (egaf-text (if (string-empty-p (or v "")) "—" v)
                             :size 10.5 :color (egaf-style-get s :text-muted) :ellipsis t)
                  (egaf-market-ui--chip
                   "删" :st st :filled-idle t :height 19.0 :pad-x 6.0 :font-size 9.5
                   :on-click (lambda (ev)
                               (egaf-stop-propagation ev)
                               (egaf-market-api-real-txn-delete app (plist-get r :id))))))))))
        (_ ;; `holdings': Real Holdings Detail Table
         (egaf-vstack :width 'fill :flex 1.0
           (when inds
             (egaf-hstack :width 'fill :min-height 28.0 :padding '(4 12) :gap 10.0 :wrap t :align 'center
                          :bg (egaf-style-get st :surface)
                          :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
               (egaf-hstack :width (if (< vw 640.0) 110.0 180.0) :height 7.0 :radius 3.0
                            :overflow 'hidden :bg (egaf-style-get st :track)
                 (cl-loop for b in inds for bi from 0 collect
                          (egaf-box :flex (max 0.02 (or (plist-get b :weight_pct) 1.0))
                                    :height 'fill :bg (nth (mod bi 3) bar-cols))))
               (cl-loop for b in inds for bi from 0 collect
                        (egaf-text (format "■ %s %.1f%%"
                                           (or (plist-get b :name) "")
                                           (or (plist-get b :weight_pct) 0.0))
                                   :size 10.5 :font nfont :color (nth (mod bi 3) bar-cols)))))
           (egaf-ui-data-table
       :key 'real-hold-dt :id 'mkt-real-holdings-table :scroll-id 'mkt-real-holdings-scroll
       :flex 1.0 :row-height 33.0 :row-id :symbol :bind :real-selected-sym
       :dom-collection 'real-holdings
       :dom-title "Real Broker Holdings (C-x C-q edit or add: CODE QTY COST NOTE)"
       :dom-editable t
       :dom-format-row #'egaf-market-dom-format-real-holding
       :on-dom-commit (lambda (diff rollback)
                        (egaf-market-dom-commit-real-holdings app diff rollback))
       :rows items
       :empty-title "暂无实盘持仓记录"
       :empty-subtitle "点击右上角「+ 记流水」「CSV 导入/导出」或按 C-x C-q 文本批量录入"
       :on-scroll (lambda (&rest _)
                    (egaf-market-ui-note-table-scroll app))
       :on-row-hover
       (lambda (row _id ridx entered-p &optional ev)
         (egaf-market-ui-handle-item-hover
          app (plist-get row :symbol) entered-p ev
          (list :allow-unshifted 'preview-only
                :anchor-id (intern (format "mkt-real-holdings-table-row-%d" ridx))
                :placement 'top-start
                :row row
                :on-select-fn
                (lambda (s)
                  (egaf-set app :tab 'terminal)
                  (egaf-market-api-select-symbol app s)))))
       :on-activate (lambda (row _id _idx)
                      (egaf-set app :tab 'terminal)
                      (egaf-market-api-select-symbol app (plist-get row :symbol)))
       :on-context-menu
       (lambda (ev row _id _idx)
         (let ((sym (plist-get row :symbol))
               (nm (or (plist-get row :name) "")))
           (egaf-ui-popup-menu
            app ev
            `((,(format "+ 为 %s 记一笔加减仓/分红流水…" nm)
               ,(lambda (_e) (egaf-market-ui-open-real-txn-editor app sym)))
              (,(format "修改 %s 持仓数量与成本均价…" nm)
               ,(lambda (_e) (egaf-market-ui-open-real-holding-editor app row)))
              (,(format "查看 %s 实时 K 线与筹码峰" nm)
               ,(lambda (_e)
                  (egaf-set app :tab 'terminal)
                  (egaf-market-api-select-symbol app sym)))
              (,(format "查看 %s F9 深度基本面" nm)
               ,(lambda (_e)
                  (egaf-market-api-select-symbol app sym)
                  (egaf-market-ui-switch-tab app 'f9)))
              separator
              (,(format "从实盘记账本移除 %s" nm)
               ,(lambda (_e) (egaf-market-api-real-holding-delete app sym))
               :icon close :danger t)))))
       :columns
       `((:key :name :title "持仓标的" :width (:minmax 96.0 (:fr 1.18)) :weight bold)
         (:key :market :title "市场" :width (:minmax 54.0 (:fr 0.62)) :align center :mono t :hide-below 760)
         (:key :qty :title "持仓股数" :width (:minmax 72.0 (:fr 0.86)) :align right :mono t :hide-below 540 :format "%g")
         (:key :cost :title "成本均价" :width (:minmax 76.0 (:fr 0.90)) :align right :mono t :hide-below 600
          :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
         (:key :last :title "实时现价" :width (:minmax 76.0 (:fr 0.90)) :align right :mono t :weight bold
          :format ,(lambda (v _r) (egaf-market-ui--fmt-price v))
          :color ,(lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :change_pct))))
         (:key :change_pct :sort-key chg :title "今日涨跌" :width (:minmax 74.0 (:fr 0.88)) :align right :mono t :hide-below 460
          :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
         (:key :today_pnl_cny :sort-key dpnl :title "今日盈亏(¥)" :width (:minmax 88.0 (:fr 1.02)) :align right :mono t :weight bold :hide-below 680
          :format ,(lambda (v _r) (egaf-market-ui--fmt-money v t))
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
         (:key :value_cny :sort-key val :title "市值(折合¥)" :width (:minmax 92.0 (:fr 1.06)) :align right :mono t :hide-below 840
          :format ,(lambda (v _r) (egaf-market-ui--fmt-money v)))
         (:key :pnl_cny :sort-key tpnl :title "累计盈亏(¥)" :width (:minmax 90.0 (:fr 1.04)) :align right :mono t :weight bold
          :format ,(lambda (v _r) (egaf-market-ui--fmt-money v t))
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
         (:key :pnl_pct :sort-key tpct :title "收益率%" :width (:minmax 74.0 (:fr 0.88)) :align right :mono t :weight bold
          :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
         (:key :weight_pct :sort-key wt :title "仓位%" :width (:minmax 64.0 (:fr 0.76)) :align right :mono t :hide-below 960
          :format ,(lambda (v _r) (if (numberp v) (format "%.1f%%" v) "—")))
         (:key :note :title "备注 / 操作" :width (:minmax 104.0 (:fr 1.22)) :hide-below 1080
          :render
          ,(lambda (v r _sel s)
             (egaf-hstack :width 'fill :height 'fill :padding '(0 6) :justify 'between :align 'center
               (egaf-text (if (string-empty-p (or v "")) "—" v)
                          :size 10.5 :color (egaf-style-get s :text-muted) :ellipsis t)
               (egaf-market-ui--chip
                "改" :st st :filled-idle t :height 19.0 :pad-x 6.0 :font-size 9.5
                :on-click (lambda (ev)
                            (egaf-stop-propagation ev)
                            (egaf-market-ui-open-real-holding-editor app r))))))))))))))

(defun egaf-market-ui--render-paper-tab (app st vw)
  "Render Workspace 7 separating `实盘持仓记账' from isolated `模拟撮合练手盘'."
  (let* ((pmode (egaf-get app :paper-mode 'real))
         (pf (egaf-get app :portfolio))
         (nfont (egaf-market-ui--num-font st))
         (sub (egaf-get app :account-sub 'positions))
         (eq-val (or (plist-get pf :equity) 1000000.0))
         (upnl (or (plist-get pf :unrealized_pnl) 0.0))
         (rpnl (or (plist-get pf :realized_pnl) 0.0))
         (srisk (or (plist-get pf :stop_risk) 0.0))
         (winr (plist-get pf :win_rate))
         (positions (plist-get pf :positions))
         (plans (plist-get pf :plans))
         (trades (plist-get pf :trades))
         (inline-ticket-p (>= vw 920.0))
         (ledger-w (if inline-ticket-p (- vw 268.0) vw)))
    (egaf-vstack :key 'paper-root :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :bg)
      ;; Clean Top Mode Switcher Isolating Real Broker Portfolio vs Simulated Paper Desk
      (egaf-hstack :width 'fill :min-height 34.0 :padding '(4 12)
                   :gap 10.0 :row-gap 4.0 :wrap t :align 'center :justify 'between
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-ui-segmented
         '((real "实盘")
           (sim  "模拟"))
         :bind :paper-mode :id 'mkt-paper-mode-tabs :height 26.0
         :item-width 62.0)
        (egaf-hstack :gap 8.0 :align 'center :wrap t
          (when (>= vw 760.0)
            (egaf-text (if (eq pmode 'real)
                           "仅作真实持仓市值、汇率折算与每日盈亏归因统计，绝不与模拟练手单混用"
                         "独立 100 万初始资金模拟撮合、止损盈亏比试算与条件计划账本")
                       :size 10.5 :color (egaf-style-get st :text-muted)))
          (egaf-market-ui--chip
           "AI 持仓诊断"
           :id 'mkt-paper-ai :st st
           :active (and (egaf-get app :ai-streaming nil)
                        (equal (egaf-get app :ai-scope) "portfolio"))
           :height 24.0 :pad-x 9.0 :radius 4.5 :font-size 10.5
           :tooltip "诊断当前持仓组合的行业集中度、盈亏归因与次日风控关注位"
           :on-click (lambda (_e) (egaf-market-ui-open-ai app "portfolio" t t)))))
      (if (eq pmode 'real)
          (egaf-market-ui--render-real-holdings-body app st vw)
        (egaf-hstack :key 'paper-view :width 'fill :height 'fill :flex 1.0
                     :bg (egaf-style-get st :bg)
      (when inline-ticket-p
        (egaf-market-ui--render-order-ticket app st nil))
      (egaf-vstack :width 'fill :height 'fill :flex 1.0
        (egaf-grid
         :cols (if (< ledger-w 620.0) '((:fr 1) (:fr 1)) '((:fr 1) (:fr 1) (:fr 1) (:fr 1)))
         :width 'fill :bg (egaf-style-get st :surface)
         :border-bottom (list 1.0 (egaf-style-get st :border))
         (egaf-vstack :padding '(10 14) :gap 3.0
                      :border-right (list 1.0 (egaf-style-get st :border-subtle))
           (egaf-text "模拟账户权益 Equity" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (egaf-market-ui--fmt-money eq-val) :size 15.5 :font nfont :weight 'bold :color (egaf-style-get st :text))
           (egaf-text (format "可用现金 %s" (egaf-market-ui--fmt-money (or (plist-get pf :cash) 0.0)))
                      :size 10.0 :font nfont :color (egaf-style-get st :text-muted)))
         (egaf-vstack :padding '(10 14) :gap 3.0
                      :border-right (when (>= ledger-w 620.0) (list 1.0 (egaf-style-get st :border-subtle)))
           (egaf-text "持仓浮动盈亏" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (egaf-market-ui--fmt-money upnl t) :size 15.5 :font nfont :weight 'bold
                      :color (egaf-market-ui--delta-color app st upnl))
           (egaf-text (format "持仓市值 %s" (egaf-market-ui--fmt-money (or (plist-get pf :market_value) 0.0)))
                      :size 10.0 :font nfont :color (egaf-style-get st :text-muted)))
         (when (>= ledger-w 620.0)
           (egaf-vstack :padding '(10 14) :gap 3.0
                        :border-right (list 1.0 (egaf-style-get st :border-subtle))
             (egaf-text "全打止损风险" :size 10.5 :color (egaf-style-get st :text-muted))
             (egaf-text (egaf-market-ui--fmt-money srisk t) :size 15.5 :font nfont :weight 'bold
                        :color (if (< srisk 0) (egaf-style-get st :warning)
                                 (egaf-style-get st :text-secondary)))
             (egaf-text (format "占权益 %.2f%%" (* 100.0 (/ (abs srisk) (max 1.0 eq-val))))
                        :size 10.0 :font nfont :color (egaf-style-get st :text-muted))))
         (when (>= ledger-w 620.0)
           (egaf-vstack :padding '(10 14) :gap 3.0
             (egaf-text "累计已实现盈亏" :size 10.5 :color (egaf-style-get st :text-muted))
             (egaf-text (egaf-market-ui--fmt-money rpnl t) :size 15.5 :font nfont :weight 'bold
                        :color (egaf-market-ui--delta-color app st rpnl))
             (egaf-text (if winr (format "胜率 %.1f%% (%d笔)" winr (length trades)) "暂无平仓流水")
                        :size 10.0 :font nfont :color (egaf-style-get st :text-muted)))))
        (egaf-ui-scope-bar
         :id 'mkt-acct-scope
         :left (egaf-ui-segmented
                `((positions ,(format "持仓 (%d)" (length positions)))
                  (plans     ,(format "计划单 (%d)" (length plans)))
                  (trades    ,(format "流水 (%d)" (length trades))))
                :bind :account-sub :id 'mkt-acct-tabs :height 26.0
                :item-width (if (< ledger-w 480.0) 76.0 92.0))
         :right (egaf-hstack :gap 6.0 :align 'center
                  (unless inline-ticket-p
                    (egaf-ui-button "+ 下单抽屉" :id 'mkt-acct-new-order :variant 'secondary :size 'xs
                                 :on-click (lambda (_e) (egaf-set app :ticket-drawer-open t))))
                  (when (and (eq sub 'positions) positions)
                    (egaf-ui-button "平仓选中" :id 'mkt-acct-close-sel :variant 'ghost :size 'xs
                                 :on-click
                                 (lambda (_e)
                                   (let* ((pid (egaf-untracked (egaf-get app :selected-pos-id)))
                                          (pos (or (cl-find pid positions :test #'equal
                                                            :key (lambda (p) (plist-get p :id)))
                                                   (car positions))))
                                     (egaf-market-ui-prompt-close-position app pos)))))))
        (pcase sub
          ('plans
           (egaf-ui-data-table
            :key 'plans-dt :id 'mkt-plans-table :scroll-id 'mkt-plans-scroll
            :flex 1.0 :row-height 31.0 :row-id :id
            :dom-collection 'plans
            :dom-title "Conditional Plans (C-x C-q delete lines to cancel)"
            :dom-editable t
            :dom-format-row #'egaf-market-dom-format-plan
            :on-dom-commit (lambda (diff rollback)
                             (egaf-market-dom-commit-plans app diff rollback))
            :rows plans
            :empty-title "暂无挂起条件计划单"
            :empty-subtitle "在左侧下单面板切换至「条件计划」可设置突破/回踩触发单"
            :on-activate (lambda (row _id _idx)
                           (egaf-set app :tab 'terminal)
                           (egaf-market-api-select-symbol app (plist-get row :symbol)))
            :columns
            `((:key :name :title "标的" :width (:minmax 96.0 (:fr 1.20)) :weight bold)
              (:key :side :title "方向" :width (:minmax 56.0 (:fr 0.70))
               :format ,(lambda (v _r) (if (equal v "short") "做空" "做多")))
              (:key :qty :title "数量" :width (:minmax 68.0 (:fr 0.85)) :align right :mono t :format "%g")
              (:key :trigger :title "触发价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :last :title "现价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t :hide-below 560
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :dist_pct :title "距触发" :width (:minmax 72.0 (:fr 0.90)) :align right :mono t
               :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v)))
              (:key :reason :title "策略备注" :width (:minmax 140.0 (:fr 1.75)) :hide-below 860))))
          ('trades
           (egaf-ui-data-table
            :key 'trades-dt :id 'mkt-trades-table :scroll-id 'mkt-trades-scroll
            :flex 1.0 :row-height 31.0 :row-id :id :rows trades
            :empty-title "暂无历史平仓成交"
            :empty-subtitle "模拟持仓平仓后将自动归档盈亏明细与胜率统计"
            :columns
            `((:key :closed_at :title "平仓时间" :width (:minmax 124.0 (:fr 1.35)) :mono t :hide-below 620)
              (:key :name :title "标的" :width (:minmax 92.0 (:fr 1.15)) :weight bold)
              (:key :qty :title "数量" :width (:minmax 68.0 (:fr 0.85)) :align right :mono t :format "%g")
              (:key :entry :title "开仓价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t :hide-below 540
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :exit :title "平仓价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :pnl :title "实现盈亏" :width (:minmax 90.0 (:fr 1.10)) :align right :mono t :weight bold
               :format ,(lambda (v _r) (egaf-market-ui--fmt-money v t))
               :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v))))))
          (_
           (egaf-ui-data-table
            :key 'pos-dt :id 'mkt-positions-table :scroll-id 'mkt-positions-scroll
            :flex 1.0 :row-height 32.0 :row-id :id :bind :selected-pos-id
            :rows positions
            :empty-title "暂无模拟持仓"
            :empty-subtitle "在左侧下单面板演练买入或做空，与实盘记账完全隔离"
            :on-activate (lambda (row _id _idx)
                           (egaf-set app :tab 'terminal)
                           (egaf-market-api-select-symbol app (plist-get row :symbol)))
            :columns
            `((:key :name :title "持仓标的" :width (:minmax 96.0 (:fr 1.25)) :weight bold)
              (:key :qty :title "持仓/可卖" :width (:minmax 84.0 (:fr 0.96)) :align right :mono t :hide-below 520
               :format ,(lambda (v r)
                          (let ((sq (plist-get r :sellable_qty)))
                            (if (and (numberp sq) (numberp v) (< sq v))
                                (format "%g/%g(T+1)" v sq)
                              (format "%g" (or v 0))))))
              (:key :entry :title "成本价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t :hide-below 580
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :last :title "现价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :pnl :sort-key pnl :title "浮动盈亏" :width (:minmax 90.0 (:fr 1.10)) :align right :mono t :weight bold
               :format ,(lambda (v _r) (egaf-market-ui--fmt-money v t))
               :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
              (:key :pnl_pct :sort-key pct :title "盈亏%" :width (:minmax 72.0 (:fr 0.90)) :align right :mono t
               :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
               :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
              (:key :stop :title "止损价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t :hide-below 760
               :format ,(lambda (v _r) (if (numberp v) (egaf-market-ui--fmt-price v) "—")))))))))))))


(provide 'egaf-market-ui-portfolio)
;;; egaf-market-ui-portfolio.el ends here
