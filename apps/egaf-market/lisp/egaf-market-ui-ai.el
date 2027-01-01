;;; egaf-market-ui-ai.el --- Context-aware AI Research Copilot panel, NL screener bar & settings -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal UI module for `egaf-market':
;; - Right-side companion AI Research Copilot (inline inside `看盘' F5 dock as
;;   the 5th peer sub-tab `AI' with 1-click wide-reading toggle, and slide-over
;;   drawer across all workspaces & narrow viewports).
;; - Structured Markdown block renderer with collapsible reasoning trace,
;;   1-click price-level alert/hline anchors, symbol jump links, and multi-turn
;;   contextual follow-up bar.
;; - In-situ Natural Language Screener bar (`Text-to-Filter' + live table sync)
;;   and `设置 -> AI 投研引擎与模型配置' section.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egaf-market-api)
(require 'egaf-market-ui-core)

(declare-function egaf-market-ui-switch-tab "egaf-market-ui-modals" (app next-tab))
(declare-function egaf-market-export-dossier "egaf-market-emacs" (&optional symbol))

;;;; Public UI Actions & Mode Routing

(defun egaf-market-ui--default-ai-scope-for-tab (app)
  "Infer the natural AI analysis scope string from APP's active workspace."
  (pcase (egaf-untracked (egaf-get app :tab 'terminal))
    ('f9 (if (eq (egaf-untracked (egaf-get app :f9-mode)) 'pk) "pk" "stock"))
    ('screener "screener")
    ('options "options")
    ('review "review")
    ('paper "portfolio")
    (_ "stock")))

(defun egaf-market-ui--canvas-w (app)
  "Return current logical width of APP's canvas, defaulting to `1280.0'."
  (let* ((cv (and (egaf-live-p app) (egaf-canvas-of app)))
         (info (and cv (egfx-live-p cv) (egfx-canvas-info cv))))
    (float (or (plist-get info :width) 1280.0))))

