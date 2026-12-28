;;; egaf-market-tests.el --- Headless ERT acceptance tests for egaf-market -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verifies real pointer-click navigation across all 7 workspaces:
;; 1. `看盘' (F5 5-Level Order Book + Ticks + Intraday Anomaly Radar + 10-Period
;;    Charting + CYQ Chip Distribution Profile + Smooth Trackpad Zoom).
;; 2. `选股' (Eastmoney multi-factor stock screener, convertible bond double-low,
;;    and board constituent drill).
;; 3. `F9资料' (Deep company financials, 3Y valuation band, peer PK, announcements).
;; 4. `板块' (Industry/Concept squarified treemap & constituent drill-down).
;; 5. `期权' (Full multi-market Options T-Matrix, 3 column views, 4 bottom GPU
;;    analytics/strategy/contract-kline modes, all expiries & strikes).
;; 6. `复盘/数据' (7x24 Telegraph, Limit-Up Ladder, Dragon-Tiger, Margin Balance,
;;    Block Trades & Insider Holdings, Earnings Forecast Calendar).
;; 7. `模拟盘' (Isolated paper order ticket, pre-trade risk modal & ledger).
;; Also verifies centered `?` EGAF GPU Command Panel, centered `/` All-Market
;; Search Omnibox, financial font presets, and zero-clipping responsive layout
;; across `1280px', `860px', and `500px' split widths.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'egfx)
(require 'egaf)
(require 'egaf-market)

(ert-deftest egaf-market-test-workstation-f5-f9-screener-periods-and-responsive ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (orig-canvas (symbol-function 'egfx-canvas))
        (cap-down nil)
        (cap-up nil)
        (cap-click nil)
        (cap-dclick nil)
        (cap-hover nil)
        (cap-drag nil)
        (cap-wheel nil)
        (cap-resize nil))
    (save-window-excursion
      (cl-letf (((symbol-function 'egfx-canvas)
                 (lambda (&rest args)
                   (unless cap-down
                     (setq cap-down (plist-get args :on-pointer-down)
                           cap-up (plist-get args :on-pointer-up)
                           cap-click (plist-get args :on-click)
                           cap-dclick (plist-get args :on-double-click)
                           cap-hover (plist-get args :on-hover)
                           cap-drag (plist-get args :on-drag)
                           cap-wheel (plist-get args :on-wheel)
                           cap-resize (plist-get args :on-resize)))
                   (apply orig-canvas args))))
        (let* ((buf (egaf-market))
               (app (and buf (egaf-buffer-app buf))))
          (unwind-protect
              (cl-flet ((click-id (id)
                          (let ((r (egaf-layout-rect app id)))
                            (should r)
                            (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                                  (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                              (funcall cap-down  (list :type 'pointer-down :button 'left :x cx :y cy))
                              (funcall cap-up    (list :type 'pointer-up   :button 'left :x cx :y cy :clicks 1))
                              (when (functionp cap-click)
                                (funcall cap-click (list :type 'click :button 'left :x cx :y cy :clicks 1)))))))
                (should (buffer-live-p buf))
                (should (egaf-live-p app))
                (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 1280 800))

                ;; 1. Default view is research-first (`看盘' + F5 dock, NO order ticket!),
                ;; cobalt accent override (zero cyan-green), and symmetrical segmented tabs.
                (should (eq (egaf-get app :tab) 'terminal))
                (should (eq (egaf-get app :theme) 'emacs))
                (should (member (downcase (egaf-style-get (egaf-app-style app) :accent))
                                '("#4c8dff" "#2563eb")))
                (should (>= (nth 2 (egaf-layout-rect app 'mkt-tabs-boards)) 56.0))
                (should (>= (nth 2 (egaf-layout-rect app 'mkt-tabs-options)) 56.0))
                (should (null (egaf-layout-rect app 'mkt-btn-submit-order)))
                (should (egaf-layout-rect app 'mkt-watch-table))
                (should (egaf-layout-rect app 'mkt-hero-session))
                (should (egaf-layout-rect app 'mkt-btn-draw))
                (should (egaf-layout-rect app 'mkt-kline-vector))
                (should (egaf-layout-rect app 'mkt-kline-crosshair))
                (should (egaf-layout-rect app 'mkt-f5-tabs))
                ;; Verify watchlist width >= 232dp on wide/medium viewports (no clipping!).
                (should (>= (nth 2 (egaf-layout-rect app 'mkt-watch-table)) 230.0))

                ;; 1b. Interactive K-line horizontal drag-to-pan, wheel zoom, trackpad swipe,
                ;; `[回最新▸]' reset button, and zero-root-dirty crosshair hover isolation.
                (let* ((kr (egaf-layout-rect app 'mkt-kline-crosshair))
                       (kx (+ (nth 0 kr) (* 0.5 (nth 2 kr))))
                       (ky (+ (nth 1 kr) (* 0.4 (nth 3 kr)))))
                  (should (= (egaf-get app :chart-offset) 0))
                  (should (= (egaf-get app :chart-count) 90))
                  (should (null (egaf-layout-rect app 'mkt-chart-latest)))
                  ;; Scrubbing crosshair across 12 bars must NOT dirty root app or re-render base chart!
                  (let ((base-inst nil))
                    (maphash (lambda (_k v)
                               (when (eq (egaf-instance-comp-name v) 'egaf-market-chart-base)
                                 (setq base-inst v)))
                             (egaf-app-instances app))
                    (should base-inst)
                    (let ((base-rc (egaf-instance-render-count base-inst)))
                      (dotimes (i 12)
                        (funcall cap-hover (list :type 'hover :x (+ (nth 0 kr) (* i 18.0)) :y ky)))
                      (should (null (egaf-app-root-dirty app)))
                      (should (= (egaf-instance-render-count base-inst) base-rc))))
                  ;; Drag right (+180dp) -> slides into earlier historical K-lines!
                  (funcall cap-drag (list :type 'drag-start :x kx :y ky))
                  (funcall cap-drag (list :type 'drag-move :x (+ kx 180.0) :y ky))
                  (funcall cap-drag (list :type 'drag-end :x (+ kx 180.0) :y ky))
                  (should (> (egaf-get app :chart-offset) 12))
                  (should (egaf-layout-rect app 'mkt-chart-latest))
                  ;; Click `[回最新▸]' -> snaps straight back to offset 0!
                  (click-id 'mkt-chart-latest)
                  (should (= (egaf-get app :chart-offset) 0))
                  (should (null (egaf-layout-rect app 'mkt-chart-latest)))
                  ;; Trackpad smooth continuous zoom (`:code 1') vs discrete wheel (`:code 0'):
                  ;; A small trackpad delta (`:dy 3.0') must gently adjust by at most 1-2 bars
                  ;; (NOT slam 13+ bars!), and 15 trackpad frames (`:dy 2.0') must land smoothly
                  ;; around ~78-81 bars instead of collapsing to 18!
                  (funcall cap-wheel (list :type 'wheel :code 1 :x kx :y ky :dx 0.0 :dy 3.0))
                  (should (<= (- 90 (egaf-get app :chart-count)) 2))
                  (dotimes (_ 14)
                    (funcall cap-wheel (list :type 'wheel :code 1 :x kx :y ky :dx 0.0 :dy 2.0)))
                  (should (and (>= (egaf-get app :chart-count) 75)
                               (<= (egaf-get app :chart-count) 84)))
                  ;; Trackpad horizontal pan (`:code 1 :dx 24.0') & discrete wheel (`:code 0 :dy 4.0')
                  (funcall cap-wheel (list :type 'wheel :code 1 :x kx :y ky :dx 24.0 :dy 0.0))
                  (should (> (egaf-get app :chart-offset) 0))
                  (let ((before-disc (egaf-get app :chart-count)))
                    (funcall cap-wheel (list :type 'wheel :code 0 :x kx :y ky :dx 0.0 :dy 4.0))
                    (should (< (egaf-get app :chart-count) before-disc)))
                  ;; Double-click resets both pan offset and zoom level!
                  (funcall cap-dclick (list :type 'double-click :x kx :y ky :clicks 2))
                  (should (= (egaf-get app :chart-offset) 0))
                  (should (= (egaf-get app :chart-count) 90))
                  ;; Right-side CYQ Chip Distribution Profile (`[筹码]')
                  (click-id 'mkt-btn-cyq)
                  (should (egaf-get app :show-cyq))
                  (click-id 'mkt-btn-cyq)
                  (should-not (egaf-get app :show-cyq)))

                ;; 1c. Clickable Quote-Header industry badge drills into Screener constituents!
                (click-id 'mkt-hero-industry)
                (should (eq (egaf-get app :tab) 'screener))
                (should (equal (egaf-get app :scr-board-name) "有色金属"))
                (should (egaf-layout-rect app 'mkt-scr-board-chip))
                (click-id 'mkt-scr-board-chip)
                (should (null (egaf-get app :scr-board-code)))
                (click-id 'mkt-tabs-terminal)
                (should (eq (egaf-get app :tab) 'terminal))

                ;; 2. Full Eastmoney Periods (`分时', `周K', `月K'), Adjustment & Indicators.
                (click-id 'mkt-tf-1d)
                (should (equal (egaf-get app :period) "1d"))
                (should (equal (plist-get (egaf-get app :kline) :mode) "intraday"))
                (click-id 'mkt-tf-1W)
                (should (equal (egaf-get app :period) "1W"))
                (should (equal (plist-get (egaf-get app :kline) :mode) "candle"))
                (click-id 'mkt-tf-1M)
                (should (equal (egaf-get app :period) "1M"))
                (click-id 'mkt-mind-boll)
                (should (eq (egaf-get app :main-ind) 'boll))
                (click-id 'mkt-sind-macd)
                (should (eq (egaf-get app :sub-ind) 'macd))
                (click-id 'mkt-sind-kdj)
                (should (eq (egaf-get app :sub-ind) 'kdj))
                (click-id 'mkt-sind-rsi)
                (should (eq (egaf-get app :sub-ind) 'rsi))

                ;; F5 right dock 4 sub-tabs (`五档' -> `简况' -> `资金' -> `异动').
                (click-id 'mkt-f5-tabs-brief)
                (should (eq (egaf-get app :f5-sub) 'brief))
                (click-id 'mkt-f5-tabs-flow)
                (should (eq (egaf-get app :f5-sub) 'flow))
                (click-id 'mkt-f5-tabs-radar)
                (should (eq (egaf-get app :f5-sub) 'radar))
                (should (egaf-layout-rect app 'mkt-f5-radar-scroll))
                (should (consp (egaf-get app :radar-items)))
                (click-id 'mkt-f5-tabs-orderbook)
                (should (eq (egaf-get app :f5-sub) 'orderbook))

                ;; 3. Workspace 2 (`选股' Multi-Factor Screener — verify proportional wide-screen columns).
                (egfx-configure (egaf-canvas-of app) :width 1600 :height 820)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 1600 820))
                (click-id 'mkt-tabs-screener)
                (should (eq (egaf-get app :tab) 'screener))
                (should (egaf-layout-rect app 'mkt-screener-table))
                ;; At 1600px wide, `名称' header must NOT absorb a >200px desert!
                (let ((r-name (egaf-layout-rect app 'mkt-scr-hdr-name))
                      (r-last (egaf-layout-rect app 'mkt-screener-table-sort-last)))
                  (should r-name)
                  (should r-last)
                  (should (< (nth 2 r-name) 190.0))
                  (should (> (nth 2 r-last) 85.0)))
                (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 1280 800))
                (click-id 'mkt-scr-p-cbond)
                (should (equal (egaf-get app :scr-preset) "cbond"))
                (should (numberp (plist-get (car (plist-get (egaf-get app :scr-data) :rows)) :double_low)))
                (click-id 'mkt-scr-p-cn_value)
                (should (equal (egaf-get app :scr-preset) "cn_value"))
                (click-id 'mkt-f-mc-large)
                (should (equal (egaf-get app :scr-mcap) "large"))

                ;; 4. Workspace 3 (`F9资料' Deep Company Research + Centered GPU Announcement Modal + Multi-Stock PK).
                (click-id 'mkt-tabs-f9)
                (should (eq (egaf-get app :tab) 'f9))
                (should (egaf-layout-rect app 'mkt-f9-scroll))
                (should (egaf-layout-rect app 'mkt-f9-val-band))
                (should (egaf-layout-rect app 'mkt-f9-peers))
                (should (consp (plist-get (egaf-get app :f9-data) :peers)))
                (should (consp (plist-get (egaf-get app :f9-data) :financials)))
                (should (consp (plist-get (egaf-get app :f9-data) :reports)))
                ;; Announcement opens as a centered EGAF GPU Modal (NO raw plain-text buffer split!).
                (egaf-market-api-open-announcement
                 app (car (plist-get (egaf-get app :f9-data) :announcements)))
                (let ((apop (egaf-popup-active)))
                  (should (egaf-popup-live-p apop))
                  (should (eq (egaf-popup-name apop) 'egaf-market-announcement))
                  (should (null (get-buffer "*Market Announcement*")))
                  (egaf-popup-close apop))
                ;; Switch F9 into Multi-Stock Side-by-Side PK (`多股同屏 PK')
                (click-id 'mkt-f9-mode-tabs-pk)
                (should (eq (egaf-get app :f9-mode) 'pk))
                (should (egaf-layout-rect app 'mkt-pk-chart))
                (should (egaf-layout-rect app 'mkt-pk-matrix))
                (click-id 'mkt-pk-d-120)
                (should (= (egaf-get app :pk-days) 120))
                (click-id 'mkt-f9-mode-tabs-single)
                (should (eq (egaf-get app :f9-mode) 'single))

                ;; 5. Workspace 4 (`板块': Industry & Concept Heatmap) & Workspace 5 (`期权': Full Derivatives Desk).
                (click-id 'mkt-tabs-boards)
                (should (eq (egaf-get app :tab) 'boards))
                (should (egaf-layout-rect app 'mkt-sector-treemap))
                (click-id 'mkt-boards-tabs-concept)
                (should (eq (egaf-get app :boards-sub) 'concept))

                (click-id 'mkt-tabs-options)
                (should (eq (egaf-get app :tab) 'options))
                (should (egaf-layout-rect app 'mkt-options-table))
                (click-id 'mkt-opt-u-AAPL)
                (should (equal (egaf-get app :opt-underlying) "AAPL"))
                (click-id 'mkt-opt-cm-greeks)
                (should (eq (egaf-get app :opt-col-mode) 'greeks))
                (click-id 'mkt-opt-cm-value)
                (should (eq (egaf-get app :opt-col-mode) 'value))
                (click-id 'mkt-opt-rm-all)
                (should (eq (egaf-get app :opt-strike-range) 'all))
                (click-id 'mkt-opt-dock-tabs-oi)
                (should (eq (egaf-get app :opt-dock-sub) 'oi))
                (click-id 'mkt-opt-dock-tabs-strategy)
                (should (eq (egaf-get app :opt-dock-sub) 'strategy))
                (click-id 'mkt-opt-sp-iron-condor)
                (should (eq (egaf-get app :opt-strategy-preset) 'iron-condor))
                (should (= (length (egaf-get app :opt-legs)) 4))
                (click-id 'mkt-opt-dock-tabs-kline)
                (should (eq (egaf-get app :opt-dock-sub) 'kline))
                (should (consp (plist-get (egaf-get app :opt-contract-kline) :bars)))
                (click-id 'mkt-opt-cm-standard)
                (click-id 'mkt-opt-dock-tabs-smile)

                ;; 5b. Workspace 6 (`复盘/数据': Telegraph, Limit-Up, LHB, Margin, Block/Holders & Calendar).
                (click-id 'mkt-tabs-review)
                (should (eq (egaf-get app :tab) 'review))
                (should (egaf-layout-rect app 'mkt-telegraph-scroll))
                (click-id 'mkt-rev-only-imp)
                (should (egaf-get app :review-only-imp))
                (click-id 'mkt-review-tabs-limitup)
                (should (eq (egaf-get app :review-sub) 'limitup))
                (should (egaf-layout-rect app 'mkt-limitup-table))
                (click-id 'mkt-review-tabs-lhb)
                (should (eq (egaf-get app :review-sub) 'lhb))
                (should (egaf-layout-rect app 'mkt-lhb-table))
                (click-id 'mkt-review-tabs-margin)
                (should (eq (egaf-get app :review-sub) 'margin))
                (should (egaf-layout-rect app 'mkt-margin-table))
                (click-id 'mkt-review-tabs-capital)
                (should (eq (egaf-get app :review-sub) 'capital))
                (should (egaf-layout-rect app 'mkt-block-table))
                (should (egaf-layout-rect app 'mkt-holder-table))
                (click-id 'mkt-review-tabs-calendar)
                (should (eq (egaf-get app :review-sub) 'calendar))
                (should (egaf-layout-rect app 'mkt-calendar-table))
                (click-id 'mkt-review-tabs-macro)
                (should (eq (egaf-get app :review-sub) 'macro))
                (should (egaf-layout-rect app 'mkt-macro-table))
                (should (numberp (plist-get (egaf-get app :review-data) :spread_bp)))

                ;; 6. Workspace 7 (`持仓/模拟': Default Isolated Real Broker Holdings Ledger + Simulated Paper Desk).
                (click-id 'mkt-tabs-paper)
                (should (eq (egaf-get app :tab) 'paper))
                (should (eq (egaf-get app :paper-mode) 'real))
                (should (egaf-layout-rect app 'mkt-real-holdings-table))
                (should (egaf-layout-rect app 'mkt-btn-add-real-holding))
                (click-id 'mkt-btn-add-real-holding)
                (let ((rhpop (egaf-popup-active)))
                  (should (egaf-popup-live-p rhpop))
                  (should (eq (egaf-popup-name rhpop) 'egaf-market-real-holding-modal))
                  (egaf-app-click (egaf-popup-app rhpop) 'mkt-rh-save)
                  (should-not (egaf-popup-live-p rhpop)))
                ;; Switch to Simulated Paper Trading & Ledger sub-mode
                (click-id 'mkt-paper-mode-tabs-sim)
                (should (eq (egaf-get app :paper-mode) 'sim))
                (should (egaf-layout-rect app 'mkt-btn-submit-order))
                (should (egaf-layout-rect app 'mkt-positions-table))
                (click-id 'mkt-btn-submit-order)
                (should (egaf-layout-rect app 'egaf-confirm-ok))
                (with-current-buffer buf
                  (egaf-dismiss-or-escape app))
                (should (null (egaf-layout-rect app 'egaf-confirm-ok)))
                (click-id 'mkt-paper-mode-tabs-real)
                (click-id 'mkt-tabs-terminal)
                (should (eq (egaf-get app :tab) 'terminal))

                ;; 7. Centered All-Market Search Omnibox (auto-scroll + outside-click),
                ;; `?` GPU Panel & Interactive Persisted Settings Page.
                (let ((wl-before (length (egaf-get app :watchlist))))
                  (click-id 'mkt-btn-search)
                  (let ((pop (egaf-popup-active)))
                    (should (egaf-popup-live-p pop))
                    (should (eq (egaf-popup-name pop) 'egaf-market-omnibox))
                    (let* ((papp (egaf-popup-app pop))
                           (km (egaf-popup-emulation-map pop))
                           (down-cmd (lookup-key km (kbd "<down>"))))
                      (should (commandp down-cmd))
                      (dotimes (_ 14) (funcall down-cmd))
                      (egaf--flush-app papp)
                      (should (> (cdr (egaf-scroll-offset papp 'egaf-market-omnibox-scroll)) 0.0))
                      (egaf-editable-type papp 'egaf-market-omnibox-input "gzmt")
                      (should (= (length (egaf-get app :watchlist)) wl-before))
                      (should (equal (plist-get (car (egaf-get papp :items)) :symbol)
                                     "sh600519")))
                    ;; Outside pointer press on parent canvas dismisses popup without tab switch!
                    (let ((tr (egaf-layout-rect app 'mkt-tabs-screener)))
                      (funcall cap-down (list :type 'pointer-down :button 'left
                                              :x (+ (nth 0 tr) 16.0) :y (+ (nth 1 tr) 10.0)))
                      (funcall cap-up   (list :type 'pointer-up :button 'left :clicks 1
                                              :x (+ (nth 0 tr) 16.0) :y (+ (nth 1 tr) 10.0)))
                      (when (functionp cap-click)
                        (funcall cap-click (list :type 'click :button 'left :clicks 1
                                                 :x (+ (nth 0 tr) 16.0) :y (+ (nth 1 tr) 10.0)))))
                    (should-not (egaf-popup-live-p pop))
                    (should (eq (egaf-get app :tab) 'terminal)))
                  (egaf-market-select "泡泡玛特")
                  (should (equal (egaf-get app :selected-symbol) "hk09992")))

                ;; Interactive Settings page (`mkt-btn-settings')
                (click-id 'mkt-btn-settings)
                (should (eq (egaf-get app :tab) 'settings))
                (should (egaf-layout-rect app 'mkt-settings-scroll))
                (click-id 'mkt-set-cs-intl)
                (should (eq (egaf-get app :color-scheme) 'intl))
                (click-id 'mkt-set-font-wenkai)
                (should (eq (egaf-get app :font-preset) 'wenkai))
                (click-id 'mkt-set-bm-sh000688)
                (should (member "sh000688" (egaf-get app :benchmark-symbols)))
                (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-cnt-140)
                (click-id 'mkt-set-cnt-140)
                (should (= (egaf-get app :chart-count) 140))
                (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-done)
                (click-id 'mkt-set-done)
                (should (eq (egaf-get app :tab) 'terminal))

                (with-current-buffer buf
                  (egaf-market-dispatch))
                (let ((cpop (egaf-popup-active)))
                  (should (egaf-popup-live-p cpop))
                  (should (eq (egaf-popup-placement cpop) 'center))
                  (egaf-popup-close cpop))

                ;; 8. Medium 860px split-window resize: F5 dock hides automatically so
                ;; Watchlist still receives >= 232px width without clipping `%Chg'!
                (egfx-configure (egaf-canvas-of app) :width 860 :height 760)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 860 760))
                (should (null (egaf-layout-rect app 'mkt-f5-tabs)))
                (should (>= (nth 2 (egaf-layout-rect app 'mkt-watch-table)) 230.0))

                ;; 9. Narrow 500px split-window resize: toolbar wraps cleanly into 2 rows
                ;; and terminal split flips vertically (`y(watch) > y(kline)', full 500px width!).
                (egfx-configure (egaf-canvas-of app) :width 500 :height 760)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 500 760))
                (let ((r-tabs (egaf-layout-rect app 'mkt-tabs))
                      (r-set (egaf-layout-rect app 'mkt-btn-settings))
                      (r-kline (egaf-layout-rect app 'mkt-kline-vector))
                      (r-watch (egaf-layout-rect app 'mkt-watch-table)))
                  (should r-tabs)
                  (should r-set)
                  (should (>= (nth 1 r-set) (+ (nth 1 r-tabs) (nth 3 r-tabs))))
                  (should (> (nth 1 r-watch) (nth 1 r-kline)))
                  (should (>= (nth 2 r-watch) 480.0))))
            (ignore-errors (egaf-popup-destroy 'egaf-market-omnibox))
            (when (buffer-live-p buf)
              (kill-buffer buf))))))))

(ert-deftest egaf-market-test-settings-json-persistence ()
  "Verify interactive Settings page persists `settings.json' across restarts."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (tmp-dir (make-temp-file "egaf-market-settings-test-" t))
         (egaf-market-state-dir tmp-dir)
         (egaf-market-persist-in-mock t))
    (unwind-protect
        (save-window-excursion
          (let* ((buf1 (egaf-market))
                 (app1 (and buf1 (egaf-buffer-app buf1))))
            (unwind-protect
                (progn
                  (egaf-app-click app1 'mkt-btn-settings)
                  (should (eq (egaf-get app1 :tab) 'settings))
                  (egaf-app-click app1 'mkt-set-cs-intl)
                  (egaf-app-click app1 'mkt-set-font-pragmata)
                  (egaf-app-click app1 'mkt-set-bm-sh000688)
                  (egaf-app-click app1 'mkt-set-cnt-140)
                  (should (file-exists-p (expand-file-name "settings.json" tmp-dir))))
              (when (buffer-live-p buf1) (kill-buffer buf1))))
          ;; Verify `0 ms` cold-boot `snapshot.json' was written on unmount and round-trips losslessly!
          (should (file-exists-p (expand-file-name "snapshot.json" tmp-dir)))
          (let ((snap (egaf-market-api-load-snapshot)))
            (should (equal (plist-get snap :selected_symbol) "sh601899"))
            (should (consp (plist-get snap :watchlist)))
            (should (consp (plist-get (plist-get snap :kline) :bars))))
          ;; Cold-open a brand new `egaf-market' instance and verify hydration!
          (let* ((buf2 (egaf-market))
                 (app2 (and buf2 (egaf-buffer-app buf2))))
            (unwind-protect
                (progn
                  (should (eq (egaf-get app2 :color-scheme) 'intl))
                  (should (eq (egaf-get app2 :font-preset) 'pragmata))
                  (should (member "sh000688" (egaf-get app2 :benchmark-symbols)))
                  (should (cl-find "sh000688" (egaf-get app2 :benchmarks)
                                   :test #'equal :key (lambda (b) (plist-get b :symbol))))
                  (should (= (egaf-get app2 :chart-count) 140))
                  (should (= (egaf-get app2 :default-chart-count) 140)))
              (when (buffer-live-p buf2) (kill-buffer buf2)))))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-docked-sidebar ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    (save-window-excursion
      (let* ((buf (egaf-market-sidebar))
             (app (and buf (egaf-buffer-app buf))))
        (unwind-protect
            (progn
              (should (buffer-live-p buf))
              (should (egaf-live-p app))
              (should (egaf-layout-rect app 'mkt-sb-table)))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

(ert-deftest egaf-market-test-all-pages-multi-width-layout-audit-and-board-drill ()
  "Audit all 6 workspaces across 6 viewport widths (400..1480px) and verify board -> screener drill."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    (save-window-excursion
      (let* ((buf (egaf-market))
             (app (and buf (egaf-buffer-app buf))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              ;; 1. Verify all 10 screener presets (incl. `cbond') + all 4 filter groups update state & data cleanly.
              (egaf-app-click app 'mkt-tabs-screener)
              (should (eq (egaf-get app :tab) 'screener))
              (dolist (p '("cn_inflow" "cn_gainers" "cn_active" "cn_value"
                           "cn_kcb" "cn_cyb" "cbond" "hk_hot" "us_hot" "etf_core"))
                (egaf-app-click app (intern (format "mkt-scr-p-%s" p)))
                (should (equal (egaf-get app :scr-preset) p))
                (should (equal (plist-get (egaf-get app :scr-data) :preset) p))
                (should (consp (plist-get (egaf-get app :scr-data) :rows))))
              (egaf-app-click app 'mkt-f-pe-low)
              (should (equal (egaf-get app :scr-pe) "low"))
              (egaf-app-click app 'mkt-f-chg-up)
              (should (equal (egaf-get app :scr-chg) "up"))
              (egaf-app-click app 'mkt-f-turn-active)
              (should (equal (egaf-get app :scr-turn) "active"))

              ;; 2. Verify sector tile click on `板块/期权` ALWAYS drills to `选股` even with Sina `new_*` code!
              (egaf-set app :sectors
                        '((:code "new_ylqx" :name "医疗器械" :kind "industry"
                           :change_pct 3.25 :amount_yi 480.0 :inflow_yi 12.4
                           :leader "迈瑞医疗 (+4.2%)" :leader_symbol "sz300760")))
              (egaf-app-click app 'mkt-tabs-boards)
              (should (eq (egaf-get app :tab) 'boards))
              (let* ((tr (egaf-layout-rect app 'mkt-sector-treemap))
                     (cv (egaf-canvas-of app))
                     (tx (+ (nth 0 tr) 40.0))
                     (ty (+ (nth 1 tr) 40.0)))
                (should tr)
                (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x tx :y ty))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x tx :y ty)))
              (should (eq (egaf-get app :tab) 'screener))
              (should (equal (egaf-get app :scr-board-code) "new_ylqx"))
              (should (equal (egaf-get app :scr-board-name) "医疗器械"))
              (should (egaf-layout-rect app 'mkt-scr-board-chip))

              ;; 3. Exhaustive `egaf-layout-audit' across all 20 workspace views x 6 widths (400..1480px) = 120 layouts!
              (dolist (view '((terminal . 1x1)
                              (terminal . cyq)
                              (terminal . 2x2)
                              (screener . eq)
                              (screener . cbond)
                              (f9       . single)
                              (f9       . pk)
                              (boards   . industry)
                              (options  . smile)
                              (options  . strategy)
                              (review   . telegraph)
                              (review   . limitup)
                              (review   . lhb)
                              (review   . margin)
                              (review   . capital)
                              (review   . calendar)
                              (review   . macro)
                              (paper    . real)
                              (paper    . sim)
                              (settings . nil)))
                (egaf-market-ui-switch-tab app (car view))
                (cond
                 ((eq (car view) 'terminal)
                  (if (eq (cdr view) 'cyq)
                      (progn
                        (egaf-market-ui-set-chart-layout app '1x1)
                        (egaf-set app :show-cyq t))
                    (egaf-set app :show-cyq nil)
                    (egaf-market-ui-set-chart-layout app (or (cdr view) '1x1))))
                 ((eq (car view) 'screener)
                  (egaf-market-api-load-screener
                   app (list :preset (if (eq (cdr view) 'cbond) "cbond" "cn_inflow")
                             :board_code "" :board_name "")))
                 ((eq (car view) 'f9)
                  (egaf-set app :f9-mode (or (cdr view) 'single))
                  (when (eq (cdr view) 'pk)
                    (egaf-market-api-load-pk app)))
                 ((eq (car view) 'boards)
                  (egaf-set app :boards-sub (cdr view)))
                 ((eq (car view) 'options)
                  (egaf-set app :opt-dock-sub (cdr view))
                  (when (eq (cdr view) 'strategy)
                    (egaf-market-ui-opt-apply-preset app 'iron-condor)))
                 ((eq (car view) 'review)
                  (egaf-set app :review-sub (cdr view))
                  (egaf-market-api-load-review app (symbol-name (cdr view))))
                 ((eq (car view) 'paper)
                  (egaf-set app :paper-mode (or (cdr view) 'real))))
                (dolist (w '(400 480 640 860 1024 1480))
                  (egfx-configure (egaf-canvas-of app) :width w :height 780)
                  (egaf-refresh app)
                  (let ((issues (egaf-layout-audit app)))
                    (when issues
                      (ert-fail (format "Layout audit failed on view=%S width=%dpx: %S"
                                        view w issues)))
                    (should (null issues)))))
              (egaf-set app :show-cyq nil)
              (egaf-market-ui-set-chart-layout app '1x1))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

(ert-deftest egaf-market-test-multichart-ruler-overlay-alerts-notes-and-shared-sidebar ()
  "Verify multi-chart grid, 2-bar range ruler, relative overlay, GPU alerts, Org notes & shared sidebar."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (tmp-dir (make-temp-file "egaf-market-notes-test-" t))
         (egaf-market-state-dir tmp-dir))
    (unwind-protect
        (save-window-excursion
          (let* ((buf (egaf-market))
                 (app (and buf (egaf-buffer-app buf)))
                 (sbuf nil))
            (unwind-protect
                (progn
                  (should (egaf-live-p app))
                  (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
                  (egaf-refresh app)

                  ;; 1. Custom Watchlist Groups filter
                  (egaf-app-click app 'mkt-wf-grp-core)
                  (should (equal (egaf-get app :watch-filter) "core"))
                  (egaf-app-click app 'mkt-wf-all)
                  (should (eq (egaf-get app :watch-filter) 'all))

                  ;; 2. Normalized `%` Relative Overlay (`+对比') & Lazy Infinite History Extension
                  (egaf-market-api-load-overlay app "sh000300")
                  (should (equal (egaf-get app :overlay-symbol) "sh000300"))
                  (should (consp (plist-get (egaf-get app :overlay-kline) :bars)))
                  (egaf-app-click app 'mkt-btn-overlay)
                  (should (null (egaf-get app :overlay-symbol)))
                  (let ((before-n (length (plist-get (egaf-get app :kline) :bars))))
                    (egaf-market-api-extend-kline-history app)
                    (should (> (length (plist-get (egaf-get app :kline) :bars)) before-n)))

                  ;; 3. Two-Bar K-Line Range Ruler (`区间测距尺') + ESC clear
                  (egaf-app-click app 'mkt-btn-ruler)
                  (should (egaf-get app :ruler-active))
                  (let* ((kr (egaf-layout-rect app 'mkt-kline-crosshair))
                         (cv (egaf-canvas-of app))
                         (y (+ (nth 1 kr) 90.0))
                         (x1 (+ (nth 0 kr) 120.0))
                         (x2 (+ (nth 0 kr) 340.0)))
                    (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x1 :y y))
                    (egfx--canvas-handle-event cv nil (list :type 'pointer-up   :button 'left :clicks 1 :x x1 :y y))
                    (should (integerp (egaf-get app :ruler-a)))
                    (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x2 :y y))
                    (egfx--canvas-handle-event cv nil (list :type 'pointer-up   :button 'left :clicks 1 :x x2 :y y))
                    (should (integerp (egaf-get app :ruler-b)))
                    (with-current-buffer buf
                      (egaf-dismiss-or-escape app))
                    (should (null (egaf-get app :ruler-active)))
                    (should (null (egaf-get app :ruler-a))))

                  ;; 3b. Two-Point K-Line Drawing Toolbox (`trend' ray + `fib' retracement + undo)
                  (egaf-set app :draw-tool 'trend)
                  (let* ((kr (egaf-layout-rect app 'mkt-kline-crosshair))
                         (cv (egaf-canvas-of app))
                         (x1 (+ (nth 0 kr) 110.0))
                         (y1 (+ (nth 1 kr) 160.0))
                         (x2 (+ (nth 0 kr) 320.0))
                         (y2 (+ (nth 1 kr) 80.0)))
                    (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x1 :y y1))
                    (egfx--canvas-handle-event cv nil (list :type 'pointer-up   :button 'left :clicks 1 :x x1 :y y1))
                    (should (egaf-get app :draw-anchor))
                    (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x2 :y y2))
                    (egfx--canvas-handle-event cv nil (list :type 'pointer-up   :button 'left :clicks 1 :x x2 :y y2))
                    (should (null (egaf-get app :draw-tool)))
                    (should (equal (plist-get (car (last (plist-get (egaf-get app :kline) :drawings))) :kind) "trend"))
                    (egaf-market-api-drawing-undo app "sh601899")
                    (should (null (plist-get (egaf-get app :kline) :drawings))))

                  ;; 4. Multi-Chart Grid (`1x2`, `2x2`, `mtf`) + cell focus, full flex height & maximize
                  (egaf-market-ui-set-chart-layout app '2x2)
                  (egaf-refresh app)
                  (should (egaf-layout-rect app 'mkt-multi-grid))
                  (should (egaf-layout-rect app 'mkt-grid-cell-1))
                  (should (> (nth 3 (egaf-layout-rect app 'mkt-grid-cell-1)) 180.0))
                  (egaf-app-click app 'mkt-grid-cell-1)
                  (should (= (egaf-get app :grid-focus) 1))
                  (egaf-market-ui-set-chart-layout app 'mtf)
                  (egaf-refresh app)
                  (should (egaf-layout-rect app 'mkt-multi-grid))
                  (egaf-app-click app 'mkt-grid-max-1)
                  (should (eq (egaf-get app :chart-layout) '1x1))

                  ;; 5. Centered GPU Real-Time Alert Manager Popup
                  (egaf-app-click app 'mkt-btn-alerts)
                  (let ((apop (egaf-popup-active)))
                    (should (egaf-popup-live-p apop))
                    (should (eq (egaf-popup-name apop) 'egaf-market-alerts))
                    (egaf-app-click (egaf-popup-app apop) 'mkt-al-up3)
                    (should (consp (egaf-get app :alerts)))
                    (egaf-popup-close apop))

                  ;; 6. Centered GPU Research Memo Modal (`盘面随手记', ZERO plain-text Org buffer split!)
                  ;; & Centered GPU Runtime Diagnostics Modal (`egaf-market-check-env')
                  (egaf-market-api-select-symbol app "sh601899")
                  (egaf-market-open-note "sh601899" "2026-12-20")
                  (let ((npop (egaf-popup-active)))
                    (should (egaf-popup-live-p npop))
                    (should (eq (egaf-popup-name npop) 'egaf-market-notes))
                    (egaf-editable-type (egaf-popup-app npop) 'mkt-note-input "回踩 20 日均线企稳")
                    (egaf-app-click (egaf-popup-app npop) 'mkt-note-save)
                    (should (member "2026-12-20" (plist-get (egaf-get app :kline) :note_dates)))
                    (egaf-popup-close npop))

                  (egaf-market-check-env)
                  (let ((epop (egaf-popup-active)))
                    (should (egaf-popup-live-p epop))
                    (should (eq (egaf-popup-name epop) 'egaf-market-env-check))
                    (egaf-popup-close epop))

                  ;; 7. Shared Client & Live Selection Sync with `egaf-market-sidebar'
                  (setq sbuf (egaf-market-sidebar))
                  (let ((sb (egaf-buffer-app sbuf)))
                    (should (egaf-live-p sb))
                    (should (null (egaf-get sb :owns-client)))
                    (should (eq (egaf-get sb :client) (egaf-get app :client)))
                    (egaf-market-api-select-symbol app "hk00700")
                    (should (equal (egaf-get sb :selected-symbol) "hk00700"))))
              (ignore-errors (egaf-popup-destroy 'egaf-market-alerts))
              (ignore-errors (egaf-popup-destroy 'egaf-market-notes))
              (ignore-errors (egaf-popup-destroy 'egaf-market-env-check))
              (when (buffer-live-p sbuf) (kill-buffer sbuf))
              (when (buffer-live-p buf) (kill-buffer buf)))))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-worker-script-immune-to-outer-load-file-name ()
  "Verify `egaf-market' resolves `scripts/market-worker.mjs' even when an outer `load' binds `load-file-name'."
  (let* ((load-file-name (expand-file-name "fake-init.el" temporary-file-directory))
         (script (egaf-market-api--worker-script)))
    (should (stringp script))
    (should (string-suffix-p "scripts/market-worker.mjs" script))
    (should (file-readable-p script))))

(ert-deftest egaf-market-test-nodejs-diagnostics-and-cache-invalidation ()
  "Verify `egaf-market' Node.js diagnostics handle bad paths, cache changes, and Windows UX."
  (let* ((tmp (make-temp-file "egaf-mkt-node-" t))
         (fake-node (expand-file-name "node" tmp)))
    (unwind-protect
        (progn
          (with-temp-file fake-node
            (insert "#!/bin/sh\necho v22.24.0\n"))
          (set-file-modes fake-node #o755)
          (egaf-nodejs-invalidate-cache)
          ;; 1. Setting `.mjs' path reports clear error, then updating to valid
          ;;    directory immediately succeeds without stale negative cache.
          (let ((egaf-market-node-program "/tmp/scripts/market-worker.mjs"))
            (let ((bad (egaf-market-api-node-info)))
              (should-not (plist-get bad :ok))
              (should (eq (plist-get bad :reason) 'script-path)))
            (setq egaf-market-node-program tmp)
            (let ((good (egaf-market-api-node-info)))
              (should (plist-get good :ok))
              (should (= (plist-get good :major) 22))))
          ;; 2. Windows install hint never tells Windows users to run `brew install node'.
          (let ((system-type 'windows-nt)
                (egaf-market-node-program "/tmp/scripts/market-worker.mjs"))
            (let ((win-hint (plist-get (egaf-market-api-node-info t) :install-hint)))
              (should (stringp win-hint))
              (should-not (string-match-p "brew install" win-hint))
              (should (string-match-p "winget" win-hint)))))
      (egaf-nodejs-invalidate-cache)
      (ignore-errors (delete-directory tmp t)))))

(provide 'egaf-market-tests)
;;; egaf-market-tests.el ends here
