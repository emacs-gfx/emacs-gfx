;;; egaf-market.el --- Multi-market F5/F9 research, screener & charting workstation -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.2.21
;; URL: https://github.com/emacs-gfx/egaf-market
;; Keywords: convenience, tools, financial, gui, graphics
;; Package-Requires: ((emacs "29.1") (egfx "0.2.40") (egaf "0.1.40"))

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Eastmoney / Tonghuashun / TradingView-grade multi-market charting (`分时/5日/1分/
;; 分钟/日K/周K/月K/季K/年K', `前复权/不复权/后复权', `MA/BOLL/EMA' + stacked
;; `VOL/MACD/KDJ/RSI' + right-side `CYQ 筹码分布峰' + `画线' trendline rays,
;; Fibonacci retracements & horizontal levels + centered GPU `盘面随手记' timeline
;; notes), live market session badge, `F5' 5-level order book, ticks & intraday
;; anomaly radar,
;; multi-factor & convertible-bond double-low screener, `F9' deep company
;; fundamentals, centered GPU announcement reader & 2-4 stock side-by-side PK,
;; sector/concept treemap, full multi-market Options & Derivatives T-matrix
;; workstation (24+ CN/US underlyings, all expiries & strikes, full Greeks/value/
;; leverage columns, IV Smile, OI Wall & Max Pain, 8-preset multi-leg Payoff
;; diagram, single-contract K-line), 7-view macro/treasury-yield/FX/margin/
;; block-trade/earnings review center, and isolated real broker holdings ledger
;; (`real_holdings.json') + simulated paper/plan/LongPort desk for GNU Emacs 29.1+.
;;
;; Public API
;;
;; Load this package with (require 'egaf-market).  Only the interfaces listed
;; below are supported for external consumers.
;;
;; Variable: egaf-market-default-theme
;; Default visual appearance (`emacs' host OKLCH theme, `dark', or `light').
;;
;; Variable: egaf-market-color-scheme
;; Directional price color convention (`cn' Red-Up/Green-Down or `intl' Green-Up/Red-Down).
;;
;; Variable: egaf-market-font-preset
;; Financial typography preset symbol or `(egaf-typography-pair LATIN CJK)' plist.
;;
;; Variable: egaf-market-ui-scale
;; UI zoom factor (`auto' or numeric scale multiplier `0.5..3.0').
;;
;; Variable: egaf-market-hero-layout
;; Top quote header density (`standard' 2-row header or `sidebar' compact).
;;
;; Variable: egaf-market-benchmark-symbols
;; Ordered list of benchmark/ETF/stock ticker symbols in the pulse bar.
;;
;; Variable: egaf-market-pulse-position
;; Placement of the global benchmark & breadth strip (`top', `bottom', or `hidden').
;;
;; Variable: egaf-market-show-breadth
;; Non-nil displays A-share advance/decline bar and total turnover in pulse bar.
;;
;; Variable: egaf-market-shift-hover-select
;; Non-nil switches main chart when hovering rows while holding `Shift'.
;;
;; Variable: egaf-market-shift-hover-revert
;; When non-nil, releasing `Shift' returns to the pre-Shift symbol unless clicked.
;;
;; Variable: egaf-market-hover-select-symbol
;; Unshifted row hover behavior (`nil' off, `preview' mini-chart card, or `t').
;;
;; Variable: egaf-market-hover-delay
;; Dwell debounce delay in seconds before row hover preview or selection fires.
;;
;; Variable: egaf-market-hover-open-overflow
;; When non-nil, hovering over `+N' overflow pills opens the quote popover.
;;
;; Variable: egaf-market-scroll-wrap
;; Table vertical scroll wrap mode (`nil' off, `edge' boundary wrap, or `ring'/t seamless ring).
;;
;; Variable: egaf-market-float-persist
;; Non-nil auto-restores active corner float session when leaving `*egaf-market*'.
;;
;; Variable: egaf-market-sidebar-layout
;; Composable module layout for `egaf-market-sidebar' (`inherit' or `:vstack'/`:hstack' tree).
;;
;; Variable: egaf-market-auto-overlay
;; Auto-overlay benchmark when switching symbols (`nil' off or `industry' primary board).
;;
;; Variable: egaf-market-overlay-align
;; K-line comparison overlay alignment (`locked', `latest', or `visible-start').
;;
;; Variable: egaf-market-show-us-prepost
;; Non-nil includes US `04:00-20:00 ET' pre/post sessions on `分时' (`1d').
;;
;; Variable: egaf-market-show-cost-line
;; Non-nil projects active real/paper holding cost price line onto main chart.
;;
;; Variable: egaf-market-screener-preview
;; Non-nil opens inline linked K-line preview split pane in wide Screener.
;;
;; Variable: egaf-market-watch-builtin-tabs
;; Built-in market filter tabs shown on watchlist bar (`cn', `hkus', `fut').
;;
;; Variable: egaf-market-chart-periods
;; Ordered list of chart period codes shown in the chart timeframe ribbon.
;;
;; Variable: egaf-market-float-layout
;; Composable `:vstack'/`:hstack' module tree for `egaf-market-float'.
;;
;; Variable: egaf-market-float-placement
;; Corner symbol (`bottom-right', `top-right', `bottom-left', `top-left') or `(X . Y)'.
;;
;; Variable: egaf-market-float-size
;; Custom `(WIDTH . HEIGHT)' in `dp' for `egaf-market-float', or nil for auto-fit.
;;
;; Variable: egaf-market-float-filter
;; Default watchlist filter active in `egaf-market-float'.
;;
;; Variable: egaf-market-default-adj
;; Default K-line price adjustment mode (`"qfq"', `"none"', or `"hfq"').
;;
;; Variable: egaf-market-main-indicator
;; Default main-chart overlay indicator (`ma', `boll', `ema', `vwap', or custom ID).
;;
;; Variable: egaf-market-indicator-preset
;; Moving-average & Bollinger period preset (`classic', `swing', or `fast').
;;
;; Variable: egaf-market-sub-indicators
;; Ordered list of active stacked K-line subchart indicators (`vol', `macd', `kdj', `rsi').
;;
;; Variable: egaf-market-chart-bars
;; Default visible candlestick count per screen (`18..640').
;;
;; Variable: egaf-market-show-auction
;; CN `09:15-09:25' call auction visibility on `分时' (`auto', t, or nil).
;;
;; Variable: egaf-market-tick-order
;; Intraday tick tape direction (`bottom' newest at bottom, `top' newest at top).
;;
;; Variable: egaf-market-watch-open
;; Non-nil opens the watchlist pane by default in `egaf-market'.
;;
;; Variable: egaf-market-watch-dock
;; Watchlist dock position (`left' sidebar or `bottom' below K-line chart).
;;
;; Variable: egaf-market-watch-columns
;; Enabled column keys for wide/bottom/fullscreen watchlist tables.
;;
;; Variable: egaf-market-screener-columns
;; Enabled column keys for the multi-factor stock screener table.
;;
;; Variable: egaf-market-f5-dock-open
;; Non-nil opens the right `F5' orderbook & brief dock by default.
;;
;; Variable: egaf-market-pinned-symbols
;; List of symbol strings pinned to the bottom-right statusbar strip.
;;
;; Variable: egaf-market-refresh-interval
;; Periodic market polling interval in seconds (float, default 5.0).
;;
;; Variable: egaf-market-paused
;; When non-nil, start `egaf-market' with live polling/streaming paused.
;;
;; Variable: egaf-market-auto-sync-data
;; Non-nil enables quiet background incremental K-line sync for watchlist symbols.
;;
;; Variable: egaf-market-post-market-remind
;; Non-nil shows a gentle post-close reminder when local daily data is behind.
;;
;; Variable: egaf-market-alert-sound
;; Non-nil rings Emacs bell when a price or technical alert triggers.
;;
;; Variable: egaf-market-alert-os-notify
;; Non-nil sends a desktop OS notification when an alert triggers.
;;
;; Variable: egaf-market-alert-telegram
;; Non-nil invokes `egaf-market-alert-push-command' when an alert triggers.
;;
;; Variable: egaf-market-auto-breakout-push
;; Non-nil enables automatic post-close/periodic bottom-breakout scan & push.
;;
;; Variable: egaf-market-ai-provider
;; Active AI Copilot provider ID (`"deepseek"', `"openrouter"', `"local"', etc.).
;;
;; Variable: egaf-market-ai-base-url
;; Custom OpenAI-compatible base URL for AI Copilot (empty uses provider default).
;;
;; Variable: egaf-market-ai-fast-model
;; Fast streaming model ID for AI Copilot (empty uses provider default).
;;
;; Variable: egaf-market-ai-deep-model
;; Deep reasoning model ID for AI Copilot (empty uses provider default).
;;
;; Variable: egaf-market-ai-style
;; AI analyst perspective (`"balanced"', `"momentum"', `"value"', or `"risk"').
;;
;; Variable: egaf-market-ai-custom-prompt
;; Optional extra user discipline/rules appended to AI Copilot system prompts.
;;
;; Variable: egaf-market-ai-include-holdings
;; Non-nil injects current portfolio holdings into AI Copilot context.
;;
;; Variable: egaf-market-ai-include-notes
;; Non-nil injects symbol research notes into AI Copilot context.
;;
;; Variable: egaf-market-ai-wide-panel
;; Non-nil widens the AI Copilot reading pane.
;;
;; Variable: egaf-market-ai-risk-pct
;; Single-trade maximum equity risk budget percentage (`0.1..5.0').
;;
;; Variable: egaf-market-sidebar-width
;; Width in character columns for `egaf-market-sidebar' (default 38).
;;
;; Variable: egaf-market-state-dir
;; Local directory storing SQLite market cache, snapshot, and `0600' credentials.
;;
;; Variable: egaf-market-sync-directory
;; Optional cloud-drive sync directory for dynamic watchlist, holdings, drawings, notes & alerts.
;;
;; Variable: egaf-market-node-program
;; Node.js 18+ executable name or path used for `scripts/market-worker.mjs'.
;;
;; Variable: egaf-market-alert-push-command
;; Optional external command list or function invoked when push alerts fire.
;;
;; Variable: egaf-market-mode-line-style
;; Segment density (`full', `compact', or `minimal') for `egaf-market-mode-line-mode'.
;;
;; Variable: egaf-market-map
;; User-customizable sparse keymap for `egaf-market' buffers.
;;
;; Hook: egaf-market-hook
;; Normal hook run inside `*egaf-market*' buffer after mounting the workstation.
;;
;; Hook: egaf-market-data-hook
;; Normal hook run with `(APP)' whenever live market or portfolio state updates.
;;
;; Hook: egaf-market-tick-hook
;; Normal hook run with `(APP QUOTE)' on every live SSE/fast-stream tick.
;;
;; Hook: egaf-market-alert-hook
;; Normal hook run with `(APP ALERT)' whenever a price or technical alert fires.
;;
;; Function: egaf-market ()
;; Open the graphical CN/HK/US research, screener & charting workstation.
;;;###autoload (autoload 'egaf-market "egaf-market" nil t)
;;
;; Function: egaf-market-sidebar ()
;; Toggle the compact docked market watchlist & sparkline sidebar.
;;;###autoload (autoload 'egaf-market-sidebar "egaf-market" nil t)
;;
;; Function: egaf-market-float ()
;; Toggle the modeless EGAF GPU corner companion mini-monitor.
;;;###autoload (autoload 'egaf-market-float "egaf-market" nil t)
;;
;; Function: egaf-market-float-toggle ()
;; Toggle the global corner companion float session from any Emacs buffer.
;;;###autoload (autoload 'egaf-market-float-toggle "egaf-market" nil t)
;;
;; Function: egaf-market-open-ticks (&optional initial-tab)
;; Open the centered EGAF GPU full-day `F1' Time & Sales and `F2' Price-by-Volume modal.
;;;###autoload (autoload 'egaf-market-open-ticks "egaf-market" nil t)
;;
;; Function: egaf-market-import-watchlist ()
;; Open the centered EGAF GPU `.dat'/`.blk'/`.ebk'/`.csv' watchlist import & export modal.
;;;###autoload (autoload 'egaf-market-import-watchlist "egaf-market" nil t)
;;
;; Function: egaf-market-dispatch ()
;; Open the centered EGAF GPU command & help panel for `egaf-market'.
;;;###autoload (autoload 'egaf-market-dispatch "egaf-market" nil t)
;;
;; Function: egaf-market-search (&optional initial-query)
;; Open the centered EGAF GPU All-Market Symbol Search Omnibox.
;;;###autoload (autoload 'egaf-market-search "egaf-market" nil t)
;;
;; Function: egaf-market-refresh (&optional buffer)
;; Trigger an immediate quote, chart, screener, F9, and portfolio refresh.
;;;###autoload (autoload 'egaf-market-refresh "egaf-market" nil t)
;;
;; Function: egaf-market-select (symbol)
;; Open or focus `egaf-market' on SYMBOL's live candlestick chart.
;;;###autoload (autoload 'egaf-market-select "egaf-market" nil t)
;;
;; Function: egaf-market-configure-broker ()
;; Configure optional LongPort OpenAPI credentials (`0600' `broker.json').
;;;###autoload (autoload 'egaf-market-configure-broker "egaf-market" nil t)
;;
;; Function: egaf-market-ai (&optional scope)
;; Open or trigger the data-grounded AI Research Copilot for active view.
;;;###autoload (autoload 'egaf-market-ai "egaf-market" nil t)
;;
;; Function: egaf-market-configure-ai ()
;; Configure AI provider API Key (`0600' `ai.json') or open AI settings.
;;;###autoload (autoload 'egaf-market-configure-ai "egaf-market" nil t)
;;
;; Function: egaf-market-export-report (&optional buffer)
;; Project a formatted Org market & portfolio snapshot into `*Market Report*'.
;;;###autoload (autoload 'egaf-market-export-report "egaf-market" nil t)
;;
;; Function: egaf-market-export-dossier (&optional symbol)
;; Generate a structured Org research dossier for SYMBOL (`*Market Dossier*').
;;;###autoload (autoload 'egaf-market-export-dossier "egaf-market" nil t)
;;
;; Function: egaf-market-daily-review ()
;; Generate a structured Org post-market daily review (`*Market Daily Review*').
;;;###autoload (autoload 'egaf-market-daily-review "egaf-market" nil t)
;;
;; Function: egaf-market-register-indicator (id label fn &optional color)
;; Register a custom main-chart indicator overlay ID with LABEL and compute FN.
;;
;; Function: egaf-market-register-screener (id label predicate)
;; Register a custom Screener preset ID with LABEL and row filter PREDICATE.
;;
;; Function: egaf-market-register-float-module (id &rest props)
;; Register a custom composable module ID (`:title', `:render', `:flex') for `egaf-market-float'.
;;
;; Function: egaf-market-format-elisp-config (&optional style include-all)
;; Format current `egaf-market' settings as an idiomatic `use-package' or `setq' Elisp snippet.
;;
;; Function: egaf-market-copy-elisp-config (&optional style)
;; Copy current `egaf-market' Elisp configuration snippet to the system clipboard.
;;;###autoload (autoload 'egaf-market-copy-elisp-config "egaf-market-api" nil t)
;;
;; Function: egaf-market-open-note (&optional symbol date-anchor)
;; Open the centered EGAF GPU research memo modal synced with K-line markers.
;;;###autoload (autoload 'egaf-market-open-note "egaf-market" nil t)
;;
;; Function: egaf-market-open-alerts ()
;; Open the centered EGAF GPU Real-Time Price & %Chg Alert Manager popup.
;;;###autoload (autoload 'egaf-market-open-alerts "egaf-market" nil t)
;;
;; Function: egaf-market-open-data-download ()
;; Open the centered EGAF GPU Post-Market Data Download & SQLite Warehouse modal.
;;;###autoload (autoload 'egaf-market-open-data-download "egaf-market" nil t)
;;
;; Function: egaf-market-check-env ()
;; Open the centered EGAF GPU runtime & multi-source latency diagnostics modal.
;;;###autoload (autoload 'egaf-market-check-env "egaf-market" nil t)
;;
;; Function: egaf-market-org-insert-link ()
;; Insert an Org `[[market:<symbol>::<period>][...]]' quote link at point.
;;;###autoload (autoload 'egaf-market-org-insert-link "egaf-market" nil t)
;;
;; Function: egaf-market-org-insert-chart (&optional out-file)
;; Export active K-line or intraday chart to SVG and embed inline in Org.
;;;###autoload (autoload 'egaf-market-org-insert-chart "egaf-market" nil t)
;;
;; Function: egaf-market-org-open-link (path)
;; Follow an Org `market:' link PATH into `egaf-market'.
;;
;; Function: egaf-market-mode-line-mode (&optional arg)
;; Toggle live active ticker and unrealized PnL display in `global-mode-string'.
;;;###autoload (autoload 'egaf-market-mode-line-mode "egaf-market" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    (file-truename load-file-name))
                               (locate-library "egaf-market")
                               buffer-file-name))
             (when (stringp file)
               (let ((dir (expand-file-name "lisp" (file-name-directory file))))
                 (when (file-directory-p dir)
                   (throw 'found dir))))))))
    (when (and lisp-dir (not (member lisp-dir load-path)))
      (add-to-list 'load-path lisp-dir))))

(require 'egaf)
(require 'egaf-market-api)
(require 'egaf-market-dom)
(require 'egaf-market-ui)
(require 'egaf-market-emacs)

(defvar-keymap egaf-market-map
  :doc "User-customizable sparse keymap for `egaf-market' buffers."
  "?" #'egaf-market-dispatch
  "E" #'egaf-market-export-report
  "o" #'egaf-market-export-dossier
  "L" #'egaf-market-org-insert-link
  "C" #'egaf-market-org-insert-chart
  "R" #'egaf-market-daily-review
  "s" #'egaf-market-sidebar)

;;;; Lifecycle, Polling & Interactive Commands

(defconst egaf-market--periods
  '("1d" "5d" "1m" "5m" "15m" "30m" "60m" "1D" "1W" "1M" "1Q" "1Y")
  "Ordered charting periods from `分时' (`1d') up to `年K' (`1Y').")

(defcustom egaf-market-hook nil
  "Normal hook run inside `*egaf-market*' buffer after mounting the workstation."
  :type 'hook
  :group 'egaf-market)

(defun egaf-market--initial-state ()
  "Construct initial reactive state plist from Elisp `defcustom's."
  (let* ((mock-p (eq egfx-default-backend 'mock))
         (prefs (egaf-market-api-read-prefs-state))
         (bm-syms (plist-get prefs :benchmark-symbols))
         (adj (plist-get prefs :adj))
         (ind-preset (plist-get prefs :indicator-preset))
         (client (egaf-market-client-create :mock-p mock-p))
         (raw-snap (unless mock-p (egaf-market-api-load-snapshot)))
         (portable-wl (unless mock-p (egaf-market-api--read-portable-watchlist-state)))
         (file-wl-syms (nth 0 portable-wl))
         (file-groups (nth 1 portable-wl))
         (file-ptop (nth 2 portable-wl))
         (snap
          (if (or mock-p (null raw-snap))
              raw-snap
            (let* ((saved-ms (or (plist-get raw-snap :saved_at) 0))
                   (snap-age (if (and (numberp saved-ms) (> saved-ms 0))
                                 (- (float-time) (/ (float saved-ms) 1000.0))
                               1e9))
                   (clk (egaf-market-api--session-clock
                         (or (plist-get raw-snap :selected_symbol) "sh000001")))
                   (phase (plist-get clk :phase))
                   (snap-kl-fresh-p
                    (cond
                     ((eq phase 'closed)
                      (and (> saved-ms 0)
                           (egaf-market-api--latest-cn-settled-p
                            (plist-get clk :exp-ymd) saved-ms)))
                     ((eq phase 'lunch-break)
                      (and (> saved-ms 0)
                           (let* ((ud (decode-time (seconds-to-time (/ (float saved-ms) 1000.0))
                                                   (* 8 3600)))
                                  (uymd (format "%04d-%02d-%02d"
                                                (nth 5 ud) (nth 4 ud) (nth 3 ud)))
                                  (uhm (+ (* 100 (nth 2 ud)) (nth 1 ud))))
                             (and (equal uymd (plist-get clk :exp-ymd))
                                  (>= uhm 1130)))))
                     (t (< snap-age 15.0)))))
              (if snap-kl-fresh-p
                  raw-snap
                ;; Only drop unverified snapshot `:kline' (so `init-kl' validates
                ;; strictly via C SQLite `ohlcv_bars'); NEVER wipe watchlist/index
                ;; prices to blank `—' dashes on startup!
                (plist-put (copy-sequence raw-snap) :kline nil)))))
         (init-dash (if mock-p
                        (egaf-market-api--mock-dashboard "sh601899" "1D" bm-syms)
                      snap))
         (snap-wl (plist-get init-dash :watchlist))
         (snap-bms (plist-get init-dash :benchmarks))
         (snap-pqs (plist-get init-dash :pinned_quotes))
         (eff-wl-syms (or file-wl-syms
                          (mapcar (lambda (r) (plist-get r :symbol)) snap-wl)))
         (init-wl (if mock-p
                      snap-wl
                    (egaf-market-api--hydrate-boot-quotes eff-wl-syms snap-wl snap-pqs)))
         (init-bms (if mock-p
                       snap-bms
                     (egaf-market-api--hydrate-boot-quotes
                      (or bm-syms egaf-market-api-default-benchmarks)
                      snap-bms snap-wl)))
         (pin-syms (plist-get prefs :pinned-symbols))
         (init-pinned-quotes (if mock-p
                                 nil
                               (when (consp pin-syms)
                                 (egaf-market-api--hydrate-boot-quotes
                                  pin-syms snap-pqs init-wl init-bms))))
         (init-groups (if mock-p
                          (plist-get init-dash :watchlist_groups)
                        (or file-groups (plist-get init-dash :watchlist_groups))))
         (init-ptop (if mock-p
                        (plist-get init-dash :pinned_top)
                      (or file-ptop (plist-get init-dash :pinned_top))))
         (init-sym (if mock-p
                       "sh601899"
                     (or (plist-get raw-snap :selected_symbol)
                         (car eff-wl-syms)
                         "sh601899")))
         (init-per (or (plist-get raw-snap :period) "1D"))
         (init-opt (if mock-p
                       (egaf-market-api--mock-options "510050" "2027-01")
                     (cdr (egaf-market-api--read-local-dataset "opt:510050:"))))
         (init-f9 (if mock-p
                      (egaf-market-api--mock-f9 "sh601899")
                    (cdr (egaf-market-api--read-local-f9 init-sym))))
         (init-brief (if mock-p
                         (egaf-market-api--mock-stock-brief init-sym)
                       (egaf-market-api--strip-stale-session-brief
                        init-sym
                        (cdr (egaf-market-api--read-local-dataset
                              (format "brief:%s" init-sym) 120.0)))))
         (init-scr (unless mock-p
                     (or (cdr (egaf-market-api--read-local-screener "cn_inflow"))
                         (cdr (egaf-market-api--read-local-dataset "scr3:cn_inflow:::all:all:all:all")))))
         (init-rev (unless mock-p
                     (when-let* ((rd (cdr (egaf-market-api--read-local-dataset "review:telegraph"))))
                       (plist-put (copy-sequence rd) :kind "telegraph"))))
         (init-boards (unless (or mock-p (plist-get init-dash :sectors))
                        (or (cdr (egaf-market-api--read-local-boards-view "industry"))
                            (cdr (egaf-market-api--read-local-dataset "boards:industry")))))
         (snap-kl (plist-get init-dash :kline))
         (seed-q (or (and (equal (plist-get snap-kl :symbol) init-sym)
                          (numberp (plist-get (plist-get snap-kl :quote) :last))
                          (plist-get snap-kl :quote))
                     (cl-find init-sym init-wl
                              :test #'equal :key (lambda (r) (plist-get r :symbol)))
                     (cl-find init-sym init-bms
                              :test #'equal :key (lambda (r) (plist-get r :symbol)))))
         (raw-init-f5-pair (unless mock-p
                             (egaf-market-api--read-local-orderbook init-sym)))
         (raw-init-f5 (or (plist-get snap-kl :f5) (cdr raw-init-f5-pair)))
         (init-f5 (if mock-p
                      raw-init-f5
                    (let* ((clk (egaf-market-api--session-clock init-sym nil seed-q))
                           (closed-or-lunch-p (memq (plist-get clk :phase) '(closed lunch-break))))
                      (egaf-market-api--derive-instant-f5
                       init-sym seed-q
                       (egaf-market-api--strip-stale-session-f5
                        init-sym raw-init-f5
                        (and (not closed-or-lunch-p) (not (car raw-init-f5-pair))))))))
         (init-kl
          (if mock-p
              snap-kl
            (let* ((ind-cfg (plist-get (cdr (or (assq ind-preset egaf-market-api-indicator-presets)
                                                (car egaf-market-api-indicator-presets)))
                                       :cfg))
                   (sql-pair (egaf-market-api--read-local-kline
                              nil init-sym init-per adj ind-cfg seed-q init-f5))
                   (valid-sql (and sql-pair
                                   (egaf-market-api--validate-and-patch-kline
                                    nil init-sym init-per (cdr sql-pair)
                                    (or (plist-get (cdr sql-pair) :updated_sec) 0.0)
                                    (and (numberp (plist-get seed-q :last)) seed-q)))))
              (or valid-sql
                  (list :symbol init-sym
                        :name (or (plist-get seed-q :name)
                                  (egaf-market-api-lookup-symbol-name init-sym)
                                  init-sym)
                        :period init-per
                        :adj adj
                        :mode (if (member init-per '("1d" "5d")) "intraday" "candle")
                        :quote seed-q
                        :f5 init-f5
                        :bars nil)))))
         (init-dticks (if mock-p
                          (plist-get (plist-get (plist-get init-dash :kline) :f5) :ticks)
                        (egaf-market-api--merge-newest-ticks
                         (plist-get init-f5 :ticks)
                         (cdr (egaf-market-api--read-local-dock-ticks init-sym)))))
         (init-ai (unless mock-p
                    (egaf-market-api--read-local-ai (format "stock:%s" init-sym)))))
    (append
     (list :client client
           :owns-client t
           :sync-dir (egaf-market-api-sync-dir)
           :prefs-rev 0
           :tab 'terminal
           :prev-tab 'terminal
           :float-open nil
           :float-session nil
           :view-mode 'workstation
           :data-sync-status nil
           :data-sync-running nil
           :data-sync-progress nil
           :data-sync-scope (let ((s (plist-get snap :data_sync_scope)))
                              (if (member s '("watchlist" "core_indices" "all_cn"))
                                  s
                                "watchlist"))
           :data-sync-datasets (or (plist-get snap :data_sync_datasets)
                                   '("daily" "min5_60" "f9_finance"))
           :data-sync-span (let ((sp (plist-get snap :data_sync_span)))
                             (if (member sp '("incremental" "1y" "3y" "all"))
                                 sp
                               "incremental"))
           :data-sync-force nil
           :data-sync-last-result nil
           :data-sync-reminded-date nil
           :f1-loading nil
           :f1-data nil
           :f5-loading nil
           :brief-loading nil
           :dock-ticks-loading nil
           :f5-tick-offset 0
           :dock-ticks-sym init-sym
           :dock-ticks init-dticks)
     prefs
     (list :watch-maximized nil
           :radar-scope "all"
           :radar-category "all"
           :pinned-quotes init-pinned-quotes
           :f5-dock-wide nil
           :f5-drawer-open nil
           :f5-sub 'orderbook
           :pankou-sub 'mustread
           :concepts-expanded nil
           :stock-brief init-brief
           :radar-items nil
           :watch-filter 'all
           :watchlist-groups init-groups
           :pinned-top init-ptop
           :browse-queue nil
           :alerts (plist-get init-dash :alerts)
           :alert-history nil
           :db-stats (unless mock-p (egaf-market-api--read-local-db-stats))
           :boards-sub 'industry
           :board-kind "industry"
           :review-sub 'telegraph
           :review-only-imp nil
           :review-tele-query ""
           :review-loading nil
           :review-data init-rev
           :hotlist-market "cn"
           :hotlist-rows nil
           :account-sub 'positions
           :paper-mode 'real
           :real-sub 'holdings
           :real-holdings (plist-get init-dash :real_holdings)
           :is-snapshot (and (not mock-p) (not (null (or snap init-kl))))
           :loading (and (not mock-p) (null snap) (null init-kl))
           :query ""
           :period init-per
           :intraday-date nil
           :intraday-dates nil
           :last-candle-period (if (member init-per '("1d" "5d")) "1D" init-per)
           :show-cyq nil
           :sync-cursor-day nil
           :backtest-open nil
           :backtest-preset "ma_cross"
           :backtest-data nil
           :backtest-loading nil
           :chart-layout '1x1
           :grid-focus 0
           :grid-symbols (list init-sym "hk00700" "yh_NVDA" "sh000300")
           :grid-klines (list init-kl nil nil nil)
           :overlays nil
           :overlays-owner init-sym
           :overlays-by-symbol nil
           :overlay-align (plist-get prefs :overlay-align)
           :overlay-anchor-day nil
           :overlay-anchors-by-symbol nil
           :overlay-symbol nil
           :overlay-label nil
           :overlay-kline nil
           :overlay-auto-p nil
           :hover-preview-sym nil
           :hover-preview-anchor nil
           :hover-preview-period "1d"
           :hover-preview-kline nil
           :chart-hover-ymd nil
           :draw-tool nil
           :draw-anchor nil
           :ruler-active nil
           :ruler-a nil
           :ruler-b nil
           :chart-offset 0
           :chart-offset-float 0.0
           :chart-count-float (float (or (plist-get prefs :chart-count) 90))
           :last-interact-ts 0.0
           :selected-symbol init-sym
           :committed-symbol init-sym
           :selected-pos-id "T101"
           :benchmarks init-bms
           :watchlist init-wl
           :kline init-kl
           :kline-bars (plist-get init-kl :bars)
           :live-quote (plist-get init-kl :quote)
           :live-f5 init-f5
           :price-flash nil
           :tick-dir nil
           :stream-mode "poll"
           :live-simulating nil
           :sectors (or (plist-get init-dash :sectors) (plist-get init-boards :sectors))
           :breadth (or (plist-get init-dash :breadth) (plist-get init-boards :breadth))
           :portfolio (plist-get init-dash :portfolio)
           :updated-at (or (plist-get init-dash :updated_at) "—")
           :scr-preset "cn_inflow"
           :scr-board-code nil
           :scr-board-name nil
           :scr-pct-bucket nil
           :scr-mcap "all"
           :scr-pe "all"
           :scr-chg "all"
           :scr-turn "all"
           :scr-loading nil
           :scr-data init-scr
           :scr-selected-sym nil
           :scr-preview-kline nil
           :scr-preview-period "1D"
           :scr-ai-query ""
           :scr-ai-tags nil
           :scr-ai-loading nil
           :ai-mode "standard"
          :ai-ref-price (plist-get init-ai :ref_price)
          :ai-drawer-open nil
          :ai-status nil
          :ai-testing nil
          :ai-test-result nil
          :ai-req-id nil
          :ai-streaming nil
          :ai-followup-active nil
          :ai-error nil
          :ai-scope (or (plist-get init-ai :scope) "stock")
          :ai-cache-key (or (plist-get init-ai :cache_key) (format "stock:%s" init-sym))
          :ai-symbols-key (or (plist-get init-ai :symbols_key) init-sym)
          :ai-title (or (plist-get init-ai :title) "")
          :ai-summary-line (or (plist-get init-ai :context_summary) "")
          :ai-provider-used (or (plist-get init-ai :provider) "")
          :ai-model (or (plist-get init-ai :model) "")
          :ai-reasoning (or (plist-get init-ai :reasoning) "")
          :ai-reasoning-open nil
          :ai-content (or (plist-get init-ai :content) "")
          :ai-actions (plist-get init-ai :actions)
          :ai-elapsed-ms (plist-get init-ai :elapsed_ms)
          :ai-updated-at (plist-get init-ai :time_text)
          :ai-from-cache (not (null init-ai))
          :ai-turns nil
          :ai-followup-input ""
          :f9-mode 'single
          :f9-sub 'profile
          :f9-loading nil
          :narrow-bottom-tab 'watch
          :f9-data init-f9
          :pk-symbols '("sh601899" "sh600547" "sh600489")
          :pk-days 250
          :pk-loading nil
          :pk-data nil
          :opt-group 'all
          :opt-underlying "510050"
          :opt-expiry (plist-get init-opt :expiry)
          :opt-col-mode 'standard
          :opt-strike-range 'near16
          :opt-dock-sub 'smile
          :opt-selected-strike (plist-get init-opt :atm_strike)
          :opt-selected-side 'call
          :opt-strategy-preset 'bull-call
          :opt-legs nil
          :opt-contract-kline nil
          :opt-loading nil
          :opt-chain init-opt
          :ticket-drawer-open nil
          :ticket-symbol "sh601899"
          :ticket-side 'long
          :ticket-kind 'paper
          :ticket-price ""
          :ticket-qty "100"
          :ticket-stop ""
          :ticket-target ""
          :ticket-reason ""))))

(defun egaf-market--bootstrap (app &optional force-probe)
  "Start or recover live market bootstrap on APP once Node.js 18+ is ready."
  (when (egaf-live-p app)
    (let ((client (egaf-untracked (egaf-get app :client)))
          (bms (or (egaf-untracked (egaf-get app :benchmark-symbols))
                   egaf-market-api-default-benchmarks)))
      (when (egaf-market-client-p client)
        (setf (egaf-market-client-app client) app))
      (if (and client (egaf-market-client-mock-p client))
          (egaf-market-api-ensure-dock-ticks app)
        (if (not (plist-get (egaf-market-api-node-info force-probe) :ok))
            (progn
              (when (egaf-market-client-p client)
                (setf (egaf-market-client-missing-node client) t))
              (egaf-set app :loading nil))
          (when (egaf-market-client-p client)
            (setf (egaf-market-client-missing-node client) nil))
          (when (and client (not (process-live-p (egaf-market-client-proc client))))
            (egaf-market-api-stop client))
          (unless (consp (egaf-untracked (egaf-get app :kline-bars)))
            (egaf-set app :loading t))
          (let ((boot-gen (egaf-market-client-kline-gen client))
                (bsym (egaf-untracked (egaf-get app :selected-symbol)))
                (bper (egaf-untracked (egaf-get app :period))))
            ;; Queue `bootstrap' FIRST on the worker pipe so watchlist/index quotes
            ;; & primary K-line get top socket priority ahead of full-day `f1_ticks'!
            (egaf-market-api-call
             client "bootstrap"
             (list :symbol bsym
                   :period bper
                   :adj (egaf-untracked (egaf-get app :adj))
                   :include_auction
                   (if (egaf-market-api-want-auction-p app bsym bper) t :false)
                   :include_prepost
                   (if (egaf-market-api-want-us-prepost-p app bsym bper) t :false)
                   :indicator_cfg (egaf-market-api-indicator-cfg app)
                   :paused (if (egaf-untracked (egaf-get app :paused)) t :false)
                   :benchmarks (vconcat bms)
                   :pinned_symbols (vconcat (or (egaf-untracked (egaf-get app :pinned-symbols)) nil))
                   :days 360
                   :include_sectors t)
             (lambda (ok data err)
               (when (egaf-live-p app)
                 (if ok
                     (progn
                       (egaf-market-api-apply-dashboard
                        app data
                        (or (/= boot-gen (egaf-market-client-kline-gen client))
                            (egaf-untracked (egaf-get app :live-simulating)))
                        boot-gen)
                       (egaf-market-api-ai-refresh-status app)
                       (run-at-time
                        0.3 nil
                        (lambda ()
                          (when (egaf-live-p app)
                            (egaf-market-api-data-sync-status app)))))
                   (egaf-set app :loading nil)
                   (egaf-ui-notify app (format "行情初始化失败: %s" err)
                                   :variant 'danger :placement 'top-center)))))
            (unless (egaf-market-api--full-f5-p
                     bsym (egaf-untracked (egaf-get app :live-f5)))
              (egaf-market-api-request-f5 app bsym))
            (egaf-market-api-load-stock-brief app bsym)
            (egaf-market-api-ensure-dock-ticks app bsym)))))))

(defun egaf-market--on-mount (app)
  "Apply configured palette, typography, reveal hooks, and start bootstrap."
  (let ((th (egaf-untracked (egaf-get app :theme 'emacs))))
    (unless (eq th 'emacs)
      (egaf-set-palette app th)))
  (egaf-market-ui-apply-font-preset
   app (egaf-untracked (egaf-get app :font-preset egaf-market-font-preset)) t)
  (let ((sc-spec (egaf-untracked (egaf-get app :ui-scale-spec 'auto))))
    (egaf-set-scale app (if (or (null sc-spec) (eq sc-spec 'auto))
                            'inherit
                          sc-spec)))
  (egaf-market--bootstrap app)
  ;; Flush stashed background updates synchronously on Frame 0 when user switches
  ;; back to `*egaf-market*' AND immediately kick off a fresh quote/stream sync
  ;; if the buffer was hidden (e.g. across noon break or long coding sessions).
  ;; Registered AFTER initial bootstrap on window-change hooks only (never
  ;; `buffer-list-update-hook', which fires inside `with-temp-buffer' and
  ;; `generate-new-buffer' during subprocess creation).
  (when-let* ((client (egaf-untracked (egaf-get app :client))))
    (let ((reveal-fn
           (lambda (&rest _)
             (when (and (egaf-live-p app)
                        (not (bound-and-true-p egaf-market-ui--view-transitioning)))
               (let* ((buf (egaf-app-buffer app))
                      (vis-now (and (buffer-live-p buf)
                                    (cl-some (lambda (w)
                                               (and (window-live-p w)
                                                    (null (frame-parent (window-frame w)))))
                                             (get-buffer-window-list buf nil 'visible)))))
                 (if (not vis-now)
                     (progn
                       (when (egaf-market-client-p client)
                         (setf (egaf-market-client-bg-was-hidden client) t))
                       (when (and (not noninteractive)
                                  (not (eq egfx-default-backend 'mock))
                                  (egaf-untracked (egaf-get app :float-persist t))
                                  (egaf-untracked (egaf-get app :float-session))
                                  (not (egaf-market-ui-float-active-p)))
                         (run-at-time
                          0.05 nil
                          (lambda ()
                            (when (and (egaf-live-p app)
                                       (not (bound-and-true-p egaf-market-ui--view-transitioning))
                                       (egaf-untracked (egaf-get app :float-persist t))
                                       (egaf-untracked (egaf-get app :float-session))
                                       (not (egaf-market-ui-float-active-p))
                                       (let ((b (egaf-app-buffer app)))
                                         (not (and (buffer-live-p b)
                                                   (cl-some (lambda (w)
                                                              (and (window-live-p w)
                                                                   (null (frame-parent (window-frame w)))))
                                                            (get-buffer-window-list b nil 'visible))))))
                              (egaf-market-ui--mount-float-popup app))))))
                   (when (egaf-market-ui-float-active-p)
                     (egaf-market-ui-close-float app))
                   (unless (eq (egaf-untracked (egaf-get app :view-mode)) 'workstation)
                     (egaf-set app :view-mode 'workstation))
                   (egaf-market-api-flush-bg-if-visible app)
                   (when (and (egaf-market-client-p client)
                              (not (egaf-market-client-mock-p client))
                              (not (egaf-market-client-starting-proc client)))
                     (let ((was-hid (egaf-market-client-bg-was-hidden client)))
                       (setf (egaf-market-client-bg-was-hidden client) nil)
                       (cond
                        ;; If Node.js was missing at mount and installed while `*egaf-market*'
                        ;; was buried, bootstrap immediately on reveal without a click.
                        ((and (egaf-market-client-missing-node client)
                              (not (process-live-p (egaf-market-client-proc client)))
                              (plist-get (egaf-market-api-node-info t) :ok))
                         (setf (egaf-market-client-last-reveal-sync-ts client) (float-time))
                         (run-hook-with-args 'egaf-nodejs-ready-hook
                                             (egaf-market-api-node-info))
                         (egaf-market--bootstrap app))
                        ((or was-hid
                             (cl-some (lambda (f) (and (frame-live-p f) (frame-focus-state f)))
                                      (frame-list)))
                         (egaf-market-api-reveal-sync app)))))))))))
      (setf (egaf-market-client-bg-reveal-fn client) reveal-fn)
      (add-hook 'window-buffer-change-functions reveal-fn)
      (add-hook 'window-selection-change-functions reveal-fn)
      (when (boundp 'after-focus-change-function)
        (add-function :after after-focus-change-function reveal-fn))))
  (when-let* ((buf (egaf-app-buffer app)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (run-hooks 'egaf-market-hook)))))

(defun egaf-market--cleanup (app)
  "Flush snapshot, unregister reveal hooks, close float, and stop worker."
  (when (egaf-market-ui-float-active-p)
    (egaf-market-ui-close-float app))
  (when-let* ((client (egaf-untracked (egaf-get app :client)))
              (rfn (egaf-market-client-bg-reveal-fn client)))
    (remove-hook 'window-buffer-change-functions rfn)
    (remove-hook 'window-selection-change-functions rfn)
    (when (boundp 'after-focus-change-function)
      (remove-function after-focus-change-function rfn))
    (setf (egaf-market-client-bg-reveal-fn client) nil))
  (when (egaf-untracked (egaf-get app :owns-client t))
    (egaf-market-api-save-snapshot-now app)
    (when-let* ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-stop client))))

(defun egaf-market--poll-step (app done)
  "Run one non-blocking market refresh tick on APP when unpaused."
  (let ((client (egaf-untracked (egaf-get app :client))))
    (if (or (egaf-untracked (egaf-get app :paused))
            (egaf-untracked (egaf-get app :live-simulating))
            (and client (egaf-market-client-chart-dragging client))
            (and client
                 (not (egaf-market-client-mock-p client))
                 (not (plist-get (egaf-market-api-node-info) :ok))))
        (funcall done (egaf-untracked (egaf-get app :updated-at)))
      (let ((tab (egaf-untracked (egaf-get app :tab)))
            (vis (let ((b (egaf-app-buffer app)))
                   (or (egaf-headless-p app)
                       (egaf-market-ui-float-active-p)
                       (and (buffer-live-p b) (get-buffer-window b 'visible)))))
            (sym (egaf-untracked (egaf-get app :selected-symbol)))
            (per (egaf-untracked (egaf-get app :period)))
            (adj (egaf-untracked (egaf-get app :adj)))
            (bms (or (egaf-untracked (egaf-get app :benchmark-symbols))
                     egaf-market-api-default-benchmarks))
            (bkind (egaf-untracked (egaf-get app :board-kind)))
            (poll-gen (and client (egaf-market-client-kline-gen client))))
        (egaf-market-api-call
         client "poll"
         (list :symbol sym :period per :adj adj :days 360
               :include_auction (if (egaf-market-api-want-auction-p app sym per) t :false)
               :include_prepost (if (egaf-market-api-want-us-prepost-p app sym per) t :false)
               :auto_breakout_push (if (egaf-untracked (egaf-get app :auto-breakout-push nil)) t :false)
               :indicator_cfg (egaf-market-api-indicator-cfg app)
               :benchmarks (vconcat bms)
               :pinned_symbols (vconcat (or (egaf-untracked (egaf-get app :pinned-symbols)) nil))
               :board_kind bkind
               :include_sectors (and vis (eq tab 'boards))
               :attach_stream :false
               :skip_kline_when_streaming t)
         (lambda (ok data _err)
           (when (and ok (egaf-live-p app))
             (egaf-market-api-apply-dashboard app data t poll-gen))
           (funcall done (egaf-untracked (egaf-get app :updated-at)))))
        (when vis
          (when (and (eq tab 'screener)
                     (null (egaf-untracked (egaf-get app :scr-data)))
                     (not (egaf-untracked (egaf-get app :scr-loading))))
            (egaf-market-api-load-screener app))
          (when (and (eq tab 'terminal)
                     (eq (egaf-untracked (egaf-get app :f5-sub)) 'radar))
            (egaf-market-api-load-radar app))
          (when (eq tab 'options)
            (egaf-market-api-load-options app)))))))

(defun egaf-market--step-watchlist (app delta)
  "Step active symbol on APP by DELTA rows across `:browse-queue' or `:watchlist'."
  (let* ((bq (egaf-untracked (egaf-get app :browse-queue)))
         (q-rows (and (consp bq) (plist-get bq :rows)))
         (wl (or (and (consp q-rows) q-rows)
                 (egaf-untracked (egaf-get app :watchlist))))
         (n (length wl)))
    (when (> n 0)
      (let* ((cur (egaf-untracked (egaf-get app :selected-symbol)))
             (idx (or (cl-position cur wl :test #'equal
                                   :key (lambda (r) (plist-get r :symbol)))
                      0))
             (nxt-idx (mod (+ idx delta n) n))
             (nxt (nth nxt-idx wl))
             (sym (plist-get nxt :symbol)))
        (when sym
          (egaf-market-api-select-symbol app sym)
          (ignore-errors
            (egaf-scroll-into-view app 'mkt-watch-scroll nxt-idx 35.0)))))))

(defun egaf-market--cycle-period (app delta)
  "Step active chart period on APP by DELTA across configured chart periods."
  (let* ((periods (or (egaf-untracked (egaf-get app :chart-periods))
                      egaf-market--periods))
         (cur (or (egaf-untracked (egaf-get app :period)) "1D"))
         (idx (or (cl-position cur periods :test #'equal) 0))
         (nxt (nth (mod (+ idx delta) (max 1 (length periods))) periods)))
    (egaf-market-api-select-symbol
     app (egaf-untracked (egaf-get app :selected-symbol)) nxt)))

(defun egaf-market--cycle-sub-indicator (app)
  "Cycle primary sub-chart technical indicator across `(vol macd kdj rsi)'."
  (let* ((inds '(vol macd kdj rsi))
         (cur (or (egaf-untracked (egaf-get app :sub-ind)) 'vol))
         (idx (or (cl-position cur inds) 0))
         (nxt (nth (mod (1+ idx) (length inds)) inds)))
    (egaf-batch
      (egaf-set app :sub-ind nxt)
      (egaf-set app :sub-inds (list nxt)))
    (egaf-market-api-save-settings-async app)))

(defun egaf-market--cycle-main-indicator (app)
  "Cycle main-chart overlay across built-in and registered custom indicators."
  (let* ((inds (append '(ma boll ema vwap)
                       (mapcar #'car egaf-market--custom-indicators)))
         (cur (or (egaf-untracked (egaf-get app :main-ind)) 'ma))
         (idx (or (cl-position cur inds) 0))
         (nxt (nth (mod (1+ idx) (length inds)) inds)))
    (egaf-set app :main-ind nxt)))

(defun egaf-market-refresh (&optional buffer)
  "Trigger an immediate quote, chart, screener, F9, and portfolio refresh."
  (interactive)
  (when-let* ((app (or (and buffer (egaf-app-find buffer))
                       (egaf-app-find 'egaf-market))))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (tab (egaf-untracked (egaf-get app :tab)))
           (sym (egaf-untracked (egaf-get app :selected-symbol)))
           (per (egaf-untracked (egaf-get app :period)))
           (adj (egaf-untracked (egaf-get app :adj)))
           (bms (or (egaf-untracked (egaf-get app :benchmark-symbols))
                    egaf-market-api-default-benchmarks))
           (ref-gen (and client (egaf-market-client-kline-gen client))))
      (unless (and client (egaf-market-client-mock-p client))
        (egaf-market-api-node-info t))
      (egaf-market-api-call
       client "poll"
       (list :symbol sym :period per :adj adj :days 360
             :benchmarks (vconcat bms) :include_sectors t :attach_stream :false)
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if ok
               (egaf-market-api-apply-dashboard app data nil ref-gen)
             (egaf-ui-notify app (format "刷新失败: %s" err)
                          :variant 'warning :placement 'top-center)))))
      (pcase tab
        ('terminal (when (eq (egaf-untracked (egaf-get app :f5-sub)) 'radar)
                     (egaf-market-api-load-radar app)))
        ('screener (egaf-market-api-load-screener app))
        ('f9       (if (eq (egaf-untracked (egaf-get app :f9-mode)) 'pk)
                       (egaf-market-api-load-pk app)
                     (egaf-market-api-load-f9 app sym)))
        ('boards   (egaf-market-api-load-boards
                    app (symbol-name (or (egaf-untracked (egaf-get app :boards-sub))
                                         'industry))))
        ('options  (egaf-market-api-load-options app))
        ('review   (egaf-market-api-load-review app))))))

(defun egaf-market-check-env ()
  "Open centered EGAF GPU runtime & multi-source latency diagnostics modal."
  (interactive)
  (when (egaf-market-ui-float-active-p)
    (egaf-market-ui-close-float (egaf-app-find 'egaf-market)))
  (unless (egaf-app-find 'egaf-market)
    (egaf-market))
  (when-let* ((app (egaf-app-find 'egaf-market)))
    (egaf-market-ui-open-env-check app)))

(defun egaf-market-open-alerts ()
  "Open centered EGAF GPU Real-Time Price & %Chg Alert Manager popup."
  (interactive)
  (when (egaf-market-ui-float-active-p)
    (egaf-market-ui-close-float (egaf-app-find 'egaf-market)))
  (unless (egaf-app-find 'egaf-market)
    (egaf-market))
  (when-let* ((app (egaf-app-find 'egaf-market)))
    (egaf-market-ui-open-alerts app)))

(defun egaf-market-open-data-download ()
  "Open centered EGAF GPU Post-Market Data Download & SQLite Warehouse modal."
  (interactive)
  (when (egaf-market-ui-float-active-p)
    (egaf-market-ui-close-float (egaf-app-find 'egaf-market)))
  (unless (egaf-app-find 'egaf-market)
    (egaf-market))
  (when-let* ((app (egaf-app-find 'egaf-market)))
    (egaf-market-ui-open-data-download app)))

(defun egaf-market-open-ticks (&optional initial-tab)
  "Open centered EGAF GPU full-day `F1' ticks and `F2' price-levels modal.
INITIAL-TAB selects `ticks' (default) or `levels'."
  (interactive)
  (when (egaf-market-ui-float-active-p)
    (egaf-market-ui-close-float (egaf-app-find 'egaf-market)))
  (unless (egaf-app-find 'egaf-market)
    (egaf-market))
  (when-let* ((app (egaf-app-find 'egaf-market)))
    (egaf-market-ui-open-ticks-modal app initial-tab)))

(defun egaf-market-import-watchlist ()
  "Open centered EGAF GPU `.dat'/`.blk'/`.csv' watchlist import & export modal."
  (interactive)
  (when (egaf-market-ui-float-active-p)
    (egaf-market-ui-close-float (egaf-app-find 'egaf-market)))
  (unless (egaf-app-find 'egaf-market)
    (egaf-market))
  (when-let* ((app (egaf-app-find 'egaf-market)))
    (egaf-market-ui-open-watchlist-io app 'import)))

(defun egaf-market-float ()
  "Toggle exclusive corner floating mini-monitor (`workstation' <-> `float')."
  (interactive)
  (let ((app (or (egaf-app-find 'egaf-market)
                 (unless (egaf-market-ui-float-active-p)
                   (egaf-app-ensure 'egaf-market :headless t)))))
    (if (egaf-market-ui-float-active-p)
        (egaf-market-ui-set-view-mode 'closed app)
      (when (egaf-live-p app)
        (egaf-market-ui-set-view-mode 'float app)))))

(defun egaf-market-float-toggle ()
  "Toggle global corner companion float session from any Emacs buffer."
  (interactive)
  (egaf-market-float))

(defun egaf-market-search (&optional initial-query)
  "Open centered EGAF GPU All-Market Symbol Search Omnibox with INITIAL-QUERY."
  (interactive)
  (when (egaf-market-ui-float-active-p)
    (egaf-market-ui-close-float (egaf-app-find 'egaf-market)))
  (unless (egaf-app-find 'egaf-market)
    (egaf-market))
  (when-let* ((app (egaf-app-find 'egaf-market)))
    (egaf-market-ui-open-search app initial-query)))

(defun egaf-market-select (symbol)
  "Open or focus `egaf-market' directly on SYMBOL's candlestick view."
  (interactive "sSymbol, Pinyin or Name (e.g. 药明康德 / 茅台 / gzmt / 600519 / 00700 / NVDA): ")
  (when (egaf-market-ui-float-active-p)
    (egaf-market-ui-close-float (egaf-app-find 'egaf-market)))
  (egaf-market)
  (when-let* ((app (egaf-app-find 'egaf-market)))
    (egaf-set app :tab 'terminal)
    (egaf-market-ui-submit-search app symbol nil)))

(defun egaf-market-ai (&optional scope)
  "Open or trigger the data-grounded AI Research Copilot for active view.
Optional SCOPE may be `\"stock\"', `\"pk\"', `\"review\"', or `\"portfolio\"'."
  (interactive)
  (when (egaf-market-ui-float-active-p)
    (egaf-market-ui-close-float (egaf-app-find 'egaf-market)))
  (unless (egaf-app-find 'egaf-market)
    (egaf-market))
  (when-let* ((app (egaf-app-find 'egaf-market)))
    (egaf-market-ui-open-ai app scope t)))

(defun egaf-market-configure-ai ()
  "Interactively configure AI provider API Key (`0600' `ai.json')."
  (interactive)
  (when (egaf-market-ui-float-active-p)
    (egaf-market-ui-close-float (egaf-app-find 'egaf-market)))
  (unless (egaf-app-find 'egaf-market)
    (egaf-market))
  (when-let* ((app (egaf-app-find 'egaf-market)))
    (egaf-market-ui-prompt-ai-key app)))

(defun egaf-market-configure-broker ()
  "Interactively configure LongPort OpenAPI credentials (`0600' `broker.json')."
  (interactive)
  (let* ((app (or (egaf-app-find 'egaf-market)
                  (egaf-app-ensure 'egaf-market :headless t)))
         (client (egaf-untracked (egaf-get app :client)))
         (app-key (read-string "LongPort App Key (leave empty to switch back to Paper mode): "))
         (mode (if (string-empty-p (string-trim app-key)) "paper" "longport"))
         (secret (when (equal mode "longport")
                   (read-passwd "LongPort App Secret: ")))
         (token (when (equal mode "longport")
                  (read-passwd "LongPort Access Token: "))))
    (egaf-market-api-call
     client "configure_broker"
     (if (equal mode "paper")
         '(:mode "paper")
       (list :mode "longport" :appKey app-key :appSecret secret :accessToken token))
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (progn
               (egaf-set app :portfolio data)
               (egaf-ui-notify app (if (equal mode "longport")
                                    "已启用长桥 LongPort OpenAPI 通道"
                                  "已切换为本地模拟撮合与计划账本")
                            :variant 'success :placement 'top-center))
           (egaf-ui-notify app (format "配置失败: %s" err)
                        :variant 'danger :placement 'top-center)))))))

(defun egaf-market--summary-plist (app)
  "Return pure-data summary plist for APP."
  (let* ((kl (egaf-untracked (egaf-get app :kline)))
         (q (or (egaf-untracked (egaf-get app :live-quote))
                (plist-get kl :quote)))
         (pf (egaf-untracked (egaf-get app :portfolio))))
    (list :tab (egaf-untracked (egaf-get app :tab))
          :symbol (egaf-untracked (egaf-get app :selected-symbol))
          :name (plist-get q :name)
          :last (plist-get q :last)
          :change-pct (plist-get q :change_pct)
          :period (egaf-untracked (egaf-get app :period))
          :adj (egaf-untracked (egaf-get app :adj))
          :watchlist-count (length (egaf-untracked (egaf-get app :watchlist)))
          :equity (plist-get pf :equity)
          :unrealized-pnl (plist-get pf :unrealized_pnl)
          :positions-count (length (plist-get pf :positions))
          :plans-count (length (plist-get pf :plans)))))

;;;; Declarative Application Shell & Centered EGAF GPU Command Panel

(egaf-defapp egaf-market
  :doc "Open the graphical CN/HK/US research, screener & charting workstation."
  :buffer "*egaf-market*"
  :width 1280 :height 800
  :palette :theme
  :typography :font-preset
  :aesthetic 'modern
  :keymap egaf-market-map
  :state #'egaf-market--initial-state
  :render #'egaf-market--render
  :on-mount #'egaf-market--on-mount
  :on-unmount #'egaf-market--cleanup
  :on-escape (lambda (a)
               (cond
                ((or (egaf-untracked (egaf-get a :draw-tool))
                     (egaf-untracked (egaf-get a :draw-anchor)))
                 (egaf-batch
                   (egaf-set a :draw-tool nil)
                   (egaf-set a :draw-anchor nil))
                 t)
                ((or (egaf-untracked (egaf-get a :ruler-active))
                     (integerp (egaf-untracked (egaf-get a :ruler-a))))
                 (egaf-batch
                   (egaf-set a :ruler-active nil)
                   (egaf-set a :ruler-a nil)
                   (egaf-set a :ruler-b nil))
                 t)
                ((and (eq (egaf-untracked (egaf-get a :tab)) 'terminal)
                      (equal (egaf-untracked (egaf-get a :period)) "1d")
                      (egaf-untracked (egaf-get a :intraday-date)))
                 (egaf-market-api-set-intraday-date a nil) t)
                ((egaf-untracked (egaf-get a :watch-maximized))
                 (egaf-set a :watch-maximized nil) t)
                ((egaf-untracked (egaf-get a :f5-drawer-open))
                 (egaf-set a :f5-drawer-open nil) t)
                ((egaf-untracked (egaf-get a :ticket-drawer-open))
                 (egaf-set a :ticket-drawer-open nil) t)
                ((eq (egaf-untracked (egaf-get a :tab)) 'settings)
                 (egaf-market-ui-switch-tab
                  a (or (egaf-untracked (egaf-get a :prev-tab)) 'terminal))
                 t)))
  :poll (list :interval (lambda (a)
                          (max 2.0 (float (or (egaf-untracked (egaf-get a :refresh-interval))
                                              egaf-market-refresh-interval
                                              5.0))))
              :background t
              :key :last-poll-tick :immediate nil :fn #'egaf-market--poll-step)
  :actions
  (list (list :tab #'egaf-market-ui-switch-tab
              :doc "Switch workspace (`terminal', `screener', `f9', `boards', `options', `review', `paper', `settings')")
        (list :open-options (lambda (a) (egaf-market-ui-switch-tab a 'options))
              :doc "Open full multi-market Options & Derivatives T-Matrix Workstation" :keys "O")
        (list :open-settings #'egaf-market-ui-toggle-settings
              :doc "Open or close interactive Preferences & Customization page" :keys '("S" "C-,"))
        (list :open-alerts (lambda (a) (egaf-market-ui-open-alerts a))
              :doc "Open centered GPU Real-Time Price & %Chg Alert Manager" :keys "a")
        (list :toggle-ai #'egaf-market-ui-toggle-ai
              :doc "Toggle context-aware AI Research Copilot panel/drawer" :keys "A")
        (list :open-ticks (lambda (a &optional tab) (egaf-market-ui-open-ticks-modal a tab))
              :doc "Open centered GPU full-day F1 Time & Sales and F2 Price-by-Volume")
        (list :import-watchlist (lambda (a &optional mode) (egaf-market-ui-open-watchlist-io a mode))
              :doc "Open zero-login Eastmoney/Tongdaxin watchlist import & export modal" :keys "I")
        (list :toggle-float #'egaf-market-ui-toggle-float
              :doc "Toggle modeless EGAF GPU corner companion mini-monitor" :keys "M")
        (list :open-data-download #'egaf-market-ui-open-data-download
              :doc "Open centered GPU Post-Market Data Download & SQLite Warehouse modal" :keys "b")
        (list :sync-data (lambda (a) (egaf-market-api-data-sync-run a))
              :doc "Incrementally sync local egaf-db SQLite OHLCV warehouse")
        (list :toggle-cyq (lambda (a) (egaf-update a :show-cyq #'not))
              :doc "Toggle right-side CYQ Chip Distribution Profile (`筹码分布峰')" :keys "y")
        (list :toggle-draw-trend
              (lambda (a)
                (let ((cur (egaf-untracked (egaf-get a :draw-tool))))
                  (egaf-batch
                    (egaf-set a :ruler-active nil)
                    (egaf-set a :draw-anchor nil)
                    (egaf-set a :draw-tool (unless (eq cur 'trend) 'trend)))))
              :doc "Toggle K-line two-point trendline ray drawing mode (`趋势射线')" :keys "d")
        (list :toggle-ruler #'egaf-market-ui-toggle-ruler
              :doc "Toggle two-bar K-line range ruler (`区间测距尺')" :keys "r")
        (list :cycle-layout #'egaf-market-ui-cycle-chart-layout
              :doc "Cycle multi-chart stage (`1x1', `1x2', `2x2', `mtf')" :keys "v")
        (list :open-note (lambda (a)
                           (egaf-market-ui-open-notes
                            a (egaf-untracked (egaf-get a :selected-symbol))))
              :doc "Open centered GPU research memo modal synced with K-line markers" :keys "n")
        (list :check-env #'egaf-market-ui-open-env-check
              :doc "Open centered GPU runtime & multi-source latency diagnostics" :keys "D")
        (list :select-symbol (lambda (a sym &optional per adj)
                               (egaf-market-api-select-symbol a sym per adj))
              :doc "Switch active symbol and optional period / adjustment")
        (list :goto-benchmark
              (lambda (a sym)
                (egaf-market-ui-switch-tab a 'terminal)
                (egaf-market-api-select-symbol a sym))
              :doc "Jump to terminal view on benchmark SYMBOL")
        (list :toggle-intraday
              (lambda (a)
                (if (not (eq (egaf-untracked (egaf-get a :tab)) 'terminal))
                    (egaf-market-ui-switch-tab a 'terminal)
                  (let* ((sym (egaf-untracked (egaf-get a :selected-symbol)))
                         (per (egaf-untracked (egaf-get a :period)))
                         (nxt (if (equal per "1d")
                                  (or (egaf-untracked (egaf-get a :last-candle-period)) "1D")
                                "1d")))
                    (egaf-market-api-select-symbol a sym nxt))))
              :doc "Toggle F5 intraday (`1d') and candlestick chart" :keys "<f5>")
        (list :search (lambda (a &optional q) (egaf-market-ui-open-search a q))
              :doc "Open centered all-market symbol, pinyin & code search" :keys "/")
        (list :toggle-watchlist (lambda (a &optional sym)
                                  (egaf-market-ui-toggle-watchlist a sym))
              :doc "Star or unstar current symbol in watchlist" :keys "f")
        (list :toggle-watch-pane (lambda (a) (egaf-update a :watch-open #'not))
              :doc "Collapse or expand watchlist dock" :keys "z")
        (list :toggle-watch-fullscreen
              (lambda (a)
                (egaf-batch
                  (unless (eq (egaf-untracked (egaf-get a :tab)) 'terminal)
                    (egaf-set a :tab 'terminal))
                  (egaf-update a :watch-maximized #'not)))
              :doc "Toggle fullscreen 18-column Tongdaxin watchlist quote grid" :keys "Z")
        (list :toggle-f5-dock (lambda (a) (egaf-update a :f5-dock-open #'not))
              :doc "Collapse or expand right F5 order-book & brief dock" :keys "p")
        (list :cycle-sub-ind #'egaf-market--cycle-sub-indicator
              :doc "Cycle sub-chart technical indicator (VOL / MACD / KDJ / RSI)" :keys "i")
        (list :cycle-main-ind #'egaf-market--cycle-main-indicator
              :doc "Cycle main-chart overlay (MA / BOLL / EMA)" :keys "m")
        (list :cycle-font #'egaf-market-ui-cycle-font-preset
              :doc "Cycle financial typography preset (JetBrains / Pragmata / WenKai / SF)"
              :keys "F")
        (list :refresh (lambda (a) (egaf-market-refresh (egaf-app-buffer a)))
              :doc "Refresh market quotes, chart, screener, and F9 immediately" :keys "g")
        (list :toggle-pause (lambda (a)
                              (egaf-market-api-set-paused
                               a (not (egaf-untracked (egaf-get a :paused)))))
              :doc "Pause or resume live SSE stream & quote polling" :keys "SPC")
        (list :simulate-live (lambda (a &optional cnt iv stride)
                               (egaf-market-api-simulate-stream a cnt iv stride))
              :doc "Run high-frequency intraday matching & SSE tick simulation")
        (list :stop-simulate #'egaf-market-api-stop-simulation
              :doc "Stop intraday simulation and re-attach live market stream")
        (list :buy-ticket (lambda (a) (egaf-market-ui-open-ticket a :side 'long))
              :doc "Jump to isolated Paper Desk pre-set to Buy / Long")
        (list :sell-ticket (lambda (a) (egaf-market-ui-open-ticket a :side 'short))
              :doc "Jump to isolated Paper Desk pre-set to Sell / Short")
        (list :toggle-colors
              (lambda (a)
                (egaf-update a :color-scheme (lambda (s) (if (eq s 'intl) 'cn 'intl)))
                (egaf-market-api-save-settings a))
              :doc "Toggle Red-Up/Green-Down (`cn') vs Green-Up/Red-Down (`intl')" :keys "c")
        (list :prev-timeframe (lambda (a) (egaf-market--cycle-period a -1))
              :doc "Step to faster chart period (`[' )" :keys "[")
        (list :next-timeframe (lambda (a) (egaf-market--cycle-period a 1))
              :doc "Step to higher chart period (`]' )" :keys "]")
        (list :pan-left (lambda (a) (egaf-market-ui-chart-pan a nil))
              :doc "Slide K-line window left into earlier historical bars" :keys ",")
        (list :pan-right (lambda (a)
                           (let ((cnt (or (egaf-untracked (egaf-get a :chart-count)) 90)))
                             (egaf-market-ui-chart-pan a (- (max 5 (round (* cnt 0.22)))))))
              :doc "Slide K-line window right toward newer bars" :keys ".")
        (list :zoom-out (lambda (a) (egaf-market-ui-chart-zoom a 1.24))
              :doc "Zoom out K-line chart to view wider history" :keys "-")
        (list :zoom-in (lambda (a) (egaf-market-ui-chart-zoom a 0.80))
              :doc "Zoom in K-line chart to inspect candle details" :keys "=")
        (list :reset-chart #'egaf-market-ui-chart-reset
              :doc "Jump back to latest live K-line and default zoom" :keys "0")
        (list :prev-symbol (lambda (a) (egaf-market--step-watchlist a -1))
              :doc "Switch to previous watchlist symbol" :keys "M-p")
        (list :next-symbol (lambda (a) (egaf-market--step-watchlist a 1))
              :doc "Switch to next watchlist symbol" :keys "M-n")
        (list :list-next (lambda (a) (egaf-market-ui-step-list a 1))
              :doc "Select next row in active workspace list" :keys "j")
        (list :list-prev (lambda (a) (egaf-market-ui-step-list a -1))
              :doc "Select previous row in active workspace list" :keys "k")
        (list :list-activate #'egaf-market-ui-activate-list
              :doc "Open or drill into active table row" :keys "RET")
        (list :load-options (lambda (a u &optional exp)
                              (egaf-set a :tab 'options)
                              (egaf-market-api-load-options a u exp))
              :doc "Load T-quote option chain for underlying U")
        (list :cycle-theme #'egaf-market-ui-cycle-theme
              :doc "Cycle Emacs Host / Dark / Light palette" :keys "t")
        (list :export-report (lambda (a) (egaf-market-export-report (egaf-app-buffer a)))
              :doc "Project market & portfolio report buffer (`*Market Report*')"))
  :queries
  (list (list :summary #'egaf-market--summary-plist
              :doc "Return active symbol, quote, period, and portfolio summary plist")
        (list :watchlist (lambda (a) (egaf-untracked (egaf-get a :watchlist)))
              :doc "Return current watchlist quote plists")
        (list :f9 (lambda (a) (egaf-untracked (egaf-get a :f9-data)))
              :doc "Return active symbol F9 deep fundamentals plist")
        (list :screener (lambda (a) (egaf-untracked (egaf-get a :scr-data)))
              :doc "Return active screener result plist")
        (list :portfolio (lambda (a) (egaf-untracked (egaf-get a :portfolio)))
              :doc "Return isolated paper portfolio, conditional plans, and trades")
        (list :real-holdings (lambda (a) (egaf-untracked (egaf-get a :real-holdings)))
              :doc "Return isolated real broker holdings ledger & CNY valuation")
        (list :options-chain (lambda (a) (egaf-untracked (egaf-get a :opt-chain)))
              :doc "Return active T-quote option chain plist"))
  :bookmark-make
  (lambda (a)
    (let ((tab (egaf-untracked (egaf-get a :tab)))
          (sym (egaf-untracked (egaf-get a :selected-symbol)))
          (per (egaf-untracked (egaf-get a :period))))
      (cons (format "Market: %s (%s %s)" sym per tab)
            (list (cons 'tab tab) (cons 'symbol sym) (cons 'period per)))))
  :bookmark-jump
  (lambda (a rec)
    (egaf-batch
      (when-let* ((sym (alist-get 'symbol rec)))
        (egaf-market-api-select-symbol a sym (or (alist-get 'period rec) "1D")))
      (when-let* ((tab (alist-get 'tab rec)))
        (egaf-market-ui-switch-tab a tab))))
  :shortcuts
  (list (cons "1" (lambda (a) (egaf-market-ui-switch-tab a 'terminal)))
        (cons "<f1>" (lambda (a) (egaf-market-ui-open-ticks-modal a 'ticks)))
        (cons "<f2>" (lambda (a) (egaf-market-ui-open-ticks-modal a 'levels)))
        (cons "<f3>" (lambda (a)
                       (egaf-market-ui-switch-tab a 'terminal)
                       (egaf-market-api-select-symbol a "sh000001")))
        (cons "<f4>" (lambda (a)
                       (egaf-market-ui-switch-tab a 'terminal)
                       (egaf-market-api-select-symbol a "sz399001")))
        (cons "2" (lambda (a) (egaf-market-ui-switch-tab a 'screener)))
        (cons "3" (lambda (a) (egaf-market-ui-switch-tab a 'f9)))
        (cons "<f9>" (lambda (a) (egaf-market-ui-switch-tab a 'f9)))
        (cons "<f10>" (lambda (a) (egaf-market-ui-switch-tab a 'f9)))
        (cons "4" (lambda (a) (egaf-market-ui-switch-tab a 'boards)))
        (cons "5" (lambda (a) (egaf-market-ui-switch-tab a 'options)))
        (cons "6" (lambda (a) (egaf-market-ui-switch-tab a 'review)))
        (cons "7" (lambda (a) (egaf-market-ui-switch-tab a 'paper)))
        (cons "+" (lambda (a) (egaf-market-ui-chart-zoom a 0.80)))))

(egaf-ui-define-transient egaf-market-dispatch egaf-market
  "Centered EGAF GPU command & help palette for `egaf-market'."
  :banner
  (lambda (a)
    (if (null a)
        "EGAF Multi-Market Research, Options, Screener & Charting Workstation"
      (let ((s (egaf-market--summary-plist a)))
        (format "Market · %s %s (%s) · 周期 %s · 自选 %d 只 · 触摸板无级精细缩放"
                (or (plist-get s :name) (plist-get s :symbol) "")
                (egaf-market-ui--fmt-price (plist-get s :last))
                (egaf-market-ui--fmt-pct (plist-get s :change-pct))
                (or (plist-get s :period) "1D")
                (or (plist-get s :watchlist-count) 0)))))
  (("七大工作区"
    ("1"    "看盘终端 (F5 分时/筹码/画线)"    :action :tab :args (terminal))
    ("2"    "选股中心 (多因子排行/可转债双低)" :action :tab :args (screener))
    ("3"    "F9 深度资料与多股同屏 PK"        :action :tab :args (f9))
    ("4"    "板块热力 (行业/概念穿透成分股)"  :action :tab :args (boards))
    ("5"    "期权衍生品台 (全Greeks/策略损益)" :action :tab :args (options))
    ("6"    "复盘与宏观汇率 (国债利差/两融)"  :action :tab :args (review))
    ("7"    "实盘持仓记账与独立模拟盘"        :action :tab :args (paper))
    ("<f3>" "直达上证指数 (sh000001)"         :action :goto-benchmark :args ("sh000001"))
    ("<f4>" "直达深证成指 (sz399001)"         :action :goto-benchmark :args ("sz399001"))
    ("<f5>" "分时 / K 线快速切换"             :action :toggle-intraday)
    ("<f9>" "直达 F9 深度资料与同屏 PK"       :action :tab :args (f9))
    ("O"    "直达期权衍生品工作台"            :action :open-options)
    ("S"    "交互式偏好设置 (指数/配色/字体)" :action :open-settings)
    ("/"    "全市场搜股票/拼音/代码"          :action :search)
    ("M-p"  "上一只自选标的"                  :action :prev-symbol :transient t)
    ("M-n"  "下一只自选标的"                  :action :next-symbol :transient t))
   ("K 线画线、无级缩放、筹码峰与多图"
    ("d" "开启/取消 K 线两点趋势射线画线" :action :toggle-draw-trend :transient t)
    ("r" "开启/清除 K 线两根区间测距尺"   :action :toggle-ruler :transient t)
    ("y" "切换右侧 CYQ 筹码分布峰与平均成本" :action :toggle-cyq :transient t)
    ("v" "切换单图/双图/四图/三周期同屏"  :action :cycle-layout :transient t)
    ("," "向左滑看更早 K 线 (自动懒加载)" :action :pan-left :transient t)
    ("." "向右滑看后续 K 线 (或双指横滑)" :action :pan-right :transient t)
    ("-" "缩小看更多 K 线 (或触摸板下滑)" :action :zoom-out :transient t)
    ("=" "放大看细节 K 线 (或触摸板上滑)" :action :zoom-in :transient t)
    ("0" "回到最新实时 K 线 (或双击图表)" :action :reset-chart :transient t)
    ("[" "更快周期 (分时..年K)"           :action :prev-timeframe :transient t)
    ("]" "更大周期 (分时..年K)"           :action :next-timeframe :transient t)
    ("m" "切换主图叠加 (MA/BOLL/EMA)"     :action :cycle-main-ind :transient t)
    ("i" "切换副图指标 (VOL/MACD/KDJ/RSI)" :action :cycle-sub-ind :transient t))
   ("预警、自选迁移、浮窗与环境工具"
    ("<f1>"    "当日全量逐笔成交明细 (F1)"    :action :open-ticks :args (ticks))
    ("<f2>"    "当日分价成交分布表 (F2)"      :action :open-ticks :args (levels))
    ("b"       "盘后数据下载中心 (自选/核心300/全市场)" :action :open-data-download)
    ("I"       "导入/导出东财·通达信自选 (.dat/.blk)" :action :import-watchlist)
    ("M"       "开启/关闭无模态角落盯盘浮窗"  :action :toggle-float)
    ("A"       "AI 投研副驾面板 (诊股/PK/选股/复盘)" :action :toggle-ai)
    ("a"       "实时到价突破与异动预警中心" :action :open-alerts)
    ("n"       "盘面随手记与 K 线时间轴锚点" :action :open-note)
    ("o"       "导出结构化投研档案 (Org/AI)" #'egaf-market-export-dossier)
    ("E"       "导出市场与组合快照报告 (Org)" #'egaf-market-export-report)
    ("L"       "插入/复制当前标的 Org 深链"  #'egaf-market-org-insert-link)
    ("C"       "导出 SVG 图表内嵌 Org 文档"  #'egaf-market-org-insert-chart)
    ("R"       "生成盘后复盘日报 (Org/AI)"   #'egaf-market-daily-review)
    ("D"       "诊断运行环境与多源行情延迟" :action :check-env)
    ("z"       "折叠 / 展开左侧自选栏"    :action :toggle-watch-pane :transient t)
    ("Z"       "全屏 18 列自选行情墙"     :action :toggle-watch-fullscreen)
    ("p"       "折叠 / 展开右侧 F5 盘口"  :action :toggle-f5-dock :transient t)
    ("f"       "收藏 / 移出自选"          :action :toggle-watchlist :transient t)
    ("c"       "红绿涨跌配色切换"         :action :toggle-colors :transient t)
    ("F"       "切换金融字体方案"         :action :cycle-font :transient t)
    ("t"       "切换外观主题"             :action :cycle-theme :transient t)
    ("g"       "立即刷新数据"             :action :refresh :transient t)
    ("SPC"     "暂停 / 恢复轮询"          :action :toggle-pause :transient t)
    ("C-x C-q" "文本原位编排持仓/自选"    #'egaf-dom-toggle-edit)
    ("s"       "显隐侧边栏看盘条"         #'egaf-market-sidebar))))

(defun egaf-market-sidebar--sync-from-main (main)
  "Mirror live state from MAIN `egaf-market' app into `egaf-market-sidebar'."
  (when-let* ((sb (egaf-app-find 'egaf-market-sidebar)))
    (when (and (egaf-live-p main) (egaf-live-p sb) (not (eq main sb)))
      (egaf-batch
        (dolist (k '(:benchmarks :watchlist :watchlist-groups :pinned-top
                     :selected-symbol :committed-symbol :kline :kline-bars :live-quote
                     :breadth :radar-items :hotlist-rows :real-holdings
                     :portfolio :pinned-symbols :pinned-quotes
                     :float-layout :sidebar-layout :float-filter :scroll-wrap
                     :color-scheme :updated-at))
          (egaf-set sb k (egaf-untracked (egaf-get main k))))))))

(defun egaf-market-sidebar--initial-state ()
  "Construct sidebar state sharing `egaf-market' worker when main app is open."
  (let ((main (egaf-app-find 'egaf-market)))
    (if (not (and main (egaf-live-p main)))
        (egaf-market--initial-state)
      (let ((st (copy-sequence (egaf-market--initial-state))))
        (when-let* ((tmp-c (plist-get st :client)))
          (egaf-market-api-stop tmp-c))
        (setq st (plist-put st :client (egaf-untracked (egaf-get main :client)))
              st (plist-put st :owns-client nil))
        (dolist (k '(:benchmarks :watchlist :watchlist-groups :pinned-top
                     :selected-symbol :committed-symbol :kline :kline-bars :live-quote
                     :breadth :radar-items :hotlist-rows :real-holdings
                     :portfolio :pinned-symbols :pinned-quotes
                     :float-layout :sidebar-layout :float-filter :scroll-wrap
                     :color-scheme :updated-at))
          (setq st (plist-put st k (egaf-untracked (egaf-get main k)))))
        st))))

(defun egaf-market-sidebar--on-tick (main _quote)
  "Forward live `stream_tick' price updates from MAIN into `egaf-market-sidebar'."
  (egaf-market-sidebar--sync-from-main main))

(defun egaf-market-sidebar--on-mount (sb)
  "Mount sidebar SB, syncing with main `egaf-market' when shared."
  (add-hook 'egaf-market-data-hook #'egaf-market-sidebar--sync-from-main)
  (add-hook 'egaf-market-tick-hook #'egaf-market-sidebar--on-tick)
  (if (egaf-untracked (egaf-get sb :owns-client t))
      (egaf-market--on-mount sb)
    (let ((th (egaf-untracked (egaf-get sb :theme 'emacs)))
          (main (egaf-app-find 'egaf-market)))
      (unless (eq th 'emacs)
        (egaf-set-palette sb th))
      (egaf-market-ui-apply-font-preset
       sb (egaf-untracked (egaf-get sb :font-preset egaf-market-font-preset)) t)
      (when (and main (egaf-live-p main))
        (let ((mc (egaf-untracked (egaf-get main :client))))
          (when (and (egaf-market-client-p mc)
                     (not (egaf-market-client-mock-p mc))
                     (not (process-live-p (egaf-market-client-proc mc))))
            (egaf-market--bootstrap main)))
        (egaf-market-sidebar--sync-from-main main)))))

(defun egaf-market-sidebar--cleanup (sb)
  "Clean up sidebar SB without killing a shared `egaf-market' worker."
  (remove-hook 'egaf-market-data-hook #'egaf-market-sidebar--sync-from-main)
  (remove-hook 'egaf-market-tick-hook #'egaf-market-sidebar--on-tick)
  (egaf-market--cleanup sb))

(defun egaf-market-sidebar--poll-step (sb done)
  "Poll standalone sidebar SB, or defer when main `egaf-market' is active."
  (let ((main (egaf-app-find 'egaf-market)))
    (if (and main (egaf-live-p main) (not (eq main sb)))
        (progn
          (egaf-market-sidebar--sync-from-main main)
          (funcall done (egaf-untracked (egaf-get sb :updated-at))))
      (unless (egaf-untracked (egaf-get sb :owns-client t))
        (let ((fresh-c (egaf-market-client-create
                        :mock-p (eq egfx-default-backend 'mock)
                        :app sb)))
          (egaf-batch
            (egaf-set sb :client fresh-c)
            (egaf-set sb :owns-client t))
          (egaf-market--bootstrap sb)))
      (egaf-market--poll-step sb done))))

(egaf-defapp egaf-market-sidebar
  :doc "Toggle the compact docked market watchlist & sparkline sidebar."
  :buffer "*egaf-market-sidebar*"
  :side 'right
  :side-width egaf-market-sidebar-width
  :toggle t
  :palette :theme
  :typography :font-preset
  :state #'egaf-market-sidebar--initial-state
  :render #'egaf-market--render-sidebar
  :on-mount #'egaf-market-sidebar--on-mount
  :on-unmount #'egaf-market-sidebar--cleanup
  :poll (list :interval 6.0 :key :last-poll-tick :immediate nil
              :fn #'egaf-market-sidebar--poll-step))

(provide 'egaf-market)
;;; egaf-market.el ends here