(defun egaf-market-ui-ai-visible-p (app &optional _vw)
  "Return non-nil when the AI companion panel or drawer is currently visible."
  (let ((tab (egaf-untracked (egaf-get app :tab 'terminal))))
    (if (eq tab 'terminal)
        (and (egaf-untracked (egaf-get app :f5-dock-open t))
             (eq (egaf-untracked (egaf-get app :f5-sub)) 'ai))
      (egaf-untracked (egaf-get app :ai-drawer-open nil)))))

(defun egaf-market-ui-ai-select-scope (app sc)
  "Switch AI panel on APP to scope SC and recall its local SQLite cache."
  (when (egaf-live-p app)
    (let* ((sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
           (pmode (symbol-name (or (egaf-untracked (egaf-get app :paper-mode)) 'real)))
           (pdays (or (egaf-untracked (egaf-get app :pk-days)) 250))
           (psyms (or (egaf-untracked (egaf-get app :pk-symbols))
                      (list sym "hk00700")))
           (ound (or (egaf-untracked (egaf-get app :opt-underlying)) "510050"))
           (oexp (or (egaf-untracked (egaf-get app :opt-expiry)) ""))
           (ck (pcase sc
                 ("pk" (format "pk:%s:%d"
                               (mapconcat #'identity (sort (copy-sequence psyms) #'string<) ",")
                               pdays))
                 ("options" (format "options:%s:%s" ound (if (string-empty-p oexp) "near" oexp)))
                 ("review" (format "review:%s" (format-time-string "%Y-%m-%d")))
                 ("portfolio" (format "portfolio:%s" pmode))
                 (_ (format "stock:%s" sym))))
           (hit (egaf-market-api--read-local-ai ck)))
      (egaf-set app :ai-scope sc)
      (if hit
          (egaf-market-api--apply-cached-ai app hit)
        (egaf-batch
          (egaf-set app :ai-mode "standard")
          (egaf-set app :ai-title "")
          (egaf-set app :ai-summary-line "")
          (egaf-set app :ai-reasoning "")
          (egaf-set app :ai-content "")
          (egaf-set app :ai-ref-price nil)
          (egaf-set app :ai-actions nil)
          (egaf-set app :ai-error nil)
          (egaf-set app :ai-turns nil))))))

(defun egaf-market-ui-open-ai (app &optional scope auto-run force)
  "Reveal AI companion panel/drawer on APP and optionally run SCOPE analysis."
  (when (egaf-live-p app)
    (let* ((tab (egaf-untracked (egaf-get app :tab 'terminal)))
           (eff-scope (or scope (egaf-market-ui--default-ai-scope-for-tab app))))
      (if (eq tab 'terminal)
          (egaf-batch
            (egaf-set app :f5-dock-open t)
            (egaf-set app :f5-sub 'ai)
            (egaf-set app :narrow-bottom-tab 'f5)
            (egaf-set app :ai-drawer-open nil))
        (egaf-set app :ai-drawer-open t))
      (when (and (not auto-run)
                 (not (egaf-untracked (egaf-get app :ai-streaming)))
                 (not (equal eff-scope (egaf-untracked (egaf-get app :ai-scope)))))
        (egaf-market-ui-ai-select-scope app eff-scope))
      (when (null (egaf-untracked (egaf-get app :ai-status)))
        (egaf-market-api-ai-refresh-status app))
      (when (and auto-run (not (equal eff-scope "screener")))
        (egaf-market-api-ai-analyze app :scope eff-scope :force force)))))

(defun egaf-market-ui-toggle-ai (app)
  "Toggle AI Research Copilot panel (inline on `看盘', drawer elsewhere)."
  (when (egaf-live-p app)
    (let ((tab (egaf-untracked (egaf-get app :tab 'terminal))))
      (if (eq tab 'terminal)
          (if (and (egaf-untracked (egaf-get app :f5-dock-open t))
                   (eq (egaf-untracked (egaf-get app :f5-sub)) 'ai))
              (egaf-set app :f5-sub 'orderbook)
            (egaf-market-ui-open-ai app "stock" nil))
        (if (egaf-untracked (egaf-get app :ai-drawer-open nil))
            (egaf-set app :ai-drawer-open nil)
          (egaf-market-ui-open-ai app nil nil))))))

(defun egaf-market-ui-prompt-ai-key (app &optional provider-id)
  "Prompt securely via `read-passwd' for PROVIDER-ID API Key (`0600' `ai.json')."
  (when (egaf-live-p app)
    (let* ((prov (or provider-id (egaf-untracked (egaf-get app :ai-provider)) "deepseek"))
           (ent (assoc prov egaf-market-api-ai-providers))
           (lbl (or (plist-get (cdr ent) :label) prov))
           (env-v (or (plist-get (cdr ent) :env) "OPENAI_API_KEY"))
           (key (read-passwd
                 (format "%s API Key (留空回车则清除本地保存密钥，改用环境变量 %s): "
                         lbl env-v))))
      (if (string-empty-p (string-trim key))
          (egaf-market-api-ai-save-key app prov "" t)
        (egaf-market-api-ai-save-key app prov (string-trim key) nil)))))

;;;; Structured Markdown Block Renderer (Calm Financial Typography)

(defun egaf-market-ui-open-ai-settings (app)
  "Switch APP to `设置' tab and scroll directly to `AI 投研引擎与模型配置'."
  (when (egaf-live-p app)
    (egaf-set app :ai-drawer-open nil)
    (egaf-market-ui-switch-tab app 'settings)
    (egaf-market-api-db-stats app)
    (egaf-market-api-data-sync-status app)
    (egaf-market-api-ai-refresh-status app)
    (egaf-refresh app)
    (ignore-errors (egaf-scroll-into-view app 'mkt-settings-scroll 'mkt-sec-ai 16.0 nil))))

(defun egaf-market-ui-ai--clean-inline (text)
  "Strip raw Markdown bold/code markers from single line TEXT for crisp rendering."
  (let ((s (or text "")))
    (setq s (replace-regexp-in-string "\\*\\*\\([^*]+\\)\\*\\*" "\\1" s))
    (setq s (replace-regexp-in-string "`\\([^`]+\\)`" "\\1" s))
    (setq s (replace-regexp-in-string "[ \t]+\\([，。；：！？、]\\)" "\\1" s))
    (string-trim-right s)))

(defun egaf-market-ui-ai--render-markdown-blocks (text st)
  "Parse structured research Markdown TEXT into calm, legible EGAF nodes."
  (let* ((lines (split-string (or text "") "\n"))
         (txt-col (egaf-style-get st :text))
         (sec-col (egaf-style-get st :text-secondary))
         (acc-col (egaf-color-legible (egaf-style-get st :accent)
                                      (egaf-style-get st :surface) 4.5))
         (nodes nil)
         (idx 0))
    (dolist (raw lines)
      (let ((ln (string-trim raw)))
        (unless (string-empty-p ln)
          (cl-incf idx)
          (cond
           ;; Horizontal divider `---' or `***' or `___'
           ((string-match "\\`[-*_]\\{3,\\}\\'" (replace-regexp-in-string "[ \t]+" "" ln))
            (push (egaf-box :key (format "md-hr-%d" idx)
                            :width 'fill :padding '(4 0 4 0)
                    (egaf-box :width 'fill :height 1.0
                              :bg (egaf-style-get st :border-subtle)))
                  nodes))
           ;; Bracketed institutional heading `【核心定调】' or Markdown `## ...'
           ((or (string-match "\\`#+[ \t]+\\(.+\\)\\'" ln)
                (string-match "\\`\\(【[^】]+】.*\\)\\'" ln))
            (let ((hdr (egaf-market-ui-ai--clean-inline (match-string 1 ln))))
              (push (egaf-box :key (format "md-h-%d" idx)
                              :width 'fill
                              :padding (if (= idx 1) '(0 0 2 0) '(6 0 2 0))
                      (egaf-text hdr :size 11.5 :weight 'bold
                                 :color txt-col :wrap t))
                    nodes)))
           ;; Bullet item `- ...' or `* ...' or `• ...'
           ((string-match "\\`[-*•][ \t]+\\(.+\\)\\'" ln)
            (let ((body (egaf-market-ui-ai--clean-inline (match-string 1 ln))))
              (push (egaf-hstack :key (format "md-b-%d" idx)
                                 :width 'fill :gap 5.0 :align 'start
                      (egaf-text "·" :size 11.5 :weight 'bold
                                 :color acc-col :flex-shrink 0.0 :ellipsis nil)
                      (egaf-text body :flex 1.0 :size 11.0
                                 :color sec-col :wrap t))
                    nodes)))
           ;; Numbered item `1. ...'
           ((string-match "\\`\\([0-9]+\\.\\)[ \t]+\\(.+\\)\\'" ln)
            (let ((num (match-string 1 ln))
                  (body (egaf-market-ui-ai--clean-inline (match-string 2 ln))))
              (push (egaf-hstack :key (format "md-n-%d" idx)
                                 :width 'fill :gap 5.0 :align 'start
                      (egaf-text num :size 10.5 :font (egaf-market-ui--num-font st)
                                 :weight 'bold :color acc-col
                                 :flex-shrink 0.0 :ellipsis nil)
                      (egaf-text body :flex 1.0 :size 11.0
                                 :color sec-col :wrap t))
                    nodes)))
           ;; Standard prose paragraph
           (t
            (push (egaf-text (egaf-market-ui-ai--clean-inline ln)
                             :key (format "md-p-%d" idx)
                             :width 'fill :size 11.0
                             :color sec-col :wrap t)
                  nodes))))))
    (nreverse nodes)))

;;;; Quick Follow-Up Suggestions by Scope

(defun egaf-market-ui-ai--quick-prompts (scope)
  "Return 3 concise follow-up prompt pills tailored to SCOPE."
  (pcase scope
    ("pk"           '("谁估值性价比最高" "谁成长确定性更强" "回撤与波动风控对比"))
    ("screener"     '("挑前2只展开对比" "哪只资金合力最强" "排查潜在估值陷阱"))
    ("options"      '("买正股还是买认购划算" "构建低损耗牛市价差" "卖方备兑安全行权价"))
    ("announcement" '("有无隐性利空或摊薄" "市场提前反应了吗" "后续关键跟踪节点"))
    ("alert"        '("真突破还是诱多假摔" "板块龙头联动强弱" "破哪根线无条件离场"))
    ("review"       '("主线板块能持续吗" "明日情绪观察锚点" "高低切轮动方向"))
    ("portfolio"    '("如何纠正赚小亏大" "弱势股去留优先级" "单一行业集中度风控"))
    (_              '("筹码支撑阻力在哪" "对比同业估值贵吗" "按1%风控该怎么挂单"))))

(defun egaf-market-ui-ai--live-trade-plan (app sym cur-px levels base-plan)
  "Compute or refresh deterministic R:R & lot-rounded position sizing live."
  (when (and (stringp sym)
             (not (string-match-p "\\`\\(sh000\\|sz399\\|bj899\\|yh_\\^\\)" sym))
             (or (consp levels) (consp base-plan)))
    (let* ((px (float (or (and (numberp cur-px) (> cur-px 0) cur-px)
                          (plist-get base-plan :entry_price)
                          0.0)))
           (risk-pct (float (or (egaf-get app :ai-risk-pct) 1.0)))
           (rh (egaf-untracked (egaf-get app :real-holdings)))
           (pf (egaf-untracked (egaf-get app :portfolio)))
           (eq-cny (float (cond
                           ((and (numberp (plist-get rh :total_value_cny))
                                 (>= (plist-get rh :total_value_cny) 20000))
                            (plist-get rh :total_value_cny))
                           ((and (numberp (plist-get pf :equity))
                                 (>= (plist-get pf :equity) 20000))
                            (plist-get pf :equity))
                           ((numberp (plist-get base-plan :equity_cny))
                            (plist-get base-plan :equity_cny))
                           (t 200000.0))))
           (fx (cond ((string-prefix-p "yh_" sym) 7.18)
                     ((string-prefix-p "hk" sym) 0.92)
                     (t 1.0)))
           (lot (cond ((string-match-p "\\`sh688" sym) 1)
                      ((string-match-p "\\`\\(sh\\|sz\\|bj\\)[0-9]\\{6\\}\\'" sym) 100)
                      ((string-match-p "\\`hk[0-9]\\{5\\}\\'" sym) 100)
                      (t 1)))
           (min-q (if (string-match-p "\\`sh688" sym) 200 lot))
           (fee-rate (cond ((string-prefix-p "hk" sym) 0.0016)
                           ((string-prefix-p "yh_" sym) 0.0004)
                           (t 0.00102))))
      (when (> px 0.0)
        (let* ((lowers (sort (cl-copy-list
                              (cl-remove-if-not
                               (lambda (l)
                                 (and (numberp (plist-get l :price))
                                      (< (plist-get l :price) (* px 0.997))))
                               levels))
                             (lambda (a b) (> (plist-get a :price) (plist-get b :price)))))
               (uppers (sort (cl-copy-list
                              (cl-remove-if-not
                               (lambda (l)
                                 (and (numberp (plist-get l :price))
                                      (> (plist-get l :price) (* px 1.003))))
                               levels))
                             (lambda (a b) (< (plist-get a :price) (plist-get b :price)))))
               (sup-lv (or (cl-find "支撑" lowers :key (lambda (x) (plist-get x :tag)) :test #'equal)
                           (car lowers)))
               (def-lv (or (cl-find "防守" lowers :key (lambda (x) (plist-get x :tag)) :test #'equal)
                           (cadr lowers)
                           sup-lv))
               (tgt-lv (or (cl-find "目标" uppers :key (lambda (x) (plist-get x :tag)) :test #'equal)
                           (car uppers)))
               (cur-stop (float (or (plist-get def-lv :price)
                                    (plist-get base-plan :stop_price)
                                    (* px 0.955))))
               (cur-tgt (float (or (plist-get tgt-lv :price)
                                   (plist-get base-plan :target_price)
                                   (* px 1.08))))
               (cur-risk (max 1e-4 (+ (- px cur-stop) (* px fee-rate))))
               (cur-gain (max 0.0 (- (- cur-tgt px) (* px fee-rate))))
               (cur-rr (/ cur-gain cur-risk))
               (pb-px (and sup-lv (< (plist-get sup-lv :price) (* px 0.992))
                           (float (plist-get sup-lv :price))))
               (pb-stop (when pb-px
                          (if (and def-lv (< (plist-get def-lv :price) (* pb-px 0.992)))
                              (float (plist-get def-lv :price))
                            (* pb-px 0.968))))
               (pb-rr (when (and pb-px pb-stop (> cur-tgt pb-px))
                        (/ (max 0.0 (- (- cur-tgt pb-px) (* pb-px fee-rate)))
                           (max 1e-4 (+ (- pb-px pb-stop) (* pb-px fee-rate))))))
               (use-pb (and (< cur-rr 1.45) pb-rr (> pb-rr (+ cur-rr 0.35))))
               (eff-entry (if use-pb pb-px px))
               (eff-stop (if use-pb pb-stop cur-stop))
               (eff-rr (if use-pb pb-rr cur-rr))
               (budget-cny (* eq-cny (/ risk-pct 100.0)))
               (ps-risk-cny (* (max 1e-4 (+ (- eff-entry eff-stop) (* eff-entry fee-rate))) fx))
               (raw-q (min (floor (/ budget-cny ps-risk-cny))
                           (floor (/ (* eq-cny 0.30) (* eff-entry fx)))))
               (qty (cond ((>= raw-q min-q)
                           (if (> lot 1) (* (floor (/ raw-q lot)) lot) raw-q))
                          ((<= (* ps-risk-cny min-q) (* budget-cny 1.6)) min-q)
                          (t 0)))
               (max-loss (round (* qty ps-risk-cny)))
               (verdict (cond ((>= cur-rr 1.8) "favorable")
                              ((>= cur-rr 1.25) "neutral")
                              (t "poor")))
               (vtxt (cond
                      ((>= cur-rr 1.8)
                       (format "现价扣费净赔率 %.2f:1 达标" cur-rr))
                      ((>= cur-rr 1.25)
                       (format "现价净赔率 %.2f:1 中性，回踩买点更稳" cur-rr))
                      (use-pb
                       (format "现价净赔率 %.2f:1 偏低，宜挂回踩 %g 计划 (赔率 %.2f:1)"
                               cur-rr pb-px pb-rr))
                      (t
                       (format "现价净赔率仅 %.2f:1 (<1.25)，不宜追高" cur-rr)))))
          (list :symbol sym
                :entry_mode (if use-pb "pullback" "current")
                :entry_price (string-to-number (format "%.2f" eff-entry))
                :stop_price (string-to-number (format "%.2f" eff-stop))
                :target_price (string-to-number (format "%.2f" cur-tgt))
                :net_rr (string-to-number (format "%.2f" eff-rr))
                :current_rr (string-to-number (format "%.2f" cur-rr))
                :suggested_qty (max min-q qty)
                :risk_pct risk-pct
                :max_loss_cny max-loss
                :verdict verdict
                :verdict_text vtxt))))))

;;;; Companion AI Research Panel (`egaf-defcomponent' Isolated from 60Hz Chart)

(egaf-defcomponent egaf-market-ai-panel (&key in-drawer symbol)
  "Data-grounded streaming AI Research Copilot panel."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (sym (or symbol (egaf-get app :selected-symbol) "sh601899"))
         (lq (egaf-get app :live-quote))
         (kl (egaf-get app :kline))
         (kl-q (and (equal (plist-get kl :symbol) sym) (plist-get kl :quote)))
         (wl-q (cl-find sym
                        (append (egaf-get app :watchlist)
                                (egaf-get app :benchmarks)
                                (egaf-get app :pinned-quotes))
                        :test #'equal
                        :key (lambda (r) (plist-get r :symbol))))
         (q (or (and (equal (plist-get lq :symbol) sym) lq)
                kl-q
                wl-q))
         (br-raw (egaf-get app :stock-brief))
         (br (and (equal (plist-get br-raw :symbol) sym) br-raw))
         (sym-name (or (plist-get q :name)
                       (and (equal (plist-get kl :symbol) sym) (plist-get kl :name))
                       (plist-get br :name)
                       (egaf-market-api-lookup-symbol-name sym)
                       sym))
         (cur-px (plist-get q :last))
         (cur-pct (plist-get q :change_pct))
         (cur-dec (plist-get q :decimals))
         (cur-ind (let ((raw-ind (or (plist-get (car (plist-get br :industry_boards)) :name)
                                     (plist-get q :industry)
                                     "")))
                    (and (stringp raw-ind)
                         (not (string-empty-p raw-ind))
                         (not (member raw-ind '("—" "-" "CN" "HK" "US" "ETF")))
                         raw-ind)))
         (cur-turn (or (plist-get q :turnover_pct) (plist-get br :turnover_pct)))
         (cur-pe (or (plist-get q :pe_dyn) (plist-get q :pe_ttm) (plist-get q :pe)))
         (cur-mcap (or (plist-get q :mcap_yi)
                       (and (numberp (plist-get q :total_cap))
                            (> (plist-get q :total_cap) 0)
                            (/ (float (plist-get q :total_cap)) 1e8))))
         (scope (or (egaf-get app :ai-scope) "stock"))
         (ai-sym-key (egaf-get app :ai-symbols-key))
         (body-match-p (or (not (equal scope "stock"))
                           (equal ai-sym-key sym)))
         (ai-mode (if body-match-p (or (egaf-get app :ai-mode) "standard") "standard"))
         (streaming (and body-match-p (egaf-get app :ai-streaming nil)))
         (title (if body-match-p (or (egaf-get app :ai-title) "") ""))
         (sum-line (if body-match-p (or (egaf-get app :ai-summary-line) "") ""))
         (model (or (and body-match-p (egaf-get app :ai-model))
                    (egaf-get app :ai-deep-model)
                    "deepseek-reasoner"))
         (reasoning (if body-match-p (or (egaf-get app :ai-reasoning) "") ""))
         (r-open (and body-match-p (egaf-get app :ai-reasoning-open nil)))
         (content (if body-match-p (or (egaf-get app :ai-content) "") ""))
         (err (and body-match-p (egaf-get app :ai-error)))
         (actions (and body-match-p (egaf-get app :ai-actions)))
         (levels (plist-get actions :levels))
         (trade-plan (when (and body-match-p (equal scope "stock"))
                       (egaf-market-ui-ai--live-trade-plan
                        app sym cur-px levels (plist-get actions :trade_plan))))
         (drift-info (when (and body-match-p
                                (egaf-get app :ai-from-cache nil)
                                (equal scope "stock")
                                (not streaming))
                       (egaf-market-api-ai-cache-drift-status app cur-px)))
         (ref-syms (plist-get actions :symbols))
         (turns (and body-match-p (egaf-get app :ai-turns)))
         (elapsed (and body-match-p (egaf-get app :ai-elapsed-ms)))
         (upd-at (and body-match-p (egaf-get app :ai-updated-at)))
         (from-cache (and body-match-p (egaf-get app :ai-from-cache nil)))
         (wide-p (egaf-get app :ai-wide nil))
         (ai-st (egaf-get app :ai-status))
         (cfg-ok (if ai-st (plist-get ai-st :configured) t))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (has-body (or (not (string-empty-p content))
                       (not (string-empty-p reasoning))
                       streaming
                       err)))
    (egaf-vstack :key (if in-drawer 'ai-drawer-panel 'ai-dock-panel)
                 :width 'fill :height 'fill :flex 1.0 :overflow 'hidden
                 :bg (egaf-style-get st :surface)
      ;; 1. Scene Switcher + Action Toolbar (30dp clean peer sub-header)
      (egaf-hstack :id (if in-drawer 'mkt-ai-dhdr 'mkt-ai-hdr)
                   :width 'fill :min-height 30.0 :padding '(3 8)
                   :gap 3.0 :wrap t :align 'center :justify 'between
                   :bg (egaf-style-get st :bg-subtle)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (egaf-hstack :gap 2.0 :align 'center
          (mapcar
           (lambda (pair)
             (let ((sc (car pair))
                   (lbl (cdr pair)))
               (egaf-market-ui--chip
                lbl
                :key (format "aisc-%s" sc)
                :id (intern (format "%s-%s"
                                    (if in-drawer "mkt-ai-dsc" "mkt-ai-sc")
                                    sc))
                :st st :active (equal scope sc)
                :height 20.0 :pad-x 6.0 :radius 3.5 :font-size 10.0
                :on-click
                (lambda (_e)
                  (egaf-market-ui-ai-select-scope app sc)))))
           '(("stock"     . "诊股")
             ("pk"        . "对比")
             ("options"   . "期权")
             ("review"    . "复盘")
             ("portfolio" . "持仓"))))
        (egaf-hstack :gap 3.5 :align 'center
          (if streaming
              (egaf-market-ui--chip
               "■ 停止" :id (if in-drawer 'mkt-ai-dstop 'mkt-ai-stop)
               :st st :filled-idle t
               :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 10.0
               :on-click (lambda (_e) (egaf-market-api-ai-cancel app)))
            (list
             (when (equal scope "stock")
               (egaf-market-ui--chip
                "挑刺"
                :id (if in-drawer 'mkt-ai-ddevil 'mkt-ai-devil)
                :st st :active (equal ai-mode "devil")
                :height 20.0 :pad-x 5.5 :radius 3.5 :font-size 9.5
                :tooltip "反方挑刺（魔鬼代言人）：强制站在空头与风控视角审视买入逻辑最脆弱的死穴"
                :on-click (lambda (_e)
                            (egaf-market-api-ai-analyze
                             app :scope "stock" :mode "devil" :tier "deep" :force t))))
             (egaf-market-ui--chip
              (if has-body "↻ 重研" "深度研判")
              :id (if in-drawer 'mkt-ai-drun 'mkt-ai-run)
              :st st :active (and (not has-body) (not (equal ai-mode "devil")))
              :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 10.0
              :tooltip "基于最新实时盘口、5策略回测胜率、筹码与 F9 同业估值执行深度研判"
              :on-click (lambda (_e)
                          (egaf-market-api-ai-analyze
                           app :scope scope :mode "standard" :tier "deep" :force t)))
             (unless (or in-drawer (< (egaf-market-ui--canvas-w app) 1020.0))
               (egaf-market-ui--chip
                (if wide-p "收窄" "拓宽")
                :id 'mkt-ai-wide-btn :st st :active wide-p
                :height 20.0 :pad-x 5.5 :radius 3.5 :font-size 9.5
                :tooltip "切换右侧 AI 研判栏宽屏深度阅读宽度 (360dp / 272dp)"
                :on-click (lambda (_e)
                            (egaf-update app :ai-wide #'not)
                            (egaf-market-api-save-settings-async app))))))))

      ;; 1b. Live Target Stock Telemetry Strip (updates in 0ms on every stock switch!)
      (when (equal scope "stock")
        (let ((dcol (egaf-market-ui--delta-color app st cur-pct)))
          (egaf-vstack :id (if in-drawer 'mkt-ai-dsym-strip 'mkt-ai-sym-strip)
                       :width 'fill :padding '(6 10) :gap 2.5
                       :bg (egaf-style-get st :surface)
                       :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
            (egaf-hstack :width 'fill :justify 'between :align 'baseline :gap 6.0
              (egaf-hstack :gap 5.0 :align 'baseline :flex 1.0 :overflow 'hidden
                (egaf-text sym-name
                           :id (if in-drawer 'mkt-ai-dsym-name 'mkt-ai-sym-name)
                           :size 12.2 :weight 'bold
                           :color (egaf-style-get st :text) :ellipsis t)
                (egaf-text (egaf-market-ui--short-code sym)
                           :size 10.0 :font nfont
                           :color (egaf-style-get st :text-muted) :flex-shrink 0.0))
              (when (numberp cur-px)
                (egaf-hstack :gap 5.0 :align 'baseline :flex-shrink 0.0
                  (egaf-text (egaf-market-ui--fmt-price cur-px cur-dec)
                             :size 12.0 :font nfont :weight 'bold :color dcol)
                  (when (numberp cur-pct)
                    (egaf-text (egaf-market-ui--fmt-pct cur-pct)
                               :size 10.8 :font nfont :weight 'bold :color dcol)))))
            (let ((meta-parts
                   (delq nil
                         (list cur-ind
                               (when (and (numberp cur-turn) (> cur-turn 0))
                                 (format "换手 %.2f%%" cur-turn))
                               (when (and (numberp cur-pe) (> cur-pe 0))
                                 (format "PE %.1f" cur-pe))
                               (when (and (numberp cur-mcap) (> cur-mcap 0))
                                 (if (>= cur-mcap 10000.0)
                                     (format "市值 %.2f万亿" (/ cur-mcap 10000.0))
                                   (format "市值 %d亿" (round cur-mcap))))))))
              (when meta-parts
                (egaf-text (mapconcat #'identity meta-parts " · ")
                           :size 9.8 :font nfont
                           :color (egaf-style-get st :text-muted) :ellipsis t))))))

      ;; 2. Scrollable Research Report Body
      (egaf-scroll
       :key (format "%s-%s-%s" (if in-drawer "ai-dscroll" "ai-scroll") scope sym)
       :id (if in-drawer 'mkt-ai-dscroll 'mkt-ai-scroll)
       :scroll-id (if in-drawer 'mkt-ai-dscroll 'mkt-ai-scroll)
       :width 'fill :flex 1.0 :padding '(8 10) :show-scrollbar t
       (if (not has-body)
           ;; Clean Contextual Empty State with One-Tap Starters
           (egaf-vstack :width 'fill :gap 10.0 :padding '(6 2)
             (unless cfg-ok
               (egaf-vstack :width 'fill :padding '(8 10) :gap 6.0 :radius 4.0
                            :bg (egaf-style-get st :bg-subtle)
                            :border (list 1.0 (egaf-style-get st :border))
                 (egaf-text "尚未检测到当前渠道的 API Key"
                            :size 11.0 :weight 'bold
                            :color (egaf-color-legible (egaf-style-get st :warning)
                                                       (egaf-style-get st :bg-subtle)
                                                       4.5))
                 (egaf-text "支持一键填入 0600 权限本地密钥、读取环境变量，或在设置页切换为本地 DGX / Ollama 免密直连。"
                            :size 10.5 :color (egaf-style-get st :text-muted) :wrap t)
                 (egaf-hstack :gap 6.0 :align 'center
                   (egaf-ui-button "配置 API Key…" :id 'mkt-ai-empty-key
                                   :variant 'primary :size 'xs
                                   :on-click (lambda (_e) (egaf-market-ui-prompt-ai-key app)))
                   (egaf-ui-button "AI 引擎设置" :id 'mkt-ai-empty-set
                                   :variant 'secondary :size 'xs
                                   :on-click (lambda (_e)
                                               (egaf-market-ui-open-ai-settings app))))))
             (egaf-vstack :width 'fill :gap 4.0
               (egaf-text
                (pcase scope
                  ("pk" "多股 12 维基本面与回撤横向比武")
                  ("options" "期权隐波溢价 (IV vs HV20)、Max Pain 与策略组合顾问")
                  ("review" "全市场 11 档涨跌广度与连板主线复盘")
                  ("portfolio" "实盘行业集中度、夏普回撤与交割单行为偏差体检")
                  (_ (format "%s (%s) 实证回测 + 筹码 + 同业估值深度诊股"
                             sym-name (egaf-market-ui--short-code sym))))
                :size 12.0 :weight 'bold :color (egaf-style-get st :text) :wrap t)
               (egaf-text
                "自动注入五档资金、近 1 年 5 策略真实回测胜率、CYQ 筹码峰与 F9 同业可比估值，输出扣费净赔率与风控手数。"
                :size 10.5 :color (egaf-style-get st :text-muted) :wrap t))
             (egaf-hstack :gap 6.0 :wrap t :align 'center
               (egaf-ui-button
                (pcase scope
                  ("pk" "开始多股横向裁决")
                  ("options" "开始期权策略研判")
                  ("review" "生成今日主线复盘")
                  ("portfolio" "开始组合与行为体检")
                  (_ "深度综合诊股"))
                :id (if in-drawer 'mkt-ai-dstart-deep 'mkt-ai-start-deep)
                :variant 'primary :size 'xs
                :on-click (lambda (_e)
                            (egaf-market-api-ai-analyze app :scope scope :mode "standard" :tier "deep" :force t)))
               (when (equal scope "stock")
                 (egaf-ui-button
                  "反方挑刺排雷"
                  :id (if in-drawer 'mkt-ai-dstart-devil 'mkt-ai-start-devil)
                  :variant 'secondary :size 'xs
                  :on-click (lambda (_e)
                              (egaf-market-api-ai-analyze app :scope "stock" :mode "devil" :tier "deep" :force t))))
               (egaf-ui-button
                "极速速评"
                :id (if in-drawer 'mkt-ai-dstart-fast 'mkt-ai-start-fast)
                :variant 'ghost :size 'xs
                :on-click (lambda (_e)
                            (egaf-market-api-ai-analyze app :scope scope :mode "standard" :tier "fast" :force t))))
             (egaf-vstack :width 'fill :gap 5.0 :padding '(4 0 0 0)
               (egaf-text "快捷定向提问" :size 10.0 :color (egaf-style-get st :text-subtle))
               (mapcar
                (lambda (qp)
                  (egaf-box :width 'fill :padding '(6 8) :radius 4.0 :cursor 'hand
                            :bg (egaf-style-get st :bg-subtle)
                            :hover (list :bg (egaf-style-get st :surface-hover))
                            :on-click (lambda (_e)
                                        (egaf-market-api-ai-analyze
                                         app :scope scope :tier "fast" :prompt qp :force t))
                    (egaf-text (format "› %s" qp) :size 10.5
                               :color (egaf-style-get st :text-secondary) :ellipsis t)))
                (egaf-market-ui-ai--quick-prompts scope))))

         ;; Active / Completed Streaming Report View
         (egaf-vstack :width 'fill :gap 8.0
           ;; Report Header + Read-Only Telemetry Meta (no button boxes on read-only status!)
           (egaf-vstack :width 'fill :gap 3.0
                        :padding '(0 0 6 0)
                        :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
             (when (not (string-empty-p title))
               (egaf-text title :size 12.0 :weight 'bold
                          :color (egaf-style-get st :text) :wrap t))
             (when (not (string-empty-p sum-line))
               (egaf-text sum-line :size 10.0 :font nfont
                          :color (egaf-style-get st :text-secondary) :wrap t))
             (egaf-hstack :gap 6.0 :wrap t :align 'center
               (egaf-text model :size 9.5 :font nfont
                          :color (egaf-style-get st :text-muted))
               (when (numberp elapsed)
                 (list
                  (egaf-market-ui--meta-sep st 9.5)
                  (egaf-text (if streaming
                                 (format "流式生成中 %.1fs…" (/ (float elapsed) 1000.0))
                               (format "耗时 %.1fs" (/ (float elapsed) 1000.0)))
                             :size 9.5 :font nfont
                             :color (if streaming
                                        (egaf-style-get st :accent)
                                      (egaf-style-get st :text-muted)))))
               (when (and upd-at (not streaming))
                 (list
                  (egaf-market-ui--meta-sep st 9.5)
                  (egaf-text (if from-cache (format "本地缓存 · %s" upd-at) upd-at)
                             :size 9.5 :font nfont
                             :color (egaf-style-get st :text-subtle)))))
             (when drift-info
               (let* ((sev (plist-get drift-info :severity))
                      (dcol (pcase sev
                              ('danger (egaf-style-get st :danger))
                              ('warning (egaf-style-get st :warning))
                              ('accent (egaf-style-get st :accent))
                              (_ (egaf-style-get st :text-subtle)))))
                 (egaf-hstack :width 'fill :gap 6.0 :wrap t :align 'center :padding '(2 0 0 0)
                   (egaf-text (plist-get drift-info :text)
                              :size 9.8 :font nfont
                              :weight (if (plist-get drift-info :breached) 'bold 'normal)
                              :color dcol :wrap t)
                   (when (plist-get drift-info :breached)
                     (egaf-market-ui--chip
                      "复盘重研"
                      :id (if in-drawer 'mkt-ai-ddrift-rerun 'mkt-ai-drift-rerun)
                      :st st :active t :height 18.0 :pad-x 5.5 :radius 3.0 :font-size 9.0
                      :on-click (lambda (_e)
                                  (egaf-market-api-ai-analyze
                                   app :scope "stock" :mode "standard" :tier "deep" :force t))))))))

           ;; Error Banner (if request failed)
           (when (and err (not (string-empty-p err)))
             (egaf-vstack :width 'fill :padding '(8 10) :gap 6.0 :radius 4.0
                          :bg (egaf-style-get st :bg-subtle)
                          :border (list 1.0 (egaf-style-get st :danger))
               (egaf-text err :size 10.5 :color (egaf-style-get st :danger) :wrap t)
               (egaf-hstack :gap 6.0 :align 'center
                 (egaf-ui-button "配置密钥…" :variant 'secondary :size 'xs
                                 :on-click (lambda (_e) (egaf-market-ui-prompt-ai-key app)))
                 (egaf-ui-button "打开 AI 设置" :variant 'ghost :size 'xs
                                 :on-click (lambda (_e)
                                             (egaf-market-ui-open-ai-settings app))))))

           ;; Collapsible Reasoning Trace (`deepseek-reasoner' / `R1')
           (when (not (string-empty-p reasoning))
             (let ((show-r (or r-open (and streaming (string-empty-p content)))))
               (egaf-vstack :width 'fill :padding '(5 8) :gap 4.0 :radius 4.0
                            :bg (egaf-style-get st :bg-subtle)
                 (egaf-hstack :id (if in-drawer 'mkt-ai-dthink-toggle 'mkt-ai-think-toggle)
                              :width 'fill :justify 'between :align 'center :cursor 'hand
                              :on-click (lambda (_e) (egaf-update app :ai-reasoning-open #'not))
                   (egaf-text (format "%s 深度推理过程 (%d 字)"
                                      (if show-r "▾" "▸") (length reasoning))
                              :size 10.0 :weight 'medium
                              :color (egaf-style-get st :text-muted))
                   (egaf-text (if show-r "收起" "展开")
                              :size 9.5 :color (egaf-style-get st :text-subtle)))
                 (when show-r
                   (egaf-text (if (and streaming (not r-open) (> (length reasoning) 280))
                                  (concat "…" (substring reasoning (- (length reasoning) 280)))
                                reasoning)
                              :width 'fill :size 10.0
                              :color (egaf-style-get st :text-muted) :wrap t)))))

           ;; Main Structured Markdown Analysis Blocks
           (when (not (string-empty-p content))
             (egaf-vstack :key 'ai-md-body :width 'fill :gap 4.5
               (egaf-market-ui-ai--render-markdown-blocks content st)))

           ;; Actionable Key Price Levels + Deterministic R:R & Position Sizing -> `+预警' / `画线' / `+转计划单'
           (when (and (or (consp levels) trade-plan) (not streaming))
             (egaf-vstack :width 'fill :padding '(7 8) :gap 6.0 :radius 4.0
                          :bg (egaf-style-get st :bg-subtle)
               (when (consp levels)
                 (egaf-vstack :width 'fill :gap 4.5
                   (egaf-text "识别关键价位 · 一键联动图表与预警"
                              :size 9.5 :color (egaf-style-get st :text-subtle))
                   (mapcar
                    (lambda (lv)
                      (let* ((tag (or (plist-get lv :tag) "关键位"))
                             (ptxt (or (plist-get lv :price_text)
                                       (format "%g" (or (plist-get lv :price) 0))))
                             (upper-p (equal (plist-get lv :alert_kind) "price_above"))
                             (lcol (if upper-p up-col dn-col)))
                        (egaf-hstack :width 'fill :justify 'between :align 'center :gap 6.0
                          (egaf-hstack :gap 5.0 :align 'center
                            (egaf-text tag :size 10.0 :weight 'medium :color lcol)
                            (egaf-text ptxt :size 11.0 :font nfont :weight 'bold :color lcol))
                          (egaf-hstack :gap 4.0 :align 'center
                            (egaf-market-ui--chip
                             "+预警" :st st :filled-idle t
                             :height 19.0 :pad-x 6.0 :radius 3.0 :font-size 9.5
                             :tooltip "将该价位添加至实时到价预警监控"
                             :on-click (lambda (_e) (egaf-market-api-ai-level-alert app lv)))
                            (egaf-market-ui--chip
                             "画线" :st st :filled-idle t
                             :height 19.0 :pad-x 6.0 :radius 3.0 :font-size 9.5
                             :tooltip "在当前 K 线图上标出该水平参考线"
                             :on-click (lambda (_e) (egaf-market-api-ai-level-hline app lv)))))))
                    levels)))
               (when trade-plan
                 (let* ((verd (plist-get trade-plan :verdict))
                        (vcol (cond
                               ((equal verd "favorable")
                                (egaf-color-legible (egaf-style-get st :success)
                                                    (egaf-style-get st :bg-subtle) 4.2))
                               ((equal verd "poor") (egaf-style-get st :warning))
                               (t (egaf-style-get st :text-secondary))))
                        (epx (plist-get trade-plan :entry_price))
                        (spx (plist-get trade-plan :stop_price))
                        (tpx (plist-get trade-plan :target_price))
                        (qty (or (plist-get trade-plan :suggested_qty) 0))
                        (rpct (or (plist-get trade-plan :risk_pct) 1.0))
                        (mloss (or (plist-get trade-plan :max_loss_cny) 0)))
                   (egaf-vstack :width 'fill :gap 4.0
                                :padding (if (consp levels) '(5 0 0 0) '(0 0 0 0))
                                :border-top (when (consp levels)
                                              (list 1.0 (egaf-style-get st :border-subtle)))
                     (egaf-hstack :width 'fill :justify 'between :align 'center :gap 6.0 :wrap t
                       (egaf-text (or (plist-get trade-plan :verdict_text) "风控赔率试算")
                                  :size 10.0 :font nfont :weight 'bold :color vcol :wrap t)
                       (egaf-market-ui--chip
                        "+转计划单"
                        :id (if in-drawer 'mkt-ai-dplan-draft 'mkt-ai-plan-draft)
                        :st st :active (equal verd "favorable") :filled-idle t
                        :height 19.5 :pad-x 6.5 :radius 3.5 :font-size 9.5
                        :tooltip "将触发价、止损价、目标价与风控整手股数填入条件计划单草稿"
                        :on-click (lambda (_e) (egaf-market-api-ai-plan-draft app trade-plan))))
                     (egaf-text
                      (format "触发 %g  |  止损 %g  |  目标 %g  |  %g%%风控上限 %d股 (-¥%d)"
                              (or epx 0) (or spx 0) (or tpx 0) rpct qty mloss)
                      :size 9.6 :font nfont
                      :color (egaf-style-get st :text-muted) :wrap t))))))

           ;; Referenced Stock Jump Anchors (for PK / Screener / Review / Portfolio)
           (when (and (consp ref-syms) (> (length ref-syms) 1) (not streaming))
             (egaf-hstack :width 'fill :gap 4.0 :row-gap 4.0 :wrap t :align 'center
               (egaf-text "关联标的" :size 9.5 :color (egaf-style-get st :text-subtle))
               (mapcar
                (lambda (it)
                  (let ((rsym (plist-get it :symbol))
                        (rnm (or (plist-get it :name) (plist-get it :symbol))))
                    (egaf-market-ui--chip
                     (format "%s ›" rnm)
                     :st st :height 19.5 :pad-x 6.0 :radius 3.5 :font-size 9.5
                     :on-click (lambda (_e)
                                 (egaf-set app :tab 'terminal)
                                 (egaf-market-api-select-symbol app rsym)))))
                ref-syms)))

           ;; Persistence & Utility Strip (`存入随手记' | `复制' | `AI设置')
           (when (and (not (string-empty-p content)) (not streaming))
             (egaf-hstack :width 'fill :padding '(4 0 2 0) :gap 5.0 :wrap t :align 'center
                          :border-top (list 1.0 (egaf-style-get st :border-subtle))
               (egaf-market-ui--chip
                "存入随手记"
                :id (if in-drawer 'mkt-ai-dsave-note 'mkt-ai-save-note)
                :st st :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 9.5
                :tooltip "将本次研判结论保存至当前标的的盘面随手记时间轴"
                :on-click (lambda (_e) (egaf-market-api-ai-save-to-note app)))
               (egaf-market-ui--chip
                "复制结论"
                :st st :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 9.5
                :on-click (lambda (_e)
                            (kill-new content)
                            (egaf-ui-notify app "已复制 AI 研判全文至剪贴板"
                                            :variant 'info :duration 1.8 :placement 'top-center)))
               (egaf-spacer)
               (egaf-market-ui--chip
                "模型设置"
                :id (if in-drawer 'mkt-ai-dgoto-set 'mkt-ai-goto-set)
                :st st :height 20.0 :pad-x 6.0 :radius 3.5 :font-size 9.5
                :on-click (lambda (_e)
                            (egaf-market-ui-open-ai-settings app)))))

           ;; Multi-Turn Follow-Up Thread
           (when (consp turns)
             (egaf-vstack :width 'fill :gap 7.0 :padding '(4 0 0 0)
               (mapcar
                (lambda (tr)
                  (let ((tq (or (plist-get tr :question) ""))
                        (tc (or (plist-get tr :content) ""))
                        (ts (plist-get tr :streaming)))
                    (egaf-vstack :width 'fill :padding '(7 8) :gap 5.0 :radius 4.0
                                 :bg (egaf-style-get st :bg-subtle)
                      (egaf-text (format "追问：%s" tq)
                                 :size 10.5 :weight 'bold :color (egaf-style-get st :text) :wrap t)
                      (if (and ts (string-empty-p tc))
                          (egaf-text "正在结合最新盘面推理…"
                                     :size 10.5 :color (egaf-style-get st :text-muted))
                        (egaf-vstack :width 'fill :gap 4.0
                          (egaf-market-ui-ai--render-markdown-blocks tc st))))))
                turns))))))

      ;; 3. Bottom Contextual Follow-Up Bar
      (egaf-vstack :width 'fill :padding '(6 8) :gap 5.0
                   :bg (egaf-style-get st :surface)
                   :border-top (list 1.0 (egaf-style-get st :border-subtle))
        (when (and has-body (not streaming))
          (egaf-hstack :width 'fill :gap 4.0 :wrap t :align 'center
            (mapcar
             (lambda (qp)
               (egaf-market-ui--chip
                qp :st st :height 18.5 :pad-x 5.5 :radius 3.0 :font-size 9.2
                :on-click (lambda (_e) (egaf-market-api-ai-followup app qp))))
             (egaf-market-ui-ai--quick-prompts scope))))
        (egaf-hstack :width 'fill :gap 5.0 :align 'center
          (egaf-ui-input
           :bind :ai-followup-input
           :id (if in-drawer 'mkt-ai-dfollowup-in 'mkt-ai-followup-in)
           :flex 1.0 :height 26.0 :radius 5.0 :font-size 10.5 :padding '(0 8)
           :placeholder (if has-body "继续追问当前标的/盘面…" "输入自定义问题直接研判…")
           :on-submit (lambda (_txt)
                        (if has-body
                            (egaf-market-api-ai-followup app)
                          (let ((q (string-trim (or (egaf-untracked (egaf-get app :ai-followup-input)) ""))))
                            (when (not (string-empty-p q))
                              (egaf-set app :ai-followup-input "")
                              (egaf-market-api-ai-analyze
                               app :scope scope :tier "fast" :prompt q :force t))))))
          (egaf-ui-button
           "发送"
           :id (if in-drawer 'mkt-ai-dfollowup-btn 'mkt-ai-followup-btn)
           :variant 'secondary :size 'xs :radius 5.0
           :disabled streaming
           :on-click (lambda (_e)
                       (if has-body
                           (egaf-market-api-ai-followup app)
                         (let ((q (string-trim (or (egaf-untracked (egaf-get app :ai-followup-input)) ""))))
                           (when (not (string-empty-p q))
                             (egaf-set app :ai-followup-input "")
                             (egaf-market-api-ai-analyze
                              app :scope scope :tier "fast" :prompt q :force t)))))))))))

;;;; In-Situ Natural Language Screener Bar (`选股' Workspace)

(defun egaf-market-ui-render-ai-screener-bar (app st vw)
  "Render compact `Text-to-Filter' Natural Language Screener bar in `选股'."
  (let* ((ai-loading (egaf-get app :scr-ai-loading nil))
         (tags (egaf-get app :scr-ai-tags))
         (ai-content (or (egaf-get app :ai-content) ""))
         (has-ai-note (and (equal (egaf-get app :ai-scope) "screener")
                           (or (egaf-get app :ai-streaming)
                               (not (string-empty-p ai-content))))))
    (egaf-vstack :key 'scr-ai-bar-wrap :width 'fill :gap 0.0
                 :bg (egaf-style-get st :surface)
                 :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
      (egaf-hstack :id 'mkt-scr-ai-bar
                   :width 'fill :height 36.0 :padding '(0 10)
                   :gap 7.0 :align 'center
        (egaf-text "AI 选股" :size 10.5 :weight 'bold
                   :color (egaf-style-get st :text-secondary) :flex-shrink 0.0)
        (egaf-ui-input
         :bind :scr-ai-query :id 'mkt-scr-ai-input
         :flex 1.0 :height 26.0 :radius 5.0 :font-size 10.5 :padding '(0 9)
         :placeholder (if (< vw 640.0)
                          "自然语言选股：如 PE<20 ROE>15% 医药…"
                        "输入自然语言条件：如 PE<20 ROE>15% 主力净流入 医药（回车直筛全市场真实数据）…")
         :on-submit (lambda (_txt) (egaf-market-api-ai-screener app)))
        (egaf-ui-button
         (if ai-loading "筛选中…" "智能筛选")
         :id 'mkt-scr-ai-submit :variant 'primary :size 'xs :radius 5.0
         :disabled ai-loading
         :on-click (lambda (_e) (egaf-market-api-ai-screener app)))
        (when (>= vw 980.0)
          (egaf-hstack :gap 3.0 :align 'center :flex-shrink 0.0
            (mapcar
             (lambda (ex)
               (egaf-market-ui--chip
                (car ex) :st st :height 22.0 :pad-x 6.5 :radius 3.5 :font-size 9.8
                :tooltip (cdr ex)
                :on-click (lambda (_e) (egaf-market-api-ai-screener app (cdr ex)))))
             '(("低估高ROE" . "PE<20 ROE>15% 市值>200亿 主力净流入")
               ("回踩20日线绩优" . "ROE>12% PE<28 回踩20日线")
               ("金叉抢筹科技" . "半导体 主力净流入 MACD金叉"))))))
      ;; Read-only semantic display of compiled multi-factor filters (zero button-box clutter!)
      (when (consp tags)
        (egaf-hstack :id 'mkt-scr-ai-tags-row
                     :width 'fill :min-height 25.0 :padding '(2 10 4 10)
                     :gap 8.0 :wrap t :align 'center
          (egaf-text "生效因子" :size 9.5 :color (egaf-style-get st :text-subtle))
          (egaf-text (mapconcat #'identity tags "  ·  ")
                     :size 10.0 :weight 'medium
                     :color (egaf-style-get st :accent) :wrap t)
          (egaf-market-ui--chip
           "重置条件 ×" :id 'mkt-scr-ai-clear :st st
           :height 19.0 :pad-x 6.0 :radius 3.0 :font-size 9.5
           :on-click (lambda (_e)
                       (egaf-batch
                         (egaf-set app :scr-ai-tags nil)
                         (egaf-set app :scr-ai-query ""))
                       (egaf-market-api-load-screener
                        app '(:preset "cn_inflow" :board_code nil :board_name nil))))
          (egaf-spacer)
          (when has-ai-note
            (egaf-market-ui--chip
             "查看 AI 前排标的精评 ›" :id 'mkt-scr-ai-open-drawer :st st
             :active t :height 19.5 :pad-x 7.5 :radius 3.5 :font-size 9.8
             :on-click (lambda (_e) (egaf-set app :ai-drawer-open t)))))))))

;;;; Settings Section: `AI 投研引擎与模型配置'

(defun egaf-market-ui-render-ai-settings-section (app st &optional vw)
  "Render `AI 投研引擎与模型配置' inside `设置' Preferences tab."
  (let* ((eff-vw (float (or vw (car (egaf-use-viewport)) 1280.0)))
         (stack-ai-p (< eff-vw 860.0))
         (ctrl-max-w (if stack-ai-p
                         (max 220.0 (- eff-vw 64.0))
                       (min 480.0 (max 250.0 (* eff-vw 0.52)))))
         (in-wide-w (min 340.0 (- ctrl-max-w 8.0)))
         (in-pair-w (min 156.0 (max 112.0 (* 0.36 ctrl-max-w))))
         (nfont (egaf-market-ui--num-font st))
         (cur-prov (or (egaf-get app :ai-provider) "deepseek"))
         (cur-style (or (egaf-get app :ai-style) "balanced"))
         (cur-risk (float (or (egaf-get app :ai-risk-pct) 1.0)))
         (inc-notes (egaf-get app :ai-include-notes t))
         (inc-holds (egaf-get app :ai-include-holdings nil))
         (ai-st (egaf-get app :ai-status))
         (testing (egaf-get app :ai-testing nil))
         (test-res (egaf-get app :ai-test-result))
         (cfg-ok (plist-get ai-st :configured))
         (ksrc (plist-get ai-st :key_source))
         (ev-name (or (plist-get ai-st :env_var) "DEEPSEEK_API_KEY"))
         (masked (or (plist-get ai-st :masked_key) ""))
         (status-txt
          (cond
           ((null ai-st) "正在检测凭据状态…")
           ((equal ksrc "file") (format "已配置本地密钥 %s (ai.json · 0600)" masked))
           ((equal ksrc "env") (format "已就绪 · 读取环境变量 %s (%s)" ev-name masked))
           ((equal ksrc "local_free") "已就绪 · 本地/局域网免密直连端点")
           (t (format "未配置密钥 (可填本地密钥或设环境变量 %s)" ev-name))))
         (status-col
          (cond
           ((null ai-st) (egaf-style-get st :text-muted))
           (cfg-ok (egaf-color-legible (egaf-style-get st :success) (egaf-style-get st :surface) 4.2))
           (t (egaf-style-get st :warning)))))
    (egaf-ui-settings-section
     "AI 投研引擎与模型配置"
     :id 'mkt-sec-ai :style st
     :subtitle "配置单股诊股、多股横向比武、自然语言选股与盘后复盘的模型服务商、快/深双模型与隐私边界"
     ;; Row 1: Provider Presets
     (egaf-ui-settings-row
      "模型服务商预设"
      (egaf-hstack :max-width ctrl-max-w :gap 6.0 :row-gap 5.0
                   :justify (if stack-ai-p 'start 'end)
                   :align 'center :wrap t
        (mapcar
         (lambda (ent)
           (let* ((pid (car ent))
                  (pl (cdr ent))
                  (lbl (plist-get pl :label)))
             (egaf-market-ui--chip
              lbl
              :id (intern (format "mkt-set-aiprov-%s" pid))
              :st st :active (equal cur-prov pid) :filled-idle t
              :height 26.0 :pad-x 9.5 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e)
                          (egaf-market-api-ai-apply-provider-preset app pid)))))
         egaf-market-api-ai-providers))
      :description "切换预设会自动填充标准 Base URL 与推荐快/深模型；支持云端 API 与本机 DGX / Ollama / vLLM"
      :style st)

     ;; Row 2: API Key (`0600' `ai.json' + Env Var Auto-Discovery) & Connectivity Probe
     (egaf-ui-settings-row
      "API 密钥与连通自检"
      (egaf-vstack :max-width ctrl-max-w :gap 6.0
                   :align (if stack-ai-p 'start 'end)
        (egaf-hstack :max-width ctrl-max-w :gap 6.0 :row-gap 5.0
                     :justify (if stack-ai-p 'start 'end)
                     :align 'center :wrap t
          (egaf-text status-txt :size 10.5 :font nfont :weight 'medium :color status-col)
          (egaf-ui-button
           "配置密钥…" :id 'mkt-set-ai-key :variant 'secondary :size 'xs
           :on-click (lambda (_e) (egaf-market-ui-prompt-ai-key app cur-prov)))
          (egaf-ui-button
           (if testing "测速中…" "测试连接")
           :id 'mkt-set-ai-test :variant 'primary :size 'xs
           :disabled testing
           :on-click (lambda (_e) (egaf-market-api-ai-test app))))
        (when test-res
          (egaf-text
           (if (plist-get test-res :ok)
               (format "连通正常 · 模型 %s · 响应延迟 %d ms"
                       (or (plist-get test-res :model) "")
                       (or (plist-get test-res :latency_ms) 0))
             (format "连接异常: %s" (or (plist-get test-res :error) "请求失败")))
           :size 10.0 :font nfont
           :color (if (plist-get test-res :ok)
                      (egaf-color-legible (egaf-style-get st :success) (egaf-style-get st :surface) 4.2)
                    (egaf-style-get st :danger)))))
      :description "API Key 以 0600 权限独立保存在 ~/.emacs.d/egaf-market/ai.json，绝不写入公开配置或日志"
      :style st)

     ;; Row 3: Custom Base URL
     (egaf-ui-settings-row
      "接口地址 (Base URL)"
      (egaf-ui-input
       :bind :ai-base-url :id 'mkt-set-ai-url
       :width in-wide-w :height 26.0 :radius 5.0 :font-size 11.0 :padding '(0 9)
       :placeholder "https://api.deepseek.com/v1 或 http://192.168.x.x:8000/v1"
       :on-change (lambda (_v) (egaf-market-api-save-settings-async app))
       :on-submit (lambda (_v)
                    (egaf-market-api-save-settings app)
                    (egaf-market-api-ai-refresh-status app)))
      :description "兼容所有 OpenAI /v1/chat/completions 与 Anthropic /v1/messages 标准网关或局域网推理节点"
      :style st)

     ;; Row 4: Fast Model & Deep Reasoning Model Pair
     (egaf-ui-settings-row
      "快筛与深研模型分工"
      (egaf-hstack :max-width ctrl-max-w :gap 8.0 :row-gap 5.0
                   :justify (if stack-ai-p 'start 'end)
                   :align 'center :wrap t
        (egaf-hstack :gap 5.0 :align 'center
          (egaf-text "快筛/选股" :size 10.0 :color (egaf-style-get st :text-subtle))
          (egaf-ui-input
           :bind :ai-fast-model :id 'mkt-set-ai-fast
           :width in-pair-w :height 26.0 :radius 5.0 :font-size 11.0 :padding '(0 8)
           :placeholder "deepseek-chat"
           :on-change (lambda (_v) (egaf-market-api-save-settings-async app))))
        (egaf-hstack :gap 5.0 :align 'center
          (egaf-text "深度研判" :size 10.0 :color (egaf-style-get st :text-subtle))
          (egaf-ui-input
           :bind :ai-deep-model :id 'mkt-set-ai-deep
           :width in-pair-w :height 26.0 :radius 5.0 :font-size 11.0 :padding '(0 8)
           :placeholder "deepseek-reasoner"
           :on-change (lambda (_v) (egaf-market-api-save-settings-async app)))))
      :description "快筛模型用于自然语言选股因子编译与盘口速评；深度模型用于单股/多股 PK 全维推理（支持折叠思考链）"
      :style st)

     ;; Row 5: Research Perspective & Custom Trading Principle
     (egaf-ui-settings-row
      "默认投研分析视角"
      (egaf-vstack :max-width ctrl-max-w :gap 6.0
                   :align (if stack-ai-p 'start 'end)
        (egaf-hstack :max-width ctrl-max-w :gap 6.0 :row-gap 5.0
                     :justify (if stack-ai-p 'start 'end)
                     :align 'center :wrap t
          (mapcar
           (lambda (pair)
             (let ((sid (car pair))
                   (lbl (cdr pair)))
               (egaf-market-ui--chip
                lbl
                :id (intern (format "mkt-set-aistyle-%s" sid))
                :st st :active (equal cur-style sid) :filled-idle t
                :height 26.0 :pad-x 9.5 :radius 5.0 :font-size 11.0
                :on-click (lambda (_e)
                            (egaf-set app :ai-style sid)
                            (egaf-market-api-save-settings app)))))
           egaf-market-api-ai-styles))
        (egaf-ui-input
         :bind :ai-custom-prompt :id 'mkt-set-ai-cprompt
         :width in-wide-w :height 26.0 :radius 5.0 :font-size 10.5 :padding '(0 9)
         :placeholder "可选附加个人交易纪律：如 不追高、单笔止损不超过 5%…"
         :on-change (lambda (_v) (egaf-market-api-save-settings-async app))))
      :description "控制 AI 拆解标的时的侧重权重与风控尺度"
      :style st)

     ;; Row 6: Risk Budget & Privacy Switches
     (egaf-ui-settings-row
      "单笔风控预算与本地隐私边界"
      (egaf-vstack :max-width ctrl-max-w :gap 6.0
                   :align (if stack-ai-p 'start 'end)
        (egaf-hstack :max-width ctrl-max-w :gap 5.0 :row-gap 5.0
                     :justify (if stack-ai-p 'start 'end)
                     :align 'center :wrap t
          (egaf-text "单笔止损预算" :size 10.0 :color (egaf-style-get st :text-subtle))
          (mapcar
           (lambda (rp)
             (let ((rv (car rp))
                   (rlbl (cdr rp)))
               (egaf-market-ui--chip
                rlbl
                :id (intern (format "mkt-set-airisk-%d" (round (* rv 10))))
                :st st :active (< (abs (- cur-risk rv)) 0.05) :filled-idle t
                :height 24.0 :pad-x 8.0 :radius 4.5 :font-size 10.5
                :on-click (lambda (_e)
                            (egaf-set app :ai-risk-pct rv)
                            (egaf-market-api-save-settings app)))))
           '((0.5 . "0.5% 稳健")
             (1.0 . "1.0% 标准")
             (2.0 . "2.0% 进取"))))
        (egaf-hstack :max-width ctrl-max-w :gap 6.0 :row-gap 5.0
                     :justify (if stack-ai-p 'start 'end)
                     :align 'center :wrap t
          (egaf-market-ui--chip
           "附带盘面随手记"
           :id 'mkt-set-ai-notes :st st
           :active inc-notes :filled-idle t :dot t
           :height 26.0 :pad-x 9.5 :radius 5.0 :font-size 11.0
           :on-click (lambda (_e)
                       (egaf-update app :ai-include-notes #'not)
                       (egaf-market-api-save-settings app)))
          (egaf-market-ui--chip
           "附带实盘持仓成本"
           :id 'mkt-set-ai-holds :st st
           :active inc-holds :filled-idle t :dot t
           :height 26.0 :pad-x 9.5 :radius 5.0 :font-size 11.0
           :on-click (lambda (_e)
                       (egaf-update app :ai-include-holdings #'not)
                       (egaf-market-api-save-settings app)))))
      :description "风控预算用于自动折算每笔计划单的整手股数上限；隐私开关关闭时绝不向云端模型发送持仓成本与随手记"
      :style st))))

(provide 'egaf-market-ui-ai)
;;; egaf-market-ui-ai.el ends here
