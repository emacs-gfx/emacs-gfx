;;; egaf-market-emacs.el --- Org links, text projections & mode-line for `egaf-market' -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Native Emacs bridges for `egaf-market':
;; - Centered EGAF GPU research memo launcher (`egaf-market-open-note').
;; - Org-mode `market:<symbol>' link handler opening directly on the K-line chart.
;; - `*Market Report*' Elisp snapshot projection (`egaf-open-text-view').
;; - Live `egaf-market-mode-line-mode' ticker & portfolio PnL indicator.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egaf-market-api)
(require 'egaf-market-ui)

(declare-function egaf-market "egaf-market" ())
(declare-function egaf-market--bootstrap "egaf-market" (app &optional force-probe))
(declare-function egaf-market-sidebar--sync-from-main "egaf-market" (main))
(declare-function egaf-market-float "egaf-market" ())
(declare-function egaf-market-select "egaf-market" (symbol))
(declare-function egaf-market-ai "egaf-market" (&optional scope))
(declare-function egaf-market-open-alerts "egaf-market" ())
(declare-function org-link-set-parameters "ol" (type &rest parameters))
(declare-function org-display-inline-images "org" (&optional include-linked refresh beg end))

(defcustom egaf-market-mode-line-style 'full
  "Segment density for `egaf-market-mode-line-mode'.
- `full': active ticker, price, % change, and real/simulated PnL.
- `compact': active ticker, price, and % change (PnL in tooltip & submenu).
- `minimal': active ticker price and % change only."
  :type '(choice (const :tag "Full (ticker + price + %chg + PnL)" full)
                 (const :tag "Compact (ticker + price + %chg)" compact)
                 (const :tag "Minimal (price + %chg)" minimal))
  :group 'egaf-market)

(defvar egaf-market--mode-line-string ""
  "Formatted indicator string shown in `global-mode-string'.")

(defun egaf-market--ensure-headless-ready (&optional app)
  "Ensure headless/background `egaf-market' APP has an active bootstrapped worker."
  (let ((a (or app
               (egaf-app-find 'egaf-market)
               (egaf-app-ensure 'egaf-market :headless t))))
    (when (and a (egaf-live-p a))
      (let ((client (egaf-untracked (egaf-get a :client))))
        (when (and (egaf-market-client-p client)
                   (not (egaf-market-client-mock-p client))
                   (not (egaf-market-client-starting-proc client))
                   (not (process-live-p (egaf-market-client-proc client)))
                   (fboundp 'egaf-market--bootstrap))
          (egaf-market--bootstrap a))))
    a))

(defun egaf-market--mode-line-switch-symbol (app sym)
  "Switch active mode-line & workstation symbol on APP to SYM immediately."
  (let ((a (egaf-market--ensure-headless-ready app)))
    (when (and a (egaf-live-p a) (stringp sym) (not (string-empty-p sym)))
      (egaf-market-api-select-symbol a sym)
      (egaf-market--sync-mode-line a)
      (when (fboundp 'egaf-market-sidebar--sync-from-main)
        (egaf-market-sidebar--sync-from-main a)))))

(defun egaf-market--mode-line-menu-spec (app)
  "Build hierarchical `popup-menu' keymap for `egaf-market-mode-line-mode'."
  (let* ((menu (make-sparse-keymap "EGAF 实时行情"))
         (style-menu (make-sparse-keymap "状态栏显示密度"))
         (bm-menu (make-sparse-keymap "核心基准指数"))
         (wl-menu (make-sparse-keymap "切换盯盘标的"))
         (sel (and app (egaf-untracked (egaf-get app :selected-symbol))))
         (wl (and app (egaf-untracked (egaf-get app :watchlist))))
         (bms (and app (egaf-untracked (egaf-get app :benchmarks))))
         (rh (and app (egaf-untracked (egaf-get app :real-holdings))))
         (pf (and app (egaf-untracked (egaf-get app :portfolio))))
         (has-rh (consp (plist-get rh :items)))
         (has-pos (consp (plist-get pf :positions))))
    ;; Density submenu
    (dolist (pair '((minimal . "极简 (仅现价与涨跌)")
                    (compact . "紧凑 (名称 + 现价 + 涨跌)")
                    (full    . "完整 (含实盘/模拟浮盈)")))
      (let ((st-val (car pair))
            (lbl (cdr pair)))
        (define-key style-menu (vector st-val)
          `(menu-item ,(format "%s%s"
                               (if (eq egaf-market-mode-line-style st-val) "✓ " "  ")
                               lbl)
                      ,(lambda ()
                         (interactive)
                         (setq egaf-market-mode-line-style st-val)
                         (egaf-market--sync-mode-line app))))))
    ;; Benchmarks submenu
    (let ((idx 0))
      (dolist (bm (reverse bms))
        (let ((bsym (plist-get bm :symbol))
              (bnm (or (plist-get bm :name) ""))
              (bpx (plist-get bm :last))
              (bpct (plist-get bm :change_pct)))
          (setq idx (1+ idx))
          (define-key bm-menu (vector (intern (format "bm-%d" idx)))
            `(menu-item ,(format "%s%s  %s  %s"
                                 (if (equal bsym sel) "✓ " "  ")
                                 bnm
                                 (egaf-market-ui--fmt-price bpx (plist-get bm :decimals))
                                 (egaf-market-ui--fmt-pct bpct))
                        ,(lambda ()
                           (interactive)
                           (egaf-market--mode-line-switch-symbol app bsym)))))))
    ;; Watchlist & Holdings submenu (full list, never truncated to 20)
    (let ((idx 0))
      (dolist (row (reverse wl))
        (let ((rsym (plist-get row :symbol))
              (rnm (or (plist-get row :name) ""))
              (rpx (plist-get row :last))
              (rpct (plist-get row :change_pct)))
          (setq idx (1+ idx))
          (define-key wl-menu (vector (intern (format "wl-%d" idx)))
            `(menu-item ,(format "%s%s  %s  %s"
                                 (if (equal rsym sel) "✓ " "  ")
                                 rnm
                                 (egaf-market-ui--fmt-price rpx (plist-get row :decimals))
                                 (egaf-market-ui--fmt-pct rpct))
                        ,(lambda ()
                           (interactive)
                           (egaf-market--mode-line-switch-symbol app rsym)))))))
    ;; Root popup items (defined bottom-up for `define-key' ordering)
    (define-key menu [off]
      `(menu-item "关闭状态栏行情"
                  ,(lambda () (interactive) (egaf-market-mode-line-mode -1))))
    (define-key menu [sep-3] '(menu-item "--"))
    (define-key menu [style] `(menu-item "状态栏显示密度" ,style-menu))
    (define-key menu [org-chart]
      '(menu-item "导出 SVG 图表内嵌 Org" egaf-market-org-insert-chart))
    (define-key menu [org-link]
      '(menu-item "插入 / 复制当前标的 Org 链接" egaf-market-org-insert-link))
    (define-key menu [sep-2] '(menu-item "--"))
    (define-key menu [alerts]
      `(menu-item "到价与技术预警中心"
                  ,(lambda () (interactive) (egaf-market-open-alerts))))
    (define-key menu [ai]
      `(menu-item "AI 深度诊股"
                  ,(lambda () (interactive) (egaf-market-ai "stock"))))
    (define-key menu [float]
      `(menu-item "切换角落盯盘浮窗"
                  ,(lambda () (interactive) (egaf-market-float))))
    (when (or has-rh has-pos)
      (define-key menu [paper]
        `(menu-item ,(if has-rh
                         (format "实盘持仓浮盈: %s (查看明细)"
                                 (egaf-market-ui--fmt-money
                                  (or (plist-get rh :total_pnl_cny) 0.0) t 0))
                       (format "模拟持仓浮盈: %s (查看明细)"
                               (egaf-market-ui--fmt-money
                                (or (plist-get pf :unrealized_pnl) 0.0) t 0)))
                    ,(lambda ()
                       (interactive)
                       (egaf-market)
                       (when-let* ((a (egaf-app-find 'egaf-market)))
                         (egaf-market-ui-switch-tab a 'paper))))))
    (define-key menu [open]
      `(menu-item "打开看盘主界面"
                  ,(lambda () (interactive) (egaf-market))))
    (define-key menu [sep-1] '(menu-item "--"))
    (define-key menu [pick-any]
      `(menu-item "输入代码 / 名称切换盯盘标的…"
                  ,(lambda ()
                     (interactive)
                     (let* ((a (egaf-market--ensure-headless-ready app))
                            (q (string-trim
                                (read-string "切换状态栏盯盘标的 (代码/名称/拼音，如 600519 / 腾讯 / KOSPI): "))))
                       (unless (string-empty-p q)
                         (let ((client (and a (egaf-untracked (egaf-get a :client)))))
                           (if (and client (not (egaf-market-client-mock-p client)))
                               (egaf-market-api-call
                                client "search" (list :query q)
                                (lambda (ok items _err)
                                  (when (and ok (consp items) (egaf-live-p a))
                                    (egaf-market--mode-line-switch-symbol
                                     a (plist-get (car items) :symbol)))))
                             (egaf-market--mode-line-switch-symbol a q))))))))
    (when bms
      (define-key menu [bms] `(menu-item "核心基准指数" ,bm-menu)))
    (when wl
      (define-key menu [wls] `(menu-item "切换盯盘标的" ,wl-menu)))
    menu))

(defun egaf-market--mode-line-popup (event)
  "Pop up the hierarchical `egaf-market' submenu from `mode-line' EVENT."
  (let* ((app (egaf-market--ensure-headless-ready))
         (menu (egaf-market--mode-line-menu-spec app)))
    (popup-menu menu event)))

(defvar egaf-market--mode-line-keymap
  (let ((map (make-sparse-keymap))
        (open-fn (lambda (event)
                   (interactive "e")
                   (egaf-market--mode-line-popup event))))
    (define-key map [mode-line down-mouse-1] open-fn)
    (define-key map [mode-line mouse-1] #'ignore)
    (define-key map [mode-line down-mouse-3] open-fn)
    (define-key map [mode-line mouse-3] #'ignore)
    (define-key map [header-line down-mouse-1] open-fn)
    (define-key map [header-line mouse-1] #'ignore)
    (define-key map [down-mouse-1] open-fn)
    (define-key map [mouse-1] #'ignore)
    map)
  "Mouse keymap opening the `egaf-market' mode-line submenu.")

(defun egaf-market--format-mode-line (&optional app)
  "Compute `doom-modeline'-harmonious segment with submenu keymap from APP."
  (let ((a (or app (egaf-app-find 'egaf-market))))
    (if (not (and a (egaf-live-p a)))
        ""
      (let* ((kl (egaf-untracked (egaf-get a :kline)))
             (q (or (egaf-untracked (egaf-get a :live-quote))
                    (plist-get kl :quote)))
             (nm (or (plist-get q :name) (plist-get kl :symbol) ""))
             (px (plist-get q :last))
             (dec (plist-get q :decimals))
             (pct (or (plist-get q :change_pct) 0.0))
             (cs (egaf-untracked (egaf-get a :color-scheme 'cn)))
             (up-hex (if (eq cs 'intl) "#16a34a" "#dc2626"))
             (dn-hex (if (eq cs 'intl) "#dc2626" "#16a34a"))
             (q-col (cond ((> pct 0.001) up-hex)
                          ((< pct -0.001) dn-hex)
                          (t nil)))
             (rh (egaf-untracked (egaf-get a :real-holdings)))
             (has-rh (consp (plist-get rh :items)))
             (pf (egaf-untracked (egaf-get a :portfolio)))
             (has-pos (not (null (plist-get pf :positions))))
             (pnl-num (cond (has-rh (or (plist-get rh :total_pnl_cny) 0.0))
                            (has-pos (or (plist-get pf :unrealized_pnl) 0.0))
                            (t nil)))
             (pnl-col (and (numberp pnl-num)
                           (cond ((> pnl-num 0.01) up-hex)
                                 ((< pnl-num -0.01) dn-hex)
                                 (t nil))))
             (pnl-tip
              (cond
               (has-rh (format "实盘 %s" (egaf-market-ui--fmt-money pnl-num t 0)))
               (has-pos (format "模拟 %s" (egaf-market-ui--fmt-money pnl-num t 0)))
               (t "暂无持仓记录")))
             (pnl-seg
              (if (and (eq egaf-market-mode-line-style 'full)
                       (or has-rh has-pos))
                  (concat
                   (propertize " · " 'face 'shadow)
                   (propertize pnl-tip
                               'face (when pnl-col `(:foreground ,pnl-col))))
                "")))
        (if (not (numberp px))
            ""
          (let* ((px-str (format "%s %s"
                                 (egaf-market-ui--fmt-price px dec)
                                 (egaf-market-ui--fmt-pct pct)))
                 (lead (if (eq egaf-market-mode-line-style 'minimal)
                           ""
                         (concat nm " ")))
                 (seg (concat " "
                              lead
                              (propertize px-str
                                          'face (when q-col `(:foreground ,q-col)))
                              pnl-seg
                              (propertize " ▾ " 'face 'shadow))))
            (add-text-properties
             0 (length seg)
             (list 'mouse-face 'mode-line-highlight
                   'help-echo (format "EGAF 行情: %s %s | %s (点击展开子菜单切换标的/浮窗/AI)"
                                      nm px-str pnl-tip)
                   'local-map egaf-market--mode-line-keymap
                   'keymap egaf-market--mode-line-keymap)
             seg)
            seg))))))

(defun egaf-market--sync-mode-line (&optional app)
  "Refresh `egaf-market--mode-line-string' from APP."
  (when (bound-and-true-p egaf-market-mode-line-mode)
    (setq egaf-market--mode-line-string (egaf-market--format-mode-line app))
    (force-mode-line-update t)))

(defun egaf-market--on-mode-line-tick (app _quote)
  "Refresh mode-line ticker on live `stream_tick' from APP."
  (egaf-market--sync-mode-line app))

(define-minor-mode egaf-market-mode-line-mode
  "Display live `egaf-market' active ticker and PnL in `global-mode-string'."
  :global t
  :group 'egaf-market
  (unless global-mode-string (setq global-mode-string '("")))
  (if egaf-market-mode-line-mode
      (let ((app (egaf-market--ensure-headless-ready)))
        (add-hook 'egaf-market-data-hook #'egaf-market--sync-mode-line)
        (add-hook 'egaf-market-tick-hook #'egaf-market--on-mode-line-tick)
        (unless (memq 'egaf-market--mode-line-string global-mode-string)
          (setq global-mode-string
                (append global-mode-string '(egaf-market--mode-line-string))))
        (egaf-market--sync-mode-line app))
    (remove-hook 'egaf-market-data-hook #'egaf-market--sync-mode-line)
    (remove-hook 'egaf-market-tick-hook #'egaf-market--on-mode-line-tick)
    (setq global-mode-string (delq 'egaf-market--mode-line-string global-mode-string)
          egaf-market--mode-line-string "")
    (force-mode-line-update t)))

(defun egaf-market-export-report (&optional buffer)
  "Project live market, sector, and portfolio snapshot into `*Market Report*'."
  (interactive)
  (let* ((app (or (and buffer (egaf-app-find buffer))
                  (egaf-app-find 'egaf-market)
                  (egaf-app-ensure 'egaf-market :headless t)))
         (bms (egaf-untracked (egaf-get app :benchmarks)))
         (wl (egaf-untracked (egaf-get app :watchlist)))
         (br (egaf-untracked (egaf-get app :breadth)))
         (secs (seq-take (egaf-untracked (egaf-get app :sectors)) 10))
         (pf (egaf-untracked (egaf-get app :portfolio)))
         (rh (egaf-untracked (egaf-get app :real-holdings)))
         (lines (list "#+TITLE: EGAF Multi-Market & Portfolio Snapshot"
                      ""
                      (format "- 市场广度: 上涨 *%d* · 下跌 *%d* · 平盘 *%d* · 两市成交 *%d 亿*"
                              (or (plist-get br :up) 0)
                              (or (plist-get br :down) 0)
                              (or (plist-get br :flat) 0)
                              (round (or (plist-get br :turnover_yi) 0)))
                      (format "- 实盘记账市值(CNY): *%s* · 实盘浮盈(CNY): *%s* (%s)"
                              (egaf-market-ui--fmt-money (or (plist-get rh :total_value_cny) 0.0))
                              (egaf-market-ui--fmt-money (or (plist-get rh :total_pnl_cny) 0.0) t)
                              (egaf-market-ui--fmt-pct
                               (or (plist-get rh :total_return_pct)
                                   (plist-get rh :total_pnl_pct)
                                   0.0)))
                      (format "- 模拟盘权益: *%s* · 模拟浮盈: *%s* · 全打止损风险: *%s*"
                              (egaf-market-ui--fmt-money (or (plist-get pf :equity) 0.0))
                              (egaf-market-ui--fmt-money (or (plist-get pf :unrealized_pnl) 0.0) t)
                              (egaf-market-ui--fmt-money (or (plist-get pf :stop_risk) 0.0) t))
                      ""
                      "* 全球基准指数"
                      ""
                      "| 指数 | 代码 | 最新 | 涨跌幅 |"
                      "|------+------+------+--------|")))
    (dolist (b bms)
      (push (format "| %s | %s | %s | %s |"
                    (or (plist-get b :name) "")
                    (egaf-market-ui--short-code (plist-get b :symbol))
                    (egaf-market-ui--fmt-price (plist-get b :last))
                    (egaf-market-ui--fmt-pct (plist-get b :change_pct)))
            lines))
    (push "" lines)
    (push "* 自选行情快照" lines)
    (push "" lines)
    (push "| 标的 | 代码 | 市场 | 最新 | 涨跌幅 |" lines)
    (push "|------+------+------+------+--------|" lines)
    (dolist (w wl)
      (push (format "| %s | %s | %s | %s | %s |"
                    (or (plist-get w :name) "")
                    (egaf-market-ui--short-code (plist-get w :symbol))
                    (or (plist-get w :market) "")
                    (egaf-market-ui--fmt-price (plist-get w :last))
                    (egaf-market-ui--fmt-pct (plist-get w :change_pct)))
            lines))
    (when secs
      (push "" lines)
      (push "* 领涨行业板块 Top 10" lines)
      (push "" lines)
      (push "| 行业 | 涨跌幅 | 成交额(亿) | 领涨龙头 |" lines)
      (push "|------+--------+------------+----------|" lines)
      (dolist (s secs)
        (push (format "| %s | %s | %.1f | %s |"
                      (or (plist-get s :name) "")
                      (egaf-market-ui--fmt-pct (plist-get s :change_pct))
                      (or (plist-get s :amount_yi) 0.0)
                      (or (plist-get s :leader) ""))
              lines)))
    (egaf-open-text-view "*Market Report*"
                         (concat (string-join (nreverse lines) "\n") "\n")
                         :header-line " EGAF Market Report · q quit · M-w copy"
                         :pop (called-interactively-p 'interactive))))

(defun egaf-market-export-dossier (&optional symbol)
  "Generate a structured Org research dossier for SYMBOL (`*Market Dossier*').
Aggregates live quote, K-line technical posture, F5 capital flow, F9 valuation
and financials, recent announcements, backtest metrics, notes, and positions
for instant offline reading or sending to an AI session (`C-c @')."
  (interactive)
  (let* ((app (or (egaf-app-find 'egaf-market)
                  (egaf-app-ensure 'egaf-market :headless t)))
         (kl (egaf-untracked (egaf-get app :kline)))
         (sym (or symbol
                  (egaf-untracked (egaf-get app :selected-symbol))
                  (plist-get kl :symbol)
                  "sh601899"))
         (q (or (and (equal sym (plist-get kl :symbol))
                     (or (egaf-untracked (egaf-get app :live-quote))
                         (plist-get kl :quote)))
                (cl-find sym (egaf-untracked (egaf-get app :watchlist))
                         :test #'equal :key (lambda (r) (plist-get r :symbol)))))
         (f5 (and (equal sym (plist-get kl :symbol))
                  (or (egaf-untracked (egaf-get app :live-f5))
                      (plist-get kl :f5))))
         (f9 (let ((d (egaf-untracked (egaf-get app :f9-data))))
               (and (equal sym (plist-get d :symbol)) d)))
         (ov (plist-get f9 :overview))
         (vb (plist-get f9 :valuation_band))
         (pe-b (plist-get vb :pe))
         (bars (and (equal sym (plist-get kl :symbol))
                    (or (egaf-untracked (egaf-get app :kline-bars))
                        (plist-get kl :bars))))
         (last-b (car (last bars)))
         (nm (or (plist-get ov :name) (plist-get q :name) sym))
         (rh (egaf-untracked (egaf-get app :real-holdings)))
         (rh-item (cl-find sym (plist-get rh :items)
                           :test #'equal :key (lambda (x) (plist-get x :symbol))))
         (pf (egaf-untracked (egaf-get app :portfolio)))
         (pf-pos (cl-find sym (plist-get pf :positions)
                          :test #'equal :key (lambda (x) (plist-get x :symbol))))
         (bt (let ((b (egaf-untracked (egaf-get app :backtest-data))))
               (and (equal sym (plist-get b :symbol)) b)))
         (ndates (plist-get kl :note_dates))
         (lines (list (format "#+TITLE: %s (%s) 结构化投研档案"
                              nm (egaf-market-ui--short-code sym))
                      (format "#+DATE: %s" (format-time-string "%Y-%m-%d %H:%M"))
                      "#+STARTUP: showall"
                      ""
                      "* 1. 实时报价与盘面姿态"
                      ""
                      (format "- 标的: *%s* (`%s` · %s)"
                              nm sym (or (plist-get q :market) (plist-get ov :market) ""))
                      (format "- 最新价: *%s* (%s) · 今开 %s · 最高 %s · 最低 %s"
                              (egaf-market-ui--fmt-price (plist-get q :last))
                              (egaf-market-ui--fmt-pct (plist-get q :change_pct))
                              (egaf-market-ui--fmt-price (plist-get q :open))
                              (egaf-market-ui--fmt-price (plist-get q :high))
                              (egaf-market-ui--fmt-price (plist-get q :low))))))
    (when last-b
      (push (format "- 均线/VWAP: MA5 %s · MA10 %s · MA20 %s · MA60 %s · VWAP %s"
                    (egaf-market-ui--fmt-price (plist-get last-b :ma5))
                    (egaf-market-ui--fmt-price (plist-get last-b :ma10))
                    (egaf-market-ui--fmt-price (plist-get last-b :ma20))
                    (egaf-market-ui--fmt-price (plist-get last-b :ma60))
                    (egaf-market-ui--fmt-price (plist-get last-b :vwap)))
            lines)
      (push (format "- 动量指标: MACD(DIF %.3f / DEA %.3f / HIST %.3f) · RSI6 %s · BOLL [%s ~ %s]"
                    (or (plist-get last-b :macd_dif) 0.0)
                    (or (plist-get last-b :macd_dea) 0.0)
                    (or (plist-get last-b :macd_hist) 0.0)
                    (if (plist-get last-b :rsi6) (format "%.1f" (plist-get last-b :rsi6)) "—")
                    (egaf-market-ui--fmt-price (plist-get last-b :boll_dn))
                    (egaf-market-ui--fmt-price (plist-get last-b :boll_up)))
            lines))
    (when f5
      (push "" lines)
      (push "* 2. F5 盘口委比与主力资金" lines)
      (push "" lines)
      (push (format "- 委比: %s · 量比: %s · 换手率: %s"
                    (if (plist-get f5 :weibi) (format "%+.1f%%" (plist-get f5 :weibi)) "—")
                    (if (plist-get f5 :vol_ratio) (format "%.2f" (plist-get f5 :vol_ratio)) "—")
                    (if (plist-get f5 :turnover_pct) (format "%.2f%%" (plist-get f5 :turnover_pct)) "—"))
            lines)
      (push (format "- 主力净流入: *%s* (超大单 %s · 大单 %s · 小单 %s)"
                    (egaf-market-ui--fmt-signed-compact (plist-get f5 :main_inflow))
                    (egaf-market-ui--fmt-signed-compact (plist-get f5 :super_inflow))
                    (egaf-market-ui--fmt-signed-compact (plist-get f5 :large_inflow))
                    (egaf-market-ui--fmt-signed-compact (plist-get f5 :small_inflow)))
            lines))
    (when f9
      (push "" lines)
      (push "* 3. F9 基本面估值与近四季财务" lines)
      (push "" lines)
      (push (format "- 行业: %s · 总市值: %s · PE(TTM): %s · PB: %s · ROE: %s"
                    (or (plist-get ov :industry) "—")
                    (if (plist-get ov :total_cap_yi) (format "%.1f亿" (plist-get ov :total_cap_yi)) "—")
                    (if (plist-get ov :pe_ttm) (format "%.2f" (plist-get ov :pe_ttm)) "—")
                    (if (plist-get ov :pb) (format "%.2f" (plist-get ov :pb)) "—")
                    (if (plist-get ov :roe) (format "%.2f%%" (plist-get ov :roe)) "—"))
            lines)
      (when pe-b
        (push (format "- 3年估值分位: *%s* (PE分位 %.1f%% · 中位 %.1f · 区间 %.1f~%.1f)"
                      (or (plist-get vb :zone) "—")
                      (or (plist-get pe-b :percentile) 0.0)
                      (or (plist-get pe-b :median) 0.0)
                      (or (plist-get pe-b :min) 0.0)
                      (or (plist-get pe-b :max) 0.0))
              lines))
      (when-let* ((fins (seq-take (plist-get f9 :financials) 4)))
        (push "" lines)
        (push "| 报告期 | 营收(亿) | 营收同比 | 归母净利(亿) | 净利同比 | ROE | 毛利率 |" lines)
        (push "|--------+----------+----------+--------------+----------+-----+--------|" lines)
        (dolist (r fins)
          (push (format "| %s | %.2f | %s | %.2f | %s | %.2f%% | %.2f%% |"
                        (or (plist-get r :report) "—")
                        (or (plist-get r :revenue_yi) 0.0)
                        (egaf-market-ui--fmt-pct (plist-get r :rev_yoy))
                        (or (plist-get r :profit_yi) 0.0)
                        (egaf-market-ui--fmt-pct (plist-get r :profit_yoy))
                        (or (plist-get r :roe) 0.0)
                        (or (plist-get r :gross_margin) 0.0))
                lines)))
      (when-let* ((anns (seq-take (plist-get f9 :announcements) 5)))
        (push "" lines)
        (push "** 近期重要公告" lines)
        (dolist (a anns)
          (push (format "- [%s] %s (%s)"
                        (or (plist-get a :date) "")
                        (or (plist-get a :title) "")
                        (or (plist-get a :column) "公告"))
                lines))))
    (push "" lines)
    (push "* 4. 持仓、回测与个人备注" lines)
    (push "" lines)
    (push (if rh-item
              (format "- 实盘持仓: %g 股 · 成本 %s · 浮盈 ¥%s (%s) · 仓位 %.1f%%"
                      (or (plist-get rh-item :qty) 0)
                      (egaf-market-ui--fmt-price (plist-get rh-item :cost))
                      (egaf-market-ui--fmt-money (or (plist-get rh-item :pnl_cny) 0.0) t)
                      (egaf-market-ui--fmt-pct (plist-get rh-item :pnl_pct))
                      (or (plist-get rh-item :weight_pct) 0.0))
            "- 实盘持仓: 当前未持有")
          lines)
    (when pf-pos
      (push (format "- 模拟仓位: %g 股 · 入场 %s · 止损 %s · 目标 %s · 浮盈 %s"
                    (or (plist-get pf-pos :qty) 0)
                    (egaf-market-ui--fmt-price (plist-get pf-pos :entry))
                    (egaf-market-ui--fmt-price (plist-get pf-pos :stop))
                    (egaf-market-ui--fmt-price (plist-get pf-pos :target))
                    (egaf-market-ui--fmt-money (or (plist-get pf-pos :pnl) 0.0) t))
            lines))
    (when bt
      (let ((st (plist-get bt :stats)))
        (push (format "- 规则回测 (%s): 策略 %s vs 持有 %s · 胜率 %.1f%% · 最大回撤 %.1f%% · %d 笔"
                      (or (plist-get bt :label) (plist-get bt :strategy) "")
                      (egaf-market-ui--fmt-pct (plist-get st :total_return_pct))
                      (egaf-market-ui--fmt-pct (plist-get st :buy_hold_pct))
                      (or (plist-get st :win_rate_pct) 0.0)
                      (or (plist-get st :max_drawdown_pct) 0.0)
                      (or (plist-get st :trades_count) 0))
              lines)))
    (when ndates
      (push (format "- K 线盘面随手记锚点: %s" (string-join ndates ", ")) lines))
    (push "" lines)
    (push "* 5. AI 深度研判提示 (直接按 C-c @ 发送当前档案至 AI 会话)" lines)
    (push "请结合上述技术面形态、资金流向、估值历史分位与最新财务业绩，给出核心看多/看空逻辑、关键支撑压力位与仓位管理建议。" lines)
    (egaf-open-text-view (format "*Market Dossier: %s*" nm)
                         (concat (string-join (nreverse lines) "\n") "\n")
                         :header-line " EGAF Market Dossier · q quit · M-w copy · C-c @ send to AI"
                         :pop (called-interactively-p 'interactive))))

(defun egaf-market-daily-review ()
  "Generate a structured Org post-market daily review (`*Market Daily Review*')."
  (interactive)
  (let* ((app (or (egaf-app-find 'egaf-market)
                  (egaf-app-ensure 'egaf-market :headless t)))
         (br (egaf-untracked (egaf-get app :breadth)))
         (bms (egaf-untracked (egaf-get app :benchmarks)))
         (secs (egaf-untracked (egaf-get app :sectors)))
         (wl (egaf-untracked (egaf-get app :watchlist)))
         (rh (egaf-untracked (egaf-get app :real-holdings)))
         (ahist (seq-take (egaf-untracked (egaf-get app :alert-history)) 12))
         (sorted-wl (sort (copy-sequence wl)
                          (lambda (a b)
                            (> (or (plist-get a :change_pct) 0.0)
                               (or (plist-get b :change_pct) 0.0)))))
         (lines (list (format "#+TITLE: EGAF 盘后复盘日报 (%s)" (format-time-string "%Y-%m-%d"))
                      (format "#+DATE: %s" (format-time-string "%Y-%m-%d %H:%M"))
                      ""
                      "* 1. 市场温度与大盘广度"
                      ""
                      (format "- 沪深京广度: 上涨 *%d* · 下跌 *%d* · 平盘 *%d* · 两市成交额 *%d 亿*"
                              (or (plist-get br :up) 0)
                              (or (plist-get br :down) 0)
                              (or (plist-get br :flat) 0)
                              (round (or (plist-get br :turnover_yi) 0))))))
    (when bms
      (push "" lines)
      (push "| 全球基准 | 最新点位 | 涨跌幅 |" lines)
      (push "|----------+----------+--------|" lines)
      (dolist (b bms)
        (push (format "| %s | %s | %s |"
                      (or (plist-get b :name) "")
                      (egaf-market-ui--fmt-price (plist-get b :last))
                      (egaf-market-ui--fmt-pct (plist-get b :change_pct)))
              lines)))
    (push "" lines)
    (push "* 2. 实盘组合当日盈亏归因" lines)
    (push "" lines)
    (push (format "- 总市值: *¥%s* · 今日盈亏: *%s* (%s) · 累计浮盈: *%s* · 已实现: *%s*"
                  (egaf-market-ui--fmt-money (or (plist-get rh :total_value_cny) 0.0))
                  (egaf-market-ui--fmt-money (or (plist-get rh :today_pnl_cny) 0.0) t)
                  (egaf-market-ui--fmt-pct (plist-get rh :today_pct))
                  (egaf-market-ui--fmt-money (or (plist-get rh :total_pnl_cny) 0.0) t)
                  (egaf-market-ui--fmt-money (or (plist-get rh :realized_pnl_cny) 0.0) t))
          lines)
    (push (format "- 组合净值: *%.4f* · 最大回撤: %.2f%% · 第一大重仓占比: %.1f%%%s"
                  (or (plist-get rh :nav) 1.0)
                  (or (plist-get rh :max_drawdown_pct) 0.0)
                  (or (plist-get rh :top_weight_pct) 0.0)
                  (if (plist-get rh :concentration_warning) " (⚠ 单股集中偏高)" ""))
          lines)
    (when-let* ((items (plist-get rh :items)))
      (push "" lines)
      (push "| 持仓标的 | 今日涨跌 | 今日盈亏(¥) | 累计盈亏(¥) | 仓位% |" lines)
      (push "|----------+----------+-------------+-------------+-------|" lines)
      (dolist (it items)
        (push (format "| %s | %s | %s | %s | %.1f%% |"
                      (or (plist-get it :name) "")
                      (egaf-market-ui--fmt-pct (plist-get it :change_pct))
                      (egaf-market-ui--fmt-money (or (plist-get it :today_pnl_cny) 0.0) t)
                      (egaf-market-ui--fmt-money (or (plist-get it :pnl_cny) 0.0) t)
                      (or (plist-get it :weight_pct) 0.0))
              lines)))
    (when secs
      (push "" lines)
      (push "* 3. 行业主线领涨与领跌" lines)
      (push "" lines)
      (push "** 领涨 Top 5" lines)
      (dolist (s (seq-take secs 5))
        (push (format "- %s: %s · 成交 %.1f亿 · 龙头 %s"
                      (or (plist-get s :name) "")
                      (egaf-market-ui--fmt-pct (plist-get s :change_pct))
                      (or (plist-get s :amount_yi) 0.0)
                      (or (plist-get s :leader) ""))
              lines))
      (push "** 领跌 Bottom 3" lines)
      (dolist (s (last secs 3))
        (push (format "- %s: %s · 成交 %.1f亿"
                      (or (plist-get s :name) "")
                      (egaf-market-ui--fmt-pct (plist-get s :change_pct))
                      (or (plist-get s :amount_yi) 0.0))
              lines)))
    (when sorted-wl
      (push "" lines)
      (push "* 4. 自选股异动榜" lines)
      (push "" lines)
      (dolist (w (seq-take sorted-wl 5))
        (push (format "- 领涨 %s (%s): %s (%s)"
                      (or (plist-get w :name) "")
                      (egaf-market-ui--short-code (plist-get w :symbol))
                      (egaf-market-ui--fmt-price (plist-get w :last))
                      (egaf-market-ui--fmt-pct (plist-get w :change_pct)))
              lines))
      (dolist (w (reverse (last sorted-wl 3)))
        (push (format "- 领跌 %s (%s): %s (%s)"
                      (or (plist-get w :name) "")
                      (egaf-market-ui--short-code (plist-get w :symbol))
                      (egaf-market-ui--fmt-price (plist-get w :last))
                      (egaf-market-ui--fmt-pct (plist-get w :change_pct)))
              lines)))
    (when ahist
      (push "" lines)
      (push "* 5. 近期触发预警记录" lines)
      (push "" lines)
      (dolist (a ahist)
        (push (format "- [%s] %s · %s"
                      (or (plist-get a :triggered_at) "")
                      (or (plist-get a :rule_label) "")
                      (or (plist-get a :message) ""))
              lines)))
    (push "" lines)
    (push "* 6. 今日复盘结论与明日交易计划" lines)
    (push "- 主线判断: " lines)
    (push "- 仓位与风控: " lines)
    (push "- 明日重点观察标的: " lines)
    (egaf-open-text-view "*Market Daily Review*"
                         (concat (string-join (nreverse lines) "\n") "\n")
                         :header-line " EGAF Daily Review · q quit · M-w copy · C-c @ send to AI"
                         :pop (called-interactively-p 'interactive))))

(defun egaf-market-open-note (&optional symbol date-anchor)
  "Open centered EGAF GPU research memo & K-line timeline modal for SYMBOL.
Optional DATE-ANCHOR (`YYYY-MM-DD') anchors the entry to a specific candle
date on the live K-line chart without splitting plain-text buffers."
  (interactive)
  (unless (egaf-app-find 'egaf-market)
    (egaf-market))
  (when-let* ((app (egaf-app-find 'egaf-market)))
    (egaf-market-ui-open-notes app symbol date-anchor)))

(defun egaf-market--period-cn-label (period)
  "Return human-readable Chinese timeframe label for PERIOD."
  (pcase period
    ("1d" "分时") ("5d" "5日") ("1m" "1分") ("5m" "5分")
    ("15m" "15分") ("30m" "30分") ("60m" "60分")
    ("1D" "日K") ("1W" "周K") ("1M" "月K") ("1Q" "季K") ("1Y" "年K")
    (_ (or period "日K"))))

(defun egaf-market--target-writable-org-buffer ()
  "Return current buffer if writable, or a visible writable `org-mode' buffer."
  (cond
   ((not buffer-read-only) (current-buffer))
   (t
    (cl-loop for w in (window-list nil 'no-minibuf)
             for b = (window-buffer w)
             when (and (buffer-live-p b)
                       (with-current-buffer b
                         (and (not buffer-read-only)
                              (derived-mode-p 'org-mode))))
             return b))))

(defun egaf-market-org-open-link (path)
  "Open `egaf-market' directly on ticker PATH (`SYMBOL' or `SYMBOL::PERIOD')."
  (let* ((raw (string-trim (or path "")))
         (parts (split-string raw "::" t))
         (sym (string-trim (or (car parts) "")))
         (per (and (cadr parts) (string-trim (cadr parts)))))
    (egaf-market)
    (when-let* ((app (egaf-app-find 'egaf-market)))
      (egaf-set app :tab 'terminal)
      (unless (string-empty-p sym)
        (egaf-market-api-select-symbol app sym per)))))

(defun egaf-market-org-insert-link ()
  "Insert or copy an Org `[[market:<symbol>::<period>][...]]' deep link."
  (interactive)
  (let* ((app (or (egaf-app-find 'egaf-market)
                  (egaf-app-ensure 'egaf-market :headless t)))
         (kl (and app (egaf-untracked (egaf-get app :kline))))
         (q (or (and app (egaf-untracked (egaf-get app :live-quote)))
                (plist-get kl :quote)))
         (sym (or (plist-get q :symbol)
                  (and app (egaf-untracked (egaf-get app :selected-symbol)))
                  "sh601899"))
         (per (or (and app (egaf-untracked (egaf-get app :period)))
                  (plist-get kl :period)
                  "1D"))
         (nm (or (plist-get q :name) sym))
         (px (plist-get q :last))
         (dec (plist-get q :decimals))
         (pct (plist-get q :change_pct))
         (plbl (egaf-market--period-cn-label per))
         (desc (if (numberp px)
                   (format "%s (%s · %s %s %s)"
                           nm (egaf-market-ui--short-code sym) plbl
                           (egaf-market-ui--fmt-price px dec)
                           (egaf-market-ui--fmt-pct pct))
                 (format "%s (%s · %s)" nm (egaf-market-ui--short-code sym) plbl)))
         (lnk (format "[[market:%s::%s][%s]]" sym per desc))
         (tbuf (egaf-market--target-writable-org-buffer)))
    (kill-new lnk)
    (if (buffer-live-p tbuf)
        (with-current-buffer tbuf
          (insert lnk)
          (when (and app (not (eq tbuf (current-buffer))))
            (egaf-ui-notify app (format "已插入 Org 链接至 %s" (buffer-name tbuf))
                            :variant 'success :duration 1.8 :placement 'top-center)))
      (if (and app (not (egaf-headless-p app)))
          (egaf-ui-notify app "已复制 Org 周期深链到剪贴板，可在 Org 文档粘贴"
                          :variant 'info :duration 2.0 :placement 'top-center)
        (message "已复制 Org 链接: %s" lnk)))
    lnk))

(defun egaf-market--xml-escape (str)
  "Escape XML special characters in STR for SVG text nodes."
  (let ((s (format "%s" (or str ""))))
    (setq s (replace-regexp-in-string "&" "&amp;" s t t))
    (setq s (replace-regexp-in-string "<" "&lt;" s t t))
    (setq s (replace-regexp-in-string ">" "&gt;" s t t))
    (replace-regexp-in-string "\"" "&quot;" s t t)))

(defun egaf-market--build-chart-svg (app)
  "Render APP's active K-line or intraday chart into a self-contained SVG string."
  (let* ((kl (and app (egaf-untracked (egaf-get app :kline))))
         (q (or (and app (egaf-untracked (egaf-get app :live-quote)))
                (plist-get kl :quote)))
         (sym (or (plist-get q :symbol)
                  (and app (egaf-untracked (egaf-get app :selected-symbol)))
                  "sh601899"))
         (per (or (and app (egaf-untracked (egaf-get app :period)))
                  (plist-get kl :period)
                  "1D"))
         (mode (or (plist-get kl :mode)
                   (if (member per '("1d" "5d")) "intraday" "candle")))
         (intra-p (equal mode "intraday"))
         (raw-bars (or (and app (egaf-untracked (egaf-get app :kline-bars)))
                       (plist-get kl :bars)))
         (cnt (min (length raw-bars)
                   (if intra-p
                       (length raw-bars)
                     (max 30 (or (and app (egaf-untracked (egaf-get app :chart-count))) 90)))))
         (bars (if (> (length raw-bars) cnt)
                   (last raw-bars cnt)
                 raw-bars))
         (nm (or (plist-get q :name) (plist-get kl :name) sym))
         (dec (plist-get q :decimals))
         (prev-c (or (plist-get kl :prev_close) (plist-get q :prev_close)))
         (cs (or (and app (egaf-untracked (egaf-get app :color-scheme))) 'cn))
         (up-col (if (eq cs 'intl) "#16a34a" "#ef4444"))
         (dn-col (if (eq cs 'intl) "#ef4444" "#22c55e"))
         (w 760.0) (h 420.0)
         (pad-l 16.0) (pad-r 62.0) (top-y 46.0) (sep-y 304.0) (vol-top 318.0) (bot-y 394.0)
         (pw (- w pad-l pad-r))
         (ph (- sep-y top-y))
         (vh (- bot-y vol-top))
         (n (max 1 (length bars)))
         (slot-n (cond ((and intra-p (equal per "1d")
                             (string-match-p "\\`\\(sh\\|sz\\|bj\\)" (downcase sym)))
                        (let ((d0 (or (plist-get (car bars) :day) "")))
                          (if (and (not (string< d0 "09:15")) (string< d0 "09:30"))
                              (max n 256)
                            (max n 241))))
                       (t n)))
         (step (/ pw (float (max 1 slot-n))))
         (p-min 1e18) (p-max -1e18) (v-max 1.0)
         (svg nil))
    (dolist (b bars)
      (let* ((c (float (or (plist-get b :close) 0.0)))
             (hi (if intra-p c (float (or (plist-get b :high) c))))
             (lo (if intra-p c (float (or (plist-get b :low) c))))
             (v (float (or (plist-get b :volume) 0.0))))
        (when (> hi 0.0) (setq p-max (max p-max hi)))
        (when (> lo 0.0) (setq p-min (min p-min lo)))
        (when (> v v-max) (setq v-max v))))
    (when (>= p-min p-max) (setq p-min 0.0 p-max 1.0))
    (when (and intra-p (numberp prev-c) (> prev-c 0.0))
      (let ((dev (max (* prev-c 0.004) (abs (- p-max prev-c)) (abs (- prev-c p-min)))))
        (setq p-max (+ prev-c (* dev 1.08))
              p-min (max 0.0 (- prev-c (* dev 1.08))))))
    (let* ((span (max 1e-4 (- p-max p-min)))
           (y-hi (if intra-p p-max (+ p-max (* span 0.06))))
           (y-lo (if intra-p p-min (max 0.0 (- p-min (* span 0.06)))))
           (y-span (max 1e-4 (- y-hi y-lo)))
           (py (lambda (p) (+ top-y (* ph (- 1.0 (/ (- (float p) y-lo) y-span))))))
           (last-b (car (last bars)))
           (last-px (or (plist-get q :last) (plist-get last-b :close) 0.0))
           (pct (or (plist-get q :change_pct)
                    (and (numberp prev-c) (> prev-c 0)
                         (* 100.0 (/ (- last-px prev-c) prev-c)))
                    0.0))
           (hcol (cond ((> pct 0.001) up-col) ((< pct -0.001) dn-col) (t "#94a3b8"))))
      (push (format "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%d\" height=\"%d\" viewBox=\"0 0 %d %d\">"
                    (round w) (round h) (round w) (round h))
            svg)
      (push "<rect width=\"100%\" height=\"100%\" rx=\"8\" fill=\"#0f172a\"/>" svg)
      (push (format "<text x=\"16\" y=\"27\" fill=\"#f1f5f9\" font-family=\"monospace,sans-serif\" font-size=\"14\" font-weight=\"bold\">%s (%s · %s)</text>"
                    (egaf-market--xml-escape nm)
                    (egaf-market--xml-escape (egaf-market-ui--short-code sym))
                    (egaf-market--xml-escape (egaf-market--period-cn-label per)))
            svg)
      (push (format "<text x=\"%d\" y=\"27\" text-anchor=\"end\" fill=\"%s\" font-family=\"monospace\" font-size=\"14\" font-weight=\"bold\">%s  %s</text>"
                    (round (- w 16)) hcol
                    (egaf-market--xml-escape (egaf-market-ui--fmt-price last-px dec))
                    (egaf-market--xml-escape (egaf-market-ui--fmt-pct pct)))
            svg)
      ;; Horizontal gridlines + Y labels
      (dotimes (gi 5)
        (let* ((fr (/ (float gi) 4.0))
               (gy (+ top-y (* ph fr)))
               (gp (- y-hi (* y-span fr))))
          (push (format "<line x1=\"%.1f\" y1=\"%.1f\" x2=\"%.1f\" y2=\"%.1f\" stroke=\"#1e293b\" stroke-width=\"1\"/>"
                        pad-l gy (+ pad-l pw) gy)
                svg)
          (push (format "<text x=\"%.1f\" y=\"%.1f\" text-anchor=\"end\" fill=\"#94a3b8\" font-family=\"monospace\" font-size=\"10\">%s</text>"
                        (- w 8.0) (+ gy 3.5)
                        (egaf-market--xml-escape (egaf-market-ui--fmt-price gp dec)))
                svg)))
      (push (format "<line x1=\"%.1f\" y1=\"%.1f\" x2=\"%.1f\" y2=\"%.1f\" stroke=\"#334155\" stroke-width=\"1\"/>"
                    pad-l sep-y (+ pad-l pw) sep-y)
            svg)
      ;; Series + Volume
      (if intra-p
          (let ((p-pts nil) (a-pts nil) (idx 0)
                (lcol (if (>= pct 0.0) up-col dn-col)))
            (when (and (numberp prev-c) (>= prev-c y-lo) (<= prev-c y-hi))
              (let ((ry (funcall py prev-c)))
                (push (format "<line x1=\"%.1f\" y1=\"%.1f\" x2=\"%.1f\" y2=\"%.1f\" stroke=\"#64748b\" stroke-dasharray=\"3,3\" stroke-width=\"1\"/>"
                              pad-l ry (+ pad-l pw) ry)
                      svg)))
            (dolist (b bars)
              (let* ((cx (+ pad-l (* idx step) (* 0.5 step)))
                     (c (float (or (plist-get b :close) last-px)))
                     (av (plist-get b :avg))
                     (v (float (or (plist-get b :volume) 0.0)))
                     (bh (* vh (/ v (max 1.0 (* v-max 1.12))))))
                (push (format "%.1f,%.1f" cx (funcall py c)) p-pts)
                (when (and (numberp av) (> av 0.0))
                  (push (format "%.1f,%.1f" cx (funcall py av)) a-pts))
                (when (> bh 0.5)
                  (push (format "<rect x=\"%.1f\" y=\"%.1f\" width=\"%.1f\" height=\"%.1f\" fill=\"%s\" fill-opacity=\"0.65\"/>"
                                (- cx (max 0.6 (* 0.35 step))) (- bot-y bh)
                                (max 1.2 (* 0.7 step)) bh lcol)
                        svg))
                (setq idx (1+ idx))))
            (when (>= (length a-pts) 2)
              (push (format "<polyline fill=\"none\" stroke=\"#f59e0b\" stroke-width=\"1.3\" points=\"%s\"/>"
                            (string-join (nreverse a-pts) " "))
                    svg))
            (when (>= (length p-pts) 2)
              (let ((pts-str (string-join (nreverse p-pts) " ")))
                (push (format "<polyline fill=\"none\" stroke=\"%s\" stroke-width=\"1.7\" points=\"%s\"/>"
                              lcol pts-str)
                      svg))))
        (let ((bw (max 1.4 (min 11.0 (* step 0.68))))
              (ma5 nil) (ma10 nil) (ma20 nil) (idx 0))
          (dolist (b bars)
            (let* ((cx (+ pad-l (* idx step) (* 0.5 step)))
                   (o (float (or (plist-get b :open) 0.0)))
                   (c (float (or (plist-get b :close) o)))
                   (hi (max o c (float (or (plist-get b :high) c))))
                   (lo (min o c (float (or (plist-get b :low) c))))
                   (col (if (>= c o) up-col dn-col))
                   (yo (funcall py o)) (yc (funcall py c))
                   (yh (funcall py hi)) (yl (funcall py lo))
                   (v (float (or (plist-get b :volume) 0.0)))
                   (vh-px (* vh (/ v (max 1.0 (* v-max 1.12))))))
              (push (format "<line x1=\"%.1f\" y1=\"%.1f\" x2=\"%.1f\" y2=\"%.1f\" stroke=\"%s\" stroke-width=\"1.1\"/>"
                            cx yh cx yl col)
                    svg)
              (push (format "<rect x=\"%.1f\" y=\"%.1f\" width=\"%.1f\" height=\"%.1f\" fill=\"%s\"/>"
                            (- cx (* 0.5 bw)) (min yo yc) bw (max 1.4 (abs (- yc yo))) col)
                    svg)
              (when (> vh-px 0.5)
                (push (format "<rect x=\"%.1f\" y=\"%.1f\" width=\"%.1f\" height=\"%.1f\" fill=\"%s\" fill-opacity=\"0.65\"/>"
                              (- cx (* 0.5 bw)) (- bot-y vh-px) bw vh-px col)
                      svg))
              (when-let* ((m5 (plist-get b :ma5)))
                (push (format "%.1f,%.1f" cx (funcall py m5)) ma5))
              (when-let* ((m10 (plist-get b :ma10)))
                (push (format "%.1f,%.1f" cx (funcall py m10)) ma10))
              (when-let* ((m20 (plist-get b :ma20)))
                (push (format "%.1f,%.1f" cx (funcall py m20)) ma20))
              (setq idx (1+ idx))))
          (dolist (mp `((,ma5 "#f59e0b") (,ma10 "#38bdf8") (,ma20 "#c084fc")))
            (when (>= (length (car mp)) 2)
              (push (format "<polyline fill=\"none\" stroke=\"%s\" stroke-width=\"1.2\" points=\"%s\"/>"
                            (cadr mp) (string-join (nreverse (car mp)) " "))
                    svg)))))
      ;; Start & End X-axis timestamps
      (when (consp bars)
        (push (format "<text x=\"%.1f\" y=\"411\" fill=\"#64748b\" font-family=\"monospace\" font-size=\"10\">%s</text>"
                      pad-l (egaf-market--xml-escape (or (plist-get (car bars) :day) "")))
              svg)
        (push (format "<text x=\"%.1f\" y=\"411\" text-anchor=\"end\" fill=\"#64748b\" font-family=\"monospace\" font-size=\"10\">%s</text>"
                      (+ pad-l pw) (egaf-market--xml-escape (or (plist-get last-b :day) "")))
              svg))
      (push "</svg>\n" svg)
      (string-join (nreverse svg) "\n"))))

(defun egaf-market-org-insert-chart (&optional out-file)
  "Export active `egaf-market' chart to vector SVG and embed inline in Org."
  (interactive)
  (let* ((app (or (egaf-app-find 'egaf-market)
                  (egaf-app-ensure 'egaf-market :headless t)))
         (kl (and app (egaf-untracked (egaf-get app :kline))))
         (q (or (and app (egaf-untracked (egaf-get app :live-quote)))
                (plist-get kl :quote)))
         (sym (or (plist-get q :symbol)
                  (and app (egaf-untracked (egaf-get app :selected-symbol)))
                  "sh601899"))
         (per (or (and app (egaf-untracked (egaf-get app :period)))
                  (plist-get kl :period)
                  "1D"))
         (nm (or (plist-get q :name) sym))
         (tbuf (egaf-market--target-writable-org-buffer))
         (base-dir (cond
                    (out-file (file-name-directory (expand-file-name out-file)))
                    ((and (buffer-live-p tbuf)
                          (buffer-file-name tbuf))
                     (expand-file-name "market-charts"
                                       (file-name-directory (buffer-file-name tbuf))))
                    ((buffer-live-p tbuf)
                     (expand-file-name "market-charts"
                                       (with-current-buffer tbuf default-directory)))
                    (t
                     (expand-file-name "charts" (egaf-market-api--state-dir)))))
         (fname (if out-file
                    (expand-file-name out-file)
                  (expand-file-name
                   (format "%s-%s-%s.svg"
                           sym per (format-time-string "%Y%m%d-%H%M%S"))
                   base-dir)))
         (svg (egaf-market--build-chart-svg app)))
    (make-directory (file-name-directory fname) t)
    (with-temp-buffer
      (insert svg)
      (let ((coding-system-for-write 'utf-8-unix))
        (write-region (point-min) (point-max) fname nil 'silent)))
    (let* ((rel-path (if (buffer-live-p tbuf)
                         (with-current-buffer tbuf
                           (file-relative-name fname default-directory))
                       fname))
           (plbl (egaf-market--period-cn-label per))
           (snippet (format "#+CAPTION: %s (%s · %s)\n[[file:%s]]\n[[market:%s::%s][查看 %s %s 实时盘面]]\n"
                            nm (egaf-market-ui--short-code sym) plbl
                            rel-path sym per nm plbl)))
      (kill-new snippet)
      (if (buffer-live-p tbuf)
          (with-current-buffer tbuf
            (unless (bolp) (insert "\n"))
            (insert snippet)
            (when (and (derived-mode-p 'org-mode)
                       (display-graphic-p)
                       (fboundp 'org-display-inline-images))
              (ignore-errors (org-display-inline-images nil t)))
            (when (and app (not (eq tbuf (current-buffer))))
              (egaf-ui-notify app (format "已导出 SVG 图表并内嵌至 %s" (buffer-name tbuf))
                              :variant 'success :duration 2.0 :placement 'top-center)))
        (if (and app (not (egaf-headless-p app)))
            (egaf-ui-notify app (format "已导出 SVG 图表并复制 Org 嵌入块: %s"
                                        (file-name-nondirectory fname))
                            :variant 'info :duration 2.4 :placement 'top-center)
          (message "已导出 SVG 图表: %s" fname)))
      fname)))

(with-eval-after-load 'ol
  (when (fboundp 'org-link-set-parameters)
    (org-link-set-parameters "market" :follow #'egaf-market-org-open-link)))

(provide 'egaf-market-emacs)
;;; egaf-market-emacs.el ends here
