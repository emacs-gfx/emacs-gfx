;;; egaf-market-ui.el --- Institutional market, F5/F9 research & charting UI -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Eastmoney / Choice / TradingView-grade multi-market research, screening, and
;; charting workstation built declaratively on EGAF:
;; - Research-first layout (zero order-ticket clutter on default charting view;
;;   paper trading & conditional plans isolated into their own `模拟盘' tab).
;; - Pane-local responsive width adaptation so watchlists, quote headers, F5
;;   order books, and tables never clip at narrow or split-window widths.
;; - Full 10-period charting (`分时', `5日', `5m/15m/30m/60m', `日K/周K/月K/季K')
;;   with `前复权/不复权/后复权', `MA/BOLL/EMA' overlays, and `VOL/MACD/KDJ/RSI'
;;   sub-charts at 60 FPS.
;; - `F5' 5-level order book, weibi meter, tick-by-tick prints & capital flow.
;; - `选股' multi-factor Eastmoney stock screener & sector constituent browser.
;; - `F9' deep company fundamentals, GPU revenue/profit charts, business
;;   segments, 15-day capital flow, top-10 shareholders, and announcements.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egaf-market-api)

(declare-function egaf-market-dom-format-watch "egaf-market-dom" (row idx))
(declare-function egaf-market-dom-commit-watch "egaf-market-dom" (app diff &optional rollback))
(declare-function egaf-market-dom-format-plan "egaf-market-dom" (row idx))
(declare-function egaf-market-dom-commit-plans "egaf-market-dom" (app diff &optional rollback))
(declare-function egaf-market-dom-format-real-holding "egaf-market-dom" (row idx))
(declare-function egaf-market-dom-commit-real-holdings "egaf-market-dom" (app diff &optional rollback))
(declare-function egaf-market-configure-broker "egaf-market" ())
(declare-function egaf-market--bootstrap "egaf-market" (app &optional force-probe))
(declare-function egaf-market-export-report "egaf-market-emacs" (&optional buffer))
(declare-function egaf-market-open-note "egaf-market-emacs" (&optional symbol date-anchor))

;;;; Financial Terminal Typography Presets

(defconst egaf-market-ui-font-presets
  '((quant
     :label "JetBrains+思源"
     :menu "量化黑体 · JetBrains Mono + 思源黑体 (推荐)"
     :font-sans "Source Han Sans SC, PingFang SC, Inter, sans-serif"
     :font-mono "JetBrains Mono, Source Han Sans SC, PingFang SC, monospace")
    (pragmata
     :label "Pragmata+苹方"
     :menu "紧凑极客 · PragmataPro 窄幅高密度 + 苹方"
     :font-sans "PragmataPro, PingFang SC, Source Han Sans SC, sans-serif"
     :font-mono "PragmataPro, PingFang SC, monospace")
    (wenkai
     :label "Pragmata+文楷"
     :menu "温润雅致 · PragmataPro 数字 + 霞鹜文楷"
     :font-sans "PragmataPro, LXGW WenKai, PingFang SC, sans-serif"
     :font-mono "PragmataPro, LXGW WenKai Mono, PingFang SC, monospace")
    (system
     :label "SF Tabular"
     :menu "系统原生 · SF Pro 等宽数字 + 苹方"
     :font-sans "PingFang SC, -apple-system, sans-serif"
     :font-mono "tabular"))
  "Curated typography stacks pairing aligned numerals with crisp CJK text.")

(defun egaf-market-ui--num-font (st)
  "Return aligned numeric font stack from active style ST."
  (or (egaf-style-get st :font-mono) "tabular"))

(defun egaf-market-ui-font-overrides (preset)
  "Return `:font-sans' and `:font-mono' override plist for PRESET."
  (let ((pl (cdr (or (assq preset egaf-market-ui-font-presets)
                     (assq 'quant egaf-market-ui-font-presets)))))
    (list :font-sans (plist-get pl :font-sans)
          :font-mono (plist-get pl :font-mono))))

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
  (let ((pl (cdr (or (assq preset egaf-market-ui-font-presets)
                     (assq 'quant egaf-market-ui-font-presets)))))
    (or (plist-get pl :label) "字体")))

(defun egaf-market-ui-apply-font-preset (app preset &optional quiet)
  "Apply typography and cobalt accent overrides for PRESET live on APP."
  (let* ((eff (if (assq preset egaf-market-ui-font-presets) preset 'quant))
         (pl (cdr (assq eff egaf-market-ui-font-presets)))
         (dark-p (egaf-market-ui--dark-palette-p app))
         (ovr (egaf-market-ui-style-overrides eff dark-p)))
    (egaf-set app :font-preset eff)
    (egaf-set-style app :overrides ovr)
    (unless quiet
      (egaf-market-api-save-settings app)
      (egaf-ui-notify app (format "已切换字体: %s" (plist-get pl :menu))
                   :variant 'info :placement 'top-center))
    eff))

(defun egaf-market-ui-set-theme (app theme)
  "Set APP visual theme to THEME (`emacs', `dark', or `light') and persist."
  (let* ((eff (if (memq theme '(emacs dark light)) theme 'emacs))
         (preset (egaf-untracked (egaf-get app :font-preset 'quant))))
    (egaf-set app :theme eff)
    (egaf-set-palette app eff)
    (egaf-set-style app :overrides
                    (egaf-market-ui-style-overrides
                     preset (egaf-market-ui--dark-palette-p app eff)))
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
  "Render a calm, symmetrical institutional toggle or filter pill."
  (let* ((s (or st (egaf-use-style)))
         (dark-p (egaf-style-get s :dark))
         (gold-col (if dark-p "#fbbf24" "#d97706"))
         (bg (cond
              ((and gold active) (egaf-color-alpha gold-col 0.15))
              (active (if dark-p
                          (egaf-color-alpha "#ffffff" 0.13)
                        "#ffffff"))
              (filled-idle (egaf-style-get s :surface-2))
              (t nil)))
         (bd (cond
              ((and gold active) (egaf-color-alpha gold-col 0.42))
              (active (if dark-p
                          (egaf-color-alpha "#ffffff" 0.18)
                        (egaf-color-alpha "#0f172a" 0.16)))
              (filled-idle (egaf-style-get s :border-subtle))
              (t nil)))
         (fg (cond
              ((and gold active) gold-col)
              (active (egaf-style-get s :text))
              (t (egaf-style-get s :text-secondary)))))
    (egaf-hstack
     :key key :id id
     :height height :padding (list 0 pad-x) :gap 5.0 :radius radius
     :align 'center :justify 'center :flex-shrink 0.0 :no-stretch t
     :cursor 'hand :tooltip tooltip
     :bg bg
     :border (when bd (list 1.0 bd))
     :shadow (when (and active (not dark-p) (not gold))
               '(:x 0.0 :y 0.5 :blur 1.5 :color "#00000012"))
     :hover (unless active (list :bg (egaf-style-get s :surface-hover)))
     :on-click on-click
     :on-context-menu on-context-menu
     (when dot
       (egaf-shape 'circle :width 5.5 :height 5.5 :r 2.75
                   :fill (or dot-color
                             (if active
                                 (egaf-style-get s :accent)
                               (egaf-style-get s :text-muted)))))
     (egaf-text label :size font-size :font font :align 'center
                :weight (if active 'bold 'medium)
                :color fg :ellipsis nil))))

(cl-defun egaf-market-ui--period-tab (label &key id key active
                                            (height 22.0) (pad-x 7.0)
                                            (font-size 10.5) font tooltip on-click st)
  "Render a period or preset tab with a 2dp cobalt indicator bar."
  (let* ((s (or st (egaf-use-style)))
         (dark-p (egaf-style-get s :dark))
         (acc (egaf-style-get s :accent))
         (bg (when active
               (if dark-p
                   (egaf-color-alpha "#ffffff" 0.10)
                 (egaf-color-alpha acc 0.09)))))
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
                :color (if active (egaf-style-get s :text)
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

(defun egaf-market-ui--fmt-price (v)
  "Format price V cleanly according to magnitude."
  (cond
   ((not (numberp v)) "—")
   ((>= (abs v) 1000.0) (format "%.2f" v))
   ((>= (abs v) 10.0) (format "%.2f" v))
   ((>= (abs v) 1.0) (format "%.3f" v))
   (t (format "%.4f" v))))

(defun egaf-market-ui--fmt-pct (v)
  "Format signed percentage V."
  (if (numberp v)
      (format "%s%.2f%%" (if (> v 0) "+" "") v)
    "—"))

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
      (egaf-popup-open
       :name 'egaf-market-alerts
       :scrim-app app
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when mock-p 'mock)
       :headless (egaf-headless-p app)
       :placement 'center
       :width 620
       :height 432
       :input-id 'mkt-alert-px-input
       :state (list :symbol sym
                    :name nm
                    :last cur-px
                    :custom-price (if (> cur-px 0) (egaf-market-ui--fmt-price cur-px) "")
                    :alerts (egaf-untracked (egaf-get app :alerts)))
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
                (als (egaf-get papp :alerts))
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
                       (egaf-market-api-alert-add app psym kind val pnm "" sync-fn))))))
           (egaf-vstack :width 'fill :height 'fill
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border-strong))
                        :radius 8.0 :overflow 'hidden
             ;; Header
             (egaf-hstack :width 'fill :height 40.0 :padding '(0 14) :justify 'between :align 'center
                          :bg (egaf-style-get st :surface-chrome)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :gap 8.0 :align 'center
                 (egaf-text "⚡ 实时到价与异动预警中心" :size 13.0 :weight 'bold
                            :color (egaf-style-get st :text))
                 (egaf-ui-badge (format "%d 条规则" (length als)) :variant 'accent :size 'xs :style st))
               (egaf-ui-button "关闭 ESC" :id 'mkt-al-close :variant 'ghost :size 'xs
                            :on-click (lambda (_e)
                                        (when-let* ((pop (egaf-popup-active)))
                                          (egaf-popup-close pop)))))
             ;; Quick Add Panel for Current Symbol
             (egaf-vstack :width 'fill :padding '(10 14) :gap 8.0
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
                      "+3% 突破" :id 'mkt-al-up3 :st st :filled-idle t :height 22.0 :pad-x 8.0
                      :on-click (lambda (_e)
                                  (egaf-market-api-alert-add
                                   app psym "price_above"
                                   (string-to-number (format "%.2f" (* ppx 1.03)))
                                   pnm "突破+3%" sync-fn))))
                   (when (> ppx 0)
                     (egaf-market-ui--chip
                      "-3% 跌破" :id 'mkt-al-dn3 :st st :filled-idle t :height 22.0 :pad-x 8.0
                      :on-click (lambda (_e)
                                  (egaf-market-api-alert-add
                                   app psym "price_below"
                                   (string-to-number (format "%.2f" (* ppx 0.97)))
                                   pnm "跌破-3%" sync-fn))))
                   (egaf-market-ui--chip
                    "日涨 ≥ 5%" :id 'mkt-al-pct5 :st st :filled-idle t :height 22.0 :pad-x 8.0
                    :on-click (lambda (_e)
                                (egaf-market-api-alert-add
                                 app psym "pct_above" 5.0 pnm "异动大涨" sync-fn)))
                   (egaf-market-ui--chip
                    "日跌 ≤ -5%" :id 'mkt-al-pctn5 :st st :filled-idle t :height 22.0 :pad-x 8.0
                    :on-click (lambda (_e)
                                (egaf-market-api-alert-add
                                 app psym "pct_below" -5.0 pnm "异动急跌" sync-fn)))))
               (egaf-hstack :width 'fill :gap 8.0 :align 'center
                 (egaf-ui-input :bind :custom-price :id 'mkt-alert-px-input
                             :width 180.0 :placeholder "输入目标触发价…")
                 (egaf-ui-button "+ 设突破预警 (≥)" :id 'mkt-al-add-above
                              :variant 'primary :size 'xs
                              :on-click (lambda (_e) (funcall add-custom "price_above")))
                 (egaf-ui-button "+ 设跌破预警 (≤)" :id 'mkt-al-add-below
                              :variant 'secondary :size 'xs
                              :on-click (lambda (_e) (funcall add-custom "price_below")))))
             ;; Active & Triggered Alerts List
             (egaf-scroll :key 'mkt-alerts-scroll :id 'mkt-alerts-scroll :scroll-id 'mkt-alerts-scroll
                          :width 'fill :flex 1.0 :padding '(8 12)
               (if (null als)
                   (egaf-box :width 'fill :height 180.0 :align 'center :justify 'center
                     (egaf-text "暂无预警规则 · 可上方一键创建，或在 K 线图任意价位右键直接设预警"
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
                           (ath (plist-get al :threshold))
                           (en (plist-get al :enabled))
                           (trig (plist-get al :triggered))
                           (tat (or (plist-get al :triggered_at) ""))
                           (up-k (member akind '("price_above" "pct_above")))
                           (cond-s (pcase akind
                                     ("price_below" (format "现价 ≤ %s" (egaf-market-ui--fmt-price ath)))
                                     ("pct_above"   (format "日涨幅 ≥ +%.2f%%" (or ath 0.0)))
                                     ("pct_below"   (format "日跌幅 ≤ %.2f%%" (or ath 0.0)))
                                     (_             (format "现价 ≥ %s" (egaf-market-ui--fmt-price ath))))))
                      (egaf-hstack :key (format "al-row-%s" aid)
                                   :width 'fill :height 34.0 :padding '(0 10) :gap 8.0 :radius 4.0
                                   :align 'center
                                   :bg (if trig
                                           (egaf-color-alpha (egaf-style-get st :warning) 0.12)
                                         (egaf-style-get st :surface-2))
                                   :border (list 1.0 (if trig
                                                         (egaf-color-alpha (egaf-style-get st :warning) 0.45)
                                                       (egaf-style-get st :border-subtle)))
                        (egaf-hstack :width 142.0 :gap 5.0 :align 'center :cursor 'hand
                                     :on-click (lambda (_e)
                                                 (when-let* ((pop (egaf-popup-active)))
                                                   (egaf-popup-close pop))
                                                 (egaf-set app :tab 'terminal)
                                                 (egaf-market-api-select-symbol app asym))
                          (egaf-text anm :size 11.5 :weight 'bold
                                     :color (egaf-style-get st :text) :ellipsis t)
                          (egaf-text (egaf-market-ui--short-code asym) :size 9.5 :font nfont
                                     :color (egaf-style-get st :text-muted)))
                        (egaf-text cond-s :width 132.0 :size 11.0 :font nfont :weight 'bold
                                   :color (if up-k up-col dn-col))
                        (egaf-text (cond (trig (format "⚡ 已触发 %s" tat))
                                         (en "● 监控中")
                                         (t "已暂停"))
                                   :flex 1.0 :size 10.5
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
               (egaf-text "轮询期间自动比对全市场最新价，触发时推送桌面通知与画布提醒"
                          :size 10.0 :color (egaf-style-get st :text-muted))
               (egaf-ui-button "清理已触发" :id 'mkt-al-clear-trig :variant 'ghost :size 'xs
                            :on-click (lambda (_e)
                                        (egaf-market-api-alerts-clear-triggered app sync-fn)))))))))))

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
        ((and (>= cn-min 555) (< cn-min 565)) '("集合竞价" . pre))
        ((and (>= cn-min 565) (< cn-min 570)) '("待开盘" . pre))
        ((or (and (>= cn-min 570) (<= cn-min 690))
             (and (>= cn-min 780) (<= cn-min 900)))
         '("● 交易中" . open))
        ((and (> cn-min 690) (< cn-min 780)) '("午间休市" . rest))
        (t '("已收盘" . closed))))
      ("HK"
       (cond
        ((not cn-wkday) '("已休市" . closed))
        ((and (>= cn-min 540) (< cn-min 570)) '("竞价时段" . pre))
        ((or (and (>= cn-min 570) (<= cn-min 720))
             (and (>= cn-min 780) (<= cn-min 960)))
         '("● 交易中" . open))
        ((and (> cn-min 720) (< cn-min 780)) '("午间休市" . rest))
        (t '("已收盘" . closed))))
      ("US"
       (cond
        ((not et-wkday) '("美股休市" . closed))
        ((and (>= et-min 240) (< et-min 570)) '("美股盘前" . pre))
        ((and (>= et-min 570) (< et-min 960)) '("● 美股盘中" . open))
        ((and (>= et-min 960) (< et-min 1200)) '("美股盘后" . rest))
        (t '("美股休市" . closed))))
      ("FUT"
       (cond
        ((and cn-wkday (or (and (>= cn-min 540) (<= cn-min 900))
                           (>= cn-min 1260)))
         '("● 期货交易" . open))
        ((and (memq cn-dow '(2 3 4 5 6)) (<= cn-min 150))
         '("● 夜盘交易" . open))
        (t '("期货休市" . closed))))
      ("FX"
       (if (memq cn-dow '(0 6)) '("周末休市" . closed) '("● 24H连续" . open)))
      (_ '("实时行情" . rest)))))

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
             :anchor-window src-win
             :palette pal
             :aesthetic 'modern
             :style-overrides ovr
             :backend (when mock-p 'mock)
             :headless (egaf-headless-p app)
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
                 (egaf-ui-badge (format "锚点 %s" pdt) :variant 'accent :size 'xs :style st))
               (egaf-ui-button "关闭 ESC" :id 'mkt-note-close :variant 'ghost :size 'xs
                            :on-click (lambda (_e)
                                        (when-let* ((pop (egaf-popup-active)))
                                          (egaf-popup-close pop)))))
             (egaf-vstack :width 'fill :padding '(10 14) :gap 8.0
                          :bg (egaf-style-get st :bg-subtle)
                          :border-bottom (list 1.0 (egaf-style-get st :border))
               (egaf-hstack :width 'fill :justify 'between :align 'center :gap 6.0 :wrap t
                 (egaf-hstack :gap 5.0 :align 'center
                   (egaf-text "标签:" :size 10.5 :color (egaf-style-get st :text-muted))
                   (mapcar
                    (lambda (tg)
                      (egaf-market-ui--chip
                       tg :id (intern (format "mkt-nt-tag-%s" tg))
                       :st st :active (equal ptag tg) :filled-idle t
                       :height 21.0 :pad-x 8.0 :font-size 10.0
                       :on-click (lambda (_e) (egaf-set papp :tag tg))))
                    '("建仓逻辑" "业绩催化" "技术突破" "风险跟踪")))
                 (when (numberp cur-px)
                   (egaf-text (format "快照价 %s (%s)"
                                      (egaf-market-ui--fmt-price cur-px)
                                      (egaf-market-ui--fmt-pct cur-pct))
                              :size 10.5 :font nfont
                              :color (egaf-market-ui--delta-color app st cur-pct))))
               (egaf-ui-textarea :bind :draft :id 'mkt-note-input
                              :width 'fill :height 64.0
                              :placeholder "记录当前盘面逻辑、关键支撑阻力或复盘要点 (自动在对应 K 线标注金色锚点 ●)…")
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
                            (egaf-text (format "● %s" ndt) :size 11.0 :font nfont :weight 'bold
                                       :color (if (egaf-style-get st :dark) "#fbbf24" "#d97706"))
                            (egaf-ui-badge ntg :variant 'neutral :size 'xs :style st)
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

(defun egaf-market-ui-open-announcement-modal (app title date column url body)
  "Open centered EGAF GPU Reader Modal for announcement TITLE on APP.
Displays DATE, COLUMN, optional original URL, and formatted BODY text."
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
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when mock-p 'mock)
       :headless (egaf-headless-p app)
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
               (egaf-ui-badge (or column "公司公告") :variant 'accent :size 'xs :style st)
               (egaf-text (or date "") :size 11.0 :font (egaf-market-ui--num-font st)
                          :color (egaf-style-get st :text-muted)))
             (egaf-hstack :gap 6.0 :align 'center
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
       :anchor-window src-win
       :palette pal
       :aesthetic 'modern
       :style-overrides ovr
       :backend (when mock-p 'mock)
       :headless (egaf-headless-p app)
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
                 (egaf-text "独立存储于 real_holdings.json，自动折算港美汇率"
                            :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-ui-button "保存实盘持仓" :id 'mkt-rh-save :variant 'primary :size 'sm
                              :on-click (lambda (_e) (funcall submit-fn))))))))))))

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
             :anchor-window src-win
             :palette pal
             :aesthetic 'modern
             :style-overrides ovr
             :backend (when mock-p 'mock)
             :headless (egaf-headless-p app)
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
                 (egaf-ui-badge (cond (node-ok "环境就绪")
                                      (inst-busy "安装中…")
                                      (t "需 Node 18+"))
                                :variant (cond (node-ok 'success)
                                               (inst-busy 'info)
                                               (t 'danger))
                                :size 'xs :style st))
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
                                     (run-at-time
                                      0 nil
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
                            (egaf-ui-badge (if sok "连通正常" "不可达")
                                        :variant (if sok 'success 'danger) :size 'xs :style st)))))
                    srcs))))))))))
      (when-let* ((papp (and pop (egaf-popup-app pop))))
        (funcall run-probe papp))
      pop)))

(defun egaf-market-ui-toggle-settings (app)
  "Open or close interactive Settings workspace on APP."
  (if (eq (egaf-untracked (egaf-get app :tab)) 'settings)
      (egaf-market-ui-switch-tab
       app (or (egaf-untracked (egaf-get app :prev-tab)) 'terminal))
    (egaf-market-ui-switch-tab app 'settings)))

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
      (let ((client (egaf-untracked (egaf-get app :client)))
            (per (egaf-untracked (egaf-get app :period "1D")))
            (adj (egaf-untracked (egaf-get app :adj "qfq"))))
        (if add-watchlist
            (egaf-market-api-call
             client "watchlist_add" (list :symbol q :period per :adj adj)
             (lambda (ok data err)
               (when (egaf-live-p app)
                 (if ok
                     (progn
                       (egaf-set app :query "")
                       (egaf-market-api-apply-dashboard app data)
                       (egaf-set app :tab 'terminal)
                       (egaf-ui-notify app (format "★ 已加入自选: %s"
                                                (or (plist-get (plist-get data :kline) :name) q))
                                    :variant 'success :placement 'top-center))
                   (egaf-ui-notify app (format "未找到标的 %s: %s" q err)
                                :variant 'warning :placement 'top-center)))))
          (egaf-market-api-call
           client "kline" (list :symbol q :period per :adj adj :days 360)
           (lambda (ok data err)
             (when (egaf-live-p app)
               (if ok
                   (let ((sym (or (plist-get data :symbol) q)))
                     (egaf-market-api--cache-put
                      client (format "kline:%s:%s:%s" sym per adj) data)
                     (egaf-batch
                       (egaf-set app :query "")
                       (egaf-set app :tab 'terminal)
                       (egaf-set app :chart-offset 0)
                       (egaf-set app :selected-symbol sym)
                       (egaf-set app :ticket-symbol sym)
                       (egaf-set app :kline data)
                       (egaf-set app :kline-bars (plist-get data :bars))))
                 (egaf-ui-notify app (format "未找到标的 %s: %s" q err)
                              :variant 'warning :placement 'top-center))))))))))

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
       :backend (when mock-p 'mock)
       :headless (egaf-headless-p app)
       :width 652
       :height 440
       :top-ratio 0.13
       :item-height 34.0
       :placeholder "输入股票名称、拼音或代码 (如 药明康德 / 茅台 / gzmt / 00700 / TSLA)…"
       :items (lambda () (egaf-market-ui--seed-omnibox-items app))
       :status-fn
       (lambda (q ni searching)
         (cond
          (searching (format "正在全市场实时检索 “%s”…" q))
          ((string-empty-p (string-trim q))
           "当前自选与全球基准速达 (支持沪深/港美/ETF/期货/拼音)")
          (t (format "全市场实时行情匹配 (%d 条)" ni))))
       :right-hint "实时现价 · 涨跌幅"
       :footer-hint "↑↓ 选择 (自动跟随滚动) · ↵ 看实时 K 线(F5) · 点 [F9] 看基本面 · 点 [+自选] 收藏"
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
           (egaf-market-api-call
            client "search_quotes" (list :query q)
            (lambda (ok data _err)
              (funcall done (when ok (plist-get data :items)))))))
       :on-select
       (lambda (row q mode)
         (let ((sym (and row (plist-get row :symbol))))
           (cond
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
            (egaf-box :width 42.0 :height 19.0 :radius 3.0 :flex-shrink 0.0
                      :align 'center :justify 'center
                      :bg (egaf-style-get st :surface-2)
                      :border (list 1.0 (egaf-style-get st :border-subtle))
              (egaf-text mtag :size 9.5 :weight 'bold
                         :color (egaf-style-get st :text-secondary) :ellipsis nil))
            (egaf-hstack :flex 1.0 :gap 8.0 :align 'center :overflow 'hidden
              (egaf-text nm :size 12.5 :weight (if is-sel 'bold 'medium)
                         :color (egaf-style-get st :text) :ellipsis t)
              (egaf-text (egaf-market-ui--short-code sym)
                         :size 11.0 :font nfont
                         :color (egaf-style-get st :text-muted) :flex-shrink 0.0))
            (egaf-text (egaf-market-ui--fmt-price px)
                       :width 72.0 :align 'right :size 12.0 :font nfont
                       :weight 'bold :color dcol :flex-shrink 0.0)
            (egaf-box :width 62.0 :height 20.0 :radius 3.0 :flex-shrink 0.0
                      :align 'center :justify 'center
                      :bg (if (and (numberp pct) (> (abs pct) 0.0001))
                              (egaf-color-alpha dcol 0.15)
                            (egaf-style-get st :bg-subtle))
              (egaf-text (egaf-market-ui--fmt-pct pct)
                         :size 10.5 :font nfont :weight 'bold :color dcol :ellipsis nil))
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
                         :ellipsis nil)))))))))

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

;;;; Component 1: Sub-Millisecond 60/120 FPS K-Line + Drag-Pan & Wheel-Zoom

(defun egaf-market-ui--chart-window (total intra-p raw-offset raw-count)
  "Compute `(START-IDX END-IDX VIS-N EFF-OFFSET MAX-OFFSET)' for TOTAL bars."
  (if (or intra-p (<= total 0))
      (list 0 total total 0 0)
    (let* ((cnt (min total (max (min 18 total) (round (or raw-count 90)))))
           (max-off (max 0 (- total cnt)))
           (off (min max-off (max 0 (round (or raw-offset 0)))))
           (end-idx (- total off))
           (start-idx (max 0 (- end-idx cnt))))
      (list start-idx end-idx (- end-idx start-idx) off max-off))))

(defun egaf-market-ui-chart-pan (app &optional delta-bars)
  "Pan visible K-line window on APP by DELTA-BARS (>0 older, <0 newer)."
  (when (egaf-live-p app)
    (let* ((kl (egaf-untracked (egaf-get app :kline)))
           (intra-p (equal (plist-get kl :mode) "intraday"))
           (total (length (plist-get kl :bars))))
      (when (and (not intra-p) (> total 0))
        (let* ((cnt (or (egaf-untracked (egaf-get app :chart-count)) 90))
               (cur-off (or (egaf-untracked (egaf-get app :chart-offset)) 0))
               (vis (min total (max (min 18 total) (round cnt))))
               (step (or delta-bars (max 5 (round (* vis 0.22)))))
               (max-off (max 0 (- total vis)))
               (next-off (min max-off (max 0 (+ (round cur-off) step)))))
          (egaf-set app :chart-offset-float (float next-off))
          (unless (= next-off cur-off)
            (egaf-batch
              (egaf-set app :last-interact-ts (float-time))
              (egaf-set app :chart-offset next-off))
            (when (>= next-off (max 0 (- max-off 85)))
              (egaf-market-api-extend-kline-history app))))))))

(defun egaf-market-ui-chart-pan-smooth (app delta-bars-float)
  "Smoothly accumulate fractional trackpad pan DELTA-BARS-FLOAT on APP."
  (when (egaf-live-p app)
    (let* ((kl (egaf-untracked (egaf-get app :kline)))
           (intra-p (equal (plist-get kl :mode) "intraday"))
           (total (length (plist-get kl :bars))))
      (when (and (not intra-p) (> total 0))
        (let* ((cnt (or (egaf-untracked (egaf-get app :chart-count)) 90))
               (cur-off (or (egaf-untracked (egaf-get app :chart-offset)) 0))
               (cur-f (let ((f (egaf-untracked (egaf-get app :chart-offset-float))))
                        (if (and (numberp f) (< (abs (- f cur-off)) 1.5))
                            (float f)
                          (float cur-off))))
               (vis (min total (max (min 18 total) (round cnt))))
               (max-off (max 0 (- total vis)))
               (next-f (min (float max-off) (max 0.0 (+ cur-f (float delta-bars-float)))))
               (next-off (round next-f)))
          (egaf-set app :chart-offset-float next-f)
          (unless (= next-off cur-off)
            (egaf-batch
              (egaf-set app :last-interact-ts (float-time))
              (egaf-set app :chart-offset next-off))
            (when (>= next-off (max 0 (- max-off 85)))
              (egaf-market-api-extend-kline-history app))))))))

(defun egaf-market-ui-chart-zoom (app factor &optional anchor-ratio continuous-p)
  "Zoom visible K-line count on APP by FACTOR around ANCHOR-RATIO.
When CONTINUOUS-P is non-nil (high-frequency trackpad scroll), accumulates
fractional zoom state so 1-bar adjustments feel smooth without jumpy steps."
  (when (egaf-live-p app)
    (let* ((kl (egaf-untracked (egaf-get app :kline)))
           (intra-p (equal (plist-get kl :mode) "intraday"))
           (total (length (plist-get kl :bars))))
      (when (and (not intra-p) (> total 18))
        (let* ((cur-cnt (min total (max 18 (round (or (egaf-untracked (egaf-get app :chart-count)) 90)))))
               (cur-f (let ((f (egaf-untracked (egaf-get app :chart-count-float))))
                        (if (and continuous-p (numberp f) (< (abs (- f cur-cnt)) 1.6))
                            (float f)
                          (float cur-cnt))))
               (cur-off (min (max 0 (- total cur-cnt))
                             (max 0 (round (or (egaf-untracked (egaf-get app :chart-offset)) 0)))))
               (ar (min 1.0 (max 0.0 (float (or anchor-ratio 0.85)))))
               (max-bars (min 360 total))
               (next-f (min (float max-bars) (max 18.0 (* cur-f (float factor)))))
               (raw-next (round next-f))
               (stepped (if (and (not continuous-p) (= raw-next cur-cnt))
                            (+ cur-cnt (if (< factor 1.0) -2 2))
                          raw-next))
               (next-cnt (min max-bars (max 18 stepped)))
               (dist-latest (+ cur-off (* (- 1.0 ar) cur-cnt)))
               (max-off (max 0 (- total next-cnt)))
               (next-off (if (and (= cur-off 0) (> ar 0.84))
                             0
                           (min max-off (max 0 (round (- dist-latest (* (- 1.0 ar) next-cnt))))))))
          (egaf-set app :chart-count-float (if continuous-p next-f (float next-cnt)))
          (when (or (/= next-cnt cur-cnt) (/= next-off cur-off))
            (egaf-batch
              (egaf-set app :last-interact-ts (float-time))
              (egaf-set app :chart-count next-cnt)
              (egaf-set app :chart-offset next-off)
              (egaf-set app :chart-offset-float (float next-off)))
            (when (>= (+ next-off next-cnt) (max 0 (- total 60)))
              (egaf-market-api-extend-kline-history app))))))))

(defun egaf-market-ui-chart-reset (app)
  "Reset K-line viewport on APP back to latest live bar and default zoom."
  (when (egaf-live-p app)
    (let ((def-cnt (or (egaf-untracked (egaf-get app :default-chart-count)) 90)))
      (egaf-batch
        (egaf-set app :last-interact-ts (float-time))
        (egaf-set app :chart-offset 0)
        (egaf-set app :chart-offset-float 0.0)
        (egaf-set app :chart-count def-cnt)
        (egaf-set app :chart-count-float (float def-cnt))))))

(defun egaf-market-ui--format-bar-telemetry (bar prev-bar intra-p prev-close
                                                 main-ind up-color down-color st)
  "Return `(DAY-STR OHLC-STROHLC-COL IND-STR)' for BAR in telemetry strip."
  (let* ((bo (float (or (plist-get bar :open) 0.0)))
         (bh (float (or (plist-get bar :high) bo)))
         (bl (float (or (plist-get bar :low) bo)))
         (bc (float (or (plist-get bar :close) 0.0)))
         (bv (float (or (plist-get bar :volume) 0.0)))
         (bavg (plist-get bar :avg))
         (pclose (float (or (and intra-p (numberp prev-close) (> prev-close 0) prev-close)
                            (and prev-bar (plist-get prev-bar :close))
                            bo)))
         (bpct (if (> pclose 0.0) (* 100.0 (/ (- bc pclose) pclose)) 0.0))
         (bcol (cond ((> bc (if intra-p pclose bo)) up-color)
                     ((< bc (if intra-p pclose bo)) down-color)
                     (t (egaf-style-get st :text-secondary))))
         (day-s (let ((d (or (plist-get bar :day) "—")))
                  (if (string-empty-p d) "—" d)))
         (ohlc-s (if intra-p
                     (format "价 %s (%s)  均价 %s  现量 %s"
                             (egaf-market-ui--fmt-price bc)
                             (egaf-market-ui--fmt-pct bpct)
                             (egaf-market-ui--fmt-price (or bavg bc))
                             (egaf-market-ui--fmt-compact bv))
                   (format "开 %s  高 %s  低 %s  收 %s (%s)  量 %s"
                           (egaf-market-ui--fmt-price bo)
                           (egaf-market-ui--fmt-price bh)
                           (egaf-market-ui--fmt-price bl)
                           (egaf-market-ui--fmt-price bc)
                           (egaf-market-ui--fmt-pct bpct)
                           (egaf-market-ui--fmt-compact bv))))
         (ind-s
          (if intra-p
              " "
            (pcase main-ind
              ('boll
               (string-join
                (delq nil
                      (list (and (plist-get bar :boll_mid)
                                 (format "BOLL %s" (egaf-market-ui--fmt-price (plist-get bar :boll_mid))))
                            (and (plist-get bar :boll_up)
                                 (format "UB %s" (egaf-market-ui--fmt-price (plist-get bar :boll_up))))
                            (and (plist-get bar :boll_dn)
                                 (format "LB %s" (egaf-market-ui--fmt-price (plist-get bar :boll_dn))))))
                "  "))
              ('ema
               (string-join
                (delq nil
                      (list (and (plist-get bar :ema12)
                                 (format "EMA12 %s" (egaf-market-ui--fmt-price (plist-get bar :ema12))))
                            (and (plist-get bar :ema26)
                                 (format "EMA26 %s" (egaf-market-ui--fmt-price (plist-get bar :ema26))))
                            (and (plist-get bar :ema50)
                                 (format "EMA50 %s" (egaf-market-ui--fmt-price (plist-get bar :ema50))))))
                "  "))
              (_
               (string-join
                (delq nil
                      (list (and (plist-get bar :ma5)
                                 (format "MA5 %s" (egaf-market-ui--fmt-price (plist-get bar :ma5))))
                            (and (plist-get bar :ma10)
                                 (format "MA10 %s" (egaf-market-ui--fmt-price (plist-get bar :ma10))))
                            (and (plist-get bar :ma20)
                                 (format "MA20 %s" (egaf-market-ui--fmt-price (plist-get bar :ma20))))
                            (and (plist-get bar :ma60)
                                 (format "MA60 %s" (egaf-market-ui--fmt-price (plist-get bar :ma60))))))
                "  "))))))
    (list day-s ohlc-s bcol (if (string-empty-p ind-s) " " ind-s))))

(defun egaf-market-ui--format-sub-readout (bar sub-ind)
  "Format sub-indicator header text for BAR and SUB-IND."
  (if (null bar)
      " "
    (pcase sub-ind
      ('macd
       (format "MACD(12,26,9)   DIF %.3f   DEA %.3f   MACD %.3f"
               (or (plist-get bar :macd_dif) 0.0)
               (or (plist-get bar :macd_dea) 0.0)
               (or (plist-get bar :macd_hist) 0.0)))
      ('kdj
       (format "KDJ(9,3,3)   K %.2f   D %.2f   J %.2f"
               (or (plist-get bar :kdj_k) 50.0)
               (or (plist-get bar :kdj_d) 50.0)
               (or (plist-get bar :kdj_j) 50.0)))
      ('rsi
       (format "RSI(6,12,24)   RSI6 %s   RSI12 %s   RSI24 %s"
               (if (plist-get bar :rsi6) (format "%.2f" (plist-get bar :rsi6)) "—")
               (if (plist-get bar :rsi12) (format "%.2f" (plist-get bar :rsi12)) "—")
               (if (plist-get bar :rsi24) (format "%.2f" (plist-get bar :rsi24)) "—")))
      (_
       (format "VOL %s%s"
               (egaf-market-ui--fmt-compact (or (plist-get bar :volume) 0.0))
               (if (plist-get bar :vol_ma5)
                   (format "   MA5 %s   MA10 %s"
                           (egaf-market-ui--fmt-compact (plist-get bar :vol_ma5))
                           (egaf-market-ui--fmt-compact (plist-get bar :vol_ma10)))
                 ""))))))

(egaf-defcomponent egaf-market-chart-telemetry (&key app bar-vec
                                                     mode prev-close main-ind
                                                     up-color down-color key)
  "Isolated 24dp OHLCV + overlay telemetry strip & pan/zoom controls."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (total (length bar-vec))
         (intra-p (equal mode "intraday"))
         (raw-off (if app (egaf-get app :chart-offset 0) 0))
         (raw-cnt (if app (egaf-get app :chart-count 90) 90))
         (win (egaf-market-ui--chart-window total intra-p raw-off raw-cnt))
         (start-idx (nth 0 win))
         (end-idx (nth 1 win))
         (eff-off (nth 3 win))
         (max-off (nth 4 win))
         (active-idx (max 0 (1- end-idx)))
         (active-bar (and (> total 0) (aref bar-vec active-idx)))
         (prev-bar (and (> active-idx 0) (aref bar-vec (1- active-idx))))
         (first-vis (and (> total 0) (< start-idx total) (aref bar-vec start-idx)))
         (last-vis (and (> total 0) (> end-idx 0) (aref bar-vec (1- end-idx))))
         (tel (egaf-market-ui--format-bar-telemetry
               active-bar prev-bar intra-p prev-close main-ind up-color down-color st))
         (range-c0 (float (or (plist-get first-vis :open) (plist-get first-vis :close) 0.0)))
         (range-c1 (float (or (plist-get last-vis :close) 0.0)))
         (range-pct (if (> range-c0 0.0) (* 100.0 (/ (- range-c1 range-c0) range-c0)) 0.0))
         (right-txt (if (and (not intra-p) (> eff-off 0))
                        (format "%s..%s (%s)"
                                (or (plist-get first-vis :day) "")
                                (or (plist-get last-vis :day) "")
                                (egaf-market-ui--fmt-pct range-pct))
                      (nth 3 tel)))
         (right-col (if (and (not intra-p) (> eff-off 0))
                        (if (>= range-pct 0) up-color down-color)
                      (egaf-color-legible "#eab308" (egaf-style-get st :bg) 3.4)))
         (ctrl-btn
          (lambda (bid lbl tip disabled on-fn)
            (egaf-box :id bid :width 22.0 :height 18.0 :radius 3.5
                      :align 'center :justify 'center :flex-shrink 0.0
                      :cursor (if disabled 'default 'hand)
                      :opacity (if disabled 0.35 1.0)
                      :tooltip tip
                      :bg (egaf-style-get st :surface-2)
                      :border (list 1.0 (egaf-style-get st :border))
                      :hover (unless disabled (list :bg (egaf-style-get st :surface-hover)))
                      :on-click (unless disabled (lambda (_e) (funcall on-fn)))
              (egaf-text lbl :size 10.5 :font nfont :weight 'bold :align 'center
                         :color (if disabled
                                    (egaf-style-get st :text-muted)
                                  (egaf-style-get st :text))
                         :ellipsis nil)))))
    (egaf-hstack
     :key (or key 'kline-tel) :id 'mkt-kline-telemetry
     :width 'fill :min-height 24.0 :padding '(3 8)
     :gap 8.0 :row-gap 3.0 :wrap t :align 'center
     :bg (egaf-style-get st :bg-subtle)
     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
     :dom-ignore t
     (egaf-hstack :gap 6.0 :align 'center
       (egaf-text (nth 0 tel) :id 'mkt-tel-day
                  :size 10.5 :font nfont :weight 'medium
                  :color (egaf-style-get st :text-secondary) :flex-shrink 0.0)
       (egaf-text (nth 1 tel) :id 'mkt-tel-ohlc
                  :size 10.5 :font nfont :weight 'medium
                  :color (nth 2 tel) :ellipsis t))
     (egaf-spacer)
     (egaf-hstack :gap 8.0 :row-gap 3.0 :wrap t :align 'center
       (unless intra-p
         (egaf-text right-txt :id 'mkt-tel-ind
                    :size 9.5 :font nfont :color right-col
                    :align 'right :ellipsis t))
       (when (and app (not intra-p))
         (egaf-hstack :gap 3.5 :align 'center :flex-shrink 0.0
         (when (> eff-off 0)
           (egaf-box :id 'mkt-chart-latest :height 18.0 :padding '(0 7) :radius 3.5
                     :align 'center :justify 'center :cursor 'hand :flex-shrink 0.0
                     :tooltip "回到最新实时 K 线 (0 / 双击图表)"
                     :bg (egaf-style-get st :accent-soft)
                     :border (list 1.0 (egaf-style-get st :accent-border))
                     :on-click (lambda (_e) (egaf-market-ui-chart-reset app))
             (egaf-text "回最新▸" :size 9.5 :weight 'bold :align 'center
                        :color (egaf-style-get st :accent) :ellipsis nil)))
         (funcall ctrl-btn 'mkt-chart-left "‹" "向左滑动看更早历史 K 线 (, / 按住拖拽 / 双指横滑)"
                  (>= eff-off max-off)
                  (lambda () (egaf-market-ui-chart-pan app nil)))
         (funcall ctrl-btn 'mkt-chart-right "›" "向右滑动看后续 K 线 (.)"
                  (<= eff-off 0)
                  (lambda ()
                    (let ((cnt (or (egaf-untracked (egaf-get app :chart-count)) 90)))
                      (egaf-market-ui-chart-pan app (- (max 5 (round (* cnt 0.22))))))))
         (funcall ctrl-btn 'mkt-chart-zoom-out "−" "缩小看更多 K 线 (- / 滚轮向下)"
                  nil
                  (lambda () (egaf-market-ui-chart-zoom app 1.24)))
         (funcall ctrl-btn 'mkt-chart-zoom-in "+" "放大看细节 K 线 (= / 滚轮向上)"
                  nil
                  (lambda () (egaf-market-ui-chart-zoom app 0.80)))))))))

(defun egaf-market-ui--collect-symbol-price-lines (app sym up-color down-color st)
  "Collect active position, plan, alert, and user horizontal price lines for SYM."
  (when (and app sym)
    (let ((lines nil)
          (pf (egaf-get app :portfolio))
          (alerts (egaf-get app :alerts))
          (drawings (plist-get (egaf-get app :kline) :drawings))
          (acc (egaf-style-get st :accent))
          (warn (egaf-style-get st :warning)))
      (dolist (pos (plist-get pf :positions))
        (when (equal (plist-get pos :symbol) sym)
          (when (numberp (plist-get pos :entry))
            (push (list :price (plist-get pos :entry) :label "持仓成本" :color acc) lines))
          (when (and (numberp (plist-get pos :stop)) (> (plist-get pos :stop) 0))
            (push (list :price (plist-get pos :stop) :label "止损" :color down-color) lines))
          (when (and (numberp (plist-get pos :target)) (> (plist-get pos :target) 0))
            (push (list :price (plist-get pos :target) :label "目标" :color up-color) lines))))
      (dolist (pl (plist-get pf :plans))
        (when (and (equal (plist-get pl :symbol) sym) (numberp (plist-get pl :trigger)))
          (push (list :price (plist-get pl :trigger) :label "条件单" :color warn) lines)))
      (dolist (al alerts)
        (when (and (equal (plist-get al :symbol) sym)
                   (plist-get al :enabled)
                   (not (plist-get al :triggered))
                   (member (plist-get al :kind) '("price_above" "price_below"))
                   (numberp (plist-get al :threshold)))
          (push (list :price (plist-get al :threshold)
                      :label (if (equal (plist-get al :kind) "price_below") "预警≤" "预警≥")
                      :color warn)
                lines)))
      (dolist (dr drawings)
        (when (and (or (null (plist-get dr :kind))
                       (equal (plist-get dr :kind) "hline"))
                   (numberp (plist-get dr :price)))
          (push (list :price (plist-get dr :price)
                      :label (or (plist-get dr :label) "画线")
                      :color "#38bdf8")
                lines)))
      (nreverse lines))))

(defun egaf-market-ui--compute-cyq (bar-vec end-idx y-lo y-hi)
  "Compute 40-bin triangular turnover-decay CYQ chip profile up to END-IDX."
  (let* ((nbins 40)
         (span (max 1e-4 (- (float y-hi) (float y-lo))))
         (bstep (/ span (float nbins)))
         (i0 (max 0 (- end-idx 110)))
         (n (max 1 (- end-idx i0)))
         (vsum 0.0)
         (bins (make-vector nbins 0.0))
         (kvec (make-vector nbins 0.0)))
    (cl-loop for i from i0 below end-idx do
             (setq vsum (+ vsum (max 1.0 (float (or (plist-get (aref bar-vec i) :volume) 1.0))))))
    (let ((avg-v (max 1.0 (/ vsum (float n)))))
      (cl-loop
       for i from i0 below end-idx do
       (let* ((b (aref bar-vec i))
              (c (float (or (plist-get b :close) 0.0)))
              (hi (max c (float (or (plist-get b :high) c))))
              (lo (min c (float (or (plist-get b :low) c))))
              (vol (max 1.0 (float (or (plist-get b :volume) 1.0))))
              (tw (min 0.26 (max 0.015 (* 0.042 (/ vol avg-v)))))
              (decay (- 1.0 tw))
              (b0 (min (1- nbins) (max 0 (floor (/ (- lo y-lo) bstep)))))
              (b1 (min (1- nbins) (max b0 (floor (/ (- hi y-lo) bstep)))))
              (inv-hw (/ 1.0 (+ (max (* 0.5 bstep) (* 0.55 (max (- hi c) (- c lo)))) bstep)))
              (ksum 0.0))
         (dotimes (bi nbins)
           (aset bins bi (* (aref bins bi) decay)))
         (let ((bi b0))
           (while (<= bi b1)
             (let* ((px (+ y-lo (* (+ bi 0.5) bstep)))
                    (kw (max 0.12 (- 1.0 (* (abs (- px c)) inv-hw)))))
               (aset kvec bi kw)
               (setq ksum (+ ksum kw)
                     bi (1+ bi)))))
         (when (> ksum 0.0)
           (let ((scale (/ tw ksum))
                 (bi b0))
             (while (<= bi b1)
               (aset bins bi (+ (aref bins bi) (* (aref kvec bi) scale)))
               (setq bi (1+ bi))))))))
    (let ((last-c (float (or (plist-get (aref bar-vec (max 0 (1- end-idx))) :close) 0.0)))
          (tot-w 0.0)
          (max-w 1e-6)
          (prof-w 0.0)
          (cost-sum 0.0))
      (dotimes (bi nbins)
        (let ((w (aref bins bi))
              (px (+ y-lo (* (+ bi 0.5) bstep))))
          (setq tot-w (+ tot-w w)
                max-w (max max-w w)
                cost-sum (+ cost-sum (* w px)))
          (when (<= px last-c)
            (setq prof-w (+ prof-w w)))))
      (let ((acc 0.0)
            (p05 y-lo)
            (p95 y-hi)
            (got05 nil)
            (got95 nil))
        (when (> tot-w 0.0)
          (dotimes (bi nbins)
            (setq acc (+ acc (/ (aref bins bi) tot-w)))
            (let ((px (+ y-lo (* (+ bi 0.5) bstep))))
              (when (and (not got05) (>= acc 0.05))
                (setq p05 px got05 t))
              (when (and (not got95) (>= acc 0.95))
                (setq p95 px got95 t)))))
        (list :bins bins :nbins nbins :max-w max-w :bstep bstep
              :profit-pct (if (> tot-w 0.0) (* 100.0 (/ prof-w tot-w)) 50.0)
              :avg-cost (if (> tot-w 0.0) (/ cost-sum tot-w) last-c)
              :p05 p05 :p95 p95
              :conc90 (* 100.0 (/ (- p95 p05) (max 1e-4 (+ p95 p05)))))))))

(egaf-defcomponent egaf-market-chart-base (&key app bar-vec bars-ref geom-ref
                                                symbol period mode prev-close
                                                main-ind sub-ind show-cyq
                                                price-lines drawings draw-anchor note-dates
                                                overlay-bars overlay-name
                                                ruler-a ruler-b
                                                up-color down-color key)
  "Memoized static candlestick and indicator GPU layer (0ms on hover)."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (total (length bar-vec))
         (intra-p (equal mode "intraday"))
         (raw-off (if app (egaf-get app :chart-offset 0) 0))
         (raw-cnt (if app (egaf-get app :chart-count 90) 90))
         (win (egaf-market-ui--chart-window total intra-p raw-off raw-cnt))
         (start-idx (nth 0 win))
         (end-idx (nth 1 win))
         (vis-n (max 1 (nth 2 win)))
         (eff-off (nth 3 win))
         (max-off (nth 4 win))
         (cmd-cache (egaf-use-ref :base-cmd-cache nil))
         (cyq-cache (egaf-use-ref :base-cyq-cache nil))
         (bg-col (egaf-style-get st :bg))
         (c1 (egaf-color-legible "#eab308" bg-col 3.6))
         (c2 (egaf-color-legible "#38bdf8" bg-col 3.6))
         (c3 (egaf-color-legible "#a855f7" bg-col 3.6))
         (c4 (egaf-color-legible "#f97316" bg-col 3.6)))
    (egaf-vector
     :key (or key 'kline-vec) :id 'mkt-kline-vector
     :width 'fill :height 'fill :flex 1.0 :view-box 'pixel
     :pointer-events 'none
     :render
     (lambda (w h)
       (let* ((ckey (list bars-ref start-idx vis-n period intra-p main-ind sub-ind show-cyq
                          prev-close price-lines drawings draw-anchor note-dates overlay-bars ruler-a ruler-b
                          up-color down-color bg-col
                          (round (* w 2.0)) (round (* h 2.0))))
              (cached (egaf-untracked (egaf-value cmd-cache))))
         (if (and cached (equal (car cached) ckey))
             (progn
               (egaf-untracked (egaf-set-value geom-ref (cadr cached)))
               (cddr cached))
           (let* ((cmds nil)
                  (axis-w (if (< w 460.0) 50.0 60.0))
                  (plot-w (max 60.0 (- w axis-w 4.0)))
                  (top-pad 10.0)
                  (bot-axis-h 18.0)
                  (sub-hdr-h 16.0)
                  (usable-h (max 90.0 (- h top-pad bot-axis-h)))
                  (price-h (* usable-h 0.71))
                  (sep-y (+ top-pad price-h))
                  (sub-top (+ sep-y sub-hdr-h))
                  (sub-h (max 24.0 (- usable-h price-h sub-hdr-h 2.0)))
                  (cn-1d-p (and intra-p (equal period "1d") (<= total 245)
                                (string-match-p "\\`\\(sh\\|sz\\|bj\\)" (or symbol ""))))
                  (slot-n (if cn-1d-p (max vis-n 241) vis-n))
                  (p-min 1e18)
                  (p-max -1e18)
                  (v-max 1.0)
                  (hi-i 0)
                  (lo-i 0)
                  (raw-hi -1e18)
                  (raw-lo 1e18))
             ;; 1. Compute Y-axis bounds strictly over visible slice `[start-idx .. end-idx)'
             (dotimes (i vis-n)
               (let* ((b (aref bar-vec (+ start-idx i)))
                      (hi (float (or (plist-get b :high) (plist-get b :close) 0.0)))
                      (lo (float (or (plist-get b :low) (plist-get b :close) 0.0)))
                      (vol (float (or (plist-get b :volume) 0.0))))
                 (when (> hi raw-hi) (setq raw-hi hi hi-i i))
                 (when (< lo raw-lo) (setq raw-lo lo lo-i i))
                 (when (> hi p-max) (setq p-max hi))
                 (when (< lo p-min) (setq p-min lo))
                 (when (> vol v-max) (setq v-max vol))
                 (if intra-p
                     (when-let* ((av (plist-get b :avg)))
                       (setq p-max (max p-max av) p-min (min p-min av)))
                   (dolist (mk (pcase main-ind
                                 ('boll '(:boll_up :boll_dn))
                                 ('ema '(:ema12 :ema26 :ema50))
                                 ('ma '(:ma5 :ma10 :ma20 :ma60))))
                     (when-let* ((mv (plist-get b mk)))
                       (setq p-max (max p-max mv) p-min (min p-min mv)))))))
             (when (and intra-p (numberp prev-close) (> prev-close 0))
               (let ((dev (max (* prev-close 0.004)
                               (abs (- p-max prev-close))
                               (abs (- prev-close p-min)))))
                 (setq p-max (+ prev-close (* dev 1.08))
                       p-min (max 0.0 (- prev-close (* dev 1.08))))))
             (let* ((span (max 1e-4 (- p-max p-min)))
                    (y-hi (if intra-p p-max (+ p-max (* span 0.06))))
                    (y-lo (if intra-p p-min (max 0.0 (- p-min (* span 0.06)))))
                    (y-span (max 1e-4 (- y-hi y-lo)))
                    (price-to-y (lambda (p)
                                  (+ top-pad (* price-h (- 1.0 (/ (- (float p) y-lo) y-span))))))
                    (step (/ plot-w (float (max 1 slot-n))))
                    (body-w (max 1.4 (min 13.0 (* step 0.70))))
                    (grid-col (egaf-style-get st :border-subtle))
                    (border-col (egaf-style-get st :border))
                    (muted-col (egaf-style-get st :text-muted))
                    (geom (list :w w :h h :axis-w axis-w :plot-w plot-w
                                :top-pad top-pad :bot-axis-h bot-axis-h
                                :sep-y sep-y :sub-top sub-top :price-h price-h
                                :y-lo y-lo :y-hi y-hi :y-span y-span
                                :step step :slot-n slot-n
                                :start start-idx :end end-idx :count vis-n
                                :total total :offset eff-off :max-offset max-off)))
               ;; 2. Gridlines & Right Price Gutter (+ Left Symmetrical %Chg Axis on Intraday)
               (push (list :line :x1 plot-w :y1 0.0 :x2 plot-w :y2 h
                           :stroke border-col :line-width 1.0)
                     cmds)
               (push (list :line :x1 0.0 :y1 sep-y :x2 w :y2 sep-y
                           :stroke border-col :line-width 1.0)
                     cmds)
               (dotimes (gi 5)
                 (let* ((frac (/ (float gi) 4.0))
                        (gy (+ top-pad (* price-h frac)))
                        (gp (- y-hi (* y-span frac))))
                   (push (list :line :x1 0.0 :y1 gy :x2 plot-w :y2 gy
                               :stroke grid-col :line-width 1.0)
                         cmds)
                   (push (list :text :x (- w 4.0) :y gy
                               :text (egaf-market-ui--fmt-price gp)
                               :size 9.5 :font nfont
                               :color (if (and intra-p (numberp prev-close) (> prev-close 0))
                                          (cond ((> gp (+ prev-close 1e-4)) up-color)
                                                ((< gp (- prev-close 1e-4)) down-color)
                                                (t muted-col))
                                        muted-col)
                               :align 'right :valign 'middle)
                         cmds)
                   (when (and intra-p (numberp prev-close) (> prev-close 0) (>= plot-w 340.0))
                     (let* ((pct (* 100.0 (/ (- gp prev-close) prev-close)))
                            (pcol (cond ((> pct 0.02) up-color)
                                        ((< pct -0.02) down-color)
                                        (t muted-col))))
                       (push (list :text :x 5.0 :y (if (= gi 4) (- gy 6.0) (if (= gi 0) (+ gy 5.0) gy))
                                   :text (egaf-market-ui--fmt-pct pct)
                                   :size 9.0 :font nfont :color pcol
                                   :align 'left :valign 'middle)
                             cmds)))))
               ;; 3. Main Series: Dual-Axis Intraday (`分时'/`5日') OR Candlesticks + Overlays
               (if intra-p
                   (let* ((p-pts nil)
                          (avg-pts nil)
                          (ref-px (if (and (numberp prev-close) (> prev-close 0))
                                      prev-close
                                    (or (plist-get (aref bar-vec start-idx) :open) 0.0)))
                          (last-c (or (plist-get (aref bar-vec (1- end-idx)) :close) ref-px))
                          (lcol (if (>= last-c ref-px) up-color down-color))
                          (area-fill (egaf-color-alpha lcol 0.09)))
                     (when cn-1d-p
                       (dolist (sp '((0.0 . "09:30") (0.25 . "10:30") (0.50 . "11:30/13:00")
                                     (0.75 . "14:00") (1.0 . "15:00")))
                         (let ((sx (* plot-w (car sp))))
                           (when (and (> (car sp) 0.01) (< (car sp) 0.99))
                             (push (list :line :x1 sx :y1 top-pad :x2 sx :y2 (- h bot-axis-h)
                                         :stroke (if (= (car sp) 0.50) border-col grid-col)
                                         :line-width 1.0)
                                   cmds))
                           (push (list :text :x (min (- plot-w 22.0) (max 22.0 sx))
                                       :y (- h 8.0) :text (cdr sp)
                                       :size 9.5 :font nfont :color muted-col
                                       :align 'center :valign 'middle)
                                 cmds))))
                     (when (and (>= ref-px y-lo) (<= ref-px y-hi))
                       (let ((ry (funcall price-to-y ref-px)))
                         (push (list :line :x1 0.0 :y1 ry :x2 plot-w :y2 ry
                                     :stroke (egaf-color-alpha (egaf-style-get st :text-secondary) 0.45)
                                     :line-width 1.0)
                               cmds)))
                     (dotimes (i vis-n)
                       (let* ((b (aref bar-vec (+ start-idx i)))
                              (c (float (or (plist-get b :close) ref-px)))
                              (av (plist-get b :avg))
                              (cx (+ (* i step) (* 0.5 step))))
                         (push (list cx (funcall price-to-y c)) p-pts)
                         (when (numberp av)
                           (push (list cx (funcall price-to-y av)) avg-pts))
                         (when (and (not cn-1d-p)
                                    (or (= i 0) (= i (1- vis-n))
                                        (and (< i (- vis-n (max 10 (/ vis-n 6))))
                                             (= (mod i (max 1 (/ vis-n 4))) 0))))
                           (push (list :text :x (min (- plot-w 28.0) (max 28.0 cx))
                                       :y (- h 8.0)
                                       :text (or (plist-get b :day) "")
                                       :size 9.5 :font nfont :color muted-col
                                       :align 'center :valign 'middle)
                                 cmds))))
                     (setq p-pts (nreverse p-pts)
                           avg-pts (nreverse avg-pts))
                     (when (>= (length p-pts) 2)
                       (cl-loop for p on p-pts while (cdr p)
                                for a = (car p) for b = (cadr p) do
                                (push (list :triangle :p0 a :p1 (list (car a) sep-y)
                                            :p2 (list (car b) sep-y) :fill area-fill)
                                      cmds)
                                (push (list :triangle :p0 a :p1 (list (car b) sep-y)
                                            :p2 b :fill area-fill)
                                      cmds)))
                     (when (>= (length avg-pts) 2)
                       (push (list :polyline :points avg-pts :stroke c1 :line-width 1.35)
                             cmds))
                     (when (>= (length p-pts) 2)
                       (push (list :polyline :points p-pts :stroke lcol :line-width 1.65)
                             cmds)))
                 ;; Candlestick bars (vertical wicks emitted as 4-float `:rect' boxes!)
                 (let ((label-stride (max 1 (/ vis-n (if (< plot-w 480.0) 3 5))))
                       (hollow-up-p (>= body-w 4.0)))
                   (dotimes (i vis-n)
                     (let* ((b (aref bar-vec (+ start-idx i)))
                            (o (float (or (plist-get b :open) 0.0)))
                            (hi (float (or (plist-get b :high) o)))
                            (lo (float (or (plist-get b :low) o)))
                            (c (float (or (plist-get b :close) o)))
                            (up-p (>= c o))
                            (col (if up-p up-color down-color))
                            (cx (+ (* i step) (* 0.5 step)))
                            (y-o (funcall price-to-y o))
                            (y-c (funcall price-to-y c))
                            (y-h (funcall price-to-y hi))
                            (y-l (funcall price-to-y lo))
                            (top-y (min y-o y-c))
                            (bh-px (max 1.4 (abs (- y-c y-o)))))
                       (push (list :rect :x (- cx 0.58) :y y-h
                                   :w 1.16 :h (max 1.0 (- y-l y-h)) :fill col)
                             cmds)
                       (if (and up-p hollow-up-p (> bh-px 2.2))
                           (push (list :rect :x (- cx (* 0.5 body-w)) :y top-y
                                       :w body-w :h bh-px
                                       :fill bg-col :stroke col :line-width 1.25)
                                 cmds)
                         (push (list :rect :x (- cx (* 0.5 body-w)) :y top-y
                                     :w body-w :h bh-px :fill col)
                               cmds))
                       (when (or (= i 0) (= i (1- vis-n))
                                 (and (< i (- vis-n (max 6 (/ vis-n 7))))
                                      (> i (max 4 (/ vis-n 10)))
                                      (= (mod i label-stride) 0)))
                         (push (list :text :x (min (- plot-w 34.0) (max 34.0 cx))
                                     :y (- h 8.5)
                                     :text (or (plist-get b :day) "")
                                     :size 9.5 :font nfont :color muted-col
                                     :align 'center :valign 'middle)
                               cmds)))))
                 ;; Main Overlays (`MA' / `BOLL' / `EMA' with sub-pixel decimation when zoomed far out)
                 (let ((pl-stride (if (< step 3.4) 2 1))
                       (last-i (1- vis-n)))
                   (dolist (spec (pcase main-ind
                                   ('boll `((:boll_mid ,c1) (:boll_up ,c2) (:boll_dn ,c3)))
                                   ('ema `((:ema12 ,c1) (:ema26 ,c2) (:ema50 ,c3)))
                                   ('ma `((:ma5 ,c1) (:ma10 ,c4) (:ma20 ,c2) (:ma60 ,c3)))))
                     (let ((mk (car spec))
                           (mcol (cadr spec))
                           (pts nil))
                       (dotimes (i vis-n)
                         (when (or (= pl-stride 1)
                                   (= i 0)
                                   (= i last-i)
                                   (= (mod (+ start-idx i) pl-stride) 0))
                           (when-let* ((mv (plist-get (aref bar-vec (+ start-idx i)) mk)))
                             (push (list (+ (* i step) (* 0.5 step))
                                         (funcall price-to-y mv))
                                   pts))))
                       (when (>= (length pts) 2)
                         (push (list :polyline :points (nreverse pts)
                                     :stroke mcol :line-width 1.3)
                               cmds)))))
                 ;; High / Low Callout Labels in visible window
                 (let ((hx (+ (* hi-i step) (* 0.5 step)))
                       (hy (funcall price-to-y raw-hi))
                       (lx (+ (* lo-i step) (* 0.5 step)))
                       (ly (funcall price-to-y raw-lo)))
                   (push (list :text :x (if (> hx (* 0.72 plot-w)) (- hx 4.0) (+ hx 4.0))
                               :y (max 8.0 (- hy 6.0))
                               :text (egaf-market-ui--fmt-price raw-hi)
                               :size 9.5 :font nfont :weight 'bold :color up-color
                               :align (if (> hx (* 0.72 plot-w)) 'right 'left))
                         cmds)
                   (push (list :text :x (if (> lx (* 0.72 plot-w)) (- lx 4.0) (+ lx 4.0))
                               :y (min (- sep-y 7.0) (+ ly 7.0))
                               :text (egaf-market-ui--fmt-price raw-lo)
                               :size 9.5 :font nfont :weight 'bold :color down-color
                               :align (if (> lx (* 0.72 plot-w)) 'right 'left))
                         cmds))
                 ;; Subtle Bottom Timeline Scrollbar Thumb when history > visible count
                 (when (> total vis-n)
                   (let* ((track-y (- h 2.2))
                          (thumb-w (max 24.0 (* plot-w (/ (float vis-n) (float total)))))
                          (avail-x (max 1.0 (- plot-w thumb-w)))
                          (pos-frac (/ (float start-idx) (float (max 1 (- total vis-n)))))
                          (thumb-x (* avail-x pos-frac)))
                     (push (list :rect :x 0.0 :y track-y :w plot-w :h 2.0
                                 :fill (egaf-color-alpha border-col 0.35))
                           cmds)
                     (push (list :rect :x thumb-x :y track-y :w thumb-w :h 2.0 :radius 1.0
                                 :fill (egaf-color-alpha (egaf-style-get st :accent)
                                                         (if (> eff-off 0) 0.80 0.42)))
                           cmds)))
                 ;; 3b. Normalized `%` Relative Performance Overlay (`+对比')
                 (when (and (consp overlay-bars) (> vis-n 2))
                   (let ((ov-by-day (make-hash-table :test #'equal))
                         (base-main (float (or (plist-get (aref bar-vec start-idx) :close) 0.0)))
                         (base-ov nil)
                         (ov-pts nil)
                         (last-ov-pct nil)
                         (ov-col (egaf-color-legible "#22d3ee" bg-col 3.8)))
                     (dolist (ob overlay-bars)
                       (when (plist-get ob :day)
                         (puthash (plist-get ob :day) (plist-get ob :close) ov-by-day)))
                     (when (> base-main 0.0)
                       (dotimes (i vis-n)
                         (let* ((b (aref bar-vec (+ start-idx i)))
                                (ov-c (gethash (plist-get b :day) ov-by-day)))
                           (when (and (numberp ov-c) (> ov-c 0))
                             (unless base-ov (setq base-ov (float ov-c)))
                             (let* ((ov-pct (/ (- (float ov-c) base-ov) base-ov))
                                    (mapped-px (* base-main (+ 1.0 ov-pct)))
                                    (oy (min (- sep-y 4.0)
                                             (max (+ top-pad 4.0)
                                                  (funcall price-to-y mapped-px)))))
                               (setq last-ov-pct (* 100.0 ov-pct))
                               (push (list (+ (* i step) (* 0.5 step)) oy) ov-pts)))))
                       (when (>= (length ov-pts) 2)
                         (let ((last-pt (car ov-pts)))
                           (push (list :polyline :points (nreverse ov-pts)
                                       :stroke ov-col :line-width 1.45)
                                 cmds)
                           (push (list :text :x (min (- plot-w 6.0) (+ (car last-pt) 4.0))
                                       :y (max (+ top-pad 10.0) (- (cadr last-pt) 7.0))
                                       :text (format "%s %s"
                                                     (or overlay-name "对比")
                                                     (egaf-market-ui--fmt-pct last-ov-pct))
                                       :size 9.5 :font nfont :weight 'bold :color ov-col
                                       :align 'right)
                                 cmds))))))
                 ;; 3c. Org Research Note Timeline Anchors (`◆')
                 (when (consp note-dates)
                   (let ((nset (make-hash-table :test #'equal))
                         (ncol (egaf-color-legible "#fbbf24" bg-col 3.8)))
                     (dolist (nd note-dates) (puthash nd t nset))
                     (dotimes (i vis-n)
                       (let* ((b (aref bar-vec (+ start-idx i)))
                              (d (plist-get b :day)))
                         (when (and d (gethash d nset))
                           (let ((cx (+ (* i step) (* 0.5 step)))
                                 (ny (- sep-y 6.0)))
                             (push (list :circle :cx cx :cy ny :r 3.2 :fill ncol) cmds)))))))
                 ;; 3d. Interactive Two-Bar Range Ruler (`区间测距尺')
                 (when (integerp ruler-a)
                   (let* ((ia (min (1- total) (max 0 ruler-a)))
                          (ib (min (1- total) (max 0 (or ruler-b ia))))
                          (i0 (min ia ib))
                          (i1 (max ia ib)))
                     (when (and (<= i0 (1- end-idx)) (>= i1 start-idx))
                       (let* ((ba (aref bar-vec ia))
                              (bb (aref bar-vec ib))
                              (ca (float (or (plist-get ba :close) 0.0)))
                              (cb (float (or (plist-get bb :close) 0.0)))
                              (dpct (if (> ca 0) (* 100.0 (/ (- cb ca) ca)) 0.0))
                              (dpx (- cb ca))
                              (rcol (if (>= dpct 0) up-color down-color))
                              (r-hi -1e18)
                              (r-lo 1e18)
                              (r-amt 0.0)
                              (vi0 (max 0 (- i0 start-idx)))
                              (vi1 (min (1- vis-n) (- i1 start-idx)))
                              (x0 (+ (* vi0 step) (* 0.5 step)))
                              (x1 (+ (* vi1 step) (* 0.5 step)))
                              (ya (funcall price-to-y ca))
                              (yb (funcall price-to-y cb)))
                         (cl-loop for k from i0 to i1 do
                                  (let ((bk (aref bar-vec k)))
                                    (setq r-hi (max r-hi (float (or (plist-get bk :high) cb)))
                                          r-lo (min r-lo (float (or (plist-get bk :low) cb)))
                                          r-amt (+ r-amt (float (or (plist-get bk :amount) 0.0))))))
                         (push (list :rect :x (min x0 x1) :y top-pad
                                     :w (max 2.0 (abs (- x1 x0))) :h price-h
                                     :fill (egaf-color-alpha rcol 0.11))
                               cmds)
                         (push (list :line :x1 x0 :y1 ya :x2 x1 :y2 yb
                                     :stroke rcol :line-width 1.4)
                               cmds)
                         (push (list :circle :cx x0 :cy ya :r 3.2 :fill rcol) cmds)
                         (when (integerp ruler-b)
                           (push (list :circle :cx x1 :cy yb :r 3.2 :fill rcol) cmds)
                           (let* ((amp (if (> r-lo 0) (* 100.0 (/ (- r-hi r-lo) r-lo)) 0.0))
                                  (msg (format "%s→%s · %d根 · %s (%+.2f) · 振幅%.1f%%%s"
                                               (or (plist-get ba :day) "")
                                               (or (plist-get bb :day) "")
                                               (1+ (- i1 i0))
                                               (egaf-market-ui--fmt-pct dpct)
                                               dpx amp
                                               (if (> r-amt 0)
                                                   (format " · 额%s" (egaf-market-ui--fmt-compact r-amt))
                                                 "")))
                                  (bw (min (- plot-w 12.0) (max 210.0 (+ 20.0 (* 6.2 (string-width msg))))))
                                  (bx (min (- plot-w bw 6.0)
                                           (max 6.0 (- (* 0.5 (+ x0 x1)) (* 0.5 bw))))))
                             (push (list :rect :x bx :y (+ top-pad 4.0) :w bw :h 20.0
                                         :radius 3.5
                                         :fill (if (egaf-style-get st :dark) "#1e293bee" "#0f172aee")
                                         :stroke rcol :line-width 1.0)
                                   cmds)
                             (push (list :text :x (+ bx (* 0.5 bw)) :y (+ top-pad 14.0)
                                         :text msg :size 9.5 :font nfont :weight 'bold
                                         :color "#ffffff" :align 'center :valign 'middle)
                                   cmds))))))))
               ;; 3e. Horizontal Price Lines (`持仓成本 / 止损 / 目标 / 条件单 / 预警 / 画线')
               (dolist (pl price-lines)
                 (let ((lpx (plist-get pl :price))
                       (llbl (or (plist-get pl :label) ""))
                       (lcol (or (plist-get pl :color) "#38bdf8")))
                   (when (and (numberp lpx) (>= lpx y-lo) (<= lpx y-hi))
                     (let ((ly (funcall price-to-y lpx)))
                       (push (list :line :x1 0.0 :y1 ly :x2 plot-w :y2 ly
                                   :stroke (egaf-color-alpha lcol 0.62) :line-width 1.0)
                             cmds)
                       (push (list :text :x 6.0 :y (max (+ top-pad 8.0) (- ly 6.0))
                                   :text (format "%s %s" llbl (egaf-market-ui--fmt-price lpx))
                                   :size 9.0 :font nfont :weight 'bold :color lcol)
                             cmds)))))
               ;; 3e-2. Two-Point Trendline Rays & Fibonacci Retracement Bands (`drawings.json')
               (when (and (not intra-p) (or drawings draw-anchor))
                 (let ((day-idx-fn
                        (lambda (ds)
                          (when (and (stringp ds) (not (string-empty-p ds)))
                            (let ((found nil))
                              (dotimes (bi total)
                                (when (equal (plist-get (aref bar-vec bi) :day) ds)
                                  (setq found bi)))
                              found)))))
                   (dolist (dr drawings)
                     (let ((dk (plist-get dr :kind))
                           (ia (funcall day-idx-fn (plist-get dr :date_a)))
                           (ib (funcall day-idx-fn (plist-get dr :date_b)))
                           (pa (plist-get dr :price_a))
                           (pb (plist-get dr :price_b)))
                       (when (and ia ib (numberp pa) (numberp pb))
                         (let* ((xa (+ (* (- ia start-idx) step) (* 0.5 step)))
                                (xb (+ (* (- ib start-idx) step) (* 0.5 step)))
                                (ya (funcall price-to-y pa))
                                (yb (funcall price-to-y pb)))
                           (cond
                            ((equal dk "trend")
                             (let* ((dx (- xb xa))
                                    (dy (- yb ya))
                                    (ray-p (plist-get dr :ray))
                                    (x-end (if (and ray-p (> (abs dx) 1.0) (> xb xa))
                                               plot-w
                                             xb))
                                    (y-end (if (and ray-p (> (abs dx) 1.0) (> xb xa))
                                               (+ ya (* dy (/ (- plot-w xa) dx)))
                                             yb))
                                    (cx1 (min plot-w (max 0.0 xa)))
                                    (cx2 (min plot-w (max 0.0 x-end))))
                               (when (and (>= (max xa x-end) 0.0) (<= (min xa x-end) plot-w))
                                 (let ((cy1 (min sep-y (max top-pad
                                                            (if (> (abs dx) 1.0)
                                                                (+ ya (* dy (/ (- cx1 xa) dx)))
                                                              ya))))
                                       (cy2 (min sep-y (max top-pad
                                                            (if (> (abs dx) 1.0)
                                                                (+ ya (* dy (/ (- cx2 xa) dx)))
                                                              y-end)))))
                                   (push (list :line :x1 cx1 :y1 cy1 :x2 cx2 :y2 cy2
                                               :stroke c2 :line-width 1.55)
                                         cmds)
                                   (when (and (>= xa 0.0) (<= xa plot-w) (>= ya top-pad) (<= ya sep-y))
                                     (push (list :circle :cx xa :cy ya :r 3.2 :fill c2) cmds))
                                   (when (and (>= xb 0.0) (<= xb plot-w) (>= yb top-pad) (<= yb sep-y))
                                     (push (list :circle :cx xb :cy yb :r 3.2 :fill c2) cmds))))))
                            ((equal dk "fib")
                             (let ((x-left (max 0.0 (min xa xb plot-w)))
                                   (y382 (funcall price-to-y (+ pb (* 0.382 (- pa pb)))))
                                   (y618 (funcall price-to-y (+ pb (* 0.618 (- pa pb))))))
                               (when (< x-left (- plot-w 8.0))
                                 (let ((bt (min sep-y (max top-pad (min y382 y618))))
                                       (bb (min sep-y (max top-pad (max y382 y618)))))
                                   (when (> (- bb bt) 1.5)
                                     (push (list :rect :x x-left :y bt :w (- plot-w x-left) :h (- bb bt)
                                                 :fill (egaf-color-alpha c1 0.07))
                                           cmds)))
                                 (dolist (lv '((0.0 . "0.0%") (0.236 . "23.6%") (0.382 . "38.2%")
                                               (0.5 . "50.0%") (0.618 . "61.8%") (0.786 . "78.6%")
                                               (1.0 . "100%")))
                                   (let* ((fpx (+ pb (* (car lv) (- pa pb))))
                                          (fy (funcall price-to-y fpx))
                                          (key-lv (member (car lv) '(0.382 0.5 0.618)))
                                          (fcol (if key-lv c1 c2)))
                                     (when (and (>= fy top-pad) (<= fy sep-y))
                                       (push (list :line :x1 x-left :y1 fy :x2 plot-w :y2 fy
                                                   :stroke (egaf-color-alpha fcol (if key-lv 0.72 0.45))
                                                   :line-width (if key-lv 1.15 0.9))
                                             cmds)
                                       (push (list :text :x (min (- plot-w 92.0) (+ x-left 6.0))
                                                   :y (max (+ top-pad 7.0) (- fy 5.0))
                                                   :text (format "Fib %s (%s)" (cdr lv) (egaf-market-ui--fmt-price fpx))
                                                   :size 8.6 :font nfont :weight (if key-lv 'bold 'normal)
                                                   :color fcol :align 'left)
                                             cmds)))))))))))
                   (when draw-anchor
                     (let* ((ai (or (plist-get draw-anchor :idx)
                                    (funcall day-idx-fn (plist-get draw-anchor :date))))
                            (ap (plist-get draw-anchor :price)))
                       (when (and ai (numberp ap))
                         (let ((ax (+ (* (- ai start-idx) step) (* 0.5 step)))
                               (ay (funcall price-to-y ap)))
                           (when (and (>= ax 0.0) (<= ax plot-w) (>= ay top-pad) (<= ay sep-y))
                             (push (list :circle :cx ax :cy ay :r 4.2 :fill c1) cmds))
                           (push (list :rect :x 10.0 :y (+ top-pad 4.0) :w 238.0 :h 19.0 :radius 3.5
                                       :fill (egaf-style-get st :accent))
                                 cmds)
                           (push (list :text :x 129.0 :y (+ top-pad 13.5)
                                       :text "画线已定起点: 请点击第二个锚点 (ESC取消)"
                                       :size 9.5 :weight 'bold :color "#ffffff"
                                       :align 'center :valign 'middle)
                                 cmds))))))))
               ;; 3f. Right-Side GPU Chip Distribution Profile (`CYQ 筹码分布峰')
               (when (and show-cyq (not intra-p) (>= plot-w 340.0) (> end-idx 5))
                 (let* ((cyq-key (list bars-ref end-idx (round (* y-lo 200.0)) (round (* y-hi 200.0))))
                        (prev-cyq (egaf-untracked (egaf-value cyq-cache)))
                        (cyq (if (and prev-cyq (equal (car prev-cyq) cyq-key))
                                 (cdr prev-cyq)
                               (let ((res (egaf-market-ui--compute-cyq bar-vec end-idx y-lo y-hi)))
                                 (egaf-untracked (egaf-set-value cyq-cache (cons cyq-key res)))
                                 res)))
                        (cbins (plist-get cyq :bins))
                        (nb (plist-get cyq :nbins))
                        (mw (plist-get cyq :max-w))
                        (bst (plist-get cyq :bstep))
                        (prof-pct (plist-get cyq :profit-pct))
                        (avg-c (plist-get cyq :avg-cost))
                        (conc90 (plist-get cyq :conc90))
                        (last-c (float (or (plist-get (aref bar-vec (1- end-idx)) :close) 0.0)))
                        (cyq-w (min 124.0 (* plot-w 0.24)))
                        (trap-col (egaf-color-legible "#38bdf8" bg-col 3.4))
                        (prof-fill (egaf-color-alpha up-color 0.44))
                        (trap-fill (egaf-color-alpha trap-col 0.36))
                        (bar-h (max 1.5 (- (/ price-h (float nb)) 1.1))))
                   (dotimes (bi nb)
                     (let* ((w-val (aref cbins bi))
                            (bw (* cyq-w (/ w-val mw)))
                            (px (+ y-lo (* (+ bi 0.5) bst)))
                            (by (funcall price-to-y px))
                            (prof-p (<= px last-c)))
                       (when (> bw 1.2)
                         (push (list :rect :x (- plot-w bw) :y (- by (* 0.5 bar-h))
                                     :w bw :h bar-h
                                     :fill (if prof-p prof-fill trap-fill))
                               cmds))))
                   (when (and (>= avg-c y-lo) (<= avg-c y-hi))
                     (let ((ay (funcall price-to-y avg-c)))
                       (push (list :line :x1 (- plot-w cyq-w 6.0) :y1 ay :x2 plot-w :y2 ay
                                   :stroke c1 :line-width 1.35)
                             cmds)
                       (push (list :text :x (- plot-w 4.0) :y (max (+ top-pad 8.0) (- ay 6.0))
                                   :text (format "均成本 %s" (egaf-market-ui--fmt-price avg-c))
                                   :size 8.8 :font nfont :weight 'bold :color c1 :align 'right)
                             cmds)))
                   (let ((hud-txt (format "获利%.1f%% · 90%%集中%.1f%%" prof-pct conc90)))
                     (push (list :rect :x (- plot-w 136.0) :y (- sep-y 19.0)
                                 :w 132.0 :h 16.0 :radius 3.0
                                 :fill (egaf-color-alpha bg-col 0.82)
                                 :stroke border-col :line-width 0.8)
                           cmds)
                     (push (list :text :x (- plot-w 70.0) :y (- sep-y 11.0)
                                 :text hud-txt :size 8.8 :font nfont :weight 'bold
                                 :color (if (>= prof-pct 50.0) up-color trap-col)
                                 :align 'center :valign 'middle)
                           cmds))))
               ;; 4. Rightmost Visible Close Horizontal Line + Right-Axis Highlight Pill
               (let* ((last-b (aref bar-vec (1- end-idx)))
                      (last-c (float (or (plist-get last-b :close) 0.0)))
                      (ref-o (float (or (and intra-p prev-close)
                                        (plist-get last-b :open)
                                        last-c)))
                      (lcol (if (>= last-c ref-o) up-color down-color))
                      (ly (min (- sep-y 8.0) (max (+ top-pad 8.0) (funcall price-to-y last-c)))))
                 (push (list :line :x1 0.0 :y1 ly :x2 plot-w :y2 ly
                             :stroke (egaf-color-alpha lcol 0.42) :line-width 1.0)
                       cmds)
                 (push (list :rect :x (+ plot-w 1.0) :y (- ly 8.5)
                             :w (- axis-w 2.0) :h 17.0 :radius 2.0 :fill lcol)
                       cmds)
                 (push (list :text :x (- w 4.0) :y ly
                             :text (egaf-market-ui--fmt-price last-c)
                             :size 9.5 :font nfont :weight 'bold :color "#ffffff"
                             :align 'right :valign 'middle)
                       cmds))
               ;; 5. Sub-Plot Geometry (`VOL' | `MACD' | `KDJ' | `RSI')
               (pcase sub-ind
                 ('macd
                  (let ((m-abs 0.001)
                        (dif-pts nil)
                        (dea-pts nil)
                        (zero-y (+ sub-top (* 0.5 sub-h))))
                    (dotimes (i vis-n)
                      (let ((b (aref bar-vec (+ start-idx i))))
                        (dolist (k '(:macd_dif :macd_dea :macd_hist))
                          (when-let* ((v (plist-get b k)))
                            (setq m-abs (max m-abs (abs v)))))))
                    (setq m-abs (* m-abs 1.08))
                    (push (list :line :x1 0.0 :y1 zero-y :x2 plot-w :y2 zero-y
                                :stroke grid-col :line-width 1.0)
                          cmds)
                    (let ((val-y (lambda (v)
                                   (- zero-y (* (* 0.46 sub-h) (/ (float v) m-abs))))))
                      (dotimes (i vis-n)
                        (let* ((b (aref bar-vec (+ start-idx i)))
                               (cx (+ (* i step) (* 0.5 step)))
                               (dif (plist-get b :macd_dif))
                               (dea (plist-get b :macd_dea))
                               (hst (plist-get b :macd_hist)))
                          (when (numberp hst)
                            (let* ((hy (funcall val-y hst))
                                   (hcol (if (>= hst 0) up-color down-color)))
                              (push (list :rect :x (- cx (* 0.38 body-w))
                                          :y (min zero-y hy)
                                          :w (max 1.2 (* 0.76 body-w))
                                          :h (max 1.0 (abs (- hy zero-y)))
                                          :fill (egaf-color-alpha hcol 0.78))
                                    cmds)))
                          (when (numberp dif) (push (list cx (funcall val-y dif)) dif-pts))
                          (when (numberp dea) (push (list cx (funcall val-y dea)) dea-pts))))
                      (when (>= (length dif-pts) 2)
                        (push (list :polyline :points (nreverse dif-pts)
                                    :stroke c1 :line-width 1.3)
                              cmds))
                      (when (>= (length dea-pts) 2)
                        (push (list :polyline :points (nreverse dea-pts)
                                    :stroke c2 :line-width 1.3)
                              cmds)))))
                 ('kdj
                  (let ((k-pts nil) (d-pts nil) (j-pts nil)
                        (val-y (lambda (v)
                                 (+ sub-top (* sub-h (- 1.0 (/ (min 115.0 (max -15.0 (float v))) 115.0)))))))
                    (dolist (lv '(20.0 50.0 80.0))
                      (let ((ly (funcall val-y lv)))
                        (push (list :line :x1 0.0 :y1 ly :x2 plot-w :y2 ly
                                    :stroke grid-col :line-width 1.0)
                              cmds)
                        (push (list :text :x (- w 4.0) :y ly :text (format "%.0f" lv)
                                    :size 9.0 :font nfont :color muted-col
                                    :align 'right :valign 'middle)
                              cmds)))
                    (dotimes (i vis-n)
                      (let ((b (aref bar-vec (+ start-idx i)))
                            (cx (+ (* i step) (* 0.5 step))))
                        (when-let* ((kv (plist-get b :kdj_k))) (push (list cx (funcall val-y kv)) k-pts))
                        (when-let* ((dv (plist-get b :kdj_d))) (push (list cx (funcall val-y dv)) d-pts))
                        (when-let* ((jv (plist-get b :kdj_j))) (push (list cx (funcall val-y jv)) j-pts))))
                    (when (>= (length k-pts) 2)
                      (push (list :polyline :points (nreverse k-pts) :stroke c1 :line-width 1.25) cmds))
                    (when (>= (length d-pts) 2)
                      (push (list :polyline :points (nreverse d-pts) :stroke c2 :line-width 1.25) cmds))
                    (when (>= (length j-pts) 2)
                      (push (list :polyline :points (nreverse j-pts) :stroke c3 :line-width 1.25) cmds))))
                 ('rsi
                  (let ((r6 nil) (r12 nil) (r24 nil)
                        (val-y (lambda (v)
                                 (+ sub-top (* sub-h (- 1.0 (/ (min 100.0 (max 0.0 (float v))) 100.0)))))))
                    (dolist (lv '(30.0 50.0 70.0))
                      (let ((ly (funcall val-y lv)))
                        (push (list :line :x1 0.0 :y1 ly :x2 plot-w :y2 ly
                                    :stroke grid-col :line-width 1.0)
                              cmds)
                        (push (list :text :x (- w 4.0) :y ly :text (format "%.0f" lv)
                                    :size 9.0 :font nfont :color muted-col
                                    :align 'right :valign 'middle)
                              cmds)))
                    (dotimes (i vis-n)
                      (let ((b (aref bar-vec (+ start-idx i)))
                            (cx (+ (* i step) (* 0.5 step))))
                        (when-let* ((v (plist-get b :rsi6))) (push (list cx (funcall val-y v)) r6))
                        (when-let* ((v (plist-get b :rsi12))) (push (list cx (funcall val-y v)) r12))
                        (when-let* ((v (plist-get b :rsi24))) (push (list cx (funcall val-y v)) r24))))
                    (when (>= (length r6) 2)
                      (push (list :polyline :points (nreverse r6) :stroke c1 :line-width 1.25) cmds))
                    (when (>= (length r12) 2)
                      (push (list :polyline :points (nreverse r12) :stroke c2 :line-width 1.25) cmds))
                    (when (>= (length r24) 2)
                      (push (list :polyline :points (nreverse r24) :stroke c3 :line-width 1.25) cmds))))
                 (_ ;; `vol' default (precomputed fills + sub-pixel polyline decimation)
                  (let ((v5 nil)
                        (v10 nil)
                        (vol-up-fill (egaf-color-alpha up-color 0.52))
                        (vol-dn-fill (egaf-color-alpha down-color 0.68))
                        (pl-stride (if (< step 3.4) 2 1))
                        (last-i (1- vis-n)))
                    (dotimes (i vis-n)
                      (let* ((b (aref bar-vec (+ start-idx i)))
                             (o (float (or (plist-get b :open) 0.0)))
                             (c (float (or (plist-get b :close) o)))
                             (vol (float (or (plist-get b :volume) 0.0)))
                             (up-p (>= c o))
                             (cx (+ (* i step) (* 0.5 step)))
                             (vh-px (* sub-h (/ vol v-max)))
                             (keep-pt (or (= pl-stride 1)
                                          (= i 0)
                                          (= i last-i)
                                          (= (mod (+ start-idx i) pl-stride) 0))))
                        (when (> vh-px 0.8)
                          (push (list :rect :x (- cx (* 0.5 body-w))
                                      :y (- (+ sub-top sub-h) vh-px)
                                      :w body-w :h vh-px
                                      :fill (if up-p vol-up-fill vol-dn-fill))
                                cmds))
                        (when keep-pt
                          (when-let* ((m5 (plist-get b :vol_ma5)))
                            (push (list cx (- (+ sub-top sub-h) (* sub-h (min 1.0 (/ m5 v-max))))) v5))
                          (when-let* ((m10 (plist-get b :vol_ma10)))
                            (push (list cx (- (+ sub-top sub-h) (* sub-h (min 1.0 (/ m10 v-max))))) v10)))))
                    (when (>= (length v5) 2)
                      (push (list :polyline :points (nreverse v5) :stroke c1 :line-width 1.15) cmds))
                    (when (>= (length v10) 2)
                      (push (list :polyline :points (nreverse v10) :stroke c2 :line-width 1.15) cmds)))))
               (let ((built (nreverse cmds)))
                 (egaf-untracked
                   (egaf-set-value geom-ref geom)
                   (egaf-set-value cmd-cache (cons ckey (cons geom built))))
                 built)))))))))

(egaf-defcomponent egaf-market-chart-crosshair (&key app bar-vec geom-ref
                                                     mode prev-close main-ind sub-ind
                                                     up-color down-color key)
  "O(1) compositor crosshair overlay, drag-pan & wheel-zoom controller."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (total (length bar-vec))
         (intra-p (equal mode "intraday"))
         (raw-off (if app (egaf-get app :chart-offset 0) 0))
         (raw-cnt (if app (egaf-get app :chart-count 90) 90))
         (win (egaf-market-ui--chart-window total intra-p raw-off raw-cnt))
         (start-idx (nth 0 win))
         (end-idx (nth 1 win))
         (vis-n (max 1 (nth 2 win)))
         (eff-off (nth 3 win))
         (drag-anchor (egaf-use-ref :drag-anchor nil))
         (last-hover (egaf-use-ref :last-hover nil))
         (hide-xhair
          (lambda ()
            (when (and app (egaf-untracked (egaf-value last-hover)))
              (egaf-set-value last-hover nil)
              (let* ((act-idx (max 0 (1- end-idx)))
                     (act-bar (and (> total 0) (aref bar-vec act-idx)))
                     (p-bar (and (> act-idx 0) (aref bar-vec (1- act-idx))))
                     (tel (egaf-market-ui--format-bar-telemetry
                           act-bar p-bar intra-p prev-close main-ind up-color down-color st))
                     (sub-s (egaf-market-ui--format-sub-readout act-bar sub-ind)))
                (egaf-scene-patch-batch
                 app
                 (append
                  `((mkt-xh-vline :opacity 0.0)
                    (mkt-xh-hline :opacity 0.0)
                    (mkt-xh-dot   :opacity 0.0)
                    (mkt-xh-ybg   :opacity 0.0)
                    (mkt-xh-ytxt  :opacity 0.0)
                    (mkt-xh-xbg   :opacity 0.0)
                    (mkt-xh-xtxt  :opacity 0.0)
                    (mkt-xh-subtxt :text ,sub-s)
                    (mkt-tel-day  :text ,(nth 0 tel))
                    (mkt-tel-ohlc :text ,(nth 1 tel) :color ,(nth 2 tel)))
                  (unless intra-p
                    `((mkt-tel-ind :text ,(nth 3 tel)
                                   :color ,(egaf-color-legible "#eab308" (egaf-style-get st :bg) 3.4)))))))))))
    (egaf-vector
     :key (or key 'kline-xhair) :id 'mkt-kline-crosshair
     :width 'fill :height 'fill :flex 1.0 :view-box 'pixel :cursor 'crosshair
     :on-pointer-move
     (lambda (ev)
       (when (and app (> total 0) (null (egaf-untracked (egaf-value drag-anchor))))
         (let* ((g (egaf-untracked (egaf-value geom-ref)))
                (rect (plist-get ev :rect))
                (ox (float (or (nth 0 rect) 0.0)))
                (oy (float (or (nth 1 rect) 0.0)))
                (w (float (or (nth 2 rect) (plist-get g :w) 680.0)))
                (h (float (or (nth 3 rect) (plist-get g :h) 480.0)))
                (lx (float (or (plist-get ev :local-x) 0.0)))
                (ly (float (or (plist-get ev :local-y) 0.0)))
                (axis-w (or (plist-get g :axis-w) (if (< w 460.0) 50.0 60.0)))
                (plot-w (or (plist-get g :plot-w) (max 60.0 (- w axis-w 4.0))))
                (top-pad (or (plist-get g :top-pad) 10.0))
                (bot-axis-h (or (plist-get g :bot-axis-h) 18.0))
                (price-h (or (plist-get g :price-h) (* (max 90.0 (- h top-pad bot-axis-h)) 0.71)))
                (sep-y (or (plist-get g :sep-y) (+ top-pad price-h)))
                (y-lo (or (plist-get g :y-lo) 0.0))
                (y-hi (or (plist-get g :y-hi) 100.0))
                (y-span (max 1e-4 (or (plist-get g :y-span) (- y-hi y-lo))))
                (step (max 0.5 (float (or (plist-get g :step) 6.0))))
                (s-idx (or (plist-get g :start) start-idx))
                (cnt (max 1 (or (plist-get g :count) vis-n)))
                (rel (min (1- cnt) (max 0 (floor (/ (max 0.0 lx) step)))))
                (abs-idx (min (1- total) (max 0 (+ s-idx rel))))
                (qy (float (round ly)))
                (cur-key (cons abs-idx qy)))
           (unless (equal cur-key (egaf-untracked (egaf-value last-hover)))
             (let* ((prev-h (egaf-untracked (egaf-value last-hover)))
                    (idx-changed (not (eql abs-idx (car-safe prev-h))))
                    (hb (aref bar-vec abs-idx))
                    (hc (float (or (plist-get hb :close) 0.0)))
                    (hcx (+ (* rel step) (* 0.5 step)))
                    (close-y (+ top-pad (* price-h (- 1.0 (/ (- hc y-lo) y-span)))))
                    (in-py (and (>= qy top-pad) (<= qy sep-y)))
                    (hy (if in-py qy close-y))
                    (y-px (if in-py
                              (- y-hi (* y-span (/ (- hy top-pad) (max 1.0 price-h))))
                            hc))
                    (ty (min (- sep-y 8.5) (max (+ top-pad 8.5) hy)))
                    (day-str (let ((d (or (plist-get hb :day) "—")))
                               (if (string-empty-p d) "—" d)))
                    (dw (max 56.0 (+ 18.0 (* 6.6 (length day-str)))))
                    (dx (min (- plot-w (* 0.5 dw)) (max (* 0.5 dw) hcx)))
                    (patches
                     `((mkt-xh-vline :x1 ,(+ ox hcx) :y1 ,oy
                                     :x2 ,(+ ox hcx) :y2 ,(+ oy (- h bot-axis-h))
                                     :opacity 1.0)
                       (mkt-xh-hline :x1 ,ox :y1 ,(+ oy hy)
                                     :x2 ,(+ ox plot-w) :y2 ,(+ oy hy)
                                     :opacity 1.0)
                       (mkt-xh-dot   :cx ,(+ ox hcx) :cy ,(+ oy close-y) :opacity 1.0)
                       (mkt-xh-ybg   :x ,(+ ox plot-w 1.0) :y ,(+ oy (- ty 8.5))
                                     :w ,(- axis-w 2.0) :h 17.0 :opacity 1.0)
                       (mkt-xh-ytxt  :x ,(+ ox (- w 4.0)) :y ,(+ oy ty)
                                     :text ,(egaf-market-ui--fmt-price y-px) :opacity 1.0)
                       (mkt-xh-xbg   :x ,(+ ox (- dx (* 0.5 dw))) :y ,(+ oy (- h 17.0))
                                     :w ,dw :h 15.5 :opacity 1.0)
                       (mkt-xh-xtxt  :x ,(+ ox dx) :y ,(+ oy (- h 9.0))
                                     :text ,day-str :opacity 1.0))))
               (egaf-set-value last-hover cur-key)
               (when idx-changed
                 (let* ((pb (and (> abs-idx 0) (aref bar-vec (1- abs-idx))))
                        (tel (egaf-market-ui--format-bar-telemetry
                              hb pb intra-p prev-close main-ind up-color down-color st))
                        (sub-s (egaf-market-ui--format-sub-readout hb sub-ind)))
                   (setq patches
                         (nconc patches
                                `((mkt-xh-subtxt :text ,sub-s)
                                  (mkt-tel-day   :text ,(nth 0 tel))
                                  (mkt-tel-ohlc  :text ,(nth 1 tel) :color ,(nth 2 tel)))
                                (unless intra-p
                                  `((mkt-tel-ind :text ,(nth 3 tel)
                                                 :color ,(egaf-color-legible
                                                          "#eab308" (egaf-style-get st :bg) 3.4))))))))
               (egaf-scene-patch-batch app patches))))))
     :on-hover
     (lambda (ev)
       (when (eq (plist-get ev :type) 'hover-leave)
         (funcall hide-xhair)))
     :on-drag
     (lambda (ev)
       (when (and app (not intra-p) (> total 0))
         (let ((phase (plist-get ev :phase))
               (dx (float (or (plist-get ev :dx) 0.0)))
               (g (egaf-untracked (egaf-value geom-ref))))
           (pcase phase
             ('start
              (let ((cur-o (or (egaf-untracked (egaf-get app :chart-offset)) 0)))
                (egaf-set-value drag-anchor cur-o)
                (funcall hide-xhair)
                (egaf-set app :last-interact-ts (float-time))))
             ((or 'move 'end)
              (let* ((base-o (or (egaf-untracked (egaf-value drag-anchor)) eff-off))
                     (step (max 1.5 (float (or (plist-get g :step) 6.0))))
                     (cnt (min total (max 18 (round (or (egaf-untracked (egaf-get app :chart-count)) 90)))))
                     (m-off (max 0 (- total cnt)))
                     (delta (round (/ dx step)))
                     (next-o (min m-off (max 0 (+ base-o delta)))))
                (when (eq phase 'end)
                  (egaf-set-value drag-anchor nil))
                (unless (eql next-o (egaf-untracked (egaf-get app :chart-offset)))
                  (egaf-batch
                    (egaf-set app :last-interact-ts (float-time))
                    (egaf-set app :chart-offset next-o))
                  (when (>= next-o (max 0 (- m-off 85)))
                    (egaf-market-api-extend-kline-history app)))))))))
     :on-context-menu
     (lambda (ev)
       (when (and app (> total 0))
         (let* ((g (egaf-untracked (egaf-value geom-ref)))
                (lx (float (or (plist-get ev :local-x) 0.0)))
                (ly (float (or (plist-get ev :local-y) 0.0)))
                (step (max 0.5 (float (or (plist-get g :step) 6.0))))
                (s-idx (or (plist-get g :start) start-idx))
                (cnt (max 1 (or (plist-get g :count) vis-n)))
                (rel (min (1- cnt) (max 0 (floor (/ (max 0.0 lx) step)))))
                (abs-idx (min (1- total) (max 0 (+ s-idx rel))))
                (top-pad (or (plist-get g :top-pad) 10.0))
                (price-h (max 1.0 (float (or (plist-get g :price-h) 240.0))))
                (y-lo (or (plist-get g :y-lo) 0.0))
                (y-hi (or (plist-get g :y-hi) 100.0))
                (y-span (max 1e-4 (- y-hi y-lo)))
                (hb (aref bar-vec abs-idx))
                (day-s (or (plist-get hb :day) ""))
                (cur-px (if (and (>= ly top-pad) (<= ly (+ top-pad price-h)))
                            (- y-hi (* y-span (/ (- ly top-pad) price-h)))
                          (float (or (plist-get hb :close) 0.0))))
                (px-str (egaf-market-ui--fmt-price cur-px))
                (sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
                (nm (or (plist-get (plist-get (egaf-untracked (egaf-get app :kline)) :quote) :name) sym))
                (has-dr (consp (plist-get (egaf-untracked (egaf-get app :kline)) :drawings))))
           (egaf-ui-popup-menu
            app ev
            (append
             `((,(format "⚡ 在 %s 设突破预警 (≥)" px-str)
                ,(lambda (_e)
                   (egaf-market-api-alert-add app sym "price_above" cur-px nm))
                :icon plus)
               (,(format "⚡ 在 %s 设跌破预警 (≤)" px-str)
                ,(lambda (_e)
                   (egaf-market-api-alert-add app sym "price_below" cur-px nm))
                :icon info))
             `((,(format "─ 在 %s 标注水平支撑/压力线" px-str)
                  ,(lambda (_e)
                     (egaf-market-api-drawing-add app sym cur-px "支撑/压力"))
                  :icon check)
                 (,(format "╱ 以 %s (%s) 为起点画趋势射线" day-s px-str)
                  ,(lambda (_e)
                     (egaf-batch
                       (egaf-set app :draw-tool 'trend)
                       (egaf-set app :draw-anchor (list :date day-s :price cur-px :idx abs-idx)))))
                 (,(format "黄金分割回撤: 以 %s (%s) 为起点" day-s px-str)
                  ,(lambda (_e)
                     (egaf-batch
                       (egaf-set app :draw-tool 'fib)
                       (egaf-set app :draw-anchor (list :date day-s :price cur-px :idx abs-idx))))))
             (when has-dr
               `(("撤销上一条画线"
                  ,(lambda (_e) (egaf-market-api-drawing-undo app sym)))
                 ("清空本股全部画线"
                  ,(lambda (_e) (egaf-market-api-drawing-clear app sym))
                  :icon close :danger t)))
             `((,(format "↔ 以 %s 为起点开启区间测距" day-s)
                ,(lambda (_e)
                   (egaf-batch
                     (egaf-set app :ruler-active t)
                     (egaf-set app :ruler-a abs-idx)
                     (egaf-set app :ruler-b nil))))
               (,(format "✎ 在 %s 添加/查看盘面随手记" day-s)
                ,(lambda (_e)
                   (egaf-market-ui-open-notes app sym day-s)))
               separator
               (,(format "按 %s 送入模拟盘条件计划单" px-str)
                ,(lambda (_e)
                   (egaf-market-ui-open-ticket
                    app :symbol sym :side 'long :price cur-px :order-kind 'plan)))))))))
     :on-click
     (lambda (ev)
       (when (and app (> total 0))
         (let* ((g (egaf-untracked (egaf-value geom-ref)))
                (lx (float (or (plist-get ev :local-x) 0.0)))
                (ly (float (or (plist-get ev :local-y) 0.0)))
                (step (max 0.5 (float (or (plist-get g :step) 6.0))))
                (s-idx (or (plist-get g :start) start-idx))
                (cnt (max 1 (or (plist-get g :count) vis-n)))
                (rel (min (1- cnt) (max 0 (floor (/ (max 0.0 lx) step)))))
                (abs-idx (min (1- total) (max 0 (+ s-idx rel))))
                (top-pad (or (plist-get g :top-pad) 10.0))
                (price-h (max 1.0 (float (or (plist-get g :price-h) 240.0))))
                (y-lo (or (plist-get g :y-lo) 0.0))
                (y-hi (or (plist-get g :y-hi) 100.0))
                (y-span (max 1e-4 (- y-hi y-lo)))
                (hb (aref bar-vec abs-idx))
                (day-s (or (plist-get hb :day) ""))
                (click-px (if (and (>= ly top-pad) (<= ly (+ top-pad price-h)))
                              (- y-hi (* y-span (/ (- ly top-pad) price-h)))
                            (float (or (plist-get hb :close) 0.0))))
                (sym (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899"))
                (dtool (egaf-untracked (egaf-get app :draw-tool)))
                (mods (plist-get ev :modifiers)))
           (cond
            ((eq dtool 'hline)
             (egaf-set app :draw-tool nil)
             (egaf-market-api-drawing-add app sym click-px "支撑/压力"))
            ((memq dtool '(trend fib))
             (let ((anc (egaf-untracked (egaf-get app :draw-anchor))))
               (if (null anc)
                   (egaf-set app :draw-anchor (list :date day-s :price click-px :idx abs-idx))
                 (egaf-batch
                   (egaf-set app :draw-tool nil)
                   (egaf-set app :draw-anchor nil))
                 (egaf-market-api-drawing-add-2pt
                  app sym (symbol-name dtool)
                  (plist-get anc :date) (plist-get anc :price) day-s click-px))))
            ((or (egaf-untracked (egaf-get app :ruler-active))
                 (memq 'shift mods))
             (let ((ra (egaf-untracked (egaf-get app :ruler-a)))
                   (rb (egaf-untracked (egaf-get app :ruler-b))))
               (egaf-batch
                 (cond
                  ((or (null ra) (and ra rb))
                   (egaf-set app :ruler-a abs-idx)
                   (egaf-set app :ruler-b nil))
                  (t
                   (egaf-set app :ruler-b abs-idx))))))))))
     :on-wheel
     (lambda (ev)
       (when (and app (not intra-p) (> total 0))
         (funcall hide-xhair)
         (let* ((dx (float (or (plist-get ev :dx) 0.0)))
                (dy (float (or (plist-get ev :dy) 0.0)))
                (precise-p (or (plist-get ev :precise)
                               (eq (plist-get ev :code) 1)))
                (lx (float (or (plist-get ev :local-x) 0.0)))
                (g (egaf-untracked (egaf-value geom-ref)))
                (pw (max 40.0 (float (or (plist-get g :plot-w) 600.0))))
                (step-px (max 3.5 (float (or (plist-get g :step) 6.5))))
                (anchor (min 1.0 (max 0.0 (/ lx pw)))))
           (cond
            ((> (abs dx) (* 1.15 (abs dy)))
             (if precise-p
                 (egaf-market-ui-chart-pan-smooth app (/ dx step-px))
               (egaf-market-ui-chart-pan app (if (> dx 0) 4 -4))))
            ((> (abs dy) 0.04)
             (if precise-p
                 (let* ((cdy (min 24.0 (max -24.0 dy)))
                        (fac (exp (* (- cdy) 0.0040))))
                   (egaf-market-ui-chart-zoom app fac anchor t))
               (let* ((cdy (min 6.0 (max -6.0 dy)))
                      (fac (exp (* (- cdy) 0.032))))
                 (egaf-market-ui-chart-zoom app fac anchor nil))))))))
     :on-double-click
     (lambda (_ev)
       (funcall hide-xhair)
       (when app (egaf-market-ui-chart-reset app)))
     :render
     (lambda (w h)
       (let* ((g (egaf-untracked (egaf-value geom-ref)))
              (axis-w (or (plist-get g :axis-w) (if (< w 460.0) 50.0 60.0)))
              (plot-w (or (plist-get g :plot-w) (max 60.0 (- w axis-w 4.0))))
              (top-pad (or (plist-get g :top-pad) 10.0))
              (bot-axis-h (or (plist-get g :bot-axis-h) 18.0))
              (usable-h (max 90.0 (- h top-pad bot-axis-h)))
              (price-h (or (plist-get g :price-h) (* usable-h 0.71)))
              (sep-y (or (plist-get g :sep-y) (+ top-pad price-h)))
              (act-idx (max 0 (1- end-idx)))
              (act-bar (and (> total 0) (aref bar-vec act-idx)))
              (muted-col (egaf-style-get st :text-muted))
              (bg-col (egaf-style-get st :bg))
              (ch-col (egaf-color-alpha (egaf-style-get st :text) 0.36))
              (tag-bg (if (egaf-style-get st :dark) "#334155" "#1e293b")))
         (list
          (list :text :id 'mkt-xh-subtxt :x 8.0 :y (+ sep-y 8.0)
                :text (egaf-market-ui--format-sub-readout act-bar sub-ind)
                :size 9.5 :font nfont :color muted-col :valign 'middle)
          (list :line :id 'mkt-xh-vline :x1 0.0 :y1 0.0 :x2 0.0 :y2 (- h bot-axis-h)
                :stroke ch-col :line-width 1.0 :opacity 0.0)
          (list :line :id 'mkt-xh-hline :x1 0.0 :y1 sep-y :x2 plot-w :y2 sep-y
                :stroke ch-col :line-width 1.0 :opacity 0.0)
          (list :circle :id 'mkt-xh-dot :cx 0.0 :cy sep-y :r 3.3
                :fill bg-col :stroke (egaf-style-get st :text) :line-width 1.5 :opacity 0.0)
          (list :rect :id 'mkt-xh-ybg :x (+ plot-w 1.0) :y sep-y
                :w (- axis-w 2.0) :h 17.0 :radius 2.0 :fill tag-bg :opacity 0.0)
          (list :text :id 'mkt-xh-ytxt :x (- w 4.0) :y sep-y
                :text "0" :size 9.5 :font nfont :weight 'bold :color "#ffffff"
                :align 'right :valign 'middle :opacity 0.0)
          (list :rect :id 'mkt-xh-xbg :x 0.0 :y (- h 17.0)
                :w 56.0 :h 15.5 :radius 2.0 :fill tag-bg :opacity 0.0)
          (list :text :id 'mkt-xh-xtxt :x 28.0 :y (- h 9.0)
                :text "0" :size 9.5 :font nfont :weight 'bold :color "#ffffff"
                :align 'center :valign 'middle :opacity 0.0)))))))

(egaf-defcomponent egaf-market-kline-chart (&key bars live-bars symbol period mode prev-close
                                                 main-ind sub-ind show-cyq
                                                 price-lines drawings draw-anchor note-dates
                                                 overlay-bars overlay-name
                                                 ruler-a ruler-b
                                                 compact
                                                 up-color down-color
                                                 (height 'fill) flex key id)
  "Zero-jank GPU chart isolating static candles from crosshair overlay."
  (let* ((st (egaf-use-style))
         (app (egaf-use-app))
         (eff-bars (if (and live-bars app)
                       (or (egaf-get app :kline-bars) bars)
                     bars))
         (geom-ref (egaf-use-ref :chart-geom nil))
         (bar-vec (egaf-use-memo :bar-vec (list eff-bars) (lambda () (vconcat eff-bars))))
         (nbars (length bar-vec))
         (intra-p (equal mode "intraday"))
         (m-ind (or main-ind 'ma))
         (s-ind (if intra-p 'vol (or sub-ind 'vol)))
         (bg-col (egaf-style-get st :bg)))
    (if (= nbars 0)
        (let ((node-missing (and (not (eq egfx-default-backend 'mock))
                                 (not (plist-get (egaf-market-api-node-info) :ok)))))
          (egaf-box :key (or key 'kline-empty) :width 'fill :height height :flex flex
                    :align 'center :justify 'center :bg bg-col
            (egaf-text (if node-missing
                           "等待 Node.js 18+ 运行时就绪后加载行情（请点击上方「一键安装内置 Node」或选择本地路径）"
                         (format "正在加载 %s 行情序列…" (or symbol "")))
                       :size 12.0 :color (egaf-style-get st :text-muted))))
      (egaf-vstack
       :key (or key id 'kline-root) :id (or id 'mkt-kline-chart)
       :width 'fill :height (or height 'fill) :flex (or flex 1.0) :bg bg-col
       (unless compact
         (egaf-market-chart-telemetry
          :key (format "%s-tel" (or key "kline")) :app app :bar-vec bar-vec
          :mode mode :prev-close prev-close :main-ind m-ind
          :up-color up-color :down-color down-color))
       (egaf-zstack
        :key (format "%s-stage" (or key "kline")) :width 'fill :height 'fill :flex 1.0
        (egaf-market-chart-base
         :key (format "%s-base" (or key "kline"))
         :app (unless compact app) :bar-vec bar-vec :bars-ref eff-bars :geom-ref geom-ref
         :symbol symbol :period (or period "1D") :mode mode :prev-close prev-close
         :main-ind m-ind :sub-ind s-ind :show-cyq show-cyq
         :price-lines price-lines :drawings drawings :draw-anchor draw-anchor
         :note-dates note-dates
         :overlay-bars overlay-bars :overlay-name overlay-name
         :ruler-a ruler-a :ruler-b ruler-b
         :up-color up-color :down-color down-color)
        (unless compact
          (egaf-market-chart-crosshair
           :key (format "%s-xhair" (or key "kline"))
           :app app :bar-vec bar-vec :geom-ref geom-ref
           :mode mode :prev-close prev-close :main-ind m-ind :sub-ind s-ind
           :up-color up-color :down-color down-color)))))))

;;;; Component 2: F9 GPU Financial Growth Bar+Line Chart & 15-Day Capital Flow Chart

(egaf-defcomponent egaf-market-f9-bar-chart (&key title items val-key yoy-key
                                                  bar-color line-color
                                                  up-color down-color signed-p
                                                  (height 148.0) key)
  "Render F9 historical financial bar+YoY chart or signed daily capital flow."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (chron (reverse items)))
    (egaf-vstack
     :key (or key 'f9-bchart) :width 'fill :height height :padding '(8 10) :gap 4.0
     :bg (egaf-style-get st :surface) :radius 4.0
     :border (list 1.0 (egaf-style-get st :border))
     (egaf-hstack :width 'fill :height 16.0 :justify 'between :align 'center
       (egaf-text title :size 11.5 :weight 'bold :color (egaf-style-get st :text))
       (when yoy-key
         (egaf-text "柱: 亿 · 线: 同比%" :size 9.5 :color (egaf-style-get st :text-muted))))
     (egaf-vector
      :key (format "%s-vec" (or key "f9")) :width 'fill :flex 1.0 :view-box 'pixel
      :render
      (lambda (w h)
        (let* ((n (length chron))
               (cmds nil)
               (pad-t 14.0)
               (pad-b 18.0)
               (pad-x 10.0)
               (pw (max 40.0 (- w (* 2 pad-x))))
               (ph (max 30.0 (- h pad-t pad-b)))
               (muted (egaf-style-get st :text-muted))
               (grid (egaf-style-get st :border-subtle)))
          (when (> n 0)
            (if signed-p
                (let ((mabs 1.0)
                      (zy (+ pad-t (* 0.5 ph)))
                      (step (/ pw (float n))))
                  (dolist (it chron)
                    (setq mabs (max mabs (abs (float (or (plist-get it val-key) 0.0))))))
                  (push (list :line :x1 pad-x :y1 zy :x2 (+ pad-x pw) :y2 zy
                              :stroke grid :line-width 1.0)
                        cmds)
                  (cl-loop
                   for it in chron for i from 0
                   for v = (float (or (plist-get it val-key) 0.0))
                   for cx = (+ pad-x (* i step) (* 0.5 step))
                   for bw = (max 4.0 (min 22.0 (* step 0.62)))
                   for bh = (* (* 0.44 ph) (/ (abs v) mabs))
                   for col = (if (>= v 0) up-color down-color) do
                   (push (list :rect :x (- cx (* 0.5 bw))
                               :y (if (>= v 0) (- zy bh) zy)
                               :w bw :h (max 1.5 bh) :radius 1.5
                               :fill (egaf-color-alpha col 0.80))
                         cmds)
                   (when (or (= i 0) (= i (1- n)) (= (mod i (max 1 (/ n 4))) 0))
                     (push (list :text :x cx :y (- h 6.0)
                                 :text (or (plist-get it :day) "")
                                 :size 9.0 :font nfont :color muted :align 'center)
                           cmds))))
              (let ((vmax 1.0)
                    (ymin 0.0)
                    (ymax 10.0)
                    (step (/ pw (float n)))
                    (yoy-pts nil))
                (dolist (it chron)
                  (let ((v (float (or (plist-get it val-key) 0.0)))
                        (y (plist-get it yoy-key)))
                    (setq vmax (max vmax (abs v)))
                    (when (numberp y)
                      (setq ymin (min ymin y) ymax (max ymax y)))))
                (let ((yspan (max 1.0 (- ymax ymin))))
                  (cl-loop
                   for it in chron for i from 0
                   for v = (float (or (plist-get it val-key) 0.0))
                   for yv = (plist-get it yoy-key)
                   for cx = (+ pad-x (* i step) (* 0.5 step))
                   for bw = (max 8.0 (min 28.0 (* step 0.54)))
                   for bh = (* ph (min 1.0 (/ (max 0.0 v) (* vmax 1.12))))
                   for by = (- (+ pad-t ph) bh) do
                   (push (list :rect :x (- cx (* 0.5 bw)) :y by :w bw :h (max 2.0 bh)
                               :radius 2.0 :fill (egaf-color-alpha bar-color 0.72))
                         cmds)
                   (push (list :text :x cx :y (max 7.0 (- by 5.0))
                               :text (format "%.1f" v)
                               :size 9.0 :font nfont :color (egaf-style-get st :text-secondary)
                               :align 'center)
                         cmds)
                   (when (numberp yv)
                     (push (list cx (+ pad-t (* ph (- 1.0 (/ (- yv ymin) yspan))))) yoy-pts))
                   (push (list :text :x cx :y (- h 6.0)
                               :text (replace-regexp-in-string "\\`20" "" (or (plist-get it :report) ""))
                               :size 9.0 :font nfont :color muted :align 'center)
                         cmds))
                  (when (and line-color (>= (length yoy-pts) 2))
                    (push (list :polyline :points (nreverse yoy-pts)
                                :stroke line-color :line-width 1.5)
                          cmds))))))
          (nreverse cmds)))))))

;;;; Component 2b: F9 3-Year Historical Valuation Percentile Band GPU Chart

(egaf-defcomponent egaf-market-f9-val-band-chart (&key band (height 152.0) key)
  "Render 3-Year PE(TTM) Historical Valuation Percentile Channel (`P20/Med/P80')."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (pe-pl (plist-get band :pe))
         (pb-pl (plist-get band :pb))
         (zone (or (plist-get band :zone) "估值适中"))
         (series (plist-get band :series))
         (cur-pe (plist-get pe-pl :current))
         (pct-pe (plist-get pe-pl :percentile))
         (p20 (plist-get pe-pl :p20))
         (med (plist-get pe-pl :median))
         (p80 (plist-get pe-pl :p80))
         (zvariant (cond ((member zone '("低估区" "合理偏低")) 'success)
                         ((equal zone "偏高估区") 'warning)
                         (t 'accent))))
    (egaf-vstack
     :key (or key 'f9-val-band) :id 'mkt-f9-val-band
     :width 'fill :height height :padding '(8 12) :gap 4.0
     :bg (egaf-style-get st :surface) :radius 4.0
     :border (list 1.0 (egaf-style-get st :border))
     (egaf-hstack :width 'fill :min-height 20.0 :gap 8.0 :wrap t :justify 'between :align 'center
       (egaf-hstack :gap 8.0 :wrap t :align 'center
         (egaf-text "近三年 PE(TTM) 历史估值分位带" :size 12.0 :weight 'bold
                    :color (egaf-style-get st :text))
         (egaf-ui-badge (format "%s · 分位 %.1f%%" zone (or pct-pe 50.0))
                     :variant zvariant :size 'xs :style st))
       (egaf-text (format "当前 PE %.2f  ·  低估线(P20) %.1f  ·  中位数 %.1f  ·  高估线(P80) %.1f%s"
                          (or cur-pe 0.0) (or p20 0.0) (or med 0.0) (or p80 0.0)
                          (if (plist-get pb-pl :percentile)
                              (format "  ·  PB分位 %.0f%%" (plist-get pb-pl :percentile))
                            ""))
                  :size 10.0 :font nfont :color (egaf-style-get st :text-secondary) :ellipsis t))
     (egaf-vector
      :key 'f9-val-vec :width 'fill :flex 1.0 :view-box 'pixel
      :render
      (lambda (w h)
        (let* ((n (length series))
               (cmds nil)
               (pad-l 8.0)
               (pad-r 52.0)
               (pad-t 8.0)
               (pad-b 16.0)
               (pw (max 40.0 (- w pad-l pad-r)))
               (ph (max 30.0 (- h pad-t pad-b)))
               (acc (egaf-style-get st :accent))
               (ok-c (egaf-color-legible (egaf-style-get st :success) (egaf-style-get st :bg) 3.8))
               (wn-c (egaf-color-legible (egaf-style-get st :warning) (egaf-style-get st :bg) 3.8))
               (muted (egaf-style-get st :text-muted)))
          (when (>= n 2)
            (let ((vmin 1e9)
                  (vmax -1e9))
              (dolist (pt series)
                (when-let* ((v (plist-get pt :pe)))
                  (setq vmin (min vmin (float v))
                        vmax (max vmax (float v)))))
              (dolist (lv (list p20 med p80 cur-pe))
                (when (numberp lv)
                  (setq vmin (min vmin (float lv))
                        vmax (max vmax (float lv)))))
              (let* ((span (max 1.0 (- vmax vmin)))
                     (ylo (max 0.0 (- vmin (* span 0.10))))
                     (yhi (+ vmax (* span 0.10)))
                     (yspan (max 1.0 (- yhi ylo)))
                     (val-y (lambda (v)
                              (+ pad-t (* ph (- 1.0 (/ (- (float v) ylo) yspan))))))
                     (pts nil))
                (when (and (numberp p20) (numberp p80))
                  (let ((y80 (funcall val-y p80))
                        (y20 (funcall val-y p20)))
                    (push (list :rect :x pad-l :y (min y80 y20)
                                :w pw :h (max 2.0 (abs (- y20 y80)))
                                :fill (egaf-color-alpha acc 0.08))
                          cmds)))
                (dolist (band-ln (list (list p80 (format "P80 %.1f" (or p80 0.0)) wn-c)
                                       (list med (format "Med %.1f" (or med 0.0)) muted)
                                       (list p20 (format "P20 %.1f" (or p20 0.0)) ok-c)))
                  (when (numberp (car band-ln))
                    (let ((ly (funcall val-y (car band-ln))))
                      (push (list :line :x1 pad-l :y1 ly :x2 (+ pad-l pw) :y2 ly
                                  :stroke (egaf-color-alpha (nth 2 band-ln) 0.55)
                                  :line-width 1.0)
                            cmds)
                      (push (list :text :x (- w 4.0) :y ly :text (nth 1 band-ln)
                                  :size 9.0 :font nfont :color (nth 2 band-ln)
                                  :align 'right :valign 'middle)
                            cmds))))
                (cl-loop
                 for pt in series for i from 0
                 for v = (plist-get pt :pe)
                 for x = (+ pad-l (* pw (/ (float i) (float (1- n))))) do
                 (when (numberp v)
                   (push (list x (funcall val-y v)) pts))
                 (when (or (= i 0) (= i (1- n)) (= (mod i (max 1 (/ n 4))) 0))
                   (push (list :text :x (min (- (+ pad-l pw) 20.0) (max (+ pad-l 20.0) x))
                               :y (- h 5.0) :text (or (plist-get pt :day) "")
                               :size 9.0 :font nfont :color muted :align 'center)
                         cmds)))
                (setq pts (nreverse pts))
                (when (>= (length pts) 2)
                  (push (list :polyline :points pts :stroke acc :line-width 1.65) cmds)
                  (let ((last-pt (car (last pts))))
                    (push (list :circle :cx (car last-pt) :cy (cadr last-pt)
                                :r 3.5 :fill acc)
                          cmds))))))
          (nreverse cmds)))))))

;;;; Component 3: Options IV Smile & Squarified Sector Treemap

(egaf-defcomponent egaf-market-iv-smile-chart (&key rows atm-strike selected-strike
                                                    up-color down-color (height 136.0) key)
  "Render Call & Put Implied Volatility Smile curves across strikes."
  (ignore atm-strike)
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (call-col up-color)
         (put-col down-color))
    (egaf-vstack
     :key (or key 'iv-smile) :width 'fill :height height :padding '(6 12 8 12) :gap 4.0
     :bg (egaf-style-get st :bg)
     (egaf-hstack :width 'fill :height 16.0 :justify 'between :align 'center :dom-ignore t
       (egaf-text "隐含波动率微笑曲线 (IV Smile)" :size 11.0 :weight 'bold
                  :color (egaf-style-get st :text-secondary))
       (egaf-hstack :gap 12.0 :align 'center
         (egaf-text "● Call IV" :size 10.5 :color call-col)
         (egaf-text "● Put IV" :size 10.5 :color put-col)))
     (egaf-vector
      :key 'iv-smile-vec :width 'fill :flex 1.0 :view-box 'pixel
      :render
      (lambda (w h)
        (let* ((cmds nil)
               (n (length rows))
               (iv-min 1e9)
               (iv-max 0.0)
               (pad-l 8.0)
               (pad-r 42.0)
               (pad-t 6.0)
               (pad-b 16.0)
               (pw (max 40.0 (- w pad-l pad-r)))
               (ph (max 30.0 (- h pad-t pad-b))))
          (dolist (r rows)
            (dolist (k '(:C_iv :P_iv))
              (when-let* ((v (plist-get r k)))
                (when (and (numberp v) (> v 0.1) (< v 250.0))
                  (setq iv-min (min iv-min v) iv-max (max iv-max v))))))
          (when (and (>= n 2) (< iv-min 1e8))
            (let* ((lo (max 0.0 (- iv-min 2.0)))
                   (hi (+ iv-max 2.5))
                   (span (max 1.0 (- hi lo)))
                   (iv-y (lambda (v) (+ pad-t (* ph (- 1.0 (/ (- v lo) span))))))
                   (idx-x (lambda (i) (+ pad-l (* pw (/ (float i) (float (1- n)))))))
                   (c-pts nil)
                   (p-pts nil)
                   (grid-col (egaf-style-get st :border-subtle))
                   (muted (egaf-style-get st :text-muted)))
              (dotimes (gi 3)
                (let* ((f (/ (float gi) 2.0))
                       (gy (+ pad-t (* ph f)))
                       (gv (- hi (* span f))))
                  (push (list :line :x1 pad-l :y1 gy :x2 (+ pad-l pw) :y2 gy
                              :stroke grid-col :line-width 1.0)
                        cmds)
                  (push (list :text :x (- w 2.0) :y gy :text (format "%.1f%%" gv)
                              :size 9.5 :font nfont :color muted
                              :align 'right :valign 'middle)
                        cmds)))
              (cl-loop
               for r in rows for i from 0
               for x = (funcall idx-x i)
               for k = (plist-get r :strike) do
               (when-let* ((civ (plist-get r :C_iv)))
                 (when (and (> civ 0.1) (< civ 250.0))
                   (push (list x (funcall iv-y civ)) c-pts)))
               (when-let* ((piv (plist-get r :P_iv)))
                 (when (and (> piv 0.1) (< piv 250.0))
                   (push (list x (funcall iv-y piv)) p-pts)))
               (when (plist-get r :is_atm)
                 (push (list :line :x1 x :y1 pad-t :x2 x :y2 (+ pad-t ph)
                             :stroke (egaf-color-alpha (egaf-style-get st :accent) 0.55)
                             :line-width 1.2)
                       cmds)
                 (push (list :text :x x :y (- h 6.0) :text (format "ATM %g" k)
                             :size 9.5 :font nfont :weight 'bold
                             :color (egaf-style-get st :accent) :align 'center)
                       cmds))
               (when (and selected-strike (numberp k) (< (abs (- k selected-strike)) 1e-5))
                 (push (list :line :x1 x :y1 pad-t :x2 x :y2 (+ pad-t ph)
                             :stroke (egaf-color-alpha (egaf-style-get st :text) 0.35)
                             :line-width 1.0)
                       cmds)))
              (when (>= (length c-pts) 2)
                (push (list :polyline :points (nreverse c-pts) :stroke call-col :line-width 1.6) cmds))
              (when (>= (length p-pts) 2)
                (push (list :polyline :points (nreverse p-pts) :stroke put-col :line-width 1.6) cmds))))
          (nreverse cmds)))))))

(defun egaf-market-ui--treemap-worst (areas short-side)
  "Compute worst aspect ratio of laying AREAS strip along SHORT-SIDE."
  (let ((sum (apply #'+ areas))
        (rmax (apply #'max areas))
        (rmin (max 1e-6 (apply #'min areas)))
        (s2 (* (max 1.0 short-side) (max 1.0 short-side))))
    (if (<= sum 1e-6)
        1e9
      (max (/ (* s2 rmax) (* sum sum))
           (/ (* sum sum) (* s2 rmin))))))

(defun egaf-market-ui--layout-treemap (items x y w h)
  "Squarify weighted ITEMS into balanced near-square `(ITEM X Y W H)' tiles.
Implements Bruls-Huizing-van Wijk (2000) squarification with damped turnover
weights so active sectors stand out without crushing smaller boards into
unreadable skinny slivers."
  (when (and items (> w 2.0) (> h 2.0))
    (let* ((weighted
            (sort (mapcar
                   (lambda (it)
                     (let ((amt (max 18.0 (min 3200.0
                                               (float (or (plist-get it :amount_yi) 55.0))))))
                       (cons it (expt amt 0.56))))
                   items)
                  (lambda (a b) (> (cdr a) (cdr b)))))
           (tot-wt (max 1e-6 (cl-loop for p in weighted sum (cdr p))))
           (scale (/ (* (float w) (float h)) tot-wt))
           (rem (mapcar (lambda (p) (cons (car p) (* (cdr p) scale))) weighted))
           (rx (float x))
           (ry (float y))
           (rw (float w))
           (rh (float h))
           (out nil))
      (while (and rem (> rw 1.0) (> rh 1.0))
        (let* ((horiz-strip (< rw rh))
               (short-side (min rw rh))
               (row (list (car rem)))
               (rest (cdr rem)))
          (while (and rest
                      (let* ((cur-areas (mapcar #'cdr row))
                             (nxt-areas (append cur-areas (list (cdar rest)))))
                        (<= (egaf-market-ui--treemap-worst nxt-areas short-side)
                            (egaf-market-ui--treemap-worst cur-areas short-side))))
            (setq row (append row (list (car rest)))
                  rest (cdr rest)))
          (let* ((row-area (cl-loop for p in row sum (cdr p)))
                 (thick (if (> short-side 0.0) (/ row-area short-side) 0.0))
                 (cursor (if horiz-strip rx ry)))
            (dolist (p row)
              (let ((span (if (> thick 0.0) (/ (cdr p) thick) 0.0)))
                (if horiz-strip
                    (push (list (car p) cursor ry span thick) out)
                  (push (list (car p) rx cursor thick span) out))
                (setq cursor (+ cursor span))))
            (if horiz-strip
                (setq ry (+ ry thick)
                      rh (max 0.0 (- rh thick)))
              (setq rx (+ rx thick)
                    rw (max 0.0 (- rw thick)))))
          (setq rem rest)))
      (nreverse out))))

(egaf-defcomponent egaf-market-treemap (&key sectors up-color down-color on-pick key)
  "Interactive squarified GPU sector heatmap with 4-tier adaptive tile labels."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (top-sec (seq-take sectors 22))
         (rects-box (egaf-use-ref :tiles nil)))
    (egaf-vector
     :key (or key 'sector-treemap) :id 'mkt-sector-treemap
     :width 'fill :height 'fill :flex 1.0 :view-box 'pixel :cursor 'hand
     :on-click
     (lambda (ev)
       (let ((px (plist-get ev :local-x))
             (py (plist-get ev :local-y))
             (tiles (egaf-value rects-box)))
         (when (and (numberp px) (numberp py) (functionp on-pick))
           (cl-loop for tile in tiles
                    for sec = (nth 0 tile)
                    for tx = (nth 1 tile) for ty = (nth 2 tile)
                    for tw = (nth 3 tile) for th = (nth 4 tile)
                    when (and (>= px tx) (<= px (+ tx tw))
                              (>= py ty) (<= py (+ ty th)))
                    return (funcall on-pick sec)))))
     :render
     (lambda (w h)
       (let* ((pad 6.0)
              (tiles (egaf-market-ui--layout-treemap
                      top-sec pad pad (max 40.0 (- w (* 2 pad))) (max 40.0 (- h (* 2 pad)))))
              (surf (egaf-style-get st :surface-2))
              (bg (egaf-style-get st :bg))
              (txt-col (egaf-color-legible (egaf-style-get st :text) bg 4.5))
              (sub-col (egaf-style-get st :text-secondary))
              (cmds nil))
         (egaf-untracked (egaf-set-value rects-box tiles))
         (dolist (tile tiles)
           (let* ((sec (nth 0 tile))
                  (tx (+ (nth 1 tile) 1.5))
                  (ty (+ (nth 2 tile) 1.5))
                  (tw (max 4.0 (- (nth 3 tile) 3.0)))
                  (th (max 4.0 (- (nth 4 tile) 3.0)))
                  (cx (+ tx (* 0.5 tw)))
                  (cy (+ ty (* 0.5 th)))
                  (nm (or (plist-get sec :name) ""))
                  (pct (float (or (plist-get sec :change_pct) 0.0)))
                  (pct-s (egaf-market-ui--fmt-pct pct))
                  (ldr (or (plist-get sec :leader) ""))
                  (intensity (min 0.56 (max 0.08 (* 0.14 (abs pct)))))
                  (dir-col (cond ((> pct 0.02) up-color)
                                 ((< pct -0.02) down-color)
                                 (t surf)))
                  (pct-col (cond ((> pct 0.02) up-color)
                                 ((< pct -0.02) down-color)
                                 (t sub-col)))
                  (fill-col (egaf-color-mix surf dir-col intensity))
                  (bd-col (egaf-color-mix (egaf-style-get st :border) dir-col
                                          (min 0.65 (* 1.1 intensity)))))
             (push (list :rect :x tx :y ty :w tw :h th :radius 3.5
                         :fill fill-col :stroke bd-col :line-width 1.0)
                   cmds)
             (cond
              ;; Tier 1: Roomy tile -> 3 lines (Name + %Chg + Leader)
              ((and (>= tw 92.0) (>= th 58.0) (not (string-empty-p ldr)))
               (let ((nsz (if (>= tw 128.0) 12.5 11.5)))
                 (push (list :text :x cx :y (- cy 13.0)
                             :text (egaf-market-ui--trunc-tile-text nm tw nsz)
                             :size nsz :weight 'bold :color txt-col
                             :align 'center :valign 'middle)
                       cmds)
                 (push (list :text :x cx :y (+ cy 2.0)
                             :text pct-s :size 11.0 :font nfont :weight 'bold
                             :color pct-col :align 'center :valign 'middle)
                       cmds)
                 (push (list :text :x cx :y (+ cy 17.0)
                             :text (egaf-market-ui--trunc-tile-text ldr tw 9.5)
                             :size 9.5 :color sub-col
                             :align 'center :valign 'middle)
                       cmds)))
              ;; Tier 2: Standard tile -> 2 lines (Name + %Chg)
              ((and (>= tw 46.0) (>= th 31.0))
               (let ((nsz (if (>= tw 82.0) 11.5 10.5)))
                 (push (list :text :x cx :y (- cy 7.0)
                             :text (egaf-market-ui--trunc-tile-text nm tw nsz)
                             :size nsz :weight 'bold :color txt-col
                             :align 'center :valign 'middle)
                       cmds)
                 (push (list :text :x cx :y (+ cy 8.0)
                             :text pct-s :size (if (>= tw 64.0) 10.5 9.5)
                             :font nfont :weight 'bold :color pct-col
                             :align 'center :valign 'middle)
                       cmds)))
              ;; Tier 3: Wide shallow strip -> single combined line ("Name +1.2%")
              ((and (>= tw 68.0) (>= th 16.0))
               (push (list :text :x cx :y cy
                           :text (egaf-market-ui--trunc-tile-text
                                  (format "%s %s" nm pct-s) tw 10.0)
                           :size 10.0 :weight 'bold :color txt-col
                           :align 'center :valign 'middle)
                     cmds))
              ;; Tier 4: Small compact tile -> short truncated board name
              ((and (>= tw 26.0) (>= th 15.0))
               (push (list :text :x cx :y cy
                           :text (egaf-market-ui--trunc-tile-text nm tw 9.5)
                           :size 9.5 :weight 'bold :color txt-col
                           :align 'center :valign 'middle)
                     cmds)))))
         (nreverse cmds))))))

;;;; Shared Chrome: Top Global Pulse Tape & Research-First Toolbar

(defun egaf-market-ui--render-pulse-tape (app st vw)
  "Render 30px top global benchmark ticker tape + A-share breadth thermometer."
  (let* ((bms (egaf-get app :benchmarks))
         (show-br (egaf-get app :show-breadth t))
         (nfont (egaf-market-ui--num-font st))
         (breadth (egaf-get app :breadth))
         (max-n (cond ((< vw 460.0) 1)
                      ((< vw 660.0) 2)
                      ((< vw 880.0) 3)
                      ((< vw 1100.0) 4)
                      ((< vw 1280.0) (if show-br 5 6))
                      (t (if show-br 7 8))))
         (vis-bms (seq-take bms max-n))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (up-n (or (plist-get breadth :up) 0))
         (dn-n (or (plist-get breadth :down) 0))
         (fl-n (or (plist-get breadth :flat) 0))
         (tot (max 1 (+ up-n dn-n fl-n)))
         (turn-yi (or (plist-get breadth :turnover_yi) 0)))
    (egaf-hstack
     :key 'mkt-pulse-tape :id 'mkt-pulse-tape
     :width 'fill :height 30.0 :padding '(0 10) :gap 4.0 :align 'center
     :bg (egaf-style-get st :surface-chrome)
     :border-bottom (list 1.0 (egaf-style-get st :border))
     :overflow 'hidden :dom-ignore t
     (mapcar
      (lambda (bm)
        (let* ((sym (plist-get bm :symbol))
               (nm (or (plist-get bm :name) sym))
               (px (plist-get bm :last))
               (pct (plist-get bm :change_pct))
               (col (egaf-market-ui--delta-color app st pct))
               (act (equal sym (egaf-get app :selected-symbol))))
          (egaf-hstack
           :key (format "bm-%s" sym)
           :id (intern (format "mkt-bm-%s" sym))
           :height 22.0 :padding '(0 8) :gap 5.0 :align 'center :justify 'center :radius 3.5
           :cursor 'hand :flex-shrink 0.0
           :bg (when act (if (egaf-style-get st :dark)
                             (egaf-color-alpha "#ffffff" 0.12)
                           (egaf-color-alpha "#0f172a" 0.08)))
           :hover (list :bg (egaf-style-get st :surface-hover))
           :on-click (lambda (_e)
                       (egaf-set app :tab 'terminal)
                       (egaf-market-api-select-symbol app sym))
           (egaf-text (replace-regexp-in-string "指数\\'" "" nm)
                      :size 11.0 :weight (if act 'bold 'medium)
                      :color (if act (egaf-style-get st :text)
                               (egaf-style-get st :text-secondary))
                      :ellipsis nil)
           (egaf-text (egaf-market-ui--fmt-price px)
                      :size 11.0 :font nfont :weight 'bold :color col :ellipsis nil)
           (egaf-text (egaf-market-ui--fmt-pct pct)
                      :size 10.5 :font nfont :color col :ellipsis nil))))
      vis-bms)
     (egaf-spacer)
     (when (and show-br (>= vw 760.0) (> (+ up-n dn-n) 0))
       (egaf-hstack :gap 7.0 :align 'center :flex-shrink 0.0
         (egaf-hstack :gap 3.0 :align 'center
           (egaf-text (format "▲%d" up-n) :size 10.5 :font nfont :color up-col :ellipsis nil)
           (egaf-hstack :width 48.0 :height 4.0 :radius 2.0 :overflow 'hidden
                        :bg (egaf-style-get st :track)
             (egaf-box :width (* 48.0 (/ (float up-n) tot)) :height 'fill :bg up-col)
             (egaf-box :width (* 48.0 (/ (float fl-n) tot)) :height 'fill
                       :bg (egaf-style-get st :text-muted))
             (egaf-box :flex 1.0 :height 'fill :bg dn-col))
           (egaf-text (format "▼%d" dn-n) :size 10.5 :font nfont :color dn-col :ellipsis nil))
         (when (and (>= vw 940.0) (> turn-yi 0))
           (egaf-text (format "两市 %d亿" (round turn-yi))
                      :size 10.5 :font nfont
                      :color (egaf-style-get st :text-muted) :ellipsis nil)))))))

(defun egaf-market-ui--render-toolbar (app st vw)
  "Render clean research-first toolbar with centered 6-workspace tabs and alerts."
  (let* ((paused (egaf-get app :paused nil))
         (tab (egaf-get app :tab 'terminal))
         (in-settings (eq tab 'settings))
         (watch-open (egaf-get app :watch-open t))
         (f5-open (if (>= vw 1020.0)
                      (egaf-get app :f5-dock-open t)
                    (egaf-get app :f5-drawer-open nil)))
         (alerts (egaf-get app :alerts))
         (act-alerts (cl-count-if (lambda (a) (and (plist-get a :enabled)
                                                   (not (plist-get a :triggered))))
                                  alerts))
         (trig-alerts (cl-count-if (lambda (a) (plist-get a :triggered)) alerts))
         (short-tabs-p (< vw 740.0)))
    (egaf-ui-toolbar
     :id 'mkt-toolbar :height 42.0 :breakpoint 1060.0
     :left
     (cond
      (in-settings
       (list
        (egaf-market-ui--chip
         "← 返回看盘" :id 'mkt-btn-settings-back :st st
         :filled-idle t :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
         :tooltip "返回先前工作区 (ESC / S)"
         :on-click (lambda (_e)
                     (egaf-market-ui-switch-tab
                      app (or (egaf-untracked (egaf-get app :prev-tab)) 'terminal))))))
      ((eq tab 'terminal)
       (list
        (egaf-market-ui--chip
         "自选" :id 'mkt-btn-watch :st st
         :active watch-open :filled-idle t :dot t
         :height 26.0 :pad-x 8.5 :radius 5.0 :font-size 11.0
         :tooltip "折叠或展开左侧自选列表 (z)"
         :on-click (lambda (_e)
                     (egaf-update app :watch-open #'not)
                     (egaf-market-api-save-settings app)))
        (egaf-market-ui--chip
         "盘口F5" :id 'mkt-btn-f5dock :st st
         :active f5-open :filled-idle t :dot t
         :height 26.0 :pad-x 8.5 :radius 5.0 :font-size 11.0
         :tooltip "折叠或展开右侧五档盘口与异动雷达 (p)"
         :on-click (lambda (_e)
                     (if (>= vw 1020.0)
                         (progn
                           (egaf-update app :f5-dock-open #'not)
                           (egaf-market-api-save-settings app))
                       (egaf-update app :f5-drawer-open #'not))))))
      (t nil))
     :center
     (egaf-ui-segmented
      (if short-tabs-p
          '((terminal "看盘")
            (screener "选股")
            (f9       "F9")
            (boards   "板块")
            (options  "期权")
            (review   "复盘")
            (paper    "持仓"))
        '((terminal "看盘")
          (screener "选股")
          (f9       "F9资料")
          (boards   "板块")
          (options  "期权")
          (review   "复盘/数据")
          (paper    "持仓/模拟")))
      :bind :tab
      :on-change (lambda (next) (egaf-market-ui-switch-tab app next))
      :id 'mkt-tabs
      :item-width (cond ((< vw 520.0) nil)
                        ((< vw 740.0) 46.0)
                        ((< vw 1180.0) 52.0)
                        (t 58.0)))
     :right
     (list
      (egaf-market-ui--chip
       (cond (paused "已暂停")
             ((egaf-get app :is-snapshot nil) "快照同步")
             (t "实时"))
       :id 'mkt-btn-pause :st st
       :active (not paused)
       :dot t :dot-color (if paused
                             (egaf-style-get st :warning)
                           (egaf-style-get st :accent))
       :height 26.0 :pad-x 8.0 :radius 5.0 :font-size 11.0
       :tooltip "暂停或恢复实时行情刷新 (SPC)"
       :on-click (lambda (_e)
                   (egaf-update app :paused #'not)
                   (egaf-market-api-save-settings-async app)))
      (egaf-market-ui--chip
       (if (> (+ act-alerts trig-alerts) 0)
           (format "预警 %d" (+ act-alerts trig-alerts))
         "预警")
       :id 'mkt-btn-alerts :st st
       :active (> trig-alerts 0) :gold (> trig-alerts 0) :filled-idle t
       :dot (> act-alerts 0) :dot-color (if (> trig-alerts 0)
                                            (egaf-style-get st :warning)
                                          (egaf-style-get st :accent))
       :height 26.0 :pad-x 8.5 :radius 5.0 :font-size 11.0
       :tooltip "管理实时到价突破与涨跌幅异动预警 (a)"
       :on-click (lambda (_e) (egaf-market-ui-open-alerts app)))
      (egaf-market-ui--chip
       "设置"
       :id 'mkt-btn-settings :st st
       :active in-settings :filled-idle t
       :height 26.0 :pad-x 8.5 :radius 5.0 :font-size 11.0
       :tooltip "界面配色、字体、顶部指数定制与看盘默认偏好 (S)"
       :on-click (lambda (_e) (egaf-market-ui-toggle-settings app)))
      (egaf-ui-search-bar
       :id 'mkt-btn-search :radius 3.0 :height 26.0 :keycap "/"
       :placeholder "搜全市场代码/拼音/名称"
       :width (cond ((< vw 460.0) 102.0)
                    ((< vw 1140.0) 104.0)
                    ((< vw 1280.0) 148.0)
                    (t 190.0))
       :on-search (lambda (_ev) (egaf-market-ui-open-search app)))))))

;;;; Workspace 1 (`terminal'): Adaptive Watchlist + Multi-Period Chart + F5 Dock

(defun egaf-market-ui--watch-cn-p (row)
  "Return non-nil when watchlist ROW belongs to A-share markets."
  (member (plist-get row :market) '("CN" "CN-IDX")))

(defun egaf-market-ui--watch-hkus-p (row)
  "Return non-nil when watchlist ROW belongs to HK/US/FX markets."
  (member (plist-get row :market) '("HK" "US" "FX")))

(defun egaf-market-ui--watch-fut-p (row)
  "Return non-nil when watchlist ROW belongs to futures markets."
  (equal (plist-get row :market) "FUT"))

(defun egaf-market-ui--render-watchlist-pane (app st watch-w)
  "Render watchlist table with custom user groups adapting to WATCH-W."
  (let* ((mkt-filter (egaf-get app :watch-filter 'all))
         (groups (egaf-get app :watchlist-groups))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (compact-p (< watch-w 224.0))
         (px-col-w (if compact-p 54.0 62.0))
         (pct-col-w (if compact-p 56.0 64.0))
         (pill-w (if compact-p 48.0 56.0))
         (name-min-w (if compact-p 70.0 88.0))
         (rows (egaf-get app :watchlist))
         (active-grp (and (stringp mkt-filter)
                          (cl-find mkt-filter groups :test #'equal
                                   :key (lambda (g) (plist-get g :id))))))
    (egaf-vstack :key 'watch-pane :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :surface)
      (egaf-hstack :width 'fill :min-height 28.0 :padding '(4 6)
                   :gap 3.0 :row-gap 3.0 :wrap t :align 'center
                   :bg (egaf-style-get st :bg-subtle)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (append
         (mapcar
          (lambda (pair)
            (let ((k (car pair))
                  (lbl (cdr pair)))
              (egaf-market-ui--chip
               lbl :key (format "wf-%s" k) :id (intern (format "mkt-wf-%s" k))
               :st st :active (eq mkt-filter k)
               :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 10.0
               :on-click (lambda (_e) (egaf-set app :watch-filter k)))))
          '((all . "全部") (cn . "沪深") (hkus . "港美") (fut . "期货")))
         (mapcar
          (lambda (grp)
            (let ((gid (plist-get grp :id))
                  (gnm (or (plist-get grp :name) "分组")))
              (egaf-market-ui--chip
               gnm :key (format "wf-g-%s" gid)
               :id (intern (format "mkt-wf-grp-%s" gid))
               :st st :active (equal mkt-filter gid)
               :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 10.0
               :tooltip "左键筛选分组 · 右键重命名或删除分组"
               :on-click (lambda (_e) (egaf-set app :watch-filter gid))
               :on-context-menu
               (lambda (ev)
                 (egaf-ui-popup-menu
                  app ev
                  `((,(format "重命名分组「%s」…" gnm)
                     ,(lambda (_e)
                        (let ((nn (read-string "新分组名称: " gnm)))
                          (unless (string-empty-p (string-trim nn))
                            (egaf-market-api-group-save app nn gid)))))
                    separator
                    (,(format "删除分组「%s」" gnm)
                     ,(lambda (_e) (egaf-market-api-group-delete app gid))
                     :icon close :danger t)))))))
          groups)
         (list
          (egaf-market-ui--chip
           "+组" :key "wf-add-g" :id 'mkt-wf-add-group
           :st st :filled-idle t
           :height 20.0 :pad-x 6.0 :radius 3.5 :font-size 9.5
           :tooltip "新建自定义自选分组 (自动纳入当前选中标的)"
           :on-click
           (lambda (_e)
             (let ((gnm (read-string "新建自选分组名称 (如 核心持仓 / AI算力): ")))
               (unless (string-empty-p (string-trim gnm))
                 (egaf-market-api-group-save
                  app gnm nil (egaf-untracked (egaf-get app :selected-symbol))))))))))
      (egaf-ui-data-table
       :key 'watch-dt :id 'mkt-watch-table :scroll-id 'mkt-watch-scroll
       :flex 1.0 :row-height 35.0
       :row-id :symbol :bind :selected-symbol
       :dom-collection 'watchlist
       :dom-title "Watchlist (C-x C-q reorder / add code / delete)"
       :dom-editable t
       :dom-format-row #'egaf-market-dom-format-watch
       :on-dom-commit (lambda (diff rollback)
                        (egaf-market-dom-commit-watch app diff rollback))
       :where (cond
               (active-grp
                (let ((gsyms (plist-get active-grp :symbols)))
                  (lambda (r) (member (plist-get r :symbol) gsyms))))
               ((eq mkt-filter 'cn)   #'egaf-market-ui--watch-cn-p)
               ((eq mkt-filter 'hkus) #'egaf-market-ui--watch-hkus-p)
               ((eq mkt-filter 'fut)  #'egaf-market-ui--watch-fut-p)
               (t nil))
       :rows rows
       :on-select (lambda (row _id _idx)
                    (egaf-market-api-select-symbol app (plist-get row :symbol)))
       :on-activate (lambda (row _id _idx)
                      (let ((sym (plist-get row :symbol)))
                        (egaf-market-api-select-symbol app sym)
                        (egaf-market-ui-switch-tab app 'f9)))
       :on-context-menu
       (lambda (ev row _id _idx)
         (let ((sym (plist-get row :symbol))
               (nm (or (plist-get row :name) "")))
           (egaf-ui-popup-menu
            app ev
            (append
             `((,(format "▲ 置顶 %s 到自选首位" nm)
                ,(lambda (_e) (egaf-market-api-watchlist-pin-top app sym)))
               (,(format "查看 %s F9 深度资料" nm)
                ,(lambda (_e)
                   (egaf-market-api-select-symbol app sym)
                   (egaf-market-ui-switch-tab app 'f9))
                :icon info)
               (,(format "⚡ 设置 %s 到价/异动预警…" nm)
                ,(lambda (_e) (egaf-market-ui-open-alerts app sym))
                :icon plus)
               (,(format "✎ 打开 %s Org 投研笔记" nm)
                ,(lambda (_e)
                   (when (fboundp 'egaf-market-open-note)
                     (egaf-market-open-note sym))))
               (,(format "在模拟盘买入 %s" nm)
                ,(lambda (_e)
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
             `(separator
               ("从自选列表移除"
                ,(lambda (_e) (egaf-market-ui-toggle-watchlist app sym))
                :icon close :danger t))))))
       :columns
       `((:key :name :title "标的" :width (:minmax ,name-min-w (:fr 1))
          :render
          ,(lambda (_v row is-sel s)
             (let ((nm (or (plist-get row :name) ""))
                   (code (egaf-market-ui--short-code (plist-get row :symbol))))
               (egaf-vstack :width 'fill :padding '(2 4) :gap 1.0 :justify 'center :overflow 'hidden
                 (egaf-text nm :size (if compact-p 11.0 11.5)
                            :weight (if is-sel 'bold 'medium)
                            :color (egaf-style-get s :text) :ellipsis t)
                 (egaf-text code :size 9.0 :font (egaf-market-ui--num-font s)
                            :color (egaf-style-get s :text-muted) :ellipsis t)))))
         (:key :last :sort-key last :title "最新" :width ,px-col-w :align right :mono t
          :format ,(lambda (v _r) (egaf-market-ui--fmt-price v))
          :color ,(lambda (_v r _s)
                    (egaf-market-ui--delta-color app st (plist-get r :change_pct))))
         (:key :change_pct :sort-key pct :title "涨跌" :width ,pct-col-w :align right :mono t
          :render
          ,(lambda (v _r _sel s)
             (let* ((n (float (or v 0.0)))
                    (col (cond ((> n 0.001) up-col)
                               ((< n -0.001) dn-col)
                               (t (egaf-style-get s :text-muted))))
                    (pill-bg (if (> (abs n) 0.001)
                                 (egaf-color-alpha col 0.14)
                               (egaf-style-get s :bg-subtle))))
               (egaf-box :padding '(0 3) :width 'fill :align 'end :justify 'center
                 (egaf-box :width pill-w :height 19.0 :radius 3.0
                           :align 'center :justify 'center :bg pill-bg
                   (egaf-text (egaf-market-ui--fmt-pct n)
                              :size (if compact-p 9.5 10.0)
                              :font (egaf-market-ui--num-font s) :weight 'bold
                              :color col :ellipsis nil)))))))))))

(defun egaf-market-ui--render-f5-dock (app st &optional in-drawer dock-w)
  "Render Eastmoney-style F5 5-Level Order Book, Ticks, Brief F9 & Capital Flow."
  (let* ((kl (egaf-get app :kline))
         (nfont (egaf-market-ui--num-font st))
         (sym (or (plist-get kl :symbol) (egaf-get app :selected-symbol) "sh601899"))
         (q (plist-get kl :quote))
         (f5 (or (plist-get kl :f5) '()))
         (sub (egaf-get app :f5-sub 'orderbook))
         (prev (or (plist-get q :prev_close) (plist-get q :last) 0.0))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (px-col (lambda (p)
                   (cond ((not (and (numberp p) (numberp prev) (> prev 0)))
                          (egaf-style-get st :text))
                         ((> p (+ prev 1e-4)) up-col)
                         ((< p (- prev 1e-4)) dn-col)
                         (t (egaf-style-get st :text)))))
         (asks (plist-get f5 :asks))
         (bids (plist-get f5 :bids))
         (max-book-vol
          (max 1.0 (float (apply #'max 1
                                 (mapcar (lambda (x) (or (plist-get x :vol) 0))
                                         (append asks bids)))))))
    (egaf-vstack
     :key (if in-drawer 'f5-drawer-root 'f5-dock-root)
     :width (if in-drawer 'fill (or dock-w 264.0)) :height 'fill
     :bg (egaf-style-get st :surface)
     :border-left (unless in-drawer (list 1.0 (egaf-style-get st :border)))
     ;; Sub-Tabs: 五档 | 简况 | 资金 | 异动
     (egaf-hstack
      :width 'fill :height 29.0 :padding '(0 6) :justify 'between :align 'center
      :bg (egaf-style-get st :bg-subtle)
      :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
      (egaf-ui-segmented
       '((orderbook "五档")
         (brief     "简况")
         (flow      "资金")
         (radar     "异动"))
       :bind :f5-sub
       :on-change (lambda (nxt)
                    (egaf-set app :f5-sub nxt)
                    (when (and (eq nxt 'radar)
                               (null (egaf-untracked (egaf-get app :radar-items))))
                      (egaf-market-api-load-radar app)))
       :id (if in-drawer 'mkt-f5-dtabs 'mkt-f5-tabs)
       :height 24.0 :item-width 48.0)
      (unless in-drawer
        (egaf-box :id 'mkt-f5-close :width 20.0 :height 20.0 :radius 3.0
                  :align 'center :justify 'center :cursor 'hand
                  :hover (list :bg (egaf-style-get st :surface-hover))
                  :on-click (lambda (_e) (egaf-set app :f5-dock-open nil))
          (egaf-text "×" :size 12.0 :color (egaf-style-get st :text-muted)))))
     ;; Body
     (egaf-scroll
      :key (if in-drawer 'f5-dscroll 'f5-scroll)
      :scroll-id (if in-drawer 'mkt-f5-dscroll 'mkt-f5-scroll)
      :width 'fill :flex 1.0
      (pcase sub
        ('brief
         (egaf-vstack :width 'fill :padding '(10 10) :gap 8.0
           (egaf-hstack :width 'fill :gap 6.0 :wrap t
             (when (and (stringp (plist-get f5 :industry))
                        (not (string-empty-p (plist-get f5 :industry))))
               (egaf-ui-badge (plist-get f5 :industry) :variant 'accent))
             (when (and (stringp (plist-get f5 :region))
                        (not (string-empty-p (plist-get f5 :region))))
               (egaf-ui-badge (plist-get f5 :region) :variant 'neutral)))
           (egaf-ui-kv-list
            `(("总市值"     . ,(egaf-market-ui--fmt-compact (plist-get f5 :total_cap)))
              ("流通市值"   . ,(egaf-market-ui--fmt-compact (plist-get f5 :float_cap)))
              ("市盈 PE(TTM)" . ,(if (plist-get f5 :pe_ttm) (format "%.2f" (plist-get f5 :pe_ttm)) "—"))
              ("市盈 PE(动)"  . ,(if (plist-get f5 :pe_dyn) (format "%.2f" (plist-get f5 :pe_dyn)) "—"))
              ("市净率 PB"    . ,(if (plist-get f5 :pb) (format "%.2f" (plist-get f5 :pb)) "—"))
              ("净资产 ROE"   . ,(if (plist-get f5 :roe) (format "%.2f%%" (plist-get f5 :roe)) "—"))
              ("销售毛利率"   . ,(if (plist-get f5 :gross_margin) (format "%.2f%%" (plist-get f5 :gross_margin)) "—"))
              ("销售净利率"   . ,(if (plist-get f5 :net_margin) (format "%.2f%%" (plist-get f5 :net_margin)) "—"))
              ("最新营收"     . ,(egaf-market-ui--fmt-compact (plist-get f5 :revenue)))
              ("营收同比"     . ,(egaf-market-ui--fmt-pct (plist-get f5 :rev_yoy)))
              ("净利同比"     . ,(egaf-market-ui--fmt-pct (plist-get f5 :profit_yoy)))
              ("资产负债率"   . ,(if (plist-get f5 :debt_ratio) (format "%.2f%%" (plist-get f5 :debt_ratio)) "—")))
            :row-height 22.0 :font-size 11.0)
           (egaf-ui-button "打开 F9 深度财务与股东投研 ›"
                        :id 'mkt-f5-goto-f9 :variant 'secondary :size 'xs :width 'fill
                        :on-click (lambda (_e) (egaf-market-ui-switch-tab app 'f9)))))
        ('flow
         (let* ((main (or (plist-get f5 :main_inflow) 0.0))
                (sup (or (plist-get f5 :super_inflow) 0.0))
                (lrg (or (plist-get f5 :large_inflow) 0.0))
                (med (or (plist-get f5 :med_inflow) 0.0))
                (sml (or (plist-get f5 :small_inflow) 0.0))
                (fmax (max 1.0 (abs main) (abs sup) (abs lrg) (abs med) (abs sml))))
           (egaf-vstack :width 'fill :padding '(10 10) :gap 9.0
             (egaf-vstack :width 'fill :padding '(8 10) :gap 3.0 :radius 4.0
                          :bg (egaf-style-get st :bg-subtle)
                          :border (list 1.0 (egaf-style-get st :border-subtle))
               (egaf-text "今日主力净流入" :size 10.5 :color (egaf-style-get st :text-muted))
               (egaf-text (egaf-market-ui--fmt-signed-compact (plist-get f5 :main_inflow))
                          :size 16.0 :font nfont :weight 'bold
                          :color (egaf-market-ui--delta-color app st main)))
             (mapcar
              (lambda (row)
                (let* ((lbl (car row))
                       (val (cdr row))
                       (vnum (float (or val 0.0)))
                       (col (egaf-market-ui--delta-color app st vnum))
                       (pct-w (* 100.0 (min 1.0 (/ (abs vnum) fmax)))))
                  (egaf-vstack :width 'fill :gap 3.0
                    (egaf-hstack :width 'fill :justify 'between
                      (egaf-text lbl :size 10.5 :color (egaf-style-get st :text-secondary))
                      (egaf-text (egaf-market-ui--fmt-signed-compact val)
                                 :size 10.5 :font nfont :weight 'bold :color col))
                    (egaf-hstack :width 'fill :height 6.0 :radius 2.0 :overflow 'hidden
                                 :bg (egaf-style-get st :track)
                      (egaf-box :width (max 3.0 (* 2.2 pct-w)) :height 'fill :bg col)))))
              `(("超大单净额" . ,(plist-get f5 :super_inflow))
                ("大单净额"   . ,(plist-get f5 :large_inflow))
                ("中单净额"   . ,(plist-get f5 :med_inflow))
                ("小单净额"   . ,(plist-get f5 :small_inflow))))
             (egaf-ui-button "查看近 15 日主力资金趋势 (F9) ›"
                          :variant 'ghost :size 'xs :width 'fill
                          :on-click (lambda (_e) (egaf-market-ui-switch-tab app 'f9))))))
        ('radar
         (let ((ritems (egaf-get app :radar-items)))
           (egaf-vstack :id 'mkt-f5-radar-scroll :width 'fill :padding '(8 10) :gap 6.0
             (egaf-hstack :width 'fill :justify 'between :align 'center
               (egaf-text "盘口大单与封板异动雷达" :size 10.5 :weight 'bold
                          :color (egaf-style-get st :text-secondary))
               (egaf-market-ui--chip
                "刷新" :id 'mkt-f5-radar-refresh :st st :filled-idle t
                :height 19.0 :pad-x 6.5 :font-size 9.5
                :on-click (lambda (_e) (egaf-market-api-load-radar app))))
             (if (null ritems)
                 (egaf-text "正在同步全市场盘口实时异动流…"
                            :size 10.5 :color (egaf-style-get st :text-muted))
               (mapcar
                (lambda (ri)
                  (let* ((rsym (plist-get ri :symbol))
                         (rnm (or (plist-get ri :name) ""))
                         (rtag (or (plist-get ri :tag) "异动"))
                         (rbull (plist-get ri :bull))
                         (rcol (if rbull up-col dn-col)))
                    (egaf-hstack :width 'fill :height 22.0 :padding '(0 4) :gap 5.0 :radius 3.0
                                 :align 'center :cursor 'hand
                                 :hover (list :bg (egaf-style-get st :surface-hover))
                                 :on-click (lambda (_e) (egaf-market-api-select-symbol app rsym))
                      (egaf-text (or (plist-get ri :time) "") :width 46.0 :size 9.5 :font nfont
                                 :color (egaf-style-get st :text-muted) :flex-shrink 0.0)
                      (egaf-text rnm :width 60.0 :size 10.5 :weight 'medium
                                 :color (egaf-style-get st :text) :ellipsis t :flex-shrink 0.0)
                      (egaf-box :padding '(0 4) :height 16.0 :radius 2.5 :flex-shrink 0.0
                                :align 'center :justify 'center
                                :bg (egaf-color-alpha rcol 0.16)
                        (egaf-text rtag :size 9.0 :weight 'bold :color rcol :ellipsis nil))
                      (egaf-text (or (plist-get ri :detail) "") :flex 1.0 :align 'right
                                 :size 9.5 :font nfont :color rcol :ellipsis t))))
                (seq-take ritems 28))))))
        (_ ;; `orderbook': 5-Level Order Book + Weibi + Internals + Tick-by-Tick Prints
         (let* ((wb (plist-get f5 :weibi))
                (wc (plist-get f5 :weicha))
                (bid-ratio (if (numberp wb) (min 0.95 (max 0.05 (* 0.5 (+ 1.0 (/ wb 100.0))))) 0.5))
                (ticks (plist-get f5 :ticks)))
           (egaf-vstack :width 'fill :padding '(8 10) :gap 7.0
             ;; Weibi / Weicha Bar
             (egaf-vstack :width 'fill :gap 3.0
               (egaf-hstack :width 'fill :justify 'between
                 (egaf-text (format "委比 %s" (if (numberp wb) (format "%+.2f%%" wb) "—"))
                            :size 10.0 :font nfont
                            :color (egaf-market-ui--delta-color app st wb))
                 (egaf-text (format "委差 %s" (if (numberp wc) (format "%+d" (round wc)) "—"))
                            :size 10.0 :font nfont
                            :color (egaf-market-ui--delta-color app st wc)))
               (egaf-hstack :width 'fill :height 4.0 :radius 2.0 :overflow 'hidden
                            :bg (egaf-style-get st :track)
                 (egaf-box :flex bid-ratio :height 'fill :bg up-col)
                 (egaf-box :flex (- 1.0 bid-ratio) :height 'fill :bg dn-col)))
             ;; Asks 卖5..卖1
             (egaf-vstack :width 'fill :gap 2.0
               (if (null asks)
                   (egaf-text "暂无五档委卖盘口" :size 10.5 :color (egaf-style-get st :text-muted))
                 (mapcar
                  (lambda (lv)
                    (let* ((n (plist-get lv :level))
                           (p (plist-get lv :price))
                           (v (or (plist-get lv :vol) 0))
                           (bar-w (max 2.0 (* 64.0 (/ (float v) max-book-vol)))))
                      (egaf-hstack :width 'fill :height 18.0 :align 'center :gap 4.0
                        (egaf-text (format "卖%d" n) :width 28.0 :size 10.0
                                   :color (egaf-style-get st :text-muted))
                        (egaf-text (egaf-market-ui--fmt-price p) :width 64.0 :align 'right
                                   :size 10.5 :font nfont :weight 'medium
                                   :color (funcall px-col p))
                        (egaf-spacer)
                        (egaf-box :width bar-w :height 10.0 :radius 1.5
                                  :bg (egaf-color-alpha dn-col 0.22))
                        (egaf-text (format "%d" (round v)) :width 48.0 :align 'right
                                   :size 10.0 :font nfont
                                   :color (egaf-style-get st :text-secondary)))))
                  asks)))
             (egaf-divider)
             ;; Bids 买1..买5
             (egaf-vstack :width 'fill :gap 2.0
               (mapcar
                (lambda (lv)
                  (let* ((n (plist-get lv :level))
                         (p (plist-get lv :price))
                         (v (or (plist-get lv :vol) 0))
                         (bar-w (max 2.0 (* 64.0 (/ (float v) max-book-vol)))))
                    (egaf-hstack :width 'fill :height 18.0 :align 'center :gap 4.0
                      (egaf-text (format "买%d" n) :width 28.0 :size 10.0
                                 :color (egaf-style-get st :text-muted))
                      (egaf-text (egaf-market-ui--fmt-price p) :width 64.0 :align 'right
                                 :size 10.5 :font nfont :weight 'medium
                                 :color (funcall px-col p))
                      (egaf-spacer)
                      (egaf-box :width bar-w :height 10.0 :radius 1.5
                                :bg (egaf-color-alpha up-col 0.22))
                      (egaf-text (format "%d" (round v)) :width 48.0 :align 'right
                                 :size 10.0 :font nfont
                                 :color (egaf-style-get st :text-secondary)))))
                bids))
             (egaf-divider)
             ;; Compact 2-Col F5 Market Internals
             (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 4.0 :width 'fill
               (egaf-hstack :justify 'between
                 (egaf-text "均价" :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-text (egaf-market-ui--fmt-price (plist-get f5 :avg_price))
                            :size 10.0 :font nfont :color (egaf-style-get st :text)))
               (egaf-hstack :justify 'between
                 (egaf-text "量比" :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-text (if (plist-get f5 :vol_ratio) (format "%.2f" (plist-get f5 :vol_ratio)) "—")
                            :size 10.0 :font nfont :color (egaf-style-get st :text)))
               (egaf-hstack :justify 'between
                 (egaf-text "换手" :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-text (if (plist-get f5 :turnover_pct) (format "%.2f%%" (plist-get f5 :turnover_pct)) "—")
                            :size 10.0 :font nfont :color (egaf-style-get st :text)))
               (egaf-hstack :justify 'between
                 (egaf-text "振幅" :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-text (if (plist-get f5 :amplitude_pct) (format "%.2f%%" (plist-get f5 :amplitude_pct)) "—")
                            :size 10.0 :font nfont :color (egaf-style-get st :text)))
               (egaf-hstack :justify 'between
                 (egaf-text "外盘" :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-text (egaf-market-ui--fmt-compact (plist-get f5 :outer_vol))
                            :size 10.0 :font nfont :color up-col))
               (egaf-hstack :justify 'between
                 (egaf-text "内盘" :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-text (egaf-market-ui--fmt-compact (plist-get f5 :inner_vol))
                            :size 10.0 :font nfont :color dn-col))
               (egaf-hstack :justify 'between
                 (egaf-text "涨停" :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-text (egaf-market-ui--fmt-price (plist-get f5 :limit_up))
                            :size 10.0 :font nfont :color up-col))
               (egaf-hstack :justify 'between
                 (egaf-text "跌停" :size 10.0 :color (egaf-style-get st :text-muted))
                 (egaf-text (egaf-market-ui--fmt-price (plist-get f5 :limit_down))
                            :size 10.0 :font nfont :color dn-col)))
             (egaf-divider)
             ;; Live Tick-by-Tick Prints (`逐笔成交明细')
             (egaf-hstack :width 'fill :justify 'between
               (egaf-text "逐笔成交明细" :size 10.5 :weight 'bold
                          :color (egaf-style-get st :text-secondary))
               (egaf-text (egaf-market-ui--short-code sym) :size 9.5 :font nfont
                          :color (egaf-style-get st :text-muted)))
             (if (null ticks)
                 (egaf-text "暂无逐笔成交数据" :size 10.0 :color (egaf-style-get st :text-muted))
               (mapcar
                (lambda (tk)
                  (let* ((dir (plist-get tk :dir))
                         (dcol (cond ((equal dir "B") up-col)
                                     ((equal dir "S") dn-col)
                                     (t (egaf-style-get st :text-muted)))))
                    (egaf-hstack :width 'fill :height 17.0 :align 'center :justify 'between
                      (egaf-text (or (plist-get tk :time) "") :width 58.0
                                 :size 9.5 :font nfont :color (egaf-style-get st :text-muted))
                      (egaf-text (egaf-market-ui--fmt-price (plist-get tk :price))
                                 :width 62.0 :align 'right :size 10.0 :font nfont
                                 :color (funcall px-col (plist-get tk :price)))
                      (egaf-text (format "%d" (round (or (plist-get tk :vol) 0)))
                                 :width 48.0 :align 'right :size 10.0 :font nfont
                                 :color (egaf-style-get st :text-secondary))
                      (egaf-text (or dir " ") :width 16.0 :align 'right
                                 :size 10.0 :font nfont :weight 'bold :color dcol))))
                (seq-take ticks 14)))))))))))

(defun egaf-market-ui--render-multi-chart-grid (app st chart-w layout main-ind sub-ind up-col dn-col)
  "Render `1x2', `2x2', or `mtf' (`分时+日K+周K') multi-chart stage for CHART-W."
  (let* ((nfont (egaf-market-ui--num-font st))
         (focus-slot (or (egaf-get app :grid-focus) 0))
         (gsyms (or (egaf-get app :grid-symbols)
                    '("sh601899" "hk00700" "yh_NVDA" "sh000300")))
         (gklines (or (egaf-get app :grid-klines) (list nil nil nil nil)))
         (main-kl (egaf-get app :kline))
         (main-sym (or (egaf-get app :selected-symbol) "sh601899"))
         (per (or (egaf-get app :period) "1D"))
         (stack-p (< chart-w 560.0))
         (render-cell
          (lambda (slot csym cper badge-lbl)
            (let* ((kl (or (nth slot gklines)
                           (and (equal csym (plist-get main-kl :symbol))
                                (equal cper (plist-get main-kl :period))
                                main-kl)))
                   (q (plist-get kl :quote))
                   (cnm (or (plist-get q :name) (plist-get kl :name) csym))
                   (cpx (plist-get q :last))
                   (cpct (plist-get q :change_pct))
                   (cdcol (egaf-market-ui--delta-color app st cpct))
                   (focused (and (not (eq layout 'mtf)) (= slot focus-slot))))
              (egaf-vstack
               :key (format "mgrid-cell-%s-%d" layout slot)
               :id (intern (format "mkt-grid-cell-%d" slot))
               :width 'fill :height 'fill :flex 1.0 :cursor 'hand
               :bg (egaf-style-get st :bg)
               :border (list 1.0 (if focused
                                     (egaf-style-get st :accent)
                                   (egaf-style-get st :border)))
               :on-click (lambda (_e)
                           (if (eq layout 'mtf)
                               (progn
                                 (egaf-set app :chart-layout '1x1)
                                 (egaf-market-api-select-symbol app csym cper))
                             (egaf-batch
                               (egaf-set app :grid-focus slot)
                               (egaf-set app :selected-symbol csym))))
               (egaf-hstack
                :id (intern (format "mkt-grid-hdr-%d" slot))
                :width 'fill :height 26.0 :padding '(0 8) :gap 6.0 :align 'center
                :bg (if focused
                        (egaf-style-get st :accent-soft)
                      (egaf-style-get st :surface))
                :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                (egaf-text cnm :size 11.5 :weight 'bold
                           :color (egaf-style-get st :text) :ellipsis t)
                (egaf-box :padding '(0 5) :height 17.0 :radius 2.5
                          :align 'center :justify 'center
                          :bg (egaf-style-get st :surface-2)
                  (egaf-text badge-lbl :size 9.5 :font nfont
                             :color (egaf-style-get st :text-secondary) :ellipsis nil))
                (egaf-spacer)
                (when (numberp cpx)
                  (egaf-text (egaf-market-ui--fmt-price cpx)
                             :size 11.0 :font nfont :weight 'bold :color cdcol :ellipsis nil))
                (when (numberp cpct)
                  (egaf-text (egaf-market-ui--fmt-pct cpct)
                             :size 10.5 :font nfont :color cdcol :ellipsis nil))
                (egaf-box :id (intern (format "mkt-grid-max-%d" slot))
                          :width 20.0 :height 18.0 :radius 3.0 :cursor 'hand
                          :align 'center :justify 'center
                          :tooltip "最大化回单图精研"
                          :hover (list :bg (egaf-style-get st :surface-hover))
                          :on-click (lambda (ev)
                                      (egaf-stop-propagation ev)
                                      (egaf-set app :chart-layout '1x1)
                                      (egaf-market-api-select-symbol app csym cper))
                  (egaf-text "⤢" :size 10.5 :color (egaf-style-get st :text-muted))))
               (egaf-market-kline-chart
                :key (format "mgrid-kl-%s-%d-%s-%s" layout slot csym cper)
                :compact t :flex 1.0
                :symbol csym :period cper
                :mode (or (plist-get kl :mode)
                          (if (member cper '("1d" "5d")) "intraday" "candle"))
                :prev-close (or (plist-get kl :prev_close) (plist-get q :prev_close))
                :main-ind main-ind :sub-ind sub-ind
                :bars (plist-get kl :bars)
                :up-color up-col :down-color dn-col))))))
    (pcase layout
      ('1x2
       (if stack-p
           (egaf-vstack :key 'mgrid-1x2-v :id 'mkt-multi-grid
                        :gap 4.0 :padding 4.0 :width 'fill :height 'fill :flex 1.0
                        :bg (egaf-style-get st :bg-subtle)
             (funcall render-cell 0 (or (nth 0 gsyms) main-sym) per per)
             (funcall render-cell 1 (or (nth 1 gsyms) "hk00700") per per))
         (egaf-hstack :key 'mgrid-1x2 :id 'mkt-multi-grid
                      :gap 4.0 :padding 4.0 :width 'fill :height 'fill :flex 1.0
                      :bg (egaf-style-get st :bg-subtle)
           (funcall render-cell 0 (or (nth 0 gsyms) main-sym) per per)
           (funcall render-cell 1 (or (nth 1 gsyms) "hk00700") per per))))
      ('2x2
       (if stack-p
           (egaf-vstack :key 'mgrid-2x2-v :id 'mkt-multi-grid
                        :gap 4.0 :padding 4.0 :width 'fill :height 'fill :flex 1.0
                        :bg (egaf-style-get st :bg-subtle)
             (funcall render-cell 0 (or (nth 0 gsyms) main-sym) per per)
             (funcall render-cell 1 (or (nth 1 gsyms) "hk00700") per per)
             (funcall render-cell 2 (or (nth 2 gsyms) "yh_NVDA") per per)
             (funcall render-cell 3 (or (nth 3 gsyms) "sh000300") per per))
         (egaf-vstack :key 'mgrid-2x2 :id 'mkt-multi-grid
                      :gap 4.0 :padding 4.0 :width 'fill :height 'fill :flex 1.0
                      :bg (egaf-style-get st :bg-subtle)
           (egaf-hstack :gap 4.0 :width 'fill :height 'fill :flex 1.0
             (funcall render-cell 0 (or (nth 0 gsyms) main-sym) per per)
             (funcall render-cell 1 (or (nth 1 gsyms) "hk00700") per per))
           (egaf-hstack :gap 4.0 :width 'fill :height 'fill :flex 1.0
             (funcall render-cell 2 (or (nth 2 gsyms) "yh_NVDA") per per)
             (funcall render-cell 3 (or (nth 3 gsyms) "sh000300") per per)))))
      ('mtf
       (if stack-p
           (egaf-vstack :key 'mgrid-mtf-v :id 'mkt-multi-grid
                        :gap 4.0 :padding 4.0 :width 'fill :height 'fill :flex 1.0
                        :bg (egaf-style-get st :bg-subtle)
             (funcall render-cell 0 main-sym "1d" "分时")
             (funcall render-cell 1 main-sym "1D" "日K")
             (funcall render-cell 2 main-sym "1W" "周K"))
         (egaf-vstack :key 'mgrid-mtf :id 'mkt-multi-grid
                      :width 'fill :height 'fill :flex 1.0 :padding 4.0 :gap 4.0
                      :bg (egaf-style-get st :bg-subtle)
           (funcall render-cell 0 main-sym "1d" "当日分时")
           (egaf-hstack :gap 4.0 :width 'fill :height 'fill :flex 1.15
             (funcall render-cell 1 main-sym "1D" "日K趋势")
             (funcall render-cell 2 main-sym "1W" "周K大周期"))))))))

(defun egaf-market-ui--render-chart-stage (app st chart-w)
  "Render Quote Header, 10-Period/Adj/Indicator Ribbon & 60 FPS Chart for CHART-W."
  (let* ((kl (egaf-get app :kline))
         (nfont (egaf-market-ui--num-font st))
         (sym (or (plist-get kl :symbol) (egaf-get app :selected-symbol) "sh601899"))
         (in-wl (egaf-market-ui--in-watchlist-p app sym))
         (q (or (plist-get kl :quote)
                (cl-find sym (egaf-get app :watchlist)
                         :test #'equal :key (lambda (r) (plist-get r :symbol)))))
         (f5 (or (plist-get kl :f5) '()))
         (nm (or (plist-get q :name) (plist-get kl :name) sym))
         (mkt (or (plist-get q :market) "MKT"))
         (ind-tag (plist-get f5 :industry))
         (last (plist-get q :last))
         (chg (plist-get q :change))
         (pct (plist-get q :change_pct))
         (dcol (egaf-market-ui--delta-color app st pct))
         (period (or (egaf-get app :period) "1D"))
         (adj (or (egaf-get app :adj) "qfq"))
         (main-ind (egaf-get app :main-ind 'ma))
         (sub-ind (egaf-get app :sub-ind 'vol))
         (intra-p (member period '("1d" "5d")))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st)))
    (egaf-vstack :key 'chart-stage :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :bg)
      ;; 1. Quote Telemetry Hero Header (wraps cleanly on narrow splits, zero clipping!)
      (egaf-hstack
       :width 'fill :min-height 52.0 :padding '(6 12)
       :gap 10.0 :row-gap 6.0 :wrap t :align 'center
       :bg (egaf-style-get st :surface)
       :border-bottom (list 1.0 (egaf-style-get st :border))
       (egaf-vstack :gap 3.0 :justify 'center
         (egaf-hstack :gap 5.0 :row-gap 4.0 :wrap t :align 'center
           (egaf-text nm :size 14.5 :weight 'bold :color (egaf-style-get st :text) :ellipsis nil)
           (egaf-box :padding '(1 5) :radius 2.0 :bg (egaf-style-get st :surface-2)
                     :border (list 1.0 (egaf-style-get st :border-subtle))
             (egaf-text (format "%s · %s" (egaf-market-ui--short-code sym) mkt)
                        :size 9.5 :font nfont
                        :color (egaf-style-get st :text-muted) :ellipsis nil))
           (let* ((sess (egaf-market-ui--session-status mkt))
                  (slbl (car sess))
                  (sst (cdr sess))
                  (scol (pcase sst
                          ('open (egaf-style-get st :success))
                          ('pre  (egaf-style-get st :warning))
                          (_     (egaf-style-get st :text-muted)))))
             (egaf-box :id 'mkt-hero-session :height 19.0 :padding '(0 6) :radius 3.0
                       :align 'center :justify 'center
                       :bg (if (eq sst 'closed)
                               (egaf-style-get st :surface-2)
                             (egaf-color-alpha scol 0.15))
                       :border (list 1.0 (if (eq sst 'closed)
                                             (egaf-style-get st :border-subtle)
                                           (egaf-color-alpha scol 0.42)))
               (egaf-text slbl :size 9.2 :weight 'bold :color scol :ellipsis nil)))
           (when (and (>= chart-w 480.0) (stringp ind-tag) (not (string-empty-p ind-tag)))
             (let ((bcode (plist-get f5 :industry_code)))
               (egaf-box :id 'mkt-hero-industry :height 19.0 :padding '(0 7) :radius 3.0
                         :align 'center :justify 'center :cursor 'hand
                         :tooltip "点击查看该行业板块全部成分股"
                         :bg (egaf-style-get st :accent-soft)
                         :hover (list :bg (egaf-color-alpha (egaf-style-get st :accent) 0.24))
                         :on-click (lambda (_e)
                                     (egaf-set app :tab 'screener)
                                     (egaf-market-api-load-screener
                                      app (list :board_code (and (stringp bcode)
                                                                 (not (string-empty-p bcode))
                                                                 bcode)
                                                :board_name ind-tag)))
                 (egaf-text ind-tag :size 9.5 :weight 'medium :align 'center
                            :color (egaf-style-get st :accent) :ellipsis nil))))
           (egaf-market-ui--chip
            (if in-wl "★ 已自选" "+ 自选")
            :id 'mkt-hero-star :st st :active in-wl :gold t :filled-idle t
            :height 19.0 :pad-x 7.0 :radius 3.0 :font-size 9.5
            :tooltip "收藏或移出自选列表 (f)"
            :on-click (lambda (_e) (egaf-market-ui-toggle-watchlist app sym)))
           (let ((nd-cnt (length (plist-get kl :note_dates))))
             (egaf-market-ui--chip
              (if (> nd-cnt 0) (format "● 随手记 %d" nd-cnt) "随手记")
              :id 'mkt-hero-note :st st :active (> nd-cnt 0) :gold (> nd-cnt 0) :filled-idle t
              :height 19.0 :pad-x 7.0 :radius 3.0 :font-size 9.5
              :tooltip "打开当前标的原生 GPU 盘面随手记与 K 线时间轴 (n)"
              :on-click (lambda (_e) (egaf-market-ui-open-notes app sym))))
           (egaf-market-ui--chip
            "F9 深度 ›"
            :id 'mkt-hero-f9 :st st :filled-idle t
            :height 19.0 :pad-x 7.0 :radius 3.0 :font-size 9.5
            :tooltip "打开公司 F9 财务、主营、股东与公告 (3)"
            :on-click (lambda (_e) (egaf-market-ui-switch-tab app 'f9))))
         (egaf-hstack :gap 8.0 :align 'center :wrap t
           (egaf-text (egaf-market-ui--fmt-price last)
                      :size 18.0 :font nfont :weight 'bold :color dcol :ellipsis nil)
           (egaf-text (format "%s%s  (%s)"
                              (if (and (numberp chg) (> chg 0)) "+" "")
                              (if (numberp chg) (egaf-market-ui--fmt-price chg) "0.00")
                              (egaf-market-ui--fmt-pct pct))
                      :size 11.5 :font nfont :weight 'medium :color dcol :ellipsis nil)))
       (egaf-spacer)
       ;; Responsive Metrics Grid scaled strictly to `chart-w` (never overflows!)
       (cond
        ((>= chart-w 790.0)
         (egaf-grid :cols '(94.0 94.0 102.0 106.0) :gap 6.0 :flex-shrink 0.0
           (egaf-hstack :justify 'between
             (egaf-text "最高" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (egaf-market-ui--fmt-price (plist-get q :high))
                        :size 10.0 :font nfont :color up-col))
           (egaf-hstack :justify 'between
             (egaf-text "今开" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (egaf-market-ui--fmt-price (plist-get q :open))
                        :size 10.0 :font nfont :color (egaf-style-get st :text)))
           (egaf-hstack :justify 'between
             (egaf-text "成交额" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (egaf-market-ui--fmt-compact (plist-get q :amount))
                        :size 10.0 :font nfont :color (egaf-style-get st :text)))
           (egaf-hstack :justify 'between
             (egaf-text "总市值" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (egaf-market-ui--fmt-compact (plist-get f5 :total_cap))
                        :size 10.0 :font nfont :color (egaf-style-get st :text)))
           (egaf-hstack :justify 'between
             (egaf-text "最低" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (egaf-market-ui--fmt-price (plist-get q :low))
                        :size 10.0 :font nfont :color dn-col))
           (egaf-hstack :justify 'between
             (egaf-text "昨收" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (egaf-market-ui--fmt-price (plist-get q :prev_close))
                        :size 10.0 :font nfont :color (egaf-style-get st :text-secondary)))
           (egaf-hstack :justify 'between
             (egaf-text "换手率" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (if (plist-get f5 :turnover_pct) (format "%.2f%%" (plist-get f5 :turnover_pct)) "—")
                        :size 10.0 :font nfont :color (egaf-style-get st :text)))
           (egaf-hstack :justify 'between
             (egaf-text "PE-TTM" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (if (plist-get f5 :pe_ttm) (format "%.2f" (plist-get f5 :pe_ttm)) "—")
                        :size 10.0 :font nfont :color (egaf-style-get st :text)))))
        ((>= chart-w 620.0)
         (egaf-grid :cols '(90.0 98.0) :gap 6.0 :flex-shrink 0.0
           (egaf-hstack :justify 'between
             (egaf-text "最高" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (egaf-market-ui--fmt-price (plist-get q :high))
                        :size 10.0 :font nfont :color up-col))
           (egaf-hstack :justify 'between
             (egaf-text "成交额" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (egaf-market-ui--fmt-compact (plist-get q :amount))
                        :size 10.0 :font nfont :color (egaf-style-get st :text)))
           (egaf-hstack :justify 'between
             (egaf-text "最低" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (egaf-market-ui--fmt-price (plist-get q :low))
                        :size 10.0 :font nfont :color dn-col))
           (egaf-hstack :justify 'between
             (egaf-text "换手/PE" :size 10.0 :color (egaf-style-get st :text-muted))
             (egaf-text (format "%s/%s"
                                (if (plist-get f5 :turnover_pct) (format "%.1f%%" (plist-get f5 :turnover_pct)) "—")
                                (if (plist-get f5 :pe_ttm) (format "%.1f" (plist-get f5 :pe_ttm)) "—"))
                        :size 10.0 :font nfont :color (egaf-style-get st :text)))))))
      ;; 2. Eastmoney / TradingView Full Period + Adjustment + Indicator Ribbon
      (egaf-hstack
       :width 'fill :min-height 29.0 :padding '(3 8)
       :gap 3.0 :row-gap 3.0 :wrap t :align 'center
       :bg (egaf-style-get st :surface)
       :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
       (egaf-hstack :gap 2.0 :row-gap 2.0 :wrap t :align 'center
         (mapcar
          (lambda (tf)
            (let ((pcode (car tf))
                  (lbl (cdr tf)))
              (egaf-market-ui--period-tab
               lbl :key (format "tf-%s" pcode) :id (intern (format "mkt-tf-%s" pcode))
               :st st :active (equal period pcode)
               :height 24.0 :pad-x 6.5 :font-size 10.5 :font nfont
               :on-click (lambda (_e) (egaf-market-api-select-symbol app sym pcode adj)))))
          '(("1d" . "分时") ("5d" . "5日") ("5m" . "5分") ("15m" . "15分")
            ("30m" . "30分") ("60m" . "60分") ("1D" . "日K")
            ("1W" . "周K") ("1M" . "月K") ("1Q" . "季K"))))
       (egaf-spacer)
       ;; Adjustment (`前复权/不复权/后复权'), Technical Indicators & Multi-Chart/Overlay/Ruler Tools
       (egaf-hstack :gap 6.0 :row-gap 3.0 :wrap t :align 'center
         (unless intra-p
           (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0
             (mapcar
              (lambda (ap)
                (let ((k (car ap)) (lbl (cdr ap)))
                  (egaf-market-ui--chip
                   lbl :id (intern (format "mkt-adj-%s" k))
                   :st st :active (equal adj k)
                   :height 20.0 :pad-x 6.0 :radius 3.0 :font-size 9.5
                   :on-click (lambda (_e)
                               (egaf-market-api-select-symbol app sym period k)
                               (egaf-market-api-save-settings app)))))
              '(("qfq" . "前复权") ("none" . "不复权") ("hfq" . "后复权")))))
         (unless intra-p
           (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0
             (mapcar
              (lambda (mi)
                (let ((k (car mi)) (lbl (cdr mi)))
                  (egaf-market-ui--chip
                   lbl :id (intern (format "mkt-mind-%s" k))
                   :st st :active (eq main-ind k)
                   :height 20.0 :pad-x 6.0 :radius 3.0 :font-size 9.5 :font nfont
                   :on-click (lambda (_e)
                               (egaf-set app :main-ind k)
                               (egaf-market-api-save-settings app)))))
              '((ma . "MA") (boll . "BOLL") (ema . "EMA")))))
         (unless intra-p
           (egaf-hstack :gap 2.0 :align 'center :flex-shrink 0.0
             (mapcar
              (lambda (si)
                (let ((k (car si)) (lbl (cdr si)))
                  (egaf-market-ui--chip
                   lbl :id (intern (format "mkt-sind-%s" k))
                   :st st :active (eq sub-ind k)
                   :height 20.0 :pad-x 6.0 :radius 3.0 :font-size 9.5 :font nfont
                   :on-click (lambda (_e)
                               (egaf-set app :sub-ind k)
                               (egaf-market-api-save-settings app)))))
              '((vol . "VOL") (macd . "MACD") (kdj . "KDJ") (rsi . "RSI")))))
         (let* ((clayout (or (egaf-get app :chart-layout) '1x1))
                (ovl-sym (egaf-get app :overlay-symbol))
                (ovl-kl (egaf-get app :overlay-kline))
                (ovl-nm (or (plist-get ovl-kl :name)
                            (plist-get (plist-get ovl-kl :quote) :name)
                            ovl-sym))
                (ruler-on (or (egaf-get app :ruler-active)
                              (integerp (egaf-get app :ruler-a))))
                (layout-lbl (pcase clayout
                              ('1x2 "双图1×2")
                              ('2x2 "四图2×2")
                              ('mtf "三周期")
                              (_ "多图"))))
           (egaf-hstack :gap 3.0 :align 'center :flex-shrink 0.0
             (egaf-market-ui--chip
              layout-lbl :id 'mkt-btn-layout :st st
              :active (not (eq clayout '1x1)) :filled-idle t
              :height 20.0 :pad-x 6.5 :radius 3.0 :font-size 9.5
              :tooltip "切换单图 / 双图同屏 / 四图同屏 / 同股三周期共振 (v)"
              :on-click
              (lambda (ev)
                (egaf-ui-popup-menu
                 app ev
                 `(("▣ 单图精研 (1×1)"
                    ,(lambda (_e) (egaf-market-ui-set-chart-layout app '1x1)))
                   ("◫ 双图同屏对比 (1×2)"
                    ,(lambda (_e) (egaf-market-ui-set-chart-layout app '1x2)))
                   ("⊞ 四图同屏看盘 (2×2)"
                    ,(lambda (_e) (egaf-market-ui-set-chart-layout app '2x2)))
                   ("▤ 同股三周期共振 (分时+日K+周K)"
                    ,(lambda (_e) (egaf-market-ui-set-chart-layout app 'mtf)))))))
             (when (and (eq clayout '1x1) (not intra-p))
               (egaf-market-ui--chip
                (if ovl-sym (format "对比:%s ×" ovl-nm) "+对比")
                :id 'mkt-btn-overlay :st st
                :active (not (null ovl-sym)) :filled-idle t
                :height 20.0 :pad-x 6.5 :radius 3.0 :font-size 9.5
                :tooltip "叠加指数或同行标的归一化超额收益曲线"
                :on-click
                (lambda (ev)
                  (if ovl-sym
                      (egaf-market-api-load-overlay app nil)
                    (egaf-ui-popup-menu
                     app ev
                     `(("叠加 沪深300 (000300.SH)"
                        ,(lambda (_e) (egaf-market-api-load-overlay app "sh000300")))
                       ("叠加 上证指数 (000001.SH)"
                        ,(lambda (_e) (egaf-market-api-load-overlay app "sh000001")))
                       ("叠加 创业板指 (399006.SZ)"
                        ,(lambda (_e) (egaf-market-api-load-overlay app "sz399006")))
                       ("叠加 恒生科技 (HSTECH)"
                        ,(lambda (_e) (egaf-market-api-load-overlay app "hkHSTECH")))
                       ("叠加 纳斯达克 (IXIC)"
                        ,(lambda (_e) (egaf-market-api-load-overlay app "yh_^IXIC")))
                       separator
                       ("输入任意股票/指数代码对比…"
                        ,(lambda (_e)
                           (let ((cs (read-string "对比标的代码 (如 sh600519 / hk00700 / yh_NVDA): ")))
                             (unless (string-empty-p (string-trim cs))
                               (egaf-market-api-load-overlay app (string-trim cs))))))
                       separator
                       ("⊞ 打开 2~4 只多股同屏深度 PK…"
                        ,(lambda (_e)
                           (egaf-set app :f9-mode 'pk)
                           (egaf-market-ui-switch-tab app 'f9)
                           (egaf-market-api-load-pk app)))))))))
             (when (and (eq clayout '1x1) (not intra-p))
               (let ((dtool (egaf-get app :draw-tool nil))
                     (ndraw (length (plist-get kl :drawings))))
                 (egaf-market-ui--chip
                  (cond ((eq dtool 'trend) "趋势线…")
                        ((eq dtool 'fib)   "黄金分割…")
                        ((eq dtool 'hline) "水平线…")
                        ((> ndraw 0)       (format "画线 %d" ndraw))
                        (t                 "画线"))
                  :id 'mkt-btn-draw :st st
                  :active (not (null dtool)) :filled-idle t
                  :height 20.0 :pad-x 6.5 :radius 3.0 :font-size 9.5
                  :tooltip "趋势射线 / 斐波那契黄金分割回撤 / 水平支撑压力线 (d)"
                  :on-click
                  (lambda (ev)
                    (if dtool
                        (egaf-batch
                          (egaf-set app :draw-tool nil)
                          (egaf-set app :draw-anchor nil))
                      (egaf-ui-popup-menu
                       app ev
                       `(("╱ 两点趋势射线 (点击两个波段高低点)"
                          ,(lambda (_e)
                             (egaf-batch
                               (egaf-set app :draw-tool 'trend)
                               (egaf-set app :draw-anchor nil))
                             (egaf-ui-notify app "趋势线已开启: 请在 K 线上依次点击起点与终点"
                                          :variant 'info :duration 2.0 :placement 'top-center)))
                         ("黄金分割回撤位 (0% / 38.2% / 50% / 61.8% / 100%)"
                          ,(lambda (_e)
                             (egaf-batch
                               (egaf-set app :draw-tool 'fib)
                               (egaf-set app :draw-anchor nil))
                             (egaf-ui-notify app "黄金分割已开启: 请依次点击波段起点与终点"
                                          :variant 'info :duration 2.0 :placement 'top-center)))
                         ("─ 水平支撑/压力线 (单击任意价位落线)"
                          ,(lambda (_e)
                             (egaf-set app :draw-tool 'hline)
                             (egaf-ui-notify app "水平线已开启: 请在目标价位单击落线"
                                          :variant 'info :duration 1.8 :placement 'top-center)))
                         separator
                         ("撤销上一条画线"
                          ,(lambda (_e) (egaf-market-api-drawing-undo app sym)))
                         ("清空当前标的全部画线"
                          ,(lambda (_e) (egaf-market-api-drawing-clear app sym))
                          :icon close :danger t))))))))
             (when (and (eq clayout '1x1) (not intra-p))
               (egaf-market-ui--chip
                (if ruler-on "测距×" "测距")
                :id 'mkt-btn-ruler :st st
                :active ruler-on :filled-idle t
                :height 20.0 :pad-x 6.5 :radius 3.0 :font-size 9.5
                :tooltip "两根 K 线区间涨幅/振幅/成交额测距尺 (r 或 Shift+点击)"
                :on-click (lambda (_e) (egaf-market-ui-toggle-ruler app))))
             (when (and (eq clayout '1x1) (not intra-p))
               (egaf-market-ui--chip
                "筹码"
                :id 'mkt-btn-cyq :st st
                :active (egaf-get app :show-cyq nil) :filled-idle t
                :height 20.0 :pad-x 6.5 :radius 3.0 :font-size 9.5
                :tooltip "开关右侧筹码分布成本峰与获利比例/90%集中度 (y)"
                :on-click (lambda (_e) (egaf-update app :show-cyq #'not))))))))
      ;; 3. Single 60/120 FPS Main Chart OR Multi-Chart Grid (`1x2` / `2x2` / `mtf`)
      (let ((clayout (or (egaf-get app :chart-layout) '1x1)))
        (if (not (eq clayout '1x1))
            (egaf-market-ui--render-multi-chart-grid
             app st chart-w clayout main-ind sub-ind up-col dn-col)
          (let ((ovl-kl (egaf-get app :overlay-kline)))
            (egaf-market-kline-chart
             :key 'main-kline :id 'mkt-main-kline
             :flex 1.0
             :live-bars t
             :symbol sym
             :period period
             :mode (plist-get kl :mode)
             :prev-close (or (plist-get kl :prev_close) (plist-get q :prev_close))
             :main-ind main-ind
             :sub-ind sub-ind
             :show-cyq (egaf-get app :show-cyq nil)
             :price-lines (egaf-market-ui--collect-symbol-price-lines app sym up-col dn-col st)
             :drawings (plist-get kl :drawings)
             :draw-anchor (egaf-get app :draw-anchor nil)
             :note-dates (plist-get kl :note_dates)
             :overlay-bars (plist-get ovl-kl :bars)
             :overlay-name (or (plist-get ovl-kl :name)
                               (plist-get (plist-get ovl-kl :quote) :name)
                               (egaf-get app :overlay-symbol))
             :ruler-a (egaf-get app :ruler-a)
             :ruler-b (egaf-get app :ruler-b)
             :bars (plist-get kl :bars)
             :up-color up-col
             :down-color dn-col)))))))

(defun egaf-market-ui--render-terminal-tab (app st vw)
  "Render responsive `看盘' research cockpit with exact pane width budgets."
  (let* ((watch-open (egaf-get app :watch-open t))
         (f5-dock-open (and (egaf-get app :f5-dock-open t) (>= vw 1020.0)))
         (f5-w (if (>= vw 1280.0) 272.0 252.0))
         (rem-w (- vw (if f5-dock-open f5-w 0.0)))
         (horiz-watch-p (and watch-open (>= rem-w 650.0)))
         (watch-w (if horiz-watch-p
                      (min 262.0 (max 236.0 (round (* rem-w 0.24))))
                    vw))
         (chart-w (if horiz-watch-p (- rem-w watch-w) rem-w)))
    (cond
     ;; Wide & Medium Horizontal Layout (`rem-w >= 650px'): Clamped Watchlist Dock
     ;; (`236..262dp', never shrinks below column sum!) | 1px Flush Chart | F5 Dock
     (horiz-watch-p
      (egaf-hstack :key 'term-horiz :id 'mkt-term-split
                   :width 'fill :height 'fill :flex 1.0
        (egaf-box :key 'term-watch-dock :width watch-w :height 'fill :flex-shrink 0.0
                  :border-right (list 1.0 (egaf-style-get st :border))
          (egaf-market-ui--render-watchlist-pane app st watch-w))
        (egaf-market-ui--render-chart-stage app st chart-w)
        (when f5-dock-open
          (egaf-market-ui--render-f5-dock app st nil f5-w))))
     ;; Watchlist Collapsed by User (`watch-open = nil')
     ((not watch-open)
      (egaf-hstack :key 'term-nowatch :width 'fill :height 'fill :flex 1.0
        (egaf-market-ui--render-chart-stage app st rem-w)
        (when f5-dock-open
          (egaf-market-ui--render-f5-dock app st nil f5-w))))
     ;; Narrow Vertical Split (`< 650px`, e.g. 500px side-by-side Emacs split):
     ;; Chart on top | Full-width Watchlist below (zero horizontal clipping!)
     (t
      (egaf-ui-split-pane
       (egaf-market-ui--render-chart-stage app st vw)
       (egaf-market-ui--render-watchlist-pane app st vw)
       :key 'term-vsplit :id 'mkt-term-split
       :ratio 0.57 :orientation 'vertical)))))

;;;; Workspace 2 (`screener'): Eastmoney Market Browser & Multi-Factor Screener

(defun egaf-market-ui--render-screener-tab (app st _vw)
  "Render Eastmoney-style market browser and multi-factor stock screener."
  (let* ((data (egaf-get app :scr-data))
         (rows (plist-get data :rows))
         (total (or (plist-get data :total) (length rows)))
         (loading (egaf-get app :scr-loading nil))
         (preset (egaf-get app :scr-preset "cn_inflow"))
         (bcode (egaf-get app :scr-board-code))
         (bname (egaf-get app :scr-board-name))
         (mcap (egaf-get app :scr-mcap "all"))
         (pe (egaf-get app :scr-pe "all"))
         (chg (egaf-get app :scr-chg "all"))
         (turn (egaf-get app :scr-turn "all"))
         (nfont (egaf-market-ui--num-font st))
         (chip-fn
          (lambda (id lbl act on-click)
            (egaf-market-ui--chip
             lbl :id id :st st :active act
             :height 21.0 :pad-x 8.0 :radius 4.0 :font-size 10.5
             :on-click on-click)))
         (preset-fn
          (lambda (id lbl act on-click)
            (egaf-market-ui--period-tab
             lbl :id id :st st :active act
             :height 26.0 :pad-x 9.0 :font-size 11.0
             :on-click on-click))))
    (egaf-vstack :key 'scr-view :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :bg)
      ;; Row 1: Market Universe & Hot Ranking Presets (wraps cleanly at all widths)
      (egaf-hstack :key 'scr-presets-bar :id 'mkt-scr-presets
                   :width 'fill :min-height 33.0 :padding '(4 10)
                   :gap 4.0 :row-gap 4.0 :wrap t :align 'center
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (when (or (and (stringp bcode) (not (string-empty-p bcode)))
                  (and (stringp bname) (not (string-empty-p bname))))
          (egaf-box :id 'mkt-scr-board-chip :height 22.0 :padding '(0 9) :radius 4.0
                    :align 'center :justify 'center :cursor 'hand :flex-shrink 0.0
                    :bg (egaf-style-get st :accent-soft)
                    :border (list 1.0 (egaf-style-get st :accent-border))
                    :on-click (lambda (_e)
                                (egaf-market-api-load-screener
                                 app '(:board_code nil :board_name nil)))
            (egaf-text (format "板块: %s ×" (or bname bcode))
                       :size 10.5 :weight 'bold :align 'center
                       :color (egaf-style-get st :accent) :ellipsis nil)))
        (mapcar
         (lambda (p)
           (let ((k (car p)) (lbl (cdr p)))
             (funcall preset-fn (intern (format "mkt-scr-p-%s" k))
                      lbl (and (null bcode) (null bname) (equal preset k))
                      (lambda (_e)
                        (egaf-market-api-load-screener
                         app (list :preset k :board_code nil :board_name nil))))))
         '(("cn_inflow"  . "主力净流入")
           ("cn_gainers" . "强势领涨榜")
           ("cn_active"  . "高成交活跃")
           ("cn_value"   . "低估高ROE")
           ("cn_kcb"     . "科创板")
           ("cn_cyb"     . "创业板")
           ("hk_hot"     . "港股核心")
           ("us_hot"     . "美股/中概")
           ("etf_core"   . "核心ETF")
           ("cbond"      . "可转债双低"))))
      ;; Row 2: Multi-Factor Quantitative Filter Bar (wraps cleanly by factor group)
      (egaf-hstack :width 'fill :min-height 31.0 :padding '(4 10)
                   :gap 8.0 :row-gap 4.0 :wrap t :align 'center
                   :bg (egaf-style-get st :bg-subtle)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-hstack :gap 3.0 :align 'center :flex-shrink 0.0
          (egaf-text "市值:" :size 10.0 :color (egaf-style-get st :text-muted))
          (mapcar (lambda (x)
                    (funcall chip-fn (intern (format "mkt-f-mc-%s" (car x))) (cdr x)
                             (equal mcap (car x))
                             (lambda (_e) (egaf-market-api-load-screener app (list :mcap (car x))))))
                  '(("all" . "不限") ("mid" . "100-500亿") ("large" . ">500亿") ("mega" . ">1000亿"))))
        (egaf-hstack :gap 3.0 :align 'center :flex-shrink 0.0
          (egaf-text "PE:" :size 10.0 :color (egaf-style-get st :text-muted))
          (mapcar (lambda (x)
                    (funcall chip-fn (intern (format "mkt-f-pe-%s" (car x))) (cdr x)
                             (equal pe (car x))
                             (lambda (_e) (egaf-market-api-load-screener app (list :pe (car x))))))
                  '(("all" . "不限") ("low" . "0-20") ("mid" . "20-45"))))
        (egaf-hstack :gap 3.0 :align 'center :flex-shrink 0.0
          (egaf-text "涨跌:" :size 10.0 :color (egaf-style-get st :text-muted))
          (mapcar (lambda (x)
                    (funcall chip-fn (intern (format "mkt-f-chg-%s" (car x))) (cdr x)
                             (equal chg (car x))
                             (lambda (_e) (egaf-market-api-load-screener app (list :chg (car x))))))
                  '(("all" . "全部") ("strong" . ">3%强势") ("up" . "红盘") ("down" . "回调"))))
        (egaf-hstack :gap 3.0 :align 'center :flex-shrink 0.0
          (egaf-text "换手:" :size 10.0 :color (egaf-style-get st :text-muted))
          (mapcar (lambda (x)
                    (funcall chip-fn (intern (format "mkt-f-turn-%s" (car x))) (cdr x)
                             (equal turn (car x))
                             (lambda (_e) (egaf-market-api-load-screener app (list :turn (car x))))))
                  '(("all" . "不限") ("active" . ">3%") ("hot" . ">8%"))))
        (egaf-spacer)
        (egaf-text (if loading "筛选中…" (format "共 %d 只标的 · 回车看K线" total))
                   :size 10.0 :font nfont :color (egaf-style-get st :text-muted) :flex-shrink 0.0))
      ;; Row 3: High-Density Sortable Screener Table
      (egaf-ui-data-table
       :key (format "scr-dt-%s-%s" preset (or bcode bname ""))
       :id 'mkt-screener-table :scroll-id 'mkt-screener-scroll
       :flex 1.0 :row-height 31.0 :row-id :symbol
       :rows rows
       :on-activate (lambda (row _id _idx)
                      (egaf-set app :tab 'terminal)
                      (egaf-market-api-select-symbol app (plist-get row :symbol)))
       :on-context-menu
       (lambda (ev row _id _idx)
         (let ((sym (plist-get row :symbol))
               (nm (or (plist-get row :name) "")))
           (egaf-ui-popup-menu
            app ev
            `((,(format "查看 %s 实时 K 线与 F5 盘口" nm)
               ,(lambda (_e)
                  (egaf-set app :tab 'terminal)
                  (egaf-market-api-select-symbol app sym))
               :icon search)
              (,(format "查看 %s F9 深度财务与股东资料" nm)
               ,(lambda (_e)
                  (egaf-market-api-select-symbol app sym)
                  (egaf-market-ui-switch-tab app 'f9))
               :icon info)
              (,(if (egaf-market-ui--in-watchlist-p app sym) "从自选移除" "★ 加入自选股")
               ,(lambda (_e) (egaf-market-ui-toggle-watchlist app sym))
               :icon plus)
              separator
              ("送入模拟盘演练下单"
               ,(lambda (_e)
                  (egaf-market-ui-open-ticket app :symbol sym :side 'long
                                              :price (plist-get row :last)))
               :icon check)))))
       :columns
       (if (and (equal preset "cbond")
                (or (null bcode) (string-empty-p bcode))
                (or (null bname) (string-empty-p bname)))
           `((:key :code :sort-key code :title "转债代码" :width (:minmax 68.0 (:fr 0.75)) :mono t :hide-below 540)
             (:key :name :sort-key name :header-id mkt-scr-hdr-name :title "转债名称" :width (:minmax 92.0 (:fr 1.10)) :weight bold)
             (:key :last :sort-key last :title "转债现价" :width (:minmax 74.0 (:fr 0.88)) :align right :mono t :weight bold
              :format ,(lambda (v _r) (egaf-market-ui--fmt-price v))
              :color ,(lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :change_pct))))
             (:key :change_pct :sort-key pct :title "涨跌幅" :width (:minmax 74.0 (:fr 0.86)) :align right :mono t :weight bold
              :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
              :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
             (:key :double_low :sort-key dlow :title "双低值★" :width (:minmax 76.0 (:fr 0.90)) :align right :mono t :weight bold
              :format ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—"))
              :color ,(lambda (_v _r s) (egaf-style-get s :accent)))
             (:key :conv_value :sort-key cval :title "转股价值" :width (:minmax 76.0 (:fr 0.88)) :align right :mono t :hide-below 620
              :format ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—")))
             (:key :premium_pct :sort-key prem :title "转股溢价%" :width (:minmax 80.0 (:fr 0.92)) :align right :mono t :hide-below 560
              :format ,(lambda (v _r) (if (numberp v) (format "%+.2f%%" v) "—")))
             (:key :transfer_price :title "转股价" :width (:minmax 68.0 (:fr 0.80)) :align right :mono t :hide-below 820
              :format ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—")))
             (:key :industry :title "正股及涨跌 (点看正股)" :width (:minmax 112.0 (:fr 1.25)) :hide-below 700
              :render
              ,(lambda (v r _sel s)
                 (let ((ssym (plist-get r :stock_symbol)))
                   (egaf-box :width 'fill :height 'fill :padding '(0 6) :align 'start :justify 'center
                             :cursor (if (and ssym (not (string-empty-p ssym))) 'hand 'default)
                             :on-click (when (and ssym (not (string-empty-p ssym)))
                                         (lambda (ev)
                                           (egaf-stop-propagation ev)
                                           (egaf-set app :tab 'terminal)
                                           (egaf-market-api-select-symbol app ssym)))
                     (egaf-text (or v "—") :size 11.0 :color (egaf-style-get s :text-secondary) :ellipsis t)))))
             (:key :amount_yi :sort-key amt :title "成交(亿)" :width (:minmax 72.0 (:fr 0.84)) :align right :mono t :hide-below 900
              :format ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—")))
             (:key :rating :title "评级" :width (:minmax 56.0 (:fr 0.65)) :align center :mono t :hide-below 1020)
             (:key :in_watchlist :title "自选" :width 52.0 :align center
              :render
              ,(lambda (_v r _sel s)
                 (let* ((sym (plist-get r :symbol))
                        (in-wl (egaf-market-ui--in-watchlist-p app sym)))
                   (egaf-box :width 'fill :height 'fill :align 'center :justify 'center :cursor 'hand
                             :on-click (lambda (ev)
                                         (egaf-stop-propagation ev)
                                         (egaf-market-ui-toggle-watchlist app sym))
                     (egaf-text (if in-wl "★" "+") :size 12.5 :weight 'bold
                                :color (if in-wl (if (egaf-style-get s :dark) "#fbbf24" "#d97706")
                                         (egaf-style-get s :text-muted))))))))
       `((:key :code :sort-key code :title "代码" :width (:minmax 68.0 (:fr 0.78)) :mono t :hide-below 540)
         (:key :name :sort-key name :header-id mkt-scr-hdr-name :title "名称" :width (:minmax 92.0 (:fr 1.16)) :weight bold)
         (:key :industry :title "所属行业" :width (:minmax 84.0 (:fr 1.05)) :hide-below 960
          :render
          ,(lambda (v _r _sel s)
             (let ((ind (string-trim (format "%s" (or v "")))))
               (if (or (string-empty-p ind) (member ind '("—" "CN" "HK" "US" "ETF")))
                   (egaf-text (if (string-empty-p ind) "—" ind)
                              :width 'fill :height 'fill :padding '(0 6)
                              :size 11.5 :color (egaf-style-get s :text-muted)
                              :valign 'middle :ellipsis t)
                 (egaf-hstack :width 'fill :height 'fill :padding '(0 6) :align 'center
                   (egaf-box :height 20.0 :padding '(0 7) :radius 3.5 :cursor 'hand
                             :align 'center :justify 'center
                             :bg (egaf-style-get s :surface-2)
                             :border (list 1.0 (egaf-style-get s :border-subtle))
                             :hover (list :bg (egaf-style-get s :surface-hover))
                             :on-click (lambda (ev)
                                         (egaf-stop-propagation ev)
                                         (egaf-market-api-load-screener
                                          app (list :board_code nil :board_name ind)))
                     (egaf-text ind :size 10.5 :color (egaf-style-get s :text-secondary)
                                :ellipsis t)))))))
         (:key :last :sort-key last :title "最新价" :width (:minmax 72.0 (:fr 0.86)) :align right :mono t :weight bold
          :format ,(lambda (v _r) (egaf-market-ui--fmt-price v))
          :color ,(lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :change_pct))))
         (:key :change_pct :sort-key pct :title "涨跌幅" :width (:minmax 76.0 (:fr 0.90)) :align right :mono t :weight bold
          :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
         (:key :vol_ratio :sort-key vratio :title "量比" :width (:minmax 62.0 (:fr 0.74)) :align right :mono t :hide-below 1180
          :format ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—")))
         (:key :amount_yi :sort-key amt :title "成交(亿)" :width (:minmax 76.0 (:fr 0.92)) :align right :mono t :hide-below 580
          :format ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—")))
         (:key :turnover_pct :sort-key turn :title "换手%" :width (:minmax 66.0 (:fr 0.80)) :align right :mono t :hide-below 680
          :format ,(lambda (v _r) (if (numberp v) (format "%.2f%%" v) "—")))
         (:key :inflow_wan :sort-key flow :title "主力净额" :width (:minmax 84.0 (:fr 1.00)) :align right :mono t :hide-below 780
          :format ,(lambda (v _r)
                     (if (numberp v) (egaf-market-ui--fmt-signed-compact (* v 1e4)) "—"))
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
         (:key :mcap_yi :sort-key mcap :title "总市值(亿)" :width (:minmax 84.0 (:fr 1.00)) :align right :mono t :hide-below 640
          :format ,(lambda (v _r) (if (numberp v) (format "%.1f" v) "—")))
         (:key :pe_ttm :sort-key pe :title "PE(TTM)" :width (:minmax 70.0 (:fr 0.85)) :align right :mono t :hide-below 720
          :format ,(lambda (v _r) (if (numberp v) (format "%.1f" v) "—")))
         (:key :pb :sort-key pb :title "PB" :width (:minmax 58.0 (:fr 0.72)) :align right :mono t :hide-below 1040
          :format ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—")))
         (:key :roe :sort-key roe :title "ROE%" :width (:minmax 66.0 (:fr 0.80)) :align right :mono t :hide-below 880
          :format ,(lambda (v _r) (if (numberp v) (format "%.1f%%" v) "—")))
         (:key :ytd_pct :sort-key ytd :title "年内%" :width (:minmax 72.0 (:fr 0.88)) :align right :mono t :hide-below 1120
          :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
         (:key :in_watchlist :title "自选" :width 54.0 :align center
          :render
          ,(lambda (_v r _sel s)
             (let* ((sym (plist-get r :symbol))
                    (in-wl (egaf-market-ui--in-watchlist-p app sym)))
               (egaf-box :width 'fill :height 'fill :align 'center :justify 'center
                         :cursor 'hand
                         :on-click (lambda (ev)
                                     (egaf-stop-propagation ev)
                                     (egaf-market-ui-toggle-watchlist app sym))
                 (egaf-text (if in-wl "★" "+")
                            :size 12.5 :weight 'bold
                            :color (if in-wl
                                       (if (egaf-style-get s :dark) "#fbbf24" "#d97706")
                                     (egaf-style-get s :text-muted)))))))))))))

;;;; Workspace 3 (`f9'): Institutional Single-Stock F9 & 2-4 Stock Side-by-Side PK

(egaf-defcomponent egaf-market-pk-chart (&key series (height 196.0) key)
  "Render 2-to-4 stock normalized `%` cumulative return comparison GPU chart."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (bg (egaf-style-get st :bg))
         (palette (list (egaf-style-get st :accent)
                        (egaf-color-legible "#f59e0b" bg 3.6)
                        (egaf-color-legible "#10b981" bg 3.6)
                        (egaf-color-legible "#ec4899" bg 3.6))))
    (egaf-vstack :key (or key 'pk-ret-chart) :id 'mkt-pk-chart
                 :width 'fill :height height :padding '(8 12) :gap 6.0 :radius 4.0
                 :bg (egaf-style-get st :surface)
                 :border (list 1.0 (egaf-style-get st :border))
      (egaf-hstack :width 'fill :gap 12.0 :row-gap 4.0 :wrap t :justify 'between :align 'center
        (egaf-text "区间归一化累计收益率对比 (起点 = 0.00%)" :size 12.0 :weight 'bold
                   :color (egaf-style-get st :text))
        (egaf-hstack :gap 12.0 :row-gap 4.0 :wrap t :align 'center
          (cl-loop for s in series for idx from 0
                   for col = (nth (mod idx 4) palette)
                   for ret = (or (plist-get s :return_pct) 0.0)
                   collect
                   (egaf-text (format "● %s %s"
                                      (or (plist-get s :name) "")
                                      (egaf-market-ui--fmt-pct ret))
                              :size 10.5 :font nfont :weight 'bold :color col))))
      (egaf-vector
       :key 'pk-ret-vec :width 'fill :flex 1.0 :view-box 'pixel
       :render
       (lambda (w h)
         (let* ((cmds nil)
                (pad-l 8.0)
                (pad-r 52.0)
                (pad-t 6.0)
                (pad-b 16.0)
                (pw (max 40.0 (- w pad-l pad-r)))
                (ph (max 30.0 (- h pad-t pad-b)))
                (vmin -2.0)
                (vmax 2.0)
                (grid-col (egaf-style-get st :border-subtle))
                (muted (egaf-style-get st :text-muted)))
           (dolist (s series)
             (dolist (pt (plist-get s :points))
               (let ((v (float (or (plist-get pt :pct) 0.0))))
                 (setq vmin (min vmin v) vmax (max vmax v)))))
           (let* ((span (max 1.0 (- vmax vmin)))
                  (ylo (- vmin (* span 0.08)))
                  (yhi (+ vmax (* span 0.08)))
                  (yspan (max 1.0 (- yhi ylo)))
                  (val-y (lambda (v) (+ pad-t (* ph (- 1.0 (/ (- (float v) ylo) yspan))))))
                  (zy (funcall val-y 0.0))
                  (first-pts (plist-get (car series) :points))
                  (fn (length first-pts)))
             (dotimes (gi 3)
               (let* ((f (/ (float gi) 2.0))
                      (gy (+ pad-t (* ph f)))
                      (gv (- yhi (* yspan f))))
                 (push (list :line :x1 pad-l :y1 gy :x2 (+ pad-l pw) :y2 gy
                             :stroke grid-col :line-width 1.0)
                       cmds)
                 (push (list :text :x (- w 2.0) :y gy :text (format "%+.1f%%" gv)
                             :size 9.0 :font nfont :color muted
                             :align 'right :valign 'middle)
                       cmds)))
             (when (and (>= zy pad-t) (<= zy (+ pad-t ph)))
               (push (list :line :x1 pad-l :y1 zy :x2 (+ pad-l pw) :y2 zy
                           :stroke (egaf-color-alpha (egaf-style-get st :text) 0.28)
                           :line-width 1.1)
                     cmds))
             (when (>= fn 2)
               (dolist (di (list 0 (/ fn 2) (1- fn)))
                 (let ((dx (+ pad-l (* pw (/ (float di) (float (1- fn))))))
                       (ds (or (plist-get (nth di first-pts) :day) "")))
                   (push (list :text :x (min (- (+ pad-l pw) 24.0) (max (+ pad-l 24.0) dx))
                               :y (- h 5.0) :text ds :size 9.0 :font nfont
                               :color muted :align 'center)
                         cmds))))
             (cl-loop
              for s in series for idx from 0
              for col = (nth (mod idx 4) palette)
              for pts-raw = (plist-get s :points)
              for n = (length pts-raw) do
              (when (>= n 2)
                (let ((poly (cl-loop for pt in pts-raw for i from 0
                                     for x = (+ pad-l (* pw (/ (float i) (float (1- n)))))
                                     for y = (funcall val-y (or (plist-get pt :pct) 0.0))
                                     collect (list x y))))
                  (push (list :polyline :points poly :stroke col :line-width 1.75) cmds)))))
           (nreverse cmds)))))))

(defun egaf-market-ui--render-f9-pk-body (app st vw)
  "Render 2-to-4 stock side-by-side return curve and fundamental PK matrix."
  (let* ((pk (egaf-get app :pk-data))
         (loading (egaf-get app :pk-loading nil))
         (pdays (or (egaf-get app :pk-days) 250))
         (psyms (or (egaf-get app :pk-symbols) '("sh601899" "sh600547" "sh600489")))
         (rows (plist-get pk :rows))
         (series (plist-get pk :series))
         (nfont (egaf-market-ui--num-font st))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (peers (plist-get (egaf-get app :f9-data) :peers)))
    (egaf-scroll :key 'f9-pk-scroll :id 'mkt-f9-pk-scroll :scroll-id 'mkt-f9-pk-scroll
                 :width 'fill :flex 1.0 :padding '(12 14)
      (egaf-vstack :width 'fill :gap 12.0
        ;; Control Strip: Selected Stock Pills + Add Ticker + Peer Auto-Fill + Horizon
        (egaf-hstack :width 'fill :padding '(8 12) :gap 8.0 :row-gap 6.0 :wrap t
                     :align 'center :justify 'between :radius 4.0
                     :bg (egaf-style-get st :surface)
                     :border (list 1.0 (egaf-style-get st :border))
          (egaf-hstack :gap 6.0 :row-gap 4.0 :wrap t :align 'center
            (egaf-text "对比组合 (2~4只):" :size 11.0 :weight 'bold
                       :color (egaf-style-get st :text-secondary))
            (mapcar
             (lambda (s)
               (let* ((rmeta (cl-find s rows :test #'equal :key (lambda (r) (plist-get r :symbol))))
                      (lbl (format "%s ×" (or (plist-get rmeta :name)
                                              (egaf-market-ui--short-code s)))))
                 (egaf-market-ui--chip
                  lbl :id (intern (format "mkt-pk-rm-%s" s))
                  :st st :active t :height 23.0 :pad-x 8.5 :font-size 10.5
                  :tooltip "点击从对比组合移除"
                  :on-click (lambda (_e)
                              (if (<= (length psyms) 1)
                                  (egaf-ui-notify app "至少保留 1 只对比标的"
                                               :variant 'warning :placement 'top-center)
                                (egaf-market-api-load-pk app (remove s psyms) pdays))))))
             psyms)
            (when (< (length psyms) 4)
              (egaf-market-ui--chip
               "+ 添加股票…" :id 'mkt-pk-add :st st :filled-idle t
               :height 23.0 :pad-x 8.5 :font-size 10.5
               :on-click
               (lambda (_e)
                 (let ((ns (read-string "输入对比股票代码或名称 (如 600519 / 00700 / NVDA / 比亚迪): ")))
                   (unless (string-empty-p (string-trim ns))
                     (egaf-market-api-load-pk
                      app (append psyms (list (string-trim ns))) pdays))))))
            (when peers
              (egaf-market-ui--chip
               "填入同业前4" :id 'mkt-pk-fill-peers :st st :filled-idle t
               :height 23.0 :pad-x 8.5 :font-size 10.5
               :on-click
               (lambda (_e)
                 (let ((ps (seq-take
                            (delq nil (mapcar (lambda (p)
                                                (and (not (plist-get p :is_avg))
                                                     (not (string-empty-p (or (plist-get p :symbol) "")))
                                                     (plist-get p :symbol)))
                                              peers))
                            4)))
                   (when ps (egaf-market-api-load-pk app ps pdays)))))))
          (egaf-hstack :gap 4.0 :align 'center
            (mapcar
             (lambda (hp)
               (egaf-market-ui--chip
                (cdr hp) :id (intern (format "mkt-pk-d-%d" (car hp)))
                :st st :active (= pdays (car hp)) :filled-idle t
                :height 22.0 :pad-x 7.5 :font-size 10.0
                :on-click (lambda (_e) (egaf-market-api-load-pk app psyms (car hp)))))
             '((60 . "近3月") (120 . "近6月") (250 . "近1年") (500 . "近2年")))))

        ;; Normalized Cumulative Return Chart
        (if (and loading (null series))
            (egaf-box :width 'fill :height 200.0 :align 'center :justify 'center
              (egaf-text "正在并发拉取多股日 K 线与基本面对比矩阵…"
                         :size 12.0 :color (egaf-style-get st :text-muted)))
          (when series
            (egaf-market-pk-chart :key 'f9-pk-chart :series series)))

        ;; Side-by-Side 12-Dimension Fundamental & Risk Matrix
        (when rows
          (let* ((ncol (length rows))
                 (lbl-min (if (< vw 540.0) 80.0 112.0))
                 (col-min (if (< vw 540.0) 58.0 84.0))
                 (tracks (cons `(:minmax ,lbl-min (:fr 1.15))
                               (make-list ncol `(:minmax ,col-min (:fr 1.0)))))
                 (metrics
                  `(("最新现价" :last ,(lambda (v _r) (egaf-market-ui--fmt-price v)) nil)
                    ("今日涨跌" :change_pct ,(lambda (v _r) (egaf-market-ui--fmt-pct v)) max)
                    ("区间累计收益" :period_return_pct ,(lambda (v _r) (egaf-market-ui--fmt-pct v)) max)
                    ("区间最大回撤" :max_drawdown_pct ,(lambda (v _r) (egaf-market-ui--fmt-pct v)) max)
                    ("年化波动率" :volatility_pct ,(lambda (v _r) (if (numberp v) (format "%.1f%%" v) "—")) min)
                    ("总市值 (亿)" :mcap_yi ,(lambda (v _r) (if (numberp v) (format "%.1f" v) "—")) max)
                    ("市盈率 PE(TTM)" :pe_ttm ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—")) min-pos)
                    ("市净率 PB" :pb ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—")) min-pos)
                    ("加权 ROE%" :roe ,(lambda (v _r) (if (numberp v) (format "%.2f%%" v) "—")) max)
                    ("销售毛利率%" :gross_margin ,(lambda (v _r) (if (numberp v) (format "%.2f%%" v) "—")) max)
                    ("销售净利率%" :net_margin ,(lambda (v _r) (if (numberp v) (format "%.2f%%" v) "—")) max)
                    ("最新营收及同比" :rev_yi
                     ,(lambda (v r)
                        (if (numberp v)
                            (format "%.1f亿 (%s)" v (egaf-market-ui--fmt-pct (plist-get r :rev_yoy)))
                          "—"))
                     max)
                    ("归母净利及同比" :profit_yi
                     ,(lambda (v r)
                        (if (numberp v)
                            (format "%.2f亿 (%s)" v (egaf-market-ui--fmt-pct (plist-get r :profit_yoy)))
                          "—"))
                     max))))
            (egaf-vstack :id 'mkt-pk-matrix :width 'fill :padding '(10 12) :gap 0.0 :radius 4.0
                         :bg (egaf-style-get st :surface)
                         :border (list 1.0 (egaf-style-get st :border))
              (egaf-hstack :width 'fill :padding '(0 0 8 0) :justify 'between :align 'center
                (egaf-text "多股核心估值、成长性与风险收益横向比武" :size 12.0 :weight 'bold
                           :color (egaf-style-get st :text))
                (when (>= vw 680.0)
                  (egaf-text "高亮色标出各维度最优项 · 点击公司抬头直达单股 K 线"
                             :size 10.0 :color (egaf-style-get st :text-muted))))
              ;; Header Row
              (egaf-grid :cols tracks :gap 8.0 :width 'fill :height 30.0 :padding '(0 8)
                         :bg (egaf-style-get st :bg-subtle)
                         :border-bottom (list 1.0 (egaf-style-get st :border))
                (cons
                 (egaf-text "对比维度" :width 'fill :height 30.0 :valign 'middle
                            :size 10.5 :weight 'bold :color (egaf-style-get st :text-muted))
                 (mapcar
                  (lambda (r)
                    (let ((rsym (plist-get r :symbol)))
                      (egaf-hstack :width 'fill :height 30.0 :justify 'end :align 'center :gap 4.0
                                   :cursor 'hand
                                   :on-click (lambda (_e)
                                               (egaf-set app :tab 'terminal)
                                               (egaf-market-api-select-symbol app rsym))
                        (egaf-text (or (plist-get r :name) rsym) :size 11.5 :weight 'bold
                                   :color (egaf-style-get st :text) :ellipsis t)
                        (when (>= vw 760.0)
                          (egaf-text (egaf-market-ui--short-code rsym) :size 9.5 :font nfont
                                     :color (egaf-style-get st :text-muted))))))
                  rows)))
              ;; Metric Rows
              (mapcar
               (lambda (m)
                 (let* ((mtitle (nth 0 m))
                        (mkey (nth 1 m))
                        (mfmt (nth 2 m))
                        (mbest-rule (nth 3 m))
                        (vals (delq nil (mapcar (lambda (r)
                                                  (let ((v (plist-get r mkey)))
                                                    (and (numberp v)
                                                         (or (not (eq mbest-rule 'min-pos)) (> v 0))
                                                         v)))
                                                rows)))
                        (best-v (when (and mbest-rule (>= (length vals) 2))
                                  (if (memq mbest-rule '(min min-pos))
                                      (apply #'min vals)
                                    (apply #'max vals)))))
                   (egaf-grid :cols tracks :gap 8.0 :width 'fill :height 28.0 :padding '(0 8)
                              :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                     (cons
                      (egaf-text mtitle :width 'fill :height 28.0 :valign 'middle
                                 :size 11.0 :color (egaf-style-get st :text-secondary) :ellipsis t)
                      (mapcar
                       (lambda (r)
                         (let* ((v (plist-get r mkey))
                                (best-p (and best-v (numberp v) (< (abs (- v best-v)) 1e-5)))
                                (signed-p (memq mkey '(:change_pct :period_return_pct)))
                                (fg (cond (best-p (egaf-style-get st :accent))
                                          (signed-p (if (and (numberp v) (< v 0)) dn-col up-col))
                                          (t (egaf-style-get st :text)))))
                           (egaf-text (funcall mfmt v r) :width 'fill :height 28.0
                                      :align 'right :valign 'middle
                                      :size 11.0 :font nfont
                                      :weight (if best-p 'bold 'normal)
                                      :color fg :ellipsis t)))
                       rows)))))
               metrics))))))))

(defun egaf-market-ui--render-f9-tab (app st vw)
  "Render deep F9 Company Fundamentals and 2-to-4 Stock Side-by-Side PK."
  (let* ((sym (or (egaf-get app :selected-symbol) "sh601899"))
         (f9-mode (egaf-get app :f9-mode 'single))
         (f9 (egaf-get app :f9-data))
         (loading (egaf-get app :f9-loading nil))
         (nfont (egaf-market-ui--num-font st))
         (ov (plist-get f9 :overview))
         (q (or (plist-get f9 :quote) (plist-get (egaf-get app :kline) :quote)))
         (fins (plist-get f9 :financials))
         (segs (plist-get f9 :segments))
         (shs (plist-get f9 :shareholders))
         (hcnt (plist-get f9 :holder_count))
         (ffdays (plist-get f9 :capital_flow_days))
         (anns (plist-get f9 :announcements))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (in-wl (egaf-market-ui--in-watchlist-p app sym)))
    (egaf-vstack :key 'f9-view :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :bg)
      ;; Top Company Identity, Mode Switcher & Quick Switch Header
      (egaf-hstack :id 'mkt-f9-header
                   :width 'fill :min-height 48.0 :padding '(8 14)
                   :gap 10.0 :row-gap 6.0 :wrap t :align 'center
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-ui-segmented
         (if (< vw 540.0)
             '((single "单股F9")
               (pk     "多股PK"))
           '((single "单股 F9 深度")
             (pk     "多股同屏 PK")))
         :bind :f9-mode
         :on-change (lambda (nxt)
                      (egaf-set app :f9-mode nxt)
                      (when (and (eq nxt 'pk) (null (egaf-untracked (egaf-get app :pk-data))))
                        (egaf-market-api-load-pk app)))
         :id 'mkt-f9-mode-tabs :height 26.0
         :item-width (if (< vw 540.0) 68.0 96.0))
        (egaf-hstack :gap 8.0 :row-gap 4.0 :wrap t :align 'center
          (egaf-text (or (plist-get ov :name) (plist-get q :name) sym)
                     :size 15.0 :weight 'bold :color (egaf-style-get st :text) :ellipsis nil)
          (egaf-text (egaf-market-ui--short-code sym)
                     :size 11.5 :font nfont :color (egaf-style-get st :text-muted) :ellipsis nil)
          (when (and (plist-get ov :industry) (not (string-empty-p (plist-get ov :industry))))
            (egaf-ui-badge (plist-get ov :industry) :id 'mkt-f9-ind-badge :variant 'accent)))
        (when (and (eq f9-mode 'single) (>= vw 920.0) (plist-get ov :org_name))
          (egaf-text (plist-get ov :org_name) :size 11.0
                     :color (egaf-style-get st :text-muted) :ellipsis t))
        (egaf-spacer)
        (egaf-hstack :gap 8.0 :align 'center :flex-shrink 0.0
          (egaf-market-ui--chip
           (if in-wl "★ 已自选" "+ 加自选")
           :id 'mkt-f9-star :st st :active in-wl :gold t :filled-idle t
           :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
           :on-click (lambda (_e) (egaf-market-ui-toggle-watchlist app sym)))
          (egaf-ui-button "‹ 返回 F5 K线看盘"
                       :id 'mkt-f9-back :variant 'secondary :size 'xs
                       :on-click (lambda (_e) (egaf-set app :tab 'terminal)))))
      ;; Switch between Single-Stock F9 Body & Multi-Stock Side-by-Side PK Body
      (if (eq f9-mode 'pk)
          (egaf-market-ui--render-f9-pk-body app st vw)
        (if (and loading (null f9))
            (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
              (egaf-text (format "正在拉取 %s F9 深度财务、主营构成与股东研报数据…" sym)
                         :size 12.5 :color (egaf-style-get st :text-muted)))
          (egaf-scroll :key 'f9-scroll :id 'mkt-f9-scroll :scroll-id 'mkt-f9-scroll
                       :width 'fill :flex 1.0 :padding '(12 14)
          (egaf-vstack :width 'fill :gap 12.0
            ;; 1. 8-Card Core Valuation & Profitability Matrix
            (egaf-grid
             :cols (cond ((< vw 600.0) '((:fr 1) (:fr 1)))
                         ((< vw 960.0) '((:fr 1) (:fr 1) (:fr 1) (:fr 1)))
                         (t '((:fr 1) (:fr 1) (:fr 1) (:fr 1) (:fr 1) (:fr 1) (:fr 1) (:fr 1))))
             :gap 8.0 :width 'fill
             (mapcar
              (lambda (m)
                (egaf-vstack :padding '(8 10) :gap 3.0 :radius 4.0
                             :bg (egaf-style-get st :surface)
                             :border (list 1.0 (egaf-style-get st :border))
                  (egaf-text (car m) :size 10.0 :color (egaf-style-get st :text-muted))
                  (egaf-text (cdr m) :size 13.5 :font nfont :weight 'bold
                             :color (egaf-style-get st :text))))
              `(("总市值"   . ,(if (plist-get ov :total_cap_yi) (format "%.1f亿" (plist-get ov :total_cap_yi)) "—"))
                ("流通市值" . ,(if (plist-get ov :float_cap_yi) (format "%.1f亿" (plist-get ov :float_cap_yi)) "—"))
                ("PE(TTM)"  . ,(if (plist-get ov :pe_ttm) (format "%.2f" (plist-get ov :pe_ttm)) "—"))
                ("市净率PB" . ,(if (plist-get ov :pb) (format "%.2f" (plist-get ov :pb)) "—"))
                ("加权ROE"  . ,(if (plist-get ov :roe) (format "%.2f%%" (plist-get ov :roe)) "—"))
                ("销售毛利" . ,(if (plist-get ov :gross_margin) (format "%.2f%%" (plist-get ov :gross_margin)) "—"))
                ("销售净利" . ,(if (plist-get ov :net_margin) (format "%.2f%%" (plist-get ov :net_margin)) "—"))
                ("资产负债" . ,(if (plist-get ov :debt_ratio) (format "%.2f%%" (plist-get ov :debt_ratio)) "—")))))
            ;; 1b. 3-Year Historical PE(TTM) Valuation Percentile Band Chart
            (when (consp (plist-get (plist-get f9 :valuation_band) :series))
              (egaf-market-f9-val-band-chart
               :key 'f9-val-band :band (plist-get f9 :valuation_band)))
            ;; 2. Dual GPU Revenue & Net Profit Growth Charts + 15-Day Capital Flow
            (when (or fins ffdays)
              (egaf-grid
               :cols (if (< vw 860.0) '((:fr 1)) '((:fr 1) (:fr 1) (:fr 1)))
               :gap 10.0 :width 'fill
               (when fins
                 (egaf-market-f9-bar-chart
                  :key 'f9-rev-chart :title "营业总收入 & 同比趋势 (亿)"
                  :items fins :val-key :revenue_yi :yoy-key :rev_yoy
                  :bar-color (egaf-style-get st :accent)
                  :line-color (egaf-color-legible "#eab308" (egaf-style-get st :bg) 3.8)
                  :up-color up-col :down-color dn-col))
               (when fins
                 (egaf-market-f9-bar-chart
                  :key 'f9-np-chart :title "归母净利润 & 同比趋势 (亿)"
                  :items fins :val-key :profit_yi :yoy-key :profit_yoy
                  :bar-color up-col
                  :line-color (egaf-color-legible "#38bdf8" (egaf-style-get st :bg) 3.8)
                  :up-color up-col :down-color dn-col))
               (when ffdays
                 (egaf-market-f9-bar-chart
                  :key 'f9-ff-chart :title "近 15 日主力净流入 (万元)"
                  :items (reverse ffdays) :val-key :main_wan :signed-p t
                  :bar-color up-col :up-color up-col :down-color dn-col))))
            ;; 3. Multi-Period Financial Report Table (Full-Width Proportional Grid)
            (when fins
              (let* ((all-fcols
                      (list
                       (list :title "报告期" :min 86.0 :fr 1.15 :align 'left :min-vw 0
                             :fmt (lambda (r) (or (plist-get r :report) "—"))
                             :weight 'medium :mono nil)
                       (list :title "营业收入(亿)" :min 80.0 :fr 1.02 :align 'right :min-vw 0
                             :fmt (lambda (r) (if (plist-get r :revenue_yi) (format "%.2f" (plist-get r :revenue_yi)) "—"))
                             :mono t)
                       (list :title "营收同比" :min 72.0 :fr 0.90 :align 'right :min-vw 500
                             :fmt (lambda (r) (egaf-market-ui--fmt-pct (plist-get r :rev_yoy)))
                             :col (lambda (r) (egaf-market-ui--delta-color app st (plist-get r :rev_yoy)))
                             :mono t)
                       (list :title "归母净利(亿)" :min 80.0 :fr 1.02 :align 'right :min-vw 0
                             :fmt (lambda (r) (if (plist-get r :profit_yi) (format "%.2f" (plist-get r :profit_yi)) "—"))
                             :mono t)
                       (list :title "净利同比" :min 72.0 :fr 0.90 :align 'right :min-vw 500
                             :fmt (lambda (r) (egaf-market-ui--fmt-pct (plist-get r :profit_yoy)))
                             :col (lambda (r) (egaf-market-ui--delta-color app st (plist-get r :profit_yoy)))
                             :mono t)
                       (list :title "加权ROE" :min 66.0 :fr 0.84 :align 'right :min-vw 680
                             :fmt (lambda (r) (if (plist-get r :roe) (format "%.2f%%" (plist-get r :roe)) "—"))
                             :mono t)
                       (list :title "销售毛利率" :min 72.0 :fr 0.90 :align 'right :min-vw 760
                             :fmt (lambda (r) (if (plist-get r :gross_margin) (format "%.2f%%" (plist-get r :gross_margin)) "—"))
                             :mono t)
                       (list :title "销售净利率" :min 72.0 :fr 0.90 :align 'right :min-vw 920
                             :fmt (lambda (r) (if (plist-get r :net_margin) (format "%.2f%%" (plist-get r :net_margin)) "—"))
                             :mono t)
                       (list :title "资产负债率" :min 72.0 :fr 0.90 :align 'right :min-vw 1040
                             :fmt (lambda (r) (if (plist-get r :debt_ratio) (format "%.2f%%" (plist-get r :debt_ratio)) "—"))
                             :mono t)
                       (list :title "基本EPS" :min 62.0 :fr 0.78 :align 'right :min-vw 840
                             :fmt (lambda (r) (if (plist-get r :eps) (format "%.2f" (plist-get r :eps)) "—"))
                             :mono t)
                       (list :title "每股净资产" :min 72.0 :fr 0.90 :align 'right :min-vw 1120
                             :fmt (lambda (r) (if (plist-get r :bps) (format "%.2f" (plist-get r :bps)) "—"))
                             :mono t)
                       (list :title "每股现金流" :min 74.0 :fr 0.92 :align 'right :min-vw 1220
                             :fmt (lambda (r) (if (plist-get r :ocfps) (format "%.2f" (plist-get r :ocfps)) "—"))
                             :mono t)))
                     (vis-fcols (cl-remove-if (lambda (c) (< vw (plist-get c :min-vw))) all-fcols))
                     (ftracks (mapcar (lambda (c)
                                        (list :minmax (plist-get c :min)
                                              (list :fr (plist-get c :fr))))
                                      vis-fcols))
                     (zebra-bg (egaf-color-alpha (egaf-style-get st :text)
                                                 (if (egaf-style-get st :dark) 0.024 0.018))))
                (egaf-vstack :width 'fill :padding '(10 12) :gap 0.0 :radius 4.0
                             :bg (egaf-style-get st :surface)
                             :border (list 1.0 (egaf-style-get st :border))
                  (egaf-hstack :width 'fill :padding '(0 0 8 0) :justify 'between :align 'center
                    (egaf-text "核心财务指标历史明细 (按报告期)" :size 12.0 :weight 'bold
                               :color (egaf-style-get st :text))
                    (egaf-text "单位: 亿元 / 每股元" :size 10.0 :color (egaf-style-get st :text-muted)))
                  (egaf-grid :cols ftracks :gap 8.0 :width 'fill :height 26.0 :padding '(0 6)
                             :bg (egaf-style-get st :bg-subtle)
                             :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                    (mapcar
                     (lambda (c)
                       (egaf-text (plist-get c :title)
                                  :width 'fill :height 26.0
                                  :align (plist-get c :align) :valign 'middle
                                  :size 10.5 :weight 'medium
                                  :color (egaf-style-get st :text-muted) :ellipsis t))
                     vis-fcols))
                  (cl-loop
                   for r in fins
                   for ri from 0
                   collect
                   (egaf-grid :cols ftracks :gap 8.0 :width 'fill :height 28.0 :padding '(0 6)
                              :bg (when (= (mod ri 2) 1) zebra-bg)
                              :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                     (mapcar
                      (lambda (c)
                        (let ((col-fn (plist-get c :col))
                              (fmt-fn (plist-get c :fmt)))
                          (egaf-text (funcall fmt-fn r)
                                     :width 'fill :height 28.0
                                     :align (plist-get c :align) :valign 'middle
                                     :size 11.0
                                     :font (when (plist-get c :mono) nfont)
                                     :weight (or (plist-get c :weight) 'normal)
                                     :color (or (and col-fn (funcall col-fn r))
                                                (egaf-style-get st :text))
                                     :ellipsis t)))
                      vis-fcols))))))
            ;; 4. Business Revenue Breakdown & Top-10 Tradable Shareholders
            (egaf-grid :cols (if (< vw 860.0) '((:fr 1)) '((:fr 1) (:fr 1)))
                       :gap 10.0 :width 'fill
              ;; Left: Business Segments (`主营构成' or ETF `前十大重仓成分股')
              (egaf-vstack :width 'fill :padding '(10 12) :gap 7.0 :radius 4.0
                           :bg (egaf-style-get st :surface)
                           :border (list 1.0 (egaf-style-get st :border))
                (egaf-text (if (equal (plist-get (car segs) :kind) "重仓")
                               "ETF 前十大重仓成分股与净值占比"
                             "主营业务收入与毛利率构成")
                           :size 12.0 :weight 'bold
                           :color (egaf-style-get st :text))
                (if (null segs)
                    (egaf-text "该市场标的暂无分项主营披露" :size 11.0 :color (egaf-style-get st :text-muted))
                  (mapcar
                   (lambda (sg)
                     (let ((rp (float (or (plist-get sg :ratio_pct) 0.0)))
                           (rev (plist-get sg :revenue_yi))
                           (gm (plist-get sg :gross_margin)))
                       (egaf-vstack :width 'fill :gap 3.0
                         (egaf-hstack :width 'fill :justify 'between
                           (egaf-text (format "[%s] %s" (or (plist-get sg :kind) "业务") (or (plist-get sg :name) ""))
                                      :size 11.0 :color (egaf-style-get st :text) :ellipsis t)
                           (egaf-text (if (numberp rev)
                                          (format "%.1f亿 (%.1f%%)%s"
                                                  rev rp
                                                  (if (numberp gm) (format " · 毛利 %.1f%%" gm) ""))
                                        (format "占比 %.2f%%" rp))
                                      :size 10.5 :font nfont :color (egaf-style-get st :text-secondary) :flex-shrink 0.0))
                         (egaf-hstack :width 'fill :height 5.0 :radius 2.0 :overflow 'hidden
                                      :bg (egaf-style-get st :track)
                           (egaf-box :flex (max 0.02 (/ rp 100.0)) :height 'fill :bg (egaf-style-get st :accent))
                           (egaf-box :flex (max 0.01 (- 1.0 (/ rp 100.0))) :height 'fill)))))
                   (seq-take segs 10))))
              ;; Right: Top-10 Shareholders (`十大流通股东')
              (egaf-vstack :width 'fill :padding '(10 12) :gap 6.0 :radius 4.0
                           :bg (egaf-style-get st :surface)
                           :border (list 1.0 (egaf-style-get st :border))
                (egaf-hstack :width 'fill :justify 'between :align 'center
                  (egaf-text "十大流通股东与筹码集中度" :size 12.0 :weight 'bold
                             :color (egaf-style-get st :text))
                  (when hcnt
                    (egaf-text (format "股东户数 %s (%s)"
                                       (egaf-market-ui--fmt-compact (plist-get hcnt :holders))
                                       (egaf-market-ui--fmt-pct (plist-get hcnt :change_pct)))
                               :size 10.0 :font nfont :color (egaf-style-get st :text-muted))))
                (if (null shs)
                    (egaf-text "暂无十大流通股东明细" :size 11.0 :color (egaf-style-get st :text-muted))
                  (let ((sh-tracks (if (>= vw 1100.0)
                                       '(22.0 (:minmax 110.0 (:fr 1.6)) (:minmax 62.0 (:fr 0.75))
                                         (:minmax 68.0 (:fr 0.85)) (:minmax 54.0 (:fr 0.70))
                                         (:minmax 68.0 (:fr 0.85)))
                                     '(22.0 (:minmax 100.0 (:fr 1.6)) (:minmax 54.0 (:fr 0.72))
                                       (:minmax 68.0 (:fr 0.88))))))
                    (egaf-vstack :width 'fill :gap 0.0
                      (egaf-grid :cols sh-tracks :gap 6.0 :width 'fill :height 22.0
                                 :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                        (append
                         (list (egaf-text "#" :size 10.0 :color (egaf-style-get st :text-muted) :valign 'middle)
                               (egaf-text "股东名称" :size 10.0 :color (egaf-style-get st :text-muted) :valign 'middle))
                         (when (>= vw 1100.0)
                           (list (egaf-text "性质" :size 10.0 :align 'right :color (egaf-style-get st :text-muted) :valign 'middle)
                                 (egaf-text "持股(万)" :size 10.0 :align 'right :color (egaf-style-get st :text-muted) :valign 'middle)))
                         (list (egaf-text "占比" :size 10.0 :align 'right :color (egaf-style-get st :text-muted) :valign 'middle)
                               (egaf-text "本期变动" :size 10.0 :align 'right :color (egaf-style-get st :text-muted) :valign 'middle))))
                      (mapcar
                       (lambda (s)
                         (let* ((chg-s (egaf-market-ui--fmt-share-change (plist-get s :change)))
                                (chg-col (cond ((string-prefix-p "+" chg-s) up-col)
                                               ((string-prefix-p "-" chg-s) dn-col)
                                               ((equal chg-s "新进") (egaf-style-get st :accent))
                                               (t (egaf-style-get st :text-muted)))))
                           (egaf-grid :cols sh-tracks :gap 6.0 :width 'fill :height 24.0
                                      :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                             (append
                              (list
                               (egaf-text (format "%d." (or (plist-get s :rank) 0))
                                          :size 10.5 :font nfont :color (egaf-style-get st :text-muted) :valign 'middle)
                               (egaf-text (or (plist-get s :name) "") :size 11.0
                                          :color (egaf-style-get st :text) :valign 'middle :ellipsis t))
                              (when (>= vw 1100.0)
                                (list
                                 (egaf-text (let ((tp (or (plist-get s :type) "")))
                                              (if (string-empty-p tp) "流通股" tp))
                                            :size 10.0 :align 'right :color (egaf-style-get st :text-muted)
                                            :valign 'middle :ellipsis t)
                                 (egaf-text (if (plist-get s :shares_wan)
                                                (format "%.1f" (plist-get s :shares_wan))
                                              "—")
                                            :size 10.5 :font nfont :align 'right
                                            :color (egaf-style-get st :text-secondary) :valign 'middle)))
                              (list
                               (egaf-text (if (plist-get s :ratio_pct) (format "%.2f%%" (plist-get s :ratio_pct)) "—")
                                          :align 'right :size 10.5 :font nfont :weight 'bold
                                          :color (egaf-style-get st :text) :valign 'middle)
                               (egaf-text chg-s
                                          :align 'right :size 10.5 :font nfont :color chg-col
                                          :valign 'middle :ellipsis t))))))
                       (seq-take shs 8)))))))
            ;; 4b. Industry Peer Valuation & Profitability PK Table (`同业对比 PK')
            (when-let* ((peers (plist-get f9 :peers)))
              (let* ((pcols
                      (list
                       (list :title "同业公司 (点击切换)" :min 94.0 :fr 1.25 :align 'left :min-vw 0
                             :fmt (lambda (p)
                                    (format "%s%s"
                                            (if (plist-get p :rank) (format "#%d " (plist-get p :rank)) "")
                                            (or (plist-get p :name) "—")))
                             :mono nil)
                       (list :title "总市值(亿)" :min 78.0 :fr 1.0 :align 'right :min-vw 0
                             :fmt (lambda (p) (if (plist-get p :mcap_yi) (format "%.1f" (plist-get p :mcap_yi)) "—"))
                             :mono t)
                       (list :title "PE(TTM)" :min 68.0 :fr 0.88 :align 'right :min-vw 0
                             :fmt (lambda (p) (if (plist-get p :pe_ttm) (format "%.2f" (plist-get p :pe_ttm)) "—"))
                             :mono t)
                       (list :title "预测PE" :min 68.0 :fr 0.86 :align 'right :min-vw 720
                             :fmt (lambda (p) (if (plist-get p :pe_fwd) (format "%.2f" (plist-get p :pe_fwd)) "—"))
                             :mono t)
                       (list :title "市净率PB" :min 66.0 :fr 0.84 :align 'right :min-vw 520
                             :fmt (lambda (p) (if (plist-get p :pb) (format "%.2f" (plist-get p :pb)) "—"))
                             :mono t)
                       (list :title "PEG" :min 58.0 :fr 0.74 :align 'right :min-vw 880
                             :fmt (lambda (p) (if (plist-get p :peg) (format "%.2f" (plist-get p :peg)) "—"))
                             :mono t)
                       (list :title "ROE%" :min 66.0 :fr 0.84 :align 'right :min-vw 600
                             :fmt (lambda (p) (if (plist-get p :roe) (format "%.2f%%" (plist-get p :roe)) "—"))
                             :mono t)
                       (list :title "营业收入(亿)" :min 80.0 :fr 1.0 :align 'right :min-vw 980
                             :fmt (lambda (p) (if (plist-get p :rev_yi) (format "%.2f" (plist-get p :rev_yi)) "—"))
                             :mono t)
                       (list :title "净利润(亿)" :min 78.0 :fr 0.96 :align 'right :min-vw 1100
                             :fmt (lambda (p) (if (plist-get p :profit_yi) (format "%.2f" (plist-get p :profit_yi)) "—"))
                             :mono t)))
                     (vis-pcols (cl-remove-if (lambda (c) (< vw (plist-get c :min-vw))) pcols))
                     (ptracks (mapcar (lambda (c)
                                        (list :minmax (plist-get c :min) (list :fr (plist-get c :fr))))
                                      vis-pcols)))
                (egaf-vstack :id 'mkt-f9-peers :width 'fill :padding '(10 12) :gap 0.0 :radius 4.0
                             :bg (egaf-style-get st :surface)
                             :border (list 1.0 (egaf-style-get st :border))
                  (egaf-hstack :width 'fill :padding '(0 0 8 0) :justify 'between :align 'center :wrap t :gap 6.0
                    (egaf-text "同行业核心公司估值与盈利横向对比 (同业 PK)" :size 12.0 :weight 'bold
                               :color (egaf-style-get st :text))
                    (egaf-hstack :gap 8.0 :align 'center
                      (when (>= vw 680.0)
                        (egaf-text "含行业均值基准 · 点击任意同行切换"
                                   :size 10.0 :color (egaf-style-get st :text-muted)))
                      (egaf-market-ui--chip
                       "同业多股曲线 PK ›" :id 'mkt-f9-launch-pk :st st :filled-idle t
                       :height 21.0 :pad-x 8.0 :font-size 10.0
                       :on-click
                       (lambda (_e)
                         (let ((ps (seq-take
                                    (delq nil (mapcar (lambda (p)
                                                        (and (not (plist-get p :is_avg))
                                                             (not (string-empty-p (or (plist-get p :symbol) "")))
                                                             (plist-get p :symbol)))
                                                      peers))
                                    4)))
                           (egaf-set app :f9-mode 'pk)
                           (egaf-market-api-load-pk app ps))))))
                  (egaf-grid :cols ptracks :gap 8.0 :width 'fill :height 25.0 :padding '(0 6)
                             :bg (egaf-style-get st :bg-subtle)
                             :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                    (mapcar
                     (lambda (c)
                       (egaf-text (plist-get c :title) :width 'fill :height 25.0
                                  :align (plist-get c :align) :valign 'middle
                                  :size 10.5 :weight 'medium
                                  :color (egaf-style-get st :text-muted) :ellipsis t))
                     vis-pcols))
                  (mapcar
                   (lambda (p)
                     (let* ((psym (plist-get p :symbol))
                            (self-p (plist-get p :is_self))
                            (avg-p (plist-get p :is_avg))
                            (clickable (and (stringp psym) (not (string-empty-p psym)) (not self-p))))
                       (egaf-grid :cols ptracks :gap 8.0 :width 'fill :height 27.0 :padding '(0 6)
                                  :cursor (if clickable 'hand 'default)
                                  :bg (cond (self-p (egaf-style-get st :accent-soft))
                                            (avg-p (egaf-style-get st :bg-subtle))
                                            (t nil))
                                  :hover (when clickable (list :bg (egaf-style-get st :surface-hover)))
                                  :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                                  :on-click (when clickable
                                              (lambda (_e)
                                                (egaf-market-api-select-symbol app psym)
                                                (egaf-market-api-load-f9 app psym)))
                         (mapcar
                          (lambda (c)
                            (egaf-text (funcall (plist-get c :fmt) p)
                                       :width 'fill :height 27.0
                                       :align (plist-get c :align) :valign 'middle
                                       :size 11.0
                                       :font (when (plist-get c :mono) nfont)
                                       :weight (if (or self-p avg-p) 'bold 'normal)
                                       :color (cond (self-p (egaf-style-get st :accent))
                                                    (avg-p (egaf-style-get st :warning))
                                                    (t (egaf-style-get st :text)))
                                       :ellipsis t))
                          vis-pcols))))
                   peers))))
            ;; 5. Sell-Side Research Reports, Full-Text Announcements & Company Profile
            (let ((reps (plist-get f9 :reports)))
              (egaf-vstack :width 'fill :gap 10.0
                (egaf-grid :cols (if (< vw 860.0) '((:fr 1)) '((:fr 1) (:fr 1)))
                           :gap 10.0 :width 'fill
                  ;; Left: Full-Text Company Announcements / HKEX / US News
                  (egaf-vstack :width 'fill :padding '(10 12) :gap 6.0 :radius 4.0
                               :bg (egaf-style-get st :surface)
                               :border (list 1.0 (egaf-style-get st :border))
                    (egaf-hstack :width 'fill :justify 'between :align 'center
                      (egaf-text "最新公司公告与动态 (点击阅读全文)" :size 12.0 :weight 'bold
                                 :color (egaf-style-get st :text))
                      (egaf-text "原生浮层阅读 · 原文PDF直达" :size 9.5 :color (egaf-style-get st :text-muted)))
                    (if (null anns)
                        (egaf-text "近期暂无最新公告或市场资讯" :size 11.0 :color (egaf-style-get st :text-muted))
                      (mapcar
                       (lambda (a)
                         (let ((atitle (or (plist-get a :title) ""))
                               (adate (or (plist-get a :date) "")))
                           (egaf-hstack :width 'fill :height 24.0 :align 'center :gap 8.0 :radius 3.0
                                        :padding '(0 4) :cursor 'hand
                                        :hover (list :bg (egaf-style-get st :surface-hover))
                                        :on-click (lambda (_e)
                                                    (egaf-market-api-open-announcement app a))
                             (egaf-text adate :width 78.0 :size 10.0 :font nfont
                                        :color (egaf-style-get st :text-muted) :flex-shrink 0.0)
                             (egaf-text atitle :flex 1.0 :size 11.0
                                        :color (egaf-style-get st :text) :ellipsis t))))
                       anns)))
                  ;; Right: Sell-Side Research Reports (`机构研报评级') OR Company Profile
                  (if reps
                      (egaf-vstack :width 'fill :padding '(10 12) :gap 6.0 :radius 4.0
                                   :bg (egaf-style-get st :surface)
                                   :border (list 1.0 (egaf-style-get st :border))
                        (egaf-hstack :width 'fill :justify 'between :align 'center
                          (egaf-text "机构研报评级与一致盈利预测" :size 12.0 :weight 'bold
                                     :color (egaf-style-get st :text))
                          (egaf-text "券商卖方覆盖" :size 9.5 :color (egaf-style-get st :text-muted)))
                        (mapcar
                         (lambda (rp)
                           (let ((rdate (or (plist-get rp :date) ""))
                                 (rorg (or (plist-get rp :org) ""))
                                 (rrat (or (plist-get rp :rating) "评级"))
                                 (rtit (or (plist-get rp :title) ""))
                                 (reps-n (plist-get rp :eps_next)))
                             (egaf-hstack :width 'fill :height 24.0 :align 'center :gap 6.0
                                          :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                               (egaf-text rdate :width 74.0 :size 10.0 :font nfont
                                          :color (egaf-style-get st :text-muted) :flex-shrink 0.0)
                               (egaf-box :padding '(0 5) :height 17.0 :radius 2.5 :flex-shrink 0.0
                                         :align 'center :justify 'center
                                         :bg (egaf-style-get st :accent-soft)
                                 (egaf-text (format "%s·%s" rorg rrat) :size 9.5
                                            :color (egaf-style-get st :accent) :ellipsis nil))
                               (egaf-text rtit :flex 1.0 :size 11.0
                                          :color (egaf-style-get st :text) :ellipsis t)
                               (when (numberp reps-n)
                                 (egaf-text (format "EPS %.2f" reps-n) :size 9.5 :font nfont
                                            :color (egaf-style-get st :text-secondary) :flex-shrink 0.0)))))
                         (seq-take reps 8)))
                    (egaf-vstack :width 'fill :padding '(10 12) :gap 6.0 :radius 4.0
                                 :bg (egaf-style-get st :surface)
                                 :border (list 1.0 (egaf-style-get st :border))
                      (egaf-text "公司基本资料与主营概况" :size 12.0 :weight 'bold
                                 :color (egaf-style-get st :text))
                      (egaf-ui-kv-list
                       `(("董事长 / 总经理" . ,(format "%s / %s"
                                                       (or (plist-get ov :chairman) "—")
                                                       (or (plist-get ov :president) "—")))
                         ("上市日期 / 员工" . ,(format "%s  ·  %s人"
                                                       (if (string-empty-p (or (plist-get ov :list_date) "")) "—" (plist-get ov :list_date))
                                                       (if (plist-get ov :employees) (number-to-string (plist-get ov :employees)) "—")))
                         ("官方网站"        . ,(if (string-empty-p (or (plist-get ov :website) "")) "—" (plist-get ov :website))))
                       :row-height 21.0 :font-size 11.0)
                      (egaf-text (if (string-empty-p (or (plist-get ov :profile) ""))
                                     "暂无公司简介披露。"
                                   (plist-get ov :profile))
                                 :size 11.0 :max-lines 5 :color (egaf-style-get st :text-secondary) :wrap t))))
                (when reps
                  (egaf-vstack :width 'fill :padding '(10 12) :gap 6.0 :radius 4.0
                               :bg (egaf-style-get st :surface)
                               :border (list 1.0 (egaf-style-get st :border))
                    (egaf-hstack :width 'fill :gap 12.0 :wrap t :justify 'between :align 'center
                      (egaf-text "公司基本资料与主营概况" :size 12.0 :weight 'bold
                                 :color (egaf-style-get st :text))
                      (egaf-text (format "董事长: %s  ·  总经理: %s  ·  上市: %s  ·  员工: %s人"
                                         (or (plist-get ov :chairman) "—")
                                         (or (plist-get ov :president) "—")
                                         (if (string-empty-p (or (plist-get ov :list_date) "")) "—" (plist-get ov :list_date))
                                         (if (plist-get ov :employees) (number-to-string (plist-get ov :employees)) "—"))
                                 :size 10.5 :color (egaf-style-get st :text-muted) :ellipsis t))
                    (egaf-text (if (string-empty-p (or (plist-get ov :profile) ""))
                                   "暂无公司简介披露。"
                                 (plist-get ov :profile))
                               :size 11.0 :max-lines 3 :color (egaf-style-get st :text-secondary) :wrap t))))))))))))

;;;; Workspace 4 (`boards') & Workspace 5 (`options'): Sector Rotation & Full Institutional Options Desk

(defun egaf-market-ui--norm-cdf (x)
  "Standard normal CDF approximation accurate to 1.5e-7."
  (let* ((z (float x))
         (az (/ (abs z) (sqrt 2.0)))
         (tt (/ 1.0 (+ 1.0 (* 0.3275911 az))))
         (erf-v (- 1.0 (* (+ (* (+ (* (+ (* (+ (* 1.061405429 tt) -1.453152027) tt)
                                         1.421413741) tt) -0.284496736) tt)
                             0.254829592)
                          tt (exp (- (* az az)))))))
    (* 0.5 (+ 1.0 (if (< z 0.0) (- erf-v) erf-v)))))

(defun egaf-market-ui--bs-price (spot strike tau rate sigma side)
  "Compute Black-Scholes theoretical option value for SIDE (`call' or `put')."
  (let ((s (max 1e-4 (float spot)))
        (k (max 1e-4 (float strike)))
        (t-yr (float tau))
        (sig (max 0.04 (float sigma))))
    (if (<= t-yr 1e-5)
        (if (eq side 'put) (max 0.0 (- k s)) (max 0.0 (- s k)))
      (let* ((sqt (sqrt t-yr))
             (d1 (/ (+ (log (/ s k)) (* (+ rate (* 0.5 sig sig)) t-yr))
                    (* sig sqt)))
             (d2 (- d1 (* sig sqt)))
             (df (exp (- (* rate t-yr)))))
        (if (eq side 'put)
            (- (* k df (egaf-market-ui--norm-cdf (- d2)))
               (* s (egaf-market-ui--norm-cdf (- d1))))
          (- (* s (egaf-market-ui--norm-cdf d1))
             (* k df (egaf-market-ui--norm-cdf d2))))))))

(defun egaf-market-ui--make-opt-leg (row side dir &optional qty)
  "Construct an option strategy leg plist from chain ROW for SIDE and DIR."
  (when row
    (let* ((put-p (eq side 'put))
           (k (float (or (plist-get row :strike) 0.0)))
           (px (float (or (plist-get row (if put-p :P_last :C_last))
                          (plist-get row (if put-p :P_theo :C_theo))
                          0.01))))
      (list :side side
            :dir dir
            :qty (or qty 1)
            :strike k
            :price (max 0.0001 px)
            :iv (float (or (plist-get row (if put-p :P_iv :C_iv)) 22.0))
            :delta (float (or (plist-get row (if put-p :P_delta :C_delta))
                              (if put-p -0.5 0.5)))
            :gamma (float (or (plist-get row (if put-p :P_gamma :C_gamma)) 0.0))
            :theta (float (or (plist-get row (if put-p :P_theta :C_theta)) 0.0))
            :vega (float (or (plist-get row (if put-p :P_vega :C_vega)) 0.0))))))

(defun egaf-market-ui-opt-add-leg (app row side dir)
  "Append or merge option leg `(SIDE DIR)' at ROW onto APP's strategy builder."
  (when-let* ((leg (egaf-market-ui--make-opt-leg row side dir 1)))
    (let ((cur (copy-sequence (egaf-untracked (egaf-get app :opt-legs)))))
      (egaf-batch
        (egaf-set app :opt-strategy-preset 'custom)
        (egaf-set app :opt-legs (append cur (list leg)))
        (egaf-set app :opt-dock-sub 'strategy)))))

(defun egaf-market-ui-opt-apply-preset (app preset)
  "Build 1-click classic institutional option strategy PRESET from active chain."
  (let* ((chain (egaf-untracked (egaf-get app :opt-chain)))
         (rows (vconcat (plist-get chain :rows)))
         (n (length rows)))
    (when (> n 0)
      (let* ((atm-i (min (1- n)
                         (max 0 (or (plist-get chain :atm_index)
                                    (cl-position-if (lambda (r) (plist-get r :is_atm)) rows)
                                    (/ n 2)))))
             (at (lambda (off) (aref rows (min (1- n) (max 0 (+ atm-i off))))))
             (r0 (funcall at 0))
             (spot (float (or (plist-get chain :spot) (plist-get r0 :strike) 1.0)))
             (step-off (max 1 (min 3 (/ n 7))))
             (far-off (max 2 (min 5 (* 2 step-off))))
             (legs
              (pcase preset
                ('long-call
                 (list (egaf-market-ui--make-opt-leg r0 'call 'long 1)))
                ('long-put
                 (list (egaf-market-ui--make-opt-leg r0 'put 'long 1)))
                ('bull-call
                 (list (egaf-market-ui--make-opt-leg r0 'call 'long 1)
                       (egaf-market-ui--make-opt-leg (funcall at step-off) 'call 'short 1)))
                ('bear-put
                 (list (egaf-market-ui--make-opt-leg r0 'put 'long 1)
                       (egaf-market-ui--make-opt-leg (funcall at (- step-off)) 'put 'short 1)))
                ('straddle
                 (list (egaf-market-ui--make-opt-leg r0 'call 'long 1)
                       (egaf-market-ui--make-opt-leg r0 'put 'long 1)))
                ('strangle
                 (list (egaf-market-ui--make-opt-leg (funcall at step-off) 'call 'long 1)
                       (egaf-market-ui--make-opt-leg (funcall at (- step-off)) 'put 'long 1)))
                ('covered-call
                 (list (list :side 'stock :dir 'long :qty 1 :strike spot :price spot
                             :iv 0.0 :delta 1.0 :gamma 0.0 :theta 0.0 :vega 0.0)
                       (egaf-market-ui--make-opt-leg (funcall at step-off) 'call 'short 1)))
                ('iron-condor
                 (list (egaf-market-ui--make-opt-leg (funcall at (- far-off)) 'put 'long 1)
                       (egaf-market-ui--make-opt-leg (funcall at (- step-off)) 'put 'short 1)
                       (egaf-market-ui--make-opt-leg (funcall at step-off) 'call 'short 1)
                       (egaf-market-ui--make-opt-leg (funcall at far-off) 'call 'long 1))))))
        (egaf-batch
          (egaf-set app :opt-strategy-preset preset)
          (egaf-set app :opt-legs (delq nil legs))
          (egaf-set app :opt-dock-sub 'strategy))))))

(egaf-defcomponent egaf-market-opt-oi-chart (&key rows spot atm-strike max-pain
                                                  up-color down-color (height 148.0) key)
  "Render Strike Call vs Put Open-Interest Wall & Max Pain GPU chart."
  (ignore spot)
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st)))
    (egaf-vstack
     :key (or key 'opt-oi-wall) :width 'fill :height height :padding '(6 12 8 12) :gap 4.0
     :bg (egaf-style-get st :bg)
     (egaf-hstack :width 'fill :height 16.0 :justify 'between :align 'center :dom-ignore t
       (egaf-text "各行权价持仓墙分布与最大痛点 (Call/Put OI Wall & Max Pain)"
                  :size 11.0 :weight 'bold :color (egaf-style-get st :text-secondary))
       (egaf-hstack :gap 10.0 :align 'center
         (when (numberp max-pain)
           (egaf-text (format "◆ 最大痛点 %g" max-pain)
                      :size 10.5 :font nfont :weight 'bold
                      :color (egaf-style-get st :warning)))
         (egaf-text "■ 认购持仓" :size 10.0 :color up-color)
         (egaf-text "■ 认沽持仓" :size 10.0 :color down-color)))
     (egaf-vector
      :key 'opt-oi-vec :width 'fill :flex 1.0 :view-box 'pixel
      :render
      (lambda (w h)
        (let* ((n (length rows))
               (cmds nil)
               (pad-l 10.0)
               (pad-r 46.0)
               (pad-t 6.0)
               (pad-b 16.0)
               (pw (max 40.0 (- w pad-l pad-r)))
               (ph (max 30.0 (- h pad-t pad-b)))
               (oi-max 1.0)
               (grid-col (egaf-style-get st :border-subtle))
               (muted (egaf-style-get st :text-muted))
               (warn-col (egaf-style-get st :warning)))
          (dolist (r rows)
            (setq oi-max (max oi-max
                              (float (or (plist-get r :C_oi) 0.0))
                              (float (or (plist-get r :P_oi) 0.0)))))
          (when (> n 0)
            (let ((step (/ pw (float n))))
              (push (list :line :x1 pad-l :y1 (+ pad-t ph) :x2 (+ pad-l pw) :y2 (+ pad-t ph)
                          :stroke grid-col :line-width 1.0)
                    cmds)
              (push (list :text :x (- w 2.0) :y (+ pad-t 4.0)
                          :text (egaf-market-ui--fmt-compact oi-max)
                          :size 9.0 :font nfont :color muted :align 'right)
                    cmds)
              (cl-loop
               for r in rows for i from 0
               for k = (plist-get r :strike)
               for coi = (float (or (plist-get r :C_oi) 0.0))
               for poi = (float (or (plist-get r :P_oi) 0.0))
               for cx = (+ pad-l (* i step) (* 0.5 step))
               for bw = (max 2.0 (min 14.0 (* step 0.36)))
               for ch = (* ph (/ coi oi-max))
               for ph-bar = (* ph (/ poi oi-max)) do
               (when (> ch 0.8)
                 (push (list :rect :x (- cx bw 0.5) :y (- (+ pad-t ph) ch)
                             :w bw :h ch :fill (egaf-color-alpha up-color 0.80))
                       cmds))
               (when (> ph-bar 0.8)
                 (push (list :rect :x (+ cx 0.5) :y (- (+ pad-t ph) ph-bar)
                             :w bw :h ph-bar :fill (egaf-color-alpha down-color 0.80))
                       cmds))
               (when (and (numberp max-pain) (numberp k) (< (abs (- k max-pain)) 1e-5))
                 (push (list :line :x1 cx :y1 pad-t :x2 cx :y2 (+ pad-t ph)
                             :stroke warn-col :line-width 1.35)
                       cmds)
                 (push (list :text :x cx :y (- h 5.5) :text (format "痛点%g" k)
                             :size 9.0 :font nfont :weight 'bold :color warn-col :align 'center)
                       cmds))
               (when (plist-get r :is_atm)
                 (push (list :line :x1 cx :y1 pad-t :x2 cx :y2 (+ pad-t ph)
                             :stroke (egaf-color-alpha (egaf-style-get st :accent) 0.55)
                             :line-width 1.1)
                       cmds)
                 (push (list :text :x cx :y (+ pad-t 6.5) :text (format "ATM %g" (or atm-strike k))
                             :size 9.0 :font nfont :weight 'bold
                             :color (egaf-style-get st :accent) :align 'center)
                       cmds)))))
          (nreverse cmds)))))))

(egaf-defcomponent egaf-market-opt-payoff-chart (&key legs spot multiplier days-left
                                                      market up-color down-color
                                                      (height 136.0) key)
  "Render multi-leg Option Expiration & Mid-Life BS Theoretical Payoff GPU diagram."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (s0 (max 0.01 (float (or spot 1.0))))
         (mult (float (or multiplier 10000)))
         (r-rate (if (equal market "US") 0.043 0.02))
         (tau-mid (/ (max 0.5 (* 0.5 (float (or days-left 28)))) 365.0))
         (strikes (mapcar (lambda (l) (float (or (plist-get l :strike) s0))) legs))
         (k-min (if strikes (apply #'min s0 strikes) s0))
         (k-max (if strikes (apply #'max s0 strikes) s0))
         (s-lo (max 0.001 (min (* s0 0.84) (* k-min 0.90))))
         (s-hi (max (* s0 1.16) (* k-max 1.10)))
         (nsamp 72))
    (egaf-vector
     :key (or key 'opt-payoff-vec) :id 'mkt-opt-payoff-vec
     :width 'fill :height height :flex 1.0 :view-box 'pixel
     :render
     (lambda (w h)
       (let* ((cmds nil)
              (pad-l 10.0)
              (pad-r 62.0)
              (pad-t 10.0)
              (pad-b 18.0)
              (pw (max 50.0 (- w pad-l pad-r)))
              (ph (max 32.0 (- h pad-t pad-b)))
              (exp-vals (make-vector (1+ nsamp) 0.0))
              (mid-vals (make-vector (1+ nsamp) 0.0))
              (spots (make-vector (1+ nsamp) 0.0))
              (pnl-min -1.0)
              (pnl-max 1.0)
              (breakevens nil)
              (grid-col (egaf-style-get st :border-subtle))
              (muted (egaf-style-get st :text-muted))
              (mid-col (egaf-color-legible "#38bdf8" (egaf-style-get st :bg) 3.6)))
         (when legs
           (dotimes (i (1+ nsamp))
             (let ((st-px (+ s-lo (* (- s-hi s-lo) (/ (float i) (float nsamp)))))
                   (e-pnl 0.0)
                   (m-pnl 0.0))
               (aset spots i st-px)
               (dolist (lg legs)
                 (let* ((lside (plist-get lg :side))
                        (sgn (if (eq (plist-get lg :dir) 'short) -1.0 1.0))
                        (qty (float (or (plist-get lg :qty) 1)))
                        (lk (float (or (plist-get lg :strike) s0)))
                        (entry (float (or (plist-get lg :price) 0.0)))
                        (liv (/ (max 5.0 (float (or (plist-get lg :iv) 22.0))) 100.0))
                        (val-exp (cond ((eq lside 'stock) st-px)
                                       ((eq lside 'put) (max 0.0 (- lk st-px)))
                                       (t (max 0.0 (- st-px lk)))))
                        (val-mid (if (eq lside 'stock)
                                     st-px
                                   (egaf-market-ui--bs-price st-px lk tau-mid r-rate liv lside))))
                   (setq e-pnl (+ e-pnl (* sgn qty mult (- val-exp entry)))
                         m-pnl (+ m-pnl (* sgn qty mult (- val-mid entry))))))
               (aset exp-vals i e-pnl)
               (aset mid-vals i m-pnl)
               (setq pnl-min (min pnl-min e-pnl m-pnl)
                     pnl-max (max pnl-max e-pnl m-pnl))
               (when (> i 0)
                 (let ((prev (aref exp-vals (1- i))))
                   (when (or (and (< prev 0.0) (>= e-pnl 0.0))
                             (and (> prev 0.0) (<= e-pnl 0.0)))
                     (let* ((s-prev (aref spots (1- i)))
                            (frac (/ (abs prev) (max 1e-6 (+ (abs prev) (abs e-pnl))))))
                       (push (+ s-prev (* frac (- st-px s-prev))) breakevens)))))))
           (let* ((span (max 10.0 (- pnl-max pnl-min)))
                  (ylo (- pnl-min (* span 0.10)))
                  (yhi (+ pnl-max (* span 0.10)))
                  (yspan (max 10.0 (- yhi ylo)))
                  (px-x (lambda (s) (+ pad-l (* pw (/ (- s s-lo) (max 1e-6 (- s-hi s-lo)))))))
                  (pnl-y (lambda (v) (+ pad-t (* ph (- 1.0 (/ (- v ylo) yspan))))))
                  (zero-y (min (+ pad-t ph) (max pad-t (funcall pnl-y 0.0))))
                  (s0-x (funcall px-x s0))
                  (e-pts nil)
                  (m-pts nil))
             (push (list :line :x1 pad-l :y1 zero-y :x2 (+ pad-l pw) :y2 zero-y
                         :stroke (egaf-style-get st :border-strong) :line-width 1.1)
                   cmds)
             (push (list :text :x (- w 3.0) :y zero-y :text "0"
                         :size 9.0 :font nfont :color muted :align 'right :valign 'middle)
                   cmds)
             (push (list :text :x (- w 3.0) :y (+ pad-t 5.0)
                         :text (format "%+.0f" pnl-max)
                         :size 9.0 :font nfont :color up-color :align 'right :valign 'middle)
                   cmds)
             (push (list :text :x (- w 3.0) :y (- (+ pad-t ph) 4.0)
                         :text (format "%+.0f" pnl-min)
                         :size 9.0 :font nfont :color down-color :align 'right :valign 'middle)
                   cmds)
             (push (list :line :x1 s0-x :y1 pad-t :x2 s0-x :y2 (+ pad-t ph)
                         :stroke grid-col :line-width 1.0)
                   cmds)
             (push (list :text :x s0-x :y (- h 5.5)
                         :text (format "现价 %s" (egaf-market-ui--fmt-price s0))
                         :size 9.0 :font nfont :color (egaf-style-get st :accent) :align 'center)
                   cmds)
             (dotimes (i (1+ nsamp))
               (let ((xi (funcall px-x (aref spots i)))
                     (eyi (funcall pnl-y (aref exp-vals i)))
                     (myi (funcall pnl-y (aref mid-vals i))))
                 (push (list xi eyi) e-pts)
                 (push (list xi myi) m-pts)
                 (when (> i 0)
                   (let* ((x-prev (funcall px-x (aref spots (1- i))))
                          (y-prev (funcall pnl-y (aref exp-vals (1- i))))
                          (pos-p (>= (+ (aref exp-vals i) (aref exp-vals (1- i))) 0.0))
                          (fcol (egaf-color-alpha (if pos-p up-color down-color) 0.13)))
                     (push (list :triangle :p0 (list x-prev y-prev)
                                 :p1 (list x-prev zero-y)
                                 :p2 (list xi zero-y) :fill fcol)
                           cmds)
                     (push (list :triangle :p0 (list x-prev y-prev)
                                 :p1 (list xi zero-y)
                                 :p2 (list xi eyi) :fill fcol)
                           cmds)))))
             (push (list :polyline :points (nreverse m-pts) :stroke mid-col :line-width 1.25) cmds)
             (push (list :polyline :points (nreverse e-pts)
                         :stroke (egaf-style-get st :accent) :line-width 1.8)
                   cmds)
             (dolist (be (nreverse breakevens))
               (let ((bx (funcall px-x be)))
                 (push (list :circle :cx bx :cy zero-y :r 3.2
                             :fill (egaf-style-get st :warning))
                       cmds)
                 (push (list :text :x bx :y (max (+ pad-t 8.0) (- zero-y 8.0))
                             :text (format "BE %s" (egaf-market-ui--fmt-price be))
                             :size 8.8 :font nfont :weight 'bold
                             :color (egaf-style-get st :warning) :align 'center)
                       cmds)))))
         (nreverse cmds))))))

(defun egaf-market-ui--render-options-tab (app st vw)
  "Render full institutional multi-market Options & Derivatives Workstation."
  (let* ((chain (egaf-get app :opt-chain))
         (loading (egaf-get app :opt-loading nil))
         (nfont (egaf-market-ui--num-font st))
         (cur-u (or (egaf-get app :opt-underlying) "510050"))
         (grp-filter (or (egaf-get app :opt-group) 'all))
         (col-mode (or (egaf-get app :opt-col-mode) 'standard))
         (range-mode (or (egaf-get app :opt-strike-range) 'near16))
         (dock-sub (or (egaf-get app :opt-dock-sub) 'smile))
         (sel-side (or (egaf-get app :opt-selected-side) 'call))
         (presets (or (plist-get chain :presets)
                      '((:id "510050" :label "50ETF" :group "CN-ETF")
                        (:id "510300" :label "300ETF沪" :group "CN-ETF")
                        (:id "159915" :label "创业板ETF" :group "CN-ETF")
                        (:id "588000" :label "科创50" :group "CN-ETF")
                        (:id "io" :label "IO沪深300" :group "CN-IDX")
                        (:id "mo" :label "MO中证1000" :group "CN-IDX")
                        (:id "ho" :label "HO上证50" :group "CN-IDX")
                        (:id "au" :label "AU沪金" :group "CN-CMD")
                        (:id "cu" :label "CU沪铜" :group "CN-CMD")
                        (:id "SPY" :label "SPY标普" :group "US")
                        (:id "NVDA" :label "NVDA" :group "US")
                        (:id "AAPL" :label "AAPL" :group "US"))))
         (vis-presets
          (if (eq grp-filter 'all)
              presets
            (cl-remove-if-not
             (lambda (p) (equal (plist-get p :group) (symbol-name grp-filter)))
             presets)))
         (expiries (plist-get chain :expiries))
         (cur-exp (plist-get chain :expiry))
         (all-rows (plist-get chain :rows))
         (n-all (length all-rows))
         (atm-idx (or (plist-get chain :atm_index)
                      (cl-position-if (lambda (r) (plist-get r :is_atm)) all-rows)
                      (/ n-all 2)))
         (rows
          (pcase range-mode
            ('near8
             (if (<= n-all 17) all-rows
               (seq-subseq all-rows (max 0 (- atm-idx 8)) (min n-all (+ atm-idx 9)))))
            ('near16
             (if (<= n-all 33) all-rows
               (seq-subseq all-rows (max 0 (- atm-idx 16)) (min n-all (+ atm-idx 17)))))
            (_ all-rows)))
         (sel-strike (egaf-get app :opt-selected-strike))
         (sel-row (or (cl-find sel-strike rows
                               :key (lambda (r) (plist-get r :strike))
                               :test (lambda (a b) (and (numberp a) (numberp b) (< (abs (- a b)) 1e-5))))
                      (cl-find-if (lambda (r) (plist-get r :is_atm)) rows)
                      (car rows)))
         (max-pain (plist-get chain :max_pain))
         (skew-25d (plist-get chain :skew_25d))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (itm-call-bg (egaf-color-alpha up-col (if (egaf-style-get st :dark) 0.065 0.05)))
         (itm-put-bg (egaf-color-alpha dn-col (if (egaf-style-get st :dark) 0.065 0.05)))
         (pick-contract
          (lambda (r side)
            (egaf-batch
              (egaf-set app :opt-selected-strike (plist-get r :strike))
              (egaf-set app :opt-selected-side side))
            (when (eq (egaf-untracked (egaf-get app :opt-dock-sub)) 'kline)
              (egaf-market-api-load-option-kline app r side))))
         (cell-fn
          (lambda (side-sym fmt-fn &optional col-fn weight)
            (lambda (v r _sel s)
              (let* ((itm-p (plist-get r (if (eq side-sym 'put) :P_itm :C_itm)))
                     (txt (funcall fmt-fn v r))
                     (fg (if col-fn (funcall col-fn v r s) (egaf-style-get s :text))))
                (egaf-box :width 'fill :height 'fill :padding '(0 6)
                          :align 'end :justify 'center :cursor 'hand
                          :bg (when itm-p (if (eq side-sym 'put) itm-put-bg itm-call-bg))
                          :on-click (lambda (_ev) (funcall pick-contract r side-sym))
                  (egaf-text txt :size 11.0 :font nfont
                             :weight (or weight 'normal)
                             :color fg :ellipsis nil)))))))
    (egaf-vstack :key 'opt-workstation :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :bg)
      ;; Row 1: Asset Class Filter + 24 Underlying Presets + Custom Ticker Input
      (egaf-hstack :key 'opt-presets-bar :id 'mkt-opt-presets
                   :width 'fill :min-height 32.0 :padding '(4 10)
                   :gap 4.0 :row-gap 4.0 :wrap t :align 'center
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (egaf-hstack :gap 3.0 :align 'center :flex-shrink 0.0
          (mapcar
           (lambda (gp)
             (egaf-market-ui--chip
              (cdr gp) :id (intern (format "mkt-opt-g-%s" (car gp)))
              :st st :active (eq grp-filter (car gp))
              :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 10.0
              :on-click (lambda (_e) (egaf-set app :opt-group (car gp)))))
           '((all . "全部") (CN-ETF . "沪深ETF") (CN-IDX . "股指") (CN-CMD . "商品") (US . "美股"))))
        (egaf-box :width 1.0 :height 15.0 :bg (egaf-style-get st :border))
        (mapcar
         (lambda (p)
           (let* ((pid (plist-get p :id))
                  (lbl (or (plist-get p :label) pid))
                  (act (equal (downcase pid) (downcase cur-u))))
             (egaf-market-ui--period-tab
              lbl :key (format "op-u-%s" pid) :id (intern (format "mkt-opt-u-%s" pid))
              :st st :active act :height 24.0 :pad-x 7.0 :font-size 10.5
              :on-click (lambda (_e) (egaf-market-api-load-options app pid nil)))))
         vis-presets)
        (egaf-spacer)
        (egaf-market-ui--chip
         "搜期权标的…" :id 'mkt-opt-custom :st st :filled-idle t
         :height 22.0 :pad-x 8.0 :radius 4.0 :font-size 10.0
         :tooltip "输入任意美股/ETF或国内期权代码 (如 MSFT / AMD / BABA / COIN / GLD / 159915 / mo)"
         :on-click
         (lambda (_e)
           (let ((u (read-string "输入期权标的代码 (如 MSFT / AMD / BABA / GLD / 159915 / io / ag): ")))
             (unless (string-empty-p (string-trim u))
               (egaf-market-api-load-options app (string-trim u) nil))))))

      ;; Row 2: Complete Expiration Dates (zero truncation!) + Chain Telemetry
      (egaf-hstack :width 'fill :min-height 29.0 :padding '(4 10)
                   :gap 6.0 :row-gap 4.0 :wrap t :align 'center
                   :bg (egaf-style-get st :bg-subtle)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (egaf-text "到期日:" :size 10.0 :color (egaf-style-get st :text-muted) :flex-shrink 0.0)
        (egaf-hstack :gap 3.0 :row-gap 3.0 :wrap t :align 'center
          (mapcar
           (lambda (ex)
             (let ((act (equal ex cur-exp)))
               (egaf-market-ui--chip
                (format "%s" ex)
                :key (format "exp-%s" ex) :id (intern (format "mkt-exp-%s" ex))
                :st st :active act :filled-idle act :font nfont
                :height 20.0 :pad-x 6.5 :radius 3.0 :font-size 10.0
                :on-click (lambda (_e) (egaf-market-api-load-options app cur-u ex)))))
           expiries))
        (egaf-spacer)
        (when chain
          (egaf-text
           (format "%s 现价 %s · ATM %s · IV %s%s%s · PCR %s · %d天到期"
                   (or (plist-get chain :name) cur-u)
                   (egaf-market-ui--fmt-price (plist-get chain :spot))
                   (if (plist-get chain :atm_strike) (format "%g" (plist-get chain :atm_strike)) "—")
                   (if (plist-get chain :atm_iv) (format "%.1f%%" (plist-get chain :atm_iv)) "—")
                   (if (numberp skew-25d) (format " · Skew %+.1f%%" skew-25d) "")
                   (if (numberp max-pain) (format " · 痛点 %g" max-pain) "")
                   (if (plist-get chain :pcr_oi) (format "%.2f" (plist-get chain :pcr_oi)) "—")
                   (or (plist-get chain :days_left) 0))
           :size 10.5 :font nfont :color (egaf-style-get st :text-secondary) :ellipsis t)))

      ;; Row 3: Column View Mode + Strike Depth Range + Strategy Shortcut
      (egaf-hstack :width 'fill :min-height 29.0 :padding '(3 10)
                   :gap 8.0 :row-gap 4.0 :wrap t :align 'center :justify 'between
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-hstack :gap 6.0 :row-gap 3.0 :wrap t :align 'center
          (egaf-text "列视图:" :size 10.0 :color (egaf-style-get st :text-muted))
          (mapcar
           (lambda (cm)
             (egaf-market-ui--chip
              (cdr cm) :id (intern (format "mkt-opt-cm-%s" (car cm)))
              :st st :active (eq col-mode (car cm)) :filled-idle t
              :height 20.0 :pad-x 7.5 :radius 3.5 :font-size 10.0
              :on-click (lambda (_e) (egaf-set app :opt-col-mode (car cm)))))
           '((standard . "标准全景 (报价/买卖/量仓)")
             (greeks   . "全希腊字母 (Δ/Γ/Θ/Vega)")
             (value    . "价值与杠杆 (内在/时间/溢价/杠杆)")))
          (egaf-box :width 1.0 :height 14.0 :bg (egaf-style-get st :border))
          (egaf-text "档位:" :size 10.0 :color (egaf-style-get st :text-muted))
          (mapcar
           (lambda (rm)
             (egaf-market-ui--chip
              (cdr rm) :id (intern (format "mkt-opt-rm-%s" (car rm)))
              :st st :active (eq range-mode (car rm))
              :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 10.0
              :on-click (lambda (_e)
                          (egaf-set app :opt-strike-range (car rm))
                          (egaf--flush-app app)
                          (ignore-errors
                            (if (eq (car rm) 'all)
                                (egaf-scroll-to app 'mkt-options-scroll
                                                (* (max 0 (- atm-idx 5)) 29.0))
                              (egaf-scroll-to app 'mkt-options-scroll 0.0))))))
           `((near8  . "±8档")
             (near16 . "±16档")
             (all    . ,(format "全部(%d)" n-all)))))
        (egaf-hstack :gap 6.0 :align 'center
          (when loading
            (egaf-text "同步期权链…" :size 10.0 :color (egaf-style-get st :accent)))
          (when (>= vw 860.0)
            (egaf-text "浅底色=实值(ITM) · 点左/右侧看单合约K线 · 右键拼装多腿损益组合"
                       :size 9.8 :color (egaf-style-get st :text-muted)))))

      ;; Row 4: Symmetrical Institutional T-Quote Matrix (ITM/ATM/OTM shaded, all fields!)
      (egaf-ui-data-table
       :key (format "opt-t-dt-%s-%s" col-mode range-mode)
       :id 'mkt-options-table :scroll-id 'mkt-options-scroll
       :flex 1.0 :row-height 29.0 :row-id :strike :bind :opt-selected-strike
       :rows rows
       :empty-text (if loading "正在拉取实时 T 型期权链与隐含波动率曲面…" "暂无期权合约数据")
       :on-activate
       (lambda (row _id _idx)
         (egaf-set app :opt-dock-sub 'kline)
         (egaf-market-api-load-option-kline app row sel-side))
       :on-context-menu
       (lambda (ev row _id _idx)
         (let ((k (plist-get row :strike)))
           (egaf-ui-popup-menu
            app ev
            `((,(format "📈 查看 %g 认购(Call) 合约日 K 线" k)
               ,(lambda (_e)
                  (egaf-batch
                    (egaf-set app :opt-selected-strike k)
                    (egaf-set app :opt-selected-side 'call)
                    (egaf-set app :opt-dock-sub 'kline))
                  (egaf-market-api-load-option-kline app row 'call)))
              (,(format "📉 查看 %g 认沽(Put) 合约日 K 线" k)
               ,(lambda (_e)
                  (egaf-batch
                    (egaf-set app :opt-selected-strike k)
                    (egaf-set app :opt-selected-side 'put)
                    (egaf-set app :opt-dock-sub 'kline))
                  (egaf-market-api-load-option-kline app row 'put)))
              separator
              (,(format "+ 买入认购 (+1 Call %g) 加入策略组合" k)
               ,(lambda (_e) (egaf-market-ui-opt-add-leg app row 'call 'long))
               :icon plus)
              (,(format "− 卖出认购 (-1 Call %g) 加入策略组合" k)
               ,(lambda (_e) (egaf-market-ui-opt-add-leg app row 'call 'short)))
              (,(format "+ 买入认沽 (+1 Put %g) 加入策略组合" k)
               ,(lambda (_e) (egaf-market-ui-opt-add-leg app row 'put 'long))
               :icon plus)
              (,(format "− 卖出认沽 (-1 Put %g) 加入策略组合" k)
               ,(lambda (_e) (egaf-market-ui-opt-add-leg app row 'put 'short)))
              separator
              (,(format "送入模拟盘买入 %g 认购合约" k)
               ,(lambda (_e)
                  (egaf-market-ui-open-ticket
                   app :symbol (or (plist-get row :C_code) cur-u)
                   :side 'long :price (plist-get row :C_last))))
              (,(format "送入模拟盘买入 %g 认沽合约" k)
               ,(lambda (_e)
                  (egaf-market-ui-open-ticket
                   app :symbol (or (plist-get row :P_code) cur-u)
                   :side 'long :price (plist-get row :P_last))))))))
       :columns
       (let ((strike-col
              `(:key :strike :title "认购 CALL ◂ 行权价 ▸ 认沽 PUT"
                :width ,(if (< vw 540.0) 92.0 132.0) :align center
                :render
                ,(lambda (v r _sel s)
                   (let* ((atm-p (plist-get r :is_atm))
                          (mp-p (and (numberp max-pain) (numberp v) (< (abs (- v max-pain)) 1e-5))))
                     (egaf-hstack :width 'fill :height 'fill :gap 4.0
                                  :align 'center :justify 'center
                                  :bg (if atm-p
                                          (egaf-color-alpha (egaf-style-get s :accent) 0.18)
                                        (egaf-style-get s :surface-2))
                                  :border-left (list 1.0 (egaf-style-get s :border))
                                  :border-right (list 1.0 (egaf-style-get s :border))
                       (egaf-text (format "%s%g" (if atm-p "★ " "") (or v 0))
                                  :size 11.5 :font (egaf-market-ui--num-font s) :weight 'bold
                                  :color (if atm-p (egaf-style-get s :accent)
                                           (egaf-style-get s :text))
                                  :ellipsis nil)
                       (when (and mp-p (>= vw 620.0))
                         (egaf-text "痛" :size 9.0 :weight 'bold
                                    :color (egaf-style-get s :warning) :ellipsis nil))))))))
         (pcase col-mode
           ('greeks
            `((:key :C_vega :title "购·Vega" :width (:minmax 64.0 (:fr 0.80)) :align right :mono t :hide-below 1040
               :render ,(funcall cell-fn 'call (lambda (v _r) (if (numberp v) (format "%.4f" v) "—"))))
              (:key :C_theta :title "购·Θ(日)" :width (:minmax 68.0 (:fr 0.84)) :align right :mono t :hide-below 880
               :render ,(funcall cell-fn 'call (lambda (v _r) (if (numberp v) (format "%.4f" v) "—"))
                                 (lambda (_v _r _s) dn-col)))
              (:key :C_gamma :title "购·Γ" :width (:minmax 64.0 (:fr 0.80)) :align right :mono t :hide-below 760
               :render ,(funcall cell-fn 'call (lambda (v _r) (if (numberp v) (format "%.4f" v) "—"))))
              (:key :C_delta :title "购·Δ" :width (:minmax 62.0 (:fr 0.78)) :align right :mono t :hide-below 580
               :render ,(funcall cell-fn 'call (lambda (v _r) (if (numberp v) (format "%.3f" v) "—")) nil 'medium))
              (:key :C_iv :title "购·IV" :width (:minmax 62.0 (:fr 0.78)) :align right :mono t :hide-below 660
               :render ,(funcall cell-fn 'call (lambda (v _r) (if (numberp v) (format "%.1f%%" v) "—"))))
              (:key :C_last :title "认购·最新" :width (:minmax 74.0 (:fr 0.94)) :align right :mono t
               :render ,(funcall cell-fn 'call (lambda (v _r) (egaf-market-ui--fmt-price v))
                                 (lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :C_chg_pct))) 'bold))
              ,strike-col
              (:key :P_last :title "认沽·最新" :width (:minmax 74.0 (:fr 0.94)) :align right :mono t
               :render ,(funcall cell-fn 'put (lambda (v _r) (egaf-market-ui--fmt-price v))
                                 (lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :P_chg_pct))) 'bold))
              (:key :P_iv :title "沽·IV" :width (:minmax 62.0 (:fr 0.78)) :align right :mono t :hide-below 660
               :render ,(funcall cell-fn 'put (lambda (v _r) (if (numberp v) (format "%.1f%%" v) "—"))))
              (:key :P_delta :title "沽·Δ" :width (:minmax 62.0 (:fr 0.78)) :align right :mono t :hide-below 580
               :render ,(funcall cell-fn 'put (lambda (v _r) (if (numberp v) (format "%.3f" v) "—")) nil 'medium))
              (:key :P_gamma :title "沽·Γ" :width (:minmax 64.0 (:fr 0.80)) :align right :mono t :hide-below 760
               :render ,(funcall cell-fn 'put (lambda (v _r) (if (numberp v) (format "%.4f" v) "—"))))
              (:key :P_theta :title "沽·Θ(日)" :width (:minmax 68.0 (:fr 0.84)) :align right :mono t :hide-below 880
               :render ,(funcall cell-fn 'put (lambda (v _r) (if (numberp v) (format "%.4f" v) "—"))
                                 (lambda (_v _r _s) dn-col)))
              (:key :P_vega :title "沽·Vega" :width (:minmax 64.0 (:fr 0.80)) :align right :mono t :hide-below 1040
               :render ,(funcall cell-fn 'put (lambda (v _r) (if (numberp v) (format "%.4f" v) "—"))))))
           ('value
            `((:key :C_leverage :title "购·杠杆" :width (:minmax 64.0 (:fr 0.78)) :align right :mono t :hide-below 980
               :render ,(funcall cell-fn 'call (lambda (v _r) (if (numberp v) (format "%.1fx" v) "—"))))
              (:key :C_premium_pct :title "购·溢价%" :width (:minmax 68.0 (:fr 0.84)) :align right :mono t :hide-below 660
               :render ,(funcall cell-fn 'call (lambda (v _r) (if (numberp v) (format "%+.2f%%" v) "—"))))
              (:key :C_time_val :title "购·时间值" :width (:minmax 70.0 (:fr 0.86)) :align right :mono t :hide-below 780
               :render ,(funcall cell-fn 'call (lambda (v _r) (egaf-market-ui--fmt-price v))))
              (:key :C_intrinsic :title "购·内在值" :width (:minmax 70.0 (:fr 0.86)) :align right :mono t :hide-below 580
               :render ,(funcall cell-fn 'call (lambda (v _r) (egaf-market-ui--fmt-price v))))
              (:key :C_theo :title "购·理论价" :width (:minmax 70.0 (:fr 0.86)) :align right :mono t :hide-below 1100
               :render ,(funcall cell-fn 'call (lambda (v _r) (egaf-market-ui--fmt-price v))))
              (:key :C_last :title "认购·最新" :width (:minmax 74.0 (:fr 0.94)) :align right :mono t
               :render ,(funcall cell-fn 'call (lambda (v _r) (egaf-market-ui--fmt-price v))
                                 (lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :C_chg_pct))) 'bold))
              ,strike-col
              (:key :P_last :title "认沽·最新" :width (:minmax 74.0 (:fr 0.94)) :align right :mono t
               :render ,(funcall cell-fn 'put (lambda (v _r) (egaf-market-ui--fmt-price v))
                                 (lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :P_chg_pct))) 'bold))
              (:key :P_theo :title "沽·理论价" :width (:minmax 70.0 (:fr 0.86)) :align right :mono t :hide-below 1100
               :render ,(funcall cell-fn 'put (lambda (v _r) (egaf-market-ui--fmt-price v))))
              (:key :P_intrinsic :title "沽·内在值" :width (:minmax 70.0 (:fr 0.86)) :align right :mono t :hide-below 580
               :render ,(funcall cell-fn 'put (lambda (v _r) (egaf-market-ui--fmt-price v))))
              (:key :P_time_val :title "沽·时间值" :width (:minmax 70.0 (:fr 0.86)) :align right :mono t :hide-below 780
               :render ,(funcall cell-fn 'put (lambda (v _r) (egaf-market-ui--fmt-price v))))
              (:key :P_premium_pct :title "沽·溢价%" :width (:minmax 68.0 (:fr 0.84)) :align right :mono t :hide-below 660
               :render ,(funcall cell-fn 'put (lambda (v _r) (if (numberp v) (format "%+.2f%%" v) "—"))))
              (:key :P_leverage :title "沽·杠杆" :width (:minmax 64.0 (:fr 0.78)) :align right :mono t :hide-below 980
               :render ,(funcall cell-fn 'put (lambda (v _r) (if (numberp v) (format "%.1fx" v) "—"))))))
           (_ ;; `standard' full quote + bid/ask + delta + IV + vol + OI
            `((:key :C_oi :title "购·持仓" :width (:minmax 66.0 (:fr 0.82)) :align right :mono t :hide-below 940
               :render ,(funcall cell-fn 'call (lambda (v _r) (egaf-market-ui--fmt-compact v))))
              (:key :C_vol :title "购·成交" :width (:minmax 64.0 (:fr 0.80)) :align right :mono t :hide-below 1080
               :render ,(funcall cell-fn 'call (lambda (v _r) (egaf-market-ui--fmt-compact v))))
              (:key :C_iv :title "购·IV" :width (:minmax 60.0 (:fr 0.76)) :align right :mono t :hide-below 700
               :render ,(funcall cell-fn 'call (lambda (v _r) (if (numberp v) (format "%.1f%%" v) "—"))))
              (:key :C_delta :title "购·Δ" :width (:minmax 56.0 (:fr 0.72)) :align right :mono t :hide-below 820
               :render ,(funcall cell-fn 'call (lambda (v _r) (if (numberp v) (format "%.2f" v) "—"))))
              (:key :C_bid :title "购·买/卖" :width (:minmax 96.0 (:fr 1.12)) :align right :mono t :hide-below 1220
               :render ,(funcall cell-fn 'call
                                 (lambda (_v r)
                                   (format "%s/%s"
                                           (egaf-market-ui--fmt-price (plist-get r :C_bid))
                                           (egaf-market-ui--fmt-price (plist-get r :C_ask))))))
              (:key :C_chg_pct :title "购·涨跌" :width (:minmax 66.0 (:fr 0.82)) :align right :mono t :hide-below 560
               :render ,(funcall cell-fn 'call (lambda (v _r) (egaf-market-ui--fmt-pct v))
                                 (lambda (v _r _s) (egaf-market-ui--delta-color app st v))))
              (:key :C_last :title "认购·最新" :width (:minmax 74.0 (:fr 0.94)) :align right :mono t
               :render ,(funcall cell-fn 'call (lambda (v _r) (egaf-market-ui--fmt-price v))
                                 (lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :C_chg_pct))) 'bold))
              ,strike-col
              (:key :P_last :title "认沽·最新" :width (:minmax 74.0 (:fr 0.94)) :align right :mono t
               :render ,(funcall cell-fn 'put (lambda (v _r) (egaf-market-ui--fmt-price v))
                                 (lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :P_chg_pct))) 'bold))
              (:key :P_chg_pct :title "沽·涨跌" :width (:minmax 66.0 (:fr 0.82)) :align right :mono t :hide-below 560
               :render ,(funcall cell-fn 'put (lambda (v _r) (egaf-market-ui--fmt-pct v))
                                 (lambda (v _r _s) (egaf-market-ui--delta-color app st v))))
              (:key :P_bid :title "沽·买/卖" :width (:minmax 96.0 (:fr 1.12)) :align right :mono t :hide-below 1220
               :render ,(funcall cell-fn 'put
                                 (lambda (_v r)
                                   (format "%s/%s"
                                           (egaf-market-ui--fmt-price (plist-get r :P_bid))
                                           (egaf-market-ui--fmt-price (plist-get r :P_ask))))))
              (:key :P_delta :title "沽·Δ" :width (:minmax 56.0 (:fr 0.72)) :align right :mono t :hide-below 820
               :render ,(funcall cell-fn 'put (lambda (v _r) (if (numberp v) (format "%.2f" v) "—"))))
              (:key :P_iv :title "沽·IV" :width (:minmax 60.0 (:fr 0.76)) :align right :mono t :hide-below 700
               :render ,(funcall cell-fn 'put (lambda (v _r) (if (numberp v) (format "%.1f%%" v) "—"))))
              (:key :P_vol :title "沽·成交" :width (:minmax 64.0 (:fr 0.80)) :align right :mono t :hide-below 1080
               :render ,(funcall cell-fn 'put (lambda (v _r) (egaf-market-ui--fmt-compact v))))
              (:key :P_oi :title "沽·持仓" :width (:minmax 66.0 (:fr 0.82)) :align right :mono t :hide-below 940
               :render ,(funcall cell-fn 'put (lambda (v _r) (egaf-market-ui--fmt-compact v)))))))))

      ;; Row 5: 4-Mode Bottom Analytics, Strategy Payoff & Single-Contract K-Line Dock
      (egaf-vstack :width 'fill :min-height 200.0 :flex-shrink 0.0
                   :bg (egaf-style-get st :surface)
                   :border-top (list 1.0 (egaf-style-get st :border))
        ;; Dock Mode Header
        (egaf-hstack :width 'fill :min-height 30.0 :padding '(3 10)
                     :gap 8.0 :row-gap 4.0 :wrap t :align 'center :justify 'between
                     :bg (egaf-style-get st :bg-subtle)
                     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
          (egaf-ui-segmented
           (if (< vw 560.0)
               '((smile    "IV微笑")
                 (oi       "持仓痛点")
                 (strategy "策略损益")
                 (kline    "合约K线"))
             '((smile    "波动率微笑")
               (oi       "持仓墙·最大痛点")
               (strategy "组合策略损益")
               (kline    "单合约K线")))
           :bind :opt-dock-sub
           :on-change (lambda (nxt)
                        (egaf-set app :opt-dock-sub nxt)
                        (when (eq nxt 'kline)
                          (egaf-market-api-load-option-kline app sel-row sel-side))
                        (when (and (eq nxt 'strategy)
                                   (null (egaf-untracked (egaf-get app :opt-legs))))
                          (egaf-market-ui-opt-apply-preset app 'bull-call)))
           :id 'mkt-opt-dock-tabs :height 24.0
           :item-width (if (< vw 560.0) nil 94.0))
          (cond
           ((eq dock-sub 'strategy)
            (let ((cur-pr (egaf-get app :opt-strategy-preset 'bull-call)))
              (egaf-hstack :gap 3.0 :row-gap 3.0 :wrap t :align 'center
                (mapcar
                 (lambda (sp)
                   (egaf-market-ui--chip
                    (cdr sp) :id (intern (format "mkt-opt-sp-%s" (car sp)))
                    :st st :active (eq cur-pr (car sp)) :filled-idle t
                    :height 19.0 :pad-x 6.5 :radius 3.0 :font-size 9.5
                    :on-click (lambda (_e) (egaf-market-ui-opt-apply-preset app (car sp)))))
                 '((long-call    . "买购")
                   (long-put     . "买沽")
                   (bull-call    . "牛市价差")
                   (bear-put     . "熊市价差")
                   (straddle     . "买入跨式")
                   (strangle     . "买入宽跨")
                   (covered-call . "备兑")
                   (iron-condor  . "铁鹰")))
                (egaf-market-ui--chip
                 "清空" :id 'mkt-opt-sp-clear :st st
                 :height 19.0 :pad-x 6.0 :radius 3.0 :font-size 9.5
                 :on-click (lambda (_e)
                             (egaf-batch
                               (egaf-set app :opt-legs nil)
                               (egaf-set app :opt-strategy-preset nil)))))))
           ((eq dock-sub 'kline)
            (egaf-hstack :gap 4.0 :align 'center
              (egaf-market-ui--chip
               "认购 Call" :id 'mkt-opt-side-call :st st
               :active (eq sel-side 'call) :filled-idle t :height 20.0 :pad-x 8.0 :font-size 10.0
               :on-click (lambda (_e) (funcall pick-contract sel-row 'call)))
              (egaf-market-ui--chip
               "认沽 Put" :id 'mkt-opt-side-put :st st
               :active (eq sel-side 'put) :filled-idle t :height 20.0 :pad-x 8.0 :font-size 10.0
               :on-click (lambda (_e) (funcall pick-contract sel-row 'put)))))
           ((and sel-row (>= vw 680.0))
            (egaf-hstack :gap 5.0 :align 'center
              (egaf-market-ui--chip
               (format "+买购 %g" (or (plist-get sel-row :strike) 0))
               :id 'mkt-opt-q-buyc :st st :filled-idle t :height 19.0 :pad-x 7.0 :font-size 9.5
               :on-click (lambda (_e) (egaf-market-ui-opt-add-leg app sel-row 'call 'long)))
              (egaf-market-ui--chip
               (format "+买沽 %g" (or (plist-get sel-row :strike) 0))
               :id 'mkt-opt-q-buyp :st st :filled-idle t :height 19.0 :pad-x 7.0 :font-size 9.5
               :on-click (lambda (_e) (egaf-market-ui-opt-add-leg app sel-row 'put 'long)))))))

        ;; Dock Body
        (pcase dock-sub
          ('oi
           (egaf-hstack :width 'fill :height 170.0
             (egaf-market-opt-oi-chart
              :key 'opt-oi-chart :rows rows
              :spot (plist-get chain :spot)
              :atm-strike (plist-get chain :atm_strike)
              :max-pain max-pain
              :up-color up-col :down-color dn-col :height 170.0)
             (when (>= vw 760.0)
               (egaf-vstack :width 312.0 :height 'fill :padding '(8 12) :gap 5.0 :flex-shrink 0.0
                            :bg (egaf-style-get st :surface)
                            :border-left (list 1.0 (egaf-style-get st :border))
                 (egaf-text "全链多空持仓与情绪汇总" :size 11.5 :weight 'bold
                            :color (egaf-style-get st :text))
                 (egaf-ui-kv-list
                  `(("最大痛点 Max Pain" . ,(if (numberp max-pain) (format "%g" max-pain) "—"))
                    ("认购总持仓 / 成交" . ,(format "%s  /  %s"
                                                    (egaf-market-ui--fmt-compact (plist-get chain :total_call_oi))
                                                    (egaf-market-ui--fmt-compact (plist-get chain :total_call_vol))))
                    ("认沽总持仓 / 成交" . ,(format "%s  /  %s"
                                                    (egaf-market-ui--fmt-compact (plist-get chain :total_put_oi))
                                                    (egaf-market-ui--fmt-compact (plist-get chain :total_put_vol))))
                    ("持仓 PCR / 成交 PCR" . ,(format "%s  /  %s"
                                                      (if (plist-get chain :pcr_oi) (format "%.2f" (plist-get chain :pcr_oi)) "—")
                                                      (if (plist-get chain :pcr_vol) (format "%.2f" (plist-get chain :pcr_vol)) "—")))
                    ("25Δ 偏度 Risk Skew"  . ,(if (numberp skew-25d) (format "%+.2f%%" skew-25d) "—")))
                  :row-height 21.0 :font-size 10.5)))))
          ('strategy
           (let* ((legs (or (egaf-get app :opt-legs)
                            (and sel-row (list (egaf-market-ui--make-opt-leg sel-row 'call 'long 1)))))
                  (mult (float (or (plist-get chain :multiplier) 10000)))
                  (net-cost 0.0)
                  (net-d 0.0) (net-g 0.0) (net-th 0.0) (net-v 0.0))
             (dolist (lg legs)
               (let ((sgn (if (eq (plist-get lg :dir) 'short) -1.0 1.0))
                     (q (float (or (plist-get lg :qty) 1))))
                 (unless (eq (plist-get lg :side) 'stock)
                   (setq net-cost (+ net-cost (* sgn q mult (or (plist-get lg :price) 0.0)))))
                 (setq net-d (+ net-d (* sgn q (or (plist-get lg :delta) 0.0)))
                       net-g (+ net-g (* sgn q (or (plist-get lg :gamma) 0.0)))
                       net-th (+ net-th (* sgn q mult (or (plist-get lg :theta) 0.0)))
                       net-v (+ net-v (* sgn q mult (or (plist-get lg :vega) 0.0))))))
             (egaf-hstack :width 'fill :height 170.0
               (egaf-market-opt-payoff-chart
                :key 'opt-payoff :legs legs
                :spot (plist-get chain :spot)
                :multiplier mult
                :days-left (plist-get chain :days_left)
                :market (plist-get chain :market)
                :up-color up-col :down-color dn-col :height 170.0)
               (when (>= vw 760.0)
                 (egaf-vstack :width 336.0 :height 'fill :padding '(8 12) :gap 5.0 :flex-shrink 0.0
                              :bg (egaf-style-get st :surface)
                              :border-left (list 1.0 (egaf-style-get st :border))
                   (egaf-hstack :width 'fill :justify 'between :align 'center
                     (egaf-text (format "组合腿明细 (%d 腿 · 乘数×%g)" (length legs) mult)
                                :size 11.0 :weight 'bold :color (egaf-style-get st :text))
                     (egaf-text "实线:到期 辅线:中期" :size 9.5 :color (egaf-style-get st :text-muted)))
                   (egaf-hstack :width 'fill :gap 4.0 :wrap t
                     (mapcar
                      (lambda (lg)
                        (let ((ls (plist-get lg :side))
                              (ld (plist-get lg :dir))
                              (lk (plist-get lg :strike)))
                          (egaf-ui-badge
                           (format "%s%s %g"
                                   (if (eq ld 'short) "-" "+")
                                   (cond ((eq ls 'stock) "现货")
                                         ((eq ls 'put) "沽")
                                         (t "购"))
                                   (or lk 0))
                           :variant (if (eq ld 'short) 'warning 'accent) :size 'xs :style st)))
                      (seq-take legs 4)))
                   (egaf-ui-kv-list
                    `(("净权利金收支" . ,(format "%s %.2f"
                                                 (if (>= net-cost 0) "净支出" "净收入")
                                                 (abs net-cost)))
                      ("组合 Net Δ / Γ" . ,(format "%+.3f  /  %+.4f" net-d net-g))
                      ("组合日 Θ / Vega" . ,(format "%+.1f/日  /  %+.1f" net-th net-v)))
                    :row-height 20.0 :font-size 10.5))))))
          ('kline
           (let* ((ckl (egaf-get app :opt-contract-kline))
                  (cbars (plist-get ckl :bars))
                  (put-p (eq sel-side 'put))
                  (k (or (plist-get sel-row :strike) 0))
                  (cname (or (plist-get sel-row (if put-p :P_name :C_name))
                             (format "%s %s %g" cur-u (if put-p "Put" "Call") k)))
                  (clast (plist-get sel-row (if put-p :P_last :C_last))))
             (egaf-hstack :width 'fill :height 170.0
               (egaf-market-kline-chart
                :key (format "opt-ckl-%s-%s-%g" cur-u sel-side k)
                :compact t :flex 1.0 :height 170.0
                :symbol cname :period "1D" :mode "candle"
                :main-ind 'ma :sub-ind 'vol
                :bars cbars :up-color up-col :down-color dn-col)
               (when (and (>= vw 760.0) sel-row)
                 (egaf-vstack :width 324.0 :height 'fill :padding '(8 12) :gap 4.0 :flex-shrink 0.0
                              :bg (egaf-style-get st :surface)
                              :border-left (list 1.0 (egaf-style-get st :border))
                   (egaf-hstack :width 'fill :justify 'between :align 'center
                     (egaf-text cname :size 11.0 :weight 'bold
                                :color (egaf-style-get st :text) :ellipsis t)
                     (egaf-ui-button "模拟下单" :id 'mkt-opt-order-btn :variant 'primary :size 'xs
                                  :on-click
                                  (lambda (_e)
                                    (egaf-market-ui-open-ticket
                                     app :symbol (or (plist-get sel-row (if put-p :P_code :C_code)) cur-u)
                                     :side 'long :price clast))))
                   (egaf-ui-kv-list
                    `(("最新 / 理论价"   . ,(format "%s  /  %s"
                                                    (egaf-market-ui--fmt-price clast)
                                                    (egaf-market-ui--fmt-price (plist-get sel-row (if put-p :P_theo :C_theo)))))
                      ("内在 / 时间价值" . ,(format "%s  /  %s"
                                                    (egaf-market-ui--fmt-price (plist-get sel-row (if put-p :P_intrinsic :C_intrinsic)))
                                                    (egaf-market-ui--fmt-price (plist-get sel-row (if put-p :P_time_val :C_time_val)))))
                      ("到期盈亏平衡点"  . ,(format "%s (溢价 %s)"
                                                    (egaf-market-ui--fmt-price (plist-get sel-row (if put-p :P_breakeven :C_breakeven)))
                                                    (egaf-market-ui--fmt-pct (plist-get sel-row (if put-p :P_premium_pct :C_premium_pct)))))
                      ("有效杠杆 / IV"   . ,(format "%sx  ·  IV %s"
                                                    (if (plist-get sel-row (if put-p :P_leverage :C_leverage))
                                                        (format "%.1f" (plist-get sel-row (if put-p :P_leverage :C_leverage)))
                                                      "—")
                                                    (if (plist-get sel-row (if put-p :P_iv :C_iv))
                                                        (format "%.1f%%" (plist-get sel-row (if put-p :P_iv :C_iv)))
                                                      "—"))))
                    :row-height 20.0 :font-size 10.5))))))
          (_ ;; `smile' default: IV Smile + Full Selected Strike Greeks & Value Card
           (egaf-hstack :width 'fill :height 170.0
             (egaf-market-iv-smile-chart
              :key 'opt-iv-smile :rows rows
              :atm-strike (plist-get chain :atm_strike)
              :selected-strike (plist-get sel-row :strike)
              :up-color up-col :down-color dn-col :height 170.0)
             (when (and (>= vw 760.0) sel-row)
               (let ((k (or (plist-get sel-row :strike) 0)))
                 (egaf-vstack :width 332.0 :height 'fill :padding '(8 12) :gap 4.0 :flex-shrink 0.0
                              :bg (egaf-style-get st :surface)
                              :border-left (list 1.0 (egaf-style-get st :border))
                   (egaf-hstack :width 'fill :justify 'between :align 'center
                     (egaf-text (format "行权价 %g 全维希腊字母与价值" k)
                                :size 11.0 :weight 'bold :color (egaf-style-get st :text))
                     (egaf-text (format "乘数 ×%d" (or (plist-get chain :multiplier) 100))
                                :size 10.0 :font nfont :color (egaf-style-get st :text-muted)))
                   (egaf-ui-kv-list
                    `(("认购 Δ / IV / 杠杆" . ,(format "%s · %s · %sx"
                                                       (if (plist-get sel-row :C_delta) (format "%.3f" (plist-get sel-row :C_delta)) "—")
                                                       (if (plist-get sel-row :C_iv) (format "%.1f%%" (plist-get sel-row :C_iv)) "—")
                                                       (if (plist-get sel-row :C_leverage) (format "%.1f" (plist-get sel-row :C_leverage)) "—")))
                      ("认沽 Δ / IV / 杠杆" . ,(format "%s · %s · %sx"
                                                       (if (plist-get sel-row :P_delta) (format "%.3f" (plist-get sel-row :P_delta)) "—")
                                                       (if (plist-get sel-row :P_iv) (format "%.1f%%" (plist-get sel-row :P_iv)) "—")
                                                       (if (plist-get sel-row :P_leverage) (format "%.1f" (plist-get sel-row :P_leverage)) "—")))
                      ("Γ / 日衰减Θ / Vega" . ,(format "%s / %s / %s"
                                                       (if (plist-get sel-row :C_gamma) (format "%.4f" (plist-get sel-row :C_gamma)) "—")
                                                       (if (plist-get sel-row :C_theta) (format "%.4f" (plist-get sel-row :C_theta)) "—")
                                                       (if (plist-get sel-row :C_vega) (format "%.4f" (plist-get sel-row :C_vega)) "—")))
                      ("购平衡点 / 沽平衡点" . ,(format "%s  /  %s"
                                                        (egaf-market-ui--fmt-price (plist-get sel-row :C_breakeven))
                                                        (egaf-market-ui--fmt-price (plist-get sel-row :P_breakeven)))))
                    :row-height 20.0 :font-size 10.5)))))))))))

(defun egaf-market-ui--render-boards-tab (app st vw)
  "Render dedicated Industry & Concept Board Heatmap + Constituent Drill-Down."
  (let* ((sectors (egaf-get app :sectors))
         (nfont (egaf-market-ui--num-font st))
         (breadth (egaf-get app :breadth))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (up-n (or (plist-get breadth :up) 0))
         (dn-n (or (plist-get breadth :down) 0))
         (fl-n (or (plist-get breadth :flat) 0))
         (tot (max 1 (+ up-n dn-n fl-n)))
         (drill-fn
          (lambda (sec)
            (let ((bcode (plist-get sec :code))
                  (bname (plist-get sec :name))
                  (lsym (plist-get sec :leader_symbol)))
              (if (or (and (stringp bcode) (not (string-empty-p bcode)))
                      (and (stringp bname) (not (string-empty-p bname))))
                  (progn
                    (egaf-set app :tab 'screener)
                    (egaf-market-api-load-screener
                     app (list :board_code bcode :board_name bname)))
                (when (and lsym (not (string-empty-p lsym)))
                  (egaf-set app :tab 'terminal)
                  (egaf-market-api-select-symbol app lsym)))))))
    (egaf-vstack :key 'boards-view :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :bg)
      ;; Top Sub-Mode Bar: 行业板块 | 概念题材 + A-share Breadth Bar
      (egaf-hstack :width 'fill :min-height 34.0 :padding '(4 12)
                   :gap 12.0 :row-gap 5.0 :wrap t :align 'center
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-ui-segmented
         '((industry "行业板块")
           (concept  "概念题材"))
         :bind :boards-sub
         :on-change (lambda (nxt)
                      (egaf-set app :boards-sub nxt)
                      (egaf-market-api-load-boards app (symbol-name nxt)))
         :id 'mkt-boards-tabs :item-width (if (< vw 480.0) 74.0 88.0))
        (egaf-hstack :flex 1.0 :min-width 180.0 :gap 10.0 :align 'center
          (egaf-text (format "上涨 %d" up-n) :size 11.0 :font nfont :weight 'bold :color up-col :flex-shrink 0.0)
          (egaf-hstack :flex 1.0 :height 7.0 :radius 2.0 :overflow 'hidden
                       :bg (egaf-style-get st :track)
            (egaf-box :flex (max 0.02 (/ (float up-n) tot)) :height 'fill :bg up-col)
            (egaf-box :flex (max 0.01 (/ (float fl-n) tot)) :height 'fill :bg (egaf-style-get st :text-muted))
            (egaf-box :flex (max 0.02 (/ (float dn-n) tot)) :height 'fill :bg dn-col))
          (egaf-text (format "下跌 %d" dn-n) :size 11.0 :font nfont :weight 'bold :color dn-col :flex-shrink 0.0)
          (when (>= vw 760.0)
            (egaf-text "点击任意板块色块或行穿透至选股查看全部成分股"
                       :size 10.5 :color (egaf-style-get st :text-muted) :flex-shrink 0.0))))
      (egaf-ui-split-pane
       (egaf-market-treemap :key 'sec-treemap :sectors sectors
                            :up-color up-col :down-color dn-col :on-pick drill-fn)
       (egaf-ui-data-table
        :key 'sec-dt :id 'mkt-sectors-table :scroll-id 'mkt-sectors-scroll
        :flex 1.0 :row-height 30.0 :row-id :code
        :rows sectors
        :on-activate (lambda (row _id _idx) (funcall drill-fn row))
        :columns
        `((:key :name :title "板块名称 (回车看成分股)" :width (:minmax 96.0 (:fr 1.25)) :weight medium)
          (:key :change_pct :sort-key pct :title "涨跌幅" :width (:minmax 68.0 (:fr 0.84)) :align right :mono t :weight bold
           :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
           :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
          (:key :amount_yi :sort-key amt :title "成交(亿)" :width (:minmax 68.0 (:fr 0.86)) :align right :mono t :hide-below 980
           :format ,(lambda (v _r) (if (numberp v) (format "%.1f" v) "—")))
          (:key :inflow_yi :sort-key flow :title "主力净额" :width (:minmax 74.0 (:fr 0.92)) :align right :mono t :hide-below 620
           :format ,(lambda (v _r) (if (numberp v) (format "%+.2f亿" v) "—"))
           :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
          (:key :leader :title "领涨龙头" :width (:minmax 124.0 (:fr 1.55)) :hide-below 740)))
       :key 'heatmap-split :id 'mkt-heatmap-split
       :ratio 0.52
       :orientation (if (< vw 760.0) 'vertical 'horizontal)))))

;;;; Workspace 6 (`review'): 7x24 Telegraph, Limit-Up, LHB, Margin, Block, Calendar & Global Macro

(egaf-defcomponent egaf-market-macro-yield-chart (&key series (height 148.0) key)
  "Render 30-Day China 10Y vs US 10Y Sovereign Bond Yield dual-line GPU chart."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (bg (egaf-style-get st :bg))
         (cn-col (egaf-style-get st :accent))
         (us-col (egaf-color-legible "#f59e0b" bg 3.6))
         (last-pt (car (last series))))
    (egaf-vstack :key (or key 'macro-yield-chart) :width 'fill :height height
                 :padding '(8 12) :gap 4.0 :radius 4.0
                 :bg (egaf-style-get st :surface)
                 :border (list 1.0 (egaf-style-get st :border))
      (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0 :wrap t
        (egaf-text "中美国债 10 年期基准收益率走势对比 (%)" :size 11.5 :weight 'bold
                   :color (egaf-style-get st :text))
        (egaf-hstack :gap 12.0 :align 'center
          (egaf-text (format "● 中国10Y %.3f%%" (or (plist-get last-pt :cn10y) 0.0))
                     :size 10.5 :font nfont :weight 'bold :color cn-col)
          (egaf-text (format "● 美国10Y %.2f%%" (or (plist-get last-pt :us10y) 0.0))
                     :size 10.5 :font nfont :weight 'bold :color us-col)))
      (egaf-vector
       :key 'macro-yield-vec :width 'fill :flex 1.0 :view-box 'pixel
       :render
       (lambda (w h)
         (let* ((n (length series))
                (cmds nil)
                (pad-l 8.0) (pad-r 46.0) (pad-t 6.0) (pad-b 16.0)
                (pw (max 40.0 (- w pad-l pad-r)))
                (ph (max 28.0 (- h pad-t pad-b)))
                (vmin 1e9) (vmax -1e9)
                (grid-col (egaf-style-get st :border-subtle))
                (muted (egaf-style-get st :text-muted)))
           (dolist (pt series)
             (dolist (k '(:cn10y :us10y))
               (when-let* ((v (plist-get pt k)))
                 (when (numberp v)
                   (setq vmin (min vmin (float v)) vmax (max vmax (float v)))))))
           (when (and (>= n 2) (< vmin 1e8))
             (let* ((span (max 0.5 (- vmax vmin)))
                    (ylo (max 0.0 (- vmin (* span 0.12))))
                    (yhi (+ vmax (* span 0.12)))
                    (yspan (max 0.5 (- yhi ylo)))
                    (val-y (lambda (v) (+ pad-t (* ph (- 1.0 (/ (- (float v) ylo) yspan))))))
                    (cn-pts nil) (us-pts nil))
               (dotimes (gi 3)
                 (let* ((f (/ (float gi) 2.0))
                        (gy (+ pad-t (* ph f)))
                        (gv (- yhi (* yspan f))))
                   (push (list :line :x1 pad-l :y1 gy :x2 (+ pad-l pw) :y2 gy
                               :stroke grid-col :line-width 1.0)
                         cmds)
                   (push (list :text :x (- w 2.0) :y gy :text (format "%.2f%%" gv)
                               :size 9.0 :font nfont :color muted
                               :align 'right :valign 'middle)
                         cmds)))
               (cl-loop
                for pt in series for i from 0
                for x = (+ pad-l (* pw (/ (float i) (float (1- n))))) do
                (when-let* ((cv (plist-get pt :cn10y)))
                  (push (list x (funcall val-y cv)) cn-pts))
                (when-let* ((uv (plist-get pt :us10y)))
                  (push (list x (funcall val-y uv)) us-pts))
                (when (or (= i 0) (= i (1- n)) (= i (/ n 2)))
                  (push (list :text :x (min (- (+ pad-l pw) 18.0) (max (+ pad-l 18.0) x))
                              :y (- h 5.0) :text (or (plist-get pt :day) "")
                              :size 9.0 :font nfont :color muted :align 'center)
                        cmds)))
               (when (>= (length cn-pts) 2)
                 (push (list :polyline :points (nreverse cn-pts) :stroke cn-col :line-width 1.7) cmds))
               (when (>= (length us-pts) 2)
                 (push (list :polyline :points (nreverse us-pts) :stroke us-col :line-width 1.7) cmds))))
           (nreverse cmds)))))))

(defun egaf-market-ui--render-review-tab (app st vw)
  "Render `复盘/数据' workspace across 7 institutional sub-views."
  (let* ((sub (egaf-get app :review-sub 'telegraph))
         (only-imp (egaf-get app :review-only-imp nil))
         (loading (egaf-get app :review-loading nil))
         (data (egaf-get app :review-data))
         (nfont (egaf-market-ui--num-font st))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (jump-sym
          (lambda (sym)
            (when (and (stringp sym) (not (string-empty-p sym)))
              (egaf-set app :tab 'terminal)
              (egaf-market-api-select-symbol app sym)))))
    (egaf-vstack :key 'review-view :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :bg)
      ;; Sub-Navigation Bar (wrap-safe at all widths 400..1480px)
      (egaf-hstack :width 'fill :min-height 34.0 :padding '(4 12)
                   :gap 10.0 :row-gap 5.0 :wrap t :align 'center :justify 'between
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-ui-segmented
         (if (< vw 680.0)
             '((telegraph "电报")
               (limitup   "连板")
               (lhb       "龙虎")
               (margin    "两融")
               (capital   "大宗")
               (calendar  "业绩")
               (macro     "宏观"))
           '((telegraph "7×24 电报")
             (limitup   "涨停·连板")
             (lhb       "龙虎榜")
             (margin    "两融资金")
             (capital   "大宗·增减")
             (calendar  "业绩日历")
             (macro     "宏观·汇率")))
         :bind :review-sub
         :on-change (lambda (nxt)
                      (egaf-set app :review-sub nxt)
                      (egaf-market-api-load-review app (symbol-name nxt)))
         :id 'mkt-review-tabs :item-width (if (< vw 680.0) nil 74.0))
        (egaf-hstack :gap 6.0 :row-gap 4.0 :wrap t :align 'center
          (when (eq sub 'telegraph)
            (egaf-market-ui--chip
             "只看重要" :id 'mkt-rev-only-imp :st st
             :active only-imp :filled-idle t :dot t
             :dot-color (egaf-style-get st :warning)
             :height 23.0 :pad-x 8.5 :radius 4.0 :font-size 10.5
             :on-click (lambda (_e) (egaf-update app :review-only-imp #'not))))
          (when (and (not (eq sub 'telegraph)) (stringp (plist-get data :date))
                     (not (string-empty-p (plist-get data :date))))
            (egaf-ui-badge (format "交易日 %s" (plist-get data :date))
                        :variant 'neutral :size 'xs :style st))
          (egaf-market-ui--chip
           (if loading "刷新中…" "刷新")
           :id 'mkt-rev-refresh :st st :filled-idle t
           :height 23.0 :pad-x 8.5 :radius 4.0 :font-size 10.5
           :on-click (lambda (_e)
                       (egaf-market-api-load-review app (symbol-name sub))))))
      ;; Body per Sub-View
      (pcase sub
        ('limitup
         (let* ((zt (or (plist-get data :zt_count) 0))
                (dt (or (plist-get data :dt_count) 0))
                (zb (or (plist-get data :zb_count) 0))
                (seal (or (plist-get data :seal_rate_pct) 0.0))
                (maxb (or (plist-get data :max_boards) 0))
                (ladder (plist-get data :ladder))
                (rows (plist-get data :rows)))
           (egaf-vstack :key 'rev-limitup :width 'fill :height 'fill :flex 1.0
             ;; 5-Card Short-Term Market Sentiment KPI Strip
             (egaf-grid
              :cols (cond ((< vw 520.0) '((:fr 1) (:fr 1)))
                          ((< vw 760.0) '((:fr 1) (:fr 1) (:fr 1)))
                          (t '((:fr 1) (:fr 1) (:fr 1) (:fr 1) (:fr 1))))
              :gap 8.0 :padding '(8 12) :width 'fill
              :bg (egaf-style-get st :bg-subtle)
              :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
              (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                           :bg (egaf-style-get st :surface)
                           :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "涨停家数" :size 10.0 :color (egaf-style-get st :text-muted))
                (egaf-text (format "%d 家" zt) :size 14.5 :font nfont :weight 'bold :color up-col))
              (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                           :bg (egaf-style-get st :surface)
                           :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "跌停家数" :size 10.0 :color (egaf-style-get st :text-muted))
                (egaf-text (format "%d 家" dt) :size 14.5 :font nfont :weight 'bold :color dn-col))
              (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                           :bg (egaf-style-get st :surface)
                           :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "炸板家数" :size 10.0 :color (egaf-style-get st :text-muted))
                (egaf-text (format "%d 家" zb) :size 14.5 :font nfont :weight 'bold
                           :color (egaf-style-get st :warning)))
              (when (>= vw 520.0)
                (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                             :bg (egaf-style-get st :surface)
                             :border (list 1.0 (egaf-style-get st :border))
                  (egaf-text "封板成功率" :size 10.0 :color (egaf-style-get st :text-muted))
                  (egaf-text (format "%.1f%%" seal) :size 14.5 :font nfont :weight 'bold
                             :color (if (>= seal 70.0) up-col (egaf-style-get st :text)))))
              (when (>= vw 760.0)
                (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                             :bg (egaf-style-get st :surface)
                             :border (list 1.0 (egaf-style-get st :border))
                  (egaf-text "最高连板高度" :size 10.0 :color (egaf-style-get st :text-muted))
                  (egaf-text (format "%d 连板" maxb) :size 14.5 :font nfont :weight 'bold
                             :color (egaf-style-get st :accent)))))
             ;; Consecutive Board Ladder Strip (`连板晋级天梯')
             (when ladder
               (egaf-vstack :width 'fill :padding '(6 12) :gap 5.0
                            :bg (egaf-style-get st :surface)
                            :border-bottom (list 1.0 (egaf-style-get st :border))
                 (cl-loop
                  for tier in (seq-take ladder 4)
                  collect
                  (let ((nb (or (plist-get tier :boards) 2))
                        (titems (plist-get tier :items)))
                    (egaf-hstack :width 'fill :gap 6.0 :row-gap 4.0 :wrap t :align 'center
                      (egaf-box :width 58.0 :height 20.0 :radius 3.0 :flex-shrink 0.0
                                :align 'center :justify 'center
                                :bg (egaf-color-alpha up-col 0.16)
                        (egaf-text (format "%d连板" nb) :size 10.5 :font nfont :weight 'bold
                                   :color up-col :ellipsis nil))
                      (mapcar
                       (lambda (st-it)
                         (let ((ssym (plist-get st-it :symbol))
                               (snm (or (plist-get st-it :name) ""))
                               (sthm (or (plist-get st-it :theme) "")))
                           (egaf-market-ui--chip
                            (if (string-empty-p sthm) snm (format "%s · %s" snm sthm))
                            :st st :filled-idle t :height 21.0 :pad-x 8.0 :font-size 10.0
                            :on-click (lambda (_e) (funcall jump-sym ssym)))))
                       (seq-take titems 8)))))))
             ;; Limit-Up Stock Pool Table
             (egaf-ui-data-table
              :key 'limitup-dt :id 'mkt-limitup-table :scroll-id 'mkt-limitup-scroll
              :flex 1.0 :row-height 30.0 :row-id :symbol :rows rows
              :empty-text (if loading "正在拉取涨停复盘与连板天梯数据…" "当前交易日暂无涨停池数据")
              :on-activate (lambda (row _id _idx) (funcall jump-sym (plist-get row :symbol)))
              :columns
              `((:key :code :title "代码" :width (:minmax 68.0 (:fr 0.78)) :mono t :hide-below 540)
                (:key :name :title "涨停标的" :width (:minmax 92.0 (:fr 1.15)) :weight bold)
                (:key :stat :sort-key boards :title "连板高度" :width (:minmax 76.0 (:fr 0.90)) :align center :weight bold
                 :color ,(lambda (_v _r _s) up-col))
                (:key :theme :title "所属题材/行业" :width (:minmax 92.0 (:fr 1.15)) :hide-below 600)
                (:key :last :title "涨停价" :width (:minmax 70.0 (:fr 0.84)) :align right :mono t
                 :format ,(lambda (v _r) (egaf-market-ui--fmt-price v))
                 :color ,(lambda (_v _r _s) up-col))
                (:key :change_pct :title "涨跌幅" :width (:minmax 72.0 (:fr 0.86)) :align right :mono t :weight bold
                 :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
                 :color ,(lambda (_v _r _s) up-col))
                (:key :first_seal :title "首封时间" :width (:minmax 76.0 (:fr 0.88)) :align right :mono t :hide-below 760)
                (:key :seal_yi :sort-key seal :title "封单(亿)" :width (:minmax 74.0 (:fr 0.88)) :align right :mono t :hide-below 680
                 :format ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—")))
                (:key :amount_yi :sort-key amt :title "成交(亿)" :width (:minmax 74.0 (:fr 0.88)) :align right :mono t :hide-below 860
                 :format ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—")))
                (:key :open_count :title "炸板" :width (:minmax 54.0 (:fr 0.65)) :align right :mono t :hide-below 960
                 :format "%d")
                (:key :turnover_pct :title "换手%" :width (:minmax 68.0 (:fr 0.80)) :align right :mono t :hide-below 820
                 :format ,(lambda (v _r) (if (numberp v) (format "%.2f%%" v) "—"))))))))
        ('lhb
         (let ((rows (plist-get data :rows)))
           (egaf-ui-data-table
            :key 'lhb-dt :id 'mkt-lhb-table :scroll-id 'mkt-lhb-scroll
            :flex 1.0 :row-height 31.0 :row-id :symbol :rows rows
            :empty-text (if loading "正在拉取龙虎榜机构与席位明细…" "当前交易日暂无龙虎榜数据")
            :on-activate (lambda (row _id _idx) (funcall jump-sym (plist-get row :symbol)))
            :columns
            `((:key :code :title "代码" :width (:minmax 68.0 (:fr 0.75)) :mono t :hide-below 540)
              (:key :name :title "上榜标的" :width (:minmax 92.0 (:fr 1.10)) :weight bold)
              (:key :last :title "收盘价" :width (:minmax 70.0 (:fr 0.82)) :align right :mono t :hide-below 640
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :change_pct :sort-key pct :title "涨跌幅" :width (:minmax 74.0 (:fr 0.86)) :align right :mono t :weight bold
               :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
               :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
              (:key :net_wan :sort-key net :title "龙虎净买" :width (:minmax 88.0 (:fr 1.02)) :align right :mono t :weight bold
               :format ,(lambda (v _r)
                          (if (numberp v) (egaf-market-ui--fmt-signed-compact (* v 1e4)) "—"))
               :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
              (:key :buy_wan :title "买入额" :width (:minmax 82.0 (:fr 0.94)) :align right :mono t :hide-below 860
               :format ,(lambda (v _r) (if (numberp v) (egaf-market-ui--fmt-compact (* v 1e4)) "—"))
               :color ,(lambda (_v _r _s) up-col))
              (:key :sell_wan :title "卖出额" :width (:minmax 82.0 (:fr 0.94)) :align right :mono t :hide-below 860
               :format ,(lambda (v _r) (if (numberp v) (egaf-market-ui--fmt-compact (* v 1e4)) "—"))
               :color ,(lambda (_v _r _s) dn-col))
              (:key :net_ratio_pct :title "净买占比" :width (:minmax 74.0 (:fr 0.85)) :align right :mono t :hide-below 980
               :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v)))
              (:key :reason :title "机构席位动向与上榜原因" :width (:minmax 160.0 (:fr 2.10)) :hide-below 600
               :color ,(lambda (_v r s)
                         (if (plist-get r :has_inst)
                             (egaf-style-get s :accent)
                           (egaf-style-get s :text-secondary))))))))
        ('margin
         (let* ((tot-yi (or (plist-get data :total_yi) 0.0))
                (rz-yi (or (plist-get data :rz_yi) 0.0))
                (rq-yi (or (plist-get data :rq_yi) 0.0))
                (net-yi (or (plist-get data :net_buy_yi) 0.0))
                (rows (plist-get data :rows)))
           (egaf-vstack :key 'rev-margin :width 'fill :height 'fill :flex 1.0
             (egaf-grid
              :cols (if (< vw 640.0) '((:fr 1) (:fr 1)) '((:fr 1) (:fr 1) (:fr 1) (:fr 1)))
              :gap 8.0 :padding '(8 12) :width 'fill
              :bg (egaf-style-get st :bg-subtle)
              :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
              (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                           :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "两市融资融券总余额" :size 10.0 :color (egaf-style-get st :text-muted))
                (egaf-text (format "%.2f 万亿" (/ tot-yi 1e4)) :size 14.5 :font nfont :weight 'bold
                           :color (egaf-style-get st :text)))
              (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                           :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "当日融资净买入" :size 10.0 :color (egaf-style-get st :text-muted))
                (egaf-text (format "%+.2f 亿" net-yi) :size 14.5 :font nfont :weight 'bold
                           :color (egaf-market-ui--delta-color app st net-yi)))
              (when (>= vw 640.0)
                (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                             :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                  (egaf-text "融资余额 (做多杠杆)" :size 10.0 :color (egaf-style-get st :text-muted))
                  (egaf-text (format "%.1f 亿" rz-yi) :size 14.5 :font nfont :weight 'bold :color up-col)))
              (when (>= vw 640.0)
                (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                             :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                  (egaf-text "融券余额 (做空余额)" :size 10.0 :color (egaf-style-get st :text-muted))
                  (egaf-text (format "%.2f 亿" rq-yi) :size 14.5 :font nfont :weight 'bold :color dn-col))))
             (when rows
               (egaf-box :width 'fill :padding '(8 12 4 12)
                 (egaf-market-f9-bar-chart
                  :key 'margin-net-chart :title "近 30 交易日两市融资净买入趋势 (亿元)"
                  :items (seq-take rows 30) :val-key :net_buy_yi :signed-p t
                  :bar-color up-col :up-color up-col :down-color dn-col :height 142.0)))
             (egaf-ui-data-table
              :key 'margin-dt :id 'mkt-margin-table :scroll-id 'mkt-margin-scroll
              :flex 1.0 :row-height 29.0 :row-id :date :rows rows
              :empty-text (if loading "正在拉取两市融资融券余额序列…" "暂无两融统计数据")
              :columns
              `((:key :date :title "交易日期" :width (:minmax 96.0 (:fr 1.10)) :mono t)
                (:key :total_yi :title "两融余额(亿)" :width (:minmax 94.0 (:fr 1.10)) :align right :mono t :weight bold
                 :format ,(lambda (v _r) (if (numberp v) (format "%.1f" v) "—")))
                (:key :rz_yi :title "融资余额(亿)" :width (:minmax 94.0 (:fr 1.10)) :align right :mono t :hide-below 560
                 :format ,(lambda (v _r) (if (numberp v) (format "%.1f" v) "—")))
                (:key :rq_yi :title "融券余额(亿)" :width (:minmax 84.0 (:fr 0.95)) :align right :mono t :hide-below 680
                 :format ,(lambda (v _r) (if (numberp v) (format "%.2f" v) "—")))
                (:key :net_buy_yi :title "融资净买入(亿)" :width (:minmax 94.0 (:fr 1.10)) :align right :mono t :weight bold
                 :format ,(lambda (v _r) (if (numberp v) (format "%+.2f" v) "—"))
                 :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v))))))))
        ('capital
         (let ((brows (plist-get data :block_rows))
               (hrows (plist-get data :holder_rows)))
           (egaf-ui-split-pane
            (egaf-vstack :width 'fill :height 'fill :flex 1.0
              (egaf-hstack :width 'fill :height 26.0 :padding '(0 10) :align 'center :justify 'between
                           :bg (egaf-style-get st :bg-subtle)
                           :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                (egaf-text "机构与营业部大宗交易折溢价明细" :size 11.0 :weight 'bold
                           :color (egaf-style-get st :text))
                (egaf-text "回车看K线" :size 9.5 :color (egaf-style-get st :text-muted)))
              (egaf-ui-data-table
               :key 'block-dt :id 'mkt-block-table :scroll-id 'mkt-block-scroll
               :flex 1.0 :row-height 30.0 :row-id :id :rows brows
               :empty-text (if loading "正在拉取大宗交易明细…" "暂无大宗交易数据")
               :on-activate (lambda (row _id _idx) (funcall jump-sym (plist-get row :symbol)))
               :columns
               `((:key :name :title "标的" :width (:minmax 84.0 (:fr 1.05)) :weight bold)
                 (:key :deal_price :title "成交价" :width (:minmax 68.0 (:fr 0.82)) :align right :mono t
                  :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
                 (:key :premium_pct :sort-key prem :title "折溢价%" :width (:minmax 72.0 (:fr 0.86)) :align right :mono t :weight bold
                  :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
                  :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
                 (:key :amt_wan :sort-key amt :title "成交额" :width (:minmax 78.0 (:fr 0.92)) :align right :mono t :hide-below 520
                  :format ,(lambda (v _r) (if (numberp v) (egaf-market-ui--fmt-compact (* v 1e4)) "—")))
                 (:key :buyer :title "买方席位" :width (:minmax 112.0 (:fr 1.35)) :hide-below 1020))))
            (egaf-vstack :width 'fill :height 'fill :flex 1.0
              (egaf-hstack :width 'fill :height 26.0 :padding '(0 10) :align 'center :justify 'between
                           :bg (egaf-style-get st :bg-subtle)
                           :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                (egaf-text "重要股东与高管增减持最新披露" :size 11.0 :weight 'bold
                           :color (egaf-style-get st :text))
                (egaf-text "产业资本动向" :size 9.5 :color (egaf-style-get st :text-muted)))
              (egaf-ui-data-table
               :key 'holder-dt :id 'mkt-holder-table :scroll-id 'mkt-holder-scroll
               :flex 1.0 :row-height 30.0 :row-id :id :rows hrows
               :empty-text (if loading "正在拉取重要股东增减持公告…" "暂无股东变动记录")
               :on-activate (lambda (row _id _idx) (funcall jump-sym (plist-get row :symbol)))
               :columns
               `((:key :date :title "公告日" :width (:minmax 84.0 (:fr 0.95)) :mono t :hide-below 1040)
                 (:key :name :title "标的" :width (:minmax 84.0 (:fr 1.0)) :weight bold)
                 (:key :direction :title "方向" :width (:minmax 58.0 (:fr 0.68)) :align center :weight bold
                  :color ,(lambda (v _r s)
                            (cond ((string-match-p "增" (or v "")) up-col)
                                  ((string-match-p "减" (or v "")) dn-col)
                                  (t (egaf-style-get s :text)))))
                 (:key :change_shares :title "变动股数" :width (:minmax 84.0 (:fr 0.98)) :align right :mono t)
                 (:key :holder :title "变动股东名称" :width (:minmax 120.0 (:fr 1.45)) :hide-below 560))))
            :key 'capital-split :id 'mkt-capital-split
            :ratio 0.50
            :orientation (if (< vw 980.0) 'vertical 'horizontal))))
        ('calendar
         (let ((rows (plist-get data :rows)))
           (egaf-ui-data-table
            :key 'cal-dt :id 'mkt-calendar-table :scroll-id 'mkt-calendar-scroll
            :flex 1.0 :row-height 31.0 :row-id :symbol :rows rows
            :empty-text (if loading "正在拉取最新财报业绩预告日历…" "暂无最新业绩预告")
            :on-activate (lambda (row _id _idx) (funcall jump-sym (plist-get row :symbol)))
            :columns
            `((:key :notice_date :title "披露日期" :width (:minmax 88.0 (:fr 0.92)) :mono t :hide-below 580)
              (:key :code :title "代码" :width (:minmax 68.0 (:fr 0.74)) :mono t :hide-below 680)
              (:key :name :title "公司简称" :width (:minmax 90.0 (:fr 1.05)) :weight bold)
              (:key :predict_type :title "预告类型" :width (:minmax 70.0 (:fr 0.78)) :align center :weight bold
               :color ,(lambda (v _r s)
                         (cond ((string-match-p "预增\\|扭亏\\|略增\\|续盈" (or v "")) up-col)
                               ((string-match-p "预减\\|首亏\\|略减\\|续亏" (or v "")) dn-col)
                               (t (egaf-style-get s :text)))))
              (:key :yoy_range :sort-key yoy_pct :title "净利同比变动" :width (:minmax 112.0 (:fr 1.25)) :align right :mono t :weight bold
               :color ,(lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :yoy_pct))))
              (:key :profit_range_yi :title "预计净利区间" :width (:minmax 104.0 (:fr 1.15)) :align right :mono t :hide-below 760)
              (:key :summary :title "业绩变动核心原因与经营催化" :width (:minmax 180.0 (:fr 2.40)) :hide-below 640)))))
        ('macro
         (let* ((cn10 (plist-get data :cn10y))
                (cn2 (plist-get data :cn2y))
                (cn30 (plist-get data :cn30y))
                (us10 (plist-get data :us10y))
                (us2 (plist-get data :us2y))
                (sbp (plist-get data :spread_bp))
                (nturn (or (plist-get data :north_turnover_yi) 0.0))
                (snet (or (plist-get data :south_net_yi) 0.0))
                (sturn (or (plist-get data :south_turnover_yi) 0.0))
                (yser (plist-get data :yield_series))
                (assets (plist-get data :assets)))
           (egaf-vstack :key 'rev-macro :width 'fill :height 'fill :flex 1.0
             (egaf-grid
              :cols (if (< vw 680.0) '((:fr 1) (:fr 1)) '((:fr 1) (:fr 1) (:fr 1) (:fr 1)))
              :gap 8.0 :padding '(8 12) :width 'fill
              :bg (egaf-style-get st :bg-subtle)
              :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
              (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                           :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "中国 10Y 国债收益率" :size 10.0 :color (egaf-style-get st :text-muted))
                (egaf-text (if (numberp cn10) (format "%.4f%%" cn10) "—")
                           :size 14.5 :font nfont :weight 'bold :color (egaf-style-get st :accent))
                (egaf-text (format "2Y %s  ·  30Y %s"
                                   (if (numberp cn2) (format "%.3f%%" cn2) "—")
                                   (if (numberp cn30) (format "%.3f%%" cn30) "—"))
                           :size 9.5 :font nfont :color (egaf-style-get st :text-muted)))
              (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                           :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                (egaf-text "美债 10Y 收益率 & 中美利差" :size 10.0 :color (egaf-style-get st :text-muted))
                (egaf-text (if (numberp us10) (format "%.2f%%" us10) "—")
                           :size 14.5 :font nfont :weight 'bold
                           :color (egaf-color-legible "#f59e0b" (egaf-style-get st :bg) 3.6))
                (egaf-text (format "美2Y %s  ·  利差 %s"
                                   (if (numberp us2) (format "%.2f%%" us2) "—")
                                   (if (numberp sbp) (format "%+d bp" sbp) "—"))
                           :size 9.5 :font nfont :color (egaf-style-get st :text-muted)))
              (when (>= vw 680.0)
                (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                             :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                  (egaf-text "南向港股通当日净买入" :size 10.0 :color (egaf-style-get st :text-muted))
                  (egaf-text (format "%+.2f 亿" snet) :size 14.5 :font nfont :weight 'bold
                             :color (egaf-market-ui--delta-color app st snet))
                  (egaf-text (format "港股通总成交 %.1f 亿" sturn)
                             :size 9.5 :font nfont :color (egaf-style-get st :text-muted))))
              (when (>= vw 680.0)
                (egaf-vstack :padding '(6 10) :gap 2.0 :radius 4.0
                             :bg (egaf-style-get st :surface) :border (list 1.0 (egaf-style-get st :border))
                  (egaf-text "北向沪深股通当日成交额" :size 10.0 :color (egaf-style-get st :text-muted))
                  (egaf-text (format "%.1f 亿" nturn) :size 14.5 :font nfont :weight 'bold
                             :color (egaf-style-get st :text))
                  (egaf-text "沪股通 + 深股通双向合计"
                             :size 9.5 :color (egaf-style-get st :text-muted)))))
             (when yser
               (egaf-box :width 'fill :padding '(8 12 4 12)
                 (egaf-market-macro-yield-chart :key 'rev-macro-yield :series yser)))
             (egaf-ui-data-table
              :key 'macro-dt :id 'mkt-macro-table :scroll-id 'mkt-macro-scroll
              :flex 1.0 :row-height 30.0 :row-id :code :rows assets
              :empty-text (if loading "正在同步全球汇率、大宗商品与外盘基准指数…" "暂无宏观行情数据")
              :on-activate (lambda (row _id _idx) (funcall jump-sym (plist-get row :symbol)))
              :columns
              `((:key :category :title "资产类别" :width (:minmax 84.0 (:fr 0.90)) :hide-below 580
                 :color ,(lambda (_v _r s) (egaf-style-get s :text-muted)))
                (:key :name :title "全球宏观汇率 / 大宗 / 指数" :width (:minmax 112.0 (:fr 1.35)) :weight bold)
                (:key :code :title "代码" :width (:minmax 68.0 (:fr 0.78)) :mono t :hide-below 660)
                (:key :last :title "最新报价" :width (:minmax 84.0 (:fr 0.96)) :align right :mono t :weight bold
                 :format ,(lambda (v _r) (egaf-market-ui--fmt-price v))
                 :color ,(lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :change_pct))))
                (:key :change :title "涨跌额" :width (:minmax 76.0 (:fr 0.86)) :align right :mono t :hide-below 760
                 :format ,(lambda (v _r) (if (numberp v) (format "%+.3f" v) "—"))
                 :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
                (:key :change_pct :sort-key pct :title "涨跌幅" :width (:minmax 76.0 (:fr 0.88)) :align right :mono t :weight bold
                 :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
                 :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
                (:key :high :title "日内最高" :width (:minmax 82.0 (:fr 0.92)) :align right :mono t :hide-below 900
                 :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
                (:key :low :title "日内最低" :width (:minmax 82.0 (:fr 0.92)) :align right :mono t :hide-below 900
                 :format ,(lambda (v _r) (egaf-market-ui--fmt-price v))))))))
        (_ ;; `telegraph': 7x24 Global Financial Dispatches
         (let* ((all-items (plist-get data :items))
                (items (if only-imp
                           (cl-remove-if-not (lambda (it) (plist-get it :important)) all-items)
                         all-items)))
           (egaf-scroll :key 'mkt-telegraph-scroll :id 'mkt-telegraph-scroll
                        :scroll-id 'mkt-telegraph-scroll
                        :width 'fill :flex 1.0 :padding '(10 14)
             (if (null items)
                 (egaf-box :width 'fill :height 220.0 :align 'center :justify 'center
                   (egaf-text (if loading "正在同步 7×24 全球财经电报…" "当前筛选条件下暂无快讯")
                              :size 12.0 :color (egaf-style-get st :text-muted)))
               (egaf-vstack :width 'fill :gap 8.0
                 (cl-loop
                  for it in items
                  for idx from 0
                  collect
                  (let* ((tm (or (plist-get it :time) ""))
                         (tit (or (plist-get it :title) ""))
                         (bdy (or (plist-get it :body) ""))
                         (imp (plist-get it :important))
                         (src (or (plist-get it :source) "7×24快讯"))
                         (rsyms (or (plist-get it :related_symbols)
                                    (and (stringp (plist-get it :symbol))
                                         (not (string-empty-p (plist-get it :symbol)))
                                         (list (plist-get it :symbol))))))
                    (egaf-vstack :key (format "tele-%d" idx)
                                 :width 'fill :padding '(9 12) :gap 5.0 :radius 4.0
                                 :bg (egaf-style-get st :surface)
                                 :border (list 1.0 (if imp
                                                       (egaf-color-alpha up-col 0.42)
                                                     (egaf-style-get st :border)))
                      (egaf-hstack :width 'fill :gap 8.0 :wrap t :align 'center
                        (egaf-box :padding '(1 6) :radius 3.0
                                  :bg (if imp (egaf-color-alpha up-col 0.16)
                                        (egaf-style-get st :surface-2))
                          (egaf-text tm :size 10.0 :font nfont :weight 'bold
                                     :color (if imp up-col (egaf-style-get st :text-secondary))
                                     :ellipsis nil))
                        (egaf-text src :size 10.0 :color (egaf-style-get st :text-muted))
                        (when (not (string-empty-p tit))
                          (egaf-text tit :size 12.0 :weight 'bold
                                     :color (if imp up-col (egaf-style-get st :text))
                                     :wrap t))
                        (egaf-spacer)
                        (when rsyms
                          (egaf-hstack :gap 4.0 :wrap t :align 'center
                            (mapcar
                             (lambda (rs)
                               (egaf-market-ui--chip
                                (format "↗ %s" (egaf-market-ui--short-code rs))
                                :st st :filled-idle t :height 19.0 :pad-x 6.5 :font-size 9.5 :font nfont
                                :on-click (lambda (_e) (funcall jump-sym rs))))
                             rsyms))))
                      (when (and (not (string-empty-p bdy)) (not (equal bdy tit)))
                        (egaf-text bdy :size 11.5 :max-lines 4 :wrap t
                                   :color (egaf-style-get st :text-secondary)))))))))))))))

;;;; Workspace 6 (`paper'): Isolated Paper Trading, Plans & Portfolio Ledger

(defun egaf-market-ui--render-order-ticket (app st &optional in-drawer)
  "Render Buy/Sell order & conditional plan ticket inside isolated `模拟盘'."
  (let* ((sym (or (egaf-get app :ticket-symbol) (egaf-get app :selected-symbol) "sh601899"))
         (nfont (egaf-market-ui--num-font st))
         (kl (egaf-get app :kline))
         (q (and (equal sym (plist-get kl :symbol)) (plist-get kl :quote)))
         (side (egaf-get app :ticket-side 'long))
         (kind (egaf-get app :ticket-kind 'paper))
         (px-str (or (egaf-get app :ticket-price) ""))
         (qty-str (or (egaf-get app :ticket-qty) "100"))
         (stop-str (or (egaf-get app :ticket-stop) ""))
         (tgt-str (or (egaf-get app :ticket-target) ""))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (side-col (if (eq side 'short) dn-col up-col))
         (last-px (or (plist-get q :last) 0.0))
         (bid-px (or (plist-get q :bid) last-px))
         (ask-px (or (plist-get q :ask) last-px))
         (eff-px (let ((n (string-to-number px-str)))
                   (if (> n 0) n last-px)))
         (qty-n (max 0.0 (string-to-number qty-str)))
         (stop-n (string-to-number stop-str))
         (tgt-n (string-to-number tgt-str))
         (notional (* eff-px qty-n))
         (risk-amt (when (and (> stop-n 0) (> eff-px 0) (> qty-n 0))
                     (* (- stop-n eff-px) qty-n (if (eq side 'short) -1.0 1.0))))
         (reward-amt (when (and (> tgt-n 0) (> eff-px 0) (> qty-n 0))
                       (* (- tgt-n eff-px) qty-n (if (eq side 'short) -1.0 1.0))))
         (rr-ratio (when (and risk-amt (< risk-amt -0.01) reward-amt (> reward-amt 0))
                     (/ reward-amt (abs risk-amt)))))
    (egaf-scroll
     :key (if in-drawer 'ticket-drawer-scroll 'ticket-dock-scroll)
     :scroll-id (if in-drawer 'mkt-ticket-dscroll 'mkt-ticket-scroll)
     :width (if in-drawer 'fill 268.0) :height 'fill
     :bg (egaf-style-get st :surface)
     :border-right (unless in-drawer (list 1.0 (egaf-style-get st :border)))
     (egaf-vstack :width 'fill :padding '(10 12) :gap 8.0
       (egaf-hstack :width 'fill :justify 'between :align 'center
         (egaf-hstack :gap 6.0 :align 'center
           (egaf-text (egaf-market-ui--short-code sym)
                      :size 12.0 :weight 'bold :font nfont :color (egaf-style-get st :text))
           (egaf-text (or (plist-get q :name) "")
                      :size 11.5 :color (egaf-style-get st :text-secondary) :ellipsis t))
         (egaf-ui-button "通道" :id 'mkt-btn-broker :variant 'ghost :size 'xs
                      :on-click (lambda (_e)
                                  (when (fboundp 'egaf-market-configure-broker)
                                    (call-interactively #'egaf-market-configure-broker)))))
       (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 4.0 :width 'fill
         (egaf-box :id 'mkt-side-long :height 28.0 :radius 3.0 :cursor 'hand
                   :align 'center :justify 'center
                   :bg (if (eq side 'long) up-col (egaf-style-get st :surface-2))
                   :border (list 1.0 (if (eq side 'long) up-col (egaf-style-get st :border)))
                   :on-click (lambda (_e) (egaf-set app :ticket-side 'long))
           (egaf-text "买入 / 做多" :size 11.5 :weight 'bold
                      :color (if (eq side 'long) "#ffffff" (egaf-style-get st :text-secondary))))
         (egaf-box :id 'mkt-side-short :height 28.0 :radius 3.0 :cursor 'hand
                   :align 'center :justify 'center
                   :bg (if (eq side 'short) dn-col (egaf-style-get st :surface-2))
                   :border (list 1.0 (if (eq side 'short) dn-col (egaf-style-get st :border)))
                   :on-click (lambda (_e) (egaf-set app :ticket-side 'short))
           (egaf-text "卖出 / 做空" :size 11.5 :weight 'bold
                      :color (if (eq side 'short) "#ffffff" (egaf-style-get st :text-secondary)))))
       (egaf-ui-segmented '((paper "模拟单") (plan "计划单") (longport "长桥"))
                       :bind :ticket-kind :id 'mkt-ticket-kind :item-width 74.0)
       (when (> last-px 0)
         (egaf-grid :cols '((:fr 1) (:fr 1) (:fr 1)) :gap 4.0 :width 'fill
           (egaf-box :height 23.0 :radius 3.0 :cursor 'hand :align 'center :justify 'center
                     :bg (egaf-style-get st :bg-subtle)
                     :on-click (lambda (_e) (egaf-set app :ticket-price (egaf-market-ui--fmt-price bid-px)))
             (egaf-text (format "买 %s" (egaf-market-ui--fmt-price bid-px)) :size 10.0 :font nfont :color up-col))
           (egaf-box :height 23.0 :radius 3.0 :cursor 'hand :align 'center :justify 'center
                     :bg (egaf-style-get st :bg-subtle)
                     :on-click (lambda (_e) (egaf-set app :ticket-price (egaf-market-ui--fmt-price last-px)))
             (egaf-text (format "现 %s" (egaf-market-ui--fmt-price last-px)) :size 10.0 :font nfont :color (egaf-style-get st :text)))
           (egaf-box :height 23.0 :radius 3.0 :cursor 'hand :align 'center :justify 'center
                     :bg (egaf-style-get st :bg-subtle)
                     :on-click (lambda (_e) (egaf-set app :ticket-price (egaf-market-ui--fmt-price ask-px)))
             (egaf-text (format "卖 %s" (egaf-market-ui--fmt-price ask-px)) :size 10.0 :font nfont :color dn-col))))
       (egaf-ui-input :label (if (eq kind 'plan) "触发价 Trigger" "委托价 Price (空=市价)")
                   :bind :ticket-price :id 'mkt-in-price :placeholder "市价最新")
       (egaf-ui-input :label "数量 Quantity" :bind :ticket-qty :id 'mkt-in-qty :placeholder "100")
       (egaf-grid :cols '((:fr 1) (:fr 1)) :gap 6.0 :width 'fill
         (egaf-ui-input :label "止损 Stop" :bind :ticket-stop :id 'mkt-in-stop :placeholder "选填")
         (egaf-ui-input :label "目标 Target" :bind :ticket-target :id 'mkt-in-target :placeholder "选填"))
       (egaf-ui-input :label "交易逻辑 Thesis" :bind :ticket-reason :id 'mkt-in-reason
                   :placeholder "突破 / 均线回踩 / 对冲")
       (egaf-vstack :width 'fill :padding '(7 9) :gap 4.0 :radius 3.0
                    :bg (egaf-style-get st :bg-subtle)
                    :border (list 1.0 (egaf-style-get st :border-subtle))
         (egaf-hstack :width 'fill :justify 'between
           (egaf-text "预估金额" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (if (> notional 0) (format "%.2f" notional) "—")
                      :size 11.0 :font nfont :weight 'medium :color (egaf-style-get st :text)))
         (egaf-hstack :width 'fill :justify 'between
           (egaf-text "止损风险" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (if risk-amt (format "%+.2f" risk-amt) "未设止损")
                      :size 11.0 :font nfont
                      :color (if (and risk-amt (< risk-amt 0))
                                 (egaf-style-get st :warning)
                               (egaf-style-get st :text-muted))))
         (egaf-hstack :width 'fill :justify 'between
           (egaf-text "盈亏比 R:R" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (if rr-ratio (format "1 : %.2f R" rr-ratio) "—")
                      :size 11.0 :font nfont :weight 'bold
                      :color (if (and rr-ratio (>= rr-ratio 2.0))
                                 (egaf-style-get st :accent)
                               (egaf-style-get st :text-secondary)))))
       (egaf-box :id 'mkt-btn-submit-order :width 'fill :height 32.0 :radius 3.0
                 :cursor 'hand :align 'center :justify 'center :bg side-col
                 :on-click (lambda (_e) (egaf-market-ui-submit-order app))
         (egaf-text (format "%s %s"
                            (cond ((eq kind 'plan) "提交计划单")
                                  ((eq side 'short) "卖出下单")
                                  (t "买入下单"))
                            (egaf-market-ui--short-code sym))
                    :size 12.0 :weight 'bold :color "#ffffff"))))))

(defun egaf-market-ui--render-real-holdings-body (app st vw)
  "Render isolated Real Broker Holdings Ledger (`real_holdings.json') on APP."
  (let* ((rh (egaf-get app :real-holdings))
         (nfont (egaf-market-ui--num-font st))
         (tot-val (or (plist-get rh :total_value_cny) 0.0))
         (tot-cost (or (plist-get rh :total_cost_cny) 0.0))
         (day-pnl (or (plist-get rh :today_pnl_cny) 0.0))
         (day-pct (or (plist-get rh :today_pct) 0.0))
         (tot-pnl (or (plist-get rh :total_pnl_cny) 0.0))
         (tot-pct (or (plist-get rh :total_return_pct) 0.0))
         (top-wt (or (plist-get rh :top_weight_pct) 0.0))
         (items (plist-get rh :items))
         (inds (plist-get rh :industries))
         (bar-cols (list (egaf-style-get st :accent)
                         (egaf-color-legible "#f59e0b" (egaf-style-get st :bg) 3.6)
                         (egaf-color-legible "#10b981" (egaf-style-get st :bg) 3.6))))
    (egaf-vstack :key 'real-holdings-body :width 'fill :height 'fill :flex 1.0
      ;; 1. 4 Real Portfolio CNY-Converted Summary KPIs
      (egaf-grid
       :cols (if (< vw 640.0) '((:fr 1) (:fr 1)) '((:fr 1) (:fr 1) (:fr 1) (:fr 1)))
       :width 'fill :bg (egaf-style-get st :surface)
       :border-bottom (list 1.0 (egaf-style-get st :border))
       (egaf-vstack :padding '(10 14) :gap 3.0
                    :border-right (list 1.0 (egaf-style-get st :border-subtle))
         (egaf-text "实盘持仓总市值 (折合¥)" :size 10.5 :color (egaf-style-get st :text-muted))
         (egaf-text (format "¥%.2f" tot-val) :size 15.5 :font nfont :weight 'bold
                    :color (egaf-style-get st :text))
         (egaf-text (format "总投入成本 ¥%.2f" tot-cost)
                    :size 10.0 :font nfont :color (egaf-style-get st :text-muted)))
       (egaf-vstack :padding '(10 14) :gap 3.0
                    :border-right (when (>= vw 640.0) (list 1.0 (egaf-style-get st :border-subtle)))
         (egaf-text "今日持仓盈亏 (实时估测)" :size 10.5 :color (egaf-style-get st :text-muted))
         (egaf-text (format "%+.2f" day-pnl) :size 15.5 :font nfont :weight 'bold
                    :color (egaf-market-ui--delta-color app st day-pnl))
         (egaf-text (format "今日组合涨跌 %s" (egaf-market-ui--fmt-pct day-pct))
                    :size 10.0 :font nfont :color (egaf-market-ui--delta-color app st day-pct)))
       (when (>= vw 640.0)
         (egaf-vstack :padding '(10 14) :gap 3.0
                      :border-right (list 1.0 (egaf-style-get st :border-subtle))
           (egaf-text "累计浮动盈亏 & 总收益率" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (format "%+.2f" tot-pnl) :size 15.5 :font nfont :weight 'bold
                      :color (egaf-market-ui--delta-color app st tot-pnl))
           (egaf-text (format "累计收益率 %s" (egaf-market-ui--fmt-pct tot-pct))
                      :size 10.0 :font nfont :color (egaf-market-ui--delta-color app st tot-pct))))
       (when (>= vw 640.0)
         (egaf-vstack :padding '(10 14) :gap 3.0
           (egaf-text "持仓分散度与汇率基准" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (format "%d 只标的 · 首仓 %.1f%%" (length items) top-wt)
                      :size 14.5 :font nfont :weight 'bold :color (egaf-style-get st :text))
           (egaf-text (format "USD %.2f · HKD %.3f"
                              (or (plist-get rh :fx_usdcny) 7.18)
                              (or (plist-get rh :fx_hkdcny) 0.92))
                      :size 10.0 :font nfont :color (egaf-style-get st :text-muted)))))

      ;; 2. Visual Allocation Bar & Action Strip
      (egaf-hstack :width 'fill :min-height 36.0 :padding '(5 12)
                   :gap 10.0 :row-gap 5.0 :wrap t :align 'center :justify 'between
                   :bg (egaf-style-get st :bg-subtle)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (if inds
            (egaf-hstack :flex 1.0 :min-width 180.0 :gap 10.0 :wrap t :align 'center
              (egaf-hstack :width (if (< vw 640.0) 110.0 180.0) :height 7.0 :radius 3.0
                           :overflow 'hidden :bg (egaf-style-get st :track)
                (cl-loop for b in inds for bi from 0 collect
                         (egaf-box :flex (max 0.02 (or (plist-get b :weight_pct) 1.0))
                                   :height 'fill :bg (nth (mod bi 3) bar-cols))))
              (cl-loop for b in inds for bi from 0 collect
                       (egaf-text (format "■ %s %.1f%%"
                                          (or (plist-get b :name) "")
                                          (or (plist-get b :weight_pct) 0.0))
                                  :size 10.5 :font nfont :color (nth (mod bi 3) bar-cols))))
          (egaf-text "尚未录入真实券商持仓 · 与右侧模拟撮合练手盘完全隔离存储"
                     :size 11.0 :color (egaf-style-get st :text-muted)))
        (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
          (egaf-ui-button "+ 录入实盘持仓" :id 'mkt-btn-add-real-holding
                       :variant 'primary :size 'xs
                       :on-click (lambda (_e) (egaf-market-ui-open-real-holding-editor app)))))

      ;; 3. Real Holdings Data Table (supports click-to-chart, edit modal & C-x C-q batch paste!)
      (egaf-ui-data-table
       :key 'real-hold-dt :id 'mkt-real-holdings-table :scroll-id 'mkt-real-holdings-scroll
       :flex 1.0 :row-height 33.0 :row-id :symbol
       :dom-collection 'real-holdings
       :dom-title "Real Broker Holdings (C-x C-q edit or add: CODE QTY COST NOTE)"
       :dom-editable t
       :dom-format-row #'egaf-market-dom-format-real-holding
       :on-dom-commit (lambda (diff rollback)
                        (egaf-market-dom-commit-real-holdings app diff rollback))
       :rows items
       :empty-text "点击右上角「+ 录入实盘持仓」记录你在真实券商的持仓股数与成本均价，实时跟踪每日盈亏贡献"
       :on-activate (lambda (row _id _idx)
                      (egaf-set app :tab 'terminal)
                      (egaf-market-api-select-symbol app (plist-get row :symbol)))
       :on-context-menu
       (lambda (ev row _id _idx)
         (let ((sym (plist-get row :symbol))
               (nm (or (plist-get row :name) "")))
           (egaf-ui-popup-menu
            app ev
            `((,(format "修改 %s 持仓数量与成本均价…" nm)
               ,(lambda (_e) (egaf-market-ui-open-real-holding-editor app row)))
              (,(format "查看 %s 实时 K 线与筹码峰" nm)
               ,(lambda (_e)
                  (egaf-set app :tab 'terminal)
                  (egaf-market-api-select-symbol app sym)))
              (,(format "查看 %s F9 深度基本面" nm)
               ,(lambda (_e)
                  (egaf-market-api-select-symbol app sym)
                  (egaf-market-ui-switch-tab app 'f9)))
              separator
              (,(format "从实盘记账本移除 %s" nm)
               ,(lambda (_e) (egaf-market-api-real-holding-delete app sym))
               :icon close :danger t)))))
       :columns
       `((:key :name :title "持仓标的" :width (:minmax 96.0 (:fr 1.18)) :weight bold)
         (:key :market :title "市场" :width (:minmax 54.0 (:fr 0.62)) :align center :mono t :hide-below 760)
         (:key :qty :title "持仓股数" :width (:minmax 72.0 (:fr 0.86)) :align right :mono t :hide-below 540 :format "%g")
         (:key :cost :title "成本均价" :width (:minmax 76.0 (:fr 0.90)) :align right :mono t :hide-below 600
          :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
         (:key :last :title "实时现价" :width (:minmax 76.0 (:fr 0.90)) :align right :mono t :weight bold
          :format ,(lambda (v _r) (egaf-market-ui--fmt-price v))
          :color ,(lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :change_pct))))
         (:key :change_pct :sort-key chg :title "今日涨跌" :width (:minmax 74.0 (:fr 0.88)) :align right :mono t :hide-below 460
          :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
         (:key :today_pnl_cny :sort-key dpnl :title "今日盈亏(¥)" :width (:minmax 88.0 (:fr 1.02)) :align right :mono t :weight bold :hide-below 680
          :format "%+.2f"
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
         (:key :value_cny :sort-key val :title "市值(折合¥)" :width (:minmax 92.0 (:fr 1.06)) :align right :mono t :hide-below 840
          :format "%.2f")
         (:key :pnl_cny :sort-key tpnl :title "累计盈亏(¥)" :width (:minmax 90.0 (:fr 1.04)) :align right :mono t :weight bold
          :format "%+.2f"
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
         (:key :pnl_pct :sort-key tpct :title "收益率%" :width (:minmax 74.0 (:fr 0.88)) :align right :mono t :weight bold
          :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
          :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
         (:key :weight_pct :sort-key wt :title "仓位%" :width (:minmax 64.0 (:fr 0.76)) :align right :mono t :hide-below 960
          :format ,(lambda (v _r) (if (numberp v) (format "%.1f%%" v) "—")))
         (:key :note :title "备注 / 操作" :width (:minmax 104.0 (:fr 1.22)) :hide-below 1080
          :render
          ,(lambda (v r _sel s)
             (egaf-hstack :width 'fill :height 'fill :padding '(0 6) :justify 'between :align 'center
               (egaf-text (if (string-empty-p (or v "")) "—" v)
                          :size 10.5 :color (egaf-style-get s :text-muted) :ellipsis t)
               (egaf-market-ui--chip
                "改" :st st :filled-idle t :height 19.0 :pad-x 6.0 :font-size 9.5
                :on-click (lambda (ev)
                            (egaf-stop-propagation ev)
                            (egaf-market-ui-open-real-holding-editor app r)))))))))))

(defun egaf-market-ui--render-paper-tab (app st vw)
  "Render Workspace 7 separating `实盘持仓记账' from isolated `模拟撮合练手盘'."
  (let* ((pmode (egaf-get app :paper-mode 'real))
         (pf (egaf-get app :portfolio))
         (nfont (egaf-market-ui--num-font st))
         (sub (egaf-get app :account-sub 'positions))
         (eq-val (or (plist-get pf :equity) 1000000.0))
         (upnl (or (plist-get pf :unrealized_pnl) 0.0))
         (rpnl (or (plist-get pf :realized_pnl) 0.0))
         (srisk (or (plist-get pf :stop_risk) 0.0))
         (winr (plist-get pf :win_rate))
         (positions (plist-get pf :positions))
         (plans (plist-get pf :plans))
         (trades (plist-get pf :trades))
         (inline-ticket-p (>= vw 920.0))
         (ledger-w (if inline-ticket-p (- vw 268.0) vw)))
    (egaf-vstack :key 'paper-root :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :bg)
      ;; Clean Top Mode Switcher Isolating Real Broker Portfolio vs Simulated Paper Desk
      (egaf-hstack :width 'fill :min-height 34.0 :padding '(4 12)
                   :gap 10.0 :row-gap 4.0 :wrap t :align 'center :justify 'between
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-ui-segmented
         (if (< vw 540.0)
             '((real "实盘记账")
               (sim  "模拟撮合"))
           '((real "★ 实盘持仓记账 (真实券商组合)")
             (sim  "模拟撮合与计划练手盘")))
         :bind :paper-mode :id 'mkt-paper-mode-tabs
         :item-width (if (< vw 540.0) 88.0 198.0))
        (when (>= vw 680.0)
          (egaf-text (if (eq pmode 'real)
                         "仅作真实持仓市值、汇率折算与每日盈亏归因统计，绝不与模拟练手单混用"
                       "独立 100 万初始资金模拟撮合、止损盈亏比试算与条件计划账本")
                     :size 10.5 :color (egaf-style-get st :text-muted))))
      (if (eq pmode 'real)
          (egaf-market-ui--render-real-holdings-body app st vw)
        (egaf-hstack :key 'paper-view :width 'fill :height 'fill :flex 1.0
                     :bg (egaf-style-get st :bg)
      (when inline-ticket-p
        (egaf-market-ui--render-order-ticket app st nil))
      (egaf-vstack :width 'fill :height 'fill :flex 1.0
        (egaf-grid
         :cols (if (< ledger-w 620.0) '((:fr 1) (:fr 1)) '((:fr 1) (:fr 1) (:fr 1) (:fr 1)))
         :width 'fill :bg (egaf-style-get st :surface)
         :border-bottom (list 1.0 (egaf-style-get st :border))
         (egaf-vstack :padding '(10 14) :gap 3.0
                      :border-right (list 1.0 (egaf-style-get st :border-subtle))
           (egaf-text "模拟账户权益 Equity" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (format "%.2f" eq-val) :size 15.5 :font nfont :weight 'bold :color (egaf-style-get st :text))
           (egaf-text (format "可用现金 %.2f" (or (plist-get pf :cash) 0.0))
                      :size 10.0 :font nfont :color (egaf-style-get st :text-muted)))
         (egaf-vstack :padding '(10 14) :gap 3.0
                      :border-right (when (>= ledger-w 620.0) (list 1.0 (egaf-style-get st :border-subtle)))
           (egaf-text "持仓浮动盈亏" :size 10.5 :color (egaf-style-get st :text-muted))
           (egaf-text (format "%+.2f" upnl) :size 15.5 :font nfont :weight 'bold
                      :color (egaf-market-ui--delta-color app st upnl))
           (egaf-text (format "持仓市值 %.2f" (or (plist-get pf :market_value) 0.0))
                      :size 10.0 :font nfont :color (egaf-style-get st :text-muted)))
         (when (>= ledger-w 620.0)
           (egaf-vstack :padding '(10 14) :gap 3.0
                        :border-right (list 1.0 (egaf-style-get st :border-subtle))
             (egaf-text "全打止损风险" :size 10.5 :color (egaf-style-get st :text-muted))
             (egaf-text (format "%+.2f" srisk) :size 15.5 :font nfont :weight 'bold
                        :color (if (< srisk 0) (egaf-style-get st :warning)
                                 (egaf-style-get st :text-secondary)))
             (egaf-text (format "占权益 %.2f%%" (* 100.0 (/ (abs srisk) (max 1.0 eq-val))))
                        :size 10.0 :font nfont :color (egaf-style-get st :text-muted))))
         (when (>= ledger-w 620.0)
           (egaf-vstack :padding '(10 14) :gap 3.0
             (egaf-text "累计已实现盈亏" :size 10.5 :color (egaf-style-get st :text-muted))
             (egaf-text (format "%+.2f" rpnl) :size 15.5 :font nfont :weight 'bold
                        :color (egaf-market-ui--delta-color app st rpnl))
             (egaf-text (if winr (format "胜率 %.1f%% (%d笔)" winr (length trades)) "暂无平仓流水")
                        :size 10.0 :font nfont :color (egaf-style-get st :text-muted)))))
        (egaf-ui-scope-bar
         :id 'mkt-acct-scope
         :left (egaf-ui-segmented
                `((positions ,(format "持仓 (%d)" (length positions)))
                  (plans     ,(format "计划单 (%d)" (length plans)))
                  (trades    ,(format "流水 (%d)" (length trades))))
                :bind :account-sub :id 'mkt-acct-tabs
                :item-width (if (< ledger-w 480.0) 76.0 92.0))
         :right (egaf-hstack :gap 6.0 :align 'center
                  (unless inline-ticket-p
                    (egaf-ui-button "+ 下单抽屉" :id 'mkt-acct-new-order :variant 'secondary :size 'xs
                                 :on-click (lambda (_e) (egaf-set app :ticket-drawer-open t))))
                  (when (and (eq sub 'positions) positions)
                    (egaf-ui-button "平仓选中" :id 'mkt-acct-close-sel :variant 'ghost :size 'xs
                                 :on-click
                                 (lambda (_e)
                                   (let* ((pid (egaf-untracked (egaf-get app :selected-pos-id)))
                                          (pos (or (cl-find pid positions :test #'equal
                                                            :key (lambda (p) (plist-get p :id)))
                                                   (car positions))))
                                     (egaf-market-ui-prompt-close-position app pos)))))))
        (pcase sub
          ('plans
           (egaf-ui-data-table
            :key 'plans-dt :id 'mkt-plans-table :scroll-id 'mkt-plans-scroll
            :flex 1.0 :row-height 31.0 :row-id :id
            :dom-collection 'plans
            :dom-title "Conditional Plans (C-x C-q delete lines to cancel)"
            :dom-editable t
            :dom-format-row #'egaf-market-dom-format-plan
            :on-dom-commit (lambda (diff rollback)
                             (egaf-market-dom-commit-plans app diff rollback))
            :rows plans
            :on-activate (lambda (row _id _idx)
                           (egaf-set app :tab 'terminal)
                           (egaf-market-api-select-symbol app (plist-get row :symbol)))
            :columns
            `((:key :name :title "标的" :width (:minmax 96.0 (:fr 1.20)) :weight bold)
              (:key :side :title "方向" :width (:minmax 56.0 (:fr 0.70))
               :format ,(lambda (v _r) (if (equal v "short") "做空" "做多")))
              (:key :qty :title "数量" :width (:minmax 68.0 (:fr 0.85)) :align right :mono t :format "%g")
              (:key :trigger :title "触发价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :last :title "现价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t :hide-below 560
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :dist_pct :title "距触发" :width (:minmax 72.0 (:fr 0.90)) :align right :mono t
               :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v)))
              (:key :reason :title "策略备注" :width (:minmax 140.0 (:fr 1.75)) :hide-below 860))))
          ('trades
           (egaf-ui-data-table
            :key 'trades-dt :id 'mkt-trades-table :scroll-id 'mkt-trades-scroll
            :flex 1.0 :row-height 31.0 :row-id :id :rows trades
            :columns
            `((:key :closed_at :title "平仓时间" :width (:minmax 124.0 (:fr 1.35)) :mono t :hide-below 620)
              (:key :name :title "标的" :width (:minmax 92.0 (:fr 1.15)) :weight bold)
              (:key :qty :title "数量" :width (:minmax 68.0 (:fr 0.85)) :align right :mono t :format "%g")
              (:key :entry :title "开仓价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t :hide-below 540
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :exit :title "平仓价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :pnl :title "实现盈亏" :width (:minmax 90.0 (:fr 1.10)) :align right :mono t :weight bold
               :format "%+.2f"
               :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v))))))
          (_
           (egaf-ui-data-table
            :key 'pos-dt :id 'mkt-positions-table :scroll-id 'mkt-positions-scroll
            :flex 1.0 :row-height 32.0 :row-id :id :bind :selected-pos-id
            :rows positions
            :on-activate (lambda (row _id _idx)
                           (egaf-set app :tab 'terminal)
                           (egaf-market-api-select-symbol app (plist-get row :symbol)))
            :columns
            `((:key :name :title "持仓标的" :width (:minmax 96.0 (:fr 1.25)) :weight bold)
              (:key :qty :title "数量" :width (:minmax 68.0 (:fr 0.85)) :align right :mono t :hide-below 520 :format "%g")
              (:key :entry :title "成本价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t :hide-below 580
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :last :title "现价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t
               :format ,(lambda (v _r) (egaf-market-ui--fmt-price v)))
              (:key :pnl :sort-key pnl :title "浮动盈亏" :width (:minmax 90.0 (:fr 1.10)) :align right :mono t :weight bold
               :format "%+.2f"
               :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
              (:key :pnl_pct :sort-key pct :title "盈亏%" :width (:minmax 72.0 (:fr 0.90)) :align right :mono t
               :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
               :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
              (:key :stop :title "止损价" :width (:minmax 76.0 (:fr 0.95)) :align right :mono t :hide-below 760
               :format ,(lambda (v _r) (if (numberp v) (egaf-market-ui--fmt-price v) "—")))))))))))))

;;;; Workspace 6 (`设置'): Interactive Live-Persisted Preferences & Customization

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
  "Restore all interactive preferences on APP back to factory defaults."
  (let ((def-bms (copy-sequence egaf-market-api-default-benchmarks)))
    (egaf-batch
      (egaf-set app :color-scheme 'cn)
      (egaf-set app :benchmark-symbols def-bms)
      (egaf-set app :show-breadth t)
      (egaf-set app :adj "qfq")
      (egaf-set app :main-ind 'ma)
      (egaf-set app :sub-ind 'vol)
      (egaf-set app :default-chart-count 90)
      (egaf-set app :chart-count 90)
      (egaf-set app :watch-open t)
      (egaf-set app :f5-dock-open t)
      (egaf-set app :refresh-interval 5.0)
      (egaf-set app :paused nil))
    (egaf-market-ui-set-theme app 'emacs)
    (egaf-market-ui-apply-font-preset app 'quant t)
    (egaf-market-api-save-settings app)
    (egaf-market-api-refresh-benchmarks app def-bms)
    (egaf-ui-notify app "已恢复默认偏好设置并保存"
                 :variant 'success :placement 'top-center)))

(defun egaf-market-ui--render-settings-tab (app st vw)
  "Render interactive, live-persisted Preferences & Customization page."
  (let* ((nfont (egaf-market-ui--num-font st))
         (scheme (egaf-get app :color-scheme 'cn))
         (theme (egaf-get app :theme 'emacs))
         (fpreset (egaf-get app :font-preset 'quant))
         (bm-syms (or (egaf-get app :benchmark-symbols)
                      egaf-market-api-default-benchmarks))
         (adj (egaf-get app :adj "qfq"))
         (main-ind (egaf-get app :main-ind 'ma))
         (sub-ind (egaf-get app :sub-ind 'vol))
         (def-cnt (or (egaf-get app :default-chart-count)
                      (egaf-get app :chart-count)
                      90))
         (w-open (egaf-get app :watch-open t))
         (f5-open (egaf-get app :f5-dock-open t))
         (paused (egaf-get app :paused nil))
         (iv (float (or (egaf-get app :refresh-interval) 5.0)))
         (pf (egaf-get app :portfolio))
         (broker-ok (plist-get pf :broker_configured))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (ui-pct (round (* 100.0 (float (or (egaf-use-context :ui-scale 1.0) 1.0)))))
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
         (egaf-hstack :width 'fill :justify 'between :align 'center :gap 12.0 :wrap t
           (egaf-vstack :gap 3.0
             (egaf-hstack :gap 8.0 :align 'center
               (egaf-text "偏好设置与实时界面定制" :size 16.0 :weight 'bold
                          :color (egaf-style-get st :text))
               (egaf-ui-badge "自动保存" :variant 'accent :size 'xs :style st))
             (egaf-text "所有改动即时反映在上方行情条与看盘视图中，并自动持久化至本地 settings.json，无需编写 Emacs 配置。"
                        :size 11.5 :color (egaf-style-get st :text-muted) :wrap t))
           (egaf-hstack :gap 8.0 :align 'center :flex-shrink 0.0
             (egaf-ui-button "恢复默认设置" :id 'mkt-set-reset-all :variant 'ghost :size 'xs
                          :on-click (lambda (_e) (egaf-market-ui-reset-settings app)))
             (egaf-ui-button "完成并返回" :id 'mkt-set-done :variant 'primary :size 'xs
                          :on-click (lambda (_e)
                                      (egaf-market-ui-switch-tab
                                       app (or (egaf-untracked (egaf-get app :prev-tab)) 'terminal))))))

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
              "跟随 Emacs 主题" :id 'mkt-set-th-emacs :st st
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
           :description "跟随模式下基于 OKLCH 自动提取当前 Emacs 背景色相生成多级表面层次 (快捷键 t)"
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
          (egaf-ui-settings-row
           "界面矢量缩放比例"
           (egaf-hstack :gap 6.0 :align 'center
             (egaf-ui-button "−" :id 'mkt-set-zoom-out :variant 'secondary :size 'xs :width 28.0
                          :on-click (lambda (_e) (egaf-zoom-out app)))
             (egaf-box :width 54.0 :height 24.0 :radius 4.0 :align 'center :justify 'center
                       :bg (egaf-style-get st :bg-subtle)
                       :border (list 1.0 (egaf-style-get st :border-subtle))
               (egaf-text (format "%d%%" ui-pct) :size 11.0 :font nfont :weight 'bold
                          :color (egaf-style-get st :text)))
             (egaf-ui-button "+" :id 'mkt-set-zoom-in :variant 'secondary :size 'xs :width 28.0
                          :on-click (lambda (_e) (egaf-zoom-in app)))
             (egaf-ui-button "自动" :id 'mkt-set-zoom-reset :variant 'ghost :size 'xs
                          :on-click (lambda (_e) (egaf-zoom-reset app))))
           :description "独立调节 GPU 渲染比例，不影响普通代码缓冲区字号 (C-x C-+ / C-x C-- / C-x C-0)"
           :style st))

         ;; Section 2: Top Global Benchmark Ticker Tape Customization
         (egaf-ui-settings-section
          (format "顶部全球指数行情条定制 (已选 %d 项)" (length bm-syms))
          :id 'mkt-sec-benchmarks :style st
          :subtitle "点击下方指数标签即可实时增删顶部常驻行情条；按勾选顺序排列，点击顶部任意指数可直达其分时/K线"
          :right (egaf-ui-button
                  "恢复默认 7 项" :id 'mkt-set-bm-reset :variant 'ghost :size 'xs
                  :on-click
                  (lambda (_e)
                    (let ((defs (copy-sequence egaf-market-api-default-benchmarks)))
                      (egaf-set app :benchmark-symbols defs)
                      (egaf-market-api-save-settings app)
                      (egaf-market-api-refresh-benchmarks app defs))))
          (cl-loop
           for grp in '("A股核心" "港美指数" "宏观商品")
           collect
           (let ((g-entries (cl-remove-if-not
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
           "显示 A 股涨跌家数与两市成交额"
           (egaf-ui-toggle
            :bind :show-breadth :id 'mkt-set-breadth :style st
            :on-change (lambda (_v)
                         (egaf-market-api-save-settings app)))
           :description "在顶部行情条最右侧显示沪深京上涨/下跌家数比例条与两市实时总成交额"
           :style st))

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
              for pair in '((ma   . "MA 均线 (5/10/20/60)")
                            (boll . "BOLL 布林通道")
                            (ema  . "EMA 指数均线 (12/26/50)"))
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
          (egaf-ui-settings-row
           "默认副图技术指标"
           (egaf-hstack :gap 6.0 :align 'center :wrap t
             (cl-loop
              for pair in '((vol  . "VOL 成交量")
                            (macd . "MACD 趋势")
                            (kdj  . "KDJ 随机")
                            (rsi  . "RSI 强弱"))
              collect
              (let ((k (car pair))
                    (lbl (cdr pair)))
                (egaf-market-ui--chip
                 lbl :id (intern (format "mkt-set-si-%s" k)) :st st
                 :active (eq sub-ind k) :filled-idle t
                 :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
                 :on-click (lambda (_e)
                             (egaf-set app :sub-ind k)
                             (egaf-market-api-save-settings app))))))
           :description "看盘中也可随时按 i 键或点击副图按钮切换"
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
                             (egaf-batch
                               (egaf-set app :paused nil)
                               (egaf-set app :refresh-interval sec))
                             (egaf-market-api-save-settings app)))))
             (egaf-market-ui--chip
              "手动刷新 (暂停轮询)" :id 'mkt-set-iv-pause :st st
              :active paused :filled-idle t
              :height 26.0 :pad-x 10.0 :radius 5.0 :font-size 11.0
              :on-click (lambda (_e)
                          (egaf-set app :paused t)
                          (egaf-market-api-save-settings app))))
           :description "拖拽平移或移动十字线读数期间会自动退避 1.8 秒，确保毫秒级交互零卡顿"
           :style st)
          (egaf-ui-settings-row
           "长桥 LongPort OpenAPI 通道"
           (egaf-ui-button (if broker-ok "更新长桥凭据…" "配置长桥凭据…")
                        :id 'mkt-set-broker :variant 'secondary :size 'xs
                        :on-click (lambda (_e) (egaf-market-configure-broker)))
           :badge (if broker-ok "已连接" "模拟盘模式")
           :description "可选接入长桥证券实盘接口，凭据以 0600 权限独立保存在本地 broker.json"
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
             :description (format "存储目录: %s (settings / watchlist / real_holdings / snapshot.json)"
                                  (abbreviate-file-name (egaf-market-api--state-dir)))
             :style st))))))))

;;;; Root Workstation Renderer & Compact Docked Sidebar Renderer

(defun egaf-market--render (app st vw _vh)
  "Render responsive `egaf-market' research & charting workstation for VW."
  (let* ((tab (egaf-get app :tab 'terminal))
         (nfont (egaf-market-ui--num-font st))
         (f5-drawer (and (eq tab 'terminal) (< vw 1020.0)
                         (egaf-get app :f5-drawer-open nil)))
         (ticket-drawer (and (eq tab 'paper)
                             (eq (egaf-get app :paper-mode 'real) 'sim)
                             (< vw 920.0)
                             (egaf-get app :ticket-drawer-open nil)))
         (updated (or (egaf-get app :updated-at) "—"))
         (kl (egaf-get app :kline))
         (q (plist-get kl :quote)))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
      (egaf-market-ui--render-pulse-tape app st vw)
      (egaf-market-ui--render-toolbar app st vw)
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
          (_         (egaf-market-ui--render-terminal-tab app st vw))))
      (egaf-ui-statusbar
       :id 'mkt-statusbar
       :left (egaf-text "1看盘 · 2选股/转债 · 3F9/多股PK · 4板块 · 5期权(O) · 6复盘/宏观 · 7持仓/模拟 · d画线 · y筹码 · n随手记 · ?面板"
                        :size 10.5 :color (egaf-style-get st :text-muted) :ellipsis t)
       :right (egaf-hstack :gap 10.0 :align 'center :dom-ignore t
                (when (and (>= vw 560.0) (plist-get q :name))
                  (egaf-text (format "%s %s (%s)"
                                     (plist-get q :name)
                                     (egaf-market-ui--fmt-price (plist-get q :last))
                                     (egaf-market-ui--fmt-pct (plist-get q :change_pct)))
                             :size 10.5 :font nfont :weight 'medium
                             :color (egaf-market-ui--delta-color app st (plist-get q :change_pct))
                             :ellipsis nil))
                (egaf-text (format "更新 %s" updated)
                           :size 10.5 :font nfont
                           :color (egaf-style-get st :text-muted) :ellipsis nil)))
      ;; Slide-Over F5 Order Book Drawer on Narrow `< 1020px' Terminal Viewports
      (egaf-ui-drawer
       f5-drawer
       :key 'mkt-f5-drawer :id 'mkt-f5-drawer
       :side 'right :width (min 292.0 (max 248.0 (- vw 40.0)))
       :title "F5 五档盘口 · 逐笔 · 资金"
       :on-close (lambda () (egaf-set app :f5-drawer-open nil))
       :body (egaf-market-ui--render-f5-dock app st t))
      ;; Slide-Over Order Ticket Drawer only inside isolated `模拟盘' on `< 920px'
      (egaf-ui-drawer
       ticket-drawer
       :key 'mkt-order-drawer :id 'mkt-order-drawer
       :side 'left :width (min 300.0 (max 250.0 (- vw 40.0)))
       :title "模拟委托与计划单"
       :on-close (lambda () (egaf-set app :ticket-drawer-open nil))
       :body (egaf-market-ui--render-order-ticket app st t)))))

(defun egaf-market--render-sidebar (app st _vw _vh)
  "Render compact ~36-col docked market watchlist & sparkline strip."
  (let* ((bms (seq-take (egaf-get app :benchmarks) 4))
         (nfont (egaf-market-ui--num-font st))
         (kl (egaf-get app :kline))
         (bars (seq-take (last (plist-get kl :bars) 32) 32))
         (closes (mapcar (lambda (b) (or (plist-get b :close) 0.0)) bars))
         (q (plist-get kl :quote))
         (pct (or (plist-get q :change_pct) 0.0))
         (dcol (egaf-market-ui--delta-color app st pct)))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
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
       :on-select (lambda (r _id _idx)
                    (let ((sym (plist-get r :symbol)))
                      (egaf-market-api-select-symbol app sym)
                      (when-let* ((main (egaf-app-find 'egaf-market)))
                        (unless (eq main app)
                          (egaf-market-api-select-symbol main sym)))))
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
