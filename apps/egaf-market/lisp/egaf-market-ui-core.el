;;; egaf-market-ui-core.el --- Shared theme, formatters, navigation & hover primitives -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal UI module for `egaf-market': Shared theme, formatters, navigation & hover primitives.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egaf-market-api)

(declare-function egaf-market-ui-open-search "egaf-market-ui-modals" (app &optional initial-query))
(declare-function egaf-market-ui-open-alerts "egaf-market-ui-modals" (app &optional target-symbol))
(declare-function egaf-market-ui-open-notes "egaf-market-ui-modals" (app &optional target-symbol date-anchor))
(declare-function egaf-market-ui-open-ticks-modal "egaf-market-ui-modals" (app &optional initial-tab))
(declare-function egaf-market-ui-open-watchlist-io "egaf-market-ui-modals" (app &optional initial-mode))
(declare-function egaf-market-ui-toggle-float "egaf-market-ui-modals" (app))
(declare-function egaf-market-ui-set-view-mode "egaf-market-ui-modals" (mode &optional app))
(declare-function egaf-market-ui-float-active-p "egaf-market-ui-modals" ())

;;;; Financial Terminal Typography Presets

(defconst egaf-market-ui-font-presets
  '((quant
     :label "思源黑体"
     :hint "JetBrains Mono × 思源黑体"
     :menu "量化黑体 · JetBrains Mono × 思源黑体 (推荐)"
     :font-sans "Inter, Source Han Sans SC VF, Source Han Sans SC, PingFang SC, Noto Sans CJK SC"
     :font-mono "JetBrains Mono, Source Han Sans SC, PingFang SC, Menlo, Consolas")
    (wenkai
     :label "霞鹜文楷"
     :hint "PragmataPro × 霞鹜文楷"
     :menu "温润雅致 · PragmataPro 等宽数字 × 霞鹜文楷"
     :font-sans "PragmataPro, LXGW WenKai@1.05, 霞鹜文楷@1.05, PingFang SC, Noto Sans CJK SC"
     :font-mono "PragmataPro, LXGW WenKai Mono@1.04, JetBrains Mono, PingFang SC")
    (source-serif
     :label "思源宋体"
     :hint "Charter × 思源宋体"
     :menu "研报衬线 · JetBrains 数字 × Charter × 思源宋体"
     :font-sans "Charter, Bookerly, Source Han Serif SC@1.02, Noto Serif CJK SC@1.02, PingFang SC"
     :font-mono "JetBrains Mono, PragmataPro, Source Han Serif SC@1.02, PingFang SC")
    (sarasa
     :label "更纱黑体"
     :hint "JetBrains Mono × 更纱黑体"
     :menu "极客等宽 · JetBrains Mono × 更纱黑体"
     :font-sans "JetBrains Mono, PragmataPro, Sarasa UI SC, Sarasa Gothic SC, PingFang SC, Noto Sans CJK SC"
     :font-mono "JetBrains Mono, Sarasa Mono SC, PragmataPro, Menlo, Consolas")
    (pragmata
     :label "Pragmata+黑体"
     :hint "PragmataPro × 系统黑体"
     :menu "紧凑极客 · PragmataPro 窄幅高密度 × 系统黑体"
     :font-sans "PragmataPro, PingFang SC, HarmonyOS Sans SC, Microsoft YaHei UI, Source Han Sans SC, Noto Sans CJK SC"
     :font-mono "PragmataPro, JetBrains Mono, PingFang SC, Microsoft YaHei UI, Menlo, Consolas")
    (emacs
     :label "跟随 Emacs"
     :hint "同步当前 Frame 字体"
     :menu "原生同步 · 跟随当前 Emacs Frame 字体"
     :dynamic emacs)
    (system
     :label "系统原生"
     :hint "系统现代 UI × 原生中文"
     :menu "系统原生 · 等宽对齐数字 × 平台现代中文"
     :font-sans "SF Pro Text, -apple-system, Segoe UI Variable, Segoe UI, PingFang SC, Microsoft YaHei UI, Noto Sans CJK SC"
     :font-mono "tabular"))
  "Curated typography stacks pairing aligned numerals with crisp CJK text.")

(defconst egaf-market-ui--themes
  '((emacs "原生" :long "原生（跟随 Emacs）")
    (light "浅色" :long "浅色研报")
    (dark  "深色" :long "深色终端"))
  "Three-state appearance options for `egaf-market'.")

(defun egaf-market-ui--num-font (st)
  "Return aligned numeric font stack from active style ST."
  (or (egaf-style-get st :font-mono) "tabular"))

