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
(declare-function org-link-set-parameters "ol" (type &rest parameters))

(defvar egaf-market--mode-line-string ""
  "Formatted indicator string shown in `global-mode-string'.")

(defun egaf-market--format-mode-line (&optional app)
  "Compute concise `mode-line' string from live `egaf-market' APP."
  (let ((a (or app (egaf-app-find 'egaf-market))))
    (if (not (and a (egaf-live-p a)))
        ""
      (let* ((kl (egaf-untracked (egaf-get a :kline)))
             (q (or (egaf-untracked (egaf-get a :live-quote))
                    (plist-get kl :quote)))
             (nm (or (plist-get q :name) (plist-get kl :symbol) ""))
             (px (plist-get q :last))
             (dec (plist-get q :decimals))
             (pct (plist-get q :change_pct))
             (rh (egaf-untracked (egaf-get a :real-holdings)))
             (has-rh (consp (plist-get rh :items)))
             (pf (egaf-untracked (egaf-get a :portfolio)))
             (has-pos (not (null (plist-get pf :positions))))
             (pnl-str
              (cond
               (has-rh
                (format " | 实盘 %s"
                        (egaf-market-ui--fmt-money
                         (or (plist-get rh :total_pnl_cny) 0.0) t 0)))
               (has-pos
                (format " | 模拟 %s"
                        (egaf-market-ui--fmt-money
                         (or (plist-get pf :unrealized_pnl) 0.0) t 0)))
               (t ""))))
        (if (not (numberp px))
            ""
          (format " [%s %s %s%s]"
                  nm
                  (egaf-market-ui--fmt-price px dec)
                  (egaf-market-ui--fmt-pct pct)
                  pnl-str))))))

(defun egaf-market--sync-mode-line (&optional app)
  "Refresh `egaf-market--mode-line-string' from APP."
  (when (bound-and-true-p egaf-market-mode-line-mode)
    (setq egaf-market--mode-line-string (egaf-market--format-mode-line app))
    (force-mode-line-update t)))

(define-minor-mode egaf-market-mode-line-mode
  "Display live `egaf-market' active ticker and PnL in `global-mode-string'."
  :global t
  :group 'egaf-market
  (unless global-mode-string (setq global-mode-string '("")))
  (if egaf-market-mode-line-mode
      (progn
        (egaf-app-ensure 'egaf-market :headless t)
        (add-hook 'egaf-market-data-hook #'egaf-market--sync-mode-line)
        (unless (memq 'egaf-market--mode-line-string global-mode-string)
          (setq global-mode-string
                (append global-mode-string '(egaf-market--mode-line-string))))
        (egaf-market--sync-mode-line))
    (remove-hook 'egaf-market-data-hook #'egaf-market--sync-mode-line)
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

(defun egaf-market-org-open-link (path)
  "Open `egaf-market' directly on ticker symbol PATH from an Org `market:' link."
  (let ((sym (string-trim (or path ""))))
    (egaf-market)
    (when-let* ((app (egaf-app-find 'egaf-market)))
      (egaf-set app :tab 'terminal)
      (unless (string-empty-p sym)
        (egaf-market-api-select-symbol app sym)))))

(defun egaf-market-org-insert-link ()
  "Insert an Org `[[market:<symbol>][...]]' quote snapshot link at point."
  (interactive)
  (let* ((app (or (egaf-app-find 'egaf-market)
                  (egaf-app-ensure 'egaf-market :headless t)))
         (kl (and app (egaf-untracked (egaf-get app :kline))))
         (q (or (and app (egaf-untracked (egaf-get app :live-quote)))
                (plist-get kl :quote)))
         (sym (or (plist-get q :symbol)
                  (and app (egaf-untracked (egaf-get app :selected-symbol)))
                  "sh601899"))
         (nm (or (plist-get q :name) sym))
         (px (plist-get q :last))
         (pct (plist-get q :change_pct))
         (desc (if (numberp px)
                   (format "%s (%s %s %s)"
                           nm (egaf-market-ui--short-code sym)
                           (egaf-market-ui--fmt-price px)
                           (egaf-market-ui--fmt-pct pct))
                 (format "%s (%s)" nm (egaf-market-ui--short-code sym)))))
    (insert (format "[[market:%s][%s]]" sym desc))))

(with-eval-after-load 'ol
  (when (fboundp 'org-link-set-parameters)
    (org-link-set-parameters "market" :follow #'egaf-market-org-open-link)))

(provide 'egaf-market-emacs)
;;; egaf-market-emacs.el ends here
