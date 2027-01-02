;;; egaf-market-chart.el --- 60/120 FPS split-layer K-line, intraday, CYQ & crosshair GPU chart -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal UI module for `egaf-market': 60/120 FPS split-layer K-line, intraday, CYQ & crosshair GPU chart.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egaf-market-api)
(require 'egaf-market-ui-core)

(declare-function egaf-market-ui-open-notes "egaf-market-ui-modals" (app &optional target-symbol date-anchor))
(declare-function egaf-market-ui-open-hist-intraday-modal "egaf-market-ui-modals" (app symbol date-ymd))

(defun egaf-market-ui--bar-trade-ymd (bar)
  "Extract `YYYY-MM-DD' trading date from BAR `:day' or `:full_time', or nil."
  (let ((s (or (plist-get bar :full_time) (plist-get bar :day) "")))
    (when (and (stringp s)
               (>= (length s) 10)
               (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}" s))
      (substring s 0 10))))

;;;; Component 1: Sub-Millisecond 60/120 FPS K-Line + Drag-Pan & Wheel-Zoom

(defun egaf-market-ui--chart-window (total intra-p raw-offset raw-count)
  "Compute `(START-IDX END-IDX VIS-N EFF-OFFSET MAX-OFFSET)' for TOTAL bars."
  (if (or intra-p (<= total 0))
      (list 0 total total 0 0)
    (let* ((cnt (min total (max (min 18 total) (round (or raw-count 90)))))
           (max-off (max 0 (- total cnt)))
           (off (min max-off (max 0 (round (or raw-offset 0)))))
           (end-idx (- total off))
           (start-idx (max 0 (- end-idx cnt))))
      (list start-idx end-idx (- end-idx start-idx) off max-off))))

(defun egaf-market-ui-chart-pan (app &optional delta-bars)
  "Pan visible K-line window on APP by DELTA-BARS (>0 older, <0 newer).
On `1d' intraday, steps historical trading day backward/forward."
  (when (egaf-live-p app)
    (let* ((per (egaf-untracked (egaf-get app :period)))
           (kl (egaf-untracked (egaf-get app :kline)))
           (intra-p (equal (plist-get kl :mode) "intraday"))
           (total (length (plist-get kl :bars))))
      (cond
       ((equal per "1d")
        (egaf-market-api-step-intraday-date
         app (if (> (or delta-bars 1) 0) -1 1)))
       ((and (not intra-p) (> total 0))
        (let* ((cnt (or (egaf-untracked (egaf-get app :chart-count)) 90))
               (cur-off (or (egaf-untracked (egaf-get app :chart-offset)) 0))
               (vis (min total (max (min 18 total) (round cnt))))
               (step (or delta-bars (max 5 (round (* vis 0.22)))))
               (max-off (max 0 (- total vis)))
               (next-off (min max-off (max 0 (+ (round cur-off) step)))))
          (egaf-set app :chart-offset-float (float next-off))
          (if (not (= next-off cur-off))
              (progn
                (egaf-batch
                  (egaf-set app :last-interact-ts (float-time))
                  (egaf-set app :chart-offset next-off))
                (when (>= next-off (max 0 (- max-off 85)))
                  (egaf-market-api-extend-kline-history app)))
            (when (and (> step 0) (not (plist-get kl :exhausted)))
              (egaf-market-api-extend-kline-history app step)))))))))

(defun egaf-market-ui-chart-pan-smooth (app delta-bars-float)
  "Smoothly accumulate fractional trackpad pan DELTA-BARS-FLOAT on APP."
  (when (egaf-live-p app)
    (let* ((kl (egaf-untracked (egaf-get app :kline)))
           (intra-p (equal (plist-get kl :mode) "intraday"))
           (total (length (plist-get kl :bars))))
      (when (and (not intra-p) (> total 0))
        (let* ((cnt (or (egaf-untracked (egaf-get app :chart-count)) 90))
               (cur-off (or (egaf-untracked (egaf-get app :chart-offset)) 0))
               (cur-f (let ((f (egaf-untracked (egaf-get app :chart-offset-float))))
                        (if (and (numberp f) (< (abs (- f cur-off)) 1.5))
                            (float f)
                          (float cur-off))))
               (vis (min total (max (min 18 total) (round cnt))))
               (max-off (max 0 (- total vis)))
               (next-f (min (float max-off) (max 0.0 (+ cur-f (float delta-bars-float)))))
               (next-off (round next-f)))
          (egaf-set app :chart-offset-float next-f)
          (if (not (= next-off cur-off))
              (progn
                (egaf-batch
                  (egaf-set app :last-interact-ts (float-time))
                  (egaf-set app :chart-offset next-off))
                (when (>= next-off (max 0 (- max-off 85)))
                  (egaf-market-api-extend-kline-history app)))
            (when (and (> delta-bars-float 0.25) (not (plist-get kl :exhausted)))
              (egaf-market-api-extend-kline-history
               app (max 2 (round delta-bars-float))))))))))

(defun egaf-market-ui-chart-zoom (app factor &optional anchor-ratio continuous-p)
  "Zoom visible K-line count on APP by FACTOR around ANCHOR-RATIO.
When CONTINUOUS-P is non-nil (high-frequency trackpad scroll), accumulates
fractional zoom state so 1-bar adjustments feel smooth without jumpy steps."
  (when (egaf-live-p app)
    (let* ((kl (egaf-untracked (egaf-get app :kline)))
           (intra-p (equal (plist-get kl :mode) "intraday"))
           (total (length (plist-get kl :bars))))
      (when (and (not intra-p) (> total 18))
        (let* ((cur-cnt (min total (max 18 (round (or (egaf-untracked (egaf-get app :chart-count)) 90)))))
               (cur-f (let ((f (egaf-untracked (egaf-get app :chart-count-float))))
                        (if (and continuous-p (numberp f) (< (abs (- f cur-cnt)) 1.6))
                            (float f)
                          (float cur-cnt))))
               (cur-off (min (max 0 (- total cur-cnt))
                             (max 0 (round (or (egaf-untracked (egaf-get app :chart-offset)) 0)))))
               (ar (min 1.0 (max 0.0 (float (or anchor-ratio 0.85)))))
               (max-bars (min 640 total))
               (next-f (min (float max-bars) (max 18.0 (* cur-f (float factor)))))
               (raw-next (round next-f))
               (stepped (if (and (not continuous-p) (= raw-next cur-cnt))
                            (+ cur-cnt (if (< factor 1.0) -2 2))
                          raw-next))
               (next-cnt (min max-bars (max 18 stepped)))
               (dist-latest (+ cur-off (* (- 1.0 ar) cur-cnt)))
               (max-off (max 0 (- total next-cnt)))
               (next-off (if (and (= cur-off 0) (> ar 0.84))
                             0
                           (min max-off (max 0 (round (- dist-latest (* (- 1.0 ar) next-cnt))))))))
          (egaf-set app :chart-count-float (if continuous-p next-f (float next-cnt)))
          (when (or (/= next-cnt cur-cnt) (/= next-off cur-off))
            (egaf-batch
              (egaf-set app :last-interact-ts (float-time))
              (egaf-set app :chart-count next-cnt)
              (egaf-set app :chart-offset next-off)
              (egaf-set app :chart-offset-float (float next-off)))
            (when (>= (+ next-off next-cnt) (max 0 (- total 60)))
              (egaf-market-api-extend-kline-history app))))))))

(defun egaf-market-ui-chart-reset (app)
  "Reset K-line viewport on APP back to latest live bar and default zoom."
  (when (egaf-live-p app)
    (if (and (equal (egaf-untracked (egaf-get app :period)) "1d")
             (egaf-untracked (egaf-get app :intraday-date)))
        (egaf-market-api-set-intraday-date app nil)
      (let ((def-cnt (or (egaf-untracked (egaf-get app :default-chart-count)) 90)))
        (egaf-batch
          (egaf-set app :last-interact-ts (float-time))
          (egaf-set app :chart-offset 0)
          (egaf-set app :chart-offset-float 0.0)
          (egaf-set app :chart-count def-cnt)
          (egaf-set app :chart-count-float (float def-cnt)))))))

(defun egaf-market-ui--bar-ohlc (b)
  "Return sanitized positive `(OPEN HIGH LOW CLOSE)' floats for bar plist B.
Guards against pre-market/corrupt zero OHLC fields collapsing the Y-axis."
  (let* ((rc (float (or (plist-get b :close) 0.0)))
         (ro (float (or (plist-get b :open) 0.0)))
         (rh (float (or (plist-get b :high) 0.0)))
         (rl (float (or (plist-get b :low) 0.0)))
         (ref (cond ((> rc 0.0) rc)
                    ((> ro 0.0) ro)
                    ((> rh 0.0) rh)
                    ((> rl 0.0) rl)
                    (t 0.0)))
         (c (if (> rc 0.0) rc ref))
         (o (if (> ro 0.0) ro c))
         (hi (max (if (> rh 0.0) rh c) o c))
         (lo (min (if (> rl 0.0) rl c) o c)))
    (list o hi lo c)))

(defun egaf-market-ui--format-bar-telemetry (bar prev-bar intra-p prev-close
                                                 main-ind up-color down-color st
                                                 &optional dec)
  "Return `(DAY-STR OHLC-STR OHLC-COL IND-STR)' for BAR in telemetry strip."
  (let* ((ohlc (egaf-market-ui--bar-ohlc bar))
         (bo (nth 0 ohlc))
         (bh (nth 1 ohlc))
         (bl (nth 2 ohlc))
         (bc (nth 3 ohlc))
         (bv (float (or (plist-get bar :volume) 0.0)))
         (bavg (plist-get bar :avg))
         (pclose (float (or (and intra-p (numberp prev-close) (> prev-close 0) prev-close)
                            (and prev-bar (plist-get prev-bar :close))
                            bo)))
         (bpct (if (> pclose 0.0) (* 100.0 (/ (- bc pclose) pclose)) 0.0))
         (bcol (cond ((> bc (if intra-p pclose bo)) up-color)
                     ((< bc (if intra-p pclose bo)) down-color)
                     (t (egaf-style-get st :text-secondary))))
         (day-s (let ((d (or (plist-get bar :day) "—")))
                  (if (string-empty-p d) "—" d)))
         (ohlc-s (if intra-p
                     (format "价 %s (%s)  均价 %s  现量 %s"
                             (egaf-market-ui--fmt-price bc dec)
                             (egaf-market-ui--fmt-pct bpct)
                             (egaf-market-ui--fmt-price (or bavg bc) dec)
                             (egaf-market-ui--fmt-compact bv))
                   (format "开 %s  高 %s  低 %s  收 %s (%s)  量 %s%s"
                           (egaf-market-ui--fmt-price bo dec)
                           (egaf-market-ui--fmt-price bh dec)
                           (egaf-market-ui--fmt-price bl dec)
                           (egaf-market-ui--fmt-price bc dec)
                           (egaf-market-ui--fmt-pct bpct)
                           (egaf-market-ui--fmt-compact bv)
                           (let ((bamt (plist-get bar :amount)))
                             (if (and (numberp bamt) (> bamt 0))
                                 (format "  额 %s" (egaf-market-ui--fmt-compact bamt))
                               "")))))
         (ind-s
          (if intra-p
              " "
            (pcase main-ind
              ('boll
               (string-join
                (delq nil
                      (list (and (plist-get bar :boll_mid)
                                 (format "BOLL %s" (egaf-market-ui--fmt-price (plist-get bar :boll_mid) dec)))
                            (and (plist-get bar :boll_up)
                                 (format "UB %s" (egaf-market-ui--fmt-price (plist-get bar :boll_up) dec)))
                            (and (plist-get bar :boll_dn)
                                 (format "LB %s" (egaf-market-ui--fmt-price (plist-get bar :boll_dn) dec)))))
                "  "))
              ('ema
               (string-join
                (delq nil
                      (list (and (plist-get bar :ema12)
                                 (format "EMA12 %s" (egaf-market-ui--fmt-price (plist-get bar :ema12) dec)))
                            (and (plist-get bar :ema26)
                                 (format "EMA26 %s" (egaf-market-ui--fmt-price (plist-get bar :ema26) dec)))
                            (and (plist-get bar :ema50)
                                 (format "EMA50 %s" (egaf-market-ui--fmt-price (plist-get bar :ema50) dec)))))
                "  "))
              ('vwap
               (string-join
                (delq nil
                      (list (and (plist-get bar :vwap)
                                 (format "VWAP %s" (egaf-market-ui--fmt-price (plist-get bar :vwap) dec)))
                            (and (plist-get bar :ma20)
                                 (format "MA20 %s" (egaf-market-ui--fmt-price (plist-get bar :ma20) dec)))))
                "  "))
              ((pred (lambda (k) (assq k egaf-market--custom-indicators)))
               (let ((ent (cdr (assq main-ind egaf-market--custom-indicators))))
                 (format "自定义指标: %s" (or (plist-get ent :label) main-ind))))
              (_
               (string-join
                (delq nil
                      (list (and (plist-get bar :ma5)
                                 (format "MA5 %s" (egaf-market-ui--fmt-price (plist-get bar :ma5) dec)))
                            (and (plist-get bar :ma10)
                                 (format "MA10 %s" (egaf-market-ui--fmt-price (plist-get bar :ma10) dec)))
                            (and (plist-get bar :ma20)
                                 (format "MA20 %s" (egaf-market-ui--fmt-price (plist-get bar :ma20) dec)))
                            (and (plist-get bar :ma60)
                                 (format "MA60 %s" (egaf-market-ui--fmt-price (plist-get bar :ma60) dec)))))
                "  "))))))
    (list day-s ohlc-s bcol (if (string-empty-p ind-s) " " ind-s))))

(defun egaf-market-ui--format-sub-readout (bar sub-ind)
  "Format plain-Chinese + values sub-indicator header text for BAR and SUB-IND."
  (if (null bar)
      " "
    (pcase sub-ind
      ('macd
       (format "趋势 MACD(12,26,9)   DIF %.3f   DEA %.3f   动能柱 %+.3f"
               (or (plist-get bar :macd_dif) 0.0)
               (or (plist-get bar :macd_dea) 0.0)
               (or (plist-get bar :macd_hist) 0.0)))
      ('kdj
       (format "波段 KDJ(9,3,3)   K %.2f   D %.2f   J %.2f"
               (or (plist-get bar :kdj_k) 50.0)
               (or (plist-get bar :kdj_d) 50.0)
               (or (plist-get bar :kdj_j) 50.0)))
      ('rsi
       (format "强弱 RSI(6,12,24)   RSI6 %s   RSI12 %s   RSI24 %s"
               (if (plist-get bar :rsi6) (format "%.2f" (plist-get bar :rsi6)) "—")
               (if (plist-get bar :rsi12) (format "%.2f" (plist-get bar :rsi12)) "—")
               (if (plist-get bar :rsi24) (format "%.2f" (plist-get bar :rsi24)) "—")))
      (_
       (format "成交量 VOL %s%s"
               (egaf-market-ui--fmt-compact (or (plist-get bar :volume) 0.0))
               (if (plist-get bar :vol_ma5)
                   (format "   5均 %s   10均 %s"
                           (egaf-market-ui--fmt-compact (plist-get bar :vol_ma5))
                           (egaf-market-ui--fmt-compact (plist-get bar :vol_ma10)))
                 ""))))))

