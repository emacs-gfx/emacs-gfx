;;; egaf-market-ui.el --- Institutional market, F5/F9 research & charting UI -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Facade assembling modular UI subsystems for `egaf-market' and rendering
;; the root workstation shell and compact docked sidebar.

;;; Code:

(require 'egaf)
(require 'egaf-market-api)
(require 'egaf-market-ui-core)
(require 'egaf-market-chart)
(require 'egaf-market-ui-ai)
(require 'egaf-market-ui-modals)
(require 'egaf-market-ui-terminal)
(require 'egaf-market-ui-research)
(require 'egaf-market-ui-options)
(require 'egaf-market-ui-portfolio)

(declare-function egaf-market--bootstrap "egaf-market" (app &optional force-probe))

;;;; Root Workstation Renderer & Compact Docked Sidebar Renderer

(egaf-defcomponent egaf-market-pulse-tape (&key vw at-bottom)
  "Isolated top or bottom benchmark index & market breadth strip."
  (let ((app (egaf-use-app))
        (st (egaf-use-style)))
    (egaf-market-ui--render-pulse-tape app st (float (or vw 1280.0)) at-bottom)))

(egaf-defcomponent egaf-market-toolbar (&key vw)
  "Isolated research toolbar component."
  (let ((app (egaf-use-app))
        (st (egaf-use-style)))
    (egaf-market-ui--render-toolbar app st (float (or vw 1280.0)))))

(defun egaf-market--render (app st vw vh)
  "Render responsive `egaf-market' research & charting workstation for VW x VH."
  (let* ((tab (egaf-get app :tab 'terminal))
         (pulse-pos (egaf-get app :pulse-position 'top))
         (ai-drawer-allowed (not (eq tab 'terminal)))
         (ai-drawer (and ai-drawer-allowed (egaf-get app :ai-drawer-open nil)))
         (ticket-drawer (and (eq tab 'paper)
                             (eq (egaf-get app :paper-mode 'real) 'sim)
                             (< vw 920.0)
                             (egaf-get app :ticket-drawer-open nil))))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
                 :on-pointer-move (lambda (ev)
                                    (egaf-market-ui-check-pointer-modifiers app ev))
                 :on-hover (lambda (ev)
                             (when (eq (plist-get ev :type) 'hover-leave)
                               (egaf-market-ui-check-pointer-modifiers app ev)))
      (when (eq pulse-pos 'top)
        (egaf-market-pulse-tape :key 'pulse-tape-top :vw vw :at-bottom nil))
      (egaf-market-toolbar :key 'main-toolbar :vw vw)
      (egaf-ui-nodejs-banner
       :key 'mkt-node-banner :id 'mkt-node-missing-banner
       :program-var 'egaf-market-node-program
       :extra-label "环境诊断"
       :on-extra (lambda () (egaf-market-ui-open-env-check app))
       :on-ready (lambda (_info)
                   (when (and (egaf-live-p app) (fboundp 'egaf-market--bootstrap))
                     (egaf-market--bootstrap app t))))
      (egaf-vstack :width 'fill :height 'fill :flex 1.0 :overflow 'hidden
        (pcase tab
          ('screener (egaf-market-ui--render-screener-tab app st vw))
          ('f9       (egaf-market-ui--render-f9-tab app st vw))
          ('boards   (egaf-market-ui--render-boards-tab app st vw))
          ('options  (egaf-market-ui--render-options-tab app st vw))
          ('review   (egaf-market-ui--render-review-tab app st vw))
          ('paper    (egaf-market-ui--render-paper-tab app st vw))
          ('settings (egaf-market-ui--render-settings-tab app st vw))
          (_         (egaf-market-ui--render-terminal-tab app st vw vh))))
      (when (eq pulse-pos 'bottom)
        (egaf-market-pulse-tape :key 'pulse-tape-bot :vw vw :at-bottom t))
      (let* ((has-pins (or (consp (egaf-get app :pinned-symbols))
                           (consp (plist-get (egaf-get app :real-holdings) :items))))
             (sb-hint (cond
                       ((< vw 720.0)
                        "1..7工作区 · /搜索 · ?面板")
                       ((and has-pins (< vw 1220.0))
                        "1看盘 · 2选股 · 3F9 · 4板块 · 5期权 · 6复盘 · 7持仓 · ?面板")
                       (t
                        "1看盘 · 2选股 · 3F9 · 4板块 · 5期权 · 6复盘 · 7持仓 · A投研AI · F1明细 · F2分价 · d画线 · ?面板"))))
        (egaf-ui-statusbar
         :id 'mkt-statusbar
         :left (egaf-text sb-hint
                          :size 10.5 :color (egaf-style-get st :text-muted) :ellipsis t)
         :right (egaf-market-statusbar-right :key 'sb-live-right :vw vw)))
      ;; Context-aware right AI Copilot drawer across non-terminal tabs & narrow viewports
      (when ai-drawer-allowed
        (egaf-ui-drawer
         ai-drawer
         :key 'mkt-ai-drawer :id 'mkt-ai-drawer
         :side 'right :width (min 372.0 (max 266.0 (- vw 36.0)))
         :title "AI 投研副驾 · 实时数据驱动"
         :on-close (lambda () (egaf-set app :ai-drawer-open nil))
         :body (when ai-drawer
                 (egaf-market-ai-panel :key 'ai-drawer-comp :in-drawer t))))
      (when (and (eq tab 'paper) (< vw 920.0))
        (egaf-ui-drawer
         ticket-drawer
         :key 'mkt-order-drawer :id 'mkt-order-drawer
         :side 'left :width (min 300.0 (max 250.0 (- vw 40.0)))
         :title "模拟委托与计划单"
         :on-close (lambda () (egaf-set app :ticket-drawer-open nil))
         :body (when ticket-drawer
                 (egaf-market-ui--render-order-ticket app st t)))))))

(defun egaf-market--render-sidebar (app st _vw _vh)
  "Render compact ~36-col docked market watchlist & sparkline strip."
  (let* ((bms (seq-take (egaf-get app :benchmarks) 4))
         (nfont (egaf-market-ui--num-font st))
         (kl (egaf-get app :kline))
         (all-bars (or (egaf-get app :kline-bars) (plist-get kl :bars)))
         (bars (seq-take (last all-bars 32) 32))
         (closes (mapcar (lambda (b) (or (plist-get b :close) 0.0)) bars))
         (q (or (egaf-get app :live-quote) (plist-get kl :quote)))
         (pct (or (plist-get q :change_pct) 0.0))
         (dcol (egaf-market-ui--delta-color app st pct)))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
                 :on-pointer-move (lambda (ev)
                                    (egaf-market-ui-check-pointer-modifiers app ev))
                 :on-hover (lambda (ev)
                             (when (eq (plist-get ev :type) 'hover-leave)
                               (egaf-market-ui-check-pointer-modifiers app ev)))
      (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 1.0 :width 'fill
                 :bg (egaf-style-get st :border-subtle)
                 :border-bottom (list 1.0 (egaf-style-get st :border))
        (mapcar
         (lambda (bm)
           (let ((c (egaf-market-ui--delta-color app st (plist-get bm :change_pct))))
             (egaf-vstack :padding '(6 8) :gap 1.0 :cursor 'hand
                          :bg (egaf-style-get st :surface)
                          :on-click (lambda (_e)
                                      (egaf-market-api-select-symbol app (plist-get bm :symbol)))
               (egaf-text (replace-regexp-in-string "指数\\'" "" (or (plist-get bm :name) ""))
                          :size 10.0 :color (egaf-style-get st :text-muted))
               (egaf-hstack :width 'fill :justify 'between :align 'center
                 (egaf-text (egaf-market-ui--fmt-price (plist-get bm :last))
                            :size 11.0 :font nfont :weight 'bold :color c)
                 (egaf-text (egaf-market-ui--fmt-pct (plist-get bm :change_pct))
                            :size 10.0 :font nfont :color c)))))
         bms))
      (when (>= (length closes) 2)
        (egaf-ui-chart
         :key 'sb-spark :height 96.0
         :title (or (plist-get q :name) (plist-get kl :name) "")
         :right-label (format "%s (%s)"
                              (egaf-market-ui--fmt-price (plist-get q :last))
                              (egaf-market-ui--fmt-pct pct))
         :format-y #'egaf-market-ui--fmt-price
         :series `((:label "" :values ,closes :color ,dcol :fill-alpha 0.14))))
      (egaf-ui-data-table
       :key 'sb-watch :id 'mkt-sb-table :scroll-id 'mkt-sb-scroll
       :flex 1.0 :row-height 28.0 :row-id :symbol :bind :selected-symbol
       :rows (egaf-get app :watchlist)
       :empty-title "暂无自选标的"
       :on-select (lambda (r _id _idx)
                    (let ((sym (plist-get r :symbol)))
                      (egaf-market-ui-commit-shift-preview app)
                      (egaf-market-api-select-symbol app sym)
                      (when-let* ((main (egaf-app-find 'egaf-market)))
                        (unless (eq main app)
                          (egaf-market-ui-commit-shift-preview main)
                          (egaf-market-api-select-symbol main sym)))))
       :on-row-hover
       (lambda (r _id _idx entered-p &optional ev)
         (let ((sym (plist-get r :symbol)))
           (egaf-market-ui-handle-item-hover
            app sym entered-p ev
            (list :allow-unshifted t
                  :on-select-fn
                  (lambda (s)
                    (egaf-market-api-select-symbol app s)
                    (when-let* ((main (egaf-app-find 'egaf-market)))
                      (unless (eq main app)
                        (egaf-market-api-select-symbol main s))))))))
       :columns
       `((:key :name :title "自选" :width (:minmax 74.0 (:fr 1)))
         (:key :last :title "现价" :width 58.0 :align right :mono t
          :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
         (:key :change_pct :title "涨跌" :width 58.0 :align right :mono t
          :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))))
      (egaf-ui-statusbar
       :left (egaf-text (format "自选 %d" (length (egaf-get app :watchlist)))
                        :size 10.5 :color (egaf-style-get st :text-muted))
       :right (egaf-text (or (egaf-get app :updated-at) "—")
                         :size 10.5 :font nfont
                         :color (egaf-style-get st :text-muted))))))


(provide 'egaf-market-ui)
;;; egaf-market-ui.el ends here
