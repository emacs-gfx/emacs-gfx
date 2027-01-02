;;; egaf-market-ui-modals.el --- Centered GPU modals (search, alerts, notes, reader, env) & settings -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal UI module for `egaf-market': Centered GPU modals (search, alerts, notes, reader, env) & settings.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egaf-market-api)
(require 'egaf-market-ui-core)
(require 'egaf-market-chart)
(require 'egaf-market-ui-ai)

(declare-function egaf-market-configure-broker "egaf-market" ())
(declare-function egaf-market-ui-switch-tab "egaf-market-ui" (app tab))
(declare-function egaf-market-ui--watch-cn-p "egaf-market-ui-terminal" (row))
(declare-function egaf-market-ui--watch-hkus-p "egaf-market-ui-terminal" (row))
(declare-function egaf-market-ui--watch-fut-p "egaf-market-ui-terminal" (row))
(declare-function egaf-market-ui--dir-arrow-cmds "egaf-market-ui-terminal"
                  (cx cy height up-p color))
(declare-function egaf-market-ui-prompt-add-benchmark "egaf-market-ui-terminal"
                  (app))

(defun egaf-market-ui--mock-backend-p (&optional app)
  "Return non-nil only when running under headless batch/ERT `'mock' backend.
Never treats a background `:headless t' data engine as `'mock' UI."
  (let ((client (and (egaf-live-p app)
                     (egaf-untracked (egaf-get app :client)))))
    (or noninteractive
        (eq egfx-default-backend 'mock)
        (and client (egaf-market-client-mock-p client)))))

(defun egaf-market-ui--gui-parent-frame (&optional app)
  "Return live top-level root GUI parent frame for `egaf-popup-open'."
  (let* ((buf (and (egaf-live-p app) (egaf-app-buffer app)))
         (win (and (buffer-live-p buf)
                   (cl-find-if (lambda (w)
                                 (and (window-live-p w)
                                      (null (frame-parent (window-frame w)))))
                               (get-buffer-window-list buf nil 'visible))))
         (f (or (and win (window-frame win))
                (selected-frame))))
    (while (and (frame-live-p f) (frame-parent f))
      (setq f (frame-parent f)))
    (if (and (frame-live-p f) (frame-visible-p f))
        f
      (or (cl-find-if (lambda (fr)
                        (and (frame-live-p fr)
                             (null (frame-parent fr))
                             (display-graphic-p fr)
                             (frame-visible-p fr)))
                      (frame-list))
          f))))

(defun egaf-market-ui-open-alerts (app &optional target-symbol)
  "Open centered EGAF GPU Real-Time Price & %Chg Alert Manager popup."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (sym (or target-symbol
                    (egaf-untracked (egaf-get app :selected-symbol))
                    "sh601899"))
           (kl (egaf-untracked (egaf-get app :kline)))
           (q (or (and (equal sym (plist-get kl :symbol)) (plist-get kl :quote))
                  (cl-find sym (egaf-untracked (egaf-get app :watchlist))
                           :test #'equal :key (lambda (r) (plist-get r :symbol)))))
           (nm (or (plist-get q :name) sym))
           (cur-px (or (plist-get q :last) 0.0))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame))))
      (let ((pop
             (egaf-popup-open
       :name 'egaf-market-alerts
       :scrim-app app
       :parent-frame (egaf-market-ui--gui-parent-frame app)
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :placement 'center
       :width 676
       :height 492
       :input-id 'mkt-alert-px-input
       :state (list :symbol sym
                    :name nm
                    :last cur-px
                    :sub 'rules
                    :cooldown 30
                    :custom-price (if (> cur-px 0) (egaf-market-ui--fmt-price cur-px) "")
                    :alerts (egaf-untracked (egaf-get app :alerts))
                    :history (egaf-untracked (egaf-get app :alert-history)))
       :keymap
       (lambda (_papp popup)
         (let ((km (make-sparse-keymap)))
           (dolist (k '("<escape>" "C-g" "q"))
             (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
           km))
       :render
       (lambda (papp st _vw _vh)
         (let* ((psym (egaf-get papp :symbol sym))
                (pnm (egaf-get papp :name nm))
                (ppx (float (or (egaf-get papp :last cur-px) 0.0)))
                (asub (egaf-get papp :sub 'rules))
                (cd-min (or (egaf-get papp :cooldown) 30))
                (als (egaf-get papp :alerts))
                (hist (egaf-get papp :history))
                (nfont (egaf-market-ui--num-font st))
                (up-col (egaf-market-ui--up-color app st))
                (dn-col (egaf-market-ui--down-color app st))
                (sync-fn (lambda (next-als)
                           (when (egaf-live-p papp)
                             (egaf-set papp :alerts next-als))))
                (add-custom
                 (lambda (kind)
                   (let* ((raw (string-trim (or (egaf-untracked (egaf-get papp :custom-price)) "")))
                          (val (string-to-number raw)))
                     (if (<= val 0)
                         (egaf-ui-notify app "请输入大于 0 的有效触发价格"
                                      :variant 'warning :placement 'top-center)
                       (egaf-market-api-alert-add app psym kind val pnm "" sync-fn 0))))))
           (egaf-vstack :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             ;; Header
             (egaf-hstack :width 'fill :height 42.0 :padding '(0 14) :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-text "⚡ 价格与技术面预警中心" :size 13.0 :weight 'bold
                            :color (egaf-style-get st :text))
                 (egaf-market-ui--chip
                  (format "活跃规则 (%d)" (length als))
                  :id 'mkt-al-tab-rules :st st :active (eq asub 'rules)
                  :height 22.0 :pad-x 8.0 :font-size 10.5
                  :on-click (lambda (_e) (egaf-set papp :sub 'rules)))
                 (egaf-market-ui--chip
                  (format "触发历史 (%d)" (length hist))
                  :id 'mkt-al-tab-hist :st st :active (eq asub 'history)
                  :height 22.0 :pad-x 8.0 :font-size 10.5
                  :on-click (lambda (_e)
                              (egaf-set papp :sub 'history)
                              (egaf-market-api-alert-history-load
                               app (lambda (its)
                                     (when (egaf-live-p papp)
                                       (egaf-set papp :history its)))))))
               (egaf-hstack :gap 6.0 :align 'center
                 (egaf-ui-button "立即巡检" :id 'mkt-al-eval-now :variant 'secondary :size 'xs
                              :on-click
                              (lambda (_e)
                                (egaf-market-api-alerts-eval-now
                                 app (lambda (next-als next-hist _trig)
                                       (when (egaf-live-p papp)
                                         (egaf-batch
                                           (egaf-set papp :alerts next-als)
                                           (egaf-set papp :history next-hist)))))))
                 (egaf-ui-button "关闭 ESC" :id 'mkt-al-close :variant 'ghost :size 'xs
                              :on-click (lambda (_e)
                                          (when-let* ((p (egaf-popup-active)))
                                            (egaf-popup-close p))))))
             (if (eq asub 'history)
                 ;; SQLite Trigger History Sub-Tab
                 (egaf-vstack :width 'fill :flex 1.0
                   (egaf-scroll :key 'mkt-alert-hist-scroll :id 'mkt-alert-hist-scroll
                                :scroll-id 'mkt-alert-hist-scroll
                                :width 'fill :flex 1.0 :padding '(8 12)
                     (if (null hist)
                         (egaf-box :width 'fill :height 260.0 :align 'center :justify 'center
                           (egaf-text "暂无触发记录 · 价格突破或技术信号命中后将自动持久化入本地 SQLite 历史表"
                                      :size 11.5 :color (egaf-style-get st :text-muted)))
                       (egaf-vstack :width 'fill :gap 5.0
                         (cl-loop
                          for it in hist for hi from 0 collect
                          (let ((hsym (plist-get it :symbol))
                                (hnm (or (plist-get it :name) (plist-get it :symbol) ""))
                                (htime (or (plist-get it :triggered_at) ""))
                                (hrule (or (plist-get it :rule_label) ""))
                                (hmsg (or (plist-get it :message) "")))
                            (egaf-hstack :key (format "ah-%d" hi)
                                         :width 'fill :min-height 34.0 :padding '(6 10) :gap 8.0 :radius 4.0
                                         :align 'center :cursor 'hand
                                         :bg (egaf-style-get st :surface-2)
                                         :border (list 1.0 (egaf-style-get st :border-subtle))
                                         :on-click (lambda (_e)
                                                     (when-let* ((p (egaf-popup-active)))
                                                       (egaf-popup-close p))
                                                     (when (and (stringp hsym) (not (string-empty-p hsym)))
                                                       (egaf-set app :tab 'terminal)
                                                       (egaf-market-api-select-symbol app hsym)))
                              (egaf-text (if (>= (length htime) 16) (substring htime 5 16) htime)
                                         :width 84.0 :size 10.0 :font nfont
                                         :color (egaf-style-get st :text-muted) :flex-shrink 0.0)
                              (egaf-text hnm :width 82.0 :size 11.0 :weight 'bold
                                         :color (egaf-style-get st :text) :ellipsis t :flex-shrink 0.0)
                              (egaf-market-ui--meta-label hrule :variant 'warning :size 10.0 :weight 'medium :style st)
                              (egaf-text hmsg :flex 1.0 :size 10.5
                                         :color (egaf-style-get st :text-secondary) :ellipsis t)
                              (egaf-market-ui--chip
                               "AI 归因"
                               :id (intern (format "mkt-al-ai-%d" hi))
                               :st st :filled-idle t :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 9.5
                               :tooltip "一键串联板块联动、两市广度与 7x24 电报归因该次异动"
                               :on-click
                               (lambda (_e)
                                 (when-let* ((p (egaf-popup-active)))
                                   (egaf-popup-close p))
                                 (when (and (stringp hsym) (not (string-empty-p hsym)))
                                   (egaf-market-api-select-symbol app hsym))
                                 (egaf-market-api-ai-analyze
                                  app :scope "alert" :symbol hsym
                                  :rule-label hrule :alert-message hmsg :triggered-at htime
                                  :tier "fast" :open-panel t :force t)))))))))
                   (egaf-hstack :width 'fill :height 34.0 :padding '(0 14) :justify 'between :align 'center
                                :bg (egaf-style-get st :surface-chrome)
                                :border-top (list 1.0 (egaf-style-get st :border))
                     (egaf-text "点击任意历史记录可直达标的 K 线复盘现场"
                                :size 10.0 :color (egaf-style-get st :text-muted))
                     (egaf-ui-button "清空触发历史" :id 'mkt-al-hist-clear :variant 'ghost :size 'xs
                                  :on-click (lambda (_e)
                                              (egaf-market-api-alert-history-clear
                                               app (lambda (nxt)
                                                     (when (egaf-live-p papp)
                                                       (egaf-set papp :history nxt))))))))
               ;; Active Rules Sub-Tab
               (egaf-vstack :width 'fill :flex 1.0
                 ;; Quick Add Panel for Current Symbol (Price + Technical Signals)
                 (egaf-vstack :width 'fill :padding '(10 14) :gap 7.0
                              :bg (egaf-style-get st :bg-subtle)
                              :border-bottom (list 1.0 (egaf-style-get st :border))
                   (egaf-hstack :width 'fill :gap 8.0 :wrap t :align 'center :justify 'between
                     (egaf-hstack :gap 6.0 :align 'center
                       (egaf-text pnm :size 12.5 :weight 'bold :color (egaf-style-get st :text))
                       (egaf-text (egaf-market-ui--short-code psym) :size 10.5 :font nfont
                                  :color (egaf-style-get st :text-muted))
                       (when (> ppx 0)
                         (egaf-text (format "现价 %s" (egaf-market-ui--fmt-price ppx))
                                    :size 11.0 :font nfont :weight 'bold
                                    :color (egaf-style-get st :accent))))
                     (egaf-hstack :gap 5.0 :wrap t :align 'center
                       (when (> ppx 0)
                         (egaf-market-ui--chip
                          "+3% 突破" :id 'mkt-al-up3 :st st :filled-idle t :height 22.0 :pad-x 7.5
                          :on-click (lambda (_e)
                                      (egaf-market-api-alert-add
                                       app psym "price_above"
                                       (string-to-number (format "%.2f" (* ppx 1.03)))
                                       pnm "突破+3%" sync-fn 0))))
                       (when (> ppx 0)
                         (egaf-market-ui--chip
                          "-3% 跌破" :id 'mkt-al-dn3 :st st :filled-idle t :height 22.0 :pad-x 7.5
                          :on-click (lambda (_e)
                                      (egaf-market-api-alert-add
                                       app psym "price_below"
                                       (string-to-number (format "%.2f" (* ppx 0.97)))
                                       pnm "跌破-3%" sync-fn 0))))
                       (egaf-market-ui--chip
                        "日涨 ≥ 5%" :id 'mkt-al-pct5 :st st :filled-idle t :height 22.0 :pad-x 7.5
                        :on-click (lambda (_e)
                                    (egaf-market-api-alert-add
                                     app psym "pct_above" 5.0 pnm "异动大涨" sync-fn 0)))
                       (egaf-market-ui--chip
                        "日跌 ≤ -5%" :id 'mkt-al-pctn5 :st st :filled-idle t :height 22.0 :pad-x 7.5
                        :on-click (lambda (_e)
                                    (egaf-market-api-alert-add
                                     app psym "pct_below" -5.0 pnm "异动急跌" sync-fn 0)))))
                   (egaf-hstack :width 'fill :gap 8.0 :wrap t :align 'center :justify 'between
                     (egaf-market-ui--control-group
                      "技术信号"
                      (list
                       (egaf-market-ui--chip
                        "MA5/20金叉" :id 'mkt-al-ma-gold :st st :filled-idle t :height 21.0 :pad-x 7.0
                        :on-click (lambda (_e)
                                    (egaf-market-api-alert-add
                                     app psym "ma_golden" 0 pnm "均线金叉" sync-fn cd-min)))
                       (egaf-market-ui--chip
                        "RSI超卖≤25" :id 'mkt-al-rsi-os :st st :filled-idle t :height 21.0 :pad-x 7.0
                        :on-click (lambda (_e)
                                    (egaf-market-api-alert-add
                                     app psym "rsi_oversold" 25 pnm "RSI超卖" sync-fn cd-min)))
                       (egaf-market-ui--chip
                        "放量2×突破" :id 'mkt-al-vol-brk :st st :filled-idle t :height 21.0 :pad-x 7.0
                        :on-click (lambda (_e)
                                    (egaf-market-api-alert-add
                                     app psym "vol_breakout" 2.0 pnm "放量突破" sync-fn cd-min)))
                       (egaf-market-ui--chip
                        "涨停炸板" :id 'mkt-al-lim-open :st st :filled-idle t :height 21.0 :pad-x 7.0
                        :on-click (lambda (_e)
                                    (egaf-market-api-alert-add
                                     app psym "limit_open" 0 pnm "开板预警" sync-fn cd-min)))
                       (egaf-market-ui--chip
                        "板块急拉≥1.8%" :id 'mkt-al-sector-surge :st st :filled-idle t :height 21.0 :pad-x 7.0
                        :tooltip "监控全市场行业与概念板块 5 分钟急拉 ≥ +1.8% 且主力净流入"
                        :on-click (lambda (_e)
                                    (egaf-market-api-alert-add
                                     app "MARKET" "sector_surge" 1.8
                                     "热门板块异动" "主力净流入共振"
                                     sync-fn (max 20 cd-min)))))
                      :st st :label-size 10.0 :label-gap 8.0 :item-gap 4.0 :wrap t)
                     (egaf-market-ui--control-group
                      "冷却"
                      (mapcar
                       (lambda (m)
                         (egaf-market-ui--chip
                          (if (= m 0) "单次" (format "%dm" m))
                          :id (intern (format "mkt-al-cd-%d" m)) :st st
                          :active (= cd-min m) :height 20.0 :pad-x 6.0 :font-size 9.5
                          :on-click (lambda (_e) (egaf-set papp :cooldown m))))
                       '(0 30 60))
                      :st st :label-size 10.0 :label-gap 7.5 :item-gap 3.0))
                   (egaf-hstack :width 'fill :gap 8.0 :align 'center
                     (egaf-ui-input :bind :custom-price :id 'mkt-alert-px-input
                                 :width 180.0 :height 26.0 :radius 4.5 :font-size 11.0 :padding '(0 9)
                                 :placeholder "输入目标触发价…")
                     (egaf-ui-button "+ 设突破预警 (≥)" :id 'mkt-al-add-above
                                  :variant 'primary :size 'xs
                                  :on-click (lambda (_e) (funcall add-custom "price_above")))
                     (egaf-ui-button "+ 设跌破预警 (≤)" :id 'mkt-al-add-below
                                  :variant 'secondary :size 'xs
                                  :on-click (lambda (_e) (funcall add-custom "price_below"))))
                   (let* ((sec-rule (cl-find-if (lambda (a)
                                                  (equal (plist-get a :kind) "sector_surge"))
                                                als))
                          (sec-on (and sec-rule (plist-get sec-rule :enabled)))
                          (sec-th (float (or (and sec-rule (plist-get sec-rule :threshold)) 1.8)))
                          (sec-bcode (and sec-rule (plist-get sec-rule :last_board_code)))
                          (sec-bname (and sec-rule (plist-get sec-rule :last_board_name)))
                          (auto-brk (egaf-get app :auto-breakout-push nil)))
                     (egaf-hstack :id 'mkt-al-global-monitors
                                  :width 'fill :padding '(6 9) :gap 10.0 :radius 5.0
                                  :wrap t :align 'center :justify 'between
                                  :bg (egaf-style-get st :surface)
                                  :border (list 1.0 (egaf-style-get st :border-subtle))
                       (egaf-hstack :gap 6.0 :wrap t :align 'center
                         (egaf-market-ui--chip
                          (if sec-on "✓ 热门板块急拉监控" "热门板块急拉监控")
                          :id 'mkt-al-sec-surge-toggle
                          :st st :active (not (null sec-on)) :filled-idle t :dot t
                          :height 22.0 :pad-x 8.0 :font-size 10.2
                          :tooltip "实时监测全市场行业板块 5 分钟快速拉升且主力净流入共振（客观数据提醒）"
                          :on-click
                          (lambda (_e)
                            (if sec-rule
                                (egaf-market-api-alert-toggle
                                 app (plist-get sec-rule :id) sync-fn)
                              (egaf-market-api-alert-add
                               app "MARKET" "sector_surge" 1.8
                               "热门板块异动" "主力净流入共振" sync-fn 20))))
                         (cl-loop
                          for thv in '(1.5 1.8 2.5)
                          collect
                          (let ((tv thv))
                            (egaf-market-ui--chip
                             (format "+%.1f%%" tv)
                             :id (intern (format "mkt-al-sec-th-%d" (round (* tv 10))))
                             :st st
                             :active (and sec-on (< (abs (- sec-th tv)) 0.05))
                             :height 20.0 :pad-x 5.5 :font-size 9.6
                             :on-click
                             (lambda (_e)
                               (when sec-rule
                                 (egaf-market-api-alert-delete
                                  app (plist-get sec-rule :id) nil))
                               (egaf-market-api-alert-add
                                app "MARKET" "sector_surge" tv
                                "热门板块异动" "主力净流入共振" sync-fn 20)))))
                         (when (and (stringp sec-bname) (not (string-empty-p sec-bname)))
                           (egaf-market-ui--chip
                            (format "↗ %s" sec-bname)
                            :id 'mkt-al-sec-jump
                            :st st :filled-idle t :height 20.0 :pad-x 6.5 :font-size 9.6
                            :on-click
                            (lambda (_e)
                              (when-let* ((p (egaf-popup-active)))
                                (egaf-popup-close p))
                              (egaf-set app :tab 'screener)
                              (egaf-market-api-load-screener
                               app (list :board_code sec-bcode :board_name sec-bname))))))
                       (egaf-market-ui--chip
                        (if auto-brk "✓ 底部突破 AI 自动复核推送" "底部突破 AI 自动复核推送")
                        :id 'mkt-al-auto-breakout-toggle
                        :st st :active (not (null auto-brk)) :filled-idle t :dot t
                        :height 22.0 :pad-x 8.5 :font-size 10.2
                        :tooltip "定时扫描本地形态库评分 ≥ 85 的底部放量突破标的，经客观量价与基本面复核后自动推送（每日同股去重）"
                        :on-click
                        (lambda (_e)
                          (egaf-update app :auto-breakout-push #'not)
                          (egaf-market-api-save-settings app))))))
                 ;; Active & Triggered Alerts List
                 (egaf-scroll :key 'mkt-alerts-scroll :id 'mkt-alerts-scroll :scroll-id 'mkt-alerts-scroll
                              :width 'fill :flex 1.0 :padding '(8 12)
                   (if (null als)
                       (egaf-box :width 'fill :height 180.0 :align 'center :justify 'center
                         (egaf-text "暂无预警规则 · 可上方一键创建价格/技术信号规则，或在 K 线图任意价位右键设预警"
                                    :size 11.5 :color (egaf-style-get st :text-muted)))
                     (egaf-vstack :width 'fill :gap 5.0
                       (cl-loop
                        for al in als
                        for idx from 0
                        collect
                        (let* ((aid (plist-get al :id))
                               (asym (plist-get al :symbol))
                               (anm (or (plist-get al :name) asym))
                               (akind (plist-get al :kind))
                               (en (plist-get al :enabled))
                               (trig (plist-get al :triggered))
                               (acd (or (plist-get al :cooldown_min) 0))
                               (tat (or (plist-get al :triggered_at) ""))
                               (up-k (member akind '("price_above" "pct_above" "ma_golden" "vol_breakout" "sector_surge")))
                               (cond-s (egaf-market-api--alert-rule-label al)))
                          (egaf-hstack :key (format "al-row-%d-%s" idx aid)
                                       :width 'fill :height 34.0 :padding '(0 10) :gap 8.0 :radius 4.0
                                       :align 'center
                                       :bg (if trig
                                               (egaf-color-alpha (egaf-style-get st :warning) 0.12)
                                             (egaf-style-get st :surface-2))
                                       :border (list 1.0 (if trig
                                                             (egaf-color-alpha (egaf-style-get st :warning) 0.45)
                                                           (egaf-style-get st :border-subtle)))
                            (egaf-hstack :width 138.0 :gap 5.0 :align 'center :cursor 'hand
                                         :on-click (lambda (_e)
                                                     (when-let* ((p (egaf-popup-active)))
                                                       (egaf-popup-close p))
                                                     (cond
                                                      ((and (equal asym "MARKET")
                                                            (or (plist-get al :last_board_code)
                                                                (plist-get al :last_board_name)))
                                                       (egaf-set app :tab 'screener)
                                                       (egaf-market-api-load-screener
                                                        app (list :board_code (plist-get al :last_board_code)
                                                                  :board_name (plist-get al :last_board_name))))
                                                      ((equal asym "MARKET")
                                                       (egaf-market-ui-switch-tab app 'boards))
                                                      (t
                                                       (egaf-set app :tab 'terminal)
                                                       (egaf-market-api-select-symbol app asym))))
                              (egaf-text anm :size 11.5 :weight 'bold
                                         :color (egaf-style-get st :text) :ellipsis t)
                              (egaf-text (egaf-market-ui--short-code asym) :size 9.5 :font nfont
                                         :color (egaf-style-get st :text-muted)))
                            (egaf-text cond-s :width 144.0 :size 10.5 :font nfont :weight 'bold
                                       :color (if up-k up-col dn-col) :ellipsis t)
                            (egaf-text (cond (trig (format "⚡ 已触发 %s" tat))
                                             ((and en (> acd 0)) (format "监控中 (%dm冷却)" acd))
                                             (en "监控中")
                                             (t "已暂停"))
                                       :flex 1.0 :size 10.0
                                       :color (cond (trig (egaf-style-get st :warning))
                                                    (en (egaf-style-get st :accent))
                                                    (t (egaf-style-get st :text-muted)))
                                       :ellipsis t)
                            (egaf-market-ui--chip
                             (if (and en (not trig)) "暂停" "启用")
                             :id (intern (format "mkt-al-tog-%d" idx))
                             :st st :filled-idle t :height 21.0 :pad-x 7.0 :font-size 10.0
                             :on-click (lambda (_e)
                                         (egaf-market-api-alert-toggle app aid sync-fn)))
                            (egaf-market-ui--chip
                             "删除"
                             :id (intern (format "mkt-al-del-%d" idx))
                             :st st :filled-idle t :height 21.0 :pad-x 7.0 :font-size 10.0
                             :on-click (lambda (_e)
                                         (egaf-market-api-alert-delete app aid sync-fn)))))))))
                 ;; Footer
                 (egaf-hstack :width 'fill :height 34.0 :padding '(0 14) :justify 'between :align 'center
                              :bg (egaf-style-get st :surface-chrome)
                              :border-top (list 1.0 (egaf-style-get st :border))
                   (egaf-text "后台自动批量巡检所有规则，可在「设置」开关提示音、macOS 通知与 Telegram 推送"
                              :size 10.0 :color (egaf-style-get st :text-muted))
                   (egaf-ui-button "清理已触发" :id 'mkt-al-clear-trig :variant 'ghost :size 'xs
                                :on-click (lambda (_e)
                                            (egaf-market-api-alerts-clear-triggered app sync-fn))))))))))))
        (when-let* ((papp (and pop (egaf-popup-app pop))))
          (egaf-market-api-alert-history-load
           app (lambda (its)
                 (when (egaf-live-p papp)
                   (egaf-set papp :history its)))))
        pop))))


(defun egaf-market-ui-open-notes (app &optional target-symbol date-anchor)
  "Open centered EGAF GPU Research Memo & K-Line Timeline Modal on APP.
Optional TARGET-SYMBOL and DATE-ANCHOR pre-select the security and candle date."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (sym (or target-symbol
                    (egaf-untracked (egaf-get app :selected-symbol))
                    "sh601899"))
           (kl (egaf-untracked (egaf-get app :kline)))
           (q (or (and (equal sym (plist-get kl :symbol)) (plist-get kl :quote))
                  (cl-find sym (egaf-untracked (egaf-get app :watchlist))
                           :test #'equal :key (lambda (r) (plist-get r :symbol)))))
           (nm (or (plist-get q :name) sym))
           (cur-px (plist-get q :last))
           (cur-pct (plist-get q :change_pct))
           (init-date (if (and (stringp date-anchor)
                               (string-match-p "\\`20[0-9][0-9]-[01][0-9]-[0-3][0-9]" date-anchor))
                          (substring date-anchor 0 10)
                        (or (plist-get (car (last (plist-get kl :bars))) :day)
                            (format-time-string "%Y-%m-%d"))))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame)))
           (pop
            (egaf-popup-open
             :name 'egaf-market-notes
             :scrim-app app
             :parent-frame (egaf-market-ui--gui-parent-frame app)
             :anchor-window src-win
             :palette pal
             :aesthetic 'modern
             :style-overrides ovr
             :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
             :placement 'center
             :width 640
             :height 472
             :input-id 'mkt-note-input
             :state (list :symbol sym :name nm :date init-date
                          :tag "建仓逻辑" :draft "" :items nil :loading t)
             :keymap
             (lambda (_papp popup)
               (let ((km (make-sparse-keymap)))
                 (dolist (k '("<escape>" "C-g"))
                   (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
                 km))
             :render
       (lambda (papp st _vw _vh)
         (let* ((pnm (egaf-get papp :name nm))
                (pdt (egaf-get papp :date init-date))
                (ptag (egaf-get papp :tag "建仓逻辑"))
                (items (egaf-get papp :items))
                (loading (egaf-get papp :loading))
                (nfont (egaf-market-ui--num-font st))
                (up-col (egaf-market-ui--up-color app st))
                (dn-col (egaf-market-ui--down-color app st))
                (save-fn
                 (lambda ()
                   (let ((txt (string-trim (or (egaf-untracked (egaf-get papp :draft)) ""))))
                     (if (string-empty-p txt)
                         (egaf-ui-notify app "请先输入备忘内容"
                                      :variant 'warning :placement 'top-center)
                       (egaf-market-api-note-save
                        app sym pdt ptag txt cur-px cur-pct
                        (lambda (next-items)
                          (when (egaf-live-p papp)
                            (egaf-batch
                              (egaf-set papp :draft "")
                              (egaf-set papp :items next-items))))))))))
           (egaf-vstack :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             (egaf-hstack :width 'fill :height 40.0 :padding '(0 14) :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-text (format "盘面随手记 · %s" pnm) :size 13.0 :weight 'bold
                            :color (egaf-style-get st :text))
                 (egaf-text (egaf-market-ui--short-code sym) :size 10.5 :font nfont
                            :color (egaf-style-get st :text-muted))
                 (egaf-market-ui--meta-sep st 11.0)
                 (egaf-market-ui--meta-label (format "锚点 %s" pdt) :variant 'accent :size 10.5 :font nfont :style st))
               (egaf-ui-button "关闭 ESC" :id 'mkt-note-close :variant 'ghost :size 'xs
                            :on-click (lambda (_e)
                                        (when-let* ((pop (egaf-popup-active)))
                                          (egaf-popup-close pop)))))
             (egaf-vstack :width 'fill :padding '(10 14) :gap 8.0
                          :bg (egaf-style-get st :bg-subtle)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :width 'fill :justify 'between :align 'center :gap 6.0 :wrap t
                 (egaf-market-ui--control-group
                  "分类"
                  (mapcar
                   (lambda (tg)
                     (egaf-market-ui--chip
                      tg :id (intern (format "mkt-nt-tag-%s" tg))
                      :st st :active (equal ptag tg)
                      :height 21.0 :pad-x 8.0 :font-size 10.0
                      :on-click (lambda (_e) (egaf-set papp :tag tg))))
                   '("建仓逻辑" "业绩催化" "技术突破" "风险跟踪"))
                  :st st :label-size 10.0 :label-gap 8.0 :item-gap 3.5)
                 (when (numberp cur-px)
                   (egaf-text (format "快照价 %s (%s)"
                                      (egaf-market-ui--fmt-price cur-px)
                                      (egaf-market-ui--fmt-pct cur-pct))
                              :size 10.5 :font nfont
                              :color (egaf-market-ui--delta-color app st cur-pct))))
               (egaf-ui-textarea :bind :draft :id 'mkt-note-input
                              :width 'fill :height 64.0
                              :placeholder "记录当前盘面逻辑、关键支撑阻力或复盘要点 (自动在对应 K 线标注金色时间锚点)…")
               (egaf-hstack :width 'fill :justify 'between :align 'center
                 (egaf-text "保存后自动落盘本地 notes.json 并联动 K 线时间轴"
                            :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-ui-button "保存盘面备忘" :id 'mkt-note-save :variant 'primary :size 'xs
                              :on-click (lambda (_e) (funcall save-fn)))))
             (egaf-scroll :key 'mkt-notes-scroll :id 'mkt-notes-scroll :scroll-id 'mkt-notes-scroll
                          :width 'fill :flex 1.0 :padding '(10 14)
               (if (null items)
                   (egaf-box :width 'fill :height 170.0 :align 'center :justify 'center
                     (egaf-text (if loading "正在读取历史备忘…"
                                  "暂无盘面备忘 · 可在上方直接记录，或在任意 K 线右键定点复盘")
                                :size 11.5 :color (egaf-style-get st :text-muted)))
                 (egaf-vstack :width 'fill :gap 7.0
                   (cl-loop
                    for it in items for idx from 0 collect
                    (let ((nid (plist-get it :id))
                          (ndt (or (plist-get it :date) ""))
                          (ntg (or (plist-get it :tag) "备忘"))
                          (npx (plist-get it :price))
                          (npct (plist-get it :change_pct))
                          (ntxt (or (plist-get it :text) "")))
                      (egaf-vstack :key (format "nt-%s" nid)
                                   :width 'fill :padding '(8 10) :gap 5.0 :radius 5.0
                                   :bg (egaf-style-get st :surface-2)
                                   :border (list 1.0 (egaf-style-get st :border-subtle))
                        (egaf-hstack :width 'fill :justify 'between :align 'center
                          (egaf-hstack :gap 6.0 :align 'center
                            (egaf-text ndt :size 11.0 :font nfont :weight 'bold
                                       :color (if (egaf-style-get st :dark) "#fbbf24" "#d97706"))
                            (egaf-market-ui--meta-sep st 10.0)
                            (egaf-market-ui--meta-label ntg :variant 'muted :size 10.0 :style st)
                            (when (numberp npx)
                              (egaf-text (format "%s (%s)"
                                                 (egaf-market-ui--fmt-price npx)
                                                 (egaf-market-ui--fmt-pct npct))
                                         :size 10.0 :font nfont
                                         :color (if (and (numberp npct) (< npct 0)) dn-col up-col))))
                          (egaf-market-ui--chip
                           "删除" :id (intern (format "mkt-note-del-%d" idx))
                           :st st :height 19.0 :pad-x 7.0 :font-size 9.5
                           :on-click (lambda (_e)
                                       (egaf-market-api-note-delete
                                        app sym nid
                                        (lambda (nxt)
                                          (when (egaf-live-p papp)
                                            (egaf-set papp :items nxt)))))))
                        (egaf-text ntxt :size 11.5 :color (egaf-style-get st :text) :wrap t)))))))))))))
      (when-let* ((papp (and pop (egaf-popup-app pop))))
        (egaf-market-api-notes-load
         app sym
         (lambda (items)
           (when (egaf-live-p papp)
             (egaf-batch
               (egaf-set papp :items items)
               (egaf-set papp :loading nil))))))
      pop)))

(defun egaf-market-ui-open-announcement-modal (app title date column url body &optional art-code)
  "Open centered EGAF GPU Reader Modal for announcement TITLE on APP.
Displays DATE, COLUMN, optional original URL, BODY text, and optional ART-CODE."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame)))
           (clean-body (string-trim (or body "")))
           (paras (if (string-empty-p clean-body)
                      '("该公告为 PDF 原文或外部资讯链接，点击右上角「打开原文 / PDF」即可直接阅览。")
                    (split-string clean-body "\n+" t "[ \t\r]+"))))
      (egaf-popup-open
       :name 'egaf-market-announcement
       :scrim-app app
       :parent-frame (egaf-market-ui--gui-parent-frame app)
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :placement 'center
       :width 720
       :height 500
       :state (list :title title)
       :keymap
       (lambda (_papp popup)
         (let ((km (make-sparse-keymap)))
           (dolist (k '("<escape>" "C-g" "q"))
             (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
           km))
       :render
       (lambda (_papp st _vw _vh)
         (egaf-vstack :width 'fill :height 'fill
                      :bg (egaf-style-get st :surface)
                      :border (list 1.0 (egaf-style-get st :border-strong))
                      :radius 8.0 :overflow 'hidden
           (egaf-hstack :width 'fill :min-height 44.0 :padding '(8 16) :gap 10.0
                        :justify 'between :align 'center
                        :bg (egaf-style-get st :surface-chrome)
                        :border-bottom (list 1.0 (egaf-style-get st :border))
             (egaf-hstack :gap 8.0 :align 'center
               (egaf-market-ui--meta-label (or column "公司公告") :variant 'accent :size 11.0 :weight 'bold :style st)
               (egaf-market-ui--meta-sep st 11.0)
               (egaf-text (or date "") :size 11.0 :font (egaf-market-ui--num-font st)
                          :color (egaf-style-get st :text-muted)))
             (egaf-hstack :gap 6.0 :align 'center
               (egaf-ui-button "AI 解读公告" :id 'mkt-ann-ai-btn
                            :variant 'primary :size 'xs
                            :on-click (lambda (_e)
                                        (when-let* ((pop (egaf-popup-active)))
                                          (egaf-popup-close pop))
                                        (egaf-market-api-ai-analyze
                                         app :scope "announcement"
                                         :art-code art-code
                                         :ann-title title
                                         :ann-date date
                                         :ann-body clean-body
                                         :tier "fast" :open-panel t :force t)))
               (when (and (stringp url) (not (string-empty-p url)))
                 (egaf-ui-button "打开原文 / PDF ↗" :id 'mkt-ann-open-url
                              :variant 'secondary :size 'xs
                              :on-click (lambda (_e)
                                          (if (fboundp 'egfx-browser)
                                              (funcall 'egfx-browser url)
                                            (browse-url url)))))
               (egaf-ui-button "关闭 ESC" :id 'mkt-ann-close :variant 'ghost :size 'xs
                            :on-click (lambda (_e)
                                        (when-let* ((pop (egaf-popup-active)))
                                          (egaf-popup-close pop))))))
           (egaf-scroll :key 'mkt-ann-scroll :id 'mkt-ann-scroll :scroll-id 'mkt-ann-scroll
                        :width 'fill :flex 1.0 :padding '(14 18) :show-scrollbar t
             (egaf-vstack :width 'fill :gap 10.0
               (egaf-text (or title "公司公告") :size 15.0 :weight 'bold
                          :color (egaf-style-get st :text) :wrap t)
               (egaf-divider)
               (mapcar
                (lambda (p)
                  (egaf-text p :size 12.0 :color (egaf-style-get st :text-secondary) :wrap t))
                paras)))))))))

(defun egaf-market-ui-open-real-holding-editor (app &optional row)
  "Open centered EGAF GPU Real Holding Entry/Edit Modal on APP.
Optional ROW pre-fills symbol, share quantity, average cost, and notes."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame)))
           (def-sym (or (plist-get row :symbol)
                        (egaf-untracked (egaf-get app :selected-symbol))
                        "sh601899"))
           (def-qty (if (plist-get row :qty) (format "%g" (plist-get row :qty)) "1000"))
           (def-cost (cond ((plist-get row :cost) (format "%g" (plist-get row :cost)))
                           ((plist-get (plist-get (egaf-untracked (egaf-get app :kline)) :quote) :last)
                            (format "%g" (plist-get (plist-get (egaf-untracked (egaf-get app :kline)) :quote) :last)))
                           (t "10.00")))
           (def-note (or (plist-get row :note) "")))
      (egaf-popup-open
       :name 'egaf-market-real-holding-modal
       :scrim-app app
       :parent-frame (egaf-market-ui--gui-parent-frame app)
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :placement 'center
       :width 500
       :height 336
       :input-id 'mkt-rh-sym-input
       :state (list :symbol def-sym :qty def-qty :cost def-cost :note def-note)
       :keymap
       (lambda (_papp popup)
         (let ((km (make-sparse-keymap)))
           (dolist (k '("<escape>" "C-g"))
             (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
           km))
       :render
       (lambda (papp st _vw _vh)
         (let ((submit-fn
                (lambda ()
                  (let* ((s (string-trim (or (egaf-untracked (egaf-get papp :symbol)) "")))
                         (q (string-to-number (or (egaf-untracked (egaf-get papp :qty)) "0")))
                         (c (string-to-number (or (egaf-untracked (egaf-get papp :cost)) "0")))
                         (nt (string-trim (or (egaf-untracked (egaf-get papp :note)) ""))))
                    (if (or (string-empty-p s) (<= q 0))
                        (egaf-ui-notify app "请填写有效的股票代码与大于 0 的持仓数量"
                                     :variant 'warning :placement 'top-center)
                      (egaf-market-api-real-holding-upsert
                       app s q c nt
                       (lambda (_d)
                         (when-let* ((pop (egaf-popup-active)))
                           (egaf-popup-close pop)))))))))
           (egaf-vstack :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             (egaf-hstack :width 'fill :height 40.0 :padding '(0 14) :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-text (if row "修改实盘持仓成本与股数" "录入真实券商持仓")
                          :size 13.0 :weight 'bold :color (egaf-style-get st :text))
               (egaf-ui-button "关闭 ESC" :id 'mkt-rh-close :variant 'ghost :size 'xs
                            :on-click (lambda (_e)
                                        (when-let* ((pop (egaf-popup-active)))
                                          (egaf-popup-close pop)))))
             (egaf-vstack :width 'fill :flex 1.0 :padding '(14 16) :gap 11.0
               (egaf-hstack :width 'fill :gap 10.0 :align 'center
                 (egaf-text "标的代码 / 名称" :width 108.0 :size 11.5
                            :color (egaf-style-get st :text-secondary))
                 (egaf-ui-input :bind :symbol :id 'mkt-rh-sym-input :flex 1.0
                             :placeholder "如 601899 / 00700 / NVDA / 茅台"))
               (egaf-hstack :width 'fill :gap 10.0 :align 'center
                 (egaf-text "持仓数量 (股/份)" :width 108.0 :size 11.5
                            :color (egaf-style-get st :text-secondary))
                 (egaf-ui-input :bind :qty :id 'mkt-rh-qty-input :flex 1.0
                             :placeholder "如 1000"))
               (egaf-hstack :width 'fill :gap 10.0 :align 'center
                 (egaf-text "买入成本均价" :width 108.0 :size 11.5
                            :color (egaf-style-get st :text-secondary))
                 (egaf-ui-input :bind :cost :id 'mkt-rh-cost-input :flex 1.0
                             :placeholder "原币种均价 (A股¥ / 港股HK$ / 美股$)"))
               (egaf-hstack :width 'fill :gap 10.0 :align 'center
                 (egaf-text "策略 / 账户备注" :width 108.0 :size 11.5
                            :color (egaf-style-get st :text-secondary))
                 (egaf-ui-input :bind :note :id 'mkt-rh-note-input :flex 1.0
                             :placeholder "选填，如 招商主账户 / 长线红利底仓"))
               (egaf-spacer)
               (egaf-hstack :width 'fill :justify 'between :align 'center
                 (egaf-text "同步写入 SQLite 流水账本并自动折算港美汇率"
                            :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-ui-button "保存实盘持仓" :id 'mkt-rh-save :variant 'primary :size 'sm
                              :on-click (lambda (_e) (funcall submit-fn))))))))))))

(defun egaf-market-ui-open-real-txn-editor (app &optional preset-symbol)
  "Open centered EGAF GPU Real Portfolio Transaction Entry Modal on APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (def-sym (or preset-symbol (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame))))
      (egaf-popup-open
       :name 'egaf-market-real-txn
       :scrim-app app
       :parent-frame (egaf-market-ui--gui-parent-frame app)
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :placement 'center
       :width 520
       :height 404
       :input-id 'mkt-rtxn-sym-input
       :state (list :action "buy"
                    :date (format-time-string "%Y-%m-%d")
                    :symbol def-sym
                    :qty "100"
                    :price ""
                    :fee "5"
                    :split_ratio "1.0"
                    :note "")
       :keymap
       (lambda (_papp popup)
         (let ((km (make-sparse-keymap)))
           (dolist (k '("<escape>" "C-g"))
             (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
           km))
       :render
       (lambda (papp st _vw _vh)
         (let* ((act (egaf-get papp :action "buy"))
                (cash-only (member act '("deposit" "withdraw")))
                (split-p (equal act "split"))
                (div-p (equal act "dividend"))
                (submit-fn
                 (lambda ()
                   (let* ((sym (string-trim (or (egaf-untracked (egaf-get papp :symbol)) "")))
                          (dt (string-trim (or (egaf-untracked (egaf-get papp :date)) "")))
                          (qty (string-to-number (or (egaf-untracked (egaf-get papp :qty)) "0")))
                          (px (string-to-number (or (egaf-untracked (egaf-get papp :price)) "0")))
                          (fee (string-to-number (or (egaf-untracked (egaf-get papp :fee)) "0")))
                          (sr (string-to-number (or (egaf-untracked (egaf-get papp :split_ratio)) "1")))
                          (nt (string-trim (or (egaf-untracked (egaf-get papp :note)) ""))))
                     (cond
                      ((and (not cash-only) (string-empty-p sym))
                       (egaf-ui-notify app "请填写标的代码或名称" :variant 'warning :placement 'top-center))
                      ((and (member act '("buy" "sell" "init")) (<= qty 0))
                       (egaf-ui-notify app "交易数量必须大于 0" :variant 'warning :placement 'top-center))
                      (t
                       (egaf-market-api-real-txn-add
                        app (list :action act :date dt :symbol sym
                                  :qty qty :price px :fee fee
                                  :cash_delta (if (or cash-only div-p) px 0)
                                  :split_ratio (if (> sr 0) sr 1.0)
                                  :note nt)
                        (lambda (_snap)
                          (when-let* ((pop (egaf-popup-active)))
                            (egaf-popup-close pop))))))))))
           (egaf-vstack :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             (egaf-hstack :width 'fill :height 40.0 :padding '(0 14) :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-text "记一笔实盘交割流水" :size 13.0 :weight 'bold :color (egaf-style-get st :text))
               (egaf-ui-button "关闭 ESC" :id 'mkt-rtxn-close :variant 'ghost :size 'xs
                            :on-click (lambda (_e)
                                        (when-let* ((pop (egaf-popup-active)))
                                          (egaf-popup-close pop)))))
             (egaf-vstack :width 'fill :flex 1.0 :padding '(12 16) :gap 9.0
               (egaf-hstack :width 'fill :gap 5.0 :wrap t :align 'center
                 (cl-loop for pair in '(("buy" . "买入") ("sell" . "卖出") ("init" . "期初")
                                        ("dividend" . "分红") ("split" . "拆送股")
                                        ("deposit" . "入金") ("withdraw" . "出金"))
                          collect
                          (let ((k (car pair)) (lbl (cdr pair)))
                            (egaf-market-ui--chip
                             lbl :id (intern (format "mkt-rtxn-act-%s" k)) :st st
                             :active (equal act k) :filled-idle t
                             :height 23.0 :pad-x 9.0 :font-size 10.5
                             :on-click (lambda (_e) (egaf-set papp :action k))))))
               (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 8.0 :width 'fill
                 (egaf-ui-input :label "发生日期" :bind :date :id 'mkt-rtxn-date-input :placeholder "YYYY-MM-DD")
                 (if cash-only
                     (egaf-ui-input :label "转入/转出金额 (¥)" :bind :price :id 'mkt-rtxn-cash-input :placeholder "如 50000")
                   (egaf-ui-input :label "标的代码/名称" :bind :symbol :id 'mkt-rtxn-sym-input :placeholder "600519 / 00700 / NVDA")))
               (unless cash-only
                 (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 8.0 :width 'fill
                   (if split-p
                       (egaf-ui-input :label "拆送股比例 (如 10送5 填 1.5)" :bind :split_ratio :id 'mkt-rtxn-sr-input)
                     (egaf-ui-input :label (if div-p "分红总金额 (原币种)" "成交数量 (股)")
                                    :bind (if div-p :price :qty) :id 'mkt-rtxn-qty-input))
                   (if (or split-p div-p)
                       (egaf-ui-input :label "税费 / 扣税" :bind :fee :id 'mkt-rtxn-fee-input :placeholder "0")
                     (egaf-ui-input :label "成交均价 (原币种)" :bind :price :id 'mkt-rtxn-px-input :placeholder "如 17.86"))))
               (unless (or cash-only split-p div-p)
                 (egaf-ui-input :label "佣金与税费" :bind :fee :id 'mkt-rtxn-fee2-input :placeholder "5"))
               (egaf-ui-input :label "交割备注" :bind :note :id 'mkt-rtxn-note-input :placeholder "选填，如 招商证券 / 网格加仓")
               (egaf-spacer)
               (egaf-hstack :width 'fill :justify 'between :align 'center
                 (egaf-text "自动摊薄持仓成本、累计已实现盈亏并更新每日净值曲线"
                            :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-ui-button "确认记账" :id 'mkt-rtxn-save :variant 'primary :size 'sm
                              :on-click (lambda (_e) (funcall submit-fn))))))))))))

(defun egaf-market-ui-open-real-csv-modal (app)
  "Open centered EGAF GPU Broker CSV Import Preview & Export Modal on APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame))))
      (egaf-popup-open
       :name 'egaf-market-real-csv
       :scrim-app app
       :parent-frame (egaf-market-ui--gui-parent-frame app)
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :placement 'center
       :width 680
       :height 488
       :input-id 'mkt-csv-input
       :state (list :csv-text "date,symbol,action,qty,price,fee,note\n"
                    :file-path ""
                    :preview nil
                    :busy nil)
       :keymap
       (lambda (_papp popup)
         (let ((km (make-sparse-keymap)))
           (dolist (k '("<escape>" "C-g"))
             (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
           km))
       :render
       (lambda (papp st _vw _vh)
         (let* ((fpath (or (egaf-get papp :file-path) ""))
                (prev (egaf-get papp :preview))
                (busy (egaf-get papp :busy))
                (nfont (egaf-market-ui--num-font st))
                (do-preview
                 (lambda (&optional override-path)
                   (let ((txt (or (egaf-untracked (egaf-get papp :csv-text)) ""))
                         (fp (or override-path (egaf-untracked (egaf-get papp :file-path)) "")))
                     (egaf-set papp :busy t)
                     (egaf-market-api-real-csv-preview
                      app txt fp
                      (lambda (ok data err)
                        (when (egaf-live-p papp)
                          (egaf-batch
                            (egaf-set papp :busy nil)
                            (when ok (egaf-set papp :preview data)))
                          (unless ok
                            (egaf-ui-notify app (format "CSV 解析失败: %s" err)
                                            :variant 'warning :placement 'top-center)))))))))
           (egaf-vstack :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             (egaf-hstack :width 'fill :height 40.0 :padding '(0 14) :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-text "券商交割单 CSV 批量导入 / 导出" :size 13.0 :weight 'bold
                            :color (egaf-style-get st :text))
                 (egaf-market-ui--meta-sep st 11.0)
                 (egaf-market-ui--meta-label "自动去重" :variant 'accent :size 10.5 :style st))
               (egaf-ui-button "关闭 ESC" :id 'mkt-csv-close :variant 'ghost :size 'xs
                            :on-click (lambda (_e)
                                        (when-let* ((pop (egaf-popup-active)))
                                          (egaf-popup-close pop)))))
             (egaf-vstack :width 'fill :flex 1.0 :padding '(10 14) :gap 8.0
               (egaf-hstack :width 'fill :gap 8.0 :align 'center :justify 'between :wrap t
                 (egaf-text "兼容华泰 / 东财 / 富途 / 雪球及标准 CSV (日期,代码,操作,数量,价格,费用,备注)"
                            :size 10.5 :color (egaf-style-get st :text-secondary))
                 (egaf-hstack :gap 6.0 :align 'center
                   (egaf-ui-button "选本地 CSV 文件…" :id 'mkt-csv-pick :variant 'secondary :size 'xs
                                :on-click
                                (lambda (_e)
                                  (egaf-call-with-minibuffer
                                   app
                                   (lambda ()
                                     (let ((f (ignore-errors (read-file-name "选择券商交割单 CSV: " nil nil t))))
                                       (when (and (stringp f) (file-readable-p f) (egaf-live-p papp))
                                         (egaf-set papp :file-path (expand-file-name f))
                                         (funcall do-preview (expand-file-name f))))))))
                   (egaf-ui-button "导出账本 CSV…" :id 'mkt-csv-export :variant 'ghost :size 'xs
                                :on-click
                                (lambda (_e)
                                  (egaf-call-with-minibuffer
                                   app
                                   (lambda ()
                                     (let ((f (ignore-errors
                                                (read-file-name "导出实盘交割流水至 CSV: "
                                                                (egaf-market-api--state-dir) nil nil
                                                                (format "real-portfolio-%s.csv"
                                                                        (format-time-string "%Y%m%d"))))))
                                       (when (and (stringp f) (not (string-empty-p f)))
                                         (egaf-market-api-real-csv-export app (expand-file-name f))))))))))
               (when (not (string-empty-p fpath))
                 (egaf-hstack :width 'fill :gap 8.0 :align 'center
                   (egaf-market-ui--meta-label (format "已选文件: %s" (abbreviate-file-name fpath)) :variant 'info :size 10.5 :font nfont :ellipsis t :style st)
                   (egaf-ui-button "清除文件" :id 'mkt-csv-clear-file :variant 'ghost :size 'xs
                                :on-click (lambda (_e) (egaf-set papp :file-path "")))))
               (egaf-ui-textarea :bind :csv-text :id 'mkt-csv-input
                                 :width 'fill :height 96.0
                                 :placeholder "直接粘贴 CSV 文本，或点击上方「选本地 CSV 文件…」")
               (egaf-hstack :width 'fill :justify 'between :align 'center
                 (if prev
                     (egaf-hstack :gap 10.0 :align 'center
                       (egaf-market-ui--meta-label (format "可导入 %d" (or (plist-get prev :valid_count) 0)) :variant 'success :size 10.5 :font nfont :weight 'medium :style st)
                       (egaf-market-ui--meta-label (format "重复跳过 %d" (or (plist-get prev :dup_count) 0)) :variant 'muted :size 10.5 :font nfont :style st)
                       (when (> (or (plist-get prev :error_count) 0) 0)
                         (egaf-market-ui--meta-label (format "异常 %d" (plist-get prev :error_count)) :variant 'danger :size 10.5 :font nfont :weight 'medium :style st)))
                   (egaf-text "点击「解析预览」校验字段、自动识别代码与去重状态"
                              :size 10.5 :color (egaf-style-get st :text-muted)))
                 (egaf-hstack :gap 6.0 :align 'center
                   (egaf-ui-button (if busy "解析中…" "解析预览") :id 'mkt-csv-preview-btn
                                :variant 'secondary :size 'xs :disabled busy
                                :on-click (lambda (_e) (funcall do-preview)))
                   (egaf-ui-button "确认导入流水" :id 'mkt-csv-commit-btn
                                :variant 'primary :size 'xs
                                :disabled (or busy (<= (or (plist-get prev :valid_count) 0) 0))
                                :on-click
                                (lambda (_e)
                                  (egaf-market-api-real-csv-import
                                   app (egaf-untracked (egaf-get papp :csv-text))
                                   (egaf-untracked (egaf-get papp :file-path))
                                   (lambda (_res)
                                     (when-let* ((pop (egaf-popup-active)))
                                       (egaf-popup-close pop))))))))
               (egaf-scroll :key 'mkt-csv-prev-scroll :id 'mkt-csv-prev-scroll :scroll-id 'mkt-csv-prev-scroll
                            :width 'fill :flex 1.0
                            :bg (egaf-style-get st :bg-subtle) :radius 4.0
                            :border (list 1.0 (egaf-style-get st :border-subtle))
                 (let ((rows (plist-get prev :rows)))
                   (if (null rows)
                       (egaf-box :width 'fill :height 120.0 :align 'center :justify 'center
                         (egaf-text "预览区将显示每一笔流水的解析标的、操作、金额与幂等去重状态"
                                    :size 11.0 :color (egaf-style-get st :text-muted)))
                     (egaf-vstack :width 'fill :padding '(6 8) :gap 4.0
                       (cl-loop for r in (seq-take rows 40) for ri from 0 collect
                                (let ((stt (plist-get r :status)))
                                  (egaf-hstack :key (format "csv-r-%d" ri) :width 'fill :height 24.0
                                               :padding '(0 8) :gap 8.0 :radius 3.0 :align 'center
                                               :bg (egaf-style-get st :surface)
                                    (egaf-text (or (plist-get r :date) "") :width 76.0 :size 10.0 :font nfont
                                               :color (egaf-style-get st :text-muted))
                                    (egaf-text (or (plist-get r :symbol) "") :width 88.0 :size 10.5 :font nfont :weight 'bold
                                               :color (egaf-style-get st :text))
                                    (egaf-text (or (plist-get r :action) "") :width 48.0 :size 10.0 :font nfont
                                               :color (egaf-style-get st :accent))
                                    (egaf-text (format "%g @ %g" (or (plist-get r :qty) 0) (or (plist-get r :price) 0))
                                               :flex 1.0 :size 10.0 :font nfont :color (egaf-style-get st :text-secondary))
                                    (egaf-market-ui--meta-label (pcase stt ("valid" "可导入") ("duplicate" "重复") (_ (or (plist-get r :error) "异常")))
                                                                :variant (pcase stt ("valid" 'success) ("duplicate" 'muted) (_ 'danger))
                                                                :size 10.0 :weight 'medium :style st))))))))))))))))

(defun egaf-market-ui-open-env-check (app)
  "Open centered EGAF GPU Runtime & Data-Source Latency Diagnostics Modal on APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (init-ninfo (egaf-market-api-node-info t))
           (cv-info (and (egaf-canvas-of app) (egfx-live-p (egaf-canvas-of app))
                         (egfx-canvas-info (egaf-canvas-of app))))
           (gpu-b (or (plist-get cv-info :backend) egfx-default-backend 'native-gpu))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame)))
           (run-probe
            (lambda (papp)
              (let ((fresh (egaf-market-api-node-info t)))
                (when (egaf-live-p papp)
                  (egaf-set papp :ninfo fresh))
                (if (and (not mock-p) (not (plist-get fresh :ok)))
                    (when (egaf-live-p papp)
                      (egaf-set papp :probing nil))
                  (when (egaf-live-p papp)
                    (egaf-set papp :probing t))
                  (egaf-market-api-health-check
                   app (lambda (ok data _err)
                         (when (egaf-live-p papp)
                           (egaf-batch
                             (egaf-set papp :probing nil)
                             (when ok (egaf-set papp :report data))))))))))
           (pop
            (egaf-popup-open
             :name 'egaf-market-env-check
             :scrim-app app
             :parent-frame (egaf-market-ui--gui-parent-frame app)
             :anchor-window src-win
             :palette pal
             :aesthetic 'modern
             :style-overrides ovr
             :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
             :placement 'center
             :width 600
             :height 412
             :state (list :probing t :report nil :ninfo init-ninfo
                          :install-state (egaf-nodejs-install-state))
             :keymap
             (lambda (_papp popup)
               (let ((km (make-sparse-keymap)))
                 (dolist (k '("<escape>" "C-g" "q"))
                   (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
                 km))
             :render
       (lambda (papp st _vw _vh)
         (let* ((probing (egaf-get papp :probing))
                (rep (egaf-get papp :report))
                (ninfo (egaf-get papp :ninfo init-ninfo))
                (istate (egaf-get papp :install-state (egaf-nodejs-install-state)))
                (inst-busy (plist-get istate :busy))
                (nfont (egaf-market-ui--num-font st))
                (node-ok (or mock-p (plist-get ninfo :ok)))
                (nsrc (plist-get ninfo :source))
                (srcs (plist-get rep :sources)))
           (egaf-vstack :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             (egaf-hstack :width 'fill :height 40.0 :padding '(0 14) :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-text "运行环境与多源行情通道体检" :size 13.0 :weight 'bold
                            :color (egaf-style-get st :text))
                 (egaf-market-ui--meta-sep st 11.0)
                 (egaf-market-ui--meta-label (cond (node-ok "环境就绪")
                                                   (inst-busy "安装中…")
                                                   (t "需 Node 18+"))
                                             :variant (cond (node-ok 'success)
                                                            (inst-busy 'info)
                                                            (t 'danger))
                                             :size 10.5 :weight 'medium :style st))
               (egaf-hstack :gap 6.0 :align 'center
                 (egaf-ui-button (if probing "测速中…" "重新检测")
                              :id 'mkt-env-reprobe :variant 'secondary :size 'xs
                              :disabled inst-busy
                              :on-click (lambda (_e) (funcall run-probe papp)))
                 (egaf-ui-button "关闭 ESC" :id 'mkt-env-close :variant 'ghost :size 'xs
                              :on-click (lambda (_e)
                                          (when-let* ((pop (egaf-popup-active)))
                                            (egaf-popup-close pop))))))
             (egaf-vstack :width 'fill :flex 1.0 :padding '(12 16) :gap 10.0
               (egaf-ui-kv-list
                `(("EGFX 硬件图形后端" . ,(format "%s (Emacs %s)" gpu-b emacs-version))
                  ("Node.js 守护运行时"
                   . ,(if node-ok
                          (format "%s%s (%s)"
                                  (or (plist-get rep :node_version)
                                      (plist-get ninfo :version)
                                      "v18+")
                                  (pcase nsrc
                                    ('managed " · 内置便携")
                                    ('saved   " · 已选本地")
                                    (_ ""))
                                  (or (plist-get ninfo :path) "builtin"))
                        (or (and inst-busy (plist-get istate :message))
                            (plist-get ninfo :detail)
                            "未检测到 Node.js 18+ 运行时")))
                  ("本地状态与快照目录" . ,(abbreviate-file-name (egaf-market-api--state-dir))))
                :row-height 23.0 :font-size 11.0)
               (unless node-ok
                 (egaf-hstack :width 'fill :gap 8.0 :align 'center :wrap t
                   (egaf-ui-button (if inst-busy "安装中…" "一键安装内置 Node 22")
                                   :id 'mkt-env-install-node :variant 'primary :size 'xs
                                   :disabled inst-busy :style st
                                   :on-click
                                   (lambda (_e)
                                     (egaf-nodejs-install-async
                                      :program-var 'egaf-market-node-program
                                      :on-progress
                                      (lambda (s)
                                        (when (egaf-live-p papp)
                                          (egaf-set papp :install-state s)))
                                      :callback
                                      (lambda (ok _info err)
                                        (when (egaf-live-p papp)
                                          (egaf-set papp :install-state (egaf-nodejs-install-state))
                                          (if ok
                                              (funcall run-probe papp)
                                            (egaf-ui-notify
                                             app (format "内置 Node 安装失败: %s" (or err ""))
                                             :variant 'danger :duration 4.0 :placement 'top-center)))))))
                   (egaf-ui-button (if (eq system-type 'windows-nt) "选择本地 node.exe" "选择本地 node")
                                   :id 'mkt-env-pick-node :variant 'secondary :size 'xs
                                   :disabled inst-busy :style st
                                   :on-click
                                   (lambda (_e)
                                     (egaf-call-with-minibuffer
                                      app
                                      (lambda ()
                                        (condition-case err
                                            (progn
                                              (egaf-nodejs-select-executable 'egaf-market-node-program)
                                              (when (egaf-live-p papp)
                                                (funcall run-probe papp)))
                                          (error
                                           (when (egaf-live-p app)
                                             (egaf-ui-notify
                                              app (error-message-string err)
                                              :variant 'warning :duration 4.0 :placement 'top-center))))))))))
               (egaf-divider)
               (egaf-text "全球多源容灾行情接口延迟实测" :size 11.5 :weight 'bold
                          :color (egaf-style-get st :text))
               (if (null srcs)
                   (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
                     (egaf-text (cond
                                 (inst-busy (or (plist-get istate :message) "正在安装内置 Node.js…"))
                                 (probing "正在并发探测新浪、东财、腾讯与美股接口往返延迟…")
                                 (t (or (plist-get ninfo :install-hint)
                                        "安装 Node.js 18+ 后可自动探测全部行情源延迟")))
                                :size 11.5 :color (egaf-style-get st :text-muted) :wrap t))
                 (egaf-vstack :width 'fill :gap 6.0
                   (mapcar
                    (lambda (s)
                      (let ((sok (plist-get s :ok))
                            (ms (or (plist-get s :latency_ms) 0)))
                        (egaf-hstack :width 'fill :height 32.0 :padding '(0 10) :radius 4.0
                                     :justify 'between :align 'center
                                     :bg (egaf-style-get st :surface-2)
                                     :border (list 1.0 (egaf-style-get st :border-subtle))
                          (egaf-text (or (plist-get s :name) "") :size 11.0 :weight 'medium
                                     :color (egaf-style-get st :text))
                          (egaf-hstack :gap 8.0 :align 'center
                            (egaf-text (format "%d ms" ms) :size 11.0 :font nfont :weight 'bold
                                       :color (cond ((not sok) (egaf-style-get st :danger))
                                                    ((< ms 300) (egaf-style-get st :success))
                                                    (t (egaf-style-get st :warning))))
                            (egaf-market-ui--meta-label (if sok "连通正常" "不可达")
                                                        :variant (if sok 'success 'danger)
                                                        :size 10.5 :weight 'medium :style st)))))
                    srcs))))))))))
      (when-let* ((papp (and pop (egaf-popup-app pop))))
        (funcall run-probe papp))
      pop)))


(defconst egaf-market-ui--omnibox-sprite-commands
  '((:cmd_id all-cn   :keys ("60" "61" "63" "all") :code "60"  :name "全部 A 股实时涨幅与涨速总表 (5300+)" :hint "选股中心")
    (:cmd_id hotlist  :keys ("80" "hot" "人气")    :code "80"  :name "东财 / 港美实时人气热榜与排名飙升" :hint "复盘热榜")
    (:cmd_id limitup  :keys ("zt" "涨停" "连板")   :code "ZT"  :name "今日涨跌停与连板高度晋级梯队" :hint "复盘涨停")
    (:cmd_id lhb      :keys ("lhb" "龙虎")         :code "LHB" :name "龙虎榜机构与游资席位净买入明细" :hint "复盘龙虎")
    (:cmd_id f1       :keys ("f1" "01" "逐笔")     :code "F1"  :name "当前标的全天逐笔成交明细弹窗" :hint "盘口明细")
    (:cmd_id f2       :keys ("f2" "02" "分价")     :code "F2"  :name "当前标的全天分价成交量分布表" :hint "盘口分价")
    (:cmd_id f5       :keys ("f5" "05")            :code "F5"  :name "切换当前标的分时走势与日 K 线" :hint "看盘切换")
    (:cmd_id f9       :keys ("f9" "f10" "10")      :code "F9"  :name "打开当前标的 F9 深度资料与同屏 PK" :hint "深度基本面")
    (:cmd_id ai       :keys ("ai" "诊股")          :code "AI"  :name "启动当前标的 AI 深度诊股与纪律清单" :hint "AI 副驾")
    (:cmd_id download :keys ("dl" "下载" "数据")   :code "DL"  :name "盘后数据下载与本地 SQLite 维护中心" :hint "离线行情仓"))
  "Tongdaxin-style keyboard sprite command shortcuts inside `/` Search Omnibox.")

(defun egaf-market-ui--match-omnibox-commands (query)
  "Return matching keyboard sprite command items for omnibox QUERY."
  (let ((q (downcase (string-trim (or query "")))))
    (when (not (string-empty-p q))
      (cl-loop
       for sp in egaf-market-ui--omnibox-sprite-commands
       when (cl-some (lambda (k) (string-prefix-p q k)) (plist-get sp :keys))
       collect (list :is_cmd t
                     :cmd_id (plist-get sp :cmd_id)
                     :symbol (format "cmd:%s" (plist-get sp :cmd_id))
                     :code (plist-get sp :code)
                     :name (plist-get sp :name)
                     :hint (plist-get sp :hint)
                     :type_label "指令")))))

(defun egaf-market-ui--exec-omnibox-command (app cmd-id)
  "Execute keyboard sprite command CMD-ID from `/` Search Omnibox on APP."
  (pcase cmd-id
    ('all-cn
     (egaf-set app :tab 'screener)
     (egaf-market-api-load-screener
      app '(:preset "all_cn" :pct_bucket nil :board_code nil :board_name nil)))
    ('hotlist
     (egaf-set app :review-sub 'hotlist)
     (egaf-market-ui-switch-tab app 'review)
     (egaf-market-api-load-review app "hotlist"))
    ('limitup
     (egaf-set app :review-sub 'limitup)
     (egaf-market-ui-switch-tab app 'review)
     (egaf-market-api-load-review app "limitup"))
    ('lhb
     (egaf-set app :review-sub 'lhb)
     (egaf-market-ui-switch-tab app 'review)
     (egaf-market-api-load-review app "lhb"))
    ('f1 (egaf-market-ui-open-ticks-modal app 'ticks))
    ('f2 (egaf-market-ui-open-ticks-modal app 'levels))
    ('f5
     (egaf-set app :tab 'terminal)
     (let* ((sym (egaf-untracked (egaf-get app :selected-symbol)))
            (per (egaf-untracked (egaf-get app :period)))
            (nxt (if (equal per "1d")
                     (or (egaf-untracked (egaf-get app :last-candle-period)) "1D")
                   "1d")))
       (egaf-market-api-select-symbol app sym nxt)))
    ('f9 (egaf-market-ui-switch-tab app 'f9))
    ('ai (egaf-market-ui-open-ai app "stock" t))
    ('download (egaf-market-ui-open-data-download app))))

(defun egaf-market-ui--seed-omnibox-items (app)
  "Build zero-latency initial omnibox items from APP watchlist and indices."
  (let ((wl (egaf-untracked (egaf-get app :watchlist)))
        (bms (egaf-untracked (egaf-get app :benchmarks)))
        (seen (make-hash-table :test #'equal))
        (out nil))
    (dolist (r wl)
      (when-let* ((s (plist-get r :symbol)))
        (puthash s t seen)
        (push (append (list :in_watchlist t) r) out)))
    (dolist (r bms)
      (when-let* ((s (plist-get r :symbol)))
        (unless (gethash s seen)
          (puthash s t seen)
          (push (append (list :in_watchlist nil) r) out))))
    (seq-take (nreverse out) 24)))

(defun egaf-market-ui-open-search (app &optional initial-query)
  "Open centered EGAF GPU All-Market Symbol Search Omnibox."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal))))
      (egaf-ui-omnibox-open
       :name 'egaf-market-omnibox
       :host-app app
       :initial-query (or initial-query "")
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :width 652
       :height 440
       :top-ratio 0.13
       :item-height 34.0
       :placeholder "输入代码 / 拼音 / 名称，或键盘精灵指令 (60 全A股 · 80 人气榜 · ZT · LHB · F1 · F9)…"
       :items (lambda ()
                (append (egaf-market-ui--match-omnibox-commands (or initial-query ""))
                        (egaf-market-ui--seed-omnibox-items app)))
       :status-fn
       (lambda (q ni searching)
         (cond
          (searching (format "正在全市场实时检索 “%s”…" q))
          ((string-empty-p (string-trim q))
           "当前自选与全球基准速达 (支持 60全A股 / 80人气榜 / ZT涨停 / LHB龙虎 / 沪深港美拼音)")
          (t (format "键盘精灵与全市场实时匹配 (%d 条)" ni))))
       :right-hint "实时现价 · 涨跌幅"
       :footer-hint "↑↓ 选择 · ↵ 直达 K 线或执行指令 · 60 全部A股 · 80 人气榜 · 点 [F9] 看基本面"
       :searching-text "正在拉取交易所实时报价…"
       :empty-text
       (lambda (q)
         (format "未检索到 “%s”，回车可按原始代码直接打开" q))
       :extra-keys '(("C-<return>" . add)
                     ("M-<return>" . add)
                     ("C-j" . add)
                     ("<f9>" . f9))
       :query-fn
       (lambda (q done)
         (when (egaf-live-p app)
           (let* ((cmds (egaf-market-ui--match-omnibox-commands q))
                  (wl-set (let ((ht (make-hash-table :test #'equal)))
                            (dolist (r (egaf-untracked (egaf-get app :watchlist)))
                              (when-let* ((s (plist-get r :symbol)))
                                (puthash s t ht)))
                            ht))
                  (local-hits (unless mock-p
                                (egaf-market-api--search-local-securities q 24 wl-set))))
             ;; 0ms Frame-0 instant recall from local `v_security_overview' SQLite view
             (when (consp local-hits)
               (funcall done (append cmds local-hits)))
             (egaf-market-api-call
              client "search_quotes" (list :query q)
              (lambda (ok data _err)
                (let ((net-items (and ok (plist-get data :items))))
                  (when (or net-items (null local-hits))
                    (funcall done (append cmds net-items)))))))))
       :on-select
       (lambda (row q mode)
         (let ((cmd-id (and row (plist-get row :is_cmd) (plist-get row :cmd_id)))
               (sym (and row (not (plist-get row :is_cmd)) (plist-get row :symbol)))
               (exact-cmd (let ((cq (downcase (string-trim (or q "")))))
                            (cl-find-if (lambda (sp) (member cq (plist-get sp :keys)))
                                        egaf-market-ui--omnibox-sprite-commands))))
           (cond
            (cmd-id
             (egaf-market-ui--exec-omnibox-command app cmd-id))
            (exact-cmd
             (egaf-market-ui--exec-omnibox-command app (plist-get exact-cmd :cmd_id)))
            ((and sym (eq mode 'f9))
             (egaf-market-api-select-symbol app sym)
             (egaf-set app :tab 'f9)
             (egaf-market-api-load-f9 app sym))
            (sym
             (egaf-set app :tab 'terminal)
             (if (eq mode 'add)
                 (egaf-market-ui-submit-search app sym t)
               (egaf-market-api-select-symbol app sym)))
            ((and q (not (string-empty-p q)))
             (egaf-market-ui-submit-search app q (eq mode 'add))))))
       :render-item
       (lambda (row ri is-sel st papp commit-pick)
         (if (plist-get row :is_cmd)
             (let ((nfont (egaf-market-ui--num-font st)))
               (list
                (egaf-text "指令" :width 38.0 :size 10.0 :weight 'bold
                           :color (egaf-style-get st :accent) :flex-shrink 0.0 :ellipsis nil)
                (egaf-hstack :flex 1.0 :gap 8.0 :align 'center :overflow 'hidden
                  (egaf-text (or (plist-get row :code) "")
                             :size 11.5 :font nfont :weight 'bold
                             :color (egaf-style-get st :accent) :flex-shrink 0.0)
                  (egaf-text (or (plist-get row :name) "")
                             :size 12.2 :weight (if is-sel 'bold 'medium)
                             :color (egaf-style-get st :text) :ellipsis t))
                (egaf-text (or (plist-get row :hint) "回车直达 ›")
                           :size 10.5 :color (egaf-style-get st :text-muted)
                           :flex-shrink 0.0 :ellipsis nil)))
           (let* ((sym (plist-get row :symbol))
                (nm (or (plist-get row :name) sym))
                (mtag (or (plist-get row :type_label) (plist-get row :market) "MKT"))
                (px (plist-get row :last))
                (pct (plist-get row :change_pct))
                (nfont (egaf-market-ui--num-font st))
                (up-col (egaf-market-ui--up-color app st))
                (dn-col (egaf-market-ui--down-color app st))
                (in-wl (or (plist-get row :in_watchlist)
                           (egaf-market-ui--in-watchlist-p app sym)))
                (dcol (cond ((and (numberp pct) (> pct 0.0001)) up-col)
                            ((and (numberp pct) (< pct -0.0001)) dn-col)
                            (t (egaf-style-get st :text-muted)))))
           (list
            (egaf-text mtag :width 38.0 :size 10.0 :weight 'medium
                       :color (egaf-style-get st :text-muted) :flex-shrink 0.0 :ellipsis nil)
            (egaf-hstack :flex 1.0 :gap 8.0 :align 'center :overflow 'hidden
              (egaf-text nm :size 12.5 :weight (if is-sel 'bold 'medium)
                         :color (egaf-style-get st :text) :ellipsis t)
              (egaf-text (egaf-market-ui--short-code sym)
                         :size 11.0 :font nfont
                         :color (egaf-style-get st :text-muted) :flex-shrink 0.0))
            (egaf-text (egaf-market-ui--fmt-price px (plist-get row :decimals))
                       :width 72.0 :align 'right :size 12.0 :font nfont
                       :weight 'bold :color dcol :flex-shrink 0.0)
            (egaf-text (egaf-market-ui--fmt-pct pct)
                       :width 62.0 :align 'right :size 11.0 :font nfont
                       :weight 'bold :color dcol :flex-shrink 0.0 :ellipsis nil)
            (egaf-box :id (intern (format "mkt-omni-f9-%d" ri))
                      :width 32.0 :height 21.0 :radius 3.0 :flex-shrink 0.0
                      :align 'center :justify 'center :cursor 'hand
                      :bg (egaf-style-get st :surface-2)
                      :border (list 1.0 (egaf-style-get st :border-subtle))
                      :on-click (lambda (ev)
                                  (egaf-stop-propagation ev)
                                  (funcall commit-pick 'f9 row))
              (egaf-text "F9" :size 9.5 :font nfont :weight 'bold
                         :color (egaf-style-get st :text-secondary) :ellipsis nil))
            (egaf-box :id (intern (format "mkt-omni-star-%d" ri))
                      :width 54.0 :height 21.0 :radius 3.0 :flex-shrink 0.0
                      :align 'center :justify 'center :cursor 'hand
                      :bg (if in-wl
                              (egaf-color-alpha "#f59e0b" 0.16)
                            (egaf-style-get st :surface-2))
                      :border (list 1.0 (if in-wl
                                            (egaf-color-alpha "#f59e0b" 0.44)
                                          (egaf-style-get st :border-subtle)))
                      :on-click
                      (lambda (ev)
                        (egaf-stop-propagation ev)
                        (egaf-market-ui-toggle-watchlist
                         app sym
                         (lambda (now-in _wl)
                           (when (egaf-live-p papp)
                             (egaf-set papp :items
                                       (mapcar
                                        (lambda (it)
                                          (if (equal (plist-get it :symbol) sym)
                                              (plist-put (copy-sequence it) :in_watchlist now-in)
                                            it))
                                        (egaf-untracked (egaf-get papp :items))))))))
              (egaf-text (if in-wl "★自选" "+自选")
                         :size 10.0 :align 'center
                         :weight (if in-wl 'bold 'normal)
                         :color (if in-wl
                                    (if (egaf-style-get st :dark) "#fbbf24" "#d97706")
                                  (egaf-style-get st :text-secondary))
                         :ellipsis nil))))))))))


;;;; Workspace 6 (`设置'): Interactive Live-Persisted Preferences & Customization

(defvar egaf-market-ui--float-popup)

(defun egaf-market-ui--parse-scale-input (raw)
  "Parse user UI scale string RAW (`\"125\"', `\"125%\"', `\"1.25\"', `\"auto\"').
Returns `'auto', `'(:fixed . RATIO)' clamped to `[0.5, 3.0]', or nil if invalid."
  (let ((s (downcase (string-trim (or raw "")))))
    (cond
     ((member s '("auto" "自动" "default" "默认"))
      'auto)
     ((string-match
       "\\`\\([0-9]+\\(?:\\.[0-9]+\\)?\\)[ \t]*\\(%\\|x\\|倍\\)?\\'"
       s)
      (let* ((num (string-to-number (match-string 1 s)))
             (unit (match-string 2 s))
             (pct-p (or (equal unit "%")
                        (and (null unit) (> num 10.0))))
             (ratio (if pct-p (/ (float num) 100.0) (float num))))
        (when (and (> ratio 0.0) (<= ratio 10.0))
          (cons :fixed (/ (float (round (* (max 0.50 (min 3.00 ratio)) 100.0)))
                          100.0)))))
     (t nil))))

(defun egaf-market-ui--apply-scale (app spec &optional quiet)
  "Apply UI scale SPEC (`'auto' or `'(:fixed . RATIO)') to APP and persist."
  (when (egaf-live-p app)
    (let* ((norm (if (and (consp spec) (eq (car spec) :fixed)
                          (numberp (cdr spec)) (> (cdr spec) 0))
                     (cons :fixed (/ (float (round (* (max 0.50 (min 3.00 (float (cdr spec)))) 100.0)))
                                     100.0))
                   'auto))
           (eff-spec (if (eq norm 'auto) 'inherit norm)))
      (egaf-batch
        (egaf-set app :ui-scale-spec norm)
        (egaf-set app :ui-scale-draft
                  (if (eq norm 'auto)
                      ""
                    (format "%d" (round (* 100.0 (cdr norm)))))))
      (egaf-set-scale app eff-spec)
      (when (egaf-market-ui-float-active-p)
        (let* ((fpop egaf-market-ui--float-popup)
               (fapp (and fpop (egaf-popup-app fpop))))
          (when (egaf-live-p fapp)
            (egaf-set-scale fapp eff-spec))
          (when fpop
            (egaf-popup-resize fpop
                               (egaf-popup-width fpop)
                               (egaf-popup-height fpop)))))
      (egaf-market-api-save-settings-async app)
      (unless quiet
        (let ((pct (round (* 100.0 (egaf-app-effective-scale app)))))
          (egaf-ui-notify app
                          (if (eq norm 'auto)
                              (format "已恢复自动系统 DPI 缩放 (当前 %d%%)" pct)
                            (format "界面缩放已设为 %d%% 并自动保存" pct))
                          :variant 'info :duration 1.8 :placement 'top-center))))))

(defun egaf-market-ui--toggle-benchmark (app sym)
  "Toggle benchmark index SYM in APP's top ticker bar and persist live."
  (let* ((cur (or (egaf-untracked (egaf-get app :benchmark-symbols))
                  egaf-market-api-default-benchmarks))
         (on-p (member sym cur)))
    (if (and on-p (<= (length cur) 1))
        (egaf-ui-notify app "顶部指数行情条至少保留 1 项基准指数"
                     :variant 'warning :placement 'top-center)
      (let ((next (if on-p
                      (remove sym cur)
                    (append cur (list sym)))))
        (egaf-set app :benchmark-symbols next)
        (egaf-market-api-save-settings app)
        (egaf-market-api-refresh-benchmarks app next)))))

(defun egaf-market-ui-reset-settings (app)
  "Restore all interactive Elisp preferences on APP back to standard defaults."
  (let ((def-bms (copy-sequence egaf-market-api-default-benchmarks)))
    (egaf-market-api-reset-all-preferences app)
    (egaf-batch
      (egaf-set app :watch-maximized nil)
      (egaf-set app :ui-scale-draft ""))
    (egaf-set-scale app 'inherit)
    (egaf-market-ui-set-theme app 'emacs)
    (egaf-market-ui-apply-font-preset app 'quant t)
    (egaf-market-api-refresh-benchmarks app def-bms)
    (egaf-ui-notify app "已恢复全部 Elisp 偏好变量为默认值"
                    :variant 'success :placement 'top-center)))

(defconst egaf-market-ui--float-width 344
  "Default single-column logical width in `dp' of `egaf-market-float'.")

(defconst egaf-market-ui--float-height 341
  "Default `(hero watchlist)' logical height in `dp' of `egaf-market-float'.")

(defconst egaf-market-ui--builtin-float-modules
  '((hero      :title "当前标的走势" :short "走势"     :flex nil  :nat-h 58)
    (breadth   :title "涨跌分布图"   :short "涨跌分布" :flex nil  :nat-h 136)
    (watchlist :title "自选行情表"   :short "自选表"   :flex 1.35 :nat-h 246)
    (hotlist   :title "实时人气热榜" :short "人气榜"   :flex 0.95 :nat-h 148)
    (radar     :title "主力异动流"   :short "主力异动" :flex 0.95 :nat-h 142)
    (holdings  :title "持仓盈亏卡"   :short "持仓盈亏" :flex nil  :nat-h 88)
    (indices   :title "核心指数网格" :short "核心指数" :flex nil  :nat-h 96)
    (pinned    :title "钉选盯盘条"   :short "钉选标的" :flex nil  :nat-h 64))
  "Built-in composable module descriptors for `egaf-market-float' and sidebar.")

(defun egaf-market-ui--float-module-catalog ()
  "Return merged `(ID . PLIST)' catalog of built-in and user float modules."
  (let ((out (copy-sequence egaf-market-ui--builtin-float-modules)))
    (dolist (ent egaf-market--custom-float-modules)
      (setq out (append (assq-delete-all (car ent) out) (list ent))))
    out))

(defun egaf-market-ui--float-module-spec (mod-id)
  "Return descriptor plist for float module MOD-ID, or nil if unregistered."
  (and (symbolp mod-id)
       (not (keywordp mod-id))
       (cdr (assq mod-id (egaf-market-ui--float-module-catalog)))))

(defun egaf-market-ui--normalize-float-node (spec)
  "Recursively normalize float layout node SPEC into `:vstack'/`:hstack'/symbol."
  (cond
   ((null spec) nil)
   ((and (symbolp spec) (egaf-market-ui--float-module-spec spec))
    spec)
   ((and (consp spec) (memq (car spec) '(:hstack hstack)))
    (let ((cols nil))
      (dolist (c (cdr spec))
        (let ((nc (egaf-market-ui--normalize-float-node c)))
          (cond
           ((null nc) nil)
           ((and (consp nc) (eq (car nc) :hstack))
            (dolist (sub (cdr nc)) (push sub cols)))
           ((symbolp nc)
            (push (list :vstack nc) cols))
           (t (push nc cols)))))
      (setq cols (nreverse cols))
      (cond ((null cols) nil)
            ((= (length cols) 1) (car cols))
            (t (cons :hstack cols)))))
   ((consp spec)
    (let ((raw-kids (if (memq (car spec) '(:vstack vstack)) (cdr spec) spec))
          (items nil))
      (dolist (c raw-kids)
        (let ((nc (egaf-market-ui--normalize-float-node c)))
          (cond
           ((null nc) nil)
           ((and (consp nc) (eq (car nc) :vstack))
            (dolist (sub (cdr nc)) (push sub items)))
           (t (push nc items)))))
      (setq items (nreverse items))
      (cond ((null items) nil)
            ((and (= (length items) 1)
                  (consp (car items))
                  (eq (caar items) :hstack))
             (car items))
            (t (cons :vstack items)))))
   (t nil)))

(defun egaf-market-ui--normalize-float-layout (spec)
  "Normalize `egaf-market-float-layout' SPEC into a valid `:vstack'/`:hstack' tree."
  (let ((norm (egaf-market-ui--normalize-float-node spec)))
    (cond
     ((null norm) '(:vstack hero watchlist))
     ((symbolp norm) (list :vstack norm))
     (t norm))))

(defun egaf-market-ui--compact-float-layout-spec (spec)
  "Format normalized layout SPEC into idiomatic Elisp value for `defcustom'."
  (let ((tree (egaf-market-ui--normalize-float-layout spec)))
    (if (and (eq (car tree) :vstack)
             (cl-every #'symbolp (cdr tree)))
        (copy-sequence (cdr tree))
      tree)))

(defun egaf-market-ui--float-layout-modules (spec)
  "Return ordered deduplicated list of active module symbols inside SPEC."
  (let ((acc nil))
    (cl-labels ((walk (node)
                  (cond
                   ((symbolp node)
                    (when (egaf-market-ui--float-module-spec node)
                      (cl-pushnew node acc :test #'eq)))
                   ((consp node)
                    (dolist (c (cdr node)) (walk c))))))
      (walk (egaf-market-ui--normalize-float-layout spec)))
    (nreverse acc)))

(defun egaf-market-ui--float-layout-horizontal-p (spec)
  "Return non-nil when normalized float layout SPEC arranges columns via `:hstack'."
  (eq (car (egaf-market-ui--normalize-float-layout spec)) :hstack))

(defun egaf-market-ui--float-build-layout (mods horiz-p)
  "Build compact float layout from ordered module list MODS and HORIZ-P."
  (let ((clean (cl-delete-duplicates
                (cl-remove-if-not #'egaf-market-ui--float-module-spec mods)
                :test #'eq :from-end t)))
    (unless clean (setq clean '(hero watchlist)))
    (if (or (not horiz-p) (<= (length clean) 1))
        clean
      ;; Pair overview/telemetry cards in left column and streaming tables in right column
      (let* ((right-pref (cl-remove-if-not (lambda (m) (memq m '(watchlist radar))) clean))
             (left-pref (cl-remove-if (lambda (m) (memq m '(watchlist radar))) clean)))
        (if (and left-pref right-pref)
            (list :hstack
                  (cons :vstack left-pref)
                  (cons :vstack right-pref))
          (let* ((mid (ceiling (length clean) 2))
                 (c1 (seq-take clean mid))
                 (c2 (nthcdr mid clean)))
            (list :hstack
                  (cons :vstack c1)
                  (cons :vstack c2))))))))

(defun egaf-market-ui--float-remove-from-tree (node target)
  "Return copy of normalized tree NODE with module symbol TARGET removed."
  (cond
   ((eq node target) nil)
   ((symbolp node) node)
   ((consp node)
    (let ((kids (delq nil (mapcar (lambda (c)
                                    (egaf-market-ui--float-remove-from-tree c target))
                                  (cdr node)))))
      (cond ((null kids) nil)
            ((and (eq (car node) :hstack) (= (length kids) 1)) (car kids))
            (t (cons (car node) kids)))))
   (t nil)))

(defun egaf-market-ui--float-layout-toggle-module (spec mod-id)
  "Toggle MOD-ID inside float layout SPEC, or return nil if last active module."
  (let* ((tree (egaf-market-ui--normalize-float-layout spec))
         (mods (egaf-market-ui--float-layout-modules tree))
         (on-p (memq mod-id mods)))
    (cond
     ((and on-p (<= (length mods) 1)) nil)
     (on-p
      (egaf-market-ui--compact-float-layout-spec
       (egaf-market-ui--float-remove-from-tree tree mod-id)))
     ((eq (car tree) :hstack)
      ;; Append new module into the shorter column (or right column for tables)
      (let* ((cols (mapcar (lambda (c)
                             (if (and (consp c) (eq (car c) :vstack))
                                 (copy-sequence (cdr c))
                               (list c)))
                           (cdr tree)))
             (target-idx
              (if (memq mod-id '(watchlist radar))
                  (1- (length cols))
                (let ((best-i 0)
                      (best-len (length (car cols)))
                      (i 0))
                  (dolist (col cols)
                    (when (< (length col) best-len)
                      (setq best-i i best-len (length col)))
                    (setq i (1+ i)))
                  best-i)))
             (next-cols
              (cl-loop for col in cols for i from 0
                       collect (cons :vstack
                                     (if (= i target-idx)
                                         (append col (list mod-id))
                                       col)))))
        (cons :hstack next-cols)))
     (t
      (let* ((cat-order (mapcar #'car (egaf-market-ui--float-module-catalog)))
             (combined (append mods (list mod-id)))
             (sorted (sort (copy-sequence combined)
                           (lambda (a b)
                             (< (or (cl-position a cat-order) 999)
                                (or (cl-position b cat-order) 999))))))
        sorted)))))

(defun egaf-market-ui--float-tree-dims (node)
  "Compute natural `(WIDTH . BODY-HEIGHT)' in `dp' for normalized float NODE."
  (cond
   ((symbolp node)
    (let* ((sp (egaf-market-ui--float-module-spec node))
           (nh (round (or (plist-get sp :nat-h)
                          (plist-get sp :min-height)
                          96))))
      (cons (if (eq node 'breadth) 356 egaf-market-ui--float-width) nh)))
   ((and (consp node) (eq (car node) :hstack))
    (let* ((cdims (mapcar #'egaf-market-ui--float-tree-dims (cdr node)))
           (ncols (max 1 (length cdims)))
           (tot-w (min 1080 (+ (* 332 ncols) (if (> ncols 2) 0 16))))
           (max-h (max 256 (apply #'max 220 (mapcar #'cdr cdims)))))
      (cons tot-w max-h)))
   ((consp node)
    (let* ((cdims (mapcar #'egaf-market-ui--float-tree-dims (cdr node)))
           (max-w (apply #'max egaf-market-ui--float-width (mapcar #'car cdims)))
           (sum-h (min 740 (apply #'+ 0 (mapcar #'cdr cdims)))))
      (cons max-w sum-h)))
   (t (cons egaf-market-ui--float-width 304))))

(defun egaf-market-ui--float-effective-dims (&optional app-or-fapp layout-override)
  "Return `(WIDTH . HEIGHT)' in `dp' for float popup honoring `:float-size'."
  (let* ((raw-lay (or layout-override
                      (and (egaf-live-p app-or-fapp)
                           (or (egaf-untracked (egaf-get app-or-fapp :float-layout))
                               (egaf-untracked (egaf-get app-or-fapp :layout))))
                      egaf-market-float-layout
                      '(hero watchlist)))
         (tree (egaf-market-ui--normalize-float-layout raw-lay))
         (ncols (if (eq (car tree) :hstack) (max 2 (length (cdr tree))) 1))
         (min-w (if (> ncols 1) (* 268 ncols) 250))
         (tdims (egaf-market-ui--float-tree-dims tree))
         (nat-w (max min-w (car tdims)))
         ;; +37 dp accounts for 36dp titlebar + border/padding (304 + 37 = 341dp default!)
         (nat-h (min 860 (max 228 (+ 37 (cdr tdims)))))
         (csz (and (egaf-live-p app-or-fapp)
                   (or (egaf-untracked (egaf-get app-or-fapp :float-size))
                       (egaf-untracked (egaf-get app-or-fapp :custom-size)))))
         (w (if (and (consp csz) (numberp (car csz)))
                (max min-w (min 1180 (round (car csz))))
              nat-w))
         (h (if (and (consp csz) (numberp (cdr csz)))
                (max 220 (min 920 (round (cdr csz))))
              nat-h)))
    (cons w h)))

(defun egaf-market-ui--ensure-float-module-data (app layout-spec)
  "Trigger non-blocking data loads on APP for modules active in LAYOUT-SPEC."
  (when (egaf-live-p app)
    (let ((mods (egaf-market-ui--float-layout-modules layout-spec)))
      (when (memq 'breadth mods)
        (egaf-market-api-load-breadth app))
      (when (memq 'radar mods)
        (egaf-market-api-load-radar app))
      (when (memq 'hotlist mods)
        (egaf-market-api-load-hotlist app))
      (dolist (m mods)
        (when-let* ((sp (egaf-market-ui--float-module-spec m))
                    (fn (plist-get sp :on-enable)))
          (when (functionp fn)
            (ignore-errors (funcall fn app))))))))

(defun egaf-market-ui--resize-float-to-layout (&optional app)
  "Resize open `egaf-market-float' popup cleanly to fit its current layout."
  (when (egaf-market-ui-float-active-p)
    (let* ((fpop egaf-market-ui--float-popup)
           (fapp (and fpop (egaf-popup-app fpop)))
           (src (if (egaf-live-p app) app fapp))
           (dims (egaf-market-ui--float-effective-dims src))
           (plc (and (egaf-live-p fapp)
                     (egaf-untracked (egaf-get fapp :placement)))))
      (egaf-popup-resize fpop (car dims) (cdr dims) plc))))

(defun egaf-market-ui--apply-float-layout (app next-spec &optional reset-custom-size)
  "Apply composable float layout NEXT-SPEC to APP and live `egaf-market-float'."
  (let ((compact (egaf-market-ui--compact-float-layout-spec next-spec)))
    (when (egaf-live-p app)
      (egaf-batch
        (egaf-set app :float-layout compact)
        (when reset-custom-size
          (egaf-set app :float-size nil)))
      (egaf-market-api-save-settings app)
      (egaf-market-ui--ensure-float-module-data app compact))
    (when (egaf-market-ui-float-active-p)
      (let ((fapp (egaf-popup-app egaf-market-ui--float-popup)))
        (when (egaf-live-p fapp)
          (egaf-batch
            (egaf-set fapp :layout compact)
            (when reset-custom-size
              (egaf-set fapp :custom-size nil)))))
      (egaf-market-ui--resize-float-to-layout app))))

(defun egaf-market-ui--render-settings-tab (app st vw)
  "Render interactive Elisp-backed Preferences & Customization page."
  (let* ((_prefs-rev (egaf-get app :prefs-rev 0))
         (nfont (egaf-market-ui--num-font st))
         (scheme (egaf-get app :color-scheme 'cn))
         (theme (egaf-get app :theme 'emacs))
         (fpreset (egaf-get app :font-preset 'quant))
         (bm-syms (or (egaf-get app :benchmark-symbols)
                      egaf-market-api-default-benchmarks))
         (pulse-pos (egaf-get app :pulse-position 'top))
         (auto-sync (egaf-get app :auto-sync-data t))
         (adj (egaf-get app :adj "qfq"))
         (main-ind (egaf-get app :main-ind 'ma))
         (ind-preset (egaf-get app :indicator-preset 'classic))
         (def-cnt (or (egaf-get app :default-chart-count)
                      (egaf-get app :chart-count)
                      90))
         (w-open (egaf-get app :watch-open t))
         (f5-open (egaf-get app :f5-dock-open t))
         (al-sound (egaf-get app :alert-sound nil))
         (al-os (egaf-get app :alert-os-notify t))
         (al-tg (egaf-get app :alert-telegram nil))
         (paused (egaf-get app :paused nil))
         (iv (float (or (egaf-get app :refresh-interval) 5.0)))
         (pf (egaf-get app :portfolio))
         (broker-ok (plist-get pf :broker_configured))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (ui-pct (round (* 100.0 (float (or (egaf-use-context :ui-scale 1.0) 1.0)))))
         (cust-pairs (egaf-market-api-customized-alist nil))
         (cust-cnt (length cust-pairs))
         (elisp-code (egaf-market-format-elisp-config 'use-package nil))
         (elisp-lines (split-string elisp-code "\n"))
         (elisp-preview
          (if (> (length elisp-lines) 14)
              (concat (string-join (seq-take elisp-lines 13) "\n")
                      (format "\n  ;; … 其余 %d 项已省略，点击右上角复制完整配置\n)"
                              (- (length elisp-lines) 14)))
            elisp-code))
         (pad-x (cond ((< vw 620.0) 12.0)
                      ((< vw 980.0) 20.0)
                      (t 32.0))))
    (egaf-scroll
     :key 'mkt-settings-scroll :id 'mkt-settings-scroll :scroll-id 'mkt-settings-scroll
     :width 'fill :height 'fill :flex 1.0 :show-scrollbar t
     :padding (list 16.0 pad-x 28.0 pad-x)
     :bg (egaf-style-get st :bg)
     (egaf-box :width 'fill :align 'center
       (egaf-vstack :width 'fill :max-width 880.0 :gap 18.0
         ;; Page Banner
         (egaf-hstack :width 'fill :justify 'between :align 'center :gap 12.0
                      :wrap (< vw 580.0)
           (egaf-vstack :flex 1.0 :gap 3.0
             (egaf-hstack :gap 8.0 :align 'center
               (egaf-text "偏好设置与 Elisp 同源配置" :size 16.0 :weight 'bold
                          :color (egaf-style-get st :text))
               (egaf-market-ui--meta-sep st 12.0)
               (egaf-market-ui--meta-label
                (if (> cust-cnt 0)
                    (format "已定制 %d 项 Elisp 变量" cust-cnt)
                  "与 defcustom 实时同源")
                :variant 'accent :size 11.0 :weight 'medium :style st))
             (egaf-text "可视化点选与 Emacs Elisp 变量同源双向同步：界面修改即时生效并可一键复制 use-package / setq 代码写入 init.el，无需同步额外设置文件。"
                        :size 11.5 :color (egaf-style-get st :text-muted) :wrap t))
           (egaf-hstack :gap 8.0 :align 'center :flex-shrink 0.0
             (egaf-ui-button "恢复默认设置" :id 'mkt-set-reset-all :variant 'ghost :size 'xs
                          :on-click (lambda (_e) (egaf-market-ui-reset-settings app)))
             (egaf-ui-button "完成并返回" :id 'mkt-set-done :variant 'primary :size 'xs
                          :on-click (lambda (_e)
                                      (egaf-market-ui-switch-tab
                                       app (or (egaf-untracked (egaf-get app :prev-tab)) 'terminal))))))

         ;; Section 0: Elisp Single Source of Truth Live Preview & One-Click Export
         (egaf-ui-settings-section
          "Elisp 同源个性化代码 · 一键复制与双向同步"
          :id 'mkt-sec-elisp :style st
          :subtitle "在下方修改任意选项会实时生成最小化 Elisp 配置；在 init.el 中通过 :custom 或 setq 修改 egaf-market-* 变量也会实时同步回当前界面"
          :right
          (egaf-hstack :gap 6.0 :align 'center :wrap t
            (egaf-ui-button
             "复制 use-package 配置" :id 'mkt-set-copy-use-package :variant 'primary :size 'xs
             :on-click (lambda (_e) (egaf-market-copy-elisp-config 'use-package)))
            (egaf-ui-button
             "复制 setq 代码" :id 'mkt-set-copy-setq :variant 'secondary :size 'xs
             :on-click (lambda (_e) (egaf-market-copy-elisp-config 'setq)))
            (egaf-ui-button
             "写入 custom-file" :id 'mkt-set-save-custom :variant 'ghost :size 'xs
             :on-click (lambda (_e) (egaf-market-api-save-to-custom-file app))))
          (egaf-vstack :width 'fill :padding '(11 16) :gap 6.0
                       :bg (egaf-style-get st :bg-subtle)
            (egaf-text elisp-preview
                       :id 'mkt-set-elisp-preview
                       :size 11.0 :font nfont
                       :color (if (> cust-cnt 0)
                                  (egaf-style-get st :text)
                                (egaf-style-get st :text-muted))
                       :wrap t)))

         ;; Section 0.5: Interaction & High-Frequency Trading Ergonomics
         (egaf-ui-settings-section
          "看盘交互与操控习惯"
          :id 'mkt-sec-interaction :style st
          :subtitle "按住 Shift 悬停负责免点击快速换主图，未按 Shift 普通悬停可开启缩略图卡片（与 Elisp 变量实时同源）"
          (egaf-ui-settings-row
           "按住 Shift + 悬停快速切换主图"
           (egaf-hstack :gap 10.0 :align 'center :wrap t
             (egaf-ui-toggle
              :bind :shift-hover-select :id 'mkt-set-shift-hover :style st
              :on-change (lambda (_v)
                           (egaf-market-ui-commit-shift-preview app)
                           (egaf-market-api-save-settings app)))
             (egaf-market-ui--meta-sep st 12.0)
             (egaf-text "松开回原股" :size 11.0
                        :color (egaf-style-get st :text-secondary))
             (egaf-ui-toggle
              :bind :shift-hover-revert :id 'mkt-set-shift-hover-revert :style st
              :on-change (lambda (v)
                           (unless v (egaf-market-ui-commit-shift-preview app))
                           (egaf-market-api-save-settings app))))
           :description "默认开启：按住 Shift 滑过列表即切换主图；勾选「松开回原股」后未点击松开 Shift 自动无损退回原标的"
           :style st)
          (let ((hov-mode (egaf-get app :hover-select-symbol nil)))
            (egaf-ui-settings-row
             "未按 Shift 时的普通悬停行为"
             (egaf-hstack :gap 6.0 :align 'center :wrap t
               (egaf-market-ui--chip
                "关闭 (默认)" :id 'mkt-set-hover-off :st st
                :active (null hov-mode) :filled-idle t
                :height 25.0 :pad-x 9.5 :radius 5.0 :font-size 10.8
                :on-click (lambda (_e)
                            (egaf-market-ui-close-hover-preview-card app t)
                            (egaf-set app :hover-select-symbol nil)
                            (egaf-market-api-save-settings app)))
               (egaf-market-ui--chip
                "悬浮缩略图卡片" :id 'mkt-set-hover-preview :st st
                :active (eq hov-mode 'preview) :filled-idle t
                :height 25.0 :pad-x 9.5 :radius 5.0 :font-size 10.8
                :on-click (lambda (_e)
                            (egaf-set app :hover-select-symbol 'preview)
                            (egaf-market-api-save-settings app)))
               (egaf-market-ui--chip
                "直接切换主图" :id 'mkt-set-hover-select :st st
                :active (eq hov-mode t) :filled-idle t
                :height 25.0 :pad-x 9.5 :radius 5.0 :font-size 10.8
                :on-click (lambda (_e)
                            (egaf-market-ui-close-hover-preview-card app t)
                            (egaf-set app :hover-select-symbol t)
                            (egaf-market-api-save-settings app))))
             :description "开启缩略图卡片后，在自选/选股行停稳即在右侧浮出分时/日K/周K走势卡与快捷操作菜单，不干扰主图"
             :style st))
          (let ((hdelay (float (or (egaf-get app :hover-delay)
                                   egaf-market-hover-delay
                                   0.15))))
            (egaf-ui-settings-row
             "悬停响应延迟防抖"
             (egaf-hstack :gap 6.0 :align 'center :wrap t
               (cl-loop
                for pair in '((0.10 . "0.10s 灵敏")
                              (0.15 . "0.15s 标准")
                              (0.28 . "0.28s 防误触")
                              (0.45 . "0.45s 稳健"))
                collect
                (let ((sec (car pair))
                      (lbl (cdr pair)))
                  (egaf-market-ui--chip
                   lbl :id (intern (format "mkt-set-hdelay-%d" (round (* sec 100))))
                   :st st :active (< (abs (- hdelay sec)) 0.03) :filled-idle t
                   :height 25.0 :pad-x 9.0 :radius 5.0 :font-size 10.8
                   :on-click (lambda (_e)
                               (egaf-set app :hover-delay sec)
                               (egaf-market-api-save-settings app))))))
             :description "控制鼠标移过列表行时触发缩略图预览或自动切股的停顿时间，防止滑向右侧按钮时误触（对应 egaf-market-hover-delay）"
             :style st))
          (let ((swrap (egaf-get app :scroll-wrap nil)))
            (egaf-ui-settings-row
             "数据表格首尾回绕与循环滚动"
             (egaf-hstack :gap 6.0 :align 'center :wrap t
               (egaf-market-ui--chip
                "关闭 (默认)" :id 'mkt-set-scroll-wrap-off :st st
                :active (null swrap) :filled-idle t
                :height 25.0 :pad-x 9.5 :radius 5.0 :font-size 10.8
                :on-click (lambda (_e)
                            (egaf-set app :scroll-wrap nil)
                            (egaf-market-api-save-settings app)))
               (egaf-market-ui--chip
                "首尾停顿回绕 (通达信)" :id 'mkt-set-scroll-wrap-edge :st st
                :active (eq swrap 'edge) :filled-idle t
                :height 25.0 :pad-x 9.5 :radius 5.0 :font-size 10.8
                :on-click (lambda (_e)
                            (egaf-set app :scroll-wrap 'edge)
                            (egaf-market-api-save-settings app)))
               (egaf-market-ui--chip
                "无缝环形滚动" :id 'mkt-set-scroll-wrap :st st
                :active (not (null (memq swrap '(t ring)))) :filled-idle t
                :height 25.0 :pad-x 9.5 :radius 5.0 :font-size 10.8
                :on-click (lambda (_e)
                            (egaf-set app :scroll-wrap
                                      (unless (memq swrap '(t ring)) t))
                            (egaf-market-api-save-settings app))))
             :description "「首尾停顿回绕」滚到底部先停稳，再拨一下回跳第 1 行；「无缝环形滚动」首尾直接衔接成连续圆环"
             :style st))
          (egaf-ui-settings-row
           "选股中心宽屏默认展开联动 K 线预览栏"
           (egaf-ui-toggle
            :bind :screener-preview :id 'mkt-set-scr-preview :style st
            :on-change (lambda (v)
                         (egaf-market-api-save-settings app)
                         (when v (egaf-market-api-refresh-screener-preview app))))
           :description "选股界面右上角亦可随时点击「联动看图」一键展开右侧迷你分时 / 日 K 预览"
           :style st)
          (egaf-ui-settings-row
           "鼠标悬停自动展开 +N 溢出报价卡片"
           (egaf-ui-toggle
            :bind :hover-open-overflow :id 'mkt-set-hover-ovf :style st
            :on-change (lambda (_v)
                         (egaf-market-api-save-settings app)))
           :description "鼠标移入顶部指数条或底栏钉选的 +N 按钮自动弹出红绿涨跌报价卡片（默认关闭）"
           :style st))

         ;; Section 1: Appearance, Price Color Convention & Financial Typography
         (egaf-ui-settings-section
          "外观、涨跌配色与金融排版"
          :id 'mkt-sec-appearance :style st
          :subtitle "定制符合个人交易习惯的涨跌语义色、主题融合与等宽数字字体栈"
          (egaf-ui-settings-row
           "涨跌方向语义配色"
           (egaf-hstack :gap 8.0 :align 'center :wrap t
             (egaf-hstack :gap 6.0 :padding '(0 8) :height 24.0 :radius 4.0 :align 'center
                          :bg (egaf-style-get st :bg-subtle)
                          :border (list 1.0 (egaf-style-get st :border-subtle))
               (egaf-text "+2.68%" :size 11.0 :font nfont :weight 'bold :color up-col)
               (egaf-text "-1.42%" :size 11.0 :font nfont :weight 'bold :color dn-col))
             (egaf-market-ui--chip
              "红涨绿跌 (A股/港股)" :id 'mkt-set-cs-cn :st st
              :active (eq scheme 'cn) :filled-idle t
              :dot t :dot-color (egaf-style-get st :danger)
              :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e)
                          (egaf-set app :color-scheme 'cn)
                          (egaf-market-api-save-settings app)))
             (egaf-market-ui--chip
              "绿涨红跌 (美股/国际)" :id 'mkt-set-cs-intl :st st
              :active (eq scheme 'intl) :filled-idle t
              :dot t :dot-color (egaf-style-get st :success)
              :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e)
                          (egaf-set app :color-scheme 'intl)
                          (egaf-market-api-save-settings app))))
           :description "同步控制 K 线阴阳烛、五档盘口、板块热力图与持仓浮盈的涨跌颜色 (快捷键 c)"
           :style st)
          (egaf-ui-settings-row
           "界面外观主题"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (egaf-market-ui--chip
              "原生（跟随 Emacs）" :id 'mkt-set-th-emacs :st st
              :active (eq theme 'emacs) :filled-idle t
              :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e) (egaf-market-ui-set-theme app 'emacs)))
             (egaf-market-ui--chip
              "深色终端" :id 'mkt-set-th-dark :st st
              :active (eq theme 'dark) :filled-idle t
              :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e) (egaf-market-ui-set-theme app 'dark)))
             (egaf-market-ui--chip
              "浅色研报" :id 'mkt-set-th-light :st st
              :active (eq theme 'light) :filled-idle t
              :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e) (egaf-market-ui-set-theme app 'light))))
           :description "原生模式下基于 OKLCH 自动提取当前 Emacs 背景色相生成多级表面层次 (快捷键 t)"
           :style st)
          (egaf-ui-settings-row
           "金融数字与中文字体"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (mapcar
              (lambda (ent)
                (let ((k (car ent))
                      (pl (cdr ent)))
                  (egaf-market-ui--chip
                   (plist-get pl :label)
                   :id (intern (format "mkt-set-font-%s" k)) :st st
                   :active (eq fpreset k) :filled-idle t
                   :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                   :tooltip (plist-get pl :menu)
                   :on-click (lambda (_e) (egaf-market-ui-apply-font-preset app k)))))
              egaf-market-ui-font-presets))
           :description "报价、盘口与财务表格全程启用等宽对齐数字，消除实时跳价时的水平抖动 (快捷键 F)"
           :style st)
          (let* ((ty-res (egaf-typography-preset fpreset))
                 (cur-lat (or (plist-get ty-res :latin) "JetBrains Mono"))
                 (cur-cjk (or (plist-get ty-res :cjk) "Source Han Sans SC"))
                 (lat-choices (or (cl-remove-if-not
                                   (lambda (e) (plist-get (cdr e) :installed))
                                   (egaf-available-font-choices 'latin))
                                  (egaf-available-font-choices 'latin)))
                 (cjk-choices (or (cl-remove-if-not
                                   (lambda (e) (plist-get (cdr e) :installed))
                                   (egaf-available-font-choices 'cjk))
                                  (egaf-available-font-choices 'cjk)))
                 (cur-lat-lbl (or (plist-get (cdr (assoc cur-lat egaf-latin-font-catalog)) :label)
                                  cur-lat))
                 (cur-cjk-lbl (or (plist-get (cdr (assoc cur-cjk egaf-cjk-font-catalog)) :label)
                                  cur-cjk)))
            (egaf-ui-settings-row
             "中英文自由搭配"
             (egaf-hstack :gap 6.0 :align 'center :wrap t
               (egaf-ui-button
                (format "西文：%s" cur-lat-lbl)
                :id 'mkt-set-latin-btn :variant 'secondary :size 'xs :radius 5.0
                :icon-right 'chevron-down
                :on-click
                (lambda (ev)
                  (egaf-ui-popup-menu
                   app ev
                   (mapcar
                    (lambda (ent)
                      (let* ((fam (car ent))
                             (pl (cdr ent))
                             (lbl (or (plist-get pl :label) fam)))
                        (list lbl
                              (lambda ()
                                (egaf-market-ui-apply-font-preset
                                 app (egaf-typography-pair fam cur-cjk)))
                              :icon (when (equal fam cur-lat) 'check))))
                    lat-choices))))
               (egaf-text "×" :size 12.0 :color (egaf-style-get st :text-muted))
               (egaf-ui-button
                (format "中文：%s" cur-cjk-lbl)
                :id 'mkt-set-cjk-btn :variant 'secondary :size 'xs :radius 5.0
                :icon-right 'chevron-down
                :on-click
                (lambda (ev)
                  (egaf-ui-popup-menu
                   app ev
                   (mapcar
                    (lambda (ent)
                      (let* ((fam (car ent))
                             (pl (cdr ent))
                             (lbl (or (plist-get pl :label) fam)))
                        (list lbl
                              (lambda ()
                                (egaf-market-ui-apply-font-preset
                                 app (egaf-typography-pair cur-lat fam)))
                              :icon (when (equal fam cur-cjk) 'check))))
                    cjk-choices)))))
             :description "自由组合本机已安装的精选西文数字与中文屏幕字体，自动匹配光学缩放"
             :style st))
          (let* ((sc-spec (egaf-get app :ui-scale-spec 'auto))
                 (auto-p (or (null sc-spec) (eq sc-spec 'auto)))
                 (submit-custom-scale
                  (lambda ()
                    (let* ((raw (egaf-untracked (egaf-get app :ui-scale-draft "")))
                           (parsed (egaf-market-ui--parse-scale-input raw)))
                      (if parsed
                          (egaf-market-ui--apply-scale app parsed)
                        (egaf-ui-notify app "请输入 50~300 百分比 (如 115 / 125%) 或 0.5~3.0 倍率"
                                        :variant 'warning :placement 'top-center))))))
            (egaf-ui-settings-row
             "界面矢量缩放比例"
             (egaf-hstack :gap 6.0 :align 'center :wrap t
               (egaf-market-ui--chip
                (if auto-p (format "自动 (%d%%)" ui-pct) "自动")
                :id 'mkt-set-zoom-reset :st st
                :active auto-p :filled-idle t
                :height 26.0 :pad-x 9.0 :radius 5.0 :font-size 11.0
                :tooltip "跟随当前屏幕系统 DPI 与 Emacs 基准字号自动缩放"
                :on-click (lambda (_e)
                            (egaf-market-ui--apply-scale app 'auto)))
               (cl-loop
                for pct in '(85 100 125 150 175)
                collect
                (let ((p pct)
                      (act (and (not auto-p) (= ui-pct pct))))
                  (egaf-market-ui--chip
                   (format "%d%%" p)
                   :id (intern (format "mkt-set-zoom-%d" p)) :st st
                   :active act :filled-idle t
                   :height 26.0 :pad-x 8.5 :radius 5.0 :font-size 11.0
                   :on-click (lambda (_e)
                               (egaf-market-ui--apply-scale
                                app (cons :fixed (/ (float p) 100.0)))))))
               (egaf-ui-button "−" :id 'mkt-set-zoom-out :variant 'secondary :size 'xs
                               :width 26.0 :radius 5.0
                               :tooltip "缩小 5%"
                               :on-click
                               (lambda (_e)
                                 (let* ((cur (round (* 100.0 (egaf-app-effective-scale app))))
                                        (nxt (max 50 (* 5 (floor (- cur 1) 5)))))
                                   (egaf-market-ui--apply-scale
                                    app (cons :fixed (/ (float nxt) 100.0)) t))))
               (egaf-ui-button "+" :id 'mkt-set-zoom-in :variant 'secondary :size 'xs
                               :width 26.0 :radius 5.0
                               :tooltip "放大 5%"
                               :on-click
                               (lambda (_e)
                                 (let* ((cur (round (* 100.0 (egaf-app-effective-scale app))))
                                        (nxt (min 300 (* 5 (ceiling (+ cur 1) 5)))))
                                   (egaf-market-ui--apply-scale
                                    app (cons :fixed (/ (float nxt) 100.0)) t))))
               (egaf-ui-input :bind :ui-scale-draft :id 'mkt-set-zoom-input
                              :width 72.0 :height 26.0 :radius 5.0 :font-size 11.0
                              :padding '(0 8)
                              :placeholder (format "%d%%" ui-pct)
                              :on-submit (lambda (_v) (funcall submit-custom-scale)))
               (egaf-ui-button "设定" :id 'mkt-set-zoom-apply :variant 'secondary :size 'xs
                               :radius 5.0
                               :on-click (lambda (_e) (funcall submit-custom-scale))))
             :description "支持一键预设、5% 微调或自由输入任意比例 (50%~300%，回车立即生效并持久化，不影响代码缓冲区字号)"
             :style st)))

         ;; Section 2: Top Global Benchmark & Custom ETF Ticker Tape Customization
         (egaf-ui-settings-section
          (format "顶部全球指数与自定义 ETF 行情条定制 (已选 %d 项)" (length bm-syms))
          :id 'mkt-sec-benchmarks :style st
          :subtitle "支持勾选全球基准指数，或自由添加任意场内 ETF、股票与期货代码；按排列顺序展示，右键可调序或移除"
          :right (egaf-hstack :gap 6.0 :align 'center
                   (egaf-ui-button
                    "+ 添加任意 ETF / 股票…" :id 'mkt-set-bm-add-custom :variant 'secondary :size 'xs
                    :on-click (lambda (_e) (egaf-market-ui-prompt-add-benchmark app)))
                   (egaf-ui-button
                    "恢复默认 7 项" :id 'mkt-set-bm-reset :variant 'ghost :size 'xs
                    :on-click
                    (lambda (_e)
                      (let ((defs (copy-sequence egaf-market-api-default-benchmarks)))
                        (egaf-set app :benchmark-symbols defs)
                        (egaf-market-api-save-settings app)
                        (egaf-market-api-refresh-benchmarks app defs)))))
          (let ((live-bms (egaf-get app :benchmarks)))
            (egaf-vstack :width 'fill :padding '(11 16) :gap 8.0
                         :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
              (egaf-hstack :width 'fill :justify 'between :align 'center :wrap t
                (egaf-text "当前已启用顺序 (左键移除 · 点击右侧按钮可拖拽排序)" :size 11.5 :weight 'bold
                           :color (egaf-style-get st :text-secondary))
                (egaf-ui-button
                 "拖拽排序与管理行情栏…" :id 'mkt-set-bm-mgr-btn
                 :icon 'sliders :variant 'secondary :size 'xs
                 :on-click (lambda (_e)
                             (egaf-market-ui-open-strip-manager app 'benchmarks))))
              (egaf-hstack :width 'fill :gap 6.0 :wrap t :align 'center
                (cl-loop
                 for sym0 in bm-syms
                 for ord0 from 1
                 collect
                 (let* ((sym sym0)
                        (ord ord0)
                        (cat-pl (cdr (assoc sym egaf-market-api-benchmark-catalog)))
                        (live-pl (cl-find sym live-bms :test #'equal
                                          :key (lambda (b) (plist-get b :symbol))))
                        (nm (or (plist-get live-pl :name)
                                (plist-get cat-pl :name)
                                (egaf-market-api-lookup-symbol-name sym)
                                (egaf-market-ui--short-code sym))))
                   (egaf-market-ui--chip
                    (format "%d · %s ×" ord nm)
                    :id (intern (format "mkt-set-bm-active-%s" sym))
                    :key (format "set-bm-act-%s" sym)
                    :st st :active t :filled-idle t
                    :height 25.0 :pad-x 9.0 :radius 5.0 :font-size 10.8
                    :tooltip "左键从顶部行情栏移除 · 右键调整前后顺序"
                    :on-click (lambda (_e) (egaf-market-api-remove-benchmark app sym))
                    :on-context-menu
                    (lambda (ev)
                      (egaf-ui-popup-menu
                       app ev
                       `((,(format "← 前移「%s」" nm)
                          ,(lambda (_e) (egaf-market-api-move-benchmark app sym -1)))
                         (,(format "→ 后移「%s」" nm)
                          ,(lambda (_e) (egaf-market-api-move-benchmark app sym 1)))
                         separator
                         (,(format "× 移除「%s」" nm)
                          ,(lambda (_e) (egaf-market-api-remove-benchmark app sym))
                          :icon close :danger t))))))))))
          (cl-loop
           for grp0 in '("A股核心" "港美指数" "股指期货" "宏观商品")
           collect
           (let* ((grp grp0)
                  (g-entries (cl-remove-if-not
                              (lambda (e) (equal (plist-get (cdr e) :group) grp))
                              egaf-market-api-benchmark-catalog)))
             (egaf-vstack :width 'fill :padding '(11 16) :gap 8.0
               (egaf-text grp :size 11.5 :weight 'bold
                          :color (egaf-style-get st :text-secondary))
               (egaf-hstack :width 'fill :gap 7.0 :wrap t :align 'center
                 (mapcar
                  (lambda (ent)
                    (let* ((sym (car ent))
                           (pl (cdr ent))
                           (nm (plist-get pl :name))
                           (on-p (not (null (member sym bm-syms))))
                           (ord (and on-p (1+ (cl-position sym bm-syms :test #'equal)))))
                      (egaf-market-ui--chip
                       (if ord (format "%d · %s" ord nm) nm)
                       :id (intern (format "mkt-set-bm-%s" sym))
                       :key (format "set-bm-%s" sym)
                       :st st
                       :active on-p :filled-idle t
                       :dot t :dot-color (when on-p (egaf-style-get st :accent))
                       :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                       :on-click (lambda (_e)
                                   (egaf-market-ui--toggle-benchmark app sym)))))
                  g-entries)))))
          (egaf-ui-settings-row
           "指数行情条停靠位置"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (cl-loop
              for pair in '((top    . "顶部常驻 (默认)")
                            (bottom . "底部状态栏上方")
                            (hidden . "隐藏指数条"))
              collect
              (let ((pos (car pair))
                    (lbl (cdr pair)))
                (egaf-market-ui--chip
                 lbl :id (intern (format "mkt-set-pulse-%s" pos))
                 :st st :active (eq pulse-pos pos) :filled-idle t
                 :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                 :on-click (lambda (_e)
                             (egaf-set app :pulse-position pos)
                             (egaf-market-api-save-settings app))))))
           :description "支持将全球指数与涨跌广度条移至窗口底部或完全隐藏，看盘时也可直接右键指数条快速切换"
           :style st)
          (egaf-ui-settings-row
           "显示沪深京三市涨跌家数与总成交额"
           (egaf-ui-toggle
            :bind :show-breadth :id 'mkt-set-breadth :style st
            :on-change (lambda (_v)
                         (egaf-market-api-save-settings app)))
           :description "在行情条最右侧显示沪深京三市全口径上涨/平盘/下跌家数比例条与实时总成交额"
           :style st)
          (let* ((flay (egaf-get app :float-layout '(hero watchlist)))
                 (fmods (egaf-market-ui--float-layout-modules flay))
                 (fhoriz (egaf-market-ui--float-layout-horizontal-p flay))
                 (fcat (egaf-market-ui--float-module-catalog)))
            (egaf-ui-settings-row
             "盯盘小浮窗自由组合模块与横竖叠放"
             (egaf-vstack :gap 6.0 :align 'end
               (egaf-hstack :gap 5.0 :align 'center :justify 'end :wrap t
                 (mapcar
                  (lambda (ent)
                    (let* ((mid (car ent))
                           (pl (cdr ent))
                           (lbl (or (plist-get pl :short) (plist-get pl :title) (symbol-name mid)))
                           (on-p (not (null (memq mid fmods)))))
                      (egaf-market-ui--chip
                       (if on-p (concat "✓ " lbl) lbl)
                       :id (intern (format "mkt-set-fmod-%s" mid)) :st st
                       :active on-p :filled-idle t
                       :height 25.0 :pad-x 9.0 :radius 5.0 :font-size 10.8
                       :on-click
                       (lambda (_e)
                         (let* ((cur (egaf-untracked (egaf-get app :float-layout '(hero watchlist))))
                                (nxt (egaf-market-ui--float-layout-toggle-module cur mid)))
                           (if nxt
                               (egaf-market-ui--apply-float-layout app nxt)
                             (egaf-ui-notify app "盯盘浮窗至少保留 1 个显示模块"
                                             :variant 'warning :placement 'top-center)))))))
                  fcat))
               (egaf-hstack :gap 5.0 :align 'center :justify 'end :wrap t
                 (egaf-market-ui--chip
                  "竖向自由叠放 (:vstack)" :id 'mkt-set-flay-vstack :st st
                  :active (not fhoriz) :filled-idle t
                  :height 24.0 :pad-x 9.0 :radius 4.5 :font-size 10.5
                  :on-click
                  (lambda (_e)
                    (let ((ms (egaf-market-ui--float-layout-modules
                               (egaf-untracked (egaf-get app :float-layout '(hero watchlist))))))
                      (egaf-market-ui--apply-float-layout
                       app (egaf-market-ui--float-build-layout ms nil) t))))
                 (egaf-market-ui--chip
                  "双栏横向并排 (:hstack)" :id 'mkt-set-flay-hstack :st st
                  :active fhoriz :filled-idle t
                  :height 24.0 :pad-x 9.0 :radius 4.5 :font-size 10.5
                  :on-click
                  (lambda (_e)
                    (let* ((ms (egaf-market-ui--float-layout-modules
                                (egaf-untracked (egaf-get app :float-layout '(hero watchlist)))))
                           (eff-ms (if (>= (length ms) 2) ms (append ms '(breadth)))))
                      (egaf-market-ui--apply-float-layout
                       app (egaf-market-ui--float-build-layout eff-ms t) t))))))
             :description "支持竖向多卡片叠放、双栏横向并排及 egaf-market-register-float-module 自定义扩展模块（对应 egaf-market-float-layout）"
             :style st))
          (egaf-ui-settings-row
           "退出主工作台自动恢复角落盯盘浮窗"
           (egaf-ui-toggle
            :bind :float-persist :id 'mkt-set-float-persist :style st
            :on-change (lambda (_v)
                         (egaf-market-api-save-settings app)))
           :description "开启盯盘浮窗后切入 *egaf-market* 自动退让，按 q 退出或切回代码 buffer 自动恢复浮窗（全局命令 M-x egaf-market-float-toggle）"
           :style st)
          (let ((sblay (egaf-get app :sidebar-layout 'inherit)))
            (egaf-ui-settings-row
             "右侧停靠侧边栏 (egaf-market-sidebar) 模块布局"
             (egaf-hstack :gap 6.0 :align 'center :wrap t
               (egaf-market-ui--chip
                "跟随盯盘浮窗模块 (默认)" :id 'mkt-set-sblay-inherit :st st
                :active (eq sblay 'inherit) :filled-idle t
                :height 24.0 :pad-x 9.0 :radius 4.5 :font-size 10.5
                :on-click (lambda (_e)
                            (egaf-set app :sidebar-layout 'inherit)
                            (egaf-market-api-save-settings app)))
               (egaf-market-ui--chip
                "精简走势 + 自选" :id 'mkt-set-sblay-slim :st st
                :active (equal sblay '(hero watchlist)) :filled-idle t
                :height 24.0 :pad-x 9.0 :radius 4.5 :font-size 10.5
                :on-click (lambda (_e)
                            (egaf-set app :sidebar-layout '(hero watchlist))
                            (egaf-market-api-save-settings app))))
             :description "侧边栏与角落浮窗共用同一套模块化卡片引擎，可在侧边栏顶栏随时增减模块"
             :style st)))

         ;; Section 3: K-Line Charting, Technical Indicators & Default Pane Layout
         (egaf-ui-settings-section
          "K 线看盘、技术指标与默认侧栏布局"
          :id 'mkt-sec-chart :style st
          :subtitle "设定打开看盘终端或重置视图时的默认复权、均线指标、单屏 K 线根数与侧栏状态"
          (egaf-ui-settings-row
           "默认除权复权方式"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (cl-loop
              for pair in '(("qfq"  . "前复权 (推荐)")
                            ("none" . "不复权")
                            ("hfq"  . "后复权"))
              collect
              (let ((code (car pair))
                    (lbl (cdr pair)))
                (egaf-market-ui--chip
                 lbl :id (intern (format "mkt-set-adj-%s" code))
                 :st st :active (equal adj code) :filled-idle t
                 :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                 :on-click (lambda (_e)
                             (egaf-set app :adj code)
                             (egaf-market-api-save-settings app)
                             (egaf-market-api-select-symbol
                              app (egaf-untracked (egaf-get app :selected-symbol))
                              (egaf-untracked (egaf-get app :period)) code))))))
           :description "前复权可消除分红送配造成的价格跳空缺口，适合趋势与均线技术分析"
           :style st)
          (egaf-ui-settings-row
           "默认主图叠加指标"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (cl-loop
              for pair in '((ma   . "MA 均线")
                            (boll . "BOLL 布林通道")
                            (ema  . "EMA 指数均线")
                            (vwap . "VWAP 成交量加权"))
              collect
              (let ((k (car pair))
                    (lbl (cdr pair)))
                (egaf-market-ui--chip
                 lbl :id (intern (format "mkt-set-mi-%s" k)) :st st
                 :active (eq main-ind k) :filled-idle t
                 :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                 :on-click (lambda (_e)
                             (egaf-set app :main-ind k)
                             (egaf-market-api-save-settings app))))))
           :description "看盘中也可随时按 m 键或点击主图顶栏快速切换"
           :style st)
          (let* ((c-pers (or (egaf-get app :chart-periods)
                             egaf-market-api-default-chart-periods))
                 (p-lbls (mapcar (lambda (p)
                                   (or (cdr (assoc p egaf-market-api-period-labels)) p))
                                 c-pers)))
            (egaf-ui-settings-row
             "K 线周期栏直显范围与顺序"
             (egaf-ui-button
              "周期范围与排序…" :id 'mkt-set-period-mgr-btn
              :icon 'sliders :variant 'secondary :size 'xs
              :on-click (lambda (_e)
                          (egaf-market-ui-open-period-manager app)))
             :description
             (format "当前直显：%s · 未直显周期自动收纳至「更多 ▾」（对应 egaf-market-chart-periods）"
                     (string-join p-lbls " · "))
             :style st))
          (let ((auto-ovl (egaf-get app :auto-overlay nil)))
            (egaf-ui-settings-row
             "切股自动叠加所属行业与持仓成本线"
             (egaf-hstack :gap 10.0 :align 'center :wrap t
               (egaf-market-ui--chip
                (if (eq auto-ovl 'industry) "✓ 自动叠加一级行业" "自动叠加一级行业")
                :id 'mkt-set-auto-overlay :st st
                :active (eq auto-ovl 'industry) :filled-idle t
                :height 25.0 :pad-x 9.5 :radius 5.0 :font-size 10.8
                :on-click (lambda (_e)
                            (let ((nxt (unless (eq auto-ovl 'industry) 'industry)))
                              (egaf-set app :auto-overlay nxt)
                              (egaf-market-api-save-settings app)
                              (if nxt
                                  (egaf-market-api--maybe-auto-overlay
                                   app (egaf-untracked (egaf-get app :selected-symbol))
                                   (egaf-untracked (egaf-get app :stock-brief)))
                                (when (egaf-untracked (egaf-get app :overlay-auto-p))
                                  (egaf-market-api-load-overlay app nil))))))
               (egaf-market-ui--meta-sep st 12.0)
               (egaf-text "主图投射持仓成本线" :size 11.0
                          :color (egaf-style-get st :text-secondary))
               (egaf-ui-toggle
                :bind :show-cost-line :id 'mkt-set-cost-line :style st
                :on-change (lambda (_v)
                             (egaf-market-api-save-settings app))))
             :description "看盘顶栏 [+对比] 亦可一键叠加一二三级行业、同板块领涨龙头；实盘与模拟持仓标的自动在主图绘制成本水平线"
             :style st))
          (egaf-ui-settings-row
           "均线与布林参数预设"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (mapcar
              (lambda (ent)
                (let ((k (car ent))
                      (lbl (plist-get (cdr ent) :label)))
                  (egaf-market-ui--chip
                   lbl :id (intern (format "mkt-set-indp-%s" k)) :st st
                   :active (eq ind-preset k) :filled-idle t
                   :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                   :on-click (lambda (_e)
                               (egaf-set app :indicator-preset k)
                               (egaf-market-api-save-settings app)
                               (egaf-market-api-select-symbol
                                app (egaf-untracked (egaf-get app :selected-symbol))
                                (egaf-untracked (egaf-get app :period))
                                (egaf-untracked (egaf-get app :adj)))))))
              egaf-market-api-indicator-presets))
           :description "自定义 MA 周期组与布林带宽，切换后自动按新参数重算主图指标并持久化"
           :style st)
          (egaf-ui-settings-row
           "默认并列副图技术指标 (可多选)"
           (let ((cur-subs (or (egaf-get app :sub-inds)
                               (list (or (egaf-get app :sub-ind) 'vol)))))
             (egaf-hstack :gap 6.0 :align 'center :wrap t
               (cl-loop
                for pair in '((vol  . "成交量 VOL")
                              (macd . "MACD 趋势")
                              (kdj  . "KDJ 波段")
                              (rsi  . "RSI 强弱"))
                collect
                (let* ((k (car pair))
                       (lbl (cdr pair))
                       (on-p (not (null (memq k cur-subs)))))
                  (egaf-market-ui--chip
                   (if on-p (concat "✓ " lbl) lbl)
                   :id (intern (format "mkt-set-si-%s" k)) :st st
                   :active on-p :filled-idle t
                   :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                   :on-click (lambda (_e)
                               (let* ((cs (or (egaf-untracked (egaf-get app :sub-inds))
                                              (list (or (egaf-untracked (egaf-get app :sub-ind)) 'vol))))
                                      (nxt (if (memq k cs)
                                               (if (> (length cs) 1)
                                                   (delq k (copy-sequence cs))
                                                 cs)
                                             (cl-remove-if-not
                                              (lambda (x) (or (eq x k) (memq x cs)))
                                              '(vol macd kdj rsi)))))
                                 (egaf-batch
                                   (egaf-set app :sub-inds nxt)
                                   (egaf-set app :sub-ind (if (memq k cs) (car nxt) k)))
                                 (egaf-market-api-save-settings app))))))))
           :description "支持像东方财富一样同时勾选多个副图上下并列显示，看盘图顶栏也可随时一键开关"
           :style st)
          (egaf-ui-settings-row
           "逐笔成交明细默认排序"
           (let ((tord (egaf-get app :tick-order 'bottom)))
             (egaf-hstack :gap 6.0 :align 'center :wrap t
               (egaf-market-ui--chip
                "↓ 最新在下 (东财标准，向上滚看历史)" :id 'mkt-set-tord-bottom :st st
                :active (eq tord 'bottom) :filled-idle t
                :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                :on-click (lambda (_e)
                            (egaf-batch
                              (egaf-set app :tick-order 'bottom)
                              (egaf-set app :f5-tick-offset 0))
                            (egaf-market-api-save-settings app)))
               (egaf-market-ui--chip
                "↑ 最新在上 (向下滚看历史)" :id 'mkt-set-tord-top :st st
                :active (eq tord 'top) :filled-idle t
                :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                :on-click (lambda (_e)
                            (egaf-batch
                              (egaf-set app :tick-order 'top)
                              (egaf-set app :f5-tick-offset 0))
                            (egaf-market-api-save-settings app)))))
           :description "右侧 F5 盘口逐笔明细栏与 F1 弹窗顶部均提供一键切换按钮"
           :style st)
          (egaf-ui-settings-row
           "单屏默认 K 线密度"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (cl-loop
              for pair in '((60  . "紧凑 60 根")
                            (90  . "标准 90 根")
                            (140 . "宽阔 140 根")
                            (220 . "全景 220 根"))
              collect
              (let ((n (car pair))
                    (lbl (cdr pair)))
                (egaf-market-ui--chip
                 lbl :id (intern (format "mkt-set-cnt-%d" n)) :st st
                 :active (= (round def-cnt) n) :filled-idle t
                 :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                 :on-click (lambda (_e)
                             (egaf-batch
                               (egaf-set app :default-chart-count n)
                               (egaf-set app :chart-count n)
                               (egaf-set app :chart-count-float (float n))
                               (egaf-set app :chart-offset 0)
                               (egaf-set app :chart-offset-float 0.0))
                             (egaf-market-api-save-settings app))))))
           :description "控制默认视野与双击重置跨度；看盘时仍可随时用滚轮或 -/= 键在 18 至 360 根间无级缩放"
           :style st)
          (let ((hlay (egaf-get app :hero-layout 'standard)))
            (egaf-ui-settings-row
             "盘口核心报价区位置"
             (egaf-hstack :gap 6.0 :align 'center :wrap t
               (egaf-market-ui--chip
                "顶部双行报价头 (默认)" :id 'mkt-set-hlay-standard :st st
                :active (eq hlay 'standard) :filled-idle t
                :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                :on-click (lambda (_e)
                            (egaf-set app :hero-layout 'standard)
                            (egaf-market-api-save-settings app)))
               (egaf-market-ui--chip
                "收拢至右侧五档栏 (释放 K 线高度)" :id 'mkt-set-hlay-sidebar :st st
                :active (eq hlay 'sidebar) :filled-idle t
                :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                :on-click (lambda (_e)
                            (egaf-batch
                              (egaf-set app :hero-layout 'sidebar)
                              (egaf-set app :f5-dock-open t)
                              (egaf-set app :f5-sub 'orderbook))
                            (egaf-market-api-save-settings app))))
             :description "切换为「收拢至右侧五档栏」后，顶部自动折为单行释放 K 线高度，今开/最高/最低/换手/市值统一在右侧五档集中展示（同屏零重复）"
             :style st))
          (let ((wdock (egaf-get app :watch-dock 'left)))
            (egaf-ui-settings-row
             "自选列表停靠与全屏模式"
             (egaf-hstack :gap 6.0 :align 'center :wrap t
               (egaf-market-ui--chip
                "◧ 左侧边栏 (默认)" :id 'mkt-set-wdock-left :st st
                :active (eq wdock 'left) :filled-idle t
                :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                :on-click (lambda (_e)
                            (egaf-batch
                              (egaf-set app :watch-dock 'left)
                              (egaf-set app :watch-open t))
                            (egaf-market-api-save-settings app)))
               (egaf-market-ui--chip
                "⬓ K 线图下方 (通达信上图下表)" :id 'mkt-set-wdock-bottom :st st
                :active (eq wdock 'bottom) :filled-idle t
                :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                :on-click (lambda (_e)
                            (egaf-batch
                              (egaf-set app :watch-dock 'bottom)
                              (egaf-set app :watch-open t))
                            (egaf-market-api-save-settings app)))
               (egaf-ui-button
                "⤢ 打开全屏 18 列行情表 (Z)" :id 'mkt-set-watch-full :variant 'secondary :size 'xs
                :on-click (lambda (_e)
                            (egaf-batch
                              (egaf-set app :tab 'terminal)
                              (egaf-set app :watch-maximized t)))))
             :description "看盘中自选分组行最右侧提供统一的 3 枚停靠与全屏图标（靠左 / 靠底 / 全屏多列，快捷键 Z），三种形态一键直达切换"
             :style st))
          (egaf-ui-settings-row
           "看盘左右侧栏默认显隐"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (egaf-market-ui--chip
              "展开左侧自选股栏" :id 'mkt-set-watch-open :st st
              :active w-open :filled-idle t :dot t
              :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e)
                          (egaf-update app :watch-open #'not)
                          (egaf-market-api-save-settings app)))
             (egaf-market-ui--chip
              "宽屏展开右侧 F5 盘口" :id 'mkt-set-f5-open :st st
              :active f5-open :filled-idle t :dot t
              :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e)
                          (egaf-update app :f5-dock-open #'not)
                          (egaf-market-api-save-settings app))))
           :description "窄分屏下右侧 F5 盘口会自动转为按需滑出抽屉，保证自选股与主图绝不挤压截断"
           :style st))

         ;; Section 4: Polling Cadence, Local Data & Optional Broker Bridge
         (egaf-ui-settings-section
          "实时刷新频率、本地数据与券商通道"
          :id 'mkt-sec-data :style st
          :subtitle "多源容灾行情轮询策略、本地自选/模拟账本存储位置与可选实盘交易接口"
          (egaf-ui-settings-row
           "行情自动刷新频率"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (cl-loop
              for pair in '((3.0  . "极速 3秒")
                            (5.0  . "标准 5秒")
                            (10.0 . "低频 10秒"))
              collect
              (let ((sec (car pair))
                    (lbl (cdr pair)))
                (egaf-market-ui--chip
                 lbl :id (intern (format "mkt-set-iv-%d" (round sec))) :st st
                 :active (and (not paused) (< (abs (- iv sec)) 0.2))
                 :filled-idle t
                 :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                 :on-click (lambda (_e)
                             (egaf-set app :refresh-interval sec)
                             (egaf-market-api-set-paused app nil)))))
             (egaf-market-ui--chip
              "手动刷新 (暂停实时流)" :id 'mkt-set-iv-pause :st st
              :active paused :filled-idle t
              :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e)
                          (egaf-market-api-set-paused app t))))
           :description "主看盘标的默认启用东财 SSE 持久实时推送流，盘口五档、逐笔成交与分时/K 线末端局部更新，十字线与缩放全程零阻塞"
           :style st)
          (egaf-ui-settings-row
           "预警提醒通知通道"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (egaf-market-ui--chip
              "提示音" :id 'mkt-set-al-sound :st st
              :active al-sound :filled-idle t :dot t
              :height 26.0 :pad-x 9.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e)
                          (egaf-update app :alert-sound #'not)
                          (egaf-market-api-save-settings app)))
             (egaf-market-ui--chip
              "macOS 通知" :id 'mkt-set-al-os :st st
              :active al-os :filled-idle t :dot t
              :height 26.0 :pad-x 9.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e)
                          (egaf-update app :alert-os-notify #'not)
                          (egaf-market-api-save-settings app)))
             (egaf-market-ui--chip
              "Telegram 推送" :id 'mkt-set-al-tg :st st
              :active al-tg :filled-idle t :dot t
              :height 26.0 :pad-x 9.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e)
                          (egaf-update app :alert-telegram #'not)
                          (egaf-market-api-save-settings app)))
             (egaf-market-ui--chip
              "底部突破 AI 自动推送" :id 'mkt-set-auto-breakout :st st
              :active (egaf-get app :auto-breakout-push nil) :filled-idle t :dot t
              :height 26.0 :pad-x 9.0 :radius 5.0 :font-size 11.0
              :tooltip "定时扫描本地形态库评分 ≥ 85 的底部放量突破标的，经客观量价与基本面复核后推送（每日同股去重）"
              :on-click (lambda (_e)
                          (egaf-update app :auto-breakout-push #'not)
                          (egaf-market-api-save-settings app))))
           :description "默认开启应用内弹窗与 macOS 系统通知；按需开启 Telegram 手机端外推 (依赖本地 pi-skill telegram)"
           :style st)
          (egaf-ui-settings-row
           "长桥 LongPort OpenAPI 通道"
           (egaf-ui-button (if broker-ok "更新长桥凭据…" "配置长桥凭据…")
                        :id 'mkt-set-broker :variant 'secondary :size 'xs
                        :on-click (lambda (_e) (egaf-market-configure-broker)))
           :badge (if broker-ok "已连接" "模拟盘模式")
           :description "可选接入长桥证券实盘接口，凭据以 0600 权限独立保存在本地 broker.json"
           :style st)
          (let* ((dbs (egaf-get app :db-stats))
                 (sync-st (egaf-get app :data-sync-status))
                 (sync-run (egaf-get app :data-sync-running))
                 (sync-prog (egaf-get app :data-sync-progress))
                 (sync-scope (egaf-get app :data-sync-scope "watchlist"))
                 (prog-done (or (plist-get sync-prog :done) 0))
                 (prog-tot (max 1 (or (plist-get sync-prog :total) 1)))
                 (prog-pct (min 100 (max 0 (or (plist-get sync-prog :pct)
                                               (round (* 100.0 (/ (float prog-done) prog-tot)))))))
                 (prog-sym (or (plist-get sync-prog :symbol) ""))
                 (needs-sync (plist-get sync-st :needs_sync))
                 (unsynced-n (or (plist-get sync-st :unsynced_count) 0))
                 (miss-days (or (plist-get sync-st :missing_trade_days) 0))
                 (cov-from (or (plist-get dbs :coverage_from) ""))
                 (cov-to (or (plist-get dbs :coverage_to) "")))
            (egaf-ui-settings-row
             "本地 egaf-db 行情仓与盘后数据下载"
             (egaf-vstack :gap 6.0 :align 'end
               (egaf-hstack :gap 5.0 :align 'center :justify 'end :wrap t
                 (cl-loop
                  for pair in '(("watchlist"    . "自选与持仓多周期")
                                ("core_indices" . "核心300股日线")
                                ("all_cn"       . "全市场A股日线"))
                  collect
                  (let ((sk (car pair))
                        (slbl (cdr pair)))
                    (egaf-market-ui--chip
                     slbl :id (intern (format "mkt-set-sync-scope-%s" sk))
                     :st st :active (equal sync-scope sk) :filled-idle t
                     :height 24.0 :pad-x 8.5 :radius 4.5 :font-size 10.5
                     :on-click (lambda (_e)
                                 (unless sync-run
                                   (egaf-set app :data-sync-scope sk)))))))
               (egaf-hstack :gap 5.0 :align 'center :justify 'end :wrap t
                 (egaf-ui-button
                  (if sync-run
                      (if sync-prog
                          (format "下载中 %d/%d (%d%%)…" prog-done prog-tot prog-pct)
                        "正在盘后下载…")
                    (cond
                     ((equal sync-scope "all_cn") "开始全市场下载")
                     ((equal sync-scope "core_indices") "下载核心300股")
                     (needs-sync (format "增量补全 (%d只)" unsynced-n))
                     (t "开始盘后下载")))
                  :id 'mkt-set-sync-now
                  :variant (if (or needs-sync (not (equal sync-scope "watchlist")))
                               'primary
                             'secondary)
                  :size 'xs
                  :disabled sync-run
                  :on-click (lambda (_e)
                              (egaf-market-api-data-sync-run app sync-scope)))
                 (when sync-run
                   (egaf-ui-button
                    "停止下载" :id 'mkt-set-sync-cancel :variant 'danger :size 'xs
                    :on-click (lambda (_e)
                                (egaf-market-api-data-sync-cancel app))))
                 (egaf-ui-button "数据维护中心…" :id 'mkt-set-open-dl-modal :variant 'secondary :size 'xs
                              :on-click (lambda (_e) (egaf-market-ui-open-data-download app)))
                 (egaf-market-ui--chip
                  "收盘提醒" :id 'mkt-set-post-remind :st st
                  :active (egaf-get app :post-market-remind t) :filled-idle t :dot t
                  :height 24.0 :pad-x 8.0 :radius 4.5 :font-size 10.5
                  :on-click (lambda (_e)
                              (egaf-update app :post-market-remind #'not)
                              (egaf-market-api-save-settings app)))
                 (egaf-market-ui--chip
                  "自动补全" :id 'mkt-set-auto-sync :st st
                  :active auto-sync :filled-idle t :dot t
                  :height 24.0 :pad-x 8.0 :radius 4.5 :font-size 10.5
                  :on-click (lambda (_e)
                              (egaf-update app :auto-sync-data #'not)
                              (egaf-market-api-save-settings app)))
                 (egaf-ui-button "清理缓存" :id 'mkt-set-db-prune :variant 'ghost :size 'xs
                              :on-click (lambda (_e) (egaf-market-api-db-prune app 30))))
               (when sync-run
                 (egaf-hstack :width 'fill :max-width 360.0 :gap 8.0 :align 'center
                   (egaf-hstack :flex 1.0 :height 6.0 :radius 3.0 :overflow 'hidden
                                :bg (egaf-style-get st :track)
                     (egaf-box :flex (max 0.02 (/ (float prog-pct) 100.0))
                               :height 'fill :bg (egaf-style-get st :accent))
                     (egaf-box :flex (max 0.001 (- 1.0 (/ (float prog-pct) 100.0)))
                               :height 'fill))
                   (egaf-text (format "%d%% %s" prog-pct prog-sym)
                              :size 9.8 :font nfont
                              :color (egaf-style-get st :text-secondary)))))
             :badge (if (plist-get dbs :available)
                        (format "%.1f KB" (or (plist-get dbs :size_kb) 0.0))
                      "egaf-db WAL")
             :description
             (if (plist-get dbs :available)
                 (format "行级永久 K 线 %d 根 (%d 只标的%s) · %s · 逐笔 %d 日 · F9 %d 只 · AI 研判 %d 篇 · 数据集 %d 份"
                         (or (plist-get dbs :ohlcv_rows) (plist-get dbs :daily_bars_total) 0)
                         (or (plist-get dbs :cached_symbols) 0)
                         (if (and (not (string-empty-p cov-from)) (not (string-empty-p cov-to)))
                             (format " · %s~%s" cov-from cov-to)
                           "")
                         (cond (sync-run "正在后台并发下载日线并跳过已对齐标的…")
                               (needs-sync (format "检测到差 %d 个交易日 (%d 只待补齐)" miss-days unsynced-n))
                               (t "已对齐最新交易日 (历史零网络直读 · 支撑离线形态选股)"))
                         (or (plist-get dbs :ticks_entries) 0)
                         (or (plist-get dbs :f9_entries) 0)
                         (or (plist-get dbs :ai_entries) 0)
                         (or (plist-get dbs :dataset_entries) 0))
               "基于 egaf-db (SQLite WAL WITHOUT ROWID) 永久存储已收盘历史 K 线、公告、财务与复盘数据集，后续查看与形态选股 0 网络毫秒直读")
             :style st))
          (let* ((sync-dir (or (egaf-get app :sync-dir) (egaf-market-api-sync-dir)))
                 (local-dir (egaf-market-api--state-dir))
                 (custom-sync-p (not (or (equal (directory-file-name sync-dir)
                                                (directory-file-name local-dir))
                                         (ignore-errors (file-equal-p sync-dir local-dir))))))
            (egaf-ui-settings-row
             "多端云盘同步目录 (坚果云 / OneDrive / iCloud / Syncthing)"
             (egaf-hstack :gap 6.0 :align 'center :wrap t
               (unless noninteractive
                 (egaf-ui-button
                  "选择同步目录…" :id 'mkt-set-sync-dir-pick :variant 'secondary :size 'xs
                  :on-click
                  (lambda (_e)
                    (egaf-call-with-minibuffer
                     app
                     (lambda ()
                       (let ((picked (ignore-errors
                                       (read-directory-name
                                        "选择多端云盘同步目录 (坚果云/OneDrive/iCloud/Syncthing): "
                                        (file-name-as-directory sync-dir) nil nil))))
                         (when (and (stringp picked)
                                    (not (string-empty-p (string-trim picked)))
                                    (egaf-live-p app))
                           (egaf-market-api-set-sync-directory app picked))))))))
               (when custom-sync-p
                 (egaf-ui-button
                  "恢复本机默认" :id 'mkt-set-sync-dir-reset :variant 'ghost :size 'xs
                  :on-click (lambda (_e)
                              (egaf-market-api-set-sync-directory app nil)))))
             :badge (if custom-sync-p "云同步开启" "本机默认")
             :description
             (format "当前同步目录: %s (仅同步自选/分组/实盘持仓/模拟账本/预警/画线/随手记 5 类个人动态交易数据；界面偏好由 Elisp 同源管理，大容量 market.sqlite 保留在本机 %s)"
                     (abbreviate-file-name sync-dir)
                     (abbreviate-file-name local-dir))
             :style st))
          (egaf-ui-settings-row
           "券商自选股零登录导入与备份"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (egaf-ui-button "导入东财/通达信自选 (.dat/.blk/.ebk)…"
                          :id 'mkt-set-wl-import :variant 'secondary :size 'xs
                          :on-click (lambda (_e) (egaf-market-ui-open-watchlist-io app 'import)))
             (egaf-ui-button "导出自选备份…"
                          :id 'mkt-set-wl-export :variant 'ghost :size 'xs
                          :on-click (lambda (_e) (egaf-market-ui-open-watchlist-io app 'export))))
           :description "支持东方财富 PC 本地自选文件 (.dat)、通达信板块 (.ebk/.blk/.sel)、CSV 与剪贴板代码一键去重合并"
           :style st)
          (let ((ninfo (unless (eq egfx-default-backend 'mock)
                         (egaf-market-api-node-info))))
            (egaf-ui-settings-row
             "运行环境与多源行情连通体检"
             (egaf-ui-button "诊断环境与行情源延迟…" :id 'mkt-set-env-check :variant 'secondary :size 'xs
                          :on-click (lambda (_e) (egaf-market-ui-open-env-check app)))
             :badge (cond ((eq egfx-default-backend 'mock) "Mock")
                          ((plist-get ninfo :ok)
                           (format "Node %s" (or (plist-get ninfo :version) "18+")))
                          (t "需 Node 18+"))
             :description (format "本机状态目录: %s (market.sqlite / snapshot.json / 0600 凭据)"
                                  (abbreviate-file-name (egaf-market-api--state-dir)))
             :style st)))

         ;; Section 5: Integrated AI Research Engine & Model Configuration
         (egaf-market-ui-render-ai-settings-section app st vw))))))


;;;; Interactive Market Breadth & 11-Bucket Distribution Popover

(egaf-defcomponent egaf-market-breadth-hist-chart (&key buckets total up-color down-color
                                                        on-pick (height 186.0) key)
  "Render interactive 9-bucket A-share rise/fall distribution GPU bar chart."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (hv-sig (egaf-use-signal :hv nil))
         (hv (egaf-sig-get hv-sig))
         (geom-ref (egaf-use-ref :geom (list nil)))
         (ord-buckets (if (and (consp buckets)
                               (equal (plist-get (car buckets) :dir) "down"))
                          (reverse buckets)
                        buckets)))
    (egaf-vector
     :key (or key 'breadth-hist-vec) :id 'mkt-breadth-hist-vec
     :width 'fill :height height :view-box 'pixel
     :cursor (if on-pick 'hand 'crosshair)
     :on-pointer-move
     (lambda (ev)
       (let ((lx (plist-get ev :local-x))
             (ly (plist-get ev :local-y)))
         (when (and (numberp lx) (numberp ly))
           (egaf-sig-set hv-sig (cons (float lx) (float ly))))))
     :on-hover
     (lambda (ev)
       (when (eq (plist-get ev :type) 'hover-leave)
         (egaf-sig-set hv-sig nil)))
     :on-click
     (lambda (ev)
       (when (and (functionp on-pick) (consp ord-buckets))
         (let* ((lx (float (or (plist-get ev :local-x)
                               (car-safe (egaf-sig-get hv-sig))
                               0.0)))
                (g (car (egaf-untracked (egaf-value geom-ref))))
                (pad-x (or (car-safe g) 12.0))
                (step (max 1.0 (float (or (cdr-safe g) 64.0))))
                (n (length ord-buckets))
                (idx (min (1- n) (max 0 (floor (/ (- lx pad-x) step)))))
                (hit (nth idx ord-buckets)))
           (when hit
             (funcall on-pick hit)))))
     :render
     (lambda (w h)
       (let* ((buckets ord-buckets)
              (n (length buckets))
              (cmds nil)
              (pad-x 12.0)
              (pad-t 20.0)
              (pad-b 24.0)
              (pw (max 60.0 (- w (* 2 pad-x))))
              (ph (max 40.0 (- h pad-t pad-b)))
              (base-y (+ pad-t ph))
              (muted (egaf-style-get st :text-muted))
              (sec-col (egaf-style-get st :text-secondary))
              (grid (egaf-style-get st :border-subtle))
              (tot (max 1 (float (or total 1)))))
         (when (> n 0)
           (setcar (egaf-untracked (egaf-value geom-ref))
                   (cons pad-x (/ pw (float n)))))
         (push (list :line :x1 pad-x :y1 base-y :x2 (+ pad-x pw) :y2 base-y
                     :stroke grid :line-width 1.0)
               cmds)
         (when (> n 0)
           (let* ((vmax (max 1.0 (float (apply #'max 1
                                               (mapcar (lambda (b) (or (plist-get b :count) 0))
                                                       buckets)))))
                  (step (/ pw (float n)))
                  (bw (max 16.0 (min 34.0 (* step 0.62))))
                  (h-idx (when hv
                           (min (1- n) (max 0 (floor (/ (- (car hv) pad-x) (max 1.0 step))))))))
             (cl-loop
              for b in buckets for i from 0
              for cnt = (or (plist-get b :count) 0)
              for dir = (or (plist-get b :dir) "flat")
              for col = (cond ((equal dir "up") up-color)
                              ((equal dir "down") down-color)
                              (t muted))
              for cx = (+ pad-x (* i step) (* 0.5 step))
              ;; Mild power scaling (`0.78') keeps tail extremes visible alongside -2~+2% peaks
              for frac = (if (> cnt 0)
                             (expt (/ (float cnt) vmax) 0.78)
                           0.0)
              for bh = (if (> cnt 0) (max 4.0 (* ph frac)) 1.5)
              for by = (- base-y bh)
              for ext-p = (plist-get b :extreme)
              for hot-p = (and h-idx (= i h-idx)) do
              (when hot-p
                (push (list :rect :x (- cx (* 0.5 step) -2.0) :y (- pad-t 4.0)
                            :w (- step 4.0) :h (+ ph 6.0) :radius 4.0
                            :fill (egaf-color-alpha col 0.08))
                      cmds))
              (push (list :rect :x (- cx (* 0.5 bw)) :y by :w bw :h bh :radius 3.0
                          :fill (egaf-color-alpha col (cond (hot-p 0.98)
                                                            (ext-p 0.92)
                                                            (t 0.78))))
                    cmds)
              (push (list :text :x cx :y (max 9.0 (- by 6.0))
                          :text (format "%d" cnt)
                          :size 9.5 :font nfont
                          :weight (if hot-p 'bold 'medium)
                          :color (if (equal dir "flat") sec-col col)
                          :align 'center :valign 'bottom)
                    cmds)
              (push (list :text :x cx :y (- h 7.0)
                          :text (or (plist-get b :short) (plist-get b :label) "")
                          :size 9.5 :font nfont
                          :weight (if hot-p 'bold 'normal)
                          :color (if hot-p (egaf-style-get st :text) muted)
                          :align 'center :valign 'middle)
                    cmds))
             (when (and hv h-idx)
               (let* ((b (nth h-idx buckets))
                      (cnt (or (plist-get b :count) 0))
                      (dir (or (plist-get b :dir) "flat"))
                      (col (cond ((equal dir "up") up-color)
                                 ((equal dir "down") down-color)
                                 (t sec-col)))
                      (cx (+ pad-x (* h-idx step) (* 0.5 step)))
                      (share (* 100.0 (/ (float cnt) tot))))
                 (dolist (c (egaf-market-ui--hover-tooltip-cmds
                             st cx (cdr hv) w h
                             (list (list (format "涨跌幅区间: %s" (or (plist-get b :label) ""))
                                         (egaf-style-get st :text) 'bold)
                                   (list (format "个股家数: %d 家 (占比 %.1f%%)" cnt share)
                                         col 'bold))
                             cx pad-t base-y))
                   (push c cmds))))))
         (nreverse cmds))))))

(defun egaf-market-ui--render-breadth-ratio-bar (st up-n fl-n dn-n up-col dn-col &optional compact-p id)
  "Render EastMoney-style 3-segment proportional horizontal `上涨 · 平盘 · 下跌' bar."
  (let* ((tot (max 1 (+ (max 0 up-n) (max 0 fl-n) (max 0 dn-n))))
         (nfont (egaf-market-ui--num-font st))
         (flat-col (egaf-color-alpha (egaf-style-get st :text-muted) 0.72))
         (sec-col (egaf-style-get st :text-secondary))
         (bar-h (if compact-p 5.5 7.5))
         (tot-h (if compact-p 20.0 28.0)))
    (egaf-vector
     :key (format "br-ratio-%s-%d-%d-%d" (if compact-p "c" "f") up-n fl-n dn-n)
     :id (or id (if compact-p 'mkt-float-breadth-ratio-bar 'mkt-breadth-ratio-bar))
     :width 'fill :height tot-h :view-box 'pixel :pointer-events 'none
     :render
     (lambda (w _h)
       (let* ((pad-x (if compact-p 8.0 10.0))
              (pw (max 60.0 (- w (* 2.0 pad-x))))
              (gap (if (> (+ (if (> up-n 0) 1 0)
                             (if (> fl-n 0) 1 0)
                             (if (> dn-n 0) 1 0))
                          1)
                       2.0
                     0.0))
              (seg-cnt (+ (if (> up-n 0) 1 0)
                          (if (> fl-n 0) 1 0)
                          (if (> dn-n 0) 1 0)))
              (avail (max 24.0 (- pw (* gap (max 0 (1- seg-cnt))))))
              (raw-uw (if (> up-n 0) (max 6.0 (* avail (/ (float up-n) tot))) 0.0))
              (raw-fw (if (> fl-n 0) (max 4.5 (* avail (/ (float fl-n) tot))) 0.0))
              (raw-dw (if (> dn-n 0) (max 6.0 (* avail (/ (float dn-n) tot))) 0.0))
              (sum-w (max 1.0 (+ raw-uw raw-fw raw-dw)))
              (scale (/ avail sum-w))
              (uw (* raw-uw scale))
              (fw (* raw-fw scale))
              (dw (* raw-dw scale))
              (y0 2.0)
              (rad (* 0.5 bar-h))
              (cur-x pad-x)
              (lbl-y (if compact-p 14.5 20.5))
              (fsz (if compact-p 8.6 10.0))
              (cmds nil))
         (when (> uw 0.5)
           (push (list :rect :x cur-x :y y0 :w uw :h bar-h :radius rad :fill up-col) cmds)
           (setq cur-x (+ cur-x uw gap)))
         (when (> fw 0.5)
           (push (list :rect :x cur-x :y y0 :w fw :h bar-h :radius 1.8 :fill flat-col) cmds)
           (setq cur-x (+ cur-x fw gap)))
         (when (> dw 0.5)
           (push (list :rect :x cur-x :y y0 :w dw :h bar-h :radius rad :fill dn-col) cmds))
         (push (list :text :x pad-x :y lbl-y
                     :text (if compact-p
                               (format "↑ 涨%d家" up-n)
                             (format "↑ 涨 %d家 (%.1f%%)" up-n (* 100.0 (/ (float up-n) tot))))
                     :size fsz :font nfont :weight 'bold :color up-col
                     :align 'left :valign 'middle)
               cmds)
         (push (list :text :x (* 0.5 w) :y lbl-y
                     :text (if compact-p
                               (format "平%d家" fl-n)
                             (format "平盘 %d家 (%.1f%%)" fl-n (* 100.0 (/ (float fl-n) tot))))
                     :size (if compact-p 8.4 9.6) :font nfont :weight 'medium :color sec-col
                     :align 'center :valign 'middle)
               cmds)
         (push (list :text :x (- w pad-x) :y lbl-y
                     :text (if compact-p
                               (format "跌%d家 ↓" dn-n)
                             (format "跌 %d家 (%.1f%%) ↓" dn-n (* 100.0 (/ (float dn-n) tot))))
                     :size fsz :font nfont :weight 'bold :color dn-col
                     :align 'right :valign 'middle)
               cmds)
         (nreverse cmds))))))

(defun egaf-market-ui-open-breadth-popover (app)
  "Open live EGAF GPU 3-Market Breadth, Volume Delta & 9-Bucket Histogram popup."
  (when (egaf-live-p app)
    (when (fboundp 'egaf-market-ui-close-hover-preview-card)
      (egaf-market-ui-close-hover-preview-card app t))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame))))
      (egaf-market-api-load-breadth app)
      (egaf-popup-open
       :name 'egaf-market-breadth
       :scrim-app app
       :parent-frame (egaf-market-ui--gui-parent-frame app)
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :placement 'center
       :width 688
       :height 468
       :state (list :opened t)
       :keymap
       (lambda (_papp popup)
         (let ((km (make-sparse-keymap)))
           (dolist (k '("<escape>" "C-g" "q"))
             (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
           km))
       :render
       (lambda (_papp st _vw _vh)
         (let* ((br (or (egaf-get app :breadth) '()))
                (nfont (egaf-market-ui--num-font st))
                (up-col (egaf-market-ui--up-color app st))
                (dn-col (egaf-market-ui--down-color app st))
                (up-n (or (plist-get br :up) 0))
                (dn-n (or (plist-get br :down) 0))
                (fl-n (or (plist-get br :flat) 0))
                (tot (max 1 (+ up-n dn-n fl-n)))
                (closed-p (not (null (plist-get br :is_closed))))
                (upd-str (or (plist-get br :updated_at)
                             (egaf-get app :updated-at "—")))
                (turn-yi (or (plist-get br :turnover_yi) 0))
                (d-yi (plist-get br :turnover_delta_yi))
                (d-pct (or (plist-get br :turnover_delta_pct)
                           (and (numberp d-yi) (> (- turn-yi d-yi) 10)
                                (* 100.0 (/ (float d-yi) (- turn-yi d-yi))))))
                (pred-yi (plist-get br :predicted_turnover_yi))
                (prev-txt (or (plist-get br :preview_turnover_text) ""))
                (avg60-yi (plist-get br :avg_60d_turnover_yi))
                (avg60-pct (plist-get br :avg_60d_delta_pct))
                (lu (plist-get br :limit_up))
                (ld (plist-get br :limit_down))
                (brk (plist-get br :broken_count))
                (seal (or (plist-get br :seal_rate_text) ""))
                (avg-r (plist-get br :avg_rise_pct))
                (em-score (or (plist-get br :emotion_score)
                              (plist-get br :market_degree)))
                (em-lbl (or (and (stringp (plist-get br :emotion_label))
                                 (not (string-empty-p (plist-get br :emotion_label)))
                                 (plist-get br :emotion_label))
                            (and (numberp em-score)
                                 (cond ((>= em-score 80) "沸腾")
                                       ((>= em-score 60) "升温")
                                       ((>= em-score 40) "平稳")
                                       ((>= em-score 20) "降温")
                                       (t "冰点")))))
                (buckets (plist-get br :buckets))
                (d-col (cond ((and (numberp d-yi) (> d-yi 0.01)) up-col)
                             ((and (numberp d-yi) (< d-yi -0.01)) dn-col)
                             (t (egaf-style-get st :text-secondary))))
                (avg60-col (cond ((and (numberp avg60-pct) (> avg60-pct 0.01)) up-col)
                                 ((and (numberp avg60-pct) (< avg60-pct -0.01)) dn-col)
                                 (t (egaf-style-get st :text-secondary))))
                (vol-verb (cond ((and (numberp d-yi) (> d-yi 0.01))
                                 (format "放量 %d亿%s"
                                         (round (abs d-yi))
                                         (if (numberp d-pct)
                                             (format " %.2f%%" (abs d-pct))
                                           "")))
                                ((and (numberp d-yi) (< d-yi -0.01))
                                 (format "缩量 %d亿%s"
                                         (round (abs d-yi))
                                         (if (numberp d-pct)
                                             (format " %.2f%%" (abs d-pct))
                                           "")))
                                (t "持平"))))
           (egaf-vstack :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             ;; Header
             (egaf-hstack :width 'fill :height 40.0 :padding '(0 14) :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-text "沪深京三市市场概况与涨跌分布" :size 13.0 :weight 'bold
                            :color (egaf-style-get st :text))
                 (when (numberp avg-r)
                   (list
                    (egaf-market-ui--meta-sep st 11.0)
                    (egaf-text (format "全市场均值 %s" (egaf-market-ui--fmt-pct avg-r))
                               :size 10.5 :font nfont :weight 'medium
                               :color (egaf-market-ui--delta-color app st avg-r)))))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-text (format "%s · %s"
                                    (if closed-p "休市定格" "实时同步")
                                    upd-str)
                            :size 10.0 :font nfont :color (egaf-style-get st :text-muted))
                 (egaf-ui-button "关闭 ESC" :id 'mkt-breadth-close :variant 'ghost :size 'xs
                              :on-click (lambda (_e)
                                          (when-let* ((p (egaf-popup-active)))
                                            (egaf-popup-close p))))))
             ;; Body
             (egaf-vstack :width 'fill :flex 1.0 :padding '(12 14) :gap 10.0
               ;; 4 EastMoney-Parity KPI Summary Cards: 涨跌分布 | 三市成交总额 | 近60日平均 | 市场情绪与涨跌停
               (egaf-grid :cols '((:fr 1.08) (:fr 1.12) (:fr 1.12) (:fr 1.12)) :gap 8.0 :width 'fill
                 ;; Card 1: 涨跌分布 4759:110:711
                 (egaf-vstack :padding '(8 10) :gap 3.0 :radius 5.0
                              :bg (egaf-style-get st :bg-subtle)
                              :border (list 1.0 (egaf-style-get st :border-subtle))
                   (egaf-text "涨跌分布" :size 10.0 :color (egaf-style-get st :text-muted))
                   (egaf-hstack :id 'mkt-breadth-ud-ratio :gap 1.5 :align 'baseline
                     (egaf-text (format "%d" up-n) :size 14.5 :font nfont :weight 'bold :color up-col)
                     (egaf-text ":" :size 12.5 :font nfont :color (egaf-style-get st :text-muted))
                     (egaf-text (format "%d" fl-n) :size 14.5 :font nfont :weight 'bold
                                :color (egaf-style-get st :text-secondary))
                     (egaf-text ":" :size 12.5 :font nfont :color (egaf-style-get st :text-muted))
                     (egaf-text (format "%d" dn-n) :size 14.5 :font nfont :weight 'bold :color dn-col))
                   (egaf-text (format "沪深京 A 股 %d 家 (含 ST)" tot)
                              :size 9.5 :font nfont :color (egaf-style-get st :text-muted)))
                 ;; Card 2: 三市成交总额 & 较前一日同期 放量 608亿 4.83%
                 (egaf-vstack :padding '(8 10) :gap 3.0 :radius 5.0
                              :bg (egaf-style-get st :bg-subtle)
                              :border (list 1.0 (egaf-style-get st :border-subtle))
                   (egaf-text "三市成交总额" :size 10.0 :color (egaf-style-get st :text-muted))
                   (egaf-text (if (> turn-yi 0) (format "%d亿" (round turn-yi)) "—")
                              :size 15.0 :font nfont :weight 'bold
                              :color (egaf-style-get st :text))
                   (egaf-text (format "较前一日同期 %s" vol-verb)
                              :size 9.5 :font nfont :weight 'medium :color d-col :ellipsis t))
                 ;; Card 3: 预测成交总额 & 近60日平均 15773亿 -16.40%
                 (egaf-vstack :padding '(8 10) :gap 3.0 :radius 5.0
                              :bg (egaf-style-get st :bg-subtle)
                              :border (list 1.0 (egaf-style-get st :border-subtle))
                   (egaf-text "近 60 日平均成交" :size 10.0 :color (egaf-style-get st :text-muted))
                   (egaf-hstack :gap 5.0 :align 'baseline
                     (egaf-text (if (and (numberp avg60-yi) (> avg60-yi 0))
                                    (format "%d亿" (round avg60-yi))
                                  (cond ((and (numberp pred-yi) (> pred-yi 0))
                                         (format "%d亿" (round pred-yi)))
                                        ((not (string-empty-p prev-txt)) prev-txt)
                                        (t "—")))
                                :size 15.0 :font nfont :weight 'bold
                                :color (egaf-style-get st :text))
                     (when (numberp avg60-pct)
                       (egaf-text (format "%+.2f%%" avg60-pct)
                                  :size 10.5 :font nfont :weight 'bold :color avg60-col)))
                   (egaf-text (format "预测成交总额 %s"
                                      (cond ((and closed-p (> turn-yi 0))
                                             (format "%d亿" (round turn-yi)))
                                            ((and (numberp pred-yi) (> pred-yi 0))
                                             (format "%d亿" (round pred-yi)))
                                            ((not (string-empty-p prev-txt)) prev-txt)
                                            (t "—")))
                              :size 9.5 :font nfont :color (egaf-style-get st :text-muted) :ellipsis t))
                 ;; Card 4: 市场情绪 68 升温 & 涨停 80 / 跌停 28
                 (egaf-vstack :padding '(8 10) :gap 3.0 :radius 5.0
                              :bg (egaf-style-get st :bg-subtle)
                              :border (list 1.0 (egaf-style-get st :border-subtle))
                   (egaf-hstack :justify 'between :align 'center :width 'fill
                     (egaf-text "市场情绪" :size 10.0 :color (egaf-style-get st :text-muted))
                     (when (numberp em-score)
                       (egaf-text (format "%d %s" (round em-score) (or em-lbl ""))
                                  :size 11.0 :font nfont :weight 'bold
                                  :color (cond ((>= em-score 60) up-col)
                                               ((<= em-score 35) dn-col)
                                               (t (egaf-style-get st :text-secondary))))))
                   (egaf-hstack :gap 8.0 :align 'center
                     (egaf-text (if (numberp lu) (format "涨停 %d" lu) "涨停 —")
                                :size 12.5 :font nfont :weight 'bold :color up-col)
                     (egaf-text (format "跌停 %s" (if (numberp ld) (number-to-string ld) "—"))
                                :size 12.5 :font nfont :weight 'bold :color dn-col))
                   (egaf-text (format "封板 %s%s"
                                      (if (not (string-empty-p seal)) seal "—")
                                      (if (numberp brk) (format " · 炸板 %d" brk) ""))
                              :size 9.5 :font nfont :color (egaf-style-get st :text-muted))))
               ;; 9-Bucket Distribution Histogram + EastMoney 3-Segment Rise/Flat/Fall Bar
               (egaf-vstack :width 'fill :flex 1.0 :padding '(8 10 8 10) :gap 6.0 :radius 5.0
                            :bg (egaf-style-get st :bg)
                            :border (list 1.0 (egaf-style-get st :border))
                 (egaf-hstack :width 'fill :justify 'between :align 'center
                   (egaf-text "沪深京三市涨跌幅分布 · 点击任意柱体直达选股查看该区间全部 A 股"
                              :size 11.0 :weight 'bold
                              :color (egaf-style-get st :text))
                   (egaf-text "东方财富沪深京全口径"
                              :size 9.8 :color (egaf-style-get st :text-muted)))
                 (if (consp buckets)
                     (list
                      (egaf-market-breadth-hist-chart
                       :key 'mkt-breadth-hist :buckets buckets :total tot
                       :up-color up-col :down-color dn-col :height 180.0
                       :on-pick
                       (lambda (bkt)
                         (when-let* ((bid (plist-get bkt :id)))
                           (when-let* ((p (egaf-popup-active)))
                             (egaf-popup-close p))
                           (egaf-set app :tab 'screener)
                           (egaf-market-api-load-screener
                            app (list :preset "all_cn"
                                      :pct_bucket bid
                                      :board_code nil
                                      :board_name nil)))))
                      (egaf-market-ui--render-breadth-ratio-bar
                       st up-n fl-n dn-n up-col dn-col nil 'mkt-breadth-ratio-bar))
                   (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
                     (egaf-text "正在同步全市场涨跌分布数据…" :size 11.0
                                :color (egaf-style-get st :text-muted))))))
             ;; Footer quick jump links
             (egaf-hstack :width 'fill :height 38.0 :padding '(0 14) :justify 'between :align 'center
                          :bg (egaf-style-get st :bg-subtle)
                          :border-top (list 1.0 (egaf-style-get st :border))
               (egaf-text "按 ESC 或点击空白处关闭 · 盘中随行情自动刷新"
                          :size 10.0 :color (egaf-style-get st :text-muted))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-ui-button "行业板块热力图 ›" :id 'mkt-breadth-go-boards :variant 'secondary :size 'xs
                              :on-click (lambda (_e)
                                          (when-let* ((p (egaf-popup-active)))
                                            (egaf-popup-close p))
                                          (egaf-market-ui-switch-tab app 'boards)))
                 (egaf-ui-button "涨停连板复盘 ›" :id 'mkt-breadth-go-limitup :variant 'secondary :size 'xs
                              :on-click (lambda (_e)
                                          (when-let* ((p (egaf-popup-active)))
                                            (egaf-popup-close p))
                                          (egaf-set app :review-sub 'limitup)
                                          (egaf-market-ui-switch-tab app 'review)
                                          (egaf-market-api-load-review app "limitup"))))))))))))


;;;; Full-Day Intraday `F1 成交明细' & `F2 分价表' Virtualized GPU Modal

(defun egaf-market-ui-open-ticks-modal (app &optional initial-tab)
  "Open centered EGAF GPU full-day `F1' ticks & `F2' price levels modal on APP.
INITIAL-TAB selects `ticks' (`F1', default) or `levels' (`F2')."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (kl (egaf-untracked (egaf-get app :kline)))
           (q (or (egaf-untracked (egaf-get app :live-quote))
                  (and (equal sym (plist-get kl :symbol)) (plist-get kl :quote))
                  (cl-find sym (egaf-untracked (egaf-get app :watchlist))
                           :test #'equal :key (lambda (r) (plist-get r :symbol)))))
           (nm (or (plist-get q :name) sym))
           (init-sub (if (eq initial-tab 'levels) 'levels 'ticks))
           (seed-f1
            (or (let ((fd (egaf-untracked (egaf-get app :f1-data))))
                  (and (consp fd) (equal (plist-get fd :symbol) sym) fd))
                (cdr (egaf-market-api--cache-get client (format "f1:%s" sym)))
                (cdr (egaf-market-api--read-local-dataset (format "f1:%s" sym)))))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame)))
           (pop
            (egaf-popup-open
             :name 'egaf-market-ticks
             :scrim-app app
             :parent-frame (egaf-market-ui--gui-parent-frame app)
             :anchor-window src-win
             :palette pal
             :aesthetic 'modern
             :style-overrides ovr
             :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
             :placement 'center
             :width 728
             :height 520
             :state (list :sub init-sub
                          :filter 'all
                          :scroll-wrap (egaf-untracked (egaf-get app :scroll-wrap nil))
                          :newest-first (eq (egaf-untracked (egaf-get app :tick-order 'bottom)) 'top)
                          :level-sort 'vol
                          :selected-idx nil
                          :loading (null seed-f1)
                          :data seed-f1)
             :keymap
             (lambda (papp popup)
               (let ((km (make-sparse-keymap)))
                 (dolist (k '("<escape>" "C-g" "q"))
                   (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
                 (define-key km (kbd "<f1>") (lambda () (interactive) (egaf-set papp :sub 'ticks)))
                 (define-key km (kbd "<f2>") (lambda () (interactive) (egaf-set papp :sub 'levels)))
                 km))
             :render
             (lambda (papp st _vw _vh)
               (let* ((sub (egaf-get papp :sub 'ticks))
                      (flt (egaf-get papp :filter 'all))
                      (newest-p (egaf-get papp :newest-first t))
                      (lv-sort (egaf-get papp :level-sort 'vol))
                      (loading (egaf-get papp :loading nil))
                      (d (egaf-get papp :data))
                      (nfont (egaf-market-ui--num-font st))
                      (up-col (egaf-market-ui--up-color app st))
                      (dn-col (egaf-market-ui--down-color app st))
                      (prev (or (plist-get d :prev_close) (plist-get q :prev_close) 0.0))
                      (dec (egaf-market-ui--price-decimals
                            (or (plist-get q :last) prev)
                            (or (plist-get d :decimals) (plist-get q :decimals))))
                      (px-col (lambda (p)
                                (cond ((not (and (numberp p) (numberp prev) (> prev 0)))
                                       (egaf-style-get st :text))
                                      ((> p (+ prev 1e-4)) up-col)
                                      ((< p (- prev 1e-4)) dn-col)
                                      (t (egaf-style-get st :text)))))
                      (raw-ticks (plist-get d :ticks))
                      (filtered-ticks
                       (cl-remove-if-not
                        (lambda (tk)
                          (let ((amt (float (or (plist-get tk :amount) 0.0)))
                                (tm (or (plist-get tk :time) "")))
                            (pcase flt
                              ('big50  (>= amt 500000.0))
                              ('big100 (>= amt 1000000.0))
                              ('open   (string< tm "09:35:00"))
                              ('close  (not (string< tm "14:30:00")))
                              (_       t))))
                        raw-ticks))
                      (disp-ticks
                       (let ((ordered (if newest-p (reverse filtered-ticks) filtered-ticks)))
                         (cl-loop for tk in ordered for i from 0
                                  collect (plist-put (copy-sequence tk) :_idx i))))
                      (raw-levels (copy-sequence (plist-get d :price_levels)))
                      (sorted-levels
                       (if (eq lv-sort 'vol)
                           (sort raw-levels (lambda (a b)
                                              (> (or (plist-get a :vol) 0)
                                                 (or (plist-get b :vol) 0))))
                         raw-levels))
                      (levels (cl-loop for lv in sorted-levels for i from 0
                                       collect (plist-put (copy-sequence lv) :_idx i)))
                      (max-lv-vol
                       (max 1.0 (float (apply #'max 1
                                              (mapcar (lambda (x) (or (plist-get x :vol) 0))
                                                      levels))))))
                 (egaf-vstack :width 'fill :height 'fill
                              :bg (egaf-style-get st :surface)
                              :border (list 1.0 (egaf-style-get st :border-strong))
                              :radius 8.0 :overflow 'hidden
                   ;; Header
                   (egaf-hstack :width 'fill :height 42.0 :padding '(0 14)
                                :justify 'between :align 'center
                                :bg (egaf-style-get st :surface-chrome)
                                :border-bottom (list 1.0 (egaf-style-get st :border))
                     (egaf-hstack :gap 8.0 :align 'center
                       (egaf-text (or (plist-get d :name) nm) :size 13.0 :weight 'bold
                                  :color (egaf-style-get st :text))
                       (egaf-text (egaf-market-ui--short-code sym) :size 10.5 :font nfont
                                  :color (egaf-style-get st :text-muted))
                       (when-let* ((td (plist-get d :trade_date)))
                         (list
                          (egaf-market-ui--meta-sep st 10.5)
                          (egaf-market-ui--meta-label td :variant 'muted :size 10.5 :font nfont :style st)))
                       (egaf-ui-segmented
                        '((ticks  "F1 成交明细")
                          (levels "F2 分价表"))
                        :bind :sub
                        :id 'mkt-ticks-tabs :height 26.0 :item-width 88.0))
                     (egaf-hstack :gap 6.0 :align 'center
                       (egaf-ui-button
                        (if loading "同步中…" "刷新")
                        :id 'mkt-ticks-refresh :variant 'secondary :size 'xs
                        :disabled loading
                        :on-click
                        (lambda (_e)
                          (egaf-set papp :loading t)
                          (egaf-market-api-load-f1-ticks
                           app sym t
                           (lambda (ok res _err)
                             (when (egaf-live-p papp)
                               (egaf-batch
                                 (egaf-set papp :loading nil)
                                 (when ok (egaf-set papp :data res))))))))
                       (egaf-ui-button
                        "关闭 ESC" :id 'mkt-ticks-close :variant 'ghost :size 'xs
                        :on-click (lambda (_e)
                                    (when-let* ((p (egaf-popup-active)))
                                      (egaf-popup-close p))))))
                   ;; Pure Semantic Read-Only Summary Strip (Zero button fills/borders on metrics)
                   (egaf-hstack :width 'fill :height 32.0 :padding '(0 14) :gap 10.0 :align 'center
                                :bg (egaf-style-get st :bg-subtle)
                                :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                     (egaf-text (format "全天共 %d 笔" (or (plist-get d :total_count) (length raw-ticks)))
                                :size 10.5 :font nfont :weight 'medium
                                :color (egaf-style-get st :text-secondary))
                     (egaf-market-ui--meta-sep st 10.5)
                     (egaf-text (format "主买外盘 %s手"
                                        (egaf-market-ui--fmt-compact (or (plist-get d :buy_vol) 0)))
                                :size 10.5 :font nfont :weight 'medium :color up-col)
                     (egaf-market-ui--meta-sep st 10.5)
                     (egaf-text (format "主卖内盘 %s手"
                                        (egaf-market-ui--fmt-compact (or (plist-get d :sell_vol) 0)))
                                :size 10.5 :font nfont :weight 'medium :color dn-col)
                     (egaf-market-ui--meta-sep st 10.5)
                     (let ((bnet (or (plist-get d :big_net_amt) 0.0)))
                       (egaf-text (format "≥50万大单净额 %s"
                                          (egaf-market-ui--fmt-signed-compact bnet))
                                  :size 10.5 :font nfont :weight 'bold
                                  :color (egaf-market-ui--delta-color app st bnet)))
                     (egaf-spacer)
                     (if (eq sub 'ticks)
                         (egaf-market-ui--chip
                          (if newest-p "↑ 最新在上" "↓ 最新在下")
                          :id 'mkt-ticks-order :st st :filled-idle t
                          :height 21.0 :pad-x 7.5 :font-size 10.0
                          :tooltip "点击切换逐笔排序方向（最新成交在最下方 / 最新成交在最上方）"
                          :on-click
                          (lambda (_e)
                            (let ((nxt (not (egaf-untracked (egaf-get papp :newest-first)))))
                              (egaf-set papp :newest-first nxt)
                              (when (egaf-live-p app)
                                (egaf-batch
                                  (egaf-set app :tick-order (if nxt 'top 'bottom))
                                  (egaf-set app :f5-tick-offset 0))
                                (egaf-market-api-save-settings-async app))
                              (egaf-refresh papp)
                              (ignore-errors
                                (egaf-scroll-to papp 'mkt-f1-ticks-scroll (if nxt 0.0 1e9))))))
                       (egaf-market-ui--chip
                        (if (eq lv-sort 'vol) "按量峰值 ↓" "按价位高低 ↓")
                        :id 'mkt-levels-order :st st :filled-idle t
                        :height 21.0 :pad-x 7.5 :font-size 10.0
                        :on-click (lambda (_e)
                                    (egaf-set papp :level-sort
                                              (if (eq lv-sort 'vol) 'price 'vol))))))
                   ;; Filter Bar (`F1' mode)
                   (when (eq sub 'ticks)
                     (egaf-hstack :width 'fill :height 30.0 :padding '(0 14) :gap 5.0 :align 'center
                                  :bg (egaf-style-get st :surface)
                                  :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                       (cl-loop
                        for pair in '((all    . "全部明细")
                                      (big50  . "大单 ≥50万")
                                      (big100 . "特大单 ≥100万")
                                      (open   . "早盘竞价/开盘")
                                      (close  . "尾盘 14:30+"))
                        collect
                        (let ((fid (car pair))
                              (lbl (cdr pair)))
                          (egaf-market-ui--chip
                           lbl :id (intern (format "mkt-tk-flt-%s" fid))
                           :st st :active (eq flt fid)
                           :height 21.0 :pad-x 8.0 :font-size 10.0
                           :on-click (lambda (_e) (egaf-set papp :filter fid)))))
                       (egaf-spacer)
                       (egaf-text (format "筛选命中 %d 笔" (length disp-ticks))
                                  :size 10.0 :font nfont
                                  :color (egaf-style-get st :text-muted))))
                   ;; Body Table (`F1' Virtualized Ticks or `F2' Price-by-Volume)
                   (if (eq sub 'levels)
                       (egaf-ui-data-table
                        :key 'mkt-f2-levels-dt :id 'mkt-f2-levels-table
                        :scroll-id 'mkt-f2-levels-scroll
                        :flex 1.0 :row-height 27.0 :row-id :_idx :bind :selected-idx
                        :rows levels
                        :empty-title (if loading "正在聚合全天分价成交量…" "当前标的暂无分价成交分布")
                        :columns
                        `((:key :price :title "成交价" :width 94.0 :align right :mono t
                           :render
                           ,(lambda (v _r _sel _s)
                              (egaf-box :width 'fill :height 25.0 :padding '(0 8)
                                        :align 'end :justify 'center
                                (egaf-text (egaf-market-ui--fmt-price v dec)
                                           :size 11.0 :font nfont :weight 'bold
                                           :color (funcall px-col v)))))
                          (:key :vol :title "成交量(手)" :width 96.0 :align right :mono t
                           :format ,(lambda (v _r) (format "%d" (round (or v 0)))))
                          (:key :ratio_pct :title "占比" :width 72.0 :align right :mono t
                           :format ,(lambda (v _r) (format "%.1f%%" (float (or v 0.0)))))
                          (:key :buy_vol :title "主买(红) / 主卖(绿) 筹码力度分布"
                           :width (:minmax 240.0 (:fr 1))
                           :render
                           ,(lambda (_v row _sel s)
                              (let* ((tot-v (max 1.0 (float (or (plist-get row :vol) 1))))
                                     (bv (float (or (plist-get row :buy_vol) 0)))
                                     (sv (float (or (plist-get row :sell_vol) 0)))
                                     (bar-tot (max 8.0 (* 232.0 (expt (/ tot-v max-lv-vol) 0.68))))
                                     (bw (* bar-tot (/ bv tot-v)))
                                     (sw (* bar-tot (/ sv tot-v))))
                                (egaf-hstack :width 'fill :height 25.0 :padding '(0 10)
                                             :gap 8.0 :align 'center
                                  (egaf-hstack :width bar-tot :height 9.0 :radius 2.0 :overflow 'hidden
                                               :bg (egaf-style-get s :track) :flex-shrink 0.0
                                    (when (> bw 0.5)
                                      (egaf-box :width bw :height 'fill :bg up-col))
                                    (when (> sw 0.5)
                                      (egaf-box :width sw :height 'fill :bg dn-col)))
                                  (egaf-text (format "买%d / 卖%d" (round bv) (round sv))
                                             :size 9.5 :font nfont
                                             :color (egaf-style-get s :text-muted)
                                             :ellipsis t)))))))
                     (egaf-ui-data-table
                      :key 'mkt-f1-ticks-dt :id 'mkt-f1-ticks-table
                      :scroll-id 'mkt-f1-ticks-scroll
                      :flex 1.0 :row-height 26.0 :row-id :_idx :bind :selected-idx
                      :rows disp-ticks
                      :empty-title (if loading "正在加载全天逐笔成交明细…" "无匹配筛选条件的逐笔成交")
                      :columns
                      `((:key :time :title "成交时间" :width 92.0 :mono t)
                        (:key :price :title "成交价" :width 106.0 :align right :mono t
                         :render
                         ,(lambda (v row _sel s)
                            (let* ((dir (plist-get row :dir))
                                   (dcol (cond ((equal dir "B") up-col)
                                               ((equal dir "S") dn-col)
                                               (t (egaf-style-get s :text-muted)))))
                              (egaf-hstack :width 'fill :height 24.0 :padding '(0 8)
                                           :gap 4.0 :justify 'end :align 'center
                                (egaf-text (egaf-market-ui--fmt-price v dec)
                                           :size 11.0 :font nfont :weight 'medium
                                           :color (funcall px-col v) :ellipsis nil)
                                (if (member dir '("B" "S"))
                                    (egaf-vector
                                     :width 10.0 :height 12.0 :view-box 'pixel
                                     :flex-shrink 0.0 :pointer-events 'none
                                     :render
                                     (lambda (_aw _ah)
                                       (egaf-market-ui--dir-arrow-cmds
                                        5.0 6.0 9.6 (equal dir "B") dcol)))
                                  (egaf-box :width 10.0 :height 12.0 :flex-shrink 0.0))))))
                        (:key :vol :title "现手" :width 88.0 :align right :mono t
                         :render
                         ,(lambda (v row _sel s)
                            (let* ((big-p (plist-get row :big))
                                   (dir (plist-get row :dir))
                                   (dcol (cond ((equal dir "B") up-col)
                                               ((equal dir "S") dn-col)
                                               (t (egaf-style-get s :text-secondary)))))
                              (egaf-box :width 'fill :height 24.0 :padding '(0 8)
                                        :align 'end :justify 'center
                                (egaf-text (format "%d" (round (or v 0)))
                                           :size 10.5 :font nfont
                                           :weight (if big-p 'bold 'normal)
                                           :color (if big-p dcol (egaf-style-get s :text)))))))
                        (:key :amount :title "成交额" :width 110.0 :align right :mono t
                         :format ,(lambda (v _r) (egaf-market-ui--fmt-compact v)))
                        (:key :dir :title "性质" :width (:minmax 92.0 (:fr 1))
                         :render
                         ,(lambda (v row _sel s)
                            (let* ((big-p (plist-get row :big))
                                   (lbl (cond ((and (equal v "B") big-p) "主买 · 大单")
                                              ((equal v "B") "主买")
                                              ((and (equal v "S") big-p) "主卖 · 大单")
                                              ((equal v "S") "主卖")
                                              (t "中性/竞价")))
                                   (col (cond ((equal v "B") up-col)
                                              ((equal v "S") dn-col)
                                              (t (egaf-style-get s :text-muted)))))
                              (egaf-box :width 'fill :height 24.0 :padding '(0 8)
                                        :align 'start :justify 'center
                                (egaf-text lbl :size 10.0
                                           :weight (if big-p 'bold 'medium)
                                           :color col))))))))))))))
      (when-let* ((papp (and pop (egaf-popup-app pop))))
        (unless (egaf-untracked (egaf-get papp :newest-first))
          (ignore-errors (egaf-scroll-to papp 'mkt-f1-ticks-scroll 1e9)))
        (egaf-market-api-load-f1-ticks
         app sym nil
         (lambda (ok res _err)
           (when (egaf-live-p papp)
             (egaf-batch
               (egaf-set papp :loading nil)
               (when ok (egaf-set papp :data res)))
             (unless (egaf-untracked (egaf-get papp :newest-first))
               (egaf-refresh papp)
               (ignore-errors (egaf-scroll-to papp 'mkt-f1-ticks-scroll 1e9)))))))
      pop)))


;;;; Zero-Login Watchlist `.dat / .blk / .ebk / .csv / .txt' Import & Export Modal

(defun egaf-market-ui--gm-vector-icon (kind color &optional size)
  "Render crisp pixel-aligned GPU vector icon KIND (`arrow-up', `arrow-down',
`pin-top', `eye', `eye-off', `close') at SIZE dp."
  (let ((sz (float (or size 12.0))))
    (egaf-vector
     :width sz :height sz :view-box 'pixel :pointer-events 'none
     :render
     (lambda (_w _h)
       (let ((s (/ sz 12.0)))
         (cl-labels ((sc (v) (* (float v) s)))
           (pcase kind
             ('arrow-up
              (list (list :line :x1 (sc 6.0) :y1 (sc 2.3) :x2 (sc 6.0) :y2 (sc 9.7)
                          :stroke color :line-width 1.35)
                    (list :line :x1 (sc 3.2) :y1 (sc 5.1) :x2 (sc 6.0) :y2 (sc 2.3)
                          :stroke color :line-width 1.35)
                    (list :line :x1 (sc 6.0) :y1 (sc 2.3) :x2 (sc 8.8) :y2 (sc 5.1)
                          :stroke color :line-width 1.35)))
             ('arrow-down
              (list (list :line :x1 (sc 6.0) :y1 (sc 2.3) :x2 (sc 6.0) :y2 (sc 9.7)
                          :stroke color :line-width 1.35)
                    (list :line :x1 (sc 3.2) :y1 (sc 6.9) :x2 (sc 6.0) :y2 (sc 9.7)
                          :stroke color :line-width 1.35)
                    (list :line :x1 (sc 6.0) :y1 (sc 9.7) :x2 (sc 8.8) :y2 (sc 6.9)
                          :stroke color :line-width 1.35)))
             ('pin-top
              (list (list :line :x1 (sc 2.6) :y1 (sc 2.2) :x2 (sc 9.4) :y2 (sc 2.2)
                          :stroke color :line-width 1.35)
                    (list :line :x1 (sc 6.0) :y1 (sc 4.1) :x2 (sc 6.0) :y2 (sc 10.0)
                          :stroke color :line-width 1.35)
                    (list :line :x1 (sc 3.4) :y1 (sc 6.7) :x2 (sc 6.0) :y2 (sc 4.1)
                          :stroke color :line-width 1.35)
                    (list :line :x1 (sc 6.0) :y1 (sc 4.1) :x2 (sc 8.6) :y2 (sc 6.7)
                          :stroke color :line-width 1.35)))
             ('eye
              (list (list :line :x1 (sc 1.4) :y1 (sc 6.0) :x2 (sc 4.2) :y2 (sc 3.4)
                          :stroke color :line-width 1.25)
                    (list :line :x1 (sc 4.2) :y1 (sc 3.4) :x2 (sc 7.8) :y2 (sc 3.4)
                          :stroke color :line-width 1.25)
                    (list :line :x1 (sc 7.8) :y1 (sc 3.4) :x2 (sc 10.6) :y2 (sc 6.0)
                          :stroke color :line-width 1.25)
                    (list :line :x1 (sc 1.4) :y1 (sc 6.0) :x2 (sc 4.2) :y2 (sc 8.6)
                          :stroke color :line-width 1.25)
                    (list :line :x1 (sc 4.2) :y1 (sc 8.6) :x2 (sc 7.8) :y2 (sc 8.6)
                          :stroke color :line-width 1.25)
                    (list :line :x1 (sc 7.8) :y1 (sc 8.6) :x2 (sc 10.6) :y2 (sc 6.0)
                          :stroke color :line-width 1.25)
                    (list :circle :cx (sc 6.0) :cy (sc 6.0) :r (sc 1.5) :fill color)))
             ('eye-off
              (list (list :line :x1 (sc 1.4) :y1 (sc 6.0) :x2 (sc 4.2) :y2 (sc 3.4)
                          :stroke color :line-width 1.2)
                    (list :line :x1 (sc 4.2) :y1 (sc 3.4) :x2 (sc 7.8) :y2 (sc 3.4)
                          :stroke color :line-width 1.2)
                    (list :line :x1 (sc 7.8) :y1 (sc 3.4) :x2 (sc 10.6) :y2 (sc 6.0)
                          :stroke color :line-width 1.2)
                    (list :line :x1 (sc 1.4) :y1 (sc 6.0) :x2 (sc 4.2) :y2 (sc 8.6)
                          :stroke color :line-width 1.2)
                    (list :line :x1 (sc 4.2) :y1 (sc 8.6) :x2 (sc 7.8) :y2 (sc 8.6)
                          :stroke color :line-width 1.2)
                    (list :line :x1 (sc 7.8) :y1 (sc 8.6) :x2 (sc 10.6) :y2 (sc 6.0)
                          :stroke color :line-width 1.2)
                    (list :line :x1 (sc 2.3) :y1 (sc 9.7) :x2 (sc 9.7) :y2 (sc 2.3)
                          :stroke color :line-width 1.35)))
             (_ ;; `close'
              (list (list :line :x1 (sc 3.1) :y1 (sc 3.1) :x2 (sc 8.9) :y2 (sc 8.9)
                          :stroke color :line-width 1.4)
                    (list :line :x1 (sc 8.9) :y1 (sc 3.1) :x2 (sc 3.1) :y2 (sc 8.9)
                          :stroke color :line-width 1.4))))))))))

(cl-defun egaf-market-ui--gm-icon-btn (kind &key id key st active danger disabled
                                            tooltip on-click (size 22.0))
  "Render a crisp, dead-center aligned SIZE x SIZE GPU vector icon button."
  (let* ((fg (cond
              (disabled (egaf-style-get st :text-muted))
              (active   (egaf-style-get st :accent))
              (t        (egaf-style-get st :text-secondary))))
         (bg (if active
                 (egaf-style-get st :accent-soft)
               (egaf-style-get st :surface-2)))
         (bd (if active
                 (egaf-style-get st :accent)
               (egaf-style-get st :border)))
         (hbg (cond
               (danger (egaf-style-get st :danger-soft))
               (active (egaf-color-alpha (egaf-style-get st :accent)
                                         (if (egaf-style-get st :dark) 0.24 0.16)))
               (t      (egaf-style-get st :surface-hover))))
         (hbd (cond
               (danger (egaf-style-get st :danger))
               (active (egaf-style-get st :accent))
               (t      (egaf-style-get st :border-strong)))))
    (egaf-box :key key :id id
              :width size :height size :radius 4.5 :flex-shrink 0.0
              :align 'center :justify 'center
              :bg bg
              :border (list 1.0 bd)
              :opacity (if disabled 0.34 1.0)
              :cursor (if disabled 'default 'hand)
              :tooltip tooltip
              :hover (unless disabled
                       (list :bg hbg :border (list 1.0 hbd)))
              :on-click (lambda (ev)
                          (egaf-stop-propagation ev)
                          (when (and (not disabled) (functionp on-click))
                            (funcall on-click ev)))
      (egaf-market-ui--gm-vector-icon kind fg (* size 0.54)))))

(defconst egaf-market-ui--gm-system-tabs
  '((all  :label "全部" :title "全部自选"
          :desc "汇总全部自选标的，支持快速加股、置顶冻结、移出及外部文件导入导出")
    (cn   :label "沪深" :title "沪深 A 股"
          :desc "自动筛选全部自选中的沪深京股票、指数与场内 ETF")
    (hkus :label "港美" :title "港美市场"
          :desc "自动筛选全部自选中的港股与美股标的")
    (fut  :label "期货" :title "期货与商品"
          :desc "自动筛选全部自选中的国内与全球期货、大宗商品标的"))
  "Built-in watchlist filter tabs managed alongside custom groups.")

(defun egaf-market-ui--gm-match-builtin-p (tab-id row)
  "Return non-nil when watchlist ROW matches built-in filter TAB-ID."
  (pcase tab-id
    ('cn   (egaf-market-ui--watch-cn-p row))
    ('hkus (egaf-market-ui--watch-hkus-p row))
    ('fut  (egaf-market-ui--watch-fut-p row))
    (_     t)))

(defun egaf-market-ui-open-group-manager (app &optional initial-group-id)
  "Open centered EGAF GPU Watchlist Group Manager & Batch Member Picker modal."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame)))
           (init-grps (egaf-untracked (egaf-get app :watchlist-groups)))
           (cur-wf (egaf-untracked (egaf-get app :watch-filter 'all)))
           (req-id (or initial-group-id
                       (and (or (memq cur-wf '(cn hkus fut))
                                (and (stringp cur-wf)
                                     (cl-find cur-wf init-grps :test #'equal
                                              :key (lambda (g) (plist-get g :id)))))
                            cur-wf)))
           (init-g (cond
                    ((and (stringp req-id)
                          (cl-find req-id init-grps :test #'equal
                                   :key (lambda (g) (plist-get g :id)))))
                    ((null req-id) (car init-grps))
                    (t nil)))
           (init-gid (cond
                      ((and req-id (memq req-id '(all cn hkus fut))) req-id)
                      (init-g (plist-get init-g :id))
                      (t 'all))))
      (egaf-popup-open
       :name 'egaf-market-group-manager
       :scrim-app app
       :parent-frame (egaf-market-ui--gui-parent-frame app)
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :placement 'center
       :width 764
       :height 532
       :input-id 'mkt-gm-new-input
       :state (list :active-gid init-gid
                    :sys-order
                    (let ((vb (let ((raw (egaf-untracked
                                          (egaf-get app :watch-builtin-tabs '(cn hkus fut)))))
                                (if (listp raw) raw '(cn hkus fut)))))
                      (append '(all)
                              vb
                              (cl-remove-if (lambda (k) (memq k vb)) '(cn hkus fut))))
                    :new-group-name ""
                    :rename-draft (or (plist-get init-g :name) "")
                    :filter-query ""
                    :quick-code ""
                    :checked-syms (copy-sequence (plist-get init-g :symbols)))
       :keymap
       (lambda (_papp popup)
         (let ((km (make-sparse-keymap)))
           (dolist (k '("<escape>" "C-g"))
             (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
           km))
       :render
       (lambda (papp st _vw _vh)
         (let* ((grps (egaf-get app :watchlist-groups))
                (n-grps (length grps))
                (wl (egaf-get app :watchlist))
                (pinned-top (egaf-get app :pinned-top))
                (vis-builtins (let ((raw (egaf-get app :watch-builtin-tabs)))
                                (if (listp raw) raw '(cn hkus fut))))
                (sys-order
                 (let ((cur-ord (egaf-get papp :sys-order)))
                   (if (and (consp cur-ord) (eq (car cur-ord) 'all))
                       cur-ord
                     (append '(all)
                             vis-builtins
                             (cl-remove-if (lambda (k) (memq k vis-builtins))
                                           '(cn hkus fut))))))
                (raw-act (egaf-get papp :active-gid))
                (act-gid (cond
                          ((memq raw-act '(all cn hkus fut)) raw-act)
                          ((and (stringp raw-act)
                                (cl-find raw-act grps :test #'equal
                                         :key (lambda (g) (plist-get g :id))))
                           raw-act)
                          ((consp grps) (plist-get (car grps) :id))
                          (t 'all)))
                (sys-meta (and (symbolp act-gid)
                               (cdr (assq act-gid egaf-market-ui--gm-system-tabs))))
                (act-g (and (stringp act-gid)
                            (cl-find act-gid grps :test #'equal
                                     :key (lambda (g) (plist-get g :id)))))
                (act-nm (or (plist-get act-g :name)
                            (plist-get sys-meta :label)
                            ""))
                (checked (egaf-get papp :checked-syms))
                (fq (downcase (string-trim (or (egaf-get papp :filter-query) ""))))
                (match-fq-p
                 (lambda (r)
                   (or (string-empty-p fq)
                       (string-match-p
                        (regexp-quote fq)
                        (downcase (format "%s %s %s"
                                          (or (plist-get r :symbol) "")
                                          (or (plist-get r :name) "")
                                          (or (plist-get r :industry) "")))))))
                (filt-wl (cl-remove-if-not match-fq-p wl))
                (nfont (egaf-market-ui--num-font st))
                (select-sys
                 (lambda (sid)
                   (egaf-set papp :active-gid sid)))
                (select-grp
                 (lambda (g)
                   (if g
                       (egaf-batch
                         (egaf-set papp :active-gid (plist-get g :id))
                         (egaf-set papp :rename-draft (or (plist-get g :name) ""))
                         (egaf-set papp :checked-syms
                                   (copy-sequence (plist-get g :symbols))))
                     (egaf-set papp :active-gid 'all))))
                (toggle-builtin-vis
                 (lambda (sid)
                   (when (memq sid '(cn hkus fut))
                     (let* ((cur (copy-sequence vis-builtins))
                            (on-p (memq sid cur))
                            (nxt (cl-remove-if-not
                                  (lambda (k)
                                    (and (memq k '(cn hkus fut))
                                         (if (eq k sid) (not on-p) (memq k cur))))
                                  (cdr sys-order))))
                       (egaf-batch
                         (egaf-set app :watch-builtin-tabs nxt)
                         (when (and on-p (eq (egaf-untracked (egaf-get app :watch-filter)) sid))
                           (egaf-set app :watch-filter 'all)))
                       (egaf-market-api-save-settings-async app)))))
                (create-grp
                 (lambda ()
                   (let ((nm (string-trim (or (egaf-untracked (egaf-get papp :new-group-name)) ""))))
                     (if (string-empty-p nm)
                         (egaf-ui-notify app "请输入新分组名称"
                                         :variant 'warning :placement 'top-center)
                       (egaf-market-api-group-save
                        app nm nil nil nil
                        (lambda (next-grps)
                          (when (and (egaf-live-p papp) (consp next-grps))
                            (let ((ng (or (cl-find nm next-grps :test #'equal
                                                   :key (lambda (x) (plist-get x :name)))
                                          (car (last next-grps)))))
                              (egaf-set papp :new-group-name "")
                              (funcall select-grp ng))))))))))
           (egaf-vstack :id 'mkt-group-manager-modal
                        :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             ;; Header
             (egaf-hstack :width 'fill :height 42.0 :padding '(0 14)
                          :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-text "自选分组管理与批量归组" :size 13.0 :weight 'bold
                            :color (egaf-style-get st :text))
                 (egaf-market-ui--meta-sep st 11.0)
                 (egaf-text (format "%d 个系统分类 · %d 个自定义分组 · %d 只自选"
                                    (1+ (length vis-builtins)) n-grps (length wl))
                            :size 10.5 :font nfont
                            :color (egaf-style-get st :text-muted)))
               (egaf-ui-button
                "关闭 ESC" :id 'mkt-gm-close :variant 'ghost :size 'xs
                :on-click (lambda (_e)
                            (when-let* ((p (egaf-popup-active)))
                              (egaf-popup-close p)))))
             ;; Split Body: Left All-Tabs Directory + Right Editor/Member Pane
             (egaf-hstack :width 'fill :flex 1.0 :overflow 'hidden
               ;; Left Pane: Create Custom Group + System Tabs + Custom Groups
               (egaf-vstack :width 268.0 :height 'fill :flex-shrink 0.0
                            :bg (egaf-style-get st :bg-subtle)
                            :border-right (list 1.0 (egaf-style-get st :border))
                 (egaf-hstack :width 'fill :padding '(8 10) :gap 6.0 :align 'center
                              :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                   (egaf-ui-input :bind :new-group-name :id 'mkt-gm-new-input
                                  :flex 1.0 :height 27.0 :radius 4.5 :font-size 11.0
                                  :placeholder "输入新分组名称…"
                                  :on-submit (lambda (_v) (funcall create-grp)))
                   (egaf-ui-button "+ 新建" :id 'mkt-gm-create-btn
                                   :variant 'primary :size 'xs
                                   :on-click (lambda (_e) (funcall create-grp))))
                 (egaf-scroll :id 'mkt-gm-grp-scroll :scroll-id 'mkt-gm-grp-scroll
                              :width 'fill :flex 1.0
                   (egaf-vstack :width 'fill :padding '(6 8 10 8) :gap 3.5
                     ;; Section 1: Built-in System Filter Tabs (`全部 / 沪深 / 港美 / 期货' — Drag-Reorderable!)
                     (egaf-hstack :width 'fill :padding '(2 4 2 4) :justify 'between :align 'center
                       (egaf-text "系统分类标签" :size 10.0 :weight 'bold
                                  :color (egaf-style-get st :text-muted))
                       (egaf-text "拖拽排序 · 顶栏显隐" :size 9.5
                                  :color (egaf-style-get st :text-muted)))
                     (egaf-ui-reorder-list
                      :key 'gm-sys-ro :id 'mkt-gm-sys-reorder :style st
                      :items sys-order :item-height 32.0 :gap 3.5
                      :dom-id #'identity
                      :locked-p (lambda (sid _idx) (eq sid 'all))
                      :on-reorder
                      (lambda (from-i to-i)
                        (let* ((next-ord (egaf-market-api-reorder-list-nth sys-order from-i to-i))
                               (next-vis (cl-remove-if-not
                                          (lambda (k) (memq k vis-builtins))
                                          (cdr next-ord))))
                          (egaf-set papp :sys-order next-ord)
                          (egaf-set app :watch-builtin-tabs next-vis)
                          (egaf-market-api-save-settings-async app)))
                      :render-item
                      (lambda (sid _idx is-dragging)
                        (let* ((meta (cdr (assq sid egaf-market-ui--gm-system-tabs)))
                               (slbl (or (plist-get meta :label) (symbol-name sid)))
                               (scnt (if (eq sid 'all)
                                         (length wl)
                                       (cl-count-if
                                        (lambda (r) (egaf-market-ui--gm-match-builtin-p sid r))
                                        wl)))
                               (is-act (eq sid act-gid))
                               (vis-p (or (eq sid 'all) (not (null (memq sid vis-builtins))))))
                          (egaf-hstack :key (format "gm-sys-%s" sid)
                                       :id (intern (format "mkt-gm-sys-%s" sid))
                                       :width 'fill :height 32.0 :padding '(0 8 0 5) :gap 5.0
                                       :radius 5.0 :align 'center
                                       :cursor (if (eq sid 'all) 'hand (if is-dragging 'grabbing 'hand))
                                       :bg (if (or is-act is-dragging)
                                               (egaf-style-get st :surface-selected)
                                             (egaf-style-get st :surface))
                                       :border (list 1.0 (if (or is-act is-dragging)
                                                             (egaf-style-get st :accent)
                                                           (egaf-style-get st :border-subtle)))
                                       :hover (unless is-act
                                                (list :bg (egaf-style-get st :surface-hover)))
                                       :on-click (lambda (_e) (funcall select-sys sid))
                            (egaf-ui-drag-handle
                             :size 11.5 :style st :disabled (eq sid 'all)
                             :tooltip (if (eq sid 'all) "全部自选固定在首位" "按住上下拖动调整顶栏顺序"))
                            (egaf-text slbl :flex 1.0 :size 11.5
                                       :weight (if is-act 'bold 'medium)
                                       :color (if vis-p
                                                  (egaf-style-get st :text)
                                                (egaf-style-get st :text-muted))
                                       :ellipsis t)
                            (egaf-text (format "%d" scnt)
                                       :width 24.0 :align 'right :size 10.5 :font nfont
                                       :color (egaf-style-get st :text-muted))
                            (if (eq sid 'all)
                                (egaf-box :width 22.0 :height 22.0 :align 'center :justify 'center
                                          :flex-shrink 0.0
                                  (egaf-text "常驻" :size 9.2
                                             :color (egaf-style-get st :text-muted)
                                             :ellipsis nil))
                              (egaf-market-ui--gm-icon-btn
                               (if vis-p 'eye 'eye-off)
                               :id (intern (format "mkt-gm-vis-%s" sid))
                               :key (format "gm-vis-%s" sid)
                               :st st :active vis-p :size 22.0
                               :tooltip (if vis-p
                                            (format "当前在自选顶栏显示「%s」· 点击隐藏" slbl)
                                          (format "当前已从自选顶栏隐藏「%s」· 点击恢复显示" slbl))
                               :on-click (lambda (_ev)
                                           (funcall toggle-builtin-vis sid))))))))
                     ;; Section 2: Custom User Watchlist Groups (`持仓 / 科技 / ...' — Pure Drag-and-Drop!)
                     (egaf-hstack :width 'fill :padding '(8 4 2 4) :justify 'between :align 'center
                       (egaf-text (format "自定义分组 (%d)" n-grps)
                                  :size 10.0 :weight 'bold
                                  :color (egaf-style-get st :text-muted))
                       (egaf-text "按住拖拽排序" :size 9.5
                                  :color (egaf-style-get st :text-muted)))
                     (if (null grps)
                         (egaf-box :width 'fill :height 84.0 :padding '(0 8)
                                   :align 'center :justify 'center
                           (egaf-text "上方输入名称即可新建自定义分组"
                                      :size 10.5 :color (egaf-style-get st :text-muted)))
                       (egaf-ui-reorder-list
                        :key 'gm-grp-ro :id 'mkt-gm-grp-reorder :style st
                        :items grps :item-height 34.0 :gap 4.0
                        :dom-id :id
                        :on-reorder
                        (lambda (from-i to-i)
                          (let* ((reordered (egaf-market-api-reorder-list-nth grps from-i to-i))
                                 (next-ids (mapcar (lambda (g) (plist-get g :id)) reordered)))
                            (egaf-market-api-group-set-order app next-ids)))
                        :render-item
                        (lambda (g gi is-dragging)
                          (let* ((gid (plist-get g :id))
                                 (gnm (or (plist-get g :name) "分组"))
                                 (gcnt (length (plist-get g :symbols)))
                                 (is-act (equal gid act-gid)))
                            (egaf-hstack :key (format "gm-g-%s" gid)
                                         :id (intern (format "mkt-gm-grp-%s" gid))
                                         :width 'fill :height 34.0 :padding '(0 8 0 5) :gap 5.0
                                         :radius 5.0 :align 'center
                                         :cursor (if is-dragging 'grabbing 'hand)
                                         :bg (if (or is-act is-dragging)
                                                 (egaf-style-get st :surface-selected)
                                               (egaf-style-get st :surface))
                                         :border (list 1.0 (if (or is-act is-dragging)
                                                               (egaf-style-get st :accent)
                                                             (egaf-style-get st :border-subtle)))
                                         :hover (unless is-act
                                                  (list :bg (egaf-style-get st :surface-hover)))
                                         :on-click (lambda (_e) (funcall select-grp g))
                              (egaf-ui-drag-handle
                               :size 12.0 :style st
                               :id (intern (format "mkt-gm-grip-%d" gi))
                               :tooltip "按住上下拖动实时调整分组顺序")
                              (egaf-text gnm :flex 1.0 :size 11.6
                                         :weight (if is-act 'bold 'medium)
                                         :color (egaf-style-get st :text) :ellipsis t)
                              (egaf-text (format "%d" gcnt)
                                         :width 24.0 :align 'right :size 10.5 :font nfont
                                         :color (egaf-style-get st :text-muted))
                              (egaf-market-ui--gm-icon-btn
                               'close
                               :id (intern (format "mkt-gm-del-%d" gi))
                               :key (format "gm-del-%s" gid)
                               :st st :size 22.0 :danger t
                               :tooltip "删除此分组（保留全部自选中的股票）"
                               :on-click
                               (lambda (_ev)
                                 (egaf-market-api-group-delete
                                  app gid
                                  (lambda (rem-grps)
                                    (when (and (egaf-live-p papp) (equal gid act-gid))
                                      (funcall select-grp (car rem-grps)))))))))))))))
               ;; Right Pane: System Tab Inspector OR Custom Group Batch Member Picker
               (if (null act-g)
                   ;; System Built-in Filter View (`全部 / 沪深 / 港美 / 期货')
                   (let* ((sid (if (memq act-gid '(all cn hkus fut)) act-gid 'all))
                          (stitle (or (plist-get sys-meta :title) "全部自选"))
                          (sdesc (or (plist-get sys-meta :desc) ""))
                          (vis-p (or (eq sid 'all) (not (null (memq sid vis-builtins)))))
                          (sys-all-rows
                           (cl-remove-if-not
                            (lambda (r) (egaf-market-ui--gm-match-builtin-p sid r))
                            wl))
                          (sys-rows
                           (let ((matched (cl-remove-if-not match-fq-p sys-all-rows)))
                             (if (null pinned-top)
                                 matched
                               (append
                                (cl-remove-if-not
                                 (lambda (r) (member (plist-get r :symbol) pinned-top))
                                 matched)
                                (cl-remove-if
                                 (lambda (r) (member (plist-get r :symbol) pinned-top))
                                 matched)))))
                          (add-to-wl
                           (lambda ()
                             (let* ((raw (string-trim
                                          (or (egaf-untracked (egaf-get papp :quick-code)) "")))
                                    (nsym (egaf-market-api-normalize-symbol-input raw)))
                               (when (not (string-empty-p nsym))
                                 (egaf-set papp :quick-code "")
                                 (if (egaf-market-ui--in-watchlist-p app nsym)
                                     (egaf-ui-notify app (format "%s 已在全部自选中" nsym)
                                                     :variant 'info :placement 'top-center)
                                   (egaf-market-ui-submit-search app nsym t)))))))
                     (egaf-vstack :flex 1.0 :height 'fill :overflow 'hidden
                       ;; Row 1: System Tab Summary + Import/Export or Visibility Toggle
                       (egaf-hstack :width 'fill :padding '(8 12) :gap 8.0
                                    :align 'center :justify 'between
                                    :bg (egaf-style-get st :bg-subtle)
                                    :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                         (egaf-vstack :gap 1.5 :flex 1.0 :overflow 'hidden
                           (egaf-text stitle :size 12.0 :weight 'bold
                                      :color (egaf-style-get st :text))
                           (egaf-text sdesc :size 10.0
                                      :color (egaf-style-get st :text-muted) :ellipsis t))
                         (if (eq sid 'all)
                             (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
                               (egaf-ui-button
                                "导入外部自选 ›" :id 'mkt-gm-sys-import-btn
                                :variant 'secondary :size 'xs
                                :on-click
                                (lambda (_e)
                                  (when-let* ((p (egaf-popup-active)))
                                    (egaf-popup-close p))
                                  (egaf-market-ui-open-watchlist-io app 'import)))
                               (egaf-ui-button
                                "导出备份 ›" :id 'mkt-gm-sys-export-btn
                                :variant 'secondary :size 'xs
                                :on-click
                                (lambda (_e)
                                  (when-let* ((p (egaf-popup-active)))
                                    (egaf-popup-close p))
                                  (egaf-market-ui-open-watchlist-io app 'export))))
                           (egaf-ui-button
                            (if vis-p "顶栏显示中 · 点击隐藏" "顶栏已隐藏 · 恢复显示")
                            :id 'mkt-gm-sys-vis-btn
                            :variant (if vis-p 'secondary 'primary) :size 'xs
                            :on-click (lambda (_e) (funcall toggle-builtin-vis sid)))))
                       ;; Row 2: Filter + Quick Add to Watchlist
                       (egaf-hstack :width 'fill :padding '(7 12) :gap 6.0 :align 'center
                                    :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                         (egaf-ui-input :bind :filter-query :id 'mkt-gm-filter-input
                                        :flex 1.0 :height 26.0 :radius 4.5 :font-size 10.8
                                        :placeholder (format "筛选「%s」标的…" stitle))
                         (egaf-ui-input :bind :quick-code :id 'mkt-gm-add-code-input
                                        :width 144.0 :height 26.0 :radius 4.5 :font-size 10.8
                                        :placeholder "输入代码加入自选…"
                                        :on-submit (lambda (_v) (funcall add-to-wl)))
                         (egaf-ui-button
                          "+ 加自选" :id 'mkt-gm-add-code-btn :variant 'secondary :size 'xs
                          :on-click (lambda (_e) (funcall add-to-wl))))
                       ;; Row 3: Matching Watchlist Stock Rows with Pin-Top & Remove Vector Icons
                       (if (null sys-rows)
                           (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
                             (egaf-text (format "当前「%s」暂无匹配自选标的" stitle)
                                        :size 11.2 :color (egaf-style-get st :text-muted)))
                         (egaf-scroll :id 'mkt-gm-wl-scroll :scroll-id 'mkt-gm-wl-scroll
                                      :width 'fill :flex 1.0
                           (egaf-vstack :width 'fill :padding '(6 10) :gap 3.0
                             (mapcar
                              (lambda (r)
                                (let* ((rsym (plist-get r :symbol))
                                       (rnm (or (plist-get r :name) rsym))
                                       (rpct (plist-get r :change_pct))
                                       (pin-p (not (null (member rsym pinned-top)))))
                                  (egaf-hstack :key (format "gm-sys-r-%s" rsym)
                                               :id (intern (format "mkt-gm-row-%s" rsym))
                                               :width 'fill :height 31.0 :padding '(0 8) :gap 7.0
                                               :radius 4.5 :align 'center :cursor 'hand
                                               :bg (if pin-p
                                                       (egaf-style-get st :surface-2)
                                                     (egaf-style-get st :surface))
                                               :hover (list :bg (egaf-style-get st :surface-hover))
                                               :on-click
                                               (lambda (_e)
                                                 (egaf-market-api-select-symbol app rsym))
                                    (egaf-text rnm :width 114.0 :size 11.2
                                               :weight (if pin-p 'bold 'medium)
                                               :color (egaf-style-get st :text) :ellipsis t)
                                    (egaf-text (egaf-market-ui--short-code rsym)
                                               :width 76.0 :size 10.2 :font nfont
                                               :color (egaf-style-get st :text-muted))
                                    (egaf-spacer)
                                    (egaf-text (egaf-market-ui--fmt-price
                                                (plist-get r :last) (plist-get r :decimals))
                                               :width 64.0 :align 'right :size 10.5 :font nfont
                                               :color (egaf-market-ui--delta-color app st rpct))
                                    (egaf-text (egaf-market-ui--fmt-pct rpct)
                                               :width 60.0 :align 'right :size 10.5 :font nfont
                                               :weight 'medium
                                               :color (egaf-market-ui--delta-color app st rpct))
                                    (egaf-hstack :gap 3.5 :align 'center :flex-shrink 0.0
                                      (egaf-market-ui--gm-icon-btn
                                       'pin-top
                                       :id (intern (format "mkt-gm-pin-%s" rsym))
                                       :key (format "gm-pin-%s" rsym)
                                       :st st :size 22.0 :active pin-p
                                       :tooltip (if pin-p "取消自选顶部冻结" "置顶冻结在自选列表最上方")
                                       :on-click (lambda (_ev)
                                                   (egaf-market-api-watchlist-pin-top app rsym)))
                                      (egaf-market-ui--gm-icon-btn
                                       'close
                                       :id (intern (format "mkt-gm-rm-%s" rsym))
                                       :key (format "gm-rm-%s" rsym)
                                       :st st :size 22.0 :danger t
                                       :tooltip "从全部自选中移除此标的"
                                       :on-click (lambda (_ev)
                                                   (egaf-market-ui-toggle-watchlist app rsym)))))))
                              sys-rows))))
                       ;; Footer: Summary + Switch Watchlist Filter
                       (egaf-hstack :width 'fill :height 38.0 :padding '(0 12)
                                    :justify 'between :align 'center
                                    :bg (egaf-style-get st :surface-chrome)
                                    :border-top (list 1.0 (egaf-style-get st :border))
                         (egaf-text (format "共 %d 只标的%s"
                                            (length sys-all-rows)
                                            (if (consp pinned-top)
                                                (format " · %d 只置顶冻结" (length pinned-top))
                                              ""))
                                    :size 10.5 :font nfont
                                    :color (egaf-style-get st :text-secondary))
                         (egaf-ui-button
                          (format "切换到「%s」看盘" act-nm)
                          :id 'mkt-gm-apply-filter :variant 'primary :size 'xs
                          :on-click
                          (lambda (_e)
                            (when (and (memq sid '(cn hkus fut))
                                       (not (memq sid vis-builtins)))
                              (funcall toggle-builtin-vis sid))
                            (egaf-batch
                              (egaf-set app :browse-queue nil)
                              (egaf-set app :watch-filter sid))
                            (when-let* ((p (egaf-popup-active)))
                              (egaf-popup-close p)))))))
                 ;; Custom Group Batch Member Picker View
                 (egaf-vstack :flex 1.0 :height 'fill :overflow 'hidden
                   ;; Row 1: Group Rename + Direct External Import into This Group
                   (egaf-hstack :width 'fill :padding '(8 12) :gap 6.0
                                :align 'center :justify 'between
                                :bg (egaf-style-get st :bg-subtle)
                                :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                     (egaf-hstack :gap 6.0 :align 'center
                       (egaf-text "分组名" :size 10.5
                                  :color (egaf-style-get st :text-secondary))
                       (egaf-ui-input :bind :rename-draft :id 'mkt-gm-rename-input
                                      :width 132.0 :height 26.0 :radius 4.5 :font-size 11.0)
                       (egaf-ui-button
                        "改名" :id 'mkt-gm-rename-btn :variant 'secondary :size 'xs
                        :on-click
                        (lambda (_e)
                          (let ((nn (string-trim
                                     (or (egaf-untracked (egaf-get papp :rename-draft)) ""))))
                            (unless (string-empty-p nn)
                              (egaf-market-api-group-save app nn act-gid))))))
                     (egaf-ui-button
                      "外部导入到此组 ›" :id 'mkt-gm-import-btn
                      :variant 'secondary :size 'xs
                      :on-click
                      (lambda (_e)
                        (when-let* ((p (egaf-popup-active)))
                          (egaf-popup-close p))
                        (egaf-market-ui-open-watchlist-io app 'import act-nm))))
                   ;; Row 2: Filter Watchlist + All-Market Search / Code Quick Add into Group
                   (let* ((gm-hits (egaf-get papp :gm-search-hits))
                          (add-sym-to-grp
                           (lambda (nsym &optional nm-hint)
                             (when (and (stringp nsym) (not (string-empty-p nsym)))
                               (egaf-batch
                                 (egaf-set papp :quick-code "")
                                 (egaf-set papp :gm-search-hits nil))
                               (unless (egaf-market-ui--in-watchlist-p app nsym)
                                 (egaf-market-ui-submit-search app nsym t))
                               (let ((nxt (cl-delete-duplicates
                                           (append (egaf-untracked (egaf-get papp :checked-syms))
                                                   (list nsym))
                                           :test #'equal :from-end t)))
                                 (egaf-set papp :checked-syms nxt)
                                 (egaf-market-api-group-set-symbols
                                  app act-gid (list nsym) "add"))
                               (when nm-hint
                                 (egaf-ui-notify
                                  app (format "已将 %s 加入「%s」" nm-hint act-nm)
                                  :variant 'info :placement 'top-center)))))
                          (submit-quick-add
                           (lambda ()
                             (let* ((raw (string-trim
                                          (or (egaf-untracked (egaf-get papp :quick-code)) "")))
                                    (hits (egaf-untracked (egaf-get papp :gm-search-hits))))
                               (when (not (string-empty-p raw))
                                 (cond
                                  ((and (consp hits) (plist-get (car hits) :symbol))
                                   (funcall add-sym-to-grp
                                            (plist-get (car hits) :symbol)
                                            (plist-get (car hits) :name)))
                                  ((string-match-p "\\`[A-Za-z0-9._-]+\\'" raw)
                                   (let ((nsym (egaf-market-api-normalize-symbol-input raw)))
                                     (if (and (string-match-p "[0-9]" raw)
                                              (not (string-empty-p nsym)))
                                         (funcall add-sym-to-grp nsym)
                                       (egaf-market-api-call
                                        client "search_quotes" (list :query raw)
                                        (lambda (ok data _err)
                                          (let ((top (and ok (car (plist-get data :items)))))
                                            (if (and top (plist-get top :symbol))
                                                (funcall add-sym-to-grp
                                                         (plist-get top :symbol)
                                                         (plist-get top :name))
                                              (unless (string-empty-p nsym)
                                                (funcall add-sym-to-grp nsym)))))))))
                                  (t
                                   (egaf-market-api-call
                                    client "search_quotes" (list :query raw)
                                    (lambda (ok data _err)
                                      (let ((top (and ok (car (plist-get data :items)))))
                                        (if (and top (plist-get top :symbol))
                                            (funcall add-sym-to-grp
                                                     (plist-get top :symbol)
                                                     (plist-get top :name))
                                          (egaf-ui-notify
                                           app (format "未找到匹配 “%s” 的标的" raw)
                                           :variant 'warning :placement 'top-center))))))))))))
                     (egaf-vstack :width 'fill :gap 0.0
                       (egaf-hstack :width 'fill :padding '(7 12) :gap 6.0 :align 'center
                                    :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                         (egaf-ui-input :bind :filter-query :id 'mkt-gm-filter-input
                                        :flex 1.0 :height 26.0 :radius 4.5 :font-size 10.8
                                        :placeholder "筛选全部自选…")
                         (egaf-ui-input :bind :quick-code :id 'mkt-gm-add-code-input
                                        :width 156.0 :height 26.0 :radius 4.5 :font-size 10.8
                                        :placeholder "搜代码/名称/拼音入组…"
                                        :on-change
                                        (lambda (val)
                                          (let ((q (string-trim (or val ""))))
                                            (if (string-empty-p q)
                                                (egaf-set papp :gm-search-hits nil)
                                              (egaf-market-api-call
                                               client "search_quotes" (list :query q)
                                               (lambda (ok data _err)
                                                 (when (and ok (egaf-live-p papp)
                                                            (equal (string-trim
                                                                    (or (egaf-untracked
                                                                         (egaf-get papp :quick-code))
                                                                        ""))
                                                                   q))
                                                   (egaf-set papp :gm-search-hits
                                                             (seq-take (plist-get data :items) 5))))))))
                                        :on-submit (lambda (_v) (funcall submit-quick-add)))
                         (egaf-ui-button
                          "+ 入组" :id 'mkt-gm-add-code-btn :variant 'secondary :size 'xs
                          :on-click (lambda (_e) (funcall submit-quick-add))))
                       (when (consp gm-hits)
                         (egaf-hstack :id 'mkt-gm-search-hits
                                      :width 'fill :padding '(5 12) :gap 5.0 :align 'center :wrap t
                                      :bg (egaf-style-get st :bg-subtle)
                                      :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                           (append
                            (list (egaf-text "点选入组:" :size 10.0
                                             :color (egaf-style-get st :text-muted)))
                            (mapcar
                             (lambda (hit)
                               (let* ((hsym (plist-get hit :symbol))
                                      (hnm (or (plist-get hit :name) hsym))
                                      (hcd (egaf-market-ui--short-code hsym)))
                                 (egaf-market-ui--chip
                                  (format "+ %s %s" hnm hcd)
                                  :key (format "gm-hit-%s" hsym)
                                  :id (intern (format "mkt-gm-hit-%s" hsym))
                                  :st st :filled-idle t
                                  :height 22.0 :pad-x 7.0 :radius 4.0 :font-size 10.2
                                  :on-click (lambda (_e) (funcall add-sym-to-grp hsym hnm)))))
                             gm-hits))))))
                   ;; Row 3: Multi-Select Checklist of All Watchlist Symbols
                   (egaf-scroll :id 'mkt-gm-wl-scroll :scroll-id 'mkt-gm-wl-scroll
                                :width 'fill :flex 1.0
                     (egaf-vstack :width 'fill :padding '(6 10) :gap 3.0
                       (mapcar
                        (lambda (r)
                          (let* ((rsym (plist-get r :symbol))
                                 (rnm (or (plist-get r :name) rsym))
                                 (rpct (plist-get r :change_pct))
                                 (on-p (not (null (member rsym checked)))))
                            (egaf-hstack :key (format "gm-chk-%s" rsym)
                                         :id (intern (format "mkt-gm-chk-%s" rsym))
                                         :width 'fill :height 30.0 :padding '(0 8) :gap 8.0
                                         :radius 4.5 :align 'center :cursor 'hand
                                         :bg (if on-p
                                                 (egaf-style-get st :surface-2)
                                               (egaf-style-get st :surface))
                                         :hover (list :bg (egaf-style-get st :surface-hover))
                                         :on-click
                                         (lambda (_e)
                                           (let* ((cur (egaf-untracked (egaf-get papp :checked-syms)))
                                                  (nxt (if (member rsym cur)
                                                           (remove rsym cur)
                                                         (append cur (list rsym)))))
                                             (egaf-set papp :checked-syms nxt)))
                              (egaf-market-ui--dl-checkbox-icon on-p st)
                              (egaf-text rnm :width 114.0 :size 11.2
                                         :weight (if on-p 'bold 'normal)
                                         :color (egaf-style-get st :text) :ellipsis t)
                              (egaf-text (egaf-market-ui--short-code rsym)
                                         :width 76.0 :size 10.2 :font nfont
                                         :color (egaf-style-get st :text-muted))
                              (egaf-spacer)
                              (egaf-text (egaf-market-ui--fmt-price
                                          (plist-get r :last) (plist-get r :decimals))
                                         :width 64.0 :align 'right :size 10.5 :font nfont
                                         :color (egaf-market-ui--delta-color app st rpct))
                              (egaf-text (egaf-market-ui--fmt-pct rpct)
                                         :width 60.0 :align 'right :size 10.5 :font nfont
                                         :weight 'medium
                                         :color (egaf-market-ui--delta-color app st rpct)))))
                        filt-wl)))
                   ;; Footer: Select All / Clear / Save Group Members
                   (egaf-hstack :width 'fill :height 38.0 :padding '(0 12)
                                :justify 'between :align 'center
                                :bg (egaf-style-get st :surface-chrome)
                                :border-top (list 1.0 (egaf-style-get st :border))
                     (egaf-hstack :gap 6.0 :align 'center
                       (egaf-text (format "已勾选 %d 只成分股" (length checked))
                                  :size 10.5 :font nfont
                                  :color (egaf-style-get st :text-secondary))
                       (egaf-market-ui--chip
                        "全选当前" :id 'mkt-gm-sel-all :st st
                        :height 21.0 :pad-x 7.0 :font-size 10.0
                        :on-click
                        (lambda (_e)
                          (let ((all-s (cl-delete-duplicates
                                        (append (egaf-untracked (egaf-get papp :checked-syms))
                                                (mapcar (lambda (r) (plist-get r :symbol)) filt-wl))
                                        :test #'equal :from-end t)))
                            (egaf-set papp :checked-syms all-s))))
                       (egaf-market-ui--chip
                        "清空" :id 'mkt-gm-sel-none :st st
                        :height 21.0 :pad-x 7.0 :font-size 10.0
                        :on-click (lambda (_e) (egaf-set papp :checked-syms nil))))
                     (egaf-ui-button
                      (format "保存「%s」成分 (%d只)" act-nm (length checked))
                      :id 'mkt-gm-save-members :variant 'primary :size 'xs
                      :on-click
                      (lambda (_e)
                        (egaf-market-api-group-set-symbols
                         app act-gid
                         (egaf-untracked (egaf-get papp :checked-syms))
                         "replace"
                         (lambda (_grps)
                           (egaf-set app :watch-filter act-gid))))))))))))))))

(defconst egaf-market-ui--period-descriptions
  '(("1d"  . "当日逐分钟实时走势与均价线")
    ("5d"  . "近 5 个交易日连续分时走势对比")
    ("1m"  . "1 分钟超短高频 K 线")
    ("5m"  . "5 分钟盘中异动与短线突破")
    ("15m" . "15 分钟日内小波段节奏")
    ("30m" . "30 分钟半日结构与背离")
    ("60m" . "60 分钟小时级趋势共振")
    ("1D"  . "日 K 线（主力趋势、均线与筹码核心周期）")
    ("1W"  . "周 K 线（中期波段与主升浪结构）")
    ("1M"  . "月 K 线（长线牛熊周期与历史大底）")
    ("1Q"  . "季 K 线（财报季与宏观景气跨度）")
    ("1Y"  . "年 K 线（跨十年长期复利视角）"))
  "Human-readable descriptions for the 12 chart timeframe items.")

(defun egaf-market-ui-open-period-manager (app)
  "Open EastMoney-style K-line timeframe range, folding & drag-reorder modal."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame)))
           (all-codes (mapcar #'car egaf-market-api-period-labels))
           (init-direct (egaf-market-api-normalize-chart-periods
                         (or (egaf-untracked (egaf-get app :chart-periods))
                             egaf-market-api-default-chart-periods)))
           (init-order (append init-direct
                               (cl-remove-if (lambda (c) (member c init-direct))
                                             all-codes))))
      (egaf-popup-open
       :name 'egaf-market-period-manager
       :scrim-app app
       :parent-frame (egaf-market-ui--gui-parent-frame app)
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :placement 'center
       :width 548
       :height 516
       :state (list :order init-order
                    :direct init-direct)
       :keymap
       (lambda (_papp popup)
         (let ((km (make-sparse-keymap)))
           (dolist (k '("<escape>" "C-g" "q"))
             (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
           km))
       :render
       (lambda (papp st _vw _vh)
         (let* ((ord (egaf-get papp :order init-order))
                (direct (egaf-get papp :direct init-direct))
                (folded (cl-remove-if (lambda (c) (member c direct)) ord))
                (nfont (egaf-market-ui--num-font st))
                (commit-state
                 (lambda (next-ord next-direct)
                   (let ((ordered-direct
                          (cl-remove-if-not (lambda (c) (member c next-direct))
                                            next-ord)))
                     (when (>= (length ordered-direct) 2)
                       (egaf-batch
                         (egaf-set papp :order next-ord)
                         (egaf-set papp :direct ordered-direct)
                         (egaf-set app :chart-periods ordered-direct))
                       (egaf-market-api-save-settings-async app)))))
                (apply-preset
                 (lambda (direct-codes)
                   (let ((next-ord (append direct-codes
                                           (cl-remove-if
                                            (lambda (c) (member c direct-codes))
                                            all-codes))))
                     (funcall commit-state next-ord direct-codes)))))
           (egaf-vstack :id 'mkt-period-manager-modal
                        :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             ;; Header
             (egaf-hstack :width 'fill :height 42.0 :padding '(0 14)
                          :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-text "K 线周期栏显示范围与排序" :size 13.0 :weight 'bold
                            :color (egaf-style-get st :text))
                 (egaf-market-ui--meta-sep st 11.0)
                 (egaf-text (format "直显 %d 项 · 收纳 %d 项"
                                    (length direct) (length folded))
                            :size 10.5 :font nfont
                            :color (egaf-style-get st :text-muted)))
               (egaf-ui-button
                "关闭 ESC" :id 'mkt-pm-close :variant 'ghost :size 'xs
                :on-click (lambda (_e)
                            (when-let* ((p (egaf-popup-active)))
                              (egaf-popup-close p)))))
             ;; Presets + Live Ribbon Preview
             (egaf-vstack :width 'fill :padding '(8 14) :gap 6.0
                          :bg (egaf-style-get st :bg-subtle)
                          :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
               (egaf-hstack :width 'fill :justify 'between :align 'center :wrap t :gap 5.0
                 (egaf-text "常用方案" :size 10.2 :weight 'bold
                            :color (egaf-style-get st :text-muted))
                 (egaf-hstack :gap 5.0 :align 'center :wrap t
                   (egaf-market-ui--chip
                    "东财经典 8 项" :id 'mkt-pm-preset-classic :st st
                    :active (equal direct '("1d" "5d" "5m" "15m" "60m" "1D" "1W" "1M"))
                    :height 21.0 :pad-x 7.5 :font-size 10.0
                    :on-click (lambda (_e)
                                (funcall apply-preset
                                         '("1d" "5d" "5m" "15m" "60m" "1D" "1W" "1M"))))
                   (egaf-market-ui--chip
                    "日内短线优先" :id 'mkt-pm-preset-intraday :st st
                    :active (equal direct '("1d" "1m" "5m" "15m" "30m" "60m" "1D" "5d"))
                    :height 21.0 :pad-x 7.5 :font-size 10.0
                    :on-click (lambda (_e)
                                (funcall apply-preset
                                         '("1d" "1m" "5m" "15m" "30m" "60m" "1D" "5d"))))
                   (egaf-market-ui--chip
                    "中长线优先" :id 'mkt-pm-preset-swing :st st
                    :active (equal direct '("1D" "1W" "1M" "1Q" "1Y" "1d" "60m"))
                    :height 21.0 :pad-x 7.5 :font-size 10.0
                    :on-click (lambda (_e)
                                (funcall apply-preset
                                         '("1D" "1W" "1M" "1Q" "1Y" "1d" "60m"))))
                   (egaf-market-ui--chip
                    "全部直显 (12项)" :id 'mkt-pm-preset-all :st st
                    :active (= (length direct) (length all-codes))
                    :height 21.0 :pad-x 7.5 :font-size 10.0
                    :on-click (lambda (_e)
                                (funcall apply-preset (copy-sequence all-codes))))))
               (egaf-hstack :width 'fill :gap 4.0 :align 'center :wrap t
                 (egaf-text "预览:" :size 10.0 :color (egaf-style-get st :text-muted))
                 (mapcar
                  (lambda (pc)
                    (let ((lbl (or (cdr (assoc pc egaf-market-api-period-labels)) pc)))
                      (egaf-text lbl :size 10.2 :font nfont :weight 'bold
                                 :color (egaf-style-get st :accent))))
                  direct)
                 (when folded
                   (egaf-text (format "· 更多 (%d项收纳)" (length folded))
                              :size 10.0 :font nfont
                              :color (egaf-style-get st :text-muted)))))
             ;; Drag-to-Reorder List of All 12 Timeframes
             (egaf-scroll :id 'mkt-pm-scroll :scroll-id 'mkt-pm-scroll
                          :width 'fill :flex 1.0
               (egaf-vstack :width 'fill :padding '(8 12) :gap 4.0
                 (egaf-ui-reorder-list
                  :key 'pm-ro :id 'mkt-pm-reorder :style st
                  :items ord :item-height 33.0 :gap 3.5
                  :dom-id #'identity
                  :on-reorder
                  (lambda (from-i to-i)
                    (let ((next-ord (egaf-market-api-reorder-list-nth ord from-i to-i)))
                      (funcall commit-state next-ord direct)))
                  :render-item
                  (lambda (pcode pidx is-dragging)
                    (let* ((plbl (or (cdr (assoc pcode egaf-market-api-period-labels)) pcode))
                           (pdesc (or (cdr (assoc pcode egaf-market-ui--period-descriptions)) ""))
                           (on-p (not (null (member pcode direct)))))
                      (egaf-hstack :key (format "pm-r-%s" pcode)
                                   :id (intern (format "mkt-pm-item-%s" pcode))
                                   :width 'fill :height 33.0 :padding '(0 10 0 6) :gap 8.0
                                   :radius 5.0 :align 'center
                                   :cursor (if is-dragging 'grabbing 'hand)
                                   :bg (cond (is-dragging (egaf-style-get st :surface-selected))
                                             (on-p (egaf-style-get st :surface))
                                             (t (egaf-style-get st :bg-subtle)))
                                   :border (list 1.0 (if is-dragging
                                                         (egaf-style-get st :accent)
                                                       (egaf-style-get st :border-subtle)))
                                   :hover (list :bg (egaf-style-get st :surface-hover))
                        (egaf-ui-drag-handle
                         :size 12.0 :style st
                         :id (intern (format "mkt-pm-grip-%d" pidx))
                         :tooltip "按住上下拖动实时调整周期顺序")
                        (egaf-text plbl :width 44.0 :size 11.6 :font nfont
                                   :weight 'bold
                                   :color (if on-p
                                              (egaf-style-get st :text)
                                            (egaf-style-get st :text-muted)))
                        (egaf-text pdesc :flex 1.0 :size 10.4
                                   :color (egaf-style-get st :text-muted) :ellipsis t)
                        (egaf-hstack
                         :id (intern (format "mkt-pm-vis-%s" pcode))
                         :height 22.0 :padding '(0 8) :gap 4.5 :radius 4.5
                         :align 'center :cursor 'hand :flex-shrink 0.0
                         :bg (if on-p
                                 (egaf-style-get st :accent-soft)
                               (egaf-style-get st :surface-2))
                         :border (list 1.0 (if on-p
                                               (egaf-style-get st :accent)
                                             (egaf-style-get st :border)))
                         :on-click
                         (lambda (ev)
                           (egaf-stop-propagation ev)
                           (if (and on-p (<= (length direct) 2))
                               (egaf-ui-notify app "周期栏至少保留 2 个直显周期"
                                               :variant 'warning :placement 'top-center)
                             (let ((next-dir (if on-p
                                                 (remove pcode direct)
                                               (append direct (list pcode)))))
                               (funcall commit-state ord next-dir))))
                         (egaf-icon (if on-p 'eye 'eye-off) :size 11.0
                                    :color (if on-p
                                               (egaf-style-get st :accent)
                                             (egaf-style-get st :text-muted)))
                         (egaf-text (if on-p "直显" "收纳")
                                    :size 10.0 :weight (if on-p 'bold 'normal)
                                    :color (if on-p
                                               (egaf-style-get st :accent)
                                             (egaf-style-get st :text-muted))))))))))
             ;; Footer
             (egaf-hstack :width 'fill :height 36.0 :padding '(0 14)
                          :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-top (list 1.0 (egaf-style-get st :border))
               (egaf-text "按住左侧六点手柄上下拖动即可实时排序 · 收纳项保留在周期栏「更多 ▾」中"
                          :size 10.0 :color (egaf-style-get st :text-muted))
               (egaf-ui-button
                "完成" :id 'mkt-pm-done :variant 'primary :size 'xs
                :on-click (lambda (_e)
                            (when-let* ((p (egaf-popup-active)))
                              (egaf-popup-close p))))))))))))

(defun egaf-market-ui-open-column-manager (app title catalog current-cols
                                               locked-cols on-save
                                               &optional default-cols)
  "Open drag-to-reorder & multi-toggle table column manager modal on APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame)))
           (all-keys (mapcar #'car catalog))
           (defs (or default-cols all-keys))
           (init-on (cl-delete-duplicates
                     (append (cl-remove-if-not (lambda (k) (memq k all-keys))
                                               (or current-cols defs))
                             locked-cols)
                     :test #'eq :from-end t))
           (init-order (append init-on
                               (cl-remove-if (lambda (k) (memq k init-on))
                                             all-keys))))
      (egaf-popup-open
       :name 'egaf-market-column-manager
       :scrim-app app
       :parent-frame (egaf-market-ui--gui-parent-frame app)
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :placement 'center
       :width 512
       :height 520
       :state (list :order init-order
                    :enabled init-on)
       :keymap
       (lambda (_papp popup)
         (let ((km (make-sparse-keymap)))
           (dolist (k '("<escape>" "C-g" "q"))
             (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
           km))
       :render
       (lambda (papp st _vw _vh)
         (let* ((ord (egaf-get papp :order init-order))
                (enabled (egaf-get papp :enabled init-on))
                (nfont (egaf-market-ui--num-font st))
                (commit-cols
                 (lambda (next-ord next-en)
                   (let ((ordered-en
                          (cl-remove-if-not (lambda (k) (memq k next-en))
                                            next-ord)))
                     (egaf-batch
                       (egaf-set papp :order next-ord)
                       (egaf-set papp :enabled ordered-en))
                     (when (functionp on-save)
                       (funcall on-save ordered-en))))))
           (egaf-vstack :id 'mkt-column-manager-modal
                        :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             (egaf-hstack :width 'fill :height 42.0 :padding '(0 14)
                          :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-text (or title "表头字段显示与拖拽排序")
                            :size 13.0 :weight 'bold :color (egaf-style-get st :text))
                 (egaf-market-ui--meta-sep st 11.0)
                 (egaf-text (format "已启用 %d / %d 列"
                                    (length enabled) (length all-keys))
                            :size 10.5 :font nfont
                            :color (egaf-style-get st :text-muted)))
               (egaf-ui-button
                "关闭 ESC" :id 'mkt-cm-close :variant 'ghost :size 'xs
                :on-click (lambda (_e)
                            (when-let* ((p (egaf-popup-active)))
                              (egaf-popup-close p)))))
             (egaf-hstack :width 'fill :padding '(7 14) :justify 'between :align 'center
                          :bg (egaf-style-get st :bg-subtle)
                          :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
               (egaf-text "按住左侧手柄拖动列顺序（越靠前在窄屏下优先级越高）"
                          :size 10.2 :color (egaf-style-get st :text-muted))
               (egaf-hstack :gap 5.0 :align 'center
                 (egaf-market-ui--chip
                  "全选" :id 'mkt-cm-all :st st :height 21.0 :pad-x 7.0 :font-size 10.0
                  :on-click (lambda (_e) (funcall commit-cols ord (copy-sequence all-keys))))
                 (egaf-market-ui--chip
                  "恢复默认" :id 'mkt-cm-reset :st st :height 21.0 :pad-x 7.0 :font-size 10.0
                  :on-click
                  (lambda (_e)
                    (let ((rst-ord (append defs
                                           (cl-remove-if (lambda (k) (memq k defs))
                                                         all-keys))))
                      (funcall commit-cols rst-ord (copy-sequence defs)))))))
             (egaf-scroll :id 'mkt-cm-scroll :scroll-id 'mkt-cm-scroll
                          :width 'fill :flex 1.0
               (egaf-vstack :width 'fill :padding '(8 12) :gap 3.5
                 (egaf-ui-reorder-list
                  :key 'cm-ro :id 'mkt-cm-reorder :style st
                  :items ord :item-height 31.0 :gap 3.0
                  :dom-id #'identity
                  :on-reorder
                  (lambda (from-i to-i)
                    (let ((next-ord (egaf-market-api-reorder-list-nth ord from-i to-i)))
                      (funcall commit-cols next-ord enabled)))
                  :render-item
                  (lambda (ck cidx is-dragging)
                    (let* ((pl (cdr (assq ck catalog)))
                           (ttl (or (plist-get pl :title) (symbol-name ck)))
                           (locked (not (null (memq ck locked-cols))))
                           (on-p (or locked (not (null (memq ck enabled))))))
                      (egaf-hstack :key (format "cm-r-%s" ck)
                                   :id (intern (format "mkt-cm-item-%s" ck))
                                   :width 'fill :height 31.0 :padding '(0 10 0 6) :gap 8.0
                                   :radius 4.5 :align 'center
                                   :cursor (if is-dragging 'grabbing 'hand)
                                   :bg (cond (is-dragging (egaf-style-get st :surface-selected))
                                             (on-p (egaf-style-get st :surface))
                                             (t (egaf-style-get st :bg-subtle)))
                                   :border (list 1.0 (if is-dragging
                                                         (egaf-style-get st :accent)
                                                       (egaf-style-get st :border-subtle)))
                                   :hover (list :bg (egaf-style-get st :surface-hover))
                                   :on-click
                                   (lambda (_e)
                                     (unless locked
                                       (let ((next-en (if on-p
                                                          (delq ck (copy-sequence enabled))
                                                        (append enabled (list ck)))))
                                         (funcall commit-cols ord next-en))))
                        (egaf-ui-drag-handle
                         :size 11.5 :style st
                         :id (intern (format "mkt-cm-grip-%d" cidx))
                         :tooltip "按住上下拖动调整该列左右排列顺序")
                        (egaf-market-ui--dl-checkbox-icon on-p st)
                        (egaf-text ttl :flex 1.0 :size 11.3
                                   :weight (if on-p 'bold 'normal)
                                   :color (if on-p
                                              (egaf-style-get st :text)
                                            (egaf-style-get st :text-muted)))
                        (when locked
                          (egaf-text "必选核心列" :size 9.8
                                     :color (egaf-style-get st :text-muted)))))))))
             (egaf-hstack :width 'fill :height 36.0 :padding '(0 14)
                          :justify 'end :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-top (list 1.0 (egaf-style-get st :border))
               (egaf-ui-button
                "完成" :id 'mkt-cm-done :variant 'primary :size 'xs
                :on-click (lambda (_e)
                            (when-let* ((p (egaf-popup-active)))
                              (egaf-popup-close p))))))))))))

(defun egaf-market-ui-open-strip-manager (app &optional kind)
  "Open drag-to-reorder ticker strip manager for `benchmarks' or `pinned'."
  (when (egaf-live-p app)
    (let* ((bm-p (not (eq kind 'pinned)))
           (client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame))))
      (egaf-popup-open
       :name 'egaf-market-strip-manager
       :scrim-app app
       :parent-frame (egaf-market-ui--gui-parent-frame app)
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :placement 'center
       :width 500
       :height 484
       :input-id 'mkt-sm-add-input
       :state (list :code "")
       :keymap
       (lambda (_papp popup)
         (let ((km (make-sparse-keymap)))
           (dolist (k '("<escape>" "C-g"))
             (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
           km))
       :render
       (lambda (papp st _vw _vh)
         (let* ((syms (if bm-p
                          (or (egaf-get app :benchmark-symbols)
                              egaf-market-api-default-benchmarks)
                        (egaf-get app :pinned-symbols)))
                (wl (egaf-get app :watchlist))
                (bms (egaf-get app :benchmarks))
                (pqs (egaf-get app :pinned-quotes))
                (nfont (egaf-market-ui--num-font st))
                (save-syms
                 (lambda (next-syms)
                   (if bm-p
                       (progn
                         (egaf-set app :benchmark-symbols next-syms)
                         (egaf-market-api-save-settings-async app)
                         (egaf-market-api-refresh-benchmarks app next-syms))
                     (egaf-set app :pinned-symbols next-syms)
                     (egaf-market-api-save-settings-async app))))
                (add-code
                 (lambda ()
                   (let* ((raw (string-trim (or (egaf-untracked (egaf-get papp :code)) "")))
                          (nsym (egaf-market-api-normalize-symbol-input raw)))
                     (when (not (string-empty-p nsym))
                       (egaf-set papp :code "")
                       (if bm-p
                           (egaf-market-api-add-benchmark app nsym)
                         (unless (member nsym syms)
                           (egaf-market-api-toggle-pin-symbol app nsym))))))))
           (egaf-vstack :id 'mkt-strip-manager-modal
                        :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             (egaf-hstack :width 'fill :height 42.0 :padding '(0 14)
                          :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-text (if bm-p "指数行情条顺序与标的管理" "底栏钉选盯盘顺序与管理")
                            :size 13.0 :weight 'bold :color (egaf-style-get st :text))
                 (egaf-market-ui--meta-sep st 11.0)
                 (egaf-text (format "共 %d 项" (length syms))
                            :size 10.5 :font nfont
                            :color (egaf-style-get st :text-muted)))
               (egaf-ui-button
                "关闭 ESC" :id 'mkt-sm-close :variant 'ghost :size 'xs
                :on-click (lambda (_e)
                            (when-let* ((p (egaf-popup-active)))
                              (egaf-popup-close p)))))
             (egaf-hstack :width 'fill :padding '(8 14) :gap 6.0 :align 'center
                          :bg (egaf-style-get st :bg-subtle)
                          :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
               (egaf-ui-input :bind :code :id 'mkt-sm-add-input
                              :flex 1.0 :height 27.0 :radius 4.5 :font-size 11.0
                              :placeholder "输入股票 / ETF / 指数代码直接添加…"
                              :on-submit (lambda (_v) (funcall add-code)))
               (egaf-ui-button "+ 添加" :id 'mkt-sm-add-btn :variant 'primary :size 'xs
                               :on-click (lambda (_e) (funcall add-code)))
               (when bm-p
                 (egaf-ui-button
                  "恢复默认" :id 'mkt-sm-reset-btn :variant 'secondary :size 'xs
                  :on-click (lambda (_e)
                              (funcall save-syms
                                       (copy-sequence egaf-market-api-default-benchmarks))))))
             (if (null syms)
                 (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
                   (egaf-text "当前暂无钉选标的，可在上方输入代码或在任意标的上点钉选图标"
                              :size 11.0 :color (egaf-style-get st :text-muted)))
               (egaf-scroll :id 'mkt-sm-scroll :scroll-id 'mkt-sm-scroll
                            :width 'fill :flex 1.0
                 (egaf-vstack :width 'fill :padding '(8 12) :gap 3.5
                   (egaf-ui-reorder-list
                    :key 'sm-ro :id 'mkt-sm-reorder :style st
                    :items syms :item-height 33.0 :gap 3.5
                    :dom-id #'identity
                    :on-reorder
                    (lambda (from-i to-i)
                      (funcall save-syms
                               (egaf-market-api-reorder-list-nth syms from-i to-i)))
                    :render-item
                    (lambda (s sidx is-dragging)
                      (let* ((q (or (cl-find s bms :test #'equal :key (lambda (r) (plist-get r :symbol)))
                                    (cl-find s pqs :test #'equal :key (lambda (r) (plist-get r :symbol)))
                                    (cl-find s wl  :test #'equal :key (lambda (r) (plist-get r :symbol)))))
                             (cat-pl (cdr (assoc s egaf-market-api-benchmark-catalog)))
                             (nm (or (plist-get q :name)
                                     (plist-get cat-pl :name)
                                     (egaf-market-api-lookup-symbol-name s)
                                     s))
                             (pct (plist-get q :change_pct)))
                        (egaf-hstack :key (format "sm-r-%s" s)
                                     :id (intern (format "mkt-sm-item-%s" s))
                                     :width 'fill :height 33.0 :padding '(0 8 0 6) :gap 8.0
                                     :radius 5.0 :align 'center
                                     :cursor (if is-dragging 'grabbing 'hand)
                                     :bg (if is-dragging
                                             (egaf-style-get st :surface-selected)
                                           (egaf-style-get st :surface))
                                     :border (list 1.0 (if is-dragging
                                                           (egaf-style-get st :accent)
                                                         (egaf-style-get st :border-subtle)))
                          (egaf-ui-drag-handle
                           :size 12.0 :style st
                           :id (intern (format "mkt-sm-grip-%d" sidx))
                           :tooltip "按住上下拖动调整显示先后顺序")
                          (egaf-text nm :flex 1.0 :size 11.4 :weight 'medium
                                     :color (egaf-style-get st :text) :ellipsis t)
                          (egaf-text (egaf-market-ui--short-code s)
                                     :width 76.0 :size 10.2 :font nfont
                                     :color (egaf-style-get st :text-muted))
                          (egaf-text (egaf-market-ui--fmt-pct pct)
                                     :width 58.0 :align 'right :size 10.5 :font nfont
                                     :weight 'medium
                                     :color (egaf-market-ui--delta-color app st pct))
                          (egaf-market-ui--gm-icon-btn
                           'close
                           :id (intern (format "mkt-sm-rm-%s" s))
                           :key (format "sm-rm-%s" s)
                           :st st :size 22.0 :danger t
                           :tooltip "从栏位移除"
                           :on-click
                           (lambda (_ev)
                             (if bm-p
                                 (egaf-market-api-remove-benchmark app s)
                               (egaf-market-api-toggle-pin-symbol app s)))))))))))
             (egaf-hstack :width 'fill :height 36.0 :padding '(0 14)
                          :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-top (list 1.0 (egaf-style-get st :border))
               (egaf-text "按住左侧手柄拖动即可调整栏位从左到右的展示顺序"
                          :size 10.0 :color (egaf-style-get st :text-muted))
               (egaf-ui-button
                "完成" :id 'mkt-sm-done :variant 'primary :size 'xs
                :on-click (lambda (_e)
                            (when-let* ((p (egaf-popup-active)))
                              (egaf-popup-close p))))))))))))

(defun egaf-market-ui-open-watchlist-io (app &optional initial-mode preset-group-name)
  "Open centered EGAF GPU Watchlist Import & Export modal on APP.
INITIAL-MODE selects `import' (default) or `export'; optional PRESET-GROUP-NAME
pre-fills the target group name."
  (when (egaf-live-p app)
    (when (fboundp 'egaf-market-ui-close-hover-preview-card)
      (egaf-market-ui-close-hover-preview-card app t))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame)))
           (default-exp (expand-file-name "egaf-watchlist.blk" "~/Downloads"))
           (init-tab (if (eq initial-mode 'export) 'export 'import))
           (debounce-box (list nil))
           (req-gen-box (list 0)))
      (egaf-popup-open
       :name 'egaf-market-watchlist-io
       :scrim-app app
       :parent-frame (egaf-market-ui--gui-parent-frame app)
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
       :placement 'center
       :width 696
       :height 512
       :input-id 'mkt-wlio-paste-area
       :on-close
       (lambda (&rest _)
         (when (timerp (car debounce-box))
           (cancel-timer (car debounce-box))
           (setcar debounce-box nil)))
       :state (list :mode init-tab
                    :file-path ""
                    :paste-text ""
                    :group-name (or preset-group-name "")
                    :preview nil
                    :loading nil
                    :sel-sym nil
                    :exp-format "blk"
                    :exp-group ""
                    :exp-path default-exp)
       :keymap
       (lambda (_papp popup)
         (let ((km (make-sparse-keymap)))
           (dolist (k '("<escape>" "C-g"))
             (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
           km))
       :render
       (lambda (papp st _vw _vh)
         (let* ((mode (egaf-get papp :mode 'import))
                (sel-fp (string-trim (or (egaf-get papp :file-path) "")))
                (preview (egaf-get papp :preview))
                (loading (egaf-get papp :loading nil))
                (p-items (plist-get preview :items))
                (unrec (plist-get preview :unrecognized_tokens))
                (cur-gn (string-trim (or (egaf-get papp :group-name) "")))
                (exp-fmt (egaf-get papp :exp-format "blk"))
                (exp-grp (egaf-get papp :exp-group ""))
                (groups (egaf-get app :watchlist-groups))
                (nfont (egaf-market-ui--num-font st))
                (run-preview
                 (lambda (&optional quiet)
                   (when (timerp (car debounce-box))
                     (cancel-timer (car debounce-box))
                     (setcar debounce-box nil))
                   (let ((fp (string-trim (or (egaf-untracked (egaf-get papp :file-path)) "")))
                         (tx (string-trim (or (egaf-untracked (egaf-get papp :paste-text)) ""))))
                     (if (and (string-empty-p fp) (string-empty-p tx))
                         (progn
                           (egaf-batch
                             (egaf-set papp :loading nil)
                             (egaf-set papp :preview nil))
                           (unless quiet
                             (egaf-ui-notify app "请先输入股票代码/简称、粘贴文本或选择自选文件"
                                             :variant 'warning :placement 'top-center)))
                       (let ((my-gen (cl-incf (car req-gen-box))))
                         (egaf-set papp :loading t)
                         (egaf-market-api-watchlist-import-preview
                          app (list :file_path fp :text tx)
                          (lambda (ok data err)
                            (when (and (egaf-live-p papp)
                                       (= my-gen (car req-gen-box)))
                              (egaf-batch
                                (egaf-set papp :loading nil)
                                (if ok
                                    (progn
                                      (egaf-set papp :preview data)
                                      (when (and (string-empty-p
                                                  (string-trim (or (egaf-untracked (egaf-get papp :group-name)) "")))
                                                 (stringp (plist-get data :suggested_group))
                                                 (not (string-empty-p (plist-get data :suggested_group))))
                                        (egaf-set papp :group-name (plist-get data :suggested_group))))
                                  (unless quiet
                                    (egaf-ui-notify app (format "解析失败: %s" err)
                                                    :variant 'warning :placement 'top-center))))))))))))
                (schedule-auto-preview
                 (lambda ()
                   (when (timerp (car debounce-box))
                     (cancel-timer (car debounce-box)))
                   (setcar debounce-box
                           (run-at-time
                            0.30 nil
                            (lambda ()
                              (setcar debounce-box nil)
                              (when (egaf-live-p papp)
                                (funcall run-preview t))))))))
           (egaf-vstack :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             ;; Header
             (egaf-hstack :width 'fill :height 42.0 :padding '(0 14)
                          :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :gap 10.0 :align 'center
                 (egaf-text "券商自选零登录导入与备份" :size 13.0 :weight 'bold
                            :color (egaf-style-get st :text))
                 (egaf-ui-segmented
                  '((import "导入自选")
                    (export "导出备份"))
                  :bind :mode :id 'mkt-wlio-tabs :height 26.0 :item-width 84.0))
               (egaf-ui-button
                "关闭 ESC" :id 'mkt-wlio-close :variant 'ghost :size 'xs
                :on-click (lambda (_e)
                            (when-let* ((p (egaf-popup-active)))
                              (egaf-popup-close p)))))
             (if (eq mode 'export)
                 ;; Export Sub-Tab
                 (egaf-vstack :width 'fill :flex 1.0 :padding '(16 18) :gap 14.0
                   (egaf-text "将当前自选股或指定分组一键导出为通达信、东方财富、CSV 或纯代码清单，便于跨设备与跨终端同步。"
                              :size 11.5 :color (egaf-style-get st :text-secondary) :wrap t)
                   (egaf-vstack :width 'fill :gap 6.0
                     (egaf-text "导出格式" :size 11.0 :weight 'bold :color (egaf-style-get st :text))
                     (egaf-hstack :gap 6.0 :wrap t :align 'center
                       (cl-loop
                        for pair in '(("blk" . ("通达信板块 (.blk)" . ".blk"))
                                      ("ebk" . ("通达信/东财 (.ebk)" . ".ebk"))
                                      ("csv" . ("标准表格 (.csv)"   . ".csv"))
                                      ("txt" . ("纯代码清单 (.txt)" . ".txt")))
                        collect
                        (let ((fmt (car pair))
                              (lbl (caadr pair))
                              (ext (cdadr pair)))
                          (egaf-market-ui--chip
                           lbl :id (intern (format "mkt-wlio-fmt-%s" fmt))
                           :st st :active (equal exp-fmt fmt) :filled-idle t
                           :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                           :on-click
                           (lambda (_e)
                             (let* ((cur-p (or (egaf-untracked (egaf-get papp :exp-path)) default-exp))
                                    (next-p (concat (file-name-sans-extension cur-p) ext)))
                               (egaf-batch
                                 (egaf-set papp :exp-format fmt)
                                 (egaf-set papp :exp-path next-p)))))))))
                   (egaf-vstack :width 'fill :gap 6.0
                     (egaf-text "导出范围" :size 11.0 :weight 'bold :color (egaf-style-get st :text))
                     (egaf-hstack :gap 6.0 :wrap t :align 'center
                       (egaf-market-ui--chip
                        (format "全部自选 (%d)" (length (egaf-get app :watchlist)))
                        :id 'mkt-wlio-scope-all :st st
                        :active (string-empty-p exp-grp) :filled-idle t
                        :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                        :on-click (lambda (_e) (egaf-set papp :exp-group "")))
                       (mapcar
                        (lambda (g)
                          (let ((gid (plist-get g :id))
                                (gnm (or (plist-get g :name) "分组"))
                                (gcnt (length (plist-get g :symbols))))
                            (egaf-market-ui--chip
                             (format "%s (%d)" gnm gcnt)
                             :id (intern (format "mkt-wlio-scope-%s" gid))
                             :st st :active (equal exp-grp gid) :filled-idle t
                             :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                             :on-click (lambda (_e) (egaf-set papp :exp-group gid)))))
                        groups)))
                   (egaf-vstack :width 'fill :gap 6.0
                     (egaf-text "目标文件路径" :size 11.0 :weight 'bold :color (egaf-style-get st :text))
                     (egaf-hstack :width 'fill :gap 8.0 :align 'center
                       (egaf-ui-input :bind :exp-path :id 'mkt-wlio-exp-path
                                      :flex 1.0 :height 26.0 :radius 5.0 :font-size 11.0
                                      :placeholder "输入导出文件保存路径…")
                       (egaf-ui-button
                        "导出至文件" :id 'mkt-wlio-do-export :variant 'primary :size 'xs
                        :on-click
                        (lambda (_e)
                          (egaf-market-api-watchlist-export
                           app (list :format exp-fmt
                                     :group_id exp-grp
                                     :file_path (egaf-untracked (egaf-get papp :exp-path))))))
                       (egaf-ui-button
                        "复制到剪贴板" :id 'mkt-wlio-copy-export :variant 'secondary :size 'xs
                        :on-click
                        (lambda (_e)
                          (egaf-market-api-watchlist-export
                           app (list :format exp-fmt :group_id exp-grp :file_path "")
                           (lambda (ok data _err)
                             (when (and ok (stringp (plist-get data :content)))
                               (kill-new (plist-get data :content))
                               (egaf-ui-notify app "已将自选代码清单复制到系统剪贴板"
                                               :variant 'success :placement 'top-center))))))))
                   (egaf-spacer))
               ;; Import Sub-Tab (Single Unified Smart Input + Live Auto-Preview + Pill Group Selector)
               (egaf-vstack :width 'fill :flex 1.0
                 (egaf-vstack :width 'fill :padding '(10 14) :gap 8.0
                              :bg (egaf-style-get st :bg-subtle)
                              :border-bottom (list 1.0 (egaf-style-get st :border))
                   (egaf-hstack :width 'fill :gap 8.0 :align 'center :justify 'between
                     (if (not (string-empty-p sel-fp))
                         (egaf-hstack :gap 6.0 :align 'center
                           (egaf-text (format "已选文件: %s" (file-name-nondirectory sel-fp))
                                      :size 11.0 :weight 'bold
                                      :color (egaf-style-get st :accent))
                           (egaf-market-ui--chip
                            "清除文件 ×" :id 'mkt-wlio-clear-file :st st
                            :height 20.0 :pad-x 6.0 :radius 3.5 :font-size 9.8
                            :on-click (lambda (_e)
                                        (egaf-batch
                                          (egaf-set papp :file-path "")
                                          (egaf-set papp :preview nil)))))
                       (egaf-text "智能输入区 · 自动识别代码、中文简称、CSV 文本或本地文件路径"
                                  :size 10.8 :weight 'medium
                                  :color (egaf-style-get st :text-secondary)))
                     (egaf-hstack :gap 6.0 :align 'center
                       (unless noninteractive
                         (egaf-ui-button
                          "选文件…" :id 'mkt-wlio-browse :variant 'secondary :size 'xs
                          :on-click
                          (lambda (_e)
                            (run-at-time
                             0 nil
                             (lambda ()
                               (let* ((cur (string-trim
                                            (or (egaf-untracked (egaf-get papp :file-path)) "")))
                                      (init-dir
                                       (cond
                                        ((and (not (string-empty-p cur))
                                              (file-directory-p cur))
                                         (file-name-as-directory cur))
                                        ((and (not (string-empty-p cur))
                                              (file-name-directory cur)
                                              (file-directory-p (file-name-directory cur)))
                                         (file-name-directory cur))
                                        (t nil)))
                                      (f (ignore-errors
                                           (read-file-name
                                            "选择通达信(.ebk/.blk) / 东财(.dat) / CSV 自选文件: "
                                            init-dir nil t))))
                                 (when (and (stringp f)
                                            (not (string-empty-p (string-trim f)))
                                            (egaf-live-p papp))
                                   (let ((ef (expand-file-name (string-trim f))))
                                     (if (file-directory-p ef)
                                         (egaf-ui-notify
                                          app "请选择具体自选文件 (.ebk/.blk/.dat/.csv) 而非目录"
                                          :variant 'warning :placement 'top-center)
                                       (egaf-set papp :file-path ef)
                                       (funcall run-preview))))))))))
                       (egaf-ui-button
                        "读剪贴板" :id 'mkt-wlio-paste-clip :variant 'secondary :size 'xs
                        :on-click
                        (lambda (_e)
                          (let ((clip (ignore-errors (current-kill 0 t))))
                            (if (and (stringp clip) (not (string-empty-p (string-trim clip))))
                                (progn
                                  (egaf-batch
                                    (egaf-set papp :file-path "")
                                    (egaf-set papp :paste-text clip))
                                  (funcall run-preview))
                              (egaf-ui-notify app "剪贴板为空" :variant 'warning :placement 'top-center)))))
                       (egaf-ui-button
                        (if loading "解析中…" "重新解析")
                        :id 'mkt-wlio-preview-btn :variant 'secondary :size 'xs
                        :disabled loading
                        :on-click (lambda (_e) (funcall run-preview)))))
                   (egaf-ui-textarea
                    :bind :paste-text :id 'mkt-wlio-paste-area
                    :width 'fill :height 62.0
                    :placeholder "直接输入或粘贴股票代码、中文名称列表 (如 东方财富 三羊马 常山北明 拓维信息 00700.HK NVDA)，或粘贴 .blk/.ebk/.dat/.csv 文件路径，自动实时解析预览…"
                    :on-change
                    (lambda (_val)
                      (unless (string-empty-p (or (egaf-untracked (egaf-get papp :file-path)) ""))
                        (egaf-set papp :file-path ""))
                      (funcall schedule-auto-preview)))
                   (egaf-hstack :width 'fill :gap 8.0 :align 'center :justify 'between
                     (egaf-hstack :gap 5.0 :align 'center :wrap t
                       (egaf-text "归入分组:" :size 10.5
                                  :color (egaf-style-get st :text-secondary))
                       (egaf-market-ui--chip
                        "仅全部自选" :id 'mkt-wlio-pick-grp-none
                        :st st :active (string-empty-p cur-gn) :filled-idle t
                        :height 22.0 :pad-x 7.0 :radius 4.0 :font-size 10.0
                        :on-click (lambda (_e) (egaf-set papp :group-name "")))
                       (mapcar
                        (lambda (g)
                          (let* ((gnm (or (plist-get g :name) "分组"))
                                 (on-p (equal cur-gn gnm)))
                            (egaf-market-ui--chip
                             gnm :id (intern (format "mkt-wlio-pick-grp-%s" (plist-get g :id)))
                             :st st :active on-p :filled-idle t
                             :height 22.0 :pad-x 7.0 :radius 4.0 :font-size 10.0
                             :on-click (lambda (_e)
                                         (egaf-set papp :group-name (if on-p "" gnm))))))
                        (seq-take groups 8))
                       (when (and (not (string-empty-p cur-gn))
                                  (not (cl-find cur-gn groups :test #'equal
                                                :key (lambda (g) (plist-get g :name)))))
                         (egaf-market-ui--chip
                          (format "新组:%s" cur-gn) :id 'mkt-wlio-pick-grp-custom
                          :st st :active t :filled-idle t
                          :height 22.0 :pad-x 7.0 :radius 4.0 :font-size 10.0
                          :on-click (lambda (_e) (egaf-set papp :group-name ""))))
                       (egaf-market-ui--chip
                        "+ 新建分组…" :id 'mkt-wlio-new-group-btn
                        :st st :active nil :filled-idle nil
                        :height 22.0 :pad-x 7.0 :radius 4.0 :font-size 10.0
                        :on-click
                        (lambda (_e)
                          (egaf-ui-prompt
                           app
                           :title "导入并归入新自选分组"
                           :placeholder "输入新分组名称 (如 半导体 / 短线核心)"
                           :initial cur-gn
                           :confirm-label "选定此组"
                           :on-submit
                           (lambda (nn)
                             (let ((clean (string-trim (or nn ""))))
                               (when (and (not (string-empty-p clean)) (egaf-live-p papp))
                                 (egaf-set papp :group-name clean))))))))
                     (cond
                      (loading
                       (egaf-text "正在实时解析与核验行情…"
                                  :size 10.5 :color (egaf-style-get st :text-muted)))
                      (preview
                       (egaf-text
                        (concat
                         (format "识别 %d 只 (新增 %d · 已在自选 %d)"
                                 (or (plist-get preview :total) (length p-items))
                                 (or (plist-get preview :new_count) 0)
                                 (or (plist-get preview :existing_count) 0))
                         (if (consp unrec)
                             (format " · 未匹配: %s" (string-join (seq-take unrec 3) "、"))
                           ""))
                        :size 10.5 :font nfont :weight 'medium
                        :color (egaf-style-get st :accent))))))
                 ;; Preview Data Table
                 (egaf-ui-data-table
                  :key 'mkt-wlio-prev-dt :id 'mkt-wlio-prev-table
                  :scroll-id 'mkt-wlio-prev-scroll
                  :flex 1.0 :row-height 27.0 :row-id :symbol :bind :sel-sym
                  :rows p-items
                  :empty-title "支持股票代码、中文股票简称、通达信 .blk/.ebk、东方财富 .dat 与 CSV 自动识别"
                  :empty-subtitle "在上方输入框直接输入/粘贴或点「选文件…」，自动实时解析并核验行情名称"
                  :columns
                  `((:key :symbol :title "代码" :width 104.0 :mono t
                     :format ,(lambda (v _r) (egaf-market-ui--short-code v)))
                    (:key :name :title "名称" :width (:minmax 120.0 (:fr 1)))
                    (:key :market :title "市场" :width 72.0 :mono t)
                    (:key :last :title "最新价" :width 88.0 :align right :mono t
                     :format ,(lambda (v r) (egaf-market-ui--fmt-price v (plist-get r :decimals))))
                    (:key :in_watchlist :title "状态" :width 86.0
                     :render
                     ,(lambda (v _r _sel s)
                        (egaf-box :width 'fill :height 25.0 :padding '(0 6)
                                  :align 'start :justify 'center
                          (egaf-text (if v "已在自选" "待新增")
                                     :size 10.0 :weight (if v 'normal 'medium)
                                     :color (if v
                                                (egaf-style-get s :text-muted)
                                              (egaf-style-get s :accent))))))))
                 ;; Footer Commit Action
                 (egaf-hstack :width 'fill :height 38.0 :padding '(0 14)
                              :justify 'between :align 'center
                              :bg (egaf-style-get st :surface-chrome)
                              :border-top (list 1.0 (egaf-style-get st :border))
                   (egaf-text "全程纯本地离线解析 + 实时行情核验名称，无需登录任何券商账号"
                              :size 10.0 :color (egaf-style-get st :text-muted))
                   (egaf-ui-button
                    (format "确认导入 %d 只自选标的" (length p-items))
                    :id 'mkt-wlio-commit :variant 'primary :size 'xs
                    :disabled (null p-items)
                    :on-click
                    (lambda (_e)
                      (let ((syms (delq nil (mapcar (lambda (r) (plist-get r :symbol)) p-items)))
                            (gnm (string-trim (or (egaf-untracked (egaf-get papp :group-name)) ""))))
                        (when syms
                          (egaf-market-api-watchlist-import-commit
                           app (list :symbols (vconcat syms) :group_name gnm)
                           (lambda (ok _res _err)
                             (when (and ok (egaf-popup-active))
                               (egaf-popup-close (egaf-popup-active)))))))))))))))))))


;;;; Centered GPU Post-Market Data Download & Local SQLite Warehouse Center (Tongdaxin Standard)

(defun egaf-market-ui--dl-checkbox-icon (checked-p st)
  "Render crisp `15x15' vector checkbox for the Data Download Center."
  (let ((acc (egaf-style-get st :accent))
        (brd (egaf-style-get st :border-strong)))
    (egaf-box :width 15.0 :height 15.0 :radius 3.5 :flex-shrink 0.0
              :align 'center :justify 'center
              :bg (when checked-p acc)
              :border (unless checked-p (list 1.4 brd))
      (when checked-p
        (egaf-vector
         :width 10.0 :height 10.0 :view-box 'pixel :pointer-events 'none
         :render
         (lambda (_w _h)
           (list (list :line :x1 1.8 :y1 5.2 :x2 4.1 :y2 7.6
                       :stroke "#ffffff" :line-width 1.6)
                 (list :line :x1 4.1 :y1 7.6 :x2 8.4 :y2 2.4
                       :stroke "#ffffff" :line-width 1.6))))))))

(defun egaf-market-ui--dl-cat-status (cat-key cat-pl sync-scope sync-span exp-ymd st)
  "Compute `(STATUS-TEXT SUB-TEXT COLOR FRESH-P)' for Tongdaxin dataset CAT-KEY."
  (let* ((syms (or (plist-get cat-pl :symbols) 0))
         (rows (or (plist-get cat-pl :rows) 0))
         (cov-to (or (plist-get cat-pl :coverage_to) ""))
         (w-syn (or (plist-get cat-pl :watch_synced) 0))
         (w-tot (or (plist-get cat-pl :watch_total) 0))
         (up-p (plist-get cat-pl :up_to_date))
         (ok-col (egaf-style-get st :success))
         (warn-col (egaf-style-get st :warning))
         (sec-col (egaf-style-get st :text-secondary))
         (mut-col (egaf-style-get st :text-muted))
         (span-ok-p
          (if (not (equal cat-key "daily"))
              t
            (pcase sync-span
              ("1y"  (if (plist-member cat-pl :span_1y_ready)
                         (not (null (plist-get cat-pl :span_1y_ready)))
                       (>= rows (* 180 (max 1 syms)))))
              ("3y"  (if (plist-member cat-pl :span_3y_ready)
                         (not (null (plist-get cat-pl :span_3y_ready)))
                       (>= rows (* 520 (max 1 syms)))))
              ("all" (if (plist-member cat-pl :span_all_ready)
                         (not (null (plist-get cat-pl :span_all_ready)))
                       (>= rows (* 900 (max 1 syms)))))
              (_ t))))
         (scope-fresh-p
          (and span-ok-p
               (cond
                ((equal cat-key "daily")
                 (pcase sync-scope
                   ("all_cn" (not (null (plist-get cat-pl :all_ready))))
                   ("core_indices" (not (null (plist-get cat-pl :core_ready))))
                   (_ (not (null up-p)))))
                ((equal cat-key "market_review")
                 (not (null up-p)))
                ((equal sync-scope "watchlist")
                 (not (null up-p)))
                ((equal sync-scope "core_indices")
                 (if (plist-member cat-pl :core_ready)
                     (not (null (plist-get cat-pl :core_ready)))
                   (and (>= syms 220)
                        (not (string-empty-p cov-to))
                        (or (string-empty-p exp-ymd) (not (string< cov-to exp-ymd))))))
                (t
                 (if (plist-member cat-pl :all_ready)
                     (not (null (plist-get cat-pl :all_ready)))
                   (and (>= syms 240)
                        (not (string-empty-p cov-to))
                        (or (string-empty-p exp-ymd) (not (string< cov-to exp-ymd))))))))))
    (cond
     ;; 1. Completely fresh for the active scope
     (scope-fresh-p
      (list (if (not (string-empty-p cov-to))
                (format "✓ 已最新 · 至 %s" cov-to)
              "✓ 今日已同步")
            (cond ((equal cat-key "market_review")
                   (format "已归档 %d 份盘后榜单" rows))
                  ((equal cat-key "f9_finance")
                   (format "已存 %d 只财务与板块档案" syms))
                  ((equal sync-scope "watchlist")
                   (format "%d/%d 只 · %d 根 K 线" w-syn (max w-syn w-tot) rows))
                  (t
                   (format "已存 %d 只 · %d 根 K 线" syms rows)))
            ok-col
            t))
     ;; 2. Has local data, but either behind latest trade date or narrower than chosen scope
     ((> rows 0)
      (let* ((fresh-syms (or (plist-get cat-pl :fresh_symbols) 0))
             (target-min (cond ((equal cat-key "daily")
                                (if (equal sync-scope "all_cn") 4500 250))
                               (t 240)))
             (behind-date-p (and (not (string-empty-p cov-to))
                                 (not (string-empty-p exp-ymd))
                                 (string< cov-to exp-ymd)))
             (universe-stored-p (and (not (equal sync-scope "watchlist"))
                                     (>= syms target-min))))
        (list (cond (behind-date-p
                     (format "待补齐 · 至 %s" cov-to))
                    ((and (equal sync-scope "watchlist") (> w-tot 0) (< w-syn w-tot))
                     (format "部分同步 (%d/%d 只)" w-syn w-tot))
                    ((and universe-stored-p (not span-ok-p))
                     "待补齐全量历史")
                    ((and universe-stored-p (> fresh-syms 0))
                     (format "待增量至 %s (%d/%d 只)"
                             (if (string-empty-p exp-ymd) cov-to exp-ymd)
                             fresh-syms syms))
                    (universe-stored-p
                     (format "待增量同步 · 已存 %d 只" syms))
                    ((equal sync-scope "all_cn")
                     (format "本地已存 %d 只 (待扩全市场)" syms))
                    ((equal sync-scope "core_indices")
                     (format "本地已存 %d 只 (待扩核心300)" syms))
                    ((not (string-empty-p cov-to))
                     (format "已缓存 · 至 %s" cov-to))
                    (t "已有部分缓存"))
              (cond ((equal cat-key "market_review")
                     (format "已存 %d 份历史榜单" rows))
                    ((equal cat-key "f9_finance")
                     (format "已存 %d 只 (自选 %d/%d)" syms w-syn w-tot))
                    (t
                     (format "已存 %d 只 · %d 根 K 线" syms rows)))
              (if (or behind-date-p universe-stored-p) warn-col sec-col)
              nil)))
     ;; 3. Never downloaded yet
     (t
      (list "未下载"
            (pcase cat-key
              ("market_review" "勾选后归档当日板块与龙虎榜")
              ("f9_finance" "勾选后落盘财务、股本与行业概念")
              (_ "本地尚无该周期离线序列"))
            mut-col
            nil)))))

(defun egaf-market-ui-open-data-download (app)
  "Open Tongdaxin-style Post-Market Data Download & Maintenance Center."
  (when (egaf-live-p app)
    ;; Pre-hydrate local SQLite warehouse inventory synchronously via C `egaf-db'
    ;; before `egaf-popup-open' so Frame 0 renders real counts with zero layout jump.
    (when (null (egaf-untracked (egaf-get app :db-stats)))
      (when-let* ((local-dbs (egaf-market-api--read-local-db-stats)))
        (egaf-set app :db-stats local-dbs)))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame)))
           (pop
            (egaf-popup-open
             :name 'egaf-market-data-download
             :scrim-app app
             :parent-frame (egaf-market-ui--gui-parent-frame app)
             :anchor-window src-win
             :palette pal
             :aesthetic 'modern
             :style-overrides ovr
             :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
             :placement 'center
             :width 696
             :height 558
             :resizable t
             :min-width 580
             :min-height 504
             :state '(:ready t)
             :keymap
             (lambda (_papp popup)
               (let ((km (make-sparse-keymap)))
                 (dolist (k '("<escape>" "C-g" "q"))
                   (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
                 km))
             :render
             (lambda (_papp st _vw _vh)
               (let* ((nfont (egaf-market-ui--num-font st))
                      (dbs (egaf-get app :db-stats))
                      (sync-st (egaf-get app :data-sync-status))
                      (cats (plist-get sync-st :categories))
                      (sync-run (egaf-get app :data-sync-running nil))
                      (sync-prog (egaf-get app :data-sync-progress))
                      (sync-scope (let ((s (egaf-get app :data-sync-scope "watchlist")))
                                    (if (member s '("watchlist" "core_indices" "all_cn"))
                                        s
                                      "watchlist")))
                      (checked-ds (or (egaf-get app :data-sync-datasets)
                                      '("daily" "min5_60" "f9_finance")))
                      (sync-span (let ((sp (egaf-get app :data-sync-span "incremental")))
                                   (if (member sp '("incremental" "1y" "3y" "all"))
                                       sp
                                     "incremental")))
                      (force-p (egaf-get app :data-sync-force nil))
                      (last-res (egaf-get app :data-sync-last-result))
                      (auto-sync (egaf-get app :auto-sync-data t))
                      (post-remind (egaf-get app :post-market-remind t))
                      (prog-done (or (plist-get sync-prog :done) 0))
                      (prog-tot (max 1 (or (plist-get sync-prog :total) 1)))
                      (prog-pct (min 100 (max 0 (or (plist-get sync-prog :pct)
                                                    (round (* 100.0 (/ (float prog-done) prog-tot)))))))
                      (prog-sym (or (plist-get sync-prog :symbol) ""))
                      (prog-phase (or (plist-get sync-prog :phase_label) "行情序列"))
                      (prog-upd (or (plist-get sync-prog :series_updated) 0))
                      (prog-skip (or (plist-get sync-prog :skipped_fresh) 0))
                      (exp-ymd (or (plist-get sync-st :expected_trade_date) ""))
                      (last-at (or (plist-get sync-st :last_sync_at)
                                   (plist-get dbs :last_sync_at) ""))
                      (last-sum (or (plist-get sync-st :last_sync_summary)
                                    (plist-get dbs :last_sync_summary) ""))
                      (needs-sync (plist-get sync-st :needs_sync))
                      (unsynced-n (or (plist-get sync-st :unsynced_count) 0))
                      (miss-days (or (plist-get sync-st :missing_trade_days) 0))
                      (target-n (or (plist-get sync-st :target_count)
                                    (length (egaf-get app :watchlist))))
                      (cached-n (or (plist-get dbs :cached_symbols) 0))
                      (bars-n (or (plist-get dbs :ohlcv_rows) (plist-get dbs :daily_bars_total) 0))
                      (f9-n (or (plist-get dbs :f9_entries) 0))
                      (ds-n (or (plist-get dbs :dataset_entries) 0))
                      (size-kb (or (plist-get dbs :size_kb) 0.0))
                      (cov-from (or (plist-get dbs :coverage_from) ""))
                      (cov-to (or (plist-get dbs :coverage_to) ""))
                      (dataset-specs
                       '(("daily"
                          "日线与周月季线 (前复权 K 线 + 除权因子)"
                          "支撑长中线趋势看盘、均线/MACD/筹码峰计算、离线技术形态选股与策略回测")
                         ("min5_60"
                          "5 分钟 / 15 分钟 / 60 分钟周期 K 线"
                          "支撑波段买卖点、60 分钟级别背离与多周期共振分析，看盘切换周期零等待")
                         ("min1_intra"
                          "1 分钟高频 K 线与近 5 日分时线"
                          "支撑日内超短复盘、5 日分时连看与分时放量突破细节回放")
                         ("f9_finance"
                          "F9 专业财务、股本除权与行业概念板块"
                          "对应通达信专业财务包：ROE/营收净利/十大股东/总股本流通盘/所属一二三级行业与概念")
                         ("market_review"
                          "行业概念板块排行、涨跌分布与龙虎榜归档"
                          "归档当日全市场板块资金流、涨跌停连板梯队、龙虎榜席位与主力异动快照")))
                      (checked-statuses
                       (mapcar
                        (lambda (dk)
                          (egaf-market-ui--dl-cat-status
                           dk (plist-get cats (intern (concat ":" dk)))
                           sync-scope sync-span exp-ymd st))
                        checked-ds))
                      (stale-checked-n
                       (cl-count-if-not (lambda (quad) (nth 3 quad)) checked-statuses))
                      (all-checked-fresh
                       (and (consp checked-ds) (= stale-checked-n 0))))
                 (egaf-vstack :width 'fill :height 'fill
                              :bg (egaf-style-get st :surface)
                              :border (list 1.0 (egaf-style-get st :border-strong))
                              :radius 8.0 :overflow 'hidden
                   ;; 1. Header with crystal-clear sync watermark status
                   (egaf-hstack :width 'fill :height 42.0 :padding '(0 14)
                                :justify 'between :align 'center
                                :bg (egaf-style-get st :surface-chrome)
                                :border-bottom (list 1.0 (egaf-style-get st :border))
                     (egaf-hstack :gap 8.0 :align 'center
                       (egaf-text "盘后数据下载与本地数据维护中心" :size 13.0 :weight 'bold
                                  :color (egaf-style-get st :text))
                       (egaf-market-ui--meta-sep st 11.0)
                       (egaf-text
                        (cond (sync-run
                               (format "正在同步 %d%% · %s" prog-pct prog-phase))
                              (all-checked-fresh
                               (format "✓ 所选数据已同步至 %s"
                                       (if (string-empty-p exp-ymd) "最新交易日" exp-ymd)))
                              (needs-sync
                               (format "自选差 %d 个交易日 (%d 只待补齐)" (max 1 miss-days) unsynced-n))
                              ((not (string-empty-p exp-ymd))
                               (format "基准交易日 %s" exp-ymd))
                              (t "SQLite WAL 永久离线行情仓"))
                        :size 10.5 :font nfont :weight 'medium
                        :color (cond (sync-run (egaf-style-get st :accent))
                                     (all-checked-fresh (egaf-style-get st :success))
                                     (needs-sync (egaf-style-get st :warning))
                                     (t (egaf-style-get st :text-secondary)))))
                     (egaf-ui-button "关闭 ESC" :id 'mkt-dl-close :variant 'ghost :size 'xs
                                  :on-click (lambda (_e)
                                              (when-let* ((p (egaf-popup-active)))
                                                (egaf-popup-close p)))))
                   ;; 2. Read-Only Local Warehouse Inventory Strip (zero button fills on metrics)
                   (egaf-hstack :width 'fill :height 32.0 :padding '(0 14) :gap 8.0 :align 'center
                                :bg (egaf-style-get st :bg-subtle)
                                :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                     (egaf-text (format "K 线标的 %d 只" cached-n)
                                :size 10.2 :font nfont :weight 'medium
                                :color (egaf-style-get st :text))
                     (egaf-market-ui--meta-sep st 9.5)
                     (egaf-text (format "总 K 线 %d 根" bars-n)
                                :size 10.2 :font nfont
                                :color (egaf-style-get st :text-secondary))
                     (egaf-market-ui--meta-sep st 9.5)
                     (egaf-text (format "F9 财务 %d 只" f9-n)
                                :size 10.2 :font nfont
                                :color (egaf-style-get st :text-secondary))
                     (egaf-market-ui--meta-sep st 9.5)
                     (egaf-text (format "榜单归档 %d 份" ds-n)
                                :size 10.2 :font nfont
                                :color (egaf-style-get st :text-secondary))
                     (when (and (not (string-empty-p cov-from)) (not (string-empty-p cov-to)))
                       (list
                        (egaf-market-ui--meta-sep st 9.5)
                        (egaf-text (format "%s ~ %s" cov-from cov-to)
                                   :size 10.0 :font nfont
                                   :color (egaf-style-get st :text-muted))))
                     (egaf-spacer)
                     (egaf-text (if (> size-kb 1024.0)
                                    (format "占用 %.1f MB" (/ size-kb 1024.0))
                                  (format "占用 %.0f KB" size-kb))
                                :size 10.0 :font nfont
                                :color (egaf-style-get st :text-muted)))
                   ;; 3. Scope & Time-Span Selector Strip (Tongdaxin 品种范围 × 时间跨度)
                   (egaf-vstack :width 'fill :padding '(8 14) :gap 6.0
                                :bg (egaf-style-get st :surface)
                                :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                     (egaf-hstack :width 'fill :gap 6.0 :align 'center
                       (egaf-text "下载品种" :size 10.5 :weight 'medium :width 54.0
                                  :color (egaf-style-get st :text-muted))
                       (cl-loop
                        for pair in `(("watchlist"    . ,(format "自选与持仓 (%d只)" (max 1 target-n)))
                                      ("core_indices" . "沪深核心 300 股 + 主流 ETF")
                                      ("all_cn"       . "全市场沪深京 A 股 (5300+只)"))
                        collect
                        (let ((sk (car pair))
                              (slbl (cdr pair)))
                          (egaf-market-ui--chip
                           slbl :id (intern (format "mkt-dl-scope-%s" sk))
                           :st st :active (equal sync-scope sk) :filled-idle t
                           :height 23.0 :pad-x 9.0 :radius 4.5 :font-size 10.5
                           :on-click
                           (lambda (_e)
                             (unless sync-run
                               (egaf-batch
                                 (egaf-set app :data-sync-scope sk)
                                 (cond
                                  ((and (equal sk "all_cn")
                                        (equal (egaf-untracked (egaf-get app :data-sync-datasets))
                                               '("daily" "min5_60" "f9_finance")))
                                   (egaf-set app :data-sync-datasets '("daily")))
                                 ((and (equal sk "watchlist")
                                       (equal (egaf-untracked (egaf-get app :data-sync-datasets))
                                              '("daily")))
                                  (egaf-set app :data-sync-datasets
                                            '("daily" "min5_60" "f9_finance")))))
                               (egaf-market-api-save-snapshot-async app)))))))
                     (egaf-hstack :width 'fill :gap 6.0 :align 'center
                       (egaf-text "时间跨度" :size 10.5 :weight 'medium :width 54.0
                                  :color (egaf-style-get st :text-muted))
                       (cl-loop
                        for pair in '(("incremental" . "智能增量补齐 (秒跳已最新)")
                                      ("1y"          . "近 1 年")
                                      ("3y"          . "近 3 年")
                                      ("all"         . "上市以来全量"))
                        collect
                        (let ((spk (car pair))
                              (splbl (cdr pair)))
                          (egaf-market-ui--chip
                           splbl :id (intern (format "mkt-dl-span-%s" spk))
                           :st st :active (equal sync-span spk) :filled-idle t
                           :height 22.0 :pad-x 8.5 :radius 4.0 :font-size 10.2
                           :on-click (lambda (_e)
                                       (unless sync-run
                                         (egaf-set app :data-sync-span spk)
                                         (egaf-market-api-save-snapshot-async app))))))
                       (egaf-spacer)
                       (egaf-market-ui--chip
                        "强制重下修复" :id 'mkt-dl-force-toggle
                        :st st :active force-p :gold force-p
                        :height 22.0 :pad-x 7.5 :radius 4.0 :font-size 10.0
                        :tooltip "忽略本地水位线重新拉取并覆盖重算前复权因子"
                        :on-click (lambda (_e)
                                    (unless sync-run
                                      (egaf-update app :data-sync-force #'not))))))
                   ;; 4. 5 Checkable Tongdaxin Data Categories with Per-Row Sync Watermarks
                   (egaf-scroll :id 'mkt-dl-cat-scroll :scroll-id 'mkt-dl-cat-scroll
                                :width 'fill :flex 1.0
                     (egaf-vstack :width 'fill :padding '(8 14) :gap 6.0
                       (mapcar
                        (lambda (spec)
                          (let* ((dk (nth 0 spec))
                                 (dtitle (nth 1 spec))
                                 (ddesc (nth 2 spec))
                                 (on-p (not (null (member dk checked-ds))))
                                 (cat-pl (plist-get cats (intern (concat ":" dk))))
                                 (quad (egaf-market-ui--dl-cat-status
                                        dk cat-pl sync-scope sync-span exp-ymd st))
                                 (st-main (nth 0 quad))
                                 (st-sub (nth 1 quad))
                                 (st-col (nth 2 quad)))
                            (egaf-hstack :key (format "dl-ds-%s" dk)
                                         :id (intern (format "mkt-dl-ds-%s" dk))
                                         :width 'fill :padding '(7 11) :gap 10.0 :radius 5.5
                                         :align 'center :cursor (if sync-run 'default 'hand)
                                         :bg (if on-p
                                                 (egaf-style-get st :surface-2)
                                               (egaf-style-get st :bg-subtle))
                                         :border (list 1.0 (if on-p
                                                               (egaf-style-get st :border-strong)
                                                             (egaf-style-get st :border-subtle)))
                                         :hover (unless sync-run
                                                  (list :bg (egaf-style-get st :surface-hover)))
                                         :on-click
                                         (lambda (_e)
                                           (unless sync-run
                                             (let* ((cur (or (egaf-untracked (egaf-get app :data-sync-datasets))
                                                             '("daily")))
                                                    (nxt (if (member dk cur)
                                                             (if (> (length cur) 1)
                                                                 (remove dk cur)
                                                               cur)
                                                           (cl-remove-if-not
                                                            (lambda (k) (or (equal k dk) (member k cur)))
                                                            '("daily" "min5_60" "min1_intra"
                                                              "f9_finance" "market_review")))))
                                               (egaf-set app :data-sync-datasets nxt)
                                               (egaf-market-api-save-snapshot-async app))))
                              (egaf-market-ui--dl-checkbox-icon on-p st)
                              (egaf-vstack :flex 1.0 :gap 1.5 :overflow 'hidden
                                (egaf-text dtitle :size 11.5 :weight 'bold
                                           :color (if on-p
                                                      (egaf-style-get st :text)
                                                    (egaf-style-get st :text-secondary))
                                           :ellipsis t)
                                (egaf-text ddesc :size 9.9
                                           :color (egaf-style-get st :text-muted) :ellipsis t))
                              ;; Right-aligned read-only watermark & local count (zero fake button box!)
                              (egaf-vstack :align 'end :gap 1.5 :flex-shrink 0.0
                                (egaf-text st-main :size 10.5 :font nfont :weight 'bold
                                           :color st-col :ellipsis nil)
                                (egaf-text st-sub :size 9.6 :font nfont
                                           :color (egaf-style-get st :text-muted) :ellipsis nil)))))
                        dataset-specs)))
                   ;; 5. Live Progress Bar OR Persistent Last-Download Completion Receipt
                   (egaf-box :width 'fill :padding '(7 14)
                             :bg (egaf-style-get st :bg-subtle)
                             :border-top (list 1.0 (egaf-style-get st :border-subtle))
                     (if sync-run
                         (egaf-vstack :width 'fill :gap 4.5
                           (egaf-hstack :width 'fill :justify 'between :align 'center
                             (egaf-text
                              (if sync-prog
                                  (format "[%s] %d / %d (%d%%) · %s · 已更新 %d 项 · 秒跳已最新 %d 项"
                                          prog-phase prog-done prog-tot prog-pct prog-sym prog-upd prog-skip)
                                "正在扫描本地 SQLite 水位线并构建增量队列…")
                              :size 10.2 :font nfont :weight 'medium
                              :color (egaf-style-get st :text) :ellipsis t)
                             (egaf-text "关闭后仍在后台继续，底栏实时显示进度"
                                        :size 9.6 :color (egaf-style-get st :text-muted)
                                        :flex-shrink 0.0))
                           (egaf-hstack :width 'fill :height 6.0 :radius 3.0 :overflow 'hidden
                                        :bg (egaf-style-get st :track)
                             (egaf-box :flex (max 0.02 (/ (float prog-pct) 100.0))
                                       :height 'fill :bg (egaf-style-get st :accent))
                             (egaf-box :flex (max 0.001 (- 1.0 (/ (float prog-pct) 100.0)))
                                       :height 'fill)))
                       (let* ((res-txt
                               (cond
                                ((and last-res (not (plist-get last-res :cancelled)))
                                 (format "✓ 本次同步完成 (%s)：共校验 %d 项 · 新增/更新 %d 项 · 自动跳过已最新 %d 项 (耗时 %.1fs)"
                                         (or (plist-get last-res :synced_at) "刚刚")
                                         (or (plist-get last-res :synced_symbols) 0)
                                         (or (plist-get last-res :series_updated) 0)
                                         (or (plist-get last-res :skipped_fresh) 0)
                                         (/ (float (or (plist-get last-res :elapsed_ms) 0)) 1000.0)))
                                ((not (string-empty-p last-sum))
                                 (format "✓ 上次下载记录：%s" last-sum))
                                ((not (string-empty-p last-at))
                                 (format "✓ 上次同步时间：%s · 已落盘的历史收盘数据永久有效，无需重复下载" last-at))
                                (all-checked-fresh
                                 "✓ 当前勾选的数据类别均已同步至最新交易日，无需重复下载")
                                (t
                                 "提示：历史收盘 K 线与 F9 财务落盘后永久有效；增量补齐仅拉取缺失交易日，已最新标的 0 网络秒跳")))
                              (res-col (if (or last-res all-checked-fresh (not (string-empty-p last-sum)))
                                           (egaf-style-get st :success)
                                         (egaf-style-get st :text-muted))))
                         (egaf-text res-txt :size 10.0 :font nfont
                                    :color res-col :ellipsis t))))
                   ;; 6. Footer Automation Toggles & Primary Action Button
                   (egaf-hstack :width 'fill :height 44.0 :padding '(0 14)
                                :justify 'between :align 'center
                                :bg (egaf-style-get st :surface-chrome)
                                :border-top (list 1.0 (egaf-style-get st :border))
                     (egaf-hstack :gap 6.0 :align 'center
                       (egaf-market-ui--chip
                        "收盘未同步提醒" :id 'mkt-dl-remind-toggle :st st
                        :active post-remind :filled-idle t :dot t
                        :height 23.0 :pad-x 8.0 :radius 4.5 :font-size 10.2
                        :tooltip "每个交易日 15:05 收盘后若本地数据落后则自动提醒"
                        :on-click (lambda (_e)
                                    (egaf-update app :post-market-remind #'not)
                                    (egaf-market-api-save-settings app)))
                       (egaf-market-ui--chip
                        "空闲自动补全自选" :id 'mkt-dl-auto-sync :st st
                        :active auto-sync :filled-idle t :dot t
                        :height 23.0 :pad-x 8.0 :radius 4.5 :font-size 10.2
                        :tooltip "启动后在后台静默补齐自选股缺失的日线与分钟线"
                        :on-click (lambda (_e)
                                    (egaf-update app :auto-sync-data #'not)
                                    (egaf-market-api-save-settings app)))
                       (egaf-ui-button "清理临时缓存" :id 'mkt-dl-prune :variant 'ghost :size 'xs
                                    :disabled sync-run
                                    :on-click (lambda (_e) (egaf-market-api-db-prune app 30))))
                     (egaf-hstack :gap 8.0 :align 'center
                       (when sync-run
                         (egaf-ui-button
                          "停止下载" :id 'mkt-dl-cancel-btn :variant 'danger :size 'xs
                          :on-click (lambda (_e) (egaf-market-api-data-sync-cancel app))))
                       (egaf-ui-button
                        (cond (sync-run "后台运行并关闭")
                              ((and all-checked-fresh (not force-p))
                               "✓ 本地数据已最新")
                              (force-p
                               (format "强制重下所选 (%d 项)" (length checked-ds)))
                              (t
                               (format "开始增量下载 (%d 项)" (max 1 stale-checked-n))))
                        :id 'mkt-dl-start-btn
                        :variant (if (or sync-run (and all-checked-fresh (not force-p)))
                                     'secondary
                                   'primary)
                        :disabled (and all-checked-fresh (not force-p) (not sync-run))
                        :size 'xs
                        :on-click
                        (lambda (_e)
                          (if sync-run
                              (when-let* ((p (egaf-popup-active)))
                                (egaf-popup-close p))
                            (unless (and all-checked-fresh (not force-p))
                              (egaf-market-api-data-sync-run app sync-scope)))))))))))))
      (egaf-market-api-db-stats app)
      (egaf-market-api-data-sync-status app)
      pop)))


;;;; Exclusive View-Mode State Machine & Companion Mini-Monitor (`egaf-market-float')

(defvar egaf-market-ui--float-popup nil
  "Active modeless `egaf-popup' handle for `M-x egaf-market-float', or nil.")

(defvar egaf-market-ui--view-transitioning nil
  "Non-nil while `egaf-market-ui-set-view-mode' is switching view states.")

(defun egaf-market-ui-float-active-p ()
  "Return non-nil when the companion mini-monitor is genuinely live & visible."
  (when (egaf-popup-p egaf-market-ui--float-popup)
    (let* ((pop egaf-market-ui--float-popup)
           (fapp (egaf-popup-app pop))
           (cf (egaf-popup-frame pop))
           (mock-p (or (egaf-market-ui--mock-backend-p (egaf-app-find 'egaf-market))
                       (not (display-graphic-p)))))
      (cond
       ((not (and (egaf-popup-open-p pop) (egaf-live-p fapp)))
        (setq egaf-market-ui--float-popup nil)
        nil)
       ((and (not mock-p)
             (not (and (framep cf) (frame-live-p cf) (frame-visible-p cf))))
        ;; Purge any stale headless/hidden handle so subsequent commands mount cleanly.
        (setq egaf-market-ui--float-popup nil)
        (ignore-errors (egaf-popup-destroy pop))
        nil)
       (t t)))))

(defun egaf-market-ui--fallback-non-market-buffer (&optional exclude-buf)
  "Pick a live non-internal user buffer (or `*scratch*') replacing EXCLUDE-BUF."
  (or (cl-find-if
       (lambda (b)
         (and (buffer-live-p b)
              (not (eq b exclude-buf))
              (let ((nm (buffer-name b)))
                (and (not (string-prefix-p " " nm))
                     (not (string-prefix-p "*egaf-" nm))
                     (not (string= nm "egfx-events"))))))
       (buffer-list))
      (get-buffer-create "*scratch*")))

(defun egaf-market-ui--hide-main-windows (app)
  "Yield all `*egaf-market*' and sidebar windows back to non-market buffers."
  (when-let* ((act (egaf-popup-active)))
    (unless (egaf-popup-modeless act)
      (ignore-errors (egaf-popup-close act))))
  (when-let* ((sb-buf (get-buffer "*egaf-market-sidebar*")))
    (when (buffer-live-p sb-buf)
      (ignore-errors (kill-buffer sb-buf))))
  (when (egaf-live-p app)
    (let ((buf (egaf-app-buffer app)))
      (when (buffer-live-p buf)
        (dolist (win (get-buffer-window-list buf nil t))
          (when (window-live-p win)
            (if (and (window-parameter win 'window-side)
                     (not (one-window-p t (window-frame win))))
                (ignore-errors (delete-window win))
              ;; Pass `'append' (NEVER any other non-nil value, which kills BUF!)
              (ignore-errors (switch-to-prev-buffer win 'append))
              (when (eq (window-buffer win) buf)
                (set-window-buffer win (egaf-market-ui--fallback-non-market-buffer buf))))))
        (ignore-errors (bury-buffer buf))
        (when (fboundp 'egfx-refresh)
          (ignore-errors (egfx-refresh)))))))

(defun egaf-market-ui--float-header-icon (kind color &optional accent-col)
  "Render `14x14 dp' float titlebar icon KIND in COLOR and ACCENT-COL."
  (egaf-vector
   :width 14.0 :height 14.0 :view-box 'pixel :pointer-events 'none
   :render
   (lambda (_w _h)
     (pcase kind
       ('modules
        (let ((ac (or accent-col color)))
          (list (list :rect :x 1.6 :y 1.6 :w 4.6 :h 4.6 :radius 1.1
                      :stroke color :line-width 1.25)
                (list :rect :x 7.8 :y 1.6 :w 4.6 :h 4.6 :radius 1.1
                      :fill ac)
                (list :rect :x 1.6 :y 7.8 :w 4.6 :h 4.6 :radius 1.1
                      :stroke color :line-width 1.25)
                (list :rect :x 7.8 :y 7.8 :w 4.6 :h 4.6 :radius 1.1
                      :stroke color :line-width 1.25))))
       ('breadth
        (let ((ac (or accent-col color)))
          (list (list :rect :x 1.6 :y 6.8 :w 2.5 :h 5.6 :radius 0.8 :fill ac)
                (list :rect :x 5.75 :y 2.6 :w 2.5 :h 9.8 :radius 0.8 :fill ac)
                (list :rect :x 9.9 :y 5.0 :w 2.5 :h 7.4 :radius 0.8 :fill color))))
       ('corner
        (list (list :rect :x 1.5 :y 1.5 :w 11.0 :h 11.0 :radius 2.2
                    :stroke color :line-width 1.35)
              (list :rect :x 7.2 :y 7.2 :w 3.8 :h 3.8 :radius 1.0
                    :fill (or accent-col color))))
       ('expand
        (list (list :line :x1 8.2 :y1 2.0 :x2 12.0 :y2 2.0 :stroke color :line-width 1.45)
              (list :line :x1 12.0 :y1 2.0 :x2 12.0 :y2 5.8 :stroke color :line-width 1.45)
              (list :line :x1 11.8 :y1 2.2 :x2 7.6 :y2 6.4 :stroke color :line-width 1.45)
              (list :line :x1 5.8 :y1 12.0 :x2 2.0 :y2 12.0 :stroke color :line-width 1.45)
              (list :line :x1 2.0 :y1 12.0 :x2 2.0 :y2 8.2 :stroke color :line-width 1.45)
              (list :line :x1 2.2 :y1 11.8 :x2 6.4 :y2 7.6 :stroke color :line-width 1.45)))
       (_ ;; `close'
        (list (list :line :x1 3.0 :y1 3.0 :x2 11.0 :y2 11.0 :stroke color :line-width 1.55)
              (list :line :x1 11.0 :y1 3.0 :x2 3.0 :y2 11.0 :stroke color :line-width 1.55)))))))

(defun egaf-market-ui--float-holding-symbols (groups real-holdings)
  "Return deduplicated holding symbol set from REAL-HOLDINGS and `持仓' GROUPS."
  (let ((syms nil))
    (dolist (it (plist-get real-holdings :items))
      (let ((s (plist-get it :symbol))
            (qty (plist-get it :qty)))
        (when (and (stringp s) (not (string-empty-p s))
                   (or (null qty) (> (float qty) 0.0)))
          (cl-pushnew s syms :test #'equal))))
    (dolist (g groups)
      (when (or (equal (plist-get g :id) "core")
                (string-match-p "持仓" (or (plist-get g :name) "")))
        (dolist (s (plist-get g :symbols))
          (when (and (stringp s) (not (string-empty-p s)))
            (cl-pushnew s syms :test #'equal)))))
    syms))

(defun egaf-market-ui--float-filter-rows (wl filter groups real-holdings)
  "Filter watchlist rows WL for float FILTER across GROUPS and REAL-HOLDINGS."
  (cond
   ((or (null filter) (eq filter 'all)) wl)
   ((eq filter 'holdings)
    (let ((hsyms (egaf-market-ui--float-holding-symbols groups real-holdings)))
      (cl-remove-if-not (lambda (r) (member (plist-get r :symbol) hsyms)) wl)))
   ((eq filter 'cn)
    (cl-remove-if-not #'egaf-market-ui--watch-cn-p wl))
   ((eq filter 'hkus)
    (cl-remove-if-not #'egaf-market-ui--watch-hkus-p wl))
   ((eq filter 'fut)
    (cl-remove-if-not #'egaf-market-ui--watch-fut-p wl))
   ((stringp filter)
    (if-let* ((grp (cl-find filter groups :test #'equal
                            :key (lambda (g) (plist-get g :id)))))
        (let ((gsyms (plist-get grp :symbols)))
          (cl-remove-if-not (lambda (r) (member (plist-get r :symbol) gsyms)) wl))
      wl))
   (t wl)))

(defun egaf-market-ui--sync-float (&optional source-app _quote)
  "Push latest live quotes, stashed background ticks & bars into float."
  (when (egaf-market-ui-float-active-p)
    (let* ((main (or source-app (egaf-app-find 'egaf-market)))
           (fapp (egaf-popup-app egaf-market-ui--float-popup)))
      (when (and (egaf-live-p main) (egaf-live-p fapp))
        (let* ((client (egaf-untracked (egaf-get main :client)))
               (pend (and (egaf-market-client-p client)
                          (egaf-market-client-bg-pending client)))
               (pick (lambda (k)
                       (if (and pend (plist-member pend k))
                           (plist-get pend k)
                         (egaf-untracked (egaf-get main k)))))
               (old-fwl (egaf-untracked (egaf-get fapp :watchlist)))
               (new-wl (funcall pick :watchlist))
               (main-fl (egaf-untracked (egaf-get main :watch-flashes)))
               (next-fl
                (if (and (consp old-fwl) (consp new-wl) (null main-fl))
                    (let ((now (float-time))
                          (omap (make-hash-table :test #'equal))
                          (cur (cl-remove-if
                                (lambda (e) (<= (or (nth 3 e) 0.0) (float-time)))
                                (copy-sequence (egaf-untracked (egaf-get fapp :watch-flashes))))))
                      (dolist (r old-fwl)
                        (when (and (plist-get r :symbol) (numberp (plist-get r :last)))
                          (puthash (plist-get r :symbol) (float (plist-get r :last)) omap)))
                      (dolist (r new-wl)
                        (when-let* ((s (plist-get r :symbol))
                                    (np (plist-get r :last))
                                    (op (and (numberp np) (gethash s omap))))
                          (when (> (abs (- (float np) op)) 1e-6)
                            (setq cur (cl-remove s cur :test #'equal :key #'car))
                            (push (list s (if (> (float np) op) 'up 'down) 2 (+ now 0.75)) cur))))
                      cur)
                  main-fl)))
          (egaf-batch
            (egaf-set fapp :benchmarks (funcall pick :benchmarks))
            (egaf-set fapp :breadth (funcall pick :breadth))
            (egaf-set fapp :radar-items (egaf-untracked (egaf-get main :radar-items)))
            (egaf-set fapp :hotlist-rows (egaf-untracked (egaf-get main :hotlist-rows)))
            (egaf-set fapp :radar-scope (or (egaf-untracked (egaf-get main :radar-scope)) "all"))
            (egaf-set fapp :pinned-symbols (egaf-untracked (egaf-get main :pinned-symbols)))
            (egaf-set fapp :pinned-quotes (egaf-untracked (egaf-get main :pinned-quotes)))
            (egaf-set fapp :pinned-top (funcall pick :pinned-top))
            (egaf-set fapp :layout
                      (or (egaf-untracked (egaf-get main :float-layout))
                          egaf-market-float-layout
                          '(hero watchlist)))
            (egaf-set fapp :scroll-wrap
                      (egaf-untracked (egaf-get main :scroll-wrap nil)))
            (egaf-set fapp :shift-hover-select
                      (not (null (egaf-untracked (egaf-get main :shift-hover-select t)))))
            (egaf-set fapp :shift-hover-revert
                      (not (null (egaf-untracked (egaf-get main :shift-hover-revert nil)))))
            (egaf-set fapp :hover-select-symbol
                      (egaf-untracked (egaf-get main :hover-select-symbol nil)))
            (egaf-set fapp :watchlist new-wl)
            (egaf-set fapp :watchlist-groups (egaf-untracked (egaf-get main :watchlist-groups)))
            (egaf-set fapp :real-holdings (egaf-untracked (egaf-get main :real-holdings)))
            (egaf-set fapp :portfolio (egaf-untracked (egaf-get main :portfolio)))
            (egaf-set fapp :watch-flashes next-fl)
            (egaf-set fapp :selected-symbol (egaf-untracked (egaf-get main :selected-symbol)))
            (egaf-set fapp :kline (egaf-untracked (egaf-get main :kline)))
            (egaf-set fapp :kline-bars (funcall pick :kline-bars))
            (egaf-set fapp :live-quote (funcall pick :live-quote))
            (egaf-set fapp :color-scheme (egaf-untracked (egaf-get main :color-scheme)))
            (egaf-set fapp :updated-at (funcall pick :updated-at))))))))

(defun egaf-market-ui-close-float (&optional app)
  "Close the modeless floating companion mini-monitor cleanly."
  (remove-hook 'egaf-market-data-hook #'egaf-market-ui--sync-float)
  (remove-hook 'egaf-market-tick-hook #'egaf-market-ui--sync-float)
  (when (egaf-popup-p egaf-market-ui--float-popup)
    (let ((pop egaf-market-ui--float-popup))
      (setq egaf-market-ui--float-popup nil)
      (ignore-errors (egaf-popup-close pop))))
  (when-let* ((m (or app (egaf-app-find 'egaf-market))))
    (when (egaf-live-p m)
      (egaf-batch
        (egaf-set m :float-open nil)
        (when (eq (egaf-untracked (egaf-get m :view-mode)) 'float)
          (egaf-set m :view-mode 'closed)))))
  nil)

(defun egaf-market-ui--float-open-modules-menu (app fapp ev &optional for-sidebar)
  "Open composable module & orientation menu on floating companion or sidebar."
  (let* ((sb-raw (and for-sidebar
                      (or (and (egaf-live-p app) (egaf-untracked (egaf-get app :sidebar-layout)))
                          egaf-market-sidebar-layout
                          'inherit)))
         (cur-lay (if (and for-sidebar (not (eq sb-raw 'inherit)))
                      sb-raw
                    (or (and (not for-sidebar) (egaf-untracked (egaf-get fapp :layout)))
                        (and (egaf-live-p app)
                             (egaf-untracked (egaf-get app :float-layout)))
                        egaf-market-float-layout
                        '(hero watchlist))))
         (apply-lay
          (lambda (nxt &optional reset-sz)
            (if for-sidebar
                (let ((compact (egaf-market-ui--compact-float-layout-spec nxt)))
                  (when (egaf-live-p app)
                    (egaf-set app :sidebar-layout compact)
                    (egaf-market-api-save-settings app)
                    (egaf-market-ui--ensure-float-module-data app compact))
                  (when (and (egaf-live-p fapp) (not (eq fapp app)))
                    (egaf-set fapp :sidebar-layout compact)))
              (egaf-market-ui--apply-float-layout app nxt reset-sz))))
         (mods (egaf-market-ui--float-layout-modules cur-lay))
         (horiz-p (egaf-market-ui--float-layout-horizontal-p cur-lay))
         (cat (egaf-market-ui--float-module-catalog))
         (custom-sz (and (not for-sidebar)
                         (or (egaf-untracked (egaf-get fapp :custom-size))
                             (and (egaf-live-p app)
                                  (egaf-untracked (egaf-get app :float-size)))))))
    (egaf-ui-popup-menu
     fapp ev
     (append
      (mapcar
       (lambda (ent)
         (let* ((mid (car ent))
                (pl (cdr ent))
                (ttl (or (plist-get pl :title) (symbol-name mid)))
                (on-p (memq mid mods)))
           (list (format "%s %s" (if on-p "✓" "  ") ttl)
                 (lambda (_e)
                   (let ((nxt (egaf-market-ui--float-layout-toggle-module cur-lay mid)))
                     (if nxt
                         (funcall apply-lay nxt)
                       (when (egaf-live-p app)
                         (egaf-ui-notify app "至少保留 1 个显示模块"
                                         :variant 'warning :placement 'top-center))))))))
       cat)
      `(separator
        ,@(if for-sidebar
              `((,(format "%s 跟随盯盘浮窗模块布局 (默认)"
                          (if (eq sb-raw 'inherit) "✓" "  "))
                 ,(lambda (_e)
                    (when (egaf-live-p app)
                      (egaf-set app :sidebar-layout 'inherit)
                      (egaf-market-api-save-settings app))
                    (when (and (egaf-live-p fapp) (not (eq fapp app)))
                      (egaf-set fapp :sidebar-layout 'inherit)))))
            `((,(format "%s 竖向自由叠放 (:vstack)" (if (not horiz-p) "✓" "  "))
               ,(lambda (_e)
                  (funcall apply-lay (egaf-market-ui--float-build-layout mods nil) t)))
              (,(format "%s 双栏横向并排 (:hstack)" (if horiz-p "✓" "  "))
               ,(lambda (_e)
                  (let ((eff-ms (if (>= (length mods) 2) mods (append mods '(breadth)))))
                    (funcall apply-lay (egaf-market-ui--float-build-layout eff-ms t) t))))))
        ,@(when custom-sz
            `(("自适应当前模块布局尺寸"
               ,(lambda (_e)
                  (funcall apply-lay cur-lay t)))))
        separator
        ("恢复默认精简布局 (走势 + 自选)"
         ,(lambda (_e)
            (funcall apply-lay '(hero watchlist) t))))))))

(defun egaf-market-ui--float-module-header (app title right-nodes mod-id can-remove st)
  "Render quiet 22dp read-only module header with optional subtle `×' dismiss."
  (egaf-hstack :width 'fill :height 22.0 :padding '(0 8) :gap 5.0
               :justify 'between :align 'center :overflow 'hidden :flex-shrink 0.0
    (egaf-text title :size 10.2 :weight 'bold
               :color (egaf-style-get st :text-secondary) :ellipsis t)
    (egaf-hstack :gap 5.0 :align 'center :flex-shrink 0.0
      right-nodes
      (when can-remove
        (egaf-box :id (intern (format "mkt-fmod-close-%s" mod-id))
                  :width 16.0 :height 16.0 :radius 3.5
                  :align 'center :justify 'center :cursor 'hand
                  :hover (list :bg (egaf-style-get st :surface-hover))
                  :tooltip (format "从浮窗隐藏「%s」" title)
                  :on-click
                  (lambda (_e)
                    (let* ((cur (or (and (egaf-live-p app)
                                         (egaf-untracked (egaf-get app :float-layout)))
                                    egaf-market-float-layout
                                    '(hero watchlist)))
                           (nxt (egaf-market-ui--float-layout-toggle-module cur mod-id)))
                      (when nxt
                        (egaf-market-ui--apply-float-layout app nxt))))
          (egaf-icon 'close :size 9.0 :color (egaf-style-get st :text-muted)))))))

(defun egaf-market-ui--float-synth-buckets (fbr)
  "Return 9/11-bucket rise-fall list from FBR (synthesizing fallback if empty)."
  (let ((raw (plist-get fbr :buckets))
        (canon-ids #("zt" 0 2 nil))
        (ids9 ["zt" "u5p" "u1_5" "u0_1" "fl" "d0_1" "d1_5" "d5p" "dt"]))
    (ignore canon-ids)
    (if (consp raw)
        (let ((ord (if (equal (plist-get (car raw) :dir) "down")
                       (reverse raw)
                     raw)))
          (if (= (length ord) 9)
              (cl-loop for b in ord for i from 0
                       collect (if (plist-get b :id)
                                   b
                                 (append (list :id (aref ids9 i)) b)))
            ord))
      (let* ((up-n (max 0 (or (plist-get fbr :up) 1860)))
             (fl-n (max 0 (or (plist-get fbr :flat) 110)))
             (dn-n (max 0 (or (plist-get fbr :down) 2940)))
             (lu (max 0 (or (plist-get fbr :limit_up) (round (* up-n 0.03)))))
             (ld (max 0 (or (plist-get fbr :limit_down) (round (* dn-n 0.02)))))
             (u-rem (max 0 (- up-n lu)))
             (d-rem (max 0 (- dn-n ld))))
        (list (list :id "zt"   :short "涨停" :count lu :dir "up" :extreme t)
              (list :id "u5p"  :short ">5%"  :count (round (* u-rem 0.11)) :dir "up")
              (list :id "u1_5" :short "1-5"  :count (round (* u-rem 0.29)) :dir "up")
              (list :id "u0_1" :short "0-1"  :count (- u-rem (round (* u-rem 0.11)) (round (* u-rem 0.29))) :dir "up")
              (list :id "fl"   :short "平"   :count fl-n :dir "flat")
              (list :id "d0_1" :short "0-1"  :count (- d-rem (round (* d-rem 0.12)) (round (* d-rem 0.31))) :dir "down")
              (list :id "d1_5" :short "1-5"  :count (round (* d-rem 0.31)) :dir "down")
              (list :id "d5p"  :short ">5%"  :count (round (* d-rem 0.12)) :dir "down")
              (list :id "dt"   :short "跌停" :count ld :dir "down" :extreme t))))))

(defun egaf-market-ui--float-naturally-flex-p (node)
  "Return non-nil when float tree NODE contains at least one natural flex module."
  (cond
   ((symbolp node)
    (let ((sp (egaf-market-ui--float-module-spec node)))
      (not (null (plist-get sp :flex)))))
   ((consp node)
    (cl-some #'egaf-market-ui--float-naturally-flex-p (cdr node)))
   (t nil)))

(defun egaf-market-ui--render-float-leaf (mod-id ctx col-vw col-vh force-flex has-border-b)
  "Render single float module leaf MOD-ID within column width COL-VW."
  (let* ((app (plist-get ctx :app))
         (fapp (plist-get ctx :fapp))
         (st (plist-get ctx :st))
         (nfont (plist-get ctx :nfont))
         (up-col (plist-get ctx :up-col))
         (dn-col (plist-get ctx :dn-col))
         (can-remove (> (plist-get ctx :module-count) 1))
         (compact-w-p (< col-vw 305.0))
         (ultra-narrow-p (< col-vw 260.0))
         (wide-col-p (>= col-vw 435.0))
         (short-h-p (< col-vh 245.0))
         (bdr-b (when has-border-b
                  (list 1.0 (egaf-style-get st :border-subtle)))))
    (pcase mod-id
      ('hero
       (let* ((wl (egaf-get fapp :watchlist))
              (sym (or (egaf-get fapp :selected-symbol) "sh601899"))
              (kl (egaf-get fapp :kline))
              (kl-ok (equal (plist-get kl :symbol) sym))
              (bars (and kl-ok (seq-take (last (or (egaf-get fapp :kline-bars)
                                                   (plist-get kl :bars))
                                               48)
                                         48)))
              (q (or (and (equal (plist-get (egaf-get fapp :live-quote) :symbol) sym)
                          (egaf-get fapp :live-quote))
                     (and kl-ok (plist-get kl :quote))
                     (cl-find sym wl :test #'equal :key (lambda (r) (plist-get r :symbol)))))
              (nm (or (plist-get q :name) sym))
              (px (plist-get q :last))
              (dec (plist-get q :decimals))
              (pct (or (plist-get q :change_pct) 0.0))
              (dcol (egaf-market-ui--delta-color fapp st pct))
              (closes (delq nil (mapcar (lambda (b) (plist-get b :close)) bars)))
              (spark-w (cond (ultra-narrow-p 0.0)
                             ((< col-vw 315.0) 76.0)
                             ((< col-vw 385.0) 114.0)
                             (t (min 196.0 (float (round (* col-vw 0.36))))))))
         (egaf-hstack :key 'fmod-hero :id 'mkt-float-mod-hero
                      :width 'fill
                      :height (unless force-flex (if short-h-p 34.0 58.0))
                      :flex (when force-flex 1.0)
                      :padding (if compact-w-p '(4 8) '(6 10)) :gap 6.0
                      :justify 'between :align 'center :overflow 'hidden
                      :flex-shrink 0.0
                      :bg (egaf-style-get st :bg-subtle)
                      :border-bottom bdr-b
           (if short-h-p
               (egaf-hstack :flex 1.0 :gap 5.0 :align 'center :overflow 'hidden
                 (egaf-text nm :size 11.5 :weight 'bold
                            :color (egaf-style-get st :text) :ellipsis t)
                 (egaf-text (egaf-market-ui--fmt-price px dec)
                            :size 12.0 :font nfont :weight 'bold :color dcol
                            :flex-shrink 0.0)
                 (egaf-text (egaf-market-ui--fmt-pct pct)
                            :size 10.5 :font nfont :weight 'bold :color dcol
                            :flex-shrink 0.0))
             (egaf-vstack :flex 1.0 :gap 2.0 :justify 'center :overflow 'hidden
               (egaf-hstack :gap 5.0 :align 'center :overflow 'hidden
                 (egaf-text nm :size (if compact-w-p 11.5 12.5) :weight 'bold
                            :color (egaf-style-get st :text) :ellipsis t)
                 (unless ultra-narrow-p
                   (egaf-text (egaf-market-ui--short-code sym) :size 9.5 :font nfont
                              :color (egaf-style-get st :text-muted) :flex-shrink 0.0)))
               (egaf-hstack :gap 5.0 :align 'center
                 (egaf-text (egaf-market-ui--fmt-price px dec)
                            :size (if compact-w-p 13.0 14.0) :font nfont :weight 'bold :color dcol)
                 (egaf-text (egaf-market-ui--fmt-pct pct)
                            :size (if compact-w-p 10.5 11.0) :font nfont :weight 'bold :color dcol))))
           (when (> spark-w 0.0)
             (egaf-vector
              :key (format "flt-spark-%s" sym) :id 'mkt-float-spark
              :width spark-w :height (if short-h-p 22.0 42.0)
              :view-box 'pixel :flex-shrink 0.0
              :render
              (lambda (w h)
                (if (< (length closes) 2)
                    (list (list :line :x1 2.0 :y1 (* 0.5 h) :x2 (- w 2.0) :y2 (* 0.5 h)
                                :stroke (egaf-style-get st :border-subtle) :line-width 1.0))
                  (let* ((lo (apply #'min closes))
                         (hi (apply #'max closes))
                         (span (max 1e-6 (- hi lo)))
                         (cnt (length closes))
                         (base-y (- h 2.0))
                         (pts (cl-loop for v in closes for i from 0
                                       for x = (+ 2.0 (* (/ (float i) (1- cnt)) (- w 4.0)))
                                       for y = (- (- h 4.0) (* (/ (- v lo) span) (- h 8.0)))
                                       collect (list x y)))
                         (afill (egaf-color-alpha dcol 0.14))
                         (cmds nil))
                    (cl-loop for tail on pts
                             while (cdr tail)
                             for p0 = (car tail)
                             for p1 = (cadr tail)
                             for x0 = (car p0) for y0 = (cadr p0)
                             for x1 = (car p1) for y1 = (cadr p1)
                             do (push (list :triangle :p0 (list x0 y0)
                                            :p1 (list x0 base-y) :p2 (list x1 base-y)
                                            :fill afill)
                                      cmds)
                                (push (list :triangle :p0 (list x0 y0)
                                            :p1 (list x1 base-y) :p2 (list x1 y1)
                                            :fill afill)
                                      cmds))
                    (push (list :polyline :points pts
                                :stroke dcol :line-width 1.5)
                          cmds)
                    (nreverse cmds)))))))))

      ('breadth
       (let* ((fbr (egaf-get fapp :breadth))
              (up-n (or (plist-get fbr :up) 0))
              (fl-n (or (plist-get fbr :flat) 0))
              (dn-n (or (plist-get fbr :down) 0))
              (turn-yi (or (plist-get fbr :turnover_yi) 0))
              (d-yi (plist-get fbr :turnover_delta_yi))
              (d-txt (or (plist-get fbr :turnover_delta_text)
                         (when (numberp d-yi)
                           (format "%s%d亿" (if (>= d-yi 0) "+" "") (round d-yi)))))
              (d-col (cond ((and (numberp d-yi) (> d-yi 0.01)) up-col)
                           ((and (numberp d-yi) (< d-yi -0.01)) dn-col)
                           (t (egaf-style-get st :text-muted))))
              (buckets (egaf-market-ui--float-synth-buckets fbr)))
         (egaf-vstack :key 'fmod-breadth :id 'mkt-float-mod-breadth
                      :width 'fill
                      :height (unless force-flex 134.0)
                      :flex (when force-flex 1.0)
                      :min-height 112.0
                      :flex-shrink 0.0 :overflow 'hidden
                      :bg (egaf-style-get st :surface)
                      :border-bottom bdr-b
           (egaf-market-ui--float-module-header
            app "涨跌分布"
            (append
             (list (egaf-text (format "▲%d" up-n) :size 9.6 :font nfont :weight 'bold :color up-col)
                   (when (>= col-vw 315.0)
                     (egaf-text (format "平%d" fl-n) :size 9.3 :font nfont
                                :color (egaf-style-get st :text-muted)))
                   (egaf-text (format "▼%d" dn-n) :size 9.6 :font nfont :weight 'bold :color dn-col))
             (when (and (>= col-vw 245.0) (> turn-yi 0))
               (list (egaf-market-ui--meta-sep st 9.0)
                     (egaf-text (format "%d亿" (round turn-yi))
                                :id 'mkt-float-breadth-turn
                                :size 9.4 :font nfont
                                :color (egaf-style-get st :text-secondary))))
             (when (and (>= col-vw 258.0) (stringp d-txt) (not (string-empty-p d-txt)))
               (list (egaf-text d-txt
                                :id 'mkt-float-breadth-delta
                                :size 9.4 :font nfont :weight 'bold
                                :color d-col))))
            'breadth can-remove st)
           (egaf-vector
            :key 'fmod-breadth-vec :id 'mkt-float-breadth-vec
            :width 'fill :flex 1.0 :view-box 'pixel
            :cursor 'hand
            :tooltip "点击任意涨跌幅柱体直达选股查看该区间全部 A 股"
            :on-click
            (lambda (ev)
              (let* ((n (max 1 (length buckets)))
                     (rect (plist-get ev :rect))
                     (w (float (or (nth 2 rect) col-vw 280.0)))
                     (lx (float (or (plist-get ev :local-x) 0.0)))
                     (pad-x 8.0)
                     (pw (max 48.0 (- w (* 2.0 pad-x))))
                     (step (/ pw (float n)))
                     (bi (min (1- n) (max 0 (floor (/ (- lx pad-x) step)))))
                     (b (nth bi buckets))
                     (bid (plist-get b :id))
                     (in-sb (plist-get ctx :in-sidebar)))
                (when (and (stringp bid) (not (string-empty-p bid)))
                  (unless in-sb
                    (egaf-market-ui-set-view-mode 'workstation app))
                  (let ((main-app (or (egaf-app-find 'egaf-market) app)))
                    (when (not (egaf-live-p main-app))
                      (when (fboundp 'egaf-market)
                        (egaf-market)
                        (setq main-app (egaf-app-find 'egaf-market))))
                    (when (egaf-live-p main-app)
                      (egaf-set main-app :tab 'screener)
                      (egaf-market-api-load-screener
                       main-app (list :preset "all_cn"
                                      :pct_bucket bid
                                      :board_code nil
                                      :board_name nil
                                      :mcap "all" :pe "all"
                                      :chg "all" :turn "all")))))))
            :render
            (lambda (w h)
              (let* ((n (max 1 (length buckets)))
                     (pad-x 8.0)
                     (pad-t 15.0)
                     (pad-b 16.0)
                     (pw (max 48.0 (- w (* 2.0 pad-x))))
                     (ph (max 24.0 (- h pad-t pad-b)))
                     (base-y (+ pad-t ph))
                     (step (/ pw (float n)))
                     (bw (max 7.0 (min 24.0 (* step 0.62))))
                     (vmax (max 1.0 (float (apply #'max 1
                                                  (mapcar (lambda (b) (or (plist-get b :count) 0))
                                                          buckets)))))
                     (muted (egaf-style-get st :text-muted))
                     (sec-c (egaf-style-get st :text-secondary))
                     (dense-x (< step 26.0))
                     (cmds (list (list :line :x1 pad-x :y1 base-y :x2 (+ pad-x pw) :y2 base-y
                                       :stroke (egaf-style-get st :border-subtle)
                                       :line-width 1.0))))
                (cl-loop
                 for b in buckets for i from 0
                 for cnt = (or (plist-get b :count) 0)
                 for dir = (or (plist-get b :dir) "flat")
                 for col = (cond ((equal dir "up") up-col)
                                 ((equal dir "down") dn-col)
                                 (t muted))
                 for cx = (+ pad-x (* i step) (* 0.5 step))
                 for frac = (if (> cnt 0) (expt (/ (float cnt) vmax) 0.78) 0.0)
                 for bh = (if (> cnt 0) (max 3.0 (* ph frac)) 1.5)
                 for by = (- base-y bh)
                 for show-lbl = (or (not dense-x)
                                    (= i 0) (= i (1- n))
                                    (equal dir "flat")
                                    (= (mod i 2) 0))
                 do (push (list :rect :x (- cx (* 0.5 bw)) :y by :w bw :h bh :radius 2.2
                                :fill (egaf-color-alpha col 0.84))
                          cmds)
                    (when (and (> cnt 0) (or (not dense-x) (>= step 21.0)))
                      (push (list :text :x cx :y (max 7.5 (- by 3.0))
                                  :text (format "%d" cnt)
                                  :size (if (< step 28.0) 8.2 9.0) :font nfont
                                  :color (if (equal dir "flat") sec-c col)
                                  :align 'center :valign 'bottom)
                            cmds))
                    (when show-lbl
                      (push (list :text :x cx :y (- h 5.0)
                                  :text (or (plist-get b :short) (plist-get b :label) "")
                                  :size 8.4 :font nfont :color muted
                                  :align 'center :valign 'middle)
                            cmds)))
                (nreverse cmds))))
           (egaf-market-ui--render-breadth-ratio-bar
            st up-n fl-n dn-n up-col dn-col t 'mkt-float-breadth-ratio-bar))))

      ('watchlist
       (let* ((wl (egaf-get fapp :watchlist))
              (groups (egaf-get fapp :watchlist-groups))
              (pinned-top (egaf-get fapp :pinned-top))
              (scroll-wrap (egaf-get fapp :scroll-wrap nil))
              (in-sb (plist-get ctx :in-sidebar))
              (real-h (egaf-get fapp :real-holdings))
              (flt (egaf-get fapp :filter 'all))
              (flashes (egaf-get fapp :watch-flashes))
              (dark-p (egaf-style-get st :dark))
              (custom-grps
               (cl-remove-if
                (lambda (g)
                  (or (equal (plist-get g :id) "core")
                      (string-match-p "持仓" (or (plist-get g :name) ""))))
                groups))
              (eff-flt
               (if (and (stringp flt)
                        (not (cl-find flt custom-grps :test #'equal
                                      :key (lambda (g) (plist-get g :id)))))
                   'all
                 flt))
              (disp-rows (egaf-market-ui--float-filter-rows wl eff-flt groups real-h))
              (all-flt-tabs
               (append
                '((all . "全部")
                  (holdings . "持仓")
                  (cn . "沪深")
                  (hkus . "港美"))
                (mapcar (lambda (g)
                          (cons (plist-get g :id) (or (plist-get g :name) "分组")))
                        custom-grps)))
              (max-flt-tabs (cond ((< col-vw 240.0) 9)
                                  ((< col-vw 320.0) 13)
                                  ((< col-vw 420.0) 16)
                                  (t 22)))
              (vis-ftabs (let ((head (seq-take all-flt-tabs max-flt-tabs)))
                           (if (or (assoc eff-flt head)
                                   (null (assoc eff-flt all-flt-tabs)))
                               head
                             (append (butlast head)
                                     (list (assoc eff-flt all-flt-tabs))))))
              (ovf-ftabs (cl-remove-if (lambda (p) (member p vis-ftabs)) all-flt-tabs))
              (px-col-w (cond (ultra-narrow-p 54.0)
                              (compact-w-p 60.0)
                              (wide-col-p 74.0)
                              (t 68.0)))
              (pct-col-w (cond (ultra-narrow-p 56.0)
                               (compact-w-p 60.0)
                               (wide-col-p 72.0)
                               (t 66.0)))
              (name-min-w (if compact-w-p 72.0 88.0))
              (set-flt
               (lambda (next-f)
                 (egaf-set fapp :filter next-f)
                 (when (egaf-live-p app)
                   (egaf-set app :float-filter next-f)
                   (egaf-market-api-save-settings-async app)))))
         (egaf-vstack :key 'fmod-watchlist :id 'mkt-float-mod-watchlist
                      :width 'fill :flex 1.35 :min-height 118.0 :overflow 'hidden
                      :border-bottom bdr-b
           (egaf-hstack :id 'mkt-float-filter-bar
                        :width 'fill :min-height 28.0
                        :padding (if compact-w-p '(3 5) '(3 8))
                        :gap (if compact-w-p 2.0 3.0) :row-gap 2.5 :wrap t
                        :align 'center :flex-shrink 0.0
                        :bg (egaf-style-get st :surface)
                        :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
             (append
              (mapcar
               (lambda (pair)
                 (let ((fid (car pair))
                       (lbl (cdr pair)))
                   (egaf-market-ui--chip
                    lbl :key (format "ff-%s" fid)
                    :id (intern (format "mkt-ff-%s" fid))
                    :st st :active (equal eff-flt fid)
                    :height 20.0 :pad-x (if compact-w-p 4.5 6.0)
                    :radius 3.5 :font-size 10.0
                    :on-click (lambda (_e) (funcall set-flt fid)))))
               vis-ftabs)
              (when ovf-ftabs
                (list
                 (egaf-box :id 'mkt-ff-more :width 19.0 :height 20.0 :radius 3.5
                           :flex-shrink 0.0 :align 'center :justify 'center :cursor 'hand
                           :hover (list :bg (egaf-style-get st :surface-hover))
                           :on-click
                           (lambda (ev)
                             (egaf-ui-popup-menu
                              fapp ev
                              (mapcar
                               (lambda (p)
                                 (let ((fid (car p))
                                       (fnm (cdr p)))
                                   (list (if (equal eff-flt fid)
                                             (format "✓ %s" fnm)
                                           fnm)
                                         (lambda (_e) (funcall set-flt fid)))))
                               ovf-ftabs)))
                   (egaf-icon 'more-horiz :size 11.0 :color (egaf-style-get st :text-secondary)))))
              (list (egaf-spacer))
              (when (>= col-vw 285.0)
                (list
                 (egaf-text (format "%d只" (length disp-rows))
                            :size 9.5 :font nfont :flex-shrink 0.0
                            :color (egaf-style-get st :text-muted))))))
           (egaf-ui-data-table
            :key (cond ((>= col-vw 515.0) 'mkt-float-dt-xl)
                       (wide-col-p 'mkt-float-dt-wide)
                       (t 'mkt-float-dt))
            :id (if in-sb 'mkt-sb-table 'mkt-float-table)
            :scroll-id (if in-sb 'mkt-sb-scroll 'mkt-float-scroll)
            :flex 1.0 :row-height 30.0 :row-id :symbol :bind :selected-symbol
            :scroll-wrap scroll-wrap
            :pinned-p (when (consp pinned-top)
                        (lambda (r) (not (null (member (plist-get r :symbol) pinned-top)))))
            :rows disp-rows
            :empty-title (if (eq eff-flt 'holdings)
                             "当前暂无持仓标的"
                           "该分组暂无自选标的")
            :row-bg
            (lambda (row _sel _idx _s)
              (let ((rsym (plist-get row :symbol)))
                (or (when-let* ((fl (and flashes (assoc rsym flashes))))
                      (let ((base (if (eq (nth 1 fl) 'up) up-col dn-col))
                            (st-n (or (nth 2 fl) 1)))
                        (egaf-color-alpha base (if (= st-n 2)
                                                   (if dark-p 0.14 0.10)
                                                 (if dark-p 0.06 0.04)))))
                    (when (and pinned-top (member rsym pinned-top))
                      (egaf-color-alpha (egaf-style-get st :accent)
                                        (if dark-p 0.05 0.035))))))
            :on-select (lambda (row _id _idx)
                         (let ((rsym (plist-get row :symbol)))
                           (egaf-market-ui-commit-shift-preview app)
                           (egaf-set fapp :selected-symbol rsym)
                           (when (and (egaf-live-p app) (not (eq app fapp)))
                             (egaf-market-api-select-symbol app rsym))
                           (when (eq app fapp)
                             (egaf-market-api-select-symbol fapp rsym))))
            :on-row-hover
            (lambda (row _id ridx entered-p &optional ev)
              (let ((rsym (plist-get row :symbol))
                    (host-app (if (and in-sb (egaf-live-p fapp)) fapp app)))
                (egaf-market-ui-handle-item-hover
                 host-app rsym entered-p ev
                 (list :allow-unshifted (if (eq (egaf-untracked
                                                 (egaf-get app :hover-select-symbol nil))
                                                t)
                                            t
                                          'preview-only)
                       :anchor-id (intern (format "%s-row-%d"
                                                  (if in-sb "mkt-sb-table" "mkt-float-table")
                                                  ridx))
                       :placement 'left-start
                       :row row
                       :on-select-fn
                       (lambda (s)
                         (egaf-set fapp :selected-symbol s)
                         (when (egaf-live-p app)
                           (egaf-market-api-select-symbol app s)))))))
            :on-activate (lambda (row _id _idx)
                           (let ((rsym (plist-get row :symbol)))
                             (egaf-market-ui-commit-shift-preview app)
                             (unless in-sb
                               (egaf-market-ui-set-view-mode 'workstation app))
                             (when (egaf-live-p app)
                               (egaf-market-api-select-symbol app rsym))))
            :columns
            (append
             (when wide-col-p
               `((:key :symbol :title "代码" :width 60.0 :mono t
                  :render
                  ,(lambda (v _r _sel s)
                     (egaf-box :width 'fill :height 28.0 :padding '(0 5)
                               :align 'start :justify 'center
                       (egaf-text (egaf-market-ui--short-code v)
                                  :size 10.2 :font nfont
                                  :color (egaf-style-get s :text-muted) :ellipsis t))))))
             `((:key :name :title "标的" :width (:minmax ,name-min-w (:fr 1))
                :render
                ,(lambda (v r is-sel s)
                   (let ((top-p (and pinned-top (member (plist-get r :symbol) pinned-top))))
                     (egaf-hstack :width 'fill :height 28.0
                                  :padding (if compact-w-p '(0 4) '(0 6))
                                  :gap 3.0 :align 'center :overflow 'hidden
                       (when top-p
                         (egaf-text "⊤" :size 9.0 :weight 'bold
                                    :color (egaf-style-get s :accent) :flex-shrink 0.0))
                       (egaf-text (or v "—")
                                  :size (if compact-w-p 11.0 11.5)
                                  :weight (if is-sel 'bold 'medium)
                                  :color (egaf-style-get s :text) :ellipsis t)))))
               (:key :last :title "最新" :width ,px-col-w :align right :mono t
                :render
                ,(lambda (v r _sel _s)
                   (egaf-box :width 'fill :height 28.0
                             :padding (if compact-w-p '(0 4) '(0 6))
                             :align 'end :justify 'center
                     (egaf-text (egaf-market-ui--fmt-price v (plist-get r :decimals))
                                :size (if compact-w-p 10.5 11.0) :font nfont :weight 'medium
                                :color (egaf-market-ui--delta-color
                                        fapp st (plist-get r :change_pct))))))
               (:key :change_pct :title "涨跌" :width ,pct-col-w :align right :mono t
                :render
                ,(lambda (v _r _sel _s)
                   (egaf-box :width 'fill :height 28.0
                             :padding (if compact-w-p '(0 4) '(0 6))
                             :align 'end :justify 'center
                     (egaf-text (egaf-market-ui--fmt-pct v)
                                :size (if compact-w-p 10.5 11.0) :font nfont :weight 'bold
                                :color (egaf-market-ui--delta-color fapp st v))))))
             (when (>= col-vw 515.0)
               `((:key :turnover_pct :title "换手%" :width 62.0 :align right :mono t
                  :render
                  ,(lambda (v _r _sel s)
                     (egaf-box :width 'fill :height 28.0 :padding '(0 5)
                               :align 'end :justify 'center
                       (egaf-text (if (and (numberp v) (> v 0))
                                      (format "%.2f%%" v)
                                    "—")
                                  :size 10.5 :font nfont
                                  :color (egaf-style-get s :text-secondary))))))))))))

      ('hotlist
       (let ((hrows (egaf-get fapp :hotlist-rows)))
         (egaf-vstack :key 'fmod-hotlist :id 'mkt-float-mod-hotlist
                      :width 'fill :flex 0.95 :min-height 96.0 :overflow 'hidden
                      :bg (egaf-style-get st :surface)
                      :border-bottom bdr-b
           (egaf-market-ui--float-module-header
            app "人气热榜"
            (list (egaf-text (if (consp hrows) (format "TOP %d" (length hrows)) "东财实时")
                             :size 9.3 :font nfont
                             :color (egaf-style-get st :text-muted)))
            'hotlist can-remove st)
           (if (null hrows)
               (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
                 (egaf-text "正在同步东财实时人气热榜…"
                            :size 9.8 :color (egaf-style-get st :text-muted)))
             (egaf-scroll :key 'fmod-hotlist-scr :id 'mkt-float-hotlist-scroll
                          :scroll-id 'mkt-float-hotlist-scroll
                          :scroll-wrap (egaf-get fapp :scroll-wrap nil)
                          :width 'fill :flex 1.0
               (egaf-vstack :width 'fill :padding '(1 6 4 6) :gap 1.0
                 (let ((ri -1))
                   (mapcar
                    (lambda (r)
                      (setq ri (1+ ri))
                      (let* ((hidx ri)
                             (rsym (plist-get r :symbol))
                             (rnk (or (plist-get r :rank) (1+ hidx)))
                             (rdl (or (plist-get r :rank_change)
                                      (plist-get r :rank_delta)
                                      0))
                             (rnm (or (plist-get r :name) rsym "—"))
                             (rpct (plist-get r :change_pct))
                             (rcol (egaf-market-ui--delta-color fapp st rpct)))
                        (egaf-hstack :key (format "fhot-%d-%s" hidx rsym)
                                     :id (intern (format "mkt-float-hot-%d" hidx))
                                     :width 'fill :height 23.0 :padding '(0 4) :gap 5.0
                                     :align 'center :radius 3.5 :cursor 'hand :overflow 'hidden
                                     :hover (list :bg (egaf-style-get st :surface-hover))
                                     :on-hover
                                     (lambda (hev)
                                       (when rsym
                                         (egaf-market-ui-handle-item-hover
                                          app rsym (eq (plist-get hev :type) 'hover-enter) hev
                                          (list :allow-unshifted nil
                                                :on-select-fn
                                                (lambda (s)
                                                  (egaf-set fapp :selected-symbol s)
                                                  (when (egaf-live-p app)
                                                    (egaf-market-api-select-symbol app s)))))))
                                     :on-click
                                     (lambda (_e)
                                       (when rsym
                                         (egaf-market-ui-commit-shift-preview app)
                                         (egaf-set fapp :selected-symbol rsym)
                                         (when (egaf-live-p app)
                                           (egaf-market-api-select-symbol app rsym))))
                          (egaf-text (format "%2d" rnk)
                                     :width 18.0 :size 9.8 :font nfont :weight 'bold
                                     :color (if (<= rnk 3) up-col (egaf-style-get st :text-muted))
                                     :flex-shrink 0.0)
                          (egaf-text rnm :flex 1.0 :size 10.5 :weight 'medium
                                     :color (egaf-style-get st :text) :ellipsis t)
                          (when (/= rdl 0)
                            (egaf-text (if (> rdl 0) (format "↑%d" rdl) (format "↓%d" (abs rdl)))
                                       :size 9.0 :font nfont
                                       :color (if (> rdl 0) up-col dn-col) :flex-shrink 0.0))
                          (egaf-text (egaf-market-ui--fmt-pct rpct)
                                     :width 54.0 :align 'right :size 9.8 :font nfont :weight 'bold
                                     :color rcol :flex-shrink 0.0))))
                    (seq-take hrows 20)))))))))

      ('radar
       (let* ((fradar (egaf-get fapp :radar-items))
              (rscope (or (egaf-get fapp :radar-scope)
                          (and (egaf-live-p app) (egaf-get app :radar-scope))
                          "all"))
              (fgrps (egaf-get fapp :watchlist-groups))
              (scope-lbl
               (cond ((equal rscope "watchlist") "自选")
                     ((equal rscope "holdings")  "持仓")
                     ((equal rscope "symbol")    "个股")
                     ((string-prefix-p "group:" rscope)
                      (let* ((gid (substring rscope 6))
                             (hg (cl-find-if (lambda (g)
                                               (or (equal (plist-get g :id) gid)
                                                   (equal (plist-get g :name) gid)))
                                             fgrps)))
                        (or (plist-get hg :name) gid)))
                     (t "全市场"))))
         (egaf-vstack :key 'fmod-radar :id 'mkt-float-mod-radar
                      :width 'fill :flex 0.95 :min-height 96.0 :overflow 'hidden
                      :bg (egaf-style-get st :surface)
                      :border-bottom bdr-b
           (egaf-market-ui--float-module-header
            app "主力异动"
            (list
             (egaf-market-ui--chip
              (format "%s ▾" scope-lbl)
              :id 'mkt-float-radar-scope :st st
              :active (not (equal rscope "all"))
              :height 18.0 :pad-x 5.5 :radius 3.5 :font-size 9.2
              :on-click
              (lambda (ev)
                (egaf-ui-popup-menu
                 fapp ev
                 (append
                  (cl-loop
                   for pair in '(("all"       . "全市场异动")
                                 ("watchlist" . "全部自选股")
                                 ("holdings"  . "实盘持仓组")
                                 ("symbol"    . "当前主图标的"))
                   collect
                   (let ((sk (car pair))
                         (sl (cdr pair)))
                     (list (if (equal rscope sk) (format "✓ %s" sl) sl)
                           (lambda (_e)
                             (egaf-set fapp :radar-scope sk)
                             (egaf-market-api-load-radar app sk)))))
                  (when fgrps
                    (cons 'separator
                          (mapcar
                           (lambda (g)
                             (let* ((gid (plist-get g :id))
                                    (gnm (or (plist-get g :name) "分组"))
                                    (gsk (format "group:%s" gid)))
                               (list (if (equal rscope gsk)
                                         (format "✓ 自定义组：%s" gnm)
                                       (format "自定义组：%s" gnm))
                                     (lambda (_e)
                                       (egaf-set fapp :radar-scope gsk)
                                       (egaf-market-api-load-radar app gsk)))))
                           fgrps)))))))
             (egaf-text (format "%d条" (length fradar))
                        :size 9.3 :font nfont
                        :color (egaf-style-get st :text-muted)))
            'radar can-remove st)
           (if (null fradar)
               (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
                 (egaf-text "当前范围暂无异动，点击右上角范围可切换分组"
                            :size 9.8 :color (egaf-style-get st :text-muted)))
             (egaf-scroll :key 'fmod-radar-scr :id 'mkt-float-radar-scroll
                          :scroll-id 'mkt-float-radar-scroll
                          :scroll-wrap (egaf-get fapp :scroll-wrap nil)
                          :width 'fill :flex 1.0
               (egaf-vstack :width 'fill :padding '(1 6 4 6) :gap 1.0
                 (cl-loop
                  for r in (seq-take fradar 24)
                  for ri from 0
                  collect
                  (let* ((rsym (plist-get r :symbol))
                         (rnm (or (plist-get r :name) rsym "—"))
                         (rtag (or (plist-get r :tag) "异动"))
                         (rdet (or (plist-get r :detail) ""))
                         (rcol (if (plist-get r :bull) up-col dn-col)))
                    (egaf-hstack :key (format "frad-%d-%s" ri rsym)
                                 :width 'fill :height 23.0 :padding '(0 4) :gap 5.0
                                 :align 'center :radius 3.5 :cursor 'hand :overflow 'hidden
                                 :hover (list :bg (egaf-style-get st :surface-hover))
                                 :on-hover
                                 (lambda (hev)
                                   (when rsym
                                     (egaf-market-ui-handle-item-hover
                                      app rsym (eq (plist-get hev :type) 'hover-enter) hev
                                      (list :allow-unshifted nil
                                            :on-select-fn
                                            (lambda (s)
                                              (egaf-set fapp :selected-symbol s)
                                              (egaf-market-api-select-symbol app s))))))
                                 :on-click
                                 (lambda (_e)
                                   (when rsym
                                     (egaf-market-ui-commit-shift-preview app)
                                     (egaf-set fapp :selected-symbol rsym)
                                     (egaf-market-api-select-symbol app rsym)))
                      (egaf-text (or (plist-get r :time) "")
                                 :size 9.5 :font nfont :flex-shrink 0.0
                                 :color (egaf-style-get st :text-muted))
                      (egaf-text rnm :flex 1.0 :size 10.5 :weight 'medium
                                 :color (egaf-style-get st :text) :ellipsis t)
                      (egaf-text rtag :size 9.8 :weight 'bold :color rcol :flex-shrink 0.0)
                      (unless compact-w-p
                        (egaf-text rdet :size 9.5 :font nfont :color rcol
                                   :flex-shrink 0.0 :ellipsis nil)))))))))))

      ('holdings
       (let* ((real-h (egaf-get fapp :real-holdings))
              (pf (egaf-get fapp :portfolio))
              (items (or (plist-get real-h :items) (plist-get pf :positions)))
              (day-pnl (or (plist-get real-h :today_pnl_cny)
                           (plist-get pf :day_pnl) 0.0))
              (tot-pnl (or (plist-get real-h :total_pnl_cny)
                           (plist-get pf :unrealized_pnl) 0.0))
              (day-col (egaf-market-ui--delta-color fapp st day-pnl))
              (tot-col (egaf-market-ui--delta-color fapp st tot-pnl)))
         (egaf-vstack :key 'fmod-holdings :id 'mkt-float-mod-holdings
                      :width 'fill
                      :flex (when force-flex 1.0)
                      :padding '(0 0 6 0) :gap 4.0 :overflow 'hidden :flex-shrink 0.0
                      :bg (egaf-style-get st :surface)
                      :border-bottom bdr-b
           (egaf-market-ui--float-module-header
            app "持仓盈亏"
            (list (egaf-text (format "%d只" (length items))
                             :size 9.5 :font nfont
                             :color (egaf-style-get st :text-muted)))
            'holdings can-remove st)
           (egaf-hstack :width 'fill :padding '(0 10) :gap 12.0 :align 'center :justify 'between
             (egaf-hstack :gap 5.0 :align 'center
               (egaf-text "今日" :size 9.8 :color (egaf-style-get st :text-muted))
               (egaf-text (format "%s%s"
                                  (if (>= day-pnl 0) "+" "")
                                  (egaf-market-ui--fmt-compact day-pnl))
                          :size 11.5 :font nfont :weight 'bold :color day-col))
             (egaf-hstack :gap 5.0 :align 'center
               (egaf-text "浮盈" :size 9.8 :color (egaf-style-get st :text-muted))
               (egaf-text (format "%s%s"
                                  (if (>= tot-pnl 0) "+" "")
                                  (egaf-market-ui--fmt-compact tot-pnl))
                          :size 11.5 :font nfont :weight 'bold :color tot-col)))
           (when (consp items)
             (egaf-vstack :width 'fill :padding '(0 8) :gap 1.0
               (mapcar
                (lambda (it)
                  (let* ((isym (plist-get it :symbol))
                         (inm (or (plist-get it :name) isym "—"))
                         (ipct (or (plist-get it :today_pct)
                                   (plist-get it :change_pct) 0.0))
                         (ipnl (or (plist-get it :pnl_cny)
                                   (plist-get it :unrealized_pnl) 0.0))
                         (icol (egaf-market-ui--delta-color fapp st ipct)))
                    (egaf-hstack :width 'fill :height 20.0 :padding '(0 4) :gap 6.0
                                 :align 'center :radius 3.0 :cursor 'hand
                                 :hover (list :bg (egaf-style-get st :surface-hover))
                                 :on-hover
                                 (lambda (hev)
                                   (when isym
                                     (egaf-market-ui-handle-item-hover
                                      app isym (eq (plist-get hev :type) 'hover-enter) hev
                                      (list :allow-unshifted nil
                                            :on-select-fn
                                            (lambda (s)
                                              (egaf-set fapp :selected-symbol s)
                                              (egaf-market-api-select-symbol app s))))))
                                 :on-click (lambda (_e)
                                             (when isym
                                               (egaf-market-ui-commit-shift-preview app)
                                               (egaf-set fapp :selected-symbol isym)
                                               (egaf-market-api-select-symbol app isym)))
                      (egaf-text inm :flex 1.0 :size 10.2
                                 :color (egaf-style-get st :text) :ellipsis t)
                      (egaf-text (egaf-market-ui--fmt-pct ipct)
                                 :size 9.8 :font nfont :weight 'bold :color icol)
                      (egaf-text (format "%s%s"
                                         (if (>= ipnl 0) "+" "")
                                         (egaf-market-ui--fmt-compact ipnl))
                                 :size 9.8 :font nfont
                                 :color (egaf-market-ui--delta-color fapp st ipnl)))))
                (seq-take items 3)))))))

      ('indices
       (let ((bms (seq-take (egaf-get fapp :benchmarks) (if (>= col-vw 380.0) 6 4))))
         (egaf-vstack :key 'fmod-indices :id 'mkt-float-mod-indices
                      :width 'fill
                      :flex (when force-flex 1.0)
                      :padding '(0 0 6 0) :gap 3.0 :overflow 'hidden :flex-shrink 0.0
                      :bg (egaf-style-get st :surface)
                      :border-bottom bdr-b
           (egaf-market-ui--float-module-header
            app "核心指数"
            (list
             (egaf-market-ui--chip
              "定制" :id 'mkt-float-indices-cfg :st st
              :height 17.0 :pad-x 5.0 :radius 3.0 :font-size 9.0
              :on-click
              (lambda (_e)
                (egaf-market-ui-set-view-mode 'workstation app)
                (when (egaf-live-p app)
                  (egaf-market-ui-open-strip-manager app 'benchmarks)))))
            'indices can-remove st)
           (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 4.0 :width 'fill :padding '(0 8)
             (mapcar
              (lambda (bm)
                (let* ((bsym (plist-get bm :symbol))
                       (bnm (replace-regexp-in-string
                             "指数\\'" "" (or (plist-get bm :name) bsym "")))
                       (bpct (plist-get bm :change_pct))
                       (bcol (egaf-market-ui--delta-color fapp st bpct)))
                  (egaf-hstack :height 22.0 :padding '(0 5) :gap 4.0
                               :justify 'between :align 'center :radius 3.5 :cursor 'hand
                               :bg (egaf-style-get st :bg-subtle)
                               :hover (list :bg (egaf-style-get st :surface-hover))
                               :on-hover
                               (lambda (hev)
                                 (egaf-market-ui-handle-item-hover
                                  app bsym (eq (plist-get hev :type) 'hover-enter) hev
                                  (list :allow-unshifted nil
                                        :on-select-fn
                                        (lambda (s)
                                          (egaf-set fapp :selected-symbol s)
                                          (egaf-market-api-select-symbol app s)))))
                               :on-click (lambda (_e)
                                           (egaf-market-ui-commit-shift-preview app)
                                           (egaf-set fapp :selected-symbol bsym)
                                           (egaf-market-api-select-symbol app bsym))
                    (egaf-text bnm :size 9.8
                               :color (egaf-style-get st :text-secondary) :ellipsis t)
                    (egaf-text (egaf-market-ui--fmt-pct bpct)
                               :size 9.8 :font nfont :weight 'bold :color bcol
                               :flex-shrink 0.0))))
              bms)))))

      ('pinned
       (let* ((fpins (egaf-get fapp :pinned-symbols))
              (fpin-qs (egaf-get fapp :pinned-quotes))
              (wl (egaf-get fapp :watchlist))
              (all-bms (egaf-get fapp :benchmarks))
              (pin-rows
               (or (cl-loop
                    for ps in fpins
                    for pq = (or (cl-find ps fpin-qs :test #'equal
                                          :key (lambda (r) (plist-get r :symbol)))
                                 (cl-find ps wl :test #'equal
                                          :key (lambda (r) (plist-get r :symbol)))
                                 (cl-find ps all-bms :test #'equal
                                          :key (lambda (r) (plist-get r :symbol))))
                    when pq collect pq)
                   (seq-take wl 2))))
         (egaf-vstack :key 'fmod-pinned :id 'mkt-float-mod-pinned
                      :width 'fill
                      :flex (when force-flex 1.0)
                      :padding '(0 0 6 0) :gap 2.0 :overflow 'hidden :flex-shrink 0.0
                      :bg (egaf-style-get st :surface)
                      :border-bottom bdr-b
           (egaf-market-ui--float-module-header
            app "钉选盯盘" nil 'pinned can-remove st)
           (if (null pin-rows)
               (egaf-box :width 'fill :height 24.0 :padding '(0 10) :justify 'center
                 (egaf-text "在自选列表或底栏右键可钉选常驻标的"
                            :size 9.5 :color (egaf-style-get st :text-muted)))
             (egaf-vstack :width 'fill :padding '(0 8) :gap 1.0
               (mapcar
                (lambda (pr)
                  (let* ((psym (plist-get pr :symbol))
                         (pnm (or (plist-get pr :name) psym "—"))
                         (ppct (plist-get pr :change_pct))
                         (pcol (egaf-market-ui--delta-color fapp st ppct)))
                    (egaf-hstack :width 'fill :height 21.0 :padding '(0 4) :gap 6.0
                                 :align 'center :radius 3.0 :cursor 'hand
                                 :hover (list :bg (egaf-style-get st :surface-hover))
                                 :on-hover
                                 (lambda (hev)
                                   (egaf-market-ui-handle-item-hover
                                    app psym (eq (plist-get hev :type) 'hover-enter) hev
                                    (list :allow-unshifted nil
                                          :on-select-fn
                                          (lambda (s)
                                            (egaf-set fapp :selected-symbol s)
                                            (egaf-market-api-select-symbol app s)))))
                                 :on-click (lambda (_e)
                                             (egaf-market-ui-commit-shift-preview app)
                                             (egaf-set fapp :selected-symbol psym)
                                             (egaf-market-api-select-symbol app psym))
                      (egaf-text pnm :flex 1.0 :size 10.2
                                 :color (egaf-style-get st :text) :ellipsis t)
                      (egaf-text (egaf-market-ui--fmt-price
                                  (plist-get pr :last) (plist-get pr :decimals))
                                 :size 10.0 :font nfont :weight 'medium :color pcol)
                      (egaf-text (egaf-market-ui--fmt-pct ppct)
                                 :size 9.8 :font nfont :weight 'bold :color pcol))))
                (seq-take pin-rows 4)))))))

      (_ ;; User-registered custom float module (`egaf-market-register-float-module')
       (when-let* ((mspec (egaf-market-ui--float-module-spec mod-id))
                   (rfn (plist-get mspec :render)))
         (let* ((ttl (or (plist-get mspec :title) (symbol-name mod-id)))
                (mflex (or (plist-get mspec :flex) (when force-flex 1.0)))
                (arity (ignore-errors (func-arity rfn)))
                (max-a (and (consp arity) (cdr arity)))
                (body (if (and (numberp max-a) (= max-a 1))
                          (funcall rfn (list :app app :float-app fapp :style st
                                             :width col-vw :height col-vh))
                        (funcall rfn fapp st col-vw col-vh))))
           (egaf-vstack :key (format "fmod-cust-%s" mod-id)
                        :id (intern (format "mkt-float-mod-%s" mod-id))
                        :width 'fill :flex mflex
                        :min-height (float (or (plist-get mspec :min-height) 64.0))
                        :overflow 'hidden :border-bottom bdr-b
             (egaf-market-ui--float-module-header
              app ttl nil mod-id can-remove st)
             body)))))))

(defun egaf-market-ui--render-float-tree (node ctx col-vw col-vh)
  "Recursively render normalized `:vstack'/`:hstack' float tree NODE."
  (cond
   ((symbolp node)
    (egaf-market-ui--render-float-leaf node ctx col-vw col-vh t nil))
   ((and (consp node) (eq (car node) :hstack))
    (let* ((cols (cdr node))
           (ncols (max 1 (length cols)))
           (sub-w (/ (float col-vw) ncols))
           (bdr (egaf-style-get (plist-get ctx :st) :border-subtle)))
      (egaf-hstack :key 'flt-root-hstack :id 'mkt-float-hstack
                   :width 'fill :flex 1.0 :overflow 'hidden
        (cl-loop for c in cols
                 for idx from 0
                 collect
                 (egaf-vstack :key (format "flt-hcol-%d" idx)
                              :id (intern (format "mkt-float-col-%d" idx))
                              :flex 1.0 :height 'fill :overflow 'hidden
                              :border-right (when (< idx (1- ncols))
                                              (list 1.0 bdr))
                   (egaf-market-ui--render-float-tree c ctx sub-w col-vh))))))
   ((consp node)
    (let* ((kids (cdr node))
           (nkids (length kids))
           (has-nat-flex (cl-some #'egaf-market-ui--float-naturally-flex-p kids))
           ;; When a column contains only fixed cards (e.g. `(:vstack hero breadth)'),
           ;; let the primary chart/card stretch cleanly so zero dead blank space remains!
           (stretch-target
            (unless has-nat-flex
              (or (cl-find-if (lambda (k) (memq k '(breadth indices holdings pinned)))
                              kids)
                  (car (last kids))))))
      (egaf-vstack :key 'flt-vstack :width 'fill :flex 1.0 :overflow 'hidden
        (cl-loop for k in kids
                 for idx from 0
                 for last-p = (= idx (1- nkids))
                 collect
                 (if (symbolp k)
                     (egaf-market-ui--render-float-leaf
                      k ctx col-vw col-vh (eq k stretch-target) (not last-p))
                   (egaf-box :key (format "flt-vsub-%d" idx)
                             :width 'fill :flex 1.0 :overflow 'hidden
                             :border-bottom (unless last-p
                                              (list 1.0 (egaf-style-get (plist-get ctx :st)
                                                                        :border-subtle)))
                     (egaf-market-ui--render-float-tree k ctx col-vw col-vh)))))))
   (t nil)))

(defun egaf-market-ui--mount-float-popup (app)
  "Mount or re-show the modeless composable GPU companion mini-monitor for APP.
Must be called inside `egaf-market-ui-set-view-mode' with transition guard."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (or (egaf-market-ui--mock-backend-p app)
                       (and client (egaf-market-client-mock-p client))))
           (pframe (egaf-market-ui--gui-parent-frame app))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (place (let ((p (egaf-untracked (egaf-get app :float-placement 'bottom-right))))
                    (if (or (memq p '(bottom-right top-right bottom-left top-left))
                            (and (consp p) (numberp (car p)) (numberp (cdr p))))
                        p
                      'bottom-right)))
           (init-flt (let* ((saved-ff (egaf-untracked (egaf-get app :float-filter)))
                            (wf (egaf-untracked (egaf-get app :watch-filter 'all))))
                       (cond
                        ((and saved-ff (not (eq saved-ff 'all))) saved-ff)
                        ((equal wf "core") 'holdings)
                        ((or (memq wf '(all cn hkus fut)) (stringp wf)) wf)
                        (t 'all))))
           (init-lay (or (egaf-untracked (egaf-get app :float-layout))
                         egaf-market-float-layout
                         '(hero watchlist)))
           (init-dims (egaf-market-ui--float-effective-dims app init-lay))
           (drag-box (list nil))
           (safe-buf (egaf-market-ui--fallback-non-market-buffer (egaf-app-buffer app)))
           (_ (egaf-market-ui--ensure-float-module-data app init-lay))
           (pop
            (with-current-buffer safe-buf
              (egaf-popup-open
               :name 'egaf-market-float
               :parent-frame pframe
               :modeless t
               :resizable t
               :min-width 250
               :min-height 215
               :max-width 1180
               :max-height 920
               :on-resize
               (lambda (_p nw nh plc phase)
                 (when (eq phase 'end)
                   (let ((pair (cons nw nh))
                         (fapp (and egaf-market-ui--float-popup
                                    (egaf-popup-app egaf-market-ui--float-popup))))
                     (when (egaf-live-p fapp)
                       (egaf-batch
                         (egaf-set fapp :custom-size pair)
                         (when plc (egaf-set fapp :placement plc))))
                     (when (egaf-live-p app)
                       (egaf-batch
                         (egaf-set app :float-size pair)
                         (when plc (egaf-set app :float-placement plc)))
                       (egaf-market-api-save-settings-async app)))))
               :close-on-outside-click nil
               :placement place
               :margin 14
               :width (car init-dims)
               :height (cdr init-dims)
               :palette pal
               :aesthetic 'modern
               :style-overrides ovr
               :scale (let ((sc (egaf-untracked (egaf-get app :ui-scale-spec))))
                        (if (or (null sc) (eq sc 'auto)) 'inherit sc))
               :backend (when mock-p 'mock)
               :on-close (lambda (_p _aborted)
                           (setq egaf-market-ui--float-popup nil)
                           (remove-hook 'egaf-market-data-hook #'egaf-market-ui--sync-float)
                           (remove-hook 'egaf-market-tick-hook #'egaf-market-ui--sync-float)
                           (when (egaf-live-p app)
                             (egaf-batch
                               (egaf-set app :float-open nil)
                               (when (and (not egaf-market-ui--view-transitioning)
                                          (eq (egaf-untracked (egaf-get app :view-mode)) 'float))
                                 (egaf-set app :view-mode 'closed)))))
               :state (list :placement place
                            :filter init-flt
                            :layout init-lay
                            :scroll-wrap (egaf-untracked (egaf-get app :scroll-wrap nil))
                            :hover-select-symbol (egaf-untracked (egaf-get app :hover-select-symbol nil))
                            :custom-size (egaf-untracked (egaf-get app :float-size))
                            :breadth (egaf-untracked (egaf-get app :breadth))
                            :radar-items (egaf-untracked (egaf-get app :radar-items))
                            :hotlist-rows (egaf-untracked (egaf-get app :hotlist-rows))
                            :pinned-symbols (egaf-untracked (egaf-get app :pinned-symbols))
                            :pinned-quotes (egaf-untracked (egaf-get app :pinned-quotes))
                            :pinned-top (egaf-untracked (egaf-get app :pinned-top))
                            :benchmarks (egaf-untracked (egaf-get app :benchmarks))
                            :watchlist (egaf-untracked (egaf-get app :watchlist))
                            :watchlist-groups (egaf-untracked (egaf-get app :watchlist-groups))
                            :real-holdings (egaf-untracked (egaf-get app :real-holdings))
                            :portfolio (egaf-untracked (egaf-get app :portfolio))
                            :watch-flashes (egaf-untracked (egaf-get app :watch-flashes))
                            :selected-symbol (egaf-untracked (egaf-get app :selected-symbol))
                            :kline (egaf-untracked (egaf-get app :kline))
                            :kline-bars (egaf-untracked (egaf-get app :kline-bars))
                            :live-quote (egaf-untracked (egaf-get app :live-quote))
                            :color-scheme (egaf-untracked (egaf-get app :color-scheme 'cn))
                            :updated-at (egaf-untracked (egaf-get app :updated-at "—")))
               :render
               (lambda (fapp st vw vh)
                 (let* ((eff-vw (float (or vw 364.0)))
                        (eff-vh (float (or vh 390.0)))
                        (compact-w-p (< eff-vw 305.0))
                        (btn-w (if compact-w-p 24.0 28.0))
                        (btn-h (if compact-w-p 23.0 26.0))
                        (nfont (egaf-market-ui--num-font st))
                        (up-col (egaf-market-ui--up-color fapp st))
                        (dn-col (egaf-market-ui--down-color fapp st))
                        (all-bms (egaf-get fapp :benchmarks))
                        (bm-limit (cond ((>= eff-vw 480.0) 3)
                                        ((>= eff-vw 368.0) 2)
                                        ((>= eff-vw 248.0) 1)
                                        (t 0)))
                        (bms (seq-take all-bms bm-limit))
                        (cur-plc (egaf-get fapp :placement 'bottom-right))
                        (raw-lay (or (egaf-get fapp :layout) '(hero watchlist)))
                        (norm-tree (egaf-market-ui--normalize-float-layout raw-lay))
                        (act-mods (egaf-market-ui--float-layout-modules norm-tree))
                        (multi-mod-p (or (> (length act-mods) 2)
                                         (egaf-market-ui--float-layout-horizontal-p norm-tree)))
                        (dark-p (egaf-style-get st :dark))
                        (frame-bdr (egaf-color-mix (egaf-style-get st :bg)
                                                   (egaf-style-get st :text-muted)
                                                   (if dark-p 0.58 0.46)))
                        (ctx (list :app app
                                   :fapp fapp
                                   :st st
                                   :nfont nfont
                                   :up-col up-col
                                   :dn-col dn-col
                                   :module-count (length act-mods))))
                   (egaf-zstack :width 'fill :height 'fill :bg frame-bdr
                       (egaf-vstack :width 'fill :height 'fill :padding 1.5
                                    :bg (egaf-style-get st :surface) :overflow 'hidden
                         ;; 1. Draggable Title Bar (Compact Benchmarks + 4 Pure Icon Controls)
                         (egaf-hstack :width 'fill :height 36.0
                                      :padding (if compact-w-p '(0 6) '(0 8))
                                      :gap (if compact-w-p 4.0 6.0)
                                      :justify 'between :align 'center :flex-shrink 0.0
                                      :bg (egaf-style-get st :surface-chrome)
                                      :border-bottom (list 1.0 (egaf-style-get st :border))
                           (egaf-hstack :id 'mkt-float-drag-bar
                                        :flex 1.0 :height 36.0 :gap 6.0 :align 'center
                                        :overflow 'hidden :cursor 'hand
                                        :tooltip "按住拖动浮窗到任意位置"
                                        :on-drag
                                        (lambda (ev)
                                          (when-let* ((fpop egaf-market-ui--float-popup))
                                            (let ((phase (plist-get ev :phase))
                                                  (cf (egaf-popup-frame fpop)))
                                              (pcase phase
                                                ('start
                                                 (setcar drag-box
                                                         (list (float (or (plist-get ev :start-x)
                                                                          (plist-get ev :x) 0.0))
                                                               (float (or (plist-get ev :start-y)
                                                                          (plist-get ev :y) 0.0)))))
                                                ((or 'move 'end)
                                                 (let* ((anc (or (car drag-box) '(0.0 0.0)))
                                                        (sx0 (nth 0 anc))
                                                        (sy0 (nth 1 anc))
                                                        (cur-fpos (or (and cf (frame-live-p cf) (frame-position cf))
                                                                      (and (consp (egaf-popup-placement fpop))
                                                                           (egaf-popup-placement fpop))
                                                                      '(40 . 40)))
                                                        (sc (max 0.5 (egaf-scale (egaf-popup-parent-frame fpop)
                                                                                 (egaf-app-scale-spec fapp))))
                                                        (ex (plist-get ev :x))
                                                        (ey (plist-get ev :y))
                                                        (nx (if (numberp ex)
                                                                (+ (car cur-fpos)
                                                                   (round (* (- (float ex) sx0) sc)))
                                                              (+ (car cur-fpos)
                                                                 (round (* (float (or (plist-get ev :dx) 0.0)) sc)))))
                                                        (ny (if (numberp ey)
                                                                (+ (cdr cur-fpos)
                                                                   (round (* (- (float ey) sy0) sc)))
                                                              (+ (cdr cur-fpos)
                                                                 (round (* (float (or (plist-get ev :dy) 0.0)) sc)))))
                                                        (clamped (egaf-popup-move fpop nx ny)))
                                                   (when (eq phase 'end)
                                                     (setcar drag-box nil)
                                                     (when clamped
                                                       (egaf-set fapp :placement clamped)
                                                       (when (egaf-live-p app)
                                                         (egaf-set app :float-placement clamped)
                                                         (egaf-market-api-save-settings-async app))))))))))
                             (egaf-vector :width 7.0 :height 14.0 :view-box 'pixel
                                          :flex-shrink 0.0 :pointer-events 'none
                                          :render
                                          (lambda (_w _h)
                                            (let ((gc (egaf-style-get st :text-subtle))
                                                  (dots nil))
                                              (dolist (dy '(3.0 7.0 11.0))
                                                (dolist (dx '(1.8 5.2))
                                                  (push (list :circle :cx dx :cy dy :r 1.05 :fill gc) dots)))
                                              dots)))
                             (if bms
                                 (mapcar
                                  (lambda (bm)
                                    (let ((bcol (egaf-market-ui--delta-color fapp st (plist-get bm :change_pct)))
                                          (bsym (plist-get bm :symbol)))
                                      (egaf-hstack :gap 3.0 :align 'center :cursor 'hand
                                                   :on-click (lambda (_e)
                                                               (egaf-market-api-select-symbol app bsym))
                                        (egaf-text (replace-regexp-in-string
                                                    "指数\\'" "" (or (plist-get bm :name) ""))
                                                   :size 10.0 :color (egaf-style-get st :text-secondary)
                                                   :ellipsis nil)
                                        (egaf-text (egaf-market-ui--fmt-pct (plist-get bm :change_pct))
                                                   :size 10.0 :font nfont :weight 'bold :color bcol
                                                   :ellipsis nil))))
                                  bms)
                               (egaf-text "盯盘浮窗" :size 11.0 :weight 'bold
                                          :color (egaf-style-get st :text) :ellipsis t)))
                           ;; Right Action Buttons: Modules / Corner / Expand / Close
                           (egaf-hstack :gap (if compact-w-p 3.0 4.0) :align 'center :flex-shrink 0.0
                             (egaf-box :id 'mkt-float-modules :width btn-w :height btn-h :radius 5.0
                                       :align 'center :justify 'center :cursor 'hand
                                       :bg (egaf-style-get st :surface-2)
                                       :border (list 1.0 (egaf-style-get st :border))
                                       :hover (list :bg (egaf-style-get st :surface-hover)
                                                    :border (list 1.0 (egaf-style-get st :border-strong)))
                                       :tooltip "自由组合叠放模块与横竖布局"
                                       :on-click (lambda (ev)
                                                   (egaf-market-ui--float-open-modules-menu app fapp ev))
                               (egaf-market-ui--float-header-icon
                                'modules
                                (egaf-style-get st :text-secondary)
                                (if multi-mod-p
                                    (egaf-style-get st :accent)
                                  (egaf-style-get st :text-muted))))
                             (egaf-box :id 'mkt-float-corner :width btn-w :height btn-h :radius 5.0
                                       :align 'center :justify 'center :cursor 'hand
                                       :bg (egaf-style-get st :surface-2)
                                       :border (list 1.0 (egaf-style-get st :border))
                                       :hover (list :bg (egaf-style-get st :surface-hover)
                                                    :border (list 1.0 (egaf-style-get st :border-strong)))
                                       :tooltip "四角停靠"
                                       :on-click
                                       (lambda (_e)
                                         (let* ((order '(bottom-right top-right bottom-left top-left))
                                                (cur (egaf-untracked (egaf-get fapp :placement)))
                                                (pos (cl-position cur order))
                                                (nxt (if pos
                                                         (nth (mod (1+ pos) 4) order)
                                                       'bottom-right)))
                                           (egaf-set fapp :placement nxt)
                                           (when (egaf-live-p app)
                                             (egaf-set app :float-placement nxt)
                                             (egaf-market-api-save-settings-async app))
                                           (when (egaf-market-ui-float-active-p)
                                             (let ((dims (egaf-market-ui--float-effective-dims fapp)))
                                               (egaf-popup-resize
                                                egaf-market-ui--float-popup
                                                (car dims) (cdr dims) nxt)))))
                               (egaf-market-ui--float-header-icon
                                'corner
                                (egaf-style-get st :text-secondary)
                                (if (symbolp cur-plc)
                                    (egaf-style-get st :accent)
                                  (egaf-style-get st :text-muted))))
                             (egaf-box :id 'mkt-float-expand :width btn-w :height btn-h :radius 5.0
                                       :align 'center :justify 'center :cursor 'hand
                                       :bg (egaf-style-get st :surface-2)
                                       :border (list 1.0 (egaf-style-get st :border))
                                       :hover (list :bg (egaf-style-get st :surface-hover)
                                                    :border (list 1.0 (egaf-style-get st :border-strong)))
                                       :tooltip "展开看盘"
                                       :on-click (lambda (_e)
                                                   (egaf-market-ui-set-view-mode 'workstation app))
                               (egaf-market-ui--float-header-icon
                                'expand (egaf-style-get st :text-secondary)))
                             (egaf-box :id 'mkt-float-close :width btn-w :height btn-h :radius 5.0
                                       :align 'center :justify 'center :cursor 'hand
                                       :bg (egaf-style-get st :surface-2)
                                       :border (list 1.0 (egaf-style-get st :border))
                                       :hover (list :bg (egaf-style-get st :danger-soft)
                                                    :border (list 1.0 (egaf-style-get st :danger)))
                                       :tooltip "关闭浮窗"
                                       :on-click (lambda (_e)
                                                   (egaf-market-ui-set-view-mode 'closed app))
                               (egaf-market-ui--float-header-icon
                                'close (egaf-style-get st :text-secondary)))))
                         ;; 2. Composable Vertical & Horizontal Module Tree
                         (egaf-market-ui--render-float-tree
                          norm-tree ctx (- eff-vw 3.0) (- eff-vh 46.0))
                         ;; 3. 7dp Bottom Breathing Pad
                         (egaf-box :id 'mkt-float-bottom-pad
                                   :width 'fill :height 7.0 :margin-top -1.0 :flex-shrink 0.0
                                   :bg (egaf-style-get st :surface)))
                       ;; 4. Clean Perimeter Frame Border (8-edge OS resize via egaf-popup)
                       (egaf-box :id 'mkt-float-border
                                 :width 'fill :height 'fill
                                 :border (list 1.5 frame-bdr)
                                 :pointer-events 'none))))))))
      (setq egaf-market-ui--float-popup pop)
      (egaf-batch
        (egaf-set app :float-open t)
        (egaf-set app :view-mode 'float))
      (add-hook 'egaf-market-data-hook #'egaf-market-ui--sync-float)
      (add-hook 'egaf-market-tick-hook #'egaf-market-ui--sync-float)
      (egaf-market-ui--sync-float app)
      pop)))

(defun egaf-market-ui-set-view-mode (mode &optional app)
  "Switch exclusively to view MODE (`workstation', `float', or `closed').
Guarantees `workstation' (`*egaf-market*') and `float' (corner child-frame)
never coexist and never race with window/buffer hooks."
  (let ((egaf-market-ui--view-transitioning t)
        (eff-app (or (and (egaf-live-p app) app)
                     (egaf-app-find 'egaf-market)
                     (when (memq mode '(float workstation))
                       (egaf-app-ensure 'egaf-market :headless t)))))
    (pcase mode
      ('float
       (when (egaf-live-p eff-app)
         (egaf-set eff-app :float-session t)
         (egaf-market-ui--hide-main-windows eff-app)
         (if (egaf-market-ui-float-active-p)
             (progn
               (egaf-batch
                 (egaf-set eff-app :float-open t)
                 (egaf-set eff-app :view-mode 'float))
               egaf-market-ui--float-popup)
           (egaf-market-ui--mount-float-popup eff-app))))
      ('workstation
       (let ((pframe (egaf-market-ui--gui-parent-frame eff-app)))
         (when (egaf-market-ui-float-active-p)
           (egaf-market-ui-close-float eff-app))
         (when (frame-live-p pframe)
           (with-selected-frame pframe
             (when (fboundp 'egaf-market)
               (funcall 'egaf-market))
             (let* ((live (or (egaf-app-find 'egaf-market) eff-app))
                    (mb (and (egaf-live-p live) (egaf-app-buffer live))))
               (when (egaf-live-p live)
                 (egaf-batch
                   (egaf-set live :float-open nil)
                   (egaf-set live :view-mode 'workstation)))
               (when (and (buffer-live-p mb)
                          (null (get-buffer-window mb 'visible)))
                 (switch-to-buffer mb))
               (when (and (egaf-live-p live)
                          (fboundp 'egaf-market-api-reveal-sync))
                 (egaf-market-api-reveal-sync live)))))))
      (_ ;; `'closed'
       (when (egaf-live-p eff-app)
         (egaf-set eff-app :float-session nil))
       (egaf-market-ui-close-float eff-app)
       (when (egaf-live-p eff-app)
         (egaf-set eff-app :view-mode 'closed))
       nil))))

(defun egaf-market-ui-open-float (app)
  "Switch exclusively to draggable modeless EGAF GPU companion mini-monitor."
  (egaf-market-ui-set-view-mode 'float app))

(defun egaf-market-ui-toggle-float (app)
  "Toggle modeless EGAF GPU corner companion mini-monitor on APP."
  (if (egaf-market-ui-float-active-p)
      (egaf-market-ui-set-view-mode 'closed app)
    (egaf-market-ui-set-view-mode 'float app)))


;;;; Centered GPU Historical Single-Day Intraday Replay Modal (`历史某日分时回溯')

(defun egaf-market-ui--collect-daily-trade-dates (app)
  "Extract sorted `YYYY-MM-DD' trading dates currently loaded in `:kline-bars'."
  (let ((bars (or (egaf-untracked (egaf-get app :kline-bars))
                  (plist-get (egaf-untracked (egaf-get app :kline)) :bars)))
        (out nil))
    (dolist (b bars)
      (let ((d (or (plist-get b :day) (plist-get b :full_time) "")))
        (when (and (stringp d) (>= (length d) 10)
                   (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'"
                                   (substring d 0 10)))
          (push (substring d 0 10) out))))
    (delete-dups (nreverse out))))

(defun egaf-market-ui-open-hist-intraday-modal (app symbol date-ymd)
  "Open centered EGAF GPU historical intraday replay modal for SYMBOL on DATE-YMD."
  (when (and (egaf-live-p app) (stringp symbol) (stringp date-ymd))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (mock-p (and client (egaf-market-client-mock-p client)))
           (pal (egaf-untracked (egaf-get app :theme 'emacs)))
           (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
           (ovr (egaf-market-ui-style-overrides
                 preset (egaf-market-ui--dark-palette-p app pal)))
           (src-win (get-buffer-window (egaf-app-buffer app) (selected-frame)))
           (dinfo (egaf-market-api-list-intraday-dates app symbol))
           (all-dates (or (plist-get dinfo :dates)
                          (egaf-market-ui--collect-daily-trade-dates app)))
           (base-nm (or (plist-get (egaf-untracked (egaf-get app :live-quote)) :name)
                        (egaf-market-api-lookup-symbol-name symbol)
                        symbol))
           (init-local-kl
            (unless mock-p
              (let ((sp (egaf-market-api--read-local-kline
                         app symbol "1d"
                         (or (egaf-untracked (egaf-get app :adj)) "qfq")
                         (egaf-market-api-indicator-cfg app)
                         nil nil nil date-ymd)))
                (and (consp (plist-get (cdr sp) :bars)) (cdr sp)))))
           (popup-box (list nil))
           (req-seq (list 0))
           (load-day
            (lambda (papp target-ymd)
              (when (and (egaf-live-p papp) (stringp target-ymd))
                (let ((seq-n (cl-incf (car req-seq))))
                  (egaf-batch
                    (egaf-set papp :date target-ymd)
                    (egaf-set papp :loading t)
                    (egaf-set papp :error nil)
                    (egaf-set papp :payload nil))
                  (egaf-market-api-load-hist-intraday
                   app symbol target-ymd
                   (lambda (ok data err)
                     (when (and (egaf-live-p papp) (= seq-n (car req-seq)))
                       (egaf-batch
                         (egaf-set papp :loading nil)
                         (if (and ok (consp (plist-get data :bars)))
                             (egaf-set papp :payload data)
                           (egaf-set papp :error
                                     (or err "暂未获取到该历史交易日的分钟级分时数据")))))))))))
           (step-day
            (lambda (papp delta)
              (let* ((cur-d (egaf-untracked (egaf-get papp :date)))
                     (dates (or (egaf-untracked (egaf-get papp :dates)) all-dates))
                     (idx (cl-position cur-d dates :test #'equal))
                     (nxt (and idx (nth (+ idx delta) dates))))
                (when (and nxt (>= (+ idx delta) 0))
                  (funcall load-day papp nxt))))))
      (let ((pop
             (egaf-popup-open
              :name 'egaf-market-hist-intraday
              :scrim-app app
              :parent-frame (egaf-market-ui--gui-parent-frame app)
              :anchor-window src-win
              :palette pal
              :aesthetic 'modern
              :style-overrides ovr
              :backend (when (or mock-p (egaf-market-ui--mock-backend-p app)) 'mock)
              :placement 'center
              :width 768
              :height 486
              :state (list :symbol symbol :name base-nm :date date-ymd
                           :dates all-dates
                           :loading (null init-local-kl)
                           :payload init-local-kl
                           :error nil)
              :keymap
              (lambda (papp popup)
                (let ((km (make-sparse-keymap)))
                  (dolist (k '("<escape>" "C-g" "q"))
                    (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
                  (dolist (k '("<left>" "["))
                    (define-key km (kbd k) (lambda () (interactive) (funcall step-day papp -1))))
                  (dolist (k '("<right>" "]"))
                    (define-key km (kbd k) (lambda () (interactive) (funcall step-day papp 1))))
                  km))
              :render
              (lambda (papp st _vw _vh)
                (let* ((cur-d (or (egaf-get papp :date) date-ymd))
                       (dates (egaf-get papp :dates))
                       (d-idx (cl-position cur-d dates :test #'equal))
                       (has-prev (and d-idx (> d-idx 0)))
                       (has-next (and d-idx (< (1+ d-idx) (length dates))))
                       (loading (egaf-get papp :loading))
                       (err (egaf-get papp :error))
                       (pl (egaf-get papp :payload))
                       (bars (plist-get pl :bars))
                       (prec (or (plist-get pl :precision) "1m"))
                       (q (plist-get pl :quote))
                       (nm (or (plist-get pl :name) base-nm))
                       (dec (plist-get q :decimals))
                       (last-px (plist-get q :last))
                       (prev-c (or (plist-get pl :prev_close) (plist-get q :prev_close)))
                       (pct (plist-get q :change_pct))
                       (nfont (egaf-market-ui--num-font st))
                       (up-col (egaf-market-ui--up-color app st))
                       (dn-col (egaf-market-ui--down-color app st))
                       (dcol (egaf-market-ui--delta-color app st pct)))
                  (egaf-vstack :id 'mkt-hist1d-modal
                               :width 'fill :height 'fill
                               :bg (egaf-style-get st :surface)
                               :border (list 1.0 (egaf-style-get st :border-strong))
                               :radius 8.0 :overflow 'hidden
                    ;; Header
                    (egaf-hstack :width 'fill :height 42.0 :padding '(0 14)
                                 :justify 'between :align 'center
                                 :bg (egaf-style-get st :surface-chrome)
                                 :border-bottom (list 1.0 (egaf-style-get st :border))
                      (egaf-hstack :gap 8.0 :align 'center
                        (egaf-text (format "%s (%s)" nm (egaf-market-ui--short-code symbol))
                                   :size 13.0 :weight 'bold :color (egaf-style-get st :text))
                        (egaf-market-ui--meta-sep st 11.0)
                        (egaf-text (format "%s 历史分时回溯" cur-d)
                                   :id 'mkt-hist1d-date
                                   :size 12.0 :font nfont :weight 'bold
                                   :color (egaf-style-get st :accent))
                        (when pl
                          (list
                           (egaf-market-ui--meta-sep st 10.5)
                           (egaf-text (if (equal prec "1m") "1分钟分时" "5分钟历史还原")
                                      :size 10.5 :color (egaf-style-get st :text-muted)))))
                      (egaf-hstack :gap 6.0 :align 'center
                        (egaf-ui-button "← 前一日" :id 'mkt-hist1d-prev
                                        :variant 'secondary :size 'xs
                                        :disabled (not has-prev)
                                        :on-click (lambda (_e) (funcall step-day papp -1)))
                        (egaf-ui-button "后一日 →" :id 'mkt-hist1d-next
                                        :variant 'secondary :size 'xs
                                        :disabled (not has-next)
                                        :on-click (lambda (_e) (funcall step-day papp 1)))
                        (egaf-ui-button "主图查看" :id 'mkt-hist1d-to-main
                                        :variant 'secondary :size 'xs
                                        :on-click
                                        (lambda (_e)
                                          (let ((td (or (egaf-untracked (egaf-get papp :date)) date-ymd)))
                                            (when-let* ((p (car popup-box)))
                                              (egaf-popup-close p))
                                            (egaf-set app :tab 'terminal)
                                            (egaf-market-api-set-intraday-date app td))))
                        (egaf-ui-button "关闭 ESC" :id 'mkt-hist1d-close :variant 'ghost :size 'xs
                                        :on-click (lambda (_e)
                                                    (when-let* ((p (car popup-box)))
                                                      (egaf-popup-close p))))))
                    ;; Summary Strip
                    (egaf-hstack :width 'fill :height 32.0 :padding '(0 14) :gap 14.0
                                 :align 'center
                                 :bg (egaf-style-get st :bg-subtle)
                                 :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                      (egaf-hstack :gap 6.0 :align 'baseline
                        (egaf-text "收盘" :size 10.5 :color (egaf-style-get st :text-muted))
                        (egaf-text (egaf-market-ui--fmt-price last-px dec)
                                   :size 13.0 :font nfont :weight 'bold :color dcol)
                        (egaf-text (egaf-market-ui--fmt-pct pct)
                                   :size 11.5 :font nfont :weight 'bold :color dcol))
                      (egaf-market-ui--meta-sep st 10.5)
                      (egaf-text (format "今开 %s" (egaf-market-ui--fmt-price (plist-get q :open) dec))
                                 :size 10.8 :font nfont :color (egaf-style-get st :text-secondary))
                      (egaf-text (format "最高 %s" (egaf-market-ui--fmt-price (plist-get q :high) dec))
                                 :size 10.8 :font nfont :color up-col)
                      (egaf-text (format "最低 %s" (egaf-market-ui--fmt-price (plist-get q :low) dec))
                                 :size 10.8 :font nfont :color dn-col)
                      (egaf-text (format "昨收 %s" (egaf-market-ui--fmt-price prev-c dec))
                                 :size 10.8 :font nfont :color (egaf-style-get st :text-muted))
                      (egaf-text (format "成交额 %s" (egaf-market-ui--fmt-compact (plist-get q :amount)))
                                 :size 10.8 :font nfont :color (egaf-style-get st :text-secondary))
                      (egaf-spacer)
                      (egaf-text "←/→ 切换相邻交易日 · 悬停查看分时十字线"
                                 :size 10.0 :color (egaf-style-get st :text-muted)))
                    ;; Interactive Intraday Chart Stage
                    (egaf-vstack :width 'fill :flex 1.0 :bg (egaf-style-get st :bg)
                      (cond
                       (loading
                        (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
                          (egaf-text (format "正在同步 %s %s 历史分时走势…" nm cur-d)
                                     :size 12.0 :color (egaf-style-get st :text-muted))))
                       ((or err (null bars))
                        (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
                          (egaf-text (or err "暂无该日分时走势数据")
                                     :size 12.0 :color (egaf-style-get st :text-muted))))
                       (t
                        (egaf-market-kline-chart
                         :key (format "hist1d-%s-%s" symbol cur-d)
                         :id 'mkt-hist1d-chart
                         :flex 1.0 :chart-w 764.0
                         :symbol symbol :period "1d" :mode "intraday"
                         :prev-close prev-c
                         :bars bars
                         :up-color up-col :down-color dn-col
                         :decimals dec))))))))))
        (setcar popup-box pop)
        (when (and (egaf-popup-p pop) (null init-local-kl))
          (funcall load-day (egaf-popup-app pop) date-ymd))
        pop))))


;;;; Modeless Floating Hover Mini-Chart & Quick-Action Preview Card

(defvar egaf-market-ui--hover-preview-close-timer nil
  "Delayed close timer allowing cursor transition from row into preview card.")

(defvar egaf-market-ui--hover-preview-req-seq 0
  "Monotonic request counter isolating async mini-chart loads.")

(defun egaf-market-ui--cancel-hover-preview-close-timer ()
  "Cancel any pending hover preview card close timer."
  (when (timerp egaf-market-ui--hover-preview-close-timer)
    (cancel-timer egaf-market-ui--hover-preview-close-timer)
    (setq egaf-market-ui--hover-preview-close-timer nil)))

(defun egaf-market-ui-close-hover-preview-card (&optional app immediate)
  "Dismiss active modeless hover preview card on APP."
  (egaf-market-ui--cancel-hover-preview-close-timer)
  (when immediate
    (egaf-market-ui-cancel-hover-select))
  (let ((eff-app (or app (egaf-app-find 'egaf-market))))
    (when (and (egaf-live-p eff-app)
               (egaf-untracked (egaf-get eff-app :hover-preview-sym)))
      (egaf-batch
        (egaf-set eff-app :hover-preview-sym nil)
        (egaf-set eff-app :hover-preview-anchor nil)
        (egaf-set eff-app :hover-preview-kline nil))
      (egaf-overlay-clear eff-app :hover-preview))))

(defun egaf-market-ui-schedule-hover-preview-close (app &optional _symbol delay)
  "Schedule dismissal of hover preview card after DELAY seconds.
Never filters on a stale row symbol so brushing briefly across an adjacent
row under the dwell threshold cannot leave a previous card stranded."
  (egaf-market-ui--cancel-hover-preview-close-timer)
  (setq egaf-market-ui--hover-preview-close-timer
        (run-at-time
         (or delay 0.18) nil
         (lambda ()
           (setq egaf-market-ui--hover-preview-close-timer nil)
           (when (and (egaf-live-p app)
                      (egaf-untracked (egaf-get app :hover-preview-sym)))
             (cond
              ;; Keep card state alive while a context popup menu is open
              ((egaf-market-ui--popup-menu-open-p app)
               (egaf-market-ui-schedule-hover-preview-close app nil 0.28))
              ;; If live pointer re-entered the preview card or its active anchor, stay open
              ((and (fboundp 'egaf-market-ui-pointer-near-hover-preview-p)
                    (egaf-market-ui-pointer-near-hover-preview-p app 8.0))
               nil)
              (t
               (egaf-market-ui-close-hover-preview-card app))))))))

(defun egaf-market-ui--render-hover-mini-vector (st kl period up-col dn-col)
  "Render crisp `302x140 dp' intraday or candlestick mini vector chart for KL."
  (let* ((bars (plist-get kl :bars))
         (intra-p (member period '("1d" "5d")))
         (slice (if intra-p bars (seq-take (last bars 44) 44)))
         (n (length slice))
         (prev-c (plist-get kl :prev_close))
         (nfont (egaf-market-ui--num-font st))
         (bg-col (egaf-style-get st :bg))
         (grid-col (egaf-style-get st :border-subtle))
         (muted-col (egaf-style-get st :text-muted))
         (gold-col (egaf-color-legible "#eab308" bg-col 3.6))
         (ma20-col (egaf-color-legible "#38bdf8" bg-col 3.6)))
    (if (< n 2)
        (egaf-box :id 'mkt-hprev-empty :width 'fill :height 140.0 :radius 5.0
                  :bg bg-col :border (list 1.0 grid-col)
                  :align 'center :justify 'center
          (egaf-text "正在加载缩略走势…" :size 10.8 :color muted-col))
      (egaf-vector
       :key (format "hprev-vec-%s-%s-%d" (or (plist-get kl :symbol) "") period n)
       :id 'mkt-hprev-chart
       :width 'fill :height 140.0 :view-box 'pixel :cursor 'hand
       :render
       (lambda (w h)
         (let* ((pad-x 6.0)
                (top-y 6.0)
                (price-h (- h 38.0))
                (sep-y (+ top-y price-h))
                (vol-top (+ sep-y 4.0))
                (vol-h (max 14.0 (- h vol-top 4.0)))
                (pw (max 40.0 (- w (* 2.0 pad-x))))
                (p-min 1e18)
                (p-max -1e18)
                (v-max 1.0)
                (cmds (list (list :rect :x 0.0 :y 0.0 :w w :h h :radius 5.0
                                  :fill bg-col :stroke grid-col :line-width 1.0)
                            (list :line :x1 pad-x :y1 sep-y :x2 (+ pad-x pw) :y2 sep-y
                                  :stroke grid-col :line-width 1.0))))
           (dolist (b slice)
             (let* ((c (float (or (plist-get b :close) 0.0)))
                    (hi (if intra-p c (float (or (plist-get b :high) c))))
                    (lo (if intra-p c (float (or (plist-get b :low) c))))
                    (av (and intra-p (plist-get b :avg)))
                    (v (float (or (plist-get b :volume) 0.0))))
               (when (> hi 0.0) (setq p-max (max p-max hi)))
               (when (> lo 0.0) (setq p-min (min p-min lo)))
               (when (and (numberp av) (> av 0.0))
                 (setq p-max (max p-max av) p-min (min p-min av)))
               (when (> v v-max) (setq v-max v))))
           (when (and intra-p (numberp prev-c) (> prev-c 0))
             (let ((dev (max (* prev-c 0.003)
                             (abs (- p-max prev-c))
                             (abs (- prev-c p-min)))))
               (setq p-max (+ prev-c (* dev 1.08))
                     p-min (max 0.0 (- prev-c (* dev 1.08))))))
           (when (>= p-min p-max) (setq p-min 0.0 p-max 1.0))
           (let* ((span (max 1e-4 (- p-max p-min)))
                  (y-of (lambda (px)
                          (+ top-y (* price-h (- 1.0 (/ (- (float px) p-min) span))))))
                  (slot-n (if (and (equal period "1d") (<= n 255))
                              (max n 241)
                            n))
                  (step (/ pw (float (max 1 slot-n)))))
             (if intra-p
                 (let* ((ref (if (and (numberp prev-c) (> prev-c 0))
                                 (float prev-c)
                               (float (or (plist-get (car slice) :open) p-min))))
                        (last-c (float (or (plist-get (car (last slice)) :close) ref)))
                        (lcol (if (>= last-c ref) up-col dn-col))
                        (afill (egaf-color-alpha lcol 0.14))
                        (p-pts nil)
                        (av-pts nil))
                   (when (and (>= ref p-min) (<= ref p-max))
                     (let ((ry (funcall y-of ref)))
                       (push (list :line :x1 pad-x :y1 ry :x2 (+ pad-x pw) :y2 ry
                                   :stroke (egaf-color-alpha muted-col 0.42)
                                   :line-width 1.0)
                             cmds)))
                   (cl-loop
                    for b in slice for i from 0
                    for c = (float (or (plist-get b :close) ref))
                    for o = (float (or (plist-get b :open) c))
                    for av = (plist-get b :avg)
                    for v = (float (or (plist-get b :volume) 0.0))
                    for cx = (+ pad-x (* i step) (* 0.5 step))
                    for vcol = (if (>= c o) up-col dn-col)
                    for vh = (* vol-h (/ v (* v-max 1.1))) do
                    (push (list cx (funcall y-of c)) p-pts)
                    (when (and (numberp av) (> av 0.0))
                      (push (list cx (funcall y-of av)) av-pts))
                    (when (> vh 0.6)
                      (push (list :rect :x (- cx (* 0.35 (max 1.2 step)))
                                  :y (- (+ vol-top vol-h) vh)
                                  :w (max 1.0 (* 0.7 step)) :h vh
                                  :fill (egaf-color-alpha vcol 0.65))
                            cmds)))
                   (setq p-pts (nreverse p-pts)
                         av-pts (nreverse av-pts))
                   (let ((apts (if (<= (length p-pts) 80)
                                   p-pts
                                 (cl-loop for pt in p-pts for k from 0
                                          when (or (= k 0) (= (mod k 3) 0) (= k (1- (length p-pts))))
                                          collect pt))))
                     (cl-loop for tail on apts while (cdr tail)
                              for a = (car tail) for b = (cadr tail) do
                              (push (list :triangle :p0 a :p1 (list (car a) sep-y)
                                          :p2 (list (car b) sep-y) :fill afill)
                                    cmds)
                              (push (list :triangle :p0 a :p1 (list (car b) sep-y)
                                          :p2 b :fill afill)
                                    cmds)))
                   (when (>= (length av-pts) 2)
                     (push (list :polyline :points av-pts :stroke gold-col :line-width 1.2)
                           cmds))
                   (when (>= (length p-pts) 2)
                     (push (list :polyline :points p-pts :stroke lcol :line-width 1.5)
                           cmds)))
               (let ((bw (max 1.6 (min 8.0 (* step 0.66))))
                     (ma5-pts nil)
                     (ma20-pts nil))
                 (cl-loop
                  for b in slice for i from 0
                  for o = (float (or (plist-get b :open) (plist-get b :close) 0.0))
                  for c = (float (or (plist-get b :close) o))
                  for hi = (float (or (plist-get b :high) (max o c)))
                  for lo = (float (or (plist-get b :low) (min o c)))
                  for v = (float (or (plist-get b :volume) 0.0))
                  for up-p = (>= c o)
                  for col = (if up-p up-col dn-col)
                  for cx = (+ pad-x (* i step) (* 0.5 step))
                  for yo = (funcall y-of o)
                  for yc = (funcall y-of c)
                  for yh = (funcall y-of hi)
                  for yl = (funcall y-of lo)
                  for vh = (* vol-h (/ v (* v-max 1.1))) do
                  (push (list :rect :x (- cx 0.5) :y yh :w 1.0 :h (max 1.0 (- yl yh)) :fill col)
                        cmds)
                  (push (list :rect :x (- cx (* 0.5 bw)) :y (min yo yc)
                              :w bw :h (max 1.3 (abs (- yc yo))) :fill col)
                        cmds)
                  (when (> vh 0.6)
                    (push (list :rect :x (- cx (* 0.5 bw)) :y (- (+ vol-top vol-h) vh)
                                :w bw :h vh :fill (egaf-color-alpha col 0.68))
                          cmds))
                  (when-let* ((m5 (plist-get b :ma5)))
                    (when (and (numberp m5) (> m5 0))
                      (push (list cx (funcall y-of m5)) ma5-pts)))
                  (when-let* ((m20 (plist-get b :ma20)))
                    (when (and (numberp m20) (> m20 0))
                      (push (list cx (funcall y-of m20)) ma20-pts))))
                 (when (>= (length ma5-pts) 2)
                   (push (list :polyline :points (nreverse ma5-pts)
                               :stroke gold-col :line-width 1.15)
                         cmds))
                 (when (>= (length ma20-pts) 2)
                   (push (list :polyline :points (nreverse ma20-pts)
                               :stroke ma20-col :line-width 1.15)
                         cmds)))))
           ;; Price bounds watermark on right edge
           (push (list :text :x (- w 8.0) :y (+ top-y 6.0)
                       :text (egaf-market-ui--fmt-price p-max)
                       :size 8.8 :font nfont :color muted-col :align 'right :valign 'middle)
                 cmds)
           (push (list :text :x (- w 8.0) :y (- sep-y 6.0)
                       :text (egaf-market-ui--fmt-price p-min)
                       :size 8.8 :font nfont :color muted-col :align 'right :valign 'middle)
                 cmds)
           (nreverse cmds)))))))

(defun egaf-market-ui--refresh-hover-preview-overlay (app)
  "Recommit active `:hover-preview' overlay slot without root re-render."
  (when-let* ((ov (and (egaf-live-p app) (assq :hover-preview (egaf-app-overlays app))))
              (fn (plist-get (cdr ov) :node)))
    (egaf-overlay-set app :hover-preview fn)))

(defun egaf-market-ui--request-hover-preview-data (app symbol period)
  "Load mini-chart series for SYMBOL & PERIOD into `:hover-preview-kline'."
  (let ((seq-n (cl-incf egaf-market-ui--hover-preview-req-seq)))
    (egaf-market-api-load-preview-kline
     app symbol period
     (lambda (_ok data)
       (when (and (egaf-live-p app)
                  (= seq-n egaf-market-ui--hover-preview-req-seq)
                  (equal (egaf-untracked (egaf-get app :hover-preview-sym)) symbol)
                  (equal (egaf-untracked (egaf-get app :hover-preview-period "1d")) period))
         (egaf-set app :hover-preview-kline data)
         (egaf-market-ui--refresh-hover-preview-overlay app))))))

(defun egaf-market-ui-open-hover-preview-card (app symbol &optional anchor-id placement row)
  "Open modeless floating mini-chart & quick-action preview card for SYMBOL."
  (when (and (egaf-live-p app) (stringp symbol) (not (string-empty-p symbol)))
    (egaf-market-ui--cancel-hover-preview-close-timer)
    (let ((per (or (egaf-untracked (egaf-get app :hover-preview-period)) "1d"))
          (eff-anc (or anchor-id 'mkt-watch-table)))
      (egaf-batch
        (egaf-set app :hover-preview-sym symbol)
        (egaf-set app :hover-preview-anchor eff-anc)
        (egaf-set app :hover-preview-period per)
        (egaf-set app :hover-preview-kline nil))
      (egaf-overlay-set
       app :hover-preview
       (lambda (&rest _)
         (when-let* ((hsym (egaf-untracked (egaf-get app :hover-preview-sym))))
           (let* ((st (egaf-app-style app))
                  (nfont (egaf-market-ui--num-font st))
                  (hper (or (egaf-untracked (egaf-get app :hover-preview-period)) "1d"))
                  (hkl (egaf-untracked (egaf-get app :hover-preview-kline)))
                  (wl-row (or (cl-find hsym (egaf-untracked (egaf-get app :watchlist))
                                       :test #'equal :key (lambda (r) (plist-get r :symbol)))
                              (cl-find hsym (egaf-untracked (egaf-get app :pinned-quotes))
                                       :test #'equal :key (lambda (r) (plist-get r :symbol)))
                              (cl-find hsym (egaf-untracked (egaf-get app :benchmarks))
                                       :test #'equal :key (lambda (r) (plist-get r :symbol)))
                              row))
                  (q (or (plist-get hkl :quote) wl-row))
                  (nm (or (plist-get wl-row :name)
                          (plist-get q :name)
                          (plist-get hkl :name)
                          (egaf-market-api-lookup-symbol-name hsym)
                          hsym))
                  (px (or (plist-get wl-row :last) (plist-get q :last)))
                  (dec (or (plist-get wl-row :decimals) (plist-get q :decimals)))
                  (pct (let ((wp (plist-get wl-row :change_pct))
                             (qp (plist-get q :change_pct)))
                         (cond ((and (numberp wp) (not (zerop wp))) wp)
                               ((and (numberp qp) (not (zerop qp))) qp)
                               ((numberp wp) wp)
                               (t qp))))
                  (up-col (egaf-market-ui--up-color app st))
                  (dn-col (egaf-market-ui--down-color app st))
                  (dcol (egaf-market-ui--delta-color app st pct))
                  (in-wl (egaf-market-ui--in-watchlist-p app hsym))
                  (is-pin (not (null (member hsym (egaf-untracked (egaf-get app :pinned-symbols))))))
                  (open-main
                   (lambda (_e)
                     (let ((cur-p (or (egaf-untracked (egaf-get app :hover-preview-period))
                                      hper "1d")))
                       (egaf-market-ui-commit-shift-preview app)
                       (egaf-market-ui-close-hover-preview-card app t)
                       (egaf-set app :tab 'terminal)
                       (egaf-market-api-select-symbol app hsym cur-p)))))
             (egaf-portal
              :key (format "mkt-hprev-%s" (or anchor-id "card"))
              :anchor (or anchor-id 'mkt-watch-table)
              :placement (or placement 'right-start)
              :offset 6.0 :flip t :z 175
              (egaf-vstack
               :id 'mkt-hover-preview-card
               :width 326.0 :padding '(8 10) :gap 6.0
               :bg (egaf-style-get st :surface-elevated)
               :border (list 1.0 (egaf-style-get st :border-strong))
               :radius 8.0
               :shadow (or (egaf-style-get st :shadow-popover) 'md)
               :on-click #'ignore
               :on-pointer-move
               (lambda (ev)
                 (when (and (memq 'shift (plist-get ev :modifiers))
                            (egaf-untracked (egaf-get app :shift-hover-select t)))
                   (egaf-market-ui-handle-item-hover
                    app hsym t ev (list :allow-unshifted nil))))
               :on-hover
               (lambda (hev)
                 (if (eq (plist-get hev :type) 'hover-enter)
                     (egaf-market-ui--cancel-hover-preview-close-timer)
                   (egaf-market-ui-schedule-hover-preview-close app hsym 0.22)))
               ;; Row 1: Stock Name + Live Price/%Chg + Curated Quick Action Icons & `⋯' Menu
               (egaf-hstack :width 'fill :justify 'between :align 'center :gap 6.0
                 (egaf-hstack :gap 5.0 :align 'baseline :flex 1.0 :overflow 'hidden
                   (egaf-text nm :size 12.2 :weight 'bold
                              :color (egaf-style-get st :text) :ellipsis t)
                   (egaf-text (egaf-market-ui--short-code hsym)
                              :size 9.8 :font nfont :flex-shrink 0.0
                              :color (egaf-style-get st :text-muted))
                   (egaf-text (egaf-market-ui--fmt-price px dec)
                              :size 11.5 :font nfont :weight 'bold :color dcol :flex-shrink 0.0)
                   (egaf-text (egaf-market-ui--fmt-pct pct)
                              :size 10.8 :font nfont :weight 'bold :color dcol :flex-shrink 0.0))
                 (egaf-hstack :gap 3.0 :align 'center :flex-shrink 0.0
                   (when in-wl
                     (let ((top-p (egaf-market-api-pinned-top-p app hsym)))
                       (egaf-ui-icon-button
                        'pin-top :id 'mkt-hprev-top :size 21.0 :radius 4.0
                        :active top-p :style st
                        :tooltip (if top-p "取消自选顶部置顶" "置顶并冻结在自选顶部")
                        :on-click (lambda (_e)
                                    (egaf-market-api-watchlist-pin-top app hsym)
                                    (egaf-market-ui--refresh-hover-preview-overlay app)))))
                   (egaf-ui-icon-button
                    'pin :id 'mkt-hprev-pin :size 21.0 :radius 4.0
                    :active is-pin :style st
                    :tooltip (if is-pin "取消底栏钉选" "钉选到底栏右侧")
                    :on-click (lambda (_e)
                                (egaf-market-api-toggle-pin-symbol app hsym)
                                (egaf-market-ui--refresh-hover-preview-overlay app)))
                   (egaf-ui-icon-button
                    'bell :id 'mkt-hprev-alert :size 21.0 :radius 4.0
                    :style st
                    :tooltip "设置到价或涨跌异动预警"
                    :on-click (lambda (_e)
                                (egaf-market-ui-close-hover-preview-card app t)
                                (egaf-market-ui-open-alerts app hsym)))
                   (egaf-ui-icon-button
                    (if in-wl 'star-filled 'plus) :id 'mkt-hprev-fav :size 21.0 :radius 4.0
                    :active in-wl
                    :active-color (if (egaf-style-get st :dark) "#fbbf24" "#d97706")
                    :style st
                    :tooltip (if in-wl "从自选移除" "加入自选列表")
                    :on-click (lambda (_e)
                                (egaf-market-ui-toggle-watchlist app hsym)
                                (egaf-market-ui--refresh-hover-preview-overlay app)))
                   (egaf-ui-icon-button
                    'more-horiz :id 'mkt-hprev-more :size 21.0 :radius 4.0
                    :style st
                    :tooltip "更多操作：移入分组 / AI 诊股 / F9 深度 / 投研笔记 / 模拟买入"
                    :on-click (lambda (ev)
                                (egaf-market-ui--cancel-hover-preview-close-timer)
                                (egaf-ui-popup-menu
                                 app ev
                                 (egaf-market-ui-stock-action-menu-items
                                  app hsym nm wl-row))))))
               ;; Row 2: In-Card Period Switcher (`分时/5日/日K/周K/月K') + `主图打开 ›'
               (egaf-hstack :width 'fill :gap 3.0 :align 'center
                 (cl-loop
                  for tf in '(("1d" . "分时")
                              ("5d" . "5日")
                              ("1D" . "日K")
                              ("1W" . "周K")
                              ("1M" . "月K"))
                  collect
                  (let ((pcode (car tf))
                        (plbl (cdr tf)))
                    (egaf-market-ui--chip
                     plbl :id (intern (format "mkt-hprev-tf-%s" pcode))
                     :st st :active (equal hper pcode) :filled-idle t
                     :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 9.8
                     :on-click (lambda (_e)
                                 (unless (equal (egaf-untracked
                                                 (egaf-get app :hover-preview-period))
                                                pcode)
                                   (egaf-batch
                                     (egaf-set app :hover-preview-period pcode)
                                     (egaf-set app :hover-preview-kline nil))
                                   (egaf-market-ui--refresh-hover-preview-overlay app)
                                   (egaf-market-ui--request-hover-preview-data
                                    app hsym pcode))))))
                 (egaf-spacer)
                 (egaf-market-ui--chip
                  "主图打开 ›" :id 'mkt-hprev-open :st st
                  :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 9.8
                  :on-click open-main))
               ;; Row 3: Interactive Mini Vector Chart (click opens in main chart)
               (egaf-box :id 'mkt-hprev-chart-box
                         :width 'fill :cursor 'hand
                         :on-click open-main
                 (egaf-market-ui--render-hover-mini-vector
                  st hkl hper up-col dn-col))))))))
      (egaf-market-ui--request-hover-preview-data app symbol per))))


(provide 'egaf-market-ui-modals)
;;; egaf-market-ui-modals.el ends here
