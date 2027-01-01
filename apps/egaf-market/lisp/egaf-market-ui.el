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
                 :on-click (lambda (ev)
                             (egaf-market-ui-dismiss-hover-preview-if-outside app ev))
                 :on-wheel (lambda (_ev)
                             (when (fboundp 'egaf-market-ui-close-hover-preview-card)
                               (egaf-market-ui-close-hover-preview-card app t)))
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
                 (egaf-market-ai-panel
                  :key 'ai-drawer-comp
                  :symbol (egaf-get app :selected-symbol)
                  :in-drawer t))))
      (when (and (eq tab 'paper) (< vw 920.0))
        (egaf-ui-drawer
         ticket-drawer
         :key 'mkt-order-drawer :id 'mkt-order-drawer
         :side 'left :width (min 300.0 (max 250.0 (- vw 40.0)))
         :title "模拟委托与计划单"
         :on-close (lambda () (egaf-set app :ticket-drawer-open nil))
         :body (when ticket-drawer
                 (egaf-market-ui--render-order-ticket app st t)))))))

(defun egaf-market--render-sidebar (app st vw vh)
  "Render modular docked market companion sidebar sharing float's module tree."
  (let* ((main (or (egaf-app-find 'egaf-market) app))
         (eff-vw (float (or vw 288.0)))
         (eff-vh (float (or vh 640.0)))
         (nfont (egaf-market-ui--num-font st))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (sb-lay (egaf-get app :sidebar-layout 'inherit))
         (raw-lay (if (eq sb-lay 'inherit)
                      (or (egaf-get app :float-layout)
                          egaf-market-float-layout
                          '(indices hero watchlist))
                    sb-lay))
         (norm-tree (egaf-market-ui--normalize-float-layout raw-lay))
         (act-mods (egaf-market-ui--float-layout-modules norm-tree))
         (bms (seq-take (egaf-get app :benchmarks) (if (>= eff-vw 280.0) 2 1)))
         (ctx (list :app main
                    :fapp app
                    :st st
                    :nfont nfont
                    :up-col up-col
                    :dn-col dn-col
                    :in-sidebar t
                    :module-count (length act-mods))))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
                 :on-pointer-move (lambda (ev)
                                    (egaf-market-ui-check-pointer-modifiers main ev))
                 :on-hover (lambda (ev)
                             (when (eq (plist-get ev :type) 'hover-leave)
                               (egaf-market-ui-check-pointer-modifiers main ev)))
      (egaf-hstack :width 'fill :height 30.0 :padding '(0 8) :gap 6.0
                   :justify 'between :align 'center :flex-shrink 0.0
                   :bg (egaf-style-get st :surface-chrome)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-hstack :gap 6.0 :align 'center :overflow 'hidden
          (if bms
              (mapcar
               (lambda (bm)
                 (let ((bcol (egaf-market-ui--delta-color app st (plist-get bm :change_pct)))
                       (bsym (plist-get bm :symbol)))
                   (egaf-hstack :gap 3.0 :align 'center :cursor 'hand
                                :on-click (lambda (_e)
                                            (egaf-market-api-select-symbol main bsym))
                     (egaf-text (replace-regexp-in-string
                                 "指数\\'" "" (or (plist-get bm :name) ""))
                                :size 10.0 :color (egaf-style-get st :text-secondary)
                                :ellipsis nil)
                     (egaf-text (egaf-market-ui--fmt-pct (plist-get bm :change_pct))
                                :size 10.0 :font nfont :weight 'bold :color bcol
                                :ellipsis nil))))
               bms)
            (egaf-text "侧栏看盘" :size 11.0 :weight 'bold
                       :color (egaf-style-get st :text))))
        (egaf-hstack :gap 4.0 :align 'center :flex-shrink 0.0
          (egaf-market-ui--chip
           "模块 ▾" :id 'mkt-sb-modules-btn :st st
           :height 20.0 :pad-x 6.0 :radius 3.5 :font-size 9.8
           :tooltip "自由增减侧边栏看盘模块（走势 / 自选 / 人气榜 / 异动 / 涨跌分布 / 持仓）"
           :on-click (lambda (ev)
                       (egaf-market-ui--float-open-modules-menu main app ev t)))))
      (egaf-market-ui--render-float-tree norm-tree ctx eff-vw (- eff-vh 54.0))
      (egaf-ui-statusbar
       :left (egaf-text (format "自选 %d · %d模块"
                                (length (egaf-get app :watchlist))
                                (length act-mods))
                        :size 10.2 :color (egaf-style-get st :text-muted))
       :right (egaf-text (or (egaf-get app :updated-at) "—")
                         :size 10.2 :font nfont
                         :color (egaf-style-get st :text-muted))))))


(provide 'egaf-market-ui)
;;; egaf-market-ui.el ends here
