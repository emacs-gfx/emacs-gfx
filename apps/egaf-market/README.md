# egaf-market

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/egaf/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">egfx Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `apps/egaf-market/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Issues are welcome here (or in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**); please submit pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**`egaf-market`** is a native 120 FPS GPU multi-market research, charting, screening, and options workstation (`M-x egaf-market`), modeless corner companion mini-monitor (`M-x egaf-market-float`), docked watchlist sidebar (`M-x egaf-market-sidebar`), and `egaf-db` row-level incremental time-series warehouse for stock **GNU Emacs 29.1+**, built declaratively on [`egaf`](https://github.com/emacs-gfx/egaf) and [`egfx`](https://github.com/emacs-gfx/egfx).

## 1. Seven Workspaces & Core Capabilities

1. **Multi-Market F5 Charting Terminal (`1` / `<f5>` Intraday ↔ Daily Toggle)**:
   - Real-time quotes and live exchange session badges across CN A-shares, Hong Kong equities, US equities, ETFs, and global benchmarks, backed by **`egaf-db` dual-runtime (`sqlite-*` C + `node:sqlite`) SQLite WAL row-level `ohlcv_bars`** (`WITHOUT ROWID` + `_egaf_watermarks` delta cursors: immutable settled history is fetched once, read directly in `< 1 ms` with zero network calls, delta-synced across missing trading days, and written live as bars settle);
   - 10 periods (`分时`, `5日`, `5m`, `15m`, `30m`, `60m`, `日K`, `周K`, `月K`, `季K`), `前复权` / `不复权` / `后复权`, `MA` / `BOLL` / `EMA` / `VWAP` + `VOL` / `MACD` / `KDJ` / `RSI`, right-side **CYQ Chip Distribution Profile** (`y`), relative `%` overlay comparison, multi-chart grids (`1x1`, `1x2`, `2x2`, `3-timeframe`), smooth trackpad zoom & horizontal pan;
   - Full-day virtualized **`F1` Time & Sales (`<f1>`) & `F2` Price-by-Volume (`<f2>`)** GPU modal, **zero-login Eastmoney `.dat/.ebk` & Tongdaxin `.blk/.sel` watchlist import/export** (`I`), configurable **Top / Bottom / Hidden** global pulse bar, **K-Line Drawing Toolbox** (`d`), 2-bar range ruler (`r`), centered GPU **Research Memo Modal** (`n`), and right `F5` five-tab dock (`五档` / `简况` / `资金` / `异动` / **`AI` Decision & Risk Copilot** with local 5-strategy empirical backtest grounding, fee-adjusted R:R & lot position sizing, 1-click conditional plan order drafts, Devil's Advocate stress test, live cache breach alerts, and `< 1 ms` SQLite recall).
2. **Multi-Factor, Quantitative + Technical-Pattern AI & Convertible-Bond Screener (`2`)**:
   - **Two-Stage Natural-Language AI Screener** (server-sorted 500-stock Eastmoney quantitative filter compilation + local SQLite `MA20` pullback / `MACD` golden-cross / multi-MA bull / breakout technical-pattern precision screening + streaming top-picks commentary), 10 presets covering main-force net inflow, top gainers, high turnover, low-PE/high-ROE value, STAR Market, ChiNext, **Convertible-Bond Double-Low** (`双低 / 溢价率 / 到期税前收益`), HK core, US/ADR leaders, and core ETFs.
3. **F9 Deep Fundamentals & Multi-Stock Side-by-Side PK (`3` / `<f9>`)**:
   - Single-stock F9 profile (8 KPI cards, revenue/profit growth charts, 3-year PE/PB valuation percentile bands, peer valuation table, 8-quarter financial matrix, main business breakdown, top-10 shareholders, research report ratings, centered GPU announcement reader with 1-click **AI Full-Text Announcement Dissection**, and **AI Financial Diagnosis**);
   - **Multi-Stock PK** (`多股同屏 PK`): Compare 2 to 4 equities over `3M / 6M / 1Y / 2Y` with a normalized `%` cumulative return GPU chart, a 13-row valuation, profitability, and max-drawdown comparison matrix, and 1-click **AI Side-by-Side Verdict**.
4. **Industry & Concept Sector Treemap (`4`)**:
   - Squarified GPU sector heatmap for Eastmoney industry and concept boards with main-force net inflow rankings; clicking any sector tile drills straight into its constituent equities inside the Screener.
5. **Full Multi-Market Options & Derivatives Desk (`5` / `O`)**:
   - Covers 24+ CN ETF/Index (`50ETF`, `300ETF`, `500ETF`, `科创50`, `创业板`, `沪深300`, `中证1000`) and US (`SPY`, `QQQ`, `NVDA`, `AAPL`, `TSLA`, etc.) option chains across all expiries and strikes;
   - Three T-Matrix column views (`标准盘口`, `全 Greeks` `Δ/Γ/Θ/Vega/IV`, `价值与杠杆`), paired with 4 bottom GPU analytics views (**IV Smile Curve**, **OI Wall & Max Pain**, **8-Preset Multi-Leg Strategy Payoff Diagram**, and **Single-Contract K-Line**) and an integrated **AI Options IV-vs-HV20 & Strategy Advisor**.
6. **7-View Market Review & Global Macro Center (`6`)**:
   - `7x24` financial telegraph, limit-up ladder (`连板天梯`), Dragon-Tiger institutional seats (`龙虎榜`), margin financing trends (`融资融券`), block trades & insider holdings (`大宗与增减持`), earnings calendar (`业绩预告`), and **Global Macro Rates & FX** (`宏观·汇率`: CN vs US 2Y/10Y/30Y Treasury yields, 10Y spread in `bp`, Northbound/Southbound flows, USD/CNH, DXY, gold, crude oil, and VIX).
7. **Isolated Real Broker Holdings Ledger & Paper Desk (`7`)**:
   - **Real Holdings Ledger** (`★ 实盘持仓记账`, persisted separately in `real_holdings.json`): Live multi-currency (`CNY` / `HKD` / `USD` -> `CNY`) portfolio valuation, daily & cumulative PnL attribution, market allocation bar, centered GPU entry/edit modal, and `C-x C-q` live batch text editing;
   - **Simulated Paper & Plan Desk** (`ledger.json`): Isolated `1,000,000` paper matching engine, stop-loss R:R calculator, conditional plan orders, and optional LongPort OpenAPI bridge (`0600` `broker.json`).

## 2. Installation

### Option 1: egfx Package Archive (Recommended)

Auto-detects any installed **Node.js 18+** runtime across Windows, macOS, and Linux; if none is installed, click the in-app **1-click portable Node.js 22 LTS** button (or run `M-x egaf-nodejs-install`) to install a shared zero-config runtime automatically (`M-x egaf-market-check-env` verifies runtime & source latency):

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-market RET      ;; installs egfx, egaf, egaf-market
;; M-x egfx-install-all-native RET              ;; downloads SHA-256 verified egfx GPU engine
```

### Option 2: From Source

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
```

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-market
```

## 3. Interactive Commands & Keys

```elisp
;; M-x egaf-market                  ;; Open full 7-workspace GPU market workstation
;; M-x egaf-market-float            ;; Toggle modeless corner companion mini-monitor (zero focus steal)
;; M-x egaf-market-sidebar          ;; Toggle compact docked watchlist & sparkline sidebar
;; M-x egaf-market-open-ticks       ;; Open full-day F1 Time & Sales and F2 Price-by-Volume modal
;; M-x egaf-market-import-watchlist ;; Import/export Eastmoney .dat/.ebk, Tongdaxin .blk, CSV watchlists
;; M-x egaf-market-search           ;; Open centered All-Market Symbol/Pinyin Search Omnibox
;; M-x egaf-market-select           ;; Jump straight to a symbol's live candlestick chart
;; M-x egaf-market-dispatch         ;; Open centered EGAF GPU command & shortcut panel
;; M-x egaf-market-open-alerts      ;; Open centered GPU Real-Time Price/%Chg Alert Manager
;; M-x egaf-market-open-note        ;; Open centered GPU Research Memo & K-line anchor modal
;; M-x egaf-market-ai               ;; Open/run data-grounded AI Research Copilot (stock/PK/screener/review/portfolio)
;; M-x egaf-market-configure-ai     ;; Configure AI provider API Key (0600 ai.json) or open AI engine settings
;; M-x egaf-market-check-env        ;; Open centered GPU runtime & source latency diagnostics
;; M-x egaf-market-copy-elisp-config ;; Copy live preferences as `use-package :custom` or `setq` Elisp
;; M-x egaf-market-mode-line-mode   ;; Display live active quote & PnL in global-mode-string
```

| Key (`*egaf-market*`) | Action |
| --- | --- |
| `1`–`7` / `<f9>` / `<f10>` / `O` / `S` | Switch across the 7 workspaces, F9 fundamentals, Options desk (`O`), or Settings (`S`) |
| `<f1>` / `<f2>` / `<f3>` / `<f4>` / `<f5>` | Full-day `F1` ticks, `F2` price-volume, SSE Composite, SZSE Component, `分时 ↔ 日K` toggle |
| `M` / `I` / `A` | Toggle corner companion float / `.dat/.blk/.csv` Watchlist Import & Export / AI Research Copilot (`DeepSeek`, `OpenRouter`, local `DGX/Ollama/vLLM`, `OpenAI`, `Claude`, `Gemini`) |
| `?` / `/` | Centered EGAF GPU Command Panel / Centered All-Market Symbol & Pinyin Search Omnibox |
| `[` / `]` / `m` / `i` / `y` | Cycle timeframe (`分时..季K`), main overlay (`MA/BOLL/EMA`), sub-indicator, CYQ chip profile |
| `,` / `.` / `-` / `=` / `0` | Pan K-line history left/right, zoom out/in (or smooth trackpad scroll), reset to latest |
| `d` / `r` / `v` | Toggle 2-point K-line trendline drawing, 2-bar range ruler, or multi-chart grid (`1x1/1x2/2x2/mtf`) |
| `a` / `n` / `D` | Open centered GPU Price Alerts, Research Memo modal, or Environment & Latency Diagnostics |
| `f` / `z` / `p` / `M-p` / `M-n` | Star/unstar watchlist, toggle left watchlist or right F5 dock, previous/next watchlist ticker |
| `c` / `F` / `t` / `g` / `SPC` | Toggle Red-Up/Green-Up colors, cycle financial typography, cycle theme, refresh, pause polling |
| `C-s` / `M-w` / `C-x C-q` | Spatial GPU buffer search (`isearch`/`swiper`/`avy`), structured copy, and live buffer editing |

## 4. Elisp Single-Source Preferences, Composable Float & Programmable API

All visual settings on the Settings (`S`) page share a single source of truth with public `egaf-market-*` `defcustom` variables: clicking controls updates live Elisp variables in memory (`M-x egaf-market-copy-elisp-config` exports a minimal `use-package :custom` or `setq` block for `init.el`), and mutating `egaf-market-*` in Elisp updates the mounted GUI live.

```elisp
(require 'egaf-market)

;; Composable vertical & horizontal float layout + opt-in hover-select, overflow hover & circular table scroll:
(setq egaf-market-float-layout '(:hstack (:vstack hero breadth holdings)
                                         (:vstack watchlist radar))
      egaf-market-hover-select-symbol nil
      egaf-market-hover-open-overflow nil
      egaf-market-scroll-wrap nil)

;; Register a custom composable card for `egaf-market-float`:
(egaf-market-register-float-module 'alpha-card
  :title "Alpha Signal"
  :min-height 68.0
  :render (lambda (_fapp st _vw _vh)
            (egaf-hstack :width 'fill :padding '(4 10) :justify 'between :align 'center
              (egaf-text "Factor Score" :size 10.5 :color (egaf-style-get st :text-secondary))
              (egaf-text "88.5" :size 11.0 :weight 'bold :color (egaf-style-get st :accent)))))

;; Pure-data headless queries:
(egaf-app-query 'egaf-market :summary)
(egaf-app-query 'egaf-market :watchlist)
(egaf-app-query 'egaf-market :real-holdings)
(egaf-app-query 'egaf-market :options-chain)

;; Programmatic navigation & actions:
(egaf-app-call 'egaf-market :select-symbol "sh601899" "1W")
(egaf-app-call 'egaf-market :load-options "510050")

;; Register a custom research workflow action (auto-appears in `C-c C-a` and `?`):
(egaf-register-action 'egaf-market :gold-focus
  (lambda (app)
    (egaf-app-call app :tab 'terminal)
    (egaf-app-call app :select-symbol "sh601899" "1D"))
  :doc "Jump to Zijin Mining daily chart"
  :keys "G")
```
