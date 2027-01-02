;;; egaf-market-api.el --- Non-blocking multi-market & trading bridge for EGAF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep-Alive NDJSON client talking to the built-in zero-dependency
;; `scripts/market-worker.mjs' daemon for multi-market quotes (CN A-shares,
;; HK, US, futures, FX), candlesticks, sector breadth/heatmaps, full-coverage
;; options T-chains (ETF, CFFEX index, SHFE commodity, US equity/ETF), and
;; dual-mode paper/plan + LongPort OpenAPI broker execution.
;; Under headless `'mock' backend tests, serves deterministic offline fixtures
;; with zero subprocess or network I/O.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'egaf)

(declare-function egaf-market-ui-apply-font-preset "egaf-market-ui-core"
                  (app preset &optional silent))
(declare-function egaf-market-ui--sync-float "egaf-market-ui-modals"
                  (&optional source-app quote))
(declare-function egaf-market-ui-float-active-p "egaf-market-ui-modals" ())
(declare-function egaf-market-ui--resize-float-to-layout "egaf-market-ui-modals"
                  (&optional app))

(defvar egaf-market-persist-in-mock nil
  "When non-nil, write local state snapshots even under `'mock' backend.")

(defconst egaf-market-api-default-benchmarks
  '("sh000001" "sh000300" "sz399006" "hkHSTECH" "yh_^IXIC" "hf_GC" "yh_USDCNH=X")
  "Default global and A-share benchmark symbols shown in the top ticker bar.")

(defconst egaf-market-api-period-labels
  '(("1d"  . "分时")
    ("5d"  . "5日")
    ("1m"  . "1分")
    ("5m"  . "5分")
    ("15m" . "15分")
    ("30m" . "30分")
    ("60m" . "60分")
    ("1D"  . "日K")
    ("1W"  . "周K")
    ("1M"  . "月K")
    ("1Q"  . "季K")
    ("1Y"  . "年K"))
  "Canonical chart timeframe codes and display labels.")

(defconst egaf-market-api-default-chart-periods
  '("1d" "5d" "1m" "5m" "15m" "30m" "60m" "1D" "1W" "1M" "1Q" "1Y")
  "Default ordered timeframe codes shown in the chart period ribbon.")

(defconst egaf-market-api-default-watch-columns
  '(code name change_pct last change speed_pct
    turnover_pct vol_ratio main_inflow amount volume
    open high low amplitude_pct pe_dyn float_cap
    total_cap chg_5d chg_ytd industry)
  "Default 22-column symbol order for expanded Tongdaxin watchlist view.")

(defconst egaf-market-api-default-screener-columns
  '(code name change_pct last change speed_pct
    turnover_pct vol_ratio main_inflow amount volume
    amplitude_pct open high low prev_close
    pe_ttm pb roe float_cap total_cap
    chg_5d ytd_pct industry in_watchlist)
  "Default 25-column symbol order for multi-factor screener view.")

(defconst egaf-market-api-ai-providers
  '(("deepseek"   :label "DeepSeek"        :base-url "https://api.deepseek.com/v1"
                  :fast "deepseek-chat"    :deep "deepseek-reasoner"       :env "DEEPSEEK_API_KEY")
    ("openrouter" :label "OpenRouter"      :base-url "https://openrouter.ai/api/v1"
                  :fast "deepseek/deepseek-chat" :deep "deepseek/deepseek-r1" :env "OPENROUTER_API_KEY")
    ("local"      :label "本地 DGX/Ollama" :base-url "http://127.0.0.1:11434/v1"
                  :fast "qwen2.5:14b"      :deep "deepseek-r1:32b"         :env "LOCAL_LLM_API_KEY")
    ("openai"     :label "OpenAI"          :base-url "https://api.openai.com/v1"
                  :fast "gpt-4o-mini"      :deep "gpt-4o"                  :env "OPENAI_API_KEY")
    ("anthropic"  :label "Claude"          :base-url "https://api.anthropic.com/v1"
                  :fast "claude-3-5-haiku-latest" :deep "claude-sonnet-4-20250514" :env "ANTHROPIC_API_KEY")
    ("gemini"     :label "Gemini"          :base-url "https://generativelanguage.googleapis.com/v1beta/openai"
                  :fast "gemini-2.5-flash" :deep "gemini-2.5-pro"          :env "GEMINI_API_KEY")
    ("custom"     :label "自定义兼容"      :base-url "https://api.deepseek.com/v1"
                  :fast "deepseek-chat"    :deep "deepseek-reasoner"       :env "OPENAI_API_KEY"))
  "Catalog of built-in AI provider presets and default fast/deep model pairs.")

(defconst egaf-market-api-ai-styles
  '(("balanced" . "均衡客观")
    ("momentum" . "趋势与资金")
    ("value"    . "基本面估值")
    ("risk"     . "风控优先"))
  "Research perspective presets injected into the AI analyst system prompt.")

;;;; Single-Source Elisp Preferences (`defcustom' <-> Visual Settings Page)

(defgroup egaf-market nil
  "Graphical CN/HK/US & Options research, screening and charting workstation."
  :group 'applications
  :prefix "egaf-market-")

(defcustom egaf-market-default-theme 'emacs
  "Default visual appearance for `egaf-market' (`emacs', `dark', or `light')."
  :type '(choice (const :tag "Follow Emacs Host Theme" emacs)
                 (const :tag "Terminal Dark" dark)
                 (const :tag "Paper Light" light))
  :group 'egaf-market)

(defcustom egaf-market-color-scheme 'cn
  "Directional color convention (`cn' Red-Up/Green-Down or `intl')."
  :type '(choice (const :tag "CN Red-Up / Green-Down" cn)
                 (const :tag "Global Green-Up / Red-Down" intl))
  :group 'egaf-market)

(defcustom egaf-market-font-preset 'quant
  "Typography preset symbol or `(egaf-typography-pair LATIN CJK)' plist."
  :type 'sexp
  :group 'egaf-market)

(defcustom egaf-market-ui-scale 'auto
  "UI zoom factor (`auto' or numeric scale multiplier `0.5..3.0')."
  :type '(choice (const :tag "Auto DPI & Host Font Scale" auto)
                 (number :tag "Fixed Zoom Factor (0.5..3.0)"))
  :group 'egaf-market)

(defcustom egaf-market-hero-layout 'standard
  "Top quote header density (`standard' 2-row header or `sidebar' compact)."
  :type '(choice (const :tag "Standard Two-Row Header" standard)
                 (const :tag "Compact Header (Metrics in F5 Dock)" sidebar))
  :group 'egaf-market)

(defcustom egaf-market-benchmark-symbols
  (copy-sequence egaf-market-api-default-benchmarks)
  "Ordered list of benchmark/ETF/stock ticker symbols in the pulse bar."
  :type '(repeat string)
  :group 'egaf-market)

(defcustom egaf-market-pulse-position 'top
  "Placement of the global benchmark & breadth strip (`top', `bottom', `hidden')."
  :type '(choice (const :tag "Top Bar" top)
                 (const :tag "Above Bottom Statusbar" bottom)
                 (const :tag "Hidden" hidden))
  :group 'egaf-market)

(defcustom egaf-market-show-breadth t
  "Non-nil displays A-share advance/decline bar and total turnover in pulse bar."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-shift-hover-select t
  "Non-nil switches main chart when hovering rows while holding `Shift'."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-shift-hover-revert nil
  "When non-nil, releasing `Shift' returns to pre-Shift symbol unless clicked."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-hover-select-symbol nil
  "Unshifted row hover behavior (`nil' off, `preview' mini-chart card, or `t')."
  :type '(choice (const :tag "Off (Default)" nil)
                 (const :tag "Floating Mini-Chart Preview Card" preview)
                 (const :tag "Switch Main Chart Immediately" t))
  :group 'egaf-market)

(defcustom egaf-market-hover-delay 0.15
  "Dwell debounce delay in seconds before row hover preview or selection fires."
  :type 'number
  :group 'egaf-market)

(defcustom egaf-market-hover-open-overflow nil
  "When non-nil, hovering over `+N' overflow pills opens the quote popover."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-scroll-wrap nil
  "Table scroll wrap mode (`nil' off, `edge' boundary wrap, or `ring'/`t')."
  :type '(choice (const :tag "Off (Default)" nil)
                 (const :tag "Boundary Edge Wrap (Tongdaxin Style)" edge)
                 (const :tag "Seamless Continuous Ring" t)
                 (const :tag "Seamless Continuous Ring (Symbol)" ring))
  :group 'egaf-market)

(defcustom egaf-market-float-persist t
  "Non-nil auto-restores active corner float session when leaving `*egaf-market*'."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-sidebar-layout 'inherit
  "Composable module layout for `egaf-market-sidebar' (`inherit' or module tree)."
  :type 'sexp
  :group 'egaf-market)

(defcustom egaf-market-auto-overlay nil
  "Auto-overlay benchmark when switching symbols.
`nil' disables automatic overlay; `industry' overlays the stock's primary
industry board (`BKxxxx'); `leader' overlays the top same-sector hot leader
stock; `both' overlays both the primary industry board and sector leader."
  :type '(choice (const :tag "Off (Default)" nil)
                 (const :tag "Primary Industry Board" industry)
                 (const :tag "Same-Sector Hot Leader Stock" leader)
                 (const :tag "Industry Board + Hot Leader Stock" both))
  :group 'egaf-market)

(defcustom egaf-market-overlay-align 'locked
  "K-line `+对比' overlay alignment mode.
`locked' (default) locks the `0%' anchor date when comparison is enabled so
zooming and panning keep relative positions completely stable without jumping;
`latest' anchors at the latest trading close; `visible-start' re-anchors `0%'
dynamically to the leftmost visible candle."
  :type '(choice (const :tag "Locked Anchor Date 0% (Zoom-Stable Default)" locked)
                 (const :tag "Latest Close Aligned (Zoom-Stable)" latest)
                 (const :tag "Visible First Bar Dynamic 0%" visible-start))
  :group 'egaf-market)

(defcustom egaf-market-show-us-prepost nil
  "Non-nil includes US `04:00-20:00 ET' pre/post sessions on `分时' (`1d')."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-show-cost-line t
  "Non-nil projects active real/paper holding cost price line onto main chart."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-screener-preview nil
  "Non-nil opens inline linked K-line preview split pane in wide Screener."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-watch-builtin-tabs '(cn hkus fut)
  "Built-in market filter tabs shown on watchlist bar (`cn', `hkus', `fut')."
  :type '(repeat symbol)
  :group 'egaf-market)

(defcustom egaf-market-chart-periods
  (copy-sequence egaf-market-api-default-chart-periods)
  "Ordered chart timeframe codes rendered in the chart period ribbon."
  :type '(repeat string)
  :group 'egaf-market)

(defcustom egaf-market-float-layout '(hero watchlist)
  "Composable vertical & horizontal module tree for `egaf-market-float'.
May be a flat list of module symbols (stacked vertically), or nested
`(:vstack CHILD ...)' and `(:hstack CHILD ...)' forms.  Built-in module IDs:
`hero', `watchlist', `breadth', `radar', `holdings', `indices', `pinned',
plus any custom module registered via `egaf-market-register-float-module'."
  :type 'sexp
  :group 'egaf-market)

(defcustom egaf-market-float-placement 'bottom-right
  "Corner (`bottom-right', `top-right', `bottom-left', `top-left') or `(X . Y)'."
  :type 'sexp
  :group 'egaf-market)

(defcustom egaf-market-float-size nil
  "Custom `(WIDTH . HEIGHT)' in `dp' for `egaf-market-float', or nil for auto-fit."
  :type '(choice (const :tag "Auto-Fit Active Float Layout" nil)
                 (cons :tag "Custom (WIDTH . HEIGHT) in dp" integer integer))
  :group 'egaf-market)

(defcustom egaf-market-float-filter 'all
  "Default watchlist filter in `egaf-market-float' (`all', `holdings', etc.)."
  :type 'sexp
  :group 'egaf-market)

(defcustom egaf-market-default-adj "qfq"
  "Default K-line price adjustment mode (`\"qfq\"', `\"none\"', or `\"hfq\"')."
  :type '(choice (const :tag "Forward Adjusted (前复权)" "qfq")
                 (const :tag "Unadjusted (不复权)" "none")
                 (const :tag "Backward Adjusted (后复权)" "hfq"))
  :group 'egaf-market)

(defcustom egaf-market-main-indicator 'ma
  "Default main-chart overlay indicator (`ma', `boll', `ema', `vwap', etc.)."
  :type 'symbol
  :group 'egaf-market)

(defcustom egaf-market-indicator-preset 'classic
  "Moving-average & Bollinger period preset (`classic', `swing', or `fast')."
  :type '(choice (const :tag "Classic 5/10/20/60" classic)
                 (const :tag "Swing 5/20/60/120" swing)
                 (const :tag "Short-Term 5/13/34/55" fast))
  :group 'egaf-market)

(defcustom egaf-market-sub-indicators '(vol macd)
  "Active stacked K-line subchart indicators (`vol', `macd', `kdj', `rsi')."
  :type '(repeat symbol)
  :group 'egaf-market)

(defcustom egaf-market-chart-bars 90
  "Default visible candlestick count per screen (`18..640')."
  :type 'integer
  :group 'egaf-market)

(defcustom egaf-market-show-auction 'auto
  "CN `09:15-09:25' call auction visibility on `分时' (`auto', t, or nil)."
  :type '(choice (const :tag "Auto During 09:15-09:30" auto)
                 (const :tag "Always Show" t)
                 (const :tag "Hide" nil))
  :group 'egaf-market)

(defcustom egaf-market-tick-order 'bottom
  "Intraday tick tape direction (`bottom' newest at bottom, `top' newest at top)."
  :type '(choice (const :tag "Newest Tick at Bottom" bottom)
                 (const :tag "Newest Tick at Top" top))
  :group 'egaf-market)

(defcustom egaf-market-watch-open t
  "Non-nil opens the watchlist pane by default in `egaf-market'."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-watch-dock 'left
  "Watchlist dock position (`left' sidebar or `bottom' below K-line chart)."
  :type '(choice (const :tag "Left Sidebar" left)
                 (const :tag "Bottom Deck Below Chart" bottom))
  :group 'egaf-market)

(defcustom egaf-market-watch-columns
  (copy-sequence egaf-market-api-default-watch-columns)
  "Enabled column keys for wide/bottom/fullscreen watchlist tables."
  :type '(repeat symbol)
  :group 'egaf-market)

(defcustom egaf-market-screener-columns
  (copy-sequence egaf-market-api-default-screener-columns)
  "Enabled column keys for the multi-factor stock screener table."
  :type '(repeat symbol)
  :group 'egaf-market)

(defcustom egaf-market-f5-dock-open t
  "Non-nil opens the right `F5' orderbook & brief dock by default."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-pinned-symbols nil
  "List of symbol strings pinned to the bottom-right statusbar strip."
  :type '(repeat string)
  :group 'egaf-market)

(defcustom egaf-market-refresh-interval 5.0
  "Periodic quote and K-line polling interval in seconds."
  :type 'number
  :group 'egaf-market)

(defcustom egaf-market-paused nil
  "When non-nil, start `egaf-market' with live polling/streaming paused."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-auto-sync-data t
  "Non-nil enables quiet background incremental K-line sync for watchlist symbols."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-post-market-remind t
  "Non-nil shows a gentle post-close reminder when local daily data is behind."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-alert-sound nil
  "Non-nil rings Emacs bell when a price or technical alert triggers."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-alert-os-notify t
  "Non-nil sends a desktop OS notification when an alert triggers."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-alert-telegram nil
  "Non-nil invokes `egaf-market-alert-push-command' when an alert triggers."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-auto-breakout-push nil
  "Non-nil enables automatic post-close/periodic bottom-breakout scan & push."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-ai-provider "deepseek"
  "Active AI Copilot provider ID (e.g. `\"deepseek\"' or `\"openrouter\"')."
  :type 'string
  :group 'egaf-market)

(defcustom egaf-market-ai-base-url ""
  "Custom OpenAI-compatible base URL for AI Copilot (empty uses provider default)."
  :type 'string
  :group 'egaf-market)

(defcustom egaf-market-ai-fast-model ""
  "Fast streaming model ID for AI Copilot (empty uses provider default)."
  :type 'string
  :group 'egaf-market)

(defcustom egaf-market-ai-deep-model ""
  "Deep reasoning model ID for AI Copilot (empty uses provider default)."
  :type 'string
  :group 'egaf-market)

(defcustom egaf-market-ai-style "balanced"
  "AI analyst perspective (`\"balanced\"', `\"momentum\"', `\"value\"', or `\"risk\"')."
  :type 'string
  :group 'egaf-market)

(defcustom egaf-market-ai-custom-prompt ""
  "Optional extra user discipline/rules appended to AI Copilot system prompts."
  :type 'string
  :group 'egaf-market)

(defcustom egaf-market-ai-include-holdings nil
  "Non-nil injects current portfolio holdings into AI Copilot context."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-ai-include-notes t
  "Non-nil injects symbol research notes into AI Copilot context."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-ai-wide-panel nil
  "Non-nil widens the AI Copilot reading pane."
  :type 'boolean
  :group 'egaf-market)

(defcustom egaf-market-ai-risk-pct 1.0
  "Single-trade maximum equity risk budget percentage (`0.1..5.0')."
  :type 'number
  :group 'egaf-market)

(defcustom egaf-market-sidebar-width 38
  "Side-window width in character columns for `egaf-market-sidebar'."
  :type 'integer
  :group 'egaf-market)

(defcustom egaf-market-state-dir (locate-user-emacs-file "egaf-market")
  "Local directory storing SQLite market cache, snapshot, and `0600' credentials."
  :type 'directory
  :group 'egaf-market)

(defcustom egaf-market-sync-directory nil
  "Optional cloud-drive directory (Nutstore / OneDrive / iCloud / Syncthing)
storing the 5 dynamic personal trading datasets (`watchlist.json',
`watchlist_groups.json', `real_holdings.json', `ledger.json', `alerts.json',
`drawings.json', `notes.json', and `notes/*.org') across devices.
Heavy `market.sqlite' history, `snapshot.json', and `0600' secrets stay strictly
machine-local in `egaf-market-state-dir', while UI preferences live in Elisp."
  :type '(choice (const :tag "Local State Directory (No Cloud Sync)" nil)
                 (directory :tag "Cloud Sync Directory"))
  :group 'egaf-market)

(defcustom egaf-market-alert-push-command nil
  "Optional external push command or function for triggered market alerts.
When a list of strings `(PROGRAM ARG...)', runs PROGRAM asynchronously with
the formatted alert message appended as the final argument.  When a function,
calls it with `(MESSAGE ALERT-PLIST)'."
  :type '(choice (const :tag "None" nil)
                 (repeat :tag "Command & Arguments" string)
                 (function :tag "Custom Push Function"))
  :group 'egaf-market)

(defcustom egaf-market-node-program "node"
  "Optional Node.js 18+ executable path (e.g. `node.exe' or `node').
Leave as `\"node\"' for zero-config discovery or EGAF's managed portable
runtime (`M-x egaf-nodejs-install')."
  :type 'string
  :group 'egaf-market)

(defconst egaf-market-api-benchmark-catalog
  '(("sh000001"    :name "上证指数"   :group "A股核心" :market "CN-IDX" :last 3412.68  :change 22.14   :change_pct 0.65)
    ("sz399001"    :name "深证成指"   :group "A股核心" :market "CN-IDX" :last 10842.30 :change 64.10   :change_pct 0.59)
    ("sz399006"    :name "创业板指"   :group "A股核心" :market "CN-IDX" :last 2248.15  :change -9.80   :change_pct -0.43)
    ("sh000300"    :name "沪深300"    :group "A股核心" :market "CN-IDX" :last 3986.42  :change 38.32   :change_pct 0.97)
    ("sh000688"    :name "科创50"     :group "A股核心" :market "CN-IDX" :last 1018.54  :change 14.60   :change_pct 1.45)
    ("sh000016"    :name "上证50"     :group "A股核心" :market "CN-IDX" :last 2692.18  :change 18.40   :change_pct 0.69)
    ("sh000905"    :name "中证500"    :group "A股核心" :market "CN-IDX" :last 5892.35  :change 28.90   :change_pct 0.49)
    ("sh000852"    :name "中证1000"   :group "A股核心" :market "CN-IDX" :last 6124.80  :change -24.10  :change_pct -0.39)
    ("bj899050"    :name "北证50"     :group "A股核心" :market "CN-IDX" :last 1186.40  :change 19.20   :change_pct 1.65)
    ("hkHSI"       :name "恒生指数"   :group "港美指数" :market "HK"     :last 20098.40 :change 186.20  :change_pct 0.94)
    ("hkHSTECH"    :name "恒生科技"   :group "港美指数" :market "HK"     :last 4526.90  :change 74.20   :change_pct 1.67)
    ("yh_^IXIC"    :name "纳斯达克"   :group "港美指数" :market "US"       :last 20031.10 :change 148.50  :change_pct 0.75)
    ("yh_^GSPC"    :name "标普500"    :group "港美指数" :market "US"       :last 6042.80  :change 36.40   :change_pct 0.61)
    ("yh_^DJI"     :name "道琼斯"     :group "港美指数" :market "US"       :last 43328.50 :change 192.10  :change_pct 0.45)
    ("yh_^SOX"     :name "费城半导体" :group "港美指数" :market "US"       :last 5182.40  :change 68.30   :change_pct 1.34)
    ("yh_^N225"    :name "日经225"    :group "港美指数" :market "INTL-IDX" :last 39894.50 :change -142.20 :change_pct -0.35)
    ("yh_^KS11"    :name "韩国KOSPI"  :group "港美指数" :market "INTL-IDX" :last 2404.77  :change -5.28   :change_pct -0.22)
    ("yh_^TWII"    :name "台湾加权"   :group "港美指数" :market "INTL-IDX" :last 23190.20 :change 84.60   :change_pct 0.37)
    ("yh_^GDAXI"   :name "德国DAX"     :group "港美指数" :market "INTL-IDX" :last 19984.30 :change 76.10   :change_pct 0.38)
    ("yh_^FTSE"    :name "英国富时100" :group "港美指数" :market "INTL-IDX" :last 8149.80  :change 28.40   :change_pct 0.35)
    ("hf_CHA50CFD" :name "富时中国A50" :group "股指期货" :market "FUT"      :last 13486.00 :change 52.00   :change_pct 0.39)
    ("nf_IF0"      :name "沪深300主连" :group "股指期货" :market "FUT"      :last 3912.20  :change 7.80    :change_pct 0.20)
    ("nf_IH0"      :name "上证50主连"  :group "股指期货" :market "FUT"      :last 2769.20  :change 2.20    :change_pct 0.08)
    ("nf_IC0"      :name "中证500主连" :group "股指期货" :market "FUT"      :last 6293.60  :change 92.40   :change_pct 1.49)
    ("nf_IM0"      :name "中证1000主连" :group "股指期货" :market "FUT"     :last 5874.40  :change 84.50   :change_pct 1.46)
    ("hf_NQ"       :name "小型纳指连续" :group "股指期货" :market "FUT"     :last 27810.04 :change -9.21   :change_pct -0.03)
    ("hf_ES"       :name "小型标普连续" :group "股指期货" :market "FUT"     :last 7378.98  :change -12.52  :change_pct -0.17)
    ("hf_YM"       :name "小型道指连续" :group "股指期货" :market "FUT"     :last 50179.00 :change -136.00 :change_pct -0.27)
    ("hf_GC"       :name "纽约黄金"    :group "宏观商品" :market "FUT"      :last 3581.50  :change 47.90   :change_pct 1.36)
    ("nf_AU0"      :name "沪金主连"    :group "宏观商品" :market "FUT"      :last 768.60   :change 0.23    :change_pct 0.03)
    ("hf_SI"       :name "COMEX白银"   :group "宏观商品" :market "FUT"      :last 42.00    :change 1.43    :change_pct 3.53)
    ("nf_AG0"      :name "沪银主连"    :group "宏观商品" :market "FUT"      :last 9972.00  :change 72.00   :change_pct 0.73)
    ("hf_CL"       :name "WTI原油"     :group "宏观商品" :market "FUT"      :last 79.15    :change 2.79    :change_pct 3.65)
    ("hf_OIL"      :name "布伦特原油"  :group "宏观商品" :market "FUT"      :last 87.33    :change 3.01    :change_pct 3.57)
    ("nf_SC0"      :name "原油主连"    :group "宏观商品" :market "FUT"      :last 567.70   :change 0.80    :change_pct 0.14)
    ("yh_USDCNH=X" :name "离岸人民币"  :group "宏观商品" :market "FX"       :last 7.2845   :change -0.0115 :change_pct -0.16))
  "Curated global and A-share benchmark index catalog for top ticker bar.")

(defconst egaf-market-api-indicator-presets
  '((classic . (:label "经典 5/10/20/60"
                :cfg (:ma [5 10 20 60] :boll_n 20 :boll_k 2.0)))
    (swing   . (:label "波段 5/20/60/120"
                :cfg (:ma [5 20 60 120] :boll_n 20 :boll_k 2.5)))
    (fast    . (:label "短线 5/13/34/55"
                :cfg (:ma [5 13 34 55] :boll_n 14 :boll_k 2.0))))
  "Configurable technical indicator presets shared by K-line and settings.")

(defun egaf-market-api-indicator-cfg (app)
  "Return worker `:indicator_cfg' plist for APP's active `:indicator-preset'."
  (let ((pr (and app (egaf-untracked (egaf-get app :indicator-preset 'classic)))))
    (plist-get (cdr (or (assq pr egaf-market-api-indicator-presets)
                        (car egaf-market-api-indicator-presets)))
               :cfg)))

(defvar egaf-market-data-hook nil
  "Normal hook run with `(APP)' whenever live market or portfolio state updates.")

(defvar egaf-market-tick-hook nil
  "Normal hook run with `(APP QUOTE)' on every live SSE/fast-stream tick.")

(defvar egaf-market-alert-hook nil
  "Normal hook run with `(APP ALERT)' whenever a price or technical alert fires.")

(defvar egaf-market--custom-indicators nil
  "Alist of user-registered K-line overlays `(ID . (:label L :fn FN :color C))'.")

(defvar egaf-market--custom-screeners nil
  "Alist of user-registered screener presets `(ID . (:label L :predicate FN))'.")

(defvar egaf-market--custom-float-modules nil
  "Alist of user-registered composable modules for `egaf-market-float'.")

(defun egaf-market-register-indicator (id label fn &optional color)
  "Register custom main-chart indicator ID with LABEL and compute FN.
FN receives `(BAR-VEC)' and returns a vector or list of numeric price values
aligned with BAR-VEC (nil entries skipped).  Optional COLOR sets the stroke."
  (let* ((sym-id (if (symbolp id) id (intern (format "%s" id))))
         (entry (cons sym-id (list :label (format "%s" label)
                                   :fn fn
                                   :color (or color "#22d3ee")))))
    (setq egaf-market--custom-indicators
          (append (assq-delete-all sym-id egaf-market--custom-indicators)
                  (list entry)))
    sym-id))

(defun egaf-market-register-screener (id label predicate)
  "Register a custom Screener preset ID with LABEL and row filter PREDICATE.
PREDICATE is called with each screener ROW plist and returns non-nil to keep."
  (let* ((str-id (format "custom:%s" (if (symbolp id) (symbol-name id) id)))
         (entry (cons str-id (list :label (format "%s" label) :predicate predicate))))
    (setq egaf-market--custom-screeners
          (append (assoc-delete-all str-id egaf-market--custom-screeners)
                  (list entry)))
    str-id))

(defun egaf-market-register-float-module (id &rest props)
  "Register composable float module ID with PROPS for `egaf-market-float'.
PROPS accepts `:title' (string), `:render' (`(lambda (app st vw vh) -> node)' or
`(lambda (ctx-plist) -> node)'), `:flex' (number or nil), `:min-height' (dp),
and `:on-enable' (`(lambda (app))')."
  (let* ((sym-id (if (symbolp id) id (intern (format "%s" id))))
         (render-fn (plist-get props :render))
         (title (or (plist-get props :title)
                    (plist-get props :label)
                    (symbol-name sym-id))))
    (unless (functionp render-fn)
      (error "egaf-market-register-float-module: `:render' must be a function"))
    (let ((entry (cons sym-id
                       (list :id sym-id
                             :title (format "%s" title)
                             :render render-fn
                             :flex (plist-get props :flex)
                             :min-height (float (or (plist-get props :min-height) 84.0))
                             :on-enable (plist-get props :on-enable)
                             :custom t))))
      (setq egaf-market--custom-float-modules
            (append (assq-delete-all sym-id egaf-market--custom-float-modules)
                    (list entry)))
      (when (and (fboundp 'egaf-market-ui-float-active-p)
                 (egaf-market-ui-float-active-p))
        (egaf-market-ui--sync-float))
      sym-id)))

(cl-defstruct (egaf-market-client (:constructor egaf-market-client-create))
  proc
  buf
  app
  (seq 0)
  (pending (make-hash-table :test #'eql))
  (cache (make-hash-table :test #'equal))
  mock-p
  (kline-gen 0)
  (opt-gen 0)
  (opt-kl-gen 0)
  (f9-gen 0)
  (scr-gen 0)
  (rev-gen 0)
  (ovl-gen 0)
  (pk-gen 0)
  (f5-gen 0)
  (brief-gen 0)
  (dock-ticks-gen 0)
  ext-in-flight
  flash-timer
  (last-flash-seq 0)
  watch-flash-timer
  (last-wl-sync-ts 0.0)
  chart-dragging
  deferred-tail
  sub-timer
  prefetch-timer
  bg-pending
  bg-reveal-fn
  bg-was-hidden
  starting-proc
  missing-node
  (last-reveal-sync-ts 0.0))

(declare-function egaf-market-ui-open-announcement-modal "egaf-market-ui-modals"
                  (app title date column url body &optional art-code))

(defun egaf-market-api-cn-auction-capable-p (symbol period)
  "Return non-nil when SYMBOL and PERIOD support CN `09:15-09:25' call auction."
  (and (equal period "1d")
       (stringp symbol)
       (not (null (string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'"
                                  (downcase symbol))))))

(defun egaf-market-api-want-auction-p (app &optional symbol period)
  "Return non-nil when CN `09:15-09:25' call auction curve is active on APP."
  (let* ((eff-sym (or symbol
                      (and (egaf-live-p app)
                           (egaf-untracked (egaf-get app :selected-symbol)))))
         (eff-per (or period
                      (and (egaf-live-p app)
                           (egaf-untracked (egaf-get app :period)))
                      "1D")))
    (when (egaf-market-api-cn-auction-capable-p eff-sym eff-per)
      (let ((pref (if (egaf-live-p app)
                      (egaf-untracked (egaf-get app :show-auction 'auto))
                    'auto)))
        (cond
         ((eq pref t) t)
         ((null pref) nil)
         (t
          (let* ((cst (decode-time (current-time) (* 8 3600)))
                 (dow (nth 6 cst))
                 (hm (+ (* 100 (nth 2 cst)) (nth 1 cst))))
            (and (>= dow 1) (<= dow 5) (>= hm 915) (<= hm 930)))))))))

(defun egaf-market-api-us-prepost-capable-p (symbol period)
  "Return non-nil when SYMBOL and PERIOD support US `04:00-20:00 ET' pre/post."
  (and (equal period "1d")
       (stringp symbol)
       (let ((ls (downcase symbol)))
         (and (string-prefix-p "yh_" ls)
              (not (string-prefix-p "yh_^" ls))
              (not (string-match-p "=\\(x\\|f\\)\\'" ls))))))

(defun egaf-market-api-want-us-prepost-p (app &optional symbol period)
  "Return non-nil when US `04:00-20:00 ET' pre/post session is active on APP."
  (let* ((eff-sym (or symbol
                      (and (egaf-live-p app)
                           (egaf-untracked (egaf-get app :selected-symbol)))))
         (eff-per (or period
                      (and (egaf-live-p app)
                           (egaf-untracked (egaf-get app :period)))
                      "1D")))
    (and (egaf-market-api-us-prepost-capable-p eff-sym eff-per)
         (egaf-live-p app)
         (not (null (egaf-untracked (egaf-get app :show-us-prepost nil)))))))

(defun egaf-market-api--kline-cache-key (app symbol period adj)
  "Build canonical client LRU cache key for SYMBOL, PERIOD, ADJ, and APP preset."
  (let ((ind-preset (or (and (egaf-live-p app)
                             (egaf-untracked (egaf-get app :indicator-preset)))
                        'classic))
        (auc (egaf-market-api-want-auction-p app symbol period))
        (pp (egaf-market-api-want-us-prepost-p app symbol period)))
    (format "kline:%s:%s:%s:%s%s%s"
            symbol period (or adj "qfq") ind-preset
            (if auc ":auc1" "")
            (if pp ":pp1" ""))))

(defun egaf-market-api--cache-get (client key)
  "Return `(TS . DATA)' entry for KEY from CLIENT memory cache, or nil."
  (when (and (egaf-market-client-p client)
             (hash-table-p (egaf-market-client-cache client)))
    (gethash key (egaf-market-client-cache client))))

(defun egaf-market-api--stitch-kline-prefix (old-kl new-kl)
  "Preserve deeper historical prefix from OLD-KL onto NEW-KL when continuous."
  (let ((old-bars (and (consp old-kl) (plist-get old-kl :bars)))
        (new-bars (and (consp new-kl) (plist-get new-kl :bars))))
    (if (not (and (equal (plist-get old-kl :mode) "candle")
                  (equal (plist-get new-kl :mode) "candle")
                  (equal (plist-get old-kl :symbol) (plist-get new-kl :symbol))
                  (equal (plist-get old-kl :period) (plist-get new-kl :period))
                  (equal (plist-get old-kl :adj) (plist-get new-kl :adj))
                  (> (length old-bars) (length new-bars))
                  (> (length new-bars) 30)))
        new-kl
      (let* ((first-new (car new-bars))
             (head-ts (or (plist-get first-new :full_time)
                          (plist-get first-new :day) ""))
             (head-c (plist-get first-new :close))
             (prefix nil)
             (overlap-b nil))
        (when (not (string-empty-p head-ts))
          (dolist (b old-bars)
            (let ((bts (or (plist-get b :full_time) (plist-get b :day) "")))
              (cond
               ((string< bts head-ts) (push b prefix))
               ((and (null overlap-b) (equal bts head-ts)) (setq overlap-b b))))))
        (setq prefix (nreverse prefix))
        (let* ((ov-c (and overlap-b (plist-get overlap-b :close)))
               (drift-p (and (member (plist-get new-kl :adj) '("qfq" "hfq"))
                             (numberp head-c) (> head-c 0)
                             (numberp ov-c) (> ov-c 0)
                             (> (/ (abs (- (float head-c) (float ov-c))) (float head-c))
                                0.0015))))
          (if (or (null prefix) drift-p)
              new-kl
            (let ((out (copy-sequence new-kl)))
              (setq out (plist-put out :bars (append prefix new-bars)))
              (when (plist-get old-kl :exhausted)
                (setq out (plist-put out :exhausted t)))
              out)))))))

(defun egaf-market-api--cache-put (client key data)
  "Store DATA under KEY in CLIENT memory cache with bounded capacity."
  (when (and (egaf-market-client-p client)
             (hash-table-p (egaf-market-client-cache client))
             data)
    (let* ((tbl (egaf-market-client-cache client))
           (prev (and (stringp key) (string-prefix-p "kline:" key) (gethash key tbl)))
           (eff-data (if prev
                         (egaf-market-api--stitch-kline-prefix (cdr prev) data)
                       data)))
      (when (> (hash-table-count tbl) 160)
        (let ((oldest-k nil)
              (oldest-ts 1e18))
          (maphash (lambda (k v)
                     (when (and (consp v) (< (car v) oldest-ts))
                       (setq oldest-ts (car v) oldest-k k)))
                   tbl)
          (when oldest-k (remhash oldest-k tbl))))
      (puthash key (cons (float-time) eff-data) tbl)
      (setq data eff-data)))
  data)

;;;; Paths & Node Discovery

(defconst egaf-market-api--package-root
  (let* ((here (or (bound-and-true-p byte-compile-current-file)
                   (and load-file-name
                        (not (string-suffix-p ".eln" load-file-name))
                        load-file-name)
                   buffer-file-name))
         (dir (and (stringp here) (file-name-directory (file-truename here)))))
    (and dir
         (if (equal (file-name-nondirectory (directory-file-name dir)) "lisp")
             (file-name-directory (directory-file-name dir))
           dir)))
  "Load-time package root directory for `egaf-market'.")

(defconst egaf-market-api--cloud-path-regexp
  (rx (or "/" "\\")
      (or (seq "OneDrive" (* (not (any "/" "\\"))))
          "iCloud"
          "iCloudDrive"
          "CloudDocs"
          "com~apple~CloudDocs"
          "Mobile Documents"
          "Dropbox"
          (seq "Nutstore" (* (not (any "/" "\\"))))
          "坚果云"
          "Google Drive"
          "GoogleDrive"
          "Syncthing"
          "Nextcloud"
          "ownCloud"
          "BaiduSyncdisk"
          "WPS Cloud")
      (or "/" "\\" eos))
  "Case-insensitive regexp matching cloud-drive dirs unsuitable for SQLite WAL.")

(defconst egaf-market-api--cloud-root-name-regexp
  (rx bos
      (or (seq "OneDrive" (* anything))
          "iCloud"
          "iCloudDrive"
          "com~apple~CloudDocs"
          "Dropbox"
          (seq "Nutstore" (* anything))
          "坚果云"
          "Google Drive"
          "GoogleDrive"
          "BaiduSyncdisk"
          "WPS Cloud")
      eos)
  "Case-insensitive basename regexp matching top-level cloud-drive root folders.")

(defun egaf-market-api--cloud-drive-path-p (path)
  "Return non-nil when PATH resides inside a cloud-synced directory."
  (and (stringp path)
       (not (string-empty-p (string-trim path)))
       (let ((case-fold-search t))
         (not (null (string-match-p
                     egaf-market-api--cloud-path-regexp
                     (expand-file-name (string-trim path))))))))

(defun egaf-market-api--normalize-sync-dir (dir)
  "Normalize cloud sync path DIR, appending `egaf-market' on bare cloud roots.
Prevents dumping JSON files directly into a parent cloud root (`OneDrive/')."
  (when (and (stringp dir) (not (string-empty-p (string-trim dir))))
    (let* ((clean (directory-file-name (expand-file-name (string-trim dir))))
           (base (file-name-nondirectory clean))
           (case-fold-search t))
      (if (and (stringp base)
               (string-match-p egaf-market-api--cloud-root-name-regexp base))
          (expand-file-name "egaf-market" clean)
        clean))))

(defun egaf-market-api--fallback-local-cache-dir ()
  "Return a strictly machine-local directory outside cloud-synced folders."
  (let ((emacs-local (expand-file-name (locate-user-emacs-file "egaf-market"))))
    (if (not (egaf-market-api--cloud-drive-path-p emacs-local))
        emacs-local
      (let ((os-cache (or (and (eq system-type 'windows-nt)
                               (or (getenv "LOCALAPPDATA")
                                   (expand-file-name "~/AppData/Local")))
                          (getenv "XDG_CACHE_HOME")
                          (expand-file-name "~/.cache"))))
        (expand-file-name "emacs-gfx/egaf-market" os-cache)))))

(defun egaf-market-api--configured-cloud-state-dir ()
  "Return cloud sync path if `egaf-market-state-dir' points at a cloud drive."
  (let ((raw (and (boundp 'egaf-market-state-dir)
                  (stringp egaf-market-state-dir)
                  (not (string-empty-p (string-trim egaf-market-state-dir)))
                  egaf-market-state-dir)))
    (when (and raw (egaf-market-api--cloud-drive-path-p raw))
      (egaf-market-api--normalize-sync-dir raw))))

(defun egaf-market-api--state-dir ()
  "Return expanded machine-local state/cache directory for `egaf-market'.
If the user pointed `egaf-market-state-dir' at a cloud drive (e.g. OneDrive),
automatically keeps `market.sqlite' WAL, `snapshot.json', and `0600' secrets in
a strictly local cache directory while routing portable JSON/Org files there."
  (let ((raw (and (boundp 'egaf-market-state-dir)
                  (stringp egaf-market-state-dir)
                  (not (string-empty-p (string-trim egaf-market-state-dir)))
                  (expand-file-name (string-trim egaf-market-state-dir)))))
    (cond
     ((and raw (not (egaf-market-api--cloud-drive-path-p raw))) raw)
     (t (egaf-market-api--fallback-local-cache-dir)))))

(defun egaf-market-api--worker-script ()
  "Locate `scripts/market-worker.mjs' adjacent to this package."
  (or (egaf-nodejs-locate-script 'egaf-market "scripts/market-worker.mjs"
                                 egaf-market-api--package-root)
      (expand-file-name "scripts/market-worker.mjs"
                        (or egaf-market-api--package-root default-directory))))

(defun egaf-market-api--node-executable ()
  "Locate verified Node.js 18+ executable via shared `egaf-nodejs' runtime."
  (egaf-nodejs-executable
   (and (boundp 'egaf-market-node-program) egaf-market-node-program)
   18))

(defun egaf-market-api-node-info (&optional force)
  "Probe Node.js 18+ executable availability (re-probing when FORCE is non-nil)."
  (egaf-nodejs-info
   (and (boundp 'egaf-market-node-program) egaf-market-node-program)
   18 force))

(defun egaf-market-api--snapshot-file ()
  "Return absolute path to `snapshot.json' for `0 ms' cold-boot hydration."
  (expand-file-name "snapshot.json" (egaf-market-api--state-dir)))

(defun egaf-market-api-load-snapshot ()
  "Read last-known local dashboard snapshot plist for `0 ms' cold boot, or nil."
  (when (or (not (eq egfx-default-backend 'mock))
            egaf-market-persist-in-mock)
    (let ((file (egaf-market-api--snapshot-file)))
      (when (file-readable-p file)
        (condition-case nil
            (let ((snap (with-temp-buffer
                          (let ((coding-system-for-read 'utf-8))
                            (insert-file-contents file))
                          (json-parse-buffer :object-type 'plist
                                             :array-type 'list
                                             :null-object nil
                                             :false-object nil))))
              ;; Drop pre-v5 truncated `:kline' snapshot bars and pre-v2 non-ST `:breadth'.
              (when (consp snap)
                (unless (eql (plist-get snap :unit_schema) 5)
                  (setq snap (plist-put snap :kline nil)))
                (let ((sbr (plist-get snap :breadth)))
                  (when (and (consp sbr) (not (eql (plist-get sbr :universe_v) 2)))
                    (setq snap (plist-put snap :breadth nil)))))
              snap)
          (error nil))))))

(defvar egaf-market-api--snapshot-timer nil
  "Coalesced idle timer writing `snapshot.json'.")

(defun egaf-market-api--to-jsonable (val)
  "Convert `:object-type plist :array-type list' tree VAL for `json-serialize'."
  (cond
   ((null val) nil)
   ((eq val :json-false) :false)
   ((memq val '(t :false)) val)
   ((vectorp val)
    (vconcat (mapcar #'egaf-market-api--to-jsonable val)))
   ((consp val)
    (if (keywordp (car val))
        (let ((out nil)
              (cur val))
          (while (and (consp cur) (consp (cdr cur)))
            (push (car cur) out)
            (push (egaf-market-api--to-jsonable (cadr cur)) out)
            (setq cur (cddr cur)))
          (nreverse out))
      (vconcat (mapcar #'egaf-market-api--to-jsonable val))))
   (t val)))

(defun egaf-market-api-save-snapshot-now (app)
  "Atomically write APP's live dashboard snapshot to `snapshot.json'."
  (when (and (or (not (eq egfx-default-backend 'mock))
                 egaf-market-persist-in-mock)
             (egaf-live-p app))
    (let* ((kl (egaf-untracked (egaf-get app :kline)))
           (bars (or (egaf-untracked (egaf-get app :kline-bars))
                     (plist-get kl :bars)))
           (wl (egaf-untracked (egaf-get app :watchlist))))
      (when (or (consp bars) (consp wl))
        (condition-case nil
            (let* ((dir (egaf-market-api--state-dir))
                   (file (expand-file-name "snapshot.json" dir))
                   (tmp (format "%s.tmp.%d" file (emacs-pid)))
                   (slim-kl (when (consp kl)
                              (let ((kc (copy-sequence kl)))
                                (plist-put kc :bars
                                           (if (> (length bars) 260)
                                               (last bars 260)
                                             bars)))))
                   (payload
                    (egaf-market-api--to-jsonable
                     (list :unit_schema 5
                           :saved_at (round (* 1000.0 (float-time)))
                           :selected_symbol (egaf-untracked (egaf-get app :selected-symbol))
                           :period (egaf-untracked (egaf-get app :period))
                           :data_sync_scope (egaf-untracked (egaf-get app :data-sync-scope))
                           :data_sync_span (egaf-untracked (egaf-get app :data-sync-span))
                           :data_sync_datasets (egaf-untracked (egaf-get app :data-sync-datasets))
                           :benchmarks (egaf-untracked (egaf-get app :benchmarks))
                           :watchlist wl
                           :pinned_quotes (egaf-untracked (egaf-get app :pinned-quotes))
                           :watchlist_groups (egaf-untracked (egaf-get app :watchlist-groups))
                           :pinned_top (egaf-untracked (egaf-get app :pinned-top))
                           :alerts (egaf-untracked (egaf-get app :alerts))
                           :kline slim-kl
                           :sectors (seq-take (egaf-untracked (egaf-get app :sectors)) 24)
                           :breadth (egaf-untracked (egaf-get app :breadth))
                           :portfolio (egaf-untracked (egaf-get app :portfolio))
                           :real_holdings (egaf-untracked (egaf-get app :real-holdings))
                           :updated_at (or (egaf-untracked (egaf-get app :updated-at)) "")))))
              (make-directory dir t)
              (let ((coding-system-for-write 'utf-8))
                (with-temp-file tmp
                  (insert (json-serialize payload :null-object nil :false-object :false))))
              (rename-file tmp file t))
          (error nil))))))

(defun egaf-market-api--read-portable-watchlist-state ()
  "Read `(WATCH-SYMS GROUPS PINNED-TOP)' from local JSON files for `0 ms' boot."
  (let* ((pdir (egaf-market-api-sync-dir))
         (sdir (egaf-market-api--state-dir))
         (read-json
          (lambda (fn)
            (let ((f1 (expand-file-name fn pdir))
                  (f2 (expand-file-name fn sdir)))
              (let ((f (cond ((file-readable-p f1) f1)
                             ((file-readable-p f2) f2))))
                (when f
                  (condition-case nil
                      (with-temp-buffer
                        (let ((coding-system-for-read 'utf-8))
                          (insert-file-contents f))
                        (json-parse-buffer :object-type 'plist
                                           :array-type 'list
                                           :null-object nil
                                           :false-object nil))
                    (error nil)))))))
         (raw-wl (funcall read-json "watchlist.json"))
         (wl-syms (cond ((and (consp raw-wl) (stringp (car raw-wl))) raw-wl)
                        ((consp raw-wl) (plist-get raw-wl :symbols))))
         (raw-grp (funcall read-json "watchlist_groups.json"))
         (groups (cond ((and (consp raw-grp) (keywordp (car raw-grp)))
                        (plist-get raw-grp :groups))
                       ((consp raw-grp) raw-grp)))
         (ptop (when (and (consp raw-grp) (keywordp (car raw-grp)))
                 (plist-get raw-grp :pinned_top))))
    (list wl-syms groups ptop)))

(defun egaf-market-api--market-tag-of (sym)
  "Infer display market tag string for SYM."
  (let ((s (downcase (or sym ""))))
    (cond
     ((string-match-p "\\`\\(sh000\\|sz399\\|bj899\\)" s) "CN-IDX")
     ((string-match-p "\\`\\(sh\\|sz\\|bj\\)" s) "CN")
     ((string-prefix-p "hk" s) "HK")
     ((string-match-p "\\`\\(hf_\\|nf_\\)" s) "FUT")
     ((string-suffix-p "=x" s) "FX")
     ((string-prefix-p "yh_" s) "US")
     (t "CN"))))

(defun egaf-market-api--db-schema-version (db)
  "Return integer `schema_version' of `egaf-db' handle DB, or 0."
  (let ((sv (and (egaf-db-live-p db)
                 (ignore-errors (egaf-db-get-meta db "schema_version" 0)))))
    (cond ((numberp sv) (truncate sv))
          ((stringp sv) (string-to-number sv))
          (t 0))))

(defun egaf-market-api--read-local-overview-map (symbols &optional db-in)
  "Query relational `v_security_overview' for SYMBOLS via C `egaf-db'.
Returns a hash-table mapping `symbol -> quote-plist', or nil."
  (let ((uniq (delete-dups (cl-remove-if-not
                            (lambda (s) (and (stringp s) (not (string-empty-p s))))
                            symbols)))
        (db (or db-in (egaf-market-api--open-local-db))))
    (when (and uniq (egaf-db-live-p db)
               (>= (egaf-market-api--db-schema-version db) 13))
      (condition-case nil
          (let* ((ph (mapconcat (lambda (_) "?") uniq ","))
                 (sql (format
                       "SELECT symbol, code, name, market, decimals, trade_date,
                               last, prev_close, open, high, low, change_amt, change_pct,
                               volume, amount, turnover_pct, amplitude_pct, vol_ratio,
                               pe_ttm, pe_dyn, pe_static, pb, roe, div_yield,
                               total_cap, float_cap, mcap_yi, industry_name, industry_code,
                               main_in, main_out, main_inflow, main_net_pct,
                               chg_3d, chg_5d, chg_10d, chg_20d, chg_60d, chg_120d, chg_1y,
                               chg_ytd, high_52w, low_52w, hist_high, hist_low,
                               zt_count_1y, zb_count_1y, max_streak_1y, cur_streak,
                               weibi_pct, weicha, outer_vol, inner_vol, avg_price,
                               speed_pct, chg_mtd, dd_52w_pct, amp_1y_pct
                        FROM v_security_overview WHERE symbol IN (%s)"
                       ph))
                 (rows (egaf-db-query db sql uniq))
                 (tbl (make-hash-table :test #'equal)))
            (dolist (r rows)
              (let ((sym (nth 0 r))
                    (lst (nth 6 r)))
                (when (and (stringp sym) (numberp lst) (> lst 0))
                  (puthash
                   sym
                   (list :symbol sym
                         :code (or (nth 1 r) sym)
                         :name (or (and (stringp (nth 2 r)) (not (string-empty-p (nth 2 r))) (nth 2 r))
                                   sym)
                         :market (or (nth 3 r) (egaf-market-api--market-tag-of sym))
                         :decimals (nth 4 r)
                         :trade_date (or (nth 5 r) "")
                         :last (float lst)
                         :prev_close (nth 7 r)
                         :open (nth 8 r)
                         :high (nth 9 r)
                         :low (nth 10 r)
                         :change (nth 11 r)
                         :change_pct (nth 12 r)
                         :volume (nth 13 r)
                         :amount (nth 14 r)
                         :turnover_pct (nth 15 r)
                         :amplitude_pct (nth 16 r)
                         :vol_ratio (nth 17 r)
                         :pe (nth 18 r)
                         :pe_ttm (nth 18 r)
                         :pe_dyn (or (nth 19 r) (nth 18 r))
                         :pe_static (nth 20 r)
                         :pb (nth 21 r)
                         :roe (nth 22 r)
                         :roe_pct (nth 22 r)
                         :div_yield (nth 23 r)
                         :dividend_pct (nth 23 r)
                         :total_cap (nth 24 r)
                         :float_cap (nth 25 r)
                         :mcap_yi (nth 26 r)
                         :industry (nth 27 r)
                         :industry_code (nth 28 r)
                         :main_in (nth 29 r)
                         :main_out (nth 30 r)
                         :main_inflow (nth 31 r)
                         :main_net_pct (nth 32 r)
                         :chg_3d (nth 33 r)
                         :chg_5d (nth 34 r)
                         :chg_10d (nth 35 r)
                         :chg_20d (nth 36 r)
                         :chg_60d (nth 37 r)
                         :chg_120d (nth 38 r)
                         :chg_1y (nth 39 r)
                         :chg_ytd (nth 40 r)
                         :ytd_pct (nth 40 r)
                         :high_52w (nth 41 r)
                         :low_52w (nth 42 r)
                         :hist_high (nth 43 r)
                         :hist_low (nth 44 r)
                         :zt_count_1y (nth 45 r)
                         :zt_days_1y (nth 45 r)
                         :zb_count_1y (nth 46 r)
                         :max_streak_1y (nth 47 r)
                         :cur_streak (nth 48 r)
                         :weibi (nth 49 r)
                         :weicha (nth 50 r)
                         :outer_vol (nth 51 r)
                         :inner_vol (nth 52 r)
                         :avg_price (nth 53 r)
                         :speed_pct (nth 54 r)
                         :chg_mtd (nth 55 r)
                         :dd_52w_pct (nth 56 r)
                         :amp_1y_pct (nth 57 r))
                   tbl))))
            tbl)
        (error nil)))))

(defun egaf-market-api--hydrate-boot-quotes (target-symbols &rest row-pools)
  "Hydrate TARGET-SYMBOLS with `0 ms' prices from ROW-POOLS or SQLite views/bars.
Eliminates blank `—' dashes across watchlist, pulse bar, and pinned strip."
  (let* ((by-sym (make-hash-table :test #'equal))
         (db-path (expand-file-name "market.sqlite" (egaf-market-api--state-dir)))
         (db (and (egaf-db-available-p)
                  (not (eq egfx-default-backend 'mock))
                  (file-readable-p db-path)
                  (ignore-errors (egaf-db-open db-path :readonly t)))))
    (dolist (pool row-pools)
      (dolist (r pool)
        (let ((s (and (consp r) (plist-get r :symbol))))
          (when (and (stringp s) (not (string-empty-p s)))
            (let ((cur (gethash s by-sym)))
              (when (or (null cur)
                        (and (not (numberp (plist-get cur :last)))
                             (numberp (plist-get r :last))))
                (puthash s r by-sym)))))))
    (let* ((syms (or target-symbols
                     (let ((acc nil))
                       (maphash (lambda (k _v) (push k acc)) by-sym)
                       (nreverse acc))))
           (ov-map (and (egaf-db-live-p db)
                        (egaf-market-api--read-local-overview-map syms db))))
      (delq
       nil
       (mapcar
        (lambda (sym)
          (when (and (stringp sym) (not (string-empty-p sym)))
            (let* ((existing (gethash sym by-sym))
                   (ov-row (and ov-map (gethash sym ov-map)))
                   (has-px (and (numberp (plist-get existing :last))
                                (> (plist-get existing :last) 0))))
              (cond
               ((and has-px ov-row)
                (egaf-market-api--merge-fresh-quote ov-row existing))
               (has-px existing)
               (ov-row ov-row)
               (t
                (let* ((meta-row (and (egaf-db-live-p db)
                                      (car (ignore-errors
                                             (egaf-db-query
                                              db
                                              "SELECT name, market, decimals FROM symbol_meta WHERE symbol = ? LIMIT 1"
                                              (list sym))))))
                       (bar-rows (and (egaf-db-live-p db)
                                      (or (ignore-errors
                                            (egaf-db-query
                                             db
                                             "SELECT ts, open, high, low, close, volume, amount, turnover, amplitude, change_pct, change_amt
                                              FROM ohlcv_bars
                                              WHERE symbol = ? AND period = '1D' AND adj = 'qfq'
                                              ORDER BY ts DESC LIMIT 2"
                                             (list sym)))
                                          (ignore-errors
                                            (egaf-db-query
                                             db
                                             "SELECT ts, open, high, low, close, volume, amount, turnover, amplitude, change_pct, change_amt
                                              FROM ohlcv_bars
                                              WHERE symbol = ? AND period = '1D' AND adj = 'raw'
                                              ORDER BY ts DESC LIMIT 2"
                                             (list sym))))))
                       (b0 (car bar-rows))
                       (b1 (cadr bar-rows))
                       (cat-pl (cdr (assoc sym egaf-market-api-benchmark-catalog)))
                       (nm (or (and existing (plist-get existing :name)
                                    (not (equal (plist-get existing :name) sym))
                                    (plist-get existing :name))
                               (and (stringp (nth 0 meta-row))
                                    (not (string-empty-p (nth 0 meta-row)))
                                    (nth 0 meta-row))
                               (plist-get cat-pl :name)
                               (egaf-market-api-lookup-symbol-name sym)
                               sym))
                       (mkt (or (plist-get existing :market)
                                (and (stringp (nth 1 meta-row))
                                     (not (string-empty-p (nth 1 meta-row)))
                                     (nth 1 meta-row))
                                (plist-get cat-pl :market)
                                (egaf-market-api--market-tag-of sym)))
                       (dec (or (plist-get existing :decimals)
                                (nth 2 meta-row)))
                       (cls (and b0 (numberp (nth 4 b0)) (> (nth 4 b0) 0) (float (nth 4 b0))))
                       (prev (or (and b1 (numberp (nth 4 b1)) (> (nth 4 b1) 0) (float (nth 4 b1)))
                                 (and cls (numberp (nth 10 b0)) (> (- cls (nth 10 b0)) 0)
                                      (- cls (float (nth 10 b0))))))
                       (chg (cond ((and b0 (numberp (nth 10 b0))) (float (nth 10 b0)))
                                  ((and cls prev (> prev 0)) (- cls prev))))
                       (pct (cond ((and b0 (numberp (nth 9 b0))) (float (nth 9 b0)))
                                  ((and cls prev (> prev 0)) (* (/ (- cls prev) prev) 100.0)))))
                  (cond
                   (cls
                    (list :symbol sym :name nm :market mkt :decimals dec
                          :trade_date (substring (or (nth 0 b0) "") 0 (min 10 (length (or (nth 0 b0) ""))))
                          :last cls :prev_close prev
                          :open (nth 1 b0) :high (nth 2 b0) :low (nth 3 b0)
                          :volume (nth 5 b0) :amount (nth 6 b0)
                          :turnover_pct (nth 7 b0) :amplitude_pct (nth 8 b0)
                          :change chg :change_pct pct))
                   (existing existing)
                   (cat-pl
                    (list :symbol sym :name nm :market mkt :decimals dec
                          :last (plist-get cat-pl :last)
                          :change (plist-get cat-pl :change)
                          :change_pct (plist-get cat-pl :change_pct)))
                   (t
                    (list :symbol sym :name nm :market mkt :decimals dec
                          :last nil :change nil :change_pct nil)))))))))
        syms)))))

(defun egaf-market-api-save-snapshot-async (app)
  "Schedule debounced post-interaction atomic write of APP to `snapshot.json'."
  (when (and (or (not (eq egfx-default-backend 'mock))
                 egaf-market-persist-in-mock)
             (egaf-live-p app))
    (if (timerp egaf-market-api--snapshot-timer)
        (timer-set-time egaf-market-api--snapshot-timer (time-add (current-time) 2.0))
      (setq egaf-market-api--snapshot-timer
            (run-at-time
             2.0 nil
             (lambda ()
               (setq egaf-market-api--snapshot-timer nil)
               (when (egaf-live-p app)
                 (let ((idle-s (- (float-time)
                                  (float (or (egaf-untracked (egaf-get app :last-interact-ts)) 0.0)))))
                   (if (< idle-s 1.6)
                       (egaf-market-api-save-snapshot-async app)
                     (egaf-market-api-save-snapshot-now app))))))))))

(defun egaf-market-api--sync-config-file ()
  "Return absolute path to machine-local `sync-config.json'."
  (expand-file-name "sync-config.json" (egaf-market-api--state-dir)))

(defun egaf-market-api--read-sync-config-dir ()
  "Read persisted `sync_dir' string from local `sync-config.json', or nil."
  (let ((file (egaf-market-api--sync-config-file)))
    (when (file-readable-p file)
      (condition-case nil
          (let* ((pl (with-temp-buffer
                       (let ((coding-system-for-read 'utf-8))
                         (insert-file-contents file))
                       (json-parse-buffer :object-type 'plist
                                          :array-type 'list
                                          :null-object nil
                                          :false-object nil)))
                 (raw (plist-get pl :sync_dir)))
            (and (stringp raw)
                 (not (string-empty-p (string-trim raw)))
                 (directory-file-name (expand-file-name (string-trim raw)))))
        (error nil)))))

(defun egaf-market-api--write-sync-config-dir (dir)
  "Persist `sync_dir' DIR (or empty string when nil) into `sync-config.json'."
  (when (or (not (eq egfx-default-backend 'mock))
            egaf-market-persist-in-mock)
    (condition-case nil
        (let* ((sdir (egaf-market-api--state-dir))
               (file (expand-file-name "sync-config.json" sdir))
               (tmp (format "%s.tmp.%d" file (emacs-pid)))
               (clean (if (and (stringp dir)
                               (not (string-empty-p (string-trim dir)))
                               (not (ignore-errors (file-equal-p dir sdir))))
                          (directory-file-name (expand-file-name (string-trim dir)))
                        "")))
          (make-directory sdir t)
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file tmp
              (insert (json-serialize
                       (list :sync_dir clean
                             :updated_at (round (* 1000.0 (float-time)))))
                      "\n")))
          (rename-file tmp file t))
      (error nil))))

(defconst egaf-market-api--portable-sync-files
  '("watchlist.json" "watchlist_groups.json"
    "alerts.json" "drawings.json" "notes.json"
    "real_holdings.json" "ledger.json")
  "Dynamic personal trading datasets synced via `egaf-market-sync-directory'.
UI preferences live strictly in Elisp `defcustom' variables, while
`market.sqlite', `snapshot.json', and `0600' secrets stay machine-local.")

(defun egaf-market-api--seed-portable-files (src-dir dst-dir)
  "Copy missing portable user files from SRC-DIR into DST-DIR non-destructively."
  (when (and (stringp src-dir) (stringp dst-dir)
             (file-directory-p src-dir)
             (not (equal (directory-file-name src-dir)
                         (directory-file-name dst-dir))))
    (ignore-errors
      (make-directory dst-dir t)
      (dolist (fn egaf-market-api--portable-sync-files)
        (let ((s (expand-file-name fn src-dir))
              (d (expand-file-name fn dst-dir)))
          (when (and (file-readable-p s) (not (file-exists-p d)))
            (copy-file s d nil t))))
      (let ((sn (expand-file-name "notes" src-dir))
            (dn (expand-file-name "notes" dst-dir)))
        (when (file-directory-p sn)
          (make-directory dn t)
          (dolist (org (directory-files sn nil "\\.org\\'"))
            (let ((so (expand-file-name org sn))
                  (do-f (expand-file-name org dn)))
              (when (and (file-readable-p so) (not (file-exists-p do-f)))
                (copy-file so do-f nil t)))))))))

(defun egaf-market-api-sync-dir ()
  "Return active directory storing portable settings, watchlists, holdings & notes.
Honors `egaf-market-sync-directory' (or a cloud-pointed `egaf-market-state-dir')
over `sync-config.json', falling back to `egaf-market-api--state-dir'."
  (let* ((sdir (directory-file-name (egaf-market-api--state-dir)))
         (custom-var (or (and (boundp 'egaf-market-sync-directory)
                              (stringp egaf-market-sync-directory)
                              (not (string-empty-p (string-trim egaf-market-sync-directory)))
                              (egaf-market-api--normalize-sync-dir egaf-market-sync-directory))
                         (egaf-market-api--configured-cloud-state-dir)))
         (raw-saved (egaf-market-api--read-sync-config-dir))
         (saved-cfg (and raw-saved (egaf-market-api--normalize-sync-dir raw-saved)))
         (target (or custom-var saved-cfg sdir)))
    (when (and custom-var (not (equal custom-var raw-saved)))
      (egaf-market-api--seed-portable-files (or raw-saved sdir) custom-var)
      (egaf-market-api--seed-portable-files sdir custom-var)
      (egaf-market-api--write-sync-config-dir custom-var))
    (when (and (null custom-var) saved-cfg (not (equal saved-cfg raw-saved)))
      (egaf-market-api--seed-portable-files raw-saved saved-cfg)
      (egaf-market-api--write-sync-config-dir saved-cfg))
    (condition-case nil
        (progn
          (make-directory target t)
          target)
      (error sdir))))

(defun egaf-market-api-sync-custom-p ()
  "Return non-nil when portable user files sync to a custom cloud directory."
  (let ((sdir (directory-file-name (egaf-market-api--state-dir)))
        (pdir (directory-file-name (egaf-market-api-sync-dir))))
    (not (or (equal sdir pdir)
             (ignore-errors (file-equal-p sdir pdir))))))

(defconst egaf-market-api--preference-vars
  '(egaf-market-default-theme
    egaf-market-color-scheme
    egaf-market-font-preset
    egaf-market-ui-scale
    egaf-market-hero-layout
    egaf-market-benchmark-symbols
    egaf-market-pulse-position
    egaf-market-show-breadth
    egaf-market-shift-hover-select
    egaf-market-shift-hover-revert
    egaf-market-hover-select-symbol
    egaf-market-hover-delay
    egaf-market-hover-open-overflow
    egaf-market-scroll-wrap
    egaf-market-float-persist
    egaf-market-sidebar-layout
    egaf-market-auto-overlay
    egaf-market-overlay-align
    egaf-market-show-us-prepost
    egaf-market-show-cost-line
    egaf-market-screener-preview
    egaf-market-watch-builtin-tabs
    egaf-market-chart-periods
    egaf-market-float-layout
    egaf-market-float-placement
    egaf-market-float-size
    egaf-market-float-filter
    egaf-market-default-adj
    egaf-market-main-indicator
    egaf-market-indicator-preset
    egaf-market-sub-indicators
    egaf-market-chart-bars
    egaf-market-show-auction
    egaf-market-tick-order
    egaf-market-watch-open
    egaf-market-watch-dock
    egaf-market-watch-columns
    egaf-market-screener-columns
    egaf-market-f5-dock-open
    egaf-market-pinned-symbols
    egaf-market-refresh-interval
    egaf-market-paused
    egaf-market-auto-sync-data
    egaf-market-post-market-remind
    egaf-market-alert-sound
    egaf-market-alert-os-notify
    egaf-market-alert-telegram
    egaf-market-auto-breakout-push
    egaf-market-ai-provider
    egaf-market-ai-base-url
    egaf-market-ai-fast-model
    egaf-market-ai-deep-model
    egaf-market-ai-style
    egaf-market-ai-custom-prompt
    egaf-market-ai-include-holdings
    egaf-market-ai-include-notes
    egaf-market-ai-wide-panel
    egaf-market-ai-risk-pct
    egaf-market-mode-line-style
    egaf-market-sidebar-width
    egaf-market-sync-directory)
  "Ordered public Elisp `defcustom' variables synchronized with UI settings.")

(defvar egaf-market-api--syncing-vars nil
  "Non-nil while propagating APP UI edits into `egaf-market-*' Elisp variables.")

(defvar egaf-market-api--watcher-timer nil
  "Micro-coalesced timer applying external `setq'/`custom' edits onto live apps.")

(defvar egaf-market-api--watcher-dirty-vars nil
  "List of `egaf-market-*' symbols mutated externally via Elisp `setq'.")

(defun egaf-market-api--normalize-ui-scale-spec (raw)
  "Normalize `egaf-market-ui-scale' value RAW into `'auto' or `(:fixed . RATIO)'."
  (cond
   ((and (consp raw) (memq (car raw) '(:fixed fixed))
         (numberp (cdr raw)) (>= (cdr raw) 0.5) (<= (cdr raw) 3.0))
    (cons :fixed (/ (float (round (* (cdr raw) 1000.0))) 1000.0)))
   ((and (numberp raw) (> raw 0))
    (let ((r (if (> raw 10.0) (/ (float raw) 100.0) (float raw))))
      (if (and (>= r 0.5) (<= r 3.0))
          (cons :fixed (/ (float (round (* r 1000.0))) 1000.0))
        'auto)))
   (t 'auto)))

(defun egaf-market-api-normalize-chart-periods (raw)
  "Normalize user timeframe list RAW into valid non-empty period codes."
  (let ((clean
         (cl-delete-duplicates
          (delq nil
                (mapcar (lambda (x)
                          (let ((s (cond ((stringp x) (string-trim x))
                                         ((symbolp x) (symbol-name x))
                                         (t ""))))
                            (and (assoc s egaf-market-api-period-labels) s)))
                        (when (listp raw) raw)))
          :test #'equal :from-end t)))
    (or clean (copy-sequence egaf-market-api-default-chart-periods))))

(defun egaf-market-api--normalize-hover-mode (raw)
  "Normalize `egaf-market-hover-select-symbol' value RAW (`nil', `preview', `t')."
  (cond ((null raw) nil)
        ((eq raw 'preview) 'preview)
        (t t)))

(defun egaf-market-api--normalize-scroll-wrap (raw)
  "Normalize `egaf-market-scroll-wrap' value RAW (`nil', `edge', `ring', `t')."
  (cond ((null raw) nil)
        ((eq raw 'edge) 'edge)
        ((eq raw 'ring) 'ring)
        (t t)))

(defun egaf-market-api-read-prefs-state ()
  "Construct normalized preference state plist directly from Elisp `defcustom's."
  (let* ((th (if (memq egaf-market-default-theme '(emacs dark light))
                 egaf-market-default-theme
               'emacs))
         (fp (or egaf-market-font-preset 'quant))
         (cs (if (memq egaf-market-color-scheme '(cn intl))
                 egaf-market-color-scheme
               'cn))
         (ui-scale-spec (egaf-market-api--normalize-ui-scale-spec egaf-market-ui-scale))
         (ui-scale-draft
          (if (and (consp ui-scale-spec) (eq (car ui-scale-spec) :fixed))
              (format "%d" (round (* 100.0 (cdr ui-scale-spec))))
            ""))
         (bms (or (cl-delete-duplicates
                   (delq nil
                         (mapcar (lambda (s)
                                   (and (stringp s)
                                        (let ((ts (string-trim s)))
                                          (and (not (string-empty-p ts)) ts))))
                                 egaf-market-benchmark-symbols))
                   :test #'equal :from-end t)
                  (copy-sequence egaf-market-api-default-benchmarks)))
         (hero-lay (if (memq egaf-market-hero-layout '(standard sidebar))
                       egaf-market-hero-layout
                     'standard))
         (pulse-pos (if (memq egaf-market-pulse-position '(top bottom hidden))
                        egaf-market-pulse-position
                      'top))
         (f-plc (if (or (memq egaf-market-float-placement
                              '(bottom-right top-right bottom-left top-left))
                        (and (consp egaf-market-float-placement)
                             (numberp (car egaf-market-float-placement))
                             (numberp (cdr egaf-market-float-placement))))
                    egaf-market-float-placement
                  'bottom-right))
         (f-sz (when (and (consp egaf-market-float-size)
                          (numberp (car egaf-market-float-size))
                          (numberp (cdr egaf-market-float-size))
                          (>= (car egaf-market-float-size) 240)
                          (>= (cdr egaf-market-float-size) 200))
                 (cons (min 1280 (round (car egaf-market-float-size)))
                       (min 960 (round (cdr egaf-market-float-size))))))
         (f-flt (if (or (memq egaf-market-float-filter '(all holdings cn hkus fut))
                        (stringp egaf-market-float-filter))
                    egaf-market-float-filter
                  'all))
         (f-lay (or egaf-market-float-layout '(hero watchlist)))
         (adj (if (member egaf-market-default-adj '("qfq" "none" "hfq"))
                  egaf-market-default-adj
                "qfq"))
         (main-ind (if (symbolp egaf-market-main-indicator)
                       egaf-market-main-indicator
                     'ma))
         (ind-preset (if (memq egaf-market-indicator-preset '(classic swing fast))
                         egaf-market-indicator-preset
                       'classic))
         (sub-inds (or (cl-delete-duplicates
                        (cl-remove-if-not
                         (lambda (x) (memq x '(vol macd kdj rsi)))
                         (if (listp egaf-market-sub-indicators)
                             egaf-market-sub-indicators
                           '(vol macd))))
                       '(vol macd)))
         (tick-ord (if (memq egaf-market-tick-order '(bottom top))
                       egaf-market-tick-order
                     'bottom))
         (cnt (if (and (numberp egaf-market-chart-bars)
                       (>= egaf-market-chart-bars 18)
                       (<= egaf-market-chart-bars 640))
                  (round egaf-market-chart-bars)
                90))
         (show-auc (cond ((eq egaf-market-show-auction t) t)
                         ((null egaf-market-show-auction) nil)
                         (t 'auto)))
         (wdock (if (memq egaf-market-watch-dock '(left bottom))
                    egaf-market-watch-dock
                  'left))
         (wcols (or (and (consp egaf-market-watch-columns)
                         (copy-sequence egaf-market-watch-columns))
                    (copy-sequence egaf-market-api-default-watch-columns)))
         (scols (or (and (consp egaf-market-screener-columns)
                         (copy-sequence egaf-market-screener-columns))
                    (copy-sequence egaf-market-api-default-screener-columns)))
         (pins (cl-remove-if-not
                (lambda (x) (and (stringp x) (not (string-empty-p x))))
                egaf-market-pinned-symbols))
         (ai-prov (if (and (stringp egaf-market-ai-provider)
                           (assoc egaf-market-ai-provider egaf-market-api-ai-providers))
                      egaf-market-ai-provider
                    "deepseek"))
         (ai-def (cdr (assoc ai-prov egaf-market-api-ai-providers)))
         (ai-url (if (and (stringp egaf-market-ai-base-url)
                          (not (string-empty-p (string-trim egaf-market-ai-base-url))))
                     (string-trim egaf-market-ai-base-url)
                   (plist-get ai-def :base-url)))
         (ai-fast (if (and (stringp egaf-market-ai-fast-model)
                           (not (string-empty-p (string-trim egaf-market-ai-fast-model))))
                      (string-trim egaf-market-ai-fast-model)
                    (plist-get ai-def :fast)))
         (ai-deep (if (and (stringp egaf-market-ai-deep-model)
                           (not (string-empty-p (string-trim egaf-market-ai-deep-model))))
                      (string-trim egaf-market-ai-deep-model)
                    (plist-get ai-def :deep)))
         (ai-style (if (and (stringp egaf-market-ai-style)
                            (assoc egaf-market-ai-style egaf-market-api-ai-styles))
                       egaf-market-ai-style
                     "balanced"))
         (ai-risk (if (and (numberp egaf-market-ai-risk-pct)
                           (>= egaf-market-ai-risk-pct 0.1)
                           (<= egaf-market-ai-risk-pct 5.0))
                      (float egaf-market-ai-risk-pct)
                    1.0))
         (iv (max 2.0 (float (or (and (numberp egaf-market-refresh-interval)
                                      egaf-market-refresh-interval)
                                 5.0)))))
    (list :theme th
          :font-preset fp
          :color-scheme cs
          :ui-scale-spec ui-scale-spec
          :ui-scale-draft ui-scale-draft
          :hero-layout hero-lay
          :benchmark-symbols bms
          :show-breadth (not (null egaf-market-show-breadth))
          :shift-hover-select (not (null egaf-market-shift-hover-select))
          :shift-hover-revert (not (null egaf-market-shift-hover-revert))
          :hover-select-symbol (egaf-market-api--normalize-hover-mode
                                egaf-market-hover-select-symbol)
          :hover-delay (min 2.0
                            (max 0.05
                                 (float (or (and (numberp egaf-market-hover-delay)
                                                 egaf-market-hover-delay)
                                            0.15))))
          :hover-open-overflow (not (null egaf-market-hover-open-overflow))
          :scroll-wrap (egaf-market-api--normalize-scroll-wrap
                        egaf-market-scroll-wrap)
          :float-persist (not (null egaf-market-float-persist))
          :sidebar-layout (or egaf-market-sidebar-layout 'inherit)
          :auto-overlay (egaf-market-api--normalize-auto-overlay
                         egaf-market-auto-overlay)
          :overlay-align (if (memq egaf-market-overlay-align
                                   '(locked latest visible-start))
                             egaf-market-overlay-align
                           'locked)
          :show-us-prepost (not (null egaf-market-show-us-prepost))
          :show-cost-line (not (null egaf-market-show-cost-line))
          :screener-preview (not (null egaf-market-screener-preview))
          :watch-builtin-tabs (cl-remove-if-not
                               (lambda (x) (memq x '(cn hkus fut)))
                               (if (listp egaf-market-watch-builtin-tabs)
                                   egaf-market-watch-builtin-tabs
                                 '(cn hkus fut)))
          :chart-periods (egaf-market-api-normalize-chart-periods
                          egaf-market-chart-periods)
          :pulse-position pulse-pos
          :float-layout f-lay
          :float-placement f-plc
          :float-size f-sz
          :float-filter f-flt
          :adj adj
          :main-ind main-ind
          :indicator-preset ind-preset
          :sub-inds sub-inds
          :sub-ind (car sub-inds)
          :tick-order tick-ord
          :chart-count cnt
          :default-chart-count cnt
          :show-auction show-auc
          :watch-open (not (null egaf-market-watch-open))
          :watch-dock wdock
          :watch-full-cols wcols
          :scr-cols scols
          :f5-dock-open (not (null egaf-market-f5-dock-open))
          :pinned-symbols pins
          :refresh-interval iv
          :paused (not (null egaf-market-paused))
          :auto-sync-data (not (null egaf-market-auto-sync-data))
          :post-market-remind (not (null egaf-market-post-market-remind))
          :alert-sound (not (null egaf-market-alert-sound))
          :alert-os-notify (not (null egaf-market-alert-os-notify))
          :alert-telegram (not (null egaf-market-alert-telegram))
          :auto-breakout-push (not (null egaf-market-auto-breakout-push))
          :ai-provider ai-prov
          :ai-base-url ai-url
          :ai-fast-model ai-fast
          :ai-deep-model ai-deep
          :ai-style ai-style
          :ai-custom-prompt (if (stringp egaf-market-ai-custom-prompt)
                                egaf-market-ai-custom-prompt
                              "")
          :ai-include-holdings (not (null egaf-market-ai-include-holdings))
          :ai-include-notes (not (null egaf-market-ai-include-notes))
          :ai-wide (not (null egaf-market-ai-wide-panel))
          :ai-risk-pct ai-risk)))

(defun egaf-market-api-save-settings (app)
  "Synchronize interactive UI preferences from APP into Elisp `defcustom' vars.
Single source of truth: updates live `egaf-market-*' Elisp variables in memory
with zero `settings.json' file writes."
  (when (egaf-live-p app)
    (let* ((egaf-market-api--syncing-vars t)
           (sc (egaf-untracked (egaf-get app :ui-scale-spec)))
           (scale-val (cond
                       ((and (consp sc) (memq (car sc) '(:fixed fixed))
                             (numberp (cdr sc)) (> (cdr sc) 0))
                        (/ (float (round (* (cdr sc) 1000.0))) 1000.0))
                       ((and (numberp sc) (> sc 0))
                        (/ (float (round (* sc 1000.0))) 1000.0))
                       (t 'auto)))
           (prov (or (egaf-untracked (egaf-get app :ai-provider)) "deepseek"))
           (pdef (cdr (assoc prov egaf-market-api-ai-providers)))
           (burl (or (egaf-untracked (egaf-get app :ai-base-url)) ""))
           (fmod (or (egaf-untracked (egaf-get app :ai-fast-model)) ""))
           (dmod (or (egaf-untracked (egaf-get app :ai-deep-model)) "")))
      (set 'egaf-market-default-theme (or (egaf-untracked (egaf-get app :theme)) 'emacs))
      (set 'egaf-market-color-scheme (or (egaf-untracked (egaf-get app :color-scheme)) 'cn))
      (set 'egaf-market-font-preset (or (egaf-untracked (egaf-get app :font-preset)) 'quant))
      (set 'egaf-market-ui-scale scale-val)
      (set 'egaf-market-hero-layout (or (egaf-untracked (egaf-get app :hero-layout)) 'standard))
      (set 'egaf-market-benchmark-symbols
           (copy-sequence (or (egaf-untracked (egaf-get app :benchmark-symbols))
                              egaf-market-api-default-benchmarks)))
      (set 'egaf-market-pulse-position (or (egaf-untracked (egaf-get app :pulse-position)) 'top))
      (set 'egaf-market-show-breadth (not (null (egaf-untracked (egaf-get app :show-breadth t)))))
      (set 'egaf-market-shift-hover-select
           (not (null (egaf-untracked (egaf-get app :shift-hover-select t)))))
      (set 'egaf-market-shift-hover-revert
           (not (null (egaf-untracked (egaf-get app :shift-hover-revert nil)))))
      (set 'egaf-market-hover-select-symbol
           (egaf-market-api--normalize-hover-mode
            (egaf-untracked (egaf-get app :hover-select-symbol nil))))
      (set 'egaf-market-hover-delay
           (min 2.0
                (max 0.05
                     (float (or (egaf-untracked (egaf-get app :hover-delay))
                                egaf-market-hover-delay
                                0.15)))))
      (set 'egaf-market-hover-open-overflow
           (not (null (egaf-untracked (egaf-get app :hover-open-overflow nil)))))
      (set 'egaf-market-scroll-wrap
           (egaf-market-api--normalize-scroll-wrap
            (egaf-untracked (egaf-get app :scroll-wrap nil))))
      (set 'egaf-market-float-persist
           (not (null (egaf-untracked (egaf-get app :float-persist t)))))
      (set 'egaf-market-sidebar-layout
           (or (egaf-untracked (egaf-get app :sidebar-layout)) 'inherit))
      (set 'egaf-market-auto-overlay
           (egaf-market-api--normalize-auto-overlay
            (egaf-untracked (egaf-get app :auto-overlay))))
      (set 'egaf-market-overlay-align
           (let ((oa (egaf-untracked (egaf-get app :overlay-align))))
             (if (memq oa '(locked latest visible-start)) oa 'locked)))
      (set 'egaf-market-show-us-prepost
           (not (null (egaf-untracked (egaf-get app :show-us-prepost nil)))))
      (set 'egaf-market-show-cost-line
           (not (null (egaf-untracked (egaf-get app :show-cost-line t)))))
      (set 'egaf-market-screener-preview
           (not (null (egaf-untracked (egaf-get app :screener-preview nil)))))
      (set 'egaf-market-watch-builtin-tabs
           (cl-remove-if-not
            (lambda (x) (memq x '(cn hkus fut)))
            (let ((bt (egaf-untracked (egaf-get app :watch-builtin-tabs))))
              (if (listp bt) bt '(cn hkus fut)))))
      (set 'egaf-market-chart-periods
           (egaf-market-api-normalize-chart-periods
            (or (egaf-untracked (egaf-get app :chart-periods))
                egaf-market-chart-periods)))
      (set 'egaf-market-float-layout
           (or (egaf-untracked (egaf-get app :float-layout)) '(hero watchlist)))
      (set 'egaf-market-float-placement
           (or (egaf-untracked (egaf-get app :float-placement)) 'bottom-right))
      (set 'egaf-market-float-size (egaf-untracked (egaf-get app :float-size)))
      (set 'egaf-market-float-filter (or (egaf-untracked (egaf-get app :float-filter)) 'all))
      (set 'egaf-market-default-adj (or (egaf-untracked (egaf-get app :adj)) "qfq"))
      (set 'egaf-market-main-indicator (or (egaf-untracked (egaf-get app :main-ind)) 'ma))
      (set 'egaf-market-indicator-preset
           (or (egaf-untracked (egaf-get app :indicator-preset)) 'classic))
      (set 'egaf-market-sub-indicators
           (copy-sequence (or (egaf-untracked (egaf-get app :sub-inds))
                              (list (or (egaf-untracked (egaf-get app :sub-ind)) 'vol)))))
      (set 'egaf-market-tick-order (or (egaf-untracked (egaf-get app :tick-order)) 'bottom))
      (set 'egaf-market-chart-bars
           (round (or (egaf-untracked (egaf-get app :default-chart-count))
                      (egaf-untracked (egaf-get app :chart-count))
                      90)))
      (set 'egaf-market-show-auction (egaf-untracked (egaf-get app :show-auction 'auto)))
      (set 'egaf-market-watch-open (not (null (egaf-untracked (egaf-get app :watch-open t)))))
      (set 'egaf-market-watch-dock (or (egaf-untracked (egaf-get app :watch-dock)) 'left))
      (set 'egaf-market-watch-columns
           (copy-sequence (or (egaf-untracked (egaf-get app :watch-full-cols))
                              egaf-market-api-default-watch-columns)))
      (set 'egaf-market-screener-columns
           (copy-sequence (or (egaf-untracked (egaf-get app :scr-cols))
                              egaf-market-api-default-screener-columns)))
      (set 'egaf-market-f5-dock-open (not (null (egaf-untracked (egaf-get app :f5-dock-open t)))))
      (set 'egaf-market-pinned-symbols
           (copy-sequence (egaf-untracked (egaf-get app :pinned-symbols))))
      (set 'egaf-market-refresh-interval
           (float (or (egaf-untracked (egaf-get app :refresh-interval)) 5.0)))
      (set 'egaf-market-paused (not (null (egaf-untracked (egaf-get app :paused nil)))))
      (set 'egaf-market-auto-sync-data
           (not (null (egaf-untracked (egaf-get app :auto-sync-data t)))))
      (set 'egaf-market-post-market-remind
           (not (null (egaf-untracked (egaf-get app :post-market-remind t)))))
      (set 'egaf-market-alert-sound
           (not (null (egaf-untracked (egaf-get app :alert-sound nil)))))
      (set 'egaf-market-alert-os-notify
           (not (null (egaf-untracked (egaf-get app :alert-os-notify t)))))
      (set 'egaf-market-alert-telegram
           (not (null (egaf-untracked (egaf-get app :alert-telegram nil)))))
      (set 'egaf-market-auto-breakout-push
           (not (null (egaf-untracked (egaf-get app :auto-breakout-push nil)))))
      (set 'egaf-market-ai-provider prov)
      (set 'egaf-market-ai-base-url
           (if (equal burl (plist-get pdef :base-url)) "" burl))
      (set 'egaf-market-ai-fast-model
           (if (equal fmod (plist-get pdef :fast)) "" fmod))
      (set 'egaf-market-ai-deep-model
           (if (equal dmod (plist-get pdef :deep)) "" dmod))
      (set 'egaf-market-ai-style (or (egaf-untracked (egaf-get app :ai-style)) "balanced"))
      (set 'egaf-market-ai-custom-prompt
           (or (egaf-untracked (egaf-get app :ai-custom-prompt)) ""))
      (set 'egaf-market-ai-include-holdings
           (not (null (egaf-untracked (egaf-get app :ai-include-holdings nil)))))
      (set 'egaf-market-ai-include-notes
           (not (null (egaf-untracked (egaf-get app :ai-include-notes t)))))
      (set 'egaf-market-ai-wide-panel
           (not (null (egaf-untracked (egaf-get app :ai-wide nil)))))
      (set 'egaf-market-ai-risk-pct
           (float (or (egaf-untracked (egaf-get app :ai-risk-pct)) 1.0)))
      ;; Bump `:prefs-rev' so any open Settings Elisp preview re-renders immediately
      (egaf-set app :prefs-rev (1+ (or (egaf-untracked (egaf-get app :prefs-rev)) 0)))))
  t)

(defun egaf-market-api-save-settings-async (app)
  "Synchronize APP preferences into live Elisp `defcustom' variables."
  (egaf-market-api-save-settings app))

(defun egaf-market-api-sync-app-from-vars (&optional target-app changed-vars)
  "Propagate live Elisp `defcustom' values onto mounted `egaf-market' app(s)."
  (let ((prefs (egaf-market-api-read-prefs-state))
        (apps (if (egaf-live-p target-app)
                  (list target-app)
                (delq nil (list (egaf-app-find 'egaf-market)
                                (egaf-app-find 'egaf-market-sidebar))))))
    (dolist (app apps)
      (when (egaf-live-p app)
        (egaf-batch
          (cl-loop for (k v) on prefs by #'cddr do
                   (unless (and (eq k :chart-count)
                                changed-vars
                                (not (memq 'egaf-market-chart-bars changed-vars)))
                     (unless (equal (egaf-untracked (egaf-get app k)) v)
                       (egaf-set app k v))))
          (egaf-set app :sync-dir (egaf-market-api-sync-dir))
          (egaf-set app :prefs-rev (1+ (or (egaf-untracked (egaf-get app :prefs-rev)) 0))))
        (when (or (null changed-vars) (memq 'egaf-market-default-theme changed-vars))
          (egaf-set-palette app (plist-get prefs :theme)))
        (when (and (or (null changed-vars) (memq 'egaf-market-font-preset changed-vars))
                   (fboundp 'egaf-market-ui-apply-font-preset))
          (egaf-market-ui-apply-font-preset app (plist-get prefs :font-preset) t))
        (when (or (null changed-vars) (memq 'egaf-market-ui-scale changed-vars))
          (egaf-set-scale app (plist-get prefs :ui-scale-spec)))
        (when (and (memq 'egaf-market-benchmark-symbols changed-vars)
                   (not (eq (egaf-app-name app) 'egaf-market-sidebar)))
          (egaf-market-api-refresh-benchmarks app (plist-get prefs :benchmark-symbols)))))
    (when (and (fboundp 'egaf-market-ui-float-active-p)
               (egaf-market-ui-float-active-p))
      (egaf-market-ui--sync-float)
      (when (and (or (null changed-vars)
                     (memq 'egaf-market-float-layout changed-vars)
                     (memq 'egaf-market-float-size changed-vars)
                     (memq 'egaf-market-float-placement changed-vars))
                 (fboundp 'egaf-market-ui--resize-float-to-layout))
        (egaf-market-ui--resize-float-to-layout (egaf-app-find 'egaf-market))))))

(defun egaf-market-api--pref-var-watcher (sym newval operation where)
  "Variable watcher syncing external `setq'/`custom' edits of SYM to live UI."
  (when (and (not egaf-market-api--syncing-vars)
             (null where)
             (memq operation '(set let unlet)))
    (if (and noninteractive (eq operation 'set))
        (let ((egaf-market-api--syncing-vars t))
          (cl-progv (list sym) (list newval)
            (egaf-market-api-sync-app-from-vars nil (list sym))))
      (cl-pushnew sym egaf-market-api--watcher-dirty-vars :test #'eq)
      (unless (timerp egaf-market-api--watcher-timer)
        (setq egaf-market-api--watcher-timer
              (run-at-time
               0 nil
               (lambda ()
                 (setq egaf-market-api--watcher-timer nil)
                 (let ((dirty egaf-market-api--watcher-dirty-vars))
                   (setq egaf-market-api--watcher-dirty-vars nil)
                   (egaf-market-api-sync-app-from-vars nil dirty)))))))))

(dolist (v egaf-market-api--preference-vars)
  (when (and (fboundp 'add-variable-watcher) (boundp v))
    (remove-variable-watcher v #'egaf-market-api--pref-var-watcher)
    (add-variable-watcher v #'egaf-market-api--pref-var-watcher)))

(defun egaf-market-api--standard-value (sym)
  "Return declared `defcustom' standard default value of SYM."
  (let ((sv (get sym 'standard-value)))
    (if (consp sv)
        (ignore-errors (eval (car sv) t))
      (symbol-value sym))))

(defun egaf-market-api--quote-elisp-val (val)
  "Format Lisp value VAL into clean idiomatic Elisp literal text."
  (let ((print-quoted t)
        (print-length nil)
        (print-level nil))
    (cond
     ((or (null val) (eq val t) (numberp val) (stringp val) (keywordp val))
      (prin1-to-string val))
     ((or (symbolp val) (consp val))
      (concat "'" (prin1-to-string val)))
     (t (prin1-to-string val)))))

(defun egaf-market-api-customized-alist (&optional include-all)
  "Return `((VAR . VAL) ...)' for all customized `egaf-market-*' preferences.
When INCLUDE-ALL is non-nil, includes variables still at their default value."
  (let ((out nil))
    (dolist (v egaf-market-api--preference-vars)
      (when (boundp v)
        (let ((cur (symbol-value v))
              (def (egaf-market-api--standard-value v)))
          (when (or include-all (not (equal cur def)))
            (push (cons v cur) out)))))
    (nreverse out)))

(defun egaf-market-format-elisp-config (&optional style include-all)
  "Generate idiomatic Elisp configuration snippet reflecting current settings.
STYLE may be `'use-package' (default) or `'setq'.  When INCLUDE-ALL is non-nil,
emits every preference variable even if unchanged from its default."
  (let ((pairs (egaf-market-api-customized-alist include-all)))
    (pcase style
      ('setq
       (if (null pairs)
           ";; 当前所有选项均为默认值，直接加载即可：\n(require 'egaf-market)"
         (concat
          "(setq "
          (mapconcat
           (lambda (p)
             (format "%s %s" (car p) (egaf-market-api--quote-elisp-val (cdr p))))
           pairs
           "\n      ")
          ")")))
      (_
       (if (null pairs)
           "(use-package egaf-market)"
         (concat
          "(use-package egaf-market\n  :custom\n"
          (mapconcat
           (lambda (p)
             (format "  (%s %s)" (car p) (egaf-market-api--quote-elisp-val (cdr p))))
           pairs
           "\n")
          ")"))))))

(defun egaf-market-copy-elisp-config (&optional style)
  "Copy `egaf-market' Elisp config (`use-package' or `setq') to clipboard."
  (interactive)
  (when-let* ((app (egaf-app-find 'egaf-market)))
    (when (egaf-live-p app)
      (egaf-market-api-save-settings app)))
  (let* ((eff-style (if (eq style 'setq) 'setq 'use-package))
         (cnt (length (egaf-market-api-customized-alist nil)))
         (code (egaf-market-format-elisp-config eff-style nil)))
    (kill-new code)
    (if-let* ((app (egaf-app-find 'egaf-market))
              ((egaf-live-p app)))
        (egaf-ui-notify
         app
         (if (> cnt 0)
             (format "✓ 已复制 %d 项 %s 配置，可直接粘贴至 init.el"
                     cnt (if (eq eff-style 'setq) "setq" "use-package :custom"))
           "✓ 当前均为默认配置，已复制基础 use-package 模板")
         :variant 'success :duration 2.8 :placement 'top-center)
      (message "已复制 %d 项 egaf-market Elisp 配置到剪贴板" cnt))
    code))

(defun egaf-market-api-reset-all-preferences (&optional app)
  "Restore all `egaf-market-*' preference variables to their standard defaults."
  (let ((egaf-market-api--syncing-vars t))
    (dolist (v egaf-market-api--preference-vars)
      (when (and (boundp v) (not (eq v 'egaf-market-sync-directory)))
        (set v (copy-tree (egaf-market-api--standard-value v) t)))))
  (egaf-market-api-sync-app-from-vars app egaf-market-api--preference-vars))

(defun egaf-market-api-save-to-custom-file (&optional app)
  "Save non-default `egaf-market-*' variables into Emacs `custom-file'."
  (when (egaf-live-p app)
    (egaf-market-api-save-settings app))
  (let ((cfile (or custom-file user-init-file))
        (pairs (egaf-market-api-customized-alist nil)))
    (cond
     ((null cfile)
      (when (egaf-live-p app)
        (egaf-ui-notify app "当前未配置 custom-file，请点击「复制 use-package 配置」粘贴至 init.el"
                        :variant 'warning :placement 'top-center))
      nil)
     ((null pairs)
      (when (egaf-live-p app)
        (egaf-ui-notify app "当前全部为默认配置，无需写入 custom-file"
                        :variant 'info :placement 'top-center))
      t)
     (t
      (dolist (p pairs)
        (customize-mark-to-save (car p)))
      (custom-save-all)
      (when (egaf-live-p app)
        (egaf-ui-notify app (format "✓ 已将 %d 项个性化变量写入 %s"
                                    (length pairs) (abbreviate-file-name cfile))
                        :variant 'success :placement 'top-center))
      t))))

(defconst egaf-market-api--mock-custom-etfs
  '(("sh510300" :name "沪深300ETF"  :market "CN" :decimals 3 :last 3.986 :change 0.038 :change_pct 0.96)
    ("sh588000" :name "科创50ETF"   :market "CN" :decimals 3 :last 1.165 :change 0.006 :change_pct 0.52)
    ("sz159915" :name "创业板ETF"   :market "CN" :decimals 3 :last 2.215 :change 0.001 :change_pct 0.05)
    ("sh512880" :name "证券ETF"     :market "CN" :decimals 3 :last 0.960 :change 0.001 :change_pct 0.10)
    ("sh518880" :name "黄金ETF"     :market "CN" :decimals 3 :last 6.182 :change 0.042 :change_pct 0.68)
    ("sh513050" :name "中概互联ETF" :market "CN" :decimals 3 :last 1.328 :change 0.019 :change_pct 1.45))
  "Mock ETF fixtures for arbitrary custom top-bar ticker tests.")

(defun egaf-market-api-normalize-symbol-input (raw)
  "Normalize user symbol/code input RAW (`\"588000\"', `\"510300.SH\"', `\"00700\"').
Returns canonical prefixed symbol when RAW is a code, or trimmed RAW for names."
  (let* ((trimmed (string-trim (or raw "")))
         (tok (car (split-string trimmed "[ \t]+" t)))
         (s (or tok "")))
    (cond
     ((string-empty-p s) "")
     ((assoc s egaf-market-api-benchmark-catalog) s)
     ((string-match "\\`\\([0-9]\\{6\\}\\)\\.\\(SH\\|SS\\|SZ\\|BJ\\)\\'" (upcase s))
      (let ((code (match-string 1 (upcase s)))
            (ex (match-string 2 (upcase s))))
        (concat (cond ((member ex '("SH" "SS")) "sh")
                      ((equal ex "BJ") "bj")
                      (t "sz"))
                code)))
     ((string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" (downcase s))
      (downcase s))
     ((string-match-p "\\`\\(?:90\\.\\)?bk[0-9]\\{4\\}\\'" (downcase s))
      (replace-regexp-in-string "\\`90\\." "" (downcase s)))
     ((string-match-p "\\`hk[0-9]\\{5\\}\\'" (downcase s))
      (downcase s))
     ((string-match-p "\\`\\(yh_\\|hf_\\|nf_\\|fx_\\)" s)
      s)
     ((string-match-p "\\`[0-9]\\{6\\}\\'" s)
      (cond
       ((string-match-p "\\`\\(5[0123568]\\|6[08]\\|900\\|11[0138]\\)" s)
        (concat "sh" s))
       ((string-match-p "\\`\\(43\\|8[3789]\\|92\\)" s)
        (concat "bj" s))
       (t (concat "sz" s))))
     ((string-match-p "\\`[0-9]\\{5\\}\\'" s)
      (concat "hk" s))
     ((string-match-p "\\`[A-Za-z^][A-Za-z0-9._=-]\\{0,11\\}\\'" s)
      (concat "yh_" (upcase s)))
     (t trimmed))))

(defvar egaf-market-api--mock-extra-stocks)

(defun egaf-market-api--mock-benchmarks (&optional symbols)
  "Build deterministic mock benchmark/ETF/stock quote plists for SYMBOLS."
  (let ((syms (if (and symbols (> (length symbols) 0))
                  (mapcar #'egaf-market-api-normalize-symbol-input (append symbols nil))
                egaf-market-api-default-benchmarks)))
    (delq nil
          (mapcar
           (lambda (s)
             (cond
              ((assoc s egaf-market-api-benchmark-catalog)
               (let ((pl (cdr (assoc s egaf-market-api-benchmark-catalog))))
                 (list :symbol s
                       :name (plist-get pl :name)
                       :market (plist-get pl :market)
                       :last (plist-get pl :last)
                       :change (plist-get pl :change)
                       :change_pct (plist-get pl :change_pct))))
              ((assoc s egaf-market-api--mock-custom-etfs)
               (let ((pl (cdr (assoc s egaf-market-api--mock-custom-etfs))))
                 (append (list :symbol s) pl)))
              ((cl-find s egaf-market-api--mock-extra-stocks
                        :test #'equal :key (lambda (r) (plist-get r :symbol))))
              ((and (not (string-empty-p s))
                    (let* ((ls (downcase s))
                           (etf-p (string-match-p "\\`\\(sh5[168]\\|sz1[56]\\)" ls)))
                      (list :symbol s
                            :name (or (egaf-market-api-lookup-symbol-name s) s)
                            :market (cond ((string-prefix-p "hk" ls) "HK")
                                          ((string-prefix-p "yh_" ls) "US")
                                          ((string-prefix-p "hf_" ls) "FUT")
                                          (t "CN"))
                            :decimals (if etf-p 3 2)
                            :last (if etf-p 1.246 24.50)
                            :change (if etf-p 0.012 0.28)
                            :change_pct 0.97))))))
           syms))))

(defun egaf-market-api--json-to-lisp (str)
  "Parse JSON string STR into keyword-plist / list form."
  (json-parse-string str
                     :object-type 'plist
                     :array-type 'list
                     :null-object nil
                     :false-object nil))

;;;; Deterministic Offline Mock Fixtures (`egfx-default-backend' = `'mock')

(defun egaf-market-api--mock-bars (base-px &optional intraday-p count period include-auction)
  "Synthesize deterministic OHLCV + indicator bars around BASE-PX."
  (let* ((bars nil)
         (px (float base-px))
         (closes nil)
         (vols nil)
         (year-p (equal period "1Y"))
         (auc-p (and intraday-p include-auction (equal period "1d")))
         (min-step (pcase period
                     ("1m" 1) ("5m" 5) ("15m" 15) ("30m" 30) ("60m" 60)
                     (_ nil)))
         (n (cond (auc-p 256)
                  (intraday-p 241)
                  (year-p 24)
                  (t (max 180 (or count 180))))))
    (dotimes (i n)
      (let* ((wave (+ (* (if intraday-p 0.08 0.42) (sin (* i 0.23)))
                      (* (if intraday-p 0.04 0.18) (cos (* i 0.57)))))
             (open px)
             (close (max 1.0 (+ px wave)))
             (high (+ (max open close) (+ 0.12 (* 0.10 (mod i 4)))))
             (low (max 0.5 (- (min open close) (+ 0.11 (* 0.09 (mod (1+ i) 3))))))
             (vol (if (and auc-p (< i 15) (/= i 10))
                      0
                    (+ 850000 (* 120000 (mod (* i 7) 11)))))
             (dif (* 0.35 (sin (* i 0.21))))
             (dea (* 0.28 (sin (- (* i 0.21) 0.4))))
             (day-lbl
              (cond
               (auc-p
                (let ((mins (cond ((< i 15) (+ (* 9 60) 15 i))
                                  ((<= (- i 15) 120) (+ (* 9 60) 30 (- i 15)))
                                  (t (+ (* 13 60) (- (- i 15) 120))))))
                  (format "%02d:%02d" (/ mins 60) (mod mins 60))))
               (intraday-p
                (let ((mins (if (<= i 120)
                                (+ (* 9 60) 30 i)
                              (+ (* 13 60) (- i 120)))))
                  (format "%02d:%02d" (/ mins 60) (mod mins 60))))
               (year-p
                (format "%04d-12-31" (+ (- 2027 n) i)))
               (min-step
                (let* ((per-day (max 4 (/ 240 min-step)))
                       (d-idx (/ i per-day))
                       (s-idx (1+ (mod i per-day)))
                       (m-off (* s-idx min-step))
                       (mins (if (<= m-off 120)
                                 (+ (* 9 60) 30 m-off)
                               (+ (* 13 60) (- m-off 120))))
                       (dy (+ 10 (mod d-idx 18))))
                  (format "12-%02d %02d:%02d" dy (/ mins 60) (mod mins 60))))
               (t
                (let* ((mo (+ 5 (/ i 22)))
                       (dy (1+ (mod i 28))))
                  (format "2026-%02d-%02d" (min 12 mo) dy))))))
        (setq px close)
        (push close closes)
        (push vol vols)
        (let* ((rev (reverse closes))
               (vrev (reverse vols))
               (len (length rev))
               (avg (lambda (xs k)
                      (when (>= len k)
                        (/ (apply #'+ (seq-subseq xs (- len k) len)) (float k)))))
               (m20 (funcall avg rev 20)))
          (push (list :day day-lbl
                      :open open :high high :low low :close close
                      :avg (+ (* 0.5 (float base-px)) (* 0.5 close))
                      :volume vol :amount (* vol close)
                      :turnover 1.42 :amplitude 2.15
                      :ma5 (funcall avg rev 5)
                      :ma10 (funcall avg rev 10)
                      :ma20 m20
                      :ma60 (funcall avg rev 60)
                      :vwap (/ (+ high low close) 3.0)
                      :ema12 (or (funcall avg rev 12) close)
                      :ema26 (or (funcall avg rev 26) close)
                      :ema50 (or (funcall avg rev 50) close)
                      :boll_mid m20
                      :boll_up (and m20 (+ m20 0.85))
                      :boll_dn (and m20 (- m20 0.85))
                      :vol_ma5 (funcall avg vrev 5)
                      :vol_ma10 (funcall avg vrev 10)
                      :macd_dif dif :macd_dea dea :macd_hist (* 2.0 (- dif dea))
                      :kdj_k (+ 52.0 (* 22.0 (sin (* i 0.3))))
                      :kdj_d (+ 50.0 (* 18.0 (sin (- (* i 0.3) 0.3))))
                      :kdj_j (+ 56.0 (* 30.0 (sin (* i 0.3))))
                      :rsi6 (+ 54.0 (* 16.0 (sin (* i 0.25))))
                      :rsi12 (+ 52.0 (* 12.0 (sin (* i 0.22))))
                      :rsi24 (+ 51.0 (* 9.0 (sin (* i 0.18)))))
                bars))))
    (nreverse bars)))

(defun egaf-market-api--mock-f5 (sym base)
  "Synthesize deterministic 5-level order book, ticks, and capital flow for SYM."
  (list :symbol sym
        :asks (list (list :level 5 :price (+ base 0.05) :vol 64)
                    (list :level 4 :price (+ base 0.04) :vol 48)
                    (list :level 3 :price (+ base 0.03) :vol 91)
                    (list :level 2 :price (+ base 0.02) :vol 37)
                    (list :level 1 :price (+ base 0.01) :vol 82))
        :bids (list (list :level 1 :price base :vol 126)
                    (list :level 2 :price (- base 0.01) :vol 94)
                    (list :level 3 :price (- base 0.02) :vol 53)
                    (list :level 4 :price (- base 0.03) :vol 77)
                    (list :level 5 :price (- base 0.04) :vol 112))
        :weibi 28.4 :weicha 140
        :outer_vol 112400 :inner_vol 84200
        :vol_ratio 1.38 :turnover_pct 2.16 :amplitude_pct 3.24
        :limit_up (* base 1.10) :limit_down (* base 0.90)
        :limit_rule "±10%" :lot_size 100 :cur_lots 128 :entity_pct 2.45
        :avg_price (- base 0.06)
        :total_cap 468892000000 :float_cap 382120000000
        :total_shares 26260000000 :float_shares 21400000000 :holder_count 198420
        :pe_ttm 18.13 :pe_dyn 17.71 :pe_static 21.40 :ps_ttm 3.42 :pb 4.84
        :div_yield 2.15 :eps_ttm 0.985 :eps 0.742 :bps 3.69 :roe 22.42
        :chg_3d 4.18 :chg_5d 6.42 :chg_10d 8.95 :chg_20d 12.60
        :chg_60d 24.30 :chg_120d 31.80 :chg_1y 42.50 :chg_ytd 36.20
        :high_52w (* base 1.18) :low_52w (* base 0.68)
        :hist_high (* base 1.24) :hist_low (* base 0.22)
        :hk_peer_code "hk02899"
        :revenue 45537000000 :rev_yoy 38.59 :profit_yoy 60.64
        :gross_margin 54.20 :net_margin 42.83 :debt_ratio 22.13
        :industry "有色金属" :industry_code "BK0478" :region "福建板块"
        :concepts '("黄金概念" "小金属概念" "锂电池" "沪股通" "融资融券" "基金重仓")
        :main_in 812400000 :main_out 563800000 :main_inflow 248600000 :main_net_pct 7.14
        :super_in 498000000 :super_out 336000000 :super_inflow 162000000
        :large_in 314400000 :large_out 227800000 :large_inflow 86600000
        :med_in 412000000 :med_out 526200000 :med_inflow -114200000
        :small_in 386000000 :small_out 520400000 :small_inflow -134400000
        :net_5d 642000000 :net_20d 1480000000
        :ticks (list (list :time "14:59:57" :price base :vol 48 :dir "B")
                     (list :time "14:59:51" :price (- base 0.01) :vol 16 :dir "S")
                     (list :time "14:59:44" :price base :vol 92 :dir "B")
                     (list :time "14:59:36" :price (+ base 0.01) :vol 135 :dir "B")
                     (list :time "14:59:28" :price base :vol 24 :dir "S"))))

(defun egaf-market-api--mock-stock-brief (sym)
  "Synthesize deterministic Eastmoney-style deep stock brief for SYM."
  (let* ((base 17.86)
         (ind-bds (list '(:code "BK0478" :name "有色金属" :kind "industry" :level 1 :level_label "一级行业" :change_pct 2.14 :leader "紫金矿业")
                        '(:code "BK0732" :name "贵金属"   :kind "industry" :level 2 :level_label "二级行业" :change_pct 2.68 :leader "山东黄金")
                        '(:code "BK1025" :name "黄金开采" :kind "industry" :level 3 :level_label "三级行业" :change_pct 2.95 :leader "赤峰黄金")))
         (reg-bds (list '(:code "BK0156" :name "福建板块" :kind "region" :change_pct 0.85 :leader "宁德时代")))
         (con-bds (list '(:code "BK0547" :name "黄金概念" :kind "concept" :tag "核心题材" :change_pct 2.42 :leader "中金黄金")
                        '(:code "BK0536" :name "基金重仓" :kind "concept" :change_pct 1.08 :leader "贵州茅台")
                        '(:code "BK0707" :name "沪股通"   :kind "concept" :change_pct 0.64 :leader "招商银行")
                        '(:code "BK0816" :name "融资融券" :kind "concept" :change_pct 0.61 :leader "中信证券")))
         (idx-bds (list '(:code "BK0500" :name "沪深300"  :kind "index" :change_pct 0.97 :leader "紫金矿业")
                        '(:code "BK0611" :name "上证50"   :kind "index" :change_pct 0.42 :leader "贵州茅台")
                        '(:code "BK0821" :name "MSCI中国" :kind "index" :change_pct 0.35 :leader "招商银行"))))
    (list :schema 6
          :symbol sym
          :boards (append ind-bds reg-bds con-bds idx-bds)
          :industry_boards ind-bds
          :region_boards reg-bds
          :concept_boards con-bds
          :index_boards idx-bds
          :leader_peer '(:symbol "sh600547" :code "600547" :name "山东黄金" :last 28.40 :change_pct 2.35)
          :risk_hints (list '(:kind "earnings" :label "5日后年报" :detail "预约披露 2027-01-06"))
          :live_peers (list '(:symbol "sh600547" :code "600547" :name "山东黄金" :last 28.40 :change_pct 2.35)
                            '(:symbol "sh600489" :code "600489" :name "中金黄金" :last 14.82 :change_pct 1.92)
                            '(:symbol "sh603993" :code "603993" :name "洛阳钼业" :last 12.15 :change_pct 1.48))
          :net_5d 642000000
          :net_20d 1480000000
          :net_60d 3260000000
          :strategic_shares 6200000000
          :fundamentals '(:ps_ttm 3.42 :eps_ttm 0.985 :eps 0.742 :bps 3.69 :roe 22.42
                          :gross_margin 54.20 :net_margin 42.83 :debt_ratio 22.13
                          :revenue 45537000000 :rev_yoy 38.59 :profit_yoy 60.64)
          :northbound '(:channel "沪股通" :date "2026-09-30" :ratio_pct 10.21
                        :total_ratio_pct 8.32 :shares_wan 30972.2 :mcap_yi 55.32
                        :change_wan 4815.8 :change_text "+4815.8万股")
          :fund_holders (list '(:code "512400" :symbol "sh512400" :name "有色金属ETF南方"
                                :on_exchange t :nav_ratio_pct 9.84 :shares_wan 4620.5
                                :value_yi 8.25 :last 1.186 :change_pct 2.15)
                              '(:code "159881" :symbol "sz159881" :name "有色60ETF国泰"
                                :on_exchange t :nav_ratio_pct 8.62 :shares_wan 1850.0
                                :value_yi 3.30 :last 1.092 :change_pct 1.96)
                              '(:code "510300" :symbol "sh510300" :name "沪深300ETF华泰柏瑞"
                                :on_exchange t :nav_ratio_pct 2.15 :shares_wan 19820.0
                                :value_yi 35.40 :last 3.986 :change_pct 0.96))
          :short_term
          (list :threshold_wan 50 :big_buy_count 28 :big_sell_count 16
                :big_buy_wan 18640 :big_sell_wan 11220 :big_net_wan 7420
                :events (list '(:time "14:56:18" :tag "主力主买" :bull t :price 17.86 :vol 6820 :amt_wan 1218.0 :detail "6820手 · 1218万")
                              '(:time "14:42:05" :tag "快速拉升" :bull t :price 17.82 :vol 4100 :amt_wan nil :detail "3分钟 +1.42%")
                              '(:time "14:15:30" :tag "大笔卖出" :bull nil :price 17.65 :vol 1950 :amt_wan 344.2 :detail "1950手 · 344万"))
                :key_levels (list '(:price 17.58 :vol 84200 :buy_vol 51200 :sell_vol 33000 :ratio_pct 22.4 :role "支撑")
                                  '(:price 17.75 :vol 96400 :buy_vol 58400 :sell_vol 38000 :ratio_pct 25.8 :role "支撑")
                                  '(:price 17.92 :vol 61800 :buy_vol 26400 :sell_vol 35400 :ratio_pct 16.5 :role "压力")))
          :limit_radar
          (list :limit_rule "±10%" :limit_up 19.05 :limit_down 15.59
                :dist_up_pct 6.66 :dist_down_pct 12.71
                :is_zt_now nil :seal_lots 0 :seal_wan 0
                :zt_count_1y 4 :zb_count_1y 1 :seal_rate_pct 80.0
                :max_streak_1y 2 :cur_streak 0 :last_zt_date "2026-10-14"
                :avg_amp_20d 3.42 :max_gain_20d 7.85
                :hot_boards (append ind-bds (seq-take con-bds 1)))
          :intraday_flow
          (cl-loop for i from 0 to 40
                   for mins = (+ (* 9 60) 30 (* i 3))
                   collect (list :time (format "%02d:%02d" (/ mins 60) (mod mins 60))
                                 :main_wan (* 620.0 (- i (* 4.0 (sin (* i 0.25)))))
                                 :price (+ base (* 0.22 (sin (* i 0.18))) (* 0.009 i)))))))

(defun egaf-market-api--mock-f9 (sym)
  "Synthesize deterministic F9 deep fundamentals fixture for SYM."
  (let* ((d (egaf-market-api--mock-dashboard sym "1D"))
         (q (plist-get (plist-get d :kline) :quote))
         (nm (or (plist-get q :name) sym))
         (base (or (plist-get q :last) 25.0))
         (br (egaf-market-api--mock-stock-brief (plist-get q :symbol))))
    (list :schema 4
          :symbol (plist-get q :symbol)
          :quote q
          :f5 (egaf-market-api--mock-f5 (plist-get q :symbol) base)
          :overview (list :symbol (plist-get q :symbol) :name nm :org_name (concat nm "股份有限公司")
                          :market (or (plist-get q :market) "CN")
                          :industry "有色金属-贵金属-黄金" :region "福建"
                          :chairman "陈景河" :president "邹来昌" :secretary "郑友诚"
                          :employees 52400 :list_date "2008-04-25" :website "www.zijinmining.com"
                          :profile "全球大型跨国矿业集团，主营金、铜、锌、锂等矿产资源勘查与开发。"
                          :total_cap_yi 4688.9 :float_cap_yi 3821.2
                          :pe_ttm 18.13 :pe_dyn 17.71 :pb 4.84 :roe 22.42
                          :gross_margin 54.20 :net_margin 42.83 :debt_ratio 22.13)
          :valuation_band
          (list :metric "PE(TTM)" :years 3.0 :zone "合理偏低"
                :pe '(:current 18.13 :percentile 28.4 :min 11.2 :p20 15.6 :median 21.4 :p80 27.8 :max 34.5)
                :pb '(:current 4.84 :percentile 42.0 :min 2.6 :p20 3.4 :median 5.1 :p80 6.8 :max 8.2)
                :series (cl-loop for i from 0 below 30
                                 collect (list :day (format "25-%02d" (1+ (mod i 12)))
                                               :pe (+ 14.0 (* 9.0 (abs (sin (* i 0.22)))))
                                               :pb (+ 3.2 (* 2.4 (abs (cos (* i 0.19))))))))
          :news
          (list '(:date "12-29 17:06" :title "有色金属板块主力资金尾盘净流入超18亿元，铜金龙头获北向增配"
                  :summary "两市有色金属行业获机构与北向资金共振流入，核心矿产铜金产能持续释放。"
                  :media "证券时报网" :column "证券时报网" :code "news:2026122901")
                '(:date "12-28 20:15" :title "国际金价站稳高位区间，矿企三季度经营性现金流创历史新高"
                  :summary "受益于金铜价格中枢上移与矿山扩产达产，龙头矿企盈利弹性显著提升。"
                  :media "上海证券报" :column "上海证券报" :code "news:2026122802"))
          :report_consensus
          '(:total 24 :sample_count 14 :buy_count 11 :add_count 3 :neutral_count 0
            :avg_eps_this 1.48 :avg_pe_this 12.1 :avg_eps_next 1.82 :avg_pe_next 9.8)
          :reports
          (list '(:date "2026-11-03" :title "三季报点评：金铜量价齐升，矿山产能持续释放" :org "东吴证券" :rating "买入"
                  :researcher "孟祥文" :eps_this 1.46 :pe_this 12.2 :eps_next 1.81 :pe_next 9.8
                  :info_code "AP2026110301" :code "report:AP2026110301" :column "东吴证券 · 买入")
                '(:date "2026-10-28" :title "核心铜金资产步入收获期，自由现金流创新高" :org "中信证券" :rating "买入"
                  :researcher "敖翀" :eps_this 1.50 :pe_this 11.9 :eps_next 1.84 :pe_next 9.5
                  :info_code "AP2026102802" :code "report:AP2026102802" :column "中信证券 · 买入"))
          :financials (list '(:report "2026三季报" :revenue_yi 455.37 :rev_yoy 38.59 :profit_yi 193.98 :profit_yoy 60.64 :roe 22.42 :gross_margin 54.20 :net_margin 42.83 :debt_ratio 22.13 :eps 6.66 :bps 31.91 :ocfps 5.84)
                            '(:report "2026中报"   :revenue_yi 283.40 :rev_yoy 29.10 :profit_yi 112.50 :profit_yoy 44.20 :roe 15.18 :gross_margin 52.80 :net_margin 39.70 :debt_ratio 23.05 :eps 3.86 :bps 29.40 :ocfps 3.62)
                            '(:report "2025年报"   :revenue_yi 418.60 :rev_yoy 12.40 :profit_yi 126.30 :profit_yoy 18.50 :roe 21.10 :gross_margin 49.60 :net_margin 30.18 :debt_ratio 24.80 :eps 4.32 :bps 27.15 :ocfps 4.95)
                            '(:report "2024年报"   :revenue_yi 372.41 :rev_yoy 5.20  :profit_yi 106.58 :profit_yoy 9.80  :roe 19.65 :gross_margin 47.20 :net_margin 28.62 :debt_ratio 25.40 :eps 3.65 :bps 24.80 :ocfps 4.41))
          :segments (list '(:kind "产品" :name "化学业务 (WuXi Chemistry)" :revenue_yi 393.73 :ratio_pct 86.46 :gross_margin 56.55)
                          '(:kind "产品" :name "测试业务 (WuXi Testing)" :revenue_yi 39.09 :ratio_pct 8.58 :gross_margin 37.95)
                          '(:kind "产品" :name "生物学业务 (WuXi Biology)" :revenue_yi 22.55 :ratio_pct 4.96 :gross_margin 41.20))
          :shareholders (list '(:rank 1 :name "HKSCC NOMINEES LIMITED" :type "H股" :shares_wan 55627.1 :ratio_pct 18.33 :change "+4583.6万")
                              '(:rank 2 :name "香港中央结算有限公司" :type "北向A股" :shares_wan 30972.2 :ratio_pct 10.21 :change "+4815.8万")
                              '(:rank 3 :name "G&C VI Limited" :type "流通A股" :shares_wan 14280.0 :ratio_pct 4.71 :change "不变"))
          :holder_count '(:date "2026-09-30" :holders 198420 :change_pct -6.42 :avg_focus "较集中")
          :capital_flow_days (list '(:day "12-19" :main_wan 18420 :main_pct 7.4)
                                   '(:day "12-22" :main_wan -9640 :main_pct -4.1)
                                   '(:day "12-23" :main_wan 31250 :main_pct 11.8)
                                   '(:day "12-24" :main_wan -2126 :main_pct -0.7)
                                   '(:day "12-25" :main_wan 24860 :main_pct 9.6))
          :announcements (list '(:date "2026-12-20" :title "关于2026年前三季度利润分配实施公告" :code "AN20261220001" :column "分红公告")
                               '(:date "2026-12-12" :title "关于回购公司A股股份进展并注销完成的公告" :code "AN20261212002" :column "股份回购"))
          :boards (plist-get br :boards)
          :industry_boards (plist-get br :industry_boards)
          :region_boards (plist-get br :region_boards)
          :concept_boards (plist-get br :concept_boards)
          :index_boards (plist-get br :index_boards)
          :short_term (plist-get br :short_term)
          :limit_radar (plist-get br :limit_radar)
          :northbound (plist-get br :northbound)
          :fund_holders (plist-get br :fund_holders)
          :peers (list (list :symbol (plist-get q :symbol) :code "601899" :name nm :rank 1 :mcap_yi 6611.7 :rev_yi 2834.5 :profit_yi 735.1 :pe_ttm 9.25 :pe_fwd 8.40 :pb 3.17 :peg 0.19 :roe 28.30 :is_self t :is_avg nil)
                       '(:symbol "sh600547" :code "600547" :name "山东黄金" :rank 2 :mcap_yi 1114.7 :rev_yi 670.2 :profit_yi 38.6 :pe_ttm 28.4 :pe_fwd 22.1 :pb 4.12 :peg 0.65 :roe 14.20 :is_self nil :is_avg nil)
                       '(:symbol "sh600489" :code "600489" :name "中金黄金" :rank 3 :mcap_yi 930.7 :rev_yi 512.8 :profit_yi 34.2 :pe_ttm 21.6 :pe_fwd 18.2 :pb 2.95 :peg 0.58 :roe 13.80 :is_self nil :is_avg nil)
                       '(:symbol "" :code "AVG" :name "行业均值基准" :rank nil :mcap_yi 841.8 :rev_yi 410.0 :profit_yi 31.0 :pe_ttm 23.90 :pe_fwd 15.45 :pb 4.77 :peg 0.42 :roe 18.35 :is_self nil :is_avg t)))))

(defconst egaf-market-api--mock-extra-stocks
  '((:symbol "sh600519" :name "贵州茅台" :pinyin "gzmt" :market "CN" :type_label "沪A"
     :last 1531.49 :prev_close 1526.76 :open 1528.00 :high 1536.00 :low 1524.10
     :change 4.73 :change_pct 0.31 :volume 2450000 :amount 3750000000 :bid 1531.40 :ask 1531.50)
    (:symbol "sz002594" :name "比亚迪" :pinyin "byd" :market "CN" :type_label "深A"
     :last 286.20 :prev_close 280.80 :open 281.50 :high 288.00 :low 281.00
     :change 5.40 :change_pct 1.92 :volume 18400000 :amount 5260000000 :bid 286.18 :ask 286.22)
    (:symbol "hk09992" :name "泡泡玛特" :pinyin "ppmt" :market "HK" :type_label "港股"
     :last 141.30 :prev_close 141.60 :open 142.00 :high 143.10 :low 140.20
     :change -0.30 :change_pct -0.21 :volume 9120000 :amount 1288000000 :bid 141.20 :ask 141.30)
    (:symbol "yh_PDD" :name "拼多多" :pinyin "pdd" :market "US" :type_label "美股"
     :last 90.13 :prev_close 89.88 :open 89.95 :high 91.20 :low 89.40
     :change 0.25 :change_pct 0.28 :volume 7620000 :amount 686000000 :bid 90.12 :ask 90.14))
  "Extra non-watchlist mock stocks for offline omnibox & K-line search tests.")

(defun egaf-market-api--mock-dashboard (&optional symbol scale benchmarks)
  "Return deterministic multi-market dashboard plist for SYMBOL and SCALE."
  (let* ((sym (string-trim (or symbol "sh601899")))
         (sym-lo (downcase sym))
         (watch
          (list
           '(:symbol "sh000300" :name "沪深300" :market "CN-IDX" :last 3986.42 :prev_close 3948.10 :open 3952.00 :high 3995.20 :low 3945.80 :change 38.32 :change_pct 0.97 :speed_pct 0.12 :turnover_pct 0.85 :vol_ratio 1.18 :amplitude_pct 1.25 :volume 182000000 :amount 386000000000 :bid 3986.20 :ask 3986.50 :industry "宽基指数")
           '(:symbol "sh601899" :name "紫金矿业" :market "CN" :last 17.86 :prev_close 17.32 :open 17.40 :high 18.02 :low 17.35 :change 0.54 :change_pct 3.12 :speed_pct 0.45 :turnover_pct 2.16 :vol_ratio 1.38 :amplitude_pct 3.87 :pe_dyn 14.20 :float_cap 382120000000 :total_cap 468892000000 :main_inflow 248600000 :chg_5d 6.42 :chg_ytd 36.20 :industry "有色金属" :volume 196400000 :amount 3480000000 :bid 17.85 :ask 17.86)
           '(:symbol "sh600030" :name "中信证券" :market "CN" :last 29.45 :prev_close 28.90 :open 29.02 :high 29.78 :low 28.85 :change 0.55 :change_pct 1.90 :speed_pct 0.22 :turnover_pct 1.84 :vol_ratio 1.25 :amplitude_pct 3.22 :pe_dyn 18.60 :float_cap 364000000000 :total_cap 436000000000 :main_inflow 184200000 :chg_5d 4.15 :chg_ytd 21.80 :industry "证券" :volume 142000000 :amount 4180000000 :bid 29.44 :ask 29.45)
           '(:symbol "sh601857" :name "中国石油" :market "CN" :last 8.42 :prev_close 8.51 :open 8.50 :high 8.54 :low 8.38 :change -0.09 :change_pct -1.06 :speed_pct -0.15 :turnover_pct 0.42 :vol_ratio 0.91 :amplitude_pct 1.88 :pe_dyn 9.15 :float_cap 1362000000000 :total_cap 1541000000000 :main_inflow -86400000 :chg_5d -1.85 :chg_ytd 14.50 :industry "油气开采" :volume 98000000 :amount 825000000 :bid 8.41 :ask 8.42)
           '(:symbol "hk00700" :name "腾讯控股" :market "HK" :last 426.80 :prev_close 419.20 :open 421.00 :high 429.40 :low 420.00 :change 7.60 :change_pct 1.81 :speed_pct 0.18 :turnover_pct 0.36 :vol_ratio 1.14 :amplitude_pct 2.24 :pe_dyn 19.40 :total_cap 3960000000000 :chg_5d 3.80 :chg_ytd 42.10 :industry "互联网" :volume 18500000 :amount 7860000000 :bid 426.60 :ask 426.80)
           '(:symbol "hk01810" :name "小米集团-W" :market "HK" :last 32.65 :prev_close 31.80 :open 31.95 :high 32.90 :low 31.85 :change 0.85 :change_pct 2.67 :speed_pct 0.31 :turnover_pct 0.68 :vol_ratio 1.42 :amplitude_pct 3.30 :pe_dyn 28.50 :total_cap 818000000000 :chg_5d 7.20 :chg_ytd 96.40 :industry "消费电子" :volume 92000000 :amount 2980000000 :bid 32.60 :ask 32.65)
           '(:symbol "yh_NVDA" :name "英伟达" :market "US" :last 141.83 :prev_close 140.81 :open 140.02 :high 143.57 :low 139.88 :change 1.02 :change_pct 0.72 :ext_session "pre" :ext_label "盘前" :ext_price 143.12 :ext_change 1.29 :ext_change_pct 0.91 :ext_time "08:42" :amplitude_pct 2.62 :pe_dyn 44.20 :total_cap 3470000000000 :industry "半导体" :volume 116820000 :amount 16620000000 :bid 141.81 :ask 141.84)
           '(:symbol "yh_AAPL" :name "苹果" :market "US" :last 258.40 :prev_close 255.10 :open 255.80 :high 259.20 :low 254.90 :change 3.30 :change_pct 1.29 :amplitude_pct 1.69 :pe_dyn 36.80 :total_cap 3890000000000 :industry "消费电子" :volume 41200000 :amount 10640000000 :bid 258.38 :ask 258.42)
           '(:symbol "hf_GC" :name "COMEX黄金" :market "FUT" :last 2654.20 :prev_close 2638.50 :open 2640.00 :high 2661.80 :low 2637.10 :change 15.70 :change_pct 0.60 :amplitude_pct 0.94 :industry "贵金属期货" :volume 142000 :amount nil :bid 2654.10 :ask 2654.30)))
         (universe (append watch
                           egaf-market-api--mock-extra-stocks
                           (mapcar (lambda (e)
                                     (let* ((s (car e))
                                            (pl (cdr e))
                                            (px (or (plist-get pl :last) 100.0))
                                            (chg (or (plist-get pl :change) 0.0)))
                                       (list :symbol s
                                             :name (plist-get pl :name)
                                             :market (plist-get pl :market)
                                             :last px
                                             :prev_close (- px chg)
                                             :open (- px (* 0.5 chg))
                                             :high (* px 1.006)
                                             :low (* px 0.994)
                                             :change chg
                                             :change_pct (plist-get pl :change_pct))))
                                   egaf-market-api-benchmark-catalog)))
         (q (or (cl-find-if
                 (lambda (r)
                   (or (equal (plist-get r :symbol) sym)
                       (equal (plist-get r :name) sym)
                       (equal (plist-get r :pinyin) sym-lo)
                       (and (not (string-empty-p sym-lo))
                            (string-match-p (regexp-quote sym-lo)
                                            (downcase (format "%s %s %s"
                                                              (or (plist-get r :symbol) "")
                                                              (or (plist-get r :name) "")
                                                              (or (plist-get r :pinyin) "")))))))
                 universe)
                (nth 1 watch)))
         (base (or (plist-get q :last) 18.0)))
    (list
     :benchmarks (egaf-market-api--mock-benchmarks benchmarks)
     :watchlist watch
     :watchlist_groups
     (list '(:id "core" :name "持仓" :symbols ("sh601899" "sh600030" "hk00700"))
           '(:id "global" :name "科技" :symbols ("hk00700" "hk01810" "yh_NVDA" "yh_AAPL")))
     :pinned_top nil
     :alerts
     (list '(:id "AL101" :symbol "sh601899" :name "紫金矿业" :kind "price_above"
             :threshold 19.20 :enabled t :triggered nil :triggered_at "" :note "突破前高加仓"))
     :active_symbol (plist-get q :symbol)
     :kline (let* ((pcode (cond ((equal scale "1d") "1d")
                                ((equal scale "5d") "5d")
                                ((stringp scale) scale)
                                (t "1D")))
                   (intra-p (member pcode '("1d" "5d"))))
              (list :symbol (plist-get q :symbol)
                    :name (plist-get q :name)
                    :period pcode
                    :adj "qfq"
                    :mode (if intra-p "intraday" "candle")
                    :prev_close (or (plist-get q :prev_close) base)
                    :quote q
                    :f5 (egaf-market-api--mock-f5 (plist-get q :symbol) base)
                    :drawings '((:id "DR1" :kind "hline" :price 17.20 :label "颈线支撑")
                                (:id "DR2" :kind "trend" :date_a "2026-11-18" :price_a 16.40
                                 :date_b "2026-12-18" :price_b 18.10 :ray t :label "上升趋势线"))
                    :note_dates '("2026-11-18" "2026-12-12")
                    :bars (egaf-market-api--mock-bars base intra-p nil pcode)))
     :breadth '(:universe_v 2 :up 4759 :down 711 :flat 110 :turnover_yi 13186
                :turnover_delta_yi 608 :turnover_delta_pct 4.83 :turnover_delta_text "+608亿"
                :predicted_turnover_yi 13186 :preview_turnover_text "13186亿" :preview_delta_text "+608亿"
                :avg_60d_turnover_yi 15773 :avg_60d_delta_pct -16.40
                :limit_up 80 :limit_down 28 :broken_count 19 :seal_rate_text "80.0%"
                :market_degree 79 :emotion_score 68 :emotion_label "升温"
                :avg_rise_pct 1.42 :profit_ratio "68%"
                :main_net_inflow_yi -165.31
                :prev_zt_pct 2.21 :prev_zt_text "+2.21%"
                :buckets ((:id "zt"   :label "涨停"    :short "涨停"    :count 80   :dir "up"   :extreme t)
                          (:id "u5p"  :label "涨停-5%" :short "涨停-5%" :count 450  :dir "up")
                          (:id "u1_5" :label "5-1%"    :short "5-1%"    :count 3216 :dir "up")
                          (:id "u0_1" :label "1-0%"    :short "1-0%"    :count 1013 :dir "up")
                          (:id "fl"   :label "平盘"    :short "平盘"    :count 110  :dir "flat")
                          (:id "d0_1" :label "0-1%"    :short "0-1%"    :count 355  :dir "down")
                          (:id "d1_5" :label "1-5%"    :short "1-5%"    :count 280  :dir "down")
                          (:id "d5p"  :label "5%-跌停" :short "5%-跌停" :count 48   :dir "down")
                          (:id "dt"   :label "跌停"    :short "跌停"    :count 28   :dir "down" :extreme t)))
     :sectors
     (list '(:code "s1" :name "半导体" :change_pct 3.64 :amount_yi 1420.5 :count 158 :leader "中芯国际 (+6.8%)" :leader_symbol "sh688981")
           '(:code "s2" :name "有色金属" :change_pct 2.85 :amount_yi 968.2 :count 82 :leader "紫金矿业 (+3.1%)" :leader_symbol "sh601899")
           '(:code "s3" :name "证券保险" :change_pct 1.92 :amount_yi 1285.0 :count 64 :leader "中信证券 (+1.9%)" :leader_symbol "sh600030")
           '(:code "s4" :name "消费电子" :change_pct 1.48 :amount_yi 894.6 :count 112 :leader "立讯精密 (+4.2%)" :leader_symbol "sz002475")
           '(:code "s5" :name "汽车整车" :change_pct 0.86 :amount_yi 742.0 :count 46 :leader "比亚迪 (+2.1%)" :leader_symbol "sz002594")
           '(:code "s6" :name "银行" :change_pct 0.24 :amount_yi 610.4 :count 42 :leader "招商银行 (+0.9%)" :leader_symbol "sh600036")
           '(:code "s7" :name "电力公用" :change_pct -0.45 :amount_yi 512.8 :count 94 :leader "长江电力 (-0.3%)" :leader_symbol "sh600900")
           '(:code "s8" :name "石油化工" :change_pct -1.08 :amount_yi 486.3 :count 52 :leader "中国石油 (-1.1%)" :leader_symbol "sh601857")
           '(:code "s9" :name "煤炭开采" :change_pct -1.64 :amount_yi 395.1 :count 38 :leader "中国神华 (-1.5%)" :leader_symbol "sh601088"))
     :portfolio
     (list :mode "paper"
           :broker_configured nil
           :cash 924500.0
           :equity 1015730.0
           :market_value 91230.0
           :unrealized_pnl 3730.0
           :realized_pnl 12480.0
           :stop_risk -4120.0
           :win_rate 66.7
           :positions
           (list '(:id "T101" :symbol "sh601899" :name "紫金矿业" :side "long" :qty 3000 :multiplier 1
                   :entry 16.95 :last 17.86 :stop 16.10 :target 19.80 :market_value 53580.0
                   :pnl 2730.0 :pnl_pct 5.37 :stop_risk -2550.0 :opened_at "2026-12-18 10:15" :reason "金铜共振突破60日线")
                 '(:id "T102" :symbol "sh600030" :name "中信证券" :side "long" :qty 1278 :multiplier 1
                   :entry 28.67 :last 29.45 :stop 27.44 :target 33.00 :market_value 37650.0
                   :pnl 1000.0 :pnl_pct 2.72 :stop_risk -1570.0 :opened_at "2026-12-22 14:20" :reason "两市万亿量能底仓"))
           :plans
           (list '(:id "P201" :symbol "hk00700" :name "腾讯控股" :side "long" :qty 200 :multiplier 1
                   :trigger 418.00 :last 426.80 :dist_pct -2.06 :stop 399.00 :target 465.00
                   :triggered nil :created_at "2026-12-24 09:30" :reason "回踩20日均线接多"))
           :trades
           (list '(:id "T098-C1" :symbol "yh_NVDA" :name "英伟达" :side "long" :qty 100 :multiplier 1
                   :entry 129.40 :exit 141.88 :pnl 12480.0 :r_multiple 2.45
                   :opened_at "2026-12-05 22:35" :closed_at "2026-12-23 23:10" :reason "算力财报波段止盈")))
     :real_holdings
     (list :count 2 :total_value_cny 131796.0 :total_cost_cny 113850.0
           :today_pnl_cny 1840.0 :today_pct 1.42
           :total_pnl_cny 17946.0 :total_return_pct 15.76
           :realized_pnl_cny 4620.0 :cash_cny 28400.0 :total_fees_cny 186.5
           :nav 1.1982 :max_drawdown_pct -6.42 :sharpe_ratio 1.84
           :top_weight_pct 59.4 :concentration_warning t
           :fx_usdcny 7.18 :fx_hkdcny 0.92
           :industries (list '(:name "港股资产" :value_cny 78216.0 :weight_pct 59.4)
                             '(:name "沪深A股/ETF" :value_cny 53580.0 :weight_pct 40.6))
           :currencies (list '(:name "HKD" :value_cny 78216.0 :weight_pct 59.4)
                             '(:name "CNY" :value_cny 53580.0 :weight_pct 40.6))
           :nav_series
           (cl-loop for i from 0 below 16 collect
                    (list :date (format "2026-12-%02d" (+ 10 i))
                          :nav (+ 1.00 (* 0.012 i) (* 0.018 (sin (* i 0.65))))
                          :total_value_cny (+ 115000.0 (* 1100.0 i))
                          :bench_hs300 (+ 3860.0 (* 9.0 i) (* 25.0 (cos (* i 0.5))))
                          :bench_sp500 (+ 5910.0 (* 10.0 i))))
           :txns
           (list '(:id "TXN-3" :date "2026-12-18" :symbol "sh601899" :name "紫金矿业"
                   :market "CN" :action "buy" :qty 1000 :price 16.40 :fee 5.0 :split_ratio 1 :note "回踩加仓")
                 '(:id "TXN-2" :date "2026-11-22" :symbol "hk00700" :name "腾讯控股"
                   :market "HK" :action "buy" :qty 200 :price 360.00 :fee 28.0 :split_ratio 1 :note "港股核心长仓")
                 '(:id "TXN-1" :date "2026-10-15" :symbol "sh601899" :name "紫金矿业"
                   :market "CN" :action "init" :qty 2000 :price 15.60 :fee 0 :split_ratio 1 :note "金铜底仓"))
           :txns_count 3
           :items (list '(:symbol "hk00700" :code "00700" :name "腾讯控股" :market "HK" :currency "HKD"
                          :fx 0.92 :qty 200 :cost 360.00 :last 425.09 :change_pct 1.65
                          :value_cny 78216.0 :cost_cny 66240.0 :today_pnl_cny 1260.0
                          :pnl_cny 11976.0 :pnl_pct 18.08 :weight_pct 59.4 :note "港股核心长仓")
                        '(:symbol "sh601899" :code "601899" :name "紫金矿业" :market "CN" :currency "CNY"
                          :fx 1.0 :qty 3000 :cost 15.87 :last 17.86 :change_pct 1.10
                          :value_cny 53580.0 :cost_cny 47610.0 :today_pnl_cny 580.0
                          :pnl_cny 5970.0 :pnl_pct 12.54 :weight_pct 40.6 :note "金铜底仓")))
     :updated_at "15:00:00")))

(defun egaf-market-api--mock-options (&optional underlying expiry)
  "Return deterministic T-quote option chain fixture for UNDERLYING."
  (let* ((u (or underlying "510050"))
         (exp (or expiry "2027-01"))
         (spot (if (equal u "AAPL") 258.40 2.826))
         (step (if (equal u "AAPL") 5.0 0.05))
         (atm (if (equal u "AAPL") 260.0 2.85))
         (rows nil))
    (dotimes (i 15)
      (let* ((off (- i 7))
             (k (+ atm (* off step)))
             (moneyness (/ (- k spot) spot))
             (iv (+ 18.4 (* 140.0 moneyness moneyness) (* -12.0 moneyness)))
             (c-intr (max 0.0 (- spot k)))
             (p-intr (max 0.0 (- k spot)))
             (c-px (max 0.005 (+ c-intr (* spot 0.022 (exp (- (* 8.0 (abs moneyness))))))))
             (p-px (max 0.005 (+ p-intr (* spot 0.022 (exp (- (* 8.0 (abs moneyness))))))))
             (c-del (/ 1.0 (+ 1.0 (exp (* 14.0 moneyness)))))
             (p-del (- c-del 1.0)))
        (push (list :strike k
                    :is_atm (= off 0)
                    :C_code (format "op_%s_C_%g" u k)
                    :C_name (format "%s 购 %g" u k)
                    :C_itm (< k spot)
                    :C_last c-px :C_bid (* 0.99 c-px) :C_ask (* 1.01 c-px)
                    :C_chg_pct (* -3.2 off) :C_oi (+ 4200 (* 700 (- 8 (abs off))))
                    :C_vol (+ 1800 (* 320 (- 8 (abs off))))
                    :C_iv iv :C_delta c-del :C_gamma 2.45 :C_theta -0.018 :C_vega 0.14
                    :C_intrinsic c-intr :C_time_val (max 0.0 (- c-px c-intr)) :C_theo c-px
                    :C_breakeven (+ k c-px)
                    :C_premium_pct (* 100.0 (/ (- (+ k c-px) spot) spot))
                    :C_leverage (min 99.0 (* (/ spot c-px) (abs c-del)))
                    :P_code (format "op_%s_P_%g" u k)
                    :P_name (format "%s 沽 %g" u k)
                    :P_itm (> k spot)
                    :P_last p-px :P_bid (* 0.99 p-px) :P_ask (* 1.01 p-px)
                    :P_chg_pct (* 2.9 off) :P_oi (+ 3900 (* 680 (- 8 (abs off))))
                    :P_vol (+ 1600 (* 300 (- 8 (abs off))))
                    :P_iv (+ iv 0.6) :P_delta p-del :P_gamma 2.45 :P_theta -0.017 :P_vega 0.14
                    :P_intrinsic p-intr :P_time_val (max 0.0 (- p-px p-intr)) :P_theo p-px
                    :P_breakeven (- k p-px)
                    :P_premium_pct (* 100.0 (/ (- spot (- k p-px)) spot))
                    :P_leverage (min 99.0 (* (/ spot p-px) (abs p-del))))
              rows)))
    (list :underlying u
          :name (cond ((equal u "AAPL") "苹果 (AAPL)")
                      ((equal u "mo") "中证1000股指期权 (MO)")
                      ((equal u "159915") "易方达创业板ETF期权")
                      (t "华夏上证50ETF期权"))
          :market (if (member u '("AAPL" "NVDA" "SPY" "QQQ" "TSLA")) "US" "CN-ETF")
          :multiplier (if (member u '("AAPL" "NVDA" "SPY" "QQQ" "TSLA" "mo" "io" "ho")) 100 10000)
          :spot spot
          :atm_strike atm
          :atm_index 7
          :atm_iv 18.40
          :max_pain atm
          :total_call_oi 98400
          :total_put_oi 91500
          :total_call_vol 41200
          :total_put_vol 37600
          :pcr_oi 0.93
          :pcr_vol 0.91
          :skew_25d 3.45
          :total_strikes 15
          :days_left 28
          :expiry exp
          :expiries '("2027-01" "2027-02" "2027-03" "2027-06" "2027-09" "2027-12")
          :presets
          '((:id "510050" :label "50ETF" :group "CN-ETF")
            (:id "510300" :label "300ETF沪" :group "CN-ETF")
            (:id "159919" :label "300ETF深" :group "CN-ETF")
            (:id "510500" :label "500ETF沪" :group "CN-ETF")
            (:id "159922" :label "500ETF深" :group "CN-ETF")
            (:id "159915" :label "创业板ETF" :group "CN-ETF")
            (:id "588000" :label "科创50" :group "CN-ETF")
            (:id "588080" :label "科创50易" :group "CN-ETF")
            (:id "159901" :label "深100ETF" :group "CN-ETF")
            (:id "io" :label "IO沪深300" :group "CN-IDX")
            (:id "mo" :label "MO中证1000" :group "CN-IDX")
            (:id "ho" :label "HO上证50" :group "CN-IDX")
            (:id "au" :label "AU沪金" :group "CN-CMD")
            (:id "ag" :label "AG沪银" :group "CN-CMD")
            (:id "cu" :label "CU沪铜" :group "CN-CMD")
            (:id "al" :label "AL沪铝" :group "CN-CMD")
            (:id "rb" :label "RB螺纹" :group "CN-CMD")
            (:id "sc" :label "SC原油" :group "CN-CMD")
            (:id "SPY" :label "SPY标普" :group "US")
            (:id "QQQ" :label "QQQ纳指" :group "US")
            (:id "NVDA" :label "NVDA" :group "US")
            (:id "AAPL" :label "AAPL" :group "US")
            (:id "TSLA" :label "TSLA" :group "US"))
          :rows (nreverse rows))))

;;;; Keep-Alive NDJSON Process Lifecycle

(defun egaf-market-api-stop (client)
  "Terminate Keep-Alive worker subprocess owned by CLIENT."
  (when (egaf-market-client-p client)
    (when-let* ((ft (egaf-market-client-flash-timer client)))
      (when (timerp ft) (ignore-errors (cancel-timer ft)))
      (setf (egaf-market-client-flash-timer client) nil))
    (when-let* ((wft (egaf-market-client-watch-flash-timer client)))
      (when (timerp wft) (ignore-errors (cancel-timer wft)))
      (setf (egaf-market-client-watch-flash-timer client) nil))
    (when-let* ((st (egaf-market-client-sub-timer client)))
      (when (timerp st) (ignore-errors (cancel-timer st)))
      (setf (egaf-market-client-sub-timer client) nil))
    (when-let* ((pt (egaf-market-client-prefetch-timer client)))
      (when (timerp pt) (ignore-errors (cancel-timer pt)))
      (setf (egaf-market-client-prefetch-timer client) nil))
    (let ((p (egaf-market-client-proc client))
          (b (egaf-market-client-buf client)))
      (setf (egaf-market-client-proc client) nil)
      (clrhash (egaf-market-client-pending client))
      (when (process-live-p p)
        (ignore-errors (delete-process p)))
      (when (buffer-live-p b)
        (ignore-errors (kill-buffer b))))))

(defun egaf-market-api--push-bar-op (rev-ops append-p tail-bar)
  "Push `(APPEND-P . TAIL-BAR)' onto reversed REV-OPS, folding same-day updates."
  (if (null tail-bar)
      rev-ops
    (let* ((top (car rev-ops))
           (top-bar (cdr top)))
      (if (and top (not append-p)
               (equal (or (plist-get top-bar :full_time) (plist-get top-bar :day))
                      (or (plist-get tail-bar :full_time) (plist-get tail-bar :day))))
          (cons (cons (car top) tail-bar) (cdr rev-ops))
        (cons (cons (not (null append-p)) tail-bar) rev-ops)))))

(defun egaf-market-api--coalesce-push-events (events)
  "Coalesce consecutive `stream_tick' items in chronological EVENTS list.
Preserves full bar rollovers, replace-bars resets, and triggered alerts."
  (let ((out nil)
        (acc nil)
        (acc-sym nil)
        (acc-per nil)
        (acc-replace nil)
        (acc-rev-ops nil)
        (acc-alerts nil))
    (cl-labels
        ((flush-acc ()
           (when acc
             (let ((folded (copy-sequence acc)))
               (setq folded (plist-put folded :replace_bars acc-replace))
               (if acc-rev-ops
                   (setq folded (plist-put folded :bar_ops (nreverse acc-rev-ops))
                         folded (plist-put folded :tail_bar nil)
                         folded (plist-put folded :append_bar nil))
                 (setq folded (plist-put folded :bar_ops nil)))
               (when acc-alerts
                 (setq folded (plist-put folded :newly_triggered_alerts acc-alerts)))
               (push (list :event "stream_tick" :data folded) out))
             (setq acc nil acc-sym nil acc-per nil
                   acc-replace nil acc-rev-ops nil acc-alerts nil))))
      (dolist (ev-msg events)
        (let ((ev (plist-get ev-msg :event))
              (d (plist-get ev-msg :data)))
          (if (not (and (equal ev "stream_tick") (consp d)))
              (progn
                (flush-acc)
                (push ev-msg out))
            (let ((sym (plist-get d :symbol))
                  (per (plist-get d :period)))
              (if (and acc (equal sym acc-sym) (equal per acc-per))
                  (progn
                    (when-let* ((q (plist-get d :quote)))
                      (setq acc (plist-put acc :quote q)))
                    (when-let* ((f5 (plist-get d :f5)))
                      (setq acc (plist-put acc :f5 f5)))
                    (when-let* ((td (plist-get d :tick_dir)))
                      (setq acc (plist-put acc :tick_dir td)))
                    (when-let* ((sm (plist-get d :stream_mode)))
                      (setq acc (plist-put acc :stream_mode sm)))
                    (when-let* ((md (plist-get d :mode)))
                      (setq acc (plist-put acc :mode md)))
                    (when-let* ((ts (plist-get d :updated_at)))
                      (setq acc (plist-put acc :updated_at ts)))
                    (when (plist-member d :simulating)
                      (setq acc (plist-put acc :simulating (plist-get d :simulating))))
                    (when (plist-member d :reconnect_count)
                      (setq acc (plist-put acc :reconnect_count (plist-get d :reconnect_count))))
                    (let ((fseq (or (plist-get d :flash_seq) 0))
                          (aseq (or (plist-get acc :flash_seq) 0)))
                      (when (> fseq aseq)
                        (setq acc (plist-put acc :flash_seq fseq))
                        (when-let* ((fdir (plist-get d :flash_dir)))
                          (setq acc (plist-put acc :flash_dir fdir)))))
                    (if-let* ((rb (plist-get d :replace_bars)))
                        (setq acc-replace rb
                              acc-rev-ops nil)
                      (when-let* ((tb (plist-get d :tail_bar)))
                        (setq acc-rev-ops
                              (egaf-market-api--push-bar-op
                               acc-rev-ops (plist-get d :append_bar) tb))))
                    (when-let* ((als (plist-get d :newly_triggered_alerts)))
                      (setq acc-alerts (append acc-alerts als))))
                (flush-acc)
                (setq acc (copy-sequence d)
                      acc-sym sym
                      acc-per per
                      acc-replace (plist-get d :replace_bars)
                      acc-rev-ops (if (plist-get d :tail_bar)
                                      (list (cons (not (null (plist-get d :append_bar)))
                                                  (plist-get d :tail_bar)))
                                    nil)
                      acc-alerts (copy-sequence (plist-get d :newly_triggered_alerts))))))))
      (flush-acc)
      (nreverse out))))

(defun egaf-market-api--handle-output (client chunk)
  "Accumulate NDJSON CHUNK from worker and dispatch replies and stream events."
  (let ((buf (egaf-market-client-buf client))
        (ready nil)
        (events nil))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (goto-char (point-max))
        (insert chunk)
        (goto-char (point-min))
        (while (search-forward "\n" nil t)
          (let ((line (string-trim (buffer-substring-no-properties (point-min) (1- (point))))))
            (delete-region (point-min) (point))
            (unless (string-empty-p line)
              (condition-case nil
                  (let* ((msg (egaf-market-api--json-to-lisp line))
                         (id (plist-get msg :id))
                         (ev (plist-get msg :event)))
                    (cond
                     (id
                      (when-let* ((cb (gethash id (egaf-market-client-pending client))))
                        (remhash id (egaf-market-client-pending client))
                        (push (cons cb msg) ready)))
                     (ev
                      (push msg events))))
                (error nil)))))))
    (dolist (pair (nreverse ready))
      (condition-case nil
          (save-current-buffer
            (funcall (car pair) (cdr pair)))
        (error nil)))
    (dolist (ev-msg (egaf-market-api--coalesce-push-events (nreverse events)))
      (condition-case nil
          (save-current-buffer
            (egaf-market-api--handle-push-event client ev-msg))
        (error nil)))))

(defun egaf-market-api--ensure-worker (client)
  "Ensure Keep-Alive `market-worker.mjs' process is running for CLIENT."
  (cond
   ((process-live-p (egaf-market-client-proc client))
    (egaf-market-client-proc client))
   ((egaf-market-client-starting-proc client)
    (error "egaf-market: worker startup already in progress"))
   (t
    (setf (egaf-market-client-starting-proc client) t)
    (unwind-protect
        (let* ((ninfo (egaf-market-api-node-info))
               (node (and (plist-get ninfo :ok) (plist-get ninfo :path)))
               (script (egaf-market-api--worker-script)))
          (unless node
            (error "egaf-market: %s"
                   (or (plist-get ninfo :detail) "未检测到 Node.js 18+ 运行时")))
          (unless (and (stringp script) (file-exists-p script))
            (error "egaf-market: scripts/market-worker.mjs not found (%S)" script))
          (when-let* ((old-b (egaf-market-client-buf client)))
            (when (buffer-live-p old-b)
              (ignore-errors (kill-buffer old-b)))
            (setf (egaf-market-client-buf client) nil))
          (let* ((buf (generate-new-buffer " *egaf-market-worker*"))
                 (db-mod (egaf-db-node-module))
                 (process-environment
                  (if (and (stringp db-mod) (file-exists-p db-mod))
                      (cons (format "EGAF_DB_MODULE=%s" db-mod) process-environment)
                    process-environment))
                 (process-connection-type nil)
                 (proc (make-process
                        :name "egaf-market-worker"
                        :buffer nil
                        :noquery t
                        :coding 'utf-8-unix
                        :command (list node script "--state-dir" (egaf-market-api--state-dir))
                        :filter (lambda (_p out)
                                  (egaf-market-api--handle-output client out))
                        :sentinel (lambda (_p _ev)
                                    (maphash (lambda (_k cb)
                                               (ignore-errors
                                                 (funcall cb '(:ok nil :error "Worker exited"))))
                                             (egaf-market-client-pending client))
                                    (clrhash (egaf-market-client-pending client))))))
            (setf (egaf-market-client-buf client) buf
                  (egaf-market-client-proc client) proc)
            proc))
      (setf (egaf-market-client-starting-proc client) nil)))))

(defun egaf-market-api--mock-radar-data (&optional params)
  "Build deterministic mock `主力监控精灵' radar response for PARAMS."
  (let* ((scope (or (plist-get params :scope) "all"))
         (cat (or (plist-get params :category) "all"))
         (sym (downcase (or (plist-get params :symbol) "")))
         (wl '("sh601899" "sh600030" "sh601857" "hk00700" "hk01810"))
         (all-items
          (list '(:id "r1" :time "14:58:21" :symbol "sh601899" :code "601899" :name "紫金矿业"
                  :tag "大笔买入" :category "big_order" :bull t :detail "6820手 · 价17.86" :in_watchlist t)
                '(:id "r2" :time "14:55:10" :symbol "sz002101" :code "002101" :name "广东鸿图"
                  :tag "封涨停板" :category "limit" :bull t :detail "+10.01%" :in_watchlist nil)
                '(:id "r3" :time "14:52:44" :symbol "sh600030" :code "600030" :name "中信证券"
                  :tag "火箭发射" :category "surge" :bull t :detail "+2.45%" :in_watchlist t)
                '(:id "r4" :time "14:49:03" :symbol "sh601857" :code "601857" :name "中国石油"
                  :tag "大笔卖出" :category "big_order" :bull nil :detail "4200手 · 价8.42" :in_watchlist t)
                '(:id "r5" :time "14:44:18" :symbol "sh688981" :code "688981" :name "中芯国际"
                  :tag "60日新高" :category "surge" :bull t :detail "+6.80%" :in_watchlist nil)
                '(:id "r6" :time "14:38:09" :symbol "sz002439" :code "002439" :name "启明星辰"
                  :tag "打开涨停" :category "limit" :bull nil :detail "+8.65%" :in_watchlist nil)))
         (raw-syms (plist-get params :symbols))
         (target-syms (when (or (listp raw-syms) (vectorp raw-syms))
                        (mapcar #'downcase (append raw-syms nil))))
         (scoped
          (cond
           ((and (equal scope "symbol") (not (string-empty-p sym)))
            (cl-remove-if-not
             (lambda (x) (equal (downcase (or (plist-get x :symbol) "")) sym))
             all-items))
           ((consp target-syms)
            (let ((hits (cl-remove-if-not
                         (lambda (x)
                           (member (downcase (or (plist-get x :symbol) "")) target-syms))
                         all-items)))
              (or hits
                  (mapcar
                   (lambda (ts)
                     (list :id (concat "grp-" ts) :time "14:56:00"
                           :symbol ts :code (replace-regexp-in-string "\\`[a-z]+" "" ts)
                           :name (or (egaf-market-api-lookup-symbol-name ts) ts)
                           :tag "放量异动" :category "surge" :bull t
                           :detail "量比1.62 · +1.85%" :in_watchlist t))
                   target-syms))))
           ((equal scope "watchlist")
            (cl-remove-if-not
             (lambda (x) (member (plist-get x :symbol) wl))
             all-items))
           ((equal scope "holdings")
            (cl-remove-if-not
             (lambda (x) (member (plist-get x :symbol) '("sh601899" "sh600030")))
             all-items))
           (t all-items)))
         (filtered
          (if (equal cat "all")
              scoped
            (cl-remove-if-not
             (lambda (x) (equal (plist-get x :category) cat))
             scoped)))
         (bull-n (cl-count-if (lambda (x) (plist-get x :bull)) filtered))
         (big-n (cl-count-if (lambda (x) (equal (plist-get x :category) "big_order")) filtered)))
    (list :kind "radar"
          :scope scope
          :category cat
          :count (length filtered)
          :bull_count bull-n
          :bear_count (- (length filtered) bull-n)
          :big_order_count big-n
          :items filtered
          :symbol_items
          (when (not (string-empty-p sym))
            (cl-remove-if-not
             (lambda (x) (equal (downcase (or (plist-get x :symbol) "")) sym))
             all-items)))))

(defun egaf-market-api-call (client op params callback)
  "Send async RPC OP with PARAMS to CLIENT; invoke CALLBACK `(OK DATA ERR)'."
  (if (egaf-market-client-mock-p client)
      (pcase op
        ((or "bootstrap" "poll")
         (funcall callback t
                  (egaf-market-api--mock-dashboard
                   (plist-get params :symbol)
                   (or (plist-get params :period) (plist-get params :scale))
                   (plist-get params :benchmarks))
                  nil))
        ("quotes"
         (funcall callback t
                  (list :items (egaf-market-api--mock-benchmarks (plist-get params :symbols)))
                  nil))
        ("kline"
         (let* ((req-sym (plist-get params :symbol))
                (req-per (or (plist-get params :period) (plist-get params :scale)))
                (req-auc (and (not (memq (plist-get params :include_auction) '(nil :false)))
                              (egaf-market-api-cn-auction-capable-p req-sym req-per)))
                (req-pp (and (not (memq (plist-get params :include_prepost) '(nil :false)))
                             (egaf-market-api-us-prepost-capable-p req-sym req-per)))
                (d (egaf-market-api--mock-dashboard req-sym req-per))
                (kl (copy-sequence (plist-get d :kline)))
                (req-days (or (plist-get params :days) 180)))
           (cond
            (req-pp
             (let* ((base (or (plist-get (plist-get kl :quote) :last) 141.83))
                    (pp-bars
                     (cl-loop for i from 0 below 192
                              for mins = (+ 240 (* i 5))
                              for hhmm = (format "%02d:%02d" (/ mins 60) (mod mins 60))
                              for sess = (cond ((< mins 570) "pre")
                                               ((>= mins 960) "post")
                                               (t "regular"))
                              for px = (+ base (* 1.6 (sin (* i 0.08))))
                              collect (list :day hhmm
                                            :full_time (concat "2026-12-30 " hhmm)
                                            :session sess
                                            :open px :close px
                                            :high (+ px 0.18) :low (- px 0.18)
                                            :avg (+ base (* 0.7 (sin (* i 0.05))))
                                            :volume (if (equal sess "regular") 85000 12000)
                                            :amount (* px 40000.0)))))
               (setq kl (plist-put kl :include_prepost t)
                     kl (plist-put kl :bars pp-bars))))
            (req-auc
             (let ((base (or (plist-get (plist-get kl :quote) :last) 18.0)))
               (setq kl (plist-put kl :bars
                                   (egaf-market-api--mock-bars base t 256 "1d" t)))))
            ((and (numberp req-days) (> req-days 180)
                  (not (equal (plist-get kl :mode) "intraday")))
             (let ((base (or (plist-get (plist-get kl :quote) :last) 18.0)))
               (setq kl (plist-put kl :bars
                                   (egaf-market-api--mock-bars
                                    base nil req-days (plist-get kl :period)))))))
           (funcall callback t kl nil)))
        ("ann_detail"
         (funcall callback t
                  (list :art_code (or (plist-get params :art_code) "AN001")
                        :title "关于2026年前三季度利润分配实施公告"
                        :date "2026-12-20"
                        :short_name "紫金矿业"
                        :content "证券代码：601899  证券简称：紫金矿业\n\n本公司董事会及全体董事保证本公告内容不存在任何虚假记载、误导性陈述或者重大遗漏。\n\n重要内容提示：\n1. 每股分配比例：A股每股派发现金红利人民币 0.28 元（含税）。\n2. 股权登记日：2026-12-28；除权（息）日及现金红利发放日：2026-12-29。"
                        :pdf_url "https://pdf.dfcfw.com/pdf/sample.pdf")
                  nil))
        ("review"
         (pcase (or (plist-get params :kind) "telegraph")
           ("hotlist"
            (let ((mkt (or (plist-get params :market) "cn"))
                  (rt (or (plist-get params :rank_type) "hot")))
              (funcall callback t
                       (list :kind "hotlist" :market mkt :rank_type rt
                             :date "2026-12-30" :count 3
                             :limit_up_count 1 :soar_count 2 :top_sector "有色金属"
                             :rows (pcase mkt
                                     ("hk"
                                      (list '(:rank 1 :rank_change 2 :symbol "hk00700" :code "00700" :name "腾讯控股" :market "HK" :last 426.80 :change_pct 1.81 :turnover_pct 0.36 :amount 7860000000 :amount_yi 78.6 :industry "互联网" :tag "港股热榜 #1")
                                            '(:rank 2 :rank_change 0 :symbol "hk01810" :code "01810" :name "小米集团-W" :market "HK" :last 32.65 :change_pct 2.67 :turnover_pct 0.68 :amount 2980000000 :amount_yi 29.8 :industry "消费电子" :tag "港股热榜 #2")
                                            '(:rank 3 :rank_change -1 :symbol "hk09992" :code "09992" :name "泡泡玛特" :market "HK" :last 141.30 :change_pct -0.21 :turnover_pct 0.52 :amount 1290000000 :amount_yi 12.9 :industry "潮玩消费" :tag "港股热榜 #3")))
                                     ("us"
                                      (list '(:rank 1 :rank_change 1 :symbol "yh_NVDA" :code "NVDA" :name "英伟达" :market "US" :last 141.83 :change_pct 0.72 :turnover_pct 1.42 :amount 16620000000 :amount_yi 166.2 :industry "半导体" :tag "美股热榜 #1")
                                            '(:rank 2 :rank_change 0 :symbol "yh_AAPL" :code "AAPL" :name "苹果" :market "US" :last 258.40 :change_pct 1.29 :turnover_pct 0.48 :amount 10640000000 :amount_yi 106.4 :industry "消费电子" :tag "美股热榜 #2")
                                            '(:rank 3 :rank_change 3 :symbol "yh_PDD" :code "PDD" :name "拼多多" :market "US" :last 90.13 :change_pct 0.28 :turnover_pct 0.86 :amount 686000000 :amount_yi 6.86 :industry "跨境电商" :tag "美股热榜 #3")))
                                     (_
                                      (if (equal rt "soar")
                                          (list '(:rank 1 :hot_rank 18 :rank_change 46 :symbol "sz002594" :code "002594" :name "比亚迪" :market "CN" :last 286.20 :change_pct 4.82 :turnover_pct 2.62 :amount 8260000000 :amount_yi 82.6 :industry "汽车整车" :tag "热度飙升 ↑46 名 (总榜#18)")
                                                '(:rank 2 :hot_rank 25 :rank_change 32 :symbol "sh601899" :code "601899" :name "紫金矿业" :market "CN" :last 17.86 :change_pct 3.12 :turnover_pct 2.16 :amount 3480000000 :amount_yi 34.8 :industry "有色金属" :tag "热度飙升 ↑32 名 (总榜#25)")
                                                '(:rank 3 :hot_rank 41 :rank_change 19 :symbol "sh600030" :code "600030" :name "中信证券" :market "CN" :last 29.45 :change_pct 1.90 :turnover_pct 1.84 :amount 4180000000 :amount_yi 41.8 :industry "证券" :tag "热度飙升 ↑19 名"))
                                        (list '(:rank 1 :hot_rank 1 :rank_change 0 :symbol "sh601899" :code "601899" :name "紫金矿业" :market "CN" :last 17.86 :change_pct 3.12 :turnover_pct 2.16 :amount 3480000000 :amount_yi 34.8 :industry "有色金属" :tag "人气前排 · 主力净流入")
                                              '(:rank 2 :hot_rank 2 :rank_change 3 :symbol "sz002594" :code "002594" :name "比亚迪" :market "CN" :last 286.20 :change_pct 1.92 :turnover_pct 1.62 :amount 5260000000 :amount_yi 52.6 :industry "汽车整车" :tag "人气飙升 ↑3")
                                              '(:rank 3 :hot_rank 3 :rank_change -1 :symbol "sh600030" :code "600030" :name "中信证券" :market "CN" :last 29.45 :change_pct 1.90 :turnover_pct 1.84 :amount 4180000000 :amount_yi 41.8 :industry "证券" :tag "券商前排"))))))
                       nil)))
           ("limitup"
            (funcall callback t
                     (list :kind "limitup" :date "2026-12-25"
                           :zt_count 48 :dt_count 9 :zb_count 14 :seal_rate_pct 77.4 :max_boards 4
                           :ladder (list '(:boards 4 :count 2 :items ((:symbol "sz002101" :name "广东鸿图" :code "002101" :theme "汽车零部" :stat "4天4板")))
                                         '(:boards 3 :count 3 :items ((:symbol "sz002439" :name "启明星辰" :code "002439" :theme "网络安全" :stat "3天3板")))
                                         '(:boards 2 :count 6 :items ((:symbol "sh600392" :name "盛和资源" :code "600392" :theme "稀土永磁" :stat "2天2板"))))
                           :rows (list '(:symbol "sz002101" :code "002101" :name "广东鸿图" :last 10.66 :change_pct 10.01 :boards 4 :stat "4天4板" :first_seal "09:25:00" :open_count 0 :seal_yi 2.19 :amount_yi 1.56 :turnover_pct 2.21 :theme "汽车零部")
                                       '(:symbol "sz002439" :code "002439" :name "启明星辰" :last 17.41 :change_pct 9.98 :boards 3 :stat "3天3板" :first_seal "09:38:12" :open_count 1 :seal_yi 1.85 :amount_yi 23.04 :turnover_pct 18.48 :theme "网络安全")))
                     nil))
           ("lhb"
            (funcall callback t
                     (list :kind "lhb" :date "2026-12-25" :count 2
                           :rows (list '(:symbol "sz002439" :code "002439" :name "启明星辰" :date "2026-12-25" :last 17.41 :change_pct 9.98 :net_wan 31493 :buy_wan 52180 :sell_wan 20687 :net_ratio_pct 13.67 :reason "3家机构净买入，深股通专用联动" :has_inst t)
                                       '(:symbol "sh600392" :code "600392" :name "盛和资源" :date "2026-12-25" :last 15.65 :change_pct 9.98 :net_wan 18420 :buy_wan 31200 :sell_wan 12780 :net_ratio_pct 12.32 :reason "1家机构买入，主升突破" :has_inst t)))
                     nil))
           ("radar"
            (funcall callback t (egaf-market-api--mock-radar-data params) nil))
           ("margin"
            (funcall callback t
                     (list :kind "margin" :date "2026-12-24" :total_yi 22137.4 :rz_yi 22015.2 :rq_yi 122.2 :net_buy_yi 48.6
                           :rows (list '(:date "2026-12-24" :day "12-24" :total_yi 22137.4 :rz_yi 22015.2 :rq_yi 122.2 :net_buy_yi 48.6)
                                       '(:date "2026-12-23" :day "12-23" :total_yi 22088.8 :rz_yi 21966.6 :rq_yi 122.2 :net_buy_yi 31.2)
                                       '(:date "2026-12-22" :day "12-22" :total_yi 22057.6 :rz_yi 21935.4 :rq_yi 122.2 :net_buy_yi -18.4)))
                     nil))
           ("capital"
            (funcall callback t
                     (list :kind "capital" :date "2026-12-25"
                           :block_rows (list '(:id "b1" :date "2026-12-25" :symbol "sz300017" :code "300017" :name "网宿科技" :close 11.42 :deal_price 11.20 :premium_pct -1.93 :amt_wan 6840 :buyer "机构专用" :seller "中信证券上海分公司")
                                             '(:id "b2" :date "2026-12-25" :symbol "sh601899" :code "601899" :name "紫金矿业" :close 17.86 :deal_price 17.86 :premium_pct 0.00 :amt_wan 12400 :buyer "机构专用" :seller "华泰证券总部"))
                           :holder_rows (list '(:id "h1" :date "2026-12-25" :symbol "sz002798" :code "002798" :name "帝欧水华" :holder "四川发展纾困基金" :direction "增持" :change_shares "+420.0万股" :after_pct 6.18)))
                     nil))
           ("calendar"
            (funcall callback t
                     (list :kind "calendar" :date "2026-12-25" :count 2
                           :rows (list '(:symbol "sh601899" :code "601899" :name "紫金矿业" :notice_date "2026-12-25" :report_period "2026-12-31" :predict_type "预增" :yoy_pct 52.0 :yoy_range "+48.0% ~ +56.0%" :profit_range_yi "315 ~ 332亿" :summary "矿产金铜产量与销售均价同比显著增长")
                                       '(:symbol "sz002594" :code "002594" :name "比亚迪" :notice_date "2026-12-24" :report_period "2026-12-31" :predict_type "预增" :yoy_pct 34.0 :yoy_range "+30.0% ~ +38.0%" :profit_range_yi "390 ~ 414亿" :summary "高端车型与海外出口放量带动盈利提升")))
                     nil))
           ("macro"
            (funcall callback t
                     (list :kind "macro" :date "2026-12-25"
                           :cn2y 1.121 :cn10y 1.5497 :cn30y 1.9613
                           :us2y 4.85 :us10y 5.04 :us30y 5.43 :spread_bp 349
                           :north_turnover_yi 1249.12 :south_net_yi 6.64 :south_turnover_yi 500.74
                           :yield_series
                           (list '(:date "2026-12-18" :day "12-18" :cn10y 1.58 :us10y 4.96 :spread_bp 338)
                                 '(:date "2026-12-23" :day "12-23" :cn10y 1.52 :us10y 5.03 :spread_bp 351)
                                 '(:date "2026-12-25" :day "12-25" :cn10y 1.55 :us10y 5.04 :spread_bp 349))
                           :assets
                           (list '(:code "UDI" :symbol "yh_DX-Y.NYB" :category "汇率与美元" :name "美元指数" :last 105.96 :change -0.17 :change_pct -0.16 :high 106.18 :low 105.96)
                                 '(:code "USDCNH" :symbol "yh_USDCNH=X" :category "汇率与美元" :name "美元兑离岸人民币" :last 6.6841 :change 0.0042 :change_pct 0.06 :high 6.689 :low 6.6787)
                                 '(:code "GC00Y" :symbol "hf_GC" :category "大宗与避险" :name "COMEX黄金" :last 3651.5 :change 32.9 :change_pct 0.91 :high 3677.6 :low 3621.4)
                                 '(:code "CL00Y" :symbol "hf_CL" :category "大宗与避险" :name "NYMEX原油" :last 80.63 :change -0.66 :change_pct -0.81 :high 81.43 :low 80.24)))
                     nil))
           (_
            (funcall callback t
                     (list :kind "telegraph" :count 3
                           :items (list '(:id "t1" :time "14:56:12" :date "2026-12-26" :title "工信部：加快推进算力互联互通与新一代半导体研发" :body "重点支持高性能计算芯片、中芯国际等关键技术攻关。" :important t :symbol "sh688981" :related_symbols ("sh688981") :related_entities ((:symbol "sh688981" :name "中芯国际")) :source "东财7×24")
                                        '(:id "t2" :time "14:42:05" :date "2026-12-26" :title "沪深两市主力资金尾盘回流金融与有色金属板块" :body "紫金矿业、中信证券等获大单净流入居前。" :important nil :symbol "sh601899" :related_symbols ("sh601899" "sh600030") :related_entities ((:symbol "sh601899" :name "紫金矿业") (:symbol "sh600030" :name "中信证券")) :source "东财7×24")
                                        '(:id "t3" :time "14:18:30" :date "2026-12-26" :title "COMEX黄金期货突破关键整数关口，贵金属板块走强" :body "避险买盘与央行购金预期持续支撑金价。" :important t :symbol "hf_GC" :related_symbols ("hf_GC") :related_entities ((:symbol "hf_GC" :name "COMEX黄金")) :source "东财7×24")))
                     nil))))
        ("watchlist_group_save"
         (let* ((capp (egaf-market-client-app client))
                (cur (or (and (egaf-live-p capp)
                              (copy-sequence (egaf-untracked (egaf-get capp :watchlist-groups))))
                         (plist-get (egaf-market-api--mock-dashboard) :watchlist_groups)))
                (gid (plist-get params :id))
                (gname (or (plist-get params :name) "新分组"))
                (init-syms (cond
                            ((plist-member params :symbols)
                             (append (plist-get params :symbols) nil))
                            ((plist-get params :symbol)
                             (list (plist-get params :symbol)))
                            (t nil)))
                (found nil)
                (next
                 (mapcar (lambda (g)
                           (if (and gid (equal (plist-get g :id) gid))
                               (progn
                                 (setq found t)
                                 (list :id gid :name gname
                                       :symbols (if (plist-member params :symbols)
                                                    init-syms
                                                  (plist-get g :symbols))))
                             g))
                         cur)))
           (unless found
             (setq next (append next
                                (list (list :id (or gid (format "grp_%d" (1+ (length next))))
                                            :name gname
                                            :symbols init-syms)))))
           (funcall callback t (list :groups next) nil)))
        ("watchlist_group_delete"
         (let* ((capp (egaf-market-client-app client))
                (cur (or (and (egaf-live-p capp)
                              (egaf-untracked (egaf-get capp :watchlist-groups)))
                         (plist-get (egaf-market-api--mock-dashboard) :watchlist_groups)))
                (gid (plist-get params :id))
                (next (cl-remove-if (lambda (g) (equal (plist-get g :id) gid)) cur)))
           (funcall callback t (list :groups next) nil)))
        ("watchlist_group_reorder"
         (let* ((capp (egaf-market-client-app client))
                (cur (copy-sequence
                      (or (and (egaf-live-p capp)
                               (egaf-untracked (egaf-get capp :watchlist-groups)))
                          (plist-get (egaf-market-api--mock-dashboard) :watchlist_groups))))
                (gid (plist-get params :id))
                (dir (or (plist-get params :dir) -1))
                (idx (cl-position gid cur :test #'equal
                                  :key (lambda (g) (plist-get g :id))))
                (tidx (and idx (+ idx (if (< dir 0) -1 1)))))
           (when (and idx tidx (>= tidx 0) (< tidx (length cur)))
             (cl-rotatef (nth idx cur) (nth tidx cur)))
           (funcall callback t (list :groups cur) nil)))
        ("watchlist_group_set_order"
         (let* ((capp (egaf-market-client-app client))
                (cur (copy-sequence
                      (or (and (egaf-live-p capp)
                               (egaf-untracked (egaf-get capp :watchlist-groups)))
                          (plist-get (egaf-market-api--mock-dashboard) :watchlist_groups))))
                (ids (append (plist-get params :ids) nil))
                (next nil))
           (dolist (id ids)
             (when-let* ((g (cl-find id cur :test #'equal
                                     :key (lambda (x) (plist-get x :id)))))
               (push g next)))
           (setq next (nreverse next))
           (dolist (g cur)
             (unless (cl-find (plist-get g :id) next :test #'equal
                              :key (lambda (x) (plist-get x :id)))
               (setq next (append next (list g)))))
           (funcall callback t (list :groups next) nil)))
        ("watchlist_group_set_symbols"
         (let* ((capp (egaf-market-client-app client))
                (cur (or (and (egaf-live-p capp)
                              (egaf-untracked (egaf-get capp :watchlist-groups)))
                         (plist-get (egaf-market-api--mock-dashboard) :watchlist_groups)))
                (gid (plist-get params :group_id))
                (syms (cl-delete-duplicates (append (plist-get params :symbols) nil)
                                            :test #'equal :from-end t))
                (mode (or (plist-get params :mode) "replace"))
                (next
                 (mapcar (lambda (g)
                           (if (not (equal (plist-get g :id) gid))
                               g
                             (let ((old (plist-get g :symbols)))
                               (list :id gid :name (plist-get g :name)
                                     :symbols
                                     (pcase mode
                                       ("add" (cl-delete-duplicates (append old syms)
                                                                    :test #'equal :from-end t))
                                       ("remove" (cl-remove-if (lambda (s) (member s syms)) old))
                                       (_ syms))))))
                         cur)))
           (funcall callback t (list :groups next) nil)))
        ("watchlist_group_toggle_sym"
         (let* ((capp (egaf-market-client-app client))
                (cur (or (and (egaf-live-p capp)
                              (egaf-untracked (egaf-get capp :watchlist-groups)))
                         (plist-get (egaf-market-api--mock-dashboard) :watchlist_groups)))
                (gid (or (plist-get params :group_id) "core"))
                (sym (or (plist-get params :symbol) "sh601899"))
                (added nil)
                (next
                 (mapcar (lambda (g)
                           (if (not (equal (plist-get g :id) gid))
                               g
                             (let* ((old (plist-get g :symbols))
                                    (has (member sym old)))
                               (setq added (not has))
                               (list :id gid :name (plist-get g :name)
                                     :symbols (if has
                                                  (remove sym old)
                                                (append old (list sym)))))))
                         cur)))
           (funcall callback t (list :added added :groups next) nil)))
        ("watchlist_pin_top"
         (let* ((capp (egaf-market-client-app client))
                (d (egaf-market-api--mock-dashboard))
                (sym (or (plist-get params :symbol) "hk00700"))
                (wl (or (and (egaf-live-p capp)
                             (egaf-untracked (egaf-get capp :watchlist)))
                        (plist-get d :watchlist)))
                (cur-pins (and (egaf-live-p capp)
                               (egaf-untracked (egaf-get capp :pinned-top))))
                (was-pinned (member sym cur-pins))
                (next-pins (if was-pinned
                               (remove sym cur-pins)
                             (cons sym (remove sym cur-pins))))
                (pin-rows (cl-remove-if-not
                           (lambda (r) (member (plist-get r :symbol) next-pins)) wl))
                (rest-rows (cl-remove-if
                            (lambda (r) (member (plist-get r :symbol) next-pins)) wl)))
           (funcall callback t
                    (list :symbol sym
                          :pinned (not was-pinned)
                          :pinned_top next-pins
                          :watchlist (append pin-rows rest-rows))
                    nil)))
        ("alert_add"
         (let ((it (list :id (format "AL%d" (random 90000))
                         :symbol (or (plist-get params :symbol) "sh601899")
                         :name (or (plist-get params :name) "紫金矿业")
                         :kind (or (plist-get params :kind) "price_above")
                         :threshold (or (plist-get params :threshold) 20.0)
                         :cooldown_min (or (plist-get params :cooldown_min) 0)
                         :enabled t :triggered nil :triggered_at "" :trigger_count 0
                         :note (or (plist-get params :note) ""))))
           (funcall callback t (list :alert it :alerts (list it)) nil)))
        ((or "alert_toggle" "alert_delete" "alerts_clear_triggered" "alerts_get")
         (funcall callback t '(:alerts () :history ()) nil))
        ("alerts_evaluate_all"
         (funcall callback t '(:alerts () :newly_triggered () :history ()) nil))
        ("alert_history"
         (funcall callback t
                  '(:items ((:id 1 :triggered_at "2026-12-26 14:32:10" :alert_id "AL1"
                             :symbol "sh601899" :name "紫金矿业" :kind "ma_golden"
                             :rule_label "MA5 上穿 MA20 金叉" :trigger_price 17.86
                             :message "紫金矿业 MA5(17.72) 上穿 MA20(17.68) 形成金叉")))
                  nil))
        ("alert_history_clear"
         (funcall callback t '(:items ()) nil))
        ("drawing_add"
         (let ((knd (or (plist-get params :kind) "hline")))
           (funcall callback t
                    (list :symbol (plist-get params :symbol)
                          :drawings
                          (list (if (equal knd "hline")
                                    (list :id "DR99" :kind "hline"
                                          :price (or (plist-get params :price) 18.0)
                                          :label (or (plist-get params :label) "支撑/压力"))
                                  (list :id "DR99" :kind knd
                                        :date_a (or (plist-get params :date_a) "2026-11-20")
                                        :price_a (or (plist-get params :price_a) 16.5)
                                        :date_b (or (plist-get params :date_b) "2026-12-20")
                                        :price_b (or (plist-get params :price_b) 18.6)
                                        :ray t
                                        :label (or (plist-get params :label) "画线")))))
                    nil)))
        ((or "drawing_undo" "drawing_delete" "drawing_clear")
         (funcall callback t (list :symbol (plist-get params :symbol) :drawings nil) nil))
        ("notes_list"
         (funcall callback t
                  (list :symbol (or (plist-get params :symbol) "sh601899")
                        :note_dates '("2026-12-20")
                        :items (list '(:id "NT1" :date "2026-12-20" :created_at "2026-12-20 15:10"
                                       :tag "建仓逻辑" :price 17.86 :change_pct 1.25
                                       :text "金铜景气周期上行，回踩60日均线缩量企稳。")))
                  nil))
        ("note_save"
         (let* ((dt (or (plist-get params :date) "2026-12-25"))
                (it (list :id "NT99" :date dt :created_at "2026-12-25 15:30"
                          :tag (or (plist-get params :tag) "盘面备忘")
                          :price (or (plist-get params :price) 17.86)
                          :change_pct (or (plist-get params :change_pct) 0.5)
                          :text (or (plist-get params :text) "盘面记录"))))
           (funcall callback t
                    (list :symbol (or (plist-get params :symbol) "sh601899")
                          :item it :items (list it) :note_dates (list dt))
                    nil)))
        ("note_delete"
         (funcall callback t
                  (list :symbol (or (plist-get params :symbol) "sh601899")
                        :items nil :note_dates nil)
                  nil))
        ("multi_pk"
         (let* ((raw-syms (append (plist-get params :symbols) nil))
                (syms (or raw-syms '("sh601899" "sh600547" "hk00700"))))
           (funcall callback t
                    (list :symbols syms
                          :days (or (plist-get params :days) 250)
                          :series
                          (cl-loop for s in syms for idx from 0 collect
                                   (list :symbol s
                                         :name (pcase s ("sh600547" "山东黄金") ("hk00700" "腾讯控股") (_ "紫金矿业"))
                                         :return_pct (- 24.5 (* idx 7.2))
                                         :points (cl-loop for di from 0 below 30 collect
                                                          (list :day (format "2026-11-%02d" (1+ di))
                                                                :pct (* (- 1.1 (* idx 0.3)) di 0.8)))))
                          :rows
                          (cl-loop for s in syms for idx from 0 collect
                                   (list :symbol s :code s
                                         :name (pcase s ("sh600547" "山东黄金") ("hk00700" "腾讯控股") (_ "紫金矿业"))
                                         :market (if (string-prefix-p "hk" s) "HK" "CN")
                                         :last (+ 17.86 (* idx 12.0)) :change_pct (- 1.8 (* idx 0.6))
                                         :period_return_pct (- 24.5 (* idx 7.2))
                                         :max_drawdown_pct (- -14.2 (* idx 3.1))
                                         :volatility_pct (+ 26.0 (* idx 4.0))
                                         :mcap_yi (- 6611.7 (* idx 1800.0))
                                         :pe_ttm (+ 9.25 (* idx 5.4)) :pb (+ 3.17 (* idx 0.4))
                                         :roe (- 28.3 (* idx 5.2))
                                         :gross_margin (+ 34.0 (* idx 6.0)) :net_margin (+ 21.0 (* idx 3.0))
                                         :rev_yi (- 2834.0 (* idx 600.0)) :rev_yoy (- 18.4 (* idx 4.0))
                                         :profit_yi (- 575.0 (* idx 160.0)) :profit_yoy (- 32.0 (* idx 7.0)))))
                    nil)))
        ((or "real_holdings" "real_holding_upsert" "real_holdings_set" "real_txn_add" "real_txn_delete")
         (let ((d (egaf-market-api--mock-dashboard)))
           (funcall callback t (plist-get d :real_holdings) nil)))
        ("real_csv_preview"
         (funcall callback t
                  '(:total 2 :valid_count 2 :dup_count 0 :error_count 0
                    :rows ((:line 2 :date "2026-12-10" :symbol "sh600519" :name "贵州茅台"
                            :action "buy" :qty 100 :price 1500.0 :fee 37.5 :status "valid" :error "")
                           (:line 3 :date "2026-12-12" :symbol "hk00700" :name "腾讯控股"
                            :action "buy" :qty 200 :price 380.0 :fee 25.0 :status "valid" :error "")))
                  nil))
        ("real_csv_import"
         (let ((d (egaf-market-api--mock-dashboard)))
           (funcall callback t (list :imported 2 :skipped 0 :errors 0 :snapshot (plist-get d :real_holdings)) nil)))
        ("real_csv_export"
         (funcall callback t
                  (list :path (or (plist-get params :file_path) "")
                        :rows_count 3
                        :csv "date,symbol,name,market,action,qty,price,fee,split_ratio,note\n2026-12-18,sh601899,紫金矿业,CN,buy,1000,16.4,5,1,回踩加仓\n")
                  nil))
        ("real_holding_delete"
         (funcall callback t
                  '(:count 0 :total_value_cny 0 :total_cost_cny 0 :today_pnl_cny 0
                    :today_pct 0 :total_pnl_cny 0 :total_return_pct 0 :top_weight_pct 0
                    :fx_usdcny 7.18 :fx_hkdcny 0.92 :items () :industries ())
                  nil))
        ("health_check"
         (funcall callback t
                  '(:node_version "v22.0.0" :platform "darwin-arm64" :checked_at "14:59:00"
                    :sources ((:id "sina" :name "新浪财经实时行情" :ok t :latency_ms 86 :detail "正常 · 86 ms")
                              (:id "eastmoney" :name "东方财富数据中心" :ok t :latency_ms 94 :detail "正常 · 94 ms")
                              (:id "tencent" :name "腾讯财经极速盘口" :ok t :latency_ms 72 :detail "正常 · 72 ms")
                              (:id "global_us" :name "美股与全球衍生品源" :ok t :latency_ms 240 :detail "正常 · 240 ms")))
                  nil))
        ("db_stats"
         (funcall callback t
                  '(:available t :engine "egaf-db (SQLite WAL WITHOUT ROWID)"
                    :path "~/.emacs.d/egaf-market/market.sqlite"
                    :size_kb 128.4 :bars_entries 18 :ohlcv_rows 6420 :cached_symbols 12
                    :daily_bars_total 4320 :coverage_from "2023-01-03" :coverage_to "2026-12-28"
                    :ticks_entries 4 :symbol_meta_entries 28 :f9_entries 6
                    :real_txns 3 :nav_days 16 :alert_history 2
                    :last_sync_date "2026-12-28" :last_sync_at "2026-12-28 11:30:00")
                  nil))
        ("db_prune"
         (funcall callback t '(:deleted 4) nil))
        ("f1_ticks"
         (let* ((sym (or (plist-get params :symbol) "sh601899"))
                (base 17.86)
                (ticks
                 (cl-loop for i from 0 below 48 collect
                          (let* ((up-p (/= (mod i 3) 1))
                                 (px (+ base (* (- (mod i 7) 3) 0.01)))
                                 (vol (if (zerop (mod i 9)) 360 (+ 12 (* (mod i 11) 8))))
                                 (amt (* px vol 100.0)))
                            (list :time (format "14:%02d:%02d" (+ 35 (/ i 3)) (* (mod i 12) 5))
                                  :price px :vol vol :amount amt
                                  :dir (if up-p "B" "S")
                                  :big (>= amt 500000.0)))))
                (levels
                 (cl-loop for d from -3 to 3 collect
                          (let ((px (+ base (* d 0.01)))
                                (bvol (+ 420 (* (+ d 4) 110)))
                                (svol (+ 360 (* (- 4 d) 95))))
                            (list :price px
                                  :vol (+ bvol svol)
                                  :buy_vol bvol
                                  :sell_vol svol
                                  :neutral_vol 0
                                  :count 8
                                  :ratio_pct 14.2)))))
           (funcall callback t
                    (list :symbol sym :name "紫金矿业" :trade_date "2026-12-28"
                          :prev_close 17.32 :decimals 2 :total_count (length ticks)
                          :buy_vol 4820 :sell_vol 3190 :neutral_vol 120
                          :big_buy_amt 3860000.0 :big_sell_amt 1420000.0
                          :big_net_amt 2440000.0 :big_threshold_amt 500000
                          :ticks ticks :price_levels (nreverse levels))
                    nil)))
        ("data_sync_status"
         (funcall callback t
                  '(:expected_trade_date "2026-12-28"
                    :session_phase "closed" :post_close_settled t
                    :last_sync_date "2026-12-28" :last_sync_at "2026-12-28 16:08:00"
                    :last_sync_scope "watchlist"
                    :last_sync_summary "2026-12-28 16:08:00 · 校验 16 项 · 更新 4 项 · 跳过已最新 12 项 (0.8s)"
                    :target_count 16 :synced_count 16 :unsynced_count 0
                    :unsynced_symbols () :missing_trade_days 0 :needs_sync nil
                    :categories
                    (:daily (:symbols 16 :rows 4320 :coverage_from "2023-01-03" :coverage_to "2026-12-28"
                             :watch_synced 16 :watch_total 16 :core_ready nil :all_ready nil
                             :last_sync_date "2026-12-28" :last_sync_at "2026-12-28 16:08:00" :up_to_date t)
                     :min5_60 (:symbols 16 :rows 1680 :coverage_from "" :coverage_to "2026-12-28"
                               :watch_synced 16 :watch_total 16
                               :last_sync_date "2026-12-28" :last_sync_at "2026-12-28 16:08:00" :up_to_date t)
                     :min1_intra (:symbols 6 :rows 420 :coverage_from "" :coverage_to "2026-12-28"
                                  :watch_synced 6 :watch_total 16
                                  :last_sync_date "2026-12-28" :last_sync_at "" :up_to_date nil)
                     :f9_finance (:symbols 14 :rows 28 :coverage_from "" :coverage_to "2026-12-28"
                                  :watch_synced 14 :watch_total 14
                                  :last_sync_date "2026-12-28" :last_sync_at "2026-12-28 16:08:00" :up_to_date t)
                     :market_review (:symbols 5 :rows 5 :coverage_from "" :coverage_to "2026-12-28"
                                     :watch_synced 1 :watch_total 1
                                     :last_sync_date "2026-12-28" :last_sync_at "2026-12-28 16:08:00" :up_to_date t))
                    :db_stats (:available t :engine "egaf-db (SQLite WAL WITHOUT ROWID)"
                               :size_kb 328.4 :bars_entries 38 :ohlcv_rows 6420
                               :cached_symbols 16 :daily_bars_total 4320
                               :f9_entries 14 :dataset_entries 18
                               :coverage_from "2023-01-03" :coverage_to "2026-12-28"))
                  nil))
        ("data_sync_run"
         (let* ((sc (or (plist-get params :scope) "watchlist"))
                (ds (let ((raw (plist-get params :datasets)))
                      (cond ((vectorp raw) (append raw nil))
                            ((consp raw) raw)
                            (t '("daily")))))
                (sp (or (plist-get params :span) "incremental"))
                (tot (pcase sc
                       ("all_cn" 5120)
                       ("core_indices" 300)
                       (_ (* 16 (max 1 (length ds))))))
                (ser (pcase sc
                       ("all_cn" 4980)
                       ("core_indices" 284)
                       (_ (max 4 (/ tot 2))))))
           (egaf-market-api--handle-push-event
            client
            (list :event "data_sync_progress"
                  :data (list :scope sc :datasets ds :span sp :phase_label "日/周/月线"
                              :done tot :total tot :pct 100
                              :symbol "sh601899" :series_updated ser
                              :skipped_fresh (- tot (min tot ser))
                              :cancelled nil)))
           (funcall callback t
                    (list :scope sc :datasets ds :span sp :cancelled nil
                          :synced_symbols tot :total_symbols tot
                          :series_updated ser :skipped_fresh (- tot (min tot ser))
                          :trade_date "2026-12-28" :synced_at "2026-12-28 16:12:00"
                          :elapsed_ms 142)
                    nil)))
        ("data_sync_cancel"
         (funcall callback t '(:cancelling t :active t) nil))
        ("watchlist_import_preview"
         (let* ((fp (or (plist-get params :file_path) ""))
                (txt (concat (or (plist-get params :text) "")
                             (if (and (stringp fp) (not (string-empty-p fp)) (file-readable-p fp))
                                 (with-temp-buffer
                                   (insert-file-contents fp)
                                   (buffer-string))
                               "")))
                (items nil)
                (pos 0))
           (while (string-match "\\(?:\\b\\(sh\\|sz\\|bj\\|hk\\)?\\([0-9]\\{5,7\\}\\)\\b\\|\\b\\(NVDA\\|AAPL\\|TSLA\\|MSFT\\|PDD\\)\\b\\)" txt pos)
             (setq pos (match-end 0))
             (let* ((pfx (and (match-beginning 1) (downcase (match-string 1 txt))))
                    (dig (and (match-beginning 2) (match-string 2 txt)))
                    (us (and (match-beginning 3) (upcase (match-string 3 txt))))
                    (sym (cond
                          (us (concat "yh_" us))
                          ((and dig (= (length dig) 7))
                           (concat (if (string-prefix-p "1" dig) "sh" "sz") (substring dig 1)))
                          ((and dig (= (length dig) 5))
                           (concat "hk" dig))
                          (dig
                           (concat (or pfx (if (string-match-p "\\`[569]" dig) "sh" "sz")) dig)))))
               (when (and sym (not (cl-find sym items :test #'equal :key (lambda (r) (plist-get r :symbol)))))
                 (push (list :symbol sym :name sym :market (if us "US" "CN") :last 18.50 :change_pct 1.20)
                       items))))
           (setq items (or (nreverse items)
                           (list '(:symbol "sh600519" :name "贵州茅台" :market "CN" :last 1531.49 :change_pct 0.31)
                                 '(:symbol "sz002594" :name "比亚迪" :market "CN" :last 286.20 :change_pct 1.92))))
           (funcall callback t
                    (list :format (if (string-suffix-p ".blk" (downcase fp)) "tdx-blk" "text")
                          :total (length items)
                          :new_count (length items)
                          :existing_count 0
                          :suggested_group (if (not (string-empty-p fp))
                                               (file-name-base fp)
                                             "导入自选")
                          :items items)
                    nil)))
        ("watchlist_import_commit"
         (let* ((d (egaf-market-api--mock-dashboard))
                (syms (append (plist-get params :symbols) nil))
                (gname (string-trim (or (plist-get params :group_name) "")))
                (extra (mapcar (lambda (s)
                                 (or (cl-find s (append (plist-get d :watchlist)
                                                        egaf-market-api--mock-extra-stocks)
                                              :test #'equal :key (lambda (r) (plist-get r :symbol)))
                                     (list :symbol s :name s :market "CN" :last 18.5 :change_pct 0.8)))
                               syms))
                (merged-wl (cl-delete-duplicates
                            (append extra (plist-get d :watchlist))
                            :test #'equal :key (lambda (r) (plist-get r :symbol)) :from-end t))
                (grps (copy-sequence (plist-get d :watchlist_groups))))
           (when (and (not (string-empty-p gname)) syms)
             (push (list :id "grp_imp" :name gname :symbols syms) grps))
           (funcall callback t
                    (list :imported_count (length syms)
                          :total_watchlist (length merged-wl)
                          :group_id (when (not (string-empty-p gname)) "grp_imp")
                          :watchlist merged-wl
                          :watchlist_groups grps)
                    nil)))
        ("watchlist_export"
         (let* ((d (egaf-market-api--mock-dashboard))
                (wl (plist-get d :watchlist))
                (fmt (or (plist-get params :format) "blk"))
                (fp (or (plist-get params :file_path) ""))
                (content
                 (mapconcat
                  (lambda (r)
                    (let ((s (plist-get r :symbol)))
                      (cond
                       ((equal fmt "blk")
                        (cond ((string-prefix-p "sh" s) (concat "1" (substring s 2)))
                              ((string-prefix-p "sz" s) (concat "0" (substring s 2)))
                              (t s)))
                       ((equal fmt "csv")
                        (format "%s,%s,%s" s (or (plist-get r :name) s) (or (plist-get r :market) "CN")))
                       (t s))))
                  wl "\n")))
           (when (and (stringp fp) (not (string-empty-p fp)))
             (make-directory (file-name-directory (expand-file-name fp)) t)
             (with-temp-file fp (insert content "\n")))
           (funcall callback t
                    (list :path fp :format fmt :count (length wl) :content content)
                    nil)))
        ("backtest"
         (let* ((strat (or (plist-get params :strategy) "ma_cross"))
                (sym (or (plist-get params :symbol) "sh601899"))
                (bars (egaf-market-api--mock-bars 17.86 nil 180))
                (b1 (nth 40 bars))
                (b2 (nth 85 bars))
                (b3 (nth 120 bars))
                (b4 (nth 165 bars)))
           (funcall callback t
                    (list :symbol sym :name "紫金矿业" :period (or (plist-get params :period) "1D")
                          :strategy strat
                          :label (pcase strat
                                   ("macd_cross" "MACD 金叉死叉")
                                   ("rsi_reversion" "RSI 超卖反转")
                                   ("boll_break" "布林带回踩")
                                   ("breakout20" "20日唐奇安突破")
                                   (_ "均线金叉死叉 (MA5/MA20)"))
                          :markers (list (list :index 40 :day (plist-get b1 :day) :price (plist-get b1 :close) :side "B" :label "买入")
                                         (list :index 85 :day (plist-get b2 :day) :price (plist-get b2 :close) :side "S" :label "信号平仓" :ret_pct 8.4)
                                         (list :index 120 :day (plist-get b3 :day) :price (plist-get b3 :close) :side "B" :label "买入")
                                         (list :index 165 :day (plist-get b4 :day) :price (plist-get b4 :close) :side "S" :label "信号平仓" :ret_pct 6.2))
                          :trades (list (list :entry_day (plist-get b1 :day) :exit_day (plist-get b2 :day) :ret_pct 8.4 :reason "信号平仓")
                                        (list :entry_day (plist-get b3 :day) :exit_day (plist-get b4 :day) :ret_pct 6.2 :reason "信号平仓"))
                          :stats '(:trades_count 6 :win_rate_pct 66.7 :total_return_pct 18.42
                                   :annual_return_pct 21.8 :buy_hold_pct 11.25
                                   :max_drawdown_pct -6.84 :profit_factor 2.18))
                    nil)))
        ("f5"
         (funcall callback t
                  (egaf-market-api--mock-f5 (or (plist-get params :symbol) "sh601899") 17.86)
                  nil))
        ((or "ai_status" "ai_save_key")
         (let ((prov (or (plist-get params :provider) "deepseek")))
           (funcall callback t
                    (list :provider prov
                          :provider_label (pcase prov
                                            ("openrouter" "OpenRouter")
                                            ("local" "本地 DGX/Ollama")
                                            ("openai" "OpenAI")
                                            ("anthropic" "Claude")
                                            ("gemini" "Gemini")
                                            (_ "DeepSeek"))
                          :base_url (or (plist-get params :base_url) "https://api.deepseek.com/v1")
                          :fast_model (or (plist-get params :fast_model) "deepseek-chat")
                          :deep_model (or (plist-get params :deep_model) "deepseek-reasoner")
                          :configured t
                          :key_source (if (equal prov "local") "local_free" "env")
                          :env_var "DEEPSEEK_API_KEY"
                          :masked_key "sk-••••9f2a")
                    nil)))
        ("ai_test"
         (funcall callback t
                  (list :ok t
                        :provider (or (plist-get params :provider) "deepseek")
                        :provider_label "DeepSeek"
                        :model (or (plist-get params :fast_model) "deepseek-chat")
                        :latency_ms 148
                        :reply "OK")
                  nil))
        ("ai_cancel"
         (funcall callback t '(:cancelled t) nil))
        ("ai_clear"
         (funcall callback t '(:deleted 1) nil))
        ("ai_history"
         (funcall callback t '(:items ()) nil))
        ("ai_screener"
         (let* ((q (or (plist-get params :query) "PE<20 ROE>15% 医药"))
                (d (egaf-market-api--mock-dashboard))
                (rows (mapcar (lambda (r)
                                (append r '(:pe_ttm 14.8 :pb 2.15 :roe 18.6 :mcap_yi 480.0
                                            :inflow_wan 12600 :industry "医药生物" :in_watchlist t)))
                              (seq-take (plist-get d :watchlist) 5)))
                (req-id (or (plist-get params :req_id) "ai_scr_mock")))
           (funcall callback t
                    (list :query q
                          :applied_tags '("行业: 医药生物" "PE ≤ 20" "ROE ≥ 15%")
                          :screener (list :preset "cn_inflow"
                                          :applied_tags '("行业: 医药生物" "PE ≤ 20" "ROE ≥ 15%")
                                          :total (length rows)
                                          :rows rows))
                    nil)
           (unless (eq (plist-get params :stream_commentary) :false)
             (egaf-market-api--handle-push-event
              client
              (list :event "ai_done"
                    :data (list :req_id req-id
                                :cache_key (format "screener:%s" q)
                                :scope "screener"
                                :symbols_key q
                                :title (format "AI 选股精评：%s" q)
                                :trade_date "2026-12-28"
                                :provider "deepseek"
                                :provider_label "DeepSeek"
                                :model "deepseek-chat"
                                :reasoning ""
                                :content "【筛选结果总览】\n- 共命中 5 只低估值高 ROE 标的，主力资金整体呈净流入态势。\n\n【前排亮点标的】\n- 紫金矿业：PE 14.8 处于历史合理偏低分位，ROE 18.6% 领跑同行。"
                                :actions (list :levels nil
                                               :symbols (list '(:symbol "sh601899" :name "紫金矿业")))
                                :context_summary "匹配 5 只真实标的 · 行业: 医药生物 · PE ≤ 20"
                                :elapsed_ms 180
                                :updated_at 1798448000000))))))
        ("ai_analyze"
         (let* ((req-id (or (plist-get params :req_id) "ai_mock_1"))
                (scope (or (plist-get params :scope) "stock"))
                (mode (or (plist-get params :mode) "standard"))
                (devil-p (equal mode "devil"))
                (sym (or (plist-get params :symbol) "sh601899"))
                (und (or (plist-get params :underlying) "510050"))
                (is-fu (plist-get params :is_followup))
                (fu-q (plist-get params :followup_question))
                (title (pcase scope
                         ("pk" "紫金矿业 vs 山东黄金 vs 腾讯控股 多股横向裁决")
                         ("review" "全市场盘面广度与主线复盘")
                         ("portfolio" "实盘持仓与交易行为深度体检")
                         ("options" (format "%s 期权策略与波动率研判" und))
                         ("announcement" (format "公告深度解读：%s" (or (plist-get params :ann_title) "核心公告")))
                         ("alert" (format "异动预警归因：%s (%s)" sym (or (plist-get params :rule_label) "价格突破")))
                         (_ (if devil-p
                                (format "%s 反方挑刺与风控压力测试" sym)
                              (format "%s 深度诊股" sym)))))
                (ckey (cond
                       (devil-p (format "devil:%s" sym))
                       ((equal scope "options") (format "options:%s:near" und))
                       (t (format "%s:%s" scope sym))))
                (content
                 (cond
                  (is-fu
                   (format "针对追问「%s」：当前主筹码峰位于 17.45 附近，90%% 筹码集中度收敛，短线回踩支撑位 17.20 不破可继续持有，上方压力位 18.60。"
                           (or fu-q "")))
                  ((equal scope "options")
                   "【隐含波动率定价与持仓墙】\n- 平值 ATM IV 18.4% 较标的 HV20 (15.6%) 存在 +2.8% 温和溢价，最大痛点位于平值附近。\n\n【最优期权策略选型】\n- 温和看涨宜采用牛市认购价差（买平值购 + 卖虚二档购），对冲 Theta 时间衰减。")
                  ((equal scope "announcement")
                   "【核心条款提炼】\n- 营收与归母净利延续稳健增长，经营现金流净额匹配度良好，无股本摊薄条款。\n\n【预期差与应对】\n- 公告前近 5 日涨幅温和，未出现明显抢跑透支。")
                  ((equal scope "alert")
                   "【异动驱动归因】\n- 属板块主力资金净流入共振驱动，盘口主动买盘大于卖盘，非孤立假突破。")
                  (devil-p
                   "【多头逻辑最脆弱的 3 个死穴】\n- 高位获利盘超 78%，若大宗金属价格回调易触发获利了结踩踏。\n- 历史均线突破策略存在假突破回撤，不宜在压力位 18.60 下方盲目重仓追涨。\n- 硬性止损防守位 16.80，支撑位 17.20。")
                  (t
                   "【核心定调】\n- 量价维持多头排列，主力资金净流入，近 1 年布林回踩策略胜率 75%，估值位于同业合理偏低分位。\n\n【技术与筹码关键位】\n- 支撑位 17.20（20 日均线与主筹码峰上沿共振）\n- 压力位 18.60（前高密集成交区）\n- 防守位 16.80（跌破则短线减仓防守）")))
                (stock-p (equal scope "stock"))
                (tplan (when stock-p
                         (list :symbol sym :entry_mode "pullback"
                               :entry_price 17.20 :stop_price 16.80 :target_price 18.60
                               :stop_pct -2.33 :target_pct 8.14
                               :net_rr 3.32 :current_rr 0.68
                               :pullback_entry 17.20 :pullback_rr 3.32
                               :suggested_qty 4900 :lot_step 100 :risk_pct 1.0
                               :equity_cny 200000 :max_loss_cny 1982 :est_gain_cny 6814
                               :verdict "poor"
                               :verdict_text "现价净赔率仅 0.68:1 偏低，宜等回踩 17.2 (赔率 3.32:1)"))))
           (funcall callback t
                    (list :started t :req_id req-id :cache_key ckey
                          :scope scope :symbols_key sym :title title
                          :summary_line "紫金矿业 现价 17.86 (+1.25%) · PE 14.2 · 获利盘 78.4% · 最优回测 75%"
                          :provider "deepseek" :model "deepseek-reasoner")
                    nil)
           (egaf-market-api--handle-push-event
            client
            (list :event "ai_chunk"
                  :data (list :req_id req-id :cache_key ckey :scope scope
                              :symbols_key sym :title title
                              :provider "deepseek" :model "deepseek-reasoner"
                              :reasoning_delta "核对日K均线、5策略真实回测胜率、CYQ筹码峰与F9同业估值..."
                              :content_delta "【核心定调】\n"
                              :elapsed_ms 65)))
           (egaf-market-api--handle-push-event
            client
            (list :event "ai_done"
                  :data (list :req_id req-id :cache_key ckey :scope scope
                              :symbols_key sym :title title
                              :trade_date "2026-12-28"
                              :ref_price (when stock-p 17.86)
                              :provider "deepseek" :provider_label "DeepSeek"
                              :model "deepseek-reasoner"
                              :reasoning "核对日K均线、5策略真实回测胜率、CYQ筹码峰与F9同业估值，确认支撑与压力区间。"
                              :content content
                              :actions (list :ref_price (when stock-p 17.86)
                                             :trade_plan tplan
                                             :levels (when stock-p
                                                       (list (list :symbol sym :tag "支撑" :price 17.20
                                                                   :price_text "17.20" :alert_kind "price_below")
                                                             (list :symbol sym :tag "压力" :price 18.60
                                                                   :price_text "18.60" :alert_kind "price_above")
                                                             (list :symbol sym :tag "防守" :price 16.80
                                                                   :price_text "16.80" :alert_kind "price_below")))
                                             :symbols (list (list :symbol sym :name "紫金矿业")))
                              :context_summary "紫金矿业 现价 17.86 (+1.25%) · PE 14.2 · 获利盘 78.4%"
                              :elapsed_ms 210
                              :updated_at 1798448000000)))))
        ("f9"
         (funcall callback t
                  (egaf-market-api--mock-f9 (or (plist-get params :symbol) "sh601899"))
                  nil))
        ("stock_brief"
         (funcall callback t
                  (egaf-market-api--mock-stock-brief (or (plist-get params :symbol) "sh601899"))
                  nil))
        ("screener"
         (let* ((d (egaf-market-api--mock-dashboard))
                (preset (or (plist-get params :preset) "cn_inflow"))
                (bcode (plist-get params :board_code))
                (bname (plist-get params :board_name))
                (base-rows
                 (cl-loop
                  for idx from 0
                  for r in (append (plist-get d :watchlist) egaf-market-api--mock-extra-stocks)
                  collect
                  (let* ((amt-yi (+ 18.0 (* idx 6.5)))
                         (flow-w (* (- 10 idx) 3400))
                         (mcap-y (+ 120.0 (* idx 380.0)))
                         (pe-v (+ 11.0 (* (mod idx 6) 5.5))))
                    (list :symbol (plist-get r :symbol)
                          :code (replace-regexp-in-string "\\`[a-z]+_?" "" (plist-get r :symbol))
                          :name (plist-get r :name)
                          :market (plist-get r :market)
                          :decimals (plist-get r :decimals)
                          :industry (or bname (plist-get r :industry) "有色/金融/科技")
                          :last (plist-get r :last)
                          :prev_close (plist-get r :prev_close)
                          :open (plist-get r :open)
                          :high (plist-get r :high)
                          :low (plist-get r :low)
                          :change (plist-get r :change)
                          :change_pct (plist-get r :change_pct)
                          :speed_pct (or (plist-get r :speed_pct) 0.18)
                          :amplitude_pct (or (plist-get r :amplitude_pct) 2.64)
                          :volume (or (plist-get r :volume) 14200000)
                          :amount (or (plist-get r :amount) (round (* amt-yi 1e8)))
                          :amount_yi amt-yi
                          :turnover_pct (+ 1.2 (* (mod idx 5) 2.1))
                          :vol_ratio 1.36
                          :main_inflow (or (plist-get r :main_inflow) (* flow-w 10000))
                          :inflow_wan flow-w
                          :float_cap (or (plist-get r :float_cap) (round (* mcap-y 0.82 1e8)))
                          :total_cap (or (plist-get r :total_cap) (round (* mcap-y 1e8)))
                          :mcap_yi mcap-y
                          :pe_ttm pe-v
                          :pe_dyn pe-v
                          :pb 2.85
                          :roe (+ 12.0 (* (mod idx 5) 3.2))
                          :chg_5d (or (plist-get r :chg_5d) 3.45)
                          :chg_ytd 24.5
                          :ytd_pct 24.5
                          :in_watchlist t))))
                (mkt-rows
                 (cond
                  ((string-prefix-p "pat_" preset)
                   (let ((plbl (pcase preset
                                 ("pat_platform_breakout" "长期平台突破")
                                 ("pat_ma_convergence" "均线多头粘合")
                                 ("pat_pullback_support" "上升缩量回踩")
                                 (_ "底部放量突破"))))
                     (list
                      (list :symbol "sh601899" :code "601899" :name "紫金矿业" :market "CN"
                            :industry "有色金属" :last 17.86 :change_pct 3.12 :amount_yi 34.80
                            :turnover_pct 2.16 :vol_ratio 2.14 :inflow_wan 24860 :mcap_yi 4688.9
                            :pe_ttm 14.20 :pattern_id preset :pattern_label plbl :pattern_matched t
                            :score 91 :breakout_level 17.65 :stop_level 16.95 :vol_mult 2.14
                            :pos_60d_pct 28.5 :box_amp_pct 14.2
                            :summary "放量2.1x破22日箱顶17.65 · 60日低位28%" :in_watchlist t)
                      (list :symbol "sh600030" :code "600030" :name "中信证券" :market "CN"
                            :industry "证券" :last 29.45 :change_pct 1.90 :amount_yi 41.80
                            :turnover_pct 1.84 :vol_ratio 1.76 :inflow_wan 18420 :mcap_yi 4360.0
                            :pe_ttm 18.60 :pattern_id preset :pattern_label plbl :pattern_matched t
                            :score 86 :breakout_level 29.10 :stop_level 28.15 :vol_mult 1.76
                            :pos_60d_pct 34.0 :box_amp_pct 16.8
                            :summary "放量1.8x站上颈线29.10 · 60日低位34%" :in_watchlist t)
                      (list :symbol "sz002594" :code "002594" :name "比亚迪" :market "CN"
                            :industry "汽车整车" :last 286.20 :change_pct 1.92 :amount_yi 52.60
                            :turnover_pct 1.95 :vol_ratio 1.62 :inflow_wan 15200 :mcap_yi 8320.0
                            :pe_ttm 21.40 :pattern_id preset :pattern_label plbl :pattern_matched t
                            :score 82 :breakout_level 283.50 :stop_level 274.00 :vol_mult 1.62
                            :pos_60d_pct 39.2 :box_amp_pct 15.4
                            :summary "平台收敛15.4%放量突破283.50" :in_watchlist nil))))
                  ((equal preset "cbond")
                   (list '(:symbol "sh113691" :code "113691" :name "和邦转债" :market "CBOND"
                           :industry "和邦生物 (+1.4%)" :stock_symbol "sh603077" :stock_name "和邦生物"
                           :transfer_price 2.00 :conv_value 88.00 :premium_pct 12.07 :double_low 110.69
                           :rating "AA" :last 98.618 :change_pct 0.85 :amount_yi 2.46 :in_watchlist nil)
                         '(:symbol "sz127089" :code "127089" :name "晶澳转债" :market "CBOND"
                           :industry "晶澳科技 (+2.1%)" :stock_symbol "sz002459" :stock_name "晶澳科技"
                           :transfer_price 16.50 :conv_value 94.20 :premium_pct 10.40 :double_low 114.40
                           :rating "AA+" :last 104.000 :change_pct 1.32 :amount_yi 4.15 :in_watchlist nil)))
                  ((or bcode bname) base-rows)
                  ((equal preset "hk_hot")
                   (cl-remove-if-not (lambda (r) (equal (plist-get r :market) "HK")) base-rows))
                  ((equal preset "us_hot")
                   (cl-remove-if-not (lambda (r) (equal (plist-get r :market) "US")) base-rows))
                  ((equal preset "cn_gainers")
                   (sort (copy-sequence base-rows)
                         (lambda (a b)
                           (> (or (plist-get a :change_pct) 0.0)
                              (or (plist-get b :change_pct) 0.0)))))
                  ((equal preset "cn_active")
                   (sort (copy-sequence base-rows)
                         (lambda (a b)
                           (> (or (plist-get a :amount_yi) 0.0)
                              (or (plist-get b :amount_yi) 0.0)))))
                  (t base-rows)))
                (pct-bkt (plist-get params :pct_bucket))
                (eff-rows
                 (if (or (null pct-bkt) (string-empty-p pct-bkt))
                     mkt-rows
                   (cl-remove-if-not
                    (lambda (r)
                      (let ((p (float (or (plist-get r :change_pct) 0.0))))
                        (pcase pct-bkt
                          ("zt" (>= p 9.8))
                          ("u5p" (>= p 5.0))
                          ("u1_5" (and (>= p 1.0) (< p 5.0)))
                          ("u0_1" (and (> p 0.001) (< p 1.0)))
                          ("fl" (<= (abs p) 0.001))
                          ("d0_1" (and (< p -0.001) (> p -1.0)))
                          ("d1_5" (and (<= p -1.0) (> p -5.0)))
                          ("d5p" (<= p -5.0))
                          ("dt" (<= p -9.8))
                          (_ t))))
                    mkt-rows))))
           (funcall callback t
                    (append
                     (list :preset preset
                           :board_code bcode
                           :board_name bname
                           :pct_bucket pct-bkt
                           :total (length eff-rows)
                           :rows eff-rows)
                     (when (string-prefix-p "pat_" preset)
                       (list :pattern_mode t :scanned_count 128 :strict_count (length eff-rows))))
                    nil)))
        ("breadth"
         (let ((d (egaf-market-api--mock-dashboard)))
           (funcall callback t (plist-get d :breadth) nil)))
        ((or "sectors" "boards")
         (let ((d (egaf-market-api--mock-dashboard)))
           (funcall callback t
                    (list :kind (or (plist-get params :kind) "industry")
                          :sectors (plist-get d :sectors)
                          :breadth (plist-get d :breadth))
                    nil)))
        ("options_chain"
         (funcall callback t
                  (egaf-market-api--mock-options
                   (plist-get params :underlying) (plist-get params :expiry))
                  nil))
        ("option_kline"
         (funcall callback t
                  (list :code (or (plist-get params :code) "op_510050_C_2.85")
                        :source "exchange"
                        :bars (egaf-market-api--mock-bars 0.142 nil 45))
                  nil))
        ("hist_intraday"
         (let* ((hsym (or (plist-get params :symbol) "sh601899"))
                (hymd (or (plist-get params :date) "2026-12-25"))
                (hnm (or (egaf-market-api-lookup-symbol-name hsym) hsym))
                (base-px 17.60)
                (hbars
                 (cl-loop for i from 0 below 48
                          for mins = (+ (if (< i 24) 575 785) (* (mod i 24) 5))
                          for hhmm = (format "%02d:%02d" (/ mins 60) (mod mins 60))
                          for px = (+ base-px (* 0.24 (sin (* i 0.16))))
                          for av = (+ base-px (* 0.11 (sin (* i 0.12))))
                          collect (list :day hhmm
                                        :full_time (format "%s %s" hymd hhmm)
                                        :open px :close px
                                        :high (+ px 0.03) :low (- px 0.03)
                                        :avg av :volume (+ 1200 (* (mod i 7) 340))
                                        :amount (* px 150000.0)))))
           (funcall callback t
                    (list :symbol hsym :name hnm :date hymd
                          :period "1d" :mode "intraday" :precision "5m"
                          :prev_close base-px :bars hbars
                          :quote (list :symbol hsym :name hnm :trade_date hymd
                                       :last (plist-get (car (last hbars)) :close)
                                       :prev_close base-px :open base-px
                                       :high (+ base-px 0.26) :low (- base-px 0.22)
                                       :change 0.18 :change_pct 1.02
                                       :volume 86000 :amount 152000000.0))
                    nil)))
        ("market_radar"
         (funcall callback t (egaf-market-api--mock-radar-data params) nil))
        ("search_quotes"
         (let* ((d (egaf-market-api--mock-dashboard))
                (q (downcase (string-trim (or (plist-get params :query) ""))))
                (wl (plist-get d :watchlist))
                (pool (append (mapcar (lambda (r) (plist-put (copy-sequence r) :in_watchlist t)) wl)
                              (mapcar (lambda (r) (plist-put (copy-sequence r) :in_watchlist nil))
                                      egaf-market-api--mock-extra-stocks)))
                (hits (if (string-empty-p q)
                          (seq-take pool 10)
                        (cl-remove-if-not
                         (lambda (r)
                           (let ((hay (downcase (format "%s %s %s %s"
                                                        (or (plist-get r :symbol) "")
                                                        (or (plist-get r :name) "")
                                                        (or (plist-get r :pinyin) "")
                                                        (or (plist-get r :market) "")))))
                             (string-match-p (regexp-quote q) hay)))
                         pool))))
           (funcall callback t (list :query q :items hits) nil)))
        ("watchlist_toggle"
         (let* ((d (egaf-market-api--mock-dashboard))
                (sym (or (plist-get params :symbol) "sh600519"))
                (wl (plist-get d :watchlist))
                (exists (cl-find sym wl :test #'equal :key (lambda (r) (plist-get r :symbol))))
                (next (if exists
                          (cl-remove sym wl :test #'equal :key (lambda (r) (plist-get r :symbol)))
                        (cons (list :symbol sym :name (if (equal sym "sh600519") "贵州茅台" sym)
                                    :market "CN" :last 1531.49 :change_pct 0.31)
                              wl))))
           (funcall callback t (list :symbol sym :in_watchlist (not exists) :watchlist next) nil)))
        ("watchlist_add"
         (funcall callback t
                  (egaf-market-api--mock-dashboard (plist-get params :symbol) 240)
                  nil))
        ("watchlist_set"
         (let* ((d (egaf-market-api--mock-dashboard))
                (syms (plist-get params :symbols))
                (w (cl-remove-if-not
                    (lambda (r) (member (plist-get r :symbol) syms))
                    (plist-get d :watchlist))))
           (funcall callback t (list :symbols syms :watchlist (or w (plist-get d :watchlist))) nil)))
        ((or "place_order" "close_position" "cancel_plans")
         (let ((d (egaf-market-api--mock-dashboard)))
           (funcall callback t (list :ok t :portfolio (plist-get d :portfolio)) nil)))
        (_ (funcall callback t nil nil)))
    (condition-case err
        (let* ((proc (egaf-market-api--ensure-worker client))
               (id (cl-incf (egaf-market-client-seq client)))
               (payload (json-serialize
                         (list :id id
                               :op op
                               :state_dir (egaf-market-api--state-dir)
                               :params (if params
                                           (egaf-market-api--to-jsonable params)
                                         (make-hash-table :size 0))))))
          (puthash id
                   (lambda (msg)
                     (if (plist-get msg :ok)
                         (funcall callback t (plist-get msg :data) nil)
                       (funcall callback nil nil (or (plist-get msg :error) "RPC failed"))))
                   (egaf-market-client-pending client))
          (process-send-string proc (concat payload "\n")))
      (error
       (funcall callback nil nil (error-message-string err))))))

;;;; Background Stash & Zero-Jump Reveal Flush

(declare-function egaf-market-ui-float-active-p "egaf-market-ui-modals" ())

(defun egaf-market-api-set-sync-directory (app next-dir)
  "Switch portable sync directory on APP to NEXT-DIR (or nil for local default).
Seeds missing dynamic trading files into NEXT-DIR, hot-reloads watchlists,
holdings, alerts, drawings, and notes, and keeps `market.sqlite' local."
  (when (egaf-live-p app)
    (let* ((sdir (directory-file-name (egaf-market-api--state-dir)))
           (clean (egaf-market-api--normalize-sync-dir next-dir))
           (custom-p (and clean (not (ignore-errors (file-equal-p clean sdir)))))
           (eff-dir (if custom-p clean ""))
           (client (egaf-untracked (egaf-get app :client))))
      (let ((egaf-market-api--syncing-vars t))
        (set 'egaf-market-sync-directory (when custom-p clean)))
      (egaf-market-api--write-sync-config-dir eff-dir)
      (egaf-batch
        (egaf-set app :sync-dir (if custom-p clean sdir))
        (egaf-set app :prefs-rev (1+ (or (egaf-untracked (egaf-get app :prefs-rev)) 0))))
      (if (and client (not (egaf-market-client-mock-p client)))
          (egaf-market-api-call
           client "sync_dir_set" (list :sync_dir eff-dir)
           (lambda (ok data err)
             (when (egaf-live-p app)
               (if (not ok)
                   (egaf-ui-notify app (format "同步目录切换失败: %s" err)
                                   :variant 'danger :placement 'top-center)
                 (let ((rdir (or (plist-get data :sync_dir) (egaf-market-api-sync-dir))))
                   (egaf-set app :sync-dir rdir)
                   (when (fboundp 'egaf-market--bootstrap)
                     (funcall 'egaf-market--bootstrap app))
                   (egaf-ui-notify
                    app (if custom-p
                            (format "已启用多端同步目录: %s" (abbreviate-file-name rdir))
                          "已恢复为本机默认存储目录")
                    :variant 'success :placement 'top-center))))))
        (egaf-ui-notify
         app (if custom-p
                 (format "已启用多端同步目录: %s" (abbreviate-file-name clean))
               "已恢复为本机默认存储目录")
         :variant 'success :placement 'top-center)))))

(defun egaf-market-api--bg-hidden-p (app)
  "Return non-nil when live GUI APP has zero visible windows or companions."
  (and (egaf-live-p app)
       (not noninteractive)
       (not (eq egfx-default-backend 'mock))
       (not (egaf-headless-p app))
       (not (and (fboundp 'egaf-market-ui-float-active-p)
                 (egaf-market-ui-float-active-p)))
       (not (bound-and-true-p egaf-market-mode-line-mode))
       (not (when-let* ((sb (egaf-app-find 'egaf-market-sidebar))
                        (sbuf (egaf-app-buffer sb)))
              (and (buffer-live-p sbuf) (get-buffer-window sbuf t))))
       (let ((buf (egaf-app-buffer app)))
         (and (buffer-live-p buf)
              (null (get-buffer-window buf t))))))

(defun egaf-market-api--bg-stash (client &rest kv-pairs)
  "Record latest KV-PAIRS into CLIENT's background stash without GPU flush."
  (when (egaf-market-client-p client)
    (let ((st (egaf-market-client-bg-pending client)))
      (while kv-pairs
        (let ((k (pop kv-pairs))
              (v (pop kv-pairs)))
          (setq st (plist-put st k v))))
      (setf (egaf-market-client-bg-pending client) st))))

(defun egaf-market-api-flush-bg-if-visible (app &optional force-p)
  "Flush stashed background market updates onto APP the instant it is visible."
  (when (egaf-live-p app)
    (when-let* ((client (egaf-untracked (egaf-get app :client)))
                (pending (egaf-market-client-bg-pending client)))
      (when (or force-p
                (let ((buf (egaf-app-buffer app)))
                  (and (buffer-live-p buf) (get-buffer-window buf t))))
        (setf (egaf-market-client-bg-pending client) nil)
        (egaf-batch
          (let ((tail pending))
            (while tail
              (let ((k (pop tail))
                    (v (pop tail)))
                (egaf-set app k v)))))
        (egaf-refresh app)
        t))))

(defun egaf-market-api-load-breadth (app &optional callback)
  "Immediately fetch latest A-share breadth, volume delta & 11-bucket histogram."
  (when (egaf-live-p app)
    (when-let* ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "breadth" nil
       (lambda (ok data _err)
         (when (and ok data (egaf-live-p app))
           (if (egaf-market-api--bg-hidden-p app)
               (egaf-market-api--bg-stash client :breadth data)
             (egaf-set app :breadth data))
           (when (functionp callback)
             (funcall callback data))))))))

;;;; High-Level App State Commit & O(1) Real-Time Stream Synchronizer

(defun egaf-market-api--merge-f5 (base-f5 patch-f5)
  "Merge non-nil keys from PATCH-F5 onto same-symbol BASE-F5 plist.
Prevents lightweight 50ms `stream_tick' order-book patches from wiping
extended valuation, share-capital, stage-return, and 4-tier capital flow."
  (cond
   ((null patch-f5) base-f5)
   ((or (null base-f5)
        (and (plist-get base-f5 :symbol)
             (plist-get patch-f5 :symbol)
             (not (equal (plist-get base-f5 :symbol)
                         (plist-get patch-f5 :symbol)))))
    patch-f5)
   (t
    (let ((merged (copy-sequence base-f5))
          (cur patch-f5))
      (while (and (consp cur) (consp (cdr cur)))
        (let ((k (car cur))
              (v (cadr cur)))
          (when (not (null v))
            (setq merged (plist-put merged k v))))
        (setq cur (cddr cur)))
      merged))))

(defun egaf-market-api-current-visible-start-day (app &optional bars-list)
  "Return `:day' of the leftmost currently visible bar on APP, or nil."
  (when (egaf-live-p app)
    (let* ((bars (or bars-list (egaf-untracked (egaf-get app :kline-bars))))
           (total (length bars)))
      (when (> total 0)
        (let* ((per (or (egaf-untracked (egaf-get app :period)) "1D"))
               (intra-p (member per '("1d" "5d")))
               (raw-off (or (egaf-untracked (egaf-get app :chart-offset)) 0))
               (raw-cnt (or (egaf-untracked (egaf-get app :chart-count)) 90))
               (cnt (if intra-p
                        total
                      (min total (max 18 (round (float raw-cnt))))))
               (max-off (if intra-p 0 (max 0 (- total cnt))))
               (eff-off (if intra-p 0 (min max-off (max 0 (round (float raw-off))))))
               (end-idx (- total eff-off))
               (start-idx (max 0 (- end-idx cnt)))
               (b0 (elt bars start-idx)))
          (plist-get b0 :day))))))

(defun egaf-market-api-sync-live-kline (app kl &optional bars-override)
  "Commit isolated KL copy plus `:live-quote', `:live-f5', and `:kline-bars'."
  (when (and (egaf-live-p app) (consp kl))
    (let* ((kl-copy (copy-sequence kl))
           (kl-sym (plist-get kl-copy :symbol))
           (bars (or bars-override (plist-get kl-copy :bars)))
           (q (plist-get kl-copy :quote))
           (f5 (plist-get kl-copy :f5))
           (cur-lf5 (egaf-untracked (egaf-get app :live-f5)))
           (merged-f5 (and f5 (egaf-market-api--merge-f5 cur-lf5 f5))))
      (setq kl-copy (plist-put kl-copy :bars bars))
      (when merged-f5
        (setq kl-copy (plist-put kl-copy :f5 merged-f5)))
      (egaf-batch
        (egaf-set app :kline kl-copy)
        (egaf-set app :kline-bars bars)
        (when (and (consp bars)
                   (consp (egaf-untracked (egaf-get app :overlays)))
                   (null (egaf-untracked (egaf-get app :overlay-anchor-day)))
                   (not (member (or (plist-get kl-copy :period)
                                    (egaf-untracked (egaf-get app :period)))
                                '("1d" "5d"))))
          (when-let* ((d0 (egaf-market-api-current-visible-start-day app bars)))
            (egaf-set app :overlay-anchor-day d0)))
        (when q (egaf-set app :live-quote q))
        (cond
         (merged-f5 (egaf-set app :live-f5 merged-f5))
         ((and cur-lf5 kl-sym (not (equal (plist-get cur-lf5 :symbol) kl-sym)))
          (egaf-set app :live-f5 nil)))))))

(defun egaf-market-api--alert-rule-label (al)
  "Return human-readable Chinese condition label for alert plist AL."
  (let ((knd (plist-get al :kind))
        (th (or (plist-get al :threshold) 0)))
    (pcase knd
      ("price_below"    (format "现价 ≤ %g" th))
      ("pct_above"      (format "日涨幅 ≥ +%g%%" th))
      ("pct_below"      (format "日跌幅 ≤ %g%%" th))
      ("ma_golden"      "MA5 上穿 MA20 金叉")
      ("ma_death"       "MA5 下穿 MA20 死叉")
      ("rsi_overbought" (format "RSI6 ≥ %g 超买" (if (> th 0) th 75)))
      ("rsi_oversold"   (format "RSI6 ≤ %g 超卖" (if (> th 0) th 25)))
      ("vol_breakout"   (format "放量 ≥ %g×VMA5" (if (> th 0) th 2.0)))
      ("limit_open"     "涨停炸板开板")
      ("sector_surge"   (format "热门板块急拉 ≥ +%g%%" (if (> th 0) th 1.8)))
      ("breakout_push"  "底部放量突破 AI 复核")
      (_                (format "现价 ≥ %g" th)))))

(defun egaf-market-api--notify-triggered-alerts (app triggered-list)
  "Notify user on APP for each newly triggered alert in TRIGGERED-LIST."
  (dolist (al triggered-list)
    (let* ((nm (or (plist-get al :name) (plist-get al :symbol) ""))
           (val (plist-get al :triggered_val))
           (raw-msg (plist-get al :message))
           (msg (if (and (stringp raw-msg) (not (string-empty-p raw-msg)))
                    (format "⚡ 预警触发: %s" raw-msg)
                  (format "⚡ 预警触发: %s %s (当前 %s)"
                          nm
                          (egaf-market-api--alert-rule-label al)
                          (if (numberp val) (format "%g" val) "—"))))
           (sound-p (egaf-untracked (egaf-get app :alert-sound nil)))
           (os-p (egaf-untracked (egaf-get app :alert-os-notify t)))
           (tg-p (egaf-untracked (egaf-get app :alert-telegram nil))))
      (egaf-ui-notify app msg :variant 'warning :duration 5.0 :placement 'top-center)
      (when (and sound-p (not (eq egfx-default-backend 'mock)))
        (ignore-errors (ding t)))
      (when (and os-p (eq system-type 'darwin)
                 (not (eq egfx-default-backend 'mock)))
        (ignore-errors
          (start-process
           "egaf-market-os-alert" nil "osascript" "-e"
           (format "display notification %S with title \"EGAF 行情预警\"" msg))))
      (when (and tg-p (not (eq egfx-default-backend 'mock))
                 (bound-and-true-p egaf-market-alert-push-command))
        (let ((cmd egaf-market-alert-push-command))
          (cond
           ((functionp cmd)
            (ignore-errors (funcall cmd msg al)))
           ((and (consp cmd) (stringp (car cmd)) (executable-find (car cmd)))
            (ignore-errors
              (apply #'start-process "egaf-market-push-alert" nil
                     (append cmd (list msg))))))))
      (run-hook-with-args 'egaf-market-alert-hook app al))))

(defun egaf-market-api--merge-tail-bar (cur-bars tail-bar append-p)
  "Return updated bar list merging single incremental TAIL-BAR onto CUR-BARS."
  (cond
   ((null tail-bar) cur-bars)
   ((null cur-bars) (list tail-bar))
   (append-p
    (let* ((last-b (car (last cur-bars)))
           (lkey (or (plist-get last-b :full_time) (plist-get last-b :day)))
           (tkey (or (plist-get tail-bar :full_time) (plist-get tail-bar :day))))
      (if (equal lkey tkey)
          (nconc (butlast cur-bars) (list tail-bar))
        (append cur-bars (list tail-bar)))))
   (t
    (let* ((last-b (car (last cur-bars)))
           (lkey (or (plist-get last-b :full_time) (plist-get last-b :day)))
           (tkey (or (plist-get tail-bar :full_time) (plist-get tail-bar :day))))
      (if (and (stringp lkey) (stringp tkey)
               (= (length lkey) (length tkey))
               (string< lkey tkey))
          (append cur-bars (list tail-bar))
        (nconc (butlast cur-bars) (list tail-bar)))))))

(defun egaf-market-api--apply-bar-updates (cur-bars replace-bars bar-ops)
  "Apply optional REPLACE-BARS and chronological BAR-OPS onto CUR-BARS."
  (let ((bars (if (consp replace-bars)
                  (copy-sequence replace-bars)
                cur-bars)))
    (dolist (op bar-ops)
      (setq bars (egaf-market-api--merge-tail-bar bars (cdr op) (car op))))
    bars))

(defun egaf-market-api-set-chart-dragging (app dragging-p)
  "Set chart drag state DRAGGING-P on APP; flush deferred bars on release."
  (when-let* ((client (and (egaf-live-p app) (egaf-untracked (egaf-get app :client)))))
    (setf (egaf-market-client-chart-dragging client) (not (null dragging-p)))
    (when (and (not dragging-p) (egaf-market-client-deferred-tail client))
      (pcase-let ((`(,dsym ,dper ,rep-bars . ,rev-ops)
                   (egaf-market-client-deferred-tail client)))
        (setf (egaf-market-client-deferred-tail client) nil)
        (when (and (or rep-bars rev-ops)
                   (equal dsym (egaf-untracked (egaf-get app :selected-symbol)))
                   (equal dper (egaf-untracked (egaf-get app :period))))
          (let* ((cur-bars (egaf-untracked (egaf-get app :kline-bars)))
                 (next-bars (egaf-market-api--apply-bar-updates
                             cur-bars rep-bars (nreverse rev-ops)))
                 (cur-kl (egaf-untracked (egaf-get app :kline))))
            (when (consp cur-kl)
              (plist-put cur-kl :bars next-bars))
            (egaf-set app :kline-bars next-bars)))))))

(defun egaf-market-api-ingest-stream-tick (app data)
  "Apply incremental `stream_tick' DATA onto APP without dirtying root."
  (when (and (egaf-live-p app)
             (consp data)
             (not (egaf-untracked (egaf-get app :paused))))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (sym (plist-get data :symbol))
           (per (plist-get data :period))
           (cur-sym (egaf-untracked (egaf-get app :selected-symbol)))
           (cur-per (egaf-untracked (egaf-get app :period))))
      (when (and (equal sym cur-sym)
                 (equal per cur-per))
        (let* ((q (plist-get data :quote))
               (raw-f5 (plist-get data :f5))
               (f5 (and raw-f5
                        (egaf-market-api--merge-f5
                         (egaf-untracked (egaf-get app :live-f5))
                         raw-f5)))
               (stream-prev (plist-get data :prev_close))
               (replace-bars (plist-get data :replace_bars))
               (tail-bar (plist-get data :tail_bar))
               (append-p (plist-get data :append_bar))
               (bar-ops (or (plist-get data :bar_ops)
                            (when tail-bar (list (cons append-p tail-bar)))))
               (tick-dir (plist-get data :tick_dir))
               (smode (plist-get data :stream_mode))
               (sim-p (not (null (plist-get data :simulating))))
               (ts (plist-get data :updated_at))
               (trig-als (plist-get data :newly_triggered_alerts))
               (cur-kl (egaf-untracked (egaf-get app :kline)))
               (cur-kl-ok (and (consp cur-kl)
                               (null (egaf-untracked (egaf-get app :intraday-date)))
                               (equal (plist-get cur-kl :symbol) cur-sym)
                               (equal (plist-get cur-kl :period) cur-per)))
               (cur-bars (and cur-kl-ok (egaf-untracked (egaf-get app :kline-bars))))
               (now (float-time))
               (next-bars nil))
          ;; Mutate `cur-kl' backing plist in place WITHOUT firing `:kline' signal
          ;; (keeping root workspace render count at 0 per tick!). `cur-kl' is an
          ;; isolated copy created by `egaf-market-api-sync-live-kline', so in-place
          ;; mutation never touches CLIENT's LRU cache snapshots.
          (when cur-kl-ok
            (when q (plist-put cur-kl :quote q))
            (when f5 (plist-put cur-kl :f5 f5))
            (let ((eff-prev (cond
                             ((and (numberp stream-prev) (> stream-prev 0)
                                   (or (not (equal cur-per "5d")) (consp replace-bars)))
                              stream-prev)
                             ((and (equal cur-per "1d")
                                   (null (plist-get cur-kl :prev_close))
                                   (numberp (plist-get q :prev_close))
                                   (> (plist-get q :prev_close) 0))
                              (plist-get q :prev_close)))))
              (when eff-prev
                (plist-put cur-kl :prev_close eff-prev))))
          ;; Only apply incremental `bar-ops' when base series is already loaded (`cur-bars' non-empty),
          ;; whereas full `replace-bars' (e.g. `trends2/sse` snapshot) may initialize intraday series.
          (when (and cur-kl-ok (or (consp replace-bars) (and bar-ops (consp cur-bars))))
            (if (and client (egaf-market-client-chart-dragging client))
                (let* ((prev-def (egaf-market-client-deferred-tail client))
                       (same-p (and prev-def
                                    (equal (nth 0 prev-def) sym)
                                    (equal (nth 1 prev-def) cur-per)))
                       (eff-rep (if (consp replace-bars)
                                    replace-bars
                                  (and same-p (nth 2 prev-def))))
                       (eff-rev (if (consp replace-bars)
                                    nil
                                  (and same-p (nthcdr 3 prev-def)))))
                  (dolist (op bar-ops)
                    (setq eff-rev (egaf-market-api--push-bar-op
                                   eff-rev (car op) (cdr op))))
                  (setf (egaf-market-client-deferred-tail client)
                        (cons sym (cons cur-per (cons eff-rep eff-rev)))))
              (setq next-bars
                    (egaf-market-api--apply-bar-updates cur-bars replace-bars bar-ops))
              (plist-put cur-kl :bars next-bars)))
          (if (egaf-market-api--bg-hidden-p app)
              (progn
                (when q (egaf-market-api--bg-stash client :live-quote q))
                (when f5 (egaf-market-api--bg-stash client :live-f5 f5))
                (when tick-dir (egaf-market-api--bg-stash client :tick-dir tick-dir))
                (when smode (egaf-market-api--bg-stash client :stream-mode smode))
                (egaf-market-api--bg-stash client :live-simulating sim-p)
                (when ts (egaf-market-api--bg-stash client :updated-at ts))
                (when next-bars (egaf-market-api--bg-stash client :kline-bars next-bars)))
            (egaf-batch
              (when q (egaf-set app :live-quote q))
              (when f5
                (egaf-set app :live-f5 f5)
                (when (and (consp (plist-get f5 :ticks))
                           (equal (egaf-untracked (egaf-get app :dock-ticks-sym)) cur-sym))
                  (let ((merged-dt (egaf-market-api--merge-newest-ticks
                                    (plist-get f5 :ticks)
                                    (egaf-untracked (egaf-get app :dock-ticks)))))
                    (egaf-set app :dock-ticks merged-dt))))
              (when tick-dir (egaf-set app :tick-dir tick-dir))
              (when smode (egaf-set app :stream-mode smode))
              (egaf-set app :live-simulating sim-p)
              (when ts (egaf-set app :updated-at ts))
              (when next-bars
                (egaf-set app :kline-bars next-bars))
              ;; Coalesced watchlist row sync (~2.5 Hz max) so active row in left pane
              ;; stays aligned in real time without lag or 0.00% drift.
              (when (and client q (numberp (plist-get q :last))
                         (>= (- now (egaf-market-client-last-wl-sync-ts client)) 0.40))
                (let* ((wl (egaf-untracked (egaf-get app :watchlist)))
                       (old-row (cl-find sym wl :test #'equal
                                         :key (lambda (r) (plist-get r :symbol)))))
                  (when (and old-row
                             (or (not (equal (plist-get old-row :last) (plist-get q :last)))
                                 (not (equal (plist-get old-row :change_pct) (plist-get q :change_pct)))))
                    (setf (egaf-market-client-last-wl-sync-ts client) now)
                    (let ((next-wl
                           (mapcar (lambda (r)
                                     (if (equal (plist-get r :symbol) sym)
                                         (append (list :symbol sym
                                                       :name (or (plist-get q :name) (plist-get r :name))
                                                       :market (or (plist-get q :market) (plist-get r :market))
                                                       :last (plist-get q :last)
                                                       :change (plist-get q :change)
                                                       :change_pct (plist-get q :change_pct)
                                                       :time (or (plist-get q :time) (plist-get r :time)))
                                                 r)
                                       r))
                                   wl)))
                      (egaf-market-api--record-watch-flashes app wl next-wl)
                      (egaf-set app :watchlist next-wl)))))))
          (when trig-als
            (egaf-market-api--notify-triggered-alerts app trig-als)
            (when client
              (egaf-market-api-call
               client "alerts_get" nil
               (lambda (ok adata _err)
                 (when (and ok (egaf-live-p app))
                   (egaf-set app :alerts (plist-get adata :alerts)))))))
          (when q
            (run-hook-with-args 'egaf-market-tick-hook app q))
          (run-hook-with-args 'egaf-market-data-hook app))))))

(defun egaf-market-api--schedule-watch-flash-sweep (app client)
  "Run a single coalesced sweep timer on CLIENT to fade `:watch-flashes' smoothly."
  (when (and (egaf-live-p app) (egaf-market-client-p client)
             (not (timerp (egaf-market-client-watch-flash-timer client))))
    (setf (egaf-market-client-watch-flash-timer client)
          (run-at-time
           0.18 0.18
           (lambda ()
             (if (not (egaf-live-p app))
                 (when-let* ((tm (and (egaf-market-client-p client)
                                      (egaf-market-client-watch-flash-timer client))))
                   (ignore-errors (cancel-timer tm))
                   (setf (egaf-market-client-watch-flash-timer client) nil))
               (let* ((now (float-time))
                      (cur (egaf-untracked (egaf-get app :watch-flashes)))
                      (next nil)
                      (changed nil))
                 (dolist (entry cur)
                   ;; Entry format: `(SYM DIR STAGE EXPIRES-AT)'
                   (let* ((sym (nth 0 entry))
                          (dir (nth 1 entry))
                          (stage (nth 2 entry))
                          (exp (nth 3 entry))
                          (rem (- exp now)))
                     (cond
                      ((<= rem 0.0)
                       (setq changed t))
                      ((and (= stage 2) (<= rem 0.40))
                       (setq changed t)
                       (push (list sym dir 1 exp) next))
                      (t
                       (push entry next)))))
                 (setq next (nreverse next))
                 (when changed
                   (egaf-set app :watch-flashes next))
                 (when (null next)
                   (when-let* ((tm (egaf-market-client-watch-flash-timer client)))
                     (ignore-errors (cancel-timer tm))
                     (setf (egaf-market-client-watch-flash-timer client) nil))))))))))

(defun egaf-market-api--record-watch-flashes (app old-wl new-wl)
  "Diff NEW-WL against OLD-WL and pulse subtle full-row wash for moved stocks."
  (when (and (egaf-live-p app)
             (consp old-wl) (consp new-wl)
             (not (egaf-market-api--bg-hidden-p app)))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (now (float-time))
           (exp (+ now 0.78))
           (old-map (make-hash-table :test #'equal))
           (cur (copy-sequence (or (egaf-untracked (egaf-get app :watch-flashes)) nil)))
           (added nil))
      (dolist (r old-wl)
        (when-let* ((s (plist-get r :symbol))
                    (p (plist-get r :last)))
          (when (numberp p) (puthash s (float p) old-map))))
      (dolist (r new-wl)
        (when-let* ((s (plist-get r :symbol))
                    (np (plist-get r :last))
                    (op (and (numberp np) (gethash s old-map))))
          (let ((diff (- (float np) op)))
            (when (> (abs diff) 1e-6)
              (setq added t)
              (setq cur (cl-remove s cur :test #'equal :key #'car))
              (push (list s (if (> diff 0.0) 'up 'down) 2 exp) cur)))))
      (when added
        (egaf-set app :watch-flashes cur)
        (egaf-market-api--schedule-watch-flash-sweep app client)))))

(defun egaf-market-api--merge-active-quote-into-wl (app wl)
  "Keep active symbol's fresher `:live-quote' intact when applying WL onto APP."
  (let* ((sym (egaf-untracked (egaf-get app :selected-symbol)))
         (lq (egaf-untracked (egaf-get app :live-quote)))
         (lpx (and (consp lq) (plist-get lq :last))))
    (if (and sym lq (numberp lpx) (equal (plist-get lq :symbol) sym))
        (mapcar
         (lambda (r)
           (if (equal (plist-get r :symbol) sym)
               (let ((rt (or (plist-get r :time) ""))
                     (lt (or (plist-get lq :time) "")))
                 (if (or (string-empty-p rt) (not (string< lt rt)))
                     (append (list :symbol sym
                                   :name (or (plist-get lq :name) (plist-get r :name))
                                   :market (or (plist-get lq :market) (plist-get r :market))
                                   :last lpx
                                   :change (plist-get lq :change)
                                   :change_pct (plist-get lq :change_pct)
                                   :time (if (string-empty-p lt) rt lt))
                             r)
                   r))
             r))
         wl)
      wl)))

(defun egaf-market-api-ingest-quotes-tick (app data)
  "Apply featherweight 1.5s `quotes_tick' DATA without wiping SQLite columns."
  (when (and (egaf-live-p app)
             (consp data)
             (not (egaf-untracked (egaf-get app :paused)))
             (not (egaf-untracked (egaf-get app :live-simulating))))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (bms (plist-get data :benchmarks))
           (wl (plist-get data :watchlist))
           (br (plist-get data :breadth))
           (old-wl (egaf-untracked (egaf-get app :watchlist)))
           (old-map (let ((tbl (make-hash-table :test #'equal)))
                      (dolist (r old-wl tbl)
                        (when-let* ((s (and (consp r) (plist-get r :symbol))))
                          (puthash s r tbl)))))
           (need-ov (and wl
                         (cl-loop for r in wl
                                  for s = (and (consp r) (plist-get r :symbol))
                                  for prev = (and s (gethash s old-map))
                                  when (and s (or (null prev)
                                                  (null (plist-get prev :chg_10d))))
                                  collect s)))
           (ov-map (and need-ov (egaf-market-api--read-local-overview-map need-ov)))
           (rich-wl (and wl
                         (mapcar
                          (lambda (r)
                            (let* ((s (and (consp r) (plist-get r :symbol)))
                                   (ov (and s ov-map (gethash s ov-map)))
                                   (prev (and s (gethash s old-map)))
                                   (base (cond ((and ov prev)
                                                (egaf-market-api--merge-fresh-quote ov prev))
                                               (prev prev)
                                               (ov ov))))
                              (if base
                                  (egaf-market-api--merge-fresh-quote base r)
                                r)))
                          wl)))
           (merged-wl (and rich-wl
                           (egaf-market-api--merge-active-quote-into-wl app rich-wl))))
      (if (egaf-market-api--bg-hidden-p app)
          (progn
            (when bms (egaf-market-api--bg-stash client :benchmarks bms))
            (when merged-wl (egaf-market-api--bg-stash client :watchlist merged-wl))
            (when br (egaf-market-api--bg-stash client :breadth br)))
        (egaf-batch
          (when bms (egaf-set app :benchmarks bms))
          (when merged-wl
            (egaf-market-api--record-watch-flashes app old-wl merged-wl)
            (egaf-set app :watchlist merged-wl))
          (when br (egaf-set app :breadth br))))
      (run-hook-with-args 'egaf-market-data-hook app))))

(defun egaf-market-api--handle-push-event (client msg)
  "Route asynchronous push event MSG from worker onto CLIENT's mounted app."
  (let ((app (or (and (egaf-market-client-p client) (egaf-market-client-app client))
                 (egaf-app-find 'egaf-market)))
        (ev (plist-get msg :event))
        (data (plist-get msg :data)))
    (when (and app (egaf-live-p app))
      (pcase ev
        ("stream_tick"
         (egaf-market-api-ingest-stream-tick app data))
        ("quotes_tick"
         (egaf-market-api-ingest-quotes-tick app data))
        ("data_sync_progress"
         (egaf-set app :data-sync-progress data))
        ("ai_chunk"
         (egaf-market-api--ingest-ai-chunk app data))
        ("ai_done"
         (egaf-market-api--ingest-ai-done app data))
        ("ai_error"
         (egaf-market-api--ingest-ai-error app data))
        ("stream_status"
         (let ((sim-p (not (null (plist-get data :simulating)))))
           (egaf-set app :live-simulating sim-p)
           (unless sim-p
             (egaf-ui-notify app "盘中实时撮合仿真演练已完成"
                          :variant 'info :duration 2.4 :placement 'top-center))))))))

(defun egaf-market-api-stream-subscribe (app &optional symbol period adj immediate-p)
  "Attach SSE stream on APP to SYMBOL / PERIOD / ADJ (130ms debounced).
Pass IMMEDIATE-P non-nil to bypass debounce."
  (when (egaf-live-p app)
    (let ((client (egaf-untracked (egaf-get app :client)))
          (paused (egaf-untracked (egaf-get app :paused))))
      (when (and client (not (egaf-market-client-mock-p client)))
        (when-let* ((old-t (egaf-market-client-sub-timer client)))
          (when (timerp old-t) (ignore-errors (cancel-timer old-t)))
          (setf (egaf-market-client-sub-timer client) nil))
        (if paused
            (egaf-market-api-call client "stream_unsubscribe" nil #'ignore)
          (let* ((eff-sym (or symbol (egaf-untracked (egaf-get app :selected-symbol))))
                 (eff-per (or period (egaf-untracked (egaf-get app :period)) "1D"))
                 (eff-adj (or adj (egaf-untracked (egaf-get app :adj)) "qfq"))
                 (send-fn
                  (lambda ()
                    (when (egaf-market-client-p client)
                      (setf (egaf-market-client-sub-timer client) nil))
                    (when (and (egaf-live-p app)
                               (not (egaf-untracked (egaf-get app :paused)))
                               (equal eff-sym (egaf-untracked (egaf-get app :selected-symbol)))
                               (equal eff-per (egaf-untracked (egaf-get app :period)))
                               (equal eff-adj (egaf-untracked (egaf-get app :adj))))
                      (egaf-market-api-call
                       client "stream_subscribe"
                       (list :symbol eff-sym :period eff-per :adj eff-adj
                             :include_auction
                             (if (egaf-market-api-want-auction-p app eff-sym eff-per)
                                 t :false)
                             :include_prepost
                             (if (egaf-market-api-want-us-prepost-p app eff-sym eff-per)
                                 t :false))
                       (lambda (ok data _err)
                         (when (and ok (egaf-live-p app))
                           (when-let* ((sm (plist-get data :stream_mode)))
                             (egaf-set app :stream-mode sm)))))))))
            (if immediate-p
                (funcall send-fn)
              (setf (egaf-market-client-sub-timer client)
                    (run-at-time 0.22 nil send-fn)))))))))

(defun egaf-market-api-set-paused (app paused-p)
  "Set live stream & polling pause state on APP to PAUSED-P and sync worker."
  (when (egaf-live-p app)
    (let ((eff (not (null paused-p))))
      (egaf-batch
        (egaf-set app :paused eff)
        (when eff
          (egaf-set app :live-simulating nil)
          (egaf-set app :price-flash nil)))
      (egaf-market-api-stream-subscribe app nil nil nil t)
      (egaf-market-api-save-settings-async app))))

(defun egaf-market-api-simulate-stream (app &optional count interval-ms time-stride-sec)
  "Start intraday matching simulation on APP (COUNT, INTERVAL-MS, TIME-STRIDE-SEC)."
  (when (egaf-live-p app)
    (let ((client (egaf-untracked (egaf-get app :client)))
          (sym (egaf-untracked (egaf-get app :selected-symbol)))
          (per (egaf-untracked (egaf-get app :period)))
          (adj (egaf-untracked (egaf-get app :adj))))
      (egaf-batch
        (egaf-set app :paused nil)
        (egaf-set app :chart-offset 0)
        (egaf-set app :chart-offset-float 0.0))
      (when (egaf-market-client-p client)
        (cl-incf (egaf-market-client-kline-gen client))
        (when-let* ((st (egaf-market-client-sub-timer client)))
          (when (timerp st) (ignore-errors (cancel-timer st)))
          (setf (egaf-market-client-sub-timer client) nil)))
      (if (and client (not (egaf-market-client-mock-p client)))
          (egaf-market-api-call
           client "stream_simulate"
           (list :symbol sym :period per :adj adj
                 :count (or count 160)
                 :interval_ms (or interval-ms 80)
                 :time_stride_sec (or time-stride-sec 6))
           (lambda (ok data err)
             (when (egaf-live-p app)
               (if ok
                   (progn
                     (egaf-set app :live-simulating t)
                     (egaf-set app :stream-mode "sim-exchange")
                     (when-let* ((kl (plist-get data :kline)))
                       (egaf-market-api-sync-live-kline app kl)))
                 (egaf-ui-notify app (format "启动仿真失败: %s" err)
                              :variant 'warning :placement 'top-center)))))
        (egaf-set app :live-simulating t)))))

(defun egaf-market-api-stop-simulation (app)
  "Stop intraday simulation on APP and re-attach live market stream."
  (when (egaf-live-p app)
    (let ((client (egaf-untracked (egaf-get app :client)))
          (sym (egaf-untracked (egaf-get app :selected-symbol)))
          (per (egaf-untracked (egaf-get app :period)))
          (adj (egaf-untracked (egaf-get app :adj))))
      (egaf-set app :live-simulating nil)
      (when (and client (not (egaf-market-client-mock-p client)))
        (egaf-market-api-call
         client "stream_stop_simulate"
         (list :symbol sym :period per :adj adj)
         (lambda (_ok _data _err)
           (when (egaf-live-p app)
             (egaf-market-api-select-symbol app sym per adj))))))))

(defun egaf-market-api-apply-dashboard (app data &optional from-poll-p expected-gen)
  "Commit dashboard snapshot DATA plist onto live EGAF APP reactively.
When EXPECTED-GEN differs from CLIENT's live `kline-gen' (because the user
switched symbol or period while this request was in flight), updates global
workspace lists without overwriting active symbol, period, or K-line."
  (when (and (egaf-live-p app) data)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (stale-gen-p (and (integerp expected-gen)
                             client
                             (/= expected-gen (egaf-market-client-kline-gen client))))
           (eff-poll-p (or from-poll-p stale-gen-p))
           (dragging-p (and client (egaf-market-client-chart-dragging client)))
           (sim-p (egaf-untracked (egaf-get app :live-simulating)))
           (raw-kl (plist-get data :kline))
           (cur-sym (egaf-untracked (egaf-get app :selected-symbol)))
           (cur-per (egaf-untracked (egaf-get app :period)))
           (cur-adj (egaf-untracked (egaf-get app :adj)))
           (kl-mismatch-p
            (and eff-poll-p raw-kl
                 (or stale-gen-p
                     (and (plist-get raw-kl :symbol)
                          (not (equal (plist-get raw-kl :symbol) cur-sym)))
                     (and (plist-get raw-kl :period)
                          (not (equal (plist-get raw-kl :period) cur-per)))
                     (and (plist-get raw-kl :adj)
                          (not (equal (plist-get raw-kl :adj) cur-adj))))))
           (hist-intra-p (and (equal cur-per "1d")
                              (egaf-untracked (egaf-get app :intraday-date))))
           (stream-healthy-p (or sim-p hist-intra-p stale-gen-p kl-mismatch-p
                                 (and eff-poll-p
                                      (or (plist-get data :stream_healthy)
                                          (null raw-kl)))))
           (kl (unless stream-healthy-p raw-kl))
           (kl-bars (plist-get kl :bars))
           (cur-kl (egaf-untracked (egaf-get app :kline))))
      (when (and client raw-kl (plist-get raw-kl :bars))
        (let ((ksym (or (plist-get raw-kl :symbol) (plist-get data :active_symbol)))
              (kper (or (plist-get raw-kl :period) cur-per "1D"))
              (kadj (or (plist-get raw-kl :adj) cur-adj "qfq")))
          (when ksym
            (egaf-market-api--cache-put
             client (egaf-market-api--kline-cache-key app ksym kper kadj)
             (copy-sequence raw-kl)))))
      (if (and eff-poll-p (egaf-market-api--bg-hidden-p app))
          (progn
            (when-let* ((bm (plist-get data :benchmarks)))
              (egaf-market-api--bg-stash client :benchmarks bm))
            (when-let* ((wl (plist-get data :watchlist)))
              (egaf-market-api--bg-stash
               client :watchlist (egaf-market-api--merge-active-quote-into-wl app wl)))
            (when (plist-member data :pinned_top)
              (egaf-market-api--bg-stash client :pinned-top (plist-get data :pinned_top)))
            (when (plist-member data :alerts)
              (egaf-market-api--bg-stash client :alerts (plist-get data :alerts)))
            (when-let* ((sec (plist-get data :sectors)))
              (egaf-market-api--bg-stash client :sectors sec))
            (when-let* ((br (plist-get data :breadth)))
              (egaf-market-api--bg-stash client :breadth br))
            (when-let* ((pf (plist-get data :portfolio)))
              (egaf-market-api--bg-stash client :portfolio pf))
            (when (plist-member data :real_holdings)
              (egaf-market-api--bg-stash client :real-holdings (plist-get data :real_holdings)))
            (when (plist-member data :pinned_quotes)
              (egaf-market-api--bg-stash client :pinned-quotes (plist-get data :pinned_quotes)))
            (when (and kl (not dragging-p) kl-bars)
              (egaf-market-api--bg-stash
               client :kline kl :kline-bars kl-bars)
              (when-let* ((q (plist-get kl :quote)))
                (egaf-market-api--bg-stash client :live-quote q))
              (when-let* ((f5 (plist-get kl :f5)))
                (egaf-market-api--bg-stash client :live-f5 f5)))
            (when (and (not stream-healthy-p) (plist-get data :updated_at))
              (egaf-market-api--bg-stash client :updated-at (plist-get data :updated_at)))
            (egaf-market-api--bg-stash client :is-snapshot nil :loading nil))
        (egaf-batch
          (when-let* ((bm (plist-get data :benchmarks)))
            (egaf-set app :benchmarks bm))
          (when-let* ((wl (plist-get data :watchlist)))
            (let ((old-wl (egaf-untracked (egaf-get app :watchlist)))
                  (next-wl (if eff-poll-p
                               (egaf-market-api--merge-active-quote-into-wl app wl)
                             wl)))
              (when eff-poll-p
                (egaf-market-api--record-watch-flashes app old-wl next-wl))
              (egaf-set app :watchlist next-wl)))
          (when (plist-member data :watchlist_groups)
            (egaf-set app :watchlist-groups (plist-get data :watchlist_groups)))
          (when (plist-member data :pinned_top)
            (egaf-set app :pinned-top (plist-get data :pinned_top)))
          (when (plist-member data :alerts)
            (egaf-set app :alerts (plist-get data :alerts)))
          (when (and (not eff-poll-p) (plist-get data :active_symbol))
            (let ((asym (plist-get data :active_symbol)))
              (egaf-set app :selected-symbol asym)
              (egaf-set app :committed-symbol asym)))
          (when-let* ((sm (plist-get data :stream_mode)))
            (egaf-set app :stream-mode sm))
          (when (and kl (not dragging-p) (or kl-bars (null (plist-get cur-kl :bars))))
            ;; Preserve deeper panned history bars if user extended beyond 360 bars!
            (let ((cur-bars (plist-get cur-kl :bars)))
              (if (and (> (length cur-bars) (length kl-bars))
                       (> (length kl-bars) 30)
                       (equal (plist-get cur-kl :symbol) (plist-get kl :symbol))
                       (equal (plist-get cur-kl :period) (plist-get kl :period))
                       (equal (plist-get cur-kl :adj) (plist-get kl :adj)))
                  (let* ((first-new-day (plist-get (car kl-bars) :day))
                         (prefix (cl-loop for b in cur-bars
                                          while (and first-new-day
                                                     (string< (or (plist-get b :day) "") first-new-day))
                                          collect b))
                         (merged-bars (append prefix kl-bars))
                         (merged (plist-put (copy-sequence kl) :bars merged-bars)))
                    (egaf-market-api-sync-live-kline app merged merged-bars))
                (egaf-market-api-sync-live-kline app kl kl-bars))))
          (when-let* ((sec (plist-get data :sectors)))
            (egaf-set app :sectors sec))
          (when-let* ((br (plist-get data :breadth)))
            (egaf-set app :breadth br))
          (when-let* ((pf (plist-get data :portfolio)))
            (egaf-set app :portfolio pf))
          (when (plist-member data :real_holdings)
            (egaf-set app :real-holdings (plist-get data :real_holdings)))
          (when (plist-member data :pinned_quotes)
            (egaf-set app :pinned-quotes (plist-get data :pinned_quotes)))
          (when-let* ((sync-st (plist-get data :sync_status)))
            (egaf-set app :data-sync-status sync-st)
            (when-let* ((dbs (plist-get sync-st :db_stats)))
              (egaf-set app :db-stats dbs)))
          (when (and (not stream-healthy-p) (plist-get data :updated_at))
            (egaf-set app :updated-at (plist-get data :updated_at)))
          (egaf-set app :is-snapshot nil)
          (egaf-set app :loading nil)))
      (when-let* ((sync-st (and (not eff-poll-p) (plist-get data :sync_status))))
        (when (and (plist-get sync-st :needs_sync)
                   client
                   (not (egaf-market-client-mock-p client)))
          (let ((exp-d (or (plist-get sync-st :expected_trade_date) ""))
                (unsync-n (or (plist-get sync-st :unsynced_count) 0))
                (auto-p (egaf-untracked (egaf-get app :auto-sync-data t)))
                (remind-p (egaf-untracked (egaf-get app :post-market-remind t))))
            (when (and remind-p
                       (plist-get sync-st :post_close_settled)
                       (not auto-p)
                       (not (equal exp-d (egaf-untracked (egaf-get app :data-sync-reminded-date)))))
              (egaf-set app :data-sync-reminded-date exp-d)
              (egaf-ui-notify
               app (format "今日盘后行情已收盘，有 %d 只自选待同步本地数据（点底栏「盘后待补」或按 b 打开下载中心）"
                           (max 1 unsync-n))
               :variant 'info :duration 4.2 :placement 'top-center))
            (when auto-p
              (run-at-time
               3.5 nil
               (lambda ()
                 (when (and (egaf-live-p app)
                            (not (egaf-untracked (egaf-get app :data-sync-running))))
                   (egaf-market-api-data-sync-run app nil t))))))))
      (egaf-market-api-save-snapshot-async app)
      (egaf-market-api--notify-triggered-alerts app (plist-get data :newly_triggered_alerts))
      (run-hook-with-args 'egaf-market-data-hook app))))

(defun egaf-market-api--period-cache-ttl (period)
  "Return Elisp memory-cache freshness TTL in seconds for PERIOD."
  (cond
   ((member period '("1D" "1W" "1M" "1Q" "1Y")) 120.0)
   ((equal period "1m") 12.0)
   ((member period '("5m" "15m" "30m" "60m")) 25.0)
   (t 6.0)))

(defun egaf-market-api--prefetch-wave (app client symbol periods adj ind-preset ind-cfg &optional next-wave)
  "Fetch PERIODS for SYMBOL into CLIENT LRU cache, then trigger NEXT-WAVE."
  (when (and (egaf-live-p app)
             (egaf-market-client-p client)
             periods
             (equal (egaf-untracked (egaf-get app :selected-symbol)) symbol)
             (equal (egaf-untracked (egaf-get app :adj)) adj))
    (egaf-market-api-call
     client "kline_prefetch"
     (list :symbol symbol :periods periods :adj adj :days 360
           :indicator_cfg ind-cfg)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app) (egaf-market-client-p client))
         (let ((rsym (or (plist-get data :symbol) symbol)))
           (dolist (kl (plist-get data :items))
             (let ((p (plist-get kl :period)))
               (when (and (stringp p) (plist-get kl :bars))
                 (egaf-market-api--cache-put
                  client (format "kline:%s:%s:%s:%s" symbol p adj ind-preset) kl)
                 (unless (equal rsym symbol)
                   (egaf-market-api--cache-put
                    client (format "kline:%s:%s:%s:%s" rsym p adj ind-preset) kl)))))))
       (when next-wave
         (egaf-market-api--prefetch-wave
          app client symbol next-wave adj ind-preset ind-cfg nil))))))

(defun egaf-market-api--schedule-period-prefetch (app symbol active-period adj ind-preset ind-cfg)
  "Quietly pre-warm sibling K-line periods for SYMBOL in 2 priority waves."
  (let ((client (and (egaf-live-p app) (egaf-untracked (egaf-get app :client)))))
    (when (and (egaf-market-client-p client)
               (not (egaf-market-client-mock-p client)))
      (when (timerp (egaf-market-client-prefetch-timer client))
        (cancel-timer (egaf-market-client-prefetch-timer client))
        (setf (egaf-market-client-prefetch-timer client) nil))
      (let* ((now (float-time))
             (filter-need
              (lambda (plist)
                (cl-remove-if
                 (lambda (p)
                   (or (equal p active-period)
                       (let ((h (egaf-market-api--cache-get
                                 client (format "kline:%s:%s:%s:%s" symbol p adj ind-preset))))
                         (and h (< (- now (car h)) (egaf-market-api--period-cache-ttl p))))))
                 plist)))
             (wave1 (funcall filter-need '("1d" "1D" "5d" "15m")))
             (wave2 (funcall filter-need '("1m" "60m" "1W" "1M" "5m" "30m" "1Q" "1Y"))))
        (when (or wave1 wave2)
          (setf (egaf-market-client-prefetch-timer client)
                (run-at-time
                 1.00 nil
                 (lambda ()
                   (when (egaf-market-client-p client)
                     (setf (egaf-market-client-prefetch-timer client) nil))
                   (when (and (egaf-live-p app)
                              (equal (egaf-untracked (egaf-get app :selected-symbol)) symbol)
                              (equal (egaf-untracked (egaf-get app :period)) active-period))
                     (if wave1
                         (egaf-market-api--prefetch-wave
                          app client symbol wave1 adj ind-preset ind-cfg wave2)
                       (egaf-market-api--prefetch-wave
                        app client symbol wave2 adj ind-preset ind-cfg nil)))))))))))

(defun egaf-market-api--enrich-local-bars (bars ind-cfg)
  "Compute full O(N) MA, EMA, BOLL, VOL-MA, VWAP, MACD, KDJ & RSI on BARS."
  (let* ((vec (vconcat bars))
         (n (length vec))
         (ma-vec (or (plist-get ind-cfg :ma) [5 10 20 60]))
         (m1 (or (and (> (length ma-vec) 0) (aref ma-vec 0)) 5))
         (m2 (or (and (> (length ma-vec) 1) (aref ma-vec 1)) 10))
         (m3 (or (and (> (length ma-vec) 2) (aref ma-vec 2)) 20))
         (m4 (or (and (> (length ma-vec) 3) (aref ma-vec 3)) 60))
         (boll-n (max 2 (or (plist-get ind-cfg :boll_n) 20)))
         (boll-k (float (or (plist-get ind-cfg :boll_k) 2.0)))
         (closes (make-vector n 0.0))
         (highs (make-vector n 0.0))
         (lows (make-vector n 0.0))
         (vols (make-vector n 0.0))
         (csum (make-vector (1+ n) 0.0))
         (vsum (make-vector (1+ n) 0.0))
         (k12 (/ 2.0 13.0))
         (k26 (/ 2.0 27.0))
         (k50 (/ 2.0 51.0))
         (k9 (/ 2.0 10.0))
         (ema12 nil)
         (ema26 nil)
         (ema50 nil)
         (dea nil)
         (kd-k 50.0)
         (kd-d 50.0)
         (ag6 0.0) (al6 0.0)
         (ag12 0.0) (al12 0.0)
         (ag24 0.0) (al24 0.0)
         (vwap-date "")
         (cum-pv 0.0)
         (cum-v 0.0))
    (dotimes (i n)
      (let* ((b (aref vec i))
             (c (float (or (plist-get b :close) 0.0)))
             (h (float (or (plist-get b :high) c)))
             (l (float (or (plist-get b :low) c)))
             (v (max 0.0 (float (or (plist-get b :volume) 0.0)))))
        (aset closes i c)
        (aset highs i h)
        (aset lows i l)
        (aset vols i v)
        (aset csum (1+ i) (+ (aref csum i) c))
        (aset vsum (1+ i) (+ (aref vsum i) v))))
    (cl-labels
        ((ravg (ps idx win)
           (when (>= (1+ idx) win)
             (/ (- (aref ps (1+ idx)) (aref ps (- (1+ idx) win))) (float win))))
         (rsi-val (ag al)
           (if (<= al 0.0)
               (- 100.0 (/ 100.0 101.0))
             (- 100.0 (/ 100.0 (+ 1.0 (/ ag al)))))))
      (dotimes (i n)
        (let* ((b (copy-sequence (aref vec i)))
               (c (aref closes i))
               (h (aref highs i))
               (l (aref lows i))
               (v (aref vols i))
               (dt (let ((raw (or (plist-get b :full_time) (plist-get b :day) "")))
                     (if (>= (length raw) 10) (substring raw 0 10) raw)))
               (bmid (ravg csum i boll-n))
               (rsi6 nil) (rsi12 nil) (rsi24 nil))
          (when (and (>= (length dt) 5) (not (equal dt vwap-date)))
            (setq vwap-date dt cum-pv 0.0 cum-v 0.0))
          (let ((tp (/ (+ h l c) 3.0)))
            (setq cum-pv (+ cum-pv (* tp v))
                  cum-v (+ cum-v v))
            (setq b (plist-put b :vwap (if (> cum-v 0.0) (/ cum-pv cum-v) c))))
          (setq ema12 (if ema12 (+ (* c k12) (* ema12 (- 1.0 k12))) c)
                ema26 (if ema26 (+ (* c k26) (* ema26 (- 1.0 k26))) c)
                ema50 (if ema50 (+ (* c k50) (* ema50 (- 1.0 k50))) c))
          (let* ((dif (- ema12 ema26))
                 (_ (setq dea (if dea (+ (* dif k9) (* dea (- 1.0 k9))) dif)))
                 (hist (* 2.0 (- dif dea)))
                 (kd-st (max 0 (- i 8)))
                 (hi -1e18)
                 (lo 1e18))
            (cl-loop for j from kd-st to i do
                     (let ((hj (aref highs j))
                           (lj (aref lows j)))
                       (when (> hj hi) (setq hi hj))
                       (when (< lj lo) (setq lo lj))))
            (let ((rsv (if (> hi lo) (* 100.0 (/ (- c lo) (- hi lo))) 50.0)))
              (setq kd-k (+ (* (/ 2.0 3.0) kd-k) (* (/ 1.0 3.0) rsv))
                    kd-d (+ (* (/ 2.0 3.0) kd-d) (* (/ 1.0 3.0) kd-k))))
            (when (> i 0)
              (let* ((chg (- c (aref closes (1- i))))
                     (gain (if (> chg 0.0) chg 0.0))
                     (loss (if (< chg 0.0) (- chg) 0.0)))
                (cond ((< i 6) (setq ag6 (+ ag6 gain) al6 (+ al6 loss)))
                      ((= i 6) (setq ag6 (/ (+ ag6 gain) 6.0)
                                     al6 (/ (+ al6 loss) 6.0)
                                     rsi6 (rsi-val ag6 al6)))
                      (t (setq ag6 (/ (+ (* ag6 5.0) gain) 6.0)
                               al6 (/ (+ (* al6 5.0) loss) 6.0)
                               rsi6 (rsi-val ag6 al6))))
                (cond ((< i 12) (setq ag12 (+ ag12 gain) al12 (+ al12 loss)))
                      ((= i 12) (setq ag12 (/ (+ ag12 gain) 12.0)
                                      al12 (/ (+ al12 loss) 12.0)
                                      rsi12 (rsi-val ag12 al12)))
                      (t (setq ag12 (/ (+ (* ag12 11.0) gain) 12.0)
                               al12 (/ (+ (* al12 11.0) loss) 12.0)
                               rsi12 (rsi-val ag12 al12))))
                (cond ((< i 24) (setq ag24 (+ ag24 gain) al24 (+ al24 loss)))
                      ((= i 24) (setq ag24 (/ (+ ag24 gain) 24.0)
                                      al24 (/ (+ al24 loss) 24.0)
                                      rsi24 (rsi-val ag24 al24)))
                      (t (setq ag24 (/ (+ (* ag24 23.0) gain) 24.0)
                               al24 (/ (+ (* al24 23.0) loss) 24.0)
                               rsi24 (rsi-val ag24 al24))))))
            (setq b (plist-put b :ma5 (ravg csum i m1))
                  b (plist-put b :ma10 (ravg csum i m2))
                  b (plist-put b :ma20 (ravg csum i m3))
                  b (plist-put b :ma60 (ravg csum i m4))
                  b (plist-put b :ema12 ema12)
                  b (plist-put b :ema26 ema26)
                  b (plist-put b :ema50 ema50)
                  b (plist-put b :vol_ma5 (ravg vsum i 5))
                  b (plist-put b :vol_ma10 (ravg vsum i 10))
                  b (plist-put b :macd_dif dif)
                  b (plist-put b :macd_dea dea)
                  b (plist-put b :macd_hist hist)
                  b (plist-put b :kdj_k kd-k)
                  b (plist-put b :kdj_d kd-d)
                  b (plist-put b :kdj_j (- (* 3.0 kd-k) (* 2.0 kd-d)))
                  b (plist-put b :rsi6 rsi6)
                  b (plist-put b :rsi12 rsi12)
                  b (plist-put b :rsi24 rsi24)))
          (when bmid
            (let ((sq 0.0))
              (dotimes (j boll-n)
                (let ((d (- (aref closes (- i j)) bmid)))
                  (setq sq (+ sq (* d d)))))
              (let ((sd (sqrt (/ sq (float boll-n)))))
                (setq b (plist-put b :boll_mid bmid)
                      b (plist-put b :boll_up (+ bmid (* boll-k sd)))
                      b (plist-put b :boll_dn (- bmid (* boll-k sd)))))))
          (aset vec i b))))
    (append vec nil)))

(defun egaf-market-api--ensure-intraday-avg (bars)
  "Ensure every intraday bar in BARS carries a smooth continuous `:avg' value."
  (let ((cur-date "")
        (cum-pw 0.0)
        (cum-w 0.0)
        (lead-bias 0.0))
    (mapcar
     (lambda (b)
       (let ((c (plist-get b :close)))
         (if (not (and (numberp c) (> c 0.0)))
             b
           (let* ((ft (or (plist-get b :full_time) (plist-get b :day) ""))
                  (dk (cond ((and (>= (length ft) 10)
                                  (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}" ft))
                             (substring ft 0 10))
                            ((and (>= (length ft) 5)
                                  (string-match-p "\\`[0-9]\\{2\\}-[0-9]\\{2\\} " ft))
                             (substring ft 0 5))
                            (t "")))
                  (_ (when (and (not (string-empty-p dk)) (not (equal dk cur-date)))
                       (setq cur-date dk cum-pw 0.0 cum-w 0.0 lead-bias 0.0)))
                  (v (plist-get b :volume))
                  (w (if (and (numberp v) (> v 0.0)) (float v) 1.0))
                  (_ (setq cum-pw (+ cum-pw (* (float c) w))
                           cum-w (+ cum-w w)))
                  (calc-avg (/ cum-pw (max 1.0 cum-w)))
                  (av (plist-get b :avg)))
             (if (and (numberp av) (> av (* 0.5 c)) (< av (* 1.5 c)))
                 (progn
                   (setq lead-bias (- (float av) calc-avg))
                   b)
               (plist-put (copy-sequence b) :avg (+ calc-avg lead-bias)))))))
     bars)))

(defun egaf-market-api--open-local-db ()
  "Open `market.sqlite' read-only via C `egaf-db' when available, or nil."
  (when (and (egaf-db-available-p)
             (not (eq egfx-default-backend 'mock)))
    (let ((db-path (expand-file-name "market.sqlite" (egaf-market-api--state-dir))))
      (and (file-readable-p db-path)
           (ignore-errors (egaf-db-open db-path :readonly t))))))

(defconst egaf-market-api--cn-closed-ranges
  '(("2025-01-01" . "2025-01-01")
    ("2025-01-28" . "2025-02-04")
    ("2025-04-04" . "2025-04-06")
    ("2025-05-01" . "2025-05-05")
    ("2025-05-31" . "2025-06-02")
    ("2025-10-01" . "2025-10-08")
    ("2026-01-01" . "2026-01-03")
    ("2026-02-15" . "2026-02-23")
    ("2026-04-04" . "2026-04-06")
    ("2026-05-01" . "2026-05-05")
    ("2026-06-19" . "2026-06-21")
    ("2026-09-25" . "2026-09-27")
    ("2026-10-01" . "2026-10-07")
    ("2027-01-01" . "2027-01-03")
    ("2027-02-06" . "2027-02-14")
    ("2027-04-03" . "2027-04-05")
    ("2027-05-01" . "2027-05-05")
    ("2027-06-09" . "2027-06-11")
    ("2027-09-15" . "2027-09-17")
    ("2027-10-01" . "2027-10-07"))
  "Statutory mainland CN A-share holiday closure ranges.")

(defun egaf-market-api--cn-holiday-ymd-p (ymd)
  "Return non-nil when `YYYY-MM-DD' YMD is a statutory CN A-share holiday."
  (and (stringp ymd) (= (length ymd) 10)
       (or (cl-some (lambda (pair)
                      (and (not (string< ymd (car pair)))
                           (not (string< (cdr pair) ymd))))
                    egaf-market-api--cn-closed-ranges)
           (let ((md (substring ymd 5 10)))
             (or (equal md "01-01")
                 (equal md "05-01")
                 (and (not (string< md "10-01"))
                      (not (string< "10-07" md))))))))

(defvar egaf-market-api--cn-session-memo nil
  "Cached `(EXPIRES-AT . SETTLED-YMD)' read from SQLite `exchange_sessions'.")

(defun egaf-market-api--db-cn-settled-ymd (calendar-ymd today-ymd hhmm)
  "Refine CALENDAR-YMD against SQLite `exchange_sessions' when refreshed today."
  (let ((now (float-time)))
    (if (and egaf-market-api--cn-session-memo
             (< now (car egaf-market-api--cn-session-memo)))
        (or (cdr egaf-market-api--cn-session-memo) calendar-ymd)
      (let ((resolved calendar-ymd))
        (when (>= hhmm 925)
          (when-let* ((db (egaf-market-api--open-local-db)))
            (when (>= (egaf-market-api--db-schema-version db) 13)
              (condition-case nil
                  (when-let* ((row (car (egaf-db-query
                                         db
                                         "SELECT latest_trade_date, updated_at
                                          FROM exchange_sessions WHERE market = 'CN'"
                                         nil)))
                              (ltd (nth 0 row))
                              (upd-ms (or (nth 1 row) 0)))
                    (when (and (stringp ltd) (= (length ltd) 10)
                               (string< ltd calendar-ymd)
                               (> upd-ms 0))
                      (let* ((ud (decode-time (seconds-to-time (/ (float upd-ms) 1000.0))
                                              (* 8 3600)))
                             (uymd (format "%04d-%02d-%02d" (nth 5 ud) (nth 4 ud) (nth 3 ud)))
                             (uhm (+ (* 100 (nth 2 ud)) (nth 1 ud))))
                        (when (and (equal uymd today-ymd) (>= uhm 925))
                          (setq resolved ltd)))))
                (error nil)))))
        (setq egaf-market-api--cn-session-memo (cons (+ now 12.0) resolved))
        resolved))))

(defun egaf-market-api--latest-cn-trade-date (&optional now-time)
  "Return `YYYY-MM-DD' of the active or most recent CN trading day in CST.
Accounts for weekends, statutory CN holidays, and `exchange_sessions'."
  (let* ((tm (or now-time (current-time)))
         (cst (decode-time tm (* 8 3600)))
         (hhmm (+ (* 100 (nth 2 cst)) (nth 1 cst)))
         (today-ymd (format "%04d-%02d-%02d" (nth 5 cst) (nth 4 cst) (nth 3 cst)))
         (step-tm (if (< hhmm 915)
                      (time-subtract tm (seconds-to-time 86400))
                    tm))
         (found nil))
    (dotimes (i 16)
      (unless found
        (let* ((cand-tm (if (zerop i)
                            step-tm
                          (time-subtract step-tm (seconds-to-time (* i 86400)))))
               (dc (decode-time cand-tm (* 8 3600)))
               (dow (nth 6 dc))
               (ymd (format "%04d-%02d-%02d" (nth 5 dc) (nth 4 dc) (nth 3 dc))))
          (when (and (> dow 0) (< dow 6)
                     (not (egaf-market-api--cn-holiday-ymd-p ymd)))
            (setq found ymd)))))
    (let ((cal-ymd (or found today-ymd)))
      (if now-time
          cal-ymd
        (egaf-market-api--db-cn-settled-ymd cal-ymd today-ymd hhmm)))))

(defun egaf-market-api--us-session-sym-p (symbol)
  "Return non-nil when SYMBOL trades on New York `09:30..16:00' Eastern hours."
  (let ((ls (downcase (or symbol ""))))
    (and (string-prefix-p "yh_" ls)
         (not (string-match-p
               "\\(=x\\|=f\\|dx-y\\.nyb\\|\\^tnx\\|-usd\\|\\^n225\\|\\^ks11\\|\\^twii\\|\\^gdaxi\\|\\^ftse\\|\\^fchi\\)\\'"
               ls)))))

(defun egaf-market-api--us-ny-utc-offset (&optional now-time)
  "Return New York UTC offset in seconds (`-14400' EDT or `-18000' EST)."
  (let* ((tm (or now-time (current-time)))
         (utc (decode-time tm 0))
         (yr (nth 5 utc))
         (mon (nth 4 utc))
         (day (nth 3 utc))
         (hr (nth 2 utc)))
    (cond
     ((or (< mon 3) (> mon 11)) (* -5 3600))
     ((and (> mon 3) (< mon 11)) (* -4 3600))
     ((= mon 3)
      ;; 2nd Sunday of March at 07:00 UTC (02:00 EST)
      (let* ((mar1-dow (nth 6 (decode-time (encode-time 0 0 12 1 3 yr 0) 0)))
             (first-sun (1+ (mod (- 7 mar1-dow) 7)))
             (second-sun (+ first-sun 7)))
        (if (or (> day second-sun) (and (= day second-sun) (>= hr 7)))
            (* -4 3600)
          (* -5 3600))))
     (t
      ;; 1st Sunday of November at 06:00 UTC (02:00 EDT)
      (let* ((nov1-dow (nth 6 (decode-time (encode-time 0 0 12 1 11 yr 0) 0)))
             (first-sun (1+ (mod (- 7 nov1-dow) 7))))
        (if (or (< day first-sun) (and (= day first-sun) (< hr 6)))
            (* -4 3600)
          (* -5 3600)))))))

(defun egaf-market-api--expected-trade-date (symbol &optional now-time)
  "Return expected active/latest `YYYY-MM-DD' session date for SYMBOL."
  (let* ((tm (or now-time (current-time)))
         (ls (downcase (or symbol ""))))
    (cond
     ((egaf-market-api--us-session-sym-p ls)
      (let* ((off (egaf-market-api--us-ny-utc-offset tm))
             (et (decode-time tm off))
             (dow (nth 6 et))
             (hhmm (+ (* 100 (nth 2 et)) (nth 1 et)))
             (back-days (cond ((= dow 6) 1)
                              ((= dow 0) 2)
                              ((< hhmm 930) (if (= dow 1) 3 1))
                              (t 0)))
             (target-et (if (zerop back-days)
                            et
                          (decode-time (time-subtract tm (seconds-to-time (* back-days 86400)))
                                       off))))
        (format "%04d-%02d-%02d"
                (nth 5 target-et) (nth 4 target-et) (nth 3 target-et))))
     (t
      (egaf-market-api--latest-cn-trade-date tm)))))

(defun egaf-market-api--count-weekdays-between (from-ymd to-ymd)
  "Count Monday..Friday weekdays strictly after FROM-YMD up to TO-YMD."
  (if (or (not (stringp from-ymd)) (not (stringp to-ymd))
          (not (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'" from-ymd))
          (not (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'" to-ymd))
          (not (string< from-ymd to-ymd)))
      0
    (let* ((y0 (string-to-number (substring from-ymd 0 4)))
           (m0 (string-to-number (substring from-ymd 5 7)))
           (d0 (string-to-number (substring from-ymd 8 10)))
           (y1 (string-to-number (substring to-ymd 0 4)))
           (m1 (string-to-number (substring to-ymd 5 7)))
           (d1 (string-to-number (substring to-ymd 8 10)))
           (t0 (float-time (encode-time 0 0 12 d0 m0 y0 0)))
           (t1 (float-time (encode-time 0 0 12 d1 m1 y1 0)))
           (cur (+ t0 86400.0))
           (cnt 0))
      (while (<= cur (+ t1 60.0))
        (let* ((dc (decode-time (seconds-to-time cur) 0))
               (dow (nth 6 dc))
               (ymd (format "%04d-%02d-%02d" (nth 5 dc) (nth 4 dc) (nth 3 dc))))
          (when (and (> dow 0) (< dow 6)
                     (not (egaf-market-api--cn-holiday-ymd-p ymd)))
            (setq cnt (1+ cnt))))
        (setq cur (+ cur 86400.0)))
      cnt)))

(defun egaf-market-api--session-clock (symbol &optional app live-quote now-time)
  "Return exchange session phase, expected date & bar-minute watermark plist."
  (let* ((tm (or now-time (current-time)))
         (ls (downcase (or symbol "")))
         (cn-p (not (null (string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" ls))))
         (hk-p (string-prefix-p "hk" ls))
         (us-p (egaf-market-api--us-session-sym-p ls))
         (reg-p (or cn-p hk-p us-p))
         (tz-off (if us-p (egaf-market-api--us-ny-utc-offset tm) (* 8 3600)))
         (dec (decode-time tm tz-off))
         (dow (nth 6 dec))
         (hr (nth 2 dec))
         (mn (nth 1 dec))
         (hhmm (+ (* 100 hr) mn))
         (mins (+ (* 60 hr) mn))
         (today-ymd (format "%04d-%02d-%02d" (nth 5 dec) (nth 4 dec) (nth 3 dec)))
         (exp-ymd (egaf-market-api--expected-trade-date ls tm))
         (live-app-p (and app (egaf-live-p app)
                          (not (egaf-untracked (egaf-get app :is-snapshot))))))
    (when (and cn-p (>= hhmm 920) live-app-p)
      (let* ((bm-sh (cl-find "sh000001"
                             (egaf-untracked (egaf-get app :benchmarks))
                             :test #'equal :key (lambda (r) (plist-get r :symbol))))
             (bm-td (or (plist-get bm-sh :trade_date)
                        (plist-get live-quote :trade_date))))
        (when (and (stringp bm-td) (>= (length bm-td) 10)
                   (string< (substring bm-td 0 10) exp-ymd))
          (setq exp-ymd (substring bm-td 0 10)))))
    (let ((holiday-or-wknd-p (or (= dow 0) (= dow 6) (string< exp-ymd today-ymd))))
      (cond
       (cn-p
        (cond
         ((or holiday-or-wknd-p (< hhmm 915) (>= hhmm 1502))
          (list :phase 'closed :exp-ymd exp-ymd :today-ymd today-ymd
                :eff-mins 900 :min-1d-bars 235 :tz-off tz-off
                :is-cn t :is-hk nil :is-us nil :is-reg t))
         ((< hhmm 930)
          (list :phase 'auction :exp-ymd exp-ymd :today-ymd today-ymd
                :eff-mins mins :min-1d-bars 0 :tz-off tz-off
                :is-cn t :is-hk nil :is-us nil :is-reg t))
         ((<= hhmm 1129)
          (list :phase 'trading-am :exp-ymd exp-ymd :today-ymd today-ymd
                :eff-mins mins :min-1d-bars (max 1 (- mins 571)) :tz-off tz-off
                :is-cn t :is-hk nil :is-us nil :is-reg t))
         ((< hhmm 1300)
          (list :phase 'lunch-break :exp-ymd exp-ymd :today-ymd today-ymd
                :eff-mins 690 :min-1d-bars 118 :tz-off tz-off
                :is-cn t :is-hk nil :is-us nil :is-reg t))
         (t
          (let ((pm (min 900 mins)))
            (list :phase 'trading-pm :exp-ymd exp-ymd :today-ymd today-ymd
                  :eff-mins pm :min-1d-bars (max 119 (+ 119 (- pm 780))) :tz-off tz-off
                  :is-cn t :is-hk nil :is-us nil :is-reg t)))))
       (hk-p
        (cond
         ((or holiday-or-wknd-p (< hhmm 930) (>= hhmm 1610))
          (list :phase 'closed :exp-ymd exp-ymd :today-ymd today-ymd
                :eff-mins 960 :min-1d-bars 320 :tz-off tz-off
                :is-cn nil :is-hk t :is-us nil :is-reg t))
         ((<= hhmm 1159)
          (list :phase 'trading-am :exp-ymd exp-ymd :today-ymd today-ymd
                :eff-mins mins :min-1d-bars (max 1 (- mins 573)) :tz-off tz-off
                :is-cn nil :is-hk t :is-us nil :is-reg t))
         ((< hhmm 1300)
          (list :phase 'lunch-break :exp-ymd exp-ymd :today-ymd today-ymd
                :eff-mins 720 :min-1d-bars 145 :tz-off tz-off
                :is-cn nil :is-hk t :is-us nil :is-reg t))
         (t
          (let ((pm (min 960 mins)))
            (list :phase 'trading-pm :exp-ymd exp-ymd :today-ymd today-ymd
                  :eff-mins pm :min-1d-bars (max 146 (+ 145 (- pm 780))) :tz-off tz-off
                  :is-cn nil :is-hk t :is-us nil :is-reg t)))))
       (us-p
        (if (or holiday-or-wknd-p (< hhmm 930) (>= hhmm 1605))
            (list :phase 'closed :exp-ymd exp-ymd :today-ymd today-ymd
                  :eff-mins 960 :min-1d-bars 380 :tz-off tz-off
                  :is-cn nil :is-hk nil :is-us t :is-reg t)
          (let ((um (min 960 mins)))
            (list :phase 'trading :exp-ymd exp-ymd :today-ymd today-ymd
                  :eff-mins um :min-1d-bars (max 1 (- um 575)) :tz-off tz-off
                  :is-cn nil :is-hk nil :is-us t :is-reg t))))
       (t
        (let ((open-p (and (not (= dow 0)) (not (= dow 6)))))
          (list :phase (if open-p 'trading 'closed)
                :exp-ymd exp-ymd :today-ymd today-ymd
                :eff-mins mins :min-1d-bars 1 :tz-off tz-off
                :is-cn nil :is-hk nil :is-us nil :is-reg reg-p)))))))

(defun egaf-market-api--trading-min-gap (clk from-mins to-mins)
  "Compute active trading minutes between FROM-MINS and TO-MINS under CLK."
  (cond
   ((or (not (numberp from-mins)) (not (numberp to-mins))) 9999)
   ((<= to-mins from-mins) 0)
   ((and (plist-get clk :is-cn) (<= from-mins 690) (>= to-mins 780))
    (+ (- 690 from-mins) (- to-mins 780)))
   ((and (plist-get clk :is-hk) (<= from-mins 720) (>= to-mins 780))
    (+ (- 720 from-mins) (- to-mins 780)))
   (t (- to-mins from-mins))))

(defun egaf-market-api--merge-fresh-quote (base-q fresh-q)
  "Overlay live price/OHLCV fields from FRESH-Q onto BASE-Q without dropping meta."
  (cond
   ((null fresh-q) base-q)
   ((null base-q) (copy-sequence fresh-q))
   ((not (numberp (plist-get fresh-q :last))) base-q)
   (t
    (let ((out (copy-sequence base-q)))
      (dolist (k '(:name :market :decimals :last :prev_close :open :high :low
                   :change :change_pct :speed_pct :volume :amount :avg_price
                   :turnover_pct :amplitude_pct :vol_ratio :main_inflow
                   :pe_ttm :pe_dyn :pb :roe :float_cap :total_cap :mcap_yi
                   :industry :trade_date :time))
        (let ((v (plist-get fresh-q k)))
          (when (and v
                     (not (and (eq k :name)
                               (equal v (plist-get fresh-q :symbol))))
                     (not (and (eq k :industry)
                               (member v '("" "—" "CN" "HK" "US")))))
            (setq out (plist-put out k v)))))
      out))))

(defun egaf-market-api--validate-and-patch-kline (app symbol period kl-plist cached-ts &optional live-quote)
  "Validate KL-PLIST against current exchange clock and patch tip with LIVE-QUOTE.
Returns an isolated current `kline' plist ready for `< 1 ms' display, or nil
when BARS lags behind the exchange clock (enforcing First-Frame Truth)."
  (when (and (consp kl-plist)
             (equal (plist-get kl-plist :symbol) symbol)
             (equal (plist-get kl-plist :period) period)
             (consp (plist-get kl-plist :bars)))
    (if (or (eq egfx-default-backend 'mock)
            (let ((c (and app (egaf-live-p app) (egaf-untracked (egaf-get app :client)))))
              (and c (egaf-market-client-mock-p c))))
        (copy-sequence kl-plist)
      (let* ((clk (egaf-market-api--session-clock symbol app live-quote))
             (phase (plist-get clk :phase))
             (exp-ymd (plist-get clk :exp-ymd))
             (eff-mins (plist-get clk :eff-mins))
             (is-cn (plist-get clk :is-cn))
             (is-hk (plist-get clk :is-hk))
             (is-reg (plist-get clk :is-reg))
             (bars (plist-get kl-plist :bars))
             (bar-cnt (length bars))
             (first-b (car bars))
             (last-b (car (last bars)))
             (first-ft (or (plist-get first-b :full_time) (plist-get first-b :day) ""))
             (last-ft (or (plist-get last-b :full_time) (plist-get last-b :day) ""))
             (last-ymd (and (>= (length last-ft) 10)
                            (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}" last-ft)
                            (substring last-ft 0 10)))
             (first-hm (and (>= (length first-ft) 5)
                            (string-match "\\([0-9]\\{2\\}:[0-9]\\{2\\}\\)\\'" first-ft)
                            (match-string 1 first-ft)))
             (last-mins (and (string-match "\\([0-9]\\{2\\}\\):\\([0-9]\\{2\\}\\)\\'" last-ft)
                             (+ (* 60 (string-to-number (match-string 1 last-ft)))
                                (string-to-number (match-string 2 last-ft)))))
             (age-s (if (and (numberp cached-ts) (> cached-ts 0))
                        (max 0.0 (- (float-time) (float cached-ts)))
                      1e9))
             (q-td (let ((td (plist-get live-quote :trade_date)))
                     (and (stringp td) (>= (length td) 10) (substring td 0 10))))
             (q-px (plist-get live-quote :last))
             (q-op (plist-get live-quote :open))
             (has-today-q (and (numberp q-px) (> q-px 0)
                               (equal q-td exp-ymd)
                               (or (not is-cn) (and (numberp q-op) (> q-op 0)))))
             (exh-p (not (null (plist-get kl-plist :exhausted))))
             (ind-cfg (if (and app (egaf-live-p app))
                          (egaf-market-api-indicator-cfg app)
                        (plist-get (cdr (car egaf-market-api-indicator-presets)) :cfg)))
             (want-auc (and app (egaf-live-p app)
                            (egaf-market-api-want-auction-p app symbol period)))
             (ok-p nil)
             (next-bars bars))
        (cond
         ((equal period "1d")
          (when (equal (plist-get kl-plist :mode) "intraday")
            (if is-reg
                (let ((head-ok (if (and want-auc is-cn)
                                   (and first-hm (not (string< first-hm "09:15"))
                                        (string< first-hm "09:30"))
                                 (and first-hm (not (string< first-hm "09:15"))
                                      (not (string< "09:31" first-hm)))))
                      (hk-half-p (and is-hk (eq phase 'closed)
                                      last-mins (>= last-mins 718) (<= last-mins 725)
                                      (>= bar-cnt 145))))
                  (when (and head-ok
                             (equal last-ymd exp-ymd)
                             (numberp last-mins)
                             (or hk-half-p
                                 (and (or (not is-cn)
                                          (>= bar-cnt (plist-get clk :min-1d-bars)))
                                      (or (not (and (not is-cn) (eq phase 'closed)))
                                          (>= bar-cnt (plist-get clk :min-1d-bars)))
                                      (<= (egaf-market-api--trading-min-gap clk last-mins eff-mins)
                                          (if (eq phase 'closed) 2 1)))))
                    (setq ok-p t)
                    (when (and has-today-q (memq phase '(trading-am trading-pm trading)))
                      (let ((patched-tail (copy-sequence last-b)))
                        (setq patched-tail (plist-put patched-tail :close q-px)
                              patched-tail (plist-put patched-tail :high
                                                      (max (float (or (plist-get last-b :high) q-px))
                                                           (float q-px)))
                              patched-tail (plist-put patched-tail :low
                                                      (min (float (or (plist-get last-b :low) q-px))
                                                           (float q-px)))
                              next-bars (append (butlast bars) (list patched-tail)))))))
              (setq ok-p (if (eq phase 'closed)
                             (and last-ymd (not (string< last-ymd exp-ymd)))
                           (< age-s 10.0))))))
         ((equal period "5d")
          (when (and (equal (plist-get kl-plist :mode) "intraday")
                     (>= bar-cnt 400))
            (if is-reg
                (setq ok-p (and (equal last-ymd exp-ymd)
                                (numberp last-mins)
                                (or (not (eq phase 'closed)) (>= bar-cnt 500))
                                (<= (egaf-market-api--trading-min-gap clk last-mins eff-mins) 2)))
              (setq ok-p (if (eq phase 'closed)
                             (and last-ymd (not (string< last-ymd exp-ymd)))
                           (< age-s 15.0))))))
         ((member period '("1m" "5m" "15m" "30m" "60m"))
          (when (or exh-p (>= bar-cnt 60))
            (let ((step (max 1 (string-to-number period))))
              (if is-reg
                  (when (and (equal last-ymd exp-ymd)
                             (numberp last-mins)
                             (<= (egaf-market-api--trading-min-gap clk last-mins eff-mins) step))
                    (setq ok-p t)
                    (when (and has-today-q (memq phase '(trading-am trading-pm trading)))
                      (let ((pt (copy-sequence last-b)))
                        (setq pt (plist-put pt :close q-px)
                              pt (plist-put pt :high (max (float (or (plist-get last-b :high) q-px))
                                                          (float q-px)))
                              pt (plist-put pt :low (min (float (or (plist-get last-b :low) q-px))
                                                         (float q-px)))
                              next-bars (egaf-market-api--enrich-local-bars
                                         (append (butlast bars) (list pt)) ind-cfg)))))
                (setq ok-p (if (eq phase 'closed)
                               (and last-ymd (not (string< last-ymd exp-ymd)))
                             (< age-s (if (= step 1) 15.0 30.0))))))))
         ((equal period "1D")
          (when (and last-ymd (or exh-p (>= bar-cnt 60)))
            (cond
             ((eq phase 'closed)
              (setq ok-p (not (string< last-ymd exp-ymd))))
             ((equal last-ymd exp-ymd)
              (cond
               (has-today-q
                (let ((pt (copy-sequence last-b)))
                  (when (and (numberp q-op) (> q-op 0))
                    (setq pt (plist-put pt :open q-op)))
                  (setq pt (plist-put pt :close q-px)
                        pt (plist-put pt :high (max (float (or (plist-get last-b :high) q-px))
                                                    (float (or (plist-get live-quote :high) q-px))
                                                    (float q-px)))
                        pt (plist-put pt :low (min (float (or (plist-get last-b :low) q-px))
                                                   (float (or (plist-get live-quote :low) q-px))
                                                   (float q-px))))
                  (when (numberp (plist-get live-quote :volume))
                    (setq pt (plist-put pt :volume (max (float (or (plist-get last-b :volume) 0))
                                                        (float (plist-get live-quote :volume))))))
                  (when (numberp (plist-get live-quote :amount))
                    (setq pt (plist-put pt :amount (max (float (or (plist-get last-b :amount) 0))
                                                        (float (plist-get live-quote :amount))))))
                  (setq next-bars (egaf-market-api--enrich-local-bars
                                   (append (butlast bars) (list pt)) ind-cfg)
                        ok-p t)))
               ((and (eq phase 'lunch-break) (numberp cached-ts) (> cached-ts 0))
                (let* ((udec (decode-time (seconds-to-time cached-ts) (plist-get clk :tz-off)))
                       (uymd (format "%04d-%02d-%02d" (nth 5 udec) (nth 4 udec) (nth 3 udec)))
                       (uhm (+ (* 100 (nth 2 udec)) (nth 1 udec))))
                  (setq ok-p (and (equal uymd exp-ymd) (>= uhm 1130)))))
               ((< age-s 45.0)
                (setq ok-p t))))
             ((and has-today-q
                   (numberp q-op) (> q-op 0)
                   (string< last-ymd exp-ymd)
                   (<= (egaf-market-api--count-weekdays-between last-ymd exp-ymd) 1))
              (let ((nb (list :day exp-ymd
                              :full_time exp-ymd
                              :open q-op
                              :high (max (float q-op)
                                         (float (or (plist-get live-quote :high) q-px))
                                         (float q-px))
                              :low (min (float q-op)
                                        (float (or (plist-get live-quote :low) q-px))
                                        (float q-px))
                              :close q-px
                              :volume (or (plist-get live-quote :volume) 0)
                              :amount (or (plist-get live-quote :amount) 0))))
                (setq next-bars (egaf-market-api--enrich-local-bars
                                 (append (if (>= bar-cnt 360) (cdr bars) bars) (list nb))
                                 ind-cfg)
                      ok-p t))))))
         ((member period '("1W" "1M" "1Q" "1Y"))
          (let ((min-n (cond ((equal period "1Y") 3)
                             ((equal period "1Q") 12)
                             (t 40)))
                (slen (if (equal period "1Y") 4 7)))
            (when (and last-ymd (or exh-p (>= bar-cnt min-n)))
              (cond
               ((eq phase 'closed)
                (setq ok-p (or (not (string< last-ymd exp-ymd))
                               (and (>= (length last-ymd) slen)
                                    (not (string< (substring last-ymd 0 slen)
                                                  (substring exp-ymd 0 slen)))
                                    (numberp cached-ts) (> cached-ts 0)
                                    (let ((ud (decode-time (seconds-to-time cached-ts)
                                                           (plist-get clk :tz-off))))
                                      (not (string< (format "%04d-%02d-%02d"
                                                            (nth 5 ud) (nth 4 ud) (nth 3 ud))
                                                    exp-ymd)))))))
               ((or (and (not (string< last-ymd exp-ymd)) (or has-today-q (< age-s 90.0)))
                    (and has-today-q
                         (<= (egaf-market-api--count-weekdays-between last-ymd exp-ymd) 1)))
                (when (and has-today-q
                           (>= (length last-ymd) slen)
                           (equal (substring last-ymd 0 slen) (substring exp-ymd 0 slen)))
                  (let ((pt (copy-sequence last-b)))
                    (setq pt (plist-put pt :close q-px)
                          pt (plist-put pt :high (max (float (or (plist-get last-b :high) q-px))
                                                      (float (or (plist-get live-quote :high) q-px))
                                                      (float q-px)))
                          pt (plist-put pt :low (min (float (or (plist-get last-b :low) q-px))
                                                     (float (or (plist-get live-quote :low) q-px))
                                                     (float q-px)))
                          next-bars (egaf-market-api--enrich-local-bars
                                     (append (butlast bars) (list pt)) ind-cfg))))
                (setq ok-p t)))))))
        (when ok-p
          (let ((out (copy-sequence kl-plist)))
            (setq out (plist-put out :bars next-bars))
            (when live-quote
              (setq out (plist-put out :quote
                                   (egaf-market-api--merge-fresh-quote
                                    (plist-get out :quote) live-quote))))
            out))))))

(defun egaf-market-api--strip-stale-session-f5 (symbol f5-pl &optional strip-live-book-p)
  "Strip stale session fields from F5-PL while preserving Tier-2/3 reference data.
When `F5-PL' belongs to an earlier trade date, strips all single-day session
fields (`asks/bids/ticks', today's 4-tier capital flow, `outer_vol/inner_vol',
`limit_up/limit_down') while preserving multi-day share capital, valuation,
stage returns, and board tags.  When same-day and STRIP-LIVE-BOOK-P is non-nil
(`> 8s' old during active trading), strips only >8s-old `asks/bids/ticks' while
keeping today's capital flow, stage returns, and share structure visible."
  (if (not (consp f5-pl))
      f5-pl
    (let* ((ls (downcase (or symbol "")))
           (cn-hk-p (or (string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" ls)
                        (string-prefix-p "hk" ls)))
           (td (plist-get f5-pl :trade_date))
           (td-ymd (and (stringp td) (>= (length td) 10) (substring td 0 10)))
           (exp-td (and cn-hk-p (egaf-market-api--latest-cn-trade-date)))
           (cross-day-p (and cn-hk-p (or (null td-ymd) (not (equal td-ymd exp-td))))))
      (cond
       (cross-day-p
        (let ((clean (copy-sequence f5-pl)))
          (dolist (k '(:asks :bids :ticks :weibi :weicha
                       :outer_vol :inner_vol :cur_lots :vol_ratio :avg_price
                       :after_vol :after_amt :entity_pct
                       :main_in :main_out :main_inflow :main_net_pct
                       :super_in :super_out :super_inflow
                       :large_in :large_out :large_inflow
                       :med_in :med_out :med_inflow
                       :small_in :small_out :small_inflow
                       :limit_up :limit_down :_full_f5))
            (setq clean (plist-put clean k nil)))
          clean))
       (strip-live-book-p
        (let ((clean (copy-sequence f5-pl)))
          (dolist (k '(:asks :bids :ticks :weibi :weicha :_full_f5))
            (setq clean (plist-put clean k nil)))
          clean))
       (t f5-pl)))))

(defun egaf-market-api--strip-stale-session-brief (symbol br-pl)
  "Preserve multi-day board/fundamental/limit-gene fields on BR-PL across days.
Strips only previous-day `:intraday_flow' and `:short_term' when `:trade_date'
differs from the active CN trading session."
  (if (not (consp br-pl))
      br-pl
    (let* ((ls (downcase (or symbol "")))
           (cn-p (string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" ls))
           (td (plist-get br-pl :trade_date))
           (td-ymd (and (stringp td) (>= (length td) 10) (substring td 0 10)))
           (exp-td (and cn-p (egaf-market-api--latest-cn-trade-date))))
      (if (and cn-p td-ymd (not (equal td-ymd exp-td)))
          (let ((clean (copy-sequence br-pl)))
            (setq clean (plist-put clean :intraday_flow nil)
                  clean (plist-put clean :short_term nil))
            clean)
        br-pl))))

(defun egaf-market-api--derive-instant-f5 (symbol quote &optional base-f5)
  "Derive `< 0.5 ms' local stage returns, entity %, and limit regime onto BASE-F5.
Combines live QUOTE with cached `1D' `qfq' bars in `market.sqlite' via C
`egaf-db' so switching to any cached stock populates `盘口必读' and `涨停雷达'
on the very first frame without waiting for network I/O."
  (let* ((ls (downcase (or symbol "")))
         (out (if (and (consp base-f5)
                       (or (null (plist-get base-f5 :symbol))
                           (equal (plist-get base-f5 :symbol) symbol)))
                  (copy-sequence base-f5)
                (list :symbol symbol)))
         (last-px (let ((v (plist-get quote :last)))
                    (and (numberp v) (> v 0.0) (float v))))
         (prev-px (egaf-market-api--quote-prev-close quote))
         (open-px (let ((v (plist-get quote :open)))
                    (and (numberp v) (> v 0.0) (float v))))
         (high-px (let ((v (plist-get quote :high)))
                    (and (numberp v) (> v 0.0) (float v))))
         (low-px (let ((v (plist-get quote :low)))
                   (and (numberp v) (> v 0.0) (float v))))
         (nm (or (plist-get quote :name)
                 (egaf-market-api-lookup-symbol-name symbol)
                 ""))
         (cn-code-p (string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" ls))
         (cn-idx-p (and cn-code-p
                        (string-match-p "\\`\\(sh000\\|sz399\\|bj899\\)" ls)))
         (cn-fund-p (and cn-code-p
                         (string-match-p "\\`\\(sh5[168]\\|sz1[56]\\)" ls)))
         (dec (if cn-fund-p 3 2)))
    (setq out (plist-put out :symbol symbol))
    ;; 1. Zero-cost derivations from live QUOTE (`实体涨幅', `振幅', `换手', `PE', `市值', `涨跌停')
    (when (and last-px open-px prev-px (> prev-px 0.0))
      (setq out (plist-put out :entity_pct
                           (/ (fround (* (/ (- last-px open-px) prev-px) 10000.0)) 100.0))))
    (when (and (null (plist-get out :amplitude_pct))
               high-px low-px prev-px (> prev-px 0.0) (>= high-px low-px))
      (setq out (plist-put out :amplitude_pct
                           (/ (fround (* (/ (- high-px low-px) prev-px) 10000.0)) 100.0))))
    (when (and (null (plist-get out :turnover_pct))
               (numberp (plist-get quote :turnover_pct)))
      (setq out (plist-put out :turnover_pct (plist-get quote :turnover_pct))))
    (when (and (null (plist-get out :pe_ttm))
               (numberp (plist-get quote :pe)))
      (setq out (plist-put out :pe_ttm (plist-get quote :pe))))
    (when (and (null (plist-get out :total_cap))
               (numberp (plist-get quote :mcap_yi))
               (> (plist-get quote :mcap_yi) 0.0))
      (setq out (plist-put out :total_cap (* (float (plist-get quote :mcap_yi)) 1e8))))
    (cond
     ((and cn-code-p (not cn-idx-p))
      (let* ((lim-r (cond ((string-prefix-p "bj" ls) 0.30)
                          ((string-match-p "\\`\\(sh68[89]\\|sz30[01]\\|sz159\\|sh588\\)" ls) 0.20)
                          ((string-match-p "ST" nm) 0.05)
                          (t 0.10)))
             (rule-s (format "±%d%%" (round (* lim-r 100.0))))
             (scale (expt 10.0 dec)))
        (when (or (null (plist-get out :limit_rule))
                  (string-empty-p (or (plist-get out :limit_rule) "")))
          (setq out (plist-put out :limit_rule rule-s)))
        (when (null (plist-get out :lot_size))
          (setq out (plist-put out :lot_size 100)))
        (when (and prev-px (> prev-px 0.0))
          (unless (and (numberp (plist-get out :limit_up)) (> (plist-get out :limit_up) 0.0))
            (setq out (plist-put out :limit_up
                                 (/ (fround (* prev-px (+ 1.0 lim-r) scale)) scale))))
          (unless (and (numberp (plist-get out :limit_down)) (> (plist-get out :limit_down) 0.0))
            (setq out (plist-put out :limit_down
                                 (/ (fround (* prev-px (- 1.0 lim-r) scale)) scale)))))))
     ((or (string-prefix-p "hk" ls) (string-prefix-p "yh_" ls))
      (when (or (null (plist-get out :limit_rule))
                (string-empty-p (or (plist-get out :limit_rule) "")))
        (setq out (plist-put out :limit_rule "无涨跌幅限制")))))
    ;; 1b. Fast O(1) relational hydration from `v_security_overview' + `security_fundamentals'
    (when-let* ((db (egaf-market-api--open-local-db)))
      (when (>= (egaf-market-api--db-schema-version db) 13)
        (when-let* ((ov-tbl (egaf-market-api--read-local-overview-map (list symbol) db))
                    (ov (gethash symbol ov-tbl)))
          (dolist (pair '((:turnover_pct  . :turnover_pct)
                          (:amplitude_pct . :amplitude_pct)
                          (:vol_ratio     . :vol_ratio)
                          (:pe_ttm        . :pe_ttm)
                          (:pe_dyn        . :pe_dyn)
                          (:pe_static     . :pe_static)
                          (:pb            . :pb)
                          (:total_cap     . :total_cap)
                          (:float_cap     . :float_cap)
                          (:industry      . :industry)
                          (:industry_code . :industry_code)
                          (:main_in       . :main_in)
                          (:main_out      . :main_out)
                          (:main_inflow   . :main_inflow)
                          (:main_net_pct  . :main_net_pct)
                          (:chg_3d        . :chg_3d)
                          (:chg_5d        . :chg_5d)
                          (:chg_10d       . :chg_10d)
                          (:chg_20d       . :chg_20d)
                          (:chg_60d       . :chg_60d)
                          (:chg_120d      . :chg_120d)
                          (:chg_1y        . :chg_1y)
                          (:chg_ytd       . :chg_ytd)
                          (:high_52w      . :high_52w)
                          (:low_52w       . :low_52w)
                          (:hist_high     . :hist_high)
                          (:hist_low      . :hist_low)))
            (when (and (null (plist-get out (car pair)))
                       (plist-get ov (cdr pair)))
              (setq out (plist-put out (car pair) (plist-get ov (cdr pair)))))))
        (when (null (plist-get out :total_shares))
          (condition-case nil
              (when-let* ((sf (car (egaf-db-query
                                    db
                                    "SELECT total_shares, float_shares
                                     FROM security_fundamentals WHERE symbol = ?"
                                    (list symbol)))))
                (when (nth 0 sf) (setq out (plist-put out :total_shares (nth 0 sf))))
                (when (nth 1 sf) (setq out (plist-put out :float_shares (nth 1 sf)))))
            (error nil)))))
    ;; 2. Sub-0.4ms local C `egaf-db' `ohlcv_bars' (`1D' `qfq') stage returns & extremes
    (when (or (null (plist-get out :chg_3d))
              (null (plist-get out :chg_5d))
              (null (plist-get out :chg_120d))
              (null (plist-get out :high_52w))
              (null (plist-get out :hist_high)))
      (when-let* ((db (egaf-market-api--open-local-db)))
        (condition-case nil
            (let* ((rows (egaf-db-query
                          db
                          "SELECT ts, high, low, close FROM ohlcv_bars
                           WHERE symbol = ? AND period = '1D' AND adj = 'qfq'
                           ORDER BY ts DESC LIMIT 600"
                          (list symbol)))
                   (vec (and (consp rows) (>= (length rows) 4) (vconcat rows)))
                   (n (if vec (length vec) 0)))
              (when (>= n 4)
                (let* ((r0 (aref vec 0))
                       (c0 (or last-px (nth 3 r0)))
                       (cur-yr (substring (or (nth 0 r0) "2026") 0 4))
                       (ret-at
                        (lambda (back)
                          (when (and (numberp c0) (> c0 0.0) (< back n))
                            (let ((ref (nth 3 (aref vec back))))
                              (when (and (numberp ref) (> ref 0.0))
                                (/ (fround (* (/ (- (float c0) (float ref)) (float ref))
                                              10000.0))
                                   100.0))))))
                       (h-all (or last-px -1e18))
                       (l-all (if (and last-px (> last-px 0)) last-px 1e18))
                       (h-52 (or last-px -1e18))
                       (l-52 (if (and last-px (> last-px 0)) last-px 1e18))
                       (ytd-ref nil))
                  (dotimes (i n)
                    (let* ((row (aref vec i))
                           (ts (or (nth 0 row) ""))
                           (hi (nth 1 row))
                           (lo (nth 2 row))
                           (cl (nth 3 row)))
                      (when (and (numberp hi) (> hi 0.0))
                        (setq h-all (max h-all (float hi)))
                        (when (< i 252) (setq h-52 (max h-52 (float hi)))))
                      (when (and (numberp lo) (> lo 0.0))
                        (setq l-all (min l-all (float lo)))
                        (when (< i 252) (setq l-52 (min l-52 (float lo)))))
                      (when (and (null ytd-ref)
                                 (>= (length ts) 4)
                                 (string< (substring ts 0 4) cur-yr)
                                 (numberp cl) (> cl 0.0))
                        (setq ytd-ref (float cl)))))
                  (dolist (spec `((:chg_3d   . 3)
                                  (:chg_5d   . 5)
                                  (:chg_10d  . 10)
                                  (:chg_20d  . 20)
                                  (:chg_60d  . 60)
                                  (:chg_120d . 120)
                                  (:chg_1y   . ,(min (1- n) 250))))
                    (when (null (plist-get out (car spec)))
                      (when-let* ((rv (funcall ret-at (cdr spec))))
                        (setq out (plist-put out (car spec) rv)))))
                  (when (and (null (plist-get out :chg_ytd))
                             ytd-ref (numberp c0) (> c0 0.0))
                    (setq out (plist-put out :chg_ytd
                                         (/ (fround (* (/ (- (float c0) ytd-ref) ytd-ref)
                                                       10000.0))
                                            100.0))))
                  (when (and (null (plist-get out :high_52w)) (> h-52 0.0))
                    (setq out (plist-put out :high_52w h-52)))
                  (when (and (null (plist-get out :low_52w)) (< l-52 1e17))
                    (setq out (plist-put out :low_52w l-52)))
                  (when (and (null (plist-get out :hist_high)) (> h-all 0.0))
                    (setq out (plist-put out :hist_high h-all)))
                  (when (and (null (plist-get out :hist_low)) (< l-all 1e17))
                    (setq out (plist-put out :hist_low l-all))))))
          (error nil))))
    out))

(defun egaf-market-api--latest-cn-settled-p (trade-date updated-ms)
  "Return non-nil when single-slot intraday cache matches latest settled CN day."
  (let* ((now-cst (decode-time (current-time) (* 8 3600)))
         (dow (nth 6 now-cst))
         (hhmm (+ (* 100 (nth 2 now-cst)) (nth 1 now-cst)))
         (closed-p (or (= dow 0) (= dow 6) (< hhmm 915) (>= hhmm 1508)))
         (expected-td (egaf-market-api--latest-cn-trade-date))
         (td (and (stringp trade-date) (>= (length trade-date) 10)
                  (substring trade-date 0 10))))
    (and closed-p
         (equal td expected-td)
         (egaf-market-api--cn-post-close-p td updated-ms))))

(defun egaf-market-api--cn-post-close-p (&optional trade-date updated-ms)
  "Return non-nil when CN session is closed and TRADE-DATE/UPDATED-MS settled."
  (let* ((now-cst (decode-time (current-time) (* 8 3600)))
         (dow (nth 6 now-cst))
         (hhmm (+ (* 100 (nth 2 now-cst)) (nth 1 now-cst)))
         (today-ymd (format "%04d-%02d-%02d"
                            (nth 5 now-cst) (nth 4 now-cst) (nth 3 now-cst)))
         (holiday-p (egaf-market-api--cn-holiday-ymd-p today-ymd))
         (td (and (stringp trade-date) (>= (length trade-date) 10)
                  (substring trade-date 0 10)))
         (upd-cst (and (numberp updated-ms) (> updated-ms 0)
                       (decode-time (seconds-to-time (/ (float updated-ms) 1000.0))
                                    (* 8 3600))))
         (upd-ymd (and upd-cst
                       (format "%04d-%02d-%02d"
                               (nth 5 upd-cst) (nth 4 upd-cst) (nth 3 upd-cst))))
         (upd-hhmm (and upd-cst (+ (* 100 (nth 2 upd-cst)) (nth 1 upd-cst))))
         ;; Weekday statutory holiday: either known holiday calendar date or snapshot
         ;; updated today after 09:25 CST whose exchange `trade_date' is earlier.
         (holiday-settled-p (or holiday-p
                                (and td upd-ymd
                                     (string< td today-ymd)
                                     (equal upd-ymd today-ymd)
                                     (>= hhmm 925)
                                     (>= upd-hhmm 925))))
         (closed-p (or (= dow 0) (= dow 6) (< hhmm 915) (>= hhmm 1508)
                       holiday-settled-p)))
    (and closed-p
         (if td
             (cond
              ((string< td today-ymd)
               (if upd-cst
                   (or (string< td upd-ymd)
                       (and (equal td upd-ymd) (>= upd-hhmm 1502)))
                 t))
              ((and (equal td today-ymd) (>= hhmm 1508))
               (if upd-cst
                   (and (equal td upd-ymd) (>= upd-hhmm 1502))
                 t))
              (t nil))
           (if upd-cst
               (or (and (equal upd-ymd today-ymd) (>= upd-hhmm 1502))
                   (and (< hhmm 915) (< (- (float-time) (/ (float updated-ms) 1000.0)) 54000.0))
                   (and (or (= dow 0) (= dow 6))
                        (< (- (float-time) (/ (float updated-ms) 1000.0)) 259200.0)))
             t)))))

(defun egaf-market-api--read-local-dataset (cache-key &optional fresh-spec)
  "Read CACHE-KEY from SQLite `dataset_cache' in `< 0.5 ms' via C `egaf-db'.
Returns `(FRESH-P . PAYLOAD)' or nil.  FRESH-SPEC may be a numeric TTL in
seconds, `'cn-settled', or nil."
  (when (and (stringp cache-key) (not (string-empty-p cache-key)))
    (when-let* ((db (egaf-market-api--open-local-db)))
      (condition-case nil
          (when-let* ((row (car (egaf-db-query
                                 db
                                 "SELECT trade_date, immutable, updated_at, payload_json
                                  FROM dataset_cache WHERE cache_key = ?"
                                 (list cache-key))))
                      (json-str (nth 3 row))
                      (payload (and (stringp json-str)
                                    (not (string-empty-p json-str))
                                    (egaf-market-api--json-to-lisp json-str))))
            (let* ((td (or (nth 0 row) ""))
                   (imm-p (eql (nth 1 row) 1))
                   (upd-ms (or (nth 2 row) 0))
                   (age-s (if (> upd-ms 0)
                              (- (float-time) (/ (float upd-ms) 1000.0))
                            1e9))
                   (fresh-p
                    (cond
                     (imm-p t)
                     ((numberp fresh-spec) (< age-s (float fresh-spec)))
                     ((eq fresh-spec 'latest-cn-settled)
                      (or (< age-s 8.0)
                          (egaf-market-api--latest-cn-settled-p td upd-ms)))
                     ((eq fresh-spec 'cn-settled)
                      (or (< age-s 8.0)
                          (egaf-market-api--cn-post-close-p td upd-ms)))
                     (t nil))))
              (cons fresh-p payload)))
        (error nil)))))

(defun egaf-market-api--sanitize-cn-ticks (symbol ticks &optional compact-p)
  "Sanitize post-15:00 CN ticks for SYMBOL on TICKS.
Filters post-15:00 odd-lot closing noise on Main Board and normalizes post-15:05
fixed-price prints (`盘后定价交易') on STAR/ChiNext (`688'/`300') to neutral `'N'."
  (if (not (consp ticks))
      ticks
    (let ((ls (downcase (or symbol ""))))
      (if (or (not (string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" ls))
              (string-match-p "\\`\\(sh000\\|sz399\\|bj899\\)" ls))
          ticks
        (let ((has-after-p (string-match-p "\\`\\(sh68[89]\\|sz30\\)" ls))
              (reg nil)
              (after nil))
          (dolist (tk ticks)
            (let ((tm (string-trim (or (plist-get tk :time) ""))))
              (when (not (string-empty-p tm))
                (if (string< "15:00:59" tm)
                    (when (and has-after-p (not (string< tm "15:05:00")))
                      (let ((clean (copy-sequence tk)))
                        (setq clean (plist-put clean :dir "N")
                              clean (plist-put clean :after_hours t))
                        (push clean after)))
                  (push tk reg)))))
          (setq reg (nreverse reg)
                after (nreverse after))
          (let ((newest-first-p
                 (and (>= (length ticks) 2)
                      (string< (or (plist-get (car (last ticks)) :time) "")
                               (or (plist-get (car ticks) :time) "")))))
            (cond
             ((null after) reg)
             ((and compact-p (consp reg))
              (if newest-first-p
                  (append (seq-take after 3) reg)
                (append reg (last after 3))))
             (newest-first-p (append after reg))
             (t (append reg after)))))))))

(defun egaf-market-api--read-local-orderbook (symbol)
  "Read cached 5-level orderbook & F5 metadata for SYMBOL via C `egaf-db'.
Queries relational `intraday_orderbooks' + `v_security_overview' (`v13+'),
falling back to `dataset_cache' (`f5:SYMBOL')."
  (when (and (stringp symbol) (not (string-empty-p symbol)))
    (or (when-let* ((db (egaf-market-api--open-local-db)))
          (when (>= (egaf-market-api--db-schema-version db) 13)
            (condition-case nil
                (when-let* ((row (car (egaf-db-query
                                       db
                                       "SELECT trade_date, prev_close, last,
                                               limit_up, limit_down, asks_json, bids_json,
                                               ticks_json, updated_at
                                        FROM intraday_orderbooks WHERE symbol = ?
                                        ORDER BY trade_date DESC LIMIT 1"
                                       (list symbol)))))
                  (let* ((td (or (nth 0 row) ""))
                         (upd-ms (or (nth 8 row) 0))
                         (age-s (if (> upd-ms 0)
                                    (- (float-time) (/ (float upd-ms) 1000.0))
                                  1e9))
                         (asks (and (stringp (nth 5 row))
                                    (egaf-market-api--json-to-lisp (nth 5 row))))
                         (bids (and (stringp (nth 6 row))
                                    (egaf-market-api--json-to-lisp (nth 6 row))))
                         (raw-tks (and (stringp (nth 7 row))
                                       (egaf-market-api--json-to-lisp (nth 7 row))))
                         (tks (egaf-market-api--sanitize-cn-ticks symbol raw-tks t))
                         (ov-tbl (egaf-market-api--read-local-overview-map (list symbol) db))
                         (ov (and ov-tbl (gethash symbol ov-tbl)))
                         (fresh-p (or (< age-s 8.0)
                                      (egaf-market-api--latest-cn-settled-p td upd-ms)))
                         (base (list :symbol symbol
                                     :trade_date td
                                     :prev_close (or (nth 1 row) (plist-get ov :prev_close))
                                     :last (or (nth 2 row) (plist-get ov :last))
                                     :weibi (plist-get ov :weibi)
                                     :weicha (plist-get ov :weicha)
                                     :outer_vol (plist-get ov :outer_vol)
                                     :inner_vol (plist-get ov :inner_vol)
                                     :vol_ratio (plist-get ov :vol_ratio)
                                     :avg_price (plist-get ov :avg_price)
                                     :limit_up (nth 3 row)
                                     :limit_down (nth 4 row)
                                     :asks asks
                                     :bids bids
                                     :ticks tks
                                     :_full_f5 t)))
                    (cons fresh-p (egaf-market-api--derive-instant-f5 symbol ov base))))
              (error nil))))
        (egaf-market-api--read-local-dataset (format "f5:%s" symbol) 'latest-cn-settled))))

(defun egaf-market-api--read-local-f9 (symbol)
  "Read cached F9 fundamentals for SYMBOL from relational tables or `f9_cache'."
  (when (and (stringp symbol) (not (string-empty-p symbol)))
    (or (when-let* ((db (egaf-market-api--open-local-db)))
          (when (>= (egaf-market-api--db-schema-version db) 13)
            (condition-case nil
                (when-let* ((srow (car (egaf-db-query
                                        db
                                        "SELECT code, name, market, list_date, industry_name,
                                                industry_code, region, chairman, employees,
                                                website, main_business, intro
                                         FROM securities WHERE symbol = ?"
                                        (list symbol))))
                            (frow (car (egaf-db-query
                                        db
                                        "SELECT report_date, pe_ttm, pe_dyn, pe_static, pb, ps_ttm,
                                                div_yield, roe, gross_margin,
                                                net_margin, debt_ratio, total_shares,
                                                float_shares, total_cap, float_cap,
                                                pe_p20, pe_median, pe_p80, pe_percentile,
                                                pb_p20, pb_median, pb_p80, pb_percentile,
                                                updated_at
                                         FROM security_fundamentals WHERE symbol = ?"
                                        (list symbol))))
                            (fin-rows (egaf-db-query
                                       db
                                       "SELECT report_date, period_label, eps, bps, roe,
                                               revenue_yi, revenue_yoy, profit_yi, profit_yoy,
                                               gross_margin, net_margin, debt_ratio, ocf_yi
                                        FROM security_financial_reports
                                        WHERE symbol = ? ORDER BY report_period DESC LIMIT 12"
                                       (list symbol)))
                            ((consp fin-rows)))
                  (let* ((ov-tbl (egaf-market-api--read-local-overview-map (list symbol) db))
                         (q (or (and ov-tbl (gethash symbol ov-tbl))
                                (list :symbol symbol :name (nth 1 srow) :market (nth 2 srow))))
                         (h-rows (egaf-db-query
                                  db
                                  "SELECT rank, holder_name, holder_type, hold_shares, hold_pct, change_label
                                   FROM security_holders
                                   WHERE symbol = ? ORDER BY report_date DESC, rank ASC LIMIT 10"
                                  (list symbol)))
                         (d-rows (egaf-db-query
                                  db
                                  "SELECT ex_date, plan_text, status, cash_per_10
                                   FROM security_dividends
                                   WHERE symbol = ? ORDER BY plan_date DESC LIMIT 10"
                                  (list symbol)))
                         (b-rows (egaf-db-query
                                  db
                                  "SELECT board_code, board_name, board_kind, board_change_pct
                                   FROM v_security_boards WHERE symbol = ?"
                                  (list symbol)))
                         (fl-rows (egaf-db-query
                                   db
                                   "SELECT kind, id, published_at, title, summary, source, institution, rating, url
                                    FROM security_filings
                                    WHERE symbol = ? ORDER BY published_at DESC LIMIT 36"
                                   (list symbol)))
                         (vband (list :pe_p20 (nth 15 frow)
                                      :pe_median (nth 16 frow)
                                      :pe_p80 (nth 17 frow)
                                      :pe_percentile (nth 18 frow)
                                      :pb_p20 (nth 19 frow)
                                      :pb_median (nth 20 frow)
                                      :pb_p80 (nth 21 frow)
                                      :pb_percentile (nth 22 frow)))
                         (upd-ms (or (nth 23 frow) 0))
                         (age-s (if (> upd-ms 0)
                                    (- (float-time) (/ (float upd-ms) 1000.0))
                                  1e9))
                         (fresh-p (or (< age-s 120.0)
                                      (egaf-market-api--cn-post-close-p "" upd-ms)))
                         (news nil) (anns nil) (reps nil))
                    (dolist (fl fl-rows)
                      (pcase (nth 0 fl)
                        ((or "ann" "announcement")
                         (push (list :code (nth 1 fl) :date (nth 2 fl) :title (nth 3 fl)
                                     :column (or (nth 5 fl) "公告") :url (or (nth 8 fl) ""))
                               anns))
                        ("report"
                         (push (list :date (nth 2 fl) :title (nth 3 fl)
                                     :org (or (nth 6 fl) (nth 5 fl) "") :rating (or (nth 7 fl) "")
                                     :url (or (nth 8 fl) ""))
                               reps))
                        (_
                         (push (list :time (nth 2 fl) :title (nth 3 fl)
                                     :summary (or (nth 4 fl) "") :source (or (nth 5 fl) "")
                                     :url (or (nth 8 fl) ""))
                               news))))
                    (cons
                     fresh-p
                     (list :schema 4
                           :symbol symbol
                           :name (or (nth 1 srow) symbol)
                           :market (or (nth 2 srow) "CN")
                           :quote q
                           :profile (list :name (nth 1 srow)
                                          :code (nth 0 srow)
                                          :list_date (or (nth 3 srow) "")
                                          :industry (or (nth 4 srow) "")
                                          :industry_code (or (nth 5 srow) "")
                                          :region (or (nth 6 srow) "")
                                          :chairman (or (nth 7 srow) "")
                                          :employees (nth 8 srow)
                                          :website (or (nth 9 srow) "")
                                          :main_business (or (nth 10 srow) "")
                                          :intro (or (nth 11 srow) ""))
                           :valuation (append
                                       (list :pe_ttm (nth 1 frow)
                                             :pe_dyn (nth 2 frow)
                                             :pe_static (nth 3 frow)
                                             :pb (nth 4 frow)
                                             :ps_ttm (nth 5 frow)
                                             :dividend_yield_pct (nth 6 frow)
                                             :roe (nth 7 frow)
                                             :gross_margin (nth 8 frow)
                                             :net_margin (nth 9 frow)
                                             :debt_ratio (nth 10 frow)
                                             :total_shares (nth 11 frow)
                                             :float_shares (nth 12 frow)
                                             :total_mcap (nth 13 frow)
                                             :float_mcap (nth 14 frow))
                                       vband)
                           :financials
                           (mapcar (lambda (fr)
                                     (list :report_date (nth 0 fr)
                                           :period (or (nth 1 fr) (nth 0 fr))
                                           :eps (nth 2 fr)
                                           :bps (nth 3 fr)
                                           :roe (nth 4 fr)
                                           :revenue (nth 5 fr)
                                           :revenue_yoy (nth 6 fr)
                                           :profit (nth 7 fr)
                                           :profit_yoy (nth 8 fr)
                                           :gross_margin (nth 9 fr)
                                           :net_margin (nth 10 fr)
                                           :debt_ratio (nth 11 fr)
                                           :ocf (nth 12 fr)))
                                   fin-rows)
                           :holders
                           (mapcar (lambda (hr)
                                     (list :rank (nth 0 hr)
                                           :name (nth 1 hr)
                                           :type (or (nth 2 hr) "")
                                           :shares (nth 3 hr)
                                           :pct (nth 4 hr)
                                           :change (or (nth 5 hr) "")))
                                   h-rows)
                           :dividends
                           (mapcar (lambda (dr)
                                     (list :ex_date (nth 0 dr)
                                           :plan (nth 1 dr)
                                           :progress (or (nth 2 dr) "")
                                           :cash_per_10 (nth 3 dr)))
                                   d-rows)
                           :boards
                           (mapcar (lambda (br)
                                     (list :code (nth 0 br)
                                           :name (nth 1 br)
                                           :kind (nth 2 br)
                                           :change_pct (nth 3 br)))
                                   b-rows)
                           :news (nreverse news)
                           :announcements (nreverse anns)
                           :reports (nreverse reps)))))
              (error nil))))
        (egaf-market-api--read-local-dataset (format "f9:%s" symbol) 120.0)
        (when-let* ((db (egaf-market-api--open-local-db)))
          (condition-case nil
              (when-let* ((row (car (egaf-db-query
                                     db
                                     "SELECT updated_at, data_json FROM f9_cache WHERE symbol = ?"
                                     (list symbol))))
                          (json-str (nth 1 row))
                          (payload (and (stringp json-str)
                                        (egaf-market-api--json-to-lisp json-str))))
                (let* ((upd-ms (or (nth 0 row) 0))
                       (age-s (if (> upd-ms 0)
                                  (- (float-time) (/ (float upd-ms) 1000.0))
                                1e9))
                       (fresh-p (or (< age-s 120.0)
                                    (egaf-market-api--cn-post-close-p "" upd-ms))))
                  (cons fresh-p payload)))
            (error nil))))))

(defun egaf-market-api--search-local-securities (query &optional limit wl-set)
  "Search relational `v_security_overview' in `< 0.5 ms' via C `egaf-db'.
Matches code, symbol, Pinyin initials, Chinese name, and industry."
  (let ((q (string-trim (or query ""))))
    (when (not (string-empty-p q))
      (when-let* ((db (egaf-market-api--open-local-db)))
        (when (>= (egaf-market-api--db-schema-version db) 13)
          (condition-case nil
              (let* ((lq (downcase q))
                     (lim (max 6 (min 40 (or limit 20))))
                     (like-prefix (concat lq "%"))
                     (like-any (concat "%" q "%"))
                     (like-low-any (concat "%" lq "%"))
                     (ascii-p (string-match-p "\\`[a-z0-9]+\\'" lq))
                     (glob-prefix (concat lq "*"))
                     (rows
                      (if ascii-p
                          (or (egaf-db-query
                               db
                               (format
                                "WITH hit AS (
                                   SELECT symbol, code, name, pinyin, market, asset_type, decimals, industry_name
                                   FROM securities
                                   WHERE code GLOB ? OR pinyin GLOB ? OR symbol GLOB ?
                                 )
                                 SELECT h.symbol, h.code, h.name, h.market, h.asset_type, h.decimals,
                                        q.last, q.change_pct, h.industry_name
                                 FROM hit h
                                 LEFT JOIN security_quotes q ON q.symbol = h.symbol
                                 LEFT JOIN security_fundamentals f ON f.symbol = h.symbol
                                 ORDER BY
                                   CASE
                                     WHEN h.code = ? OR h.symbol = ? THEN 0
                                     WHEN h.pinyin = ? OR h.code GLOB ? THEN 1
                                     ELSE 2
                                   END ASC,
                                   COALESCE(f.total_cap, 0) DESC
                                 LIMIT %d"
                                lim)
                               (list glob-prefix glob-prefix glob-prefix
                                     lq lq lq glob-prefix))
                              (egaf-db-query
                               db
                               (format
                                "WITH hit AS (
                                   SELECT symbol, code, name, pinyin, market, asset_type, decimals, industry_name
                                   FROM securities
                                   WHERE lower(symbol) LIKE ? OR lower(code) LIKE ? OR pinyin LIKE ?
                                 )
                                 SELECT h.symbol, h.code, h.name, h.market, h.asset_type, h.decimals,
                                        q.last, q.change_pct, h.industry_name
                                 FROM hit h
                                 LEFT JOIN security_quotes q ON q.symbol = h.symbol
                                 LEFT JOIN security_fundamentals f ON f.symbol = h.symbol
                                 ORDER BY COALESCE(f.total_cap, 0) DESC
                                 LIMIT %d"
                                lim)
                               (list like-low-any like-low-any like-low-any)))
                        (egaf-db-query
                         db
                         (format
                          "WITH hit AS (
                             SELECT symbol, code, name, pinyin, market, asset_type, decimals, industry_name
                             FROM securities
                             WHERE name LIKE ? OR industry_name LIKE ? OR lower(symbol) LIKE ? OR pinyin LIKE ?
                           )
                           SELECT h.symbol, h.code, h.name, h.market, h.asset_type, h.decimals,
                                  q.last, q.change_pct, h.industry_name
                           FROM hit h
                           LEFT JOIN security_quotes q ON q.symbol = h.symbol
                           LEFT JOIN security_fundamentals f ON f.symbol = h.symbol
                           ORDER BY
                             CASE
                               WHEN h.name = ? THEN 0
                               WHEN h.name LIKE ? THEN 1
                               ELSE 2
                             END ASC,
                             COALESCE(f.total_cap, 0) DESC
                           LIMIT %d"
                          lim)
                         (list like-any like-any like-low-any like-prefix
                               q (concat q "%"))))))
                (mapcar
                 (lambda (r)
                   (let* ((sym (nth 0 r))
                          (mkt (or (nth 3 r) "CN"))
                          (atype (or (nth 4 r) "equity"))
                          (tlbl (cond ((equal atype "index") "指数")
                                      ((equal atype "etf") "ETF")
                                      ((equal mkt "HK") "港股")
                                      ((equal mkt "US") "美股")
                                      (t "A股"))))
                     (list :symbol sym
                           :code (or (nth 1 r) sym)
                           :name (or (nth 2 r) sym)
                           :market mkt
                           :decimals (nth 5 r)
                           :type_label tlbl
                           :industry (nth 8 r)
                           :last (nth 6 r)
                           :change_pct (nth 7 r)
                           :in_watchlist (and (hash-table-p wl-set)
                                              (not (null (gethash sym wl-set)))))))
                 rows))
            (error nil)))))))

(defun egaf-market-api--read-local-boards-view (kind)
  "Query relational `v_board_overview' + `market_daily_snapshots' via C `egaf-db'."
  (when-let* ((db (egaf-market-api--open-local-db)))
    (when (>= (egaf-market-api--db-schema-version db) 13)
      (condition-case nil
          (let* ((eff-k (or kind "industry"))
                 (rows (egaf-db-query
                        db
                        "SELECT board_code, name, kind, trade_date, change_pct,
                                turnover_pct, amount_yi, inflow_yi, main_net_pct,
                                up_count, down_count, flat_count,
                                leader_symbol, leader_name, leader_pct, updated_at, member_count
                         FROM v_board_overview
                         WHERE kind = ?
                         ORDER BY change_pct DESC LIMIT 120"
                        (list eff-k))))
            (when (consp rows)
              (let* ((td (or (nth 3 (car rows)) ""))
                     (upd-ms (or (nth 15 (car rows)) 0))
                     (fresh-p (or (< (- (float-time) (/ (float upd-ms) 1000.0)) 10.0)
                                  (egaf-market-api--cn-post-close-p td upd-ms)))
                     (br-row (car (egaf-db-query
                                   db
                                   "SELECT summary_json FROM market_daily_snapshots
                                    WHERE snapshot_kind = 'breadth'
                                    ORDER BY trade_date DESC LIMIT 1"
                                   nil)))
                     (breadth (and (stringp (car br-row))
                                   (ignore-errors (egaf-market-api--json-to-lisp (car br-row)))))
                     (sectors
                      (mapcar
                       (lambda (r)
                         (list :code (nth 0 r)
                               :name (nth 1 r)
                               :kind (nth 2 r)
                               :trade_date (nth 3 r)
                               :change_pct (or (nth 4 r) 0.0)
                               :turnover_pct (nth 5 r)
                               :amount_yi (nth 6 r)
                               :inflow_yi (nth 7 r)
                               :main_inflow (and (numberp (nth 7 r)) (* (float (nth 7 r)) 1e8))
                               :main_net_pct (nth 8 r)
                               :up_count (or (nth 9 r) 0)
                               :down_count (or (nth 10 r) 0)
                               :flat_count (or (nth 11 r) 0)
                               :leader_symbol (or (nth 12 r) "")
                               :leader (or (nth 13 r) "")
                               :leader_name (or (nth 13 r) "")
                               :leader_pct (or (nth 14 r) 0.0)
                               :count (or (nth 16 r) 0)))
                       rows)))
                (cons fresh-p (list :kind eff-k :sectors sectors :breadth breadth)))))
        (error nil)))))

(defun egaf-market-api--eval-local-pattern-row (preset r)
  "Evaluate `pat_*' technical pattern metrics on SQL `v_security_overview' row R."
  (let* ((close (float (or (nth 6 r) 0.0)))
         (prev-c (let ((p (nth 34 r))) (if (and (numberp p) (> p 0)) (float p) close)))
         (chg-pct (float (or (nth 8 r) 0.0)))
         (vol (max 0.0 (float (or (nth 9 r) 0.0))))
         (vma10 (let ((vm (nth 35 r))) (if (and (numberp vm) (> vm 0)) (float vm) (max 1.0 vol))))
         (vol-mult (if (> vma10 0) (/ vol vma10) 1.0))
         (ma5 (nth 36 r))
         (ma10 (nth 37 r))
         (ma20 (nth 38 r))
         (ma60 (nth 39 r))
         (ma5-prev (nth 40 r))
         (macd-h (nth 42 r))
         (hi22 (nth 43 r))
         (lo22 (nth 44 r))
         (hi35 (nth 45 r))
         (lo35 (nth 46 r))
         (hi64 (nth 47 r))
         (lo64 (nth 48 r))
         (pre-pos60 (if (and (numberp hi64) (numberp lo64) (> hi64 lo64) (> lo64 0))
                        (max 0.0 (min 100.0 (* (/ (- prev-c lo64) (- hi64 lo64)) 100.0)))
                      40.0))
         (cur-pos60 (if (and (numberp hi64) (numberp lo64) (> hi64 lo64) (> lo64 0))
                        (max 0.0 (min 100.0 (* (/ (- close lo64) (- hi64 lo64)) 100.0)))
                      40.0))
         (pdec (if (< close 3.0) 3 2))
         (rnd (lambda (v d)
                (when (numberp v)
                  (let ((m (expt 10.0 d)))
                    (/ (fround (* (float v) m)) m))))))
    (pcase preset
      ("pat_platform_breakout"
       (when (and (numberp hi35) (numberp lo35) (> hi35 lo35) (> lo35 0))
         (let* ((amp (* (/ (- hi35 lo35) (float lo35)) 100.0))
                (m20 (float (or ma20 lo35)))
                (m60 (float (or ma60 m20)))
                (broke (and (<= amp 28.0) (>= close (* hi35 0.997))
                            (>= chg-pct 1.4) (>= vol-mult 1.22) (>= m20 (* m60 0.97))))
                (near (and (not broke) (<= amp 30.0) (>= close (* hi35 0.972))
                           (>= chg-pct 0.2) (>= m20 (* m60 0.96)))))
           (when (or broke near)
             (let ((sc (round (max 52.0 (min 98.0
                                             (- (+ 58.0
                                                   (min 16.0 (* (- vol-mult 1.0) 10.0))
                                                   (min 14.0 (max 0.0 (* (- 28.0 amp) 0.6)))
                                                   (if (> close m60) 6.0 0.0))
                                                (if near 11.0 0.0)))))))
               (list :pattern_id preset
                     :pattern_matched broke
                     :pattern_label (if broke "长期平台突破" "平台上沿蓄势")
                     :score sc
                     :breakout_level (funcall rnd hi35 pdec)
                     :stop_level (funcall rnd (max lo35 (* m20 0.98)) pdec)
                     :vol_mult (funcall rnd vol-mult 2)
                     :pos_60d_pct (funcall rnd cur-pos60 1)
                     :box_amp_pct (funcall rnd amp 1)
                     :summary (format "35日平台振幅%.1f%% · %s%s"
                                      amp (if broke "突破颈线" "紧贴上沿")
                                      (format (if (= pdec 3) "%.3f" "%.2f") hi35))))))))
      ("pat_ma_convergence"
       (when (and (numberp ma5) (numberp ma10) (numberp ma20) (> ma20 0))
         (let* ((hi-ma (max ma5 ma10 ma20))
                (lo-ma (min ma5 ma10 ma20))
                (spread (* (/ (- hi-ma lo-ma) (float ma20)) 100.0))
                (p-ma5 (float (or ma5-prev ma5)))
                (m60 (float (or ma60 ma20)))
                (matched (and (<= spread 2.9) (>= close hi-ma) (>= ma5 p-ma5) (>= close (* m60 0.96))))
                (near (and (not matched) (<= spread 4.0) (>= close (* ma20 0.99)))))
           (when (or matched near)
             (let ((sc (round (max 52.0 (min 97.0
                                             (- (+ 62.0
                                                   (max 0.0 (* (- 3.2 spread) 8.0))
                                                   (min 10.0 (max 0.0 (* (- vol-mult 1.0) 7.0))))
                                                (if near 10.0 0.0)))))))
               (list :pattern_id preset
                     :pattern_matched matched
                     :pattern_label (if matched "均线多头粘合" "均线收敛待发")
                     :score sc
                     :breakout_level (funcall rnd hi-ma pdec)
                     :stop_level (funcall rnd (* lo-ma 0.975) pdec)
                     :vol_mult (funcall rnd vol-mult 2)
                     :pos_60d_pct (funcall rnd cur-pos60 1)
                     :box_amp_pct (funcall rnd spread 2)
                     :summary (format "MA5/10/20乖离仅%.2f%% · 站上多头簇%.2f" spread hi-ma)))))))
      ("pat_pullback_support"
       (when (and (numberp ma20) (> ma20 0))
         (let* ((dist (* (/ (- close ma20) (float ma20)) 100.0))
                (m5 (float (or ma5 (* close 1.02))))
                (matched (and (>= dist -1.5) (<= dist 2.8) (<= vol-mult 0.92)))
                (near (and (not matched) (>= dist -2.5) (<= dist 3.8) (<= vol-mult 1.08))))
           (when (or matched near)
             (let ((sc (round (max 52.0 (min 96.0
                                             (- (+ 64.0
                                                   (max 0.0 (* (- 1.0 vol-mult) 22.0))
                                                   (max 0.0 (* (- 2.8 (abs dist)) 4.5)))
                                                (if near 10.0 0.0)))))))
               (list :pattern_id preset
                     :pattern_matched matched
                     :pattern_label (if matched "上升缩量回踩" "趋势回踩支撑")
                     :score sc
                     :breakout_level (funcall rnd m5 pdec)
                     :stop_level (funcall rnd (* ma20 0.975) pdec)
                     :vol_mult (funcall rnd vol-mult 2)
                     :pos_60d_pct (funcall rnd cur-pos60 1)
                     :box_amp_pct (funcall rnd (abs dist) 2)
                     :summary (format "MA20多头上行 · 回踩偏离%+.1f%% · 缩量%.2fx" dist vol-mult)))))))
      (_
       (when (and (numberp hi22) (numberp lo22) (> hi22 lo22) (> lo22 0))
         (let* ((amp (* (/ (- hi22 lo22) (float lo22)) 100.0))
                (m20 (float (or ma20 lo22)))
                (broke (and (>= close (* hi22 0.996)) (>= chg-pct 1.5) (>= vol-mult 1.28) (>= close m20)))
                (near (and (not broke) (>= close (* hi22 0.965)) (>= chg-pct 0.4) (>= vol-mult 1.08) (>= close (* m20 0.985))))
                (low-ok (or (<= pre-pos60 52.0) (and (<= amp 20.0) (<= pre-pos60 62.0)))))
           (when (and low-ok (or broke near))
             (let* ((sc (round (max 50.0 (min 99.0
                                              (- (+ 56.0
                                                    (min 18.0 (max 0.0 (* (- vol-mult 1.0) 11.0)))
                                                    (min 14.0 (max 0.0 (* (- 55.0 pre-pos60) 0.34)))
                                                    (min 8.0 (max 0.0 (* (- 24.0 amp) 0.45)))
                                                    (if (and (numberp macd-h) (> macd-h 0)) 5.0 0.0))
                                                 (if near 12.0 0.0))))))
                    (stop-lv (max lo22 (min (* close 0.945) m20)))
                    (dist (* (/ (- close hi22) (float hi22)) 100.0)))
               (list :pattern_id preset
                     :pattern_matched broke
                     :pattern_label (if broke "底部放量突破" "底部蓄势临破")
                     :score sc
                     :breakout_level (funcall rnd hi22 pdec)
                     :stop_level (funcall rnd stop-lv pdec)
                     :vol_mult (funcall rnd vol-mult 2)
                     :pos_60d_pct (funcall rnd cur-pos60 1)
                     :box_amp_pct (funcall rnd amp 1)
                     :summary (if broke
                                  (format "放量%.1fx破22日箱顶%s · 60日低位%d%%"
                                          vol-mult
                                          (format (if (= pdec 3) "%.3f" "%.2f") hi22)
                                          (round pre-pos60))
                                (format "距箱顶%s差%.1f%% · 量比%.1fx蓄势"
                                        (format (if (= pdec 3) "%.3f" "%.2f") hi22)
                                        (abs dist) vol-mult)))))))))))

(defun egaf-market-api--read-local-screener (preset &optional bcode bname pct-bkt mcap pe chg turn)
  "Query local `v_security_overview' / `v_convertible_bond_overview' in `< 5 ms'."
  (when (consp preset)
    (let ((pl preset))
      (setq preset (or (plist-get pl :preset) "cn_inflow")
            bcode (plist-get pl :board_code)
            bname (plist-get pl :board_name)
            pct-bkt (plist-get pl :pct_bucket)
            mcap (plist-get pl :mcap)
            pe (plist-get pl :pe)
            chg (plist-get pl :chg)
            turn (plist-get pl :turn))))
  (when-let* ((db (egaf-market-api--open-local-db)))
    (let ((sv (egaf-market-api--db-schema-version db)))
      (when (>= sv 13)
        (condition-case nil
            (cond
             ;; 1. Convertible Bond Double-Low (`v_convertible_bond_overview' in Schema v15+)
             ((and (equal preset "cbond")
                   (string-empty-p (or bcode ""))
                   (string-empty-p (or bname "")))
              (when (>= sv 15)
                (let ((cb-rows
                       (egaf-db-query
                        db
                        "SELECT symbol, code, name, decimals, trade_date, last,
                                change_amt, change_pct, amount_yi, underlying_symbol,
                                underlying_name, underlying_change_pct, transfer_price,
                                rating, conv_value, premium_pct, double_low
                         FROM v_convertible_bond_overview
                         WHERE last > 0
                         ORDER BY
                           CASE WHEN conv_value IS NOT NULL AND last >= 75 THEN 0 ELSE 1 END ASC,
                           COALESCE(double_low, 999) ASC
                         LIMIT 80"
                        nil)))
                  (when (>= (length cb-rows) 10)
                    (let* ((exp-td (egaf-market-api--latest-cn-trade-date))
                           (max-td (cl-loop for r in cb-rows
                                            for td = (or (nth 4 r) "")
                                            when (not (string-empty-p td))
                                            collect td into tds
                                            finally return (car (sort tds #'string>))))
                           (settled-p (and (not (string-empty-p (or max-td "")))
                                           (not (string< max-td exp-td))
                                           (egaf-market-api--cn-post-close-p max-td 0)))
                           (mapped
                            (mapcar
                             (lambda (r)
                               (let* ((uname (or (nth 10 r) ""))
                                      (upct (nth 11 r))
                                      (ind (if (and (stringp uname) (not (string-empty-p uname)))
                                               (if (numberp upct)
                                                   (format "%s (%+.1f%%)" uname upct)
                                                 uname)
                                             "可转债")))
                                 (list :symbol (nth 0 r)
                                       :code (or (nth 1 r) (nth 0 r))
                                       :name (or (nth 2 r) (nth 0 r))
                                       :market "CBOND"
                                       :decimals (or (nth 3 r) 3)
                                       :trade_date (or (nth 4 r) "")
                                       :last (nth 5 r)
                                       :change (or (nth 6 r) 0)
                                       :change_pct (or (nth 7 r) 0)
                                       :amount_yi (nth 8 r)
                                       :industry ind
                                       :stock_symbol (or (nth 9 r) "")
                                       :stock_name (if (string-empty-p uname) "—" uname)
                                       :stock_chg_pct upct
                                       :transfer_price (nth 12 r)
                                       :rating (let ((rt (or (nth 13 r) "")))
                                                 (if (string-empty-p rt) "—" rt))
                                       :conv_value (nth 14 r)
                                       :premium_pct (nth 15 r)
                                       :double_low (nth 16 r)
                                       :mcap_yi (nth 14 r)
                                       :pe_ttm (nth 15 r)
                                       :pb (nth 16 r)
                                       :roe upct)))
                             cb-rows)))
                      (cons settled-p
                            (list :preset "cbond"
                                  :board_code nil
                                  :board_name nil
                                  :total (length mapped)
                                  :from_local_view t
                                  :rows mapped)))))))

             ;; 2. Technical Pattern Presets (`pat_*' on `v_security_overview' in Schema v15+)
             ((and (string-prefix-p "pat_" (or preset ""))
                   (string-empty-p (or bcode ""))
                   (string-empty-p (or bname "")))
              (when (>= sv 15)
                (let ((ready-n
                       (or (caar (egaf-db-query
                                  db
                                  "SELECT COUNT(*) FROM security_technicals
                                   WHERE bars_count >= 40 AND high_22d_prev IS NOT NULL"
                                  nil))
                           0)))
                  (when (>= ready-n 100)
                    (let ((wheres
                           (list "v.market = 'CN'" "v.asset_type = 'equity'"
                                 "NOT (v.symbol GLOB 'sh000*' OR v.symbol GLOB 'sz399*' OR v.symbol GLOB 'bj899*')"
                                 "v.last > 0"
                                 (pcase preset
                                   ("pat_platform_breakout"
                                    "v.bars_count >= 40 AND v.high_35d_prev > v.low_35d_prev AND v.low_35d_prev > 0 AND ((v.high_35d_prev - v.low_35d_prev) / v.low_35d_prev) <= 0.30 AND v.last >= v.high_35d_prev * 0.972 AND v.change_pct >= 0.2 AND COALESCE(v.ma20, v.low_35d_prev) >= COALESCE(v.ma60, v.ma20, v.low_35d_prev) * 0.96")
                                   ("pat_ma_convergence"
                                    "v.bars_count >= 40 AND v.ma5 > 0 AND v.ma10 > 0 AND v.ma20 > 0 AND ((MAX(v.ma5, v.ma10, v.ma20) - MIN(v.ma5, v.ma10, v.ma20)) / v.ma20) <= 0.040 AND v.last >= v.ma20 * 0.99")
                                   ("pat_pullback_support"
                                    "v.bars_count >= 50 AND v.ma20 > 0 AND v.ma60 > 0 AND v.ma20_prev8 > 0 AND v.ma20 > v.ma60 AND v.ma20 > v.ma20_prev8 AND ((v.last - v.ma20) / v.ma20) >= -0.025 AND ((v.last - v.ma20) / v.ma20) <= 0.038 AND v.vol_ma10 > 0 AND (COALESCE(v.volume, 0) / v.vol_ma10) <= 1.08")
                                   (_
                                    "v.bars_count >= 40 AND v.high_22d_prev > v.low_22d_prev AND v.low_22d_prev > 0 AND v.high_64d_prev > v.low_64d_prev AND v.low_64d_prev > 0 AND v.last >= v.high_22d_prev * 0.965 AND v.change_pct >= 0.4 AND v.vol_ma10 > 0 AND (COALESCE(v.volume, 0) / v.vol_ma10) >= 1.08 AND v.last >= COALESCE(v.ma20, v.low_22d_prev) * 0.985 AND ((COALESCE(v.prev_close, v.last) - v.low_64d_prev) / (v.high_64d_prev - v.low_64d_prev)) <= 0.62")))))
                      (pcase (or mcap "all")
                        ("mega"  (push "v.mcap_yi >= 1000" wheres))
                        ("large" (push "v.mcap_yi > 500" wheres))
                        ("mid"   (push "v.mcap_yi >= 100 AND v.mcap_yi <= 500" wheres))
                        ("small" (push "v.mcap_yi > 0 AND v.mcap_yi < 100" wheres)))
                      (pcase (or pe "all")
                        ((or "low" "low15") (push "v.pe_ttm > 0 AND v.pe_ttm <= 20" wheres))
                        ((or "mid" "mid30") (push "v.pe_ttm > 20 AND v.pe_ttm <= 45" wheres)))
                      (pcase (or chg "all")
                        ((or "strong" "up5") (push "v.change_pct > 3.0" wheres))
                        ("up"                (push "v.change_pct > 0" wheres))
                        ("down"              (push "v.change_pct < 0" wheres)))
                      (pcase (or turn "all")
                        ((or "hot" "hot10")   (push "v.turnover_pct > 8.0" wheres))
                        ((or "active" "act5") (push "v.turnover_pct > 3.0" wheres)))
                      (let* ((cands
                              (egaf-db-query
                               db
                               (format
                                "SELECT v.symbol, v.code, v.name, v.market, v.decimals,
                                        v.trade_date, v.last, v.change_amt, v.change_pct,
                                        v.volume, v.amount, v.turnover_pct, v.amplitude_pct,
                                        v.vol_ratio, v.pe_ttm, v.pb, v.roe, v.div_yield,
                                        v.total_cap, v.float_cap, v.mcap_yi, v.industry_name,
                                        v.main_inflow, v.main_net_pct, v.chg_5d, v.chg_20d,
                                        v.chg_60d, v.chg_ytd, v.high_52w, v.low_52w, v.dd_52w_pct,
                                        v.zt_count_1y, v.max_streak_1y, v.cur_streak,
                                        v.prev_close, v.vol_ma10, v.ma5, v.ma10, v.ma20, v.ma60,
                                        v.ma5_prev, v.ma20_prev8, v.macd_hist,
                                        v.high_22d_prev, v.low_22d_prev,
                                        v.high_35d_prev, v.low_35d_prev,
                                        v.high_64d_prev, v.low_64d_prev,
                                        v.open, v.high, v.low, v.speed_pct,
                                        v.chg_10d, v.chg_mtd, v.chg_1y, v.amp_1y_pct
                                 FROM v_security_overview v
                                 WHERE %s
                                 LIMIT 450"
                                (mapconcat #'identity (nreverse wheres) " AND "))
                               nil))
                             (strict nil)
                             (near nil))
                        (dolist (r cands)
                          (when-let* ((ev (egaf-market-api--eval-local-pattern-row preset r)))
                            (let* ((amt (nth 10 r))
                                   (flow (nth 22 r))
                                   (base (append
                                          (list :symbol (nth 0 r)
                                                :code (or (nth 1 r) (nth 0 r))
                                                :name (or (nth 2 r) (nth 0 r))
                                                :market (or (nth 3 r) "CN")
                                                :decimals (nth 4 r)
                                                :trade_date (or (nth 5 r) "")
                                                :last (nth 6 r)
                                                :change (nth 7 r)
                                                :change_pct (nth 8 r)
                                                :volume (nth 9 r)
                                                :amount amt
                                                :amount_yi (and (numberp amt) (/ (fround (/ amt 1e6)) 100.0))
                                                :turnover_pct (nth 11 r)
                                                :amplitude_pct (nth 12 r)
                                                :vol_ratio (or (nth 13 r) (plist-get ev :vol_mult))
                                                :pe (nth 14 r)
                                                :pe_ttm (nth 14 r)
                                                :pe_dyn (nth 14 r)
                                                :pb (nth 15 r)
                                                :roe (nth 16 r)
                                                :roe_pct (nth 16 r)
                                                :dividend_pct (nth 17 r)
                                                :total_cap (nth 18 r)
                                                :float_cap (nth 19 r)
                                                :mcap_yi (nth 20 r)
                                                :industry (let ((ind (or (nth 21 r) "")))
                                                            (if (string-empty-p ind) "—" ind))
                                                :main_inflow flow
                                                :inflow_wan (and (numberp flow) (round (/ flow 1e4)))
                                                :main_net_pct (nth 23 r)
                                                :chg_5d (nth 24 r)
                                                :chg_20d (nth 25 r)
                                                :chg_60d (nth 26 r)
                                                :ytd_pct (nth 27 r)
                                                :chg_ytd (nth 27 r)
                                                :dd_52w_pct (nth 30 r)
                                                :zt_count_1y (nth 31 r)
                                                :zt_days_1y (nth 31 r)
                                                :prev_close (nth 34 r)
                                                :open (nth 49 r)
                                                :high (nth 50 r)
                                                :low (nth 51 r)
                                                :speed_pct (nth 52 r)
                                                :chg_10d (nth 53 r)
                                                :chg_mtd (nth 54 r)
                                                :chg_1y (nth 55 r)
                                                :amp_1y_pct (nth 56 r))
                                          ev)))
                              (if (plist-get ev :pattern_matched)
                                  (push base strict)
                                (push base near)))))
                        (let* ((cmp (lambda (a b)
                                      (let ((sa (or (plist-get a :score) 0))
                                            (sb (or (plist-get b :score) 0)))
                                        (if (/= sa sb)
                                            (> sa sb)
                                          (> (or (plist-get a :vol_mult) 0)
                                             (or (plist-get b :vol_mult) 0))))))
                               (s-sorted (sort strict cmp))
                               (n-sorted (sort near cmp))
                               (final (seq-take
                                       (if (>= (length s-sorted) 6)
                                           s-sorted
                                         (append s-sorted (seq-take n-sorted (max 0 (- 20 (length s-sorted))))))
                                       65))
                               (exp-td (egaf-market-api--latest-cn-trade-date))
                               (settled-p (egaf-market-api--cn-post-close-p exp-td 0))
                               (pat-lbl (pcase preset
                                          ("pat_platform_breakout" "长期平台突破")
                                          ("pat_ma_convergence" "均线多头粘合")
                                          ("pat_pullback_support" "上升缩量回踩")
                                          (_ "底部放量突破"))))
                          (cons settled-p
                                (list :preset preset
                                      :pattern_mode t
                                      :pattern_title pat-lbl
                                      :scanned_count ready-n
                                      :strict_count (length s-sorted)
                                      :board_code nil
                                      :board_name nil
                                      :total (length final)
                                      :from_local_view t
                                      :rows final)))))))))

             ;; 3. Multi-Market & Multi-Factor `v_security_overview' (CN, KCB, CYB, ETF, HK, US)
             (t
              (let* ((is-etf (equal preset "etf_core"))
                     (is-hk (equal preset "hk_hot"))
                     (is-us (equal preset "us_hot"))
                     (min-cnt (if (or is-etf is-hk is-us) 15 3000))
                     (sec-cnt-sql
                      (cond (is-etf "SELECT COUNT(*) FROM securities WHERE asset_type = 'etf'")
                            (is-hk  "SELECT COUNT(*) FROM securities WHERE market = 'HK' AND asset_type = 'equity'")
                            (is-us  "SELECT COUNT(*) FROM securities WHERE market = 'US' AND asset_type = 'equity'")
                            (t      "SELECT COUNT(*) FROM securities WHERE market = 'CN' AND asset_type = 'equity'")))
                     (base-where
                      (cond (is-etf "v.asset_type = 'etf' AND v.last > 0")
                            (is-hk  "v.market = 'HK' AND v.asset_type = 'equity' AND v.last > 0")
                            (is-us  "v.market = 'US' AND v.asset_type = 'equity' AND v.last > 0")
                            (t      "v.market = 'CN' AND v.asset_type = 'equity' AND NOT (v.symbol GLOB 'sh000*' OR v.symbol GLOB 'sz399*' OR v.symbol GLOB 'bj899*') AND v.last > 0")))
                     (uni-cnt (or (caar (egaf-db-query db sec-cnt-sql nil)) 0)))
                (when (>= uni-cnt min-cnt)
                  (let ((wheres (list base-where))
                        (params nil)
                        (join-sql "")
                        (order-sql "v.change_pct DESC"))
                    (when is-etf
                      (push "NOT (v.name LIKE '%货币%' OR v.name LIKE '%日利%' OR v.name LIKE '%添益%' OR v.name LIKE '%快线%' OR v.name LIKE '%现金%' OR v.name LIKE '%保证金%' OR v.name LIKE '%短融%' OR v.name LIKE '%政金债%' OR v.name LIKE '%国开债%')"
                            wheres))
                    (cond
                     ((and (stringp bcode) (not (string-empty-p bcode)))
                      (setq join-sql "JOIN board_members bm ON bm.symbol = v.symbol")
                      (push "bm.board_code = ?" wheres)
                      (push bcode params))
                     ((and (stringp bname) (not (string-empty-p bname)))
                      (push "(v.industry_name = ? OR EXISTS (SELECT 1 FROM board_members bm JOIN boards b ON b.board_code = bm.board_code WHERE bm.symbol = v.symbol AND b.name = ?))"
                            wheres)
                      (push bname params)
                      (push bname params)))
                    (pcase (or mcap "all")
                      ("mega"  (push "v.mcap_yi >= 1000" wheres))
                      ("large" (push "v.mcap_yi >= 500" wheres))
                      ("mid"   (push "v.mcap_yi >= 100 AND v.mcap_yi < 500" wheres))
                      ("small" (push "v.mcap_yi > 0 AND v.mcap_yi < 100" wheres)))
                    (pcase (or pe "all")
                      ((or "low" "low15")   (push "v.pe_ttm > 0 AND v.pe_ttm <= 20" wheres))
                      ((or "mid" "mid30")   (push "v.pe_ttm > 20 AND v.pe_ttm <= 45" wheres))
                      ("growth"             (push "v.pe_ttm > 30 AND v.pe_ttm <= 80" wheres))
                      ("high"               (push "v.pe_ttm > 80" wheres))
                      ("loss"               (push "v.pe_ttm < 0" wheres)))
                    (pcase (or chg "all")
                      ("limit_up"           (push "v.change_pct >= 9.6" wheres))
                      ((or "strong" "up5")  (push "v.change_pct > 3.0" wheres))
                      ("up"                 (push "v.change_pct > 0" wheres))
                      ("down"               (push "v.change_pct < 0" wheres))
                      ("dn5"                (push "v.change_pct <= -5" wheres)))
                    (pcase (or turn "all")
                      ((or "hot" "hot10")   (push "v.turnover_pct >= 8.0" wheres))
                      ((or "active" "act5") (push "v.turnover_pct >= 3.0" wheres))
                      ("mid2"               (push "v.turnover_pct >= 2 AND v.turnover_pct < 5" wheres))
                      ("calm"               (push "v.turnover_pct > 0 AND v.turnover_pct < 2" wheres)))
                    (when (and (stringp pct-bkt) (not (string-empty-p pct-bkt)))
                      (let* ((lim-expr "COALESCE(NULLIF(v.limit_pct, 0), CASE WHEN v.name LIKE '%ST%' THEN 5.0 WHEN v.symbol GLOB 'bj*' THEN 30.0 WHEN (v.symbol GLOB 'sh68*' OR v.symbol GLOB 'sz30*') THEN 20.0 ELSE 10.0 END)")
                             (zt-sql (format "(v.change_pct >= (%s - 0.25))" lim-expr))
                             (dt-sql (format "(v.change_pct <= -(%s - 0.25))" lim-expr)))
                        (pcase pct-bkt
                          ("zt"    (push zt-sql wheres))
                          ("u5p"   (push (format "(v.change_pct > 5.0 AND NOT %s)" zt-sql) wheres))
                          ("u1_5"  (push (format "(v.change_pct >= 1.0 AND v.change_pct <= 5.0 AND NOT %s)" zt-sql) wheres))
                          ("u0_1"  (push "(v.change_pct > 0.0 AND v.change_pct < 1.0)" wheres))
                          ((or "fl" "flat") (push "ABS(v.change_pct) < 0.005" wheres))
                          ("d0_1"  (push "(v.change_pct < 0.0 AND v.change_pct > -1.0)" wheres))
                          ("d1_5"  (push (format "(v.change_pct <= -1.0 AND v.change_pct >= -5.0 AND NOT %s)" dt-sql) wheres))
                          ("d5p"   (push (format "(v.change_pct < -5.0 AND NOT %s)" dt-sql) wheres))
                          ("dt"    (push dt-sql wheres))
                          ("gt7"   (push (format "(v.change_pct >= 7.0 AND NOT %s)" zt-sql) wheres))
                          ((or "5to7" "5_7")   (push (format "(v.change_pct >= 5.0 AND v.change_pct < 7.0 AND NOT %s)" zt-sql) wheres))
                          ((or "3_5" "2to5")   (push "v.change_pct >= 3.0 AND v.change_pct < 5.0" wheres))
                          ((or "0_3" "0to2")   (push "v.change_pct > 0.0 AND v.change_pct < 3.0" wheres))
                          ((or "n0_3" "n0to2") (push "v.change_pct < 0.0 AND v.change_pct > -3.0" wheres))
                          ((or "n3_5" "n2to5") (push "v.change_pct <= -3.0 AND v.change_pct > -5.0" wheres))
                          ((or "n5_7" "n5to7") (push (format "(v.change_pct <= -5.0 AND v.change_pct > -7.0 AND NOT %s)" dt-sql) wheres))
                          ("lt7"               (push (format "(v.change_pct <= -7.0 AND NOT %s)" dt-sql) wheres)))))
                    (pcase preset
                      ("cn_kcb"
                       (push "v.symbol GLOB 'sh68*'" wheres)
                       (setq order-sql "COALESCE(v.amount, 0) DESC"))
                      ("cn_cyb"
                       (push "v.symbol GLOB 'sz30*'" wheres)
                       (setq order-sql "COALESCE(v.amount, 0) DESC"))
                      ("etf_core"
                       (setq order-sql "COALESCE(v.amount, 0) DESC"))
                      ("hk_hot"
                       (setq order-sql "COALESCE(v.amount, 0) DESC, COALESCE(v.total_cap, 0) DESC"))
                      ("us_hot"
                       (setq order-sql "COALESCE(v.total_cap, 0) DESC, COALESCE(v.amount, 0) DESC"))
                      ("cn_inflow"     (setq order-sql "COALESCE(v.main_inflow, -1e18) DESC"))
                      ("cn_outflow"    (setq order-sql "COALESCE(v.main_inflow, 1e18) ASC"))
                      ("cn_gainers"    (setq order-sql "v.change_pct DESC"))
                      ("cn_losers"     (setq order-sql "v.change_pct ASC"))
                      ("cn_active"     (setq order-sql "COALESCE(v.amount, 0) DESC"))
                      ("cn_turnover"   (setq order-sql "COALESCE(v.turnover_pct, 0) DESC"))
                      ("cn_value"
                       (push "v.pe_ttm > 0 AND v.pe_ttm <= 28 AND COALESCE(v.mcap_yi, 0) >= 150 AND (v.roe IS NULL OR v.roe >= 10)" wheres)
                       (setq order-sql "COALESCE(v.mcap_yi, 0) DESC"))
                      ("cn_dividend"
                       (push "COALESCE(v.div_yield, 0) > 1.5" wheres)
                       (setq order-sql "v.div_yield DESC"))
                      ("cn_roe"
                       (push "COALESCE(v.roe, 0) >= 12" wheres)
                       (setq order-sql "v.roe DESC"))
                      ("cn_5d_strong"  (setq order-sql "COALESCE(v.chg_5d, -999) DESC"))
                      ("cn_20d_strong" (setq order-sql "COALESCE(v.chg_20d, -999) DESC"))
                      ("cn_ytd_strong" (setq order-sql "COALESCE(v.chg_ytd, -999) DESC"))
                      ("cn_52w_high"
                       (push "v.high_52w > 0" wheres)
                       (setq order-sql "COALESCE(v.dd_52w_pct, -999) DESC"))
                      ("cn_limit_gene"
                       (push "COALESCE(v.zt_count_1y, 0) > 0" wheres)
                       (setq order-sql "v.cur_streak DESC, v.zt_count_1y DESC"))
                      (_ (setq order-sql "v.change_pct DESC")))
                    (setq params (nreverse params))
                    (let* ((where-sql (mapconcat #'identity (nreverse wheres) " AND "))
                           (row-lim (if (or (equal preset "all_cn")
                                            (and (stringp pct-bkt)
                                                 (not (string-empty-p pct-bkt))))
                                        6000
                                      260))
                           (rows (egaf-db-query
                                  db
                                  (format
                                   "SELECT v.symbol, v.code, v.name, v.market, v.decimals,
                                           v.trade_date, v.last, v.change_amt, v.change_pct,
                                           v.volume, v.amount, v.turnover_pct, v.amplitude_pct,
                                           v.vol_ratio, v.pe_ttm, v.pb, v.roe, v.div_yield,
                                           v.total_cap, v.float_cap, v.mcap_yi, v.industry_name,
                                           v.main_inflow, v.main_net_pct, v.chg_5d, v.chg_20d,
                                           v.chg_60d, v.chg_ytd, v.high_52w, v.low_52w, v.dd_52w_pct,
                                           v.zt_count_1y, v.max_streak_1y, v.cur_streak,
                                           COUNT(*) OVER(),
                                           v.open, v.high, v.low, v.prev_close, v.speed_pct,
                                           v.chg_10d, v.chg_mtd, v.chg_1y, v.amp_1y_pct
                                    FROM v_security_overview v %s
                                    WHERE %s
                                    ORDER BY %s
                                    LIMIT %d"
                                   join-sql where-sql order-sql row-lim)
                                  params))
                           (tot (or (and (consp rows) (nth 34 (car rows))) 0))
                           (exp-td (egaf-market-api--latest-cn-trade-date))
                           (max-td (cl-loop for r in rows
                                            for td = (or (nth 5 r) "")
                                            when (not (string-empty-p td))
                                            collect td into tds
                                            finally return (car (sort tds #'string>))))
                           (ref-sym (cond (is-hk "hkHSI")
                                          (is-us "yh_^IXIC")
                                          (t "sh000001")))
                           (mkt-clk (egaf-market-api--session-clock ref-sym nil))
                           (closed-p (memq (plist-get mkt-clk :phase) '(closed pre-open)))
                           (settled-p (and (consp rows)
                                           closed-p
                                           (or is-hk is-us
                                               (and (not (string-empty-p (or max-td "")))
                                                    (not (string< max-td exp-td))))))
                           (mapped
                            (mapcar
                             (lambda (r)
                               (let ((amt (nth 10 r))
                                     (flow (nth 22 r)))
                                 (list :symbol (nth 0 r)
                                       :code (or (nth 1 r) (nth 0 r))
                                       :name (or (nth 2 r) (nth 0 r))
                                       :market (if is-etf "ETF" (or (nth 3 r) "CN"))
                                       :decimals (nth 4 r)
                                       :trade_date (or (nth 5 r) "")
                                       :last (nth 6 r)
                                       :change (nth 7 r)
                                       :change_pct (nth 8 r)
                                       :volume (nth 9 r)
                                       :amount amt
                                       :amount_yi (and (numberp amt) (/ (fround (/ amt 1e6)) 100.0))
                                       :turnover_pct (nth 11 r)
                                       :amplitude_pct (nth 12 r)
                                       :vol_ratio (nth 13 r)
                                       :pe (nth 14 r)
                                       :pe_ttm (nth 14 r)
                                       :pe_dyn (nth 14 r)
                                       :pb (nth 15 r)
                                       :roe (nth 16 r)
                                       :roe_pct (nth 16 r)
                                       :dividend_pct (nth 17 r)
                                       :total_cap (nth 18 r)
                                       :float_cap (nth 19 r)
                                       :mcap_yi (nth 20 r)
                                       :industry (or (nth 21 r) "")
                                       :main_inflow flow
                                       :inflow_wan (and (numberp flow) (round (/ flow 1e4)))
                                       :main_net_pct (nth 23 r)
                                       :chg_5d (nth 24 r)
                                       :chg_10d (nth 40 r)
                                       :chg_20d (nth 25 r)
                                       :chg_60d (nth 26 r)
                                       :chg_mtd (nth 41 r)
                                       :ytd_pct (nth 27 r)
                                       :chg_ytd (nth 27 r)
                                       :chg_1y (nth 42 r)
                                       :amp_1y_pct (nth 43 r)
                                       :high_52w (nth 28 r)
                                       :low_52w (nth 29 r)
                                       :dd_52w_pct (nth 30 r)
                                       :zt_count_1y (nth 31 r)
                                       :zt_days_1y (nth 31 r)
                                       :max_streak_1y (nth 32 r)
                                       :cur_streak (nth 33 r)
                                       :open (nth 35 r)
                                       :high (nth 36 r)
                                       :low (nth 37 r)
                                       :prev_close (nth 38 r)
                                       :speed_pct (nth 39 r))))
                             rows)))
                      (when (consp mapped)
                        (cons settled-p
                              (list :preset preset
                                    :board_code bcode
                                    :board_name bname
                                    :total tot
                                    :from_local_view t
                                    :rows mapped)))))))))
          (error nil))))))

(defun egaf-market-api--read-local-db-stats ()
  "Read local SQLite warehouse inventory stats synchronously via C `egaf-db'."
  (when-let* ((db (egaf-market-api--open-local-db)))
    (condition-case nil
        (let* ((db-path (expand-file-name "market.sqlite" (egaf-market-api--state-dir)))
               (wal-path (concat db-path "-wal"))
               (sz (+ (float (or (file-attribute-size (file-attributes db-path)) 0))
                      (float (or (file-attribute-size (file-attributes wal-path)) 0))))
               (sv (egaf-market-api--db-schema-version db))
               (wm-row (car (egaf-db-query
                             db
                             "SELECT COUNT(DISTINCT substr(series_key, 1, instr(series_key, ':') - 1)),
                                     COALESCE(SUM(item_count), 0),
                                     MIN(CASE WHEN series_key LIKE 'sh%' OR series_key LIKE 'sz%' OR series_key LIKE 'bj%'
                                              THEN substr(min_cursor, 1, 10) END),
                                     MAX(CASE WHEN series_key LIKE 'sh%' OR series_key LIKE 'sz%' OR series_key LIKE 'bj%'
                                              THEN substr(max_cursor, 1, 10) END)
                              FROM _egaf_watermarks WHERE scope = 'ohlcv'"
                             nil)))
               (f9-n (if (>= sv 13)
                         (or (caar (egaf-db-query
                                    db "SELECT COUNT(*) FROM security_fundamentals WHERE report_date != '' OR total_shares > 0" nil))
                             0)
                       (or (caar (egaf-db-query db "SELECT COUNT(*) FROM f9_cache" nil)) 0)))
               (ds-n (if (>= sv 13)
                         (+ (or (caar (egaf-db-query db "SELECT COUNT(*) FROM market_daily_snapshots" nil)) 0)
                            (or (caar (egaf-db-query db "SELECT COUNT(*) FROM boards" nil)) 0))
                       (or (caar (egaf-db-query db "SELECT COUNT(*) FROM dataset_cache" nil)) 0)))
               (last-at (ignore-errors (egaf-db-get-meta db "last_data_sync_at" "")))
               (last-dt (ignore-errors (egaf-db-get-meta db "last_data_sync_date" "")))
               (last-sum (ignore-errors (egaf-db-get-meta db "last_data_sync_summary" ""))))
          (list :cached_symbols (or (nth 0 wm-row) 0)
                :ohlcv_rows (or (nth 1 wm-row) 0)
                :f9_entries f9-n
                :dataset_entries ds-n
                :coverage_from (or (nth 2 wm-row) "")
                :coverage_to (or (nth 3 wm-row) "")
                :size_kb (/ (fround (* (/ sz 1024.0) 10.0)) 10.0)
                :last_sync_at (if (stringp last-at) last-at "")
                :last_sync_date (if (stringp last-dt) last-dt "")
                :last_sync_summary (if (stringp last-sum) last-sum "")))
      (error nil))))

(defun egaf-market-api--normalize-newest-ticks (ticks)
  "Return TICKS ordered newest-first (`15:00' at head, `09:30' at tail)."
  (when (consp ticks)
    (let ((t0 (or (plist-get (car ticks) :time) ""))
          (t1 (or (plist-get (car (last ticks)) :time) "")))
      (if (and (not (string-empty-p t0))
               (not (string-empty-p t1))
               (string< t0 t1))
          (reverse ticks)
        ticks))))

(defun egaf-market-api--merge-newest-ticks (head-ticks base-ticks)
  "Prepend newer HEAD-TICKS onto newest-first BASE-TICKS without duplicates."
  (let ((h (egaf-market-api--normalize-newest-ticks head-ticks))
        (b (egaf-market-api--normalize-newest-ticks base-ticks)))
    (cond
     ((null b) h)
     ((null h) b)
     (t
      (let* ((top-b (car b))
             (top-t (or (plist-get top-b :time) ""))
             (seen (make-hash-table :test #'equal))
             (fresh nil))
        (dolist (tk (seq-take b 36))
          (puthash (format "%s|%s|%s"
                           (or (plist-get tk :time) "")
                           (or (plist-get tk :price) "")
                           (or (plist-get tk :vol) ""))
                   t seen))
        (dolist (tk h)
          (let ((tm (or (plist-get tk :time) ""))
                (sig (format "%s|%s|%s"
                             (or (plist-get tk :time) "")
                             (or (plist-get tk :price) "")
                             (or (plist-get tk :vol) ""))))
            (when (and (not (gethash sig seen))
                       (or (string-empty-p top-t) (not (string< tm top-t))))
              (puthash sig t seen)
              (push tk fresh))))
        (if fresh
            (append (nreverse fresh) b)
          b))))))

(defun egaf-market-api-lookup-symbol-name (symbol)
  "Return cached display name for SYMBOL from catalog or local SQLite."
  (when (and (stringp symbol) (not (string-empty-p symbol)))
    (or (plist-get (cdr (assoc symbol egaf-market-api-benchmark-catalog)) :name)
        (plist-get (cdr (assoc symbol egaf-market-api--mock-custom-etfs)) :name)
        (when-let* ((db (egaf-market-api--open-local-db)))
          (condition-case nil
              (let ((nm (or (and (>= (egaf-market-api--db-schema-version db) 13)
                                 (caar (egaf-db-query
                                        db "SELECT name FROM securities WHERE symbol = ?"
                                        (list symbol))))
                            (caar (egaf-db-query
                                   db "SELECT name FROM symbol_meta WHERE symbol = ?"
                                   (list symbol))))))
                (and (stringp nm) (not (string-empty-p nm))
                     (not (equal nm symbol))
                     nm))
            (error nil))))))

(defun egaf-market-api--read-local-dock-ticks (symbol &optional app)
  "Read newest-first full-day ticks for SYMBOL from `market.sqlite', or nil.
Enforces First-Frame Truth: rejects previous-session ticks, rejects `< 11:29'
ticks during midday lunch break, and rejects `> 8s'-old ticks during trading."
  (when (and (stringp symbol) (not (string-empty-p symbol)))
    (let* ((clk (egaf-market-api--session-clock symbol app))
           (phase (plist-get clk :phase))
           (cn-p (plist-get clk :is-cn))
           (expected-td (plist-get clk :exp-ymd))
           (cover-hm-p
            (lambda (tks min-hms)
              (and (consp tks)
                   (let ((t0 (or (plist-get (car tks) :time) ""))
                         (t1 (or (plist-get (car (last tks)) :time) "")))
                     (or (not (string< t0 min-hms))
                         (not (string< t1 min-hms)))))))
           (ticks-usable-p
            (lambda (norm age-s td upd-ms)
              (and (consp norm)
                   (cond
                    ((eq phase 'closed)
                     (and (or (< age-s 8.0)
                              (egaf-market-api--latest-cn-settled-p td upd-ms))
                          (or (not cn-p) (funcall cover-hm-p norm "14:58:00"))))
                    ((eq phase 'lunch-break)
                     (or (< age-s 10.0)
                         (not cn-p)
                         (funcall cover-hm-p norm "11:29:00")))
                    (t (< age-s 8.0)))))))
      (or (when-let* ((db (egaf-market-api--open-local-db)))
            (condition-case nil
                (when-let* ((row (car (egaf-db-query
                                       db
                                       "SELECT trade_date, updated_at, ticks_json
                                        FROM ticks_cache WHERE symbol = ?
                                        ORDER BY trade_date DESC LIMIT 1"
                                       (list symbol))))
                            (td (or (nth 0 row) ""))
                            (same-day-p (or (not cn-p)
                                            (and (not (string-empty-p td))
                                                 (equal (substring td 0 (min 10 (length td)))
                                                        expected-td))))
                            (tks (and same-day-p
                                      (stringp (nth 2 row))
                                      (egaf-market-api--json-to-lisp (nth 2 row))))
                            (clean-tks (egaf-market-api--sanitize-cn-ticks symbol tks nil))
                            (norm (egaf-market-api--normalize-newest-ticks clean-tks))
                            (upd-ms (or (nth 1 row) 0))
                            (age-s (if (> upd-ms 0)
                                       (- (float-time) (/ (float upd-ms) 1000.0))
                                     1e9))
                            (usable (funcall ticks-usable-p norm age-s td upd-ms)))
                  (cons usable norm))
              (error nil)))
          (when-let* ((ds (egaf-market-api--read-local-dataset
                           (format "f1:%s" symbol) 'latest-cn-settled))
                      (pl (cdr ds))
                      (td (or (plist-get pl :trade_date) ""))
                      (same-day-p (or (not cn-p)
                                      (and (not (string-empty-p td))
                                           (equal (substring td 0 (min 10 (length td)))
                                                  expected-td))))
                      (tks (and same-day-p (plist-get pl :ticks)))
                      (clean-tks (egaf-market-api--sanitize-cn-ticks symbol tks nil))
                      (norm (egaf-market-api--normalize-newest-ticks clean-tks))
                      (usable (funcall ticks-usable-p norm (if (car ds) 1.0 999.0) td 0)))
            (cons usable norm))))))

(defun egaf-market-api-ensure-dock-ticks (app &optional symbol)
  "Hydrate and refresh full-day scrollable `:dock-ticks' for SYMBOL on APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (sym (or symbol (egaf-untracked (egaf-get app :selected-symbol))))
           (mock-p (or (eq egfx-default-backend 'mock)
                       (and client (egaf-market-client-mock-p client)))))
      (when (and (stringp sym) (not (string-empty-p sym)))
        (if mock-p
            (let* ((f5 (or (egaf-untracked (egaf-get app :live-f5))
                           (plist-get (egaf-untracked (egaf-get app :kline)) :f5)))
                   (base-px (or (plist-get (egaf-untracked (egaf-get app :live-quote)) :last) 17.86))
                   (seed (or (plist-get f5 :ticks)
                             (plist-get (egaf-market-api--mock-f5 sym base-px) :ticks)))
                   (synth
                    (append
                     (egaf-market-api--normalize-newest-ticks seed)
                     (cl-loop for i from 1 to 48
                              for mins = (- (+ (* 14 60) 58) i)
                              collect (list :time (format "%02d:%02d:%02d"
                                                          (/ mins 60) (mod mins 60)
                                                          (* 3 (mod i 19)))
                                            :price (+ base-px (* 0.01 (- (mod i 5) 2)))
                                            :vol (+ 12 (* 7 (mod (* i 5) 17)))
                                            :dir (if (zerop (mod i 2)) "B" "S"))))))
              (egaf-batch
                (egaf-set app :dock-ticks-sym sym)
                (egaf-set app :dock-ticks synth)))
          (let* ((mem-f1 (egaf-market-api--cache-get client (format "f1:%s" sym)))
                 (mem-age (if mem-f1 (- (float-time) (car mem-f1)) 1e9))
                 (clk (egaf-market-api--session-clock sym app))
                 (phase (plist-get clk :phase))
                 (mem-tks (and mem-f1
                               (equal (or (plist-get (cdr mem-f1) :trade_date)
                                          (plist-get clk :exp-ymd))
                                      (plist-get clk :exp-ymd))
                               (egaf-market-api--normalize-newest-ticks
                                (plist-get (cdr mem-f1) :ticks))))
                 (mem-ok-p (and (consp mem-tks)
                                (cond
                                 ((eq phase 'closed)
                                  (or (< mem-age 8.0)
                                      (not (plist-get clk :is-cn))
                                      (not (string< (or (plist-get (car mem-tks) :time) "")
                                                    "14:58:00"))))
                                 ((eq phase 'lunch-break)
                                  (or (< mem-age 10.0)
                                      (not (plist-get clk :is-cn))
                                      (not (string< (or (plist-get (car mem-tks) :time) "")
                                                    "11:29:00"))))
                                 (t (< mem-age 8.0)))))
                 (local-hit (if mem-ok-p
                                (cons t mem-tks)
                              (egaf-market-api--read-local-dock-ticks sym app)))
                 (f5-ticks (let ((lf5 (egaf-untracked (egaf-get app :live-f5))))
                             (and (equal (plist-get lf5 :symbol) sym)
                                  (plist-get lf5 :ticks))))
                 (init-ticks (egaf-market-api--merge-newest-ticks
                              f5-ticks (cdr local-hit)))
                 (gen (and (egaf-market-client-p client)
                           (cl-incf (egaf-market-client-dock-ticks-gen client)))))
            (egaf-batch
              (egaf-set app :dock-ticks-sym sym)
              (egaf-set app :dock-ticks init-ticks)
              (egaf-set app :dock-ticks-loading (and client (not (car local-hit)) t)))
            (when (and client (not (car local-hit)))
              (egaf-market-api-call
               client "f1_ticks" (list :symbol sym :force :false)
               (lambda (ok data _err)
                 (when (and (egaf-live-p app)
                            (= gen (egaf-market-client-dock-ticks-gen client))
                            (equal (egaf-untracked (egaf-get app :selected-symbol)) sym))
                   (if ok
                       (progn
                         (egaf-market-api--cache-put client (format "f1:%s" sym) data)
                         (let* ((full-newest (egaf-market-api--normalize-newest-ticks
                                              (plist-get data :ticks)))
                                (lf5 (egaf-untracked (egaf-get app :live-f5)))
                                (merged (egaf-market-api--merge-newest-ticks
                                         (and (equal (plist-get lf5 :symbol) sym)
                                              (plist-get lf5 :ticks))
                                         full-newest)))
                           (egaf-batch
                             (egaf-set app :dock-ticks-loading nil)
                             (egaf-set app :dock-ticks-sym sym)
                             (egaf-set app :dock-ticks merged))))
                     (egaf-set app :dock-ticks-loading nil))))))))))))

(defun egaf-market-api--regular-subdaily-ts-p (symbol period ts &optional vol allow-auction)
  "Return non-nil when sub-daily timestamp TS is inside regular exchange hours."
  (if (member period '("1D" "1W" "1M" "1Q" "1Y"))
      t
    (let* ((s (or ts ""))
           (hhmm (and (>= (length s) 5)
                      (string-match "\\([0-9]\\{2\\}:[0-9]\\{2\\}\\)\\'" s)
                      (match-string 1 s)))
           (sym (downcase (or symbol ""))))
      (cond
       ((null hhmm) t)
       ((string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" sym)
        (or (and allow-auction (equal period "1d")
                 (not (string< hhmm "09:15")) (string< hhmm "09:30"))
            (and (or (and (not (string< hhmm "09:30")) (not (string< "11:30" hhmm)))
                     (and (not (string< hhmm "13:00")) (not (string< "15:00" hhmm))))
                 (not (and (equal hhmm "13:00")
                           (or (member period '("1m" "5m" "15m" "30m" "60m"))
                               (<= (float (or vol 0.0)) 0.0)))))))
       ((string-prefix-p "hk" sym)
        (or (and (not (string< hhmm "09:30")) (not (string< "12:00" hhmm)))
            (and (not (string< hhmm "13:00")) (not (string< "16:00" hhmm)))))
       ((egaf-market-api--us-session-sym-p sym)
        (and (not (string< hhmm "09:30")) (not (string< "16:00" hhmm))))
       (t t)))))

(defun egaf-market-api--calendar-bucket-key (ymd period)
  "Return calendar bucket key string for `YYYY-MM-DD' YMD and PERIOD."
  (cond
   ((equal period "1Y") (substring ymd 0 4))
   ((equal period "1Q")
    (let ((m (string-to-number (substring ymd 5 7))))
      (format "%s-Q%d" (substring ymd 0 4) (1+ (/ (max 0 (1- m)) 3)))))
   ((equal period "1W")
    (let* ((y (string-to-number (substring ymd 0 4)))
           (m (string-to-number (substring ymd 5 7)))
           (d (string-to-number (substring ymd 8 10)))
           (t0 (encode-time 0 0 12 d m y 0))
           (dow (nth 6 (decode-time t0 0)))
           (wd (mod (+ dow 6) 7))
           (mon (decode-time (time-subtract t0 (seconds-to-time (* wd 86400))) 0)))
      (format "%04d-%02d-%02d" (nth 5 mon) (nth 4 mon) (nth 3 mon))))
   (t (substring ymd 0 7))))

(defun egaf-market-api--aggregate-daily-rows (daily-rows period)
  "Aggregate chronological `1D' SQLite DAILY-ROWS into `1W/1M/1Q/1Y' PERIOD rows."
  (let ((acc nil)
        (cur-key nil)
        (cur nil))
    (dolist (r daily-rows)
      (let ((ts (or (nth 0 r) "")))
        (when (>= (length ts) 10)
          (let* ((ymd (substring ts 0 10))
                 (bkey (egaf-market-api--calendar-bucket-key ymd period)))
            (if (not (equal bkey cur-key))
                (progn
                  (when cur (push cur acc))
                  (setq cur-key bkey
                        cur (list ymd ymd
                                  (nth 2 r) (nth 3 r) (nth 4 r) (nth 5 r)
                                  (or (nth 6 r) 0.0) (or (nth 7 r) 0.0)
                                  nil nil nil nil nil)))
              (setf (nth 0 cur) ymd
                    (nth 1 cur) ymd
                    (nth 3 cur) (max (float (or (nth 3 cur) 0.0))
                                     (float (or (nth 3 r) 0.0)))
                    (nth 4 cur) (min (float (or (nth 4 cur) 1e18))
                                     (float (or (nth 4 r) 1e18)))
                    (nth 5 cur) (nth 5 r)
                    (nth 6 cur) (+ (float (or (nth 6 cur) 0.0))
                                   (float (or (nth 6 r) 0.0)))
                    (nth 7 cur) (+ (float (or (nth 7 cur) 0.0))
                                   (float (or (nth 7 r) 0.0)))))))))
    (when cur (push cur acc))
    (nreverse acc)))

(defun egaf-market-api--read-local-kline (app symbol period adj ind-cfg
                                              &optional seed-quote seed-f5 max-bars target-ymd)
  "Read `(SYMBOL, PERIOD, ADJ)' from `market.sqlite' via C `egaf-db'.
Optional MAX-BARS sets candle window size (default `1200'); optional TARGET-YMD
(`YYYY-MM-DD') projects single-day historical intraday bars onto `1d'.
Returns `(FRESH-P . KLINE-PLIST)' when local `ohlcv_bars' exist, or nil."
  (when (and (egaf-db-available-p)
             (not (eq egfx-default-backend 'mock))
             (stringp symbol) (not (string-empty-p symbol))
             (not (egaf-market-api-want-us-prepost-p app symbol (or period "1D"))))
    (let* ((db-path (expand-file-name "market.sqlite" (egaf-market-api--state-dir)))
           (db (and (file-readable-p db-path) (egaf-db-open db-path :readonly t)))
           (sv (egaf-market-api--db-schema-version db)))
      (when (and (egaf-db-live-p db) (>= sv 4))
        (condition-case nil
            (let* ((eff-per (or period "1D"))
                   (eff-adj (or adj "qfq"))
                   (hist-1d-p (and (equal eff-per "1d")
                                   (stringp target-ymd)
                                   (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'"
                                                   target-ymd)))
                   (agg-per-p (member eff-per '("1W" "1M" "1Q" "1Y")))
                   (candle-cap (min 16000 (max 360 (or max-bars 1200))))
                   (skey (format "%s:%s:%s" symbol eff-per eff-adj))
                   (wm (egaf-db-get-watermark db "ohlcv" skey))
                   (src-precision "1m")
                   (derived-intra-p nil)
                   (intra-date nil)
                   (row-lim (if (equal eff-per "5d") 2200 (+ candle-cap 90)))
                   (rows
                    (cond
                     ;; Unified `1d' / Historical Intraday projection from canonical `1m' (with `1d'/`5d'/`5m' fallback)
                     ((equal eff-per "1d")
                      (let* ((exp-td (egaf-market-api--expected-trade-date symbol))
                             (ls-s (downcase symbol))
                             (reg-s-p (or (string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" ls-s)
                                          (string-prefix-p "hk" ls-s)
                                          (egaf-market-api--us-session-sym-p ls-s)))
                             (want-d
                              (or (and hist-1d-p target-ymd)
                                  (and reg-s-p exp-td)
                                  (let ((mx (caar (egaf-db-query
                                                   db
                                                   "SELECT substr(MAX(ts), 1, 10) FROM ohlcv_bars
                                                    WHERE symbol = ? AND period IN ('1m', '1d', '5d')"
                                                   (list symbol)))))
                                    (and (stringp mx) (= (length mx) 10) mx))))
                             (lo-ts (and want-d (concat want-d " 00:00")))
                             (hi-ts (and want-d (concat want-d " 23:59:59")))
                             (query-day-per
                              (lambda (per-code)
                                (when want-d
                                  (or (egaf-db-query
                                       db
                                       "SELECT ts, day, open, high, low, close, volume, amount,
                                               avg, turnover, amplitude, change_pct, change_amt
                                        FROM ohlcv_bars
                                        WHERE symbol = ? AND period = ? AND adj = 'none'
                                          AND ts >= ? AND ts <= ?
                                        ORDER BY ts ASC"
                                       (list symbol per-code lo-ts hi-ts))
                                      (egaf-db-query
                                       db
                                       "SELECT ts, day, open, high, low, close, volume, amount,
                                               avg, turnover, amplitude, change_pct, change_amt
                                        FROM ohlcv_bars
                                        WHERE symbol = ? AND period = ? AND adj = ?
                                          AND ts >= ? AND ts <= ?
                                        ORDER BY ts ASC"
                                       (list symbol per-code eff-adj lo-ts hi-ts))))))
                             (r-1m (funcall query-day-per "1m"))
                             (r-1d (funcall query-day-per "1d"))
                             (r-5d (when (and (null r-1m) (null r-1d))
                                     (funcall query-day-per "5d")))
                             (best (cond
                                    ((and (consp r-1m) (>= (length r-1m) (length r-1d)))
                                     (setq derived-intra-p t
                                           wm (or (egaf-db-get-watermark db "ohlcv" (format "%s:1m:none" symbol))
                                                  (egaf-db-get-watermark db "ohlcv" (format "%s:1m:%s" symbol eff-adj))
                                                  wm))
                                     r-1m)
                                    ((consp r-1d) r-1d)
                                    ((consp r-5d)
                                     (setq derived-intra-p t)
                                     r-5d)
                                    ;; For historical intraday dates older than 1m window, project offline `5m'/`15m'!
                                    (hist-1d-p
                                     (let ((r-5m (funcall query-day-per "5m")))
                                       (if (consp r-5m)
                                           (progn (setq derived-intra-p t src-precision "5m") r-5m)
                                         (let ((r-15m (funcall query-day-per "15m")))
                                           (when (consp r-15m)
                                             (setq derived-intra-p t src-precision "15m")
                                             r-15m))))))))
                        (setq intra-date want-d)
                        best))
                     ;; Unified `5d' projection from `5d' OR canonical `1m'
                     ((equal eff-per "5d")
                      (let* ((r-5d (egaf-db-query
                                    db
                                    (format
                                     "SELECT ts, day, open, high, low, close, volume, amount,
                                             avg, turnover, amplitude, change_pct, change_amt
                                      FROM ohlcv_bars
                                      WHERE symbol = ? AND period = '5d' AND adj IN ('none', ?)
                                      ORDER BY ts DESC LIMIT %d"
                                     row-lim)
                                    (list symbol eff-adj)))
                             (r-1m (egaf-db-query
                                    db
                                    "SELECT ts, day, open, high, low, close, volume, amount,
                                            avg, turnover, amplitude, change_pct, change_amt
                                     FROM ohlcv_bars
                                     WHERE symbol = ? AND period = '1m' AND adj IN ('none', ?)
                                     ORDER BY ts DESC LIMIT 1600"
                                    (list symbol eff-adj)))
                             (max-5d (or (caar r-5d) ""))
                             (max-1m (or (caar r-1m) "")))
                        (if (and (consp r-1m)
                                 (or (null r-5d)
                                     (string< max-5d max-1m)
                                     (> (length r-1m) (+ (length r-5d) 40))))
                            (let ((chron (nreverse r-1m))
                                  (dates nil))
                              (dolist (r chron)
                                (let ((d (and (stringp (car r)) (>= (length (car r)) 10)
                                              (substring (car r) 0 10))))
                                  (when (and d (not (member d dates)))
                                    (push d dates))))
                              (let ((keep-dates (seq-take dates 5)))
                                (setq derived-intra-p t
                                      wm (or (egaf-db-get-watermark db "ohlcv" (format "%s:1m:none" symbol))
                                             (egaf-db-get-watermark db "ohlcv" (format "%s:1m:%s" symbol eff-adj))
                                             wm))
                                (cl-remove-if-not
                                 (lambda (r)
                                   (and (stringp (car r)) (>= (length (car r)) 10)
                                        (member (substring (car r) 0 10) keep-dates)))
                                 chron)))
                          (and (consp r-5d) (nreverse r-5d)))))
                     ;; Standard candle periods (`1m/5m/15m/30m/60m/1D/1W/1M/1Q/1Y')
                     (t
                      (let ((raw (or (egaf-db-query
                                      db
                                      (format
                                       "SELECT ts, day, open, high, low, close, volume, amount,
                                               avg, turnover, amplitude, change_pct, change_amt
                                        FROM ohlcv_bars
                                        WHERE symbol = ? AND period = ? AND adj = ?
                                        ORDER BY ts DESC LIMIT %d"
                                       row-lim)
                                      (list symbol eff-per eff-adj))
                                     (when (equal eff-per "1m")
                                       (egaf-db-query
                                        db
                                        (format
                                         "SELECT ts, day, open, high, low, close, volume, amount,
                                                 avg, turnover, amplitude, change_pct, change_amt
                                          FROM ohlcv_bars
                                          WHERE symbol = ? AND period = '1m' AND adj = 'none'
                                          ORDER BY ts DESC LIMIT %d"
                                         row-lim)
                                        (list symbol))))))
                        (and (consp raw) (nreverse raw))))))
                   (total-avail (or (plist-get wm :item-count) (length rows))))
              ;; Derive `1W/1M/1Q/1Y' offline directly from deeper/fresher `1D' SQLite rows
              ;; whenever post-market warehouse sync populated `1D' rows.
              (when agg-per-p
                (let* ((d1-wm (egaf-db-get-watermark
                               db "ohlcv" (format "%s:1D:%s" symbol eff-adj)))
                       (d1-cnt (or (plist-get d1-wm :item-count) 0))
                       (d1-max (or (plist-get d1-wm :max-cursor) ""))
                       (cur-max (or (plist-get wm :max-cursor) ""))
                       (mult (pcase eff-per ("1W" 6) ("1M" 24) ("1Q" 70) (_ 260))))
                  (when (and (> d1-cnt 30)
                             (or (null rows)
                                 (string< cur-max d1-max)
                                 (> (/ d1-cnt (max 1 mult)) (+ (length rows) 4))))
                    (let ((d1-rows
                           (egaf-db-query
                            db
                            (format
                             "SELECT ts, day, open, high, low, close, volume, amount,
                                     avg, turnover, amplitude, change_pct, change_amt
                              FROM ohlcv_bars
                              WHERE symbol = ? AND period = '1D' AND adj = ?
                              ORDER BY ts DESC LIMIT %d"
                             (min 20000 (* (+ candle-cap 30) mult)))
                            (list symbol eff-adj))))
                      (when (consp d1-rows)
                        (let ((agg-rows (egaf-market-api--aggregate-daily-rows
                                         (nreverse d1-rows) eff-per)))
                          (when (>= (length agg-rows) (length rows))
                            (setq rows agg-rows
                                  wm d1-wm
                                  total-avail (length agg-rows)))))))))
              (when (consp rows)
                (let ((want-auc (egaf-market-api-want-auction-p app symbol eff-per)))
                  (unless (member eff-per '("1D" "1W" "1M" "1Q" "1Y"))
                    (setq rows (cl-remove-if-not
                                (lambda (r)
                                  (egaf-market-api--regular-subdaily-ts-p
                                   symbol eff-per (car r) (nth 6 r) want-auc))
                                rows))))
                (when (and (consp rows)
                           (or derived-intra-p
                               (and (not (and (member eff-per '("1d" "5d"))
                                              (equal (plist-get (plist-get wm :meta) :mode) "candle")))
                                    (not (and (equal eff-per "1d")
                                              (cl-some (lambda (r) (> (length (or (nth 1 r) "")) 5))
                                                       rows))))))
                  (let* ((ov-tbl (and (>= sv 13)
                                      (not hist-1d-p)
                                      (egaf-market-api--read-local-overview-map (list symbol) db)))
                         (ov-q (and ov-tbl (gethash symbol ov-tbl)))
                         (meta-row (or (and (>= sv 13)
                                            (car (egaf-db-query
                                                  db
                                                  "SELECT name, market, decimals FROM securities WHERE symbol = ?"
                                                  (list symbol))))
                                       (car (egaf-db-query
                                             db
                                             "SELECT name, market, decimals FROM symbol_meta WHERE symbol = ?"
                                             (list symbol)))))
                         (meta (plist-get wm :meta))
                         (mode-str (if (member eff-per '("1d" "5d")) "intraday" "candle"))
                         (first-ymd (let ((fts (or (caar rows) "")))
                                      (and (>= (length fts) 10) (substring fts 0 10))))
                         (sql-prev-c
                          (when (and first-ymd (member eff-per '("1d" "5d")))
                            (caar (egaf-db-query
                                   db
                                   "SELECT close FROM ohlcv_bars
                                    WHERE symbol = ? AND period = '1D' AND adj IN ('qfq', 'none', 'raw')
                                      AND substr(ts, 1, 10) < ?
                                    ORDER BY CASE adj WHEN 'qfq' THEN 0 ELSE 1 END, ts DESC LIMIT 1"
                                   (list symbol first-ymd)))))
                         (hist-d1-row
                          (when (and hist-1d-p intra-date)
                            (car (egaf-db-query
                                  db
                                  "SELECT open, high, low, close, volume, amount, change_pct, change_amt
                                   FROM ohlcv_bars
                                   WHERE symbol = ? AND period = '1D' AND adj IN ('qfq', 'none', 'raw')
                                     AND substr(ts, 1, 10) = ?
                                   ORDER BY CASE adj WHEN 'qfq' THEN 0 ELSE 1 END LIMIT 1"
                                  (list symbol intra-date)))))
                         (wm-prev (or sql-prev-c (plist-get meta :prev_close)))
                         (daily-p (member eff-per '("1D" "1W" "1M" "1Q" "1Y")))
                         (bars
                          (mapcar
                           (lambda (r)
                             (let* ((ts (nth 0 r))
                                    (dy (cond
                                         (daily-p
                                          (substring ts 0 (min 10 (length ts))))
                                         ((equal eff-per "1d")
                                          (if (and (stringp ts)
                                                   (string-match "\\([0-9]\\{2\\}:[0-9]\\{2\\}\\)\\'" ts))
                                              (match-string 1 ts)
                                            (or (nth 1 r) ts)))
                                         ((and (equal eff-per "5d")
                                               (stringp ts) (>= (length ts) 16))
                                          (substring ts 5 16))
                                         (t (or (nth 1 r) ts))))
                                    (b (list :day dy
                                             :full_time ts
                                             :open (nth 2 r)
                                             :high (nth 3 r)
                                             :low (nth 4 r)
                                             :close (nth 5 r)
                                             :volume (or (nth 6 r) 0)
                                             :amount (or (nth 7 r) 0))))
                               (when (nth 8 r) (setq b (plist-put b :avg (nth 8 r))))
                               (when (nth 9 r) (setq b (plist-put b :turnover (nth 9 r))))
                               (when (nth 10 r) (setq b (plist-put b :amplitude (nth 10 r))))
                               (when (nth 11 r) (setq b (plist-put b :change_pct (nth 11 r))))
                               (when (nth 12 r) (setq b (plist-put b :change (nth 12 r))))
                               b))
                           rows))
                         (raw-enriched (if (equal mode-str "candle")
                                           (egaf-market-api--enrich-local-bars bars ind-cfg)
                                         (egaf-market-api--ensure-intraday-avg bars)))
                         (enriched (if (and (equal mode-str "candle")
                                            (> (length raw-enriched) candle-cap))
                                       (last raw-enriched candle-cap)
                                     raw-enriched))
                         (slice-exh-p
                          (and (not (null (plist-get wm :exhausted-head)))
                               (>= (length enriched) total-avail)
                               (or (not (member eff-per '("1D" "1W" "1M")))
                                   (<= total-avail 1300)
                                   (> (length enriched) 1300))))
                         (tail-b (car (last enriched)))
                         (cname (or (car meta-row)
                                    (plist-get ov-q :name)
                                    (plist-get seed-quote :name)
                                    symbol))
                         (def-mkt (cond ((string-prefix-p "yh_" symbol) "US")
                                        ((string-prefix-p "hk" symbol) "HK")
                                        ((or (string-prefix-p "nf_" symbol)
                                             (string-prefix-p "hf_" symbol)) "FUT")
                                        (t "CN")))
                         (raw-q (cond
                                 (hist-1d-p
                                  (list :symbol symbol
                                        :name cname
                                        :market (or (nth 1 meta-row) def-mkt)
                                        :decimals (nth 2 meta-row)
                                        :trade_date intra-date
                                        :open (nth 0 hist-d1-row)
                                        :high (nth 1 hist-d1-row)
                                        :low (nth 2 hist-d1-row)
                                        :last (or (nth 3 hist-d1-row) (plist-get tail-b :close))
                                        :volume (nth 4 hist-d1-row)
                                        :amount (nth 5 hist-d1-row)
                                        :change_pct (nth 6 hist-d1-row)
                                        :change (nth 7 hist-d1-row)
                                        :prev_close wm-prev))
                                 (seed-quote
                                  (if ov-q
                                      (egaf-market-api--merge-fresh-quote ov-q seed-quote)
                                    (copy-sequence seed-quote)))
                                 (ov-q (copy-sequence ov-q))
                                 (t
                                  (list :symbol symbol
                                        :name cname
                                        :market (or (nth 1 meta-row) def-mkt)
                                        :decimals (nth 2 meta-row)
                                        :last (plist-get tail-b :close)
                                        :prev_close wm-prev))))
                         (prev-c (cond
                                  (hist-1d-p (or sql-prev-c (plist-get (car enriched) :open)))
                                  ((equal eff-per "5d")
                                   (or sql-prev-c wm-prev (plist-get (car enriched) :open)))
                                  (t (or (plist-get raw-q :prev_close) sql-prev-c wm-prev))))
                         (q (let ((qq (copy-sequence raw-q))
                                  (lst (or (plist-get raw-q :last) (plist-get tail-b :close))))
                              (when (and (stringp cname) (not (equal cname symbol))
                                         (or (null (plist-get qq :name))
                                             (equal (plist-get qq :name) symbol)))
                                (setq qq (plist-put qq :name cname)))
                              (when (and lst (null (plist-get qq :last)))
                                (setq qq (plist-put qq :last lst)))
                              (when (and prev-c (null (plist-get qq :prev_close)))
                                (setq qq (plist-put qq :prev_close prev-c)))
                              (when (and (numberp lst) (numberp prev-c) (> prev-c 0)
                                         (null (plist-get qq :change)))
                                (setq qq (plist-put qq :change (- (float lst) (float prev-c)))
                                      qq (plist-put qq :change_pct
                                                    (* 100.0 (/ (- (float lst) (float prev-c))
                                                                (float prev-c))))))
                              (when (and (member eff-per '("1d" "1D"))
                                         (null (plist-get qq :open)))
                                (if (equal eff-per "1D")
                                    (setq qq (plist-put qq :open (plist-get tail-b :open))
                                          qq (plist-put qq :high (plist-get tail-b :high))
                                          qq (plist-put qq :low (plist-get tail-b :low))
                                          qq (plist-put qq :volume (plist-get tail-b :volume))
                                          qq (plist-put qq :amount (plist-get tail-b :amount)))
                                  (let ((d-hi -1e18) (d-lo 1e18) (d-vol 0.0) (d-amt 0.0))
                                    (dolist (b enriched)
                                      (let ((bh (plist-get b :high))
                                            (bl (plist-get b :low))
                                            (bc (plist-get b :close)))
                                        (when (numberp (or bh bc))
                                          (setq d-hi (max d-hi (float (or bh bc)))))
                                        (when (numberp (or bl bc))
                                          (setq d-lo (min d-lo (float (or bl bc)))))
                                        (setq d-vol (+ d-vol (float (or (plist-get b :volume) 0.0)))
                                              d-amt (+ d-amt (float (or (plist-get b :amount) 0.0))))))
                                    (setq qq (plist-put qq :open (plist-get (car enriched) :open)))
                                    (when (> d-hi -1e17) (setq qq (plist-put qq :high d-hi)))
                                    (when (< d-lo 1e17) (setq qq (plist-put qq :low d-lo)))
                                    (when (> d-vol 0) (setq qq (plist-put qq :volume d-vol)))
                                    (when (> d-amt 0) (setq qq (plist-put qq :amount d-amt))))))
                              qq))
                         (updated-ms (or (plist-get wm :updated-at) 0))
                         (upd-sec (if (> updated-ms 0) (/ (float updated-ms) 1000.0) 0.0))
                         (kl-pl (list :symbol symbol
                                      :name cname
                                      :period eff-per
                                      :adj eff-adj
                                      :mode mode-str
                                      :date (or intra-date first-ymd)
                                      :precision src-precision
                                      :prev_close prev-c
                                      :exhausted slice-exh-p
                                      :from_local_db t
                                      :updated_sec upd-sec
                                      :bars enriched
                                      :quote q
                                      :f5 (unless hist-1d-p seed-f5)))
                         (fresh-p (if hist-1d-p
                                      (consp enriched)
                                    (not (null (egaf-market-api--validate-and-patch-kline
                                                app symbol eff-per kl-pl upd-sec
                                                (or seed-quote ov-q)))))))
                    (cons fresh-p kl-pl)))))
          (error nil))))))

(defun egaf-market-api--best-current-kline (app client ckey symbol period adj ind-cfg &optional live-q seed-f5)
  "Pick fresher of CLIENT memory vs SQLite for `(SYMBOL, PERIOD, ADJ)'.
Validates strictly against `egaf-market-api--validate-and-patch-kline' so
stale historical bars are NEVER painted onto screen (First-Frame Truth)."
  (let* ((raw-mem (and client (egaf-market-api--cache-get client ckey)))
         (mem-ok (and raw-mem
                      (consp (cdr raw-mem))
                      (equal (plist-get (cdr raw-mem) :symbol) symbol)
                      (equal (plist-get (cdr raw-mem) :period) period)
                      (consp (plist-get (cdr raw-mem) :bars))
                      raw-mem))
         (sql-pair (egaf-market-api--read-local-kline
                    app symbol period adj ind-cfg live-q seed-f5))
         (sql-ts (or (plist-get (cdr sql-pair) :updated_sec) 0.0))
         (mem-tail (and mem-ok
                        (or (plist-get (car (last (plist-get (cdr mem-ok) :bars))) :full_time)
                            (plist-get (car (last (plist-get (cdr mem-ok) :bars))) :day)
                            "")))
         (sql-tail (and sql-pair
                        (or (plist-get (car (last (plist-get (cdr sql-pair) :bars))) :full_time)
                            (plist-get (car (last (plist-get (cdr sql-pair) :bars))) :day)
                            "")))
         (mem-len (if mem-ok (length (plist-get (cdr mem-ok) :bars)) 0))
         (sql-len (if sql-pair (length (plist-get (cdr sql-pair) :bars)) 0))
         (use-sql (and sql-pair
                       (or (null mem-ok)
                           (string< mem-tail sql-tail)
                           (and (equal mem-tail sql-tail)
                                (or (> sql-len mem-len)
                                    (and (= sql-len mem-len)
                                         (> sql-ts (or (car mem-ok) 0.0))))))))
         (cand-pl (if use-sql (cdr sql-pair) (cdr mem-ok)))
         (cand-ts (if use-sql sql-ts (or (car mem-ok) 0.0)))
         (valid-kl (and cand-pl
                        (egaf-market-api--validate-and-patch-kline
                         app symbol period cand-pl cand-ts live-q))))
    (when (and valid-kl client)
      (egaf-market-api--cache-put client ckey valid-kl))
    valid-kl))

(defun egaf-market-api-reveal-sync (app)
  "Flush stashed updates and heal active chart/quotes when APP surfaces."
  (when (and (egaf-live-p app)
             (not (egaf-untracked (egaf-get app :paused)))
             (not (egaf-untracked (egaf-get app :live-simulating))))
    (egaf-market-api-flush-bg-if-visible app t)
    (let ((client (egaf-untracked (egaf-get app :client))))
      (when (and (egaf-market-client-p client)
                 (not (egaf-market-client-mock-p client))
                 (not (egaf-market-client-starting-proc client))
                 (plist-get (egaf-market-api-node-info) :ok))
        (let* ((now (float-time))
               (sym (egaf-untracked (egaf-get app :selected-symbol)))
               (per (egaf-untracked (egaf-get app :period)))
               (adj (egaf-untracked (egaf-get app :adj)))
               (cur-kl (egaf-untracked (egaf-get app :kline)))
               (lq (egaf-untracked (egaf-get app :live-quote)))
               (hist-intra-p (and (equal per "1d")
                                  (egaf-untracked (egaf-get app :intraday-date))))
               (kl-current-p
                (and (consp cur-kl)
                     (if hist-intra-p
                         (consp (plist-get cur-kl :bars))
                       (egaf-market-api--validate-and-patch-kline
                        app sym per cur-kl now lq)))))
          ;; If active chart lagged while hidden/asleep (e.g. stopped at 11:20
          ;; when revealed during 11:33 lunch break), clear stale bars immediately
          ;; so the user never sees frozen pre-break data!
          (unless kl-current-p
            (when (consp cur-kl)
              (egaf-batch
                (egaf-set app :kline (plist-put (copy-sequence cur-kl) :bars nil))
                (egaf-set app :kline-bars nil))))
          (when (or (not kl-current-p)
                    (>= (- now (egaf-market-client-last-reveal-sync-ts client)) 2.5))
            (setf (egaf-market-client-last-reveal-sync-ts client) now)
            (let ((bms (or (egaf-untracked (egaf-get app :benchmark-symbols))
                           egaf-market-api-default-benchmarks))
                  (bkind (egaf-untracked (egaf-get app :board-kind)))
                  (tab (egaf-untracked (egaf-get app :tab)))
                  (rgen (egaf-market-client-kline-gen client)))
              (egaf-market-api-call
               client "poll"
               (list :symbol sym :period per :adj adj :days 360
                     :include_auction
                     (if (egaf-market-api-want-auction-p app sym per) t :false)
                     :indicator_cfg (egaf-market-api-indicator-cfg app)
                     :benchmarks (vconcat bms)
                     :pinned_symbols (vconcat (or (egaf-untracked (egaf-get app :pinned-symbols)) nil))
                     :board_kind bkind
                     :include_sectors (eq tab 'boards)
                     :force_quotes t
                     :ensure_stream t
                     :attach_stream :false
                     :skip_kline_when_streaming :false)
               (lambda (ok data _err)
                 (when (and ok (egaf-live-p app))
                   (egaf-market-api-apply-dashboard app data t rgen))))
              (egaf-market-api-ensure-dock-ticks app sym)
              (egaf-market-api-load-stock-brief app sym)
              (unless (egaf-market-api--full-f5-p
                       sym (egaf-untracked (egaf-get app :live-f5)))
                (egaf-market-api-request-f5 app sym)))))))))

(defun egaf-market-api--quote-prev-close (q)
  "Extract or derive reliable previous close price from quote plist Q."
  (when (consp q)
    (let ((pc (plist-get q :prev_close))
          (lst (plist-get q :last))
          (chg (plist-get q :change)))
      (cond
       ((and (numberp pc) (> pc 0.0)) (float pc))
       ((and (numberp lst) (> lst 0.0) (numberp chg) (> (- lst chg) 0.0))
        (float (- lst chg)))
       (t nil)))))

(defun egaf-market-api--full-f5-p (symbol f5-pl)
  "Return non-nil when F5-PL carries complete extended valuation & flow fields."
  (and (consp f5-pl)
       (plist-get f5-pl :_full_f5)
       (let ((cn-eq-p (and (stringp symbol)
                           (string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" symbol)
                           (not (string-match-p "\\`\\(sh000\\|sz399\\|bj899\\|sh5[168]\\|sz1[56]\\)" symbol)))))
         (if cn-eq-p
             (and (or (plist-get f5-pl :total_shares)
                      (plist-get f5-pl :pe_dyn))
                  (plist-get f5-pl :chg_5d)
                  (or (numberp (plist-get f5-pl :main_in))
                      (numberp (plist-get f5-pl :main_inflow))))
           (or (consp (plist-get f5-pl :asks))
               (plist-get f5-pl :pe_ttm)
               (plist-get f5-pl :chg_3d)
               (plist-get f5-pl :chg_5d))))))

(defun egaf-market-api-request-f5 (app &optional symbol)
  "Fetch complete `f5' snapshot (book, stage returns & 4-tier flow) in parallel."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (sym (or symbol (egaf-untracked (egaf-get app :selected-symbol)))))
      (when (and (egaf-market-client-p client)
                 (not (egaf-market-client-mock-p client))
                 (stringp sym) (not (string-empty-p sym)))
        (let ((gen (cl-incf (egaf-market-client-f5-gen client))))
          (egaf-set app :f5-loading t)
          (egaf-market-api-call
           client "f5" (list :symbol sym)
           (lambda (ok f5-data _err)
             (when (and (egaf-live-p app)
                        (= gen (egaf-market-client-f5-gen client))
                        (equal (egaf-untracked (egaf-get app :selected-symbol)) sym))
               (if (and ok (consp f5-data))
                   (let* ((lq (egaf-untracked (egaf-get app :live-quote)))
                          (eff-q (and (equal (plist-get lq :symbol) sym) lq))
                          (merged (egaf-market-api--derive-instant-f5
                                   sym eff-q
                                   (egaf-market-api--merge-f5
                                    (egaf-untracked (egaf-get app :live-f5))
                                    f5-data)))
                          (cur-kl (egaf-untracked (egaf-get app :kline))))
                     (when (and (consp cur-kl) (equal (plist-get cur-kl :symbol) sym))
                       (plist-put cur-kl :f5 merged))
                     (egaf-batch
                       (egaf-set app :f5-loading nil)
                       (egaf-set app :live-f5 merged)
                       (when-let* ((tks (plist-get merged :ticks)))
                         (when (equal (egaf-untracked (egaf-get app :dock-ticks-sym)) sym)
                           (egaf-set app :dock-ticks
                                     (egaf-market-api--merge-newest-ticks
                                      tks (egaf-untracked (egaf-get app :dock-ticks))))))))
                 (egaf-set app :f5-loading nil))))))))))

(defun egaf-market-api-select-symbol (app symbol &optional period adj force-reload)
  "Switch active chart view on APP to SYMBOL with optional PERIOD and ADJ."
  (when (and (egaf-live-p app) (stringp symbol) (not (string-empty-p symbol)))
    (let ((layout (egaf-untracked (egaf-get app :chart-layout '1x1)))
          (gfocus (or (egaf-untracked (egaf-get app :grid-focus)) 0)))
      (if (and (null period) (null adj) (not force-reload)
               (memq layout '(1x2 2x2)) (> gfocus 0))
          (let ((gsyms (copy-sequence (or (egaf-untracked (egaf-get app :grid-symbols))
                                          (list "sh601899" "sh000300" "hk00700" "yh_NVDA")))))
            (when (< gfocus (length gsyms))
              (setf (nth gfocus gsyms) symbol)
              (egaf-set app :grid-symbols gsyms)
              (egaf-market-api-load-grid-cell app gfocus symbol)))
        (let* ((client (egaf-untracked (egaf-get app :client)))
               (cur-kl (egaf-untracked (egaf-get app :kline)))
               ;; Derive `prev-sym' from `:committed-symbol' (falling back to
               ;; `cur-kl' `:symbol' or `:overlays-owner') rather than
               ;; `:selected-symbol', because `egaf-ui-data-table' `:bind
               ;; :selected-symbol' pre-mutates `:selected-symbol' before
               ;; invoking `:on-select'!
               (prev-sym (or (egaf-untracked (egaf-get app :committed-symbol))
                             (plist-get cur-kl :symbol)
                             (egaf-untracked (egaf-get app :overlays-owner))))
               (prev-per (egaf-untracked (egaf-get app :period)))
               (prev-adj (egaf-untracked (egaf-get app :adj)))
               (same-sym-p (and (stringp prev-sym) (equal symbol prev-sym)))
               (was-hist-1d-p (not (null (egaf-untracked (egaf-get app :intraday-date)))))
               (eff-period (or period prev-per "1D"))
               (eff-adj (or adj prev-adj "qfq"))
               (view-changed (or force-reload
                                 was-hist-1d-p
                                 (not (and same-sym-p
                                           (equal eff-period prev-per)
                                           (equal eff-adj prev-adj)))))
               (already-loaded-p (and (not view-changed)
                                      (consp cur-kl)
                                      (equal (plist-get cur-kl :symbol) symbol)
                                      (equal (plist-get cur-kl :period) eff-period)
                                      (consp (egaf-untracked (egaf-get app :kline-bars))))))
          (if already-loaded-p
              ;; Clicking the already-active period tab (e.g. clicking `分时' when
              ;; already viewing `分时') simply resets pan/ruler without replacing
              ;; live SSE bars or firing a redundant `kline' RPC.
              (egaf-batch
                (egaf-set app :last-interact-ts (float-time))
                (egaf-set app :chart-offset 0)
                (egaf-set app :chart-offset-float 0.0)
                (egaf-set app :ruler-a nil)
                (egaf-set app :ruler-b nil))
            (let* ((ind-preset (or (egaf-untracked (egaf-get app :indicator-preset)) 'classic))
                   (ind-cfg (egaf-market-api-indicator-cfg app))
                   (ckey (egaf-market-api--kline-cache-key app symbol eff-period eff-adj))
                   (raw-lq (egaf-untracked (egaf-get app :live-quote)))
                   (raw-lf5 (egaf-untracked (egaf-get app :live-f5)))
                   (cur-live-q (and same-sym-p (equal (plist-get raw-lq :symbol) symbol) raw-lq))
                   (sql-f5-pair (unless (and same-sym-p (equal (plist-get raw-lf5 :symbol) symbol) raw-lf5)
                                  (egaf-market-api--read-local-orderbook symbol)))
                   (snap-p (egaf-untracked (egaf-get app :is-snapshot)))
                   (wl-q (and (not snap-p)
                              (cl-find symbol
                                       (append (egaf-untracked (egaf-get app :watchlist))
                                               (egaf-untracked (egaf-get app :benchmarks))
                                               (egaf-untracked (egaf-get app :pinned-quotes)))
                                       :test #'equal :key (lambda (r) (plist-get r :symbol)))))
                   (ov-q (unless (or cur-live-q wl-q)
                           (let ((tbl (egaf-market-api--read-local-overview-map (list symbol))))
                             (and tbl (gethash symbol tbl)))))
                   (fresh-live-q (or cur-live-q wl-q ov-q))
                   (ref-prev (or (egaf-market-api--quote-prev-close cur-live-q)
                                 (egaf-market-api--quote-prev-close wl-q)))
                   (clk (egaf-market-api--session-clock symbol app fresh-live-q))
                   (closed-or-lunch-p (memq (plist-get clk :phase) '(closed lunch-break)))
                   (clean-sql-f5 (and (cdr sql-f5-pair)
                                      (egaf-market-api--strip-stale-session-f5
                                       symbol (cdr sql-f5-pair)
                                       (and (not closed-or-lunch-p)
                                            (not (car sql-f5-pair))))))
                   (f5-fresh-p (or (and same-sym-p
                                        (equal (plist-get raw-lf5 :symbol) symbol)
                                        (egaf-market-api--full-f5-p symbol raw-lf5))
                                   (and (car sql-f5-pair)
                                        (egaf-market-api--full-f5-p symbol clean-sql-f5))))
                   (eff-live-f5
                    (egaf-market-api--derive-instant-f5
                     symbol fresh-live-q
                     (if (and same-sym-p (equal (plist-get raw-lf5 :symbol) symbol) raw-lf5)
                         raw-lf5
                       clean-sql-f5)))
                   (current-kl (egaf-market-api--best-current-kline
                                app client ckey symbol eff-period eff-adj ind-cfg
                                fresh-live-q eff-live-f5))
                   (hit (when current-kl (cons (float-time) current-kl)))
                   (hit-f5-fresh-p (or f5-fresh-p
                                       (and current-kl
                                            closed-or-lunch-p
                                            (egaf-market-api--full-f5-p
                                             symbol (plist-get current-kl :f5)))))
                   (need-f5-rpc-p (and (or (not same-sym-p)
                                           (not (egaf-market-api--full-f5-p symbol eff-live-f5)))
                                       (not hit-f5-fresh-p)
                                       (not (egaf-market-client-mock-p client))))
                   (fresh-hit-p (not (null hit)))
                   (gen (cl-incf (egaf-market-client-kline-gen client))))
              ;; Cancel any pending prefetch timer immediately so user clicks get 100% priority
              (when (and (egaf-market-client-p client)
                         (timerp (egaf-market-client-prefetch-timer client)))
                (ignore-errors (cancel-timer (egaf-market-client-prefetch-timer client)))
                (setf (egaf-market-client-prefetch-timer client) nil))
              ;; Cancel any deferred drag bars belonging to the previous view
              (when (and view-changed (egaf-market-client-p client))
                (setf (egaf-market-client-deferred-tail client) nil))
              ;; Flush outgoing symbol's latest live quote into `:watchlist' before switching
              ;; so its row in the left panel never snaps backward when clicking another stock.
              (when (and prev-sym (not same-sym-p))
                (let* ((wl (egaf-untracked (egaf-get app :watchlist)))
                       (merged (and wl (egaf-market-api--merge-active-quote-into-wl app wl))))
                  (when (and merged (not (equal merged wl)))
                    (egaf-set app :watchlist merged))))
              (egaf-batch
                (egaf-set app :last-interact-ts (float-time))
                (egaf-set app :live-simulating nil)
                (egaf-set app :price-flash nil)
                (egaf-set app :loading (and (null hit) (not (egaf-market-client-mock-p client)) t))
                (egaf-set app :selected-symbol symbol)
                (egaf-set app :committed-symbol symbol)
                (egaf-set app :intraday-date nil)
                (when (not same-sym-p)
                  (egaf-set app :intraday-dates nil))
                (egaf-set app :period eff-period)
                (unless (member eff-period '("1d" "5d"))
                  (egaf-set app :last-candle-period eff-period))
                (egaf-set app :adj eff-adj)
                (egaf-set app :ticket-symbol symbol)
                (when (not same-sym-p)
                  (egaf-set app :ticket-price "")
                  (egaf-set app :f5-tick-offset 0)
                  (egaf-set app :dock-ticks-sym symbol)
                  (egaf-set app :dock-ticks nil)
                  ;; Comparison overlays belong strictly to the symbol they were
                  ;; added on: save outgoing manual overlays + locked anchor date
                  ;; under their owner and restore `symbol''s own overlays.
                  (let ((ov-owner (or (egaf-untracked (egaf-get app :overlays-owner))
                                      prev-sym)))
                    (when (and ov-owner (not (equal ov-owner symbol)))
                      (egaf-market-api--store-symbol-overlays
                       app ov-owner
                       (egaf-untracked (egaf-get app :overlays))
                       (egaf-untracked (egaf-get app :overlay-anchor-day)))))
                  (let* ((saved-ovls (egaf-market-api--lookup-symbol-overlays app symbol))
                         (saved-anc (and saved-ovls
                                         (equal eff-period prev-per)
                                         (cdr (assoc symbol
                                                     (egaf-untracked
                                                      (egaf-get app :overlay-anchors-by-symbol))))))
                         (restored
                          (mapcar (lambda (o)
                                    (let* ((okl (plist-get o :kline))
                                           (kper (plist-get okl :period)))
                                      (if (and okl (equal kper eff-period))
                                          o
                                        (plist-put (copy-sequence o) :kline nil))))
                                  saved-ovls))
                         (first-o (car restored)))
                    (egaf-set app :overlays-owner symbol)
                    (egaf-set app :overlay-anchor-day saved-anc)
                    (egaf-set app :overlays restored)
                    (egaf-set app :overlay-symbol (plist-get first-o :symbol))
                    (egaf-set app :overlay-label (plist-get first-o :label))
                    (egaf-set app :overlay-kline (plist-get first-o :kline))
                    (egaf-set app :overlay-auto-p (plist-get first-o :auto-p))))
                (when (and same-sym-p (not (equal eff-period prev-per)))
                  (egaf-set app :overlay-anchor-day nil))
                (when view-changed
                  (egaf-set app :chart-offset 0)
                  (egaf-set app :chart-offset-float 0.0)
                  (egaf-set app :ruler-a nil)
                  (egaf-set app :ruler-b nil))
                (if hit
                    (let ((kl-data (copy-sequence (cdr hit))))
                      ;; Preserve fresher live quote, F5, and reliable `prev_close'
                      (when fresh-live-q
                        (setq kl-data (plist-put kl-data :quote
                                                 (egaf-market-api--merge-fresh-quote
                                                  (plist-get kl-data :quote) fresh-live-q))))
                      (when (and (equal eff-period "1d") ref-prev)
                        (setq kl-data (plist-put kl-data :prev_close ref-prev)))
                      (if eff-live-f5
                          (setq kl-data (plist-put kl-data :f5
                                                   (egaf-market-api--merge-f5
                                                    (egaf-market-api--strip-stale-session-f5
                                                     symbol (plist-get kl-data :f5)
                                                     (and (not closed-or-lunch-p)
                                                          (not hit-f5-fresh-p)))
                                                    eff-live-f5)))
                        (unless hit-f5-fresh-p
                          (setq kl-data (plist-put kl-data :f5 nil))))
                      (egaf-market-api-sync-live-kline app kl-data)
                      (when (not same-sym-p)
                        (when-let* ((q (plist-get kl-data :quote))
                                    (px (plist-get q :last)))
                          (egaf-set app :ticket-price (format "%g" px)))))
                  ;; Cache miss or behind exchange clock: atomically clear old bars
                  ;; so stale bars NEVER flash before current real-time bars arrive!
                  (let* ((seed-q (or fresh-live-q
                                     (list :symbol symbol
                                           :name (or (egaf-market-api-lookup-symbol-name symbol)
                                                     symbol))))
                         (seed-f5 eff-live-f5)
                         (mode-str (if (member eff-period '("1d" "5d")) "intraday" "candle"))
                         (seed-prev (when (equal eff-period "1d") ref-prev)))
                    (egaf-set app :kline
                              (list :symbol symbol
                                    :name (or (plist-get seed-q :name) symbol)
                                    :period eff-period
                                    :adj eff-adj
                                    :mode mode-str
                                    :prev_close seed-prev
                                    :quote seed-q
                                    :f5 seed-f5
                                    :bars nil))
                    (egaf-set app :kline-bars nil)
                    (egaf-set app :live-quote seed-q)
                    (egaf-set app :live-f5 seed-f5)
                    (when (and (not same-sym-p) (numberp (plist-get seed-q :last)))
                      (egaf-set app :ticket-price (format "%g" (plist-get seed-q :last)))))))
              (when (not same-sym-p)
                (egaf-set app :concepts-expanded nil)
                (egaf-set app :f5-loading need-f5-rpc-p)
                (egaf-market-api-ensure-dock-ticks app symbol)
                (egaf-market-api-ai-on-symbol-switch app symbol)
                (let ((local-br (egaf-market-api--strip-stale-session-brief
                                 symbol
                                 (cdr (egaf-market-api--read-local-dataset
                                       (format "brief:%s" symbol) 120.0)))))
                  (egaf-set app :stock-brief local-br)
                  (egaf-market-api--maybe-auto-overlay app symbol local-br)
                  (egaf-market-api-load-stock-brief app symbol))
                (when (or (eq (egaf-untracked (egaf-get app :tab)) 'f9)
                          (memq (egaf-untracked (egaf-get app :f5-sub))
                                '(news ann reports finance profile)))
                  (egaf-market-api-load-f9 app symbol)))
              (if hit
                  (progn
                    (egaf-market-api-stream-subscribe app symbol eff-period eff-adj)
                    (run-hook-with-args 'egaf-market-data-hook app)
                    (egaf-market-api--schedule-period-prefetch
                     app symbol eff-period eff-adj ind-preset ind-cfg))
                (run-hook-with-args 'egaf-market-data-hook app))
              (when (and (or (not same-sym-p)
                             (not (equal eff-period prev-per)))
                         (consp (egaf-untracked (egaf-get app :overlays))))
                (egaf-market-api-reload-overlays app))
              (when (memq layout '(1x2 2x2))
                (let ((gs (copy-sequence (or (egaf-untracked (egaf-get app :grid-symbols))
                                             '("sh601899" "hk00700" "yh_NVDA" "sh000300")))))
                  (setf (nth 0 gs) symbol)
                  (egaf-set app :grid-symbols gs))
                (egaf-market-api-load-grid-cell app 0 symbol eff-period))
              (when (eq layout 'mtf)
                (egaf-market-api-load-grid-cell app 0 symbol "1d")
                (egaf-market-api-load-grid-cell app 1 symbol "1D")
                (egaf-market-api-load-grid-cell app 2 symbol "1W"))
              (when need-f5-rpc-p
                (egaf-market-api-request-f5 app symbol))
              (unless (and fresh-hit-p (not (egaf-market-client-mock-p client)))
                (if (and hit (egaf-market-client-mock-p client))
                    (when (eq (egaf-untracked (egaf-get app :tab)) 'f9)
                      (egaf-market-api-load-f9 app (or (plist-get (cdr hit) :symbol) symbol)))
                  (egaf-market-api-call
                   client "kline"
                   (list :symbol symbol :period eff-period :adj eff-adj :days 360
                         :include_f5 (if (or same-sym-p need-f5-rpc-p) :false t)
                         :include_auction
                         (if (egaf-market-api-want-auction-p app symbol eff-period)
                             t :false)
                         :include_prepost
                         (if (egaf-market-api-want-us-prepost-p app symbol eff-period)
                             t :false)
                         :indicator_cfg ind-cfg)
                   (lambda (ok data err)
                     (when (and (egaf-live-p app)
                                (= gen (egaf-market-client-kline-gen client)))
                       (if ok
                           (let* ((rsym (or (plist-get data :symbol) symbol))
                                  (merged-data (copy-sequence data))
                                  (lf5 (egaf-untracked (egaf-get app :live-f5)))
                                  (best-f5 (egaf-market-api--derive-instant-f5
                                            rsym (plist-get merged-data :quote)
                                            (egaf-market-api--merge-f5
                                             (and lf5 (equal (plist-get lf5 :symbol) rsym) lf5)
                                             (plist-get merged-data :f5)))))
                             (when best-f5
                               (setq merged-data (plist-put merged-data :f5 best-f5)))
                             (egaf-market-api--cache-put client ckey merged-data)
                             (unless (equal rsym symbol)
                               (egaf-market-api--cache-put
                                client (egaf-market-api--kline-cache-key app rsym eff-period eff-adj)
                                merged-data))
                             (egaf-batch
                               (egaf-set app :loading nil)
                               (egaf-market-api-sync-live-kline app merged-data)
                               (egaf-set app :selected-symbol rsym)
                               (egaf-set app :committed-symbol rsym)
                               (egaf-set app :ticket-symbol rsym)
                               (when-let* ((q (plist-get merged-data :quote))
                                           (px (plist-get q :last)))
                                 (when (string-empty-p (or (egaf-untracked (egaf-get app :ticket-price)) ""))
                                   (egaf-set app :ticket-price (format "%g" px))))
                               (when-let* ((f5 (plist-get merged-data :f5))
                                           (tks (plist-get f5 :ticks)))
                                 (when (equal (egaf-untracked (egaf-get app :dock-ticks-sym)) rsym)
                                   (egaf-set app :dock-ticks
                                             (egaf-market-api--merge-newest-ticks
                                              tks (egaf-untracked (egaf-get app :dock-ticks)))))))
                             (unless (equal (egaf-untracked (egaf-get app :dock-ticks-sym)) rsym)
                               (egaf-market-api-ensure-dock-ticks app rsym))
                             (egaf-market-api-stream-subscribe app rsym eff-period eff-adj)
                             (egaf-market-api--schedule-period-prefetch
                              app rsym eff-period eff-adj ind-preset ind-cfg)
                             (run-hook-with-args 'egaf-market-data-hook app)
                             (when (and (egaf-untracked (egaf-get app :backtest-open))
                                        (not (member eff-period '("1d" "5d"))))
                               (egaf-market-api-run-backtest app))
                             (when (eq (egaf-untracked (egaf-get app :tab)) 'f9)
                               (egaf-market-api-load-f9 app rsym)))
                         (egaf-set app :loading nil)
                         (unless (or hit
                                     (and (equal (plist-get (egaf-untracked (egaf-get app :kline)) :symbol)
                                                 symbol)
                                          (plist-get (egaf-untracked (egaf-get app :kline)) :bars)))
                           (egaf-ui-notify app (format "行情暂未就绪: %s" err)
                                        :variant 'warning :placement 'top-center)))))))))))))))

(defun egaf-market-api--normalize-auto-overlay (val)
  "Normalize `egaf-market-auto-overlay' VAL into `nil'/`industry'/`leader'/`both'."
  (cond ((memq val '(industry leader both)) val)
        (val 'industry)
        (t nil)))

(defun egaf-market-api--resolve-local-auto-targets (sym &optional brief-pl)
  "Resolve `(:industry (SYM . LABEL) :leader (SYM . LABEL))' for SYM in `< 1 ms'.
Uses BRIEF-PL when available and falls back directly to local `market.sqlite'."
  (let ((ind-pair nil)
        (ldr-pair nil))
    (when (consp brief-pl)
      (let* ((bds (or (plist-get brief-pl :industry_boards)
                      (cl-remove-if-not
                       (lambda (b) (equal (plist-get b :kind) "industry"))
                       (plist-get brief-pl :boards))))
             (bd (cl-find-if
                  (lambda (b)
                    (let ((c (plist-get b :code)))
                      (and (stringp c) (string-match-p "\\`[Bb][Kk][0-9]+\\'" c))))
                  bds))
             (lp (plist-get brief-pl :leader_peer))
             (lsym (and (consp lp) (plist-get lp :symbol))))
        (when bd
          (let ((bc (plist-get bd :code)))
            (setq ind-pair (cons (downcase bc) (or (plist-get bd :name) bc)))))
        (when (and (stringp lsym) (not (string-empty-p lsym))
                   (not (equal lsym sym)))
          (setq ldr-pair (cons lsym (or (plist-get lp :name) lsym))))))
    (when (or (null ind-pair) (null ldr-pair))
      (let ((db (egaf-market-api--open-local-db)))
        (when (and (egaf-db-live-p db)
                   (>= (egaf-market-api--db-schema-version db) 13))
          (unless ind-pair
            (let ((row (or (car (ignore-errors
                                  (egaf-db-query
                                   db
                                   "SELECT board_code, board_name FROM v_security_boards
                                    WHERE symbol = ? AND board_kind = 'industry'
                                      AND board_code GLOB 'BK[0-9]*'
                                    ORDER BY is_primary DESC LIMIT 1"
                                   (list sym))))
                           (car (ignore-errors
                                  (egaf-db-query
                                   db
                                   "SELECT b.board_code, b.name
                                    FROM v_security_overview v
                                    JOIN boards b ON b.name = v.industry_name AND b.kind = 'industry'
                                    WHERE v.symbol = ? AND b.board_code GLOB 'BK[0-9]*'
                                    LIMIT 1"
                                   (list sym)))))))
              (when (and (stringp (nth 0 row)) (not (string-empty-p (nth 0 row))))
                (setq ind-pair (cons (downcase (nth 0 row))
                                     (or (nth 1 row) (nth 0 row)))))))
          (unless ldr-pair
            (let ((prow (or (car (ignore-errors
                                   (egaf-db-query
                                    db
                                    "SELECT p.symbol, p.name FROM v_security_overview p
                                     WHERE p.market = 'CN' AND p.asset_type = 'equity'
                                       AND p.industry_name = (SELECT industry_name FROM v_security_overview WHERE symbol = ? LIMIT 1)
                                       AND p.industry_name != ''
                                       AND p.symbol != ? AND p.last > 0
                                     ORDER BY p.change_pct DESC, p.amount DESC LIMIT 1"
                                    (list sym sym))))
                            (and ind-pair
                                 (car (ignore-errors
                                        (egaf-db-query
                                         db
                                         "SELECT q.symbol, s.name
                                          FROM board_members bm
                                          JOIN security_quotes q ON q.symbol = bm.symbol
                                          JOIN securities s ON s.symbol = bm.symbol
                                          WHERE bm.board_code = ? AND bm.symbol != ? AND q.last > 0
                                          ORDER BY q.change_pct DESC, q.amount DESC LIMIT 1"
                                         (list (upcase (car ind-pair)) sym))))))))
              (when (and (stringp (nth 0 prow)) (not (string-empty-p (nth 0 prow))))
                (setq ldr-pair (cons (nth 0 prow)
                                     (or (nth 1 prow) (nth 0 prow))))))))))
    ;; Mock backend deterministic fallback when SQLite is inactive
    (when (and (null ind-pair) (eq egfx-default-backend 'mock))
      (setq ind-pair (cons "bk0478" "有色金属")))
    (when (and (null ldr-pair) (eq egfx-default-backend 'mock)
               (not (equal sym "sh600547")))
      (setq ldr-pair (cons "sh600547" "山东黄金")))
    (list :industry ind-pair :leader ldr-pair)))

(defun egaf-market-api--maybe-auto-overlay (app sym &optional brief-pl)
  "Reconcile automatic industry/leader comparison overlays for SYM onto APP.
Supports `'industry', `'leader', and `'both' while preserving manual overlays."
  (when (and (egaf-live-p app)
             (stringp sym) (not (string-empty-p sym))
             (equal (egaf-untracked (egaf-get app :selected-symbol)) sym))
    (let* ((mode (egaf-market-api--normalize-auto-overlay
                  (egaf-untracked (egaf-get app :auto-overlay))))
           (ov-owner (egaf-untracked (egaf-get app :overlays-owner)))
           (cur0 (and (or (null ov-owner) (equal ov-owner sym))
                      (egaf-untracked (egaf-get app :overlays))))
           (manual (cl-remove-if (lambda (o) (plist-get o :auto-p)) cur0)))
      (if (null mode)
          (when (/= (length manual) (length cur0))
            (egaf-market-api--commit-overlays app manual sym))
        (let* ((targets (egaf-market-api--resolve-local-auto-targets sym brief-pl))
               (ind-p (plist-get targets :industry))
               (ldr-p (plist-get targets :leader))
               (wanted nil))
          (when (and (memq mode '(industry both)) ind-p)
            (push (cons (car ind-p) (cdr ind-p)) wanted))
          (when (and (memq mode '(leader both)) ldr-p
                     (not (assoc (car ldr-p) wanted)))
            (push (cons (car ldr-p) (cdr ldr-p)) wanted))
          (setq wanted (nreverse wanted))
          (let ((per (or (egaf-untracked (egaf-get app :period)) "1D"))
                (built (copy-sequence manual))
                (to-fetch nil))
            (dolist (pair wanted)
              (let* ((osym (car pair))
                     (olbl (cdr pair))
                     (prev-o (cl-find osym cur0 :test #'equal
                                      :key (lambda (o) (plist-get o :symbol))))
                     (on-man (cl-find osym built :test #'equal
                                      :key (lambda (o) (plist-get o :symbol)))))
                (unless on-man
                  (let* ((col (or (plist-get prev-o :color)
                                  (egaf-market-api--pick-overlay-color built)))
                         (kl (plist-get prev-o :kline))
                         (ent (list :symbol osym :label olbl :color col
                                    :auto-p t :kline kl)))
                    (setq built (append built (list ent)))
                    (unless (and (consp kl) (consp (plist-get kl :bars)))
                      (push osym to-fetch))))))
            (unless (equal (mapcar (lambda (o) (plist-get o :symbol)) built)
                           (mapcar (lambda (o) (plist-get o :symbol)) cur0))
              (egaf-market-api--commit-overlays app built sym))
            (dolist (fsym (nreverse to-fetch))
              (egaf-market-api--fetch-overlay-entry app fsym per sym))))))))

(defun egaf-market-api-load-stock-brief (app &optional symbol)
  "Hydrate and refresh Eastmoney-style deep stock brief & intraday flow on APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (sym (or symbol (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (mem-hit (egaf-market-api--cache-get client (format "brief:%s" sym)))
           (sql-hit (unless mem-hit
                      (egaf-market-api--read-local-dataset (format "brief:%s" sym) 35.0)))
           (raw-cached (or (cdr mem-hit) (cdr sql-hit)))
           (cached-pl (and raw-cached
                           (egaf-market-api--strip-stale-session-brief sym raw-cached)))
           (v2-p (>= (or (plist-get cached-pl :schema) 0) 6))
           (fresh-p (and v2-p
                         (or (and mem-hit (< (- (float-time) (car mem-hit)) 25.0))
                             (car sql-hit))))
           (need-rpc-p (not (and fresh-p (not (egaf-market-client-mock-p client)))))
           (gen (and (egaf-market-client-p client)
                     (cl-incf (egaf-market-client-brief-gen client)))))
      (egaf-batch
        (if (and cached-pl (equal (plist-get cached-pl :symbol) sym))
            (egaf-set app :stock-brief cached-pl)
          (unless (equal (plist-get (egaf-untracked (egaf-get app :stock-brief)) :symbol) sym)
            (egaf-set app :stock-brief nil)))
        (egaf-set app :brief-loading (and need-rpc-p (not (egaf-market-client-mock-p client)) t)))
      (when (and cached-pl (equal (plist-get cached-pl :symbol) sym))
        (egaf-market-api--maybe-auto-overlay app sym cached-pl))
      (when need-rpc-p
        (egaf-market-api-call
         client "stock_brief" (list :symbol sym)
         (lambda (ok data _err)
           (when (and (egaf-live-p app)
                      (or (null gen) (= gen (egaf-market-client-brief-gen client)))
                      (equal (egaf-untracked (egaf-get app :selected-symbol)) sym))
             (egaf-batch
               (egaf-set app :brief-loading nil)
               (when (and ok data)
                 (egaf-market-api--cache-put client (format "brief:%s" sym) data)
                 (egaf-set app :stock-brief data)))
             (when (and ok data)
               (egaf-market-api--maybe-auto-overlay app sym data)))))))))

(defun egaf-market-api-load-f9 (app &optional symbol)
  "Fetch deep F9 company fundamentals, financials, and shareholders onto APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (sym (or symbol (egaf-untracked (egaf-get app :selected-symbol)) "sh603259"))
           (ckey (format "f9:%s" sym))
           (mem-hit (egaf-market-api--cache-get client ckey))
           (sql-hit (unless mem-hit (egaf-market-api--read-local-f9 sym)))
           (hit (or mem-hit
                    (when sql-hit
                      (egaf-market-api--cache-put client ckey (cdr sql-hit))
                      (cons (if (and (car sql-hit)
                                     (>= (or (plist-get (cdr sql-hit) :schema) 0) 4))
                                (float-time)
                              0.0)
                            (cdr sql-hit)))))
           (cur-f9 (egaf-untracked (egaf-get app :f9-data)))
           (gen (cl-incf (egaf-market-client-f9-gen client))))
      (egaf-batch
        (egaf-set app :last-interact-ts (float-time))
        (if hit
            (progn
              (egaf-set app :f9-data (cdr hit))
              (egaf-set app :f9-loading nil))
          (unless (equal (plist-get cur-f9 :symbol) sym)
            (egaf-set app :f9-data nil))
          (egaf-set app :f9-loading t)))
      (unless (and hit (< (- (float-time) (car hit)) 25.0))
        (egaf-market-api-call
         client "f9" (list :symbol sym)
         (lambda (ok data err)
           (when (and (egaf-live-p app)
                      (= gen (egaf-market-client-f9-gen client)))
             (egaf-batch
               (egaf-set app :f9-loading nil)
               (if ok
                   (progn
                     (egaf-market-api--cache-put client ckey data)
                     (egaf-set app :f9-data data))
                 (unless hit
                   (egaf-ui-notify app (format "F9 资料暂未就绪: %s" err)
                                :variant 'warning :placement 'top-center)))))))))))

(defun egaf-market-api-refresh-screener-preview (app &optional symbol period)
  "Load linked mini-chart K-line for Screener's selected SYMBOL on APP."
  (when (egaf-live-p app)
    (let* ((rows (plist-get (egaf-untracked (egaf-get app :scr-data)) :rows))
           (sym (or symbol
                    (egaf-untracked (egaf-get app :scr-selected-sym))
                    (plist-get (car rows) :symbol)))
           (per (or period
                    (egaf-untracked (egaf-get app :scr-preview-period))
                    "1D")))
      (when (and (stringp sym) (not (string-empty-p sym)))
        (egaf-batch
          (egaf-set app :scr-selected-sym sym)
          (egaf-set app :scr-preview-period per))
        (when (egaf-untracked (egaf-get app :screener-preview))
          (egaf-market-api-load-preview-kline
           app sym per
           (lambda (_ok data)
             (when (and (egaf-live-p app)
                        (equal (egaf-untracked (egaf-get app :scr-selected-sym)) sym)
                        (equal (egaf-untracked (egaf-get app :scr-preview-period)) per))
               (egaf-set app :scr-preview-kline data)))))))))

(defun egaf-market-api-load-screener (app &optional overrides)
  "Fetch multi-factor Eastmoney screener / board constituents onto APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (preset (or (plist-get overrides :preset)
                       (egaf-untracked (egaf-get app :scr-preset)) "cn_inflow"))
           (bcode (if (plist-member overrides :board_code)
                      (plist-get overrides :board_code)
                    (egaf-untracked (egaf-get app :scr-board-code))))
           (bname (if (plist-member overrides :board_name)
                      (plist-get overrides :board_name)
                    (egaf-untracked (egaf-get app :scr-board-name))))
           (pct-bkt (cond
                     ((plist-member overrides :pct_bucket)
                      (plist-get overrides :pct_bucket))
                     ((plist-member overrides :preset)
                      nil)
                     (t (egaf-untracked (egaf-get app :scr-pct-bucket)))))
           (mcap (or (plist-get overrides :mcap)
                     (egaf-untracked (egaf-get app :scr-mcap)) "all"))
           (pe (or (plist-get overrides :pe)
                   (egaf-untracked (egaf-get app :scr-pe)) "all"))
           (chg (or (plist-get overrides :chg)
                    (egaf-untracked (egaf-get app :scr-chg)) "all"))
           (turn (or (plist-get overrides :turn)
                     (egaf-untracked (egaf-get app :scr-turn)) "all"))
           (ckey (format "scr4:%s:%s:%s:%s:%s:%s:%s:%s"
                         preset (or bcode "") (or bname "") (or pct-bkt "")
                         mcap pe chg turn))
           (ds-key (cond
                    ((and (equal preset "cbond")
                          (string-empty-p (or bcode ""))
                          (string-empty-p (or bname "")))
                     "scr2:cbond::::all:all:all:all")
                    ((string-empty-p (or pct-bkt ""))
                     (format "scr3:%s:%s:%s:%s:%s:%s:%s"
                             preset (or bcode "") (or bname "") mcap pe chg turn))
                    (t ckey)))
           (mem-hit (egaf-market-api--cache-get client ckey))
           (view-hit (unless mem-hit
                       (egaf-market-api--read-local-screener
                        preset bcode bname pct-bkt mcap pe chg turn)))
           (sql-hit (or view-hit
                        (unless mem-hit
                          (egaf-market-api--read-local-dataset ds-key 'cn-settled))))
           (mkt-ref-sym (cond ((equal preset "hk_hot") "hkHSI")
                              ((equal preset "us_hot") "yh_^IXIC")
                              (t "sh000001")))
           (cn-clk (egaf-market-api--session-clock mkt-ref-sym app))
           (cn-closed-p (and cn-clk (memq (plist-get cn-clk :phase) '(closed pre-open))))
           (hit (or mem-hit
                    (when sql-hit
                      (egaf-market-api--cache-put client ckey (cdr sql-hit))
                      (cons (if (or (car sql-hit) cn-closed-p) (float-time) 0.0)
                            (cdr sql-hit)))))
           (hit-settled-p
            (and hit
                 (or (< (- (float-time) (car hit)) 12.0)
                     (and sql-hit (car sql-hit))
                     (and cn-closed-p
                          (let* ((r0 (car (plist-get (cdr hit) :rows)))
                                 (rtd (plist-get r0 :trade_date))
                                 (exp-td (plist-get cn-clk :expected-date)))
                            (or (null rtd) (string-empty-p rtd)
                                (null exp-td)
                                (not (string< rtd exp-td))))))))
           (old-preset (or (egaf-untracked (egaf-get app :scr-preset)) "cn_inflow"))
           (old-bcode (or (egaf-untracked (egaf-get app :scr-board-code)) ""))
           (old-bname (or (egaf-untracked (egaf-get app :scr-board-name)) ""))
           (old-bkt (or (egaf-untracked (egaf-get app :scr-pct-bucket)) ""))
           (old-data-preset (plist-get (egaf-untracked (egaf-get app :scr-data)) :preset))
           (scope-changed-p (or (not (equal preset old-preset))
                                (and old-data-preset (not (equal preset old-data-preset)))
                                (not (equal (or bcode "") old-bcode))
                                (not (equal (or bname "") old-bname))
                                (not (equal (or pct-bkt "") old-bkt))))
           (gen (cl-incf (egaf-market-client-scr-gen client))))
      (egaf-batch
        (egaf-set app :last-interact-ts (float-time))
        (egaf-set app :scr-preset preset)
        (egaf-set app :scr-board-code bcode)
        (egaf-set app :scr-board-name bname)
        (egaf-set app :scr-pct-bucket pct-bkt)
        (egaf-set app :scr-mcap mcap)
        (egaf-set app :scr-pe pe)
        (egaf-set app :scr-chg chg)
        (egaf-set app :scr-turn turn)
        (if hit
            (let* ((hdata (cdr hit))
                   (hrows (plist-get hdata :rows))
                   (cur-sel (egaf-untracked (egaf-get app :scr-selected-sym))))
              (egaf-set app :scr-data hdata)
              (egaf-set app :scr-loading nil)
              (unless (and cur-sel
                           (cl-find cur-sel hrows :test #'equal
                                    :key (lambda (r) (plist-get r :symbol))))
                (egaf-set app :scr-selected-sym (plist-get (car hrows) :symbol))))
          (when scope-changed-p
            (egaf-set app :scr-data nil))
          (egaf-set app :scr-loading t)))
      (when hit
        (egaf-market-api-refresh-screener-preview app))
      (ignore-errors (egaf-scroll-to app 'mkt-screener-scroll 0.0))
      (unless hit-settled-p
        (egaf-market-api-call
         client "screener"
         (append (list :preset preset :mcap mcap :pe pe :chg chg :turn turn)
                 (when (and (stringp bcode) (not (string-empty-p bcode)))
                   (list :board_code bcode))
                 (when (and (stringp bname) (not (string-empty-p bname)))
                   (list :board_name bname))
                 (when (and (stringp pct-bkt) (not (string-empty-p pct-bkt)))
                   (list :pct_bucket pct-bkt)))
         (lambda (ok data err)
           (when (and (egaf-live-p app)
                      (= gen (egaf-market-client-scr-gen client)))
             (egaf-batch
               (egaf-set app :scr-loading nil)
               (if ok
                   (let* ((rows (plist-get data :rows))
                          (cur-sel (egaf-untracked (egaf-get app :scr-selected-sym))))
                     (egaf-market-api--cache-put client ckey data)
                     (egaf-set app :scr-data data)
                     (unless (and cur-sel
                                  (cl-find cur-sel rows :test #'equal
                                           :key (lambda (r) (plist-get r :symbol))))
                       (egaf-set app :scr-selected-sym (plist-get (car rows) :symbol))))
                 (unless hit
                   (egaf-ui-notify app (format "选股列表暂未就绪: %s" err)
                                :variant 'warning :placement 'top-center))))
             (when ok
               (egaf-market-api-refresh-screener-preview app)))))))))

(defun egaf-market-api-load-boards (app &optional kind)
  "Load Industry (`\"industry\"') or Concept (`\"concept\"') boards onto APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (eff-kind (or kind (egaf-untracked (egaf-get app :board-kind)) "industry"))
           (ckey (format "boards:%s" eff-kind))
           (mem-hit (egaf-market-api--cache-get client ckey))
           (sql-hit (unless mem-hit
                      (or (egaf-market-api--read-local-boards-view eff-kind)
                          (egaf-market-api--read-local-dataset ckey 'cn-settled))))
           (hit (or mem-hit
                    (when sql-hit
                      (egaf-market-api--cache-put client ckey (cdr sql-hit))
                      (cons (if (car sql-hit) (float-time) 0.0) (cdr sql-hit))))))
      (egaf-batch
        (egaf-set app :last-interact-ts (float-time))
        (egaf-set app :board-kind eff-kind)
        (when hit
          (when-let* ((sec (plist-get (cdr hit) :sectors)))
            (egaf-set app :sectors sec))
          (when-let* ((br (plist-get (cdr hit) :breadth)))
            (when (eql (plist-get br :universe_v) 2)
              (egaf-set app :breadth br)))))
      (unless (and hit (< (- (float-time) (car hit)) 8.0))
        (egaf-market-api-call
         client "boards" (list :kind eff-kind)
         (lambda (ok data _err)
           (when (and ok (egaf-live-p app))
             (egaf-market-api--cache-put client ckey data)
             (egaf-batch
               (when-let* ((sec (plist-get data :sectors)))
                 (egaf-set app :sectors sec))
               (when-let* ((br (plist-get data :breadth)))
                 (egaf-set app :breadth br))))))))))

(defun egaf-market-api-load-options (app &optional underlying expiry)
  "Fetch T-quote option chain for UNDERLYING and EXPIRY onto APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (u (or underlying (egaf-untracked (egaf-get app :opt-underlying)) "510050"))
           (lo (replace-regexp-in-string "\\`\\(?:sh\\|sz\\)" "" (downcase (string-trim u))))
           (exp (if underlying expiry (or expiry (egaf-untracked (egaf-get app :opt-expiry)))))
           (ckey (format "opt:%s:%s" lo (or exp "")))
           (mem-hit (egaf-market-api--cache-get client ckey))
           (sql-hit (unless mem-hit
                      (egaf-market-api--read-local-dataset ckey 'cn-settled)))
           (hit (or mem-hit
                    (when sql-hit
                      (egaf-market-api--cache-put client ckey (cdr sql-hit))
                      (cons (if (car sql-hit) (float-time) 0.0) (cdr sql-hit)))))
           (gen (cl-incf (egaf-market-client-opt-gen client))))
      (egaf-batch
        (egaf-set app :last-interact-ts (float-time))
        (egaf-set app :opt-underlying u)
        (if hit
            (let* ((d (cdr hit))
                   (rows (plist-get d :rows))
                   (atm (plist-get d :atm_strike)))
              (egaf-set app :opt-chain d)
              (egaf-set app :opt-expiry (plist-get d :expiry))
              (egaf-set app :opt-selected-strike (or atm (plist-get (car rows) :strike)))
              (egaf-set app :opt-loading nil))
          (egaf-set app :opt-loading t)))
      (when (and hit (eq (egaf-untracked (egaf-get app :opt-dock-sub)) 'kline))
        (egaf-market-api-load-option-kline app))
      (unless (and hit (< (- (float-time) (car hit)) 10.0))
        (egaf-market-api-call
         client "options_chain" (delq nil (list :underlying u (and exp :expiry) exp))
         (lambda (ok data err)
           (when (and (egaf-live-p app)
                      (= gen (egaf-market-client-opt-gen client)))
             (if ok
                 (let* ((rows (plist-get data :rows))
                        (atm (plist-get data :atm_strike)))
                   (egaf-market-api--cache-put client ckey data)
                   (when (plist-get data :expiry)
                     (egaf-market-api--cache-put
                      client (format "opt:%s:%s" lo (plist-get data :expiry)) data))
                   (egaf-batch
                     (egaf-set app :opt-chain data)
                     (egaf-set app :opt-expiry (plist-get data :expiry))
                     (egaf-set app :opt-selected-strike (or atm (plist-get (car rows) :strike)))
                     (egaf-set app :opt-loading nil))
                   (when (eq (egaf-untracked (egaf-get app :opt-dock-sub)) 'kline)
                     (egaf-market-api-load-option-kline app)))
               (egaf-set app :opt-loading nil)
               (unless hit
                 (egaf-ui-notify app (format "期权链暂未就绪: %s" err)
                              :variant 'warning :placement 'top-center))))))))))

(defun egaf-market-api-load-option-kline (app &optional row side)
  "Fetch daily K-line bars for selected option contract ROW and SIDE."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (chain (egaf-untracked (egaf-get app :opt-chain)))
           (rows (plist-get chain :rows))
           (sel-k (egaf-untracked (egaf-get app :opt-selected-strike)))
           (eff-side (or side (egaf-untracked (egaf-get app :opt-selected-side)) 'call))
           (p-side (if (eq eff-side 'put) "P" "C"))
           (r (or row
                  (cl-find sel-k rows :key (lambda (x) (plist-get x :strike))
                           :test (lambda (a b) (and (numberp a) (numberp b) (< (abs (- a b)) 1e-5))))
                  (cl-find-if (lambda (x) (plist-get x :is_atm)) rows)
                  (car rows))))
      (when r
        (let* ((code (plist-get r (if (eq eff-side 'put) :P_code :C_code)))
               (iv (plist-get r (if (eq eff-side 'put) :P_iv :C_iv)))
               (u (or (plist-get chain :underlying) (egaf-untracked (egaf-get app :opt-underlying)) "510050"))
               (exp (or (plist-get chain :expiry) ""))
               (k (plist-get r :strike))
               (ckey (format "opt_kl:%s"
                             (if (and (stringp code) (not (string-empty-p code)))
                                 code
                               (format "%s:%s:%s:%s" u exp p-side k))))
               (mem-hit (egaf-market-api--cache-get client ckey))
               (sql-hit (unless mem-hit
                          (egaf-market-api--read-local-dataset ckey 'cn-settled)))
               (hit (or mem-hit
                        (when sql-hit
                          (egaf-market-api--cache-put client ckey (cdr sql-hit))
                          (cons (if (car sql-hit) (float-time) 0.0) (cdr sql-hit)))))
               (gen (cl-incf (egaf-market-client-opt-kl-gen client))))
          (when hit
            (egaf-set app :opt-contract-kline (cdr hit)))
          (unless (and hit (< (- (float-time) (car hit)) 30.0))
            (egaf-market-api-call
             client "option_kline"
             (list :code (or code "") :underlying u :side p-side
                   :strike k :expiry exp :iv (or iv 22.0)
                   :days_left (or (plist-get chain :days_left) 30))
             (lambda (ok data _err)
               (when (and ok (egaf-live-p app)
                          (= gen (egaf-market-client-opt-kl-gen client)))
                 (egaf-market-api--cache-put client ckey data)
                 (egaf-set app :opt-contract-kline data))))))))))

(defun egaf-market-api--radar-scope-symbols (app scope)
  "Resolve explicit symbol list on APP for radar SCOPE (`holdings', `group:*')."
  (cond
   ((equal scope "holdings")
    (let ((pos (plist-get (egaf-untracked (egaf-get app :real-holdings)) :positions)))
      (delq nil (mapcar (lambda (p) (plist-get p :symbol)) pos))))
   ((and (stringp scope) (string-prefix-p "group:" scope))
    (let* ((gid (substring scope 6))
           (grps (egaf-untracked (egaf-get app :watchlist-groups)))
           (hit (cl-find-if (lambda (g)
                              (or (equal (plist-get g :id) gid)
                                  (equal (plist-get g :name) gid)))
                            grps)))
      (copy-sequence (plist-get hit :symbols))))
   ((equal scope "watchlist")
    (delq nil (mapcar (lambda (r) (plist-get r :symbol))
                      (egaf-untracked (egaf-get app :watchlist)))))
   (t nil)))

(defun egaf-market-api-load-radar (app &optional scope category)
  "Fetch live `主力监控精灵' stock anomaly radar stream onto APP.
Optional SCOPE (`\"all\"', `\"watchlist\"', `\"holdings\"', `\"group:ID\"',
`\"symbol\"') and CATEGORY (`\"all\"', `\"big_order\"', `\"surge\"', `\"limit\"')
refine filtering."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (sym (egaf-untracked (egaf-get app :selected-symbol)))
           (eff-scope (or scope (egaf-untracked (egaf-get app :radar-scope)) "all"))
           (eff-cat (or category (egaf-untracked (egaf-get app :radar-category)) "all"))
           (scope-syms (egaf-market-api--radar-scope-symbols app eff-scope))
           (ds-key (format "review:radar:%s:%s" eff-scope eff-cat))
           (sql-hit (egaf-market-api--read-local-dataset ds-key 10.0)))
      (egaf-batch
        (when scope (egaf-set app :radar-scope eff-scope))
        (when category (egaf-set app :radar-category eff-cat))
        (when (and sql-hit (null (egaf-untracked (egaf-get app :radar-items))))
          (egaf-set app :radar-items (plist-get (cdr sql-hit) :items))))
      (when (and (fboundp 'egaf-market-ui-float-active-p)
                 (egaf-market-ui-float-active-p))
        (egaf-market-ui--sync-float app))
      (egaf-market-api-call
       client "market_radar"
       (append (list :symbol (or sym "") :scope eff-scope :category eff-cat)
               (when scope-syms (list :symbols (vconcat scope-syms))))
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (egaf-batch
             (egaf-set app :radar-items (plist-get data :items))
             (when (eq (egaf-untracked (egaf-get app :review-sub)) 'radar)
               (egaf-set app :review-data
                         (plist-put (copy-sequence data) :kind "radar"))))
           (when (and (fboundp 'egaf-market-ui-float-active-p)
                      (egaf-market-ui-float-active-p))
             (egaf-market-ui--sync-float app))))))))

(defun egaf-market-api-refresh-benchmarks (app &optional symbols)
  "Immediately refresh top ticker bar benchmarks for SYMBOLS on APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (syms (or symbols
                     (egaf-untracked (egaf-get app :benchmark-symbols))
                     egaf-market-api-default-benchmarks)))
      (egaf-market-api-call
       client "quotes" (list :symbols (vconcat syms) :update_benchmarks t)
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (when-let* ((resolved (plist-get data :symbols)))
             (when (and (consp resolved)
                        (not (equal resolved (egaf-untracked (egaf-get app :benchmark-symbols)))))
               (egaf-set app :benchmark-symbols resolved)
               (egaf-market-api-save-settings-async app)))
           (when-let* ((items (plist-get data :items)))
             (egaf-set app :benchmarks items))))))))

(defun egaf-market-api-add-benchmark (app query-or-sym)
  "Resolve QUERY-OR-SYM (any ETF, stock, index, or futures) and pin to top bar."
  (when (and (egaf-live-p app) (stringp query-or-sym))
    (let* ((raw (string-trim query-or-sym))
           (norm (egaf-market-api-normalize-symbol-input raw))
           (client (egaf-untracked (egaf-get app :client)))
           (commit-sym
            (lambda (sym &optional disp-name)
              (when (and (egaf-live-p app) (stringp sym) (not (string-empty-p sym)))
                (let ((cur (or (egaf-untracked (egaf-get app :benchmark-symbols))
                               (copy-sequence egaf-market-api-default-benchmarks))))
                  (if (member sym cur)
                      (egaf-ui-notify app (format "「%s」已在顶部行情栏中" (or disp-name sym))
                                      :variant 'info :duration 1.8 :placement 'top-center)
                    (let ((next (append cur (list sym))))
                      (egaf-set app :benchmark-symbols next)
                      (egaf-market-api-save-settings app)
                      (egaf-market-api-refresh-benchmarks app next)
                      (egaf-ui-notify app (format "已添加到顶部行情栏: %s" (or disp-name sym))
                                      :variant 'success :duration 2.0 :placement 'top-center))))))))
      (cond
       ((string-empty-p raw) nil)
       ;; Direct canonical code or prefixed symbol -> add & refresh immediately
       ((or (assoc norm egaf-market-api-benchmark-catalog)
            (string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" norm)
            (string-match-p "\\`hk[0-9]\\{5\\}\\'" norm)
            (string-match-p "\\`\\(yh_\\|hf_\\|nf_\\|fx_\\)" norm))
        (funcall commit-sym norm (egaf-market-api-lookup-symbol-name norm)))
       ;; Name / pinyin query -> search first match via `search_quotes'
       (t
        (egaf-market-api-call
         client "search_quotes" (list :query raw)
         (lambda (ok data _err)
           (let ((hit (car (and ok (plist-get data :items)))))
             (if hit
                 (funcall commit-sym (plist-get hit :symbol) (plist-get hit :name))
               (egaf-ui-notify app (format "未检索到匹配的 ETF / 股票 / 指数: %s" raw)
                               :variant 'warning :placement 'top-center))))))))))

(defun egaf-market-api-remove-benchmark (app sym)
  "Remove SYM from APP's top pulse bar (preserving at least 1 item)."
  (when (and (egaf-live-p app) (stringp sym))
    (let ((cur (or (egaf-untracked (egaf-get app :benchmark-symbols))
                   egaf-market-api-default-benchmarks)))
      (if (<= (length cur) 1)
          (egaf-ui-notify app "顶部行情栏至少保留 1 项标的"
                          :variant 'warning :placement 'top-center)
        (let ((next (remove sym cur)))
          (egaf-set app :benchmark-symbols next)
          (egaf-set app :benchmarks
                    (cl-remove-if (lambda (b) (equal (plist-get b :symbol) sym))
                                  (egaf-untracked (egaf-get app :benchmarks))))
          (egaf-market-api-save-settings app)
          (egaf-market-api-refresh-benchmarks app next))))))

(defun egaf-market-api-move-benchmark (app sym delta)
  "Move SYM by DELTA (`-1' left or `+1' right) in APP's top pulse bar."
  (when (and (egaf-live-p app) (stringp sym))
    (let* ((cur (copy-sequence (or (egaf-untracked (egaf-get app :benchmark-symbols))
                                   egaf-market-api-default-benchmarks)))
           (idx (cl-position sym cur :test #'equal))
           (nidx (and idx (+ idx delta))))
      (when (and idx nidx (>= nidx 0) (< nidx (length cur)))
        (cl-rotatef (nth idx cur) (nth nidx cur))
        (egaf-set app :benchmark-symbols cur)
        (let ((bms (egaf-untracked (egaf-get app :benchmarks))))
          (when (consp bms)
            (egaf-set app :benchmarks
                      (delq nil (mapcar (lambda (s)
                                          (cl-find s bms :test #'equal
                                                   :key (lambda (b) (plist-get b :symbol))))
                                        cur)))))
        (egaf-market-api-save-settings app)))))

(defun egaf-market-api-extend-kline-history (app &optional step-on-load)
  "Extend historical K-line bars (up to 15000 bars) when panning left on APP.
Reads directly from local SQLite when deeper bars exist, and backfills older
pages from network otherwise; pans left by STEP-ON-LOAD when positive."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (kl (egaf-untracked (egaf-get app :kline)))
           (bars (plist-get kl :bars))
           (cur-len (length bars))
           (sym (or (egaf-untracked (egaf-get app :selected-symbol)) (plist-get kl :symbol)))
           (per (or (plist-get kl :period) (egaf-untracked (egaf-get app :period)) "1D"))
           (adj (or (plist-get kl :adj) (egaf-untracked (egaf-get app :adj)) "qfq"))
           (ind-cfg (egaf-market-api-indicator-cfg app))
           (next-days (min 15000 (+ (max 600 cur-len) (max 900 cur-len))))
           (req-key (format "%s:%s:%s:%d" sym per adj cur-len))
           (commit-ext
            (lambda (ext-data)
              (let ((new-bars (plist-get ext-data :bars)))
                (when (and (> (length new-bars) cur-len)
                           (equal (egaf-untracked (egaf-get app :selected-symbol))
                                  (or (plist-get ext-data :symbol) sym))
                           (equal (egaf-untracked (egaf-get app :period)) per))
                  (egaf-market-api--cache-put
                   client (egaf-market-api--kline-cache-key app sym per adj)
                   (copy-sequence ext-data))
                  (let ((cur-kl (egaf-untracked (egaf-get app :kline))))
                    (if (consp cur-kl)
                        (progn
                          (plist-put cur-kl :bars new-bars)
                          (plist-put cur-kl :exhausted
                                     (not (null (plist-get ext-data :exhausted)))))
                      (egaf-set app :kline ext-data)))
                  (egaf-batch
                    (egaf-set app :kline-bars new-bars)
                    (when (and (numberp step-on-load) (> step-on-load 0))
                      (let* ((cnt (or (egaf-untracked (egaf-get app :chart-count)) 90))
                             (vis (min (length new-bars) (max 18 (round cnt))))
                             (max-off (max 0 (- (length new-bars) vis)))
                             (cur-off (or (egaf-untracked (egaf-get app :chart-offset)) 0))
                             (noff (min max-off (+ (round cur-off) (round step-on-load)))))
                        (egaf-set app :chart-offset noff)
                        (egaf-set app :chart-offset-float (float noff)))))
                  (when (consp (egaf-untracked (egaf-get app :overlays)))
                    (egaf-market-api-reload-overlays app)))))))
      (when (and client sym
                 (not (member per '("1d" "5d")))
                 (not (plist-get kl :exhausted))
                 (< cur-len 14800))
        ;; 1. Zero-IPC SQLite fast path when full/deeper history is already on disk
        (let* ((sql-hit (egaf-market-api--read-local-kline
                         app sym per adj ind-cfg
                         (egaf-untracked (egaf-get app :live-quote))
                         (egaf-untracked (egaf-get app :live-f5))
                         next-days))
               (sql-pl (and (car sql-hit) (cdr sql-hit)))
               (sql-bars (plist-get sql-pl :bars))
               (sql-extended-p (and sql-pl (> (length sql-bars) cur-len))))
          (when sql-extended-p
            (funcall commit-ext sql-pl)
            (setq cur-len (length sql-bars)
                  req-key (format "%s:%s:%s:%d" sym per adj cur-len)))
          ;; 2. Network multi-page backward backfill when SQLite doesn't yet have `next-days'
          (when (and (or (not sql-extended-p)
                         (and (< cur-len (- next-days 60))
                              (not (plist-get sql-pl :exhausted))))
                     (not (and sql-pl (plist-get sql-pl :exhausted)))
                     (not (equal (egaf-market-client-ext-in-flight client) req-key)))
            (setf (egaf-market-client-ext-in-flight client) req-key)
            (egaf-market-api-call
             client "kline"
             (list :symbol sym :period per :adj adj :days next-days
                   :include_f5 :false
                   :indicator_cfg ind-cfg)
             (lambda (ok data _err)
               (when (egaf-market-client-p client)
                 (setf (egaf-market-client-ext-in-flight client) nil))
               (when (and ok (egaf-live-p app))
                 (if (> (length (plist-get data :bars)) cur-len)
                     (funcall commit-ext data)
                   (when (and (plist-get data :exhausted)
                              (equal (egaf-untracked (egaf-get app :selected-symbol))
                                     (plist-get data :symbol))
                              (equal (egaf-untracked (egaf-get app :period)) per))
                     (let ((cur-kl (egaf-untracked (egaf-get app :kline))))
                       (when (consp cur-kl)
                         (egaf-set app :kline
                                   (plist-put (copy-sequence cur-kl) :exhausted t)))))))))))))))

(defconst egaf-market-api--overlay-palette
  '("#22d3ee" "#c084fc" "#f59e0b" "#f472b6" "#38bdf8" "#4ade80")
  "Distinct high-contrast palette for multi-target comparison overlay curves.")

(defconst egaf-market-api--max-overlays 6
  "Maximum simultaneous relative-performance overlay curves on a chart.")

(defun egaf-market-api--pick-overlay-color (existing-overlays)
  "Choose the first unused color from `egaf-market-api--overlay-palette'."
  (let ((used (mapcar (lambda (o) (plist-get o :color)) existing-overlays)))
    (or (cl-find-if-not (lambda (c) (member c used))
                        egaf-market-api--overlay-palette)
        (nth (mod (length existing-overlays)
                  (length egaf-market-api--overlay-palette))
             egaf-market-api--overlay-palette))))

(defun egaf-market-api--store-symbol-overlays (app sym overlays &optional anchor-day)
  "Persist manual comparison OVERLAYS (and ANCHOR-DAY) under SYM on APP."
  (when (and (egaf-live-p app) (stringp sym) (not (string-empty-p sym)))
    (let* ((manual (cl-remove-if (lambda (o) (plist-get o :auto-p)) overlays))
           (tbl (cl-remove sym (egaf-untracked (egaf-get app :overlays-by-symbol))
                           :test #'equal :key #'car))
           (atbl (cl-remove sym (egaf-untracked (egaf-get app :overlay-anchors-by-symbol))
                            :test #'equal :key #'car))
           (eff-anc (or anchor-day (egaf-untracked (egaf-get app :overlay-anchor-day)))))
      (egaf-set app :overlays-by-symbol
                (if manual
                    (cons (cons sym manual) tbl)
                  tbl))
      (egaf-set app :overlay-anchors-by-symbol
                (if (and manual (stringp eff-anc) (not (string-empty-p eff-anc)))
                    (cons (cons sym eff-anc) atbl)
                  atbl)))))

(defun egaf-market-api-reset-overlay-anchor (app &optional day)
  "Lock `+对比' K-line `0%' anchor date on APP to DAY (or current visible start)."
  (when (egaf-live-p app)
    (let* ((owner (or (egaf-untracked (egaf-get app :committed-symbol))
                      (egaf-untracked (egaf-get app :selected-symbol))))
           (eff-day (or day (egaf-market-api-current-visible-start-day app))))
      (egaf-batch
        (egaf-set app :overlay-align 'locked)
        (egaf-set app :overlay-anchor-day eff-day)
        (when owner
          (egaf-market-api--store-symbol-overlays
           app owner (egaf-untracked (egaf-get app :overlays)) eff-day)))
      (egaf-market-api-save-settings-async app)
      eff-day)))

(defun egaf-market-api--lookup-symbol-overlays (app sym)
  "Return saved manual comparison overlays for SYM on APP, or nil."
  (when (and (egaf-live-p app) (stringp sym) (not (string-empty-p sym)))
    (copy-sequence
     (cdr (assoc sym (egaf-untracked (egaf-get app :overlays-by-symbol)))))))

(defun egaf-market-api--commit-overlays (app overlays &optional owner-sym)
  "Commit OVERLAYS for OWNER-SYM on APP and sync legacy `:overlay-*' keys."
  (let* ((cur-sym (or (egaf-untracked (egaf-get app :committed-symbol))
                      (egaf-untracked (egaf-get app :selected-symbol))))
         (eff-owner (or owner-sym cur-sym))
         (active-p (or (null eff-owner) (equal eff-owner cur-sym)))
         (first (car overlays))
         (cur-anc (and active-p (egaf-untracked (egaf-get app :overlay-anchor-day))))
         (next-anc (when (and active-p (consp overlays))
                     (or cur-anc
                         (and (not (member (egaf-untracked (egaf-get app :period))
                                           '("1d" "5d")))
                              (egaf-market-api-current-visible-start-day app))))))
    (egaf-batch
      (when eff-owner
        (egaf-market-api--store-symbol-overlays app eff-owner overlays next-anc))
      (when active-p
        (egaf-set app :overlays-owner eff-owner)
        (egaf-set app :overlay-anchor-day next-anc)
        (egaf-set app :overlays overlays)
        (egaf-set app :overlay-symbol (plist-get first :symbol))
        (egaf-set app :overlay-label (plist-get first :label))
        (egaf-set app :overlay-kline (plist-get first :kline))
        (egaf-set app :overlay-auto-p (plist-get first :auto-p))))))

(defun egaf-market-api--fetch-overlay-entry (app overlay-sym per &optional owner-sym)
  "Fetch K-line/intraday series for OVERLAY-SYM at PER scoped to OWNER-SYM."
  (when (and (egaf-live-p app) (stringp overlay-sym) (not (string-empty-p overlay-sym)))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (target-sym (or owner-sym
                           (egaf-untracked (egaf-get app :committed-symbol))
                           (egaf-untracked (egaf-get app :selected-symbol))))
           (ind-cfg (egaf-market-api-indicator-cfg app))
           (main-len (length (egaf-untracked (egaf-get app :kline-bars))))
           (req-days (if (member per '("1d" "5d"))
                         360
                       (min 15000 (max 1800 (+ 180 main-len)))))
           (ckey (egaf-market-api--kline-cache-key app overlay-sym per "qfq"))
           (mem-hit (egaf-market-api--cache-get client ckey))
           (sql-hit (unless mem-hit
                      (egaf-market-api--read-local-kline
                       app overlay-sym per "qfq" ind-cfg nil nil req-days)))
           (hit (or mem-hit
                    (when sql-hit
                      (egaf-market-api--cache-put client ckey (cdr sql-hit))
                      (cons (if (car sql-hit) (float-time) 0.0) (cdr sql-hit)))))
           (hit-len (if hit (length (plist-get (cdr hit) :bars)) 0))
           (shallow-hit-p (and hit
                               (not (member per '("1d" "5d")))
                               (not (plist-get (cdr hit) :exhausted))
                               (< hit-len (min 1500 (max 360 main-len)))))
           (active-owner
            (lambda ()
              (or (egaf-untracked (egaf-get app :committed-symbol))
                  (egaf-untracked (egaf-get app :selected-symbol)))))
           (patch-for-owner
            (lambda (kl-pl)
              (let* ((live-p (equal target-sym (funcall active-owner)))
                     (cur (if live-p
                              (egaf-untracked (egaf-get app :overlays))
                            (egaf-market-api--lookup-symbol-overlays app target-sym)))
                     (still-on (cl-find overlay-sym cur :test #'equal
                                        :key (lambda (o) (plist-get o :symbol)))))
                (when still-on
                  (let ((patched
                         (mapcar (lambda (o)
                                   (if (equal (plist-get o :symbol) overlay-sym)
                                       (let ((nm (or (plist-get o :label)
                                                     (plist-get kl-pl :name)
                                                     (plist-get (plist-get kl-pl :quote) :name)
                                                     overlay-sym)))
                                         (list :symbol overlay-sym
                                               :label nm
                                               :color (plist-get o :color)
                                               :auto-p (plist-get o :auto-p)
                                               :kline kl-pl))
                                     o))
                                 cur)))
                    (egaf-market-api--commit-overlays app patched target-sym)))))))
      (when hit
        (funcall patch-for-owner (cdr hit)))
      (when (or (null hit)
                shallow-hit-p
                (>= (- (float-time) (car hit)) (egaf-market-api--period-cache-ttl per)))
        (egaf-market-api-call
         client "kline"
         (list :symbol overlay-sym :period per :adj "qfq" :days req-days :include_f5 :false)
         (lambda (ok data _err)
           (when (and ok (egaf-live-p app)
                      (or (not (equal target-sym (funcall active-owner)))
                          (equal per (or (egaf-untracked (egaf-get app :period)) "1D"))))
             (egaf-market-api--cache-put client ckey data)
             (funcall patch-for-owner data))))))))

(defun egaf-market-api-remove-overlay (app &optional overlay-sym)
  "Remove OVERLAY-SYM from APP's active `:overlays' (or clear all when nil)."
  (when (egaf-live-p app)
    (let ((owner (or (egaf-untracked (egaf-get app :committed-symbol))
                     (egaf-untracked (egaf-get app :selected-symbol)))))
      (if (or (null overlay-sym) (string-empty-p overlay-sym))
          (egaf-market-api--commit-overlays app nil owner)
        (let* ((cur (egaf-untracked (egaf-get app :overlays)))
               (rem (cl-remove overlay-sym cur :test #'equal
                               :key (lambda (o) (plist-get o :symbol)))))
          (egaf-market-api--commit-overlays app rem owner))))))

(defun egaf-market-api-reload-overlays (app)
  "Reload all active comparison `:overlays' on APP for the current `:period'."
  (when (egaf-live-p app)
    (let* ((owner-sym (or (egaf-untracked (egaf-get app :committed-symbol))
                          (egaf-untracked (egaf-get app :selected-symbol))))
           (ov-owner (egaf-untracked (egaf-get app :overlays-owner)))
           (per (or (egaf-untracked (egaf-get app :period)) "1D"))
           (cur (and (or (null ov-owner) (equal ov-owner owner-sym))
                     (egaf-untracked (egaf-get app :overlays))))
           (legacy-sym (and (or (null ov-owner) (equal ov-owner owner-sym))
                            (egaf-untracked (egaf-get app :overlay-symbol))))
           (seed (or cur
                     (when (and (stringp legacy-sym) (not (string-empty-p legacy-sym)))
                       (list (list :symbol legacy-sym
                                   :label (egaf-untracked (egaf-get app :overlay-label))
                                   :color (car egaf-market-api--overlay-palette)
                                   :auto-p (egaf-untracked (egaf-get app :overlay-auto-p))
                                   :kline nil))))))
      (when seed
        (dolist (o seed)
          (egaf-market-api--fetch-overlay-entry
           app (plist-get o :symbol) per owner-sym))))))

(defun egaf-market-api-load-overlay (app &optional overlay-sym overlay-label auto-p)
  "Add or update OVERLAY-SYM in APP's `:overlays' (or clear all when nil).
When AUTO-P is non-nil, updates only the automatic industry slot without
removing user-selected benchmark, sector, or peer-stock overlays."
  (when (egaf-live-p app)
    (let ((owner-sym (or (egaf-untracked (egaf-get app :committed-symbol))
                         (egaf-untracked (egaf-get app :selected-symbol)))))
      (if (or (null overlay-sym) (string-empty-p overlay-sym))
          (progn
            (when-let* ((client (egaf-untracked (egaf-get app :client))))
              (cl-incf (egaf-market-client-ovl-gen client)))
            (egaf-market-api--commit-overlays app nil owner-sym))
        (let* ((per (or (egaf-untracked (egaf-get app :period)) "1D"))
               (ov-owner (egaf-untracked (egaf-get app :overlays-owner)))
               (cur0 (and (or (null ov-owner) (equal ov-owner owner-sym))
                          (egaf-untracked (egaf-get app :overlays))))
               (base (if auto-p
                         (cl-remove-if (lambda (o)
                                         (and (plist-get o :auto-p)
                                              (not (equal (plist-get o :symbol) overlay-sym))))
                                       cur0)
                       cur0))
               (existing (cl-find overlay-sym base :test #'equal
                                  :key (lambda (o) (plist-get o :symbol))))
               (col (or (plist-get existing :color)
                        (egaf-market-api--pick-overlay-color base)))
               (eff-lbl (or overlay-label
                            (plist-get existing :label)
                            (egaf-market-api-lookup-symbol-name overlay-sym)))
               (entry (list :symbol overlay-sym
                            :label eff-lbl
                            :color col
                            :auto-p (if existing
                                        (and auto-p (plist-get existing :auto-p))
                                      (not (null auto-p)))
                            :kline (plist-get existing :kline)))
               (next-list
                (cond
                 (existing
                  (mapcar (lambda (o)
                            (if (equal (plist-get o :symbol) overlay-sym) entry o))
                          base))
                 (auto-p
                  (cons entry base))
                 ((>= (length base) egaf-market-api--max-overlays)
                  (append (cdr base) (list entry)))
                 (t
                  (append base (list entry))))))
          (egaf-market-api--commit-overlays app next-list owner-sym)
          (egaf-market-api--fetch-overlay-entry
           app overlay-sym per owner-sym))))))

(defun egaf-market-api-toggle-overlay (app overlay-sym &optional overlay-label)
  "Toggle OVERLAY-SYM inside APP's multi-series comparison `:overlays'."
  (when (and (egaf-live-p app) (stringp overlay-sym) (not (string-empty-p overlay-sym)))
    (let ((cur (egaf-untracked (egaf-get app :overlays))))
      (if (cl-find overlay-sym cur :test #'equal
                   :key (lambda (o) (plist-get o :symbol)))
          (egaf-market-api-remove-overlay app overlay-sym)
        (egaf-market-api-load-overlay app overlay-sym overlay-label nil)))))

(defun egaf-market-api-list-intraday-dates (app &optional symbol)
  "Return `(:dates LIST :local-dates LIST :latest YMD)' for SYMBOL on APP.
Queries local SQLite `1D' and sub-daily (`1m/1d/5d/5m') bars in `< 0.5 ms'."
  (let* ((sym (or symbol
                  (and (egaf-live-p app) (egaf-untracked (egaf-get app :selected-symbol)))
                  "sh000001"))
         (exp-td (egaf-market-api--expected-trade-date sym))
         (local-sub nil)
         (all-d nil))
    (when-let* ((db (egaf-market-api--open-local-db)))
      (condition-case nil
          (progn
            (dolist (r (egaf-db-query
                        db
                        "SELECT DISTINCT substr(ts, 1, 10) AS d
                         FROM ohlcv_bars
                         WHERE symbol = ? AND period IN ('1m', '1d', '5d', '5m')
                           AND length(ts) >= 10
                         ORDER BY d DESC LIMIT 120"
                        (list sym)))
              (let ((d (car r)))
                (when (and (stringp d) (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'" d))
                  (push d local-sub)
                  (push d all-d))))
            (dolist (r (egaf-db-query
                        db
                        "SELECT substr(ts, 1, 10) AS d
                         FROM ohlcv_bars
                         WHERE symbol = ? AND period = '1D' AND adj IN ('qfq', 'none', 'raw')
                           AND length(ts) >= 10
                         GROUP BY d ORDER BY d DESC LIMIT 260"
                        (list sym)))
              (let ((d (car r)))
                (when (and (stringp d) (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'" d))
                  (push d all-d)))))
        (error nil)))
    (when (and (null all-d) (egaf-live-p app))
      (dolist (b (plist-get (egaf-untracked (egaf-get app :kline)) :bars))
        (let ((s (or (plist-get b :full_time) (plist-get b :day) "")))
          (when (and (stringp s) (>= (length s) 10)
                     (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}" s))
            (push (substring s 0 10) all-d)))))
    (when (and (stringp exp-td) (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'" exp-td))
      (push exp-td all-d))
    ;; Fallback recent non-holiday weekdays when offline/mock
    (when (<= (length (delete-dups (copy-sequence all-d))) 1)
      (let ((tm (current-time)))
        (dotimes (i 18)
          (let* ((dc (decode-time (time-subtract tm (seconds-to-time (* i 86400))) (* 8 3600)))
                 (dow (nth 6 dc))
                 (ymd (format "%04d-%02d-%02d" (nth 5 dc) (nth 4 dc) (nth 3 dc))))
            (when (and (> dow 0) (< dow 6)
                       (not (egaf-market-api--cn-holiday-ymd-p ymd)))
              (push ymd all-d))))))
    (let* ((sorted (sort (delete-dups all-d) #'string<))
           (local-sorted (sort (delete-dups local-sub) #'string<))
           (latest (car (last sorted))))
      (list :dates sorted
            :local-dates local-sorted
            :latest (or latest exp-td)))))

(defun egaf-market-api-load-hist-intraday (app symbol date-ymd callback)
  "Load historical single-day intraday curve for SYMBOL on DATE-YMD.
Projects directly from local SQLite `ohlcv_bars' (`1m/1d/5d/5m') in `< 0.8 ms'
when present, otherwise calls worker `hist_intraday' RPC (which persists `1m'
bars permanently) and invokes CALLBACK `(OK DATA ERR)'."
  (when (and (egaf-live-p app) (stringp symbol) (stringp date-ymd))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (adj (or (egaf-untracked (egaf-get app :adj)) "qfq"))
           (ind-cfg (egaf-market-api-indicator-cfg app))
           (sql-pair (and (not mock-p)
                          (egaf-market-api--read-local-kline
                           app symbol "1d" adj ind-cfg nil nil nil date-ymd)))
           (sql-pl (cdr sql-pair))
           (ds-hit (and (not mock-p)
                        (null (plist-get sql-pl :bars))
                        (egaf-market-api--read-local-dataset
                         (format "hist1d:%s:%s" symbol date-ymd) 315360000.0))))
      (cond
       ((and sql-pl (consp (plist-get sql-pl :bars)))
        (funcall callback t sql-pl nil))
       ((and ds-hit (consp (plist-get (cdr ds-hit) :bars)))
        (funcall callback t (cdr ds-hit) nil))
       (mock-p
        (let* ((base (egaf-market-api--mock-dashboard symbol "1d" nil))
               (kl (copy-sequence (plist-get base :kline))))
          (setq kl (plist-put kl :date date-ymd))
          (funcall callback t kl nil)))
       (t
        (egaf-market-api-call
         client "hist_intraday"
         (list :symbol symbol :date date-ymd)
         (lambda (ok data err)
           (when (functionp callback)
             (funcall callback ok data err)))))))))

(defun egaf-market-api-set-intraday-date (app date-ymd)
  "Switch main `分时' (`1d') chart on APP to DATE-YMD (or nil for latest).
Renders instantaneously (`< 0.8 ms') from local SQLite `1m' bars when cached,
and fetches/persists via `hist_intraday' otherwise."
  (when (egaf-live-p app)
    (let* ((sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (adj (or (egaf-untracked (egaf-get app :adj)) "qfq"))
           (dinfo (egaf-market-api-list-intraday-dates app sym))
           (dates (plist-get dinfo :dates))
           (latest (or (plist-get dinfo :latest)
                       (egaf-market-api--expected-trade-date sym)))
           (clean-d (and (stringp date-ymd) (string-trim date-ymd))))
      (if (or (null clean-d)
              (string-empty-p clean-d)
              (and latest (not (string< clean-d latest))))
          (progn
            (egaf-set app :intraday-date nil)
            (egaf-market-api-select-symbol app sym "1d" adj t))
        (when (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'" clean-d)
          (let* ((client (egaf-untracked (egaf-get app :client)))
                 (mock-p (and client (egaf-market-client-mock-p client)))
                 (ind-cfg (egaf-market-api-indicator-cfg app))
                 (gen (and (egaf-market-client-p client)
                           (cl-incf (egaf-market-client-kline-gen client))))
                 (sql-pair (unless mock-p
                             (egaf-market-api--read-local-kline
                              app sym "1d" adj ind-cfg nil nil nil clean-d)))
                 (local-kl (and (consp (plist-get (cdr sql-pair) :bars))
                                (cdr sql-pair))))
            (egaf-batch
              (egaf-set app :last-interact-ts (float-time))
              (egaf-set app :period "1d")
              (egaf-set app :intraday-date clean-d)
              (egaf-set app :intraday-dates dates)
              (egaf-set app :chart-offset 0)
              (egaf-set app :chart-offset-float 0.0)
              (if local-kl
                  (progn
                    (egaf-set app :loading nil)
                    (egaf-set app :kline local-kl)
                    (egaf-set app :kline-bars (plist-get local-kl :bars)))
                (let ((nm (or (plist-get (egaf-untracked (egaf-get app :live-quote)) :name)
                              (egaf-market-api-lookup-symbol-name sym)
                              sym)))
                  (egaf-set app :loading (not mock-p))
                  (egaf-set app :kline
                            (list :symbol sym :name nm :period "1d" :adj adj
                                  :mode "intraday" :date clean-d :bars nil))
                  (egaf-set app :kline-bars nil))))
            (unless local-kl
              (egaf-market-api-load-hist-intraday
               app sym clean-d
               (lambda (ok data err)
                 (when (and (egaf-live-p app)
                            (or (null gen) (= gen (egaf-market-client-kline-gen client)))
                            (equal (egaf-untracked (egaf-get app :selected-symbol)) sym)
                            (equal (egaf-untracked (egaf-get app :intraday-date)) clean-d))
                   (if (and ok (consp (plist-get data :bars)))
                       (let* ((bars (egaf-market-api--ensure-intraday-avg
                                     (plist-get data :bars)))
                              (kl-pl (list :symbol sym
                                           :name (or (plist-get data :name)
                                                     (egaf-market-api-lookup-symbol-name sym)
                                                     sym)
                                           :period "1d"
                                           :adj adj
                                           :mode "intraday"
                                           :date (or (plist-get data :date) clean-d)
                                           :precision (or (plist-get data :precision) "1m")
                                           :prev_close (plist-get data :prev_close)
                                           :quote (plist-get data :quote)
                                           :bars bars)))
                         (egaf-batch
                           (egaf-set app :loading nil)
                           (egaf-set app :kline kl-pl)
                           (egaf-set app :kline-bars bars)
                           (when-let* ((av (plist-get data :available_dates)))
                             (egaf-set app :intraday-dates
                                       (sort (delete-dups (append (copy-sequence dates) av))
                                             #'string<)))))
                     (egaf-set app :loading nil)
                     (egaf-ui-notify
                      app (format "%s %s: %s"
                                  (or (egaf-market-api-lookup-symbol-name sym) sym)
                                  clean-d
                                  (or err "暂未获取到该历史交易日的分时走势"))
                      :variant 'warning :placement 'top-center))))))))))))

(defun egaf-market-api-step-intraday-date (app delta)
  "Step main `分时' (`1d') date on APP by DELTA trading days (`-1' / `+1')."
  (when (egaf-live-p app)
    (let* ((sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (dinfo (egaf-market-api-list-intraday-dates app sym))
           (dates (plist-get dinfo :dates))
           (latest (plist-get dinfo :latest))
           (cur-d (or (egaf-untracked (egaf-get app :intraday-date)) latest)))
      (when (and (consp dates) cur-d)
        (let* ((pos (cl-position cur-d dates :test #'equal))
               (eff-idx (or pos
                            (cl-position-if (lambda (d) (not (string< d cur-d))) dates)
                            (1- (length dates))))
               (nxt-idx (+ eff-idx (if (< delta 0) -1 1))))
          (cond
           ((< nxt-idx 0)
            (egaf-ui-notify app (format "已到达本地日历最早交易日 (%s)" (car dates))
                            :variant 'info :duration 1.6 :placement 'top-center))
           ((>= nxt-idx (1- (length dates)))
            (when (egaf-untracked (egaf-get app :intraday-date))
              (egaf-market-api-set-intraday-date app nil)))
           (t
            (egaf-market-api-set-intraday-date app (nth nxt-idx dates)))))))))

(defun egaf-market-api-load-preview-kline (app symbol period callback)
  "Load non-destructive mini-chart K-line/intraday data for SYMBOL and PERIOD.
Never mutates APP's active `:selected-symbol' or main `:kline'."
  (when (and (egaf-live-p app) (stringp symbol) (not (string-empty-p symbol)))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (eff-per (or period "1d"))
           (ind-cfg (egaf-market-api-indicator-cfg app))
           (ckey (egaf-market-api--kline-cache-key app symbol eff-per "qfq"))
           (wl-q (cl-find symbol
                          (append (egaf-untracked (egaf-get app :watchlist))
                                  (egaf-untracked (egaf-get app :benchmarks)))
                          :test #'equal :key (lambda (r) (plist-get r :symbol))))
           (local-kl (egaf-market-api--best-current-kline
                      app client ckey symbol eff-per "qfq" ind-cfg wl-q)))
      (when (and local-kl (consp (plist-get local-kl :bars)))
        (funcall callback t local-kl))
      (when (or (null local-kl)
                (null (plist-get local-kl :bars)))
        (egaf-market-api-call
         client "kline"
         (list :symbol symbol :period eff-per :adj "qfq"
               :days (if (member eff-per '("1d" "5d")) 90 120)
               :include_f5 :false
               :indicator_cfg ind-cfg)
         (lambda (ok data _err)
           (when (and ok (egaf-live-p app))
             (egaf-market-api--cache-put client ckey data)
             (funcall callback t data))))))))

(defun egaf-market-api-load-grid-cell (app slot symbol &optional period)
  "Fetch K-line data into multi-chart cell SLOT (`0..3') for SYMBOL and PERIOD."
  (when (and (egaf-live-p app) (stringp symbol) (not (string-empty-p symbol)))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (eff-per (or period (egaf-untracked (egaf-get app :period)) "1D"))
           (adj (or (egaf-untracked (egaf-get app :adj)) "qfq"))
           (ind-cfg (egaf-market-api-indicator-cfg app))
           (ckey (egaf-market-api--kline-cache-key app symbol eff-per adj))
           (wl-q (and (not (egaf-untracked (egaf-get app :is-snapshot)))
                      (cl-find symbol
                               (append (egaf-untracked (egaf-get app :watchlist))
                                       (egaf-untracked (egaf-get app :benchmarks)))
                               :test #'equal :key (lambda (r) (plist-get r :symbol)))))
           (current-kl (egaf-market-api--best-current-kline
                        app client ckey symbol eff-per adj ind-cfg wl-q))
           (put-cell
            (lambda (kl-data)
              (let ((cur (copy-sequence (or (egaf-untracked (egaf-get app :grid-klines))
                                            (list nil nil nil nil)))))
                (when (< slot (length cur))
                  (setf (nth slot cur) kl-data)
                  (egaf-set app :grid-klines cur))))))
      (if current-kl
          (funcall put-cell current-kl)
        (funcall put-cell nil)
        (unless (egaf-market-client-mock-p client)
          (egaf-market-api-call
           client "kline"
           (list :symbol symbol :period eff-per :adj adj :days 240 :include_f5 :false)
           (lambda (ok data _err)
             (when (and ok (egaf-live-p app))
               (egaf-market-api--cache-put client ckey data)
               (funcall put-cell data)))))))))

(defun egaf-market-api-load-hotlist (app &optional market)
  "Fetch standalone Eastmoney/HK/US hotlist rows onto APP `:hotlist-rows'."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mkt (or market (egaf-untracked (egaf-get app :hotlist-market)) "cn")))
      (egaf-market-api-call
       client "review" (list :kind "hotlist" :market mkt)
       (lambda (ok data _err)
         (when (and ok data (egaf-live-p app))
           (egaf-set app :hotlist-rows (plist-get data :rows))
           (run-hook-with-args 'egaf-market-data-hook app)))))))

(defun egaf-market-api-load-review (app &optional kind market rank-type force-refresh)
  "Fetch `复盘/快讯' workspace data for KIND (`\"telegraph\"', `\"hotlist\"', etc.)."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (eff-k (or kind
                      (symbol-name (or (egaf-untracked (egaf-get app :review-sub)) 'telegraph))))
           (hmkt (or market (egaf-untracked (egaf-get app :hotlist-market)) "cn"))
           (hrank (if (equal (or rank-type (egaf-untracked (egaf-get app :hotlist-rank-type)) "hot")
                             "soar")
                      "soar"
                    "hot"))
           (rscope (or (egaf-untracked (egaf-get app :radar-scope)) "all"))
           (rcat (or (egaf-untracked (egaf-get app :radar-category)) "all"))
           (ckey (cond
                  ((equal eff-k "radar")
                   (format "review:radar:%s:%s" rscope rcat))
                  ((equal eff-k "hotlist")
                   (format "review:hotlist:%s:%s" hmkt hrank))
                  (t (format "review:%s" eff-k))))
           (mem-hit (unless force-refresh
                      (egaf-market-api--cache-get client ckey)))
           (settled-kind-p (member eff-k '("limitup" "lhb" "margin" "capital" "calendar" "hotlist")))
           (sql-hit (unless (or force-refresh mem-hit)
                      (egaf-market-api--read-local-dataset
                       ckey (if settled-kind-p 'cn-settled 15.0))))
           (hit (or mem-hit
                    (when sql-hit
                      (egaf-market-api--cache-put client ckey (cdr sql-hit))
                      (cons (if (car sql-hit) (float-time) 0.0) (cdr sql-hit)))))
           (cur-rev (egaf-untracked (egaf-get app :review-data)))
           (gen (cl-incf (egaf-market-client-rev-gen client))))
      (egaf-batch
        (egaf-set app :last-interact-ts (float-time))
        (when (and (equal eff-k "hotlist") market)
          (egaf-set app :hotlist-market hmkt))
        (when (and (equal eff-k "hotlist") rank-type)
          (egaf-set app :hotlist-rank-type hrank))
        (if hit
            (progn
              (egaf-set app :review-data (plist-put (copy-sequence (cdr hit)) :kind eff-k))
              (when (equal eff-k "hotlist")
                (egaf-set app :hotlist-rows (plist-get (cdr hit) :rows)))
              (egaf-set app :review-loading nil))
          (unless (and (equal (plist-get cur-rev :kind) eff-k)
                       (or (not (equal eff-k "hotlist"))
                           (and (equal (plist-get cur-rev :market) hmkt)
                                (equal (or (plist-get cur-rev :rank_type) "hot") hrank))))
            (egaf-set app :review-data nil))
          (egaf-set app :review-loading t)))
      (unless (and hit (< (- (float-time) (car hit)) (if (equal eff-k "radar") 5.0 12.0)))
        (egaf-market-api-call
         client "review"
         (cond
          ((equal eff-k "radar")
           (list :kind eff-k :scope rscope :category rcat
                 :symbol (or (egaf-untracked (egaf-get app :selected-symbol)) "")))
          ((equal eff-k "hotlist")
           (list :kind eff-k :market hmkt :rank_type hrank
                 :force (if force-refresh t :false)))
          (t (list :kind eff-k)))
         (lambda (ok data err)
           (when (and (egaf-live-p app)
                      (= gen (egaf-market-client-rev-gen client)))
             (egaf-batch
               (egaf-set app :review-loading nil)
               (if ok
                   (let ((tagged (plist-put (copy-sequence data) :kind eff-k)))
                     (egaf-market-api--cache-put client ckey tagged)
                     (egaf-set app :review-data tagged)
                     (when (equal eff-k "radar")
                       (egaf-set app :radar-items (plist-get data :items)))
                     (when (equal eff-k "hotlist")
                       (egaf-set app :hotlist-rows (plist-get data :rows))))
                 (unless hit
                   (egaf-ui-notify app (format "复盘快讯暂未就绪: %s" err)
                                :variant 'warning :placement 'top-center))))
             (when (and ok (member eff-k '("radar" "hotlist")))
               (run-hook-with-args 'egaf-market-data-hook app)))))))))

(defun egaf-market-api-open-announcement (app ann)
  "Fetch announcement body for ANN plist and open centered GPU modal on APP."
  (let* ((client (and (egaf-live-p app) (egaf-untracked (egaf-get app :client))))
         (acode (or (plist-get ann :code) ""))
         (atitle (or (plist-get ann :title) "公司公告"))
         (adate (or (plist-get ann :date) ""))
         (acol (or (plist-get ann :column) "公告"))
         (aurl (or (plist-get ann :url) ""))
         (ckey (format "ann:%s" acode))
         (show-doc
          (lambda (body pdf-url)
            (when (egaf-live-p app)
              (let ((best-url (if (and (stringp pdf-url) (not (string-empty-p pdf-url)))
                                  pdf-url
                                aurl)))
                (egaf-market-ui-open-announcement-modal
                 app atitle adate acol best-url body acode))))))
    (if (or (null client) (string-empty-p acode))
        (funcall show-doc "" "")
      (let* ((mem-hit (egaf-market-api--cache-get client ckey))
             (sql-hit (unless mem-hit (egaf-market-api--read-local-dataset ckey)))
             (cached-doc (or (cdr-safe mem-hit) (cdr-safe sql-hit))))
        (if (and cached-doc
                 (or (not (string-empty-p (or (plist-get cached-doc :content) "")))
                     (not (string-empty-p (or (plist-get cached-doc :pdf_url) "")))))
            (progn
              (unless mem-hit
                (egaf-market-api--cache-put client ckey cached-doc))
              (funcall show-doc
                       (plist-get cached-doc :content)
                       (plist-get cached-doc :pdf_url)))
          (unless (egaf-market-client-mock-p client)
            (egaf-ui-notify app "正在拉取公告全文…" :variant 'info :duration 1.2 :placement 'top-center))
          (egaf-market-api-call
           client "ann_detail" (list :art_code acode)
           (lambda (ok data _err)
             (if ok
                 (progn
                   (egaf-market-api--cache-put client ckey data)
                   (funcall show-doc (plist-get data :content) (plist-get data :pdf_url)))
               (funcall show-doc "" "")))))))))

(defun egaf-market-api-pinned-top-p (app symbol)
  "Return non-nil when SYMBOL is frozen at the top of APP's watchlist."
  (and (egaf-live-p app)
       (stringp symbol)
       (not (null (member symbol (egaf-untracked (egaf-get app :pinned-top)))))))

(defun egaf-market-api-group-save (app name &optional id symbol symbols on-done)
  "Create or rename custom watchlist group NAME (optional ID, SYMBOL, SYMBOLS)."
  (when (and (egaf-live-p app) (stringp name) (not (string-empty-p (string-trim name))))
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "watchlist_group_save"
       (append (list :name (string-trim name))
               (when id (list :id id))
               (when symbol (list :symbol symbol))
               (when symbols (list :symbols (vconcat symbols))))
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (let ((grps (plist-get data :groups)))
             (egaf-set app :watchlist-groups grps)
             (when-let* ((last-g (car (last grps))))
               (unless id
                 (egaf-set app :watch-filter (plist-get last-g :id))))
             (when (functionp on-done) (funcall on-done grps))
             (run-hook-with-args 'egaf-market-data-hook app)
             (egaf-ui-notify app (format "已保存自选分组: %s" (string-trim name))
                          :variant 'success :placement 'top-center))))))))

(defun egaf-market-api-group-delete (app id &optional on-done)
  "Delete custom watchlist group ID on APP."
  (when (and (egaf-live-p app) (stringp id))
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "watchlist_group_delete" (list :id id)
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (let ((grps (plist-get data :groups)))
             (egaf-batch
               (egaf-set app :watchlist-groups grps)
               (when (equal (egaf-untracked (egaf-get app :watch-filter)) id)
                 (egaf-set app :watch-filter 'all)))
             (when (functionp on-done) (funcall on-done grps))
             (run-hook-with-args 'egaf-market-data-hook app)
             (egaf-ui-notify app "已删除自选分组" :variant 'info :placement 'top-center))))))))

(defun egaf-market-api-reorder-list-nth (lst from-idx to-idx)
  "Return a new list moving element at FROM-IDX to TO-IDX in LST."
  (let ((n (length lst)))
    (if (or (< from-idx 0) (>= from-idx n)
            (< to-idx 0) (>= to-idx n)
            (= from-idx to-idx))
        (copy-sequence lst)
      (let* ((item (nth from-idx lst))
             (without (append (seq-take lst from-idx)
                              (nthcdr (1+ from-idx) lst))))
        (append (seq-take without to-idx)
                (list item)
                (nthcdr to-idx without))))))

(defun egaf-market-api-group-reorder (app id dir &optional on-done)
  "Move custom watchlist group ID by DIR (`-1' left/up or `1' right/down)."
  (when (and (egaf-live-p app) (stringp id))
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "watchlist_group_reorder" (list :id id :dir (if (< dir 0) -1 1))
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (let ((grps (plist-get data :groups)))
             (egaf-set app :watchlist-groups grps)
             (when (functionp on-done) (funcall on-done grps))
             (run-hook-with-args 'egaf-market-data-hook app))))))))

(defun egaf-market-api-group-set-order (app ordered-ids &optional on-done)
  "Persist full drag-reordered custom watchlist group ORDERED-IDS on APP."
  (when (and (egaf-live-p app) (listp ordered-ids))
    (let* ((cur (egaf-untracked (egaf-get app :watchlist-groups)))
           (optimistic nil))
      (dolist (gid ordered-ids)
        (when-let* ((g (cl-find gid cur :test #'equal
                                :key (lambda (x) (plist-get x :id)))))
          (push g optimistic)))
      (setq optimistic (nreverse optimistic))
      (dolist (g cur)
        (unless (cl-find (plist-get g :id) optimistic :test #'equal
                         :key (lambda (x) (plist-get x :id)))
          (setq optimistic (append optimistic (list g)))))
      (egaf-set app :watchlist-groups optimistic)
      (run-hook-with-args 'egaf-market-data-hook app)
      (egaf-market-api-call
       (egaf-untracked (egaf-get app :client))
       "watchlist_group_set_order"
       (list :ids (vconcat ordered-ids))
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (let ((grps (plist-get data :groups)))
             (egaf-set app :watchlist-groups grps)
             (when (functionp on-done) (funcall on-done grps))
             (run-hook-with-args 'egaf-market-data-hook app))))))))

(defun egaf-market-api-group-set-symbols (app group-id symbols &optional mode on-done)
  "Batch update symbols in custom watchlist GROUP-ID (`replace', `add', `remove')."
  (when (and (egaf-live-p app) (stringp group-id))
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "watchlist_group_set_symbols"
       (list :group_id group-id
             :symbols (vconcat (or symbols nil))
             :mode (or mode "replace"))
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (let ((grps (plist-get data :groups)))
             (egaf-batch
               (egaf-set app :watchlist-groups grps)
               (when-let* ((wl (plist-get data :watchlist)))
                 (egaf-set app :watchlist wl)))
             (when (functionp on-done) (funcall on-done grps))
             (run-hook-with-args 'egaf-market-data-hook app)
             (egaf-ui-notify app "✓ 已更新分组内自选成分"
                             :variant 'success :placement 'top-center))))))))

(defun egaf-market-api-group-toggle-sym (app group-id symbol &optional on-done)
  "Toggle membership of SYMBOL in custom watchlist GROUP-ID on APP."
  (when (and (egaf-live-p app) group-id symbol)
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "watchlist_group_toggle_sym"
       (list :group_id group-id :symbol symbol)
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (let ((grps (plist-get data :groups)))
             (egaf-set app :watchlist-groups grps)
             (when (functionp on-done) (funcall on-done grps))
             (run-hook-with-args 'egaf-market-data-hook app)
             (egaf-ui-notify app (if (plist-get data :added) "已移入自选分组" "已从该分组移除")
                          :variant 'info :placement 'top-center))))))))

(defun egaf-market-api-watchlist-pin-top (app symbol)
  "Toggle frozen pinned-top status of SYMBOL in APP's watchlist."
  (when (and (egaf-live-p app) symbol)
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "watchlist_pin_top" (list :symbol symbol)
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (egaf-batch
             (when-let* ((wl (plist-get data :watchlist)))
               (egaf-set app :watchlist wl))
             (when (plist-member data :pinned_top)
               (egaf-set app :pinned-top (plist-get data :pinned_top))))
           (run-hook-with-args 'egaf-market-data-hook app)
           (egaf-ui-notify app
                           (if (or (not (plist-member data :pinned))
                                   (plist-get data :pinned))
                               "⊤ 已置顶并冻结在自选顶部"
                             "已取消自选置顶")
                           :variant 'info :placement 'top-center)))))))

(defun egaf-market-api-alert-add (app symbol kind threshold &optional name note on-done cooldown-min)
  "Create live price, %chg, or technical alert on APP and persist to `alerts.json'."
  (when (and (egaf-live-p app) symbol (or (numberp threshold) (null threshold)))
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "alert_add"
       (append (list :symbol symbol :kind kind :threshold (or threshold 0)
                     :name (or name "") :note (or note ""))
               (when (integerp cooldown-min) (list :cooldown_min cooldown-min)))
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if ok
               (let ((als (plist-get data :alerts)))
                 (egaf-set app :alerts als)
                 (when (functionp on-done) (funcall on-done als))
                 (egaf-ui-notify
                  app (format "⚡ 已添加预警: %s %s"
                              (or name symbol)
                              (egaf-market-api--alert-rule-label
                               (list :kind kind :threshold (or threshold 0))))
                  :variant 'success :placement 'top-center))
             (egaf-ui-notify app (format "添加预警失败: %s" err)
                          :variant 'warning :placement 'top-center))))))))

(defun egaf-market-api-alert-history-load (app &optional on-done)
  "Load SQLite alert trigger history onto APP and optional ON-DONE."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "alert_history" (list :limit 80)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((items (plist-get data :items)))
           (egaf-set app :alert-history items)
           (when (functionp on-done) (funcall on-done items))))))))

(defun egaf-market-api-alert-history-clear (app &optional on-done)
  "Clear SQLite alert trigger history on APP and call optional ON-DONE."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "alert_history_clear" nil
     (lambda (ok _data _err)
       (when (and ok (egaf-live-p app))
         (egaf-set app :alert-history nil)
         (when (functionp on-done) (funcall on-done nil))
         (egaf-ui-notify app "已清空预警触发历史" :variant 'info :placement 'top-center))))))

(defun egaf-market-api-alerts-eval-now (app &optional on-done)
  "Run full multi-symbol price & technical alert sweep on APP right now."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "alerts_evaluate_all" nil
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((als (plist-get data :alerts))
               (hist (plist-get data :history))
               (trig (plist-get data :newly_triggered)))
           (egaf-batch
             (egaf-set app :alerts als)
             (egaf-set app :alert-history hist))
           (when trig
             (egaf-market-api--notify-triggered-alerts app trig))
           (when (functionp on-done) (funcall on-done als hist trig))
           (unless trig
             (egaf-ui-notify app "全标的规则巡检完成，暂无新触发"
                             :variant 'info :duration 1.8 :placement 'top-center))))))))

(defun egaf-market-api-alert-toggle (app id &optional on-done)
  "Enable or pause alert ID on APP."
  (when (and (egaf-live-p app) id)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "alert_toggle" (list :id id)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((als (plist-get data :alerts)))
           (egaf-set app :alerts als)
           (when (functionp on-done) (funcall on-done als))))))))

(defun egaf-market-api-alert-delete (app id &optional on-done)
  "Delete alert ID on APP."
  (when (and (egaf-live-p app) id)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "alert_delete" (list :id id)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((als (plist-get data :alerts)))
           (egaf-set app :alerts als)
           (when (functionp on-done) (funcall on-done als))))))))

(defun egaf-market-api-alerts-clear-triggered (app &optional on-done)
  "Remove all already-triggered alerts on APP."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "alerts_clear_triggered" nil
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((als (plist-get data :alerts)))
           (egaf-set app :alerts als)
           (when (functionp on-done) (funcall on-done als))))))))

(defun egaf-market-api-drawing-add (app symbol price &optional label)
  "Persist horizontal line at PRICE with optional LABEL on SYMBOL in APP."
  (when (and (egaf-live-p app) symbol (numberp price) (> price 0))
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "drawing_add" (list :symbol symbol :kind "hline" :price price :label (or label "画线"))
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let* ((kl (copy-sequence (egaf-untracked (egaf-get app :kline)))))
           (when (equal (plist-get kl :symbol) (plist-get data :symbol))
             (egaf-set app :kline (plist-put kl :drawings (plist-get data :drawings))))
           (egaf-ui-notify app (format "已在 %s 标注水平线" (format "%.2f" price))
                        :variant 'info :placement 'top-center)))))))

(defun egaf-market-api-drawing-add-2pt (app symbol kind date-a price-a date-b price-b &optional label)
  "Persist 2-point KIND drawing (DATE-A, PRICE-A, DATE-B, PRICE-B, LABEL) on APP.
SYMBOL identifies the target security."
  (when (and (egaf-live-p app) symbol (numberp price-a) (numberp price-b))
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "drawing_add"
     (list :symbol symbol :kind kind
           :date_a (or date-a "") :price_a price-a
           :date_b (or date-b "") :price_b price-b
           :ray t :label (or label (if (equal kind "fib") "黄金分割" "趋势线")))
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((kl (copy-sequence (egaf-untracked (egaf-get app :kline)))))
           (when (equal (plist-get kl :symbol) (plist-get data :symbol))
             (egaf-set app :kline (plist-put kl :drawings (plist-get data :drawings))))
           (egaf-ui-notify app (if (equal kind "fib") "已绘制黄金分割回撤位" "已绘制两点趋势射线")
                        :variant 'info :placement 'top-center)))))))

(defun egaf-market-api-drawing-undo (app symbol)
  "Remove the most recently added drawing on SYMBOL in APP."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "drawing_undo" (list :symbol symbol)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((kl (copy-sequence (egaf-untracked (egaf-get app :kline)))))
           (when (equal (plist-get kl :symbol) (plist-get data :symbol))
             (egaf-set app :kline (plist-put kl :drawings (plist-get data :drawings)))))
         (egaf-ui-notify app "已撤销上一条画线" :variant 'info :placement 'top-center))))))

(defun egaf-market-api-drawing-clear (app symbol)
  "Clear all user-drawn lines on SYMBOL in APP."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "drawing_clear" (list :symbol symbol)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let* ((kl (copy-sequence (egaf-untracked (egaf-get app :kline)))))
           (when (equal (plist-get kl :symbol) (plist-get data :symbol))
             (egaf-set app :kline (plist-put kl :drawings nil))))
         (egaf-ui-notify app "已清除当前标的画线" :variant 'info :placement 'top-center))))))

(defun egaf-market-api--sync-kline-note-dates (app symbol note-dates)
  "Update `:note_dates' to NOTE-DATES on APP when active K-line matches SYMBOL."
  (when (egaf-live-p app)
    (let ((kl (copy-sequence (egaf-untracked (egaf-get app :kline)))))
      (when (equal (plist-get kl :symbol) symbol)
        (egaf-set app :kline (plist-put kl :note_dates note-dates))))))

(defun egaf-market-api-notes-load (app symbol callback)
  "Fetch persisted in-GUI research notes for SYMBOL on APP and call CALLBACK."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "notes_list" (list :symbol symbol)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-market-api--sync-kline-note-dates
          app (plist-get data :symbol) (plist-get data :note_dates))
         (when (functionp callback)
           (funcall callback (plist-get data :items))))))))

(defun egaf-market-api-note-save (app symbol date tag text &optional price change-pct callback)
  "Save in-GUI research note TEXT (DATE, TAG) for SYMBOL on APP.
Optional PRICE, CHANGE-PCT, and CALLBACK update timeline state."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "note_save"
     (list :symbol symbol :date (or date "") :tag (or tag "盘面备忘")
           :text text :price price :change_pct change-pct)
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (progn
               (egaf-market-api--sync-kline-note-dates
                app (plist-get data :symbol) (plist-get data :note_dates))
               (when (functionp callback)
                 (funcall callback (plist-get data :items)))
               (egaf-ui-notify app "已保存盘面备忘并同步至 K 线锚点"
                            :variant 'success :placement 'top-center))
           (egaf-ui-notify app (format "保存失败: %s" err)
                        :variant 'warning :placement 'top-center)))))))

(defun egaf-market-api-note-delete (app symbol id &optional callback)
  "Delete in-GUI research note ID for SYMBOL on APP and call CALLBACK."
  (when (and (egaf-live-p app) symbol id)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "note_delete" (list :symbol symbol :id id)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-market-api--sync-kline-note-dates
          app (plist-get data :symbol) (plist-get data :note_dates))
         (when (functionp callback)
           (funcall callback (plist-get data :items))))))))

(defun egaf-market-api-load-pk (app &optional symbols days)
  "Fetch 2-to-4 stock comparison for SYMBOLS and DAYS onto APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (eff-syms (or symbols
                         (egaf-untracked (egaf-get app :pk-symbols))
                         (list (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899")
                               "sh600547" "sh600489")))
           (eff-days (or days (egaf-untracked (egaf-get app :pk-days)) 250))
           (ckey (format "pk:%s:%d" (string-join eff-syms ",") eff-days))
           (mem-hit (egaf-market-api--cache-get client ckey))
           (sql-hit (unless mem-hit
                      (egaf-market-api--read-local-dataset ckey 'cn-settled)))
           (hit (or mem-hit
                    (when sql-hit
                      (egaf-market-api--cache-put client ckey (cdr sql-hit))
                      (cons (if (car sql-hit) (float-time) 0.0) (cdr sql-hit)))))
           (gen (cl-incf (egaf-market-client-pk-gen client))))
      (egaf-batch
        (egaf-set app :pk-symbols eff-syms)
        (egaf-set app :pk-days eff-days)
        (if hit
            (progn
              (egaf-set app :pk-data (cdr hit))
              (egaf-set app :pk-loading nil))
          (egaf-set app :pk-loading t)))
      (unless (and hit (< (- (float-time) (car hit)) 25.0))
        (egaf-market-api-call
         client "multi_pk" (list :symbols (vconcat eff-syms) :days eff-days)
         (lambda (ok data err)
           (when (and (egaf-live-p app) (= gen (egaf-market-client-pk-gen client)))
             (egaf-batch
               (egaf-set app :pk-loading nil)
               (if ok
                   (progn
                     (egaf-market-api--cache-put client ckey data)
                     (when-let* ((rs (plist-get data :symbols)))
                       (egaf-set app :pk-symbols rs))
                     (egaf-set app :pk-data data))
                 (unless hit
                   (egaf-ui-notify app (format "多股对比暂未就绪: %s" err)
                                :variant 'warning :placement 'top-center)))))))))))

(defun egaf-market-api-real-holding-upsert (app symbol qty cost &optional note on-done)
  "Upsert real broker holding SYMBOL (QTY, COST, NOTE) on APP, then call ON-DONE."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "real_holding_upsert"
     (list :symbol symbol :qty qty :cost cost :note (or note ""))
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (progn
               (egaf-set app :real-holdings data)
               (when (functionp on-done) (funcall on-done data))
               (egaf-ui-notify app "实盘持仓账本已更新"
                            :variant 'success :placement 'top-center))
           (egaf-ui-notify app (format "录入持仓失败: %s" err)
                        :variant 'warning :placement 'top-center)))))))

(defun egaf-market-api-real-holding-delete (app symbol &optional on-done)
  "Remove real broker holding SYMBOL on APP, then call ON-DONE."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "real_holding_delete" (list :symbol symbol)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-set app :real-holdings data)
         (when (functionp on-done) (funcall on-done data))
         (egaf-ui-notify app "已从实盘记账本移除" :variant 'info :placement 'top-center))))))

(defun egaf-market-api-real-holdings-set (app items)
  "Batch replace real holdings list with ITEMS on APP."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "real_holdings_set" (list :items (vconcat items))
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (progn
               (egaf-set app :real-holdings data)
               (egaf-ui-notify app (format "实盘持仓账本已同步 (%d 只标的)"
                                        (or (plist-get data :count) 0))
                            :variant 'success :placement 'top-center))
           (egaf-ui-notify app (format "同步失败: %s" err)
                        :variant 'danger :placement 'top-center)))))))

(defun egaf-market-api-real-txn-add (app params &optional on-done)
  "Insert a real portfolio transaction PARAMS on APP and refresh snapshot."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "real_txn_add" params
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (progn
               (egaf-set app :real-holdings data)
               (when (functionp on-done) (funcall on-done data))
               (egaf-ui-notify app "已记入实盘交割流水并重算净值"
                               :variant 'success :placement 'top-center))
           (egaf-ui-notify app (format "记账失败: %s" err)
                           :variant 'warning :placement 'top-center)))))))

(defun egaf-market-api-real-txn-delete (app id &optional on-done)
  "Delete real portfolio transaction ID on APP and refresh snapshot."
  (when (and (egaf-live-p app) id)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "real_txn_delete" (list :id id)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-set app :real-holdings data)
         (when (functionp on-done) (funcall on-done data))
         (egaf-ui-notify app "已删除该笔交割流水并重算持仓"
                         :variant 'info :placement 'top-center))))))

(defun egaf-market-api-real-csv-preview (app csv-text file-path callback)
  "Preview broker CSV import from CSV-TEXT or FILE-PATH on APP."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "real_csv_preview" (list :csv (or csv-text "") :file_path (or file-path ""))
     (lambda (ok data err)
       (when (functionp callback)
         (funcall callback ok data err))))))

(defun egaf-market-api-real-csv-import (app csv-text file-path &optional on-done)
  "Commit deduplicated broker CSV transactions on APP."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "real_csv_import" (list :csv (or csv-text "") :file_path (or file-path ""))
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (let ((snap (plist-get data :snapshot))
                   (imp (or (plist-get data :imported) 0))
                   (skp (or (plist-get data :skipped) 0)))
               (when snap (egaf-set app :real-holdings snap))
               (when (functionp on-done) (funcall on-done data))
               (egaf-ui-notify app (format "CSV 导入完成: 新增 %d 笔，去重/跳过 %d 笔" imp skp)
                               :variant 'success :placement 'top-center))
           (egaf-ui-notify app (format "CSV 导入失败: %s" err)
                           :variant 'warning :placement 'top-center)))))))

(defun egaf-market-api-real-csv-export (app file-path &optional on-done)
  "Export real portfolio transaction ledger to FILE-PATH CSV on APP."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "real_csv_export" (list :file_path (or file-path ""))
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (progn
               (when (functionp on-done) (funcall on-done data))
               (egaf-ui-notify app (format "已导出 %d 笔交割流水至 %s"
                                           (or (plist-get data :rows_count) 0)
                                           (abbreviate-file-name (or file-path "")))
                               :variant 'success :placement 'top-center))
           (egaf-ui-notify app (format "CSV 导出失败: %s" err)
                           :variant 'warning :placement 'top-center)))))))

(defun egaf-market-api-run-backtest (app &optional strategy)
  "Run lightweight rule backtest for active symbol on APP with STRATEGY."
  (when (egaf-live-p app)
    (let* ((sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (per (or (egaf-untracked (egaf-get app :period)) "1D"))
           (adj (or (egaf-untracked (egaf-get app :adj)) "qfq"))
           (strat (or strategy (egaf-untracked (egaf-get app :backtest-preset)) "ma_cross")))
      (egaf-batch
        (egaf-set app :backtest-preset strat)
        (egaf-set app :backtest-loading t))
      (egaf-market-api-call
       (egaf-untracked (egaf-get app :client))
       "backtest"
       (list :symbol sym :period per :adj adj :days 360
             :strategy strat
             :indicator_cfg (egaf-market-api-indicator-cfg app))
       (lambda (ok data err)
         (when (egaf-live-p app)
           (egaf-batch
             (egaf-set app :backtest-loading nil)
             (when ok (egaf-set app :backtest-data data)))
           (unless ok
             (egaf-ui-notify app (format "回测暂不可用: %s" err)
                             :variant 'warning :placement 'top-center))))))))

(defun egaf-market-api-db-stats (app &optional callback)
  "Query local SQLite WAL storage stats on APP and pass to CALLBACK."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "db_stats" nil
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-set app :db-stats data)
         (when (functionp callback) (funcall callback data)))))))

(defun egaf-market-api-db-prune (app &optional max-age-days callback)
  "Prune local SQLite K-line/F9 cache older than MAX-AGE-DAYS on APP."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "db_prune" (list :max_age_days (or max-age-days 30))
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-ui-notify app (format "已清理 %d 条过期 SQLite 缓存"
                                     (or (plist-get data :deleted) 0))
                         :variant 'success :placement 'top-center)
         (egaf-market-api-db-stats app callback))))))

(defun egaf-market-api-health-check (app callback)
  "Probe upstream data-source latency on APP and pass report plist to CALLBACK."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "health_check" nil
     (lambda (ok data err)
       (when (functionp callback)
         (funcall callback ok data err))))))

(defun egaf-market-api-load-f1-ticks (app &optional symbol force-p callback)
  "Load full-day `F1' ticks and `F2' price levels for SYMBOL on APP.
When FORCE-P is non-nil, bypasses cache; passes result to CALLBACK."
  (when (egaf-live-p app)
    (let* ((sym (or symbol (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (client (egaf-untracked (egaf-get app :client)))
           (ckey (format "f1:%s" sym))
           (mem-hit (unless force-p (egaf-market-api--cache-get client ckey)))
           (sql-hit (unless (or force-p mem-hit)
                      (egaf-market-api--read-local-dataset ckey 'cn-settled)))
           (hit (or mem-hit
                    (when sql-hit
                      (egaf-market-api--cache-put client ckey (cdr sql-hit))
                      (cons (if (car sql-hit) (float-time) 0.0) (cdr sql-hit)))))
           (fresh-p (and hit (< (- (float-time) (car hit)) 6.0))))
      (if hit
          (progn
            (egaf-batch
              (egaf-set app :f1-loading (not fresh-p))
              (egaf-set app :f1-data (cdr hit)))
            (when (functionp callback)
              (funcall callback t (cdr hit) nil)))
        (egaf-set app :f1-loading t))
      (unless fresh-p
        (egaf-market-api-call
         client "f1_ticks"
         (list :symbol sym :force (if force-p t :false))
         (lambda (ok data err)
           (when (egaf-live-p app)
             (egaf-batch
               (egaf-set app :f1-loading nil)
               (when ok
                 (egaf-market-api--cache-put client ckey data)
                 (egaf-set app :f1-data data)
                 (when (equal (egaf-untracked (egaf-get app :selected-symbol)) sym)
                   (egaf-set app :dock-ticks-sym sym)
                   (egaf-set app :dock-ticks
                             (egaf-market-api--merge-newest-ticks
                              (plist-get (egaf-untracked (egaf-get app :live-f5)) :ticks)
                              (plist-get data :ticks))))))
             (when (functionp callback)
               (funcall callback ok data err))
             (unless (or ok hit)
               (egaf-ui-notify app (format "成交明细暂不可用: %s" err)
                               :variant 'warning :placement 'top-center)))))))))

(defun egaf-market-api-data-sync-status (app &optional callback)
  "Query missing-trading-day watermark status on APP and pass to CALLBACK."
  (when (egaf-live-p app)
    (let ((bms (or (egaf-untracked (egaf-get app :benchmark-symbols))
                   egaf-market-api-default-benchmarks)))
      (egaf-market-api-call
       (egaf-untracked (egaf-get app :client))
       "data_sync_status" (list :benchmarks (vconcat bms))
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (egaf-batch
             (egaf-set app :data-sync-status data)
             (when-let* ((dbs (plist-get data :db_stats)))
               (egaf-set app :db-stats dbs)))
           (when (functionp callback) (funcall callback data))))))))

(defun egaf-market-api-data-sync-run (app &optional scope-or-callback quiet-p callback)
  "Run Tongdaxin-style multi-dataset post-market batch download on APP.
SCOPE-OR-CALLBACK may be a scope (`\"watchlist\"', `\"core_indices\"',
`\"all_cn\"') or a completion CALLBACK; QUIET-P suppresses notifications."
  (when (egaf-live-p app)
    (let* ((has-scope-p (and scope-or-callback (not (functionp scope-or-callback))))
           (raw-scope (cond
                       ((stringp scope-or-callback) scope-or-callback)
                       ((and scope-or-callback (symbolp scope-or-callback))
                        (symbol-name scope-or-callback))
                       (t (egaf-untracked (egaf-get app :data-sync-scope)))))
           (eff-scope (if (member raw-scope '("watchlist" "core_indices" "all_cn"))
                          raw-scope
                        "watchlist"))
           (eff-cb (if has-scope-p callback scope-or-callback))
           (eff-ds (if quiet-p
                       '("daily" "min5_60" "f9_finance")
                     (or (egaf-untracked (egaf-get app :data-sync-datasets))
                         (if (equal eff-scope "watchlist")
                             '("daily" "min5_60" "f9_finance")
                           '("daily")))))
           (eff-span (if quiet-p
                         "incremental"
                       (or (egaf-untracked (egaf-get app :data-sync-span)) "incremental")))
           (eff-force (and (not quiet-p)
                           (not (null (egaf-untracked (egaf-get app :data-sync-force))))))
           (scope-lbl (pcase eff-scope
                        ("all_cn" "全市场沪深京 A 股")
                        ("core_indices" "核心 300 股 + 主流 ETF")
                        (_ "自选与持仓")))
           (bms (or (egaf-untracked (egaf-get app :benchmark-symbols))
                    egaf-market-api-default-benchmarks)))
      (egaf-batch
        (egaf-set app :data-sync-scope eff-scope)
        (egaf-set app :data-sync-running t)
        (egaf-set app :data-sync-progress nil))
      (unless quiet-p
        (egaf-ui-notify
         app (format "正在同步盘后数据 (%s)…" scope-lbl)
         :variant 'info :duration 2.0 :placement 'top-center))
      (egaf-market-api-call
       (egaf-untracked (egaf-get app :client))
       "data_sync_run"
       (list :scope eff-scope
             :datasets (vconcat eff-ds)
             :span eff-span
             :force (if eff-force t :false)
             :benchmarks (vconcat bms))
       (lambda (ok data err)
         (when (egaf-live-p app)
           (let ((cancelled-p (plist-get data :cancelled)))
             (egaf-batch
               (egaf-set app :data-sync-running nil)
               (egaf-set app :data-sync-progress nil)
               (egaf-set app :data-sync-force nil)
               (when ok
                 (egaf-set app :data-sync-last-result data))
               (when-let* ((sst (plist-get data :sync_status)))
                 (egaf-set app :data-sync-status sst))
               (when-let* ((dbs (plist-get data :db_stats)))
                 (egaf-set app :db-stats dbs)))
             (egaf-market-api-data-sync-status app eff-cb)
             (cond
              ((and ok cancelled-p)
               (unless quiet-p
                 (egaf-ui-notify
                  app (format "已暂停下载 (完成 %d/%d 项)"
                              (or (plist-get data :synced_symbols) 0)
                              (or (plist-get data :total_symbols) 0))
                  :variant 'info :duration 2.4 :placement 'top-center)))
              (ok
               (unless quiet-p
                 (egaf-ui-notify
                  app (format "✓ 盘后同步完成: 更新 %d · 跳过 %d (%.1fs)"
                              (or (plist-get data :series_updated) 0)
                              (or (plist-get data :skipped_fresh) 0)
                              (/ (float (or (plist-get data :elapsed_ms) 0)) 1000.0))
                  :variant 'success :duration 3.0 :placement 'top-center)))
              (t
               (unless quiet-p
                 (egaf-ui-notify app (format "盘后数据同步失败: %s" err)
                                 :variant 'warning :placement 'top-center)))))))))))

(defun egaf-market-api-data-sync-cancel (app)
  "Cancel an in-flight post-market batch OHLCV download on APP."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "data_sync_cancel" nil
     (lambda (_ok _data _err)
       (when (egaf-live-p app)
         (egaf-ui-notify app "正在安全停止盘后数据下载…"
                         :variant 'info :duration 1.8 :placement 'top-center))))))

(defun egaf-market-api-push-pattern-alerts (app &optional max-count)
  "Register breakout price alerts & push strategy digest for top pattern picks.
Processes up to MAX-COUNT (default 5) top-scoring rows in active `:scr-data'."
  (when (egaf-live-p app)
    (let* ((data (egaf-untracked (egaf-get app :scr-data)))
           (rows (seq-take (plist-get data :rows) (or max-count 5)))
           (client (egaf-untracked (egaf-get app :client))))
      (if (null rows)
          (egaf-ui-notify app "当前形态选股结果为空，请先筛选或运行盘后下载"
                          :variant 'warning :placement 'top-center)
        (let ((lines nil)
              (latest-alerts nil))
          (dolist (r rows)
            (let* ((sym (plist-get r :symbol))
                   (nm (or (plist-get r :name) sym))
                   (plbl (or (plist-get r :pattern_label) "形态突破"))
                   (blv (or (plist-get r :breakout_level) (plist-get r :last) 0.0))
                   (slv (or (plist-get r :stop_level) 0.0))
                   (last-px (or (plist-get r :last) blv))
                   (th (if (and (numberp blv) (> blv last-px))
                           blv
                         (string-to-number (format "%.2f" (* (float last-px) 1.01)))))
                   (note (format "%s · 颈线%g / 防守%g" plbl blv slv)))
              (push (format "• %s(%s) %s 现价%g 突破位%g 防守%g"
                            nm (or (plist-get r :code) sym) plbl last-px blv slv)
                    lines)
              (egaf-market-api-call
               client "alert_add"
               (list :symbol sym :name nm :kind "price_above"
                     :threshold th :note note)
               (lambda (ok adata _err)
                 (when (and ok (egaf-live-p app))
                   (setq latest-alerts (plist-get adata :alerts))
                   (egaf-set app :alerts latest-alerts))))))
          (let* ((digest (format "【EGAF 量化形态选股策略推送】\n%s"
                                 (string-join (nreverse lines) "\n")))
                 (cmd (bound-and-true-p egaf-market-alert-push-command)))
            (when (and cmd (not (eq egfx-default-backend 'mock)))
              (cond
               ((functionp cmd)
                (ignore-errors (funcall cmd digest (car rows))))
               ((and (consp cmd) (stringp (car cmd)) (executable-find (car cmd)))
                (ignore-errors
                  (apply #'start-process "egaf-market-pattern-push" nil
                         (append cmd (list digest)))))))
            (egaf-ui-notify
             app (format "⚡ 已为前 %d 只形态标的布设突破预警%s"
                         (length rows)
                         (if cmd "并外推策略清单" "（可在预警中心查看）"))
             :variant 'success :duration 3.2 :placement 'top-center)))))))

(defun egaf-market-api-watchlist-import-preview (app params callback)
  "Preview `.dat'/`.blk'/`.ebk'/`.csv' watchlist import PARAMS on APP.
Invokes CALLBACK with `(OK DATA ERR)'."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "watchlist_import_preview" params
     (lambda (ok data err)
       (when (functionp callback)
         (funcall callback ok data err))))))

(defun egaf-market-api-watchlist-import-commit (app params &optional callback)
  "Commit deduplicated watchlist import PARAMS on APP and invoke CALLBACK."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "watchlist_import_commit" params
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (progn
               (egaf-batch
                 (when-let* ((wl (plist-get data :watchlist)))
                   (egaf-set app :watchlist wl))
                 (when (plist-member data :watchlist_groups)
                   (egaf-set app :watchlist-groups (plist-get data :watchlist_groups)))
                 (when-let* ((gid (plist-get data :group_id)))
                   (egaf-set app :watch-filter gid)))
               (egaf-market-api-save-snapshot-async app)
               (run-hook-with-args 'egaf-market-data-hook app)
               (when (functionp callback) (funcall callback ok data nil))
               (egaf-ui-notify
                app (format "已导入 %d 只自选标的 (当前共 %d 只)"
                            (or (plist-get data :imported_count) 0)
                            (or (plist-get data :total_watchlist) 0))
                :variant 'success :duration 3.0 :placement 'top-center))
           (when (functionp callback) (funcall callback nil nil err))
           (egaf-ui-notify app (format "自选导入失败: %s" err)
                           :variant 'warning :placement 'top-center)))))))

(defun egaf-market-api-watchlist-export (app params &optional callback)
  "Export watchlist in `.blk' / `.ebk' / `.csv' / `.txt' format PARAMS on APP."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "watchlist_export" params
     (lambda (ok data err)
       (when (egaf-live-p app)
         (when (functionp callback) (funcall callback ok data err))
         (if ok
             (egaf-ui-notify
              app (format "已导出 %d 只自选标的 (%s)%s"
                          (or (plist-get data :count) 0)
                          (upcase (or (plist-get data :format) "TXT"))
                          (let ((p (plist-get data :path)))
                            (if (and (stringp p) (not (string-empty-p p)))
                                (format " 至 %s" (abbreviate-file-name p))
                              "")))
              :variant 'success :duration 3.0 :placement 'top-center)
           (egaf-ui-notify app (format "自选导出失败: %s" err)
                           :variant 'warning :placement 'top-center)))))))

;;;; Integrated AI Research Copilot API, Streaming Ingest & `< 0.5 ms' SQLite Recall

(defvar egaf-market-api--ai-seq 0
  "Monotonic request counter isolating concurrent or superseded AI streams.")

(defun egaf-market-api-ai-config-plist (app)
  "Build non-sensitive AI engine configuration plist from APP state."
  (list :provider (or (egaf-untracked (egaf-get app :ai-provider)) "deepseek")
        :base_url (or (egaf-untracked (egaf-get app :ai-base-url)) "https://api.deepseek.com/v1")
        :fast_model (or (egaf-untracked (egaf-get app :ai-fast-model)) "deepseek-chat")
        :deep_model (or (egaf-untracked (egaf-get app :ai-deep-model)) "deepseek-reasoner")
        :style (or (egaf-untracked (egaf-get app :ai-style)) "balanced")
        :custom_prompt (or (egaf-untracked (egaf-get app :ai-custom-prompt)) "")
        :risk_pct (float (or (egaf-untracked (egaf-get app :ai-risk-pct)) 1.0))
        :include_holdings (if (egaf-untracked (egaf-get app :ai-include-holdings nil)) t :false)
        :include_notes (if (egaf-untracked (egaf-get app :ai-include-notes t)) t :false)))

(defun egaf-market-api--read-local-ai (cache-key)
  "Read cached AI analysis CACHE-KEY from `market.sqlite' in `< 0.5 ms'."
  (when (and (not (eq egfx-default-backend 'mock))
             (stringp cache-key) (not (string-empty-p cache-key)))
    (when-let* ((db (egaf-market-api--open-local-db)))
      (condition-case nil
          (when-let* ((row (car (egaf-db-query
                                 db
                                 "SELECT scope, symbols_key, title, trade_date, provider,
                                         model, reasoning, content, meta_json, updated_at
                                  FROM ai_analyses WHERE cache_key = ?"
                                 (list cache-key))))
                      (content (nth 7 row))
                      ((and (stringp content) (not (string-empty-p content)))))
            (let* ((meta-str (nth 8 row))
                   (meta (and (stringp meta-str)
                              (not (string-empty-p meta-str))
                              (ignore-errors (egaf-market-api--json-to-lisp meta-str))))
                   (upd-ms (or (nth 9 row) 0))
                   (td (or (nth 3 row) ""))
                   (today-ymd (format-time-string "%Y-%m-%d")))
              (list :cache_key cache-key
                    :scope (or (nth 0 row) "stock")
                    :symbols_key (or (nth 1 row) "")
                    :title (or (nth 2 row) "")
                    :trade_date td
                    :same_day_p (equal td today-ymd)
                    :provider (or (nth 4 row) "")
                    :model (or (nth 5 row) "")
                    :reasoning (or (nth 6 row) "")
                    :content content
                    :ref_price (or (plist-get meta :ref_price)
                                   (plist-get (plist-get meta :actions) :ref_price))
                    :actions (plist-get meta :actions)
                    :context_summary (or (plist-get meta :context_summary) "")
                    :elapsed_ms (plist-get meta :elapsed_ms)
                    :updated_at upd-ms
                    :time_text (if (> upd-ms 0)
                                   (format-time-string "%m-%d %H:%M"
                                                       (seconds-to-time (/ (float upd-ms) 1000.0)))
                                 td))))
        (error nil)))))

(defun egaf-market-api--apply-cached-ai (app rec &optional fallback-sym)
  "Hydrate APP AI display state instantaneously from SQLite record REC."
  (let ((skey (plist-get rec :symbols_key)))
    (egaf-batch
      (egaf-set app :ai-req-id nil)
      (egaf-set app :ai-streaming nil)
      (egaf-set app :ai-followup-active nil)
      (egaf-set app :ai-error nil)
      (egaf-set app :ai-cache-key (plist-get rec :cache_key))
      (egaf-set app :ai-scope (or (plist-get rec :scope) "stock"))
      (egaf-set app :ai-symbols-key
                (if (and (stringp skey) (not (string-empty-p skey)))
                    skey
                  (or fallback-sym "")))
      (egaf-set app :ai-title (or (plist-get rec :title) ""))
      (egaf-set app :ai-summary-line (or (plist-get rec :context_summary) ""))
      (egaf-set app :ai-provider-used (or (plist-get rec :provider) ""))
      (egaf-set app :ai-model (or (plist-get rec :model) ""))
      (egaf-set app :ai-reasoning (or (plist-get rec :reasoning) ""))
      (egaf-set app :ai-reasoning-open nil)
      (egaf-set app :ai-content (or (plist-get rec :content) ""))
      (egaf-set app :ai-ref-price (or (plist-get rec :ref_price)
                                      (plist-get (plist-get rec :actions) :ref_price)))
      (egaf-set app :ai-actions (plist-get rec :actions))
      (egaf-set app :ai-mode (if (string-prefix-p "devil:" (or (plist-get rec :cache_key) ""))
                                 "devil"
                               "standard"))
      (egaf-set app :ai-elapsed-ms (plist-get rec :elapsed_ms))
      (egaf-set app :ai-updated-at (or (plist-get rec :time_text) "本地缓存"))
      (egaf-set app :ai-from-cache t)
      (egaf-set app :ai-turns nil))))

(defun egaf-market-api-ai-on-symbol-switch (app symbol)
  "Sync AI single-stock context on APP when user selects SYMBOL.
Always updates the right AI dock/drawer to SYMBOL on `terminal' (or whenever
AI is in single-stock context), cancelling any stale stream, resetting scroll,
and recalling `stock:SYMBOL' from SQLite in `< 0.5 ms' without spending tokens."
  (when (and (egaf-live-p app) (stringp symbol) (not (string-empty-p symbol)))
    (let ((cur-scope (or (egaf-untracked (egaf-get app :ai-scope)) "stock"))
          (cur-tab (or (egaf-untracked (egaf-get app :tab)) 'terminal))
          (drawer-p (egaf-untracked (egaf-get app :ai-drawer-open)))
          (streaming-p (egaf-untracked (egaf-get app :ai-streaming))))
      (when (or (eq cur-tab 'terminal)
                (equal cur-scope "stock")
                (and drawer-p
                     (member cur-scope '("screener" "alert" "announcement"))))
        (when streaming-p
          (egaf-market-api-ai-cancel app t))
        (when-let* ((soffs (egaf-app-scroll-offsets app)))
          (remhash 'mkt-ai-scroll soffs)
          (remhash 'mkt-ai-dscroll soffs))
        (if-let* ((cached (or (egaf-market-api--read-local-ai (format "stock:%s" symbol))
                              (egaf-market-api--read-local-ai (format "devil:stock:%s" symbol)))))
            (egaf-market-api--apply-cached-ai app cached symbol)
          (egaf-batch
            (egaf-set app :ai-req-id nil)
            (egaf-set app :ai-streaming nil)
            (egaf-set app :ai-followup-active nil)
            (egaf-set app :ai-error nil)
            (egaf-set app :ai-scope "stock")
            (egaf-set app :ai-mode "standard")
            (egaf-set app :ai-cache-key (format "stock:%s" symbol))
            (egaf-set app :ai-symbols-key symbol)
            (egaf-set app :ai-title "")
            (egaf-set app :ai-summary-line "")
            (egaf-set app :ai-reasoning "")
            (egaf-set app :ai-content "")
            (egaf-set app :ai-ref-price nil)
            (egaf-set app :ai-actions nil)
            (egaf-set app :ai-from-cache nil)
            (egaf-set app :ai-turns nil)))))))

(defun egaf-market-api--ingest-ai-chunk (app data)
  "Ingest streaming `ai_chunk' DATA onto APP if `:req_id' matches active request."
  (let ((rid (plist-get data :req_id))
        (active-id (egaf-untracked (egaf-get app :ai-req-id))))
    (when (and rid active-id (equal rid active-id))
      (let ((r-delta (or (plist-get data :reasoning_delta) ""))
            (c-delta (or (plist-get data :content_delta) ""))
            (fu-p (egaf-untracked (egaf-get app :ai-followup-active))))
        (egaf-batch
          (when-let* ((m (plist-get data :model)))
            (egaf-set app :ai-model m))
          (when-let* ((el (plist-get data :elapsed_ms)))
            (egaf-set app :ai-elapsed-ms el))
          (if fu-p
              (let* ((turns (copy-sequence (egaf-untracked (egaf-get app :ai-turns))))
                     (last-turn (copy-sequence (car (last turns)))))
                (when last-turn
                  (unless (string-empty-p r-delta)
                    (setq last-turn (plist-put last-turn :reasoning
                                               (concat (or (plist-get last-turn :reasoning) "") r-delta))))
                  (unless (string-empty-p c-delta)
                    (setq last-turn (plist-put last-turn :content
                                               (concat (or (plist-get last-turn :content) "") c-delta))))
                  (egaf-set app :ai-turns (append (butlast turns) (list last-turn)))))
            (unless (string-empty-p r-delta)
              (egaf-set app :ai-reasoning
                        (concat (or (egaf-untracked (egaf-get app :ai-reasoning)) "") r-delta)))
            (unless (string-empty-p c-delta)
              (egaf-set app :ai-content
                        (concat (or (egaf-untracked (egaf-get app :ai-content)) "") c-delta)))))))))

(defun egaf-market-api--ingest-ai-done (app data)
  "Finalize completed `ai_done' stream DATA onto APP."
  (let ((rid (plist-get data :req_id))
        (active-id (egaf-untracked (egaf-get app :ai-req-id))))
    (when (and rid active-id (equal rid active-id))
      (let ((fu-p (egaf-untracked (egaf-get app :ai-followup-active)))
            (now-txt (format-time-string "%H:%M:%S")))
        (egaf-batch
          (egaf-set app :ai-streaming nil)
          (egaf-set app :ai-req-id nil)
          (egaf-set app :ai-followup-active nil)
          (egaf-set app :ai-error nil)
          (egaf-set app :ai-from-cache nil)
          (egaf-set app :ai-updated-at now-txt)
          (when-let* ((m (plist-get data :model)))
            (egaf-set app :ai-model m))
          (when-let* ((el (plist-get data :elapsed_ms)))
            (egaf-set app :ai-elapsed-ms el))
          (when-let* ((rpx (or (plist-get data :ref_price)
                               (plist-get (plist-get data :actions) :ref_price))))
            (egaf-set app :ai-ref-price rpx))
          (when-let* ((acts (plist-get data :actions)))
            (egaf-set app :ai-actions acts))
          (if fu-p
              (let* ((turns (copy-sequence (egaf-untracked (egaf-get app :ai-turns))))
                     (last-turn (copy-sequence (car (last turns)))))
                (when last-turn
                  (setq last-turn (plist-put last-turn :reasoning (or (plist-get data :reasoning) ""))
                        last-turn (plist-put last-turn :content (or (plist-get data :content) ""))
                        last-turn (plist-put last-turn :model (or (plist-get data :model) ""))
                        last-turn (plist-put last-turn :streaming nil))
                  (egaf-set app :ai-turns (append (butlast turns) (list last-turn)))))
            (when-let* ((ttl (plist-get data :title)))
              (unless (string-empty-p ttl) (egaf-set app :ai-title ttl)))
            (when-let* ((sum (plist-get data :context_summary)))
              (unless (string-empty-p sum) (egaf-set app :ai-summary-line sum)))
            (egaf-set app :ai-reasoning (or (plist-get data :reasoning) ""))
            (egaf-set app :ai-content (or (plist-get data :content) ""))))))))

(defun egaf-market-api--ingest-ai-error (app data)
  "Handle `ai_error' push event DATA on APP."
  (let ((rid (plist-get data :req_id))
        (active-id (egaf-untracked (egaf-get app :ai-req-id))))
    (when (and rid active-id (equal rid active-id))
      (egaf-batch
        (egaf-set app :ai-streaming nil)
        (egaf-set app :ai-req-id nil)
        (egaf-set app :ai-followup-active nil)
        (egaf-set app :ai-error (or (plist-get data :error) "AI 请求失败"))))))

(defun egaf-market-api-ai-apply-provider-preset (app provider-id)
  "Switch APP to built-in AI PROVIDER-ID preset and refresh credential status."
  (when-let* ((ent (assoc provider-id egaf-market-api-ai-providers)))
    (let ((pl (cdr ent)))
      (egaf-batch
        (egaf-set app :ai-provider provider-id)
        (egaf-set app :ai-base-url (plist-get pl :base-url))
        (egaf-set app :ai-fast-model (plist-get pl :fast))
        (egaf-set app :ai-deep-model (plist-get pl :deep))
        (egaf-set app :ai-test-result nil))
      (egaf-market-api-save-settings app)
      (egaf-market-api-ai-refresh-status app))))

(defun egaf-market-api-ai-refresh-status (app &optional callback)
  "Query masked AI credential & provider status on APP."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "ai_status"
     (egaf-market-api-ai-config-plist app)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-set app :ai-status data)
         (when (functionp callback) (funcall callback data)))))))

(defun egaf-market-api-ai-save-key (app provider-id api-key &optional clear-p callback)
  "Persist `0600' API-KEY for PROVIDER-ID via worker `ai_save_key'."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "ai_save_key"
     (append (egaf-market-api-ai-config-plist app)
             (list :provider provider-id
                   :apiKey (or api-key "")
                   :clear (if clear-p t :false)))
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (progn
               (egaf-batch
                 (egaf-set app :ai-status data)
                 (egaf-set app :ai-test-result nil))
               (when (functionp callback) (funcall callback t data nil))
               (egaf-ui-notify app (if clear-p "已清除本地保存的 API Key" "API Key 已加密权限 (0600) 保存至本地 ai.json")
                               :variant 'success :duration 2.6 :placement 'top-center))
           (when (functionp callback) (funcall callback nil nil err))
           (egaf-ui-notify app (format "保存 API Key 失败: %s" err)
                           :variant 'warning :placement 'top-center)))))))

(defun egaf-market-api-ai-test (app &optional callback)
  "Run live AI endpoint connectivity & latency probe on APP."
  (when (egaf-live-p app)
    (egaf-batch
      (egaf-set app :ai-testing t)
      (egaf-set app :ai-test-result nil))
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "ai_test"
     (egaf-market-api-ai-config-plist app)
     (lambda (ok data err)
       (when (egaf-live-p app)
         (let ((res (if ok data (list :ok nil :error (or err "连接失败")))))
           (egaf-batch
             (egaf-set app :ai-testing nil)
             (egaf-set app :ai-test-result res))
           (when (functionp callback) (funcall callback res))
           (if (plist-get res :ok)
               (egaf-ui-notify
                app (format "AI 连通正常: %s (%s) · %d ms"
                            (or (plist-get res :provider_label) (plist-get res :provider) "")
                            (or (plist-get res :model) "")
                            (or (plist-get res :latency_ms) 0))
                :variant 'success :duration 3.0 :placement 'top-center)
             (egaf-ui-notify
              app (format "AI 连接测试未通过: %s" (or (plist-get res :error) "未知错误"))
              :variant 'warning :duration 4.0 :placement 'top-center))))))))

(defun egaf-market-api-ai-cancel (app &optional quiet-p)
  "Abort any in-flight AI stream on APP."
  (when (egaf-live-p app)
    (let ((rid (egaf-untracked (egaf-get app :ai-req-id))))
      (egaf-batch
        (egaf-set app :ai-req-id nil)
        (egaf-set app :ai-streaming nil)
        (egaf-set app :ai-followup-active nil))
      (when rid
        (egaf-market-api-call
         (egaf-untracked (egaf-get app :client))
         "ai_cancel" (list :req_id rid) #'ignore)
        (unless quiet-p
          (egaf-ui-notify app "已停止当前 AI 研判流" :variant 'info :duration 1.6 :placement 'top-center))))))

(cl-defun egaf-market-api-ai-analyze (app &key (scope "stock") (mode "standard")
                                          symbol symbols days underlying expiry
                                          opt-legs strategy-preset
                                          art-code ann-title ann-date ann-body
                                          rule-label alert-message triggered-at
                                          (tier "deep") prompt force open-panel)
  "Launch or recall data-grounded AI research on APP for SCOPE.
When OPEN-PANEL is non-nil, automatically reveals the AI tab/drawer."
  (when (egaf-live-p app)
    (when open-panel
      (let* ((tab (egaf-untracked (egaf-get app :tab 'terminal)))
             (cv (egaf-canvas-of app))
             (cvi (and cv (egfx-live-p cv) (egfx-canvas-info cv)))
             (vw (float (or (plist-get cvi :width) 1280.0))))
        (if (and (eq tab 'terminal) (>= vw 1020.0))
            (egaf-batch
              (egaf-set app :f5-dock-open t)
              (egaf-set app :f5-sub 'ai))
          (egaf-set app :ai-drawer-open t))))
    (let* ((eff-sym (or symbol (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (eff-syms (or symbols (egaf-untracked (egaf-get app :pk-symbols))
                         (list eff-sym "hk00700")))
           (eff-days (or days (egaf-untracked (egaf-get app :pk-days)) 250))
           (eff-und (or underlying (egaf-untracked (egaf-get app :opt-underlying)) "510050"))
           (eff-exp (or expiry (egaf-untracked (egaf-get app :opt-expiry)) ""))
           (eff-legs (or opt-legs (egaf-untracked (egaf-get app :opt-legs))))
           (eff-spreset (or strategy-preset
                            (when-let* ((sp (egaf-untracked (egaf-get app :opt-strategy-preset))))
                              (symbol-name sp))
                            ""))
           (pmode (symbol-name (or (egaf-untracked (egaf-get app :paper-mode)) 'real)))
           (devil-p (and (equal scope "stock") (equal mode "devil")))
           (ckey (pcase scope
                   ("pk" (format "pk:%s:%d"
                                 (mapconcat #'identity (sort (copy-sequence eff-syms) #'string<) ",")
                                 eff-days))
                   ("review" (format "review:%s" (format-time-string "%Y-%m-%d")))
                   ("portfolio" (format "portfolio:%s" pmode))
                   ("options" (format "options:%s:%s" eff-und (if (string-empty-p eff-exp) "near" eff-exp)))
                   ("announcement" (format "ann:%s:%s" eff-sym (or art-code (substring (or ann-title "doc") 0 (min 20 (length (or ann-title "doc")))))))
                   ("alert" (format "alert:%s:%s" eff-sym (or rule-label "trig")))
                   (_ (if devil-p (format "devil:%s" eff-sym) (format "stock:%s" eff-sym)))))
           (cached (and (not force) (null prompt)
                        (not (member scope '("alert" "announcement")))
                        (egaf-market-api--read-local-ai ckey))))
      (if (and cached (plist-get cached :same_day_p))
          (egaf-market-api--apply-cached-ai app cached)
        (let ((req-id (format "ai_%d_%d" (cl-incf egaf-market-api--ai-seq)
                              (round (* 1000 (float-time))))))
          (egaf-batch
            (egaf-set app :ai-req-id req-id)
            (egaf-set app :ai-streaming t)
            (egaf-set app :ai-followup-active nil)
            (egaf-set app :ai-error nil)
            (egaf-set app :ai-from-cache nil)
            (egaf-set app :ai-scope scope)
            (egaf-set app :ai-mode (if devil-p "devil" "standard"))
            (egaf-set app :ai-cache-key ckey)
            (egaf-set app :ai-symbols-key
                      (pcase scope
                        ("pk" (mapconcat #'identity eff-syms ","))
                        ("options" (format "%s:%s" eff-und eff-exp))
                        (_ eff-sym)))
            (egaf-set app :ai-title
                      (pcase scope
                        ("pk" "正在拉取 12 维多股矩阵并生成横向裁决…")
                        ("review" "正在汇总全市场涨跌广度、连板梯队与电报主线…")
                        ("portfolio" "正在扫描持仓集中度、历史交割行为与风控敞口…")
                        ("options" (format "正在计算 %s 期权链隐波溢价 (IV vs HV20) 与希腊字母策略…" eff-und))
                        ("announcement" (format "正在拆解 %s 公告核心条款与股价预期差…" eff-sym))
                        ("alert" (format "正在串联板块联动、大盘广度与快讯归因 %s 异动…" eff-sym))
                        (_ (if devil-p
                               (format "正在对 %s 执行空头视角反方挑刺与风险压力测试…" eff-sym)
                             (format "正在组装 %s 盘口、5策略回测胜率、筹码与 F9 同业估值…" eff-sym)))))
            (egaf-set app :ai-summary-line "")
            (egaf-set app :ai-reasoning "")
            (egaf-set app :ai-reasoning-open nil)
            (egaf-set app :ai-content "")
            (egaf-set app :ai-ref-price nil)
            (egaf-set app :ai-actions nil)
            (egaf-set app :ai-elapsed-ms 0)
            (egaf-set app :ai-turns nil))
          (egaf-market-api-call
           (egaf-untracked (egaf-get app :client))
           "ai_analyze"
           (list :req_id req-id
                 :scope scope
                 :mode (if devil-p "devil" "standard")
                 :symbol eff-sym
                 :period (or (egaf-untracked (egaf-get app :period)) "1D")
                 :adj (or (egaf-untracked (egaf-get app :adj)) "qfq")
                 :symbols (vconcat eff-syms)
                 :days eff-days
                 :underlying eff-und
                 :expiry eff-exp
                 :opt_legs (vconcat
                            (mapcar (lambda (lg)
                                      (list :side (symbol-name (or (plist-get lg :side) 'call))
                                            :dir (symbol-name (or (plist-get lg :dir) 'long))
                                            :strike (plist-get lg :strike)
                                            :qty (or (plist-get lg :qty) 1)
                                            :price (plist-get lg :price)
                                            :delta (plist-get lg :delta)
                                            :theta (plist-get lg :theta)
                                            :vega (plist-get lg :vega)))
                                    eff-legs))
                 :strategy_preset eff-spreset
                 :art_code art-code
                 :ann_title ann-title
                 :ann_date ann-date
                 :ann_body ann-body
                 :rule_label rule-label
                 :alert_message alert-message
                 :triggered_at triggered-at
                 :paper_mode pmode
                 :tier tier
                 :prompt prompt
                 :ai_config (egaf-market-api-ai-config-plist app))
           (lambda (ok data err)
             (when (and (egaf-live-p app)
                        (equal req-id (egaf-untracked (egaf-get app :ai-req-id))))
               (if ok
                   (egaf-batch
                     (when-let* ((ttl (plist-get data :title)))
                       (egaf-set app :ai-title ttl))
                     (when-let* ((sum (plist-get data :summary_line)))
                       (egaf-set app :ai-summary-line sum))
                     (when-let* ((m (plist-get data :model)))
                       (egaf-set app :ai-model m))
                     (when-let* ((pv (plist-get data :provider)))
                       (egaf-set app :ai-provider-used pv)))
                 (egaf-batch
                   (egaf-set app :ai-streaming nil)
                   (egaf-set app :ai-req-id nil)
                   (egaf-set app :ai-error (or err "启动 AI 研判失败"))))))))))))

(defun egaf-market-api-ai-followup (app &optional explicit-question)
  "Send a contextual follow-up question in the active AI research session."
  (when (egaf-live-p app)
    (let ((q (string-trim (or explicit-question
                              (egaf-untracked (egaf-get app :ai-followup-input))
                              ""))))
      (when (not (string-empty-p q))
        (let* ((scope (or (egaf-untracked (egaf-get app :ai-scope)) "stock"))
               (base-content (or (egaf-untracked (egaf-get app :ai-content)) ""))
               (prev-turns (egaf-untracked (egaf-get app :ai-turns)))
               (hist nil)
               (req-id (format "ai_fu_%d_%d" (cl-incf egaf-market-api--ai-seq)
                               (round (* 1000 (float-time))))))
          (unless (string-empty-p base-content)
            (push (list :role "assistant" :content base-content) hist))
          (dolist (tr prev-turns)
            (when (plist-get tr :question)
              (push (list :role "user" :content (plist-get tr :question)) hist))
            (when (and (stringp (plist-get tr :content))
                       (not (string-empty-p (plist-get tr :content))))
              (push (list :role "assistant" :content (plist-get tr :content)) hist)))
          (setq hist (nreverse hist))
          (egaf-batch
            (egaf-set app :ai-followup-input "")
            (egaf-set app :ai-req-id req-id)
            (egaf-set app :ai-streaming t)
            (egaf-set app :ai-followup-active t)
            (egaf-set app :ai-error nil)
            (egaf-set app :ai-turns
                      (append prev-turns
                              (list (list :question q :reasoning "" :content "" :streaming t)))))
          (egaf-market-api-call
           (egaf-untracked (egaf-get app :client))
           "ai_analyze"
           (list :req_id req-id
                 :scope scope
                 :mode (or (egaf-untracked (egaf-get app :ai-mode)) "standard")
                 :symbol (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899")
                 :period (or (egaf-untracked (egaf-get app :period)) "1D")
                 :adj (or (egaf-untracked (egaf-get app :adj)) "qfq")
                 :symbols (vconcat (or (egaf-untracked (egaf-get app :pk-symbols))
                                       '("sh601899" "hk00700")))
                 :days (or (egaf-untracked (egaf-get app :pk-days)) 250)
                 :underlying (or (egaf-untracked (egaf-get app :opt-underlying)) "510050")
                 :expiry (or (egaf-untracked (egaf-get app :opt-expiry)) "")
                 :paper_mode (symbol-name (or (egaf-untracked (egaf-get app :paper-mode)) 'real))
                 :tier "fast"
                 :is_followup t
                 :followup_question q
                 :history (vconcat hist)
                 :ai_config (egaf-market-api-ai-config-plist app))
           (lambda (ok _data err)
             (when (and (not ok) (egaf-live-p app)
                        (equal req-id (egaf-untracked (egaf-get app :ai-req-id))))
               (egaf-batch
                 (egaf-set app :ai-streaming nil)
                 (egaf-set app :ai-req-id nil)
                 (egaf-set app :ai-followup-active nil)
                 (egaf-set app :ai-error (or err "追问请求失败")))))))))))

(defun egaf-market-api-ai-screener (app &optional explicit-query no-commentary)
  "Compile natural-language EXPLICIT-QUERY into Screener filters on APP."
  (when (egaf-live-p app)
    (let ((q (string-trim (or explicit-query
                              (egaf-untracked (egaf-get app :scr-ai-query))
                              ""))))
      (if (string-empty-p q)
          (egaf-ui-notify app "请输入自然语言选股描述，例如：PE<20 ROE>15% 主力净流入 医药"
                          :variant 'info :duration 2.6 :placement 'top-center)
        (let ((req-id (format "ai_scr_%d_%d" (cl-incf egaf-market-api--ai-seq)
                              (round (* 1000 (float-time))))))
          (egaf-batch
            (egaf-set app :scr-ai-query q)
            (egaf-set app :scr-loading t)
            (egaf-set app :scr-ai-loading t)
            (unless no-commentary
              (egaf-set app :ai-req-id req-id)
              (egaf-set app :ai-streaming t)
              (egaf-set app :ai-followup-active nil)
              (egaf-set app :ai-error nil)
              (egaf-set app :ai-scope "screener")
              (egaf-set app :ai-title (format "AI 选股精评：%s" q))
              (egaf-set app :ai-reasoning "")
              (egaf-set app :ai-content "")
              (egaf-set app :ai-actions nil)
              (egaf-set app :ai-turns nil)))
          (egaf-market-api-call
           (egaf-untracked (egaf-get app :client))
           "ai_screener"
           (list :query q
                 :req_id req-id
                 :stream_commentary (if no-commentary :false t)
                 :ai_config (egaf-market-api-ai-config-plist app))
           (lambda (ok data err)
             (when (egaf-live-p app)
               (if (not ok)
                   (progn
                     (egaf-batch
                       (egaf-set app :scr-loading nil)
                       (egaf-set app :scr-ai-loading nil)
                       (when (equal req-id (egaf-untracked (egaf-get app :ai-req-id)))
                         (egaf-set app :ai-streaming nil)
                         (egaf-set app :ai-req-id nil)))
                     (egaf-ui-notify app (format "AI 选股解析失败: %s" err)
                                     :variant 'warning :placement 'top-center))
                 (let ((scr (plist-get data :screener))
                       (tags (plist-get data :applied_tags))
                       (flt (plist-get data :filters)))
                   (egaf-batch
                     (egaf-set app :scr-loading nil)
                     (egaf-set app :scr-ai-loading nil)
                     (egaf-set app :scr-ai-tags tags)
                     (when (plist-get flt :preset)
                       (egaf-set app :scr-preset (plist-get flt :preset)))
                     (egaf-set app :scr-board-code (plist-get scr :board_code))
                     (egaf-set app :scr-board-name (plist-get scr :board_name))
                     (egaf-set app :scr-data scr))
                   (egaf-ui-notify
                    app (format "AI 已筛出 %d 只标的" (or (plist-get scr :total) 0))
                    :variant 'success :duration 2.6 :placement 'top-center)))))))))))

(defun egaf-market-api-ai-save-to-note (app)
  "Persist active AI research conclusion into `盘面随手记' for current symbol."
  (when (egaf-live-p app)
    (let* ((sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (txt (string-trim (or (egaf-untracked (egaf-get app :ai-content)) "")))
           (q (or (egaf-untracked (egaf-get app :live-quote))
                  (plist-get (egaf-untracked (egaf-get app :kline)) :quote)))
           (today (format-time-string "%Y-%m-%d")))
      (if (string-empty-p txt)
          (egaf-ui-notify app "当前暂无可保存的 AI 研判正文" :variant 'info :placement 'top-center)
        (egaf-market-api-call
         (egaf-untracked (egaf-get app :client))
         "note_save"
         (list :symbol sym
               :date today
               :tag "AI投研"
               :price (plist-get q :last)
               :change_pct (plist-get q :change_pct)
               :text (if (> (length txt) 900) (concat (substring txt 0 900) "…") txt))
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if ok
                 (progn
                   (when-let* ((kl (copy-sequence (egaf-untracked (egaf-get app :kline))))
                               (nd (plist-get data :note_dates)))
                     (when (equal (plist-get kl :symbol) sym)
                       (egaf-set app :kline (plist-put kl :note_dates nd))))
                   (egaf-ui-notify app (format "已存入 %s 随手记" sym)
                                   :variant 'success :duration 2.4 :placement 'top-center))
               (egaf-ui-notify app (format "保存随手记失败: %s" err)
                               :variant 'warning :placement 'top-center)))))))))

(defun egaf-market-api-ai-level-alert (app level-plist)
  "Create a live price alert on APP from AI-extracted LEVEL-PLIST."
  (when (and (egaf-live-p app) (consp level-plist))
    (let ((sym (or (plist-get level-plist :symbol)
                   (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
          (px (plist-get level-plist :price))
          (knd (or (plist-get level-plist :alert_kind) "price_below"))
          (tag (or (plist-get level-plist :tag) "关键位")))
      (when (numberp px)
        (egaf-market-api-call
         (egaf-untracked (egaf-get app :client))
         "alert_add"
         (list :symbol sym :kind knd :threshold px
               :note (format "AI %s位 %s" tag (or (plist-get level-plist :price_text) px)))
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if ok
                 (progn
                   (when-let* ((als (plist-get data :alerts)))
                     (egaf-set app :alerts als))
                   (egaf-ui-notify
                    app (format "已设 AI %s预警: %s %s %s"
                                tag sym
                                (if (equal knd "price_above") "≥" "≤")
                                (or (plist-get level-plist :price_text) px))
                    :variant 'success :duration 2.6 :placement 'top-center))
               (egaf-ui-notify app (format "添加预警失败: %s" err)
                               :variant 'warning :placement 'top-center)))))))))

(defun egaf-market-api-ai-level-hline (app level-plist)
  "Draw a horizontal K-line price level on APP from AI-extracted LEVEL-PLIST."
  (when (and (egaf-live-p app) (consp level-plist))
    (let ((sym (or (plist-get level-plist :symbol)
                   (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
          (px (plist-get level-plist :price))
          (tag (or (plist-get level-plist :tag) "关键位")))
      (when (numberp px)
        (egaf-market-api-call
         (egaf-untracked (egaf-get app :client))
         "drawing_add"
         (list :symbol sym :kind "hline" :price px
               :label (format "AI%s %s" tag (or (plist-get level-plist :price_text) px)))
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if ok
                 (progn
                   (when-let* ((kl (copy-sequence (egaf-untracked (egaf-get app :kline))))
                               (drs (plist-get data :drawings)))
                     (when (equal (plist-get kl :symbol) sym)
                       (egaf-set app :kline (plist-put kl :drawings drs))))
                   (egaf-ui-notify
                    app (format "已在 K 线标出 AI %s水平线 %s"
                                tag (or (plist-get level-plist :price_text) px))
                    :variant 'success :duration 2.4 :placement 'top-center))
               (egaf-ui-notify app (format "画线失败: %s" err)
                               :variant 'warning :placement 'top-center)))))))))

(defun egaf-market-api-ai-cache-drift-status (app &optional live-px)
  "Compute live price drift & level-breach status for cached AI report on APP.
Optional LIVE-PX overrides APP's active quote price."
  (when (and (egaf-live-p app)
             (equal (egaf-untracked (egaf-get app :ai-scope)) "stock"))
    (let* ((sym (or (egaf-untracked (egaf-get app :selected-symbol)) ""))
           (q (or (egaf-untracked (egaf-get app :live-quote))
                  (plist-get (egaf-untracked (egaf-get app :kline)) :quote)))
           (cur-px (or live-px
                       (and (equal (plist-get q :symbol) sym) (plist-get q :last))))
           (acts (egaf-untracked (egaf-get app :ai-actions)))
           (ref-px (or (egaf-untracked (egaf-get app :ai-ref-price))
                       (plist-get acts :ref_price)))
           (levels (plist-get acts :levels)))
      (when (and (numberp cur-px) (> cur-px 0)
                 (numberp ref-px) (> ref-px 0))
        (let* ((drift-pct (* 100.0 (/ (- (float cur-px) (float ref-px)) (float ref-px))))
               (def-lv (or (cl-find "防守" levels :key (lambda (x) (plist-get x :tag)) :test #'equal)
                           (car (last (cl-remove-if-not
                                       (lambda (x) (equal (plist-get x :alert_kind) "price_below"))
                                       levels)))))
               (res-lv (car (cl-remove-if-not
                             (lambda (x) (equal (plist-get x :alert_kind) "price_above"))
                             levels)))
               (def-px (plist-get def-lv :price))
               (res-px (plist-get res-lv :price)))
          (cond
           ((and (numberp def-px) (< def-px ref-px) (< cur-px (* def-px 0.998)))
            (list :severity 'danger
                  :drift_pct drift-pct
                  :breached t
                  :text (format "现价 %g 较研判时 %+.2f%%，已跌破原%s位 %g · 原逻辑失效，建议重研"
                                cur-px drift-pct (or (plist-get def-lv :tag) "防守") def-px)))
           ((and (numberp res-px) (> res-px ref-px) (> cur-px (* res-px 1.002)))
            (list :severity 'accent
                  :drift_pct drift-pct
                  :breached t
                  :text (format "现价 %g 较研判时 %+.2f%%，已突破原%s位 %g · 可重研上移止盈位"
                                cur-px drift-pct (or (plist-get res-lv :tag) "压力") res-px)))
           ((>= (abs drift-pct) 2.5)
            (list :severity 'warning
                  :drift_pct drift-pct
                  :breached nil
                  :text (format "现价较研判基准 (%g) 已偏移 %+.2f%% · 可按需重研校准"
                                ref-px drift-pct)))
           ((>= (abs drift-pct) 0.05)
            (list :severity 'calm
                  :drift_pct drift-pct
                  :breached nil
                  :text (format "较研判基准 (%g) %+.2f%% · 关键位仍有效"
                                ref-px drift-pct)))
           (t nil)))))))

(defun egaf-market-api-ai-plan-draft (app &optional plan-override)
  "Populate conditional plan order draft on APP from AI trade plan.
Optional PLAN-OVERRIDE overrides APP's active `:trade_plan' plist."
  (when (egaf-live-p app)
    (let* ((sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (acts (egaf-untracked (egaf-get app :ai-actions)))
           (plan (or plan-override (plist-get acts :trade_plan)))
           (q (or (egaf-untracked (egaf-get app :live-quote))
                  (plist-get (egaf-untracked (egaf-get app :kline)) :quote)))
           (cur-px (or (and (equal (plist-get q :symbol) sym) (plist-get q :last)) 10.0))
           (entry (or (plist-get plan :entry_price) cur-px))
           (stop (or (plist-get plan :stop_price) (* entry 0.955)))
           (target (or (plist-get plan :target_price) (* entry 1.08)))
           (qty (max 100 (round (or (plist-get plan :suggested_qty) 100))))
           (rr (or (plist-get plan :net_rr) 1.5)))
      (egaf-batch
        (egaf-set app :ai-drawer-open nil)
        (egaf-set app :paper-mode 'sim)
        (egaf-set app :tab 'paper)
        (egaf-set app :account-sub 'plans)
        (egaf-set app :ticket-symbol sym)
        (egaf-set app :ticket-side 'long)
        (egaf-set app :ticket-kind 'plan)
        (egaf-set app :ticket-price (format "%g" entry))
        (egaf-set app :ticket-stop (format "%g" stop))
        (egaf-set app :ticket-target (format "%g" target))
        (egaf-set app :ticket-qty (format "%d" qty))
        (egaf-set app :ticket-reason (format "AI风控计划 (净R:R %g:1)" rr))
        (let* ((cv (egaf-canvas-of app))
               (cvi (and cv (egfx-live-p cv) (egfx-canvas-info cv)))
               (vw (float (or (plist-get cvi :width) 1280.0))))
          (when (< vw 920.0)
            (egaf-set app :ticket-drawer-open t))))
      (egaf-ui-notify
       app (format "已生成 AI 条件计划草稿: 触发 %g / 止损 %g / 目标 %g (%d 股)"
                   entry stop target qty)
       :variant 'success :duration 3.2 :placement 'top-center))))

(defun egaf-market-api-toggle-auction (app)
  "Toggle CN `09:15-09:25' call auction curve on APP's `1d' intraday chart."
  (when (egaf-live-p app)
    (let* ((sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (per (or (egaf-untracked (egaf-get app :period)) "1d"))
           (adj (or (egaf-untracked (egaf-get app :adj)) "qfq"))
           (cur (egaf-market-api-want-auction-p app sym "1d"))
           (next (not cur)))
      (egaf-set app :show-auction next)
      (egaf-market-api-save-settings-async app)
      (when (equal per "1d")
        (egaf-market-api-select-symbol app sym "1d" adj t))
      next)))

(defun egaf-market-api-toggle-pin-symbol (app symbol)
  "Toggle SYMBOL in APP's `:pinned-symbols' bottom statusbar ticker list."
  (when (and (egaf-live-p app) (stringp symbol) (not (string-empty-p symbol)))
    (let* ((cur (copy-sequence (or (egaf-untracked (egaf-get app :pinned-symbols)) nil)))
           (in-p (member symbol cur))
           (next (if in-p
                     (delete symbol cur)
                   (seq-take (append cur (list symbol)) 12))))
      (egaf-set app :pinned-symbols next)
      (egaf-market-api-save-settings-async app)
      (not in-p))))

(provide 'egaf-market-api)
;;; egaf-market-api.el ends here
