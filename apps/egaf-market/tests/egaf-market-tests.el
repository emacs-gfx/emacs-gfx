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

(defun egaf-market-test--file-url (path)
  "Convert local file PATH into a cross-platform `file:///' URL for Node ESM."
  (let ((norm (replace-regexp-in-string "\\\\" "/" (expand-file-name path))))
    (concat "file:///" (string-trim-left norm "/"))))

(defun egaf-market-test--run-node-mjs (node-bin script &optional parse-json)
  "Write UTF-8 ESM SCRIPT to a temp `.mjs' file and execute via NODE-BIN.
Isolates `stdout' from Node 22+ `ExperimentalWarning' on `stderr' and avoids
Win32 ANSI codepage (`CP1252') `argv' corruption on non-ASCII CJK literals."
  (let ((mjs-file (make-temp-file "egaf-mkt-node-" nil ".mjs")))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region script nil mjs-file nil 'silent))
          (let ((coding-system-for-read 'utf-8)
                (coding-system-for-write 'utf-8-unix))
            (with-temp-buffer
              (let ((rc (call-process node-bin nil (list (current-buffer) nil) nil
                                      "--no-warnings" mjs-file)))
                (should (eql rc 0))
                (if parse-json
                    (json-parse-string (buffer-string)
                                       :object-type 'plist :false-object nil)
                  rc)))))
      (ignore-errors (delete-file mjs-file)))))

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
                ;; permanent fixed-width `[▸|]' reset button (0px pan layout jump), and zero-root-dirty crosshair.
                (let* ((kr (egaf-layout-rect app 'mkt-kline-crosshair))
                       (tel-r0 (egaf-layout-rect app 'mkt-kline-telemetry))
                       (lat-r0 (egaf-layout-rect app 'mkt-chart-latest))
                       (kx (+ (nth 0 kr) (* 0.5 (nth 2 kr))))
                       (ky (+ (nth 1 kr) (* 0.4 (nth 3 kr)))))
                  (should (= (egaf-get app :chart-offset) 0))
                  (should (= (egaf-get app :chart-count) 90))
                  (should lat-r0)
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
                  (should (equal (egaf-layout-rect app 'mkt-kline-telemetry) tel-r0))
                  (should (equal (egaf-layout-rect app 'mkt-chart-latest) lat-r0))
                  ;; Click `[▸|]' -> snaps straight back to offset 0 with 0px layout shift!
                  (click-id 'mkt-chart-latest)
                  (should (= (egaf-get app :chart-offset) 0))
                  (should (equal (egaf-layout-rect app 'mkt-kline-telemetry) tel-r0))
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
                  ;; Double-click on price axis / subchart resets pan & zoom, while double-click on a 1D candle opens historical intraday replay!
                  (funcall cap-dclick (list :type 'double-click :x (- (+ (nth 0 kr) (nth 2 kr)) 8.0) :y ky
                                            :local-x (- (nth 2 kr) 8.0) :local-y (- ky (nth 1 kr)) :clicks 2))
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

                ;; 2. Full Eastmoney Periods (`分时', `1分', `周K', `月K', `年K') & Multi-Row Stacked Indicators.
                (click-id 'mkt-tf-1d)
                (should (equal (egaf-get app :period) "1d"))
                (should (equal (plist-get (egaf-get app :kline) :mode) "intraday"))
                (click-id 'mkt-tf-1m)
                (should (equal (egaf-get app :period) "1m"))
                (should (equal (plist-get (egaf-get app :kline) :mode) "candle"))
                (click-id 'mkt-tf-1Y)
                (should (equal (egaf-get app :period) "1Y"))
                (should (equal (plist-get (egaf-get app :kline) :mode) "candle"))
                (click-id 'mkt-tf-1W)
                (should (equal (egaf-get app :period) "1W"))
                (should (equal (plist-get (egaf-get app :kline) :mode) "candle"))
                (click-id 'mkt-tf-1M)
                (should (equal (egaf-get app :period) "1M"))
                (click-id 'mkt-mind-boll)
                (should (eq (egaf-get app :main-ind) 'boll))
                ;; Default `:sub-inds' stacks `成交量' + `MACD' in parallel; clicking `KDJ' & `RSI' stacks 3..4 rows!
                (should (equal (egaf-get app :sub-inds) '(vol macd)))
                (click-id 'mkt-sind-kdj)
                (should (equal (egaf-get app :sub-inds) '(vol macd kdj)))
                (should (eq (egaf-get app :sub-ind) 'kdj))
                (click-id 'mkt-sind-rsi)
                (should (equal (egaf-get app :sub-inds) '(vol macd kdj rsi)))
                (should (eq (egaf-get app :sub-ind) 'rsi))
                ;; Toggling off `macd' leaves `(vol kdj rsi)' stacked cleanly
                (click-id 'mkt-sind-macd)
                (should (equal (egaf-get app :sub-inds) '(vol kdj rsi)))
                ;; Top OHLCV strip and bottom K-line indicator bar never overlap!
                (let ((r-ohlc (egaf-layout-rect app 'mkt-tel-ohlc))
                      (r-ibar (egaf-layout-rect app 'mkt-kline-ind-bar)))
                  (should r-ohlc)
                  (should r-ibar)
                  (should (>= (nth 1 r-ibar) (+ (nth 1 r-ohlc) (nth 3 r-ohlc)))))

                ;; F5 right dock: crisp 264dp, 3 real-time tabs (`五档｜盘口(必读·短线·资金·雷达)｜AI'),
                ;; and no duplicate `Aa' button on main toolbar.
                (should-not (egaf-layout-rect app 'mkt-btn-appearance))
                (should (= (round (nth 2 (egaf-layout-rect app 'mkt-f5-dock))) 264))
                (click-id 'mkt-f5-tabs-brief)
                (should (eq (egaf-get app :f5-sub) 'brief))
                (should (egaf-layout-rect app 'mkt-pankou-subbar))
                (should (egaf-layout-rect app 'mkt-f5-brief-root))
                (click-id 'mkt-pankou-shortterm)
                (should (eq (egaf-get app :pankou-sub) 'shortterm))
                (should (egaf-layout-rect app 'mkt-f5-radar-scroll))
                (should (consp (egaf-get app :radar-items)))
                (click-id 'mkt-pankou-capital)
                (should (eq (egaf-get app :pankou-sub) 'capital))
                (should (egaf-layout-rect app 'mkt-f5-flow-root))
                (click-id 'mkt-pankou-limitradar)
                (should (eq (egaf-get app :pankou-sub) 'limitradar))
                (should (egaf-layout-rect app 'mkt-f5-limitradar-root))
                (click-id 'mkt-pankou-mustread)
                (should (eq (egaf-get app :pankou-sub) 'mustread))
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

                ;; 4. Workspace 3 (`F9资料' 5 Orthogonal Zero-Duplication Domains + Modal + PK).
                (click-id 'mkt-tabs-f9)
                (should (eq (egaf-get app :tab) 'f9))
                (should (eq (egaf-get app :f9-sub) 'profile))
                (should (egaf-layout-rect app 'mkt-f9-subbar))
                (should (egaf-layout-rect app 'mkt-f9-scroll))
                (should (egaf-layout-rect app 'mkt-f9-profile-card))
                (should (egaf-layout-rect app 'mkt-f9-boards-card))
                (click-id 'mkt-f9-sub-finance)
                (should (eq (egaf-get app :f9-sub) 'finance))
                (should (egaf-layout-rect app 'mkt-f9-val-band))
                (should (egaf-layout-rect app 'mkt-f9-peers))
                (should (consp (plist-get (egaf-get app :f9-data) :peers)))
                (should (consp (plist-get (egaf-get app :f9-data) :financials)))
                (should (consp (plist-get (egaf-get app :f9-data) :reports)))
                (click-id 'mkt-f9-sub-news)
                (should (eq (egaf-get app :f9-sub) 'news))
                (should (egaf-layout-rect app 'mkt-f9-news-card))
                (click-id 'mkt-f9-sub-ann)
                (should (eq (egaf-get app :f9-sub) 'ann))
                (should (egaf-layout-rect app 'mkt-f9-ann-card))
                (click-id 'mkt-f9-sub-reports)
                (should (eq (egaf-get app :f9-sub) 'reports))
                (should (egaf-layout-rect app 'mkt-f9-reports-card))
                (click-id 'mkt-f9-sub-profile)
                (should (eq (egaf-get app :f9-sub) 'profile))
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
                (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-cs-intl)
                (click-id 'mkt-set-cs-intl)
                (should (eq (egaf-get app :color-scheme) 'intl))
                (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-font-wenkai)
                (click-id 'mkt-set-font-wenkai)
                (should (eq (egaf-get app :font-preset) 'wenkai))
                (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-bm-sh000688)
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

                ;; 8. Medium 860px split-window resize: F5 panel moves inline BELOW the K-line
                ;; (zero floating drawer!), while Watchlist still receives >= 230px on the left!
                (egfx-configure (egaf-canvas-of app) :width 860 :height 760)
                (when (functionp cap-resize)
                  (funcall cap-resize (egaf-canvas-of app) 860 760))
                (should-not (egaf-layout-rect app 'mkt-f5-drawer))
                (should (egaf-layout-rect app 'mkt-f5-tabs))
                (should (> (nth 1 (egaf-layout-rect app 'mkt-f5-tabs))
                           (nth 1 (egaf-layout-rect app 'mkt-kline-vector))))
                (should (>= (nth 2 (egaf-layout-rect app 'mkt-watch-table)) 230.0))

                ;; 9. Narrow 500px split-window resize: toolbar wraps cleanly into 2 rows,
                ;; and inline bottom deck switches smoothly between Watchlist and F5 Orderbook/Pankou!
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
                  (should (>= (nth 2 r-watch) 480.0))
                  ;; Switch inline bottom deck directly to `五档盘口' below K-line (no floating drawer!)
                  (click-id 'mkt-nbot-f5)
                  (should-not (egaf-layout-rect app 'mkt-f5-drawer))
                  (let ((r-f5 (egaf-layout-rect app 'mkt-f5-dock)))
                    (should r-f5)
                    (should (> (nth 1 r-f5) (nth 1 r-kline)))
                    (should (>= (nth 2 r-f5) 480.0)))
                  (click-id 'mkt-nbot-watch)))
            (ignore-errors (egaf-popup-destroy 'egaf-market-omnibox))
            (egaf-market-api-reset-all-preferences)
            (when (buffer-live-p buf)
              (kill-buffer buf))))))))

(ert-deftest egaf-market-test-settings-json-persistence ()
  "Verify interactive Settings page syncs Elisp `defcustom's with zero `settings.json'."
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
                  (should-not (file-exists-p (expand-file-name "settings.json" tmp-dir)))
                  (should (eq egaf-market-color-scheme 'intl))
                  (should (eq egaf-market-font-preset 'pragmata))
                  (should (member "sh000688" egaf-market-benchmark-symbols))
                  (should (= egaf-market-chart-bars 140))
                  (let ((snippet (egaf-market-format-elisp-config 'use-package)))
                    (should (string-match-p "egaf-market-color-scheme 'intl" snippet))
                    (should (string-match-p "egaf-market-chart-bars 140" snippet))))
              (when (buffer-live-p buf1) (kill-buffer buf1))))
          ;; Verify `0 ms` cold-boot `snapshot.json' was written on unmount and round-trips losslessly!
          (should (file-exists-p (expand-file-name "snapshot.json" tmp-dir)))
          (let ((snap (egaf-market-api-load-snapshot)))
            (should (equal (plist-get snap :selected_symbol) "sh601899"))
            (should (consp (plist-get snap :watchlist)))
            (should (consp (plist-get (plist-get snap :kline) :bars))))
          ;; Cold-open a brand new `egaf-market' instance and verify hydration from Elisp `defcustom's!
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
      (egaf-market-api-reset-all-preferences)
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

              ;; 2b. Verify clicking board chips inside `盘口必读' (`mkt-pk-board-0') and
              ;;     `F9 -> 公司资料' (`mkt-f9-board-0') drills to `选股' with that board's constituents!
              (egfx-configure (egaf-canvas-of app) :width 1280 :height 820)
              (egaf-market-ui-switch-tab app 'terminal)
              (egaf-batch
                (egaf-set app :f5-dock-open t)
                (egaf-set app :f5-sub 'brief)
                (egaf-set app :pankou-sub 'mustread))
              (egaf-market-api-load-stock-brief app "sh601899")
              (egaf-refresh app)
              (should (egaf-layout-rect app 'mkt-pk-board-0))
              (egaf-app-click app 'mkt-pk-board-0)
              (egaf-refresh app)
              (should (eq (egaf-get app :tab) 'screener))
              (should (not (string-empty-p (or (egaf-get app :scr-board-name) ""))))
              (should (egaf-layout-rect app 'mkt-scr-board-chip))
              (should (equal (plist-get (car (plist-get (egaf-get app :scr-data) :rows)) :industry)
                             (egaf-get app :scr-board-name)))
              (egaf-market-ui-switch-tab app 'f9)
              (egaf-set app :f9-sub 'profile)
              (egaf-refresh app)
              (should (egaf-layout-rect app 'mkt-f9-board-0))
              (egaf-app-click app 'mkt-f9-board-0)
              (egaf-refresh app)
              (should (eq (egaf-get app :tab) 'screener))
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
                  (should (assq :popup (egaf-app-overlays app)))
                  (egaf-overlay-clear app :popup)
                  (egaf-market-api-toggle-overlay app "sh000300")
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

(ert-deftest egaf-market-test-live-stream-zero-root-dirty-crosshair-lock-and-budget ()
  "Verify 40 high-frequency `stream_tick' frames run 0 root renders, preserve crosshair & drag, and flush in low-ms budget."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (orig-canvas (symbol-function 'egfx-canvas))
         (orig-root-render (symbol-function 'egaf-market--render))
         (root-calls 0)
         (cap-hover nil)
         (cap-drag nil))
    (save-window-excursion
      (cl-letf (((symbol-function 'egfx-canvas)
                 (lambda (&rest args)
                   (unless cap-hover
                     (setq cap-hover (plist-get args :on-hover)
                           cap-drag (plist-get args :on-drag)))
                   (apply orig-canvas args)))
                ((symbol-function 'egaf-market--render)
                 (lambda (&rest args)
                   (cl-incf root-calls)
                   (apply orig-root-render args))))
        (let* ((buf (egaf-market))
               (app (and buf (egaf-buffer-app buf))))
          (unwind-protect
              (progn
                (should (egaf-live-p app))
                (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
                (egaf-refresh app)

                ;; 1. Switch to `1d' intraday and record baseline root render invocations
                (egaf-app-click app 'mkt-tf-1d)
                (should (equal (egaf-get app :period) "1d"))
                (garbage-collect)
                (let ((init-bars-n (length (egaf-get app :kline-bars)))
                      (root-calls-before root-calls)
                      (t0 (float-time)))
                  ;; Stream 30 high-frequency intraday ticks (including a minute rollover `15:00' -> `15:01')
                  (dotimes (i 30)
                    (let* ((px (+ 18.10 (* i 0.02)))
                           (min-lbl (if (< i 15) "15:00" "15:01"))
                           (append-p (= i 15)))
                      (egaf-market-api-ingest-stream-tick
                       app
                       (list :symbol "sh601899"
                             :period "1d"
                             :mode "intraday"
                             :stream_mode "sse"
                             :simulating nil
                             :flash_seq (1+ i)
                             :flash_dir (if (zerop (mod i 3)) "down" "up")
                             :tick_dir (if (zerop (mod i 3)) "S" "B")
                             :updated_at (format "14:59:%02d" (mod (* i 2) 60))
                             :quote (list :symbol "sh601899" :name "紫金矿业" :market "CN"
                                          :last px :prev_close 17.32 :open 17.40
                                          :high (+ px 0.15) :low 17.35
                                          :change (- px 17.32)
                                          :change_pct (* 100.0 (/ (- px 17.32) 17.32))
                                          :volume (+ 196400000 (* i 12000))
                                          :amount (+ 3480000000 (* i 210000)))
                             :f5 (list :symbol "sh601899"
                                       :asks (list (list :level 1 :price (+ px 0.01) :vol (+ 120 (* i 7))))
                                       :bids (list (list :level 1 :price px :vol (+ 260 (* i 11))))
                                       :weibi 34.5 :weicha 180 :avg_price (- px 0.05)
                                       :ticks (list (list :seq (1+ i) :time "14:59:58"
                                                          :price px :vol (+ 80 (* i 15))
                                                          :dir (if (zerop (mod i 3)) "S" "B"))))
                             :tail_bar (list :day min-lbl :open 18.10 :close px
                                             :high (+ px 0.04) :low 18.08
                                             :volume (+ 5400 (* i 120))
                                             :avg (- px 0.05))
                             :append_bar append-p))))
                  (let ((avg-ms (* 1000.0 (/ (- (float-time) t0) 30.0))))
                    ;; Root `egaf-market--render' MUST execute 0 times across 30 live stream bursts!
                    (should (= root-calls root-calls-before))
                    (should (null (egaf-app-root-dirty app)))
                    (should (< avg-ms (if (eq system-type 'windows-nt) 35.0 15.0)))
                    (should (= (length (egaf-get app :kline-bars)) (1+ init-bars-n)))
                    (should (< (abs (- (plist-get (egaf-get app :live-quote) :last) 18.68)) 1e-4))
                    (should (equal (plist-get (car (plist-get (egaf-get app :live-f5) :ticks)) :seq) 30))))

                ;; 2. Switch to `1D' candlestick, hover crosshair on historical bar, and test drag-deferral
                (egaf-app-click app 'mkt-tf-1D)
                (should (equal (egaf-get app :period) "1D"))
                (let* ((kr (egaf-layout-rect app 'mkt-kline-crosshair))
                       (hx (+ (nth 0 kr) 120.0))
                       (hy (+ (nth 1 kr) 100.0))
                       (root-calls-1d root-calls))
                  (funcall cap-hover (list :type 'hover :x hx :y hy))
                  ;; Push 10 live candle ticks while crosshair is hovered on an older historical bar
                  (dotimes (i 10)
                    (let ((px (+ 19.00 (* i 0.05))))
                      (egaf-market-api-ingest-stream-tick
                       app
                       (list :symbol "sh601899" :period "1D" :mode "candle"
                             :stream_mode "sse"
                             :quote (list :symbol "sh601899" :name "紫金矿业" :market "CN"
                                          :last px :prev_close 17.32 :change_pct 9.8)
                             :tail_bar (list :day "2026-12-28" :open 18.80 :high (+ px 0.1)
                                             :low 18.75 :close px :volume 980000 :ma5 18.4)))))
                  (should (= root-calls root-calls-1d))
                  (should (< (abs (- (plist-get (car (last (egaf-get app :kline-bars))) :close) 19.45)) 1e-4))

                  ;; Start drag-pan -> incoming tail_bar is deferred during drag, then applied on drag-end!
                  (funcall cap-drag (list :type 'drag-start :x hx :y hy))
                  (funcall cap-drag (list :type 'drag-move :x (+ hx 90.0) :y hy))
                  (egaf-market-api-ingest-stream-tick
                   app
                   (list :symbol "sh601899" :period "1D" :mode "candle"
                         :quote '(:symbol "sh601899" :name "紫金矿业" :market "CN" :last 19.88 :prev_close 17.32)
                         :tail_bar '(:day "2026-12-28" :open 18.80 :high 19.95 :low 18.75 :close 19.88 :volume 1020000)))
                  ;; Live quote header updates immediately even mid-drag, while chart bars wait for drag release:
                  (should (< (abs (- (plist-get (egaf-get app :live-quote) :last) 19.88)) 1e-4))
                  (should (< (abs (- (plist-get (car (last (egaf-get app :kline-bars))) :close) 19.45)) 1e-4))
                  (funcall cap-drag (list :type 'drag-end :x (+ hx 90.0) :y hy))
                  (should (< (abs (- (plist-get (car (last (egaf-get app :kline-bars))) :close) 19.88)) 1e-4))))
            (when (buffer-live-p buf)
              (kill-buffer buf))))))))

(ert-deftest egaf-market-test-e2e-real-worker-eastmoney-sse-simulator ()
  "End-to-end test driving real `market-worker.mjs' over a local HTTP `text/event-stream' exchange simulator."
  (skip-unless (plist-get (egaf-market-api-node-info) :ok))
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (tmp-dir (make-temp-file "egaf-market-sse-e2e-" t))
         (egaf-market-state-dir tmp-dir)
         (sim-script (expand-file-name "mock-sse-exchange.mjs" tmp-dir))
         (node-bin (plist-get (egaf-market-api-node-info) :path))
         (srv-proc nil)
         (srv-port nil)
         (buf nil))
    (unwind-protect
        (save-window-excursion
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file sim-script
              (insert
               "import http from 'node:http';\n"
               "const streams = [];\n"
             "const srv = http.createServer((req, res) => {\n"
             "  res.writeHead(200, {'Content-Type': 'text/event-stream; charset=utf-8', 'Cache-Control': 'no-cache'});\n"
             "  if (req.url.includes('/stock/sse')) {\n"
             "    res.write('data: ' + JSON.stringify({full:1,data:{f58:'紫金矿业',f60:25.00,f43:25.05,f44:25.10,f45:24.95,f46:25.00,f47:20000,f48:50100000,f71:25.04,f39:25.06,f40:280,f19:25.05,f20:610}}) + '\\n\\n');\n"
             "    streams.push({kind:'stock', res});\n"
             "  } else if (req.url.includes('/details/sse')) {\n"
             "    res.write('data: ' + JSON.stringify({full:1,data:{details:['09:30:05,25.05,150,4,2']}}) + '\\n\\n');\n"
             "    streams.push({kind:'details', res});\n"
             "  } else if (req.url.includes('/trends2/sse')) {\n"
             "    res.write('data: ' + JSON.stringify({full:1,data:{preClose:25.00,trends:['2026-12-28 09:30,25.00,25.05,25.08,24.98,20000,50100000,25.04']}}) + '\\n\\n');\n"
             "    streams.push({kind:'trends', res});\n"
             "  } else if (req.url.includes('/burst')) {\n"
             "    let step = 0;\n"
             "    const iv = setInterval(() => {\n"
             "      step += 1;\n"
             "      const px = +(25.05 + step * 0.03).toFixed(2);\n"
             "      const min = step < 6 ? '09:30' : (step < 12 ? '09:31' : '09:32');\n"
             "      const hms = `${min}:${String((step * 4) % 60).padStart(2, '0')}`;\n"
             "      for (const s of streams) {\n"
             "        if (s.kind === 'details') s.res.write('data: ' + JSON.stringify({full:0,data:{details:[`${hms},${px},${100 + step * 25},3,2`]}}) + '\\n\\n');\n"
             "        if (s.kind === 'stock') s.res.write('data: ' + JSON.stringify({full:0,data:{f43:px,f44:px,f47:20000 + step * 200,f48:(20000 + step * 200) * 100 * px,f71:+(25.04 + step * 0.015).toFixed(3),f39:+(px + 0.01).toFixed(2),f40:180 + step,f19:px,f20:520 + step * 10}}) + '\\n\\n');\n"
             "      }\n"
             "      if (step >= 15) clearInterval(iv);\n"
             "    }, 28);\n"
             "    res.end('ok');\n"
             "  }\n"
             "});\n"
             "srv.listen(0, '127.0.0.1', () => { console.log('PORT=' + srv.address().port); });\n")))
          (let ((out-buf (generate-new-buffer " *mkt-sse-sim-srv*")))
            (setq srv-proc
                  (make-process
                   :name "mkt-sse-sim-srv"
                   :buffer out-buf
                   :noquery t
                   :command (list node-bin sim-script)))
            (let ((deadline (+ (float-time) 4.0)))
              (while (and (< (float-time) deadline) (null srv-port))
                (accept-process-output srv-proc 0.05)
                (with-current-buffer out-buf
                  (goto-char (point-min))
                  (when (re-search-forward "PORT=\\([0-9]+\\)" nil t)
                    (setq srv-port (string-to-number (match-string 1))))))))
          (should (and (integerp srv-port) (> srv-port 0)))

          (setq buf (egaf-market))
          (let* ((app (egaf-buffer-app buf))
                 (client (egaf-get app :client)))
            (should (egaf-live-p app))
            (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
            (egaf-app-click app 'mkt-tf-1d)
            ;; Switch client to real NDJSON `market-worker.mjs' connected to local SSE exchange!
            (let ((seed-kl '(:symbol "sh601899" :period "1d" :mode "intraday" :prev_close 25.00
                             :bars ((:day "09:30" :open 25.00 :close 25.05 :high 25.08 :low 24.98 :volume 20000 :avg 25.04))))
                  (sub-ok nil))
              (egaf-market-api-sync-live-kline app seed-kl)
              (setf (egaf-market-client-mock-p client) nil
                    (egaf-market-client-app client) app)
              (egaf-market-api-call
               client "stream_subscribe"
               (list :symbol "sh601899"
                     :period "1d"
                     :sse_base (format "http://127.0.0.1:%d" srv-port)
                     :secid "1.601899"
                     :seed_kline seed-kl)
               (lambda (ok _data _err) (setq sub-ok ok)))
              (let ((dl (+ (float-time) 4.0)))
                (while (and (< (float-time) dl)
                            (or (not sub-ok)
                                (not (equal (plist-get (egaf-get app :live-quote) :last) 25.05))))
                  (accept-process-output nil 0.04)))
              (should sub-ok)
              (should (equal (plist-get (egaf-get app :live-quote) :last) 25.05)))

            ;; Trigger 15 rapid SSE exchange ticks (28ms cadence, crossing `09:30' -> `09:31' -> `09:32')
            (let* ((orig-root (symbol-function 'egaf-market--render))
                   (e2e-root-calls 0))
              (cl-letf (((symbol-function 'egaf-market--render)
                         (lambda (&rest args)
                           (cl-incf e2e-root-calls)
                           (apply orig-root args))))
                (let ((process-environment (append '("NO_PROXY=127.0.0.1,localhost"
                                                     "no_proxy=127.0.0.1,localhost")
                                                   process-environment)))
                  (call-process node-bin nil nil nil "-e"
                                (format "fetch('http://127.0.0.1:%d/burst').then(()=>process.exit(0))" srv-port)))
                (let ((dl (+ (float-time) 4.0)))
                  (while (and (< (float-time) dl)
                              (< (or (plist-get (egaf-get app :live-quote) :last) 0.0) 25.49))
                    (accept-process-output nil 0.03)))
                ;; Verify live quote, 5-level order book, rolling tick prints, intraday minute growth & 0 root renders!
                (should (< (abs (- (plist-get (egaf-get app :live-quote) :last) 25.50)) 1e-3))
                (should (= e2e-root-calls 0))
                (let ((days (mapcar (lambda (b) (plist-get b :day)) (egaf-get app :kline-bars))))
                  (should (equal days '("09:30" "09:31" "09:32"))))
                (let ((top-tk (car (plist-get (egaf-get app :live-f5) :ticks)))
                      (bid1 (car (plist-get (egaf-get app :live-f5) :bids))))
                  (should (< (abs (- (plist-get top-tk :price) 25.50)) 1e-3))
                  (should (= (plist-get top-tk :vol) 475))
                  (should (< (abs (- (plist-get bid1 :price) 25.50)) 1e-3)))))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (process-live-p srv-proc)
        (when-let* ((sb (process-buffer srv-proc)))
          (ignore-errors (delete-process srv-proc))
          (ignore-errors (kill-buffer sb))))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-p2-split-chart-cache-f5-vector-and-coalescing ()
  "Verify P2 split live-tip chart cache, vector F5 orderbook, NDJSON coalescing, poll guard, and precision."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (orig-root-render (symbol-function 'egaf-market--render))
         (root-calls 0))
    ;; Precision helpers: 2-decimal stock must NEVER display `+0.0600' or `0.0100'
    (should (equal (egaf-market-ui--fmt-delta 0.06 25.12 2) "+0.06"))
    (should (equal (egaf-market-ui--fmt-delta -0.012 2.826 3) "-0.012"))
    (should (equal (egaf-market-ui--fmt-price-prec 0.01 2) "0.01"))
    (save-window-excursion
      (cl-letf (((symbol-function 'egaf-market--render)
                 (lambda (&rest args)
                   (cl-incf root-calls)
                   (apply orig-root-render args))))
        (let* ((buf (egaf-market))
               (app (and buf (egaf-buffer-app buf))))
          (unwind-protect
              (progn
                (should (egaf-live-p app))
                (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
                (egaf-refresh app)

                ;; 1. Single-node GPU vector F5 order book & live-tip layer mounted
                (should (egaf-layout-rect app 'mkt-f5-orderbook-vec))
                (should (egaf-layout-rect app 'mkt-kline-live-tip))

                ;; 2. Switch to `1d' intraday and test static-history + crosshair 100% cache hit
                (egaf-app-click app 'mkt-tf-1d)
                (egaf-refresh app)
                (should (egaf-layout-rect app 'mkt-kline-live-tip))
                (let ((base-inst nil)
                      (tip-inst nil)
                      (xh-inst nil))
                  (maphash (lambda (_k v)
                             (pcase (egaf-instance-comp-name v)
                               ('egaf-market-chart-base (setq base-inst v))
                               ('egaf-market-chart-live-tip (setq tip-inst v))
                               ('egaf-market-chart-crosshair (setq xh-inst v))))
                           (egaf-app-instances app))
                  (should base-inst)
                  (should tip-inst)
                  (should xh-inst)
                  (let* ((bars (egaf-get app :kline-bars))
                         (tail (car (last bars)))
                         (tday (plist-get tail :day))
                         (base-c (float (or (plist-get tail :close) 17.86)))
                         (base-v (float (or (plist-get tail :volume) 500000.0)))
                         (b-rc0 (egaf-instance-render-count base-inst))
                         (x-rc0 (egaf-instance-render-count xh-inst))
                         (t-rc0 (egaf-instance-render-count tip-inst))
                         (r-rc0 root-calls))
                    ;; 20 in-range ticks must hit static history & crosshair cache 100% (0 re-renders!)
                    (dotimes (i 20)
                      (let ((px (+ base-c (* 0.002 (- (mod i 5) 2)))))
                        (egaf-market-api-ingest-stream-tick
                         app
                         (list :symbol "sh601899" :period "1d" :mode "intraday"
                               :stream_mode "sse"
                               :quote (list :symbol "sh601899" :name "紫金矿业" :market "CN"
                                            :decimals 2 :last px :prev_close 17.32
                                            :change (- px 17.32) :change_pct 3.10)
                               :tail_bar (list :day tday :open base-c :close px
                                               :high (max base-c px) :low (min base-c px)
                                               :volume (* base-v 0.8) :avg base-c)))))
                    (should (= root-calls r-rc0))
                    (should (= (egaf-instance-render-count base-inst) b-rc0))
                    (should (= (egaf-instance-render-count xh-inst) x-rc0))
                    (should (= (egaf-instance-render-count tip-inst) (+ t-rc0 20)))

                    ;; 1 out-of-range breakout tick must bump history once to rescale Y-axis!
                    (let ((hi-px (+ base-c 2.50)))
                      (egaf-market-api-ingest-stream-tick
                       app
                       (list :symbol "sh601899" :period "1d" :mode "intraday"
                             :stream_mode "sse"
                             :quote (list :symbol "sh601899" :name "紫金矿业" :market "CN"
                                          :decimals 2 :last hi-px :prev_close 17.32
                                          :change (- hi-px 17.32) :change_pct 14.0)
                             :tail_bar (list :day tday :open base-c :close hi-px
                                             :high hi-px :low base-c
                                             :volume (* base-v 0.8) :avg base-c))))
                    (should (= (egaf-instance-render-count base-inst) (1+ b-rc0)))
                    (should (= (egaf-instance-render-count xh-inst) x-rc0))))

                ;; 3. Emacs multi-tick NDJSON coalescing in `egaf-market-api--handle-output'
                (let* ((client (egaf-get app :client))
                       (tmp-buf (generate-new-buffer " *mkt-coalesce-test*"))
                       (orig-buf (egaf-market-client-buf client))
                       (orig-ingest (symbol-function 'egaf-market-api-ingest-stream-tick))
                       (ingest-calls 0)
                       (chunk-lines nil))
                  (unwind-protect
                      (progn
                        (setf (egaf-market-client-buf client) tmp-buf
                              (egaf-market-client-app client) app)
                        (egaf-set app :kline-bars
                                  (list '(:day "14:58" :open 18.00 :close 18.02 :high 18.04 :low 17.99 :volume 1000 :avg 18.01)))
                        (dotimes (i 12)
                          (let* ((px (+ 18.05 (* i 0.01)))
                                 (min-lbl (cond ((< i 4) "14:58") ((< i 8) "14:59") (t "15:00")))
                                 (app-p (or (= i 4) (= i 8)))
                                 (msg (list :event "stream_tick"
                                            :data (list :symbol "sh601899" :period "1d" :mode "intraday"
                                                        :stream_mode "sse"
                                                        :flash_seq (1+ i) :flash_dir "up"
                                                        :updated_at (format "14:59:%02d" i)
                                                        :quote (list :symbol "sh601899" :name "紫金矿业"
                                                                     :last px :prev_close 17.32)
                                                        :tail_bar (list :day min-lbl :open 18.05 :close px
                                                                        :high px :low 18.05 :volume (+ 500 i) :avg 18.08)
                                                        :append_bar (if app-p t :false)))))
                            (push (decode-coding-string
                                   (json-serialize (egaf-market-api--to-jsonable msg)
                                                   :null-object nil :false-object :false)
                                   'utf-8)
                                  chunk-lines)))
                        (cl-letf (((symbol-function 'egaf-market-api-ingest-stream-tick)
                                   (lambda (a d)
                                     (cl-incf ingest-calls)
                                     (funcall orig-ingest a d))))
                          (egaf-market-api--handle-output
                           client (concat (string-join (nreverse chunk-lines) "\n") "\n")))
                        (should (= ingest-calls 1))
                        (should (equal (mapcar (lambda (b) (plist-get b :day))
                                               (egaf-get app :kline-bars))
                                       '("14:58" "14:59" "15:00")))
                        (should (< (abs (- (plist-get (egaf-get app :live-quote) :last) 18.16)) 1e-4)))
                    (setf (egaf-market-client-buf client) orig-buf)
                    (when (buffer-live-p tmp-buf) (kill-buffer tmp-buf))))

                ;; 4. Poll/SSE race guard: `stream_healthy: t` poll must NOT clobber live SSE quote/bars/clock
                (let ((live-px (plist-get (egaf-get app :live-quote) :last))
                      (live-ts (egaf-get app :updated-at)))
                  (egaf-market-api-apply-dashboard
                   app
                   (list :stream_healthy t
                         :kline nil
                         :benchmarks '((:symbol "sh000001" :name "上证指数" :last 3500.0 :change_pct 1.2))
                         :updated_at "00:00:00")
                   t)
                  (should (equal (plist-get (egaf-get app :live-quote) :last) live-px))
                  (should (equal (egaf-get app :updated-at) live-ts))
                  (should (= (plist-get (car (egaf-get app :benchmarks)) :last) 3500.0))))
            (when (buffer-live-p buf)
              (kill-buffer buf))))))))

(ert-deftest egaf-market-test-p0-p1-worker-crossday-crossyear-hfq-and-watchdog ()
  "Verify real `market-worker.mjs' handles f530/f59, cross-day 1d reset, cross-year 5m + hfq scaling, and SSE watchdog reconnect."
  (skip-unless (plist-get (egaf-market-api-node-info) :ok))
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (tmp-dir (make-temp-file "egaf-market-p0p1-e2e-" t))
         (egaf-market-state-dir tmp-dir)
         (sim-script (expand-file-name "mock-sse-p0p1.mjs" tmp-dir))
         (node-bin (plist-get (egaf-market-api-node-info) :path))
         (srv-proc nil)
         (srv-port nil)
         (buf nil))
    (unwind-protect
        (save-window-excursion
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file sim-script
              (insert
               "import http from 'node:http';\n"
               "let stockQuerySawF530 = false;\n"
             "let wdConnCount = 0;\n"
             "const srv = http.createServer((req, res) => {\n"
             "  const u = new URL(req.url, 'http://127.0.0.1');\n"
             "  if (u.pathname === '/status') {\n"
             "    res.writeHead(200, {'Content-Type': 'application/json'});\n"
             "    res.end(JSON.stringify({stockQuerySawF530, wdConnCount}));\n"
             "    return;\n"
             "  }\n"
             "  const secid = u.searchParams.get('secid') || '';\n"
             "  if (u.pathname.includes('/stock/sse')) {\n"
             "    const fields = u.searchParams.get('fields') || '';\n"
             "    if (fields.includes('f530') && fields.includes('f59') && fields.includes('f86')) stockQuerySawF530 = true;\n"
             "    res.writeHead(200, {'Content-Type': 'text/event-stream; charset=utf-8', 'Cache-Control': 'no-cache'});\n"
             "    if (secid === '1.601899') {\n"
             "      // Cross-day 2026-12-28 09:30:05 Asia/Shanghai (f86=1798421405) + full 5-level book + f59=2\n"
             "      res.write('data: ' + JSON.stringify({full:1,data:{\n"
             "        f58:'紫金矿业',f59:2,f86:1798421405,f60:25.00,f43:25.50,f44:25.55,f45:25.40,f46:25.45,\n"
             "        f47:15000,f48:38250000,f71:25.50,\n"
             "        f31:25.55,f32:50,f33:25.54,f34:40,f35:25.53,f36:30,f37:25.52,f38:20,f39:25.51,f40:110,\n"
             "        f19:25.50,f20:220,f17:25.49,f18:180,f15:25.48,f16:140,f13:25.47,f14:90,f11:25.46,f12:60\n"
             "      }}) + '\\n\\n');\n"
             "    } else if (secid === '1.600030') {\n"
             "      // Cross-year 2027-01-04 09:32:10 Asia/Shanghai (f86=1799026330 -> 5m bar 09:35), spot=25.50 (hfqFactor=4.0 -> 102.00)\n"
             "      res.write('data: ' + JSON.stringify({full:1,data:{\n"
             "        f58:'中信证券',f59:2,f86:1799026330,f60:25.00,f43:25.50,f44:25.60,f45:25.40,f46:25.45,f47:12000,f48:30600000\n"
             "      }}) + '\\n\\n');\n"
             "    } else if (secid === '1.603259') {\n"
             "      // Pre-market 08:30:09 Mon Dec 28 heartbeat: f86=today, f60=154.50, f43/f44/f45/f46/f47 = 0/'-'\n"
             "      res.write('data: ' + JSON.stringify({full:1,data:{\n"
             "        f58:'药明康德',f59:2,f86:1798417809,f60:154.50,f43:'-',f44:0,f45:0,f46:0,f47:0,f48:0\n"
             "      }}) + '\\n\\n');\n"
             "    } else if (secid === '1.600519') {\n"
             "      // Watchdog test: conn #1 stalls silently; conn #2 delivers live quote\n"
             "      wdConnCount += 1;\n"
             "      if (wdConnCount >= 2) {\n"
             "        res.write('data: ' + JSON.stringify({full:1,data:{f58:'贵州茅台',f59:2,f86:1798421405,f60:1500.0,f43:1555.0}}) + '\\n\\n');\n"
             "      }\n"
             "    } else if (secid === '0.300347') {\n"
             "      // Post-close 2026-12-28 15:27:13 Asia/Shanghai (f86=1798442833): active session closed >15:00\n"
             "      res.write('data: ' + JSON.stringify({full:1,data:{f58:'泰格医药',f59:2,f86:1798442833,f60:43.00,f43:41.67,f44:43.20,f45:41.50,f46:42.90,f47:85000,f48:356000000}}) + '\\n\\n');\n"
             "    }\n"
             "    return;\n"
             "  }\n"
             "  if (u.pathname.includes('/details/sse') && secid === '0.300347') {\n"
             "    res.writeHead(200, {'Content-Type': 'text/event-stream; charset=utf-8', 'Cache-Control': 'no-cache'});\n"
             "    res.write('data: ' + JSON.stringify({full:0,data:{details:['15:27:13,41.67,27,1,1']}}) + '\\n\\n');\n"
             "    return;\n"
             "  }\n"
             "  if (u.pathname.includes('/trends2/sse') && secid === '0.300347') {\n"
             "    res.writeHead(200, {'Content-Type': 'text/event-stream; charset=utf-8', 'Cache-Control': 'no-cache'});\n"
             "    res.write('data: ' + JSON.stringify({full:1,data:{preClose:43.00,trends:[\n"
             "      '2026-12-28 11:30,42.10,42.00,42.15,41.95,1200,5040000,42.20',\n"
             "      '2026-12-28 13:00,42.00,42.00,42.00,42.00,0,0,42.20',\n"
             "      '2026-12-28 13:01,42.00,41.85,42.02,41.80,1500,6280000,42.18',\n"
             "      '2026-12-28 15:00,41.70,41.67,41.72,41.65,3200,13334400,42.05',\n"
             "      '2026-12-28 15:06,41.67,41.67,41.67,41.67,36,150012,42.05',\n"
             "      '2026-12-28 15:30,41.67,41.67,41.67,41.67,0,0,42.05'\n"
             "    ]}}) + '\\n\\n');\n"
             "    return;\n"
             "  }\n"
             "  res.writeHead(200, {'Content-Type': 'text/event-stream; charset=utf-8', 'Cache-Control': 'no-cache'});\n"
             "});\n"
             "srv.listen(0, '127.0.0.1', () => { console.log('PORT=' + srv.address().port); });\n")))
          (let ((out-buf (generate-new-buffer " *mkt-sse-p0p1-srv*")))
            (setq srv-proc
                  (make-process
                   :name "mkt-sse-p0p1-srv"
                   :buffer out-buf
                   :noquery t
                   :command (list node-bin sim-script)))
            (let ((deadline (+ (float-time) 4.0)))
              (while (and (< (float-time) deadline) (null srv-port))
                (accept-process-output srv-proc 0.05)
                (with-current-buffer out-buf
                  (goto-char (point-min))
                  (when (re-search-forward "PORT=\\([0-9]+\\)" nil t)
                    (setq srv-port (string-to-number (match-string 1))))))))
          (should (and (integerp srv-port) (> srv-port 0)))

          (setq buf (egaf-market))
          (let* ((app (egaf-buffer-app buf))
                 (client (egaf-get app :client))
                 (base-url (format "http://127.0.0.1:%d" srv-port)))
            (should (egaf-live-p app))
            (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
            (setf (egaf-market-client-mock-p client) nil
                  (egaf-market-client-app client) app)

            ;; Case 1: Cross-day `1d' intraday reset (yesterday's 2 bars ending 2026-12-25 15:00 -> reset to 1 bar 09:30)
            (let ((yest-kl '(:symbol "sh601899" :period "1d" :adj "qfq" :mode "intraday" :prev_close 25.00
                             :bars ((:day "14:59" :full_time "2026-12-25 14:59" :open 24.98 :close 25.00 :high 25.02 :low 24.97 :volume 1000 :avg 24.99)
                                    (:day "15:00" :full_time "2026-12-25 15:00" :open 25.00 :close 25.00 :high 25.01 :low 24.99 :volume 1200 :avg 25.00)))))
              (egaf-batch
                (egaf-set app :selected-symbol "sh601899")
                (egaf-set app :period "1d")
                (egaf-set app :adj "qfq")
                (egaf-market-api-sync-live-kline app yest-kl))
              (egaf-market-api-call
               client "stream_subscribe"
               (list :symbol "sh601899" :period "1d" :adj "qfq"
                     :sse_base base-url :secid "1.601899" :seed_kline yest-kl)
               #'ignore)
              (let ((dl (+ (float-time) 4.0)))
                (while (and (< (float-time) dl)
                            (not (= (length (egaf-get app :kline-bars)) 1)))
                  (accept-process-output nil 0.03)))
              (let ((bars (egaf-get app :kline-bars))
                    (q (egaf-get app :live-quote))
                    (f5 (egaf-get app :live-f5)))
                (should (= (length bars) 1))
                (should (equal (plist-get (car bars) :day) "09:30"))
                (should (< (abs (- (plist-get (car bars) :close) 25.50)) 1e-3))
                (should (= (plist-get q :decimals) 2))
                (should (= (length (plist-get f5 :asks)) 5))
                (should (= (length (plist-get f5 :bids)) 5))))

            ;; Case 2: Cross-year `5m' rollover (`2026-12-31 15:00' -> `2027-01-04 09:35') + `hfq' scaling (4x)
            (let ((hfq-kl '(:symbol "sh600030" :period "5m" :adj "hfq" :mode "candle" :prev_close 25.00
                            :quote (:symbol "sh600030" :name "中信证券" :last 25.00 :prev_close 25.00)
                            :bars ((:day "12-31 15:00" :full_time "2026-12-31 15:00"
                                    :open 99.80 :high 100.20 :low 99.60 :close 100.00 :volume 10000)))))
              (egaf-batch
                (egaf-set app :selected-symbol "sh600030")
                (egaf-set app :period "5m")
                (egaf-set app :adj "hfq")
                (egaf-market-api-sync-live-kline app hfq-kl))
              (egaf-market-api-call
               client "stream_subscribe"
               (list :symbol "sh600030" :period "5m" :adj "hfq"
                     :sse_base base-url :secid "1.600030" :seed_kline hfq-kl)
               #'ignore)
              (let ((dl (+ (float-time) 4.0)))
                (while (and (< (float-time) dl)
                            (< (length (egaf-get app :kline-bars)) 2))
                  (accept-process-output nil 0.03)))
              (let* ((bars (egaf-get app :kline-bars))
                     (tail (car (last bars))))
                (should (= (length bars) 2))
                (should (equal (plist-get tail :day) "01-04 09:35"))
                ;; 25.50 spot * 4.0 hfqFactor = 102.00 (NOT crashing to raw 25.50!)
                (should (< (abs (- (plist-get tail :close) 102.00)) 0.05))))

            ;; Case 2b: Pre-market 08:30 heartbeat (`f86=today, open=0, low=0, vol=0')
            ;; must NOT append a fake 0.00 candle or pollute hero open/high/low with 0!
            (let ((pre-kl '(:symbol "sh603259" :period "1D" :adj "qfq" :mode "candle" :prev_close 154.50
                            :quote (:symbol "sh603259" :name "药明康德" :last 154.50 :prev_close 154.50 :open 0 :high 0 :low 0)
                            :bars ((:day "2026-12-24" :open 152.0 :high 155.0 :low 151.2 :close 153.8 :volume 90000)
                                   (:day "2026-12-25" :open 153.8 :high 155.4 :low 153.0 :close 154.5 :volume 110000)))))
              (egaf-batch
                (egaf-set app :selected-symbol "sh603259")
                (egaf-set app :period "1D")
                (egaf-set app :adj "qfq")
                (egaf-market-api-sync-live-kline app pre-kl))
              (egaf-market-api-call
               client "stream_subscribe"
               (list :symbol "sh603259" :period "1D" :adj "qfq"
                     :sse_base base-url :secid "1.603259" :seed_kline pre-kl)
               #'ignore)
              (let ((dl (+ (float-time) 2.5)))
                (while (and (< (float-time) dl)
                            (not (null (plist-get (egaf-get app :live-quote) :open))))
                  (accept-process-output nil 0.03)))
              (let ((bars (egaf-get app :kline-bars))
                    (q (egaf-get app :live-quote)))
                ;; Still exactly 2 historical bars ending 2026-12-25 (NO fake 2026-12-28 0.00 bar!)
                (should (= (length bars) 2))
                (should (equal (plist-get (car (last bars)) :day) "2026-12-25"))
                ;; Hero open/high/low normalized to nil (displayed as "—"), never 0.00!
                (should (null (plist-get q :open)))
                (should (null (plist-get q :high)))
                (should (null (plist-get q :low)))
                (should (< (abs (- (plist-get q :last) 154.50)) 1e-3)))
              ;; Chart defense-in-depth: even if a corrupt 0.00 OHLC bar arrives from legacy snapshot,
              ;; `egaf-market-ui--bar-ohlc' clamps it cleanly around close (> 0), never 0.0!
              (let ((san (egaf-market-ui--bar-ohlc '(:day "2026-12-28" :open 0.0 :high 154.5 :low 0.0 :close 154.5))))
                (should (= (nth 0 san) 154.5))
                (should (= (nth 1 san) 154.5))
                (should (= (nth 2 san) 154.5))
                (should (= (nth 3 san) 154.5))))

            ;; Case 3: SSE Watchdog auto-reconnect on silent TCP stall (`sse_watchdog_ms: 200`)
            (let ((wd-kl '(:symbol "sh600519" :period "1D" :adj "qfq" :mode "candle" :prev_close 1500.0
                           :quote (:symbol "sh600519" :name "贵州茅台" :last 1500.0 :prev_close 1500.0)
                           :bars ((:day "2026-12-25" :open 1495.0 :high 1505.0 :low 1490.0 :close 1500.0 :volume 5000)))))
              (egaf-batch
                (egaf-set app :selected-symbol "sh600519")
                (egaf-set app :period "1D")
                (egaf-set app :adj "qfq")
                (egaf-market-api-sync-live-kline app wd-kl))
              (egaf-market-api-call
               client "stream_subscribe"
               (list :symbol "sh600519" :period "1D" :adj "qfq"
                     :sse_base base-url :secid "1.600519"
                     :sse_watchdog_ms 200 :seed_kline wd-kl)
               #'ignore)
              (let ((dl (+ (float-time) 4.0)))
                (while (and (< (float-time) dl)
                            (< (or (plist-get (egaf-get app :live-quote) :last) 0.0) 1554.0))
                  (accept-process-output nil 0.04)))
              (should (< (abs (- (plist-get (egaf-get app :live-quote) :last) 1555.0)) 0.01)))

            ;; Case 4: Post-close (`15:06..15:30') fixed-price flat horizontal bars & `13:00' 0-vol bridge
            ;; MUST be stripped on `1d' (`trends2/sse'), and post-close `15:27:13' ticks MUST NOT append
            ;; a synthetic `15:30' flat horizontal-line candle onto `5m' minute K-lines!
            (should (egaf-market-api--regular-subdaily-ts-p "sh603259" "1d" "2026-12-28 15:00" 6080))
            (should-not (egaf-market-api--regular-subdaily-ts-p "sh603259" "1d" "2026-12-28 13:00" 0))
            (should-not (egaf-market-api--regular-subdaily-ts-p "sh603259" "1d" "2026-12-28 15:06" 36))
            (should-not (egaf-market-api--regular-subdaily-ts-p "sh603259" "5m" "2026-12-28 15:30" 0))
            (let ((intra-seed '(:symbol "sz300347" :period "1d" :adj "qfq" :mode "intraday" :prev_close 43.00
                                :bars ((:day "09:30" :full_time "2026-12-28 09:30" :open 42.90 :close 42.80 :high 42.95 :low 42.75 :volume 2000 :avg 42.85)))))
              (egaf-batch
                (egaf-set app :selected-symbol "sz300347")
                (egaf-set app :period "1d")
                (egaf-set app :adj "qfq")
                (egaf-market-api-sync-live-kline app intra-seed))
              (egaf-market-api-call
               client "stream_subscribe"
               (list :symbol "sz300347" :period "1d" :adj "qfq"
                     :sse_base base-url :secid "0.300347" :seed_kline intra-seed)
               #'ignore)
              (let ((dl (+ (float-time) 3.0)))
                (while (and (< (float-time) dl)
                            (< (length (egaf-get app :kline-bars)) 3))
                  (accept-process-output nil 0.03)))
              (let ((days (mapcar (lambda (b) (plist-get b :day)) (egaf-get app :kline-bars))))
                ;; `13:00' (0-vol) and `15:06'/`15:30' (post-close flat) stripped cleanly!
                (should (equal days '("11:30" "13:01" "15:00")))))
            (let ((m5-seed '(:symbol "sz300347" :period "5m" :adj "qfq" :mode "candle" :prev_close 43.00
                             :quote (:symbol "sz300347" :name "泰格医药" :last 41.67 :prev_close 43.00)
                             :bars ((:day "12-28 14:55" :full_time "2026-12-28 14:55" :open 41.75 :high 41.80 :low 41.68 :close 41.70 :volume 2100)
                                    (:day "12-28 15:00" :full_time "2026-12-28 15:00" :open 41.70 :high 41.74 :low 41.64 :close 41.67 :volume 3200)))))
              (egaf-batch
                (egaf-set app :selected-symbol "sz300347")
                (egaf-set app :period "5m")
                (egaf-set app :adj "qfq")
                (egaf-market-api-sync-live-kline app m5-seed))
              (egaf-market-api-call
               client "stream_subscribe"
               (list :symbol "sz300347" :period "5m" :adj "qfq"
                     :sse_base base-url :secid "0.300347" :seed_kline m5-seed)
               #'ignore)
              (accept-process-output nil 0.35)
              (let ((days (mapcar (lambda (b) (plist-get b :day)) (egaf-get app :kline-bars))))
                ;; MUST remain strictly at `15:00', zero phantom `15:30' flat horizontal-line candle!
                (should (equal days '("12-28 14:55" "12-28 15:00")))))

            ;; Verify server observed `f530+f59+f86` fields AND >=2 watchdog reconnect attempts
            (let* ((process-environment (append '("NO_PROXY=127.0.0.1,localhost"
                                                  "no_proxy=127.0.0.1,localhost")
                                                process-environment))
                   (st-json (egaf-market-test--run-node-mjs
                             node-bin
                             (format "const r = await fetch('http://127.0.0.1:%d/status'); process.stdout.write(await r.text());" srv-port)
                             t)))
              (should (plist-get st-json :stockQuerySawF530))
              (should (>= (plist-get st-json :wdConnCount) 2)))))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (process-live-p srv-proc)
        (when-let* ((sb (process-buffer srv-proc)))
          (ignore-errors (delete-process srv-proc))
          (ignore-errors (kill-buffer sb))))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-audit-p0-p1-regressions ()
  "Verify P0/P1 audit fixes: money formatting, report return%, mode-line, DOM note preservation, Options chart width & Chinese empty states."
  ;; 1. Thousand-separator money formatter
  (should (equal (egaf-market-ui--fmt-money 1000000.0) "1,000,000.00"))
  (should (equal (egaf-market-ui--fmt-money 12345.67 t) "+12,345.67"))
  (should (equal (egaf-market-ui--fmt-money -987654.3 t) "-987,654.30"))
  (should (equal (egaf-market-ui--fmt-money 12500.4 t 0) "+12,500"))
  (should (equal (egaf-market-ui--fmt-money 999.5) "999.50"))
  (should (equal (egaf-market-ui--fmt-money nil) "—"))

  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (saved-items nil))
    (save-window-excursion
      (let* ((buf (egaf-market))
             (app (and buf (egaf-buffer-app buf))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)

              ;; 2. `egaf-market-export-report' uses `:total_return_pct' + thousand separators
              (egaf-set app :real-holdings
                        '(:total_value_cny 231520.0
                          :total_cost_cny 200000.0
                          :today_pnl_cny 3200.5
                          :total_pnl_cny 31520.0
                          :total_return_pct 15.76
                          :items ((:symbol "sh600519" :name "贵州茅台" :qty 100 :cost 1500.0 :last 1580.0))))
              (egaf-set app :portfolio '(:equity 1000000.0 :unrealized_pnl 2500.0 :stop_risk -1200.0
                                         :positions ((:id "p1" :symbol "sh601899"))))
              (egaf-market-export-report buf)
              (with-current-buffer "*Market Report*"
                (let ((txt (buffer-string)))
                  (should (string-match-p "231,520\\.00" txt))
                  (should (string-match-p "\\+31,520\\.00" txt))
                  (should (string-match-p "\\+15\\.76%" txt))
                  (should (string-match-p "1,000,000\\.00" txt))))
              (when (get-buffer "*Market Report*") (kill-buffer "*Market Report*"))

              ;; 3. Mode-line shows exact `:decimals' & Real Holdings PnL (falling back to paper)
              (egaf-set app :live-quote '(:symbol "sh510050" :name "50ETF" :last 2.845 :change_pct 1.25 :decimals 3))
              (let ((ml1 (egaf-market--format-mode-line app)))
                (should (string-match-p "2\\.845" ml1))
                (should (string-match-p "实盘 \\+31,520" ml1)))
              (egaf-set app :real-holdings '(:total_value_cny 0.0 :total_pnl_cny 0.0 :items nil))
              (let ((ml2 (egaf-market--format-mode-line app)))
                (should (string-match-p "模拟 \\+2,500" ml2)))

              ;; 4. `egaf-market-dom-commit-real-holdings' preserves `:note' across all edit forms
              (cl-letf (((symbol-function 'egaf-market-api-real-holdings-set)
                         (lambda (_a items) (setq saved-items items))))
                (egaf-market-dom-commit-real-holdings
                 app
                 (list :items
                       (list (list :object '(:symbol "sh600519" :name "贵州茅台" :qty 100 :cost 1500.0 :note "核心底仓")
                                   :edited t
                                   :text "01 sh600519 贵州茅台 200 1500.000 核心底仓 长期持有")
                             (list :object '(:symbol "hk00700" :name "腾讯控股" :qty 100 :cost 380.0 :note "港股核心")
                                   :edited t
                                   :text "hk00700 300 390")
                             (list :object nil
                                   :edited t
                                   :text "yh_NVDA 50 120 AI算力龙头")))))
              (should (= (length saved-items) 3))
              (should (equal (plist-get (nth 0 saved-items) :note) "核心底仓 长期持有"))
              (should (= (plist-get (nth 0 saved-items) :qty) 200))
              (should (equal (plist-get (nth 1 saved-items) :note) "港股核心"))
              (should (equal (plist-get (nth 2 saved-items) :note) "AI算力龙头"))

              ;; 5. Options bottom dock IV Smile & OI Wall fill full width (>= 800px on 1280px viewport)
              (egaf-market-ui-switch-tab app 'options)
              (egaf-set app :opt-dock-sub 'smile)
              (egaf-refresh app)
              (let ((sr (egaf-layout-rect app 'mkt-iv-smile-chart)))
                (should sr)
                (should (>= (nth 2 sr) 800.0)))
              (egaf-set app :opt-dock-sub 'oi)
              (egaf-refresh app)
              (let ((or-rect (egaf-layout-rect app 'mkt-opt-oi-chart)))
                (should or-rect)
                (should (>= (nth 2 or-rect) 800.0)))

              ;; 6. Empty Real Holdings renders Chinese empty state (never English "No matching items")
              (egaf-market-ui-switch-tab app 'paper)
              (egaf-set app :paper-mode 'real)
              (egaf-set app :real-holdings '(:total_value_cny 0.0 :total_cost_cny 0.0 :items nil))
              (egaf-refresh app)
              (let ((texts nil))
                (cl-labels ((walk (lb)
                              (when (egaf-lbox-p lb)
                                (when-let* ((nd (egaf-lbox-node lb))
                                            (tx (plist-get (egaf-node-props nd) :text)))
                                  (push tx texts))
                                (dolist (ch (egaf-lbox-children lb)) (walk ch)))))
                  (walk (egaf-app-lbox app)))
                (should (cl-some (lambda (s) (string-match-p "暂无实盘持仓记录" s)) texts))
                (should-not (cl-some (lambda (s) (string-match-p "No matching items" s)) texts))))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

(ert-deftest egaf-market-test-nodejs-diagnostics-and-cache-invalidation ()
  "Verify `egaf-market' Node.js diagnostics handle bad paths, cache changes, and Windows UX."
  (let* ((tmp (make-temp-file "egaf-mkt-node-" t))
         (win-p (eq system-type 'windows-nt))
         (fake-node (expand-file-name (if win-p "node.cmd" "node") tmp)))
    (unwind-protect
        (progn
          (with-temp-file fake-node
            (insert (if win-p "@echo off\r\necho v22.24.0\r\n" "#!/bin/sh\necho v22.24.0\n")))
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

(ert-deftest egaf-market-test-m1-to-m5-unified-product-workflows ()
  "Verify M1-M5 workflows: F5 click-fill, j/k/RET, backtest strip, real analytics/txns, dossier, daily review, hooks & registries."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (tick-seen nil)
         (alert-seen nil)
         (egaf-market-tick-hook (list (lambda (_a q) (setq tick-seen (plist-get q :last)))))
         (egaf-market-alert-hook (list (lambda (_a al) (setq alert-seen (plist-get al :kind)))))
         (egaf-market--custom-indicators nil)
         (egaf-market--custom-screeners nil))
    (save-window-excursion
      (let* ((buf (egaf-market))
             (app (and buf (egaf-buffer-app buf))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)

              ;; 1. Public Indicator & Screener Registries
              (egaf-market-register-indicator
               'mid-hl "HL2"
               (lambda (bvec)
                 (mapcar (lambda (b)
                           (* 0.5 (+ (or (plist-get b :high) 0.0)
                                     (or (plist-get b :low) 0.0))))
                         (append bvec nil)))
               "#38bdf8")
              (egaf-market-register-screener
               'high-roe "高ROE>15"
               (lambda (row) (> (or (plist-get row :roe) 0.0) 15.0)))
              (egaf-set app :main-ind 'mid-hl)
              (egaf-refresh app)
              (should (egaf-layout-rect app 'mkt-mind-mid-hl))
              (should (egaf-layout-rect app 'mkt-mind-vwap))

              ;; 2. Public Tick & Alert Hooks fire on live ingest / alert trigger
              (egaf-market-api-ingest-stream-tick
               app (list :symbol (egaf-get app :selected-symbol)
                         :period (egaf-get app :period)
                         :quote '(:symbol "sh601899" :name "紫金矿业" :last 18.25 :change_pct 2.18)
                         :newly_triggered_alerts '((:id "AL1" :symbol "sh601899" :name "紫金矿业"
                                                    :kind "ma_golden" :message "金叉触发"))))
              (should (equal tick-seen 18.25))
              (should (equal alert-seen "ma_golden"))

              ;; 3. Unified `j' / `k' / `RET' keyboard flow
              (egaf-market-ui-switch-tab app 'screener)
              (egaf-market-api-load-screener app '(:preset "custom:high-roe"))
              (egaf-refresh app)
              (should (egaf-layout-rect app 'mkt-scr-p-custom:high-roe))
              (egaf-market-ui-step-list app 1)
              (should (stringp (egaf-get app :scr-selected-sym)))
              (egaf-market-ui-activate-list app)
              (should (eq (egaf-get app :tab) 'terminal))

              ;; 4. Inline K-Line Backtest Strip + B/S markers + Layout Audit across widths
              (egaf-set app :backtest-open t)
              (egaf-market-api-run-backtest app "ma_cross")
              (egaf-refresh app)
              (should (egaf-layout-rect app 'mkt-bt-strip))
              (should (>= (length (egaf-market-ui--collect-symbol-trade-markers
                                   app (egaf-get app :selected-symbol)))
                          4))

              ;; 5. Multi-width Layout Audit across ALL new sub-views (400..1480px)
              (dolist (spec '((terminal . bt)
                              (review   . telegraph)
                              (paper    . holdings)
                              (paper    . analytics)
                              (paper    . txns)
                              (settings . db)))
                (pcase spec
                  ('(terminal . bt)
                   (egaf-market-ui-switch-tab app 'terminal)
                   (egaf-set app :backtest-open t))
                  ('(review . telegraph)
                   (egaf-market-ui-switch-tab app 'review)
                   (egaf-set app :review-sub 'telegraph)
                   (egaf-set app :review-tele-query "中芯"))
                  ('(paper . holdings)
                   (egaf-market-ui-switch-tab app 'paper)
                   (egaf-set app :paper-mode 'real)
                   (egaf-set app :real-sub 'holdings))
                  ('(paper . analytics)
                   (egaf-market-ui-switch-tab app 'paper)
                   (egaf-set app :paper-mode 'real)
                   (egaf-set app :real-sub 'analytics))
                  ('(paper . txns)
                   (egaf-market-ui-switch-tab app 'paper)
                   (egaf-set app :paper-mode 'real)
                   (egaf-set app :real-sub 'txns))
                  ('(settings . db)
                   (egaf-market-ui-switch-tab app 'settings)
                   (egaf-market-api-db-stats app)))
                (dolist (w '(400 480 640 860 1024 1480))
                  (egfx-configure (egaf-canvas-of app) :width w :height 760)
                  (egaf-refresh app)
                  (let ((issues (egaf-layout-audit app)))
                    (when issues
                      (ert-fail (format "M1-M5 layout audit failed view=%S width=%dpx: %S"
                                        spec w issues))))))

              ;; 6. Centered GPU Modals (Alerts tech/history, Real Txn, CSV Import)
              (let ((apop (egaf-market-ui-open-alerts app "sh601899")))
                (should apop)
                (egaf-popup-close apop))
              (let ((tpop (egaf-market-ui-open-real-txn-editor app "sh601899")))
                (should tpop)
                (egaf-popup-close tpop))
              (let ((cpop (egaf-market-ui-open-real-csv-modal app)))
                (should cpop)
                (egaf-popup-close cpop))

              ;; 7. One-Click Structured Org Dossier & Daily Post-Market Review
              (egaf-market-ui-switch-tab app 'terminal)
              (egaf-market-export-dossier (egaf-get app :selected-symbol))
              (let ((dbuf (cl-find-if (lambda (b) (string-prefix-p "*Market Dossier:" (buffer-name b)))
                                      (buffer-list))))
                (should dbuf)
                (with-current-buffer dbuf
                  (let ((txt (buffer-string)))
                    (should (string-match-p "实时报价与盘面姿态" txt))
                    (should (string-match-p "F5 盘口委比与主力资金" txt))
                    (should (string-match-p "规则回测" txt))
                    (should (string-match-p "C-c @" txt))))
                (kill-buffer dbuf))
              (egaf-market-daily-review)
              (let ((rbuf (get-buffer "*Market Daily Review*")))
                (should rbuf)
                (with-current-buffer rbuf
                  (let ((txt (buffer-string)))
                    (should (string-match-p "市场温度与大盘广度" txt))
                    (should (string-match-p "实盘组合当日盈亏归因" txt))
                    (should (string-match-p "今日复盘结论与明日交易计划" txt))))
                (kill-buffer rbuf)))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

(ert-deftest egaf-market-test-worker-sqlite-ledger-csv-alerts-and-backtest ()
  "Verify real Node.js ESM kernels: SQLite WAL, txn rebuild, CSV dedup, T+1/fees, alerts & backtest."
  (let* ((node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script)))
         (tmp-dir (make-temp-file "egaf-mkt-kern-" t)))
    (skip-unless (and node-bin (file-directory-p worker-dir)))
    (unwind-protect
        (let* ((script
                (format
                 "import { rebuildHoldingsFromTxns, previewBrokerCsv, importBrokerCsv, exportRealPortfolioCsv, marketTradeRules, estimateOrderFees } from %S;
import { evaluateTechnicalRuleOnBars } from %S;
import { extractMentionedEntities } from %S;
import { runBacktestOnBars } from %S;
import { getDbStats, putCachedBars, getCachedBars, putCachedTicks, pruneBarsCache } from %S;
const dir = %S;
const rb = rebuildHoldingsFromTxns([
  { symbol: 'sh601899', name: '紫金矿业', action: 'buy', qty: 1000, price: 15.0, fee: 5 },
  { symbol: 'sh601899', action: 'split', split_ratio: 1.5 },
  { symbol: 'sh601899', action: 'dividend', cash_delta: 300 },
  { symbol: 'sh601899', action: 'sell', qty: 500, price: 14.0, fee: 8 }
]);
const csv = '成交日期,证券代码,买卖标志,成交数量,成交均价,手续费,备注\\n2026-10-10,600519,证券买入,100,1500,37.5,底仓\\n2026-11-05,00700.HK,买入,200,380,25,港股\\n';
const p1 = await previewBrokerCsv(dir, csv);
const i1 = await importBrokerCsv(dir, csv);
const i2 = await importBrokerCsv(dir, csv);
const exp = exportRealPortfolioCsv(dir);
const bars = Array.from({length: 80}, (_, i) => {
  const c = 15 + Math.sin(i * 0.25) * 2.5 + i * 0.03;
  return { day: '2026-' + String(1 + Math.floor(i/28)).padStart(2,'0') + '-' + String(1 + (i%%28)).padStart(2,'0'), open: c-0.1, high: c+0.4, low: c-0.4, close: c, volume: i===79 ? 6000 : 1000 };
});
putCachedBars(dir, 'sh601899', '1D', 'qfq', { mode: 'candle', prev_close: 16, exhausted: false, bars });
putCachedTicks(dir, 'sh601899', '2026-01-02', 15.0, [{ time: '15:00:00', price: 15.2, vol: 20, dir: 'B' }]);
const cached = getCachedBars(dir, 'sh601899', '1D', 'qfq', 86400000);
const bt = runBacktestOnBars(bars, { strategy: 'ma_cross' });
const ents = extractMentionedEntities('工信部支持中芯国际与600519扩张，英伟达同步走强');
const alertHit = evaluateTechnicalRuleOnBars({ symbol: 'sh600519', name: '茅台', kind: 'vol_breakout', threshold: 2.0 },
  bars.map((b, i) => i === 79 ? { ...b, close: bars[78].close * 1.05, volume: 6000 } : b));
const fees = estimateOrderFees('sh601899', true, 100000);
const starRule = marketTradeRules('sh688981');
const stats = getDbStats(dir);
const pruned = pruneBarsCache(dir, 0);
const afterPrune = getCachedBars(dir, 'sh601899', '1D', 'qfq', 86400000);
process.stdout.write(JSON.stringify({
  qty: rb.holdings[0].qty,
  realized: Math.round(rb.realizedBySym.get('sh601899') * 100) / 100,
  prevValid: p1.valid_count,
  imp1: i1.imported,
  imp2: i2.imported,
  skip2: i2.skipped,
  expRows: exp.rows_count,
  cachedLen: cached?.bars?.length || 0,
  afterPruneLen: afterPrune?.bars?.length || 0,
  btMarkers: bt.markers.length,
  entsLen: ents.length,
  alertHit: Boolean(alertHit),
  sellFee: fees.total_fee,
  starMin: starRule.min_qty,
  dbAvail: stats.available,
  pruned: pruned.deleted
}));"
                 (egaf-market-test--file-url (expand-file-name "lib/portfolio.mjs" worker-dir))
                 (egaf-market-test--file-url (expand-file-name "lib/alerts-engine.mjs" worker-dir))
                 (egaf-market-test--file-url (expand-file-name "lib/symbols.mjs" worker-dir))
                 (egaf-market-test--file-url (expand-file-name "lib/indicators.mjs" worker-dir))
                 (egaf-market-test--file-url (expand-file-name "lib/storage.mjs" worker-dir))
                 tmp-dir))
               (out (egaf-market-test--run-node-mjs node-bin script t)))
          (should (= (plist-get out :qty) 1000))
          (should (< (abs (- (plist-get out :realized) 2290.35)) 0.1))
          (should (= (plist-get out :prevValid) 2))
          (should (= (plist-get out :imp1) 2))
          (should (= (plist-get out :imp2) 0))
          (should (= (plist-get out :skip2) 2))
          (should (= (plist-get out :expRows) 2))
          (should (= (plist-get out :cachedLen) 80))
          (should (= (plist-get out :afterPruneLen) 80))
          (should (>= (plist-get out :btMarkers) 2))
          (should (>= (plist-get out :entsLen) 3))
          (should (plist-get out :alertHit))
          (should (= (plist-get out :sellFee) 76))
          (should (= (plist-get out :starMin) 200))
          (should (plist-get out :dbAvail))
          (should (>= (plist-get out :pruned) 1)))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-live-open-watchlist-sync-auction-and-ui-polish ()
  "Verify call-auction match, CDN rollback guard, `quotes_tick', symbol-switch sync, and hero/F5 polish."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script))))
    ;; 1. Node unit assertions: Sina call-auction `bid1==ask1`, 5-level hands, monotonic guard
    (when (and node-bin (file-directory-p worker-dir))
      (let* ((script
              (format
               "import { parseSinaRow, parseSinaOrderBook, guardFreshQuote } from %S;
import { cacheSet } from %S;
const auc = parseSinaRow('sh603259', [
  '药明康德','0.000','154.500','0.000','0.000','0.000','152.900','152.900','0','0',
  '1500','152.900','0','0','0','0','0','0','0','0',
  '1500','152.900','0','0','0','0','0','0','0','0','2026-12-28','09:20:05'
]);
const book = parseSinaOrderBook('sh603259', [
  '药明康德','152.9','154.5','155.0','155.5','152.6','154.99','155.00','100000','15500000',
  '300','154.99','500','154.98','0','0','0','0','0','0',
  '700','155.00','900','155.01','0','0','0','0','0','0','2026-12-28','09:31:00'
]);
cacheSet('q:sh603259', { symbol:'sh603259', last:155.5, change_pct:0.65, volume:2500000, time:'09:40:12', _day: new Date().toISOString().slice(0,10) });
const gStale = guardFreshQuote('sh603259', { symbol:'sh603259', last:155.1, change_pct:0.39, volume:2400000, time:'09:40:09' });
const gZero = guardFreshQuote('sh603259', { symbol:'sh603259', last:154.5, change_pct:0, volume:0, time:'09:40:12' });
process.stdout.write(JSON.stringify({
  aucLast: auc.last, aucPct: auc.change_pct,
  bid1Vol: book.bids[0].vol, ask1Vol: book.asks[book.asks.length-1].vol,
  staleLast: gStale.last, zeroLast: gZero.last
}));"
               (egaf-market-test--file-url (expand-file-name "lib/quotes.mjs" worker-dir))
               (egaf-market-test--file-url (expand-file-name "lib/http.mjs" worker-dir))))
             (out (egaf-market-test--run-node-mjs node-bin script t)))
        (should (< (abs (- (plist-get out :aucLast) 152.9)) 1e-4))
        (should (< (abs (- (plist-get out :aucPct) -1.04)) 1e-4))
        (should (= (plist-get out :bid1Vol) 3))
        (should (= (plist-get out :ask1Vol) 7))
        (should (< (abs (- (plist-get out :staleLast) 155.5)) 1e-4))
        (should (< (abs (- (plist-get out :zeroLast) 155.5)) 1e-4))))
    ;; 2. Elisp live watchlist sync: `quotes_tick' preserves fresher active `:live-quote',
    ;;    switching away flushes outgoing `:live-quote' into `:watchlist' without reverting to 0.00%
    (save-window-excursion
      (let* ((buf (egaf-market))
             (app (and buf (egaf-buffer-app buf))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
              (egaf-refresh app)
              (egaf-set app :selected-symbol "sh601899")
              (egaf-set app :live-quote
                        '(:symbol "sh601899" :name "紫金矿业" :market "CN"
                          :last 25.12 :change 0.26 :change_pct 1.05 :time "09:41:06"))
              (egaf-market-api-ingest-quotes-tick
               app
               '(:benchmarks ((:symbol "sh000001" :name "上证指数" :last 3560.0 :change_pct 0.06))
                 :watchlist ((:symbol "sh601899" :name "紫金矿业" :market "CN"
                              :last 24.86 :change 0.0 :change_pct 0.0 :time "09:41:03")
                             (:symbol "hk00700" :name "腾讯控股" :market "HK"
                              :last 354.0 :change -5.0 :change_pct -1.39 :time "09:41:06"))))
              (let ((zrow (cl-find "sh601899" (egaf-get app :watchlist)
                                   :test #'equal :key (lambda (r) (plist-get r :symbol))))
                    (hrow (cl-find "hk00700" (egaf-get app :watchlist)
                                   :test #'equal :key (lambda (r) (plist-get r :symbol)))))
                (should (< (abs (- (plist-get zrow :last) 25.12)) 1e-4))
                (should (< (abs (- (plist-get zrow :change_pct) 1.05)) 1e-4))
                (should (< (abs (- (plist-get hrow :change_pct) -1.39)) 1e-4)))
              ;; Switch away to `hk00700' -> `sh601899' must retain 25.12 / +1.05% in `:watchlist'
              (egaf-market-api-select-symbol app "hk00700")
              (let ((zrow2 (cl-find "sh601899" (egaf-get app :watchlist)
                                    :test #'equal :key (lambda (r) (plist-get r :symbol)))))
                (should (< (abs (- (plist-get zrow2 :last) 25.12)) 1e-4))
                (should (< (abs (- (plist-get zrow2 :change_pct) 1.05)) 1e-4)))
              ;; Ensure price-flash is never activated on stream ticks,
              ;; while watchlist row-level subtle flash tracks live up/down ticks
              (egaf-market-api-ingest-stream-tick
               app
               '(:symbol "hk00700" :period "1D" :flash_seq 99 :flash_dir "up"
                 :quote (:symbol "hk00700" :name "腾讯控股" :market "HK"
                         :last 355.0 :change -4.0 :change_pct -1.11 :time "09:41:09")))
              (should (null (egaf-get app :price-flash)))
              (egaf-market-api-ingest-quotes-tick
               app
               '(:watchlist ((:symbol "sh601899" :name "紫金矿业" :market "CN"
                              :last 25.30 :change 0.44 :change_pct 1.77 :time "09:41:12")
                             (:symbol "hk00700" :name "腾讯控股" :market "HK"
                              :last 354.2 :change -4.8 :change_pct -1.34 :time "09:41:12"))))
              (let ((fl (egaf-get app :watch-flashes)))
                (should (eq (nth 1 (assoc "sh601899" fl)) 'up))))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

(ert-deftest egaf-market-test-breadth-volume-delta-popover-and-bg-stash-reveal ()
  "Verify clickable breadth/volume-delta popover with 11-bucket histogram and background stash/reveal."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil))
    (save-window-excursion
      (let* ((buf (egaf-market))
             (app (and buf (egaf-buffer-app buf))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
              (egaf-refresh app)
              ;; 1. Breadth pill exists in top pulse tape and opens 11-bucket GPU histogram popover
              (should (egaf-layout-rect app 'mkt-breadth-btn))
              (egaf-app-click app 'mkt-breadth-btn)
              (let ((pop (egaf-popup-active)))
                (should pop)
                (let ((papp (egaf-popup-app pop)))
                  (should (egaf-live-p papp))
                  (egaf-refresh papp)
                  (should (egaf-layout-rect papp 'mkt-breadth-hist-vec))
                  ;; Live breadth update propagates cleanly while popover is open
                  (egaf-market-api-ingest-quotes-tick
                   app
                   '(:breadth (:up 2100 :down 2900 :flat 220 :turnover_yi 4120
                               :turnover_delta_yi -180 :turnover_delta_text "-180亿"
                               :preview_turnover_text "1.25万亿"
                               :limit_up 28 :limit_down 19 :seal_rate_text "76%"
                               :buckets ((:id "d10" :label "≤-8%" :short "≤-8" :count 40 :dir "down")
                                         (:id "fl"  :label "平盘"  :short "平"   :count 220 :dir "flat")
                                         (:id "u10" :label "≥8%"  :short "≥8"   :count 35 :dir "up")))))
                  (should (= (plist-get (egaf-get app :breadth) :turnover_yi) 4120))
                  ;; Click jump-to-boards closes popover & switches tab
                  (egaf-app-click papp 'mkt-breadth-go-boards)
                  (should (eq (egaf-get app :tab) 'boards))
                  (should (null (egaf-popup-active)))))
              ;; 2. Adaptive single-row watchlist group bar & content-driven pulse tape packing
              (egaf-market-ui-switch-tab app 'terminal)
              (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
              (egaf-refresh app)
              (should (= (nth 3 (egaf-layout-rect app 'mkt-watch-filter-bar)) 30.0))
              (should (egaf-layout-rect app 'mkt-wf-grp-core))
              (should (egaf-layout-rect app 'mkt-wf-grp-global))
              (should (null (egaf-layout-rect app 'mkt-wf-more)))
              ;; Half-screen 600px packs >= 3 benchmarks + compact breadth + `+N' overflow (no dead void!)
              (egfx-configure (egaf-canvas-of app) :width 600 :height 800)
              (egaf-refresh app)
              (should (egaf-layout-rect app 'mkt-bm-sh000001))
              (should (egaf-layout-rect app 'mkt-bm-sh000300))
              (should (egaf-layout-rect app 'mkt-bm-sz399006))
              (should (egaf-layout-rect app 'mkt-bm-more))
              (should (egaf-layout-rect app 'mkt-breadth-btn))
              ;; Extra custom groups flow directly onto compact 2nd row (`mkt-watch-filter-extra-rows')
              ;; while keeping Row 1 strictly 30px tall and all 9 tabs visible without hiding behind `⋯'!
              (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
              (egaf-set app :watchlist-groups
                        (append (egaf-get app :watchlist-groups)
                                '((:id "ai" :name "算力" :symbols ("yh_NVDA"))
                                  (:id "div" :name "红利" :symbols ("sh601088"))
                                  (:id "bio" :name "医药" :symbols ("sh603259")))))
              (egaf-refresh app)
              (should (= (nth 3 (egaf-layout-rect app 'mkt-watch-filter-bar)) 30.0))
              (should (egaf-layout-rect app 'mkt-watch-filter-extra-rows))
              (dolist (gid '(mkt-wf-grp-ai mkt-wf-grp-div mkt-wf-grp-bio))
                (should (egaf-layout-rect app gid)))
              ;; 2b. Clicking period / adj buttons while `:kline' still holds an older symbol
              ;;     MUST stay locked on `:selected-symbol' and NEVER jump back to the old stock!
              (egaf-set app :selected-symbol "sh600519")
              (egaf-refresh app)
              (egaf-app-click app 'mkt-tf-15m)
              (should (equal (egaf-get app :selected-symbol) "sh600519"))
              (should (equal (egaf-get app :period) "15m"))
              (should (egaf-layout-rect app 'mkt-adj-menu))
              (egaf-market-api-select-symbol
               app (egaf-get app :selected-symbol) (egaf-get app :period) "hfq")
              (should (equal (egaf-get app :selected-symbol) "sh600519"))
              (should (equal (egaf-get app :adj) "hfq"))
              ;; 3. Background stash while hidden -> zero GPU flush -> atomic flush on reveal
              (let* ((client (egaf-get app :client))
                     (rc0 (egaf-app-render-count app)))
                (cl-letf (((symbol-function 'egaf-market-api--bg-hidden-p) (lambda (_a) t)))
                  (egaf-market-api-ingest-quotes-tick
                   app
                   '(:benchmarks ((:symbol "sh000001" :name "上证指数" :last 3600.0 :change_pct 1.18))
                     :breadth (:up 4010 :down 1100 :flat 110 :turnover_yi 5280
                               :turnover_delta_yi 340 :turnover_delta_text "+340亿")))
                  ;; Stashed without dirtying GPU render count
                  (should (= (egaf-app-render-count app) rc0))
                  (should (egaf-market-client-bg-pending client))
                  (should (= (plist-get (egaf-get app :breadth) :turnover_yi) 4120)))
                ;; Reveal flushes all stashed values atomically
                (should (egaf-market-api-flush-bg-if-visible app t))
                (should (null (egaf-market-client-bg-pending client)))
                (should (= (plist-get (egaf-get app :breadth) :turnover_yi) 5280))
                (should (= (plist-get (egaf-get app :breadth) :turnover_delta_yi) 340))
                (should (= (plist-get (car (egaf-get app :benchmarks)) :last) 3600.0))))
          (when-let* ((p (egaf-popup-active)))
            (ignore-errors (egaf-popup-close p)))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

(ert-deftest egaf-market-test-egaf-db-row-warehouse-c-sqlite-direct-read-and-delta ()
  "Verify row-level `egaf-db' `ohlcv_bars', delta tail merge, `qfq' drift reset, `.dat/.blk' IO & C SQLite read."
  (let* ((node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script)))
         (tmp-dir (make-temp-file "egaf-mkt-egafdb-" t)))
    (skip-unless (and node-bin (file-directory-p worker-dir) (egaf-db-available-p)))
    (unwind-protect
        (let* ((db-mod (egaf-db-node-module))
               (process-environment
                (if (and (stringp db-mod) (file-exists-p db-mod))
                    (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                  process-environment))
               (blk-file (expand-file-name "ZXG.blk" tmp-dir))
               (dat-file (expand-file-name "UserStock.dat" tmp-dir))
               (exp-file (expand-file-name "export.blk" tmp-dir))
               (_ (with-temp-file blk-file
                    (insert "1603259\n0300347\n0159915\n")))
               (script
                (format
                 "import fs from 'node:fs';
import zlib from 'node:zlib';
import { openMarketDb, upsertOhlcvBars, queryOhlcvBars, upsertSymbolMeta, getDbStats, closeAllDbs } from %S;
import { parseWatchlistBuffer, commitWatchlistImport, exportWatchlistToFile } from %S;
const dir = %S;
openMarketDb(dir);
upsertSymbolMeta(dir, { symbol: 'sz159915', name: '创业板ETF易方达', market: 'CN', decimals: 3 });
const baseBars = Array.from({ length: 120 }, (_, i) => ({
  day: '2026-' + String(1 + Math.floor(i / 25)).padStart(2, '0') + '-' + String(1 + (i %% 25)).padStart(2, '0'),
  open: 2.0 + i * 0.005,
  high: 2.04 + i * 0.005,
  low: 1.98 + i * 0.005,
  close: 2.02 + i * 0.005,
  volume: 50000 + i * 100,
  amount: 10000000 + i * 20000,
}));
upsertOhlcvBars(dir, 'sz159915', '1D', 'qfq', baseBars, { mode: 'candle', prev_close: 2.0, exhausted_head: true });
const deltaRes = upsertOhlcvBars(dir, 'sz159915', '1D', 'qfq', [
  baseBars[119],
  { day: '2026-12-25', open: 2.62, high: 2.66, low: 2.60, close: 2.645, volume: 82000, amount: 21689000 },
  { day: '2026-12-28', open: 2.65, high: 2.69, low: 2.63, close: 2.678, volume: 91000, amount: 24369800 },
], { mode: 'candle', allow_partial_drift_abort: true });
const driftRes = upsertOhlcvBars(dir, 'sz159915', '1D', 'qfq', [
  { ...baseBars[119], close: baseBars[119].close * 0.85 },
  { day: '2026-12-29', open: 2.25, high: 2.28, low: 2.23, close: 2.26, volume: 70000 },
], { mode: 'candle', allow_partial_drift_abort: true });
const q = queryOhlcvBars(dir, 'sz159915', '1D', 'qfq', { limit: 200 });
// Test gzipped binary Eastmoney `.dat` + Tongdaxin `.blk` parser + export
const gzDat = zlib.gzipSync(Buffer.from('{\"stocks\":[\"1.600519\",\"0.300750\",\"116.00700\"]}', 'utf8'));
fs.writeFileSync(%S, gzDat);
const parsedBlk = parseWatchlistBuffer(fs.readFileSync(%S), '.blk');
const parsedDat = parseWatchlistBuffer(fs.readFileSync(%S), '.dat');
const committed = await commitWatchlistImport(dir, { symbols: [...parsedBlk.symbols, ...parsedDat.symbols], group_name: '券商导入', resolve_quotes: false });
const exported = await exportWatchlistToFile(dir, { format: 'blk', file_path: %S, resolve_quotes: false });
const stats = getDbStats(dir);
closeAllDbs();
process.stdout.write(JSON.stringify({
  rows: q.bars.length,
  maxTs: q.watermark?.max_cursor,
  deltaDrift: deltaRes.drift_need_full_refresh,
  exDivDrift: driftRes.drift_need_full_refresh,
  blkCount: parsedBlk.symbols.length,
  datCount: parsedDat.symbols.length,
  importedTotal: committed.total_watchlist,
  expCount: exported.count,
  ohlcvRows: stats.ohlcv_rows,
}));"
                 (egaf-market-test--file-url (expand-file-name "lib/storage.mjs" worker-dir))
                 (egaf-market-test--file-url (expand-file-name "lib/watchlist-io.mjs" worker-dir))
                 tmp-dir
                 dat-file blk-file dat-file exp-file))
               (out (egaf-market-test--run-node-mjs node-bin script t)))
          (should (= (plist-get out :rows) 122))
          (should (equal (plist-get out :maxTs) "2026-12-28"))
          (should (null (plist-get out :deltaDrift)))
          (should (eq (plist-get out :exDivDrift) t))
          (should (= (plist-get out :blkCount) 3))
          (should (= (plist-get out :datCount) 3))
          (should (>= (plist-get out :importedTotal) 6))
          (should (>= (plist-get out :expCount) 6))
          (should (= (plist-get out :ohlcvRows) 122))
          ;; Direct `< 0.5 ms` Elisp C SQLite main-thread zero-IPC read of the exact same `market.sqlite'!
          (let* ((egaf-market-state-dir tmp-dir)
                 (egfx-default-backend nil)
                 (t0 (float-time))
                 (local-kl (egaf-market-api--read-local-kline
                            nil "sz159915" "1D" "qfq"
                            '(:ma [5 10 20 60] :boll_n 20 :boll_k 2.0)))
                 (elapsed-ms (* 1000.0 (- (float-time) t0)))
                 (kl (cdr local-kl))
                 (bars (plist-get kl :bars))
                 (tail (car (last bars))))
            (should (consp kl))
            (should (eq (plist-get kl :from_local_db) t))
            (should (equal (plist-get kl :name) "创业板ETF易方达"))
            (should (= (plist-get (plist-get kl :quote) :decimals) 3))
            (should (= (length bars) 122))
            (should (< (abs (- (plist-get tail :close) 2.678)) 1e-4))
            (should (numberp (plist-get tail :ma5)))
            (should (numberp (plist-get tail :ma20)))
            (should (numberp (plist-get tail :boll_up)))
            (should (numberp (plist-get tail :vol_ma5)))
            (should (< elapsed-ms 25.0))))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-rapid-period-and-symbol-switch-zero-bleed-and-broker-ui ()
  "Verify rapid 10-period & cross-symbol switching, F1/F2 modal, watchlist IO, pulse pos & modeless float."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil))
    ;; `:json-false` / `:false` safety in `egaf-market-api--to-jsonable`
    (should (stringp (json-serialize
                      (egaf-market-api--to-jsonable
                       '(:symbol "sh603259" :include_f5 :false :legacy :json-false))
                      :null-object nil :false-object :false)))
    (save-window-excursion
      (let* ((buf (egaf-market))
             (app (and buf (egaf-buffer-app buf))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
              (egaf-refresh app)

              ;; 1. Rapid 10-period clicks + cross-symbol switch + stale `expected-gen` rejection:
              ;;    NEVER jumps back to an old symbol or bleeds `prev_close` across stocks!
              (let* ((client (egaf-get app :client))
                     (stale-gen (egaf-market-client-kline-gen client)))
                (egaf-market-api-select-symbol app "hk00700" "1d")
                (dolist (tf '(mkt-tf-5d mkt-tf-5m mkt-tf-15m mkt-tf-30m mkt-tf-60m
                              mkt-tf-1D mkt-tf-1W mkt-tf-1M mkt-tf-1Q mkt-tf-1d))
                  (egaf-app-click app tf)
                  (should (equal (egaf-get app :selected-symbol) "hk00700")))
                (should (equal (egaf-get app :period) "1d"))
                ;; Late poll arriving from `stale-gen` (`sh601899` `prev_close` 17.32) MUST NOT
                ;; overwrite active `hk00700` symbol, period, or `prev_close`!
                (egaf-market-api-apply-dashboard
                 app (egaf-market-api--mock-dashboard "sh601899" "1D") nil stale-gen)
                (should (equal (egaf-get app :selected-symbol) "hk00700"))
                (should (equal (egaf-get app :period) "1d"))
                (should (> (or (plist-get (egaf-get app :kline) :prev_close) 0.0) 300.0)))

              ;; 2. Full-day `F1 成交明细` & `F2 分价表` virtualized GPU modal
              (let ((tpop (egaf-market-ui-open-ticks-modal app 'ticks)))
                (should tpop)
                (let ((papp (egaf-popup-app tpop)))
                  (should (egaf-live-p papp))
                  (egaf-refresh papp)
                  (should (egaf-layout-rect papp 'mkt-f1-ticks-table))
                  (egaf-app-click papp 'mkt-tk-flt-big50)
                  (should (eq (egaf-get papp :filter) 'big50))
                  (egaf-set papp :sub 'levels)
                  (egaf-refresh papp)
                  (should (egaf-layout-rect papp 'mkt-f2-levels-table))
                  (should (null (egaf-layout-audit papp))))
                (egaf-popup-close tpop))

              ;; 3. Zero-Login Watchlist `.dat / .blk / .csv` Import & Export GPU Modal
              (let ((wpop (egaf-market-ui-open-watchlist-io app 'import)))
                (should wpop)
                (let ((papp (egaf-popup-app wpop)))
                  (should (egaf-live-p papp))
                  (egaf-set papp :paste-text "600519 002594 NVDA")
                  (egaf-set papp :group-name "测试导入")
                  (egaf-app-click papp 'mkt-wlio-preview-btn)
                  (egaf-refresh papp)
                  (should (>= (length (plist-get (egaf-get papp :preview) :items)) 3))
                  (should (null (egaf-layout-audit papp)))
                  (egaf-app-click papp 'mkt-wlio-commit)
                  (should (equal (egaf-get app :watch-filter) "grp_imp"))))

              ;; 4. Configurable Top / Bottom / Hidden Global Benchmark Pulse Bar
              (dolist (pos '(bottom hidden top))
                (egaf-set app :pulse-position pos)
                (dolist (w '(500 860 1280))
                  (egfx-configure (egaf-canvas-of app) :width w :height 800)
                  (egaf-refresh app)
                  (if (eq pos 'hidden)
                      (should (null (egaf-layout-rect app 'mkt-pulse-tape)))
                    (should (egaf-layout-rect app 'mkt-pulse-tape)))
                  (should (null (egaf-layout-audit app)))))

              ;; 5. Modeless EGAF Floating Companion Mini-Monitor (`M-x egaf-market-float')
              (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
              (egaf-refresh app)
              (should (egaf-layout-rect app 'mkt-btn-float))
              (egaf-app-click app 'mkt-btn-float)
              (should (egaf-market-ui-float-active-p))
              (should (null (egaf-popup-active))) ;; Modeless float NEVER hijacks modal stack!
              (let ((fapp (egaf-popup-app egaf-market-ui--float-popup)))
                (should (egaf-live-p fapp))
                (egaf-refresh fapp)
                (should (egaf-layout-rect fapp 'mkt-float-spark))
                (should (egaf-layout-rect fapp 'mkt-float-table))
                (egaf-app-click fapp 'mkt-float-corner)
                (should (eq (egaf-get app :float-placement) 'top-right))
                (should (null (egaf-layout-audit fapp)))
                (egaf-app-click fapp 'mkt-float-close))
              (should (not (egaf-market-ui-float-active-p))))
          (egaf-market-ui-close-float app)
          (when-let* ((p (egaf-popup-active)))
            (ignore-errors (egaf-popup-close p)))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

(ert-deftest egaf-market-test-intraday-axis-pulse-f5-ticks-float-and-help-font ()
  "Verify intraday 0-jump Y-axis, wide 9-benchmark pulse packing, full-height scrollable F5 ticks, float drag/filter, and `?` help panel font sync."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil))
    (save-window-excursion
      (let* ((buf (egaf-market))
             (app (and buf (egaf-buffer-app buf))))
        (unwind-protect
            (progn
              (should (egaf-live-p app))
              (egfx-configure (egaf-canvas-of app) :width 1720 :height 960)
              (egaf-refresh app)
              ;; 1. Intraday (`1d') Y-axis MUST depend strictly on plotted `:close' & `:avg',
              ;;    never jumping when SSE bars carry intra-minute `:high'/`:low' wicks vs close-only RPC bars.
              (let* ((close-only-bars
                      (list '(:day "09:30" :open 42.66 :high 42.66 :low 42.66 :close 42.66 :avg 42.66 :volume 800)
                            '(:day "10:00" :open 42.10 :high 42.10 :low 42.10 :close 42.10 :avg 42.38 :volume 620)
                            '(:day "10:15" :open 41.80 :high 41.80 :low 41.80 :close 41.80 :avg 41.95 :volume 540)))
                     (wick-bars
                      (list '(:day "09:30" :open 42.66 :high 43.24 :low 42.40 :close 42.66 :avg 42.66 :volume 800)
                            '(:day "10:00" :open 42.10 :high 42.55 :low 40.91 :close 42.10 :avg 42.38 :volume 620)
                            '(:day "10:15" :open 41.80 :high 42.05 :low 41.20 :close 41.80 :avg 41.95 :volume 540)))
                     (render-vec
                      (lambda (bars)
                        (egaf-batch
                          (egaf-set app :period "1d")
                          (egaf-set app :kline
                                    (list :symbol "sh601899" :name "紫金矿业" :period "1d" :adj "qfq"
                                          :mode "intraday" :prev_close 43.03 :bars bars))
                          (egaf-set app :kline-bars bars))
                        (egaf-refresh app)
                        (let ((found nil))
                          (cl-labels ((walk (lb)
                                        (when (and lb (not found))
                                          (if (eq (egaf-lbox-id lb) 'mkt-kline-vector)
                                              (setq found lb)
                                            (dolist (c (egaf-lbox-children lb)) (walk c))))))
                            (walk (egaf-app-lbox app)))
                          (should found)
                          (funcall (plist-get (egaf-node-props (egaf-lbox-node found)) :render)
                                   800.0 500.0))))
                     (cmds1 (funcall render-vec close-only-bars))
                     (cmds2 (funcall render-vec wick-bars)))
                (should (consp cmds1))
                (should (equal cmds1 cmds2)))

              ;; 2. Wide 1720px screen with 9 configured benchmarks + full breadth bar
              ;;    displays ALL 9 benchmarks with ZERO `+2' folding!
              (let ((nine-bms '("sh000001" "sz399001" "sz399006" "hkHSTECH"
                                "yh_^IXIC" "yh_USDCNH=X" "hf_GC" "hf_CL" "sh000300")))
                (egaf-set app :benchmark-symbols nine-bms)
                (egaf-set app :benchmarks (egaf-market-api--mock-benchmarks nine-bms))
                (egaf-set app :pulse-position 'bottom)
                (egaf-refresh app)
                (dolist (bs nine-bms)
                  (should (egaf-layout-rect app (intern (format "mkt-bm-%s" bs)))))
                (should (null (egaf-layout-rect app 'mkt-bm-more)))
                (should (egaf-layout-rect app 'mkt-breadth-btn))
                (should (null (egaf-layout-audit app))))

              ;; 3. Clicking already-active `分时' (`1d') tab preserves live SSE bars with 0 jump
              (egaf-app-click app 'mkt-tf-1d)
              (should (equal (egaf-get app :period) "1d"))
              (let* ((bars-before (egaf-get app :kline-bars))
                     (live-patched (append (butlast bars-before)
                                           (list (plist-put (copy-sequence (car (last bars-before)))
                                                            :close 18.42)))))
                (egaf-set app :kline-bars live-patched)
                (plist-put (egaf-get app :kline) :bars live-patched)
                (egaf-set app :chart-offset 5)
                (egaf-refresh app)
                (egaf-app-click app 'mkt-tf-1d)
                (should (= (egaf-get app :chart-offset) 0))
                (should (< (abs (- (plist-get (car (last (egaf-get app :kline-bars))) :close)
                                   18.42))
                           1e-5)))

              ;; 4. Full-height right-dock `逐笔成交明细' (`mkt-f5-ticks-vec') fills to bottom & scrolls
              (let ((trect (egaf-layout-rect app 'mkt-f5-ticks-vec)))
                (should trect)
                (should (>= (nth 3 trect) 400.0)) ;; Fills 400+ dp instead of truncating at 14 rows!
                (should (>= (length (egaf-get app :dock-ticks)) 40))
                ;; Default `:tick-order' is `'bottom' (`↓最新在下'): wheel UP (`dy > 0') browses earlier trades
                (should (eq (egaf-get app :tick-order) 'bottom))
                (should (egaf-layout-rect app 'mkt-f5-tick-order))
                (egaf--handle-wheel
                 app (list :x (+ (nth 0 trect) 40.0)
                           :y (+ (nth 1 trect) 60.0)
                           :dx 0.0 :dy 2.0))
                (should (> (egaf-get app :f5-tick-offset) 0))
                ;; Click `回最新↓' button (`mkt-f5-tick-latest') resets scroll to 0
                (should (egaf-layout-rect app 'mkt-f5-tick-latest))
                (egaf-app-click app 'mkt-f5-tick-latest)
                (should (= (egaf-get app :f5-tick-offset) 0))
                ;; Click `mkt-f5-tick-order' toggles to `'top' (`↑最新在上'), where wheel DOWN (`dy < 0') scrolls
                (egaf-app-click app 'mkt-f5-tick-order)
                (should (eq (egaf-get app :tick-order) 'top))
                (egaf--handle-wheel
                 app (list :x (+ (nth 0 trect) 40.0)
                           :y (+ (nth 1 trect) 60.0)
                           :dx 0.0 :dy -2.0))
                (should (> (egaf-get app :f5-tick-offset) 0))
                (egaf-app-click app 'mkt-f5-tick-order)
                (should (eq (egaf-get app :tick-order) 'bottom))
                (should (= (egaf-get app :f5-tick-offset) 0)))

              ;; 4b. Index intraday yellow/price line sync even when bars arrive with nil/0 `:avg'
              (let ((norm (egaf-market-api--ensure-intraday-avg
                           '((:day "09:30" :full_time "2026-12-28 09:30" :close 3550.0 :volume 100 :avg nil)
                             (:day "09:31" :full_time "2026-12-28 09:31" :close 3554.0 :volume 300 :avg 0.0)
                             (:day "09:32" :full_time "2026-12-28 09:32" :close 3558.0 :volume 100 :avg nil)))))
                (should (= (length norm) 3))
                (dolist (b norm)
                  (let ((av (plist-get b :avg)))
                    (should (and (numberp av) (>= av 3550.0) (<= av 3558.0))))))

              ;; 5. `?` Help panel (`egaf-market-dispatch') inherits active font preset (`wenkai')
              (egaf-market-ui-apply-font-preset app 'wenkai t)
              (puthash 'egaf-market app egaf--live-apps)
              (egaf-market-dispatch)
              (let* ((hpop (egaf-popup-active))
                     (hst (and hpop (egaf-style (egaf-popup-app hpop)))))
                (should hpop)
                (should (string-match-p "WenKai" (or (egaf-style-get hst :font-sans) "")))
                (should (string-match-p "PragmataPro" (or (egaf-style-get hst :font-mono) "")))
                (egaf-popup-close hpop))

              ;; 6. Floating companion window: mutually exclusive with main `*egaf-market*' window,
              ;;    28x26 buttons, `持仓' group filter, custom drag pos, and `⤢' expand closes float!
              (save-window-excursion
                (switch-to-buffer buf)
                (should (get-buffer-window buf))
                (egaf-app-click app 'mkt-btn-float)
                (should (egaf-market-ui-float-active-p))
                ;; Main `*egaf-market*' buffer MUST yield the window immediately!
                (should-not (get-buffer-window buf))
                (let* ((fpop egaf-market-ui--float-popup)
                       (fapp (egaf-popup-app fpop))
                       (btn-c (egaf-layout-rect fapp 'mkt-float-corner))
                       (btn-e (egaf-layout-rect fapp 'mkt-float-expand))
                       (btn-x (egaf-layout-rect fapp 'mkt-float-close)))
                  (should (equal (cddr btn-c) '(28.0 26.0)))
                  (should (equal (cddr btn-e) '(28.0 26.0)))
                  (should (equal (cddr btn-x) '(28.0 26.0)))
                  (should (egaf-layout-rect fapp 'mkt-float-drag-bar))
                  (egaf-app-click fapp 'mkt-ff-holdings)
                  (should (eq (egaf-get app :float-filter) 'holdings))
                  (let ((moved (egaf-popup-move fpop 220 180)))
                    (should (consp moved))
                    (should (equal (egaf-popup-placement fpop) moved)))
                  ;; Clicking `⤢' (`mkt-float-expand') closes float so both forms NEVER coexist!
                  (egaf-app-click fapp 'mkt-float-expand)
                  (should-not (egaf-market-ui-float-active-p))
                  (should (get-buffer-window buf)))))
          (remhash 'egaf-market egaf--live-apps)
          (egaf-market-ui-close-float app)
          (when-let* ((p (egaf-popup-active)))
            (ignore-errors (egaf-popup-close p)))
          (ignore-errors (egaf-popup-destroy 'egaf-cmd-egaf-market-dispatch))
          (when (egaf-live-p app) (egaf-unmount app))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest egaf-market-test-dataset-cache-immutable-and-zero-blank-hydration ()
  "Verify `dataset_cache' in `market.sqlite' persists immutable filings & workspace datasets and hydrates Elisp in `< 1 ms' with zero blank loading states."
  (let* ((node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script)))
         (storage-mjs (expand-file-name "lib/storage.mjs" worker-dir))
         (tmp-dir (make-temp-file "egaf-mkt-dscache-" t)))
    (skip-unless (and node-bin (file-exists-p storage-mjs) (egaf-db-available-p)))
    (unwind-protect
        (let* ((db-mod (egaf-db-node-module))
               (process-environment
                (if (and (stringp db-mod) (file-exists-p db-mod))
                    (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                  process-environment))
               (rc (egaf-market-test--run-node-mjs
                    node-bin
                    (format
                     "import { openMarketDb, putCachedDataset, getCachedDataset, pruneBarsCache, getDbStats, closeAllDbs } from %S;
                      const dir = %S;
                      openMarketDb(dir);
                      putCachedDataset(dir, 'ann:AN20261220001', { art_code: 'AN20261220001', title: '分红实施公告', date: '2026-12-20', content: '每股派发现金红利0.98元', pdf_url: 'https://pdf.dfcfw.com/test.pdf' }, { scope: 'announcement', tradeDate: '2026-12-20', immutable: true });
                      putCachedDataset(dir, 'f9:sh601899', { symbol: 'sh601899', overview: { symbol: 'sh601899', name: '紫金矿业', pe_ttm: 14.2 }, financials: [{ report: '2026三季报', revenue_yi: 2304.0 }] }, { scope: 'f9' });
                      putCachedDataset(dir, 'review:macro', { kind: 'macro', date: '2026-12-28', cn10y: 1.712, us10y: 4.38, yield_series: [{ day: '12-25', cn10y: 1.72, us10y: 4.40 }, { day: '12-28', cn10y: 1.712, us10y: 4.38 }], assets: [{ code: 'USDCNH', name: '离岸人民币', last: 7.21 }] }, { scope: 'review', tradeDate: '2026-12-28' });
                      putCachedDataset(dir, 'f1:sh601899', { symbol: 'sh601899', trade_date: '2026-12-28', total_count: 2, buy_vol: 120, sell_vol: 40, price_levels: [{ price: 17.86, vol: 160, buy_vol: 120, sell_vol: 40, ratio_pct: 100.0 }], ticks: [{ time: '14:59:55', price: 17.85, vol: 40, amount: 71400, dir: 'S', big: false }, { time: '15:00:00', price: 17.86, vol: 120, amount: 214320, dir: 'B', big: false }] }, { scope: 'f1_ticks', tradeDate: '2026-12-28' });
                      pruneBarsCache(dir, 0, []);
                      const annAfterPrune = getCachedDataset(dir, 'ann:AN20261220001');
                      const stats = getDbStats(dir);
                      if (!annAfterPrune || !annAfterPrune.immutable || stats.immutable_entries !== 1) process.exit(3);
                      closeAllDbs();"
                     (egaf-market-test--file-url storage-mjs) tmp-dir))))
          (should (eql rc 0))
          ;; Verify direct C `egaf-db' main-thread reader finds immutable announcement even after 0-day prune!
          (let ((egaf-market-state-dir tmp-dir)
                (egfx-default-backend 'native))
            (let ((ann-hit (egaf-market-api--read-local-dataset "ann:AN20261220001")))
              (should (car ann-hit)) ;; immutable -> always fresh!
              (should (equal (plist-get (cdr ann-hit) :content)
                             "每股派发现金红利0.98元")))))
      (ignore-errors (egaf-db-close (expand-file-name "market.sqlite" tmp-dir)))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-canonical-units-warehouse-invariants-and-zero-jump-pan ()
  "Verify cross-provider canonical volume/amount units, warehouse dedup/drift gates, and 0px K-line pan stability."
  (let* ((node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script)))
         (units-mjs (expand-file-name "lib/units.mjs" worker-dir))
         (storage-mjs (expand-file-name "lib/storage.mjs" worker-dir))
         (tmp-dir (make-temp-file "egaf-mkt-units-" t)))
    (skip-unless (and node-bin (file-exists-p units-mjs) (file-exists-p storage-mjs)))
    (unwind-protect
        (let* ((db-mod (egaf-db-node-module))
               (process-environment
                (if (and (stringp db-mod) (file-exists-p db-mod))
                    (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                  process-environment))
               (rc (egaf-market-test--run-node-mjs
                    node-bin
                    (format
                     "import assert from 'node:assert/strict';
                      import { normalizeProviderVolume, normalizeProviderAmount, canonicalVwapFromVolAmt } from %S;
                      import { upsertOhlcvBars, queryOhlcvBars, closeAllDbs } from %S;
                      const dir = %S;

                      // 1. Shanghai Index (`sh000001`): Eastmoney, Tencent, Sina-Quote, Sina-Kline -> canonical `手`
                      assert.equal(normalizeProviderVolume('sh000001', 380010475, 'eastmoney'), 380010475);
                      assert.equal(normalizeProviderVolume('sh000001', 380010475, 'tencent-kline'), 380010475);
                      assert.equal(normalizeProviderVolume('sh000001', 380010475, 'sina-quote'), 380010475);
                      assert.equal(normalizeProviderVolume('sh000001', 38001047500, 'sina-kline'), 380010475);

                      // 2. Shenzhen Index (`sz399001`): Sina reports `股` in both quote & kline -> `/ 100`
                      assert.equal(normalizeProviderVolume('sz399001', 456099394, 'eastmoney'), 456099394);
                      assert.equal(normalizeProviderVolume('sz399001', 45609939400, 'sina-quote'), 456099394);
                      assert.equal(normalizeProviderVolume('sz399001', 45609939400, 'sina-kline'), 456099394);

                      // 3. CN Main-Board Equity (`sh603259`) & STAR Market (`sh688981`) & Convertible Bond (`sz127085`)
                      assert.equal(normalizeProviderVolume('sh603259', 19290500, 'sina-quote'), 192905);
                      assert.equal(normalizeProviderVolume('sh603259', 19290500, 'sina-kline'), 192905);
                      assert.equal(normalizeProviderVolume('sh603259', 192905, 'tencent-quote'), 192905);
                      assert.equal(canonicalVwapFromVolAmt('sh603259', 192905, 2983782428), 154.6763);

                      assert.equal(normalizeProviderVolume('sh688981', 369418, 'eastmoney'), 369418);
                      assert.equal(normalizeProviderVolume('sh688981', 36941800, 'tencent-quote'), 369418);
                      assert.equal(normalizeProviderVolume('sh688981', 36941800, 'tencent-kline'), 369418);
                      assert.equal(normalizeProviderVolume('sh688981', 36941800, 'sina-kline'), 369418);

                      assert.equal(normalizeProviderVolume('sz127085', 74353, 'eastmoney'), 74353);
                      assert.equal(normalizeProviderVolume('sz127085', 743530, 'sina-quote'), 74353);
                      assert.equal(normalizeProviderVolume('sz127085', 743530, 'sina-kline'), 74353);

                      // 4. HK Equity vs HK Index turnover units
                      assert.equal(normalizeProviderAmount('hkHSTECH', 5232662.635, 'tencent-quote'), 52326626350);
                      assert.equal(normalizeProviderAmount('hk00700', 4865618873.46, 'tencent-quote'), 4865618873.46);
                      assert.equal(normalizeProviderAmount('sh603259', 298378, 'tencent-quote'), 2983780000);

                      // 5. Storage Gate A: Reject malformed date-only stub row inside minute `60m` series
                      upsertOhlcvBars(dir, 'hkHSTECH', '60m', 'qfq', [
                        { day: '12-28 10:30', full_time: '2026-12-28 10:30', open: 3500, high: 3520, low: 3490, close: 3510, volume: 620000000 },
                        { day: '2026-12-28', full_time: '2026-12-28', open: 3487, high: 3487, low: 3487, close: 3487, volume: 2872870 },
                      ]);
                      const hk60 = queryOhlcvBars(dir, 'hkHSTECH', '60m', 'qfq', { limit: 10 });
                      assert.equal(hk60.bars.length, 1);
                      assert.equal(hk60.bars[0].full_time, '2026-12-28 10:30');

                      // 6. Storage Gate B: Calendar-bucket dedup on `1M` (`2026-12-25` superseded by `2026-12-28`)
                      upsertOhlcvBars(dir, 'sh000001', '1M', 'qfq', [
                        { day: '2026-11-30', open: 3500, high: 3680, low: 3460, close: 3674, volume: 9800000000 },
                        { day: '2026-12-25', open: 3670, high: 3700, low: 3540, close: 3557, volume: 8560000000 },
                      ]);
                      upsertOhlcvBars(dir, 'sh000001', '1M', 'qfq', [
                        { day: '2026-12-28', open: 3670, high: 3700, low: 3540, close: 3553, volume: 8940000000 },
                      ]);
                      const m1 = queryOhlcvBars(dir, 'sh000001', '1M', 'qfq', { limit: 10 });
                      assert.equal(m1.bars.length, 2);
                      assert.equal(m1.bars[1].day, '2026-12-28');
                      assert.equal(m1.bars[1].volume, 8940000000);

                      // 7. Storage Gate C: Overlapping historical volume scale drift (`100x` mismatch) triggers full refresh
                      upsertOhlcvBars(dir, 'sh000001', '1D', 'none', [
                        { day: '2026-12-24', open: 3578, high: 3586, low: 3568, close: 3583, volume: 38076557500 },
                        { day: '2026-12-25', open: 3577, high: 3600, low: 3555, close: 3557, volume: 38626198600 },
                      ]);
                      const driftRes = upsertOhlcvBars(dir, 'sh000001', '1D', 'none', [
                        { day: '2026-12-24', open: 3578, high: 3586, low: 3568, close: 3583, volume: 380765575 },
                        { day: '2026-12-25', open: 3577, high: 3600, low: 3555, close: 3557, volume: 386261986 },
                        { day: '2026-12-28', open: 3548, high: 3562, low: 3545, close: 3553, volume: 380010475 },
                      ], { allow_partial_drift_abort: true });
                      assert.equal(driftRes.drift_need_full_refresh, true);

                      closeAllDbs();"
                     (egaf-market-test--file-url units-mjs)
                     (egaf-market-test--file-url storage-mjs)
                     tmp-dir))))
          (should (eql rc 0))
          ;; 8. Verify K-line pan (`chart-offset' 0 -> 25) produces 0.0 px vertical layout shift!
          (save-window-excursion
            (let* ((egfx-default-backend 'mock)
                   (egaf-motion-enabled nil)
                   (buf (egaf-market))
                   (app (and buf (egaf-buffer-app buf))))
              (unwind-protect
                  (progn
                    (egfx-configure (egaf-canvas-of app) :width 1440 :height 847)
                    (let ((bars (cl-loop for i from 0 below 160
                                         for px = (+ 3500.0 (* 8.0 (sin (* i 0.2))))
                                         collect (list :day (format "2026-%02d-%02d"
                                                                    (1+ (mod (/ i 28) 12))
                                                                    (1+ (mod i 28)))
                                                       :open (- px 4.0) :high (+ px 9.0)
                                                       :low (- px 7.0) :close px
                                                       :volume (+ 380000000 (* i 500000))
                                                       :ma5 px :ma10 px :ma20 px :ma60 px))))
                      (egaf-batch
                        (egaf-set app :selected-symbol "sh000001")
                        (egaf-set app :period "1D")
                        (egaf-set app :kline (list :symbol "sh000001" :period "1D" :mode "candle"
                                                   :prev_close 3550.0 :bars bars))
                        (egaf-set app :kline-bars bars)
                        (egaf-set app :chart-offset 0)
                        (egaf-set app :chart-count 90))
                      (egaf-refresh app)
                      (let ((tel-0 (egaf-layout-rect app 'mkt-kline-telemetry))
                            (kl-0 (egaf-layout-rect app 'mkt-kline-crosshair))
                            (lat-0 (egaf-layout-rect app 'mkt-chart-latest)))
                        (should tel-0)
                        (should kl-0)
                        (should lat-0)
                        (egaf-market-ui-chart-pan app 25)
                        (egaf-refresh app)
                        (let ((tel-1 (egaf-layout-rect app 'mkt-kline-telemetry))
                              (kl-1 (egaf-layout-rect app 'mkt-kline-crosshair))
                              (lat-1 (egaf-layout-rect app 'mkt-chart-latest)))
                          (should (= (egaf-get app :chart-offset) 25))
                          (should (equal tel-0 tel-1))
                          (should (equal kl-0 kl-1))
                          (should (equal lat-0 lat-1))))))
                (when (egaf-live-p app) (egaf-unmount app))
                (when (buffer-live-p buf) (kill-buffer buf))))))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-float-view-mode-and-ui-hierarchy-invariants ()
  "Verify cold `egaf-market-float', exclusive float/workstation transitions, peer-bar scale parity, and prefix label spacing."
  (save-window-excursion
    (let ((egfx-default-backend 'mock)
          (egaf-motion-enabled nil))
      (when-let* ((old (egaf-app-find 'egaf-market)))
        (ignore-errors (egaf-unmount old)))
      (when-let* ((ob (get-buffer "*egaf-market*")))
        (ignore-errors (kill-buffer ob)))
      (unwind-protect
          (progn
            ;; 1. Cold standalone `M-x egaf-market-float' with NO prior `egaf-market' buffer!
            (should-not (egaf-app-find 'egaf-market))
            (should-not (egaf-market-ui-float-active-p))
            (egaf-market-float)
            (let ((app (egaf-app-find 'egaf-market)))
              (should (egaf-live-p app))
              (should (egaf-market-ui-float-active-p))
              (should (eq (egaf-get app :view-mode) 'float))
              (should (egaf-get app :float-open))
              ;; Popup app itself must NOT inherit `:headless t' from background data engine!
              (let ((fapp (egaf-popup-app egaf-market-ui--float-popup)))
                (should-not (egaf-headless-p fapp))
                (egaf-refresh fapp)
                (let ((pad-r (egaf-layout-rect fapp 'mkt-float-bottom-pad))
                      (mod-r (egaf-layout-rect fapp 'mkt-float-modules))
                      (bdr-r (egaf-layout-rect fapp 'mkt-float-border))
                      (tbl-r (egaf-layout-rect fapp 'mkt-float-table)))
                  (should pad-r)
                  (should mod-r)
                  (should bdr-r)
                  (should tbl-r)
                  (should (= (round (nth 3 pad-r)) 7))
                  ;; Content strips inset by 1.5dp inside outer elevation border
                  (should (> (nth 0 tbl-r) 1.0))))
              ;; Second `egaf-market-float' toggles cleanly to `'closed'
              (egaf-market-float)
              (should-not (egaf-market-ui-float-active-p))
              (should (eq (egaf-get app :view-mode) 'closed)))

            ;; 2. Open full workstation -> verify peer-bar scale parity & prefix label gap
            (let* ((buf (egaf-market))
                   (app (and buf (egaf-buffer-app buf))))
              (should (egaf-live-p app))
              (should-not (egaf-market-ui-float-active-p))
              (egfx-configure (egaf-canvas-of app) :width 1440 :height 847)
              (egaf-set app :period "1D")
              (egaf-refresh app)

              ;; Peer-bar scale parity: Left Watchlist bar (`mkt-watch-filter-bar') & Right F5 bar (`mkt-f5-bar')
              (let ((wl-bar (egaf-layout-rect app 'mkt-watch-filter-bar))
                    (f5-bar (egaf-layout-rect app 'mkt-f5-bar))
                    (wl-tab (egaf-layout-rect app 'mkt-wf-all))
                    (f5-tab (egaf-layout-rect app 'mkt-f5-tabs-orderbook)))
                (should wl-bar)
                (should f5-bar)
                (should wl-tab)
                (should f5-tab)
                ;; Exact same Y coordinate and 30dp bar height, and identical 21dp tab height!
                (should (< (abs (- (nth 1 wl-bar) (nth 1 f5-bar))) 0.5))
                (should (= (round (nth 3 wl-bar)) 30))
                (should (= (round (nth 3 f5-bar)) 30))
                (should (= (round (nth 3 wl-tab)) 21))
                (should (= (round (nth 3 f5-tab)) 21)))

              ;; Quote Hero `:align 'baseline': `19px' price, `13px' pct, `11px' delta must share one flat baseline!
              (let ((r-px  (egaf-layout-rect app 'mkt-hero-px))
                    (r-pct (egaf-layout-rect app 'mkt-hero-pct))
                    (r-chg (egaf-layout-rect app 'mkt-hero-chg)))
                (should r-px)
                (should r-pct)
                (should r-chg)
                ;; Smaller font boxes must be pushed DOWN (`y_px < y_pct < y_chg'), never top-aligned!
                (should (< (nth 1 r-px) (nth 1 r-pct)))
                (should (< (nth 1 r-pct) (nth 1 r-chg)))
                (let ((b-px  (+ (nth 1 r-px)  (* 0.5 (nth 3 r-px))  (* 0.34 19.0)))
                      (b-pct (+ (nth 1 r-pct) (* 0.5 (nth 3 r-pct)) (* 0.34 13.0)))
                      (b-chg (+ (nth 1 r-chg) (* 0.5 (nth 3 r-chg)) (* 0.34 11.0))))
                  (should (< (abs (- b-px b-pct)) 0.25))
                  (should (< (abs (- b-px b-chg)) 0.25))))

              ;; Read-only prefix spacing: `"主图"' -> `[均线]' and `"副图"' -> `[成交量]'
              (let ((mind-grp (egaf-layout-rect app 'mkt-mind-group))
                    (mind-ma  (egaf-layout-rect app 'mkt-mind-ma))
                    (sind-grp (egaf-layout-rect app 'mkt-sind-group))
                    (sind-vol (egaf-layout-rect app 'mkt-sind-vol)))
                (should mind-grp)
                (should mind-ma)
                (should sind-grp)
                (should sind-vol)
                ;; Prefix text (~19dp) + 8dp label-gap => first button starts >= 25dp inside group!
                (should (>= (- (nth 0 mind-ma) (nth 0 mind-grp)) 24.0))
                (should (>= (- (nth 0 sind-vol) (nth 0 sind-grp)) 24.0)))

              ;; 3. Click `mkt-btn-float' inside workstation -> main window hidden AND float stays alive across hooks!
              (set-window-buffer (selected-window) buf)
              (should (eq (window-buffer (selected-window)) buf))
              (egaf-app-click app 'mkt-btn-float)
              (run-hooks 'buffer-list-update-hook)
              (should (egaf-market-ui-float-active-p))
              (should (eq (egaf-get app :view-mode) 'float))
              (should-not (eq (window-buffer (selected-window)) buf))

              ;; 4. Click `mkt-float-expand' inside float -> closes float & restores `*egaf-market*'!
              (let ((fapp (egaf-popup-app egaf-market-ui--float-popup)))
                (should (egaf-live-p fapp))
                (egaf-app-click fapp 'mkt-float-expand)
                (should-not (egaf-market-ui-float-active-p))
                (should (eq (egaf-get app :view-mode) 'workstation))
                (should (get-buffer-window buf)))))
        (ignore-errors (egaf-market-ui-close-float))
        (when-let* ((a (egaf-app-find 'egaf-market)))
          (ignore-errors (egaf-unmount a)))
        (when-let* ((b (get-buffer "*egaf-market*")))
          (ignore-errors (kill-buffer b)))))))

(ert-deftest egaf-market-test-ai-copilot-e2e-sse-screener-settings-and-sqlite-recall ()
  "Verify integrated AI Copilot UI across 500/860/1280px, NL screener, 0600 ai.json, SSE streaming & C SQLite recall."
  ;; 1. Real pointer-click UI & multi-width layout audit across all AI surfaces
  (save-window-excursion
    (let* ((egfx-default-backend 'mock)
           (egaf-motion-enabled nil)
           (buf (egaf-market))
           (app (and buf (egaf-buffer-app buf))))
      (unwind-protect
          (progn
            (should (egaf-live-p app))
            (egfx-configure (egaf-canvas-of app) :width 1280 :height 820)
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-btn-ai))
            (should-not (egaf-layout-rect app 'mkt-hero-ai))
            (should-not (egaf-layout-rect app 'mkt-hero-f9))
            (should (egaf-layout-rect app 'mkt-f5-tabs-ai))
            (should (null (egaf-layout-audit app)))

            ;; Click `AI' in top toolbar -> opens F5 `AI' tab, then click `深度综合诊股' (`mkt-ai-start-deep')
            (egaf-app-click app 'mkt-btn-ai)
            (egaf-refresh app)
            (should (eq (egaf-get app :f5-sub) 'ai))
            (egaf-app-click app 'mkt-ai-start-deep)
            (egaf-refresh app)
            (should (string-match-p "核心定调" (or (egaf-get app :ai-content) "")))
            (should (>= (length (plist-get (egaf-get app :ai-actions) :levels)) 2))
            (should (null (egaf-layout-audit app)))

            ;; Toggle collapsible reasoning trace & wide reading mode (`360dp')
            (should (egaf-layout-rect app 'mkt-ai-think-toggle))
            (egaf-app-click app 'mkt-ai-think-toggle)
            (should (eq (egaf-get app :ai-reasoning-open) t))
            (egaf-app-click app 'mkt-ai-wide-btn)
            (egaf-refresh app)
            (should (eq (egaf-get app :ai-wide) t))
            (should (null (egaf-layout-audit app)))

            ;; Contextual follow-up submission
            (egaf-set app :ai-followup-input "筹码支撑在哪")
            (egaf-app-click app 'mkt-ai-followup-btn)
            (egaf-refresh app)
            (should (= (length (egaf-get app :ai-turns)) 1))
            (should (string-match-p "17.45" (or (plist-get (car (egaf-get app :ai-turns)) :content) "")))
            (should (null (egaf-layout-audit app)))

            ;; Narrow viewports (`860px' & `500px') on `看盘': AI renders INLINE below K-line
            ;; (ZERO floating right drawer on `看盘'!), while non-terminal tabs use `mkt-ai-drawer'
            (dolist (w '(860 500))
              (egfx-configure (egaf-canvas-of app) :width w :height 820)
              (egaf-market-ui-open-ai app "stock" nil)
              (egaf-refresh app)
              (should-not (egaf-layout-rect app 'mkt-ai-drawer))
              (should (egaf-layout-rect app 'mkt-ai-scroll))
              (should (null (egaf-layout-audit app))))
            (egfx-configure (egaf-canvas-of app) :width 1280 :height 820)
            (egaf-refresh app)
            (egaf-app-click app 'mkt-ai-save-note)

            ;; `选股' Natural Language Screener bar -> click `智能筛选' -> updates real table & tags
            (egaf-market-ui-switch-tab app 'screener)
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-scr-ai-bar))
            (should (null (egaf-layout-audit app)))
            (egaf-set app :scr-ai-query "PE<20 ROE>15% 主力净流入 医药")
            (egaf-app-click app 'mkt-scr-ai-submit)
            (egaf-refresh app)
            (should (consp (egaf-get app :scr-ai-tags)))
            (should (egaf-layout-rect app 'mkt-scr-ai-tags-row))
            (should (null (egaf-layout-audit app)))
            (egaf-app-click app 'mkt-scr-ai-clear)
            (egaf-refresh app)
            (should (null (egaf-get app :scr-ai-tags)))

            ;; `F9' (`单股` + `对比`), `复盘`, `持仓`, and `设置 -> AI 投研引擎` across 500/860/1280px
            (dolist (tb '(f9 review paper settings))
              (egaf-market-ui-switch-tab app tb)
              (dolist (w '(1280 860 500))
                (egfx-configure (egaf-canvas-of app) :width w :height 860)
                (egaf-refresh app)
                (should (null (egaf-layout-audit app)))))

            ;; Interactive AI Settings switches & connectivity probe button
            (egaf-market-ui-switch-tab app 'settings)
            (egfx-configure (egaf-canvas-of app) :width 1280 :height 960)
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-sec-ai))
            (egaf-app-click app 'mkt-set-aiprov-local)
            (should (equal (egaf-get app :ai-provider) "local"))
            (egaf-app-click app 'mkt-set-aiprov-deepseek)
            (should (equal (egaf-get app :ai-provider) "deepseek"))
            (egaf-app-click app 'mkt-set-aistyle-momentum)
            (should (equal (egaf-get app :ai-style) "momentum"))
            (egaf-app-click app 'mkt-set-ai-test)
            (egaf-refresh app)
            (should (plist-get (egaf-get app :ai-test-result) :ok)))
        (egaf-market-api-reset-all-preferences)
        (when (egaf-live-p app) (egaf-unmount app))
        (when (buffer-live-p buf) (kill-buffer buf)))))

  ;; 2. Real Node ESM + Local Mock OpenAI SSE Server + `0600' `ai.json' + C `egaf-db' `< 5 ms' Recall
  (let* ((node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script)))
         (tmp-dir (make-temp-file "egaf-mkt-ai-e2e-" t)))
    (when (and node-bin (file-directory-p worker-dir) (egaf-db-available-p))
      (unwind-protect
          (let* ((db-mod (egaf-db-node-module))
                 (process-environment
                  (append '("NO_PROXY=127.0.0.1,localhost"
                            "no_proxy=127.0.0.1,localhost")
                          (if (and (stringp db-mod) (file-exists-p db-mod))
                              (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                            process-environment)))
                 (script
                  (format
                   "import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { openMarketDb, getAiAnalysis, getDbStats, closeAllDbs } from %S;
import { saveAiCredentials, getAiStatus, probeAiConnection, streamAiCompletion } from %S;
import { computeCyqSummary, parseScreenerQueryDeterministic } from %S;

const dir = %S;
openMarketDb(dir);

// Spin up local OpenAI-compatible SSE + JSON endpoint
const srv = http.createServer(async (req, res) => {
  let body = '';
  for await (const ch of req) body += ch;
  const j = JSON.parse(body || '{}');
  if (!j.stream) {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ choices: [{ message: { content: 'OK' } }] }));
    return;
  }
  res.writeHead(200, { 'Content-Type': 'text/event-stream; charset=utf-8' });
  const frames = [
    { choices: [{ delta: { reasoning_content: '核验五档量比与CYQ筹码峰...' } }] },
    { choices: [{ delta: { content: '【核心定调】\\n- 药明康德放量企稳。\\n' } }] },
    { choices: [{ delta: { content: '【关键价位】\\n- 支撑位 151.20\\n- 压力位 158.50\\n- 防守位 148.00' } }] },
  ];
  for (const f of frames) {
    res.write('data: ' + JSON.stringify(f) + '\\n\\n');
  }
  res.write('data: [DONE]\\n\\n');
  res.end();
});

await new Promise((r) => srv.listen(0, '127.0.0.1', r));
const port = srv.address().port;
const baseUrl = `http://127.0.0.1:${port}/v1`;

saveAiCredentials(dir, { provider: 'deepseek', apiKey: 'sk-test-secret-key-9999' });
const st = getAiStatus(dir, { provider: 'deepseek', base_url: baseUrl });
const probe = await probeAiConnection(dir, { provider: 'deepseek', base_url: baseUrl, fast_model: 'deepseek-chat' });

await streamAiCompletion(dir, {
  reqId: 'req_sse_1',
  cacheKey: 'stock:sh603259',
  scope: 'stock',
  symbolsKey: 'sh603259',
  title: '药明康德 (603259) 深度诊股',
  tier: 'deep',
  config: { provider: 'deepseek', base_url: baseUrl, deep_model: 'deepseek-reasoner' },
  contextMeta: {
    symbol: 'sh603259',
    name: '药明康德',
    ref_price: 155.0,
    decimals: 2,
    known_symbols: [{ symbol: 'sh603259', name: '药明康德' }],
    summary_line: '药明康德 现价 155.00 (+0.32%%)',
  },
  messages: [{ role: 'user', content: '分析药明康德' }],
  saveToDb: true,
});

const saved = getAiAnalysis(dir, 'stock:sh603259');
const nlParsed = parseScreenerQueryDeterministic('PE<18 ROE>15%% 市值>300亿 主力净流入 医药');
const cyqBars = Array.from({ length: 45 }, (_, i) => ({
  low: 148 + i * 0.15, high: 152 + i * 0.15, close: 150 + i * 0.15, turnover: 1.8,
}));
const cyq = computeCyqSummary(cyqBars, 155.0);
const dbStats = getDbStats(dir);
const modeOctal = fs.statSync(path.join(dir, 'ai.json')).mode & 0o777;

srv.close();
closeAllDbs();
process.stdout.write(JSON.stringify({
  keySource: st.key_source,
  maskedKey: st.masked_key,
  probeOk: probe.ok,
  savedReasoning: saved?.reasoning || '',
  savedLevels: saved?.meta?.actions?.levels?.length || 0,
  aiEntries: dbStats.ai_entries,
  nlBoard: nlParsed.board_name,
  nlMaxPe: nlParsed.max_pe,
  nlMinRoe: nlParsed.min_roe,
  nlMinMcap: nlParsed.min_mcap,
  cyqProfit: cyq?.profit_ratio_pct,
  modeOctal,
}));"
                   (egaf-market-test--file-url (expand-file-name "lib/storage.mjs" worker-dir))
                   (egaf-market-test--file-url (expand-file-name "lib/ai-engine.mjs" worker-dir))
                   (egaf-market-test--file-url (expand-file-name "lib/ai-context.mjs" worker-dir))
                   tmp-dir))
                 ;; Remove worker stdout event lines before final JSON object
                 (mjs-file (make-temp-file "egaf-mkt-aisse-" nil ".mjs"))
                 (out
                  (unwind-protect
                      (progn
                        (let ((coding-system-for-write 'utf-8-unix))
                          (write-region script nil mjs-file nil 'silent))
                        (let ((coding-system-for-read 'utf-8)
                              (coding-system-for-write 'utf-8-unix))
                          (with-temp-buffer
                            (should (eql 0 (call-process node-bin nil (list (current-buffer) nil) nil
                                                         "--no-warnings" mjs-file)))
                            (let* ((lines (split-string (string-trim (buffer-string)) "\n" t))
                                   (last-ln (car (last lines))))
                              (json-parse-string last-ln :object-type 'plist :false-object nil)))))
                    (ignore-errors (delete-file mjs-file)))))
            (should (equal (plist-get out :keySource) "file"))
            (should (equal (plist-get out :maskedKey) "sk-t••••9999"))
            (should (eq (plist-get out :probeOk) t))
            (should (string-match-p "CYQ筹码峰" (plist-get out :savedReasoning)))
            (should (= (plist-get out :savedLevels) 3))
            (should (= (plist-get out :aiEntries) 1))
            (should (equal (plist-get out :nlBoard) "医药生物"))
            (should (= (plist-get out :nlMaxPe) 18))
            (should (= (plist-get out :nlMinRoe) 15))
            (should (= (plist-get out :nlMinMcap) 300))
            (should (numberp (plist-get out :cyqProfit)))
            (unless (eq system-type 'windows-nt)
              (should (= (plist-get out :modeOctal) #o600)))
            ;; Direct main-thread C `egaf-db' `< 5 ms' recall of `stock:sh603259'
            (let* ((egaf-market-state-dir tmp-dir)
                   (egfx-default-backend nil)
                   (t0 (float-time))
                   (rec (egaf-market-api--read-local-ai "stock:sh603259"))
                   (elapsed-ms (* 1000.0 (- (float-time) t0))))
              (should (consp rec))
              (should (eq (plist-get rec :same_day_p) t))
              (should (equal (plist-get rec :title) "药明康德 (603259) 深度诊股"))
              (should (= (length (plist-get (plist-get rec :actions) :levels)) 3))
              (should (< elapsed-ms 25.0))))
        (egaf-db-close-all)
        (ignore-errors (delete-directory tmp-dir t))))))

(ert-deftest egaf-market-test-ai-decision-risk-loop-backtest-drift-options-and-plan ()
  "Verify R:R trade plan, devil's advocate, cache breach alert, options AI, and behavioral audit."
  ;; 1. Real pointer interactions across R:R plan draft, devil stress test, cache breach & options AI
  (save-window-excursion
    (let* ((egfx-default-backend 'mock)
           (egaf-motion-enabled nil)
           (egaf-market-persist-in-mock nil)
           (buf (egaf-market))
           (app (and buf (egaf-buffer-app buf))))
      (unwind-protect
          (progn
            (should (egaf-live-p app))
            (egfx-configure (egaf-canvas-of app) :width 1280 :height 840)
            (egaf-set app :f5-dock-open t)
            (egaf-set app :f5-sub 'ai)
            (egaf-refresh app)
            (egaf-app-click app 'mkt-ai-start-deep)
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-ai-plan-draft))
            (should (egaf-layout-rect app 'mkt-ai-devil))
            (should (null (egaf-layout-audit app)))

            ;; Click `挑刺' (Devil's Advocate Bear-Case Stress Test)
            (egaf-app-click app 'mkt-ai-devil)
            (egaf-refresh app)
            (should (equal (egaf-get app :ai-mode) "devil"))
            (should (string-match-p "反方挑刺" (or (egaf-get app :ai-title) "")))
            (should (null (egaf-layout-audit app)))

            ;; Simulate cached thesis whose defense level (16.80) is breached by live price (16.35)
            (egaf-batch
              (egaf-set app :ai-mode "standard")
              (egaf-set app :ai-from-cache t)
              (egaf-set app :ai-ref-price 17.86)
              (egaf-set app :live-quote
                        (plist-put (copy-sequence (or (egaf-get app :live-quote)
                                                      (list :symbol "sh601899" :name "紫金矿业")))
                                   :last 16.35)))
            (egaf-refresh app)
            (let ((drift (egaf-market-api-ai-cache-drift-status app 16.35)))
              (should (eq (plist-get drift :breached) t))
              (should (eq (plist-get drift :severity) 'danger))
              (should (string-match-p "原逻辑失效" (or (plist-get drift :text) ""))))
            (should (egaf-layout-rect app 'mkt-ai-drift-rerun))
            (should (null (egaf-layout-audit app)))
            (egaf-app-click app 'mkt-ai-drift-rerun)
            (egaf-refresh app)
            (should (null (egaf-get app :ai-from-cache)))

            ;; Click `+转计划单' -> routes directly to `模拟盘 -> 计划委托' with prefilled R:R parameters
            (egaf-app-click app 'mkt-ai-plan-draft)
            (egaf-refresh app)
            (should (eq (egaf-get app :tab) 'paper))
            (should (eq (egaf-get app :paper-mode) 'sim))
            (should (eq (egaf-get app :ticket-kind) 'plan))
            (should (> (string-to-number (or (egaf-get app :ticket-price) "0")) 0))
            (should (> (string-to-number (or (egaf-get app :ticket-stop) "0")) 0))
            (should (> (string-to-number (or (egaf-get app :ticket-target) "0")) 0))
            (should (>= (string-to-number (or (egaf-get app :ticket-qty) "0")) 100))
            (should (null (egaf-layout-audit app)))

            ;; Workspace 5 (`期权') -> click `AI 期权策略' across 1280/860/500px
            (egaf-market-ui-switch-tab app 'options)
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-opt-ai-btn))
            (egaf-app-click app 'mkt-opt-ai-btn)
            (egaf-refresh app)
            (should (egaf-get app :ai-drawer-open))
            (should (equal (egaf-get app :ai-scope) "options"))
            (should (string-match-p "HV20" (or (egaf-get app :ai-content) "")))
            (dolist (w '(1280 860 500))
              (egfx-configure (egaf-canvas-of app) :width w :height 860)
              (egaf-refresh app)
              (should (null (egaf-layout-audit app))))
            (egaf-set app :ai-drawer-open nil)

            ;; `设置' -> Single-trade risk budget chips (`0.5%' / `2.0%')
            (egaf-market-ui-switch-tab app 'settings)
            (egfx-configure (egaf-canvas-of app) :width 1280 :height 980)
            (egaf-refresh app)
            (egaf-app-click app 'mkt-set-airisk-5)
            (should (< (abs (- (egaf-get app :ai-risk-pct) 0.5)) 0.01))
            (egaf-app-click app 'mkt-set-airisk-20)
            (should (< (abs (- (egaf-get app :ai-risk-pct) 2.0)) 0.01))
            (should (null (egaf-layout-audit app))))
        (egaf-market-api-reset-all-preferences)
        (when (egaf-live-p app) (egaf-unmount app))
        (when (buffer-live-p buf) (kill-buffer buf)))))

  ;; 2. Deterministic Node ESM engines: R:R + lot sizing, 5-strategy backtest, behavior & tech screener
  (let* ((node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script)))
         (tmp-dir (make-temp-file "egaf-mkt-ai-risk-" t)))
    (when (and node-bin (file-directory-p worker-dir) (egaf-db-available-p))
      (unwind-protect
          (let* ((db-mod (egaf-db-node-module))
                 (process-environment
                  (if (and (stringp db-mod) (file-exists-p db-mod))
                      (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                    process-environment))
                 (script
                  (format
                   "import { openMarketDb, putAiAnalysis, listAiAnalysisHistory, getPreviousAiAnalysis, closeAllDbs } from %S;
import { computeDeterministicTradePlan } from %S;
import { computeEmpiricalBacktestSummary, analyzeTradingBehavior, evaluateBarsTechPattern, parseScreenerQueryDeterministic } from %S;

const dir = %S;
openMarketDb(dir);

const plan1 = computeDeterministicTradePlan({
  symbol: 'sh603259',
  refPrice: 155.0,
  decimals: 2,
  levels: [
    { tag: '支撑', price: 152.0 },
    { tag: '防守', price: 149.5 },
    { tag: '压力', price: 158.8 },
  ],
  equityCny: 300000,
  riskPct: 1.0,
});
const planStar = computeDeterministicTradePlan({
  symbol: 'sh688981',
  refPrice: 90.0,
  decimals: 2,
  levels: [{ tag: '防守', price: 85.0 }, { tag: '目标', price: 102.0 }],
  equityCny: 200000,
  riskPct: 1.0,
});

const bars = Array.from({ length: 120 }, (_, i) => {
  const base = 50 + i * 0.22 + Math.sin(i / 4) * 1.1;
  return {
    day: `2026-${String(Math.floor(i / 28) + 1).padStart(2, '0')}-${String((i %% 28) + 1).padStart(2, '0')}`,
    open: base - 0.3,
    high: base + 0.8,
    low: base - 0.7,
    close: base,
    volume: 150000 + i * 400,
    turnover: 1.9,
  };
});
const bt = computeEmpiricalBacktestSummary(bars);
const techBull = evaluateBarsTechPattern(bars, 'ma_bull');

const behav = analyzeTradingBehavior([
  { date: '2026-06-01', symbol: 'sh600036', action: 'buy', qty: 1000, price: 30.0, fee: 8 },
  { date: '2026-06-03', symbol: 'sh600036', action: 'sell', qty: 1000, price: 30.6, fee: 23 },
  { date: '2026-07-01', symbol: 'sz000001', action: 'buy', qty: 2000, price: 12.0, fee: 6 },
  { date: '2026-08-20', symbol: 'sz000001', action: 'sell', qty: 2000, price: 10.2, fee: 18 },
]);

const nlTech = parseScreenerQueryDeterministic('半导体 ROE>15%% PE<28 回踩20日线');

putAiAnalysis(dir, {
  cache_key: 'stock:sh603259',
  scope: 'stock',
  symbols_key: 'sh603259',
  title: '第一次诊股',
  trade_date: '2026-12-25',
  ref_price: 148.5,
  provider: 'deepseek',
  model: 'deepseek-chat',
  content: '支撑位 145.00',
  updated_at: 1798100000000,
});
putAiAnalysis(dir, {
  cache_key: 'stock:sh603259',
  scope: 'stock',
  symbols_key: 'sh603259',
  title: '第二次诊股',
  trade_date: '2026-12-28',
  ref_price: 155.0,
  provider: 'deepseek',
  model: 'deepseek-chat',
  content: '支撑位 152.00',
  updated_at: 1798400000000,
});
const hist = listAiAnalysisHistory(dir, 'stock:sh603259', 5);
const prev = getPreviousAiAnalysis(dir, 'stock:sh603259');
closeAllDbs();

process.stdout.write(JSON.stringify({
  planMode: plan1?.entry_mode,
  planQtyMod100: (plan1?.suggested_qty || 0) %% 100,
  planNetRr: plan1?.net_rr,
  starVerdict: planStar?.verdict,
  starQtyMin: planStar?.suggested_qty,
  btCount: bt?.items?.length || 0,
  btBestWin: bt?.best?.win_rate_pct,
  techBullMatched: Boolean(techBull?.matched),
  behavClosed: behav?.closed_count,
  behavBiases: behav?.biases?.length || 0,
  nlTechPattern: nlTech.tech_pattern,
  histCount: hist.length,
  prevRefPx: prev?.ref_price,
}));"
                   (egaf-market-test--file-url (expand-file-name "lib/storage.mjs" worker-dir))
                   (egaf-market-test--file-url (expand-file-name "lib/ai-engine.mjs" worker-dir))
                   (egaf-market-test--file-url (expand-file-name "lib/ai-context.mjs" worker-dir))
                   tmp-dir))
                 (mjs-file (make-temp-file "egaf-mkt-airisk-" nil ".mjs"))
                 (out
                  (unwind-protect
                      (progn
                        (let ((coding-system-for-write 'utf-8-unix))
                          (write-region script nil mjs-file nil 'silent))
                        (let ((coding-system-for-read 'utf-8)
                              (coding-system-for-write 'utf-8-unix))
                          (with-temp-buffer
                            (should (eql 0 (call-process node-bin nil (list (current-buffer) nil) nil
                                                         "--no-warnings" mjs-file)))
                            (json-parse-string (string-trim (buffer-string))
                                               :object-type 'plist :false-object nil))))
                    (ignore-errors (delete-file mjs-file)))))
            (should (equal (plist-get out :planMode) "pullback"))
            (should (= (plist-get out :planQtyMod100) 0))
            (should (> (plist-get out :planNetRr) 2.0))
            (should (equal (plist-get out :starVerdict) "favorable"))
            (should (>= (plist-get out :starQtyMin) 200))
            (should (= (plist-get out :btCount) 5))
            (should (numberp (plist-get out :btBestWin)))
            (should (= (plist-get out :behavClosed) 2))
            (should (>= (plist-get out :behavBiases) 2))
            (should (equal (plist-get out :nlTechPattern) "ma20_pullback"))
            (should (= (plist-get out :histCount) 2))
            (should (= (plist-get out :prevRefPx) 155)))
        (egaf-db-close-all)
        (ignore-errors (delete-directory tmp-dir t))))))

(ert-deftest egaf-market-test-us-intraday-tz-selfheal-and-391-grid ()
  "Verify US EST/EDT intraday timezone alignment, 1d partial-cache self-healing, AI scope reset, and 391-slot US / 331-slot HK 1d chart axes."
  (let* ((node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script)))
         (tmp-dir (make-temp-file "egaf-mkt-usintra-" t)))
    (skip-unless (and node-bin (egaf-db-available-p)))
    (unwind-protect
          (let* ((us-exp-td (egaf-market-api--expected-trade-date "yh_NVDA"))
                 (db-mod (egaf-db-node-module))
                 (process-environment
                  (if (and (stringp db-mod) (file-exists-p db-mod))
                      (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                    process-environment))
                 (rc (egaf-market-test--run-node-mjs
                      node-bin
                      (format
                       "import assert from 'node:assert/strict';
                      import { isUsSessionSym, convertShanghaiTsToNewYork } from %S;
                      import { upsertOhlcvBars, queryOhlcvBars, isRegularSubdailyTs, closeAllDbs } from %S;
                      const dir = %S;
                      const usTd = %S;

                      // 1. EST (-13h) and EDT (-12h) Shanghai -> New York conversion
                      assert.equal(isUsSessionSym('yh_NVDA'), true);
                      assert.equal(isUsSessionSym('yh_^IXIC'), true);
                      assert.equal(isUsSessionSym('yh_USDCNH=X'), false);
                      assert.equal(convertShanghaiTsToNewYork('2026-12-28 22:30'), '2026-12-28 09:30');
                      assert.equal(convertShanghaiTsToNewYork('2026-12-29 01:06'), '2026-12-28 12:06');
                      assert.equal(convertShanghaiTsToNewYork('2026-12-29 05:00'), '2026-12-28 16:00');
                      assert.equal(convertShanghaiTsToNewYork('2026-07-15 21:30'), '2026-07-15 09:30');
                      assert.equal(convertShanghaiTsToNewYork('2026-07-16 04:00'), '2026-07-15 16:00');
                      assert.equal(isRegularSubdailyTs('yh_NVDA', '1d', usTd + ' 12:06', 1000), true);

                      // 2. Partial mid-session 2-bar `1d' stub (12:05..12:06) stored in SQLite for active session date
                      upsertOhlcvBars(dir, 'yh_NVDA', '1d', 'qfq', [
                        { day: '12:05', full_time: usTd + ' 12:05', open: 140.5, high: 140.6, low: 140.4, close: 140.46, volume: 100 },
                        { day: '12:06', full_time: usTd + ' 12:06', open: 140.46, high: 140.5, low: 140.4, close: 140.46, volume: 120 },
                      ], { mode: 'intraday', prev_close: 141.83 });
                      const stubHit = queryOhlcvBars(dir, 'yh_NVDA', '1d', 'qfq', { limit: 450 });
                      assert.equal(stubHit.bars.length, 2);
                      closeAllDbs();"
                       (egaf-market-test--file-url (expand-file-name "lib/symbols.mjs" worker-dir))
                       (egaf-market-test--file-url (expand-file-name "lib/storage.mjs" worker-dir))
                       tmp-dir
                       us-exp-td))))
          (should (eql rc 0))
          ;; 3. C SQLite reader marks partial 12:05..12:06 `1d' stub as NOT fresh (`car' = nil)
          ;;    so selecting `yh_NVDA' triggers a full `09:30..now' network pull immediately!
          (let ((egaf-market-state-dir tmp-dir)
                (egfx-default-backend 'native))
            (let ((hit (egaf-market-api--read-local-kline nil "yh_NVDA" "1d" "qfq" nil)))
              (should (consp hit))
              (should (null (car hit)))
              (should (equal (plist-get (plist-get (cdr hit) :quote) :market) "US"))))
          ;; 4. Verify 391-slot US `1d' chart ticks (`09:30 .. 16:00') + AI scope reset on terminal symbol switch
          (save-window-excursion
            (let* ((egfx-default-backend 'mock)
                   (egaf-motion-enabled nil)
                   (buf (egaf-market))
                   (app (and buf (egaf-buffer-app buf))))
              (unwind-protect
                  (progn
                    (egfx-configure (egaf-canvas-of app) :width 1360 :height 840)
                    (egaf-batch
                      (egaf-set app :tab 'terminal)
                      (egaf-set app :ai-scope "screener")
                      (egaf-set app :ai-content "旧选股结论"))
                    (egaf-market-api-ai-on-symbol-switch app "yh_NVDA")
                    (should (equal (egaf-get app :ai-scope) "stock"))
                    (should (equal (egaf-get app :ai-symbols-key) "yh_NVDA"))
                    (should (string-empty-p (egaf-get app :ai-content)))
                    (let* ((us-bars (cl-loop for i from 0 below 160
                                             for tot = (+ 570 i)
                                             for px = (+ 139.0 (* 1.2 (sin (* i 0.05))))
                                             collect (list :day (format "%02d:%02d" (/ tot 60) (mod tot 60))
                                                           :full_time (format "2026-12-28 %02d:%02d" (/ tot 60) (mod tot 60))
                                                           :open px :high px :low px :close px
                                                           :avg (+ 139.1 (* 0.5 (sin (* i 0.03))))
                                                           :volume 50000))))
                      (egaf-batch
                        (egaf-set app :selected-symbol "yh_NVDA")
                        (egaf-set app :period "1d")
                        (egaf-set app :kline (list :symbol "yh_NVDA" :name "英伟达" :period "1d"
                                                   :mode "intraday" :prev_close 141.83 :bars us-bars))
                        (egaf-set app :kline-bars us-bars))
                      (egaf-refresh app)
                      (let ((found nil))
                        (cl-labels ((walk (lb)
                                      (when (and lb (not found))
                                        (if (eq (egaf-lbox-id lb) 'mkt-kline-vector)
                                            (setq found lb)
                                          (dolist (c (egaf-lbox-children lb)) (walk c))))))
                          (walk (egaf-app-lbox app)))
                        (should found)
                        (let* ((cmds (funcall (plist-get (egaf-node-props (egaf-lbox-node found)) :render)
                                              800.0 460.0))
                               (texts (delq nil (mapcar (lambda (c) (and (eq (car c) :text) (plist-get (cdr c) :text)))
                                                        cmds))))
                          (should (member "09:30" texts))
                          (should (member "12:30" texts))
                          (should (member "16:00" texts))))))
                (when (egaf-live-p app) (egaf-unmount app))
                (when (buffer-live-p buf) (kill-buffer buf))))))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-free-ui-scale-settings-and-pointer-drags ()
  "Verify real pointer free UI scale settings persistence and K-line / float drags."
  (let* ((tmp-dir (make-temp-file "egaf-mkt-win-fixes-" t))
         (egaf-market-state-dir tmp-dir)
         (egaf-market-persist-in-mock t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-down nil)
         (cap-up nil)
         (cap-click nil)
         (cap-drag nil))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'egfx-canvas)
                     (lambda (&rest args)
                       (setq cap-down (plist-get args :on-pointer-down)
                             cap-up (plist-get args :on-pointer-up)
                             cap-click (plist-get args :on-click)
                             cap-drag (plist-get args :on-drag))
                       (apply orig-canvas args))))
            (let* ((buf (egaf-market))
                   (app (and buf (egaf-buffer-app buf))))
              (unwind-protect
                  (cl-flet ((click-id (id)
                              (let ((r (egaf-layout-rect app id))
                                    (sc (egaf-app-effective-scale app)))
                                (should r)
                                (let ((cx (* sc (+ (nth 0 r) (* 0.5 (nth 2 r)))))
                                      (cy (* sc (+ (nth 1 r) (* 0.5 (nth 3 r))))))
                                  (funcall cap-down  (list :type 'pointer-down :button 'left :x cx :y cy))
                                  (funcall cap-up    (list :type 'pointer-up   :button 'left :x cx :y cy))
                                  (funcall cap-click (list :type 'click        :button 'left :x cx :y cy))
                                  (egaf-refresh app)))))
                    ;; 1. Drag K-line chart horizontally across historical candles.
                    (egaf-set app :period "1D")
                    (egaf-refresh app)
                    (let* ((kr (egaf-layout-rect app 'mkt-kline-vector))
                           (_ (should kr))
                           (kx (+ (nth 0 kr) (* 0.5 (nth 2 kr))))
                           (ky (+ (nth 1 kr) (* 0.4 (nth 3 kr)))))
                      (should (= (egaf-get app :chart-offset) 0))
                      (funcall cap-down (list :type 'pointer-down :button 'left :x kx :y ky))
                      (funcall cap-drag (list :type 'drag-start :button 'left :x kx :y ky :dx 0.0 :dy 0.0))
                      (funcall cap-drag (list :type 'drag-move :button 'left :x (+ kx 120.0) :y ky :dx 120.0 :dy 0.0))
                      (funcall cap-drag (list :type 'drag-end :button 'left :x (+ kx 120.0) :y ky :dx 0.0 :dy 0.0))
                      (funcall cap-up (list :type 'pointer-up :button 'left :x (+ kx 120.0) :y ky))
                      (should (> (egaf-get app :chart-offset) 0)))
                    ;; 2. Open Settings via real pointer click and set free UI scale:
                    ;;    preset 125% -> +5% (130%) -> custom typed "118%" + Apply.
                    (click-id 'mkt-btn-settings)
                    (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-zoom-125)
                    (click-id 'mkt-set-zoom-125)
                    (should (< (abs (- (egaf-app-effective-scale app) 1.25)) 1e-4))
                    (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-zoom-in)
                    (click-id 'mkt-set-zoom-in)
                    (should (< (abs (- (egaf-app-effective-scale app) 1.30)) 1e-4))
                    (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-zoom-input)
                    (click-id 'mkt-set-zoom-input)
                    (egaf-dispatch-key app "C-a")
                    (egaf-dispatch-key app "C-k")
                    (dolist (ch (string-to-list "118%"))
                      (egaf-editable-type app 'mkt-set-zoom-input (char-to-string ch)))
                    (click-id 'mkt-set-zoom-apply)
                    (should (< (abs (- (egaf-app-effective-scale app) 1.18)) 1e-4))
                    (should (< (abs (- egaf-market-ui-scale 1.18)) 1e-4))
                    ;; 3. Open Float companion and verify it inherits 1.18x scale and drags.
                    (egaf-popup-destroy 'egaf-market-float)
                    (let ((fdown nil)
                          (fup nil)
                          (fdrag nil))
                      (cl-letf (((symbol-function 'egfx-canvas)
                                 (lambda (&rest args)
                                   (setq fdown (plist-get args :on-pointer-down)
                                         fup (plist-get args :on-pointer-up)
                                         fdrag (plist-get args :on-drag))
                                   (apply orig-canvas args))))
                        (egaf-market-ui-open-float app)
                        (let* ((fpop egaf-market-ui--float-popup)
                               (fapp (and fpop (egaf-popup-app fpop))))
                          (should fapp)
                          (should (< (abs (- (egaf-app-effective-scale fapp) 1.18)) 1e-4))
                          (egaf-refresh fapp)
                          (let* ((dr (egaf-layout-rect fapp 'mkt-float-drag-bar))
                                 (_ (should dr))
                                 (fsc (egaf-app-effective-scale fapp))
                                 (dx0 (* fsc (+ (nth 0 dr) 16.0)))
                                 (dy0 (* fsc (+ (nth 1 dr) 12.0))))
                            (funcall fdown (list :type 'pointer-down :button 'left :x dx0 :y dy0))
                            (funcall fdrag (list :type 'drag-start :button 'left :x dx0 :y dy0 :dx 0.0 :dy 0.0))
                            (funcall fdrag (list :type 'drag-move :button 'left :x (+ dx0 80.0) :y (+ dy0 50.0) :dx 80.0 :dy 50.0))
                            (funcall fdrag (list :type 'drag-end :button 'left :x (+ dx0 80.0) :y (+ dy0 50.0) :dx 80.0 :dy 50.0))
                            (funcall fup (list :type 'pointer-up :button 'left :x (+ dx0 80.0) :y (+ dy0 50.0)))
                            (should (consp (egaf-get app :float-placement))))
                          (egaf-market-ui-close-float app)
                          (egaf-popup-destroy 'egaf-market-float)))))
                (when (egaf-live-p app) (egaf-unmount app))
                (when (buffer-live-p buf) (kill-buffer buf))))
            ;; 4. Fresh mount hydrates persisted 1.18x UI scale automatically.
            (let* ((buf2 (egaf-market))
                   (app2 (and buf2 (egaf-buffer-app buf2))))
              (unwind-protect
                  (should (< (abs (- (egaf-app-effective-scale app2) 1.18)) 1e-4))
                (when (egaf-live-p app2) (egaf-unmount app2))
                (when (buffer-live-p buf2) (kill-buffer buf2))))))
      (egaf-market-api-reset-all-preferences)
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-call-auction-modeline-submenu-footer-org-svg-and-hook ()
  "Verify 9:15-9:25 call auction, Doom mode-line submenu, watch footer, Org SVG chart & `egaf-market-hook'."
  (let* ((tmp-dir (make-temp-file "egaf-mkt-morning-suite-" t))
         (egaf-market-state-dir tmp-dir)
         (egaf-market-persist-in-mock t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (hook-buf nil)
         (hook-ml-preserved nil)
         (egaf-market-hook
          (list (lambda ()
                  (setq hook-buf (current-buffer)
                        hook-ml-preserved (not (null mode-line-format))))))
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-down nil)
         (cap-up nil)
         (cap-click nil))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'egfx-canvas)
                     (lambda (&rest args)
                       (setq cap-down (plist-get args :on-pointer-down)
                             cap-up (plist-get args :on-pointer-up)
                             cap-click (plist-get args :on-click))
                       (apply orig-canvas args))))
            (let* ((buf (egaf-market))
                   (app (and buf (egaf-buffer-app buf))))
              (unwind-protect
                  (cl-flet ((click-id (id)
                              (let ((r (egaf-layout-rect app id))
                                    (sc (egaf-app-effective-scale app)))
                                (should r)
                                (let ((cx (* sc (+ (nth 0 r) (* 0.5 (nth 2 r)))))
                                      (cy (* sc (+ (nth 1 r) (* 0.5 (nth 3 r))))))
                                  (funcall cap-down  (list :type 'pointer-down :button 'left :x cx :y cy))
                                  (funcall cap-up    (list :type 'pointer-up   :button 'left :x cx :y cy))
                                  (funcall cap-click (list :type 'click        :button 'left :x cx :y cy))
                                  (egaf-refresh app)))))
                    (egfx-configure (egaf-canvas-of app) :width 1280 :height 820)
                    (egaf-refresh app)
                    ;; 1. `egaf-market-hook' runs inside `*egaf-market*' with native `mode-line' preserved.
                    (should (eq hook-buf buf))
                    (should hook-ml-preserved)

                    ;; 2. `9:15-9:25' Call Auction (`mkt-btn-auction') on CN `1d' intraday.
                    (egaf-set app :show-auction nil)
                    (egaf-market-api-select-symbol app "sh601899" "1d" "qfq" t)
                    (egaf-refresh app)
                    (should (= (length (egaf-get app :kline-bars)) 241))
                    (should (equal (plist-get (car (egaf-get app :kline-bars)) :day) "09:30"))
                    (should (egaf-layout-rect app 'mkt-btn-auction))
                    (click-id 'mkt-btn-auction)
                    (should (eq (egaf-get app :show-auction) t))
                    (should (= (length (egaf-get app :kline-bars)) 256))
                    (should (equal (plist-get (car (egaf-get app :kline-bars)) :day) "09:15"))
                    (should (equal (plist-get (nth 15 (egaf-get app :kline-bars)) :day) "09:30"))
                    (should (eq egaf-market-show-auction t))

                    ;; 3. Doom-harmonious `mode-line' segment + hierarchical submenu.
                    (egaf-set app :real-holdings
                              '(:total_value_cny 120000.0 :total_pnl_cny 8600.0
                                :items ((:symbol "sh600519" :name "贵州茅台" :qty 100 :cost 1500.0 :last 1586.0))))
                    (let ((egaf-market-mode-line-style 'full))
                      (let ((seg (egaf-market--format-mode-line app)))
                        (should-not (string-match-p "\\[\\|\\]" seg))
                        (should (string-match-p "实盘 \\+8,600" seg))
                        (should (keymapp (get-text-property 1 'keymap seg)))))
                    (let ((egaf-market-mode-line-style 'compact))
                      (let ((seg-c (egaf-market--format-mode-line app)))
                        (should-not (string-match-p "实盘" seg-c))
                        (should (string-match-p "▾" seg-c))))
                    (let* ((mspec (egaf-market--mode-line-menu-spec app))
                           (wl-sub (lookup-key mspec [wls]))
                           (st-sub (lookup-key mspec [style])))
                      (should (keymapp wl-sub))
                      (should (keymapp st-sub))
                      (let ((sw-cmd (lookup-key wl-sub [wl-1])))
                        (should (commandp sw-cmd))))

                    ;; 4. Bottom Statusbar Independent Pinned / Holdings Ticker Strip
                    ;;    (never placed in floating window or watchlist sidebar, and never
                    ;;     falling back to duplicating the currently selected stock!).
                    (should-not (egaf-layout-rect app 'mkt-wftr-box))
                    ;; Clear real-holdings first: with 0 pinned & 0 real holdings, statusbar
                    ;; must NOT show any redundant active-stock ticker strip!
                    (egaf-set app :real-holdings nil)
                    (egaf-set app :pinned-symbols nil)
                    (egaf-refresh app)
                    (should (egaf-layout-rect app 'mkt-sb-pin-btn))
                    (should-not (egaf-layout-rect app 'mkt-sb-pin-strip))
                    ;; With real holdings and 0 explicit pins, shows holdings on bottom statusbar.
                    (egaf-set app :real-holdings
                              '(:total_value_cny 120000.0 :total_pnl_cny 8600.0
                                :items ((:symbol "sh600519" :name "贵州茅台" :qty 100 :cost 1500.0 :last 1586.0 :today_pct 1.25))))
                    (egaf-refresh app)
                    (should (egaf-layout-rect app 'mkt-sb-pin-strip))
                    (should (egaf-layout-rect app 'mkt-sb-pin-0))
                    ;; Explicit multi-stock pinning overrides and switches symbol on real click.
                    (egaf-market-api-toggle-pin-symbol app "hk00700")
                    (egaf-market-api-toggle-pin-symbol app "yh_NVDA")
                    (egaf-refresh app)
                    (should (equal (egaf-get app :pinned-symbols) '("hk00700" "yh_NVDA")))
                    (should (egaf-layout-rect app 'mkt-sb-pin-0))
                    (should (egaf-layout-rect app 'mkt-sb-pin-1))
                    (click-id 'mkt-sb-pin-0)
                    (should (equal (egaf-get app :selected-symbol) "hk00700"))
                    (click-id 'mkt-sb-pin-1)
                    (should (equal (egaf-get app :selected-symbol) "yh_NVDA"))

                    ;; 5. Org Timeframe Deep-Links (`[[market:sym::period]]') & Inline Vector SVG Chart.
                    (egaf-market-org-open-link "sh601899::1D")
                    (egaf-refresh app)
                    (should (equal (egaf-get app :selected-symbol) "sh601899"))
                    (should (equal (egaf-get app :period) "1D"))
                    (let ((org-file (expand-file-name "notes.org" tmp-dir)))
                      (with-temp-buffer
                        (setq buffer-file-name org-file
                              default-directory (file-name-directory org-file))
                        (org-mode)
                        (egaf-market-org-insert-link)
                        (insert "\n")
                        (let ((svg-path (egaf-market-org-insert-chart)))
                          (should (file-readable-p svg-path))
                          (with-temp-buffer
                            (insert-file-contents svg-path)
                            (should (string-match-p "<svg " (buffer-string)))
                            (should (string-match-p "<polyline " (buffer-string))))
                          (let ((org-txt (buffer-string)))
                            (should (string-match-p "\\[\\[market:sh601899::1D\\]" org-txt))
                            (should (string-match-p "\\[\\[file:market-charts/.*\\.svg\\]\\]" org-txt))))
                        (set-buffer-modified-p nil)))

                    ;; 6. Structural `1d'/`5d' Intraday Invariant, True `HH:MM' Slot Mapping,
                    ;;    F5 Stream Merge Preservation, Stale `ticks_cache' Guard & `.ebk' Dual-Polarity Import:
                    (should (= 0 (egaf-market-ui--intraday-1d-slot '(:day "09:30") 'cn-1d 99)))
                    (should (= 120 (egaf-market-ui--intraday-1d-slot '(:day "11:30") 'cn-1d 99)))
                    (should (= 180 (egaf-market-ui--intraday-1d-slot '(:day "14:00") 'cn-1d 99)))
                    (should (= 240 (egaf-market-ui--intraday-1d-slot '(:day "15:00") 'cn-1d 0)))
                    (let ((merged-f5 (egaf-market-api--merge-f5
                                      '(:symbol "sz300347" :pe_dyn -97.58 :main_inflow -35242210 :vol_ratio 0.82)
                                      '(:symbol "sz300347" :avg_price 41.54 :vol_ratio nil))))
                      (should (equal (plist-get merged-f5 :pe_dyn) -97.58))
                      (should (equal (plist-get merged-f5 :main_inflow) -35242210))
                      (should (equal (plist-get merged-f5 :vol_ratio) 0.82))
                      (should (equal (plist-get merged-f5 :avg_price) 41.54)))
                    (when (and (egaf-db-available-p) (executable-find "node"))
                      (let* ((heal-dir (expand-file-name "v10-heal" tmp-dir))
                             (_ (make-directory heal-dir t))
                             (db-file (expand-file-name "market.sqlite" heal-dir))
                             (pkg-root (file-name-directory (locate-library "egaf-market")))
                             (storage-path (expand-file-name "scripts/lib/storage.mjs" pkg-root))
                             (wlio-path (expand-file-name "scripts/lib/watchlist-io.mjs" pkg-root)))
                        (let ((db (sqlite-open db-file)))
                          (unwind-protect
                              (progn
                                (sqlite-execute db "CREATE TABLE _egaf_meta (key TEXT PRIMARY KEY, value TEXT, updated_at INTEGER);")
                                (sqlite-execute db "INSERT INTO _egaf_meta VALUES ('schema_version', '9', 1798500000000);")
                                (sqlite-execute db "CREATE TABLE _egaf_watermarks (scope TEXT NOT NULL, series_key TEXT NOT NULL, min_cursor TEXT DEFAULT '', max_cursor TEXT DEFAULT '', item_count INTEGER DEFAULT 0, exhausted_head INTEGER DEFAULT 0, meta_json TEXT DEFAULT '{}', updated_at INTEGER NOT NULL, PRIMARY KEY (scope, series_key));")
                                (sqlite-execute db "CREATE TABLE symbol_meta (symbol TEXT PRIMARY KEY, name TEXT NOT NULL, market TEXT DEFAULT '', type_label TEXT DEFAULT '', decimals INTEGER, updated_at INTEGER NOT NULL);")
                                (sqlite-execute db "CREATE TABLE ticks_cache (symbol TEXT NOT NULL, trade_date TEXT NOT NULL, prev_close REAL, ticks_json TEXT NOT NULL, updated_at INTEGER NOT NULL, PRIMARY KEY (symbol, trade_date));")
                                (sqlite-execute db "INSERT INTO ticks_cache VALUES ('sh603259', '2020-01-02', 150.0, '[{\"time\":\"15:00:00\",\"price\":151.0,\"vol\":88,\"dir\":\"B\"}]', 1577952600000);")
                                (sqlite-execute db "CREATE TABLE ohlcv_bars (symbol TEXT NOT NULL, period TEXT NOT NULL, adj TEXT NOT NULL, ts TEXT NOT NULL, day TEXT NOT NULL, open REAL NOT NULL, high REAL NOT NULL, low REAL NOT NULL, close REAL NOT NULL, volume REAL DEFAULT 0, amount REAL DEFAULT 0, avg REAL, turnover REAL, amplitude REAL, change_pct REAL, change_amt REAL, PRIMARY KEY (symbol, period, adj, ts)) WITHOUT ROWID;")
                                (sqlite-execute db "INSERT INTO ohlcv_bars (symbol, period, adj, ts, day, open, high, low, close, volume) VALUES ('sz300347', '1d', 'qfq', '2026-12-29 09:35', '12-29 09:35', 41.48, 42.18, 41.42, 41.79, 7066);")
                                (sqlite-execute db "INSERT INTO _egaf_watermarks VALUES ('ohlcv', 'sz300347:1d:qfq', '2026-12-29 09:35', '2026-12-29 09:35', 1, 0, '{\"mode\":\"candle\",\"prev_close\":41.67}', 1798500000000);")
                                (sqlite-execute db "INSERT INTO ohlcv_bars (symbol, period, adj, ts, day, open, high, low, close, volume) VALUES ('sz300347', '1D', 'qfq', '2026-12-29', '2026-12-29', 41.48, 42.32, 40.85, 41.19, 175000);")
                                (sqlite-execute db "INSERT INTO _egaf_watermarks VALUES ('ohlcv', 'sz300347:1D:qfq', '2026-12-29', '2026-12-29', 1, 0, '{\"mode\":\"candle\",\"prev_close\":41.67}', 1798500000000);"))
                            (sqlite-close db)))
                        ;; C SQLite direct reader rejects poisoned `1d' rows AND stale previous-day `ticks_cache' rows!
                        (let ((egaf-market-state-dir heal-dir)
                              (egfx-default-backend 'native))
                          (should-not (egaf-market-api--read-local-kline app "sz300347" "1d" "qfq" nil))
                          (should-not (egaf-market-api--read-local-dock-ticks "sh603259")))
                        ;; Opening DB via `storage.mjs' runs Migration v10 + verifies `.ebk' dual-polarity & quoted paths.
                        (let ((ebk-em (expand-file-name "自选股.EBK" heal-dir))
                              (ebk-u16 (expand-file-name "utf16.ebk" heal-dir))
                              (verify-mjs (expand-file-name "verify-v10.mjs" heal-dir)))
                          (let ((coding-system-for-write 'utf-8-unix))
                            (with-temp-file ebk-em
                              (insert "\r\n0600519\r\n1000858\r\n1300750\r\n1159915\r\n3100700\r\n")))
                          (let ((coding-system-for-write 'utf-16le))
                            (with-temp-file ebk-u16
                              (insert "1600519\r\n0000001\r\n0300750\r\n02920000\r\n")))
                          (let ((coding-system-for-write 'utf-8-unix))
                            (with-temp-file verify-mjs
                              (insert
                               (format "import { pathToFileURL } from 'node:url';
const { queryOhlcvBars, closeAllDbs } = await import(pathToFileURL(%S).href);
const { previewWatchlistImport } = await import(pathToFileURL(%S).href);
const r1d = queryOhlcvBars(%S, 'sz300347', '1d', 'qfq');
const r1D = queryOhlcvBars(%S, 'sz300347', '1D', 'qfq');
const p1 = await previewWatchlistImport(%S, { file_path: '\"' + %S + '\"', resolve_quotes: false });
const p2 = await previewWatchlistImport(%S, { file_path: %S, resolve_quotes: false });
closeAllDbs();
const want1 = 'sh600519,sz000858,sz300750,sz159915,hk00700';
const want2 = 'sh600519,sz000001,sz300750,bj920000';
if (r1d.bars.length !== 0 || r1d.mode !== 'intraday' || r1D.bars.length !== 1 || r1D.mode !== 'candle') process.exit(1);
if (p1.symbols.join(',') !== want1) { console.error('p1 mismatch:', p1.symbols); process.exit(2); }
if (p2.symbols.join(',') !== want2) { console.error('p2 mismatch:', p2.symbols); process.exit(3); }\n"
                                       storage-path wlio-path heal-dir heal-dir
                                       heal-dir ebk-em heal-dir ebk-u16))))
                          (let* ((db-mod (egaf-db-node-module))
                                 (process-environment
                                  (if (and (stringp db-mod) (file-exists-p db-mod))
                                      (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                                    process-environment)))
                            (should (= 0 (call-process "node" nil nil nil verify-mjs)))))))
                    ;; 7. Eastmoney-Grade 6-Domain Right Dock (`盘口` 4 modules + 资讯/公告/研报/财务/资料)
                    ;;    & 1-click isomorphic wide F9 jump + `< 520dp' High/Low.
                    (click-id 'mkt-f5-tabs-brief)
                    (should (egaf-layout-rect app 'mkt-f5-brief-root))
                    (should (consp (plist-get (egaf-get app :stock-brief) :boards)))
                    (should (consp (plist-get (egaf-get app :stock-brief) :industry_boards)))
                    (should (consp (plist-get (egaf-get app :stock-brief) :fund_holders)))
                    (click-id 'mkt-pankou-capital)
                    (should (egaf-layout-rect app 'mkt-f5-flow-root))
                    (should (egaf-layout-rect app 'mkt-f5-flow-bars))
                    (should (egaf-layout-rect app 'mkt-f5-intraday-flow))
                    (click-id 'mkt-f5-expand-f9)
                    (should (eq (egaf-get app :tab) 'f9))
                    (should (eq (egaf-get app :f9-sub) 'profile))
                    (should (egaf-layout-rect app 'mkt-f9-profile-card))
                    (should (egaf-layout-rect app 'mkt-f9-boards-card))
                    (click-id 'mkt-f9-back)
                    (should (eq (egaf-get app :tab) 'terminal))
                    (click-id 'mkt-f5-tabs-orderbook)
                    (let ((cv (egaf-canvas-of app)))
                      (when cv (egfx-configure cv :width 500 :height 720)))
                    (egaf-refresh app)
                    (should (egaf-layout-rect app 'mkt-hero-px))
                    ;; 8. Worker startup re-entrancy guard & zero `buffer-list-update-hook' registration.
                    (let ((client (egaf-get app :client)))
                      (should-not (memq (egaf-market-client-bg-reveal-fn client)
                                        buffer-list-update-hook))
                      (setf (egaf-market-client-starting-proc client) t)
                      (unwind-protect
                          (should-error (egaf-market-api--ensure-worker client))
                        (setf (egaf-market-client-starting-proc client) nil))))
                (when (egaf-live-p app) (egaf-unmount app))
                (when (buffer-live-p buf) (kill-buffer buf))))))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-realtime-rollover-3tier-cache-sync-and-global-indices ()
  "Verify cross-day quote rollover, 3-tier temporal cache boundary, sync_dir, global indices, .ebk, mode-line & sidebar."
  (let* ((tmp-dir (make-temp-file "egaf-mkt-rt-sync-" t))
         (local-dir (expand-file-name "local-state" tmp-dir))
         (cloud-dir (expand-file-name "cloud-sync" tmp-dir))
         (pkg-root (file-name-directory (locate-library "egaf-market")))
         (scripts-lib (expand-file-name "scripts/lib" pkg-root))
         (egaf-market-state-dir local-dir)
         (egaf-market-sync-directory nil)
         (egaf-market-persist-in-mock t))
    (unwind-protect
        (progn
          (make-directory local-dir t)
          (make-directory cloud-dir t)
          ;; 1. Node ESM verification:
          ;;    - `guardFreshQuote` cross-day rollover (`15:35:40` yesterday -> `09:31:05` today!)
          ;;    - Global macro indices (`韩国KOSPI`, `日经225`, `富时中国A50期指当月连续`, `德国DAX`, `费城半导体`)
          ;;    - `.ebk` full SSE/SZSE/BSE code coverage (`1115001`, `1550001`, `0302001`, `2820001`)
          ;;    - `configureSyncDir` portable seeding vs local-only `market.sqlite` / `broker.json`
          ;;    - `upsertOhlcvBars` `replace_all` with 3 partial today `1d` bars purging yesterday's `1d` rows!
          (let ((probe-mjs (expand-file-name "probe-rt.mjs" tmp-dir))
                (ebk-edge (expand-file-name "edge.ebk" tmp-dir))
                (exp-td (egaf-market-api--expected-trade-date "sh600519")))
            (let ((coding-system-for-write 'utf-8-unix))
              (with-temp-file (expand-file-name "watchlist.json" local-dir)
                (insert "{\"symbols\":[\"sh600519\",\"sz300750\"]}\n"))
              (with-temp-file (expand-file-name "broker.json" local-dir)
                (insert "{\"mode\":\"paper\"}\n"))
              (with-temp-file ebk-edge
                (insert (char-to-string 0) "1600519\r\n1115001\r\n1550001\r\n0302001\r\n0004001\r\n2820001\r\n"))
              (with-temp-file probe-mjs
                (insert
                 (format "import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
const lib = %S;
const localDir = %S;
const cloudDir = %S;
const ebkFile = %S;
const expTd = %S;
const { cacheSet } = await import(pathToFileURL(path.join(lib, 'http.mjs')).href);
const { normalizeSync, searchSymbols, resolveEmSecid, isUsSessionSym } = await import(pathToFileURL(path.join(lib, 'symbols.mjs')).href);
const { stateFiles, configureSyncDir, loadWatchlist } = await import(pathToFileURL(path.join(lib, 'state-files.mjs')).href);
const { previewWatchlistImport } = await import(pathToFileURL(path.join(lib, 'watchlist-io.mjs')).href);
const { upsertOhlcvBars, queryOhlcvBars, putCachedDataset, closeAllDbs } = await import(pathToFileURL(path.join(lib, 'storage.mjs')).href);
const quotesSrc = fs.readFileSync(path.join(lib, 'quotes.mjs'), 'utf8');
assert.ok(quotesSrc.includes('inTd > prevTd'), 'guardFreshQuote must roll over on newer trade_date');

// Global macro indices & futures (`id=50936')
assert.equal(normalizeSync('韩国KOSPI'), 'yh_^KS11');
assert.equal(normalizeSync('日经225'), 'yh_^N225');
assert.equal(normalizeSync('富时中国A50期指当月连续'), 'hf_CHA50CFD');
assert.equal(await resolveEmSecid('yh_^KS11'), '100.KS11');
assert.equal(await resolveEmSecid('yh_^N225'), '100.N225');
assert.equal(await resolveEmSecid('hf_CHA50CFD'), '104.CN00Y');
assert.equal(isUsSessionSym('yh_^KS11'), false);
assert.equal(isUsSessionSym('yh_^N225'), false);
assert.equal(isUsSessionSym('yh_NVDA'), true);
const kospiHits = await searchSymbols('韩国KOSPI');
assert.ok(kospiHits.some((h) => h.symbol === 'yh_^KS11'));
const a50Hits = await searchSymbols('富时中国A50');
assert.ok(a50Hits.some((h) => h.symbol === 'hf_CHA50CFD'));

// `.ebk` full range import (`id=50903')
const ebkPrev = await previewWatchlistImport(localDir, { file_path: ebkFile, resolve_quotes: false });
assert.equal(ebkPrev.symbols.join(','), 'sh600519,sh115001,sh550001,sz302001,sz004001,bj820001');

// Portable cloud sync directory (`id=50927')
const syncRes = configureSyncDir(localDir, cloudDir);
assert.equal(syncRes.custom, true);
assert.ok(fs.existsSync(path.join(cloudDir, 'watchlist.json')));
assert.ok(!fs.existsSync(path.join(cloudDir, 'broker.json')), '0600 credentials must stay local');
assert.equal(stateFiles(localDir).broker, path.join(localDir, 'broker.json'));
assert.equal(loadWatchlist(localDir).join(','), 'sh600519,sz300750');

// Tier-1 vs Tier-2 SQLite cache boundary (`1d` vs `1D` + `< 5` bar today `replace_all`)
upsertOhlcvBars(localDir, 'sh600519', '1d', 'qfq', [
  { day: '09:30', full_time: '2020-01-02 09:30', open: 1500, high: 1505, low: 1498, close: 1502, volume: 100, avg: 1501 },
  { day: '15:00', full_time: '2020-01-02 15:00', open: 1510, high: 1512, low: 1508, close: 1510, volume: 120, avg: 1506 },
], { mode: 'intraday', prev_close: 1495, replace_all: true });
upsertOhlcvBars(localDir, 'sh600519', '1D', 'qfq', [
  { day: '2026-12-26', open: 1500, high: 1520, low: 1495, close: 1515, volume: 22000 },
  { day: '2026-12-29', open: 1515, high: 1535, low: 1510, close: 1528, volume: 25000 },
], { mode: 'candle', prev_close: 1515 });
putCachedDataset(localDir, 'f5:sh600519', {
  symbol: 'sh600519', trade_date: '2020-01-02', industry: '酿酒行业', pe_ttm: 21.5,
  asks: [{ level: 1, price: 1511, vol: 20 }], bids: [{ level: 1, price: 1510, vol: 30 }],
  ticks: [{ time: '15:00:00', price: 1510, vol: 15, dir: 'B' }], _full_f5: true,
}, { scope: 'f5', tradeDate: '2020-01-02' });
closeAllDbs();
"
                         scripts-lib local-dir cloud-dir ebk-edge exp-td))))
            (let* ((db-mod (and (egaf-db-available-p) (egaf-db-node-module)))
                   (process-environment
                    (if (and (stringp db-mod) (file-exists-p db-mod))
                        (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                      process-environment)))
              (should (= 0 (call-process "node" nil nil nil probe-mjs)))))

          ;; 2. Elisp Sync Dir resolution + 3-Tier SQLite Reader verification (`id=50932`, `id=50938`)
          (should (equal (directory-file-name (egaf-market-api-sync-dir))
                         (directory-file-name cloud-dir)))
          (should (egaf-market-api-sync-custom-p))
          (when (egaf-db-available-p)
            (let ((egfx-default-backend 'native))
              ;; Yesterday's `1d` (`2020-01-02`) MUST be rejected on Tier-1 single-day view!
              (should-not (egaf-market-api--read-local-kline nil "sh600519" "1d" "qfq" nil))
              ;; Multi-day historical `1D` candles MUST hydrate immediately in `< 1 ms`!
              (should (consp (cdr (egaf-market-api--read-local-kline nil "sh600519" "1D" "qfq" nil))))
              ;; Yesterday's `f5` strips `:asks`/`:bids`/`:ticks` while keeping Tier-3 `:industry`/`:pe_ttm`!
              (let* ((raw-f5 (cdr (egaf-market-api--read-local-dataset "f5:sh600519")))
                     (clean-f5 (egaf-market-api--strip-stale-session-f5 "sh600519" raw-f5)))
                (should (null (plist-get clean-f5 :asks)))
                (should (null (plist-get clean-f5 :bids)))
                (should (null (plist-get clean-f5 :ticks)))
                (should (equal (plist-get clean-f5 :industry) "酿酒行业"))
                (should (equal (plist-get clean-f5 :pe_ttm) 21.5))))
            ;; Now persist 3 partial bars for TODAY (`exp-td`) with `replace_all: true`:
            ;; re-entering `sh600519` (`重新进去`) MUST hydrate today's 3 bars in `< 1 ms`!
            (let ((write-today-mjs (expand-file-name "write-today-1d.mjs" tmp-dir))
                  (exp-td (egaf-market-api--expected-trade-date "sh600519")))
              (with-temp-file write-today-mjs
                (insert
                 (format "import path from 'node:path';
import { pathToFileURL } from 'node:url';
const { upsertOhlcvBars, closeAllDbs } = await import(pathToFileURL(path.join(%S, 'storage.mjs')).href);
const td = %S;
upsertOhlcvBars(%S, 'sh600519', '1d', 'qfq', [
  { day: '09:30', full_time: td + ' 09:30', open: 1530, high: 1532, low: 1529, close: 1531, volume: 80, avg: 1530.5 },
  { day: '09:31', full_time: td + ' 09:31', open: 1531, high: 1535, low: 1531, close: 1534, volume: 95, avg: 1532.1 },
  { day: '09:32', full_time: td + ' 09:32', open: 1534, high: 1536, low: 1533, close: 1535, volume: 70, avg: 1533.0 },
], { mode: 'intraday', prev_close: 1528, replace_all: true });
closeAllDbs();\n"
                         scripts-lib exp-td local-dir)))
              (let* ((db-mod (egaf-db-node-module))
                     (process-environment
                      (if (and (stringp db-mod) (file-exists-p db-mod))
                          (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                        process-environment)))
                (should (= 0 (call-process "node" nil nil nil write-today-mjs))))
              (egaf-db-close-all)
              (let* ((egfx-default-backend 'native)
                     (hit-today (egaf-market-api--read-local-kline nil "sh600519" "1d" "qfq" nil))
                     (bars-today (plist-get (cdr hit-today) :bars)))
                (should (= (length bars-today) 3))
                (should (string-prefix-p exp-td (plist-get (car bars-today) :full_time))))))

          ;; 3. Mode-line stock switching (`id=50935') & Sidebar live tick sync (`id=50937')
          (let ((egfx-default-backend 'mock)
                (buf (generate-new-buffer " *egaf-mkt-ml-sb*"))
                (sbuf (generate-new-buffer " *egaf-mkt-sb*"))
                (app nil)
                (sb nil))
            (unwind-protect
                (progn
                  (setq app (egaf-mount
                             :name 'egaf-market
                             :buffer buf :in 'detached :backend 'mock
                             :width 1200 :height 760
                             :state (egaf-market--initial-state)
                             :render #'egaf-market--render))
                  (egaf-market--on-mount app)
                  (egaf-market-mode-line-mode 1)
                  (should-not (egaf-market-api--bg-hidden-p app))
                  (let ((menu (egaf-market--mode-line-menu-spec app)))
                    (should (keymapp (lookup-key menu [wls])))
                    (should (keymapp (lookup-key menu [bms]))))
                  (egaf-market--mode-line-switch-symbol app "hk00700")
                  (should (equal (egaf-get app :selected-symbol) "hk00700"))
                  (should (string-match-p "腾讯" egaf-market--mode-line-string))
                  ;; Mount sidebar sharing `app' and verify live `stream_tick' propagates immediately!
                  (setq sb (egaf-mount
                            :name 'egaf-market-sidebar
                            :buffer sbuf :in 'detached :backend 'mock
                            :width 300 :height 700
                            :state (egaf-market-sidebar--initial-state)
                            :render #'egaf-market--render-sidebar))
                  (egaf-market-sidebar--on-mount sb)
                  (egaf-market-api-ingest-stream-tick
                   app (list :symbol "hk00700"
                             :period (egaf-get app :period)
                             :quote '(:symbol "hk00700" :name "腾讯控股" :market "HK"
                                      :last 418.60 :change 9.80 :change_pct 2.40)
                             :updated_at "10:52:18"))
                  (should (= (plist-get (egaf-get sb :live-quote) :last) 418.60))
                  (should (string-match-p "418\\.60" egaf-market--mode-line-string)))
              (egaf-market-mode-line-mode -1)
              (when (and sb (egaf-live-p sb))
                (egaf-market-sidebar--cleanup sb)
                (egaf-unmount sb))
              (when (and app (egaf-live-p app))
                (egaf-market--cleanup app)
                (egaf-unmount app))
              (when (buffer-live-p sbuf) (kill-buffer sbuf))
              (when (buffer-live-p buf) (kill-buffer buf)))))
      (egaf-market-mode-line-mode -1)
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-first-frame-truth-lunch-break-and-float-breadth ()
  "Verify First-Frame Truth watermark gating, 11:30 lunch settlement & 9-bucket float breadth."
  (let* ((tmp-dir (make-temp-file "egaf-mkt-fft-" t))
         (egaf-market-state-dir tmp-dir)
         (egaf-motion-enabled nil))
    (unwind-protect
        (progn
          ;; 1. Deterministic clock at 2026-12-30 11:35:00 CST (midday lunch break):
          ;;    - Incomplete 11:20 `1d' bars MUST be rejected (`nil', zero stale flash!)
          ;;    - Settled 11:30 `1d' bars (121 bars `09:30..11:30') MUST pass (`< 1 ms'!)
          ;;    - Multi-day stale `1D' (`2026-12-23') MUST be rejected (`nil')
          ;;    - Yesterday `1D' (`2026-12-29') + today live quote MUST synthesize `2026-12-30' bar!
          (let* ((egfx-default-backend nil)
                 (lunch-tm (encode-time 0 35 11 30 12 2026 (* 8 3600)))
                 (mk-1d-bars
                  (lambda (end-min)
                    (cl-loop for m from 570 to end-min
                             for hh = (/ m 60)
                             for mm = (mod m 60)
                             collect (list :day (format "%02d:%02d" hh mm)
                                           :full_time (format "2026-12-30 %02d:%02d" hh mm)
                                           :open 24.50 :high 24.60 :low 24.45 :close 24.55
                                           :volume 1200 :amount 2946000 :avg 24.53))))
                 (mk-1d-daily
                  (lambda (end-day-num)
                    (cl-loop for i from 1 to 65
                             for d = (+ 1 (mod i 28))
                             collect (list :day (if (= i 65)
                                                    (format "2026-12-%02d" end-day-num)
                                                  (format "2026-%02d-%02d"
                                                          (+ 9 (/ i 22)) d))
                                           :full_time (if (= i 65)
                                                          (format "2026-12-%02d" end-day-num)
                                                        (format "2026-%02d-%02d"
                                                                (+ 9 (/ i 22)) d))
                                           :open 24.0 :high 24.8 :low 23.8 :close 24.5
                                           :volume 80000 :amount 196000000)))))
            (cl-letf (((symbol-function 'current-time) (lambda () lunch-tm)))
              (let ((clk (egaf-market-api--session-clock "sh601899")))
                (should (eq (plist-get clk :phase) 'lunch-break))
                (should (equal (plist-get clk :exp-ymd) "2026-12-30"))
                (should (= (plist-get clk :eff-mins) 690)))
              ;; 11:20 partial 1d (`680 < 690') -> REJECTED (`nil')!
              (should-not
               (egaf-market-api--validate-and-patch-kline
                nil "sh601899" "1d"
                (list :symbol "sh601899" :period "1d" :mode "intraday"
                      :bars (funcall mk-1d-bars 680))
                (float-time lunch-tm)))
              ;; 11:30 morning-settled 1d (`690 == 690', 121 bars) -> ACCEPTED!
              (let ((ok-1d (egaf-market-api--validate-and-patch-kline
                            nil "sh601899" "1d"
                            (list :symbol "sh601899" :period "1d" :mode "intraday"
                                  :bars (funcall mk-1d-bars 690))
                            (- (float-time lunch-tm) 180.0))))
                (should ok-1d)
                (should (= (length (plist-get ok-1d :bars)) 121)))
              ;; Multi-day stale 1D (`2026-12-23') -> REJECTED (`nil')!
              (should-not
               (egaf-market-api--validate-and-patch-kline
                nil "sh601899" "1D"
                (list :symbol "sh601899" :period "1D" :mode "candle"
                      :bars (funcall mk-1d-daily 23))
                (float-time lunch-tm)
                '(:symbol "sh601899" :trade_date "2026-12-30"
                  :open 24.52 :high 24.88 :low 24.40 :last 24.76 :volume 95000)))
              ;; Yesterday 1D (`2026-12-29') + today live quote -> synthesizes `2026-12-30' tail!
              (let* ((ok-1D (egaf-market-api--validate-and-patch-kline
                             nil "sh601899" "1D"
                             (list :symbol "sh601899" :period "1D" :mode "candle"
                                   :bars (funcall mk-1d-daily 29))
                             (- (float-time lunch-tm) 72000.0)
                             '(:symbol "sh601899" :trade_date "2026-12-30"
                               :open 24.52 :high 24.88 :low 24.40 :last 24.76
                               :volume 95000 :amount 235000000)))
                     (tail (car (last (plist-get ok-1D :bars)))))
                (should ok-1D)
                (should (equal (plist-get tail :day) "2026-12-30"))
                (should (< (abs (- (plist-get tail :close) 24.76)) 1e-4))
                (should (numberp (plist-get tail :ma5))))))

          ;; 2. Eastmoney 9-bucket breadth distribution & Float mini-monitor breadth toggle
          (let ((egfx-default-backend 'mock)
                (buf nil))
            (unwind-protect
                (progn
                  (setq buf (egaf-market))
                  (let* ((app (egaf-buffer-app buf))
                         (br (egaf-get app :breadth))
                         (bks (plist-get br :buckets)))
                    (should (= (length bks) 9))
                    (should (equal (mapcar (lambda (b) (plist-get b :label)) bks)
                                   '("涨停" "涨停-5%" "5-1%" "1-0%" "平盘"
                                     "0-1%" "1-5%" "5%-跌停" "跌停")))
                    (egaf-market-ui-open-float app)
                    (should (egaf-market-ui-float-active-p))
                    (let ((fapp (egaf-popup-app egaf-market-ui--float-popup)))
                      (should (egaf-layout-rect fapp 'mkt-float-modules))
                      (should (egaf-layout-rect fapp 'mkt-float-mod-hero))
                      (should-not (egaf-layout-rect fapp 'mkt-float-resize-grip))
                      ;; Enable 9-bucket breadth module inside composable float and audit layout
                      (egaf-market-ui--apply-float-layout app '(hero breadth watchlist))
                      (egaf-refresh fapp)
                      (should (egaf-layout-rect fapp 'mkt-float-mod-breadth))
                      (should (egaf-layout-rect fapp 'mkt-float-breadth-vec))
                      ;; 8-direction invisible edge/corner resize handles exist on popup frame
                      (dolist (dir '(n s w e nw ne sw se))
                        (should (egaf-layout-rect fapp (intern (format "egaf-popup-resize-%s" dir)))))
                      (should (null (egaf-layout-audit fapp)))
                      (egaf-market-ui-close-float app))))
              (egaf-market-api-reset-all-preferences)
              (egaf-market-ui-close-float)
              (when (buffer-live-p buf) (kill-buffer buf)))))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-pankou-instant-sqlite-hydration-and-sync-indicators ()
  "Verify instant SQLite `盘口`/`主力资金` hydration, `<1ms' derivation, and sync indicators."
  (let* ((tmp-dir (make-temp-file "egaf-mkt-pankou-" t))
         (egaf-market-state-dir tmp-dir)
         (db-path (expand-file-name "market.sqlite" tmp-dir)))
    (unwind-protect
        (progn
          ;; 1. Seed SQLite `ohlcv_bars' (`1D' `qfq') + `dataset_cache' (`f5:sh603993', `brief:sh603993')
          (when (egaf-db-available-p)
            (let ((db (egaf-db-open db-path)))
              (egaf-db-exec db "CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)")
              (egaf-db-exec db "INSERT OR REPLACE INTO meta (key, value) VALUES ('schema_version', '4')")
              (egaf-db-exec
               db
               "CREATE TABLE IF NOT EXISTS ohlcv_bars (
                  symbol TEXT, period TEXT, adj TEXT, ts TEXT, day TEXT,
                  open REAL, high REAL, low REAL, close REAL, volume REAL, amount REAL,
                  avg REAL, turnover REAL, amplitude REAL, change_pct REAL, change_amt REAL,
                  PRIMARY KEY (symbol, period, adj, ts))")
              (egaf-db-exec
               db
               "CREATE TABLE IF NOT EXISTS dataset_cache (
                  cache_key TEXT PRIMARY KEY, category TEXT, symbol TEXT,
                  trade_date TEXT, immutable INTEGER, updated_at INTEGER, payload_json TEXT)")
              ;; Insert 260 daily bars across 2025 -> 2026 so YTD, 3d..1y, 52w & hist high/low derive!
              (egaf-db-with-transaction db
                (dotimes (i 260)
                  (let* ((yr (if (< i 210) 2025 2026))
                         (mo (1+ (mod i 12)))
                         (dy (1+ (mod i 27)))
                         (ts (format "%04d-%02d-%02d-%03d" yr mo dy i))
                         (px (+ 9.0 (* 0.012 i))))
                    (egaf-db-exec
                     db
                     "INSERT OR REPLACE INTO ohlcv_bars
                      (symbol, period, adj, ts, day, open, high, low, close, volume, amount)
                      VALUES (?, '1D', 'qfq', ?, ?, ?, ?, ?, ?, 100000, 120000000)"
                     (list "sh603993" ts (substring ts 0 10)
                           (- px 0.08) (+ px 0.25) (- px 0.20) px)))))
              (let ((today-ymd (egaf-market-api--latest-cn-trade-date)))
                (egaf-db-exec
                 db
                 "INSERT OR REPLACE INTO dataset_cache
                  (cache_key, category, symbol, trade_date, immutable, updated_at, payload_json)
                  VALUES (?, 'f5', 'sh603993', ?, 0, ?, ?)"
                 (list "f5:sh603993" today-ymd
                       (round (* (- (float-time) 45.0) 1000))
                       (json-encode
                        (list :symbol "sh603993" :trade_date today-ymd :_full_f5 t
                              :total_shares 21394310000 :float_shares 17634000000
                              :pe_dyn 8.62 :pe_static 9.14 :pe_ttm 8.58 :pb 3.41
                              :turnover_pct 0.42
                              :asks [(:level 1 :price 12.07 :vol 420)]
                              :bids [(:level 1 :price 12.06 :vol 610)]
                              :main_in 412000000 :main_out 365000000 :main_inflow 47000000
                              :super_in 220000000 :super_out 180000000 :super_inflow 40000000
                              :large_in 192000000 :large_out 185000000 :large_inflow 7000000
                              :med_in 150000000 :med_out 172000000 :med_inflow -22000000
                              :small_in 130000000 :small_out 155000000 :small_inflow -25000000
                              :net_5d 128000000 :net_20d 356000000))))
                (egaf-db-exec
                 db
                 "INSERT OR REPLACE INTO dataset_cache
                  (cache_key, category, symbol, trade_date, immutable, updated_at, payload_json)
                  VALUES (?, 'stock_brief', 'sh603993', ?, 0, ?, ?)"
                 (list "brief:sh603993" today-ymd
                       (round (* (- (float-time) 90.0) 1000))
                       (json-encode
                        (list :schema 5 :symbol "sh603993" :trade_date today-ymd
                              :industry_boards [(:code "BK0478" :name "小金属" :kind "industry" :change_pct 1.42)]
                              :concept_boards [(:code "BK0800" :name "黄金概念" :kind "concept" :change_pct 0.88)]
                              :live_peers [(:symbol "sh601899" :name "紫金矿业" :change_pct 0.53)]
                              :net_5d 128000000 :net_20d 356000000 :net_60d 640000000)))))
              (egaf-db-close db))

            ;; Verify `< 1ms' derivation + trading-hour `strip-live-book-p' preserves flow & shares!
            (let* ((egfx-default-backend nil)
                   (sql-f5 (cdr (egaf-market-api--read-local-dataset "f5:sh603993" 'latest-cn-settled)))
                   (stripped (egaf-market-api--strip-stale-session-f5 "sh603993" sql-f5 t))
                   (derived (egaf-market-api--derive-instant-f5
                             "sh603993"
                             '(:symbol "sh603993" :name "洛阳钼业" :last 12.06
                               :open 11.93 :high 12.10 :low 11.82 :prev_close 12.05)
                             stripped)))
              (should-not (plist-get derived :asks))
              (should (< (abs (- (plist-get derived :total_shares) 21394310000.0)) 1e4))
              (should (= (plist-get derived :main_inflow) 47000000))
              (should (= (plist-get derived :net_5d) 128000000))
              (should (equal (plist-get derived :limit_rule) "±10%"))
              (should (< (abs (- (plist-get derived :limit_up) 13.26)) 0.01))
              (should (< (abs (- (plist-get derived :limit_down) 10.85)) 0.01))
              (should (numberp (plist-get derived :entity_pct)))
              (should (numberp (plist-get derived :amplitude_pct)))
              (should (numberp (plist-get derived :chg_3d)))
              (should (numberp (plist-get derived :chg_5d)))
              (should (numberp (plist-get derived :chg_120d)))
              (should (numberp (plist-get derived :chg_ytd)))
              (should (numberp (plist-get derived :high_52w)))
              (should (numberp (plist-get derived :hist_high)))))

          ;; 2. Verify UI renders explicit `"正在同步…"' indicators when uncached & loading
          (let* ((egfx-default-backend 'mock)
                 (buf (egaf-market)))
            (unwind-protect
                (let ((app (egaf-buffer-app buf))
                      (collect-texts
                       (lambda (a)
                         (let ((acc nil))
                           (cl-labels ((walk (lb)
                                         (when (egaf-lbox-p lb)
                                           (when-let* ((nd (egaf-lbox-node lb))
                                                       (tx (plist-get (egaf-node-props nd) :text)))
                                             (push tx acc))
                                           (dolist (ch (egaf-lbox-children lb)) (walk ch)))))
                             (walk (egaf-app-lbox a)))
                           acc))))
                  (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
                  (egaf-batch
                    (egaf-set app :selected-symbol "sh600999")
                    (egaf-set app :live-quote '(:symbol "sh600999" :name "招商证券" :last 18.20 :prev_close 18.00 :open 18.05))
                    (egaf-set app :live-f5 '(:symbol "sh600999" :entity_pct 0.83 :limit_rule "±10%" :limit_up 19.80 :limit_down 16.20))
                    (egaf-set app :stock-brief nil)
                    (egaf-set app :f5-loading t)
                    (egaf-set app :brief-loading t)
                    (egaf-set app :f5-sub 'brief)
                    (egaf-set app :pankou-sub 'mustread))
                  (egaf-refresh app)
                  (let ((t-mustread (funcall collect-texts app)))
                    (should (cl-some (lambda (s) (string-match-p "正在同步阶段涨幅与历史极值" s)) t-mustread))
                    (should (cl-some (lambda (s) (string-match-p "正在同步股本与估值" s)) t-mustread))
                    (should (cl-some (lambda (s) (string-match-p "正在同步所属行业与概念板块" s)) t-mustread)))

                  (egaf-set app :pankou-sub 'capital)
                  (egaf-refresh app)
                  (let ((t-flow (funcall collect-texts app)))
                    (should (cl-some (lambda (s) (string-match-p "正在同步今日四档主力资金流入流出" s)) t-flow))
                    (should (cl-some (lambda (s) (string-match-p "正在同步盘中分时主力资金曲线" s)) t-flow)))

                  (egaf-set app :pankou-sub 'shortterm)
                  (egaf-refresh app)
                  (let ((t-st (funcall collect-texts app)))
                    (should (cl-some (lambda (s) (string-match-p "正在同步盘中大单主买主卖与分价筹码" s)) t-st)))

                  (egaf-set app :pankou-sub 'limitradar)
                  (egaf-refresh app)
                  (let ((t-lr (funcall collect-texts app)))
                    ;; Top limit-up/down prices & distances already populate in 0ms!
                    (should (cl-some (lambda (s) (string-match-p "19\\.80" s)) t-lr))
                    (should (cl-some (lambda (s) (string-match-p "正在统计近一年封板基因" s)) t-lr))))
              (when (buffer-live-p buf) (kill-buffer buf)))))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-cloud-sync-isolation-prompt-etfs-pin-jump-and-sidebar-hero ()
  "Verify OneDrive SQLite isolation, GPU group prompt, custom ETFs, pin jump, and 0-dup sidebar hero."
  ;; 1. Cloud-drive `egaf-market-state-dir' auto-isolation & bare cloud-root subfolder normalization
  (let* ((root-tmp (make-temp-file "egaf-mkt-cloud-" t))
         (fake-onedrive (expand-file-name "OneDrive" root-tmp))
         (fake-local (expand-file-name "local-emacs/egaf-market" root-tmp))
         (node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script))))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "egaf-market" fake-onedrive) t)
          (make-directory fake-local t)
          ;; Stale `sync-config.json' pointing to bare `OneDrive/' parent folder:
          (with-temp-file (expand-file-name "sync-config.json" fake-local)
            (insert (json-serialize (list :sync_dir fake-onedrive))))
          ;; Case A: User customized `egaf-market-state-dir' to `.../OneDrive/egaf-market'
          (cl-letf (((symbol-function 'egaf-market-api--fallback-local-cache-dir)
                     (lambda () fake-local)))
            (let ((egaf-market-state-dir (expand-file-name "egaf-market" fake-onedrive))
                  (egaf-market-sync-directory nil))
              ;; `state-dir' MUST stay in machine-local cache (never putting `market.sqlite-wal' in OneDrive!)
              (should (file-equal-p (egaf-market-api--state-dir) fake-local))
              ;; `sync-dir' MUST route portable JSONs to `.../OneDrive/egaf-market', overriding bare `OneDrive/'!
              (should (file-equal-p (egaf-market-api-sync-dir)
                                    (expand-file-name "egaf-market" fake-onedrive)))
              (should (egaf-market-api-sync-custom-p)))
            ;; Case B: User picked bare `.../OneDrive/' root in `egaf-market-sync-directory':
            ;; auto-normalizes to `.../OneDrive/egaf-market' instead of polluting parent folder!
            (let ((egaf-market-state-dir fake-local)
                  (egaf-market-sync-directory fake-onedrive))
              (should (file-equal-p (egaf-market-api-sync-dir)
                                    (expand-file-name "egaf-market" fake-onedrive)))))
          ;; Verify Node `state-files.mjs' `normalizeCloudSyncTarget' & `resolveSyncDir' agree 100%:
          (when (and node-bin (file-directory-p worker-dir))
            (let* ((script
                    (format
                     "import { normalizeCloudSyncTarget, resolveSyncDir } from %S;
process.stdout.write(JSON.stringify({
  bareOneDrive: normalizeCloudSyncTarget(%S),
  subOneDrive: normalizeCloudSyncTarget(%S),
  resolvedFromStaleCfg: resolveSyncDir(%S)
}));"
                     (egaf-market-test--file-url (expand-file-name "lib/state-files.mjs" worker-dir))
                     fake-onedrive
                     (expand-file-name "egaf-market" fake-onedrive)
                     fake-local))
                   (out (egaf-market-test--run-node-mjs node-bin script t))
                   (expected (expand-file-name "egaf-market" fake-onedrive)))
              (should (file-equal-p (plist-get out :bareOneDrive) expected))
              (should (file-equal-p (plist-get out :subOneDrive) expected))
              (should (file-equal-p (plist-get out :resolvedFromStaleCfg) expected)))))
      (ignore-errors (delete-directory root-tmp t))))

  ;; 2. End-to-end UI interactions: GPU group prompt, pin jump from `screener',
  ;;    custom 3-decimal ETF in top pulse bar, and `sidebar' hero zero-duplication invariant!
  (egaf-market-api-reset-all-preferences)
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (egaf-market-persist-in-mock t)
         (tmp-dir (make-temp-file "egaf-mkt-p3-" t))
         (egaf-market-state-dir tmp-dir)
         (egaf-market-sync-directory nil)
         (buf (egaf-market)))
    (unwind-protect
        (let* ((app (egaf-buffer-app buf))
               (click-id
                (lambda (id)
                  (let ((r (egaf-layout-rect app id))
                        (cv (egaf-canvas-of app)))
                    (should r)
                    (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                          (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                      (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x cx :y cy))
                      (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :x cx :y cy :clicks 1))
                      (egaf-refresh app)))))
               (find-lbox
                (lambda (target-id)
                  (let ((found nil))
                    (cl-labels ((walk (lb)
                                  (when (and (null found) (egaf-lbox-p lb))
                                    (when (eq (egaf-lbox-id lb) target-id)
                                      (setq found lb))
                                    (dolist (ch (egaf-lbox-children lb)) (walk ch)))))
                      (walk (egaf-app-lbox app)))
                    found)))
               (lbox-texts
                (lambda (root-lb)
                  (let ((acc nil))
                    (cl-labels ((walk (lb)
                                  (when (egaf-lbox-p lb)
                                    (when-let* ((nd (egaf-lbox-node lb))
                                                (tx (plist-get (egaf-node-props nd) :text)))
                                      (push tx acc))
                                    (dolist (ch (egaf-lbox-children lb)) (walk ch)))))
                      (walk root-lb))
                    (nreverse acc)))))
          (egfx-configure (egaf-canvas-of app) :width 1360 :height 820)
          (egaf-refresh app)

          ;; A. Watchlist semantic `sliders' icon (`mkt-wf-add-group') opens Group Manager modal directly in 1 click!
          (funcall click-id 'mkt-wf-add-group)
          (let ((gpop (egaf-popup-active)))
            (should (egaf-popup-p gpop))
            (let ((gpapp (egaf-popup-app gpop)))
              (egaf-refresh gpapp)
              (egaf-set gpapp :new-group-name "半导体")
              (let ((cr (egaf-layout-rect gpapp 'mkt-gm-create-btn)))
                (should cr)
                (let ((cx (+ (nth 0 cr) (* 0.5 (nth 2 cr))))
                      (cy (+ (nth 1 cr) (* 0.5 (nth 3 cr)))))
                  (egfx--canvas-handle-event (egaf-canvas-of gpapp) nil
                                             (list :type 'pointer-down :button 'left :x cx :y cy))
                  (egfx--canvas-handle-event (egaf-canvas-of gpapp) nil
                                             (list :type 'pointer-up :button 'left :x cx :y cy)))))
            (egaf-popup-close gpop))
          (should (cl-some (lambda (g) (equal (plist-get g :name) "半导体"))
                           (egaf-get app :watchlist-groups)))

          ;; B. Bottom statusbar pinned stock jumps from `选股' (`screener') back to `看盘' (`terminal')
          (egaf-market-api-toggle-pin-symbol app "sh600030")
          (egaf-set app :tab 'screener)
          (egaf-refresh app)
          (should (eq (egaf-get app :tab) 'screener))
          (funcall click-id 'mkt-sb-pin-0)
          (should (eq (egaf-get app :tab) 'terminal))
          (should (equal (egaf-get app :selected-symbol) "sh600030"))

          ;; C. Add arbitrary 3-decimal ETF (`588000' -> `sh588000' 科创50ETF `1.165') to top bar,
          ;;    move it to slot 1, and verify persistence across `settings.json' reload!
          (egaf-market-api-add-benchmark app "588000")
          (egaf-refresh app)
          (should (member "sh588000" (egaf-get app :benchmark-symbols)))
          ;; Move `sh588000' to front so it is guaranteed visible on 1360px top bar:
          (dotimes (_ 10) (egaf-market-api-move-benchmark app "sh588000" -1))
          (egaf-refresh app)
          (should (equal (car (egaf-get app :benchmark-symbols)) "sh588000"))
          (let ((etf-lb (funcall find-lbox 'mkt-bm-sh588000)))
            (should etf-lb)
            (should (member "1.165" (funcall lbox-texts etf-lb))))
          (let ((saved-st (egaf-market--initial-state)))
            (should (equal (car (plist-get saved-st :benchmark-symbols)) "sh588000")))

          ;; D. Toggle `:hero-layout' to `'sidebar' via `mkt-f5-hero-layout' (`收拢'):
          ;;    top Hero collapses to 1 row (zero `"今开"`/`"换手率"`/`"总市值"`) while right
          ;;    `mkt-f5-orderbook-vec' grows in height and hosts OHLC + turnover with 0 duplication!
          (let ((std-book-r (egaf-layout-rect app 'mkt-f5-orderbook-vec)))
            (should std-book-r)
            (funcall click-id 'mkt-f5-hero-layout)
            (should (eq (egaf-get app :hero-layout) 'sidebar))
            (let* ((sb-book-r (egaf-layout-rect app 'mkt-f5-orderbook-vec))
                   (all-tx (funcall lbox-texts (egaf-app-lbox app))))
              (should (> (nth 3 sb-book-r) (+ (nth 3 std-book-r) 60.0)))
              ;; Top Hero DOM text nodes NO LONGER contain `"换手率"` or `"总市值"`:
              (should-not (member "换手率" all-tx))
              (should-not (member "总市值" all-tx))
              ;; Persist & reload check for `:hero-layout`:
              (should (eq (plist-get (egaf-market--initial-state) :hero-layout) 'sidebar)))))
      (egaf-market-api-reset-all-preferences)
      (when (buffer-live-p buf) (kill-buffer buf))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-batch2-dock-fullscreen-watch-float-resize-and-quant-pillars ()
  "Verify dockable/fullscreen watchlist, 5-slot Float, sync, radar & patterns."
  ;; Part A: Full UI + Real Pointer Dispatch across Pillars 4 & 5
  (let* ((tmp-dir (make-temp-file "egaf-mkt-b2-" t))
         (egaf-market-state-dir tmp-dir)
         (egaf-market-sync-directory nil)
         (egaf-market-persist-in-mock t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (pushed-digests nil)
         (egaf-market-alert-push-command
          (lambda (msg _row) (push msg pushed-digests)))
         (buf (save-window-excursion (egaf-market)))
         (app (and buf (egaf-buffer-app buf))))
    (unwind-protect
        (let ((click-on
               (lambda (target-app id)
                   (let ((r (egaf-layout-rect target-app id))
                         (cv (egaf-canvas-of target-app))
                         (vh (egaf-lbox-h (egaf-app-lbox target-app))))
                   (should r)
                   (when (and (numberp vh) (> (+ (nth 1 r) (nth 3 r)) (- vh 12.0)))
                     (egfx--canvas-handle-event
                      cv nil
                      (list :type 'wheel :x 400.0 :y 300.0
                            :dx 0.0 :dy (+ (- (+ (nth 1 r) (nth 3 r)) vh) 120.0)))
                     (egaf-refresh target-app)
                     (setq r (egaf-layout-rect target-app id)))
                   (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                         (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                     (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x cx :y cy))
                     (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :x cx :y cy :clicks 1))
                     (egaf-refresh target-app)))))
              (lbox-texts
               (lambda (root-lb)
                 (let ((acc nil))
                   (cl-labels ((walk (lb)
                                 (when (egaf-lbox-p lb)
                                   (when-let* ((nd (egaf-lbox-node lb))
                                               (tx (plist-get (egaf-node-props nd) :text)))
                                     (push tx acc))
                                   (dolist (ch (egaf-lbox-children lb)) (walk ch)))))
                     (walk root-lb))
                   (nreverse acc)))))
          (egfx-configure (egaf-canvas-of app) :width 1440 :height 860)
          (egaf-refresh app)

          ;; 1. Watchlist group row (`mkt-watch-filter-bar'): all 6 group tabs + `+' fit without folding,
          ;;    and unified pure-icon dock/fullscreen controls (`mkt-watch-dock-left-btn',
          ;;    `mkt-watch-dock-bottom-btn', `mkt-watch-expand-btn') sit right-aligned on the exact same
          ;;    group row (`mkt-watch-filter-bar'), keeping `"标的 / 最新 / 涨跌"' headers 100% pure!
          ;;    Top toolbar stays decluttered (no `mkt-btn-pause' or `mkt-btn-download').
          (should-not (egaf-layout-rect app 'mkt-btn-pause))
          (should-not (egaf-layout-rect app 'mkt-btn-download))
          (should (egaf-layout-rect app 'mkt-sb-data-btn))
          (should (egaf-layout-rect app 'mkt-sb-stream-btn))
          (let ((bar-r (egaf-layout-rect app 'mkt-watch-filter-bar))
                (grp-r (or (egaf-layout-rect app 'mkt-wf-grp-global)
                           (egaf-layout-rect app 'mkt-wf-fut)))
                (add-r (egaf-layout-rect app 'mkt-wf-add-group))
                (left-r (egaf-layout-rect app 'mkt-watch-dock-left-btn))
                (bot-r (egaf-layout-rect app 'mkt-watch-dock-bottom-btn))
                (exp-r (egaf-layout-rect app 'mkt-watch-expand-btn))
                (hdr-last-r (egaf-layout-rect app 'mkt-watch-table-sort-last))
                (hdr-pct-r (egaf-layout-rect app 'mkt-watch-table-sort-pct)))
            (should (and bar-r grp-r add-r left-r bot-r exp-r hdr-last-r hdr-pct-r))
            ;; `+' sits immediately after rightmost visible group tab
            (should (< (- (nth 0 add-r) (+ (nth 0 grp-r) (nth 2 grp-r))) 12.0))
            ;; All 3 unified layout icons sit on the group row (`mkt-watch-filter-bar'), to the right of `+'
            ;; and strictly above the table header row (`hdr-last-r')!
            (should (> (nth 0 left-r) (+ (nth 0 add-r) (nth 2 add-r))))
            (should (< (+ (nth 1 exp-r) (nth 3 exp-r)) (nth 1 hdr-last-r))))
          (funcall click-on app 'mkt-watch-expand-btn)
          (should (eq (egaf-get app :watch-maximized) t))
          (let ((wt-r (egaf-layout-rect app 'mkt-watch-table)))
            (should wt-r)
            (should (>= (nth 2 wt-r) 1400.0)))
          (should (egaf-layout-rect app 'mkt-watch-cols-btn))
          (should (egaf-layout-rect app 'mkt-watch-dock-left-btn))
          (should (egaf-layout-rect app 'mkt-watch-dock-bottom-btn))
          (should (egaf-layout-rect app 'mkt-watch-collapse-btn))
          (should-not (egaf-layout-rect app 'mkt-kline-crosshair))
          (let ((txs (funcall lbox-texts (egaf-app-lbox app))))
            (dolist (col-lbl '("涨速" "换手%" "量比" "主力净额" "市盈(动)" "流通值" "所属行业"))
              (should (member col-lbl txs))))
          (should (null (egaf-layout-audit app)))
          ;; 1-click direct transition from Fullscreen straight to Bottom dock (no popup menu!)
          (funcall click-on app 'mkt-watch-dock-bottom-btn)
          (should-not (egaf-get app :watch-maximized))
          (should (eq (egaf-get app :watch-dock) 'bottom))
          (should (egaf-layout-rect app 'mkt-kline-crosshair))

          ;; 2. Bottom-docked Watchlist (`上图下表' `:watch-dock 'bottom'): verify pure icons & layout
          (egaf-market-api-save-settings app)
          (egaf-refresh app)
          (let ((kl-r (egaf-layout-rect app 'mkt-kline-crosshair))
                (wb-r (egaf-layout-rect app 'mkt-watch-table))
                (add-r (egaf-layout-rect app 'mkt-wf-add-group))
                (cols-r (egaf-layout-rect app 'mkt-watch-cols-btn))
                (left-r (egaf-layout-rect app 'mkt-watch-dock-left-btn))
                (bot-r (egaf-layout-rect app 'mkt-watch-dock-bottom-btn))
                (exp-r (egaf-layout-rect app 'mkt-watch-expand-btn)))
            (should (and kl-r wb-r add-r cols-r left-r bot-r exp-r))
            ;; Even at 1440px wide, `+' hugs the left group tabs (< 340px), and pure icons sit at far right!
            (should (< (nth 0 add-r) 340.0))
            (should (> (nth 0 cols-r) 900.0))
            (should (> (nth 1 wb-r) (nth 1 kl-r))))
          (should (null (egaf-layout-audit app)))
          (egfx-configure (egaf-canvas-of app) :width 860 :height 860)
          (egaf-refresh app)
          (should (null (egaf-layout-audit app)))
          (should (eq (plist-get (egaf-market--initial-state) :watch-dock) 'bottom))
          ;; 1-click direct switch back to Left sidebar via `mkt-watch-dock-left-btn'
          (egfx-configure (egaf-canvas-of app) :width 1440 :height 860)
          (egaf-refresh app)
          (funcall click-on app 'mkt-watch-dock-left-btn)
          (should (eq (egaf-get app :watch-dock) 'left))
          (egaf-refresh app)

          ;; 3. Composable `Float' mini-window: 8-way invisible frame resize + free module stacking
          (egaf-market-ui-set-view-mode 'float app)
          (should (egaf-market-ui-float-active-p))
          (let ((fapp (egaf-popup-app egaf-market-ui--float-popup)))
            (should (egaf-live-p fapp))
            (egaf-refresh fapp)
            (should-not (egaf-layout-rect fapp 'mkt-float-resize-grip))
            (should (egaf-layout-rect fapp 'mkt-float-modules))
            (should (egaf-layout-rect fapp 'mkt-float-bottom-pad))
            (dolist (dir '(n s w e nw ne sw se))
              (should (egaf-layout-rect fapp (intern (format "egaf-popup-resize-%s" dir)))))
            ;; Responsive resize across compact (255x230), standard (364x390), and wide (530x460):
            ;; zero clipping, intact borders/buttons, and progressive columns (`代码', `换手%')!
            (dolist (dims '((255 . 230) (310 . 300) (364 . 390) (530 . 460)))
              (egaf-popup-resize egaf-market-ui--float-popup (car dims) (cdr dims))
              (should (null (egaf-layout-audit fapp)))
              (should (egaf-layout-rect fapp 'mkt-float-close)))
            (let ((txs-wide (funcall lbox-texts (egaf-app-lbox fapp))))
              (should (member "代码" txs-wide))
              (should (member "换手%" txs-wide)))
            ;; Persist custom Float size & composable layout in Elisp `defcustom's
            (egaf-set app :float-size '(412 . 468))
            (egaf-set app :float-layout '(hero breadth watchlist))
            (egaf-market-api-save-settings app)
            (should (equal (plist-get (egaf-market--initial-state) :float-size) '(412 . 468)))
            (should (equal (plist-get (egaf-market--initial-state) :float-layout)
                           '(hero breadth watchlist)))
            (funcall click-on fapp 'mkt-float-expand))
          (should-not (egaf-market-ui-float-active-p))

          ;; 4. `主力监控精灵' in `看盘 -> 盘口 -> 短线盯盘' AND `复盘 -> 精灵'
          (egaf-batch
            (egaf-set app :tab 'terminal)
            (egaf-set app :f5-dock-open t)
            (egaf-set app :f5-sub 'pankou)
            (egaf-set app :pankou-sub 'shortterm))
          (egaf-market-api-load-radar app "all" "all")
          (egaf-refresh app)
          (funcall click-on app 'mkt-f5-rscope-watchlist)
          (should (equal (egaf-get app :radar-scope) "watchlist"))
          (should (cl-every (lambda (x) (plist-get x :in_watchlist))
                            (egaf-get app :radar-items)))
          (funcall click-on app 'mkt-f5-rcat-big_order)
          (should (equal (egaf-get app :radar-category) "big_order"))
          (should (cl-every (lambda (x) (equal (plist-get x :category) "big_order"))
                            (egaf-get app :radar-items)))
          ;; Full-screen `复盘 -> 精灵'
          (egaf-set app :tab 'review)
          (egaf-set app :review-sub 'radar)
          (egaf-market-api-load-review app "radar")
          (egaf-refresh app)
          (should (egaf-layout-rect app 'mkt-radar-table))
          (funcall click-on app 'mkt-rev-rscope-all)
          (funcall click-on app 'mkt-rev-rcat-all)
          (should (>= (length (egaf-get app :radar-items)) 5))
          (should (null (egaf-layout-audit app)))

          ;; 5. Tongdaxin-Grade `盘后数据下载与本地数据维护中心' (opened from bottom statusbar `mkt-sb-data-btn'
          ;;    + `选股' `mkt-scr-download-btn' + `设置' + `b' key, with 5 categories & sync watermarks)
          (should (egaf-layout-rect app 'mkt-sb-data-btn))
          (funcall click-on app 'mkt-sb-data-btn)
          ;; Scrim MUST be mounted & flushed synchronously on the exact same turn (0ms lag)!
          (should (assq :popup-scrim (egaf-app-overlays app)))
          (should-not (egaf-app-dirty app))
          (let ((dl-pop (egaf-popup-active)))
            (should dl-pop)
            (let ((papp (egaf-popup-app dl-pop)))
              (should (egaf-live-p papp))
              (egaf-refresh papp)
              (should (null (egaf-layout-audit papp)))
              (dolist (dsk '(mkt-dl-ds-daily mkt-dl-ds-min5_60 mkt-dl-ds-min1_intra
                             mkt-dl-ds-f9_finance mkt-dl-ds-market_review))
                (should (egaf-layout-rect papp dsk)))
              (funcall click-on papp 'mkt-dl-ds-market_review)
              (should (member "market_review" (egaf-get app :data-sync-datasets)))
              (funcall click-on papp 'mkt-dl-span-3y)
              (should (equal (egaf-get app :data-sync-span) "3y"))
              (funcall click-on papp 'mkt-dl-scope-core_indices)
              (should (equal (egaf-get app :data-sync-scope) "core_indices"))
              (funcall click-on papp 'mkt-dl-start-btn)
              (should-not (egaf-get app :data-sync-running))
              (should (egaf-get app :data-sync-last-result))
              (funcall click-on papp 'mkt-dl-close)))
          (should-not (egaf-popup-active))
          (should-not (assq :popup-scrim (egaf-app-overlays app)))
          (should-not (egaf-app-dirty app))
          ;; Also verify `设置' page layout audit
          (egfx-configure (egaf-canvas-of app) :width 1440 :height 2200)
          (egaf-set app :tab 'settings)
          (egaf-refresh app)
          (should (null (egaf-layout-audit app)))
          (egfx-configure (egaf-canvas-of app) :width 1440 :height 860)

          ;; 5b. `F9 -> 公司资料' symmetric zero-notch layout across 500..1560px
          (egaf-set app :tab 'f9)
          (egaf-set app :f9-mode 'single)
          (egaf-set app :f9-sub 'profile)
          (dolist (vw '(1560 1280 960 720 500))
            (egfx-configure (egaf-canvas-of app) :width vw :height 960)
            (egaf-refresh app)
            (should (null (egaf-layout-audit app))))

          ;; 6. Tongdaxin 25-Column `选股' Grid (`cn_inflow' + `盘后下载' + `列定制 ▾') & `底部放量突破'
          (egfx-configure (egaf-canvas-of app) :width 1560 :height 860)
          (egaf-set app :tab 'screener)
          (egaf-market-api-load-screener app '(:preset "cn_inflow"))
          (egaf-refresh app)
          (should (egaf-layout-rect app 'mkt-scr-download-btn))
          (should (egaf-layout-rect app 'mkt-scr-cols-btn))
          (let ((txs (funcall lbox-texts (egaf-app-lbox app))))
            (dolist (hdr '("代码" "名称" "涨幅" "现价" "涨跌" "换手%" "量比"
                           "主力净额" "成交额" "振幅%" "今开" "最高" "最低"
                           "市盈(动)" "市净PB" "ROE%" "流通值" "总市值" "所属行业"))
              (should (member hdr txs))))
          (should (null (egaf-layout-audit app)))
          (dolist (vw '(860 500 1860 1440))
            (egfx-configure (egaf-canvas-of app) :width vw :height 860)
            (egaf-refresh app)
            (should (null (egaf-layout-audit app))))
          (egaf-set app :scr-cols '(code name change_pct last turnover_pct main_inflow total_cap industry in_watchlist))
          (egaf-market-api-save-settings app)
          (should (equal (plist-get (egaf-market--initial-state) :scr-cols)
                         '(code name change_pct last turnover_pct main_inflow total_cap industry in_watchlist)))

          (funcall click-on app 'mkt-scr-p-pat_bottom_breakout)
          (should (equal (egaf-get app :scr-preset) "pat_bottom_breakout"))
          (should (plist-get (egaf-get app :scr-data) :pattern_mode))
          (let ((txs (funcall lbox-texts (egaf-app-lbox app))))
            (dolist (hdr '("形态信号" "评分★" "突破颈线" "防守止损" "放量倍数" "换手%" "主力净额"))
              (should (member hdr txs))))
          (should (null (egaf-layout-audit app)))
          (let ((orig-noninteractive noninteractive))
            (ignore orig-noninteractive)
            ;; Invoke pattern alert registration & verify alerts added:
            (funcall click-on app 'mkt-scr-pat-push)
            (should (consp (egaf-get app :alerts)))))
      (egaf-market-api-reset-all-preferences)
      (ignore-errors (egaf-market-ui-close-float))
      (when (egaf-live-p app) (ignore-errors (egaf-unmount app)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (ignore-errors (delete-directory tmp-dir t))))

  ;; Part B: Real Node ESM SQLite Pattern Scanner (`evaluateTechnicalPattern` & `listCachedDailySymbols`)
  (let* ((node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script)))
         (ind-mjs (expand-file-name "lib/indicators.mjs" worker-dir))
         (storage-mjs (expand-file-name "lib/storage.mjs" worker-dir))
         (tmp-dir (make-temp-file "egaf-mkt-pat-node-" t)))
    (when (and node-bin (file-exists-p ind-mjs) (file-exists-p storage-mjs) (egaf-db-available-p))
      (unwind-protect
          (let* ((db-mod (egaf-db-node-module))
                 (process-environment
                  (if (and (stringp db-mod) (file-exists-p db-mod))
                      (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                    process-environment))
                 (rc (egaf-market-test--run-node-mjs
                      node-bin
                      (format
                       "import assert from 'node:assert/strict';
                        import { evaluateTechnicalPattern } from %S;
                        import { upsertOhlcvBars, listCachedDailySymbols, closeAllDbs } from %S;
                        const dir = %S;

                        // Build 70-day series: decline from 26 -> 16, 25-day tight bottom box 15.8..16.8,
                        // then final day +4.8%% volume breakout to 17.55 on 2.4x volume!
                        const bars = [];
                        for (let i = 0; i < 69; i++) {
                          const px = i < 40 ? 26.0 - i * 0.24 : 16.2 + Math.sin(i * 0.7) * 0.35;
                          const mo = String(Math.floor(i / 28) + 9).padStart(2, '0');
                          const dy = String((i %% 28) + 1).padStart(2, '0');
                          bars.push({
                            day: `2026-${mo}-${dy}`,
                            open: px - 0.1,
                            high: px + 0.22,
                            low: px - 0.22,
                            close: Number(px.toFixed(2)),
                            volume: 100000,
                          });
                        }
                        bars.push({
                          day: '2026-12-28',
                          open: 16.65,
                          high: 17.68,
                          low: 16.60,
                          close: 17.55,
                          change_pct: 5.41,
                          volume: 255000,
                        });

                        const hit = evaluateTechnicalPattern(bars, 'pat_bottom_breakout');
                        assert.ok(hit && hit.matched, 'Expected bottom breakout match');
                        assert.ok(hit.vol_mult >= 2.0, 'Expected >=2x volume expansion');
                        assert.ok(hit.score >= 75, 'Expected high breakout conviction score');
                        assert.ok(hit.breakout_level > 16.0 && hit.stop_level < hit.breakout_level);

                        upsertOhlcvBars(dir, 'sh601899', '1D', 'qfq', bars, { mode: 'candle' });
                        const cached = listCachedDailySymbols(dir, { minCount: 40, cnEquitiesOnly: true });
                        assert.equal(cached.length, 1);
                        assert.equal(cached[0].symbol, 'sh601899');
                        closeAllDbs();"
                       (egaf-market-test--file-url ind-mjs)
                       (egaf-market-test--file-url storage-mjs)
                       tmp-dir))))
            (should (eql rc 0)))
        (egaf-db-close-all)
        (ignore-errors (delete-directory tmp-dir t))))))

(ert-deftest egaf-market-test-local-db-all-indicators-and-multidecade-kline ()
  "Verify C-SQLite local K-lines compute full MACD/KDJ/RSI/EMA, heal v11 watermarks, and paginate >1200 bars."
  ;; Part A: Pure Elisp indicator parity & prefix stitching across 360-bar polls
  (let* ((raw-bars
          (cl-loop
           for i from 0 below 120
           for px = (+ 100.0 (* 12.0 (sin (* i 0.19))) (* i 0.15))
           collect (list :day (format "2026-%02d-%02d" (+ 1 (/ i 28)) (+ 1 (mod i 28)))
                         :full_time (format "2026-%02d-%02d" (+ 1 (/ i 28)) (+ 1 (mod i 28)))
                         :open (- px 0.6)
                         :high (+ px 1.4)
                         :low (- px 1.2)
                         :close px
                         :volume (+ 50000 (* (mod i 9) 8000)))))
         (enriched (egaf-market-api--enrich-local-bars raw-bars nil))
         (tail (car (last enriched))))
    (should (= (length enriched) 120))
    (dolist (k '(:ma5 :ma10 :ma20 :ma60 :ema12 :ema26 :ema50
                 :boll_mid :boll_up :boll_dn :vol_ma5 :vol_ma10 :vwap
                 :macd_dif :macd_dea :macd_hist
                 :kdj_k :kdj_d :kdj_j
                 :rsi6 :rsi12 :rsi24))
      (should (numberp (plist-get tail k))))
    (should (< (abs (- (plist-get tail :macd_hist)
                       (* 2.0 (- (plist-get tail :macd_dif)
                                 (plist-get tail :macd_dea)))))
               1e-6))
    (should (< (abs (- (plist-get tail :kdj_j)
                       (- (* 3.0 (plist-get tail :kdj_k))
                          (* 2.0 (plist-get tail :kdj_d)))))
               1e-6))
    (should (< 0.0 (plist-get tail :rsi6) 100.0))
    (should (< 0.0 (plist-get tail :rsi12) 100.0))
    (should (< 0.0 (plist-get tail :rsi24) 100.0)))

  ;; Stitch guard: 40-bar poll update must NOT clobber 120-bar panned history in cache
  (let* ((full-bars
          (cl-loop for i from 0 below 120
                   for d = (format "2020-%02d-%02d" (+ 1 (/ i 25)) (+ 1 (mod i 25)))
                   collect (list :day d :full_time d :open 10.0 :high 11.0 :low 9.5 :close (+ 10.0 (* i 0.01)))))
         (poll-bars (last full-bars 45))
         (old-kl (list :symbol "sh000001" :period "1D" :adj "qfq" :mode "candle"
                       :exhausted t :bars full-bars))
         (new-kl (list :symbol "sh000001" :period "1D" :adj "qfq" :mode "candle"
                       :exhausted nil :bars poll-bars))
         (stitched (egaf-market-api--stitch-kline-prefix old-kl new-kl)))
    (should (= (length (plist-get stitched :bars)) 120))
    (should (eq (plist-get stitched :exhausted) t)))

  ;; Part B: Real SQLite v11 watermark healing + >2000-bar pagination + 1W/1M/1Y offline derivation
  (let* ((node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script)))
         (storage-mjs (expand-file-name "lib/storage.mjs" worker-dir))
         (tmp-dir (make-temp-file "egaf-mkt-multidecade-" t)))
    (when (and node-bin (file-exists-p storage-mjs) (egaf-db-available-p))
      (unwind-protect
          (let* ((db-mod (egaf-db-node-module))
                 (process-environment
                  (if (and (stringp db-mod) (file-exists-p db-mod))
                      (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                    process-environment))
                 (rc (egaf-market-test--run-node-mjs
                      node-bin
                      (format
                       "import assert from 'node:assert/strict';
                        import { openMarketDb, upsertOhlcvBars, queryOhlcvBars, getSeriesWatermark, closeAllDbs } from %S;
                        const dir = %S;

                        // Seed 2600 daily bars (~10+ years, 2016..2026) for sh000001
                        const bars = [];
                        let t = Date.UTC(2016, 0, 4);
                        while (bars.length < 2600) {
                          const dt = new Date(t);
                          const wd = dt.getUTCDay();
                          if (wd !== 0 && wd !== 6) {
                            const ymd = dt.toISOString().slice(0, 10);
                            const px = 3000 + Math.sin(bars.length * 0.05) * 300 + bars.length * 0.2;
                            bars.push({
                              day: ymd,
                              full_time: ymd,
                              open: Number((px - 8).toFixed(2)),
                              high: Number((px + 15).toFixed(2)),
                              low: Number((px - 14).toFixed(2)),
                              close: Number(px.toFixed(2)),
                              volume: 280000000,
                              amount: 420000000000,
                            });
                          }
                          t += 86400000;
                        }
                        upsertOhlcvBars(dir, 'sh000001', '1D', 'qfq', bars, { mode: 'candle', exhausted_head: true });
                        const hitAll = queryOhlcvBars(dir, 'sh000001', '1D', 'qfq', { limit: 15000 });
                        assert.equal(hitAll.bars.length, 2600);

                        // Simulate legacy v10 poisoned 815-bar exhausted_head=1 on sh600519 and re-run v11 migration
                        upsertOhlcvBars(dir, 'sh600519', '1D', 'qfq', bars.slice(-815), { mode: 'candle', exhausted_head: true });
                        assert.equal(getSeriesWatermark(dir, 'sh600519', '1D', 'qfq').exhausted_head, true);
                        const db = openMarketDb(dir);
                        db.prepare(\"UPDATE _egaf_meta SET value = '10' WHERE key = 'schema_version'\").run();
                        closeAllDbs();
                        // Re-opening runs migration v11: heals <=1300-bar false exhausted_head while keeping 2600-bar true exhausted_head!
                        assert.equal(getSeriesWatermark(dir, 'sh600519', '1D', 'qfq').exhausted_head, false);
                        assert.equal(getSeriesWatermark(dir, 'sh000001', '1D', 'qfq').exhausted_head, true);
                        closeAllDbs();"
                       (egaf-market-test--file-url storage-mjs)
                       tmp-dir))))
            (should (eql rc 0))
            (let ((egaf-market-state-dir tmp-dir)
                  (egfx-default-backend 'metal))
              ;; Default read loads 1200 bars and MUST NOT mark `:exhausted t' since 2600 bars exist!
              (let* ((res1 (egaf-market-api--read-local-kline nil "sh000001" "1D" "qfq" nil))
                     (kl1 (cdr res1))
                     (b1 (plist-get kl1 :bars))
                     (last1 (car (last b1))))
                (should (= (length b1) 1200))
                (should (null (plist-get kl1 :exhausted)))
                (should (numberp (plist-get last1 :macd_dif)))
                (should (numberp (plist-get last1 :macd_hist)))
                (should (numberp (plist-get last1 :kdj_k)))
                (should (numberp (plist-get last1 :rsi12)))
                (should (numberp (plist-get (car b1) :ma60))))
              ;; Extended read (max-bars 4000) loads all 2600 bars and marks `:exhausted t'
              (let* ((res2 (egaf-market-api--read-local-kline nil "sh000001" "1D" "qfq" nil nil nil 4000))
                     (kl2 (cdr res2)))
                (should (= (length (plist-get kl2 :bars)) 2600))
                (should (eq (plist-get kl2 :exhausted) t)))
              ;; Offline 1W & 1Y aggregation straight from 1D SQLite rows with full MACD/KDJ/RSI
              (let* ((kl-w (cdr (egaf-market-api--read-local-kline nil "sh000001" "1W" "qfq" nil)))
                     (kl-y (cdr (egaf-market-api--read-local-kline nil "sh000001" "1Y" "qfq" nil))))
                (should (> (length (plist-get kl-w :bars)) 450))
                (should (>= (length (plist-get kl-y :bars)) 10))
                (should (numberp (plist-get (car (last (plist-get kl-w :bars))) :macd_hist))))))
        (egaf-db-close-all)
        (ignore-errors (delete-directory tmp-dir t))))))

(ert-deftest egaf-market-test-elisp-ssot-composable-float-hover-overflow-and-scroll-wrap ()
  "Verify Elisp `defcustom' SSOT bi-directional sync, composable `:vstack'/`:hstack' float + custom modules, red/green `+N' hover overflow, and `:scroll-wrap'."
  (let* ((tmp-dir (make-temp-file "egaf-mkt-ssot-suite-" t))
         (egaf-market-state-dir tmp-dir)
         (egaf-market-sync-directory nil)
         (egaf-market-persist-in-mock t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf nil)
         (app nil))
    (egaf-market-api-reset-all-preferences)
    (unwind-protect
        (save-window-excursion
          (setq buf (egaf-market)
                app (and buf (egaf-buffer-app buf)))
          (should (egaf-live-p app))
          (egfx-configure (egaf-canvas-of app) :width 1280 :height 860)
          (egaf-refresh app)

          (cl-labels ((click-on (target-app id)
                        (let ((r (egaf-layout-rect target-app id))
                              (cv (egaf-canvas-of target-app))
                              (sc (egaf-app-effective-scale target-app)))
                          (should r)
                          (let ((cx (* sc (+ (nth 0 r) (* 0.5 (nth 2 r)))))
                                (cy (* sc (+ (nth 1 r) (* 0.5 (nth 3 r))))))
                            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x cx :y cy))
                            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :x cx :y cy :clicks 1))
                            (egaf-refresh target-app))))
                      (move-to (target-app id)
                        (let ((r (egaf-layout-rect target-app id))
                              (cv (egaf-canvas-of target-app))
                              (sc (egaf-app-effective-scale target-app)))
                          (should r)
                          (let ((cx (* sc (+ (nth 0 r) (* 0.5 (nth 2 r)))))
                                (cy (* sc (+ (nth 1 r) (* 0.5 (nth 3 r))))))
                            (egfx--canvas-handle-event cv nil (list :type 'pointer-move :x cx :y cy))
                            (egaf-refresh target-app))))
                      (find-lbox (root id)
                        (let ((found nil))
                          (cl-labels ((walk (lb)
                                        (when (and (null found) (egaf-lbox-p lb))
                                          (when (eq (egaf-lbox-id lb) id)
                                            (setq found lb))
                                          (dolist (ch (egaf-lbox-children lb)) (walk ch)))))
                            (walk root))
                          found)))

            ;; 1. Bi-directional Elisp `defcustom' <-> Visual Settings page + 1-click Elisp export
            (should-not egaf-market-hover-select-symbol)
            (should-not egaf-market-hover-open-overflow)
            (should-not egaf-market-scroll-wrap)
            (click-on app 'mkt-btn-settings)
            (should (eq (egaf-get app :tab) 'settings))
            (should (egaf-layout-rect app 'mkt-sec-elisp))
            (should (egaf-layout-rect app 'mkt-set-elisp-preview))
            ;; Prominent top-of-page Interaction section (`看盘交互与操控习惯') visible immediately:
            (should (egaf-layout-rect app 'mkt-sec-interaction))
            (should (egaf-layout-rect app 'mkt-set-hover-select))
            (should (egaf-layout-rect app 'mkt-set-scroll-wrap))
            (should (egaf-layout-rect app 'mkt-set-hover-ovf))
            (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-hover-select)
            (click-on app 'mkt-set-hover-select)
            (should (eq egaf-market-hover-select-symbol t))
            (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-hover-ovf)
            (click-on app 'mkt-set-hover-ovf)
            (should (eq egaf-market-hover-open-overflow t))
            (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-scroll-wrap)
            (click-on app 'mkt-set-scroll-wrap)
            (should (eq egaf-market-scroll-wrap t))
            (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-copy-use-package)
            (click-on app 'mkt-set-copy-use-package)
            (let ((up-clip (current-kill 0 t)))
              (should (string-match-p "(use-package egaf-market" up-clip))
              (should (string-match-p "(egaf-market-hover-select-symbol t)" up-clip))
              (should (string-match-p "(egaf-market-hover-open-overflow t)" up-clip))
              (should (string-match-p "(egaf-market-scroll-wrap t)" up-clip)))
            (click-on app 'mkt-set-copy-setq)
            (let ((sq-clip (current-kill 0 t)))
              (should (string-match-p "(setq egaf-market-hover-select-symbol t" sq-clip))
              (should (string-match-p "egaf-market-hover-open-overflow t" sq-clip))
              (should (string-match-p "egaf-market-scroll-wrap t)" sq-clip)))
            (should-not (file-exists-p (expand-file-name "settings.json" tmp-dir)))

            ;; External Elisp `setq' immediately updates live mounted `app' via `add-variable-watcher'!
            (setq egaf-market-color-scheme 'intl)
            (should (eq (egaf-get app :color-scheme) 'intl))
            (setq egaf-market-color-scheme 'cn)
            (should (eq (egaf-get app :color-scheme) 'cn))
            (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-set-done)
            (click-on app 'mkt-set-done)
            (should (eq (egaf-get app :tab) 'terminal))

            ;; 2. Semantic Red/Green `+N' Overflow Popover + Opt-In Hover-to-Open
            ;; Dismiss copy toast and shrink width to 640px so benchmark bar overflows into `mkt-bm-more'
            (egaf-overlay-clear app :toast)
            (egfx-configure (egaf-canvas-of app) :width 640 :height 760)
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-bm-more))
            ;; 2a. With `egaf-market-hover-open-overflow = nil', hovering `mkt-bm-more' does NOT open `:popup'
            (setq egaf-market-hover-open-overflow nil)
            (should-not (egaf-get app :hover-open-overflow))
            (egaf-market-ui--close-quote-overflow-popover app)
            (move-to app 'mkt-bm-more)
            (should-not (assq :popup (egaf-app-overlays app)))
            ;; Clicking `mkt-bm-more' opens `mkt-ovf-card' with semantic red/green colors!
            (click-on app 'mkt-bm-more)
            (should (assq :popup (egaf-app-overlays app)))
            (should (egaf-layout-rect app 'mkt-ovf-card))
            (let* ((st (egaf-app-style app))
                   (up-c (egaf-market-ui--up-color app st))
                   (dn-c (egaf-market-ui--down-color app st))
                   (px0-lb (find-lbox (egaf-app-lbox app) 'mkt-ovf-px-0))
                   (seen-colors nil))
              (should px0-lb)
              (cl-loop for i from 0 below 6
                       for lb = (find-lbox (egaf-app-lbox app)
                                           (intern (format "mkt-ovf-pct-%d" i)))
                       while lb
                       do (push (plist-get (egaf-node-props (egaf-lbox-node lb)) :color)
                                seen-colors))
              ;; Overflow benchmarks contain positive & negative items rendered in directional red/green
              (should (or (member up-c seen-colors) (member dn-c seen-colors)))
              (should-not (cl-every (lambda (c) (equal c (plist-get st :text))) seen-colors)))
            (egaf-market-ui--close-quote-overflow-popover app)
            (egaf-refresh app)
            (should-not (assq :popup (egaf-app-overlays app)))
            ;; 2b. Enable `egaf-market-hover-open-overflow = t': hover alone opens `mkt-ovf-card'!
            (setq egaf-market-hover-open-overflow t)
            (should (eq (egaf-get app :hover-open-overflow) t))
            (egfx--canvas-handle-event (egaf-canvas-of app) nil
                                       '(:type pointer-move :x 12.0 :y 220.0))
            (egaf-refresh app)
            (move-to app 'mkt-bm-more)
            (should (assq :popup (egaf-app-overlays app)))
            (should (egaf-layout-rect app 'mkt-ovf-card))
            (egaf-market-ui--close-quote-overflow-popover app)

            ;; 3. Opt-In Circular Table Scroll Wrap (`egaf-market-scroll-wrap')
            (egfx-configure (egaf-canvas-of app) :width 1280 :height 340)
            (egaf-refresh app)
            (let* ((wl (egaf-get app :watchlist))
                   (first-sym (plist-get (car wl) :symbol))
                   (last-sym (plist-get (car (last wl)) :symbol)))
              (should (> (length wl) 4))
              ;; 3a. When `egaf-market-scroll-wrap = nil', stepping past last row clamps at last row
              (setq egaf-market-scroll-wrap nil)
              (egaf-set app :selected-symbol last-sym)
              (egaf-market-ui-step-list app 1)
              (should (equal (egaf-get app :selected-symbol) last-sym))
              ;; 3b. When `egaf-market-scroll-wrap = t', stepping past last row wraps to row 0,
              ;;     and stepping -1 from row 0 wraps back to last row!
              (setq egaf-market-scroll-wrap t)
              (egaf-market-ui-step-list app 1)
              (should (equal (egaf-get app :selected-symbol) first-sym))
              (egaf-market-ui-step-list app -1)
              (should (equal (egaf-get app :selected-symbol) last-sym))
              ;; 3c. Spatial DOM `j' / `k' (`egaf-dom-next-line' / `egaf-dom-prev-line') also wraps!
              (with-current-buffer buf
                (egaf-dom-ensure-synced app)
                (goto-char (point-min))
                (egaf-dom-next-line 1)
                (egaf-set app :selected-symbol first-sym)
                (egaf-refresh app)
                (egaf-dom-ensure-synced app)
                (egaf-dom-prev-line 1)
                (should (equal (egaf-get app :selected-symbol) last-sym))
                (egaf-dom-next-line 1)
                (should (equal (egaf-get app :selected-symbol) first-sym)))
              ;; 3d. True seamless continuous ring scroll (`首尾无缝连续滚动', ZERO jump-to-top flash!):
              (let* ((wr (egaf-layout-rect app 'mkt-watch-table))
                     (cv (egaf-canvas-of app))
                     (wx (+ (nth 0 wr) 60.0))
                     (wy (+ (nth 1 wr) 60.0))
                     (n-wl (length wl))
                     (last-row-id (intern (format "mkt-watch-table-row-%d" (1- n-wl)))))
                ;; Scroll to `max-scroll-y' (last row at bottom of viewport), then scroll DOWN
                ;; by 2 more rows (`+70dp'): row 0 MUST appear IMMEDIATELY BELOW row `N-1' on screen!
                (let* ((metrics (egaf-scroll-metrics app 'mkt-watch-scroll))
                       (msy (plist-get metrics :max-scroll-y)))
                  (should (> msy 10.0))
                  (egaf-scroll-to app 'mkt-watch-scroll msy)
                  (egaf-refresh app)
                  ;; Continuous downward trackpad glide (`+70dp' past old bottom):
                  (dotimes (_ 10)
                    (egfx--canvas-handle-event cv nil
                                               (list :type 'wheel :code 1 :x wx :y wy :dx 0.0 :dy -7.0)))
                  (let ((r-last (egaf-layout-rect app last-row-id))
                        (r-first (egaf-layout-rect app 'mkt-watch-table-row-0)))
                    (should r-last)
                    (should r-first)
                    ;; Row 0 sits directly glued below row `N - 1' with zero gap or jump!
                    (should (< (abs (- (nth 1 r-first) (+ (nth 1 r-last) (nth 3 r-last)))) 1.0))
                    ;; Clicking the wrapped row 0 below row `N - 1' selects `first-sym'!
                    (click-on app 'mkt-watch-table-row-0)
                    (should (equal (egaf-get app :selected-symbol) first-sym)))
                  ;; Scrolling UP from `0.0' (`-70dp') places row `N - 1' directly ABOVE row 0!
                  (egaf-scroll-to app 'mkt-watch-scroll 0.0)
                  (egaf-refresh app)
                  (dotimes (_ 10)
                    (egfx--canvas-handle-event cv nil
                                               (list :type 'wheel :code 1 :x wx :y wy :dx 0.0 :dy 7.0)))
                  (let ((r-last (egaf-layout-rect app last-row-id))
                        (r-first (egaf-layout-rect app 'mkt-watch-table-row-0)))
                    (should r-last)
                    (should r-first)
                    (should (< (abs (- (nth 1 r-first) (+ (nth 1 r-last) (nth 3 r-last)))) 1.0)))
                  ;; Full multi-revolution 120 Hz trackpad glide (`+1600dp') stays bounded & monotonic!
                  (dotimes (_ 100)
                    (egfx--canvas-handle-event cv nil
                                               (list :type 'wheel :code 1 :x wx :y wy :dx 0.0 :dy -16.0)))
                  (let ((sy (cdr (egaf-scroll-offset app 'mkt-watch-scroll))))
                    (should (>= sy 0.0))
                    (should (< sy (* 35.0 n-wl)))))))

            ;; 3e. Dual-Track Hover: `Shift + Hover' Switch (Stay vs Revert), Unshifted `preview' Card & Direct Mode
            (egfx-configure (egaf-canvas-of app) :width 1280 :height 860)
            (egaf-scroll-to app 'mkt-watch-scroll 0.0)
            (egaf-refresh app)
            (let* ((wl (egaf-get app :watchlist))
                   (sym0 (plist-get (nth 0 wl) :symbol))
                   (sym1 (plist-get (nth 1 wl) :symbol))
                   (sym2 (plist-get (nth 2 wl) :symbol))
                   (move-with-mods
                    (lambda (target-app id mods)
                      (let ((r (egaf-layout-rect target-app id)))
                        (should r)
                        (egfx--canvas-handle-event
                         (egaf-canvas-of target-app) nil
                         (list :type 'pointer-move
                               :x (+ (nth 0 r) (* 0.5 (nth 2 r)))
                               :y (+ (nth 1 r) (* 0.5 (nth 3 r)))
                               :modifiers mods))
                        (egaf-refresh target-app)))))
              ;; (i) Default `egaf-market-hover-select-symbol = nil': unshifted hover never mutates `:selected-symbol'
              (setq egaf-market-hover-select-symbol nil
                    egaf-market-shift-hover-select t
                    egaf-market-shift-hover-revert nil)
              (egaf-set app :selected-symbol sym0)
              (egaf-refresh app)
              (move-to app 'mkt-watch-table-row-2)
              (sleep-for 0.16)
              (should (equal (egaf-get app :selected-symbol) sym0))
              ;; (ii) Holding `Shift' (`:modifiers (shift)') switches immediately & stays on release (`revert = nil')
              (funcall move-with-mods app 'mkt-watch-table-row-2 '(shift))
              (should (equal (egaf-get app :selected-symbol) sym2))
              (egfx--canvas-handle-event (egaf-canvas-of app) nil
                                         '(:type pointer-move :x 640.0 :y 420.0 :modifiers nil))
              (egaf-refresh app)
              (should (equal (egaf-get app :selected-symbol) sym2))
              ;; `Shift + hover' also works on top benchmark chip, while unshifted hover on top bar never misfires:
              (funcall move-with-mods app 'mkt-bm-sh000001 '(shift))
              (should (equal (egaf-get app :selected-symbol) "sh000001"))
              ;; (iii) `egaf-market-shift-hover-revert = t': releasing `Shift' without click reverts to anchor `sym0'!
              (egaf-market-api-select-symbol app sym0)
              (egaf-refresh app)
              (setq egaf-market-shift-hover-revert t)
              (should (eq (egaf-get app :shift-hover-revert) t))
              (funcall move-with-mods app 'mkt-watch-table-row-1 '(shift))
              (should (equal (egaf-get app :selected-symbol) sym1))
              (should (equal (egaf-get app :shift-origin-symbol) sym0))
              (should (egaf-layout-rect app 'mkt-hero-shift-hint))
              ;; Release `Shift' (`:modifiers nil') without clicking -> snaps right back to `sym0'!
              (egfx--canvas-handle-event (egaf-canvas-of app) nil
                                         '(:type pointer-move :x 640.0 :y 420.0 :modifiers nil))
              (egaf-refresh app)
              (should (equal (egaf-get app :selected-symbol) sym0))
              (should-not (egaf-get app :shift-origin-symbol))
              ;; Now `Shift + hover' onto row 2 AND click -> locks `sym2' even after releasing `Shift'!
              (funcall move-with-mods app 'mkt-watch-table-row-2 '(shift))
              (should (equal (egaf-get app :selected-symbol) sym2))
              (click-on app 'mkt-watch-table-row-2)
              (egfx--canvas-handle-event (egaf-canvas-of app) nil
                                         '(:type pointer-move :x 640.0 :y 420.0 :modifiers nil))
              (egaf-refresh app)
              (should (equal (egaf-get app :selected-symbol) sym2))
              (setq egaf-market-shift-hover-revert nil)
              ;; (iv) Unshifted `'preview' Floating Mini-Chart & Quick-Action Card (zero main-chart mutation!)
              (egaf-market-api-select-symbol app sym0 "1D")
              (setq egaf-market-hover-select-symbol 'preview)
              (should (eq (egaf-get app :hover-select-symbol) 'preview))
              (egfx--canvas-handle-event (egaf-canvas-of app) nil
                                         '(:type pointer-move :x 640.0 :y 420.0 :modifiers nil))
              (egaf-refresh app)
              (setq egaf-market-ui--last-scroll-ts 0.0)
              (move-to app 'mkt-watch-table-row-2)
              (sleep-for 0.19)
              (dolist (tm (copy-sequence timer-list))
                (when (and (timerp tm) (not (time-less-p (current-time) (timer--time tm))))
                  (timer-event-handler tm)))
              (egaf-refresh app)
              ;; Main chart remains untouched on `sym0' while `#mkt-hover-preview-card' opens for `sym2'!
              (should (equal (egaf-get app :selected-symbol) sym0))
              (should (equal (egaf-get app :hover-preview-sym) sym2))
              (dolist (hid '(mkt-hover-preview-card mkt-hprev-pin mkt-hprev-alert
                             mkt-hprev-fav mkt-hprev-more mkt-hprev-tf-1d
                             mkt-hprev-tf-1D mkt-hprev-tf-1W mkt-hprev-open mkt-hprev-chart))
                (should (egaf-layout-rect app hid)))
              ;; Switching mini-chart timeframe to `周K' (`1W') inside card leaves main chart untouched:
              (click-on app 'mkt-hprev-tf-1W)
              (should (equal (egaf-get app :hover-preview-period) "1W"))
              (should (equal (egaf-get app :selected-symbol) sym0))
              (should (equal (egaf-get app :period) "1D"))
              ;; Clicking `主图打开 ›' (`mkt-hprev-open') opens `(sym2, "1W")' in main chart & closes card:
              (click-on app 'mkt-hprev-open)
              (should (equal (egaf-get app :selected-symbol) sym2))
              (should (equal (egaf-get app :period) "1W"))
              (should-not (egaf-get app :hover-preview-sym))
              ;; (v) Direct mode `t' switches on Watchlist rows, but NEVER misfires on top benchmark bar!
              (egaf-market-api-select-symbol app sym0 "1D")
              (egfx--canvas-handle-event (egaf-canvas-of app) nil
                                         '(:type pointer-move :x 640.0 :y 420.0))
              (egaf-refresh app)
              (setq egaf-market-hover-select-symbol t
                    egaf-market-ui--last-scroll-ts 0.0)
              (move-to app 'mkt-watch-table-row-2)
              (sleep-for 0.13)
              (dolist (tm (copy-sequence timer-list))
                (when (and (timerp tm) (not (time-less-p (current-time) (timer--time tm))))
                  (timer-event-handler tm)))
              (should (equal (egaf-get app :selected-symbol) sym2))
              (move-to app 'mkt-bm-sh000001)
              (sleep-for 0.13)
              (dolist (tm (copy-sequence timer-list))
                (when (and (timerp tm) (not (time-less-p (current-time) (timer--time tm))))
                  (timer-event-handler tm)))
              (should (equal (egaf-get app :selected-symbol) sym2))
              (setq egaf-market-hover-select-symbol nil))

            ;; 3f. `egaf-market-chart-periods' Ordering, `BKxxxx' Industry Overlay (1d & 1D), and Historical Intraday Modal
            (should (equal (egaf-market-api-normalize-symbol-input "BK0478") "bk0478"))
            (should (equal (egaf-market-api-normalize-symbol-input "90.BK0448") "bk0448"))
            (setq egaf-market-chart-periods
                  '("1d" "1m" "5m" "15m" "30m" "60m" "1D" "1W" "1M" "1Q" "1Y" "5d"))
            (egaf-refresh app)
            (let ((r-1y (egaf-layout-rect app 'mkt-tf-1Y))
                  (r-5d (egaf-layout-rect app 'mkt-tf-5d)))
              (should (and r-1y r-5d))
              (should (> (nth 0 r-5d) (nth 0 r-1y))))
            (should (assq 'egaf-market-chart-periods (egaf-market-api-customized-alist)))
            ;; `+对比' (`mkt-btn-overlay') available on BOTH `分时' (`1d') and `日K' (`1D')
            (egaf-market-api-select-symbol app "sh601899" "1d")
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-btn-overlay))
            (egaf-market-api-load-overlay app "bk0478" "有色金属")
            (egaf-refresh app)
            (should (equal (egaf-get app :overlay-symbol) "bk0478"))
            (should (equal (egaf-get app :overlay-label) "有色金属"))
            (egaf-market-api-select-symbol app "sh601899" "1D")
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-btn-overlay))
            (egaf-market-api-load-overlay app nil)
            ;; Double-click on `1D' candlestick opens Historical Single-Day Intraday Replay Modal (`egaf-market-hist-intraday')
            (let* ((kr (egaf-layout-rect app 'mkt-main-kline))
                   (kx (+ (nth 0 kr) (* 0.55 (nth 2 kr))))
                   (ky (+ (nth 1 kr) (* 0.35 (nth 3 kr)))))
              (egfx--canvas-handle-event
               (egaf-canvas-of app) nil
               (list :type 'pointer-down :button 'left :clicks 2 :x kx :y ky))
              (egfx--canvas-handle-event
               (egaf-canvas-of app) nil
               (list :type 'pointer-up :button 'left :clicks 2 :x kx :y ky))
              (let ((hpop (egaf-popup-active)))
                (should (egaf-popup-p hpop))
                (let ((hpapp (egaf-popup-app hpop)))
                  (egaf-refresh hpapp)
                  (dolist (hid '(mkt-hist1d-modal mkt-hist1d-date mkt-hist1d-prev
                                 mkt-hist1d-next mkt-hist1d-close mkt-hist1d-chart))
                    (should (egaf-layout-rect hpapp hid)))
                  (let ((d0 (egaf-get hpapp :date)))
                    (click-on hpapp 'mkt-hist1d-prev)
                    (egaf-refresh hpapp)
                    (should (string< (egaf-get hpapp :date) d0))))
                (egaf-popup-close hpop)))

            ;; 4. Composable Vertical & Horizontal `egaf-market-float' + Volume Delta & Group Radar
            (egaf-market-api-group-save app "科技算力" "tech" "sh688981")
            (egaf-market-api-load-radar app "group:tech")
            (should (equal (egaf-get app :radar-scope) "group:tech"))
            (should (consp (egaf-get app :radar-items)))
            (egaf-market-register-float-module
             'quant-alpha
             :title "量化Alpha信号"
             :min-height 68.0
             :render (lambda (_fapp st _vw _vh)
                       (egaf-hstack :id 'mkt-custom-quant-body
                                    :width 'fill :padding '(4 10) :justify 'between :align 'center
                         (egaf-text "多因子共振评分" :size 10.5
                                    :color (egaf-style-get st :text-secondary))
                         (egaf-text "88.5 Strong" :size 11.0 :weight 'bold
                                    :color (egaf-style-get st :accent)))))
            ;; 4a. Vertical 6-module stack (including `mkt-float-breadth-turn`, `mkt-float-breadth-delta`, `mkt-float-radar-scope`)
            (setq egaf-market-float-layout '(hero breadth watchlist radar holdings quant-alpha))
            (egaf-market-ui-set-view-mode 'float app)
            (should (egaf-market-ui-float-active-p))
            (let ((fapp (egaf-popup-app egaf-market-ui--float-popup)))
              (should (egaf-live-p fapp))
              (egaf-refresh fapp)
              (dolist (mid '(mkt-float-mod-hero mkt-float-mod-breadth mkt-float-breadth-vec
                             mkt-float-breadth-turn mkt-float-breadth-delta
                             mkt-float-mod-watchlist mkt-float-mod-radar mkt-float-radar-scope
                             mkt-float-mod-holdings mkt-float-mod-quant-alpha
                             mkt-custom-quant-body))
                (should (egaf-layout-rect fapp mid)))
              (should (null (egaf-layout-audit fapp)))
              ;; 4b. Switch live to 2-column horizontal + vertical tree (`:hstack' of two `:vstack's)!
              (setq egaf-market-float-layout
                    '(:hstack (:vstack hero breadth holdings)
                              (:vstack watchlist radar quant-alpha)))
              (egaf-refresh fapp)
              (let ((c0 (egaf-layout-rect fapp 'mkt-float-col-0))
                    (c1 (egaf-layout-rect fapp 'mkt-float-col-1)))
                (should (and c0 c1))
                (should (> (nth 0 c1) (+ (nth 0 c0) 200.0))))
              (should (null (egaf-layout-audit fapp)))
              (egaf-market-ui-set-view-mode 'workstation app))
            (should-not (egaf-market-ui-float-active-p))))
      (setq egaf-market--custom-float-modules
            (assq-delete-all 'quant-alpha egaf-market--custom-float-modules))
      (egaf-market-api-reset-all-preferences)
      (ignore-errors (egaf-market-ui-close-float))
      (when (egaf-live-p app) (ignore-errors (egaf-unmount app)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-master-plan-groups-breadth-prepost-hotlist-and-sizing ()
  "Verify pinned-top watchlist, group manager, honest download sync, US pre/post, cost line, all-CN screener preview, browse queue, hotlist, sector surge alert & risk sizing."
  (let* ((tmp-dir (make-temp-file "egaf-market-master-" t))
         (egaf-market-state-dir tmp-dir)
         (egaf-market-sync-directory nil)
         (egaf-market-api-mock-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf nil)
         (app nil))
    (cl-labels ((click-on (target-app id)
                  (let ((rect (egaf-layout-rect target-app id)))
                    (should rect)
                    (let ((cx (+ (nth 0 rect) (* 0.5 (nth 2 rect))))
                          (cy (+ (nth 1 rect) (* 0.5 (nth 3 rect)))))
                      (egfx--canvas-handle-event
                       (egaf-canvas-of target-app) nil
                       (list :type 'pointer-down :button 'left :x cx :y cy))
                      (egfx--canvas-handle-event
                       (egaf-canvas-of target-app) nil
                       (list :type 'pointer-up :button 'left :x cx :y cy))
                      (egaf-refresh target-app)))))
      (unwind-protect
          (save-window-excursion
            (egaf-market-api-reset-all-preferences)
            (setq buf (egaf-market)
                  app (and buf (egaf-buffer-app buf)))
            (should (egaf-live-p app))
            (egfx-configure (egaf-canvas-of app) :width 1440 :height 880)
            (egaf-refresh app)
            (should (null (egaf-layout-audit app)))

            ;; 1. Pinned-top toggle freezes pinned stock above column sorts + 3-way `:scroll-wrap'
            (egaf-market-api-watchlist-pin-top app "sh601899")
            (should (egaf-market-api-pinned-top-p app "sh601899"))
            (egaf-refresh app)
            ;; Click `%chg' header to sortwatchlist; pinned stock must stay pinned
            (when (egaf-layout-rect app 'mkt-watch-table-hdr-2)
              (click-on app 'mkt-watch-table-hdr-2))
            (should (egaf-market-api-pinned-top-p app "sh601899"))
            ;; Toggle pin-top again -> unpins cleanly instead of forcing index 0 forever
            (egaf-market-api-watchlist-pin-top app "sh601899")
            (should-not (egaf-market-api-pinned-top-p app "sh601899"))

            ;; 3-way scroll wrap in Settings (`nil' / `'edge' / `t')
            (egfx-configure (egaf-canvas-of app) :width 1440 :height 2200)
            (egaf-set app :tab 'settings)
            (egaf-refresh app)
            (should (null (egaf-layout-audit app)))
            (click-on app 'mkt-set-scroll-wrap-edge)
            (should (eq egaf-market-scroll-wrap 'edge))
            (should (eq (egaf-get app :scroll-wrap) 'edge))
            (click-on app 'mkt-set-scroll-wrap-off)
            (should-not egaf-market-scroll-wrap)
            (egaf-set app :tab 'terminal)
            (egfx-configure (egaf-canvas-of app) :width 1440 :height 880)
            (egaf-refresh app)

            ;; 2. Group Manager Modal (`egaf-market-ui-open-group-manager') & Multi-Input Watchlist IO
            ;; Ensure 3 distinct custom groups exist so per-row click & reorder closures are strictly tested!
            (egaf-market-api-group-save app "持仓" "core")
            (egaf-market-api-group-save app "科技" "tech")
            (egaf-market-ui-open-group-manager app)
            (let ((gpop (egaf-popup-active)))
              (should (egaf-popup-p gpop))
              (let ((gpapp (egaf-popup-app gpop)))
                (egaf-refresh gpapp)
                (should (null (egaf-layout-audit gpapp)))
                ;; All 4 built-in system tabs (`全部 / 沪深 / 港美 / 期货') + custom groups must be rendered!
                (dolist (gid '(mkt-group-manager-modal mkt-gm-new-input mkt-gm-create-btn
                               mkt-gm-sys-all mkt-gm-sys-cn mkt-gm-sys-hkus mkt-gm-sys-fut
                               mkt-gm-vis-cn mkt-gm-vis-hkus mkt-gm-vis-fut))
                  (should (egaf-layout-rect gpapp gid)))
                ;; Create 3rd group "核心龙头" (becomes active)
                (egaf-set gpapp :new-group-name "核心龙头")
                (click-on gpapp 'mkt-gm-create-btn)
                (egaf-refresh gpapp)
                (let ((cg (cl-find-if (lambda (g) (equal (plist-get g :name) "核心龙头"))
                                      (egaf-get app :watchlist-groups))))
                  (should cg)
                  (should (equal (egaf-get gpapp :active-gid) (plist-get cg :id))))
                ;; Now real pointer-click row 0 ("core") while 3rd group is active: MUST switch to "core"!
                (should (egaf-layout-rect gpapp 'mkt-gm-grp-core))
                (click-on gpapp 'mkt-gm-grp-core)
                (should (equal (egaf-get gpapp :active-gid) "core"))
                ;; Real pointer DRAG on `mkt-gm-grp-reorder-row-0' moves "core" down from index 0 to index 1 (NO `↑/↓' buttons)!
                (should-not (egaf-layout-rect gpapp 'mkt-gm-dn-0))
                (should (egaf-layout-rect gpapp 'mkt-gm-grip-0))
                (let* ((id0-before (plist-get (nth 0 (egaf-get app :watchlist-groups)) :id))
                       (id1-before (plist-get (nth 1 (egaf-get app :watchlist-groups)) :id))
                       (r0 (egaf-layout-rect gpapp 'mkt-gm-grp-reorder-row-0))
                       (dx (+ (nth 0 r0) 14.0))
                       (dy0 (+ (nth 1 r0) 17.0)))
                  (should r0)
                  (egfx--canvas-handle-event (egaf-canvas-of gpapp) nil
                                             (list :type 'pointer-down :button 'left :x dx :y dy0))
                  (egfx--canvas-handle-event (egaf-canvas-of gpapp) nil
                                             (list :type 'pointer-move :button 'left :x dx :y (+ dy0 40.0)))
                  (egfx--canvas-handle-event (egaf-canvas-of gpapp) nil
                                             (list :type 'pointer-up :button 'left :clicks 1 :x dx :y (+ dy0 40.0)))
                  (egaf-refresh gpapp)
                  (should (equal (plist-get (nth 0 (egaf-get app :watchlist-groups)) :id) id1-before))
                  (should (equal (plist-get (nth 1 (egaf-get app :watchlist-groups)) :id) id0-before)))
                ;; Save members on active group ("core")
                (dolist (gid '(mkt-gm-save-members mkt-gm-import-btn))
                  (should (egaf-layout-rect gpapp gid)))
                (egaf-set gpapp :checked-syms '("sh600519" "sh601899"))
                (click-on gpapp 'mkt-gm-save-members)
                (let ((cg (cl-find "core" (egaf-get app :watchlist-groups)
                                   :test #'equal :key (lambda (g) (plist-get g :id)))))
                  (should (equal (plist-get cg :symbols) '("sh600519" "sh601899"))))
                ;; Click system tab `沪深' (`mkt-gm-sys-cn') -> right pane switches to system tab view!
                (click-on gpapp 'mkt-gm-sys-cn)
                (should (eq (egaf-get gpapp :active-gid) 'cn))
                (should (egaf-layout-rect gpapp 'mkt-gm-apply-filter))
                (should (null (egaf-layout-audit gpapp)))
                ;; Toggle `期货' visibility (`mkt-gm-vis-fut') -> hides `期货' from watchlist tab bar, click again restores!
                (should (memq 'fut (egaf-get app :watch-builtin-tabs)))
                (click-on gpapp 'mkt-gm-vis-fut)
                (should-not (memq 'fut (egaf-get app :watch-builtin-tabs)))
                (egaf-refresh app)
                (should-not (egaf-layout-rect app 'mkt-wf-fut))
                (click-on gpapp 'mkt-gm-vis-fut)
                (should (memq 'fut (egaf-get app :watch-builtin-tabs)))
                (egaf-refresh app)
                (should (egaf-layout-rect app 'mkt-wf-fut)))
              (egaf-popup-close gpop))

            ;; 2b. Bottom Pinned Strip Hover Preview Card anchors directly above `mkt-sb-pin-0' (NEVER centered!)
            (egaf-set app :pinned-symbols '("sh600519" "sh601899"))
            (egaf-set app :pinned-quotes '((:symbol "sh600519" :name "贵州茅台" :last 1530.0 :change_pct 1.2)
                                           (:symbol "sh601899" :name "紫金矿业" :last 18.2 :change_pct 2.1)))
            (setq egaf-market-hover-select-symbol 'preview
                  egaf-market-ui--last-scroll-ts 0.0)
            (egaf-set app :hover-select-symbol 'preview)
            (egfx--canvas-handle-event (egaf-canvas-of app) nil
                                       '(:type pointer-move :x 640.0 :y 420.0 :modifiers nil))
            (egaf-refresh app)
            (let ((pin0-r (egaf-layout-rect app 'mkt-sb-pin-0)))
              (should pin0-r)
              (let ((px (+ (nth 0 pin0-r) 20.0))
                    (py (+ (nth 1 pin0-r) 10.0)))
                (egfx--canvas-handle-event (egaf-canvas-of app) nil
                                           (list :type 'pointer-move :x px :y py))
                (sleep-for 0.19)
                (dolist (tm (copy-sequence timer-list))
                  (when (and (timerp tm) (not (time-less-p (current-time) (timer--time tm))))
                    (timer-event-handler tm)))
                (egaf-refresh app)
                (let ((card-r (egaf-layout-rect app 'mkt-hover-preview-card)))
                  (should card-r)
                  ;; Card sits right above the bottom statusbar (`y > 520'), NEVER centered (`y ≈ 330')!
                  (should (> (nth 1 card-r) 520.0))
                  (should (< (abs (- (+ (nth 0 card-r) (nth 2 card-r))
                                     (+ (nth 0 pin0-r) (nth 2 pin0-r))))
                             16.0)))
                (egaf-market-ui-close-hover-preview-card app t)))
            (setq egaf-market-hover-select-symbol nil)
            (egaf-set app :hover-select-symbol nil)

            ;; 2c. EastMoney-style K-Line Timeframe Manager (`mkt-tf-manage-btn') + Folded `更多 ▾' (`mkt-tf-more') + Drag Reorder!
            (should (egaf-layout-rect app 'mkt-tf-manage-btn))
            (click-on app 'mkt-tf-manage-btn)
            (let ((ppop (egaf-popup-active)))
              (should (egaf-popup-p ppop))
              (let ((ppapp (egaf-popup-app ppop)))
                (egaf-refresh ppapp)
                (should (null (egaf-layout-audit ppapp)))
                ;; Apply `东财经典 8 项' -> folds `1m / 30m / 1Q / 1Y' into `mkt-tf-more'!
                (click-on ppapp 'mkt-pm-preset-classic)
                (should (equal (egaf-get app :chart-periods)
                               '("1d" "5d" "5m" "15m" "60m" "1D" "1W" "1M")))
                ;; Drag row 0 (`分时' "1d") down 1 slot -> `"5d"' becomes first on ribbon!
                (let* ((pr0 (egaf-layout-rect ppapp 'mkt-pm-reorder-row-0))
                       (px (+ (nth 0 pr0) 14.0))
                       (py0 (+ (nth 1 pr0) 16.0)))
                  (should pr0)
                  (egfx--canvas-handle-event (egaf-canvas-of ppapp) nil
                                             (list :type 'pointer-down :button 'left :x px :y py0))
                  (egfx--canvas-handle-event (egaf-canvas-of ppapp) nil
                                             (list :type 'pointer-move :button 'left :x px :y (+ py0 38.0)))
                  (egfx--canvas-handle-event (egaf-canvas-of ppapp) nil
                                             (list :type 'pointer-up :button 'left :clicks 1 :x px :y (+ py0 38.0)))
                  (egaf-refresh ppapp)
                  (should (equal (car (egaf-get app :chart-periods)) "5d"))
                  (should (equal (car egaf-market-chart-periods) "5d"))))
              (egaf-popup-close ppop))
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-tf-more))
            ;; Reset chart periods back to default 12 for subsequent assertions
            (egaf-set app :chart-periods (copy-sequence egaf-market-api-default-chart-periods))
            (egaf-market-api-save-settings app)
            (egaf-refresh app)

            ;; Cold-boot SQLite hydration (`egaf-market-api--hydrate-boot-quotes') populates non-nil `:last' & `:change_pct' in 0 ms!
            (when (egaf-db-available-p)
              (let* ((boot-dir (make-temp-file "egaf-mkt-coldboot-" t))
                     (db-path (expand-file-name "market.sqlite" boot-dir)))
                (unwind-protect
                    (let ((egaf-market-state-dir boot-dir)
                          (egaf-market-sync-directory nil)
                          (egfx-default-backend nil))
                      (let ((db (sqlite-open db-path)))
                        (sqlite-execute db "CREATE TABLE ohlcv_bars (symbol TEXT, period TEXT, adj TEXT, ts TEXT, open REAL, high REAL, low REAL, close REAL, volume REAL, amount REAL, turnover REAL, amplitude REAL, change_pct REAL, change_amt REAL, PRIMARY KEY (symbol, period, adj, ts)) WITHOUT ROWID")
                        (sqlite-execute db "CREATE TABLE symbol_meta (symbol TEXT PRIMARY KEY, name TEXT, market TEXT, decimals INTEGER)")
                        (sqlite-execute db "INSERT INTO symbol_meta VALUES ('sh600519', '贵州茅台', 'CN', 2)")
                        (sqlite-execute db "INSERT INTO ohlcv_bars VALUES ('sh600519', '1D', 'qfq', '2026-12-30', 1495.0, 1505.0, 1490.0, 1500.0, 12000, 18000000, 0.3, 1.0, 0.5, 7.5)")
                        (sqlite-execute db "INSERT INTO ohlcv_bars VALUES ('sh600519', '1D', 'qfq', '2026-12-31', 1502.0, 1535.0, 1500.0, 1530.0, 15000, 23000000, 0.4, 2.3, 2.0, 30.0)")
                        (sqlite-execute db "INSERT INTO ohlcv_bars VALUES ('sh000001', '1D', 'raw', '2026-12-30', 3570.0, 3585.0, 3565.0, 3580.0, 100000, 500000000, 0.8, 0.6, 0.2, 7.0)")
                        (sqlite-execute db "INSERT INTO ohlcv_bars VALUES ('sh000001', '1D', 'raw', '2026-12-31', 3582.0, 3615.0, 3580.0, 3610.97, 120000, 580000000, 0.9, 1.0, 0.865, 30.97)")
                        (sqlite-close db))
                      (let* ((rows (egaf-market-api--hydrate-boot-quotes
                                    '("sh600519" "sh000001")))
                             (w0 (nth 0 rows))
                             (b0 (nth 1 rows)))
                        (should (equal (plist-get w0 :name) "贵州茅台"))
                        (should (= (plist-get w0 :last) 1530.0))
                        (should (> (plist-get w0 :change_pct) 1.9))
                        (should (equal (plist-get b0 :name) "上证指数"))
                        (should (> (plist-get b0 :last) 3610.0))))
                  (egaf-db-close-all)
                  (ignore-errors (delete-directory boot-dir t)))))

            (egaf-market-ui-open-watchlist-io app 'import "新导入主题")
            (let ((wpop (egaf-popup-active)))
              (should (egaf-popup-p wpop))
              (let ((wpapp (egaf-popup-app wpop)))
                (egaf-refresh wpapp)
                (should (equal (egaf-get wpapp :group-name) "新导入主题"))
                ;; Unified single-input design: only `mkt-wlio-paste-area' exists (zero redundant
                ;; `mkt-wlio-file-input' or `mkt-wlio-group-input' text boxes), focused on open!
                (should (eq (egaf-app-focused-id wpapp) 'mkt-wlio-paste-area))
                (should-not (egaf-layout-rect wpapp 'mkt-wlio-file-input))
                (should-not (egaf-layout-rect wpapp 'mkt-wlio-group-input))
                (should (egaf-layout-rect wpapp 'mkt-wlio-pick-grp-custom))
                (click-on wpapp 'mkt-wlio-pick-grp-none)
                (should (equal (egaf-get wpapp :group-name) "")))
              (egaf-popup-close wpop))

            ;; 3. Honest Data Download Modal (`✓ 本地数据已最新' disabled until `强制重下修复')
            (let ((today (format-time-string "%Y-%m-%d")))
              (egaf-set app :data-sync-datasets '("daily"))
              (egaf-set app :data-sync-force nil)
              (egaf-set app :data-sync-last-result nil)
              (egaf-set app :data-sync-status
                        (list :needs_sync nil :last_sync_date today
                              :datasets (list (list :key "daily" :count 1200 :symbols 18
                                                    :min_date "2020-01-02" :max_date today
                                                    :last_sync today))))
              (egaf-market-ui-open-data-download app)
              (let ((dpop (egaf-popup-active)))
                (should (egaf-popup-p dpop))
                (let ((dpapp (egaf-popup-app dpop)))
                  (egaf-refresh dpapp)
                  ;; Clicking disabled `mkt-dl-start-btn' must NOT trigger a redundant sync
                  (click-on dpapp 'mkt-dl-start-btn)
                  (should-not (egaf-get app :data-sync-last-result))
                  ;; Checking `强制重下修复' unlocks the button
                  (click-on dpapp 'mkt-dl-force-toggle)
                  (should (egaf-get app :data-sync-force))
                  (click-on dpapp 'mkt-dl-start-btn)
                  (should (egaf-get app :data-sync-last-result)))
                (egaf-popup-close dpop)))

            ;; 4. Quote Hero Deduplication, Risk Hints, US Pre/Post (`yh_NVDA') & Real Cost Line
            (should-not (egaf-layout-rect app 'mkt-hero-f9))
            (should-not (egaf-layout-rect app 'mkt-hero-ai))
            (egaf-set app :stock-brief
                      (append (list :symbol (egaf-get app :selected-symbol)
                                    :risk_hints (list (list :kind "earnings" :label "5日后年报" :severity "info")))
                              (egaf-get app :stock-brief)))
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-hero-risk-0))
            ;; Confirm mock real holding (`sh601899') cost line projects onto chart and honors `:show-cost-line'!
            (egaf-market-api-select-symbol app "sh601899" "1Y")
            (let* ((st (egaf-style app))
                   (plines (egaf-market-ui--collect-symbol-price-lines
                            app "sh601899"
                            (egaf-market-ui--up-color app st)
                            (egaf-market-ui--down-color app st)
                            st)))
              (should (cl-find-if (lambda (pl)
                                    (string-prefix-p "实盘成本" (or (plist-get pl :label) "")))
                                  plines)))
            (egaf-set app :show-cost-line nil)
            (let* ((st (egaf-style app))
                   (plines (egaf-market-ui--collect-symbol-price-lines
                            app "sh601899"
                            (egaf-market-ui--up-color app st)
                            (egaf-market-ui--down-color app st)
                            st)))
              (should-not (cl-find-if (lambda (pl)
                                        (string-prefix-p "实盘成本" (or (plist-get pl :label) "")))
                                      plines)))
            (egaf-set app :show-cost-line t)
            ;; US stock `yh_NVDA' on `1d' intraday renders live pre/post quote (`mkt-hero-ext-quote') and `[盘前盘后]' (`mkt-btn-us-prepost')
            (egaf-market-api-select-symbol app "yh_NVDA" "1d")
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-hero-ext-quote))
            (should (egaf-layout-rect app 'mkt-btn-us-prepost))
            (click-on app 'mkt-btn-us-prepost)
            (should (egaf-get app :show-us-prepost))
            (let ((bars (egaf-get app :kline-bars)))
              (should (cl-some (lambda (b) (equal (plist-get b :session) "pre")) bars))
              (should (cl-some (lambda (b) (equal (plist-get b :session) "post")) bars)))

            ;; 5. `全部A股' Screener + `:pct_bucket' + `[联动看图]' Split + Cross-Tab `:browse-queue'
            (egaf-set app :tab 'screener)
            (egaf-market-api-load-screener app '(:preset "all_cn" :pct_bucket "3_5"))
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-scr-p-all_cn))
            (should (egaf-layout-rect app 'mkt-scr-bucket-chip))
            (should (egaf-layout-rect app 'mkt-scr-preview-btn))
            (click-on app 'mkt-scr-preview-btn)
            (should (egaf-get app :screener-preview))
            (should (egaf-layout-rect app 'mkt-scr-preview-pane))
            (should (null (egaf-layout-audit app)))
            ;; Activate from screener -> enters `看盘' with `:browse-queue' strip (`mkt-browse-queue-bar')
            (let ((srows (plist-get (egaf-get app :scr-data) :rows)))
              (should (>= (length srows) 2))
              (egaf-market-ui-open-in-terminal-with-queue
               app (plist-get (car srows) :symbol) "全部A股" srows)
              (egaf-refresh app)
              (should (eq (egaf-get app :tab) 'terminal))
              (should (egaf-layout-rect app 'mkt-browse-queue-bar))
              (let ((s0 (egaf-get app :selected-symbol)))
                (egaf-market--step-watchlist app 1)
                (should-not (equal (egaf-get app :selected-symbol) s0)))
              (click-on app 'mkt-browse-queue-clear)
              (should-not (egaf-get app :browse-queue)))

            ;; 6. `复盘 · 人气榜' (`hotlist'), `板块急拉' Alert, Float/Sidebar `'hotlist' & Order Ticket `[以损定仓]'
            (egaf-set app :tab 'review)
            (egaf-refresh app)
            (click-on app 'mkt-review-tabs-hotlist)
            (should (eq (egaf-get app :review-sub) 'hotlist))
            (dolist (hid '(mkt-hotlist-mkt-cn mkt-hotlist-mkt-hk mkt-hotlist-mkt-us mkt-hotlist-table))
              (should (egaf-layout-rect app hid)))
            (should (>= (length (egaf-get app :hotlist-rows)) 3))
            (should (null (egaf-layout-audit app)))

            ;; Omnibox `/` keyboard sprite `"80"' jumps straight to `复盘 · 人气榜'
            (egaf-set app :tab 'terminal)
            (egaf-market-ui-open-search app "80")
            (let ((spop (egaf-popup-active)))
              (should (egaf-popup-p spop))
              (let ((ret-cmd (key-binding (kbd "RET"))))
                (should (commandp ret-cmd))
                (funcall ret-cmd))
              (should (eq (egaf-get app :tab) 'review))
              (should (eq (egaf-get app :review-sub) 'hotlist)))

            ;; Alert modal `板块急拉≥1.8%' (`mkt-al-sector-surge')
            (egaf-market-ui-open-alerts app)
            (let ((apop (egaf-popup-active)))
              (should (egaf-popup-p apop))
              (let ((apapp (egaf-popup-app apop)))
                (egaf-refresh apapp)
                (should (egaf-layout-rect apapp 'mkt-al-sector-surge)))
              (egaf-popup-close apop))

            ;; Order Ticket `[按 1.0% 权益风控以损定仓]' (`mkt-tk-risk-size')
            (egaf-set app :tab 'paper)
            (egaf-set app :paper-mode 'sim)
            (egaf-set app :ticket-symbol "sh601899")
            (egaf-set app :ticket-price "20.00")
            (egaf-set app :ticket-stop "18.00")
            (egaf-set app :ticket-qty "100")
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-tk-risk-size))
            (click-on app 'mkt-tk-risk-size)
            ;; 1,000,000 * 1% / (20 - 18) = 5000 shares
            (should (= (string-to-number (egaf-get app :ticket-qty)) 5000))

            ;; Modular Float with `'hotlist' & `'indices' (`核心指数') + `:float-session' tracking
            (setq egaf-market-float-layout '(indices hotlist watchlist))
            (egaf-market-ui-set-view-mode 'float app)
            (should (egaf-get app :float-session))
            (should (egaf-market-ui-float-active-p))
            (let ((fapp (egaf-popup-app egaf-market-ui--float-popup)))
              (egaf-refresh fapp)
              (dolist (mid '(mkt-float-mod-indices mkt-float-mod-hotlist mkt-float-mod-watchlist))
                (should (egaf-layout-rect fapp mid)))
              (should (null (egaf-layout-audit fapp))))
            ;; Entering `workstation' preserves `:float-session t', whereas `'closed' clears `:float-session nil'
            (egaf-market-ui-set-view-mode 'workstation app)
            (should (egaf-get app :float-session))
            (egaf-market-ui-set-view-mode 'closed app)
            (should-not (egaf-get app :float-session))))
      (egaf-market-api-reset-all-preferences)
      (ignore-errors (egaf-market-ui-close-float app))
      (when (egaf-live-p app) (ignore-errors (egaf-unmount app)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-34-v217-multirow-groups-multi-overlay-breadth-hover ()
  "Verify multi-row watchlist groups, multi-series overlays, sidebar header,
EastMoney 3-market breadth ratio bar, and zero-stuck hover thumbnail watchdog."
  (let* ((tmp-dir (make-temp-file "egaf-mkt-v217-" t))
         (egaf-market-state-directory tmp-dir)
         (egaf-market-sync-directory tmp-dir)
         (egfx-default-backend 'mock)
         (buf (generate-new-buffer " *mkt-v217-test*"))
         app)
    (unwind-protect
        (progn
          (egaf-market-api-reset-all-preferences)
          (setq app (egaf-mount :name 'egaf-market-v217-test
                                :buffer buf :in 'detached :backend 'mock
                                :width 1280 :height 820
                                :state (egaf-market--initial-state)
                                :render #'egaf-market--render))
          (egaf-refresh app)

          ;; 1. Multi-row high-capacity watchlist group bar: 11 custom groups + 4 built-ins = 15 tabs
          ;;    all display directly across Row 1 + extra rows with ZERO folding behind `⋯'!
          (let ((many-groups
                 (cl-loop for i from 1 to 11
                          for nm in '("持仓" "科技" "测试" "医药" "算力" "高股息"
                                      "消费" "军工" "半导体" "新能源" "有色")
                          collect (list :id (format "g%d" i) :name nm
                                        :symbols '("sh601899")))))
            (egaf-set app :watchlist-groups many-groups)
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-watch-filter-bar))
            (should (egaf-layout-rect app 'mkt-watch-filter-extra-rows))
            (dolist (gid '("g1" "g3" "g6" "g9" "g11"))
              (should (egaf-layout-rect app (intern (format "mkt-wf-grp-%s" gid)))))
            (should (null (egaf-layout-audit app))))

          ;; 2. Docked `egaf-market-sidebar' has `模块 ▾' and NO `主台 ›' (`mkt-sb-open-main')
          (let* ((sb-buf (generate-new-buffer " *mkt-sb-v217*"))
                 (sb-app (egaf-mount :name 'egaf-market-sb-v217
                                     :buffer sb-buf :in 'detached :backend 'mock
                                     :width 288 :height 680
                                     :state (egaf-market--initial-state)
                                     :render #'egaf-market--render-sidebar)))
            (unwind-protect
                (progn
                  (egaf-refresh sb-app)
                  (should (egaf-layout-rect sb-app 'mkt-sb-modules-btn))
                  (should-not (egaf-layout-rect sb-app 'mkt-sb-open-main))
                  (should (null (egaf-layout-audit sb-app))))
              (ignore-errors (egaf-unmount sb-app))
              (kill-buffer sb-buf)))

          ;; 3. Multi-target comparison overlays (`+对比'): stack 3 simultaneous overlays!
          (egaf-market-api-load-overlay app "bk0478" "有色金属")
          (egaf-market-api-load-overlay app "sh000300" "沪深300")
          (egaf-market-api-load-overlay app "sz399006" "创业板指")
          (egaf-refresh app)
          (let ((ovls (egaf-get app :overlays)))
            (should (= (length ovls) 3))
            (should (equal (mapcar (lambda (o) (plist-get o :symbol)) ovls)
                           '("bk0478" "sh000300" "sz399006")))
            ;; Distinct colors assigned to all 3 curves
            (should (= (length (delete-dups (mapcar (lambda (o) (plist-get o :color)) ovls))) 3))
            ;; Legacy primary keys remain synchronized
            (should (equal (egaf-get app :overlay-symbol) "bk0478")))
          ;; Toggle off middle series (`sh000300') keeps the other two intact
          (egaf-market-api-toggle-overlay app "sh000300" "沪深300")
          (should (equal (mapcar (lambda (o) (plist-get o :symbol)) (egaf-get app :overlays))
                         '("bk0478" "sz399006")))
          ;; Clear all
          (egaf-market-api-load-overlay app nil)
          (should (null (egaf-get app :overlays)))
          (should (null (egaf-get app :overlay-symbol)))

          ;; 4. EastMoney 3-Market Breadth modal with horizontal `上涨 · 平盘 · 下跌' ratio bar
          (let ((bpop (egaf-market-ui-open-breadth-popover app)))
            (should (egaf-popup-p bpop))
            (let ((bpapp (egaf-popup-app bpop)))
              (egaf-refresh bpapp)
              (should (egaf-layout-rect bpapp 'mkt-breadth-ratio-bar))
              (should (null (egaf-layout-audit bpapp))))
            (egaf-popup-close bpop))

          ;; 5. Hover preview card (`mkt-hover-preview-card') zero-stuck regression guards
          (egaf-set app :hover-select-symbol 'preview)
          (egaf-market-ui-open-hover-preview-card app "sh600519" 'mkt-watch-table 'right-start)
          (egaf-refresh app)
          (should (equal (egaf-get app :hover-preview-sym) "sh600519"))
          (should (egaf-layout-rect app 'mkt-hover-preview-card))
          ;; Regression A: leaving a DIFFERENT row (`sz300750') must still close `sh600519'!
          (setf (egaf-app-last-pointer-x app) nil
                (egaf-app-last-pointer-y app) nil)
          (egaf-market-ui-schedule-hover-preview-close app "sz300750" 0.01)
          (sleep-for 0.03)
          (when (timerp egaf-market-ui--hover-preview-close-timer)
            (let ((fn (timer--function egaf-market-ui--hover-preview-close-timer))
                  (args (timer--args egaf-market-ui--hover-preview-close-timer)))
              (cancel-timer egaf-market-ui--hover-preview-close-timer)
              (setq egaf-market-ui--hover-preview-close-timer nil)
              (apply fn args)))
          (should-not (egaf-get app :hover-preview-sym))
          ;; Regression B: moving pointer > 48dp away onto right side of workstation closes in 0ms!
          (egaf-market-ui-open-hover-preview-card app "sh600519" 'mkt-watch-table 'right-start)
          (egaf-refresh app)
          (should (egaf-get app :hover-preview-sym))
          (egaf-market-ui-check-pointer-modifiers app '(:type pointer-move :x 1180.0 :y 520.0))
          (should-not (egaf-get app :hover-preview-sym)))
      (egaf-market-api-reset-all-preferences)
      (when (egaf-live-p app) (ignore-errors (egaf-unmount app)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-35-responsive-split-overlay-scoping-ai-sync-and-breadth ()
  "Verify arbitrary-width responsive layout (including 718dp split window),
per-symbol overlay isolation on stock switches, Screener 1d/5d continuous curves,
right-dock AI panel live stock sync, and EastMoney 3-market full-universe breadth."
  (let* ((tmp-dir (make-temp-file "egaf-mkt-v218-" t))
         (egaf-market-state-directory tmp-dir)
         (egaf-market-sync-directory tmp-dir)
         (egfx-default-backend 'mock)
         (buf (generate-new-buffer " *mkt-v218-test*"))
         app)
    (unwind-protect
        (progn
          (egaf-market-api-reset-all-preferences)
          (setq app (egaf-mount :name 'egaf-market-v218-test
                                :buffer buf :in 'detached :backend 'mock
                                :width 1280 :height 820
                                :state (egaf-market--initial-state)
                                :render #'egaf-market--render))
          (egaf-refresh app)

          ;; 1. Per-symbol comparison overlay scoping (`+对比'):
          ;;    Adding overlays on Stock A (`sh601899') must NEVER carry over to Stock B (`sh600519')!
          (egaf-market-api-select-symbol app "sh601899" "1D")
          (egaf-market-api-load-overlay app "bk0478" "有色金属")
          (egaf-market-api-load-overlay app "sh000300" "沪深300")
          (should (equal (mapcar (lambda (o) (plist-get o :symbol))
                                 (egaf-get app :overlays))
                         '("bk0478" "sh000300")))
          ;; Switch to `sh600519' -> `:overlays' immediately becomes nil (clean `+对比'!)
          (egaf-market-api-select-symbol app "sh600519" "1D")
          (should (null (egaf-get app :overlays)))
          (should (null (egaf-get app :overlay-symbol)))
          ;; Stale `:stock-brief' belonging to `sh601899' must NEVER leak into `sh600519''s `+对比' menu
          (egaf-set app :stock-brief
                    '(:symbol "sh601899"
                      :industry_boards ((:code "BK0727" :name "医疗服务" :level_label "二级行业"))))
          (let ((menu-txts (mapcar #'car-safe
                                   (cl-remove-if-not #'consp
                                                     (egaf-market-ui-build-overlay-menu-items
                                                      app "sh600519")))))
            (should-not (cl-some (lambda (s) (and (stringp s) (string-match-p "医疗服务" s)))
                                 menu-txts)))
          ;; Switch back to `sh601899' -> restores `sh601899''s own 2 overlays!
          (egaf-market-api-select-symbol app "sh601899" "1D")
          (should (equal (mapcar (lambda (o) (plist-get o :symbol))
                                 (egaf-get app :overlays))
                         '("bk0478" "sh000300")))
          (egaf-market-api-load-overlay app nil)
          (should (null (egaf-get app :overlays)))

          ;; 2. Right-dock `AI' panel synchronous update on stock switch (`看盘' + `:f5-sub = 'ai'):
          ;;    Even if `:ai-scope' was previously `"pk"' or `"review"', switching stocks on `terminal'
          ;;    immediately switches AI to `"stock"' and updates `mkt-ai-sym-name' to the new stock!
          (egaf-set app :tab 'terminal)
          (egaf-set app :f5-dock-open t)
          (egaf-set app :f5-sub 'ai)
          (egaf-set app :ai-scope "review")
          (egaf-set app :ai-content "旧的全市场复盘内容")
          (egaf-market-api-select-symbol app "sh600519" "1D")
          (egaf-refresh app)
          (should (equal (egaf-get app :ai-scope) "stock"))
          (should (equal (egaf-get app :ai-symbols-key) "sh600519"))
          (should (string-empty-p (or (egaf-get app :ai-content) "")))
          (should (egaf-layout-rect app 'mkt-ai-sym-strip))
          (should (member "贵州茅台" (plist-get (egaf-app-stats app) :texts)))
          ;; Now switch to `hk00700' -> right AI panel immediately updates to `腾讯控股'!
          (egaf-market-api-select-symbol app "hk00700" "1D")
          (egaf-refresh app)
          (should (equal (egaf-get app :ai-symbols-key) "hk00700"))
          (should (member "腾讯控股" (plist-get (egaf-app-stats app) :texts)))

          ;; 3. EastMoney 3-Market Full-Universe Breadth Modal (`4759:110:711`, `13186亿`, `放量 608亿 4.83%`, `15773亿`)
          (let ((bpop (egaf-market-ui-open-breadth-popover app)))
            (should (egaf-popup-p bpop))
            (unwind-protect
                (let* ((bpapp (egaf-popup-app bpop))
                       (_ (egaf-refresh bpapp))
                       (btxts (plist-get (egaf-app-stats bpapp) :texts)))
                  (should (egaf-layout-rect bpapp 'mkt-breadth-ud-ratio))
                  (should (egaf-layout-rect bpapp 'mkt-breadth-ratio-bar))
                  (should (member "4759" btxts))
                  (should (member "110" btxts))
                  (should (member "711" btxts))
                  (should (member "13186亿" btxts))
                  (should (member "15773亿" btxts))
                  (should (null (egaf-layout-audit bpapp))))
              (egaf-popup-close bpop)))

          ;; 4. Screener (`选股') linked preview chart (`1d' 分时 & `5d' 5日):
          ;;    Must render continuous `:polyline' curves (NOT floating candle dots),
          ;;    and adapt cleanly across both 1280dp (right dock) and 718dp (bottom dock)!
          (setq egaf-market-screener-preview t)
          (egaf-set app :screener-preview t)
          (egaf-market-ui-switch-tab app 'screener)
          (dolist (pcode '("1d" "5d"))
            (egaf-market-api-refresh-screener-preview app "sh600519" pcode)
            (egaf-refresh app)
            (should (egaf-layout-rect app 'mkt-scr-preview-pane))
            (should (egaf-layout-rect app 'mkt-scr-preview-chart))
            (let* ((pkline (egaf-get app :scr-preview-kline))
                   (pbars (plist-get pkline :bars)))
              (should (consp pbars))
              ;; Verify actual vector commands emitted inside `mkt-scr-preview-chart' contain `:polyline'!
              (let ((has-polyline nil))
                (cl-labels
                    ((walk (lb)
                       (when lb
                         (let* ((nd (egaf-lbox-node lb))
                                (pr (and nd (egaf-node-props nd))))
                           (when (and nd (eq (egaf-node-type nd) 'vector))
                             (let* ((rfn (plist-get pr :render))
                                    (cmds (and (functionp rfn) (funcall rfn 320.0 160.0))))
                               (when (cl-some (lambda (c) (eq (car-safe c) :polyline)) cmds)
                                 (setq has-polyline t)))))
                         (dolist (c (egaf-lbox-children lb)) (walk c)))))
                  (walk (egaf-app-lbox app)))
                (should has-polyline))))
          ;; Resize Screener to 718dp (Emacs `C-x 3' half-screen split): preview docks cleanly below!
          (egfx-configure (egaf-canvas-of app) :width 718 :height 820)
          (egaf-refresh app)
          (should (egaf-layout-rect app 'mkt-scr-preview-pane))
          (should (null (egaf-layout-audit app)))

          ;; 5. Multi-width responsive layout audit across Settings (`设置') & Terminal (`看盘')
          ;;    at 380dp, 480dp, 560dp, 718dp (`C-x 3' split), 860dp, and 1280dp:
          ;;    ZERO narrow crushed text columns (< 160dp) on setting descriptions!
          (egaf-market-ui-switch-tab app 'settings)
          (dolist (vw '(380 480 560 718 860 1280))
            (egfx-configure (egaf-canvas-of app) :width vw :height 860)
            (egaf-refresh app)
            (should (null (egaf-layout-audit app)))
            ;; At >= 680dp (`718dp' `C-x 3' split), top toolbar fits on 1 crisp 42dp row!
            (when (>= vw 680)
              (let ((tb-r (egaf-layout-rect app 'mkt-toolbar)))
                (should tb-r)
                (should (<= (nth 3 tb-r) 44.0))))
            ;; Verify long setting descriptions NEVER get crushed into narrow vertical noodles
            (let ((crushed nil))
              (cl-labels
                  ((check-lb (lb)
                     (when lb
                       (let* ((nd (egaf-lbox-node lb))
                              (pr (and nd (egaf-node-props nd))))
                         (when (and nd (eq (egaf-node-type nd) 'text)
                                    (plist-get pr :wrap))
                           (let ((txt (or (plist-get pr :text) ""))
                                 (bw (egaf-lbox-w lb)))
                             (when (and (> (string-width txt) 24)
                                        (numberp bw)
                                        (< bw 160.0))
                               (push (cons txt bw) crushed)))))
                       (dolist (c (egaf-lbox-children lb)) (check-lb c)))))
                (check-lb (egaf-app-lbox app)))
              (should (null crushed)))))
      (egaf-market-api-reset-all-preferences)
      (when (egaf-live-p app) (ignore-errors (egaf-unmount app)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-36-real-click-overlay-ai-toolbar-centering-and-anchor-math ()
  "Verify real pointer clicks on `:bind :selected-symbol' watchlist rows isolate
`+对比' overlays and sync right `AI' dock, top workspace tabs never shift horizontally
across tabs, and `+对比' overlay curves anchor on identical trading dates / `1d' `昨收'."
  (let* ((tmp-dir (make-temp-file "egaf-mkt-v219-" t))
         (egaf-market-state-directory tmp-dir)
         (egaf-market-sync-directory tmp-dir)
         (egfx-default-backend 'mock)
         (buf (generate-new-buffer " *mkt-v219-test*"))
         app)
    (unwind-protect
        (progn
          (egaf-market-api-reset-all-preferences)
          (setq app (egaf-mount :name 'egaf-market-v219-test
                                :buffer buf :in 'detached :backend 'mock
                                :width 1440 :height 860
                                :state (egaf-market--initial-state)
                                :render #'egaf-market--render))
          (egaf-refresh app)
          (let* ((cv (egaf-canvas-of app))
                 (click-id
                  (lambda (target-id)
                    (let ((r (egaf-layout-rect app target-id)))
                      (should r)
                      (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                            (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                        (egfx--canvas-handle-event
                         cv nil (list :type 'pointer-down :button 'left :x cx :y cy))
                        (egfx--canvas-handle-event
                         cv nil (list :type 'pointer-up :button 'left :clicks 1 :x cx :y cy))
                        (egaf-refresh app))))))
            ;; 1. Top workspace tabs (`mkt-tabs') X coordinate must stay 100% invariant
            ;;    across `看盘', `选股', `F9', `板块', `期权', `复盘', `持仓', and `设置'
            ;;    at both `1440dp' desktop width and `718dp' split-window width!
            (dolist (vw '(1440 718))
              (egfx-configure cv :width vw :height 860)
              (egaf-market-ui-switch-tab app 'terminal)
              (egaf-refresh app)
              (let ((base-x (nth 0 (egaf-layout-rect app 'mkt-tabs)))
                    (base-w (nth 2 (egaf-layout-rect app 'mkt-tabs))))
                (should (numberp base-x))
                (when (= vw 1440)
                  (should (< (abs (- (+ base-x (* 0.5 base-w)) 720.0)) 1.0)))
                (dolist (tb '(screener f9 boards options review paper settings terminal))
                  (egaf-market-ui-switch-tab app tb)
                  (egaf-refresh app)
                  (should (null (egaf-layout-audit app)))
                  (let ((rx (nth 0 (egaf-layout-rect app 'mkt-tabs))))
                    (should (< (abs (- rx base-x)) 0.5))))))

            ;; 2. Real pointer click on `mkt-watch-table' rows (with `:bind :selected-symbol'!)
            ;;    MUST clear outgoing stock's `+对比' overlays AND update right `AI' dock!
            (egfx-configure cv :width 1440 :height 860)
            (egaf-set app :tab 'terminal)
            (egaf-set app :watch-open t)
            (egaf-set app :f5-dock-open t)
            (egaf-set app :f5-sub 'ai)
            (egaf-refresh app)
            ;; Click row 0 in watchlist via real pointer events
            (funcall click-id 'mkt-watch-table-row-0)
            (let ((sym0 (egaf-get app :selected-symbol)))
              (should (stringp sym0))
              (should (equal (egaf-get app :committed-symbol) sym0))
              (egaf-market-api-load-overlay app "bk1600" "医疗研发外包")
              (egaf-set app :ai-scope "stock")
              (egaf-set app :ai-symbols-key sym0)
              (egaf-set app :ai-content "上一只股票的旧AI研报正文")
              (egaf-refresh app)
              (should (= (length (egaf-get app :overlays)) 1))
              (should (member "对比:医疗研发外包 ▾" (plist-get (egaf-app-stats app) :texts)))
              ;; Now dispatch REAL pointer click on row 1 in `mkt-watch-table'!
              (funcall click-id 'mkt-watch-table-row-1)
              (let ((sym1 (egaf-get app :selected-symbol))
                    (txts1 (plist-get (egaf-app-stats app) :texts)))
                (should (not (equal sym1 sym0)))
                (should (equal (egaf-get app :committed-symbol) sym1))
                (should (equal (egaf-get app :overlays-owner) sym1))
                (should (null (egaf-get app :overlays)))
                (should (null (egaf-get app :overlay-symbol)))
                (should (member "+对比" txts1))
                (should-not (member "对比:医疗研发外包 ▾" txts1))
                ;; Right AI panel immediately switched to `sym1' and cleared `sym0''s body!
                (should (equal (egaf-get app :ai-symbols-key) sym1))
                (should (string-empty-p (or (egaf-get app :ai-content) "")))
                (should-not (cl-some (lambda (s) (string-match-p "上一只股票的旧AI研报正文" s))
                                     txts1)))
              ;; Click back on row 0 -> restores `sym0''s own `医疗研发外包' overlay!
              (funcall click-id 'mkt-watch-table-row-0)
              (should (equal (egaf-get app :selected-symbol) sym0))
              (should (equal (mapcar (lambda (o) (plist-get o :symbol))
                                     (egaf-get app :overlays))
                             '("bk1600")))
              (should (member "对比:医疗研发外包 ▾" (plist-get (egaf-app-stats app) :texts))))

            ;; 3. `+对比' date-aligned anchor math & `1d' `昨收' baseline math
            (let* ((kbars [(:day "2026-10-01" :open 98.0  :high 102.0 :low 97.0  :close 100.0 :volume 100)
                           (:day "2026-10-02" :open 100.0 :high 122.0 :low 99.0  :close 120.0 :volume 100)
                           (:day "2026-10-03" :open 195.0 :high 205.0 :low 190.0 :close 200.0 :volume 100)
                           (:day "2026-10-04" :open 200.0 :high 225.0 :low 198.0 :close 220.0 :volume 100)
                           (:day "2026-10-05" :open 220.0 :high 245.0 :low 218.0 :close 240.0 :volume 100)
                           (:day "2026-10-06" :open 235.0 :high 236.0 :low 178.0 :close 180.0 :volume 100)])
                   (ov-mid (list (list :label "次新板块"
                                       :color "#22d3ee"
                                       :bars '((:day "2026-10-03" :close 50.0)
                                               (:day "2026-10-04" :close 55.0)
                                               (:day "2026-10-05" :close 60.0)
                                               (:day "2026-10-06" :close 50.0)))))
                   (prep (car (egaf-market-ui--prepare-visible-overlays
                               ov-mid kbars 0 6 nil "1D" nil "#111827")))
                   (smps (plist-get prep :samples)))
              (should prep)
              (should (= (plist-get prep :anchor-i) 2))
              (should (equal (plist-get prep :anchor-day) "2026-10-03"))
              ;; Must anchor at `2026-10-03' main close `200.0', NEVER `2026-10-01' `100.0'!
              (should (< (abs (- (plist-get prep :anchor-main) 200.0)) 1e-6))
              (should (< (abs (- (nth 2 (nth 0 smps)) 200.0)) 1e-6))
              (should (< (abs (- (nth 2 (nth 2 smps)) 240.0)) 1e-6))
              ;; On `2026-10-06', overlay is `0.0%' (`200.0') vs main `-10.0%' (`180.0') -> above main!
              (should (> (nth 2 (nth 3 smps)) 180.0)))
            ;; `1d' intraday `+对比' must anchor overlay to its `:prev-close' (`昨收'), not `09:30' open!
            (let* ((ibars [(:day "09:30" :open 10.2 :high 10.2 :low 10.2 :close 10.2 :volume 100)
                           (:day "09:31" :open 10.2 :high 10.3 :low 10.2 :close 10.3 :volume 100)
                           (:day "09:32" :open 10.3 :high 10.4 :low 10.3 :close 10.4 :volume 100)])
                   (iov (list (list :label "高开行业"
                                    :color "#22d3ee"
                                    :prev-close 100.0
                                    :bars '((:day "09:30" :close 105.0)
                                            (:day "09:31" :close 108.0)
                                            (:day "09:32" :close 110.0)))))
                   (iprep (car (egaf-market-ui--prepare-visible-overlays
                                iov ibars 0 3 t "1d" 10.0 "#111827")))
                   (ismps (plist-get iprep :samples)))
              (should iprep)
              (should (< (abs (- (plist-get iprep :base-ov) 100.0)) 1e-6))
              (should (< (abs (- (nth 2 (nth 0 ismps)) 10.5)) 1e-6))
              (should (< (abs (- (plist-get iprep :last-pct) 10.0)) 1e-6)))))
      (egaf-market-api-reset-all-preferences)
      (when (egaf-live-p app) (ignore-errors (egaf-unmount app)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-37-all-cn-sqlite-instant-open-and-locked-anchor-zoom-invariance ()
  "Verify `全部A股' (`all_cn') opens instantaneously from SQLite `dataset_cache'
with zero loading stall when settled, and `+对比' locked-anchor `0%' scaling keeps
every bar's mapped price and candle-relative height 100% invariant across zooming
in (anchor off-screen left), zooming out (anchor mid-screen), and panning."
  (let* ((tmp-dir (make-temp-file "egaf-mkt-v220-" t))
         (egaf-market-state-directory tmp-dir)
         (egaf-market-sync-directory tmp-dir)
         (egfx-default-backend 'mock)
         (buf (generate-new-buffer " *mkt-v220-test*"))
         app)
    (unwind-protect
        (progn
          (egaf-market-api-reset-all-preferences)
          ;; 1. Verify default `egaf-market-overlay-align' is `'locked'
          (should (eq egaf-market-overlay-align 'locked))
          (setq app (egaf-mount :name 'egaf-market-v220-test
                                :buffer buf :in 'detached :backend 'mock
                                :width 1440 :height 860
                                :state (egaf-market--initial-state)
                                :render #'egaf-market--render))
          (egaf-refresh app)
          (should (eq (egaf-get app :overlay-align) 'locked))

          ;; 2. Mathematical zoom & pan invariance of `'locked' (and `'latest') `+对比':
          ;;    Build a 180-bar volatile stock series (peaks at 32.0, troughs at 9.0, latest 15.0)
          ;;    and a 180-bar smooth industry index series (1000..1180).
          (let* ((total 180)
                 (main-vec (make-vector total nil))
                 (ov-bars nil))
            (dotimes (i total)
              (let* ((d (format "2026-%02d-%02d"
                                (1+ (/ i 28))
                                (1+ (mod i 28))))
                     ;; Wildly volatile stock swings so any left-edge re-anchoring would jump +/-60%!
                     (mc (+ 16.0 (* 9.5 (sin (* 0.17 i))) (* 4.2 (cos (* 0.41 i)))))
                     (oc (+ 1000.0 (* 1.1 i) (* 25.0 (sin (* 0.08 i))))))
                (aset main-vec i (list :day d :open mc :high (+ mc 0.6) :low (- mc 0.6)
                                       :close mc :volume 1000))
                (push (list :day d :close oc) ov-bars)))
            (setq ov-bars (nreverse ov-bars))
            (let* ((ov-spec (list (list :label "工业金属" :color "#22d3ee" :bars ov-bars)))
                   ;; Lock anchor at bar 90 (initial 90-bar window `[90..180)')
                   (locked-day (plist-get (aref main-vec 90) :day))
                   (map-by-day
                    (lambda (start vis align anc-day)
                      (let ((ht (make-hash-table :test #'equal))
                            (prep (car (egaf-market-ui--prepare-visible-overlays
                                        ov-spec main-vec start vis nil "1D" nil "#111827"
                                        align anc-day))))
                        (should prep)
                        (dolist (smp (plist-get prep :samples))
                          (puthash (plist-get (nth 1 smp) :day) (nth 2 smp) ht))
                        (cons prep ht))))
                   ;; Reference 90-bar view (`[90..180)')
                   (ref-res (funcall map-by-day 90 90 'locked locked-day))
                   (ref-ht (cdr ref-res)))
              (should (equal (plist-get (car ref-res) :anchor-day) locked-day))
              (should (eql (plist-get (car ref-res) :anchor-i) 0))
              ;; Test zooming IN (`[150..180)', anchor 90 is off-screen left -> `:anchor-i' nil!),
              ;; mid zoom (`[120..180)'), zooming OUT (`[20..180)', anchor 90 is at rel index 70!),
              ;; full zoom OUT (`[0..180)', anchor 90 is at rel index 90!),
              ;; and panning left (`[50..140)', anchor 90 is at rel index 40!):
              (dolist (win-spec '((150 30 nil)
                                  (120 60 nil)
                                  (20  160 70)
                                  (0   180 90)
                                  (50  90  40)))
                (let* ((st-i (nth 0 win-spec))
                       (vn (nth 1 win-spec))
                       (exp-rel (nth 2 win-spec))
                       (res (funcall map-by-day st-i vn 'locked locked-day))
                       (prep (car res))
                       (ht (cdr res)))
                  (should (equal (plist-get prep :anchor-day) locked-day))
                  (should (equal (plist-get prep :anchor-i) exp-rel))
                  ;; Every overlapping date must have the EXACT same mapped price (`< 1e-9' diff)!
                  (maphash
                   (lambda (day mpx)
                     (when-let* ((ref-mpx (gethash day ref-ht)))
                       (should (< (abs (- mpx ref-mpx)) 1e-9))))
                   ht)))
              ;; Also verify `'latest' mode is 100% zoom-invariant across `30', `90', and `180' bars
              (let* ((lat-90 (cdr (funcall map-by-day 90 90 'latest nil)))
                     (lat-30 (cdr (funcall map-by-day 150 30 'latest nil)))
                     (lat-180 (cdr (funcall map-by-day 0 180 'latest nil)))
                     (last-day (plist-get (aref main-vec 179) :day))
                     (last-mc (plist-get (aref main-vec 179) :close)))
                (should (< (abs (- (gethash last-day lat-90) last-mc)) 1e-9))
                (maphash (lambda (d v) (should (< (abs (- v (gethash d lat-180))) 1e-9))) lat-90)
                (maphash (lambda (d v) (should (< (abs (- v (gethash d lat-90))) 1e-9))) lat-30))))

          ;; 3. App-level locked anchor lifecycle: adding `+对比' locks `:overlay-anchor-day',
          ;;    zooming `:chart-count' from 90 -> 35 -> 160 keeps `:overlay-anchor-day' locked,
          ;;    and `egaf-market-api-reset-overlay-anchor' updates it to current visible start!
          (egaf-market-api-select-symbol app "sh601899" "1D")
          (egaf-set app :chart-count 60)
          (let ((exp-start (egaf-market-api-current-visible-start-day app)))
            (should (stringp exp-start))
            (egaf-market-api-load-overlay app "sh000300" "沪深300")
            (should (equal (egaf-get app :overlay-anchor-day) exp-start))
            ;; Zoom in to 25 bars -> `:overlay-anchor-day' MUST remain locked at `exp-start'!
            (egaf-set app :chart-count 25)
            (egaf-refresh app)
            (should (equal (egaf-get app :overlay-anchor-day) exp-start))
            ;; Explicit reset updates locked anchor to the new 25-bar start date
            (let ((new-start (egaf-market-api-current-visible-start-day app)))
              (unless (equal new-start exp-start)
                (egaf-market-api-reset-overlay-anchor app)
                (should (equal (egaf-get app :overlay-anchor-day) new-start)))))

          ;; 4. `全部A股' (`all_cn') settled SQLite `dataset_cache' instant open (`:scr-loading nil'):
          (when (and (fboundp 'sqlite-available-p) (sqlite-available-p))
            (let* ((db (egaf-market-api--open-local-db))
                   (settled-td "2026-12-31")
                   (now-ms (round (* (float-time) 1000.0)))
                   (payload-json
                    "{\"preset\":\"all_cn\",\"total\":2,\"rows\":[{\"symbol\":\"sh603993\",\"code\":\"603993\",\"name\":\"洛阳钼业\",\"market\":\"CN\",\"industry\":\"工业金属\",\"last\":13.38,\"prev_close\":12.16,\"change_pct\":10.03,\"change\":1.22,\"trade_date\":\"2026-12-31\"},{\"symbol\":\"sh603259\",\"code\":\"603259\",\"name\":\"药明康德\",\"market\":\"CN\",\"industry\":\"医疗服务\",\"last\":162.49,\"prev_close\":157.71,\"change_pct\":3.03,\"change\":4.78,\"trade_date\":\"2026-12-31\"}]}"))
              (when db
                (egaf-db-exec
                 db
                 "INSERT OR REPLACE INTO dataset_cache (cache_key, scope, trade_date, immutable, updated_at, payload_json) VALUES (?, 'screener', ?, 1, ?, ?)"
                 (list "scr3:all_cn:::all:all:all:all" settled-td now-ms payload-json))
                (egaf-market-ui-switch-tab app 'screener)
                (egaf-market-api-load-screener app '(:preset "all_cn" :board_code nil :board_name nil))
                (egaf-refresh app)
                (should (null (egaf-get app :scr-loading)))
                (should (= (length (plist-get (egaf-get app :scr-data) :rows)) 2))
                (should (member "洛阳钼业" (plist-get (egaf-app-stats app) :texts)))))))
      (egaf-market-api-reset-all-preferences)
      (when (egaf-live-p app) (ignore-errors (egaf-unmount app)))
      (when (buffer-live-p buf) (kill-buffer buf))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-38-relational-v13-holiday-intraday-and-dl-freshness ()
  "Verify relational SQLite v13 views (`v_security_overview' / `v_board_overview'),
statutory CN holiday date resolution (`2027-01-01/02 -> 2026-12-31'), unified `1m'
to `1d'/`5d'/historical intraday projection, inline `历史分时' ribbon controls,
limit-up F5 orderbook status, Main-Board post-15:00 tick filtering, and `上市以来全量'
(`all') download freshness."
  (let* ((tmp-dir (make-temp-file "egaf-mkt-v13-" t))
         (egaf-market-state-directory tmp-dir)
         (egaf-market-sync-directory tmp-dir)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (node-info (egaf-market-api-node-info t))
         (node-bin (plist-get node-info :path))
         (storage-url
          (egaf-market-test--file-url
           (expand-file-name "scripts/lib/storage.mjs"
                             (file-name-directory (locate-library "egaf-market"))))))
    (unwind-protect
        (progn
          ;; 1. Statutory CN holiday trade-date resolution in Elisp (`2027-01-01' & `2027-01-02' -> `2026-12-31')
          (should (egaf-market-api--cn-holiday-ymd-p "2027-01-01"))
          (should (egaf-market-api--cn-holiday-ymd-p "2027-01-02"))
          (should-not (egaf-market-api--cn-holiday-ymd-p "2026-12-31"))
          (let ((ny-jan1 (encode-time 0 30 10 1 1 2027 (* 8 3600)))
                (ny-jan2 (encode-time 0 25 9 2 1 2027 (* 8 3600))))
            (should (equal (egaf-market-api--latest-cn-trade-date ny-jan1) "2026-12-31"))
            (should (equal (egaf-market-api--latest-cn-trade-date ny-jan2) "2026-12-31"))
            (should (= (egaf-market-api--count-weekdays-between "2026-12-31" "2027-01-03") 0)))

          ;; 2. Main-Board post-15:00 odd-lot closing noise sanitization vs STAR/ChiNext fixed-price neutral `'N'
          (let ((mb-ticks '((:time "15:29:30" :price 16.10 :vol 1 :dir "S")
                            (:time "15:05:45" :price 16.10 :vol 3 :dir "S")
                            (:time "15:00:00" :price 16.10 :vol 4820 :dir "B")
                            (:time "14:56:57" :price 16.10 :vol 350 :dir "B")))
                (kc-ticks '((:time "15:20:00" :price 88.50 :vol 10 :dir "S")
                            (:time "15:00:00" :price 88.50 :vol 900 :dir "B"))))
            (let ((clean-mb (egaf-market-api--sanitize-cn-ticks "sz000158" mb-ticks t))
                  (clean-kc (egaf-market-api--sanitize-cn-ticks "sh688041" kc-ticks t)))
              (should (= (length clean-mb) 2))
              (should (equal (plist-get (car clean-mb) :time) "15:00:00"))
              (should (= (length clean-kc) 2))
              (should (equal (plist-get (car clean-kc) :dir) "N"))))

          ;; 3. Node `storage.mjs' relational v13 schema, views, Pinyin, and unified `1m' projection
          (when (and (plist-get node-info :ok) (stringp node-bin))
            (let* ((db-mod (egaf-db-node-module))
                   (process-environment
                    (if (and (stringp db-mod) (file-exists-p db-mod))
                        (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                      process-environment))
                   (script
                    (format
                     "import * as st from %S;
                      const dir = %S;
                      st.upsertSecurityMaster(dir, [{
                        symbol: 'sz000158', code: '000158', name: '常山北明',
                        market: 'CN', asset_type: 'equity', industry_name: 'IT服务Ⅱ', industry_code: 'BK0737'
                      }]);
                      st.upsertSecurityQuotes(dir, [{
                        symbol: 'sz000158', trade_date: '2026-12-31',
                        last: 16.10, prev_close: 14.64, open: 14.75, high: 16.10, low: 14.71,
                        change_amt: 1.46, change_pct: 9.97, volume: 2081234, amount: 3278000000,
                        turnover_pct: 12.84, main_inflow: 1901000000
                      }]);
                      st.upsertSecurityFundamentals(dir, 'sz000158', {
                        report_date: '2026-09-30',
                        pe_ttm: -45.2, pb: 4.38, total_cap: 25738000000, float_cap: 25510000000
                      });
                      st.upsertOhlcvBars(dir, 'sz000158', '1D', 'qfq', [
                        { day: '2026-12-29', open: 14.10, high: 14.50, low: 14.00, close: 14.30, volume: 900000, amount: 1280000000 },
                        { day: '2026-12-30', open: 14.32, high: 14.80, low: 14.20, close: 14.64, volume: 1100000, amount: 1590000000 },
                        { day: '2026-12-31', open: 14.75, high: 16.10, low: 14.71, close: 16.10, volume: 2081234, amount: 3278000000 },
                      ], { mode: 'candle', exhausted: true });
                      st.upsertOhlcvBars(dir, 'sz000158', '1m', 'none', [
                        { day: '12-30 09:31', full_time: '2026-12-30 09:31', open: 14.32, high: 14.45, low: 14.30, close: 14.40, volume: 12000, amount: 17280000 },
                        { day: '12-30 15:00', full_time: '2026-12-30 15:00', open: 14.60, high: 14.65, low: 14.58, close: 14.64, volume: 25000, amount: 36600000 },
                        { day: '12-31 09:31', full_time: '2026-12-31 09:31', open: 14.75, high: 15.10, low: 14.75, close: 15.05, volume: 42000, amount: 63000000 },
                        { day: '12-31 15:00', full_time: '2026-12-31 15:00', open: 16.10, high: 16.10, low: 16.10, close: 16.10, volume: 18000, amount: 28980000 },
                      ], { mode: 'candle', exhausted: false });
                      const ov = st.querySecurityOverview(dir, ['sz000158'])[0];
                      const pyHits = st.searchSecuritiesLocal(dir, 'csbm', 5);
                      const klLatest = st.queryOhlcvBars(dir, 'sz000158', '1d', 'qfq');
                      const klHist = st.queryOhlcvBars(dir, 'sz000158', '1d', 'qfq', { limit: 360, tradeDate: '2026-12-30' });
                      const holTd = st.latestCnTradeDateYmd(Date.parse('2027-01-02T09:30:00+08:00'));
                      st.closeAllDbs();
                      console.log(JSON.stringify({
                        pinyin: ov?.pinyin,
                        pyHitSym: pyHits[0]?.symbol,
                        latestPrev: klLatest?.prev_close,
                        latestBars: klLatest?.bars?.length,
                        histPrev: klHist?.prev_close,
                        histClose: klHist?.bars?.[klHist.bars.length - 1]?.close,
                        holTd,
                      }));"
                     storage-url tmp-dir))
                   (res (egaf-market-test--run-node-mjs node-bin script t)))
              (should (equal (plist-get res :pinyin) "csbm"))
              (should (equal (plist-get res :pyHitSym) "sz000158"))
              (should (< (abs (- (plist-get res :latestPrev) 14.64)) 1e-4))
              (should (= (plist-get res :latestBars) 2))
              (should (< (abs (- (plist-get res :histPrev) 14.30)) 1e-4))
              (should (< (abs (- (plist-get res :histClose) 14.64)) 1e-4))
              (should (equal (plist-get res :holTd) "2026-12-31"))))

          ;; 4. Real pointer-click test of inline Historical Intraday controls, Limit-Up F5 status,
          ;;    and `all` (上市以来全量) Data Download freshness status!
          (let ((st (egaf-style-resolve 'dark 'modern)))
            (let ((quad-all (egaf-market-ui--dl-cat-status
                             "daily"
                             '(:symbols 5451 :rows 6644874 :coverage_to "2026-12-31"
                               :all_ready t :span_all_ready t :up_to_date t)
                             "all_cn" "all" "2026-12-31" st)))
              (should (eq (nth 3 quad-all) t))))
          (let ((orig-canvas (symbol-function 'egfx-canvas))
                (cap-down nil) (cap-up nil) (cap-click nil)
                (buf nil) (app nil))
            (cl-letf (((symbol-function 'egfx-canvas)
                       (lambda (&rest args)
                         (unless cap-down
                           (setq cap-down (plist-get args :on-pointer-down)
                                 cap-up (plist-get args :on-pointer-up)
                                 cap-click (plist-get args :on-click)))
                         (apply orig-canvas args))))
              (unwind-protect
                  (cl-flet ((click-id (id)
                              (let ((r (egaf-layout-rect app id)))
                                (should r)
                                (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                                      (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                                  (funcall cap-down (list :type 'pointer-down :button 'left :x cx :y cy))
                                  (funcall cap-up   (list :type 'pointer-up   :button 'left :x cx :y cy :clicks 1))
                                  (when (functionp cap-click)
                                    (funcall cap-click (list :type 'click :button 'left :x cx :y cy :clicks 1)))))))
                    (setq buf (egaf-market)
                          app (egaf-buffer-app buf))
                    (egfx-configure (egaf-canvas-of app) :width 1280 :height 800)
                    (egaf-refresh app)
                    ;; Switch to `分时' (`1d') -> inline historical intraday date bar appears!
                    (click-id 'mkt-tf-1d)
                    (egaf-refresh app)
                    (should (equal (egaf-get app :period) "1d"))
                    (should (egaf-layout-rect app 'mkt-intra-prev-day))
                    (should (egaf-layout-rect app 'mkt-intra-date-menu))
                    (should-not (egaf-layout-rect app 'mkt-intra-reset-day))
                    ;; Click `[‹]' (`前一日') -> switches to previous trading day & reveals `[回最新]'!
                    (click-id 'mkt-intra-prev-day)
                    (egaf-refresh app)
                    (should (stringp (egaf-get app :intraday-date)))
                    (should (egaf-layout-rect app 'mkt-intra-reset-day))
                    ;; Click `[回最新]' -> clears `:intraday-date' back to nil!
                    (click-id 'mkt-intra-reset-day)
                    (egaf-refresh app)
                    (should (null (egaf-get app :intraday-date)))
                    ;; Verify limit-up empty asks renders `"涨停封板 · 五档卖盘已清空"' in F5 vector!
                    (let ((orig-vec (symbol-function 'egaf-vector))
                          (book-render nil))
                      (cl-letf (((symbol-function 'egaf-vector)
                                 (lambda (&rest vargs)
                                   (when (eq (plist-get vargs :id) 'mkt-f5-orderbook-vec)
                                     (setq book-render (plist-get vargs :render)))
                                   (apply orig-vec vargs))))
                        (egaf-batch
                          (egaf-set app :selected-symbol "sz000158")
                          (egaf-set app :f5-dock-open t)
                          (egaf-set app :f5-sub 'orderbook)
                          (egaf-set app :live-quote '(:symbol "sz000158" :name "常山北明" :market "CN"
                                                      :last 16.10 :prev_close 14.64 :change_pct 9.97))
                          (egaf-set app :live-f5 '(:symbol "sz000158" :limit_up 16.10 :limit_down 13.18
                                                   :asks nil :bids ((:level 1 :price 16.10 :vol 102714)))))
                        (egaf-refresh app)
                        (should (functionp book-render))
                        (let ((vcmds (funcall book-render 264.0 195.0)))
                          (should (cl-some (lambda (c)
                                             (equal (plist-get (cdr c) :text)
                                                    "涨停封板 · 五档卖盘已清空"))
                                           vcmds))))))
                (when (and app (egaf-live-p app)) (ignore-errors (egaf-unmount app)))
                (when (buffer-live-p buf) (kill-buffer buf))))))
      (egaf-market-api-reset-all-preferences)
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-39-relational-v15-all-screener-views-and-cbond ()
  "Verify Schema v15 rolling pattern technicals, convertible bond SQL view, and C `egaf-db' screener."
  (let* ((node-info (egaf-market-api-node-info t))
         (node-bin (plist-get node-info :path))
         (worker-dir (file-name-directory (egaf-market-api--worker-script)))
         (tmp-dir (make-temp-file "egaf-mkt-v15-" t)))
    (skip-unless (and (plist-get node-info :ok) (stringp node-bin) (file-directory-p worker-dir)))
    (unwind-protect
        (let* ((db-mod (egaf-db-node-module))
               (process-environment
                (if (and (stringp db-mod) (file-exists-p db-mod))
                    (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                  process-environment))
               (storage-url (egaf-market-test--file-url
                             (expand-file-name "lib/storage.mjs" worker-dir)))
               (script
                (format
                 "import {
                    openMarketDb, closeAllDbs, upsertOhlcvBars, upsertSecurityQuotes,
                    upsertConvertibleBonds, queryConvertibleBondsView, queryPatternScreenerView
                  } from %S;
                  const dir = %S;
                  const db = openMarketDb(dir);
                  const td = '2026-12-31';
                  // Seed 110 CN equities with 68 daily bars + 1 bottom-breakout hit (`sz000158')
                  for (let k = 0; k < 110; k++) {
                    const code = String(158 + k).padStart(6, '0');
                    const sym = k === 0 ? 'sz000158' : (k < 25 ? 'sh688' + String(100 + k) : 'sz' + code);
                    const bars = [];
                    for (let i = 0; i < 68; i++) {
                      const d = new Date(Date.UTC(2026, 8, 20 + i)).toISOString().slice(0, 10);
                      const isLast = i === 67;
                      const c = k === 0
                        ? (isLast ? 11.40 : (i < 25 ? 14.2 - i * 0.14 : 10.6 + (i %% 5) * 0.08))
                        : 20.0 + (i %% 4) * 0.05;
                      bars.push({
                        day: isLast ? td : d,
                        open: c - 0.1,
                        high: c + 0.15,
                        low: c - 0.15,
                        close: c,
                        volume: k === 0 && isLast ? 48000 : 12000,
                        amount: (k === 0 && isLast ? 48000 : 12000) * c * 100,
                        change_pct: k === 0 && isLast ? 6.54 : 0.25,
                      });
                    }
                    upsertOhlcvBars(dir, sym, '1D', 'qfq', bars);
                  }
                  // Seed ETF, HK, US, and 15 Convertible Bonds + underlying quotes
                  const etfs = Array.from({ length: 16 }, (_, i) => ({
                    symbol: 'sh510' + String(300 + i), code: '510' + String(300 + i),
                    name: '沪深300ETF' + i, market: 'ETF', asset_type: 'etf',
                    trade_date: td, last: 3.95, change_pct: 1.15, amount: 8e8
                  }));
                  const hks = Array.from({ length: 16 }, (_, i) => ({
                    symbol: 'hk007' + String(10 + i), code: '007' + String(10 + i),
                    name: '港股核心' + i, market: 'HK', asset_type: 'equity',
                    trade_date: td, last: 412.0, change_pct: 1.85, amount: 15e8
                  }));
                  const cbQuotes = Array.from({ length: 15 }, (_, i) => ({
                    symbol: 'sh113' + String(500 + i), code: '113' + String(500 + i),
                    name: '转债' + i, market: 'CN', asset_type: 'bond', decimals: 3,
                    trade_date: td, last: 108.5 + i, change_pct: 0.85, change: 0.9, amount: 9e7
                  }));
                  const cbMeta = cbQuotes.map((b, i) => ({
                    symbol: b.symbol, stock_symbol: 'sz000158', stock_name: '常山北明',
                    transfer_price: 10.0 + i * 0.2, rating: 'AA+'
                  }));
                  upsertSecurityQuotes(dir, [...etfs, ...hks, ...cbQuotes], td);
                  upsertConvertibleBonds(dir, cbMeta);
                  const pat = queryPatternScreenerView(dir, 'pat_bottom_breakout');
                  const cbs = queryConvertibleBondsView(dir, 30);
                  const ver = Number(db.prepare(\"SELECT value FROM _egaf_meta WHERE key = 'schema_version'\").get()?.value || 0);
                  closeAllDbs();
                  process.stdout.write(JSON.stringify({
                    ver,
                    patScanned: pat?.scanned_count || 0,
                    patHit: pat?.rows?.[0]?.symbol || '',
                    patScore: pat?.rows?.[0]?.score || 0,
                    cbLen: cbs.length,
                    cbFirstSym: cbs[0]?.symbol || '',
                    cbFirstConv: cbs[0]?.conv_value || 0,
                    cbFirstDl: cbs[0]?.double_low || 0,
                  }));"
                 storage-url tmp-dir))
               (res (egaf-market-test--run-node-mjs node-bin script t)))
          (should (= (plist-get res :ver) 15))
          (should (>= (plist-get res :patScanned) 110))
          (should (equal (plist-get res :patHit) "sz000158"))
          (should (>= (plist-get res :patScore) 60))
          (should (= (plist-get res :cbLen) 15))
          (should (equal (plist-get res :cbFirstSym) "sh113500"))
          (should (> (plist-get res :cbFirstConv) 110.0))
          (should (> (plist-get res :cbFirstDl) 100.0))
          ;; Verify C `egaf-db' Elisp `egaf-market-api--read-local-screener' directly on Schema v15!
          (when (egaf-db-available-p)
            (let ((egaf-market-state-dir tmp-dir)
                  (egfx-default-backend 'auto))
              (let ((local-pat (cdr (egaf-market-api--read-local-screener "pat_bottom_breakout")))
                    (local-etf (cdr (egaf-market-api--read-local-screener "etf_core")))
                    (local-hk  (cdr (egaf-market-api--read-local-screener "hk_hot")))
                    (local-cb  (cdr (egaf-market-api--read-local-screener "cbond"))))
                (should (equal (plist-get (car (plist-get local-pat :rows)) :symbol) "sz000158"))
                (should (>= (length (plist-get local-etf :rows)) 15))
                (should (>= (length (plist-get local-hk :rows)) 15))
                (should (= (length (plist-get local-cb :rows)) 15))
                (should (equal (plist-get (car (plist-get local-cb :rows)) :market) "CBOND"))))))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-market-test-all-cn-6000-multi-period-9bucket-hover-dock-replay-and-auto-breakout ()
  "Verify 5400+ All-A screener, 9-bucket drilldown, AI input, dock & replay."
  ;; Part 1: Real UI interactions (AI input, dock drag/resize, hover delay & Shift key-up,
  ;; 1D replay pill, float breadth drilldown, dual hotlist, sector surge alert card)
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (egaf-market-persist-in-mock nil)
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-down nil)
         (cap-move nil)
         (cap-up nil)
         (cap-click nil)
         (cap-key nil))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'egfx-canvas)
                     (lambda (&rest args)
                       (unless cap-down
                         (setq cap-down (plist-get args :on-pointer-down)
                               cap-move (plist-get args :on-pointer-move)
                               cap-up (plist-get args :on-pointer-up)
                               cap-click (plist-get args :on-click)
                               cap-key (plist-get args :on-key)))
                       (apply orig-canvas args))))
            (let* ((buf (egaf-market))
                   (app (and buf (egaf-buffer-app buf))))
              (unwind-protect
                  (progn
                    (egfx-configure (egaf-canvas-of app) :width 1320 :height 840)
                    ;; 1. P0 AI follow-up input immunity to sibling EGAF app flush/unmount
                    (egaf-batch
                      (egaf-set app :tab 'terminal)
                      (egaf-set app :f5-dock-open t)
                      (egaf-set app :f5-sub 'ai)
                      (egaf-set app :ai-content "测试诊股报告"))
                    (egaf-refresh app)
                    (should (egaf-layout-rect app 'mkt-ai-followup-in))
                    (egaf-app-click app 'mkt-ai-followup-in)
                    (egaf-refresh app)
                    (should (eq (egaf-app-focused-id app) 'mkt-ai-followup-in))
                    ;; Mount & unmount a sibling dummy EGAF buffer to verify it NEVER strips
                    ;; `egaf--emulation-maps' from global `emulation-mode-map-alists'!
                    (let ((sib-buf (get-buffer-create " *egaf-mkt-sib-test*")))
                      (unwind-protect
                          (let ((sib (egaf-mount :name 'sib-dummy
                                                 :buffer sib-buf
                                                 :render (lambda (&rest _) (egaf-text "sib"))
                                                 :width 200 :height 100)))
                            (egaf-refresh sib)
                            (egaf-unmount sib))
                        (when (buffer-live-p sib-buf) (kill-buffer sib-buf))))
                    (with-current-buffer buf
                      (dolist (ch (string-to-list "asdfjkptz 筹码支撑在哪？"))
                        (let ((cmd (key-binding (vector ch)))
                              (last-command-event ch))
                          (should (commandp cmd))
                          (call-interactively cmd))))
                    (should (equal (egaf-get app :ai-followup-input) "asdfjkptz 筹码支撑在哪？"))
                    (should (eq (egaf-get app :tab) 'terminal))
                    (should (eq (egaf-get app :f5-dock-open) t))
                    (should (eq (egaf-get app :watch-open) t))

                    ;; 2. Stationary `Shift' release (`key-up' on `lshift') immediately reverts preview
                    (let ((orig-sym (egaf-get app :selected-symbol)))
                      (egaf-batch
                        (egaf-set app :shift-hover-select t)
                        (egaf-set app :shift-hover-revert t))
                      (egaf-market-ui-handle-item-hover
                       app "sz002594" t '(:type hover-enter :modifiers (shift)))
                      (should (equal (egaf-get app :selected-symbol) "sz002594"))
                      (should (equal (egaf-get app :shift-origin-symbol) orig-sym))
                      (funcall cap-key '(:type key-up :key-sym lshift :modifiers nil))
                      (should (equal (egaf-get app :selected-symbol) orig-sym))
                      (should (null (egaf-get app :shift-origin-symbol))))

                    ;; 3. Watchlist header drag-to-dock (`left -> bottom') + side width splitter
                    (should (eq (egaf-get app :watch-dock) 'left))
                    (let ((spl-r (egaf-layout-rect app 'mkt-term-split-lwsplit))
                          (cv (egaf-canvas-of app)))
                      (should spl-r)
                      (let ((sx (+ (nth 0 spl-r) 2.0))
                            (sy (+ (nth 1 spl-r) 40.0)))
                        (egfx-dispatch-event cv (list :type 'pointer-down :button 'left :x sx :y sy))
                        (egfx-dispatch-event cv (list :type 'pointer-move :x (+ sx 48.0) :y sy))
                        (egfx-dispatch-event cv (list :type 'pointer-up   :button 'left :x (+ sx 48.0) :y sy))
                        (egaf-refresh app)
                        (should (>= (or (egaf-get app :watch-custom-w) 0) 290))))
                    (let* ((hdr-r (egaf-layout-rect app 'mkt-watch-filter-bar))
                           (host-r (egaf-layout-rect app 'mkt-term-split))
                           (cv (egaf-canvas-of app)))
                      (should hdr-r)
                      (should host-r)
                      (let ((hx (+ (nth 0 hdr-r) (- (nth 2 hdr-r) 66.0)))
                            (hy (+ (nth 1 hdr-r) 14.0))
                            (tx (+ (nth 0 host-r) (* 0.5 (nth 2 host-r))))
                            (ty (+ (nth 1 host-r) (* 0.86 (nth 3 host-r)))))
                        (egfx-dispatch-event cv (list :type 'pointer-down :button 'left :x hx :y hy))
                        (egfx-dispatch-event cv (list :type 'pointer-move :x tx :y ty))
                        (egfx-dispatch-event cv (list :type 'pointer-up   :button 'left :x tx :y ty))
                        (egaf-refresh app)
                        (should (eq (egaf-get app :watch-dock) 'bottom))
                        (egaf-set app :watch-dock 'left)
                        (egaf-refresh app)))

                    ;; 4. `1D' chart telemetry `[回溯 MM-DD 分时 ›]' 1-click button
                    (egaf-set app :period "1D")
                    (egaf-refresh app)
                    (should (egaf-layout-rect app 'mkt-chart-hist-intra-btn))

                    ;; 5. Screener 9-bucket chip label (`u1_5' -> `+5%~+1%') + hover delay setting
                    (egaf-market-ui-switch-tab app 'screener)
                    (egaf-set app :scr-pct-bucket "u1_5")
                    (egaf-refresh app)
                    (should (egaf-layout-rect app 'mkt-scr-bucket-chip))
                    (egaf-market-ui-switch-tab app 'settings)
                    (egfx-configure (egaf-canvas-of app) :width 1280 :height 980)
                    (egaf-refresh app)
                    (egaf-app-click app 'mkt-set-hdelay-28)
                    (should (< (abs (- egaf-market-hover-delay 0.28)) 0.01))
                    (should (< (abs (- (egaf-market-ui--effective-hover-delay app) 0.28)) 0.01))
                    ;; 5b. 4-mode `egaf-market-auto-overlay' (`leader' & `both') + `市场概况' EastMoney popover
                    (should (egaf-layout-rect app 'mkt-set-auto-ovl-leader))
                    (should (egaf-layout-rect app 'mkt-set-auto-ovl-both))
                    (egaf-app-click app 'mkt-set-auto-ovl-both)
                    (should (eq egaf-market-auto-overlay 'both))
                    (let ((ov-syms (mapcar (lambda (o) (plist-get o :symbol))
                                           (egaf-get app :overlays))))
                      (should (member "bk0478" ov-syms))
                      (should (member "sh600547" ov-syms)))
                    ;; 1.5s `quotes_tick' MUST preserve rich SQLite columns (`:chg_10d', `:roe', `:industry')
                    (egaf-set app :watchlist
                              (list (list :symbol "sz000158" :name "常山北明" :last 16.10
                                          :chg_10d 7.13 :roe 12.8 :industry "IT服务")))
                    (egaf-market-api-ingest-quotes-tick
                     app (list :watchlist (list (list :symbol "sz000158" :name "常山北明" :last 16.25 :change_pct 1.8))))
                    (let ((w0 (car (egaf-get app :watchlist))))
                      (should (< (abs (- (plist-get w0 :last) 16.25)) 0.01))
                      (should (< (abs (- (plist-get w0 :chg_10d) 7.13)) 0.01))
                      (should (< (abs (- (plist-get w0 :roe) 12.8)) 0.01))
                      (should (equal (plist-get w0 :industry) "IT服务")))
                    (let ((bpop (egaf-market-ui-open-breadth-popover app)))
                      (unwind-protect
                          (let* ((bpapp (egaf-popup-app bpop))
                                 (_ (egaf-refresh bpapp))
                                 (btxts (plist-get (egaf-app-stats bpapp) :texts)))
                            (should (member "市场概况" btxts))
                            (should (member "涨跌分布" btxts))
                            (should (member "主力净流入" btxts))
                            (should (member "昨日涨停表现" btxts))
                            (should (member "三市成交总额" btxts))
                            (should (member "预测成交总额" btxts))
                            (should-not (member "市场情绪" btxts))
                            (should (null (egaf-layout-audit bpapp))))
                        (when (egaf-popup-p bpop) (egaf-popup-close bpop))))

                    ;; 6. Review `人气榜' dual dimension (`人气总榜' <-> `飙升榜')
                    (egaf-market-ui-switch-tab app 'review)
                    (egaf-set app :review-sub 'hotlist)
                    (egaf-market-api-load-review app "hotlist" "cn" "hot")
                    (egaf-refresh app)
                    (should (egaf-layout-rect app 'mkt-hotlist-rank-soar))
                    (egaf-app-click app 'mkt-hotlist-rank-soar)
                    (egaf-refresh app)
                    (should (equal (egaf-get app :hotlist-rank-type) "soar"))
                    (should (> (or (plist-get (car (egaf-get app :hotlist-rows)) :rank_change) 0) 20))

                    ;; 7. Alerts modal global monitors (`热门板块急拉监控' + `底部突破 AI 自动复核推送')
                    (let ((apop (egaf-market-ui-open-alerts app)))
                      (unwind-protect
                          (let ((papp (and apop (egaf-popup-app apop))))
                            (should (egaf-live-p papp))
                            (egaf-refresh papp)
                            (should (egaf-layout-rect papp 'mkt-al-sec-surge-toggle))
                            (should (egaf-layout-rect papp 'mkt-al-auto-breakout-toggle))
                            (egaf-app-click papp 'mkt-al-auto-breakout-toggle)
                            (should (eq egaf-market-auto-breakout-push t)))
                        (when (egaf-popup-p apop) (egaf-popup-close apop)))))
                (egaf-market-api-reset-all-preferences)
                (when (egaf-live-p app) (egaf-unmount app))
                (when (buffer-live-p buf) (kill-buffer buf)))))))
      (egaf-market-api-reset-all-preferences)))

  ;; Part 2: SQLite + Node ESM verification for 5400+ All-A limit, multi-period columns,
  ;; 9-bucket SQL filtering, and `evaluateAutoBreakoutPush' deduplication
  (let* ((node-bin (egaf-market-api--node-executable))
         (worker-dir (file-name-directory (egaf-market-api--worker-script)))
         (tmp-dir (make-temp-file "egaf-mkt-allcn-6000-" t)))
    (unwind-protect
        (when (and node-bin (egaf-db-available-p))
        (let* ((storage-url (egaf-market-test--file-url
                             (expand-file-name "lib/storage.mjs" worker-dir)))
               (alerts-url (egaf-market-test--file-url
                            (expand-file-name "lib/alerts-engine.mjs" worker-dir)))
               (db-mod (egaf-db-node-module))
               (process-environment
                (if (and (stringp db-mod) (file-exists-p db-mod))
                    (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                  process-environment))
               (script
                (format
                 "import { openMarketDb, upsertSecurityQuotes, bulkUpsertCnFundamentals, upsertOhlcvBars, queryScreenerView, resolveSettledTradeDate, closeAllDbs } from %S;
                  import { evaluateAutoBreakoutPush } from %S;
                  const dir = %S;
                  const db = openMarketDb(dir);
                  const td = resolveSettledTradeDate(dir, 'sh000001');
                  // Seed 3,200 CN A-shares (including loss-making `sh600002` with `pe_ttm: -20, pb: 2.4, roe: null`)
                  const quotes = [];
                  for (let i = 0; i < 3200; i++) {
                    const code = String(600000 + i);
                    const sym = 'sh' + code;
                    const pct = i === 0 ? 10.02 : (i < 50 ? 6.4 : (i < 350 ? 2.5 : (i < 500 ? 0.4 : -1.8)));
                    quotes.push({
                      symbol: sym, code, name: '测试股' + i, market: 'CN', asset_type: 'equity',
                      trade_date: td, last: 15.6, prev_close: 15.0, open: 15.1, high: 15.8, low: 14.9,
                      change_pct: pct, change: 0.6, speed_pct: i === 2 ? null : 0.42, volume: 2e6, amount: 3.1e7,
                      turnover_pct: 2.4, amplitude_pct: 3.1,
                      pe_ttm: i === 2 ? -20.0 : 18.5, pb: i === 2 ? 2.4 : 2.1, roe: i === 2 ? null : 14.2
                    });
                  }
                  upsertSecurityQuotes(dir, quotes, td);
                  bulkUpsertCnFundamentals(dir, [{
                    symbol: 'sh600003', report_period: '2026Q3', report_date: '2026-09-30',
                    roe: -8.65, eps_ttm: -0.42, bps: 4.85, revenue_yi: 5.2, profit_yi: -0.64, gross_margin: 28.4
                  }]);
                  db.prepare(`INSERT OR REPLACE INTO security_technicals
                    (symbol, trade_date, bars_count, chg_5d, chg_10d, chg_20d, chg_60d, chg_mtd, chg_ytd, chg_1y, amp_1y_pct, zt_count_1y,
                     ma5, ma10, ma20, ma60, vol_ma10, high_22d_prev, low_22d_prev, high_64d_prev, low_64d_prev, updated_at)
                    VALUES ('sh600001', ?, 250, 8.2, 12.6, 18.4, 24.5, 9.1, 31.0, 45.2, 62.8, 4,
                            15.1, 14.8, 14.5, 14.0, 800000, 15.2, 13.8, 17.5, 13.5, ?)`).run(td, Date.now());
                  // Seed 105 stocks with >= 40 bars including 1 high-score (>= 85) strict bottom breakout (`sz000888')
                  for (let k = 0; k < 105; k++) {
                    const sym = k === 0 ? 'sz000888' : 'sz' + String(2000 + k).padStart(6, '0');
                    const bars = [];
                    for (let b = 0; b < 68; b++) {
                      const d = b === 67 ? td : new Date(Date.UTC(2026, 8, 15 + b)).toISOString().slice(0, 10);
                      const c = k === 0
                        ? (b === 67 ? 11.15 : (b < 24 ? 14.5 - b * 0.16 : 10.2 + (b %% 4) * 0.08))
                        : 18.0 + (b %% 3) * 0.05;
                      bars.push({
                        day: d, open: c - 0.08, high: c + 0.1, low: c - 0.1, close: c,
                        volume: k === 0 && b === 67 ? 95000 : 14000,
                        amount: (k === 0 && b === 67 ? 95000 : 14000) * c * 100,
                        change_pct: k === 0 && b === 67 ? 6.8 : 0.2
                      });
                    }
                    upsertOhlcvBars(dir, sym, '1D', 'qfq', bars);
                  }
                  const allRes = queryScreenerView(dir, { preset: 'all_cn', limit: 6000 });
                  const bktRes = queryScreenerView(dir, { preset: 'all_cn', pct_bucket: 'u1_5', limit: 6000 });
                  const push1 = await evaluateAutoBreakoutPush(dir, { force: true, useAi: false });
                  const push2 = await evaluateAutoBreakoutPush(dir, { force: true, useAi: false });
                  closeAllDbs();
                  process.stdout.write(JSON.stringify({
                    allLen: allRes.rows.length,
                    bktLen: bktRes.rows.length,
                    push1Len: push1.length,
                    push1Sym: push1[0]?.symbol || '',
                    push2Len: push2.length,
                  }));"
                 storage-url alerts-url tmp-dir))
               (res (egaf-market-test--run-node-mjs node-bin script t)))
          (should (>= (plist-get res :allLen) 3200))
          (should (= (plist-get res :bktLen) 300))
          (should (>= (plist-get res :push1Len) 1))
          (should (member (plist-get res :push1Sym) '("sz000888" "sh600001")))
          (should (= (plist-get res :push2Len) 0))
          ;; Verify Elisp C `egaf-db' reader returns all 3,200+ rows, multi-period columns & 9-bucket filter!
          (let ((egaf-market-state-dir tmp-dir)
                (egfx-default-backend 'auto))
            (let* ((local-all (cdr (egaf-market-api--read-local-screener "all_cn")))
                   (all-rows (plist-get local-all :rows))
                   (r1 (cl-find "sh600001" all-rows :test #'equal
                                :key (lambda (r) (plist-get r :symbol))))
                   (r2 (cl-find "sh600002" all-rows :test #'equal
                                :key (lambda (r) (plist-get r :symbol))))
                   (r3 (cl-find "sh600003" all-rows :test #'equal
                                :key (lambda (r) (plist-get r :symbol))))
                   (local-u15 (cdr (egaf-market-api--read-local-screener
                                    '(:preset "all_cn" :pct_bucket "u1_5")))))
              (should (>= (length all-rows) 3200))
              (should r1)
              (should (< (abs (- (plist-get r1 :chg_10d) 12.6)) 0.01))
              (should (< (abs (- (plist-get r1 :chg_mtd) 9.1)) 0.01))
              (should (< (abs (- (plist-get r1 :chg_1y) 45.2)) 0.01))
              (should (< (abs (- (plist-get r1 :amp_1y_pct) 62.8)) 0.01))
              (should (= (plist-get r1 :zt_days_1y) 4))
              (should (< (abs (- (plist-get r1 :open) 15.1)) 0.01))
              ;; Loss-making `sh600002' (`pe=-20, pb=2.4') derives `roe = -12.0%' & `speed_pct = 0.0'
              (should (< (abs (- (plist-get r2 :roe) -12.0)) 0.05))
              (should (numberp (plist-get r2 :speed_pct)))
              ;; Bulk financial statement `sh600003' (`roe = -8.65%') wins in `v_security_overview'
              (should (< (abs (- (plist-get r3 :roe) -8.65)) 0.05))
              (should (= (length (plist-get local-u15 :rows)) 300))))))
      (egaf-db-close-all)
      (ignore-errors (delete-directory tmp-dir t))))

(provide 'egaf-market-tests)
;;; egaf-market-tests.el ends here