(defun egaf-market-ui-toggle-sub-ind (app ind)
  "Toggle stacked sub-chart indicator IND on APP (keeping at least 1 active)."
  (when (and (egaf-live-p app) (memq ind '(vol macd kdj rsi)))
    (let* ((cur (or (egaf-untracked (egaf-get app :sub-inds))
                    (list (or (egaf-untracked (egaf-get app :sub-ind)) 'vol))))
           (on-p (memq ind cur))
           (nxt (if on-p
                    (if (> (length cur) 1)
                        (delq ind (copy-sequence cur))
                      cur)
                  (cl-remove-if-not
                   (lambda (k) (or (eq k ind) (memq k cur)))
                   '(vol macd kdj rsi)))))
      (egaf-batch
        (egaf-set app :sub-inds nxt)
        (egaf-set app :sub-ind (if on-p (car nxt) ind)))
      (egaf-market-api-save-settings-async app))))

(defsubst egaf-market-ui--intraday-mode-p (mode &optional period)
  "Return non-nil when MODE or PERIOD (`1d'/`5d') renders intraday curve."
  (or (member mode '("intraday" "line"))
      (memq mode '(intraday line))
      (member period '("1d" "5d"))))

(egaf-defcomponent egaf-market-chart-telemetry (&key app bar-vec hover-idx-ref
                                                     period mode prev-close main-ind
                                                     up-color down-color decimals key)
  "Full-width unobstructed OHLCV telemetry strip + compact right pan/zoom."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (total (length bar-vec))
         (intra-p (egaf-market-ui--intraday-mode-p mode period))
         (daily-1d-p (and app (not intra-p)
                          (equal (or period
                                     (egaf-untracked (egaf-get app :period))
                                     "1D")
                                 "1D")))
         (raw-off (if app (egaf-get app :chart-offset 0) 0))
         (raw-cnt (if app (egaf-get app :chart-count 90) 90))
         (win (egaf-market-ui--chart-window total intra-p raw-off raw-cnt))
         (end-idx (nth 1 win))
         (eff-off (nth 3 win))
         (max-off (nth 4 win))
         (panned-p (> eff-off 0))
         (active-idx (let ((hi (and hover-idx-ref (egaf-untracked (egaf-value hover-idx-ref)))))
                       (if (and (integerp hi) (>= hi 0) (< hi total))
                           hi
                         (max 0 (1- end-idx)))))
         (active-bar (and (> total 0) (aref bar-vec active-idx)))
         (prev-bar (and (> active-idx 0) (aref bar-vec (1- active-idx))))
         (init-ymd (and daily-1d-p active-bar
                        (egaf-market-ui--bar-trade-ymd active-bar)))
         (init-replay-lbl (if (and (stringp init-ymd) (>= (length init-ymd) 10))
                              (format "回溯 %s 分时 ›" (substring init-ymd 5 10))
                            "回溯分时 ›"))
         (tel (egaf-market-ui--format-bar-telemetry
               active-bar prev-bar intra-p prev-close main-ind up-color down-color st decimals))
         (ctrl-btn
          (lambda (bid lbl tip disabled on-fn &optional active-accent)
            (egaf-box :id bid :width 19.0 :height 18.0 :radius 3.5
                      :align 'center :justify 'center :flex-shrink 0.0
                      :cursor (if disabled 'default 'hand)
                      :opacity (if disabled 0.35 1.0)
                      :tooltip tip
                      :bg (when (and active-accent (not disabled))
                            (egaf-style-get st :accent-soft))
                      :border (when (and active-accent (not disabled))
                                (list 1.0 (egaf-style-get st :accent-border)))
                      :hover (unless disabled (list :bg (egaf-style-get st :surface-hover)))
                      :on-click (unless disabled (lambda (_e) (funcall on-fn)))
              (egaf-text lbl :size 10.0 :font nfont :weight 'bold :align 'center
                         :color (cond (disabled (egaf-style-get st :text-subtle))
                                      (active-accent (egaf-style-get st :accent))
                                      (t (egaf-style-get st :text-secondary)))
                         :ellipsis nil)))))
    (egaf-hstack
     :key (or key 'kline-tel) :id 'mkt-kline-telemetry
     :width 'fill :height 25.0 :padding '(0 10)
     :gap 8.0 :align 'center :overflow 'hidden
     :bg (egaf-style-get st :bg)
     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
     :dom-ignore t
     (egaf-hstack :gap 7.0 :align 'center :flex 1.0 :overflow 'hidden
       (egaf-text (nth 0 tel) :id 'mkt-tel-day
                  :size 10.5 :font nfont :weight 'medium
                  :color (egaf-style-get st :text-secondary) :flex-shrink 0.0 :ellipsis nil)
       (egaf-text (nth 1 tel) :id 'mkt-tel-ohlc
                  :size 10.5 :font nfont :weight 'medium
                  :color (nth 2 tel) :ellipsis t))
     (when (and app (not intra-p))
       ;; Fixed-Width 1D Replay Action + Viewport Pan & Zoom Controls (0px layout shift!)
       (let ((exh-p (plist-get (egaf-get app :kline) :exhausted)))
         (egaf-hstack :gap 2.5 :align 'center :flex-shrink 0.0
           (when (and daily-1d-p (> total 0))
             (egaf-box :id 'mkt-chart-hist-intra-btn
                       :width 104.0 :height 18.5 :radius 3.5 :flex-shrink 0.0
                       :align 'center :justify 'center :cursor 'hand
                       :bg (egaf-style-get st :bg-subtle)
                       :border (list 1.0 (egaf-style-get st :border-subtle))
                       :hover (list :bg (egaf-style-get st :surface-hover))
                       :tooltip "查看十字线所在交易日（或最新日）的历史分时走势（双击 K 线 / 按 RET 同效）"
                       :on-click
                       (lambda (_e)
                         (let* ((sym (or (egaf-untracked (egaf-get app :selected-symbol))
                                         "sh601899"))
                                (h-ymd (and (eq (car-safe egaf-market-ui--hovered-bar-ymd) app)
                                            (cdr egaf-market-ui--hovered-bar-ymd)))
                                (fb-ymd (and active-bar
                                             (egaf-market-ui--bar-trade-ymd active-bar)))
                                (ymd (or h-ymd fb-ymd)))
                           (when (and ymd (fboundp 'egaf-market-ui-open-hist-intraday-modal))
                             (egaf-market-ui-open-hist-intraday-modal app sym ymd))))
               (egaf-text init-replay-lbl :id 'mkt-chart-hist-intra-txt
                          :size 9.6 :font nfont :weight 'medium :align 'center
                          :color (egaf-style-get st :accent) :ellipsis nil)))
           (funcall ctrl-btn 'mkt-chart-left "‹" "向左滑动看更早历史 K 线 (, / 按住拖拽 / 双指横滑)"
                    (and (>= eff-off max-off) exh-p)
                    (lambda () (egaf-market-ui-chart-pan app nil)))
           (funcall ctrl-btn 'mkt-chart-right "›" "向右滑动看后续 K 线 (.)"
                    (<= eff-off 0)
                    (lambda ()
                      (let ((cnt (or (egaf-untracked (egaf-get app :chart-count)) 90)))
                        (egaf-market-ui-chart-pan app (- (max 5 (round (* cnt 0.22))))))))
           (funcall ctrl-btn 'mkt-chart-latest "▸|" "回到最新实时 K 线与默认缩放 (快捷键 0 / 双击图表)"
                    (not panned-p)
                    (lambda () (egaf-market-ui-chart-reset app))
                    panned-p)
           (funcall ctrl-btn 'mkt-chart-zoom-out "−" "缩小看更多 K 线 (- / 滚轮向下)"
                    nil
                    (lambda () (egaf-market-ui-chart-zoom app 1.24)))
           (funcall ctrl-btn 'mkt-chart-zoom-in "+" "放大看细节 K 线 (= / 滚轮向上)"
                    nil
                    (lambda () (egaf-market-ui-chart-zoom app 0.80)))))))))

(egaf-defcomponent egaf-market-chart-indicator-bar (&key app main-ind sub-inds key)
  "Dedicated bottom indicator switcher (`主图' + `副图') — never crowds OHLCV readout."
  (let* ((st (egaf-use-style))
         (eff-subs (or (and (consp sub-inds) sub-inds) '(vol))))
    (egaf-hstack
     :key (or key 'kline-ind-bar) :id 'mkt-kline-ind-bar
     :width 'fill :min-height 26.0 :padding '(3 10)
     :gap 10.0 :row-gap 3.0 :wrap t :align 'center
     :bg (egaf-style-get st :surface)
     :border-top (list 1.0 (egaf-style-get st :border-subtle))
     :dom-ignore t
     (egaf-market-ui--control-group
      "主图"
      (mapcar
       (lambda (mi)
         (let ((k (nth 0 mi))
               (lbl (nth 1 mi))
               (tip (nth 2 mi)))
           (egaf-market-ui--chip
            lbl :id (intern (format "mkt-mind-%s" k))
            :st st :active (eq main-ind k)
            :height 19.0 :pad-x 6.5 :radius 3.5 :font-size 10.0
            :tooltip tip
            :on-click (lambda (_e)
                        (egaf-set app :main-ind k)
                        (egaf-market-api-save-settings-async app)))))
       (append
        '((ma   "均线" "均线 (MA)：5/10/20/60周期平均持仓成本线，股价站上均线且向上发散代表多头趋势")
          (boll "布林" "布林带 (BOLL)：中轨为趋势均值，上下轨构成波动压力与支撑通道")
          (ema  "EMA"  "指数均线 (EMA)：对近期价格赋予更高权重，趋势拐点反应比普通均线更灵敏")
          (vwap "均价" "量价均线 (VWAP)：按成交量加权的真实资金换手均价，机构常用多空分界"))
        (mapcar (lambda (e)
                  (list (car e)
                        (or (plist-get (cdr e) :label) (symbol-name (car e)))
                        "用户注册自定义主图叠加指标"))
                egaf-market--custom-indicators)))
      :id 'mkt-mind-group :st st :label-size 9.5 :label-gap 7.0 :item-gap 3.0)
     (egaf-market-ui--meta-sep st 10.0)
     (egaf-market-ui--control-group
      "副图"
      (mapcar
       (lambda (si)
         (let* ((k (nth 0 si))
                (lbl (nth 1 si))
                (tip (nth 2 si))
                (on-p (not (null (memq k eff-subs)))))
           (egaf-market-ui--chip
            lbl :id (intern (format "mkt-sind-%s" k))
            :st st :active on-p
            :height 19.0 :pad-x 6.5 :radius 3.5 :font-size 10.0
            :tooltip tip
            :on-click (lambda (_e) (egaf-market-ui-toggle-sub-ind app k)))))
       '((vol  "成交量" "成交量 (VOL)：红绿成交量柱与5/10均量线，放量突破更可靠 · 点击可多选上下并列显示")
         (macd "MACD"   "趋势指标 (MACD)：DIF上穿DEA(金叉)且红柱放大代表中期趋势走强 · 点击可多选上下并列显示")
         (kdj  "KDJ"    "波段超买超卖 (KDJ)：20以下金叉常有超跌反弹，80以上注意短线过热 · 点击可多选上下并列显示")
         (rsi  "RSI"    "强弱指标 (RSI)：50以上偏多头强势，70以上超买，30以下超卖 · 点击可多选上下并列显示")))
      :id 'mkt-sind-group :st st :label-size 9.5 :label-gap 7.0 :item-gap 3.0))))

(defun egaf-market-ui--collect-symbol-price-lines (app sym up-color down-color st)
  "Collect active real/paper holding cost, plan, alert, and drawing lines for SYM."
  (when (and app sym)
    (let ((lines nil)
          (show-cost (egaf-get app :show-cost-line t))
          (rh-items (plist-get (egaf-get app :real-holdings) :items))
          (pf (egaf-get app :portfolio))
          (alerts (egaf-get app :alerts))
          (drawings (plist-get (egaf-get app :kline) :drawings))
          (acc (egaf-style-get st :accent))
          (warn (egaf-style-get st :warning))
          (real-cost-px nil))
      (when show-cost
        (dolist (rh rh-items)
          (when (and (equal (plist-get rh :symbol) sym)
                     (numberp (plist-get rh :cost))
                     (> (plist-get rh :cost) 0)
                     (numberp (plist-get rh :qty))
                     (> (plist-get rh :qty) 0))
            (setq real-cost-px (float (plist-get rh :cost)))
            (push (list :price real-cost-px
                        :label (format "实盘成本 %s"
                                       (egaf-market-ui--fmt-price real-cost-px))
                        :color acc)
                  lines))))
      (dolist (pos (plist-get pf :positions))
        (when (equal (plist-get pos :symbol) sym)
          (when (and show-cost
                     (numberp (plist-get pos :entry))
                     (not (and real-cost-px
                               (< (abs (- (float (plist-get pos :entry)) real-cost-px)) 1e-4))))
            (push (list :price (plist-get pos :entry) :label "模拟成本" :color acc) lines))
          (when (and (numberp (plist-get pos :stop)) (> (plist-get pos :stop) 0))
            (push (list :price (plist-get pos :stop) :label "止损" :color down-color) lines))
          (when (and (numberp (plist-get pos :target)) (> (plist-get pos :target) 0))
            (push (list :price (plist-get pos :target) :label "目标" :color up-color) lines))))
      (dolist (pl (plist-get pf :plans))
        (when (and (equal (plist-get pl :symbol) sym) (numberp (plist-get pl :trigger)))
          (push (list :price (plist-get pl :trigger) :label "条件单" :color warn) lines)))
      (dolist (al alerts)
        (when (and (equal (plist-get al :symbol) sym)
                   (plist-get al :enabled)
                   (not (plist-get al :triggered))
                   (member (plist-get al :kind) '("price_above" "price_below"))
                   (numberp (plist-get al :threshold)))
          (push (list :price (plist-get al :threshold)
                      :label (if (equal (plist-get al :kind) "price_below") "预警≤" "预警≥")
                      :color warn)
                lines)))
      (dolist (dr drawings)
        (when (and (or (null (plist-get dr :kind))
                       (equal (plist-get dr :kind) "hline"))
                   (numberp (plist-get dr :price)))
          (push (list :price (plist-get dr :price)
                      :label (or (plist-get dr :label) "画线")
                      :color "#38bdf8")
                lines)))
      (nreverse lines))))

(defun egaf-market-ui--compute-cyq (bar-vec end-idx y-lo y-hi)
  "Compute 40-bin triangular turnover-decay CYQ chip profile up to END-IDX."
  (let* ((nbins 40)
         (span (max 1e-4 (- (float y-hi) (float y-lo))))
         (bstep (/ span (float nbins)))
         (i0 (max 0 (- end-idx 110)))
         (n (max 1 (- end-idx i0)))
         (vsum 0.0)
         (bins (make-vector nbins 0.0))
         (kvec (make-vector nbins 0.0)))
    (cl-loop for i from i0 below end-idx do
             (setq vsum (+ vsum (max 1.0 (float (or (plist-get (aref bar-vec i) :volume) 1.0))))))
    (let ((avg-v (max 1.0 (/ vsum (float n)))))
      (cl-loop
       for i from i0 below end-idx do
       (let* ((b (aref bar-vec i))
              (c (float (or (plist-get b :close) 0.0)))
              (hi (max c (float (or (plist-get b :high) c))))
              (lo (min c (float (or (plist-get b :low) c))))
              (vol (max 1.0 (float (or (plist-get b :volume) 1.0))))
              (tw (min 0.26 (max 0.015 (* 0.042 (/ vol avg-v)))))
              (decay (- 1.0 tw))
              (b0 (min (1- nbins) (max 0 (floor (/ (- lo y-lo) bstep)))))
              (b1 (min (1- nbins) (max b0 (floor (/ (- hi y-lo) bstep)))))
              (inv-hw (/ 1.0 (+ (max (* 0.5 bstep) (* 0.55 (max (- hi c) (- c lo)))) bstep)))
              (ksum 0.0))
         (dotimes (bi nbins)
           (aset bins bi (* (aref bins bi) decay)))
         (let ((bi b0))
           (while (<= bi b1)
             (let* ((px (+ y-lo (* (+ bi 0.5) bstep)))
                    (kw (max 0.12 (- 1.0 (* (abs (- px c)) inv-hw)))))
               (aset kvec bi kw)
               (setq ksum (+ ksum kw)
                     bi (1+ bi)))))
         (when (> ksum 0.0)
           (let ((scale (/ tw ksum))
                 (bi b0))
             (while (<= bi b1)
               (aset bins bi (+ (aref bins bi) (* (aref kvec bi) scale)))
               (setq bi (1+ bi))))))))
    (let ((last-c (float (or (plist-get (aref bar-vec (max 0 (1- end-idx))) :close) 0.0)))
          (tot-w 0.0)
          (max-w 1e-6)
          (prof-w 0.0)
          (cost-sum 0.0))
      (dotimes (bi nbins)
        (let ((w (aref bins bi))
              (px (+ y-lo (* (+ bi 0.5) bstep))))
          (setq tot-w (+ tot-w w)
                max-w (max max-w w)
                cost-sum (+ cost-sum (* w px)))
          (when (<= px last-c)
            (setq prof-w (+ prof-w w)))))
      (let ((acc 0.0)
            (p05 y-lo)
            (p95 y-hi)
            (got05 nil)
            (got95 nil))
        (when (> tot-w 0.0)
          (dotimes (bi nbins)
            (setq acc (+ acc (/ (aref bins bi) tot-w)))
            (let ((px (+ y-lo (* (+ bi 0.5) bstep))))
              (when (and (not got05) (>= acc 0.05))
                (setq p05 px got05 t))
              (when (and (not got95) (>= acc 0.95))
                (setq p95 px got95 t)))))
        (list :bins bins :nbins nbins :max-w max-w :bstep bstep
              :profit-pct (if (> tot-w 0.0) (* 100.0 (/ prof-w tot-w)) 50.0)
              :avg-cost (if (> tot-w 0.0) (/ cost-sum tot-w) last-c)
              :p05 p05 :p95 p95
              :conc90 (* 100.0 (/ (- p95 p05) (max 1e-4 (+ p95 p05)))))))))

(defun egaf-market-ui--collect-symbol-trade-markers (app sym)
  "Collect buy/sell K-line markers for SYM from backtest and trade ledgers."
  (when (and app sym)
    (let ((markers nil)
          (bt-open (egaf-get app :backtest-open nil))
          (bt (egaf-get app :backtest-data))
          (rh (egaf-get app :real-holdings))
          (pf (egaf-get app :portfolio)))
      (when (and bt-open bt (equal (plist-get bt :symbol) sym))
        (dolist (m (plist-get bt :markers))
          (push m markers)))
      (dolist (tx (plist-get rh :txns))
        (when (and (equal (plist-get tx :symbol) sym)
                   (member (plist-get tx :action) '("buy" "sell")))
          (push (list :day (or (plist-get tx :date) "")
                      :side (if (equal (plist-get tx :action) "sell") "S" "B")
                      :price (plist-get tx :price)
                      :label (if (equal (plist-get tx :action) "sell") "实卖" "实买"))
                markers)))
      (dolist (tr (plist-get pf :trades))
        (when (equal (plist-get tr :symbol) sym)
          (let ((ts (or (plist-get tr :ts) (plist-get tr :time) "")))
            (when (>= (length ts) 10)
              (push (list :day (substring ts 0 10)
                          :side (if (member (plist-get tr :side) '("sell" "short")) "S" "B")
                          :price (plist-get tr :price)
                          :label (if (member (plist-get tr :side) '("sell" "short")) "模卖" "模买"))
                    markers)))))
      (nreverse markers))))

(defun egaf-market-ui--intraday-1d-slot (bar session-kind fallback-idx)
  "Map `1d' intraday BAR timestamp (`HH:MM') to true X-axis slot for SESSION-KIND.
Guarantees every timestamp (`09:30', `11:30/13:00', `14:00', `15:00', `16:00')
always lands on its exact fixed X-axis tick even if bars have sparse minutes
or missing segments."
  (if (null session-kind)
      fallback-idx
    (let* ((ts (or (plist-get bar :day) (plist-get bar :full_time) ""))
           (hm (and (>= (length ts) 5)
                    (string-match "\\([0-9]\\{2\\}\\):\\([0-9]\\{2\\}\\)\\'" ts)
                    (cons (string-to-number (match-string 1 ts))
                          (string-to-number (match-string 2 ts)))))
           (mins (and hm (+ (* 60 (car hm)) (cdr hm)))))
      (if (null mins)
          fallback-idx
        (pcase session-kind
          ('cn-auc
           (cond
            ((< mins 570) (max 0 (min 14 (- mins 555))))
            ((<= mins 690) (+ 15 (- mins 570)))
            ((< mins 780) 135)
            (t (min 255 (+ 135 (max 1 (- mins 780)))))))
          ('cn-1d
           (cond
            ((<= mins 690) (max 0 (min 120 (- mins 570))))
            ((< mins 780) 120)
            (t (min 240 (+ 120 (max 1 (- mins 780)))))))
          ('hk-1d
           (cond
            ((<= mins 720) (max 0 (min 150 (- mins 570))))
            ((< mins 780) 150)
            (t (min 330 (+ 150 (max 1 (- mins 780)))))))
          ('us-pp
           (max 0 (min 960 (- mins 240))))
          ('us-1d
           (max 0 (min 390 (- mins 570))))
          (_ fallback-idx))))))

(defun egaf-market-ui--nearest-1d-bar-index (bar-vec start-idx cnt target-slot session-kind)
  "Find relative index `0..CNT-1' in BAR-VEC closest to TARGET-SLOT."
  (if (or (null session-kind) (<= cnt 1))
      (min (max 0 target-slot) (max 0 (1- cnt)))
    (let ((best-rel 0)
          (best-dist 1000000))
      (dotimes (i cnt)
        (let* ((b (aref bar-vec (+ start-idx i)))
               (sl (egaf-market-ui--intraday-1d-slot b session-kind i))
               (dist (abs (- sl target-slot))))
          (when (<= dist best-dist)
            (setq best-dist dist
                  best-rel i))))
      best-rel)))

(defun egaf-market-ui--prepare-visible-overlays
    (eff-overlays bar-vec start-idx vis-n intra-p period prev-close bg-col
                  &optional overlay-align overlay-anchor-day)
  "Align comparison EFF-OVERLAYS onto visible `[START-IDX .. START-IDX+VIS-N)'.
- On `1d' intraday, anchors both main stock and overlay to `prev_close'.
- On multi-bar K-lines:
  * `locked' (default): resolves OVERLAY-ANCHOR-DAY across full BAR-VEC so
    proportional scale `anchor-main / base-ov' stays invariant across all zoom
    levels and pan offsets (zero vertical jumping when zooming).
  * `latest': anchors at the latest matched bar in BAR-VEC (zoom-invariant).
  * `visible-start' (or `5d'): anchors at the first matched visible bar."
  (when (and (consp eff-overlays) (> vis-n 2))
    (let* ((total (length bar-vec))
           (is-1d (and intra-p (equal period "1d")))
           (eff-align (cond (intra-p 'visible-start)
                            ((memq overlay-align '(locked latest visible-start))
                             overlay-align)
                            (t 'locked)))
           (ref-1d (and is-1d
                        (if (and (numberp prev-close) (> prev-close 0))
                            (float prev-close)
                          (float (or (plist-get (aref bar-vec start-idx) :open)
                                     (plist-get (aref bar-vec start-idx) :close)
                                     0.0)))))
           (prepared nil))
      (dolist (ov eff-overlays)
        (let ((obars (plist-get ov :bars)))
          (when (consp obars)
            (let ((ov-ht (make-hash-table :test #'equal))
                  (anchor-abs-i nil)
                  (anchor-rel-i nil)
                  (anchor-day nil)
                  (anchor-main nil)
                  (base-ov nil)
                  (ov-prev (plist-get ov :prev-close))
                  (pts nil)
                  (last-ov-pct nil))
              (dolist (ob obars)
                (when-let* ((od (plist-get ob :day))
                            (oc (plist-get ob :close)))
                  (when (and (numberp oc) (> oc 0))
                    (puthash od (float oc) ov-ht))))
              ;; 1. Resolve global zoom-invariant anchor for `locked' or `latest'
              (cond
               ((and (not intra-p) (eq eff-align 'latest))
                (let ((ai (1- total)))
                  (while (and (>= ai 0) (null base-ov))
                    (let* ((b (aref bar-vec ai))
                           (bd (plist-get b :day))
                           (mc (plist-get b :close))
                           (oc (and bd (gethash bd ov-ht))))
                      (when (and (numberp mc) (> mc 0) (numberp oc) (> oc 0))
                        (setq anchor-abs-i ai
                              anchor-day bd
                              anchor-main (float mc)
                              base-ov (float oc))))
                    (setq ai (1- ai)))))
               ((and (not intra-p)
                     (eq eff-align 'locked)
                     (stringp overlay-anchor-day)
                     (not (string-empty-p overlay-anchor-day)))
                (let ((ai 0)
                      (first-any-i nil)
                      (first-any-d nil)
                      (first-any-m nil)
                      (first-any-o nil))
                  (while (and (< ai total) (null base-ov))
                    (let* ((b (aref bar-vec ai))
                           (bd (plist-get b :day))
                           (mc (plist-get b :close))
                           (oc (and bd (gethash bd ov-ht))))
                      (when (and (stringp bd)
                                 (numberp mc) (> mc 0)
                                 (numberp oc) (> oc 0))
                        (unless first-any-i
                          (setq first-any-i ai
                                first-any-d bd
                                first-any-m (float mc)
                                first-any-o (float oc)))
                        (unless (string< bd overlay-anchor-day)
                          (setq anchor-abs-i ai
                                anchor-day bd
                                anchor-main (float mc)
                                base-ov (float oc)))))
                    (setq ai (1+ ai)))
                  (when (and (null base-ov) first-any-i)
                    (setq anchor-abs-i first-any-i
                          anchor-day first-any-d
                          anchor-main first-any-m
                          base-ov first-any-o)))))
              ;; 2. Project visible `[start-idx .. start-idx + vis-n)' using anchor
              (dotimes (i vis-n)
                (let* ((abs-i (+ start-idx i))
                       (b (aref bar-vec abs-i))
                       (bd (plist-get b :day))
                       (mc (plist-get b :close))
                       (ov-c (and bd (gethash bd ov-ht))))
                  (when (and (numberp ov-c) (> ov-c 0)
                             (or is-1d (and (numberp mc) (> mc 0))))
                    (unless base-ov
                      (setq anchor-abs-i abs-i
                            anchor-day bd
                            anchor-main (if is-1d ref-1d (float mc))
                            base-ov (if (and is-1d (numberp ov-prev) (> ov-prev 0))
                                        (float ov-prev)
                                      (float ov-c))))
                    (when (and (numberp anchor-main) (> anchor-main 0.0)
                               (numberp base-ov) (> base-ov 0.0))
                      (let* ((ov-pct (/ (- (float ov-c) base-ov) base-ov))
                             (mpx (* anchor-main (+ 1.0 ov-pct))))
                        (when (> mpx 0.0)
                          (setq last-ov-pct (* 100.0 ov-pct))
                          (push (list i b mpx (* 100.0 ov-pct)) pts)))))))
              (when (integerp anchor-abs-i)
                (let ((ri (- anchor-abs-i start-idx)))
                  (when (and (>= ri 0) (< ri vis-n))
                    (setq anchor-rel-i ri))))
              (when (>= (length pts) 2)
                (push (list :label (or (plist-get ov :label) "对比")
                            :color (egaf-color-legible
                                    (or (plist-get ov :color) "#22d3ee") bg-col 3.8)
                            :align eff-align
                            :anchor-abs-i anchor-abs-i
                            :anchor-i anchor-rel-i
                            :anchor-day anchor-day
                            :anchor-main anchor-main
                            :base-ov base-ov
                            :first-pct (nth 3 (car (last pts)))
                            :last-pct last-ov-pct
                            :samples (nreverse pts))
                      prepared))))))
      (nreverse prepared))))

(defun egaf-market-ui--decollide-overlay-labels (labels min-y max-y min-gap)
  "De-collide right-edge overlay LABELS vertically inside `[MIN-Y, MAX-Y]'."
  (if (<= (length labels) 1)
      labels
    (let* ((sorted (sort (copy-sequence labels)
                         (lambda (a b) (< (nth 1 a) (nth 1 b)))))
           (prev-y -1e9))
      (dolist (it sorted)
        (let ((ny (max (float min-y)
                       (min (float max-y)
                            (max (float (nth 1 it)) (+ prev-y min-gap))))))
          (setf (nth 1 it) ny)
          (setq prev-y ny)))
      ;; Second upward pass if bottom labels clamped at `max-y'
      (let ((next-y 1e9))
        (dolist (it (reverse sorted))
          (when (> (nth 1 it) (- next-y min-gap))
            (setf (nth 1 it) (max (float min-y) (- next-y min-gap))))
          (setq next-y (nth 1 it))))
      sorted)))

(egaf-defcomponent egaf-market-chart-base (&key app bar-vec-ref hist-rev live-split-p geom-ref
                                                symbol period mode prev-close
                                                main-ind sub-ind sub-inds show-cyq
                                                price-lines drawings draw-anchor note-dates
                                                trade-markers
                                                overlays overlay-align overlay-anchor-day
                                                overlay-bars overlay-name
                                                ruler-a ruler-b
                                                up-color down-color decimals key)
  "Memoized static candlestick and multi-row stacked indicator GPU history layer."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (intra-p (egaf-market-ui--intraday-mode-p mode period))
         (raw-off (if app (egaf-get app :chart-offset 0) 0))
         (raw-cnt (if app (egaf-get app :chart-count 90) 90))
         (cmd-cache (egaf-use-ref :base-cmd-cache nil))
         (cyq-cache (egaf-use-ref :base-cyq-cache nil))
         (bg-col (egaf-style-get st :bg))
         (eff-overlays
          (or (and (consp overlays) overlays)
              (when (consp overlay-bars)
                (list (list :label (or overlay-name "对比")
                            :color "#22d3ee"
                            :bars overlay-bars)))))
         (c1 (egaf-color-legible "#eab308" bg-col 3.6))
         (c2 (egaf-color-legible "#38bdf8" bg-col 3.6))
         (c3 (egaf-color-legible "#a855f7" bg-col 3.6))
         (c4 (egaf-color-legible "#f97316" bg-col 3.6)))
    (egaf-vector
     :key (or key 'kline-vec) :id 'mkt-kline-vector
     :width 'fill :height 'fill :flex 1.0 :view-box 'pixel
     :pointer-events 'none
     :render
     (lambda (w h)
       (let* ((bar-vec (or (and bar-vec-ref (egaf-untracked (egaf-value bar-vec-ref))) []))
              (total (length bar-vec))
              (win (egaf-market-ui--chart-window total intra-p raw-off raw-cnt))
              (start-idx (nth 0 win))
              (end-idx (nth 1 win))
              (vis-n (max 1 (nth 2 win)))
              (eff-off (nth 3 win))
              (max-off (nth 4 win))
              (split-p (and live-split-p (>= vis-n 2)))
              (draw-n (if split-p (1- vis-n) vis-n))
              (ckey (list hist-rev split-p start-idx vis-n period intra-p main-ind sub-ind sub-inds show-cyq
                          prev-close price-lines drawings draw-anchor note-dates
                          eff-overlays overlay-align overlay-anchor-day ruler-a ruler-b
                          up-color down-color decimals bg-col
                          (round (* w 2.0)) (round (* h 2.0))))
              (cached (egaf-untracked (egaf-value cmd-cache))))
         (cond
          ((= total 0) nil)
          ((and cached (equal (car cached) ckey))
           (egaf-untracked (egaf-set-value geom-ref (cadr cached)))
           (cddr cached))
          (t
           (let* ((cmds nil)
                  (axis-w (if (< w 460.0) 50.0 60.0))
                  (plot-w (max 60.0 (- w axis-w 4.0)))
                  (show-main-hdr (and app (not intra-p)))
                  (top-pad (if show-main-hdr 21.0 10.0))
                  (bot-axis-h 18.0)
                  (usable-h (max 44.0 (- h top-pad bot-axis-h)))
                  (sub-hdr-h (if (< usable-h 115.0) 4.0 16.0))
                  (max-panes (cond ((or intra-p (null app) (< usable-h 210.0)) 1)
                                   ((< usable-h 300.0) 2)
                                   ((< usable-h 380.0) 3)
                                   (t 4)))
                  (eff-subs (if (or intra-p (null app))
                                (list (if intra-p 'vol (or sub-ind (car sub-inds) 'vol)))
                              (seq-take (or (and (consp sub-inds) sub-inds)
                                            (list (or sub-ind 'vol)))
                                        max-panes)))
                  (n-subs (max 1 (length eff-subs)))
                  (price-ratio (pcase n-subs (1 0.72) (2 0.58) (3 0.50) (_ 0.44)))
                  (min-sub-each (if (< usable-h 115.0) 20.0 32.0))
                  (price-h (max 24.0 (min (* usable-h price-ratio)
                                          (- usable-h (* min-sub-each n-subs)))))
                  (sep-y (+ top-pad price-h))
                  (rem-sub-h (max (* 14.0 n-subs) (- usable-h price-h)))
                  (pane-step (/ rem-sub-h (float n-subs)))
                  (sub-top (+ sep-y sub-hdr-h))
                  (sub-h (max 10.0 (- pane-step sub-hdr-h 2.0)))
                  (sub-panes
                   (cl-loop for sk in eff-subs for ki from 0
                            for psy = (+ sep-y (* ki pane-step))
                            for pst = (+ psy sub-hdr-h)
                            for psh = (max 10.0 (- pane-step sub-hdr-h 2.0))
                            collect (list :ind sk :idx ki :sep-y psy :sub-top pst :sub-h psh
                                          :close-x (when (and app (not intra-p) (> n-subs 1))
                                                     (- plot-w 20.0)))))
                  (sym-str (downcase (or symbol "")))
                  (cn-auc-p (and intra-p (equal period "1d") (<= total 260)
                                 (string-match-p "\\`\\(sh\\|sz\\|bj\\)" sym-str)
                                 (> vis-n 0)
                                 (let ((d0 (or (plist-get (aref bar-vec start-idx) :day) "")))
                                   (and (stringp d0)
                                        (not (string< d0 "09:15"))
                                        (string< d0 "09:30")))))
                  (cn-1d-p (and intra-p (equal period "1d") (<= total 260)
                                (string-match-p "\\`\\(sh\\|sz\\|bj\\)" sym-str)))
                  (hk-1d-p (and intra-p (equal period "1d") (<= total 335)
                                (string-prefix-p "hk" sym-str)))
                  (us-eq-p (and intra-p (equal period "1d")
                                (string-prefix-p "yh_" sym-str)
                                (not (string-prefix-p "yh_^" sym-str))
                                (not (string-match-p "\\(=x\\|=f\\|dx-y\\.nyb\\|\\^tnx\\|-usd\\)\\'" sym-str))))
                  (us-pp-p (and us-eq-p (> vis-n 0)
                                (or (> total 395)
                                    (let* ((b0 (aref bar-vec start-idx))
                                           (b1 (aref bar-vec (1- end-idx)))
                                           (d0 (or (plist-get b0 :day) ""))
                                           (d1 (or (plist-get b1 :day) "")))
                                      (or (member (plist-get b0 :session) '("pre" "post"))
                                          (member (plist-get b1 :session) '("pre" "post"))
                                          (and (= (length d0) 5) (string< d0 "09:30"))
                                          (and (= (length d1) 5) (string< "16:00" d1)))))))
                  (us-1d-p (and intra-p (equal period "1d") (not us-pp-p) (<= total 395)
                                (string-prefix-p "yh_" sym-str)
                                (not (string-match-p "\\(=x\\|=f\\|dx-y\\.nyb\\|\\^tnx\\|-usd\\)\\'" sym-str))))
                  (fixed-1d-ticks
                   (cond (cn-auc-p `((0.0 . "09:15")
                                     (,(/ 15.0 256.0) . "09:30")
                                     (,(/ 75.0 256.0) . "10:30")
                                     (,(/ 135.0 256.0) . "11:30/13:00")
                                     (,(/ 195.0 256.0) . "14:00")
                                     (1.0 . "15:00")))
                         (cn-1d-p '((0.0 . "09:30") (0.25 . "10:30") (0.50 . "11:30/13:00")
                                    (0.75 . "14:00") (1.0 . "15:00")))
                         (hk-1d-p '((0.0 . "09:30") (0.2273 . "10:45") (0.4545 . "12:00/13:00")
                                    (0.7273 . "14:30") (1.0 . "16:00")))
                         (us-pp-p `((0.0 . "04:00")
                                    (,(/ 330.0 960.0) . "09:30")
                                    (,(/ 525.0 960.0) . "12:45")
                                    (,(/ 720.0 960.0) . "16:00")
                                    (1.0 . "20:00")))
                         (us-1d-p '((0.0 . "09:30") (0.2308 . "11:00") (0.4615 . "12:30")
                                    (0.6923 . "14:00") (1.0 . "16:00")))))
                  (slot-n (cond (cn-auc-p (max vis-n 256))
                                (cn-1d-p (max vis-n 241))
                                (hk-1d-p (max vis-n 331))
                                (us-pp-p (max vis-n 961))
                                (us-1d-p (max vis-n 391))
                                (t vis-n)))
                  (intra-1d-kind (cond (cn-auc-p 'cn-auc)
                                       (cn-1d-p  'cn-1d)
                                       (hk-1d-p  'hk-1d)
                                       (us-pp-p  'us-pp)
                                       (us-1d-p  'us-1d)
                                       (t nil)))
                  (p-min 1e18)
                  (p-max -1e18)
                  (v-max 1.0)
                  (hi-i 0)
                  (lo-i 0)
                  (raw-hi -1e18)
                  (raw-lo 1e18))
             ;; 1. Compute Y-axis bounds over full visible slice `[start-idx .. end-idx)'.
             ;; On intraday line charts (`intra-p'), ONLY plotted `:close' and `:avg'
             ;; determine vertical bounds (never invisible intra-minute `:high'/`:low'
             ;; wicks), guaranteeing 100% identical Y-axis height across SQLite, RPC,
             ;; and Eastmoney SSE streams.
             (dotimes (i vis-n)
               (let* ((b (aref bar-vec (+ start-idx i)))
                      (ohlc (egaf-market-ui--bar-ohlc b))
                      (c (nth 3 ohlc))
                      (hi (if intra-p c (nth 1 ohlc)))
                      (lo (if intra-p c (nth 2 ohlc)))
                      (vol (float (or (plist-get b :volume) 0.0))))
                 (when (> hi 0.0)
                   (when (> hi raw-hi) (setq raw-hi hi hi-i i))
                   (when (> hi p-max) (setq p-max hi)))
                 (when (> lo 0.0)
                   (when (< lo raw-lo) (setq raw-lo lo lo-i i))
                   (when (< lo p-min) (setq p-min lo)))
                 (when (> vol v-max) (setq v-max vol))
                 (if intra-p
                     (when-let* ((av (plist-get b :avg)))
                       (when (> av 0.0)
                         (setq p-max (max p-max av) p-min (min p-min av))))
                   (dolist (mk (pcase main-ind
                                 ('boll '(:boll_up :boll_dn))
                                 ('ema '(:ema12 :ema26 :ema50))
                                 ('vwap '(:vwap :ma20))
                                 ('ma '(:ma5 :ma10 :ma20 :ma60))))
                     (when-let* ((mv (plist-get b mk)))
                       (when (> mv 0.0)
                         (setq p-max (max p-max mv) p-min (min p-min mv))))))))
             (let ((prep-overlays
                    (egaf-market-ui--prepare-visible-overlays
                     eff-overlays bar-vec start-idx vis-n
                     intra-p period prev-close bg-col
                     overlay-align overlay-anchor-day)))
               (dolist (pov prep-overlays)
                 (dolist (smp (plist-get pov :samples))
                   (let ((mpx (nth 2 smp)))
                     (setq p-max (max p-max mpx)
                           p-min (min p-min mpx)))))
               (when (>= p-min p-max)
                 (setq p-min 0.0 p-max 1.0 raw-lo 0.0 raw-hi 1.0))
               (let* ((p-min-data p-min)
                      (p-max-data p-max))
                 (setq v-max (* v-max 1.12))
                 (when (and intra-p (numberp prev-close) (> prev-close 0))
                   (let ((dev (max (* prev-close 0.004)
                                   (abs (- p-max prev-close))
                                   (abs (- prev-close p-min)))))
                     (setq p-max (+ prev-close (* dev 1.08))
                           p-min (max 0.0 (- prev-close (* dev 1.08))))))
                 (let* ((span (max 1e-4 (- p-max p-min)))
                        (top-hr (if (consp prep-overlays) 0.14 0.06))
                        (y-hi (if intra-p p-max (+ p-max (* span top-hr))))
                        (y-lo (if intra-p p-min (max 0.0 (- p-min (* span 0.06)))))
                        (y-span (max 1e-4 (- y-hi y-lo)))
                        (price-to-y (lambda (p)
                                      (+ top-pad (* price-h (- 1.0 (/ (- (float p) y-lo) y-span))))))
                        (step (/ plot-w (float (max 1 slot-n))))
                        (body-w (max 1.4 (min 13.0 (* step 0.70))))
                        (grid-col (egaf-style-get st :border-subtle))
                        (border-col (egaf-style-get st :border))
                        (muted-col (egaf-style-get st :text-muted))
                        (ref-px (if (and (numberp prev-close) (> prev-close 0))
                                    (float prev-close)
                                  (float (or (plist-get (aref bar-vec start-idx) :open) 0.0))))
                        (last-b (aref bar-vec (1- end-idx)))
                        (last-c (float (or (plist-get last-b :close) ref-px)))
                        (ov-ref-main (and (not intra-p)
                                          (consp prep-overlays)
                                          (plist-get (car prep-overlays) :anchor-main)))
                        (dec (egaf-market-ui--price-decimals
                              (or (and (> ref-px 0.0) ref-px) last-c) decimals))
                        (intra-up-p (>= last-c ref-px))
                        (geom (list :w w :h h :axis-w axis-w :plot-w plot-w
                                    :top-pad top-pad :bot-axis-h bot-axis-h
                                    :sep-y sep-y :sub-top sub-top :sub-h sub-h :price-h price-h
                                    :y-lo y-lo :y-hi y-hi :y-span y-span
                                    :p-min-data p-min-data :p-max-data p-max-data
                                    :raw-lo raw-lo :raw-hi raw-hi :hi-i hi-i :lo-i lo-i
                                    :v-max v-max :step step :body-w body-w :slot-n slot-n
                                    :intra-1d-kind intra-1d-kind
                                    :intra-up-p intra-up-p :dec dec
                                    :sub-panes sub-panes
                                    :start start-idx :end end-idx :count vis-n
                                    :total total :offset eff-off :max-offset max-off)))
                   ;; 2. Gridlines & Right Price Gutter (+ Left `%Chg' Axis on Intraday OR `+对比' K-Lines)
                   (push (list :line :x1 plot-w :y1 0.0 :x2 plot-w :y2 h
                               :stroke border-col :line-width 1.0)
                         cmds)
                   (push (list :line :x1 0.0 :y1 sep-y :x2 w :y2 sep-y
                               :stroke border-col :line-width 1.0)
                         cmds)
                   (dotimes (gi 5)
                     (let* ((frac (/ (float gi) 4.0))
                            (gy (+ top-pad (* price-h frac)))
                            (gp (- y-hi (* y-span frac)))
                            (kline-ov-pct
                             (and (not intra-p)
                                  (numberp ov-ref-main) (> ov-ref-main 0.0)
                                  (* 100.0 (/ (- gp ov-ref-main) ov-ref-main))))
                            (py (if kline-ov-pct
                                    (cond ((= gi 0) (+ gy 1.0))
                                          ((= gi 4) (- gy 11.5))
                                          (t        (- gy 4.5)))
                                  gy)))
                       (push (list :line :x1 0.0 :y1 gy :x2 plot-w :y2 gy
                                   :stroke grid-col :line-width 1.0)
                             cmds)
                       (push (list :text :x (- w 4.0) :y py
                                   :text (egaf-market-ui--fmt-price gp dec)
                                   :size (if kline-ov-pct 9.1 9.5) :font nfont
                                   :color (if (and intra-p (numberp prev-close) (> prev-close 0))
                                              (cond ((> gp (+ prev-close 1e-4)) up-color)
                                                    ((< gp (- prev-close 1e-4)) down-color)
                                                    (t muted-col))
                                            muted-col)
                                   :align 'right :valign 'middle)
                             cmds)
                       ;; On K-lines with `+对比', stack cumulative `%` right underneath
                       ;; each price tick inside the dedicated right axis gutter so zero
                       ;; text ever collides with leftmost candles or high/low callouts.
                       (when kline-ov-pct
                         (let ((pcol (cond ((> kline-ov-pct 0.02) up-color)
                                           ((< kline-ov-pct -0.02) down-color)
                                           (t muted-col)))
                               (pcy (cond ((= gi 0) (+ gy 11.0))
                                          ((= gi 4) (- gy 1.5))
                                          (t        (+ gy 5.5)))))
                           (push (list :text :x (- w 4.0) :y pcy
                                       :text (egaf-market-ui--fmt-pct kline-ov-pct)
                                       :size 8.4 :font nfont :color pcol
                                       :align 'right :valign 'middle)
                                 cmds)))
                       (when (and intra-p (numberp prev-close) (> prev-close 0) (>= plot-w 340.0))
                         (let* ((pct (* 100.0 (/ (- gp prev-close) prev-close)))
                                (pcol (cond ((> pct 0.02) up-color)
                                            ((< pct -0.02) down-color)
                                            (t muted-col))))
                           (push (list :text :x 5.0 :y (if (= gi 4) (- gy 6.0) (if (= gi 0) (+ gy 5.0) gy))
                                       :text (egaf-market-ui--fmt-pct pct)
                                       :size 9.0 :font nfont :color pcol
                                       :align 'left :valign 'middle)
                                 cmds)))))
                 ;; 3. Main Series: Dual-Axis Intraday (`分时'/`5日') OR Candlesticks + Overlays
                 (if intra-p
                     (let* ((p-pts nil)
                            (avg-pts nil)
                            (lcol (if intra-up-p up-color down-color))
                            (area-fill (egaf-color-alpha lcol 0.09)))
                       (when cn-auc-p
                         (let ((auc-w (* 15.0 step))
                               (ac-col (egaf-style-get st :accent)))
                           (push (list :rect :x 0.0 :y top-pad :w auc-w
                                       :h (- h top-pad bot-axis-h)
                                       :fill (egaf-color-alpha ac-col (if (egaf-style-get st :dark) 0.075 0.05)))
                                 cmds)
                           (push (list :line :x1 auc-w :y1 top-pad :x2 auc-w :y2 (- h bot-axis-h)
                                       :stroke (egaf-color-alpha ac-col 0.45) :line-width 1.0)
                                 cmds)))
                       (when us-pp-p
                         (let* ((pre-x (* plot-w (/ 330.0 960.0)))
                                (post-x (* plot-w (/ 720.0 960.0)))
                                (zone-h (- h top-pad bot-axis-h))
                                (ac-col (egaf-style-get st :accent))
                                (z-fill (egaf-color-alpha
                                         ac-col (if (egaf-style-get st :dark) 0.06 0.042)))
                                (z-line (egaf-color-alpha ac-col 0.35)))
                           (push (list :rect :x 0.0 :y top-pad :w pre-x :h zone-h :fill z-fill)
                                 cmds)
                           (push (list :rect :x post-x :y top-pad :w (- plot-w post-x)
                                       :h zone-h :fill z-fill)
                                 cmds)
                           (push (list :line :x1 pre-x :y1 top-pad :x2 pre-x :y2 (- h bot-axis-h)
                                       :stroke z-line :line-width 1.0)
                                 cmds)
                           (push (list :line :x1 post-x :y1 top-pad :x2 post-x :y2 (- h bot-axis-h)
                                       :stroke z-line :line-width 1.0)
                                 cmds)
                           (when (>= plot-w 360.0)
                             (push (list :text :x (* 0.5 pre-x) :y (+ top-pad 9.0)
                                         :text "盘前 Pre" :size 8.8 :font nfont
                                         :color muted-col :align 'center :valign 'middle)
                                   cmds)
                             (push (list :text :x (+ post-x (* 0.5 (- plot-w post-x)))
                                         :y (+ top-pad 9.0)
                                         :text "盘后 Post" :size 8.8 :font nfont
                                         :color muted-col :align 'center :valign 'middle)
                                   cmds))))
                       (when fixed-1d-ticks
                         (dolist (sp fixed-1d-ticks)
                           (let* ((sx (* plot-w (car sp)))
                                  (lbl (cdr sp))
                                  (auc-0915 (and cn-auc-p (equal lbl "09:15")))
                                  (auc-0930 (and cn-auc-p (equal lbl "09:30")))
                                  (mid-break-p (string-match-p "/" lbl))
                                  (tx (cond (auc-0915 16.0)
                                            (auc-0930 (max 52.0 sx))
                                            (t (min (- plot-w 22.0) (max 22.0 sx))))))
                             (when (and (> (car sp) 0.01) (< (car sp) 0.99) (not auc-0930))
                               (push (list :line :x1 sx :y1 top-pad :x2 sx :y2 (- h bot-axis-h)
                                           :stroke (if mid-break-p border-col grid-col)
                                           :line-width 1.0)
                                     cmds))
                             (unless (and auc-0915 (< plot-w 380.0))
                               (push (list :text :x tx
                                           :y (- h 8.0) :text lbl
                                           :size 9.5 :font nfont :color muted-col
                                           :align 'center :valign 'middle)
                                     cmds)))))
                       (when (and (>= ref-px y-lo) (<= ref-px y-hi))
                         (let ((ry (funcall price-to-y ref-px)))
                           (push (list :line :x1 0.0 :y1 ry :x2 plot-w :y2 ry
                                       :stroke (egaf-color-alpha (egaf-style-get st :text-secondary) 0.45)
                                       :line-width 1.0)
                                 cmds)))
                       (let ((cur-d "")
                             (cum-pw 0.0)
                             (cum-w 0.0)
                             (lead-b 0.0))
                         (dotimes (i draw-n)
                           (let* ((b (aref bar-vec (+ start-idx i)))
                                  (c (float (or (plist-get b :close) ref-px)))
                                  (ft (or (plist-get b :full_time) (plist-get b :day) ""))
                                  (dk (cond ((and (>= (length ft) 10)
                                                  (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}" ft))
                                             (substring ft 0 10))
                                            ((and (>= (length ft) 5)
                                                  (string-match-p "\\`[0-9]\\{2\\}-[0-9]\\{2\\} " ft))
                                             (substring ft 0 5))
                                            (t "")))
                                  (_ (when (and (not (string-empty-p dk)) (not (equal dk cur-d)))
                                       (setq cur-d dk cum-pw 0.0 cum-w 0.0 lead-b 0.0)))
                                  (v (plist-get b :volume))
                                  (vw (if (and (numberp v) (> v 0.0)) (float v) 1.0))
                                  (_ (setq cum-pw (+ cum-pw (* c vw))
                                           cum-w (+ cum-w vw)))
                                  (calc-av (/ cum-pw (max 1.0 cum-w)))
                                  (raw-av (plist-get b :avg))
                                  (av (if (and (numberp raw-av)
                                               (> raw-av (* 0.5 c))
                                               (< raw-av (* 1.5 c)))
                                          (progn
                                            (setq lead-b (- (float raw-av) calc-av))
                                            (float raw-av))
                                        (+ calc-av lead-b)))
                                  (slot-i (egaf-market-ui--intraday-1d-slot b intra-1d-kind i))
                                  (cx (+ (* slot-i step) (* 0.5 step))))
                             (push (list cx (funcall price-to-y c)) p-pts)
                             (push (list cx (funcall price-to-y av)) avg-pts)
                             (when (and (null fixed-1d-ticks)
                                        (or (= i 0) (= i (1- draw-n))
                                            (and (< i (- vis-n (max 10 (/ vis-n 6))))
                                                 (= (mod i (max 1 (/ vis-n 4))) 0))))
                               (push (list :text :x (min (- plot-w 28.0) (max 28.0 cx))
                                           :y (- h 8.0)
                                           :text (or (plist-get b :day) "")
                                           :size 9.5 :font nfont :color muted-col
                                           :align 'center :valign 'middle)
                                     cmds)))))
                       (setq p-pts (nreverse p-pts)
                             avg-pts (nreverse avg-pts))
                       (when (>= (length p-pts) 2)
                         (let* ((area-pts (if (<= (length p-pts) 96)
                                              p-pts
                                            (let ((acc nil) (idx 0) (last-i (1- (length p-pts))))
                                              (dolist (pt p-pts)
                                                (when (or (= idx 0) (= idx last-i) (= (mod idx 2) 0))
                                                  (push pt acc))
                                                (setq idx (1+ idx)))
                                              (nreverse acc)))))
                           (cl-loop for p on area-pts while (cdr p)
                                    for a = (car p) for b = (cadr p) do
                                    (push (list :triangle :p0 a :p1 (list (car a) sep-y)
                                                :p2 (list (car b) sep-y) :fill area-fill)
                                          cmds)
                                    (push (list :triangle :p0 a :p1 (list (car b) sep-y)
                                                :p2 b :fill area-fill)
                                          cmds))))
                       (when (>= (length avg-pts) 2)
                         (push (list :polyline :points avg-pts :stroke c1 :line-width 1.35)
                               cmds))
                       (when (>= (length p-pts) 2)
                         (push (list :polyline :points p-pts :stroke lcol :line-width 1.65)
                               cmds))
                       ;; Multi-series intraday relative `%` overlay curves (`+对比' on `分时' / `5日')
                       (when (consp prep-overlays)
                         (let ((end-labels nil)
                               (legend-x 52.0))
                           (dolist (pov prep-overlays)
                             (let* ((oname (plist-get pov :label))
                                    (ov-col (plist-get pov :color))
                                    (last-ov-pct (plist-get pov :last-pct))
                                    (ov-pts
                                     (mapcar
                                      (lambda (smp)
                                        (let* ((i (nth 0 smp))
                                               (b (nth 1 smp))
                                               (mpx (nth 2 smp))
                                               (slot-i (egaf-market-ui--intraday-1d-slot b intra-1d-kind i))
                                               (cx (+ (* slot-i step) (* 0.5 step)))
                                               (oy (min (- sep-y 4.0)
                                                        (max (+ top-pad 4.0)
                                                             (funcall price-to-y mpx)))))
                                          (list cx oy)))
                                      (plist-get pov :samples))))
                               (when (>= (length ov-pts) 2)
                                 (let* ((last-pt (car (last ov-pts)))
                                        (ltxt (format "%s %s"
                                                      oname
                                                      (egaf-market-ui--fmt-pct last-ov-pct))))
                                   (push (list :polyline :points ov-pts
                                               :stroke ov-col :line-width 1.45)
                                         cmds)
                                   (push (list (min (- plot-w 6.0) (+ (car last-pt) 4.0))
                                               (- (cadr last-pt) 6.0)
                                               ltxt ov-col)
                                         end-labels)
                                   (when (< (+ legend-x 90.0) (- plot-w 20.0))
                                     (push (list :rect :x legend-x :y (+ top-pad 3.5)
                                                 :w 7.0 :h 2.5 :radius 1.0 :fill ov-col)
                                           cmds)
                                     (push (list :text :x (+ legend-x 10.0) :y (+ top-pad 5.0)
                                                 :text ltxt :size 9.2 :font nfont
                                                 :weight 'bold :color ov-col
                                                 :align 'left :valign 'middle)
                                           cmds)
                                     (setq legend-x (+ legend-x 22.0
                                                       (* 6.2 (string-width ltxt)))))))))
                           (dolist (lb (egaf-market-ui--decollide-overlay-labels
                                        (nreverse end-labels) (+ top-pad 11.0) (- sep-y 8.0) 12.5))
                             (push (list :text :x (nth 0 lb) :y (nth 1 lb)
                                         :text (nth 2 lb)
                                         :size 9.3 :font nfont :weight 'bold :color (nth 3 lb)
                                         :align 'right)
                                   cmds))))
                       ;; When NOT split (`compact' or 1-bar morning start), draw tip & price pill here
                       (when (and (not split-p) (consp p-pts))
                         (let* ((tip (car (last p-pts)))
                                (tx (car tip))
                                (ty (min (- sep-y 8.0) (max (+ top-pad 8.0) (cadr tip)))))
                           (push (list :line :x1 0.0 :y1 (cadr tip) :x2 plot-w :y2 (cadr tip)
                                       :stroke (egaf-color-alpha lcol 0.34) :line-width 1.0)
                                 cmds)
                           (when (or (< vis-n slot-n)
                                     (and intra-1d-kind
                                          (< (egaf-market-ui--intraday-1d-slot
                                              (aref bar-vec (1- end-idx))
                                              intra-1d-kind (1- draw-n))
                                             (1- slot-n))))
                             (push (list :circle :cx tx :cy (cadr tip) :r 6.4
                                         :fill (egaf-color-alpha lcol 0.22))
                                   cmds)
                             (push (list :circle :cx tx :cy (cadr tip) :r 2.8
                                         :fill lcol)
                                   cmds))
                           (push (list :rect :x (+ plot-w 1.0) :y (- ty 9.0)
                                       :w (- w plot-w 1.0) :h 18.0 :fill bg-col)
                                 cmds)
                           (push (list :rect :x (+ plot-w 2.5) :y (- ty 8.0)
                                       :w (max 36.0 (- w plot-w 5.0)) :h 16.0 :radius 2.5
                                       :fill lcol)
                                 cmds)
                           (push (list :text :x (- w 6.0) :y ty
                                       :text (egaf-market-ui--fmt-price last-c dec)
                                       :size 9.5 :font nfont :weight 'bold :color "#ffffff"
                                       :align 'right :valign 'middle)
                                 cmds))))
                   ;; Candlestick bars (vertical wicks emitted as 4-float `:rect' boxes!)
                   (let ((label-stride (max 1 (/ vis-n (if (< plot-w 480.0) 3 5))))
                         (hollow-up-p (>= body-w 4.0)))
                     (dotimes (i draw-n)
                       (let* ((b (aref bar-vec (+ start-idx i)))
                              (ohlc (egaf-market-ui--bar-ohlc b))
                              (o (nth 0 ohlc))
                              (hi (nth 1 ohlc))
                              (lo (nth 2 ohlc))
                              (c (nth 3 ohlc))
                              (up-p (>= c o))
                              (col (if up-p up-color down-color))
                              (cx (+ (* i step) (* 0.5 step)))
                              (y-o (funcall price-to-y o))
                              (y-c (funcall price-to-y c))
                              (y-h (funcall price-to-y hi))
                              (y-l (funcall price-to-y lo))
                              (top-y (min y-o y-c))
                              (bh-px (max 1.4 (abs (- y-c y-o)))))
                         (push (list :rect :x (- cx 0.58) :y y-h
                                     :w 1.16 :h (max 1.0 (- y-l y-h)) :fill col)
                               cmds)
                         (if (and up-p hollow-up-p (> bh-px 2.2))
                             (push (list :rect :x (- cx (* 0.5 body-w)) :y top-y
                                         :w body-w :h bh-px
                                         :fill bg-col :stroke col :line-width 1.25)
                                   cmds)
                           (push (list :rect :x (- cx (* 0.5 body-w)) :y top-y
                                       :w body-w :h bh-px :fill col)
                                 cmds))
                         (when (or (= i 0) (= i (1- draw-n))
                                   (and (< i (- vis-n (max 6 (/ vis-n 7))))
                                        (> i (max 4 (/ vis-n 10)))
                                        (= (mod i label-stride) 0)))
                           (push (list :text :x (min (- plot-w 34.0) (max 34.0 cx))
                                       :y (- h 8.5)
                                       :text (or (plist-get b :day) "")
                                       :size 9.5 :font nfont :color muted-col
                                       :align 'center :valign 'middle)
                                 cmds)))))
                   ;; Main Overlays (`MA' / `BOLL' / `EMA' / `VWAP' / custom Elisp registry)
                   (let ((pl-stride (if (< step 3.4) 2 1))
                         (last-i (1- draw-n))
                         (custom-ind (cdr (assq main-ind egaf-market--custom-indicators))))
                     (if custom-ind
                         (let* ((fn (plist-get custom-ind :fn))
                                (vals (and (functionp fn) (ignore-errors (vconcat (funcall fn bar-vec)))))
                                (ccol (egaf-color-legible (or (plist-get custom-ind :color) "#22d3ee") bg-col 3.6))
                                (pts nil))
                           (when (and (vectorp vals) (> (length vals) 0))
                             (dotimes (i draw-n)
                               (let ((idx (+ start-idx i)))
                                 (when (< idx (length vals))
                                   (let ((mv (aref vals idx)))
                                     (when (numberp mv)
                                       (push (list (+ (* i step) (* 0.5 step))
                                                   (funcall price-to-y mv))
                                             pts))))))
                             (when (>= (length pts) 2)
                               (push (list :polyline :points (nreverse pts)
                                           :stroke ccol :line-width 1.6)
                                     cmds))))
                       (dolist (spec (pcase main-ind
                                       ('boll `((:boll_mid ,c1) (:boll_up ,c2) (:boll_dn ,c3)))
                                       ('ema `((:ema12 ,c1) (:ema26 ,c2) (:ema50 ,c3)))
                                       ('vwap `((:vwap ,c2) (:ma20 ,c1)))
                                       ('ma `((:ma5 ,c1) (:ma10 ,c4) (:ma20 ,c2) (:ma60 ,c3)))))
                         (let ((mk (car spec))
                               (mcol (cadr spec))
                               (pts nil))
                           (dotimes (i draw-n)
                             (when (or (= pl-stride 1)
                                       (= i 0)
                                       (= i last-i)
                                       (= (mod (+ start-idx i) pl-stride) 0))
                               (when-let* ((mv (plist-get (aref bar-vec (+ start-idx i)) mk)))
                                 (push (list (+ (* i step) (* 0.5 step))
                                             (funcall price-to-y mv))
                                       pts))))
                           (when (>= (length pts) 2)
                             (push (list :polyline :points (nreverse pts)
                                         :stroke mcol :line-width 1.3)
                                   cmds))))))
                   ;; High / Low Callout Labels in visible window
                   (let ((hx (+ (* hi-i step) (* 0.5 step)))
                         (hy (funcall price-to-y raw-hi))
                         (lx (+ (* lo-i step) (* 0.5 step)))
                         (ly (funcall price-to-y raw-lo)))
                     (push (list :text :x (if (> hx (* 0.72 plot-w)) (- hx 4.0) (+ hx 4.0))
                                 :y (max 8.0 (- hy 6.0))
                                 :text (egaf-market-ui--fmt-price raw-hi dec)
                                 :size 9.5 :font nfont :weight 'bold :color up-color
                                 :align (if (> hx (* 0.72 plot-w)) 'right 'left))
                           cmds)
                     (push (list :text :x (if (> lx (* 0.72 plot-w)) (- lx 4.0) (+ lx 4.0))
                                 :y (min (- sep-y 7.0) (+ ly 7.0))
                                 :text (egaf-market-ui--fmt-price raw-lo dec)
                                 :size 9.5 :font nfont :weight 'bold :color down-color
                                 :align (if (> lx (* 0.72 plot-w)) 'right 'left))
                           cmds))
                   ;; Subtle Bottom Timeline Scrollbar Thumb when history > visible count
                   (when (> total vis-n)
                     (let* ((track-y (- h 2.2))
                            (thumb-w (max 24.0 (* plot-w (/ (float vis-n) (float total)))))
                            (avail-x (max 1.0 (- plot-w thumb-w)))
                            (pos-frac (/ (float start-idx) (float (max 1 (- total vis-n)))))
                            (thumb-x (* avail-x pos-frac)))
                       (push (list :rect :x 0.0 :y track-y :w plot-w :h 2.0
                                   :fill (egaf-color-alpha border-col 0.35))
                             cmds)
                       (push (list :rect :x thumb-x :y track-y :w thumb-w :h 2.0 :radius 1.0
                                   :fill (egaf-color-alpha (egaf-style-get st :accent)
                                                           (if (> eff-off 0) 0.80 0.42)))
                             cmds)))
                   ;; 3b. Multi-Series Normalized `%` Relative Performance Overlays (`+对比')
                   (when (consp prep-overlays)
                     (let* ((first-pov (car prep-overlays))
                            (eff-al (plist-get first-pov :align))
                            (anc-main (plist-get first-pov :anchor-main))
                            (anc-day (or (plist-get first-pov :anchor-day) ""))
                            (first-vis-c (float (or (plist-get (aref bar-vec start-idx) :close)
                                                    anc-main 0.0)))
                            (main-win-pct
                             (cond
                              ((and (eq eff-al 'latest)
                                    (> first-vis-c 0.0) (numberp anc-main) (> anc-main 0.0))
                               (* 100.0 (/ (- last-c first-vis-c) first-vis-c)))
                              ((and (numberp anc-main) (> anc-main 0.0))
                               (* 100.0 (/ (- last-c anc-main) anc-main)))
                              (t nil)))
                            (end-labels nil)
                            (legend-x 8.0))
                       ;; 0.00% anchor baseline across plot
                       (when (and (numberp anc-main) (>= anc-main y-lo) (<= anc-main y-hi))
                         (let ((by0 (funcall price-to-y anc-main)))
                           (push (list :line :x1 0.0 :y1 by0 :x2 plot-w :y2 by0
                                       :stroke (egaf-color-alpha
                                                (egaf-style-get st :text-secondary) 0.34)
                                       :line-width 1.0)
                                 cmds)))
                       ;; Show baseline anchor date & main stock's cumulative `%` change
                       (when (and (numberp main-win-pct) (< (+ legend-x 170.0) (- plot-w 20.0)))
                         (let* ((prefix-cn (pcase eff-al
                                             ('locked "基准 ")
                                             ('latest "末日对齐 ")
                                             (_       "起点 ")))
                                (base-lbl (concat prefix-cn anc-day))
                                (mpct-str (egaf-market-ui--fmt-pct main-win-pct))
                                (main-lbl (format "本股 %s" mpct-str))
                                (mcol (cond ((> main-win-pct 0.02) up-color)
                                            ((< main-win-pct -0.02) down-color)
                                            (t muted-col)))
                                (bw (+ (if (eq eff-al 'latest) 46.0 23.0)
                                       (* 5.55 (length anc-day))))
                                (mw (+ 24.5 (* 5.75 (length mpct-str)))))
                           (push (list :text :x legend-x :y (+ top-pad 6.5)
                                       :text base-lbl :size 9.0 :font nfont
                                       :color (egaf-style-get st :text-muted)
                                       :align 'left :valign 'middle)
                                 cmds)
                           (push (list :text :x (+ legend-x bw 8.0) :y (+ top-pad 6.5)
                                       :text main-lbl :size 9.2 :font nfont
                                       :weight 'bold :color mcol
                                       :align 'left :valign 'middle)
                                 cmds)
                           (setq legend-x (+ legend-x bw 8.0 mw 14.0))))
                       (dolist (pov prep-overlays)
                         (let* ((oname (plist-get pov :label))
                                (ov-col (plist-get pov :color))
                                (anc-rel-i (plist-get pov :anchor-i))
                                (pov-anc-main (plist-get pov :anchor-main))
                                (disp-ov-pct
                                 (if (eq eff-al 'latest)
                                     ;; Under `latest', show visible-window cumulative `%` return
                                     ;; from leftmost visible bar to rightmost bar while keeping curve
                                     ;; anchored at latest close!
                                     (let* ((smps (plist-get pov :samples))
                                            (m0 (nth 2 (car smps)))
                                            (m1 (nth 2 (car (last smps)))))
                                       (if (and (numberp m0) (> m0 0.0) (numberp m1))
                                           (* 100.0 (/ (- m1 m0) m0))
                                         (plist-get pov :last-pct)))
                                   (plist-get pov :last-pct)))
                                (ov-pts
                                 (mapcar
                                  (lambda (smp)
                                    (let* ((i (nth 0 smp))
                                           (mpx (nth 2 smp))
                                           (oy (min (- sep-y 4.0)
                                                    (max (+ top-pad 4.0)
                                                         (funcall price-to-y mpx)))))
                                      (list (+ (* i step) (* 0.5 step)) oy)))
                                  (plist-get pov :samples))))
                           (when (>= (length ov-pts) 2)
                             (let* ((last-pt (car (last ov-pts)))
                                    (ltxt (format "%s %s"
                                                  oname
                                                  (egaf-market-ui--fmt-pct disp-ov-pct))))
                               (push (list :polyline :points ov-pts
                                           :stroke ov-col :line-width 1.45)
                                     cmds)
                               ;; Crisp 0.00% anchor dot pinned to the exact anchor candle
                               ;; whenever that anchor date lies inside the visible viewport!
                               (when (and (integerp anc-rel-i)
                                          (numberp pov-anc-main)
                                          (>= pov-anc-main y-lo)
                                          (<= pov-anc-main y-hi))
                                 (push (list :circle
                                             :cx (+ (* anc-rel-i step) (* 0.5 step))
                                             :cy (funcall price-to-y pov-anc-main)
                                             :r 2.8 :fill ov-col)
                                       cmds))
                               (push (list (min (- plot-w 6.0) (+ (car last-pt) 4.0))
                                           (- (cadr last-pt) 6.0)
                                           ltxt ov-col)
                                     end-labels)
                               (when (< (+ legend-x 90.0) (- plot-w 20.0))
                                 (push (list :rect :x legend-x :y (+ top-pad 5.0)
                                             :w 7.0 :h 2.5 :radius 1.0 :fill ov-col)
                                       cmds)
                                 (push (list :text :x (+ legend-x 10.0) :y (+ top-pad 6.5)
                                             :text ltxt :size 9.2 :font nfont
                                             :weight 'bold :color ov-col
                                             :align 'left :valign 'middle)
                                       cmds)
                                 (setq legend-x (+ legend-x 22.0
                                                   (* 6.2 (string-width ltxt)))))))))
                       (dolist (lb (egaf-market-ui--decollide-overlay-labels
                                    (nreverse end-labels) (+ top-pad 16.0) (- sep-y 8.0) 12.5))
                         (push (list :text :x (nth 0 lb) :y (nth 1 lb)
                                     :text (nth 2 lb)
                                     :size 9.3 :font nfont :weight 'bold :color (nth 3 lb)
                                     :align 'right)
                               cmds))))
                   ;; 3c. Org Research Note Timeline Anchors (`◆') + Trade/Backtest `B/S' Markers + Events
                   (when (consp note-dates)
                     (let ((nset (make-hash-table :test #'equal))
                           (ncol (egaf-color-legible "#fbbf24" bg-col 3.8)))
                       (dolist (nd note-dates) (puthash nd t nset))
                       (dotimes (i vis-n)
                         (let* ((b (aref bar-vec (+ start-idx i)))
                                (d (plist-get b :day)))
                           (when (and d (gethash d nset))
                             (let ((cx (+ (* i step) (* 0.5 step)))
                                   (ny (- sep-y 6.0)))
                               (push (list :circle :cx cx :cy ny :r 3.2 :fill ncol) cmds)))))))
                   (when (consp trade-markers)
                     (let ((by-day (make-hash-table :test #'equal)))
                       (dolist (tm trade-markers)
                         (when-let* ((td (plist-get tm :day)))
                           (push tm (gethash td by-day))))
                       (dotimes (i vis-n)
                         (let* ((b (aref bar-vec (+ start-idx i)))
                                (d (plist-get b :day))
                                (mlist (and d (gethash d by-day))))
                           (dolist (tm mlist)
                             (let* ((side (or (plist-get tm :side) "B"))
                                    (buy-p (equal side "B"))
                                    (cx (+ (* i step) (* 0.5 step)))
                                    (ref-p (float (or (plist-get b (if buy-p :low :high))
                                                      (plist-get b :close) 0.0)))
                                    (py (funcall price-to-y ref-p))
                                    (my (if buy-p
                                            (min (- sep-y 11.0) (+ py 12.0))
                                          (max (+ top-pad 11.0) (- py 12.0))))
                                    (mcol (if buy-p up-color down-color)))
                               (push (list :rect :x (- cx 7.0) :y (- my 6.5)
                                           :w 14.0 :h 13.0 :radius 3.0
                                           :fill mcol)
                                     cmds)
                               (push (list :text :x cx :y my
                                           :text side :size 8.5 :font nfont :weight 'bold
                                           :color "#ffffff" :align 'center :valign 'middle)
                                     cmds)))))))
                   ;; 3d. Interactive Two-Bar Range Ruler (`区间测距尺')
                   (when (integerp ruler-a)
                     (let* ((ia (min (1- total) (max 0 ruler-a)))
                            (ib (min (1- total) (max 0 (or ruler-b ia))))
                            (i0 (min ia ib))
                            (i1 (max ia ib)))
                       (when (and (<= i0 (1- end-idx)) (>= i1 start-idx))
                         (let* ((ba (aref bar-vec ia))
                                (bb (aref bar-vec ib))
                                (ca (float (or (plist-get ba :close) 0.0)))
                                (cb (float (or (plist-get bb :close) 0.0)))
                                (dpct (if (> ca 0) (* 100.0 (/ (- cb ca) ca)) 0.0))
                                (dpx (- cb ca))
                                (rcol (if (>= dpct 0) up-color down-color))
                                (r-hi -1e18)
                                (r-lo 1e18)
                                (r-amt 0.0)
                                (vi0 (max 0 (- i0 start-idx)))
                                (vi1 (min (1- vis-n) (- i1 start-idx)))
                                (x0 (+ (* vi0 step) (* 0.5 step)))
                                (x1 (+ (* vi1 step) (* 0.5 step)))
                                (ya (funcall price-to-y ca))
                                (yb (funcall price-to-y cb)))
                           (cl-loop for k from i0 to i1 do
                                    (let ((bk (aref bar-vec k)))
                                      (setq r-hi (max r-hi (float (or (plist-get bk :high) cb)))
                                            r-lo (min r-lo (float (or (plist-get bk :low) cb)))
                                            r-amt (+ r-amt (float (or (plist-get bk :amount) 0.0))))))
                           (push (list :rect :x (min x0 x1) :y top-pad
                                       :w (max 2.0 (abs (- x1 x0))) :h price-h
                                       :fill (egaf-color-alpha rcol 0.11))
                                 cmds)
                           (push (list :line :x1 x0 :y1 ya :x2 x1 :y2 yb
                                       :stroke rcol :line-width 1.4)
                                 cmds)
                           (push (list :circle :cx x0 :cy ya :r 3.2 :fill rcol) cmds)
                           (when (integerp ruler-b)
                             (push (list :circle :cx x1 :cy yb :r 3.2 :fill rcol) cmds)
                             (let* ((amp (if (> r-lo 0) (* 100.0 (/ (- r-hi r-lo) r-lo)) 0.0))
                                    (msg (format "%s→%s · %d根 · %s (%+.2f) · 振幅%.1f%%%s"
                                                 (or (plist-get ba :day) "")
                                                 (or (plist-get bb :day) "")
                                                 (1+ (- i1 i0))
                                                 (egaf-market-ui--fmt-pct dpct)
                                                 dpx amp
                                                 (if (> r-amt 0)
                                                     (format " · 额%s" (egaf-market-ui--fmt-compact r-amt))
                                                   "")))
                                    (bw (min (- plot-w 12.0) (max 210.0 (+ 20.0 (* 6.2 (string-width msg))))))
                                    (bx (min (- plot-w bw 6.0)
                                             (max 6.0 (- (* 0.5 (+ x0 x1)) (* 0.5 bw))))))
                               (push (list :rect :x bx :y (+ top-pad 4.0) :w bw :h 20.0
                                           :radius 3.5
                                           :fill (if (egaf-style-get st :dark) "#1e293bee" "#0f172aee")
                                           :stroke rcol :line-width 1.0)
                                     cmds)
                               (push (list :text :x (+ bx (* 0.5 bw)) :y (+ top-pad 14.0)
                                           :text msg :size 9.5 :font nfont :weight 'bold
                                           :color "#ffffff" :align 'center :valign 'middle)
                                     cmds))))))))
                   ;; 3e. Horizontal Price Lines (`持仓成本 / 止损 / 目标 / 条件单 / 预警 / 画线')
                   (dolist (pl price-lines)
                     (let ((lpx (plist-get pl :price))
                           (llbl (string-trim (or (plist-get pl :label) "")))
                           (lcol (or (plist-get pl :color) "#38bdf8")))
                       (when (and (numberp lpx) (>= lpx y-lo) (<= lpx y-hi))
                         (let* ((ly (funcall price-to-y lpx))
                                (px-s (egaf-market-ui--fmt-price lpx dec))
                                (disp-lbl (if (or (string-empty-p llbl)
                                                  (string-match-p "[0-9]\\.[0-9]" llbl))
                                              (if (string-empty-p llbl) px-s llbl)
                                            (format "%s %s" llbl px-s))))
                           (push (list :line :x1 0.0 :y1 ly :x2 plot-w :y2 ly
                                       :stroke (egaf-color-alpha lcol 0.62) :line-width 1.0)
                                 cmds)
                           (push (list :text :x 6.0 :y (max (+ top-pad 8.0) (- ly 6.0))
                                       :text disp-lbl
                                       :size 9.0 :font nfont :weight 'bold :color lcol)
                                 cmds)))))
                   ;; 3e-2. Two-Point Trendline Rays & Fibonacci Retracement Bands (`drawings.json')
                   (when (and (not intra-p) (or drawings draw-anchor))
                     (let ((day-idx-fn
                            (lambda (ds)
                              (when (and (stringp ds) (not (string-empty-p ds)))
                                (let ((found nil))
                                  (dotimes (bi total)
                                    (when (equal (plist-get (aref bar-vec bi) :day) ds)
                                      (setq found bi)))
                                  found)))))
                       (dolist (dr drawings)
                         (let ((dk (plist-get dr :kind))
                               (ia (funcall day-idx-fn (plist-get dr :date_a)))
                               (ib (funcall day-idx-fn (plist-get dr :date_b)))
                               (pa (plist-get dr :price_a))
                               (pb (plist-get dr :price_b)))
                           (when (and ia ib (numberp pa) (numberp pb))
                             (let* ((xa (+ (* (- ia start-idx) step) (* 0.5 step)))
                                    (xb (+ (* (- ib start-idx) step) (* 0.5 step)))
                                    (ya (funcall price-to-y pa))
                                    (yb (funcall price-to-y pb)))
                               (cond
                                ((equal dk "trend")
                                 (let* ((dx (- xb xa))
                                        (dy (- yb ya))
                                        (ray-p (plist-get dr :ray))
                                        (x-end (if (and ray-p (> (abs dx) 1.0) (> xb xa))
                                                   plot-w
                                                 xb))
                                        (y-end (if (and ray-p (> (abs dx) 1.0) (> xb xa))
                                                   (+ ya (* dy (/ (- plot-w xa) dx)))
                                                 yb))
                                        (cx1 (min plot-w (max 0.0 xa)))
                                        (cx2 (min plot-w (max 0.0 x-end))))
                                   (when (and (>= (max xa x-end) 0.0) (<= (min xa x-end) plot-w))
                                     (let ((cy1 (min sep-y (max top-pad
                                                                (if (> (abs dx) 1.0)
                                                                    (+ ya (* dy (/ (- cx1 xa) dx)))
                                                                  ya))))
                                           (cy2 (min sep-y (max top-pad
                                                                (if (> (abs dx) 1.0)
                                                                    (+ ya (* dy (/ (- cx2 xa) dx)))
                                                                  y-end)))))
                                       (push (list :line :x1 cx1 :y1 cy1 :x2 cx2 :y2 cy2
                                                   :stroke c2 :line-width 1.55)
                                             cmds)
                                       (when (and (>= xa 0.0) (<= xa plot-w) (>= ya top-pad) (<= ya sep-y))
                                         (push (list :circle :cx xa :cy ya :r 3.2 :fill c2) cmds))
                                       (when (and (>= xb 0.0) (<= xb plot-w) (>= yb top-pad) (<= yb sep-y))
                                         (push (list :circle :cx xb :cy yb :r 3.2 :fill c2) cmds))))))
                                ((equal dk "fib")
                                 (let ((x-left (max 0.0 (min xa xb plot-w)))
                                       (y382 (funcall price-to-y (+ pb (* 0.382 (- pa pb)))))
                                       (y618 (funcall price-to-y (+ pb (* 0.618 (- pa pb))))))
                                   (when (< x-left (- plot-w 8.0))
                                     (let ((bt (min sep-y (max top-pad (min y382 y618))))
                                           (bb (min sep-y (max top-pad (max y382 y618)))))
                                       (when (> (- bb bt) 1.5)
                                         (push (list :rect :x x-left :y bt :w (- plot-w x-left) :h (- bb bt)
                                                     :fill (egaf-color-alpha c1 0.07))
                                               cmds)))
                                     (dolist (lv '((0.0 . "0.0%") (0.236 . "23.6%") (0.382 . "38.2%")
                                                   (0.5 . "50.0%") (0.618 . "61.8%") (0.786 . "78.6%")
                                                   (1.0 . "100%")))
                                       (let* ((fpx (+ pb (* (car lv) (- pa pb))))
                                              (fy (funcall price-to-y fpx))
                                              (key-lv (member (car lv) '(0.382 0.5 0.618)))
                                              (fcol (if key-lv c1 c2)))
                                         (when (and (>= fy top-pad) (<= fy sep-y))
                                           (push (list :line :x1 x-left :y1 fy :x2 plot-w :y2 fy
                                                       :stroke (egaf-color-alpha fcol (if key-lv 0.72 0.45))
                                                       :line-width (if key-lv 1.15 0.9))
                                                 cmds)
                                           (push (list :text :x (min (- plot-w 92.0) (+ x-left 6.0))
                                                       :y (max (+ top-pad 7.0) (- fy 5.0))
                                                       :text (format "Fib %s (%s)" (cdr lv) (egaf-market-ui--fmt-price fpx dec))
                                                       :size 8.6 :font nfont :weight (if key-lv 'bold 'normal)
                                                       :color fcol :align 'left)
                                                 cmds)))))))))))
                       (when draw-anchor
                         (let* ((ai (or (plist-get draw-anchor :idx)
                                        (funcall day-idx-fn (plist-get draw-anchor :date))))
                                (ap (plist-get draw-anchor :price)))
                           (when (and ai (numberp ap))
                             (let ((ax (+ (* (- ai start-idx) step) (* 0.5 step)))
                                   (ay (funcall price-to-y ap)))
                               (when (and (>= ax 0.0) (<= ax plot-w) (>= ay top-pad) (<= ay sep-y))
                                 (push (list :circle :cx ax :cy ay :r 4.2 :fill c1) cmds))
                               (push (list :rect :x 10.0 :y (+ top-pad 4.0) :w 238.0 :h 19.0 :radius 3.5
                                           :fill (egaf-style-get st :accent))
                                     cmds)
                               (push (list :text :x 129.0 :y (+ top-pad 13.5)
                                           :text "画线已定起点: 请点击第二个锚点 (ESC取消)"
                                           :size 9.5 :weight 'bold :color "#ffffff"
                                           :align 'center :valign 'middle)
                                     cmds))))))))
                   ;; 3f. Right-Side GPU Chip Distribution Profile (`CYQ 筹码分布峰')
                   (when (and show-cyq (not intra-p) (>= plot-w 340.0) (> end-idx 5))
                     (let* ((cyq-key (list hist-rev end-idx (round (* y-lo 200.0)) (round (* y-hi 200.0))))
                            (prev-cyq (egaf-untracked (egaf-value cyq-cache)))
                            (cyq (if (and prev-cyq (equal (car prev-cyq) cyq-key))
                                     (cdr prev-cyq)
                                   (let ((res (egaf-market-ui--compute-cyq bar-vec end-idx y-lo y-hi)))
                                     (egaf-untracked (egaf-set-value cyq-cache (cons cyq-key res)))
                                     res)))
                            (cbins (plist-get cyq :bins))
                            (nb (plist-get cyq :nbins))
                            (mw (plist-get cyq :max-w))
                            (bst (plist-get cyq :bstep))
                            (prof-pct (plist-get cyq :profit-pct))
                            (avg-c (plist-get cyq :avg-cost))
                            (conc90 (plist-get cyq :conc90))
                            (cyq-w (min 124.0 (* plot-w 0.24)))
                            (trap-col (egaf-color-legible "#38bdf8" bg-col 3.4))
                            (prof-fill (egaf-color-alpha up-color 0.44))
                            (trap-fill (egaf-color-alpha trap-col 0.36))
                            (bar-h (max 1.5 (- (/ price-h (float nb)) 1.1))))
                       (dotimes (bi nb)
                         (let* ((w-val (aref cbins bi))
                                (bw (* cyq-w (/ w-val mw)))
                                (px (+ y-lo (* (+ bi 0.5) bst)))
                                (by (funcall price-to-y px))
                                (prof-p (<= px last-c)))
                           (when (> bw 1.2)
                             (push (list :rect :x (- plot-w bw) :y (- by (* 0.5 bar-h))
                                         :w bw :h bar-h
                                         :fill (if prof-p prof-fill trap-fill))
                                   cmds))))
                       (when (and (>= avg-c y-lo) (<= avg-c y-hi))
                         (let ((ay (funcall price-to-y avg-c)))
                           (push (list :line :x1 (- plot-w cyq-w 6.0) :y1 ay :x2 plot-w :y2 ay
                                       :stroke c1 :line-width 1.35)
                                 cmds)
                           (push (list :text :x (- plot-w 4.0) :y (max (+ top-pad 8.0) (- ay 6.0))
                                       :text (format "均成本 %s" (egaf-market-ui--fmt-price avg-c dec))
                                       :size 8.8 :font nfont :weight 'bold :color c1 :align 'right)
                                 cmds)))
                       (let ((hud-txt (format "获利%.1f%% · 90%%集中%.1f%%" prof-pct conc90)))
                         (push (list :rect :x (- plot-w 136.0) :y (- sep-y 19.0)
                                     :w 132.0 :h 16.0 :radius 3.0
                                     :fill (egaf-color-alpha bg-col 0.82)
                                     :stroke border-col :line-width 0.8)
                               cmds)
                         (push (list :text :x (- plot-w 70.0) :y (- sep-y 11.0)
                                     :text hud-txt :size 8.8 :font nfont :weight 'bold
                                     :color (if (>= prof-pct 50.0) up-color trap-col)
                                     :align 'center :valign 'middle)
                               cmds))))
                 ;; 4. Rightmost Visible Close Horizontal Line + Right-Axis Highlight Pill
                 ;; (only for non-split candlestick; intraday draws its pill above)
                 (unless (or split-p intra-p)
                   (let* ((ref-o (float (or (plist-get last-b :open) last-c)))
                          (lcol (if (>= last-c ref-o) up-color down-color))
                          (ly (funcall price-to-y last-c))
                          (ty (min (- sep-y 8.0) (max (+ top-pad 8.0) ly))))
                     (push (list :line :x1 0.0 :y1 ly :x2 plot-w :y2 ly
                                 :stroke (egaf-color-alpha lcol 0.36) :line-width 1.0)
                           cmds)
                     (push (list :rect :x (+ plot-w 1.0) :y (- ty 9.0)
                                 :w (- w plot-w 1.0) :h 18.0 :fill bg-col)
                           cmds)
                     (push (list :rect :x (+ plot-w 2.5) :y (- ty 8.0)
                                 :w (max 36.0 (- w plot-w 5.0)) :h 16.0 :radius 2.5
                                 :fill lcol)
                           cmds)
                     (push (list :text :x (- w 6.0) :y ty
                                 :text (egaf-market-ui--fmt-price last-c dec)
                                 :size 9.5 :font nfont :weight 'bold :color "#ffffff"
                                 :align 'right :valign 'middle)
                           cmds)))
                 ;; 4b. Top-left In-Canvas Main Overlay Legend + Top-Right Panned Range Badge (0px layout shift!)
                 (when show-main-hdr
                   (let* ((prev-lb (and (>= end-idx 2) (aref bar-vec (- end-idx 2))))
                          (mtel (egaf-market-ui--format-bar-telemetry
                                 last-b prev-lb nil prev-close main-ind
                                 up-color down-color st dec)))
                     (push (list :text :x 8.0 :y 10.0
                                 :text (nth 3 mtel)
                                 :size 9.5 :font nfont :color c1 :valign 'middle)
                           cmds))
                   (when (> eff-off 0)
                     (let* ((first-b (aref bar-vec start-idx))
                            (rc0 (float (or (plist-get first-b :open) (plist-get first-b :close) 0.0)))
                            (rc1 (float (or (plist-get last-b :close) 0.0)))
                            (rpct (if (> rc0 0.0) (* 100.0 (/ (- rc1 rc0) rc0)) 0.0)))
                       (push (list :text :x (- plot-w 8.0) :y 10.0
                                   :text (format "视野 %s..%s (%s)"
                                                 (or (plist-get first-b :day) "")
                                                 (or (plist-get last-b :day) "")
                                                 (egaf-market-ui--fmt-pct rpct))
                                   :size 9.5 :font nfont
                                   :color (if (>= rpct 0.0) up-color down-color)
                                   :align 'right :valign 'middle)
                             cmds))))
                 (dolist (sp sub-panes)
                   (let ((sk (plist-get sp :ind))
                         (ki (plist-get sp :idx))
                         (p-sep-y (plist-get sp :sep-y))
                         (p-top (plist-get sp :sub-top))
                         (p-h (plist-get sp :sub-h))
                         (close-x (plist-get sp :close-x)))
                     (when (> ki 0)
                       (push (list :line :x1 0.0 :y1 p-sep-y :x2 w :y2 p-sep-y
                                   :stroke border-col :line-width 1.0)
                             cmds))
                     (unless (or split-p (< sub-hdr-h 12.0))
                       (push (list :text :x 8.0 :y (+ p-sep-y 8.0)
                                   :text (egaf-market-ui--format-sub-readout last-b sk)
                                   :size 9.5 :font nfont :color muted-col :valign 'middle)
                             cmds))
                     (when close-x
                       (push (list :text :x (- plot-w 8.0) :y (+ p-sep-y 8.0)
                                   :text "×" :size 10.5 :color muted-col
                                   :align 'center :valign 'middle)
                             cmds))
                     (pcase sk
                       ('macd
                        (let ((m-abs 0.001)
                              (dif-pts nil)
                              (dea-pts nil)
                              (zero-y (+ p-top (* 0.5 p-h))))
                          (dotimes (i vis-n)
                            (let ((b (aref bar-vec (+ start-idx i))))
                              (dolist (k '(:macd_dif :macd_dea :macd_hist))
                                (when-let* ((v (plist-get b k)))
                                  (setq m-abs (max m-abs (abs v)))))))
                          (setq m-abs (* m-abs 1.08))
                          (plist-put sp :macd-max m-abs)
                          (push (list :line :x1 0.0 :y1 zero-y :x2 plot-w :y2 zero-y
                                      :stroke grid-col :line-width 1.0)
                                cmds)
                          (let ((val-y (lambda (v)
                                         (- zero-y (* (* 0.46 p-h) (/ (float v) m-abs))))))
                            (dotimes (i draw-n)
                              (let* ((b (aref bar-vec (+ start-idx i)))
                                     (cx (+ (* i step) (* 0.5 step)))
                                     (dif (plist-get b :macd_dif))
                                     (dea (plist-get b :macd_dea))
                                     (hst (plist-get b :macd_hist)))
                                (when (numberp hst)
                                  (let* ((hy (funcall val-y hst))
                                         (hcol (if (>= hst 0) up-color down-color)))
                                    (push (list :rect :x (- cx (* 0.38 body-w))
                                                :y (min zero-y hy)
                                                :w (max 1.2 (* 0.76 body-w))
                                                :h (max 1.0 (abs (- hy zero-y)))
                                                :fill (egaf-color-alpha hcol 0.78))
                                          cmds)))
                                (when (numberp dif) (push (list cx (funcall val-y dif)) dif-pts))
                                (when (numberp dea) (push (list cx (funcall val-y dea)) dea-pts))))
                            (when (>= (length dif-pts) 2)
                              (push (list :polyline :points (nreverse dif-pts)
                                          :stroke c1 :line-width 1.3)
                                    cmds))
                            (when (>= (length dea-pts) 2)
                              (push (list :polyline :points (nreverse dea-pts)
                                          :stroke c2 :line-width 1.3)
                                    cmds)))))
                       ('kdj
                        (let ((k-pts nil) (d-pts nil) (j-pts nil)
                              (val-y (lambda (v)
                                       (+ p-top (* p-h (- 1.0 (/ (min 115.0 (max -15.0 (float v))) 115.0)))))))
                          (dolist (lv '(20.0 50.0 80.0))
                            (let ((ly (funcall val-y lv)))
                              (push (list :line :x1 0.0 :y1 ly :x2 plot-w :y2 ly
                                          :stroke grid-col :line-width 1.0)
                                    cmds)
                              (push (list :text :x (- w 4.0) :y ly :text (format "%.0f" lv)
                                          :size 9.0 :font nfont :color muted-col
                                          :align 'right :valign 'middle)
                                    cmds)))
                          (dotimes (i draw-n)
                            (let ((b (aref bar-vec (+ start-idx i)))
                                  (cx (+ (* i step) (* 0.5 step))))
                              (when-let* ((kv (plist-get b :kdj_k))) (push (list cx (funcall val-y kv)) k-pts))
                              (when-let* ((dv (plist-get b :kdj_d))) (push (list cx (funcall val-y dv)) d-pts))
                              (when-let* ((jv (plist-get b :kdj_j))) (push (list cx (funcall val-y jv)) j-pts))))
                          (when (>= (length k-pts) 2)
                            (push (list :polyline :points (nreverse k-pts) :stroke c1 :line-width 1.25) cmds))
                          (when (>= (length d-pts) 2)
                            (push (list :polyline :points (nreverse d-pts) :stroke c2 :line-width 1.25) cmds))
                          (when (>= (length j-pts) 2)
                            (push (list :polyline :points (nreverse j-pts) :stroke c3 :line-width 1.25) cmds))))
                       ('rsi
                        (let ((r6 nil) (r12 nil) (r24 nil)
                              (val-y (lambda (v)
                                       (+ p-top (* p-h (- 1.0 (/ (min 100.0 (max 0.0 (float v))) 100.0)))))))
                          (dolist (lv '(30.0 50.0 70.0))
                            (let ((ly (funcall val-y lv)))
                              (push (list :line :x1 0.0 :y1 ly :x2 plot-w :y2 ly
                                          :stroke grid-col :line-width 1.0)
                                    cmds)
                              (push (list :text :x (- w 4.0) :y ly :text (format "%.0f" lv)
                                          :size 9.0 :font nfont :color muted-col
                                          :align 'right :valign 'middle)
                                    cmds)))
                          (dotimes (i draw-n)
                            (let ((b (aref bar-vec (+ start-idx i)))
                                  (cx (+ (* i step) (* 0.5 step))))
                              (when-let* ((v (plist-get b :rsi6))) (push (list cx (funcall val-y v)) r6))
                              (when-let* ((v (plist-get b :rsi12))) (push (list cx (funcall val-y v)) r12))
                              (when-let* ((v (plist-get b :rsi24))) (push (list cx (funcall val-y v)) r24))))
                          (when (>= (length r6) 2)
                            (push (list :polyline :points (nreverse r6) :stroke c1 :line-width 1.25) cmds))
                          (when (>= (length r12) 2)
                            (push (list :polyline :points (nreverse r12) :stroke c2 :line-width 1.25) cmds))
                          (when (>= (length r24) 2)
                            (push (list :polyline :points (nreverse r24) :stroke c3 :line-width 1.25) cmds))))
                       (_ ;; `vol' default (intraday compares vs prev close; candle vs open)
                        (let ((v5 nil)
                              (v10 nil)
                              (vol-up-fill (egaf-color-alpha up-color 0.52))
                              (vol-dn-fill (egaf-color-alpha down-color 0.68))
                              (pl-stride (if (< step 3.4) 2 1))
                              (vol-n draw-n)
                              (last-i (1- draw-n)))
                          (dotimes (i vol-n)
                            (let* ((abs-i (+ start-idx i))
                                   (b (aref bar-vec abs-i))
                                   (o (float (or (plist-get b :open) 0.0)))
                                   (c (float (or (plist-get b :close) o)))
                                   (vol (float (or (plist-get b :volume) 0.0)))
                                   (up-p (if intra-p
                                             (let ((ref (if (> abs-i 0)
                                                            (float (or (plist-get (aref bar-vec (1- abs-i)) :close) c))
                                                          ref-px)))
                                               (>= c ref))
                                           (>= c o)))
                                   (slot-i (if intra-p
                                               (egaf-market-ui--intraday-1d-slot b intra-1d-kind i)
                                             i))
                                   (cx (+ (* slot-i step) (* 0.5 step)))
                                   (vh-px (* p-h (/ vol v-max)))
                                   (keep-pt (or (= pl-stride 1)
                                                (= i 0)
                                                (= i last-i)
                                                (= (mod abs-i pl-stride) 0))))
                              (when (> vol 0.0)
                                (let ((draw-h (min p-h (max 1.2 vh-px))))
                                  (push (list :rect :x (- cx (* 0.5 body-w))
                                              :y (- (+ p-top p-h) draw-h)
                                              :w body-w :h draw-h
                                              :fill (if up-p vol-up-fill vol-dn-fill))
                                        cmds)))
                              (when keep-pt
                                (when-let* ((m5 (plist-get b :vol_ma5)))
                                  (push (list cx (- (+ p-top p-h) (* p-h (min 1.0 (/ m5 v-max))))) v5))
                                (when-let* ((m10 (plist-get b :vol_ma10)))
                                  (push (list cx (- (+ p-top p-h) (* p-h (min 1.0 (/ m10 v-max))))) v10)))))
                          (when (>= (length v5) 2)
                            (push (list :polyline :points (nreverse v5) :stroke c1 :line-width 1.15) cmds))
                          (when (>= (length v10) 2)
                            (push (list :polyline :points (nreverse v10) :stroke c2 :line-width 1.15) cmds)))))))
                   (let ((built (nreverse cmds)))
                     (egaf-untracked
                       (egaf-set-value geom-ref geom)
                       (egaf-set-value cmd-cache (cons ckey (cons geom built))))
                     built))))))))))))

(egaf-defcomponent egaf-market-chart-live-tip (&key bar-vec-ref geom-ref tail-bar
                                                    mode prev-close main-ind sub-ind
                                                    up-color down-color decimals key)
  "Lightweight GPU live-tip layer updated per tick without touching history."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (intra-p (egaf-market-ui--intraday-mode-p mode))
         (bg-col (egaf-style-get st :bg))
         (muted-col (egaf-style-get st :text-muted))
         (c1 (egaf-color-legible "#eab308" bg-col 3.6))
         (c2 (egaf-color-legible "#38bdf8" bg-col 3.6))
         (c3 (egaf-color-legible "#a855f7" bg-col 3.6))
         (c4 (egaf-color-legible "#f97316" bg-col 3.6)))
    (egaf-vector
     :key (or key 'kline-live-tip) :id 'mkt-kline-live-tip
     :width 'fill :height 'fill :flex 1.0 :view-box 'pixel
     :pointer-events 'none
     :render
     (lambda (w h)
       (let* ((bar-vec (or (and bar-vec-ref (egaf-untracked (egaf-value bar-vec-ref))) []))
              (total (length bar-vec))
              (g (egaf-untracked (egaf-value geom-ref))))
         (when (and g (>= total 2) (plist-get g :y-span))
           (let* ((plot-w (float (or (plist-get g :plot-w) (- w 64.0))))
                  (top-pad (float (or (plist-get g :top-pad) 10.0)))
                  (sep-y (float (or (plist-get g :sep-y) (* h 0.7))))
                  (price-h (float (or (plist-get g :price-h) 200.0)))
                  (sub-top (float (or (plist-get g :sub-top) (+ sep-y 16.0))))
                  (sub-h (float (or (plist-get g :sub-h) 48.0)))
                  (y-lo (float (plist-get g :y-lo)))
                  (y-span (max 1e-4 (float (plist-get g :y-span))))
                  (v-max (max 1.0 (float (or (plist-get g :v-max) 1.0))))
                  (step (float (or (plist-get g :step) 6.0)))
                  (body-w (float (or (plist-get g :body-w) 4.0)))
                  (slot-n (or (plist-get g :slot-n) 1))
                  (intra-1d-kind (plist-get g :intra-1d-kind))
                  (vis-n (or (plist-get g :count) total))
                  (end-idx (min total (or (plist-get g :end) total)))
                  (last-i (1- vis-n))
                  (prev-i (- vis-n 2))
                  (lb (or tail-bar (aref bar-vec (1- end-idx))))
                  (pb (aref bar-vec (- end-idx 2)))
                  (last-slot (if intra-p
                                 (egaf-market-ui--intraday-1d-slot lb intra-1d-kind last-i)
                               last-i))
                  (prev-slot (if intra-p
                                 (egaf-market-ui--intraday-1d-slot pb intra-1d-kind prev-i)
                               prev-i))
                  (price-to-y (lambda (p)
                                (+ top-pad (* price-h (- 1.0 (/ (- (float p) y-lo) y-span))))))
                  (ref-px (if (and (numberp prev-close) (> prev-close 0))
                              (float prev-close)
                            (float (or (plist-get lb :open) (plist-get pb :close) 0.0))))
                  (dec (or (plist-get g :dec)
                           (egaf-market-ui--price-decimals
                            (or (and (> ref-px 0.0) ref-px) (plist-get lb :close))
                            decimals)))
                  (l-ohlc (egaf-market-ui--bar-ohlc lb))
                  (lo-o (nth 0 l-ohlc))
                  (lo-h (nth 1 l-ohlc))
                  (lo-l (nth 2 l-ohlc))
                  (lc (nth 3 l-ohlc))
                  (pc (nth 3 (egaf-market-ui--bar-ohlc pb)))
                  (lvol (float (or (plist-get lb :volume) 0.0)))
                  (lx (+ (* last-slot step) (* 0.5 step)))
                  (px-prev (+ (* prev-slot step) (* 0.5 step)))
                  (ly (funcall price-to-y lc))
                  (py-prev (funcall price-to-y pc))
                  (lcol (if intra-p
                            (if (>= lc ref-px) up-color down-color)
                          (if (>= lc lo-o) up-color down-color)))
                  (ty (min (- sep-y 8.0) (max (+ top-pad 8.0) ly)))
                  (cmds nil))
             (if intra-p
                 (let* ((area-fill (egaf-color-alpha lcol 0.09))
                        (raw-pa (plist-get pb :avg))
                        (raw-la (plist-get lb :avg))
                        (p-avg (if (and (numberp raw-pa) (> raw-pa (* 0.5 pc)) (< raw-pa (* 1.5 pc)))
                                   (float raw-pa)
                                 pc))
                        (l-avg (if (and (numberp raw-la) (> raw-la (* 0.5 lc)) (< raw-la (* 1.5 lc)))
                                   (float raw-la)
                                 p-avg)))
                   (push (list :triangle :p0 (list px-prev py-prev)
                               :p1 (list px-prev sep-y) :p2 (list lx sep-y)
                               :fill area-fill)
                         cmds)
                   (push (list :triangle :p0 (list px-prev py-prev)
                               :p1 (list lx sep-y) :p2 (list lx ly)
                               :fill area-fill)
                         cmds)
                   (push (list :line :x1 px-prev :y1 (funcall price-to-y p-avg)
                               :x2 lx :y2 (funcall price-to-y l-avg)
                               :stroke c1 :line-width 1.35)
                         cmds)
                   (push (list :line :x1 px-prev :y1 py-prev :x2 lx :y2 ly
                               :stroke lcol :line-width 1.65)
                         cmds)
                   (when (< last-slot (1- slot-n))
                     (push (list :circle :cx lx :cy ly :r 6.4
                                 :fill (egaf-color-alpha lcol 0.22))
                           cmds)
                     (push (list :circle :cx lx :cy ly :r 2.8 :fill lcol)
                           cmds)))
               ;; Candle live tail bar + trailing overlay micro-segments
               (let* ((y-o (funcall price-to-y lo-o))
                      (y-h (funcall price-to-y lo-h))
                      (y-l (funcall price-to-y lo-l))
                      (top-y (min y-o ly))
                      (bh-px (max 1.4 (abs (- ly y-o))))
                      (up-p (>= lc lo-o)))
                 (push (list :rect :x (- lx 0.58) :y y-h
                             :w 1.16 :h (max 1.0 (- y-l y-h)) :fill lcol)
                       cmds)
                 (if (and up-p (>= body-w 4.0) (> bh-px 2.2))
                     (push (list :rect :x (- lx (* 0.5 body-w)) :y top-y
                                 :w body-w :h bh-px
                                 :fill bg-col :stroke lcol :line-width 1.25)
                           cmds)
                   (push (list :rect :x (- lx (* 0.5 body-w)) :y top-y
                               :w body-w :h bh-px :fill lcol)
                         cmds))
                 (dolist (spec (pcase main-ind
                                 ('boll `((:boll_mid ,c1) (:boll_up ,c2) (:boll_dn ,c3)))
                                 ('ema `((:ema12 ,c1) (:ema26 ,c2) (:ema50 ,c3)))
                                 ('vwap `((:vwap ,c2) (:ma20 ,c1)))
                                 ('ma `((:ma5 ,c1) (:ma10 ,c4) (:ma20 ,c2) (:ma60 ,c3)))))
                   (let ((v0 (plist-get pb (car spec)))
                         (v1 (plist-get lb (car spec))))
                     (when (and (numberp v0) (numberp v1))
                       (push (list :line :x1 px-prev :y1 (funcall price-to-y v0)
                                   :x2 lx :y2 (funcall price-to-y v1)
                                   :stroke (cadr spec) :line-width 1.3)
                             cmds))))))
             ;; Live trailing segments & headers across ALL stacked sub-panes
             (let ((panes (or (plist-get g :sub-panes)
                              (list (list :ind sub-ind :idx 0 :sep-y sep-y
                                          :sub-top sub-top :sub-h sub-h)))))
               (dolist (sp panes)
                 (let ((sk (plist-get sp :ind))
                       (p-sep-y (float (or (plist-get sp :sep-y) sep-y)))
                       (p-top (float (or (plist-get sp :sub-top) sub-top)))
                       (p-h (float (or (plist-get sp :sub-h) sub-h))))
                   (push (list :text :x 8.0 :y (+ p-sep-y 8.0)
                               :text (egaf-market-ui--format-sub-readout lb sk)
                               :size 9.5 :font nfont :color muted-col :valign 'middle)
                         cmds)
                   (pcase sk
                     ('macd
                      (let* ((m-abs (max 1e-4 (float (or (plist-get sp :macd-max) 1.0))))
                             (zero-y (+ p-top (* 0.5 p-h)))
                             (val-y (lambda (v)
                                      (- zero-y (* (* 0.46 p-h) (/ (float v) m-abs)))))
                             (hst (plist-get lb :macd_hist)))
                        (when (numberp hst)
                          (let ((hy (funcall val-y hst))
                                (hcol (if (>= hst 0) up-color down-color)))
                            (push (list :rect :x (- lx (* 0.38 body-w))
                                        :y (min zero-y hy)
                                        :w (max 1.2 (* 0.76 body-w))
                                        :h (max 1.0 (abs (- hy zero-y)))
                                        :fill (egaf-color-alpha hcol 0.78))
                                  cmds)))
                        (dolist (mspec `((:macd_dif ,c1) (:macd_dea ,c2)))
                          (let ((v0 (plist-get pb (car mspec)))
                                (v1 (plist-get lb (car mspec))))
                            (when (and (numberp v0) (numberp v1))
                              (push (list :line :x1 px-prev :y1 (funcall val-y v0)
                                          :x2 lx :y2 (funcall val-y v1)
                                          :stroke (cadr mspec) :line-width 1.3)
                                    cmds))))))
                     ('kdj
                      (let ((val-y (lambda (v)
                                     (+ p-top (* p-h (- 1.0 (/ (min 115.0 (max -15.0 (float v))) 115.0)))))))
                        (dolist (kspec `((:kdj_k ,c1) (:kdj_d ,c2) (:kdj_j ,c3)))
                          (let ((v0 (plist-get pb (car kspec)))
                                (v1 (plist-get lb (car kspec))))
                            (when (and (numberp v0) (numberp v1))
                              (push (list :line :x1 px-prev :y1 (funcall val-y v0)
                                          :x2 lx :y2 (funcall val-y v1)
                                          :stroke (cadr kspec) :line-width 1.25)
                                    cmds))))))
                     ('rsi
                      (let ((val-y (lambda (v)
                                     (+ p-top (* p-h (- 1.0 (/ (min 100.0 (max 0.0 (float v))) 100.0)))))))
                        (dolist (rspec `((:rsi6 ,c1) (:rsi12 ,c2) (:rsi24 ,c3)))
                          (let ((v0 (plist-get pb (car rspec)))
                                (v1 (plist-get lb (car rspec))))
                            (when (and (numberp v0) (numberp v1))
                              (push (list :line :x1 px-prev :y1 (funcall val-y v0)
                                          :x2 lx :y2 (funcall val-y v1)
                                          :stroke (cadr rspec) :line-width 1.25)
                                    cmds))))))
                     (_
                      (let* ((vol-up-p (if intra-p (>= lc pc) (>= lc lo-o)))
                             (vh-px (* p-h (min 1.0 (/ lvol v-max))))
                             (vcol (if vol-up-p
                                       (egaf-color-alpha up-color 0.52)
                                     (egaf-color-alpha down-color 0.68))))
                        (when (> lvol 0.0)
                          (let ((draw-h (min p-h (max 1.2 vh-px))))
                            (push (list :rect :x (- lx (* 0.5 body-w))
                                        :y (- (+ p-top p-h) draw-h)
                                        :w body-w :h draw-h :fill vcol)
                                  cmds)))
                        (dolist (vspec `((:vol_ma5 ,c1) (:vol_ma10 ,c2)))
                          (let ((m0 (plist-get pb (car vspec)))
                                (m1 (plist-get lb (car vspec))))
                            (when (and (numberp m0) (numberp m1))
                              (push (list :line
                                          :x1 px-prev
                                          :y1 (- (+ p-top p-h) (* p-h (min 1.0 (/ m0 v-max))))
                                          :x2 lx
                                          :y2 (- (+ p-top p-h) (* p-h (min 1.0 (/ m1 v-max))))
                                          :stroke (cadr vspec) :line-width 1.15)
                                    cmds))))))))))
             ;; Live Price Guide Line + Right-Axis Highlight Pill
             (push (list :line :x1 0.0 :y1 ly :x2 plot-w :y2 ly
                         :stroke (egaf-color-alpha lcol 0.36) :line-width 1.0)
                   cmds)
             (push (list :rect :x (+ plot-w 1.0) :y (- ty 9.0)
                         :w (- w plot-w 1.0) :h 18.0 :fill bg-col)
                   cmds)
             (push (list :rect :x (+ plot-w 2.5) :y (- ty 8.0)
                         :w (max 36.0 (- w plot-w 5.0)) :h 16.0 :radius 2.5
                         :fill lcol)
                   cmds)
             (push (list :text :x (- w 6.0) :y ty
                         :text (egaf-market-ui--fmt-price lc dec)
                         :size 9.5 :font nfont :weight 'bold :color "#ffffff"
                         :align 'right :valign 'middle)
                   cmds)
             (nreverse cmds))))))))

(egaf-defcomponent egaf-market-chart-crosshair (&key app bar-vec-ref geom-ref hover-idx-ref
                                                     period mode prev-close main-ind sub-ind sub-inds
                                                     up-color down-color decimals key)
  "O(1) compositor crosshair overlay, multi-pane readout, drag-pan & wheel-zoom."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (intra-p (egaf-market-ui--intraday-mode-p mode period))
         (daily-1d-p (and app (not intra-p)
                          (equal (or period
                                     (egaf-untracked (egaf-get app :period))
                                     "1D")
                                 "1D")))
         (drag-anchor (egaf-use-ref :drag-anchor nil))
         (last-hover (egaf-use-ref :last-hover nil))
         (get-bars (lambda ()
                     (or (and bar-vec-ref (egaf-untracked (egaf-value bar-vec-ref))) [])))
         (hide-xhair
          (lambda ()
            (when (and app (egaf-untracked (egaf-value last-hover)))
              (setq egaf-market-ui--hovered-bar-ymd nil)
              (egaf-set-value last-hover nil)
              (when hover-idx-ref (egaf-set-value hover-idx-ref nil))
              (let* ((bar-vec (funcall get-bars))
                     (total (length bar-vec))
                     (raw-off (egaf-untracked (egaf-get app :chart-offset 0)))
                     (raw-cnt (egaf-untracked (egaf-get app :chart-count 90)))
                     (win (egaf-market-ui--chart-window total intra-p raw-off raw-cnt))
                     (end-idx (nth 1 win))
                     (act-idx (max 0 (1- end-idx)))
                     (act-bar (and (> total 0) (aref bar-vec act-idx)))
                     (p-bar (and (> act-idx 0) (aref bar-vec (1- act-idx))))
                     (g (egaf-untracked (egaf-value geom-ref)))
                     (dec (or (plist-get g :dec) decimals))
                     (tel (egaf-market-ui--format-bar-telemetry
                           act-bar p-bar intra-p prev-close main-ind up-color down-color st dec)))
                (egaf-scene-patch-batch
                 app
                 `((mkt-xh-vline    :opacity 0.0)
                   (mkt-xh-hline    :opacity 0.0)
                   (mkt-xh-dot      :opacity 0.0)
                   (mkt-xh-ybg      :opacity 0.0)
                   (mkt-xh-ytxt     :opacity 0.0)
                   (mkt-xh-xbg      :opacity 0.0)
                   (mkt-xh-xtxt     :opacity 0.0)
                   (mkt-xh-mainbg   :opacity 0.0)
                   (mkt-xh-maintxt  :opacity 0.0)
                   (mkt-xh-subbg-0  :opacity 0.0)
                   (mkt-xh-subtxt-0 :opacity 0.0)
                   (mkt-xh-subbg-1  :opacity 0.0)
                   (mkt-xh-subtxt-1 :opacity 0.0)
                   (mkt-xh-subbg-2  :opacity 0.0)
                   (mkt-xh-subtxt-2 :opacity 0.0)
                   (mkt-xh-subbg-3  :opacity 0.0)
                   (mkt-xh-subtxt-3 :opacity 0.0)
                   (mkt-tel-day     :text ,(nth 0 tel))
                   (mkt-tel-ohlc    :text ,(nth 1 tel) :color ,(nth 2 tel))
                   ,@(when daily-1d-p
                       (let ((aymd (and act-bar (egaf-market-ui--bar-trade-ymd act-bar))))
                         `((mkt-chart-hist-intra-txt
                            :text ,(if (and (stringp aymd) (>= (length aymd) 10))
                                       (format "回溯 %s 分时 ›" (substring aymd 5 10))
                                     "回溯分时 ›"))))))))))))
    (ignore sub-inds)
    (egaf-vector
     :key (or key 'kline-xhair) :id 'mkt-kline-crosshair
     :width 'fill :height 'fill :flex 1.0 :view-box 'pixel :cursor 'crosshair
     :on-pointer-move
     (lambda (ev)
       (let* ((bar-vec (funcall get-bars))
              (total (length bar-vec)))
         (when (and app (> total 0) (null (egaf-untracked (egaf-value drag-anchor))))
           (let* ((g (egaf-untracked (egaf-value geom-ref)))
                  (rect (plist-get ev :rect))
                  (ox (float (or (nth 0 rect) 0.0)))
                  (oy (float (or (nth 1 rect) 0.0)))
                  (w (float (or (nth 2 rect) (plist-get g :w) 680.0)))
                  (h (float (or (nth 3 rect) (plist-get g :h) 480.0)))
                  (lx (float (or (plist-get ev :local-x) 0.0)))
                  (ly (float (or (plist-get ev :local-y) 0.0)))
                  (axis-w (or (plist-get g :axis-w) (if (< w 460.0) 50.0 60.0)))
                  (plot-w (or (plist-get g :plot-w) (max 60.0 (- w axis-w 4.0))))
                  (top-pad (or (plist-get g :top-pad) 10.0))
                  (bot-axis-h (or (plist-get g :bot-axis-h) 18.0))
                  (price-h (or (plist-get g :price-h) (* (max 90.0 (- h top-pad bot-axis-h)) 0.71)))
                  (sep-y (or (plist-get g :sep-y) (+ top-pad price-h)))
                  (sub-panes (plist-get g :sub-panes))
                  (y-lo (or (plist-get g :y-lo) 0.0))
                  (y-hi (or (plist-get g :y-hi) 100.0))
                  (y-span (max 1e-4 (or (plist-get g :y-span) (- y-hi y-lo))))
                  (step (max 0.5 (float (or (plist-get g :step) 6.0))))
                  (dec (or (plist-get g :dec) decimals))
                  (s-idx (or (plist-get g :start) 0))
                  (cnt (max 1 (or (plist-get g :count) total)))
                  (intra-1d-kind (plist-get g :intra-1d-kind))
                  (raw-slot (max 0 (floor (/ (max 0.0 lx) step))))
                  (rel (if (and intra-p intra-1d-kind)
                           (egaf-market-ui--nearest-1d-bar-index
                            bar-vec s-idx cnt raw-slot intra-1d-kind)
                         (min (1- cnt) raw-slot)))
                  (abs-idx (min (1- total) (max 0 (+ s-idx rel))))
                  (qy (float (round ly)))
                  (cur-key (cons abs-idx qy)))
             (unless (equal cur-key (egaf-untracked (egaf-value last-hover)))
               (let* ((prev-h (egaf-untracked (egaf-value last-hover)))
                      (idx-changed (not (eql abs-idx (car-safe prev-h))))
                      (hb (aref bar-vec abs-idx))
                      (hc (float (or (plist-get hb :close) 0.0)))
                      (h-slot (if (and intra-p intra-1d-kind)
                                  (egaf-market-ui--intraday-1d-slot hb intra-1d-kind rel)
                                rel))
                      (hcx (+ (* h-slot step) (* 0.5 step)))
                      (close-y (+ top-pad (* price-h (- 1.0 (/ (- hc y-lo) y-span)))))
                      (in-py (and (>= qy top-pad) (<= qy sep-y)))
                      (hy (if (and (>= qy top-pad) (<= qy (- h bot-axis-h))) qy close-y))
                      (y-px (if in-py
                                (- y-hi (* y-span (/ (- hy top-pad) (max 1.0 price-h))))
                              hc))
                      (ty (min (- sep-y 8.5) (max (+ top-pad 8.5) (if in-py hy close-y))))
                      (day-str (let ((d (or (plist-get hb :day) "—")))
                                 (if (string-empty-p d) "—" d)))
                      (dw (max 56.0 (+ 18.0 (* 6.6 (length day-str)))))
                      (dx (min (- plot-w (* 0.5 dw)) (max (* 0.5 dw) hcx)))
                      (patches
                       `((mkt-xh-vline :x1 ,(+ ox hcx) :y1 ,oy
                                       :x2 ,(+ ox hcx) :y2 ,(+ oy (- h bot-axis-h))
                                       :opacity 1.0)
                         (mkt-xh-hline :x1 ,ox :y1 ,(+ oy hy)
                                       :x2 ,(+ ox plot-w) :y2 ,(+ oy hy)
                                       :opacity 1.0)
                         (mkt-xh-dot   :cx ,(+ ox hcx) :cy ,(+ oy close-y) :opacity 1.0)
                         (mkt-xh-ybg   :x ,(+ ox plot-w 1.0) :y ,(+ oy (- ty 8.5))
                                       :w ,(- axis-w 2.0) :h 17.0 :opacity 1.0)
                         (mkt-xh-ytxt  :x ,(+ ox (- w 6.0)) :y ,(+ oy ty)
                                       :text ,(egaf-market-ui--fmt-price y-px dec) :opacity 1.0)
                         (mkt-xh-xbg   :x ,(+ ox (- dx (* 0.5 dw))) :y ,(+ oy (- h 17.0))
                                       :w ,dw :h 15.5 :opacity 1.0)
                         (mkt-xh-xtxt  :x ,(+ ox dx) :y ,(+ oy (- h 9.0))
                                       :text ,day-str :opacity 1.0))))
                 (egaf-set-value last-hover cur-key)
                 (when hover-idx-ref (egaf-set-value hover-idx-ref abs-idx))
                 (when idx-changed
                   (setq egaf-market-ui--hovered-bar-ymd
                         (when (not intra-p)
                           (when-let* ((hymd (egaf-market-ui--bar-trade-ymd hb)))
                             (cons app hymd))))
                   (let* ((pb (and (> abs-idx 0) (aref bar-vec (1- abs-idx))))
                          (tel (egaf-market-ui--format-bar-telemetry
                                hb pb intra-p prev-close main-ind up-color down-color st dec))
                          (panes (or sub-panes
                                     (list (list :ind sub-ind :idx 0 :sep-y sep-y))))
                          (sub-patches nil))
                     (dolist (ki '(0 1 2 3))
                       (let ((sp (nth ki panes))
                             (bg-id (intern (format "mkt-xh-subbg-%d" ki)))
                             (tx-id (intern (format "mkt-xh-subtxt-%d" ki))))
                         (if sp
                             (let ((psy (float (or (plist-get sp :sep-y) sep-y)))
                                   (s-txt (egaf-market-ui--format-sub-readout
                                           hb (plist-get sp :ind)))
                                   (bg-w (if (plist-get sp :close-x)
                                             (- plot-w 22.0)
                                           plot-w)))
                               (push (list bg-id :x ox :y (+ oy psy 1.0)
                                           :w bg-w :h 14.5 :opacity 1.0)
                                     sub-patches)
                               (push (list tx-id :x (+ ox 8.0) :y (+ oy psy 8.0)
                                           :text s-txt :opacity 1.0)
                                     sub-patches))
                           (push (list bg-id :opacity 0.0) sub-patches)
                           (push (list tx-id :opacity 0.0) sub-patches))))
                     (setq patches
                           (nconc patches
                                  `((mkt-tel-day  :text ,(nth 0 tel))
                                    (mkt-tel-ohlc :text ,(nth 1 tel) :color ,(nth 2 tel)))
                                  (when daily-1d-p
                                    (let ((hymd (egaf-market-ui--bar-trade-ymd hb)))
                                      `((mkt-chart-hist-intra-txt
                                         :text ,(if (and (stringp hymd) (>= (length hymd) 10))
                                                    (format "回溯 %s 分时 ›" (substring hymd 5 10))
                                                  "回溯分时 ›")))))
                                  (unless intra-p
                                    `((mkt-xh-mainbg  :x ,ox :y ,(+ oy 2.0)
                                                      :w ,(if (> (or (plist-get g :offset) 0) 0)
                                                              (* plot-w 0.58)
                                                            plot-w)
                                                      :h 16.5 :opacity 1.0)
                                      (mkt-xh-maintxt :x ,(+ ox 8.0) :y ,(+ oy 10.0)
                                                      :text ,(nth 3 tel) :opacity 1.0)))
                                  (nreverse sub-patches)))))
                 (egaf-scene-patch-batch app patches)))))))
     :on-hover
     (lambda (ev)
       (when (eq (plist-get ev :type) 'hover-leave)
         (funcall hide-xhair)))
     :on-drag
     (lambda (ev)
       (let* ((bar-vec (funcall get-bars))
              (total (length bar-vec)))
         (when (and app (not intra-p) (> total 0))
           (let ((phase (plist-get ev :phase))
                 (dx (float (or (plist-get ev :dx) 0.0)))
                 (g (egaf-untracked (egaf-value geom-ref))))
             (pcase phase
               ('start
                (let ((cur-o (or (egaf-untracked (egaf-get app :chart-offset)) 0)))
                  (egaf-set-value drag-anchor cur-o)
                  (egaf-market-api-set-chart-dragging app t)
                  (funcall hide-xhair)
                  (egaf-set app :last-interact-ts (float-time))))
               ((or 'move 'end)
                (let* ((base-o (or (egaf-untracked (egaf-value drag-anchor))
                                   (egaf-untracked (egaf-get app :chart-offset 0))))
                       (step (max 1.5 (float (or (plist-get g :step) 6.0))))
                       (cnt (min total (max 18 (round (or (egaf-untracked (egaf-get app :chart-count)) 90)))))
                       (m-off (max 0 (- total cnt)))
                       (delta (round (/ dx step)))
                       (next-o (min m-off (max 0 (+ base-o delta)))))
                  (when (eq phase 'end)
                    (egaf-set-value drag-anchor nil)
                    (egaf-market-api-set-chart-dragging app nil))
                  (unless (eql next-o (egaf-untracked (egaf-get app :chart-offset)))
                    (egaf-batch
                      (egaf-set app :last-interact-ts (float-time))
                      (egaf-set app :chart-offset next-o))
                    (when (>= next-o (max 0 (- m-off 85)))
                      (egaf-market-api-extend-kline-history app))))))))))
     :on-context-menu
     (lambda (ev)
       (let* ((bar-vec (funcall get-bars))
              (total (length bar-vec)))
         (when (and app (> total 0))
           (let* ((g (egaf-untracked (egaf-value geom-ref)))
                  (lx (float (or (plist-get ev :local-x) 0.0)))
                  (ly (float (or (plist-get ev :local-y) 0.0)))
                  (step (max 0.5 (float (or (plist-get g :step) 6.0))))
                  (s-idx (or (plist-get g :start) 0))
                  (cnt (max 1 (or (plist-get g :count) total)))
                  (rel (min (1- cnt) (max 0 (floor (/ (max 0.0 lx) step)))))
                  (abs-idx (min (1- total) (max 0 (+ s-idx rel))))
                  (top-pad (or (plist-get g :top-pad) 10.0))
                  (price-h (max 1.0 (float (or (plist-get g :price-h) 240.0))))
                  (y-lo (or (plist-get g :y-lo) 0.0))
                  (y-hi (or (plist-get g :y-hi) 100.0))
                  (y-span (max 1e-4 (- y-hi y-lo)))
                  (dec (or (plist-get g :dec) decimals))
                  (hb (aref bar-vec abs-idx))
                  (day-s (or (plist-get hb :day) ""))
                  (bar-ymd (egaf-market-ui--bar-trade-ymd hb))
                  (cur-px (if (and (>= ly top-pad) (<= ly (+ top-pad price-h)))
                              (- y-hi (* y-span (/ (- ly top-pad) price-h)))
                            (float (or (plist-get hb :close) 0.0))))
                  (px-str (egaf-market-ui--fmt-price cur-px dec))
                  (sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
                  (nm (or (plist-get (plist-get (egaf-untracked (egaf-get app :kline)) :quote) :name) sym))
                  (ovl-sym (egaf-untracked (egaf-get app :overlay-symbol)))
                  (has-dr (consp (plist-get (egaf-untracked (egaf-get app :kline)) :drawings))))
             (egaf-ui-popup-menu
              app ev
              (append
               (when (and (not intra-p) bar-ymd)
                 `((,(format "🕒 回溯 %s 当日分时走势 (双击 / RET)…" bar-ymd)
                    ,(lambda (_e)
                       (egaf-market-ui-open-hist-intraday-modal app sym bar-ymd)))
                   separator))
               `((,(format "⚡ 在 %s 设突破预警 (≥)" px-str)
                  ,(lambda (_e)
                     (egaf-market-api-alert-add app sym "price_above" cur-px nm))
                  :icon plus)
                 (,(format "⚡ 在 %s 设跌破预警 (≤)" px-str)
                  ,(lambda (_e)
                     (egaf-market-api-alert-add app sym "price_below" cur-px nm))
                  :icon info))
               `((,(format "─ 在 %s 标注水平支撑/压力线" px-str)
                    ,(lambda (_e)
                       (egaf-market-api-drawing-add app sym cur-px "支撑/压力"))
                    :icon check)
                   (,(format "╱ 以 %s (%s) 为起点画趋势射线" day-s px-str)
                    ,(lambda (_e)
                       (egaf-batch
                         (egaf-set app :draw-tool 'trend)
                         (egaf-set app :draw-anchor (list :date day-s :price cur-px :idx abs-idx)))))
                   (,(format "黄金分割回撤: 以 %s (%s) 为起点" day-s px-str)
                    ,(lambda (_e)
                       (egaf-batch
                         (egaf-set app :draw-tool 'fib)
                         (egaf-set app :draw-anchor (list :date day-s :price cur-px :idx abs-idx))))))
               (when has-dr
                 `(("撤销上一条画线"
                    ,(lambda (_e) (egaf-market-api-drawing-undo app sym)))
                   ("清空本股全部画线"
                    ,(lambda (_e) (egaf-market-api-drawing-clear app sym))
                    :icon close :danger t)))
               `((,(format "↔ 以 %s 为起点开启区间测距" day-s)
                  ,(lambda (_e)
                     (egaf-batch
                       (egaf-set app :ruler-active t)
                       (egaf-set app :ruler-a abs-idx)
                       (egaf-set app :ruler-b nil))))
                 (,(format "✎ 在 %s 添加/查看盘面随手记" day-s)
                  ,(lambda (_e)
                     (egaf-market-ui-open-notes app sym day-s)))
                 separator)
               (let ((ov-items (seq-take (egaf-market-ui-build-overlay-menu-items app sym)
                                         (if ovl-sym 6 4))))
                 (append ov-items '(separator)))
               `((,(format "按 %s 送入模拟盘条件计划单" px-str)
                  ,(lambda (_e)
                     (egaf-market-ui-open-ticket
                      app :symbol sym :side 'long :price cur-px :order-kind 'plan))))))))))
     :on-click
     (lambda (ev)
       (when app (egaf-market-ui-commit-shift-preview app))
       (let* ((bar-vec (funcall get-bars))
              (total (length bar-vec)))
         (when (and app (> total 0))
           (let* ((g (egaf-untracked (egaf-value geom-ref)))
                  (lx (float (or (plist-get ev :local-x) 0.0)))
                  (ly (float (or (plist-get ev :local-y) 0.0)))
                  (plot-w (float (or (plist-get g :plot-w) 680.0)))
                  (hit-close-ind
                   (cl-loop for sp in (plist-get g :sub-panes)
                            for cx = (plist-get sp :close-x)
                            for psy = (plist-get sp :sep-y)
                            when (and cx psy
                                      (>= lx cx) (<= lx (+ plot-w 2.0))
                                      (>= ly psy) (<= ly (+ psy 16.0)))
                            return (plist-get sp :ind))))
             (if hit-close-ind
                 (progn
                   (funcall hide-xhair)
                   (egaf-market-ui-toggle-sub-ind app hit-close-ind))
               (let* ((step (max 0.5 (float (or (plist-get g :step) 6.0))))
                      (s-idx (or (plist-get g :start) 0))
                      (cnt (max 1 (or (plist-get g :count) total)))
                      (rel (min (1- cnt) (max 0 (floor (/ (max 0.0 lx) step)))))
                      (abs-idx (min (1- total) (max 0 (+ s-idx rel))))
                      (top-pad (or (plist-get g :top-pad) 10.0))
                      (price-h (max 1.0 (float (or (plist-get g :price-h) 240.0))))
                      (y-lo (or (plist-get g :y-lo) 0.0))
                      (y-hi (or (plist-get g :y-hi) 100.0))
                      (y-span (max 1e-4 (- y-hi y-lo)))
                      (hb (aref bar-vec abs-idx))
                      (day-s (or (plist-get hb :day) ""))
                      (click-px (if (and (>= ly top-pad) (<= ly (+ top-pad price-h)))
                                    (- y-hi (* y-span (/ (- ly top-pad) price-h)))
                                  (float (or (plist-get hb :close) 0.0))))
                      (sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
                      (dtool (egaf-untracked (egaf-get app :draw-tool)))
                      (mods (plist-get ev :modifiers)))
                 (cond
                  ((eq dtool 'hline)
                   (egaf-set app :draw-tool nil)
                   (egaf-market-api-drawing-add app sym click-px "支撑/压力"))
                  ((memq dtool '(trend fib))
                   (let ((anc (egaf-untracked (egaf-get app :draw-anchor))))
                     (if (null anc)
                         (egaf-set app :draw-anchor (list :date day-s :price click-px :idx abs-idx))
                       (egaf-batch
                         (egaf-set app :draw-tool nil)
                         (egaf-set app :draw-anchor nil))
                       (egaf-market-api-drawing-add-2pt
                        app sym (symbol-name dtool)
                        (plist-get anc :date) (plist-get anc :price) day-s click-px))))
                  ((or (egaf-untracked (egaf-get app :ruler-active))
                       (memq 'shift mods))
                   (let ((ra (egaf-untracked (egaf-get app :ruler-a)))
                         (rb (egaf-untracked (egaf-get app :ruler-b))))
                     (egaf-batch
                       (cond
                        ((or (null ra) (and ra rb))
                         (egaf-set app :ruler-a abs-idx)
                         (egaf-set app :ruler-b nil))
                        (t
                         (egaf-set app :ruler-b abs-idx)))))))))))))
     :on-wheel
     (lambda (ev)
       (let ((total (length (funcall get-bars))))
         (when (and app (not intra-p) (> total 0))
           (funcall hide-xhair)
           (let* ((dx (float (or (plist-get ev :dx) 0.0)))
                  (dy (float (or (plist-get ev :dy) 0.0)))
                  (precise-p (or (plist-get ev :precise)
                                 (eq (plist-get ev :code) 1)))
                  (lx (float (or (plist-get ev :local-x) 0.0)))
                  (g (egaf-untracked (egaf-value geom-ref)))
                  (pw (max 40.0 (float (or (plist-get g :plot-w) 600.0))))
                  (step-px (max 3.5 (float (or (plist-get g :step) 6.5))))
                  (anchor (min 1.0 (max 0.0 (/ lx pw)))))
             (cond
              ((> (abs dx) (* 1.15 (abs dy)))
               (if precise-p
                   (egaf-market-ui-chart-pan-smooth app (/ dx step-px))
                 (egaf-market-ui-chart-pan app (if (> dx 0) 4 -4))))
              ((> (abs dy) 0.04)
               (if precise-p
                   (let* ((cdy (min 24.0 (max -24.0 dy)))
                          (fac (exp (* (- cdy) 0.0040))))
                     (egaf-market-ui-chart-zoom app fac anchor t))
                 (let* ((cdy (min 6.0 (max -6.0 dy)))
                        (fac (exp (* (- cdy) 0.032))))
                   (egaf-market-ui-chart-zoom app fac anchor nil)))))))))
     :on-double-click
     (lambda (ev)
       (funcall hide-xhair)
       (when app
         (let* ((bar-vec (funcall get-bars))
                (total (length bar-vec))
                (per (or (egaf-untracked (egaf-get app :period)) "1D"))
                (g (egaf-untracked (egaf-value geom-ref)))
                (lx (float (or (plist-get ev :local-x) -1.0)))
                (ly (float (or (plist-get ev :local-y) -1.0)))
                (plot-w (float (or (plist-get g :plot-w) 680.0)))
                (top-pad (float (or (plist-get g :top-pad) 10.0)))
                (sep-y (float (or (plist-get g :sep-y) 260.0)))
                (in-price-plot-p (and (>= lx 0.0) (<= lx plot-w)
                                      (>= ly top-pad) (<= ly sep-y)))
                (step (max 0.5 (float (or (plist-get g :step) 6.0))))
                (s-idx (or (plist-get g :start) 0))
                (cnt (max 1 (or (plist-get g :count) (max 1 total))))
                (rel (min (1- cnt) (max 0 (floor (/ (max 0.0 lx) step)))))
                (abs-idx (and (> total 0) (min (1- total) (max 0 (+ s-idx rel)))))
                (hb (and abs-idx (aref bar-vec abs-idx)))
                (bar-ymd (and hb (egaf-market-ui--bar-trade-ymd hb)))
                (sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899")))
           (if (and (not intra-p) (equal per "1D") in-price-plot-p bar-ymd)
               (egaf-market-ui-open-hist-intraday-modal app sym bar-ymd)
             (egaf-market-ui-chart-reset app)))))
     :render
     (lambda (w h)
       (let* ((g (egaf-untracked (egaf-value geom-ref)))
              (axis-w (or (plist-get g :axis-w) (if (< w 460.0) 50.0 60.0)))
              (plot-w (or (plist-get g :plot-w) (max 60.0 (- w axis-w 4.0))))
              (top-pad (or (plist-get g :top-pad) 10.0))
              (bot-axis-h (or (plist-get g :bot-axis-h) 18.0))
              (usable-h (max 90.0 (- h top-pad bot-axis-h)))
              (price-h (or (plist-get g :price-h) (* usable-h 0.71)))
              (sep-y (or (plist-get g :sep-y) (+ top-pad price-h)))
              (muted-col (egaf-style-get st :text-muted))
              (bg-col (egaf-style-get st :bg))
              (gold-col (egaf-color-legible "#eab308" bg-col 3.6))
              (ch-col (egaf-color-alpha (egaf-style-get st :text) 0.36))
              (tag-bg (if (egaf-style-get st :dark) "#334155" "#1e293b")))
         (list
          (list :rect :id 'mkt-xh-mainbg :x 0.0 :y 2.0
                :w plot-w :h 16.5 :fill bg-col :opacity 0.0)
          (list :text :id 'mkt-xh-maintxt :x 8.0 :y 10.0
                :text " "
                :size 9.5 :font nfont :color gold-col :valign 'middle :opacity 0.0)
          (list :rect :id 'mkt-xh-subbg-0 :x 0.0 :y (+ sep-y 1.0)
                :w plot-w :h 14.5 :fill bg-col :opacity 0.0)
          (list :text :id 'mkt-xh-subtxt-0 :x 8.0 :y (+ sep-y 8.0)
                :text " "
                :size 9.5 :font nfont :color muted-col :valign 'middle :opacity 0.0)
          (list :rect :id 'mkt-xh-subbg-1 :x 0.0 :y (+ sep-y 1.0)
                :w plot-w :h 14.5 :fill bg-col :opacity 0.0)
          (list :text :id 'mkt-xh-subtxt-1 :x 8.0 :y (+ sep-y 8.0)
                :text " "
                :size 9.5 :font nfont :color muted-col :valign 'middle :opacity 0.0)
          (list :rect :id 'mkt-xh-subbg-2 :x 0.0 :y (+ sep-y 1.0)
                :w plot-w :h 14.5 :fill bg-col :opacity 0.0)
          (list :text :id 'mkt-xh-subtxt-2 :x 8.0 :y (+ sep-y 8.0)
                :text " "
                :size 9.5 :font nfont :color muted-col :valign 'middle :opacity 0.0)
          (list :rect :id 'mkt-xh-subbg-3 :x 0.0 :y (+ sep-y 1.0)
                :w plot-w :h 14.5 :fill bg-col :opacity 0.0)
          (list :text :id 'mkt-xh-subtxt-3 :x 8.0 :y (+ sep-y 8.0)
                :text " "
                :size 9.5 :font nfont :color muted-col :valign 'middle :opacity 0.0)
          (list :line :id 'mkt-xh-vline :x1 0.0 :y1 0.0 :x2 0.0 :y2 (- h bot-axis-h)
                :stroke ch-col :line-width 1.0 :opacity 0.0)
          (list :line :id 'mkt-xh-hline :x1 0.0 :y1 sep-y :x2 plot-w :y2 sep-y
                :stroke ch-col :line-width 1.0 :opacity 0.0)
          (list :circle :id 'mkt-xh-dot :cx 0.0 :cy sep-y :r 3.3
                :fill bg-col :stroke (egaf-style-get st :text) :line-width 1.5 :opacity 0.0)
          (list :rect :id 'mkt-xh-ybg :x (+ plot-w 1.0) :y sep-y
                :w (- axis-w 2.0) :h 17.0 :radius 2.0 :fill tag-bg :opacity 0.0)
          (list :text :id 'mkt-xh-ytxt :x (- w 6.0) :y sep-y
                :text "0" :size 9.5 :font nfont :weight 'bold :color "#ffffff"
                :align 'right :valign 'middle :opacity 0.0)
          (list :rect :id 'mkt-xh-xbg :x 0.0 :y (- h 17.0)
                :w 56.0 :h 15.5 :radius 2.0 :fill tag-bg :opacity 0.0)
          (list :text :id 'mkt-xh-xtxt :x 28.0 :y (- h 9.0)
                :text "0" :size 9.5 :font nfont :weight 'bold :color "#ffffff"
                :align 'center :valign 'middle :opacity 0.0)))))))

(defun egaf-market-ui--tail-within-geom-p (tail-bar geom intra-p main-ind prev-close vis-n)
  "Return non-nil if TAIL-BAR fits GEOM without needing history redraw."
  (when (and tail-bar geom (plist-get geom :p-max-data))
    (let* ((pmax (float (plist-get geom :p-max-data)))
           (pmin (float (plist-get geom :p-min-data)))
           (yhi (float (or (plist-get geom :y-hi) pmax)))
           (ylo (float (or (plist-get geom :y-lo) pmin)))
           (yspan (max 1e-4 (float (or (plist-get geom :y-span) (- yhi ylo)))))
           (intra-hi (- yhi (* 0.015 yspan)))
           (intra-lo (+ ylo (* 0.015 yspan)))
           (vmax (float (or (plist-get geom :v-max) 1.0)))
           (rhi (float (or (plist-get geom :raw-hi) pmax)))
           (rlo (float (or (plist-get geom :raw-lo) pmin)))
           (hii (or (plist-get geom :hi-i) -1))
           (loi (or (plist-get geom :lo-i) -1))
           (last-i (1- vis-n))
           (t-hi (float (or (plist-get tail-bar :high) (plist-get tail-bar :close) 0.0)))
           (t-lo (float (or (plist-get tail-bar :low) (plist-get tail-bar :close) 0.0)))
           (t-c (float (or (plist-get tail-bar :close) 0.0)))
           (t-vol (float (or (plist-get tail-bar :volume) 0.0)))
           (t-avg (plist-get tail-bar :avg))
           (ref-px (if (and (numberp prev-close) (> prev-close 0)) (float prev-close) t-c)))
      (and (<= t-vol vmax)
           (if intra-p
               (and (<= t-c intra-hi)
                    (>= t-c intra-lo)
                    (eq (>= t-c ref-px) (plist-get geom :intra-up-p))
                    (or (null t-avg) (and (<= t-avg intra-hi) (>= t-avg intra-lo))))
             (and (<= t-hi pmax)
                  (>= t-lo pmin)
                  (if (= hii last-i) (<= (abs (- t-hi rhi)) 1e-6) (<= t-hi rhi))
                  (if (= loi last-i) (<= (abs (- t-lo rlo)) 1e-6) (>= t-lo rlo))
                  (cl-every (lambda (mk)
                              (let ((mv (plist-get tail-bar mk)))
                                (or (null mv) (and (<= mv pmax) (>= mv pmin)))))
                            (pcase main-ind
                              ('boll '(:boll_up :boll_dn))
                              ('ema '(:ema12 :ema26 :ema50))
                              ('vwap '(:vwap :ma20))
                              (_ '(:ma5 :ma10 :ma20 :ma60))))
                  (cl-every (lambda (sp)
                              (if (not (eq (plist-get sp :ind) 'macd))
                                  t
                                (let ((mmax (plist-get sp :macd-max)))
                                  (or (null mmax)
                                      (cl-every (lambda (mk)
                                                  (let ((mv (plist-get tail-bar mk)))
                                                    (or (null mv) (<= (abs (float mv)) mmax))))
                                                '(:macd_dif :macd_dea :macd_hist))))))
                            (plist-get geom :sub-panes))))))))

(egaf-defcomponent egaf-market-chart-sync-cursor (&key app bar-vec-ref geom-ref
                                                       up-color down-color decimals key)
  "Lightweight multi-chart time-axis synchronized crosshair overlay (0 root churn)."
  (let* ((st (egaf-use-style))
         (sync-day (and app (egaf-get app :sync-cursor-day)))
         (get-bars (lambda ()
                     (or (and bar-vec-ref (egaf-untracked (egaf-value bar-vec-ref))) []))))
    (egaf-vector
     :key (or key 'sync-cursor) :width 'fill :height 'fill :flex 1.0
     :view-box 'pixel :cursor 'crosshair
     :on-pointer-move
     (lambda (ev)
       (let* ((bar-vec (funcall get-bars))
              (total (length bar-vec))
              (g (egaf-untracked (egaf-value geom-ref))))
         (when (and app (> total 0) g)
           (let* ((lx (float (or (plist-get ev :local-x) 0.0)))
                  (step (max 0.5 (float (or (plist-get g :step) 6.0))))
                  (s-idx (or (plist-get g :start) 0))
                  (cnt (max 1 (or (plist-get g :count) total)))
                  (rel (min (1- cnt) (max 0 (floor (/ (max 0.0 lx) step)))))
                  (abs-idx (min (1- total) (max 0 (+ s-idx rel))))
                  (d (plist-get (aref bar-vec abs-idx) :day)))
             (when (and d (not (equal d (egaf-untracked (egaf-get app :sync-cursor-day)))))
               (egaf-set app :sync-cursor-day d))))))
     :on-hover
     (lambda (ev)
       (when (and app (eq (plist-get ev :type) 'hover-leave))
         (egaf-set app :sync-cursor-day nil)))
     :render
     (lambda (w h)
       (let* ((bar-vec (funcall get-bars))
              (total (length bar-vec))
              (g (egaf-untracked (egaf-value geom-ref)))
              (cmds nil))
         (when (and sync-day (> total 0) g)
           (let* ((s-idx (or (plist-get g :start) 0))
                  (cnt (max 1 (or (plist-get g :count) total)))
                  (step (max 0.5 (float (or (plist-get g :step) 6.0))))
                  (top-pad (or (plist-get g :top-pad) 10.0))
                  (bot-axis-h (or (plist-get g :bot-axis-h) 18.0))
                  (prefix (if (>= (length sync-day) 10) (substring sync-day 0 10) sync-day))
                  (match-rel nil))
             (dotimes (i cnt)
               (let* ((bi (+ s-idx i))
                      (bd (and (< bi total) (plist-get (aref bar-vec bi) :day))))
                 (when (and bd (or (equal bd sync-day)
                                   (string-prefix-p prefix bd)
                                   (string-prefix-p bd sync-day)))
                   (setq match-rel i))))
             (when (integerp match-rel)
               (let* ((hb (aref bar-vec (+ s-idx match-rel)))
                      (cx (+ (* match-rel step) (* 0.5 step)))
                      (cl (plist-get hb :close))
                      (op (or (plist-get hb :open) cl))
                      (col (if (and (numberp cl) (numberp op) (>= cl op)) up-color down-color))
                      (dec (or (plist-get g :dec) decimals)))
                 (dolist (c (egaf-market-ui--hover-tooltip-cmds
                             st cx (+ top-pad 22.0) w h
                             (list (list (format "联动 %s" (or (plist-get hb :day) "")) (egaf-style-get st :text) 'bold)
                                   (list (format "收 %s" (egaf-market-ui--fmt-price cl dec)) col 'bold))
                             cx top-pad (- h bot-axis-h)))
                   (push c cmds))))))
         (nreverse cmds))))))

(egaf-defcomponent egaf-market-kline-chart (&key bars live-bars symbol period mode prev-close
                                                 main-ind sub-ind sub-inds show-cyq
                                                 price-lines drawings draw-anchor note-dates
                                                 trade-markers
                                                 overlays overlay-align overlay-anchor-day
                                                 overlay-bars overlay-name
                                                 ruler-a ruler-b
                                                 compact chart-w
                                                 up-color down-color decimals
                                                 (height 'fill) flex key id)
  "Zero-jank GPU chart isolating static history, live tip, and crosshair."
  (let* ((st (egaf-use-style))
         (app (egaf-use-app))
         (eff-bars (if (and live-bars app)
                       (or (egaf-get app :kline-bars) bars)
                     bars))
         (geom-ref (egaf-use-ref :chart-geom nil))
         (hover-idx-ref (egaf-use-ref :hover-idx nil))
         (bar-vec-ref (egaf-use-ref :bar-vec-ref nil))
         (hist-state-ref (egaf-use-ref :hist-state nil))
         (bar-vec (egaf-use-memo :bar-vec (list eff-bars) (lambda () (vconcat eff-bars))))
         (nbars (length bar-vec))
         (intra-p (egaf-market-ui--intraday-mode-p mode period))
         (m-ind (or main-ind 'ma))
         (s-inds (if intra-p
                     '(vol)
                   (or (and (consp sub-inds) sub-inds)
                       (list (or sub-ind 'vol)))))
         (s-ind (or (car s-inds) 'vol))
         (raw-off (if (and (not compact) app) (egaf-get app :chart-offset 0) 0))
         (raw-cnt (if (and (not compact) app) (egaf-get app :chart-count 90) 90))
         (win (egaf-market-ui--chart-window nbars intra-p raw-off raw-cnt))
         (start-idx (nth 0 win))
         (end-idx (nth 1 win))
         (vis-n (nth 2 win))
         (eff-off (nth 3 win))
         (live-split-p (and (not compact)
                            (= eff-off 0)
                            (>= vis-n 2)
                            (not show-cyq)))
         (tail-bar (and (> end-idx 0) (aref bar-vec (1- end-idx))))
         (prev-tail (and (>= end-idx 2) (aref bar-vec (- end-idx 2))))
         (first-bar (and (> nbars 0) (< start-idx nbars) (aref bar-vec start-idx)))
         (first-open (and first-bar
                          (float (or (plist-get first-bar :open)
                                     (plist-get first-bar :close)
                                     0.0))))
         (prev-close
          (if (and intra-p first-open (> first-open 0.0))
              (if (and (numberp prev-close) (> prev-close 0.0)
                       (>= prev-close (* first-open 0.35))
                       (<= prev-close (* first-open 2.80)))
                  prev-close
                first-open)
            prev-close))
         (dec (egaf-market-ui--price-decimals
               (or prev-close (plist-get tail-bar :close))
               decimals))
         (bg-col (egaf-style-get st :bg)))
    (ignore chart-w)
    (egaf-untracked (egaf-set-value bar-vec-ref bar-vec))
    (if (= nbars 0)
        (let ((node-missing (and (not (eq egfx-default-backend 'mock))
                                 (not (plist-get (egaf-market-api-node-info) :ok)))))
          (egaf-box :key (or key 'kline-empty) :width 'fill :height height :flex flex
                    :align 'center :justify 'center :bg bg-col
            (egaf-text (cond
                        (node-missing
                         "等待 Node.js 18+ 运行时就绪后加载行情（请点击上方「一键安装内置 Node」或选择本地路径）")
                        ((equal period "1d")
                         (format "正在加载 %s 今日实时分时…" (or symbol "")))
                        (t
                         (format "正在加载 %s 行情序列…" (or symbol ""))))
                       :size 12.0 :color (egaf-style-get st :text-muted))))
      (let* ((hist-sig (list nbars start-idx vis-n symbol period mode prev-close
                             m-ind s-ind s-inds show-cyq price-lines drawings draw-anchor
                             note-dates trade-markers overlays overlay-align overlay-anchor-day
                             overlay-bars overlay-name ruler-a ruler-b
                             up-color down-color dec live-split-p))
             (hs (egaf-untracked (egaf-value hist-state-ref)))
             (g (egaf-untracked (egaf-value geom-ref)))
             (can-reuse (and live-split-p hs g
                             (equal (plist-get hs :sig) hist-sig)
                             (equal (plist-get hs :prev-tail) prev-tail)
                             (egaf-market-ui--tail-within-geom-p
                              tail-bar g intra-p m-ind prev-close vis-n)))
             (hist-rev (if can-reuse
                           (plist-get hs :rev)
                         (1+ (or (plist-get hs :rev) 0)))))
        (unless can-reuse
          (egaf-untracked
            (egaf-set-value hist-state-ref
                            (list :rev hist-rev :sig hist-sig :prev-tail prev-tail))))
        (egaf-vstack
         :key (or key id 'kline-root) :id (or id 'mkt-kline-chart)
         :width 'fill :height (or height 'fill) :flex (or flex 1.0) :bg bg-col
         (unless compact
           (egaf-market-chart-telemetry
            :key (format "%s-tel" (or key "kline")) :app app :bar-vec bar-vec
            :hover-idx-ref hover-idx-ref
            :period (or period "1D") :mode mode :prev-close prev-close :main-ind m-ind
            :up-color up-color :down-color down-color :decimals dec))
         (egaf-zstack
          :key (format "%s-stage" (or key "kline")) :width 'fill :height 'fill :flex 1.0
          (egaf-market-chart-base
           :key (format "%s-base" (or key "kline"))
           :app (unless compact app)
           :bar-vec-ref bar-vec-ref :hist-rev hist-rev :live-split-p live-split-p
           :geom-ref geom-ref
           :symbol symbol :period (or period "1D") :mode mode :prev-close prev-close
           :main-ind m-ind :sub-ind s-ind :sub-inds s-inds :show-cyq show-cyq
           :price-lines price-lines :drawings drawings :draw-anchor draw-anchor
           :note-dates note-dates :trade-markers trade-markers
           :overlays overlays :overlay-align overlay-align
           :overlay-anchor-day overlay-anchor-day
           :overlay-bars overlay-bars :overlay-name overlay-name
           :ruler-a ruler-a :ruler-b ruler-b
           :up-color up-color :down-color down-color :decimals dec)
          (when live-split-p
            (egaf-market-chart-live-tip
             :key (format "%s-tip" (or key "kline"))
             :bar-vec-ref bar-vec-ref :geom-ref geom-ref :tail-bar tail-bar
             :mode mode :prev-close prev-close :main-ind m-ind :sub-ind s-ind
             :up-color up-color :down-color down-color :decimals dec))
          (if compact
              (egaf-market-chart-sync-cursor
               :key (format "%s-sync" (or key "kline"))
               :app app :bar-vec-ref bar-vec-ref :geom-ref geom-ref
               :up-color up-color :down-color down-color :decimals dec)
            (egaf-market-chart-crosshair
             :key (format "%s-xhair" (or key "kline"))
             :app app :bar-vec-ref bar-vec-ref :geom-ref geom-ref
             :hover-idx-ref hover-idx-ref
             :period (or period "1D") :mode mode :prev-close prev-close
             :main-ind m-ind :sub-ind s-ind
             :sub-inds s-inds
             :up-color up-color :down-color down-color :decimals dec)))
         (when (and (not compact) app (not intra-p))
           (egaf-market-chart-indicator-bar
            :key (format "%s-indbar" (or key "kline"))
            :app app :main-ind m-ind :sub-inds s-inds)))))))


(provide 'egaf-market-chart)
;;; egaf-market-chart.el ends here
