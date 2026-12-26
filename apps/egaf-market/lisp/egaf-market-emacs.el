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
             (q (plist-get kl :quote))
             (nm (or (plist-get q :name) (plist-get kl :symbol) ""))
             (px (plist-get q :last))
             (pct (plist-get q :change_pct))
             (pf (egaf-untracked (egaf-get a :portfolio)))
             (upnl (or (plist-get pf :unrealized_pnl) 0.0))
             (has-pos (not (null (plist-get pf :positions)))))
        (if (not (numberp px))
            ""
          (format " [%s %s %s%s]"
                  nm
                  (egaf-market-ui--fmt-price px)
                  (egaf-market-ui--fmt-pct pct)
                  (if has-pos (format " | PnL %+.0f" upnl) "")))))))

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
                      (format "- 实盘记账市值(CNY): *%.2f* · 实盘浮盈(CNY): *%+.2f* (%s)"
                              (or (plist-get rh :total_value_cny) 0.0)
                              (or (plist-get rh :total_pnl_cny) 0.0)
                              (egaf-market-ui--fmt-pct (or (plist-get rh :total_pnl_pct) 0.0)))
                      (format "- 模拟盘权益: *%.2f* · 模拟浮盈: *%+.2f* · 全打止损风险: *%+.2f*"
                              (or (plist-get pf :equity) 0.0)
                              (or (plist-get pf :unrealized_pnl) 0.0)
                              (or (plist-get pf :stop_risk) 0.0))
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
         (q (plist-get kl :quote))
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
