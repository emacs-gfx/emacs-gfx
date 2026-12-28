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
    ('review "review")
    ('paper "portfolio")
    (_ "stock")))

(defun egaf-market-ui--canvas-w (app)
  "Return current logical width of APP's canvas, defaulting to `1280.0'."
  (let* ((cv (and (egaf-live-p app) (egaf-canvas-of app)))
         (info (and cv (egfx-live-p cv) (egfx-canvas-info cv))))
    (float (or (plist-get info :width) 1280.0))))

(defun egaf-market-ui-ai-visible-p (app &optional vw)
  "Return non-nil when the AI companion panel or drawer is currently visible."
  (let ((tab (egaf-untracked (egaf-get app :tab 'terminal)))
        (w (float (or vw (egaf-market-ui--canvas-w app)))))
    (if (and (eq tab 'terminal) (>= w 1020.0))
        (and (egaf-untracked (egaf-get app :f5-dock-open t))
             (eq (egaf-untracked (egaf-get app :f5-sub)) 'ai))
      (egaf-untracked (egaf-get app :ai-drawer-open nil)))))

(defun egaf-market-ui-open-ai (app &optional scope auto-run force)
  "Reveal AI companion panel/drawer on APP and optionally run SCOPE analysis."
  (when (egaf-live-p app)
    (let* ((tab (egaf-untracked (egaf-get app :tab 'terminal)))
           (vw (egaf-market-ui--canvas-w app))
           (eff-scope (or scope (egaf-market-ui--default-ai-scope-for-tab app))))
      (if (and (eq tab 'terminal) (>= vw 1020.0))
          (egaf-batch
            (egaf-set app :f5-dock-open t)
            (egaf-set app :f5-sub 'ai)
            (egaf-set app :ai-drawer-open nil))
        (egaf-set app :ai-drawer-open t))
      (when (null (egaf-untracked (egaf-get app :ai-status)))
        (egaf-market-api-ai-refresh-status app))
      (when (and auto-run (not (equal eff-scope "screener")))
        (egaf-market-api-ai-analyze app :scope eff-scope :force force)))))

(defun egaf-market-ui-toggle-ai (app)
  "Toggle AI Research Copilot panel (inline on wide `看盘', drawer elsewhere)."
  (when (egaf-live-p app)
    (let ((tab (egaf-untracked (egaf-get app :tab 'terminal)))
          (vw (egaf-market-ui--canvas-w app)))
      (if (and (eq tab 'terminal) (>= vw 1020.0))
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
    ("pk"        '("谁估值性价比最高" "谁成长确定性更强" "回撤与波动风控对比"))
    ("screener"  '("挑前2只展开对比" "哪只资金合力最强" "排查潜在估值陷阱"))
    ("review"    '("主线板块能持续吗" "明日情绪观察锚点" "高低切轮动方向"))
    ("portfolio" '("最大集中度风险点" "弱势股去留优先级" "次日止盈止损纪律"))
    (_           '("筹码支撑阻力在哪" "最新财报核心隐患" "短线介入盈亏比"))))

;;;; Companion AI Research Panel (`egaf-defcomponent' Isolated from 60Hz Chart)

(egaf-defcomponent egaf-market-ai-panel (&key in-drawer)
  "Data-grounded streaming AI Research Copilot panel."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (sym (or (egaf-get app :selected-symbol) "sh601899"))
         (q (or (egaf-get app :live-quote)
                (plist-get (egaf-untracked (egaf-get app :kline)) :quote)))
         (sym-name (or (and (equal (plist-get q :symbol) sym) (plist-get q :name))
                       sym))
         (scope (or (egaf-get app :ai-scope) "stock"))
         (streaming (egaf-get app :ai-streaming nil))
         (title (or (egaf-get app :ai-title) ""))
         (sum-line (or (egaf-get app :ai-summary-line) ""))
         (model (or (egaf-get app :ai-model)
                    (egaf-get app :ai-deep-model)
                    "deepseek-reasoner"))
         (reasoning (or (egaf-get app :ai-reasoning) ""))
         (r-open (egaf-get app :ai-reasoning-open nil))
         (content (or (egaf-get app :ai-content) ""))
         (err (egaf-get app :ai-error))
         (actions (egaf-get app :ai-actions))
         (levels (plist-get actions :levels))
         (ref-syms (plist-get actions :symbols))
         (turns (egaf-get app :ai-turns))
         (elapsed (egaf-get app :ai-elapsed-ms))
         (upd-at (egaf-get app :ai-updated-at))
         (from-cache (egaf-get app :ai-from-cache nil))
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
                  (egaf-set app :ai-scope sc)
                  (let* ((pmode (symbol-name (or (egaf-untracked (egaf-get app :paper-mode)) 'real)))
                         (pdays (or (egaf-untracked (egaf-get app :pk-days)) 250))
                         (psyms (or (egaf-untracked (egaf-get app :pk-symbols))
                                    (list sym "hk00700")))
                         (ck (pcase sc
                               ("pk" (format "pk:%s:%d"
                                             (mapconcat #'identity (sort (copy-sequence psyms) #'string<) ",")
                                             pdays))
                               ("review" (format "review:%s" (format-time-string "%Y-%m-%d")))
                               ("portfolio" (format "portfolio:%s" pmode))
                               (_ (format "stock:%s" sym))))
                         (hit (egaf-market-api--read-local-ai ck)))
                    (if hit
                        (egaf-market-api--apply-cached-ai app hit)
                      (egaf-batch
                        (egaf-set app :ai-title "")
                        (egaf-set app :ai-summary-line "")
                        (egaf-set app :ai-reasoning "")
                        (egaf-set app :ai-content "")
                        (egaf-set app :ai-actions nil)
                        (egaf-set app :ai-error nil)
                        (egaf-set app :ai-turns nil))))))))
           '(("stock"     . "诊股")
             ("pk"        . "对比")
             ("review"    . "复盘")
             ("portfolio" . "持仓"))))
        (egaf-hstack :gap 4.0 :align 'center
          (if streaming
              (egaf-market-ui--chip
               "■ 停止" :id (if in-drawer 'mkt-ai-dstop 'mkt-ai-stop)
               :st st :filled-idle t
               :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 10.0
               :on-click (lambda (_e) (egaf-market-api-ai-cancel app)))
            (list
             (egaf-market-ui--chip
              (if has-body "↻ 重研" "深度研判")
              :id (if in-drawer 'mkt-ai-drun 'mkt-ai-run)
              :st st :active (not has-body)
              :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 10.0
              :tooltip "基于最新实时盘口、筹码与 F9 数据执行深度研判"
              :on-click (lambda (_e)
                          (egaf-market-api-ai-analyze app :scope scope :tier "deep" :force t)))
             (unless in-drawer
               (egaf-market-ui--chip
                (if wide-p "收窄" "拓宽")
                :id 'mkt-ai-wide-btn :st st :active wide-p
                :height 20.0 :pad-x 5.5 :radius 3.5 :font-size 9.5
                :tooltip "切换右侧 AI 研判栏宽屏深度阅读宽度 (360dp / 272dp)"
                :on-click (lambda (_e)
                            (egaf-update app :ai-wide #'not)
                            (egaf-market-api-save-settings-async app))))))))

      ;; 2. Scrollable Research Report Body
      (egaf-scroll
       :key (if in-drawer 'ai-dscroll 'ai-scroll)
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
                            :size 11.0 :weight 'bold :color (egaf-style-get st :warning))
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
                  ("review" "全市场 11 档涨跌广度与连板主线复盘")
                  ("portfolio" "持仓组合行业集中度与风控体检")
                  (_ (format "%s (%s) 实时盘口 + 筹码 + F9 深度诊股"
                             sym-name (egaf-market-ui--short-code sym))))
                :size 12.0 :weight 'bold :color (egaf-style-get st :text) :wrap t)
               (egaf-text
                "所有分析均实时抓取五档资金、多周期指标、CYQ 筹码峰与 F9 历史估值分位，零幻觉生成可执行关键价位。"
                :size 10.5 :color (egaf-style-get st :text-muted) :wrap t))
             (egaf-hstack :gap 6.0 :wrap t :align 'center
               (egaf-ui-button
                (pcase scope
                  ("pk" "开始多股横向裁决")
                  ("review" "生成今日主线复盘")
                  ("portfolio" "开始持仓组合诊断")
                  (_ "深度综合诊股"))
                :id (if in-drawer 'mkt-ai-dstart-deep 'mkt-ai-start-deep)
                :variant 'primary :size 'xs
                :on-click (lambda (_e)
                            (egaf-market-api-ai-analyze app :scope scope :tier "deep" :force t)))
               (egaf-ui-button
                "极速盘口速评"
                :id (if in-drawer 'mkt-ai-dstart-fast 'mkt-ai-start-fast)
                :variant 'secondary :size 'xs
                :on-click (lambda (_e)
                            (egaf-market-api-ai-analyze app :scope scope :tier "fast" :force t))))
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
                             :color (egaf-style-get st :text-subtle))))))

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

           ;; Actionable Key Price Levels -> 1-Click `+预警' & `画线'
           (when (and (consp levels) (not streaming))
             (egaf-vstack :width 'fill :padding '(7 8) :gap 5.0 :radius 4.0
                          :bg (egaf-style-get st :bg-subtle)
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
                         "+预警" :st st
                         :height 19.0 :pad-x 6.0 :radius 3.0 :font-size 9.5
                         :tooltip "将该价位添加至实时到价预警监控"
                         :on-click (lambda (_e) (egaf-market-api-ai-level-alert app lv)))
                        (egaf-market-ui--chip
                         "画线" :st st
                         :height 19.0 :pad-x 6.0 :radius 3.0 :font-size 9.5
                         :tooltip "在当前 K 线图上标出该水平参考线"
                         :on-click (lambda (_e) (egaf-market-api-ai-level-hline app lv)))))))
                levels)))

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
               ("资金抢筹科技" . "半导体 主力净流入 换手>3% 红盘")
               ("医药龙头企稳" . "医药 PE<30 ROE>12% 市值>200亿"))))))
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
         (ctrl-max-w (if (< eff-vw 560.0)
                         (max 220.0 (- eff-vw 60.0))
                       (min 480.0 (max 250.0 (* eff-vw 0.52)))))
         (in-wide-w (min 310.0 (- ctrl-max-w 8.0)))
         (in-pair-w (min 156.0 (max 112.0 (* 0.36 ctrl-max-w))))
         (nfont (egaf-market-ui--num-font st))
         (cur-prov (or (egaf-get app :ai-provider) "deepseek"))
         (cur-style (or (egaf-get app :ai-style) "balanced"))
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
                   :justify (if (< eff-vw 560.0) 'start 'end)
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
                   :align (if (< eff-vw 560.0) 'start 'end)
        (egaf-hstack :max-width ctrl-max-w :gap 6.0 :row-gap 5.0
                     :justify (if (< eff-vw 560.0) 'start 'end)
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
                   :justify (if (< eff-vw 560.0) 'start 'end)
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
                   :align (if (< eff-vw 560.0) 'start 'end)
        (egaf-hstack :max-width ctrl-max-w :gap 6.0 :row-gap 5.0
                     :justify (if (< eff-vw 560.0) 'start 'end)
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

     ;; Row 6: Context & Privacy Switches
     (egaf-ui-settings-row
      "本地上下文与隐私边界"
      (egaf-hstack :max-width ctrl-max-w :gap 6.0 :row-gap 5.0
                   :justify (if (< eff-vw 560.0) 'start 'end)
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
                     (egaf-market-api-save-settings app))))
      :description "诊股时默认只发送公开行情与财报快照；开启后才会将你本地记录的随手记或持仓成本一并纳入分析"
      :style st))))

(provide 'egaf-market-ui-ai)
;;; egaf-market-ui-ai.el ends here