(defun egaf-market-ui-font-overrides (preset)
  "Return `:font-sans' and `:font-mono' override plist for PRESET."
  (cond
   ((and (consp preset) (keywordp (car preset)))
    (let ((res (egaf-typography-preset preset)))
      (list :font-sans (plist-get res :font-sans)
            :font-mono (or (plist-get res :font-mono)
                           (plist-get res :font-num)
                           "tabular"))))
   ((eq preset 'emacs)
    (let ((res (egaf-typography-preset 'emacs)))
      (list :font-sans (plist-get res :font-sans)
            :font-mono (or (plist-get res :font-mono) "tabular"))))
   (t
    (let ((pl (cdr (or (assq preset egaf-market-ui-font-presets)
                       (assq 'quant egaf-market-ui-font-presets)))))
      (list :font-sans (plist-get pl :font-sans)
            :font-mono (plist-get pl :font-mono))))))

(defun egaf-market-ui--dark-palette-p (&optional app palette-hint)
  "Return non-nil when APP or PALETTE-HINT resolves to a dark surface."
  (let ((pal (or palette-hint
                 (and app (egaf-untracked (egaf-get app :theme)))
                 'emacs)))
    (cond
     ((memq pal '(dark :dark)) t)
     ((memq pal '(light :light)) nil)
     ((and app (egaf-app-p app) (egaf-app-style app))
      (not (null (egaf-style-get (egaf-app-style app) :dark))))
     (t (not (eq (frame-parameter nil 'background-mode) 'light))))))

(defun egaf-market-ui-style-overrides (preset &optional dark-p)
  "Return typography plus institutional cobalt accent tokens for PRESET."
  (append (egaf-market-ui-font-overrides preset)
          (if dark-p
              '(:accent "#4c8dff"
                :accent-hover "#669eff"
                :accent-text "#ffffff"
                :accent-soft "#4c8dff22"
                :accent-border "#4c8dff52")
            '(:accent "#2563eb"
              :accent-hover "#1d4ed8"
              :accent-text "#ffffff"
              :accent-soft "#2563eb16"
              :accent-border "#2563eb45"))))

(defun egaf-market-ui-font-label (preset)
  "Return compact toolbar label for font PRESET."
  (if (and (consp preset) (keywordp (car preset)))
      (or (plist-get preset :label) "自定义")
    (let ((pl (cdr (or (assq preset egaf-market-ui-font-presets)
                       (assq 'quant egaf-market-ui-font-presets)))))
      (or (plist-get pl :label) "字体"))))

(defvar egaf-market-ui--float-popup nil
  "Active modeless `egaf-popup' handle for `egaf-market-float', or nil.")

(defun egaf-market-ui-apply-font-preset (app preset &optional quiet)
  "Apply typography and cobalt accent overrides for PRESET live on APP."
  (let* ((eff (cond
               ((and (consp preset) (keywordp (car preset))) preset)
               ((assq preset egaf-market-ui-font-presets) preset)
               (t 'quant)))
         (pl (if (consp eff)
                 eff
               (cdr (assq eff egaf-market-ui-font-presets))))
         (menu-lbl (or (plist-get pl :menu)
                       (plist-get pl :hint)
                       (plist-get pl :label)
                       "字体"))
         (dark-p (egaf-market-ui--dark-palette-p app))
         (ovr (egaf-market-ui-style-overrides eff dark-p)))
    (egaf-set app :font-preset eff)
    (egaf-set-style app :overrides ovr)
    (when (and (egaf-popup-p egaf-market-ui--float-popup)
               (egaf-live-p (egaf-popup-app egaf-market-ui--float-popup)))
      (setf (egaf-popup-style-overrides egaf-market-ui--float-popup) ovr)
      (egaf-set-style (egaf-popup-app egaf-market-ui--float-popup) :overrides ovr))
    (unless quiet
      (egaf-market-api-save-settings app)
      (egaf-ui-notify app (format "已切换字体：%s" menu-lbl)
                   :variant 'info :placement 'top-center))
    eff))

(defun egaf-market-ui-set-theme (app theme)
  "Set APP visual theme to THEME (`emacs', `dark', or `light') and persist."
  (let* ((eff (if (memq theme '(emacs dark light)) theme 'emacs))
         (preset (egaf-untracked (egaf-get app :font-preset 'quant)))
         (ovr (egaf-market-ui-style-overrides
               preset (egaf-market-ui--dark-palette-p app eff))))
    (egaf-set app :theme eff)
    (egaf-set-palette app eff)
    (egaf-set-style app :overrides ovr)
    (when (and (egaf-popup-p egaf-market-ui--float-popup)
               (egaf-live-p (egaf-popup-app egaf-market-ui--float-popup)))
      (let ((fapp (egaf-popup-app egaf-market-ui--float-popup)))
        (setf (egaf-popup-palette egaf-market-ui--float-popup) eff
              (egaf-popup-style-overrides egaf-market-ui--float-popup) ovr)
        (egaf-set-style fapp :palette eff :overrides ovr)))
    (egaf-market-api-save-settings app)
    eff))

(defun egaf-market-ui-cycle-theme (app)
  "Cycle APP across Emacs Host / Dark / Light while keeping cobalt overrides."
  (let* ((order '(emacs dark light))
         (cur (egaf-untracked (egaf-get app :theme 'emacs)))
         (idx (or (cl-position cur order) 0))
         (nxt (nth (mod (1+ idx) (length order)) order)))
    (egaf-market-ui-set-theme app nxt)))

(cl-defun egaf-market-ui--chip (label &key id key active gold filled-idle
                                      dot dot-color
                                      (height 21.0) (pad-x 8.0) (radius 4.0)
                                      (font-size 10.5) font tooltip
                                      on-click on-context-menu st)
  "Render a calm, symmetrical institutional toggle or filter pill.
Active state uses tonal cobalt `:accent-soft' + `:accent-border' (never chalky
white boxes); idle state defaults to frameless ghost with hover-reveal."
  (let* ((s (or st (egaf-use-style)))
         (dark-p (egaf-style-get s :dark))
         (acc (egaf-style-get s :accent))
         (acc-fg (if dark-p
                     (egaf-color-legible acc (egaf-style-get s :bg) 5.2)
                   acc))
         (gold-col (if dark-p "#f5b82e" "#d97706"))
         (bg (cond
              ((and gold active) (egaf-color-alpha gold-col 0.15))
              (active (or (egaf-style-get s :accent-soft)
                          (egaf-color-alpha acc (if dark-p 0.18 0.11))))
              (filled-idle (egaf-style-get s :bg-subtle))
              (t nil)))
         (bd (cond
              ((and gold active) (egaf-color-alpha gold-col 0.40))
              (active (or (egaf-style-get s :accent-border)
                          (egaf-color-alpha acc (if dark-p 0.38 0.28))))
              (filled-idle (egaf-style-get s :border-subtle))
              (t nil)))
         (fg (cond
              ((and gold active) gold-col)
              (active acc-fg)
              (t (egaf-style-get s :text-secondary)))))
    (egaf-hstack
     :key key :id id
     :height height :padding (list 0 pad-x) :gap 5.0 :radius radius
     :align 'center :justify 'center :flex-shrink 0.0 :no-stretch t
     :cursor 'hand :tooltip tooltip
     :bg bg
     :border (when bd (list 1.0 bd))
     :hover (unless active (list :bg (egaf-style-get s :surface-hover)))
     :on-click on-click
     :on-context-menu on-context-menu
     (when dot
       (egaf-shape 'circle :width 5.0 :height 5.0 :r 2.5
                   :fill (or dot-color
                             (if active acc (egaf-style-get s :text-muted)))))
     (egaf-text label :size font-size :font font :align 'center
                :weight (if active 'bold 'medium)
                :color fg :ellipsis nil))))

(cl-defun egaf-market-ui--control-group (label children &key id key
                                               (label-size 9.5)
                                               (label-gap 8.0)
                                               (item-gap 3.0)
                                               wrap st)
  "Render read-only prefix LABEL cleanly separated from interactive CHILDREN.
Enforces Gestalt proximity (`label-gap' >= 2.5x `item-gap') and typographic
subordination (`:text-subtle' normal caption vs `:text-secondary' controls)."
  (let ((s (or st (egaf-use-style))))
    (egaf-hstack
     :key key :id id :gap label-gap :row-gap 3.0
     :wrap wrap :align 'center :flex-shrink 0.0
     (egaf-text label :size label-size :weight 'normal
                :color (egaf-style-get s :text-subtle)
                :flex-shrink 0.0 :ellipsis nil)
     (egaf-hstack :gap item-gap :row-gap 3.0
                  :wrap wrap :align 'center :flex-shrink 0.0
       children))))

(cl-defun egaf-market-ui--period-tab (label &key id key active
                                            (height 22.0) (pad-x 6.5)
                                            (font-size 10.5) font tooltip on-click st)
  "Render a period or preset tab with a 2dp cobalt indicator bar."
  (let* ((s (or st (egaf-use-style)))
         (acc (egaf-style-get s :accent))
         (dark-p (egaf-style-get s :dark))
         (acc-fg (if dark-p
                     (egaf-color-legible acc (egaf-style-get s :bg) 5.2)
                   acc))
         (bg (when active
               (egaf-color-alpha acc (if dark-p 0.14 0.09)))))
    (egaf-box
     :key key :id id
     :height height :padding (list 0 pad-x) :radius '(3.5 3.5 0.0 0.0)
     :align 'center :justify 'center :flex-shrink 0.0 :no-stretch t
     :cursor 'hand :tooltip tooltip
     :bg bg
     :border-bottom (when active (list 2.0 acc))
     :hover (unless active (list :bg (egaf-style-get s :surface-hover)))
     :on-click on-click
     (egaf-text label :size font-size :font font :align 'center
                :weight (if active 'bold 'medium)
                :color (if active acc-fg
                         (egaf-style-get s :text-secondary))
                :ellipsis nil))))

(defun egaf-market-ui-cycle-font-preset (app)
  "Cycle APP through `egaf-market-ui-font-presets'."
  (let* ((keys (mapcar #'car egaf-market-ui-font-presets))
         (cur (egaf-untracked (egaf-get app :font-preset 'quant)))
         (idx (or (cl-position cur keys) 0))
         (nxt (nth (mod (1+ idx) (length keys)) keys)))
    (egaf-market-ui-apply-font-preset app nxt)))

;;;; Directional Financial Color & Number Formatting

(defun egaf-market-ui--up-color (app st)
  "Return WCAG-legible bull/up color for APP over host style ST."
  (let* ((scheme (egaf-untracked (egaf-get app :color-scheme 'cn)))
         (bg (egaf-style-get st :bg))
         (raw (if (eq scheme 'intl)
                  (egaf-style-get st :success)
                (egaf-style-get st :danger))))
    (egaf-color-legible raw bg 4.5)))

(defun egaf-market-ui--down-color (app st)
  "Return WCAG-legible bear/down color for APP over host style ST."
  (let* ((scheme (egaf-untracked (egaf-get app :color-scheme 'cn)))
         (bg (egaf-style-get st :bg))
         (raw (if (eq scheme 'intl)
                  (egaf-style-get st :danger)
                (egaf-style-get st :success))))
    (egaf-color-legible raw bg 4.5)))

(defun egaf-market-ui--delta-color (app st val)
  "Return semantic directional color for numeric delta VAL."
  (let ((n (float (or val 0.0))))
    (cond ((> n 0.0001) (egaf-market-ui--up-color app st))
          ((< n -0.0001) (egaf-market-ui--down-color app st))
          (t (egaf-style-get st :text-muted)))))

(defun egaf-market-ui--price-decimals (ref-price &optional explicit-dec)
  "Determine decimal places (2..4) from EXPLICIT-DEC or REF-PRICE."
  (cond
   ((and (integerp explicit-dec) (>= explicit-dec 2) (<= explicit-dec 4))
    explicit-dec)
   ((and (numberp ref-price) (>= (abs ref-price) 5.0)) 2)
   ((and (numberp ref-price) (>= (abs ref-price) 1.0)) 3)
   (t 4)))

(defun egaf-market-ui--fmt-price-prec (v dec)
  "Format numeric price V with exact DEC decimal places."
  (if (not (numberp v))
      "—"
    (pcase dec
      (2 (format "%.2f" v))
      (3 (format "%.3f" v))
      (_ (format "%.4f" v)))))

(defun egaf-market-ui--fmt-price (v &optional dec)
  "Format price V cleanly according to explicit DEC or magnitude."
  (cond
   ((not (numberp v)) "—")
   ((integerp dec) (egaf-market-ui--fmt-price-prec v (min 4 (max 2 dec))))
   ((>= (abs v) 1000.0) (format "%.2f" v))
   ((>= (abs v) 10.0) (format "%.2f" v))
   ((>= (abs v) 1.0) (format "%.3f" v))
   (t (format "%.4f" v))))

(defun egaf-market-ui--fmt-delta (v ref-price &optional explicit-dec)
  "Format signed price delta V matching stock precision of REF-PRICE."
  (if (not (numberp v))
      "0.00"
    (let ((dec (egaf-market-ui--price-decimals ref-price explicit-dec)))
      (concat (if (> v 0) "+" "")
              (egaf-market-ui--fmt-price-prec v dec)))))

(defun egaf-market-ui--fmt-pct (v)
  "Format signed percentage V."
  (if (numberp v)
      (format "%s%.2f%%" (if (> v 0) "+" "") v)
    "—"))

(defun egaf-market-ui--fmt-money (v &optional signed-p decimals)
  "Format currency amount V with thousand separators.
When SIGNED-P is non-nil, prepend `+' for non-negative values.
DECIMALS defaults to 2."
  (if (not (numberp v))
      "—"
    (let* ((dec (or decimals 2))
           (neg (< v 0.0))
           (raw (format (format "%%.%df" dec) (abs (float v))))
           (parts (split-string raw "\\."))
           (int-s (car parts))
           (frac-s (cadr parts))
           (rev (nreverse (string-to-list int-s)))
           (chunks nil)
           (cnt 0))
      (dolist (ch rev)
        (when (and (> cnt 0) (= (mod cnt 3) 0))
          (push ?, chunks))
        (push ch chunks)
        (setq cnt (1+ cnt)))
      (concat (cond (neg "-")
                    (signed-p "+")
                    (t ""))
              (apply #'string chunks)
              (if frac-s (concat "." frac-s) "")))))

(defun egaf-market-ui--fmt-compact (v)
  "Format large volume or turnover V in compact Chinese units."
  (cond
   ((not (numberp v)) "—")
   ((>= (abs v) 1e12) (format "%.2f万亿" (/ v 1e12)))
   ((>= (abs v) 1e8) (format "%.2f亿" (/ v 1e8)))
   ((>= (abs v) 1e4) (format "%.1f万" (/ v 1e4)))
   (t (format "%.0f" v))))

(defun egaf-market-ui--fmt-signed-compact (v)
  "Format signed capital flow V in compact `亿/万' units."
  (if (not (numberp v))
      "—"
    (let ((sgn (if (> v 0) "+" "")))
      (cond
       ((>= (abs v) 1e8) (format "%s%.2f亿" sgn (/ v 1e8)))
       ((>= (abs v) 1e4) (format "%s%.0f万" sgn (/ v 1e4)))
       (t (format "%s%.0f" sgn v))))))

(defun egaf-market-ui--fmt-share-change (raw)
  "Format F9 shareholder delta string or number RAW into compact Chinese units."
  (let ((s (string-trim (format "%s" (or raw "不变")))))
    (if (or (string-empty-p s) (member s '("不变" "新进")))
        (if (string-empty-p s) "不变" s)
      (let ((clean (replace-regexp-in-string "," "" s)))
        (if (string-match-p "\\`[-+]?[0-9]+\\(?:\\.[0-9]+\\)?\\'" clean)
            (let ((n (string-to-number clean)))
              (cond
               ((< (abs n) 1.0) "不变")
               ((>= (abs n) 1e8) (format "%+.2f亿" (/ n 1e8)))
               ((>= (abs n) 1e4) (format "%+.1f万" (/ n 1e4)))
               (t (format "%+.0f" n))))
          s)))))

(defun egaf-market-ui--trunc-tile-text (str avail-px font-size)
  "Truncate STR to fit inside AVAIL-PX at FONT-SIZE using CJK visual widths."
  (let* ((s (or str ""))
         (unit-px (* (float font-size) 0.56))
         (budget (max 2 (floor (/ (max 12.0 (- avail-px 10.0)) unit-px))))
         (used 0)
         (idx 0)
         (len (length s)))
    (while (and (< idx len)
                (let ((cw (if (> (aref s idx) 127) 2 1)))
                  (when (<= (+ used cw) budget)
                    (setq used (+ used cw)
                          idx (1+ idx))
                    t))))
    (if (>= idx len)
        s
      (concat (substring s 0 (max 1 (1- idx))) "…"))))

(defun egaf-market-ui--short-code (sym)
  "Return crisp uppercase ticker display code for canonical SYM."
  (let ((s (or sym "")))
    (cond
     ((string-prefix-p "yh_" s) (substring s 3))
     ((string-prefix-p "nf_" s) (substring s 3))
     ((string-prefix-p "hf_" s) (substring s 3))
     ((string-prefix-p "hk" s) (concat (substring s 2) ".HK"))
     ((string-match "\\`\\(sh\\|sz\\|bj\\)\\([0-9]+\\)\\'" s)
      (concat (match-string 2 s) "." (upcase (match-string 1 s))))
     (t (upcase s)))))

;;;; Navigation, Watchlist Toggle, Omnibox Search & Isolated Paper Actions

(defun egaf-market-ui-switch-tab (app tab)
  "Switch APP to workspace TAB and trigger on-demand data loading."
  (when (fboundp 'egaf-market-ui-close-hover-preview-card)
    (egaf-market-ui-close-hover-preview-card app t))
  (let ((cur (egaf-untracked (egaf-get app :tab 'terminal))))
    (when (and (eq tab 'settings) (not (eq cur 'settings)))
      (egaf-set app :prev-tab cur)))
  (egaf-set app :tab tab)
  (pcase tab
    ('screener
     (unless (egaf-untracked (egaf-get app :scr-data))
       (egaf-market-api-load-screener app)))
     ('f9
     (let ((sym (egaf-untracked (egaf-get app :selected-symbol)))
           (cur (egaf-untracked (egaf-get app :f9-data))))
       (unless (and cur (equal (plist-get cur :symbol) sym))
         (egaf-market-api-load-f9 app sym))
       (when (and (eq (egaf-untracked (egaf-get app :f9-mode)) 'pk)
                  (null (egaf-untracked (egaf-get app :pk-data))))
         (egaf-market-api-load-pk app))))
    ('options
     (unless (egaf-untracked (egaf-get app :opt-chain))
       (egaf-market-api-load-options app)))
    ('review
     (unless (egaf-untracked (egaf-get app :review-data))
       (egaf-market-api-load-review app)))))

(defun egaf-market-ui-set-chart-layout (app layout)
  "Switch APP `看盘' chart stage to LAYOUT (`1x1', `1x2', `2x2', or `mtf')."
  (let* ((eff (if (memq layout '(1x1 1x2 2x2 mtf)) layout '1x1))
         (sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
         (per (or (egaf-untracked (egaf-get app :period)) "1D"))
         (wl-syms (delq nil (mapcar (lambda (r) (plist-get r :symbol))
                                    (egaf-untracked (egaf-get app :watchlist)))))
         (cur-gs (copy-sequence (or (egaf-untracked (egaf-get app :grid-symbols))
                                    '("sh601899" "hk00700" "yh_NVDA" "sh000300"))))
         (pool (delete-dups (append (list sym) cur-gs wl-syms
                                    '("sh601899" "hk00700" "yh_NVDA" "sh000300"))))
         (seeded (list (or (nth 0 pool) sym)
                       (or (nth 1 pool) "hk00700")
                       (or (nth 2 pool) "yh_NVDA")
                       (or (nth 3 pool) "sh000300"))))
    (egaf-batch
      (egaf-set app :chart-layout eff)
      (egaf-set app :grid-focus 0)
      (when (memq eff '(1x2 2x2))
        (egaf-set app :grid-symbols seeded)))
    (pcase eff
      ('1x2
       (dotimes (i 2)
         (egaf-market-api-load-grid-cell app i (nth i seeded) per)))
      ('2x2
       (dotimes (i 4)
         (egaf-market-api-load-grid-cell app i (nth i seeded) per)))
      ('mtf
       (egaf-market-api-load-grid-cell app 0 sym "1d")
       (egaf-market-api-load-grid-cell app 1 sym "1D")
       (egaf-market-api-load-grid-cell app 2 sym "1W")))))

(defun egaf-market-ui-cycle-chart-layout (app)
  "Cycle `看盘' chart grid layout across `1x1' -> `1x2' -> `2x2' -> `mtf'."
  (let* ((order '(1x1 1x2 2x2 mtf))
         (cur (or (egaf-untracked (egaf-get app :chart-layout)) '1x1))
         (idx (or (cl-position cur order) 0))
         (nxt (nth (mod (1+ idx) (length order)) order)))
    (egaf-market-ui-set-chart-layout app nxt)))

(defun egaf-market-ui-toggle-ruler (app)
  "Toggle K-line two-bar range ruler (`区间测距尺') or clear active measurement."
  (let ((act (egaf-untracked (egaf-get app :ruler-active)))
        (ra (egaf-untracked (egaf-get app :ruler-a))))
    (egaf-batch
      (if (or act ra)
          (progn
            (egaf-set app :ruler-active nil)
            (egaf-set app :ruler-a nil)
            (egaf-set app :ruler-b nil))
        (egaf-set app :ruler-active t)
        (egaf-set app :ruler-a nil)
        (egaf-set app :ruler-b nil)
        (egaf-ui-notify app "测距已开启: 依次点击两根 K 线测量区间涨幅/振幅 (或按住 Shift 点击)"
                     :variant 'info :duration 2.2 :placement 'top-center)))))


(defun egaf-market-ui--session-status (market)
  "Compute real-time exchange session `(LABEL . STATE)' for MARKET string."
  (let* ((cn-tm (decode-time nil 28800))
         (cn-dow (nth 6 cn-tm))
         (cn-min (+ (* 60 (nth 2 cn-tm)) (nth 1 cn-tm)))
         (cn-wkday (and (>= cn-dow 1) (<= cn-dow 5)))
         (mon (nth 4 cn-tm))
         (us-dst (and (>= mon 4) (<= mon 10)))
         (et-tm (decode-time nil (if us-dst -14400 -18000)))
         (et-dow (nth 6 et-tm))
         (et-min (+ (* 60 (nth 2 et-tm)) (nth 1 et-tm)))
         (et-wkday (and (>= et-dow 1) (<= et-dow 5))))
    (pcase (or market "CN")
      ((or "CN" "CN-IDX" "CBOND")
       (cond
        ((not cn-wkday) '("已休市" . closed))
        ((< cn-min 555) '("盘前待开" . pre))
        ((and (>= cn-min 555) (< cn-min 565)) '("集合竞价" . pre))
        ((and (>= cn-min 565) (< cn-min 570)) '("待开盘" . pre))
        ((or (and (>= cn-min 570) (<= cn-min 690))
             (and (>= cn-min 780) (<= cn-min 900)))
         '("交易中" . open))
        ((and (> cn-min 690) (< cn-min 780)) '("午间休市" . rest))
        (t '("已收盘" . closed))))
      ("HK"
       (cond
        ((not cn-wkday) '("已休市" . closed))
        ((< cn-min 540) '("盘前待开" . pre))
        ((and (>= cn-min 540) (< cn-min 570)) '("竞价时段" . pre))
        ((or (and (>= cn-min 570) (<= cn-min 720))
             (and (>= cn-min 780) (<= cn-min 960)))
         '("交易中" . open))
        ((and (> cn-min 720) (< cn-min 780)) '("午间休市" . rest))
        (t '("已收盘" . closed))))
      ("US"
       (cond
        ((not et-wkday) '("美股休市" . closed))
        ((and (>= et-min 240) (< et-min 570)) '("美股盘前" . pre))
        ((and (>= et-min 570) (< et-min 960)) '("美股盘中" . open))
        ((and (>= et-min 960) (< et-min 1200)) '("美股盘后" . rest))
        (t '("美股休市" . closed))))
      ("FUT"
       (cond
        ((and cn-wkday (or (and (>= cn-min 540) (<= cn-min 900))
                           (>= cn-min 1260)))
         '("期货交易" . open))
        ((and (memq cn-dow '(2 3 4 5 6)) (<= cn-min 150))
         '("夜盘交易" . open))
        (t '("期货休市" . closed))))
      ("FX"
       (if (memq cn-dow '(0 6)) '("周末休市" . closed) '("24H连续" . open)))
      (_ '("实时行情" . rest)))))

(cl-defun egaf-market-ui--meta-label (text &key id (variant 'neutral) (size 10.5)
                                           font weight style (ellipsis nil))
  "Render read-only status or metadata TEXT without button fill or border.
Reserves boxes and borders strictly for interactive controls."
  (let* ((st (or style (egaf-use-style)))
         (col (pcase variant
                ('accent  (egaf-style-get st :accent))
                ('success (egaf-style-get st :success))
                ('warning (egaf-style-get st :warning))
                ('danger  (egaf-style-get st :danger))
                ('info    (egaf-style-get st :accent))
                ('muted   (egaf-style-get st :text-muted))
                (_        (egaf-style-get st :text-secondary))))
         (wt (or weight
                 (if (memq variant '(neutral muted)) 'normal 'medium))))
    (egaf-text text :id id :size (float size) :font font :weight wt
               :color col :ellipsis ellipsis)))

(defun egaf-market-ui--meta-sep (st &optional height)
  "Render a subtle 1px hairline vertical divider for read-only metadata."
  (egaf-box :width 1.0 :height (float (or height 10.5)) :flex-shrink 0.0
            :bg (egaf-style-get st :border-strong)))


(defun egaf-market-ui-toggle-settings (app)
  "Open or close interactive Settings workspace on APP."
  (if (eq (egaf-untracked (egaf-get app :tab)) 'settings)
      (egaf-market-ui-switch-tab
       app (or (egaf-untracked (egaf-get app :prev-tab)) 'terminal))
    (egaf-market-ui-switch-tab app 'settings)
    (egaf-market-api-db-stats app)
    (egaf-market-api-data-sync-status app)
    (egaf-market-api-ai-refresh-status app)))

(cl-defun egaf-market-ui-open-ticket (app &key symbol side price order-kind)
  "Switch to isolated `模拟盘' tab and populate order ticket on APP."
  (let* ((kl (egaf-untracked (egaf-get app :kline)))
         (q (plist-get kl :quote))
         (sym (or symbol (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
         (px (or price
                 (and (equal sym (plist-get q :symbol)) (plist-get q :last)))))
    (egaf-batch
      (egaf-set app :tab 'paper)
      (egaf-set app :ticket-symbol sym)
      (when side (egaf-set app :ticket-side side))
      (when order-kind (egaf-set app :ticket-kind order-kind))
      (when (numberp px)
        (egaf-set app :ticket-price (egaf-market-ui--fmt-price px)))
      (let ((cw (nth 2 (or (egaf-layout-rect app 'mkt-toolbar) '(0 0 1240 42)))))
        (when (< cw 920)
          (egaf-set app :ticket-drawer-open t))))))

(defun egaf-market-ui--in-watchlist-p (app sym)
  "Return non-nil when canonical SYM is in APP's reactive `:watchlist'."
  (and (stringp sym)
       (not (null (cl-find sym (egaf-get app :watchlist)
                           :test #'equal
                           :key (lambda (r) (plist-get r :symbol)))))))

(defun egaf-market-ui-toggle-watchlist (app &optional symbol on-done)
  "Add or remove SYMBOL from APP's watchlist and invoke optional ON-DONE."
  (let ((sym (or symbol (egaf-untracked (egaf-get app :selected-symbol))))
        (client (egaf-untracked (egaf-get app :client))))
    (when (and client (stringp sym) (not (string-empty-p sym)))
      (egaf-market-api-call
       client "watchlist_toggle" (list :symbol sym)
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if ok
               (let ((in-wl (plist-get data :in_watchlist))
                     (wl (plist-get data :watchlist)))
                 (when wl (egaf-set app :watchlist wl))
                 (when (functionp on-done)
                   (funcall on-done in-wl wl))
                 (egaf-ui-notify app (format "%s: %s"
                                          (if in-wl "★ 已加入自选" "已移出自选")
                                          (egaf-market-ui--short-code
                                           (or (plist-get data :symbol) sym)))
                              :variant 'info :placement 'top-center))
             (egaf-ui-notify app (format "自选更新失败: %s" err)
                          :variant 'warning :placement 'top-center))))))))

(defun egaf-market-ui-submit-search (app &optional text add-watchlist)
  "Resolve search query TEXT on APP and load its real-time chart."
  (let ((q (string-trim (or text (egaf-untracked (egaf-get app :query)) ""))))
    (unless (string-empty-p q)
      (let* ((client (egaf-untracked (egaf-get app :client)))
             (per (egaf-untracked (egaf-get app :period "1D")))
             (adj (egaf-untracked (egaf-get app :adj "qfq")))
             (gen (and (egaf-market-client-p client)
                       (cl-incf (egaf-market-client-kline-gen client)))))
        (if add-watchlist
            (egaf-market-api-call
             client "watchlist_add" (list :symbol q :period per :adj adj)
             (lambda (ok data err)
               (when (and (egaf-live-p app)
                          (or (null gen) (= gen (egaf-market-client-kline-gen client))))
                 (if ok
                     (let ((rsym (or (plist-get data :active_symbol)
                                     (plist-get (plist-get data :kline) :symbol)
                                     q)))
                       (egaf-set app :query "")
                       (egaf-market-api-apply-dashboard app data nil gen)
                       (egaf-set app :tab 'terminal)
                       (egaf-market-api-stream-subscribe app rsym per adj)
                       (egaf-ui-notify app (format "★ 已加入自选: %s"
                                                (or (plist-get (plist-get data :kline) :name) q))
                                    :variant 'success :placement 'top-center))
                   (egaf-ui-notify app (format "未找到标的 %s: %s" q err)
                                :variant 'warning :placement 'top-center)))))
          (egaf-market-api-call
           client "kline" (list :symbol q :period per :adj adj :days 360)
           (lambda (ok data err)
             (when (and (egaf-live-p app)
                        (or (null gen) (= gen (egaf-market-client-kline-gen client))))
               (if ok
                   (let ((sym (or (plist-get data :symbol) q)))
                     (egaf-market-api--cache-put
                      client (egaf-market-api--kline-cache-key app sym per adj)
                      (copy-sequence data))
                     (egaf-batch
                       (egaf-set app :query "")
                       (egaf-set app :tab 'terminal)
                       (egaf-set app :chart-offset 0)
                       (egaf-set app :chart-offset-float 0.0)
                       (egaf-set app :selected-symbol sym)
                       (egaf-set app :ticket-symbol sym)
                       (egaf-market-api-sync-live-kline app data))
                     (egaf-market-api-stream-subscribe app sym per adj))
                 (egaf-ui-notify app (format "未找到标的 %s: %s" q err)
                              :variant 'warning :placement 'top-center))))))))))


(defun egaf-market-ui-submit-order (app)
  "Validate paper/plan/broker order inputs on APP and open confirmation modal."
  (let* ((sym (string-trim (or (egaf-untracked (egaf-get app :ticket-symbol)) "")))
         (side (egaf-untracked (egaf-get app :ticket-side 'long)))
         (kind (egaf-untracked (egaf-get app :ticket-kind 'paper)))
         (qty-s (string-trim (or (egaf-untracked (egaf-get app :ticket-qty)) "")))
         (px-s (string-trim (or (egaf-untracked (egaf-get app :ticket-price)) "")))
         (stop-s (string-trim (or (egaf-untracked (egaf-get app :ticket-stop)) "")))
         (tgt-s (string-trim (or (egaf-untracked (egaf-get app :ticket-target)) "")))
         (reason (string-trim (or (egaf-untracked (egaf-get app :ticket-reason)) "")))
         (qty (string-to-number qty-s))
         (px (and (not (string-empty-p px-s)) (string-to-number px-s)))
         (stop (and (not (string-empty-p stop-s)) (> (string-to-number stop-s) 0)
                    (string-to-number stop-s)))
         (tgt (and (not (string-empty-p tgt-s)) (> (string-to-number tgt-s) 0)
                   (string-to-number tgt-s))))
    (cond
     ((string-empty-p sym)
      (egaf-ui-notify app "请先输入或选择标的" :variant 'warning :placement 'top-center))
     ((<= qty 0)
      (egaf-ui-notify app "委托数量必须大于 0" :variant 'warning :placement 'top-center))
     (t
      (let* ((side-lbl (if (eq side 'short) "卖出 / 做空" "买入 / 做多"))
             (kind-lbl (pcase kind
                         ('longport "长桥 LongPort 实盘委托")
                         ('plan "本地条件计划单")
                         (_ "本地模拟撮合成交")))
             (est (if (and px (> px 0)) (format " · 预估金额 %.2f" (* px qty)) ""))
             (stop-info (if stop (format " · 止损 %g" stop) "")))
        (egaf-ui-confirm
         app
         :title (format "确认提交%s？" kind-lbl)
         :subtitle (format "%s  %s  数量 %g  价格 %s%s%s"
                           (egaf-market-ui--short-code sym) side-lbl qty
                           (if (and px (> px 0)) (format "%g" px) "市价")
                           est stop-info)
         :confirm-label (if (eq kind 'longport) "确认实盘发单" "确认提交")
         :danger (eq kind 'longport)
         :on-confirm
         (lambda ()
           (let ((client (egaf-untracked (egaf-get app :client))))
             (egaf-market-api-call
              client "place_order"
              (list :symbol sym :side (symbol-name side) :order_kind (symbol-name kind)
                    :qty qty :price px :stop stop :target tgt :reason reason)
              (lambda (ok data err)
                (when (egaf-live-p app)
                  (if ok
                      (progn
                        (when-let* ((pf (plist-get data :portfolio)))
                          (egaf-set app :portfolio pf))
                        (egaf-set app :ticket-drawer-open nil)
                        (egaf-ui-notify app (format "%s已提交: %s %g" kind-lbl sym qty)
                                     :variant 'success :placement 'top-center))
                    (egaf-ui-notify app (format "下单失败: %s" err)
                                 :variant 'danger :placement 'top-center)))))))))))))

(defun egaf-market-ui-prompt-close-position (app pos)
  "Confirm and close active position plist POS on APP."
  (when pos
    (let* ((sym (plist-get pos :symbol))
           (nm (or (plist-get pos :name) sym))
           (qty (or (plist-get pos :qty) 0))
           (last (or (plist-get pos :last) (plist-get pos :entry) 0))
           (pnl (or (plist-get pos :pnl) 0.0)))
      (egaf-ui-confirm
       app
       :title (format "确认平仓 %s (%s)？" nm (egaf-market-ui--short-code sym))
       :subtitle (format "持仓数量 %g · 按现价 %s 全平 · 预计结算盈亏 %s%.2f"
                         qty (egaf-market-ui--fmt-price last)
                         (if (>= pnl 0) "+" "") pnl)
       :confirm-label "确认平仓"
       :on-confirm
       (lambda ()
         (let ((client (egaf-untracked (egaf-get app :client))))
           (egaf-market-api-call
            client "close_position"
            (list :id (plist-get pos :id) :symbol sym :exit_price last)
            (lambda (ok data err)
              (when (egaf-live-p app)
                (if ok
                    (progn
                      (when-let* ((pf (plist-get data :portfolio)))
                        (egaf-set app :portfolio pf))
                      (egaf-ui-notify app (format "已平仓 %s，实现盈亏 %+.2f"
                                               nm (or (plist-get data :pnl) pnl))
                                   :variant 'success :placement 'top-center))
                  (egaf-ui-notify app (format "平仓失败: %s" err)
                               :variant 'danger :placement 'top-center)))))))))))



;;;; Shared GPU Hover Readout Tooltip Primitive

(defun egaf-market-ui--hover-tooltip-cmds (st x y w h lines &optional line-x pad-t pad-b)
  "Return GPU vector commands for a crisp vertical guide and multi-line tooltip.
LINES is a list of `(TEXT COLOR WEIGHT)' tuples drawn inside a floating pill
automatically positioned left or right of X inside bounds W x H."
  (let* ((cmds nil)
         (nfont (egaf-market-ui--num-font st))
         (bg (egaf-style-get st :surface))
         (bd (egaf-style-get st :border-strong))
         (accent (egaf-style-get st :accent))
         (n (length lines))
         (lh 14.5)
         (pad-x 8.0)
         (pad-y 5.0)
         (max-chars (apply #'max 8 (mapcar (lambda (it)
                                             (let ((s (or (car it) "")))
                                               (+ (length s)
                                                  (cl-count-if (lambda (ch) (> ch 127)) s))))
                                           lines)))
         (tw (min (- w 16.0) (max 96.0 (+ (* 2.0 pad-x) (* max-chars 6.2)))))
         (th (+ (* 2.0 pad-y) (* n lh)))
         (gx (float (or line-x x)))
         (tx (if (> (+ gx 10.0 tw) (- w 4.0))
                 (max 4.0 (- gx tw 10.0))
               (min (- w tw 4.0) (+ gx 10.0))))
         (ty (max 4.0 (min (- h th 4.0) (- (float y) (* 0.5 th))))))
    (when (and (numberp line-x) (numberp pad-t) (numberp pad-b))
      (push (list :line :x1 gx :y1 (float pad-t) :x2 gx :y2 (float pad-b)
                  :stroke (egaf-color-alpha accent 0.55) :line-width 1.0)
            cmds))
    (push (list :rect :x tx :y ty :w tw :h th :radius 4.0
                :fill (egaf-color-alpha bg 0.94)
                :stroke bd :line-width 1.0)
          cmds)
    (cl-loop
     for it in lines for i from 0
     for txt = (or (nth 0 it) "")
     for col = (or (nth 1 it) (egaf-style-get st :text))
     for wt = (or (nth 2 it) 'normal) do
     (push (list :text :x (+ tx pad-x) :y (+ ty pad-y (* i lh) (* 0.5 lh))
                 :text txt :size 9.8 :font nfont :weight wt
                 :color col :valign 'middle)
           cmds))
    (nreverse cmds)))

;;;; Unified Keyboard List Navigation (`j' / `k' / `RET')

(defvar egaf-market-ui--hovered-bar-ymd nil
  "Zero-overhead `(APP . YYYY-MM-DD)' cell tracking hovered daily K-line bar.")

(declare-function egaf-market-ui-open-hist-intraday-modal "egaf-market-ui-modals"
                  (app symbol date-ymd))
(declare-function egaf-market-ui-open-group-manager "egaf-market-ui-modals"
                  (app &optional initial-group-id))

(defun egaf-market-ui-open-in-terminal-with-queue (app symbol &optional title-or-rows rows-or-title)
  "Open SYMBOL in `看盘' terminal and attach contextual browse queue."
  (when (and (egaf-live-p app) (stringp symbol) (not (string-empty-p symbol)))
    (let* ((title (if (stringp title-or-rows)
                      title-or-rows
                    (and (stringp rows-or-title) rows-or-title)))
           (rows (if (stringp title-or-rows)
                     rows-or-title
                   title-or-rows))
           (clean-rows
            (and (listp rows)
                 (cl-remove-if-not
                  (lambda (r)
                    (let ((s (and (listp r) (plist-get r :symbol))))
                      (and (stringp s) (not (string-empty-p s)))))
                  rows))))
      (egaf-batch
        (when (and title (>= (length clean-rows) 2))
          (egaf-set app :browse-queue
                    (list :title title :rows clean-rows)))
        (egaf-set app :tab 'terminal))
      (egaf-market-api-select-symbol app symbol))))

(defun egaf-market-ui--active-table-rows-and-key (app)
  "Return `(ROWS KEY-SPEC SEL-STATE-KEY SCROLL-ID ROW-H)' for active workspace."
  (let ((tab (egaf-untracked (egaf-get app :tab 'terminal))))
    (pcase tab
      ('terminal
       (let* ((bq (egaf-untracked (egaf-get app :browse-queue)))
              (qrows (and (consp bq) (plist-get bq :rows))))
         (list (or (and (consp qrows) qrows)
                   (egaf-untracked (egaf-get app :watchlist)))
               :symbol :selected-symbol 'mkt-watch-scroll 35.0)))
      ('screener
       (list (plist-get (egaf-untracked (egaf-get app :scr-data)) :rows) :symbol :scr-selected-sym 'mkt-screener-scroll 31.0))
      ('boards
       (list (egaf-untracked (egaf-get app :sectors)) :code :board-selected-code 'mkt-sectors-scroll 30.0))
      ('options
       (list (plist-get (egaf-untracked (egaf-get app :opt-chain)) :rows) :strike :opt-selected-strike 'mkt-options-scroll 29.0))
      ('review
       (let ((rsub (egaf-untracked (egaf-get app :review-sub 'telegraph)))
             (rdata (egaf-untracked (egaf-get app :review-data))))
         (when (memq rsub '(hotlist limitup lhb calendar))
           (list (plist-get rdata :rows) :symbol :review-selected-sym 'mkt-review-scroll 31.0))))
      ('paper
       (if (eq (egaf-untracked (egaf-get app :paper-mode 'real)) 'real)
           (list (plist-get (egaf-untracked (egaf-get app :real-holdings)) :items) :symbol :real-selected-sym 'mkt-real-holdings-scroll 33.0)
         (list (plist-get (egaf-untracked (egaf-get app :portfolio)) :positions) :id :selected-pos-id 'mkt-positions-scroll 32.0)))
      (_ nil))))

(defvar egaf-market-ui-hover-select-delay 0.15
  "Fallback dwell debounce seconds when `egaf-market-hover-delay' is unset.")

(defun egaf-market-ui--effective-hover-delay (&optional app direct-p)
  "Return clamped hover dwell delay (`0.05..2.0' seconds) for APP."
  (let ((raw (min 2.0
                  (max 0.05
                       (float (or (and (egaf-live-p app)
                                       (numberp (egaf-untracked (egaf-get app :hover-delay)))
                                       (egaf-untracked (egaf-get app :hover-delay)))
                                  (and (boundp 'egaf-market-hover-delay)
                                       (numberp egaf-market-hover-delay)
                                       egaf-market-hover-delay)
                                  egaf-market-ui-hover-select-delay
                                  0.15))))))
    (if (and direct-p (< (abs (- raw 0.15)) 0.005))
        0.09
      raw)))

(defun egaf-market-ui--pointer-in-trailing-action-p (app ev row-ctx)
  "Return non-nil when pointer EV is over trailing action cell of ROW-CTX."
  (let ((guard-w (plist-get row-ctx :trailing-guard-w))
        (anc-id (plist-get row-ctx :anchor-id))
        (px (or (plist-get ev :x) (and (egaf-live-p app) (egaf-app-last-pointer-x app))))
        (lx (plist-get ev :local-x)))
    (and (numberp guard-w) (> guard-w 0)
         (or (let ((ar (and anc-id (egaf-live-p app) (egaf-layout-rect app anc-id))))
               (and (consp ar) (numberp px)
                    (>= (float px) (- (+ (float (nth 0 ar)) (float (nth 2 ar))) (float guard-w)))))
             (let ((er (plist-get ev :rect)))
               (and (consp er) (numberp lx)
                    (>= (float lx) (- (float (nth 2 er)) (float guard-w)))))))))

(defun egaf-market-ui-on-key-event (app ev)
  "Revert temporary `Shift' hover preview immediately when `Shift' is released."
  (when (and (egaf-live-p app)
             (egaf-untracked (egaf-get app :shift-origin-symbol)))
    (let ((etype (plist-get ev :type))
          (ksym (plist-get ev :key-sym))
          (mods (plist-get ev :modifiers)))
      (when (or (and (eq etype 'key-up) (memq ksym '(lshift rshift)))
                (and (memq etype '(key-down key-up))
                     (not (memq 'shift mods))))
        (egaf-market-ui-revert-shift-preview app)))))

(add-hook 'egaf-key-event-hook #'egaf-market-ui-on-key-event)

(declare-function egaf-market-ui-open-hover-preview-card "egaf-market-ui-modals"
                  (app symbol &optional anchor-id placement row))
(declare-function egaf-market-ui-close-hover-preview-card "egaf-market-ui-modals"
                  (&optional app immediate))
(declare-function egaf-market-ui-schedule-hover-preview-close "egaf-market-ui-modals"
                  (app &optional symbol delay))
(declare-function egaf-market-ui-open-ai "egaf-market-ui-ai"
                  (app &optional scope auto-run force))
(declare-function egaf-market-ui-open-alerts "egaf-market-ui-modals"
                  (app &optional default-symbol))
(declare-function egaf-market-ui-open-ticket "egaf-market-ui-portfolio"
                  (app &rest args))

(defvar egaf-market-ui--hover-select-timer nil
  "Active dwell debounce timer for `egaf-market-hover-select-symbol'.")

(defvar egaf-market-ui--hover-select-target nil
  "Pending `(APP . SYMBOL)' currently awaiting hover dwell.")

(defvar egaf-market-ui--last-scroll-ts 0.0
  "Timestamp of latest table scroll event, suppressing accidental hover popups.")

(defun egaf-market-ui--popup-menu-open-p (app)
  "Return non-nil when a context menu (not overflow/preview card) owns popup."
  (and (egaf-live-p app)
       (or (assq :menu (egaf-app-overlays app))
           (and (assq :popup (egaf-app-overlays app))
                (egaf-layout-rect app 'egaf-rt-popup)))))

(defun egaf-market-ui--rect-distance (px py rect)
  "Return Euclidean margin distance from `(PX, PY)' to `(X Y W H)' RECT."
  (if (not (and (consp rect) (>= (length rect) 4)
                (numberp px) (numberp py)))
      nil
    (let* ((rx (float (nth 0 rect)))
           (ry (float (nth 1 rect)))
           (rw (float (nth 2 rect)))
           (rh (float (nth 3 rect)))
           (dx (cond ((< px rx) (- rx px))
                     ((> px (+ rx rw)) (- px (+ rx rw)))
                     (t 0.0)))
           (dy (cond ((< py ry) (- ry py))
                     ((> py (+ ry rh)) (- py (+ ry rh)))
                     (t 0.0))))
      (sqrt (+ (* dx dx) (* dy dy))))))

(defun egaf-market-ui-pointer-near-hover-preview-p (app &optional pad)
  "Return non-nil if APP's live pointer is inside preview card or its anchor."
  (let ((px (and (egaf-live-p app) (egaf-app-last-pointer-x app)))
        (py (and (egaf-live-p app) (egaf-app-last-pointer-y app)))
        (eff-pad (float (or pad 10.0))))
    (if (not (and (numberp px) (numberp py)))
        nil
      (let* ((card-r (egaf-layout-rect app 'mkt-hover-preview-card))
             (anc-id (egaf-untracked (egaf-get app :hover-preview-anchor)))
             (anc-r (and anc-id (egaf-layout-rect app anc-id)))
             (d-card (egaf-market-ui--rect-distance (float px) (float py) card-r))
             (d-anc (egaf-market-ui--rect-distance (float px) (float py) anc-r)))
        (or (and d-card (<= d-card eff-pad))
            (and d-anc (<= d-anc (max 6.0 (* 0.7 eff-pad)))))))))

(defun egaf-market-ui-dismiss-hover-preview-if-outside (app ev)
  "Immediately close hover preview card when click EV lands outside the card."
  (when (and (egaf-live-p app)
             (egaf-untracked (egaf-get app :hover-preview-sym))
             (fboundp 'egaf-market-ui-close-hover-preview-card))
    (let* ((px (or (plist-get ev :x) (egaf-app-last-pointer-x app)))
           (py (or (plist-get ev :y) (egaf-app-last-pointer-y app)))
           (card-r (egaf-layout-rect app 'mkt-hover-preview-card))
           (d-card (and (numberp px) (numberp py)
                        (egaf-market-ui--rect-distance (float px) (float py) card-r))))
      (unless (and d-card (<= d-card 4.0))
        (egaf-market-ui-close-hover-preview-card app t)))))

(defun egaf-market-ui-note-table-scroll (&optional app)
  "Record table wheel scroll activity and dismiss any pending hover preview."
  (setq egaf-market-ui--last-scroll-ts (float-time))
  (egaf-market-ui-cancel-hover-select)
  (when (and app (fboundp 'egaf-market-ui-close-hover-preview-card))
    (egaf-market-ui-close-hover-preview-card app t)))

(defun egaf-market-ui-cancel-hover-select (&optional symbol-only)
  "Cancel pending hover dwell timer (optionally matching SYMBOL-ONLY)."
  (when (or (null symbol-only)
            (equal (cdr-safe egaf-market-ui--hover-select-target) symbol-only))
    (when (timerp egaf-market-ui--hover-select-timer)
      (cancel-timer egaf-market-ui--hover-select-timer))
    (setq egaf-market-ui--hover-select-timer nil
          egaf-market-ui--hover-select-target nil)))

(defun egaf-market-ui-commit-shift-preview (app)
  "Lock in the currently previewed symbol on APP so releasing `Shift' keeps it."
  (when (and (egaf-live-p app)
             (egaf-untracked (egaf-get app :shift-origin-symbol)))
    (egaf-batch
      (egaf-set app :shift-origin-symbol nil)
      (egaf-set app :shift-origin-name nil)
      (egaf-set app :shift-origin-snapshot nil))))

(defun egaf-market-ui-revert-shift-preview (app)
  "Restore pre-`Shift' committed symbol snapshot on APP when revert is active."
  (when (egaf-live-p app)
    (when-let* ((orig-sym (egaf-untracked (egaf-get app :shift-origin-symbol)))
                (snap (egaf-untracked (egaf-get app :shift-origin-snapshot))))
      (egaf-market-ui-cancel-hover-select)
      (let ((cur-sym (egaf-untracked (egaf-get app :selected-symbol)))
            (per (or (plist-get snap :period)
                     (egaf-untracked (egaf-get app :period))
                     "1D"))
            (adj (or (plist-get snap :adj)
                     (egaf-untracked (egaf-get app :adj))
                     "qfq"))
            (orig-ovls (plist-get snap :overlays)))
        (egaf-batch
          (egaf-set app :shift-origin-symbol nil)
          (egaf-set app :shift-origin-name nil)
          (egaf-set app :shift-origin-snapshot nil)
          (unless (equal cur-sym orig-sym)
            (egaf-set app :selected-symbol orig-sym)
            (egaf-set app :committed-symbol orig-sym)
            (egaf-set app :kline (plist-get snap :kline))
            (egaf-set app :kline-bars (plist-get snap :kline-bars))
            (egaf-set app :live-quote (plist-get snap :live-quote))
            (egaf-set app :live-f5 (plist-get snap :live-f5))
            (egaf-set app :stock-brief (plist-get snap :stock-brief))
            (egaf-set app :overlays-owner orig-sym)
            (egaf-set app :overlay-anchor-day (plist-get snap :overlay-anchor-day))
            (egaf-set app :overlays orig-ovls)
            (egaf-set app :overlay-symbol (plist-get (car orig-ovls) :symbol))
            (egaf-set app :overlay-label (plist-get (car orig-ovls) :label))
            (egaf-set app :overlay-kline (plist-get (car orig-ovls) :kline))
            (egaf-set app :overlay-auto-p (plist-get (car orig-ovls) :auto-p))
            (egaf-set app :f5-loading nil)))
        (unless (equal cur-sym orig-sym)
          (egaf-market-api-ai-on-symbol-switch app orig-sym)
          (egaf-market-api-stream-subscribe app orig-sym per adj)
          (run-hook-with-args 'egaf-market-data-hook app))))))

(defun egaf-market-ui-check-pointer-modifiers (app ev)
  "Revert temporary `Shift' preview and enforce hover-card spatial bounds on APP."
  (when (egaf-live-p app)
    (let ((etype (plist-get ev :type))
          (px (or (plist-get ev :x) (egaf-app-last-pointer-x app)))
          (py (or (plist-get ev :y) (egaf-app-last-pointer-y app))))
      (cond
       ((eq etype 'hover-leave)
        (egaf-market-ui-cancel-hover-select)
        (when (and (egaf-untracked (egaf-get app :hover-preview-sym))
                   (not (egaf-market-ui--popup-menu-open-p app))
                   (fboundp 'egaf-market-ui-close-hover-preview-card))
          (egaf-market-ui-close-hover-preview-card app t)))
       ((and (numberp px) (numberp py)
             (egaf-untracked (egaf-get app :hover-preview-sym))
             (not (egaf-market-ui--popup-menu-open-p app)))
        ;; Deterministic geometric bounds watchdog: never allow `#mkt-hover-preview-card'
        ;; to stay stuck when pointer leaves both the anchor row and the preview card!
        (let* ((card-r (egaf-layout-rect app 'mkt-hover-preview-card))
               (anc-id (egaf-untracked (egaf-get app :hover-preview-anchor)))
               (anc-r (and anc-id (egaf-layout-rect app anc-id)))
               (d-card (egaf-market-ui--rect-distance (float px) (float py) card-r))
               (d-anc (egaf-market-ui--rect-distance (float px) (float py) anc-r))
               (min-d (cond ((and d-card d-anc) (min d-card d-anc))
                            (d-card d-card)
                            (d-anc d-anc)
                            (t nil))))
          (cond
           ;; Pointer moved clearly away (> 48dp) onto chart/toolbar -> dismiss in 0ms!
           ((and min-d (> min-d 48.0))
            (when (fboundp 'egaf-market-ui-close-hover-preview-card)
              (egaf-market-ui-close-hover-preview-card app t)))
           ;; Pointer exited both rects into transit margin -> arm close timer if not armed
           ((and min-d (> min-d 8.0))
            (when (and (fboundp 'egaf-market-ui-schedule-hover-preview-close)
                       (not (and (boundp 'egaf-market-ui--hover-preview-close-timer)
                                 (timerp egaf-market-ui--hover-preview-close-timer))))
              (egaf-market-ui-schedule-hover-preview-close app nil 0.16)))))))
      (when (and (egaf-untracked (egaf-get app :shift-origin-symbol))
                 (or (eq etype 'hover-leave)
                     (not (memq 'shift (plist-get ev :modifiers)))))
        (egaf-market-ui-revert-shift-preview app)))))

(defun egaf-market-ui-handle-item-hover (app symbol entered-p &optional ev row-ctx)
  "Handle dual-track `Shift + hover' chart switch and unshifted hover preview.
ROW-CTX plist supports `:on-select-fn', `:allow-unshifted', `:anchor-id',
`:placement', and `:row'."
  (let* ((mods (plist-get ev :modifiers))
         (shift-p (not (null (memq 'shift mods))))
         (on-sel (plist-get row-ctx :on-select-fn))
         (allow-unshifted (plist-get row-ctx :allow-unshifted)))
    (if (not entered-p)
        (progn
          (egaf-market-ui-cancel-hover-select symbol)
          (when (and (not shift-p)
                     (egaf-live-p app)
                     (egaf-untracked (egaf-get app :shift-origin-symbol)))
            (egaf-market-ui-revert-shift-preview app))
          (when (and allow-unshifted
                     (fboundp 'egaf-market-ui-schedule-hover-preview-close))
            (egaf-market-ui-schedule-hover-preview-close app symbol 0.22)))
      (when (and (egaf-live-p app)
                 (stringp symbol)
                 (not (string-empty-p symbol))
                 (not (assq :modal (egaf-app-overlays app)))
                 (not (egaf-market-ui--pointer-in-trailing-action-p app ev row-ctx)))
        (cond
         ;; Track 1: `Shift + Hover' explicit zero-click main-chart switch
         ((and shift-p (egaf-untracked (egaf-get app :shift-hover-select t)))
          (egaf-market-ui-cancel-hover-select)
          (when (fboundp 'egaf-market-ui-close-hover-preview-card)
            (egaf-market-ui-close-hover-preview-card app t))
          (let ((cur-sym (egaf-untracked (egaf-get app :selected-symbol))))
            (unless (equal symbol cur-sym)
              (when (and (egaf-untracked (egaf-get app :shift-hover-revert nil))
                         (null (egaf-untracked (egaf-get app :shift-origin-symbol)))
                         (stringp cur-sym)
                         (not (string-empty-p cur-sym)))
                (let* ((lq (egaf-untracked (egaf-get app :live-quote)))
                       (kl (egaf-untracked (egaf-get app :kline)))
                       (onm (or (plist-get lq :name)
                                (plist-get (plist-get kl :quote) :name)
                                (plist-get kl :name)
                                cur-sym)))
                  (egaf-batch
                    (egaf-set app :shift-origin-symbol cur-sym)
                    (egaf-set app :shift-origin-name onm)
                    (egaf-set app :shift-origin-snapshot
                              (list :symbol cur-sym
                                    :period (egaf-untracked (egaf-get app :period))
                                    :adj (egaf-untracked (egaf-get app :adj))
                                    :kline kl
                                    :kline-bars (egaf-untracked (egaf-get app :kline-bars))
                                    :live-quote lq
                                    :live-f5 (egaf-untracked (egaf-get app :live-f5))
                                    :stock-brief (egaf-untracked (egaf-get app :stock-brief))
                                    :overlays (egaf-untracked (egaf-get app :overlays))
                                    :overlay-anchor-day (egaf-untracked (egaf-get app :overlay-anchor-day)))))))
              (if (functionp on-sel)
                  (funcall on-sel symbol)
                (egaf-market-api-select-symbol app symbol)))))
         ;; Track 2: Unshifted Hover (first revert any active Shift-revert anchor, then optional preview/direct)
         (t
          (when (egaf-untracked (egaf-get app :shift-origin-symbol))
            (egaf-market-ui-revert-shift-preview app))
          (when (and allow-unshifted
                     (not (egaf-market-ui--popup-menu-open-p app))
                     (> (- (float-time) egaf-market-ui--last-scroll-ts) 0.28))
            (let ((hov-mode (egaf-untracked (egaf-get app :hover-select-symbol nil))))
              (cond
               ((eq hov-mode 'preview)
                (egaf-market-ui-cancel-hover-select)
                (when (fboundp 'egaf-market-ui-open-hover-preview-card)
                  (let ((anc (plist-get row-ctx :anchor-id))
                        (plc (plist-get row-ctx :placement))
                        (rpl (plist-get row-ctx :row)))
                    (setq egaf-market-ui--hover-select-target (cons app symbol)
                          egaf-market-ui--hover-select-timer
                          (run-at-time
                           (egaf-market-ui--effective-hover-delay app) nil
                           (lambda ()
                             (setq egaf-market-ui--hover-select-timer nil
                                   egaf-market-ui--hover-select-target nil)
                             (when (and (egaf-live-p app)
                                        (eq (egaf-untracked
                                             (egaf-get app :hover-select-symbol nil))
                                            'preview)
                                        (not (let ((top (egaf-popup-active)))
                                               (and top (eq (egaf-popup-scrim-app top) app))))
                                        (not (egaf-market-ui--popup-menu-open-p app))
                                        (not (assq :modal (egaf-app-overlays app)))
                                        ;; Verify live `egaf-app-last-pointer-x/y' is still over `anc'
                                        (or (null anc)
                                            (let* ((px (egaf-app-last-pointer-x app))
                                                   (py (egaf-app-last-pointer-y app))
                                                   (ar (and (numberp px) (numberp py)
                                                            (egaf-layout-rect app anc)))
                                                   (d (and ar
                                                           (egaf-market-ui--rect-distance
                                                            (float px) (float py) ar))))
                                              (or (null d) (<= d 10.0)))))
                               (egaf-market-ui-open-hover-preview-card
                                app symbol anc plc rpl))))))))
               ((and (eq hov-mode t)
                     (eq allow-unshifted t)
                     (not (equal symbol (egaf-untracked (egaf-get app :selected-symbol)))))
                (egaf-market-ui-cancel-hover-select)
                (setq egaf-market-ui--hover-select-target (cons app symbol)
                      egaf-market-ui--hover-select-timer
                      (run-at-time
                       (egaf-market-ui--effective-hover-delay app t) nil
                       (lambda ()
                         (setq egaf-market-ui--hover-select-timer nil
                               egaf-market-ui--hover-select-target nil)
                         (when (and (egaf-live-p app)
                                    (eq (egaf-untracked
                                         (egaf-get app :hover-select-symbol nil))
                                        t)
                                    (not (assq :menu (egaf-app-overlays app)))
                                    (not (assq :modal (egaf-app-overlays app)))
                                    (not (equal symbol
                                                (egaf-untracked
                                                 (egaf-get app :selected-symbol)))))
                           (if (functionp on-sel)
                               (funcall on-sel symbol)
                             (egaf-market-api-select-symbol app symbol))))))))))))))))

(defun egaf-market-ui-schedule-hover-select (app symbol entered-p &optional on-select-fn ev allow-unshifted)
  "Backward-compatible wrapper routing to `egaf-market-ui-handle-item-hover'."
  (egaf-market-ui-handle-item-hover
   app symbol entered-p ev
   (list :on-select-fn on-select-fn
         :allow-unshifted (if (null ev) t allow-unshifted))))

(defun egaf-market-ui-stock-action-menu-items (app sym &optional name row)
  "Build stock management menu items shared by right-click and preview card."
  (let* ((nm (or (and (stringp name) (not (string-empty-p name)) name)
                 (plist-get row :name)
                 (egaf-market-api-lookup-symbol-name sym)
                 sym))
         (groups (egaf-untracked (egaf-get app :watchlist-groups)))
         (in-wl (egaf-market-ui--in-watchlist-p app sym)))
    (append
     `((,(format "✦ AI 深度诊股 %s" nm)
        ,(lambda (_e)
           (when (fboundp 'egaf-market-ui-close-hover-preview-card)
             (egaf-market-ui-close-hover-preview-card app t))
           (egaf-market-api-select-symbol app sym)
           (egaf-market-ui-open-ai app "stock" t t)))
       ,@(when in-wl
           (let ((top-p (egaf-market-api-pinned-top-p app sym)))
             `((,(if top-p
                     (format "✓ 取消置顶 %s" nm)
                   (format "⊤ 置顶 %s 到自选顶部 (排序冻结)" nm))
                ,(lambda (_e) (egaf-market-api-watchlist-pin-top app sym))))))
       (,(format "%s底栏盯盘 (%s)"
                 (if (member sym (egaf-untracked (egaf-get app :pinned-symbols)))
                     "✓ 取消钉选"
                   "📌 钉选到")
                 nm)
        ,(lambda (_e)
           (let ((pinned-now (egaf-market-api-toggle-pin-symbol app sym)))
             (egaf-ui-notify
              app (format "%s: %s"
                          (if pinned-now "📌 已钉选到底栏右侧" "已取消底栏钉选")
                          nm)
              :variant 'info :duration 1.6 :placement 'top-center))))
       (,(format "%s顶部行情栏 (%s)"
                 (if (member sym (egaf-untracked (egaf-get app :benchmark-symbols)))
                     "✓ 移出"
                   "📌 固定到")
                 nm)
        ,(lambda (_e)
           (if (member sym (egaf-untracked (egaf-get app :benchmark-symbols)))
               (egaf-market-api-remove-benchmark app sym)
             (egaf-market-api-add-benchmark app sym))))
       (,(format "查看 %s F9 深度资料" nm)
        ,(lambda (_e)
           (when (fboundp 'egaf-market-ui-close-hover-preview-card)
             (egaf-market-ui-close-hover-preview-card app t))
           (egaf-market-api-select-symbol app sym)
           (egaf-market-ui-switch-tab app 'f9))
        :icon info)
       (,(format "⚡ 设置 %s 到价/异动预警…" nm)
        ,(lambda (_e)
           (when (fboundp 'egaf-market-ui-close-hover-preview-card)
             (egaf-market-ui-close-hover-preview-card app t))
           (egaf-market-ui-open-alerts app sym))
        :icon plus)
       (,(format "✎ 打开 %s Org 投研笔记" nm)
        ,(lambda (_e)
           (when (fboundp 'egaf-market-open-note)
             (egaf-market-open-note sym))))
       (,(format "在模拟盘买入 %s" nm)
        ,(lambda (_e)
           (when (fboundp 'egaf-market-ui-close-hover-preview-card)
             (egaf-market-ui-close-hover-preview-card app t))
           (egaf-market-ui-open-ticket app :symbol sym :side 'long
                                       :price (plist-get row :last)))))
     (when groups
       (cons 'separator
             (mapcar
              (lambda (g)
                (let* ((gid (plist-get g :id))
                       (gnm (or (plist-get g :name) "分组"))
                       (in-g (member sym (plist-get g :symbols))))
                  (list (format "%s 分组「%s」"
                                (if in-g "✓ 移出" "+ 移入") gnm)
                        (lambda (_e)
                          (egaf-market-api-group-toggle-sym app gid sym)))))
              groups)))
     (when (fboundp 'egaf-market-ui-open-group-manager)
       `(("⊞ 管理自选分组与批量移入…"
          ,(lambda (_e)
             (when (fboundp 'egaf-market-ui-close-hover-preview-card)
               (egaf-market-ui-close-hover-preview-card app t))
             (egaf-market-ui-open-group-manager app)))))
     `(separator
       (,(if in-wl "从自选列表移除" "+ 加入自选列表")
        ,(lambda (_e) (egaf-market-ui-toggle-watchlist app sym))
        :icon ,(if in-wl 'close 'plus) :danger ,in-wl)))))

(defun egaf-market-ui-build-overlay-menu-items (app &optional sym)
  "Build multi-target board, benchmark & stock comparison menu items."
  (let* ((eff-sym (or sym (egaf-untracked (egaf-get app :selected-symbol))))
         (ov-owner (egaf-untracked (egaf-get app :overlays-owner)))
         (ov-ok (or (null ov-owner) (equal ov-owner eff-sym)))
         (ovls (and ov-ok (egaf-untracked (egaf-get app :overlays))))
         (active-set (make-hash-table :test #'equal))
         (raw-br (egaf-untracked (egaf-get app :stock-brief)))
         (br (and (consp raw-br)
                  (or (null eff-sym)
                      (equal (plist-get raw-br :symbol) eff-sym))
                  raw-br))
         (raw-f5 (egaf-untracked (egaf-get app :live-f5)))
         (f5 (and (consp raw-f5)
                  (or (null eff-sym)
                      (equal (plist-get raw-f5 :symbol) eff-sym))
                  raw-f5))
         (raw-lq (egaf-untracked (egaf-get app :live-quote)))
         (lq (and (consp raw-lq)
                  (equal (plist-get raw-lq :symbol) eff-sym)
                  raw-lq))
         (wl-row (and eff-sym
                      (cl-find eff-sym (egaf-untracked (egaf-get app :watchlist))
                               :test #'equal :key (lambda (r) (plist-get r :symbol)))))
         (ind-bds (plist-get br :industry_boards))
         (con-bds (seq-take (plist-get br :concept_boards) 4))
         (seen-codes (make-hash-table :test #'equal))
         (board-items nil))
    (when (and (null br) eff-sym
               (not (egaf-untracked (egaf-get app :brief-loading nil))))
      (ignore-errors (egaf-market-api-load-stock-brief app eff-sym)))
    (dolist (o ovls)
      (when-let* ((os (plist-get o :symbol)))
        (puthash os t active-set)))
    (when-let* ((legacy-s (and ov-ok (egaf-untracked (egaf-get app :overlay-symbol)))))
      (puthash legacy-s t active-set))
    (dolist (bd ind-bds)
      (let ((bc (string-trim (or (plist-get bd :code) "")))
            (bn (string-trim (or (plist-get bd :name) "")))
            (lv (or (plist-get bd :level_label)
                    (and (stringp (plist-get bd :level)) (plist-get bd :level))
                    "所属行业")))
        (when (and (string-match-p "\\`[Bb][Kk][0-9]\\{4\\}\\'" bc)
                   (not (string-empty-p bn))
                   (not (gethash (downcase bc) seen-codes)))
          (puthash (downcase bc) t seen-codes)
          (let* ((bkey (downcase bc))
                 (blbl bn)
                 (on-p (gethash bkey active-set)))
            (push (list (format "%s叠加%s：%s (%s)"
                                (if on-p "✓ " "  ") lv blbl (upcase bc))
                        (lambda (_e) (egaf-market-api-toggle-overlay app bkey blbl)))
                  board-items)))))
    (when-let* ((leader (plist-get br :leader_peer))
                (lsym (plist-get leader :symbol))
                (lnm (or (plist-get leader :name) lsym)))
      (when (and (stringp lsym) (not (string-empty-p lsym))
                 (not (equal lsym (or sym (egaf-untracked (egaf-get app :selected-symbol)))))
                 (not (gethash lsym seen-codes)))
        (puthash lsym t seen-codes)
        (let ((lpct (plist-get leader :change_pct))
              (on-p (gethash lsym active-set)))
          (push (list (format "%s叠加同板块领涨：%s (%s)"
                              (if on-p "✓ " "  ") lnm (egaf-market-ui--fmt-pct lpct))
                      (lambda (_e) (egaf-market-api-toggle-overlay app lsym lnm)))
                board-items))))
    (when (null board-items)
      (let* ((f5-bc (string-trim (or (plist-get f5 :industry_code) "")))
             (f5-bn (string-trim (or (plist-get f5 :industry)
                                     (plist-get lq :industry)
                                     (plist-get wl-row :industry)
                                     "")))
             (sec-hit (and (not (string-empty-p f5-bn))
                           (cl-find-if
                            (lambda (s)
                              (and (equal (plist-get s :name) f5-bn)
                                   (string-match-p "\\`[Bb][Kk][0-9]\\{4\\}\\'"
                                                   (or (plist-get s :code) ""))))
                            (egaf-untracked (egaf-get app :sectors)))))
             (eff-bc (cond ((string-match-p "\\`[Bb][Kk][0-9]\\{4\\}\\'" f5-bc) f5-bc)
                           (sec-hit (plist-get sec-hit :code))
                           (t ""))))
        (when (and (not (string-empty-p eff-bc)) (not (string-empty-p f5-bn)))
          (let* ((bkey (downcase eff-bc))
                 (blbl f5-bn)
                 (on-p (gethash bkey active-set)))
            (puthash bkey t seen-codes)
            (push (list (format "%s叠加所属行业：%s (%s)"
                                (if on-p "✓ " "  ") blbl (upcase eff-bc))
                        (lambda (_e) (egaf-market-api-toggle-overlay app bkey blbl)))
                  board-items)))))
    (dolist (bd con-bds)
      (let ((bc (string-trim (or (plist-get bd :code) "")))
            (bn (string-trim (or (plist-get bd :name) ""))))
        (when (and (string-match-p "\\`[Bb][Kk][0-9]\\{4\\}\\'" bc)
                   (not (string-empty-p bn))
                   (not (gethash (downcase bc) seen-codes)))
          (puthash (downcase bc) t seen-codes)
          (let* ((bkey (downcase bc))
                 (blbl bn)
                 (on-p (gethash bkey active-set)))
            (push (list (format "%s叠加关联概念：%s (%s)"
                                (if on-p "✓ " "  ") blbl (upcase bc))
                        (lambda (_e) (egaf-market-api-toggle-overlay app bkey blbl)))
                  board-items)))))
    (setq board-items (nreverse board-items))
    (append
     (when (consp ovls)
       (let* ((per (or (egaf-untracked (egaf-get app :period)) "1D"))
              (kline-p (not (member per '("1d" "5d"))))
              (align (or (egaf-untracked (egaf-get app :overlay-align)) 'locked))
              (anc-d (egaf-untracked (egaf-get app :overlay-anchor-day)))
              (vis-d (egaf-market-api-current-visible-start-day app)))
         (append
          (mapcar
           (lambda (o)
             (let* ((osym (plist-get o :symbol))
                    (olbl (or (plist-get o :label)
                              (plist-get (plist-get o :kline) :name)
                              osym)))
               (list (format "✓ 已叠加：%s  [点击移除]" olbl)
                     (lambda (_e) (egaf-market-api-remove-overlay app osym)))))
           ovls)
          (when kline-p
            (append
             (when (and (eq align 'locked) vis-d (not (equal vis-d anc-d)))
               `((,(format "◎ 将锁定基准重置到当前左端 (%s)" vis-d)
                  ,(lambda (_e)
                     (let ((nd (egaf-market-api-reset-overlay-anchor app vis-d)))
                       (egaf-ui-notify
                        app (format "已将对比 0%% 基准日锁定为 %s" (or nd vis-d))
                        :variant 'info :duration 1.8 :placement 'top-center))))))
             `((,(format "%s基准：锁定起点日 0%%（放大缩小不跳动）%s"
                         (if (eq align 'locked) "✓ " "  ")
                         (if (and (eq align 'locked) anc-d) (format " [%s]" anc-d) ""))
                ,(lambda (_e)
                   (egaf-market-api-reset-overlay-anchor
                    app (or (egaf-untracked (egaf-get app :overlay-anchor-day))
                            (egaf-market-api-current-visible-start-day app)))))
               (,(format "%s基准：最新收盘对齐（末日交汇，缩放不跳）"
                         (if (eq align 'latest) "✓ " "  "))
                ,(lambda (_e)
                   (egaf-set app :overlay-align 'latest)
                   (egaf-market-api-save-settings-async app)))
               (,(format "%s基准：屏幕首日动态 0%%（随左端重算）"
                         (if (eq align 'visible-start) "✓ " "  "))
                ,(lambda (_e)
                   (egaf-set app :overlay-align 'visible-start)
                   (egaf-market-api-save-settings-async app))))))
          `((,(if (> (length ovls) 1)
                  (format "× 清空全部 %d 项叠加对比" (length ovls))
                "× 清空当前叠加对比")
             ,(lambda (_e) (egaf-market-api-load-overlay app nil))
             :icon close :danger t)
            separator))))
     (let* ((cur-auto (egaf-untracked (egaf-get app :auto-overlay)))
            (set-auto
             (lambda (target-mode)
               (let ((nxt (unless (eq (egaf-untracked (egaf-get app :auto-overlay))
                                      target-mode)
                            target-mode)))
                 (egaf-set app :auto-overlay nxt)
                 (egaf-market-api-save-settings app)
                 (egaf-market-api--maybe-auto-overlay
                  app (egaf-untracked (egaf-get app :selected-symbol))
                  (egaf-untracked (egaf-get app :stock-brief)))))))
       (append board-items
               (when board-items '(separator))
               `((,(format "%s切股自动叠加：所属行业指数"
                           (if (eq cur-auto 'industry) "✓ " "  "))
                  ,(lambda (_e) (funcall set-auto 'industry)))
                 (,(format "%s切股自动叠加：同板块领涨热股"
                           (if (eq cur-auto 'leader) "✓ " "  "))
                  ,(lambda (_e) (funcall set-auto 'leader)))
                 (,(format "%s切股自动叠加：行业指数 + 领涨热股"
                           (if (eq cur-auto 'both) "✓ " "  "))
                  ,(lambda (_e) (funcall set-auto 'both)))
                 separator)))
     (mapcar
      (lambda (spec)
        (let* ((bsym (nth 0 spec))
               (bnm (nth 1 spec))
               (bdesc (nth 2 spec))
               (on-p (gethash bsym active-set)))
          (list (format "%s叠加 %s (%s)" (if on-p "✓ " "  ") bnm bdesc)
                (lambda (_e) (egaf-market-api-toggle-overlay app bsym bnm)))))
      '(("sh000300" "沪深300"    "000300.SH")
        ("sh000001" "上证指数"   "000001.SH")
        ("sz399006" "创业板指"   "399006.SZ")
        ("sh000688" "科创50"     "000688.SH")
        ("hkHSTECH" "恒生科技"   "HSTECH")
        ("yh_^IXIC" "纳斯达克"   "IXIC")
        ("yh_^SOX"  "费城半导体" "SOX")))
     `(separator
       ("追加任意行业板块 / 指数 / 个股叠加对比…"
        ,(lambda (_e)
           (egaf-ui-prompt
            app
            :title "追加叠加行业板块 / 概念 / 指数 / 个股相对走势"
            :subtitle "可同时叠加多条指数、行业板块 (如 BK0478) 或同行个股曲线 (最多 6 条)"
            :placeholder "如 BK0478 / BK0448 / sh000300 / sh600519 / hk00700 / NVDA…"
            :choices '("BK0478 有色金属" "BK0448 通信设备" "BK0475 银行"
                       "sh000852 中证1000" "nf_IF0 沪深300主连" "yh_^SOX 费城半导体")
            :confirm-label "追加叠加"
            :on-submit
            (lambda (cs)
              (let* ((trimmed (string-trim (or cs "")))
                     (parts (split-string trimmed "[ \t]+" t))
                     (raw-code (car parts))
                     (raw-lbl (and (cdr parts) (mapconcat #'identity (cdr parts) " "))))
                (when (and raw-code (not (string-empty-p raw-code)))
                  (egaf-market-api-load-overlay
                   app (egaf-market-api-normalize-symbol-input raw-code) raw-lbl))))))
        :icon plus)))))

(defun egaf-market-ui-step-list (app delta)
  "Move active workspace table selection by DELTA rows and keep it scrolled."
  (when-let* ((spec (egaf-market-ui--active-table-rows-and-key app))
              (rows (nth 0 spec)))
    (let* ((id-key (nth 1 spec))
           (sel-key (nth 2 spec))
           (scroll-id (nth 3 spec))
           (row-h (nth 4 spec))
           (cur (egaf-untracked (egaf-get app sel-key)))
           (n (length rows))
           (wrap-p (egaf-untracked (egaf-get app :scroll-wrap nil)))
           (idx (or (cl-position cur rows :test #'equal :key (lambda (r) (plist-get r id-key))) -1))
           (nxt (cond ((<= n 0) 0)
                      ((< idx 0) (if (>= delta 0) 0 (1- n)))
                      ((and wrap-p (= (abs delta) 1))
                       (mod (+ idx delta n) n))
                      (t (min (1- n) (max 0 (+ idx delta))))))
           (row (nth nxt rows))
           (rid (and row (plist-get row id-key))))
      (when rid
        (cond
         ((eq sel-key :selected-symbol)
          (egaf-market-api-select-symbol app rid))
         ((eq sel-key :scr-selected-sym)
          (egaf-set app sel-key rid)
          (when (egaf-untracked (egaf-get app :screener-preview))
            (egaf-market-api-refresh-screener-preview app rid)))
         (t
          (egaf-set app sel-key rid)))
        (ignore-errors
          (egaf-scroll-into-view app scroll-id nxt row-h))))))

(defun egaf-market-ui-activate-list (app)
  "Activate currently selected row in the active workspace table (`RET')."
  (let ((tab (egaf-untracked (egaf-get app :tab 'terminal))))
    (pcase tab
      ('terminal
       (let ((per (egaf-untracked (egaf-get app :period "1D")))
             (hymd (or (and (eq (car-safe egaf-market-ui--hovered-bar-ymd) app)
                            (cdr egaf-market-ui--hovered-bar-ymd))
                       (egaf-untracked (egaf-get app :chart-hover-ymd))))
             (sym (egaf-untracked (egaf-get app :selected-symbol))))
         (if (and (not (member per '("1d" "5d")))
                  (stringp hymd)
                  (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\'" hymd)
                  (fboundp 'egaf-market-ui-open-hist-intraday-modal))
             (egaf-market-ui-open-hist-intraday-modal app sym hymd)
           (egaf-market-ui-switch-tab app 'f9))))
      ('screener
       (let* ((sdata (egaf-untracked (egaf-get app :scr-data)))
              (rows (plist-get sdata :rows))
              (sym (or (egaf-untracked (egaf-get app :scr-selected-sym))
                       (plist-get (car rows) :symbol)))
              (bname (egaf-untracked (egaf-get app :scr-board-name)))
              (preset (egaf-untracked (egaf-get app :scr-preset "cn_inflow")))
              (qtitle (cond ((and (stringp bname) (not (string-empty-p bname)))
                             (format "板块:%s" bname))
                            ((equal preset "all_cn") "全部A股")
                            (t "选股结果"))))
         (when sym
           (egaf-market-ui-open-in-terminal-with-queue app sym qtitle rows))))
      ('review
       (let* ((rsub (egaf-untracked (egaf-get app :review-sub 'telegraph)))
              (rows (plist-get (egaf-untracked (egaf-get app :review-data)) :rows))
              (sym (or (egaf-untracked (egaf-get app :review-selected-sym))
                       (plist-get (car rows) :symbol)))
              (qtitle (pcase rsub
                        ('hotlist "人气热榜")
                        ('limitup "涨停复盘")
                        ('lhb "龙虎榜")
                        (_ "复盘列表"))))
         (when sym
           (egaf-market-ui-open-in-terminal-with-queue app sym qtitle rows))))
      ('boards
       (when-let* ((bcode (egaf-untracked (egaf-get app :board-selected-code)))
                   (sec (cl-find bcode (egaf-untracked (egaf-get app :sectors))
                                 :test #'equal :key (lambda (r) (plist-get r :code)))))
         (egaf-set app :tab 'screener)
         (egaf-market-api-load-screener
          app (list :board_code (plist-get sec :code) :board_name (plist-get sec :name)))))
      ('paper
       (let ((sym (if (eq (egaf-untracked (egaf-get app :paper-mode 'real)) 'real)
                      (egaf-untracked (egaf-get app :real-selected-sym))
                    (when-let* ((pid (egaf-untracked (egaf-get app :selected-pos-id)))
                                (pos (cl-find pid (plist-get (egaf-untracked (egaf-get app :portfolio)) :positions)
                                              :test #'equal :key (lambda (p) (plist-get p :id)))))
                      (plist-get pos :symbol)))))
         (when sym
           (egaf-set app :tab 'terminal)
           (egaf-market-api-select-symbol app sym)))))))

(provide 'egaf-market-ui-core)
;;; egaf-market-ui-core.el ends here
