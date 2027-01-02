;;; egaf-market-ui-research.el --- Screener, F9 deep fundamentals & PK, boards treemap & 7-view review -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal UI module for `egaf-market': Screener, F9 deep fundamentals & PK, boards treemap & 7-view review.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egaf-market-api)
(require 'egaf-market-ui-core)
(require 'egaf-market-ui-ai)
(require 'egaf-market-ui-modals)
(require 'egaf-market-ui-terminal)
(require 'egaf-market-chart)

;;;; Component 2: F9 GPU Financial Growth Bar+Line Chart & 15-Day Capital Flow Chart

(egaf-defcomponent egaf-market-f9-bar-chart (&key title items val-key yoy-key
                                                  bar-color line-color
                                                  up-color down-color signed-p
                                                  (height 148.0) key)
  "Render F9 historical financial bar+YoY chart or signed daily capital flow."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (chron (reverse items))
         (hv-sig (egaf-use-signal :hv nil))
         (hv (egaf-sig-get hv-sig)))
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
      :cursor 'crosshair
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
                    (has-yoy nil)
                    (yoy-pts nil)
                    (last-yoy nil))
                (dolist (it chron)
                  (let ((v (float (or (plist-get it val-key) 0.0)))
                        (y (plist-get it yoy-key)))
                    (setq vmax (max vmax (abs v)))
                    (when (numberp y)
                      (setq has-yoy t
                            last-yoy y
                            ymin (min ymin y)
                            ymax (max ymax y)))))
                (let* ((yspan (max 1.0 (- ymax ymin)))
                       (yoy-top (- pad-t 4.0))
                       (yoy-h (* ph 0.28))
                       (bar-max-h (if has-yoy (* ph 0.50) (* ph 0.84)))
                       (bar-base (+ pad-t ph)))
                  (when has-yoy
                    (let ((sep-y (+ yoy-top yoy-h 4.0)))
                      (push (list :line :x1 pad-x :y1 sep-y :x2 (+ pad-x pw) :y2 sep-y
                                  :stroke (egaf-color-alpha grid 0.55) :line-width 1.0)
                            cmds)))
                  (cl-loop
                   for it in chron for i from 0
                   for v = (float (or (plist-get it val-key) 0.0))
                   for yv = (plist-get it yoy-key)
                   for cx = (+ pad-x (* i step) (* 0.5 step))
                   for bw = (max 8.0 (min 28.0 (* step 0.54)))
                   for bh = (* bar-max-h (min 1.0 (/ (max 0.0 v) (* vmax 1.08))))
                   for by = (- bar-base bh) do
                   (push (list :rect :x (- cx (* 0.5 bw)) :y by :w bw :h (max 2.0 bh)
                               :radius 2.0 :fill (egaf-color-alpha bar-color 0.76))
                         cmds)
                   (push (list :text :x cx :y (max (+ yoy-top yoy-h 8.0) (- by 5.0))
                               :text (format "%.1f" v)
                               :size 9.0 :font nfont :color (egaf-style-get st :text-secondary)
                               :align 'center)
                         cmds)
                   (when (numberp yv)
                     (push (list cx (+ yoy-top (* yoy-h (- 1.0 (/ (- yv ymin) yspan))))) yoy-pts))
                   (push (list :text :x cx :y (- h 6.0)
                               :text (replace-regexp-in-string "\\`20" "" (or (plist-get it :report) ""))
                               :size 9.0 :font nfont :color muted :align 'center)
                         cmds))
                  (when (and line-color (>= (length yoy-pts) 2))
                    (let ((pts (nreverse yoy-pts)))
                      (push (list :polyline :points pts
                                  :stroke line-color :line-width 1.5)
                            cmds)
                      (dolist (pt pts)
                        (push (list :circle :cx (car pt) :cy (cadr pt)
                                    :r 2.0 :fill line-color)
                              cmds))
                      (when (numberp last-yoy)
                        (let ((lp (car (last pts))))
                          (push (list :text :x (- w 4.0) :y (max 6.0 (- (cadr lp) 2.0))
                                      :text (egaf-market-ui--fmt-pct last-yoy)
                                      :size 8.8 :font nfont :weight 'bold
                                      :color line-color :align 'right :valign 'middle)
                                cmds)))))))))
          (when (and hv (> n 0))
            (let* ((step (/ pw (float n)))
                   (idx (min (1- n) (max 0 (floor (/ (- (car hv) pad-x) (max 1.0 step))))))
                   (it (nth idx chron))
                   (cx (+ pad-x (* idx step) (* 0.5 step)))
                   (v (plist-get it val-key))
                   (yv (and yoy-key (plist-get it yoy-key)))
                   (lbl (or (plist-get it :report) (plist-get it :day) ""))
                   (tlines
                    (delq nil
                          (list (list lbl (egaf-style-get st :text) 'bold)
                                (list (if signed-p
                                          (format "净流入: %+.0f 万" (float (or v 0.0)))
                                        (format "数值: %.2f 亿" (float (or v 0.0))))
                                      (if signed-p (if (>= (or v 0) 0) up-color down-color) bar-color)
                                      'bold)
                                (when (numberp yv)
                                  (list (format "同比: %s" (egaf-market-ui--fmt-pct yv))
                                        (or line-color (egaf-style-get st :accent)) 'normal))))))
              (dolist (c (egaf-market-ui--hover-tooltip-cmds
                          st cx (cdr hv) w h tlines cx pad-t (+ pad-t ph)))
                (push c cmds))))
          (nreverse cmds)))))))

;;;; Component 2b: F9 3-Year Historical Valuation Percentile Band GPU Chart

(egaf-defcomponent egaf-market-f9-val-band-chart (&key band (height 152.0) key)
  "Render 3-Year PE/PB Historical Valuation Percentile Band (`P20/Med/P80')."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (pe-pl (plist-get band :pe))
         (pb-pl (plist-get band :pb))
         (series (plist-get band :series))
         (pe-valid-p
          (and (numberp (plist-get pe-pl :current))
               (> (plist-get pe-pl :current) 0)
               (>= (cl-count-if (lambda (pt)
                                  (let ((v (plist-get pt :pe)))
                                    (and (numberp v) (> v 0))))
                                series)
                   2)))
         (use-pb-p (and (not pe-valid-p)
                        (or (numberp (plist-get pb-pl :current))
                            (cl-some (lambda (pt) (numberp (plist-get pt :pb))) series))))
         (act-pl (if use-pb-p pb-pl pe-pl))
         (val-key (if use-pb-p :pb :pe))
         (metric-lbl (if use-pb-p "PB(市净率)" "PE(TTM)"))
         (short-lbl (if use-pb-p "PB" "PE"))
         (cur-v (plist-get act-pl :current))
         (pct-v (plist-get act-pl :percentile))
         (p20 (plist-get act-pl :p20))
         (med (plist-get act-pl :median))
         (p80 (plist-get act-pl :p80))
         (zone (cond ((and use-pb-p (numberp pct-v))
                      (cond ((<= pct-v 25.0) "低估区")
                            ((<= pct-v 50.0) "合理偏低")
                            ((>= pct-v 80.0) "偏高估区")
                            (t "估值适中")))
                     (t (or (plist-get band :zone) "估值适中"))))
         (zvariant (cond ((member zone '("低估区" "合理偏低")) 'success)
                         ((equal zone "偏高估区") 'warning)
                         (t 'accent)))
         (hv-sig (egaf-use-signal :hv nil))
         (hv (egaf-sig-get hv-sig)))
    (egaf-vstack
     :key (or key 'f9-val-band) :id 'mkt-f9-val-band
     :width 'fill :height height :padding '(8 12) :gap 4.0
     :bg (egaf-style-get st :surface) :radius 4.0
     :border (list 1.0 (egaf-style-get st :border))
     (egaf-hstack :width 'fill :min-height 20.0 :gap 8.0 :wrap t :justify 'between :align 'center
       (egaf-hstack :gap 8.0 :wrap t :align 'center
         (egaf-text (format "近三年 %s 历史估值分位带" metric-lbl) :size 12.0 :weight 'bold
                    :color (egaf-style-get st :text))
         (egaf-market-ui--meta-sep st 10.5)
         (egaf-market-ui--meta-label (format "%s · 分位 %.1f%%" zone (or pct-v 50.0))
                                     :variant zvariant :size 10.5 :font nfont :weight 'bold :style st))
       (egaf-text (format "当前 %s %.2f  ·  低估线(P20) %.2f  ·  中位数 %.2f  ·  高估线(P80) %.2f%s"
                          short-lbl (or cur-v 0.0) (or p20 0.0) (or med 0.0) (or p80 0.0)
                          (if (and (not use-pb-p) (plist-get pb-pl :percentile))
                              (format "  ·  PB分位 %.0f%%" (plist-get pb-pl :percentile))
                            (if use-pb-p "  ·  (当期亏损自动切PB口径)" "")))
                  :size 10.0 :font nfont :color (egaf-style-get st :text-secondary) :ellipsis t))
     (egaf-vector
      :key 'f9-val-vec :width 'fill :flex 1.0 :view-box 'pixel
      :cursor 'crosshair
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
      :render
      (lambda (w h)
        (let* ((n (length series))
               (cmds nil)
               (pad-l 8.0)
               (pad-r 54.0)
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
                (when-let* ((v (plist-get pt val-key)))
                  (when (> v 0)
                    (setq vmin (min vmin (float v))
                          vmax (max vmax (float v))))))
              (dolist (lv (list p20 med p80 cur-v))
                (when (and (numberp lv) (> lv 0))
                  (setq vmin (min vmin (float lv))
                        vmax (max vmax (float lv)))))
              (when (< vmin vmax)
                (let* ((span (max (if use-pb-p 0.12 1.0) (- vmax vmin)))
                       (ylo (max 0.0 (- vmin (* span 0.10))))
                       (yhi (+ vmax (* span 0.10)))
                       (yspan (max 0.08 (- yhi ylo)))
                       (val-y (lambda (v)
                                (+ pad-t (* ph (- 1.0 (/ (- (float v) ylo) yspan))))))
                       (fmt-b (if use-pb-p "%.2f" "%.1f"))
                       (pts nil))
                  (when (and (numberp p20) (numberp p80))
                    (let ((y80 (funcall val-y p80))
                          (y20 (funcall val-y p20)))
                      (push (list :rect :x pad-l :y (min y80 y20)
                                  :w pw :h (max 2.0 (abs (- y20 y80)))
                                  :fill (egaf-color-alpha acc 0.08))
                            cmds)))
                  (dolist (band-ln (list (list p80 (format (concat "P80 " fmt-b) (or p80 0.0)) wn-c)
                                         (list med (format (concat "Med " fmt-b) (or med 0.0)) muted)
                                         (list p20 (format (concat "P20 " fmt-b) (or p20 0.0)) ok-c)))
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
                   for v = (plist-get pt val-key)
                   for x = (+ pad-l (* pw (/ (float i) (float (1- n))))) do
                   (when (and (numberp v) (> v 0))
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
                            cmds)))
                  (when hv
                    (let* ((frac (min 1.0 (max 0.0 (/ (- (car hv) pad-l) (max 1.0 pw)))))
                           (idx (min (1- n) (max 0 (round (* frac (1- n))))))
                           (pt (nth idx series))
                           (hx (+ pad-l (* pw (/ (float idx) (float (1- n))))))
                           (v (plist-get pt val-key))
                           (diff-med (and (numberp v) (numberp med) (> med 0)
                                          (* 100.0 (/ (- v med) med)))))
                      (when (and (numberp v) (> v 0))
                        (push (list :circle :cx hx :cy (funcall val-y v) :r 3.5 :fill acc) cmds))
                      (dolist (c (egaf-market-ui--hover-tooltip-cmds
                                  st hx (cdr hv) w h
                                  (delq nil
                                        (list (list (or (plist-get pt :day) "") (egaf-style-get st :text) 'bold)
                                              (list (format "%s: %s" metric-lbl (if (numberp v) (format "%.2f" v) "—")) acc 'bold)
                                              (when (numberp diff-med)
                                              (list (format "较中位数: %s" (egaf-market-ui--fmt-pct diff-med))
                                                    (if (< diff-med 0) ok-c wn-c) 'normal))))
                                hx pad-t (+ pad-t ph)))
                      (push c cmds))))))))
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
                                               (float (or (plist-get it :amount_yi)
                                                          (plist-get it :weight)
                                                          55.0))))))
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


;;;; Workspace 2 (`screener'): Eastmoney & Tongdaxin 25-Column Screener

(defconst egaf-market-ui--screener-column-catalog
  '((code          :title "代码"     :w (:minmax 64.0 (:fr 0.74)) :align left   :prio 4  :sort code)
    (name          :title "名称"     :w (:minmax 88.0 (:fr 1.12)) :align left   :prio 1  :sort name)
    (change_pct    :title "涨幅"     :w (:minmax 70.0 (:fr 0.86)) :align right  :prio 2  :sort pct)
    (last          :title "现价"     :w (:minmax 76.0 (:fr 1.04)) :align right  :prio 3  :sort last)
    (change        :title "涨跌"     :w (:minmax 62.0 (:fr 0.76)) :align right  :prio 8  :sort change)
    (speed_pct     :title "涨速"     :w (:minmax 62.0 (:fr 0.74)) :align right  :prio 20 :sort speed)
    (turnover_pct  :title "换手%"    :w (:minmax 66.0 (:fr 0.80)) :align right  :prio 6  :sort turn)
    (vol_ratio     :title "量比"     :w (:minmax 58.0 (:fr 0.70)) :align right  :prio 7  :sort vratio)
    (main_inflow   :title "主力净额" :w (:minmax 80.0 (:fr 0.96)) :align right  :prio 5  :sort flow)
    (amount        :title "成交额"   :w (:minmax 76.0 (:fr 0.90)) :align right  :prio 9  :sort amt)
    (volume        :title "总手"     :w (:minmax 72.0 (:fr 0.86)) :align right  :prio 23 :sort vol)
    (amplitude_pct :title "振幅%"    :w (:minmax 62.0 (:fr 0.76)) :align right  :prio 13 :sort amp)
    (open          :title "今开"     :w (:minmax 64.0 (:fr 0.78)) :align right  :prio 17 :sort open)
    (high          :title "最高"     :w (:minmax 64.0 (:fr 0.78)) :align right  :prio 18 :sort high)
    (low           :title "最低"     :w (:minmax 64.0 (:fr 0.78)) :align right  :prio 19 :sort low)
    (prev_close    :title "昨收"     :w (:minmax 64.0 (:fr 0.78)) :align right  :prio 24 :sort prev)
    (pe_ttm        :title "市盈(动)" :w (:minmax 68.0 (:fr 0.82)) :align right  :prio 12 :sort pe)
    (pb            :title "市净PB"   :w (:minmax 60.0 (:fr 0.74)) :align right  :prio 16 :sort pb)
    (roe           :title "ROE%"     :w (:minmax 64.0 (:fr 0.78)) :align right  :prio 15 :sort roe)
    (float_cap     :title "流通值"   :w (:minmax 76.0 (:fr 0.90)) :align right  :prio 14 :sort fcap)
    (total_cap     :title "总市值"   :w (:minmax 78.0 (:fr 0.94)) :align right  :prio 10 :sort mcap)
    (chg_5d        :title "5日%"     :w (:minmax 64.0 (:fr 0.76)) :align right  :prio 21 :sort chg5)
    (chg_10d       :title "10日%"    :w (:minmax 64.0 (:fr 0.76)) :align right  :prio 25 :sort chg10)
    (chg_20d       :title "20日%"    :w (:minmax 64.0 (:fr 0.76)) :align right  :prio 26 :sort chg20)
    (chg_60d       :title "60日%"    :w (:minmax 66.0 (:fr 0.78)) :align right  :prio 27 :sort chg60)
    (chg_mtd       :title "本月%"    :w (:minmax 64.0 (:fr 0.76)) :align right  :prio 28 :sort mtd)
    (ytd_pct       :title "年内%"    :w (:minmax 66.0 (:fr 0.78)) :align right  :prio 22 :sort ytd)
    (chg_1y        :title "近1年%"   :w (:minmax 68.0 (:fr 0.80)) :align right  :prio 29 :sort chg1y)
    (dd_52w_pct    :title "高点回撤" :w (:minmax 68.0 (:fr 0.80)) :align right  :prio 30 :sort dd52)
    (amp_1y_pct    :title "年振幅%"  :w (:minmax 66.0 (:fr 0.78)) :align right  :prio 31 :sort amp1y)
    (zt_days_1y    :title "年涨停"   :w (:minmax 60.0 (:fr 0.72)) :align right  :prio 32 :sort zt1y)
    (industry      :title "所属行业" :w (:minmax 82.0 (:fr 1.00)) :align left   :prio 11 :sort ind)
    (in_watchlist  :title "自选"     :w 46.0  :align center :prio 1))
  "33-column Tongdaxin real-time tape & multi-period catalog for `选股'.")

(defun egaf-market-ui--open-screener-columns-menu (app _ev)
  "Open drag-to-reorder & multi-select column manager for `选股' table."
  (let* ((default-cols (mapcar #'car egaf-market-ui--screener-column-catalog))
         (cur (or (egaf-untracked (egaf-get app :scr-cols)) default-cols)))
    (egaf-market-ui-open-column-manager
     app "选股行情表字段显示与拖拽排序"
     egaf-market-ui--screener-column-catalog cur '(name change_pct last in_watchlist)
     (lambda (next-cols)
       (egaf-set app :scr-cols next-cols)
       (egaf-market-api-save-settings-async app))
     default-cols)))

(defun egaf-market-ui--build-screener-columns (app st vw &optional _rows)
  "Build priority-budget-fitted Tongdaxin column descriptors in user drag order."
  (let* ((txt-col (egaf-style-get st :text))
         (sec-col (egaf-style-get st :text-secondary))
         (mut-col (egaf-style-get st :text-muted))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (default-cols (mapcar #'car egaf-market-ui--screener-column-catalog))
         (enabled (or (egaf-get app :scr-cols) default-cols))
         (ordered-catalog
          (let ((acc nil))
            (dolist (ck enabled)
              (when-let* ((ent (assq ck egaf-market-ui--screener-column-catalog)))
                (push ent acc)))
            (dolist (req '(name change_pct last in_watchlist))
              (unless (assq req acc)
                (when-let* ((ent (assq req egaf-market-ui--screener-column-catalog)))
                  (push ent acc))))
            (nreverse acc)))
         (col-min-w
          (lambda (w)
            (cond ((numberp w) (float w))
                  ((and (consp w) (eq (car w) :minmax) (numberp (nth 1 w)))
                   (float (nth 1 w)))
                  (t 60.0))))
         (raw-avail (max 280.0 (- (float vw) 26.0)))
         (budget (if (>= (float vw) 1520.0) (- raw-avail 110.0) raw-avail))
         (used-w 0.0)
         (by-prio
          (sort (copy-sequence ordered-catalog)
                (lambda (a b)
                  (< (or (plist-get (cdr a) :prio) 50)
                     (or (plist-get (cdr b) :prio) 50)))))
         (fitted-keys
          (let ((acc nil))
            (dolist (req '(name change_pct last in_watchlist))
              (when-let* ((ent (assq req ordered-catalog)))
                (setq used-w (+ used-w (funcall col-min-w (plist-get (cdr ent) :w))))
                (push req acc)))
            (dolist (ent by-prio)
              (let* ((ck (car ent))
                     (mw (funcall col-min-w (plist-get (cdr ent) :w))))
                (when (and (not (memq ck acc))
                           (<= (+ used-w mw) budget))
                  (setq used-w (+ used-w mw))
                  (push ck acc))))
            acc))
         (px-col-fn
          (lambda (val row)
            (let ((prev (plist-get row :prev_close)))
              (cond ((not (and (numberp val) (numberp prev) (> prev 0))) txt-col)
                    ((> val (+ prev 1e-4)) up-col)
                    ((< val (- prev 1e-4)) dn-col)
                    (t txt-col)))))
         (row-amt
          (lambda (r)
            (or (plist-get r :amount)
                (and (numberp (plist-get r :amount_yi))
                     (> (plist-get r :amount_yi) 0)
                     (* (plist-get r :amount_yi) 1e8)))))
         (row-flow
          (lambda (r)
            (cond ((numberp (plist-get r :main_inflow)) (plist-get r :main_inflow))
                  ((numberp (plist-get r :inflow_wan)) (* (plist-get r :inflow_wan) 1e4)))))
         (row-tcap
          (lambda (r)
            (or (plist-get r :total_cap)
                (and (numberp (plist-get r :mcap_yi))
                     (> (plist-get r :mcap_yi) 0)
                     (* (plist-get r :mcap_yi) 1e8)))))
         (row-pe
          (lambda (r)
            (or (plist-get r :pe_dyn) (plist-get r :pe_ttm))))
         (row-ytd
          (lambda (r)
            (or (plist-get r :ytd_pct) (plist-get r :chg_ytd)))))
    (delq
     nil
     (mapcar
      (lambda (ent)
        (let* ((ck (car ent))
               (pl (cdr ent)))
          (when (memq ck fitted-keys)
            (let ((kw (intern (concat ":" (symbol-name ck))))
                  (ttl (plist-get pl :title))
                  (w (plist-get pl :w))
                  (al (plist-get pl :align))
                  (sk (plist-get pl :sort)))
              (append
               (list :key kw :title ttl :width w :align al
                     :mono (eq al 'right))
               (when sk (list :sort-key sk))
               (when (eq ck 'name)
                 (list :header-id 'mkt-scr-hdr-name :weight 'bold))
               (pcase ck
                 ('code
                  (list :color (lambda (_v _r _s) sec-col)))
                 ('name
                  nil)
                 ('change_pct
                  (list :weight 'bold
                        :format (lambda (v _r) (egaf-market-ui--fmt-pct v))
                        :color (lambda (v _r _s) (egaf-market-ui--delta-color app st v))))
                 ('last
                  (list :weight 'bold
                        :format (lambda (v r)
                                  (egaf-market-ui--fmt-price v (plist-get r :decimals)))
                        :color (lambda (_v r _s)
                                 (egaf-market-ui--delta-color app st (plist-get r :change_pct)))))
                 ('change
                  (list :format (lambda (v r)
                                  (if (numberp v)
                                      (egaf-market-ui--fmt-delta
                                       v (plist-get r :last)
                                       (egaf-market-ui--price-decimals
                                        (plist-get r :last) (plist-get r :decimals)))
                                    "—"))
                        :color (lambda (v _r _s)
                                 (if (numberp v)
                                     (egaf-market-ui--delta-color app st v)
                                   mut-col))))
                 ('speed_pct
                  (list :format (lambda (v _r) (if (numberp v) (egaf-market-ui--fmt-pct v) "—"))
                        :color (lambda (v _r _s)
                                 (if (numberp v)
                                     (egaf-market-ui--delta-color app st v)
                                   mut-col))))
                 ((or 'turnover_pct 'amplitude_pct)
                  (list :format (lambda (v _r) (if (numberp v) (format "%.2f%%" v) "—"))
                        :color (lambda (v _r _s) (if (numberp v) txt-col mut-col))))
                 ('vol_ratio
                  (list :format (lambda (v _r) (if (numberp v) (format "%.2f" v) "—"))
                        :color (lambda (v _r _s)
                                 (cond ((not (numberp v)) mut-col)
                                       ((>= v 2.0) up-col)
                                       (t txt-col)))))
                 ('main_inflow
                  (list :sort-value row-flow
                        :format (lambda (_v r)
                                  (let ((fv (funcall row-flow r)))
                                    (if (numberp fv)
                                        (egaf-market-ui--fmt-signed-compact fv)
                                      "—")))
                        :color (lambda (_v r _s)
                                 (let ((fv (funcall row-flow r)))
                                   (if (numberp fv)
                                       (egaf-market-ui--delta-color app st fv)
                                     mut-col)))))
                 ('amount
                  (list :sort-value row-amt
                        :format (lambda (_v r)
                                  (let ((av (funcall row-amt r)))
                                    (if (and (numberp av) (> av 0))
                                        (egaf-market-ui--fmt-compact av)
                                      "—")))
                        :color (lambda (_v r _s)
                                 (let ((av (funcall row-amt r)))
                                   (if (and (numberp av) (> av 0)) sec-col mut-col)))))
                 ((or 'volume 'float_cap)
                  (list :format (lambda (v _r)
                                  (if (and (numberp v) (> v 0))
                                      (egaf-market-ui--fmt-compact v)
                                    "—"))
                        :color (lambda (v _r _s)
                                 (if (and (numberp v) (> v 0)) sec-col mut-col))))
                 ('total_cap
                  (list :sort-value row-tcap
                        :format (lambda (_v r)
                                  (let ((tv (funcall row-tcap r)))
                                    (if (and (numberp tv) (> tv 0))
                                        (egaf-market-ui--fmt-compact tv)
                                      "—")))
                        :color (lambda (_v r _s)
                                 (let ((tv (funcall row-tcap r)))
                                   (if (and (numberp tv) (> tv 0)) sec-col mut-col)))))
                 ((or 'open 'high 'low 'prev_close)
                  (list :format (lambda (v r)
                                  (if (and (numberp v) (> v 0))
                                      (egaf-market-ui--fmt-price v (plist-get r :decimals))
                                    "—"))
                        :color (lambda (v r _s)
                                 (cond ((not (and (numberp v) (> v 0))) mut-col)
                                       ((eq ck 'prev_close) sec-col)
                                       (t (funcall px-col-fn v r))))))
                 ('pe_ttm
                  (list :sort-value row-pe
                        :format (lambda (_v r)
                                  (let ((pv (funcall row-pe r)))
                                    (if (numberp pv) (format "%.1f" pv) "—")))
                        :color (lambda (_v r _s)
                                 (let ((pv (funcall row-pe r)))
                                   (cond ((not (numberp pv)) mut-col)
                                         ((< pv 0) dn-col)
                                         (t sec-col))))))
                 ('pb
                  (list :format (lambda (v _r) (if (numberp v) (format "%.2f" v) "—"))
                        :color (lambda (v _r _s) (if (numberp v) sec-col mut-col))))
                 ('roe
                  (list :format (lambda (v _r) (if (numberp v) (format "%.1f%%" v) "—"))
                        :color (lambda (v _r _s)
                                 (cond ((not (numberp v)) mut-col)
                                       ((>= v 15.0) up-col)
                                       (t sec-col)))))
                 ((or 'chg_5d 'chg_10d 'chg_20d 'chg_60d 'chg_mtd 'chg_1y)
                  (list :format (lambda (v _r) (if (numberp v) (egaf-market-ui--fmt-pct v) "—"))
                        :color (lambda (v _r _s)
                                 (if (numberp v)
                                     (egaf-market-ui--delta-color app st v)
                                   mut-col))))
                 ('dd_52w_pct
                  (list :format (lambda (v _r) (if (numberp v) (format "%.1f%%" v) "—"))
                        :color (lambda (v _r _s)
                                 (cond ((not (numberp v)) mut-col)
                                       ((<= v -15.0) dn-col)
                                       (t sec-col)))))
                 ('amp_1y_pct
                  (list :format (lambda (v _r) (if (numberp v) (format "%.1f%%" v) "—"))
                        :color (lambda (v _r _s) (if (numberp v) sec-col mut-col))))
                 ('zt_days_1y
                  (list :format (lambda (v _r) (if (numberp v) (format "%d天" (round v)) "—"))
                        :color (lambda (v _r _s)
                                 (cond ((not (numberp v)) mut-col)
                                       ((>= v 1) up-col)
                                       (t mut-col)))))
                 ('ytd_pct
                  (list :sort-value row-ytd
                        :format (lambda (_v r)
                                  (let ((yv (funcall row-ytd r)))
                                    (if (numberp yv) (egaf-market-ui--fmt-pct yv) "—")))
                        :color (lambda (_v r _s)
                                 (let ((yv (funcall row-ytd r)))
                                   (if (numberp yv)
                                       (egaf-market-ui--delta-color app st yv)
                                     mut-col)))))
                 ('industry
                  (list :render
                        (lambda (v _r _sel s)
                          (let ((ind (string-trim (format "%s" (or v "")))))
                            (if (or (string-empty-p ind)
                                    (member ind '("—" "CN" "HK" "US" "ETF" "ETF基金" "核心指数" "港股核心" "美股核心" "期货商品")))
                                (egaf-text (if (string-empty-p ind) "—" ind)
                                           :width 'fill :height 'fill :padding '(0 6)
                                           :size 11.0 :color (egaf-style-get s :text-muted)
                                           :valign 'middle :ellipsis t)
                              (egaf-hstack :width 'fill :height 'fill :padding '(0 4) :align 'center
                                (egaf-box :height 20.0 :padding '(0 6) :radius 3.5 :cursor 'hand
                                          :align 'center :justify 'center
                                          :hover (list :bg (egaf-style-get s :surface-hover))
                                          :on-click (lambda (ev)
                                                      (egaf-stop-propagation ev)
                                                      (egaf-market-api-load-screener
                                                       app (list :board_code nil :board_name ind)))
                                  (egaf-text ind :size 11.0 :color (egaf-style-get s :text-secondary)
                                             :ellipsis t))))))))
                 ('in_watchlist
                  (list :render
                        (lambda (_v r _sel s)
                          (let* ((sym (plist-get r :symbol))
                                 (in-wl (egaf-market-ui--in-watchlist-p app sym)))
                            (egaf-box :width 'fill :height 'fill :align 'center :justify 'center
                                      :cursor 'hand
                                      :on-click (lambda (ev)
                                                  (egaf-stop-propagation ev)
                                                  (egaf-market-ui-toggle-watchlist app sym))
                              (egaf-icon (if in-wl 'star-filled 'plus)
                                         :size 12.0
                                         :color (if in-wl
                                                    (if (egaf-style-get s :dark) "#fbbf24" "#d97706")
                                                  (egaf-style-get s :text-muted))))))))))))))
      ordered-catalog))))

(defun egaf-market-ui--build-pattern-screener-columns (app st vw)
  "Build priority-fitted pattern + Tongdaxin columns for `pat_*' fitting VW."
  (let* ((sec-col (egaf-style-get st :text-secondary))
         (mut-col (egaf-style-get st :text-muted))
         (txt-col (egaf-style-get st :text))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (specs
          `((code :prio 6 :min 62.0
             :col (:key :code :sort-key code :title "代码" :width 62.0 :mono t
                   :color ,(lambda (_v _r _s) sec-col)))
            (name :prio 1 :min 86.0
             :col (:key :name :sort-key name :header-id mkt-scr-hdr-name :title "名称"
                   :width (:minmax 86.0 (:fr 1.05)) :weight bold))
            (pattern_label :prio 1 :min 88.0
             :col (:key :pattern_label :title "形态信号" :width (:minmax 88.0 (:fr 0.95)) :weight bold
                   :color ,(lambda (_v r s)
                             (if (plist-get r :pattern_matched)
                                 (egaf-market-ui--up-color app s)
                               (egaf-style-get s :accent)))))
            (score :prio 1 :min 52.0
             :col (:key :score :sort-key score :title "评分★" :width 52.0 :align right :mono t :weight bold
                   :format ,(lambda (v _r) (if (numberp v) (format "%d" (round v)) "—"))
                   :color ,(lambda (_v _r s) (egaf-style-get s :accent))))
            (change_pct :prio 1 :min 66.0
             :col (:key :change_pct :sort-key pct :title "涨幅" :width 66.0 :align right :mono t :weight bold
                   :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
                   :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v))))
            (last :prio 1 :min 66.0
             :col (:key :last :sort-key last :title "现价" :width 66.0 :align right :mono t :weight bold
                   :format ,(lambda (v r) (egaf-market-ui--fmt-price v (plist-get r :decimals)))
                   :color ,(lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :change_pct)))))
            (breakout_level :prio 2 :min 70.0
             :col (:key :breakout_level :sort-key brklv :title "突破颈线" :width 70.0 :align right :mono t
                   :format ,(lambda (v r) (egaf-market-ui--fmt-price v (plist-get r :decimals)))
                   :color ,(lambda (_v _r _s) up-col)))
            (stop_level :prio 3 :min 70.0
             :col (:key :stop_level :sort-key stoplv :title "防守止损" :width 70.0 :align right :mono t
                   :format ,(lambda (v r) (egaf-market-ui--fmt-price v (plist-get r :decimals)))
                   :color ,(lambda (_v _r _s) dn-col)))
            (vol_mult :prio 4 :min 64.0
             :col (:key :vol_mult :sort-key vmult :title "放量倍数" :width 64.0 :align right :mono t
                   :format ,(lambda (v _r) (if (numberp v) (format "%.2fx" v) "—"))
                   :color ,(lambda (v _r _s) (if (and (numberp v) (>= v 2.0)) up-col txt-col))))
            (turnover_pct :prio 8 :min 62.0
             :col (:key :turnover_pct :sort-key turn :title "换手%" :width 62.0 :align right :mono t
                   :format ,(lambda (v _r) (if (numberp v) (format "%.2f%%" v) "—"))
                   :color ,(lambda (v _r _s) (if (numberp v) txt-col mut-col))))
            (main_inflow :prio 7 :min 74.0
             :col (:key :main_inflow :sort-key flow :title "主力净额" :width 74.0 :align right :mono t
                   :format ,(lambda (v r)
                              (let ((fv (or v (and (numberp (plist-get r :inflow_wan))
                                                   (* (plist-get r :inflow_wan) 1e4)))))
                                (if (numberp fv) (egaf-market-ui--fmt-signed-compact fv) "—")))
                   :color ,(lambda (v r _s)
                             (let ((fv (or v (and (numberp (plist-get r :inflow_wan))
                                                  (* (plist-get r :inflow_wan) 1e4)))))
                               (if (numberp fv) (egaf-market-ui--delta-color app st fv) mut-col)))))
            (amount :prio 9 :min 72.0
             :col (:key :amount :sort-key amt :title "成交额" :width 72.0 :align right :mono t
                   :format ,(lambda (v r)
                              (let ((av (or v (and (numberp (plist-get r :amount_yi))
                                                   (* (plist-get r :amount_yi) 1e8)))))
                                (if (and (numberp av) (> av 0)) (egaf-market-ui--fmt-compact av) "—")))
                   :color ,(lambda (_v _r _s) sec-col)))
            (amplitude_pct :prio 13 :min 58.0
             :col (:key :amplitude_pct :sort-key amp :title "振幅%" :width 58.0 :align right :mono t
                   :format ,(lambda (v _r) (if (numberp v) (format "%.2f%%" v) "—"))
                   :color ,(lambda (v _r _s) (if (numberp v) txt-col mut-col))))
            (pe_ttm :prio 12 :min 62.0
             :col (:key :pe_ttm :sort-key pe :title "市盈(动)" :width 62.0 :align right :mono t
                   :format ,(lambda (v _r) (if (numberp v) (format "%.1f" v) "—"))
                   :color ,(lambda (v _r _s)
                             (cond ((not (numberp v)) mut-col)
                                   ((< v 0) dn-col)
                                   (t sec-col)))))
            (total_cap :prio 10 :min 74.0
             :col (:key :total_cap :sort-key mcap :title "总市值" :width 74.0 :align right :mono t
                   :format ,(lambda (v r)
                              (let ((tv (or v (and (numberp (plist-get r :mcap_yi))
                                                   (* (plist-get r :mcap_yi) 1e8)))))
                                (if (and (numberp tv) (> tv 0)) (egaf-market-ui--fmt-compact tv) "—")))
                   :color ,(lambda (_v _r _s) sec-col)))
            (pos_60d_pct :prio 11 :min 62.0
             :col (:key :pos_60d_pct :sort-key pos60 :title "60日分位" :width 62.0 :align right :mono t
                   :format ,(lambda (v _r) (if (numberp v) (format "%.0f%%" v) "—"))))
            (industry :prio 14 :min 72.0
             :col (:key :industry :title "所属行业" :width (:minmax 72.0 (:fr 0.85))
                   :color ,(lambda (_v _r _s) sec-col)))
            (summary :prio 5 :min 156.0
             :col (:key :summary :title "量价突破结构与箱体要素" :width (:minmax 156.0 (:fr 1.85))
                   :color ,(lambda (_v _r _s) sec-col)))
            (in_watchlist :prio 1 :min 46.0
             :col (:key :in_watchlist :title "自选" :width 46.0 :align center
                   :render
                   ,(lambda (_v r _sel s)
                      (let* ((sym (plist-get r :symbol))
                             (in-wl (egaf-market-ui--in-watchlist-p app sym)))
                        (egaf-box :width 'fill :height 'fill :align 'center :justify 'center :cursor 'hand
                                  :on-click (lambda (ev)
                                              (egaf-stop-propagation ev)
                                              (egaf-market-ui-toggle-watchlist app sym))
                          (egaf-icon (if in-wl 'star-filled 'plus) :size 12.0
                                     :color (if in-wl (if (egaf-style-get s :dark) "#fbbf24" "#d97706")
                                              (egaf-style-get s :text-muted))))))))))
         (budget (max 408.0 (- (float vw) 26.0)))
         (used-w 0.0)
         (fitted
          (let ((acc nil)
                (by-prio (sort (copy-sequence specs)
                               (lambda (a b)
                                 (< (plist-get (cdr a) :prio)
                                    (plist-get (cdr b) :prio))))))
            (dolist (sp by-prio)
              (let ((k (car sp))
                    (mw (plist-get (cdr sp) :min)))
                (when (or (= (plist-get (cdr sp) :prio) 1)
                          (<= (+ used-w mw) budget))
                  (setq used-w (+ used-w mw))
                  (push k acc))))
            acc)))
    (delq nil
          (mapcar (lambda (sp)
                    (when (memq (car sp) fitted)
                      (plist-get (cdr sp) :col)))
                  specs))))

(defun egaf-market-ui--render-screener-tab (app st vw)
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
         (pct-bkt (egaf-get app :scr-pct-bucket))
         (prev-pref (egaf-get app :screener-preview nil))
         (prev-side-p (and prev-pref (>= vw 900.0)))
         (prev-bottom-p (and prev-pref (< vw 900.0)))
         (prev-w (if prev-side-p 336.0 (float vw)))
         (table-vw (max 320.0 (- (float vw) (if prev-side-p prev-w 0.0))))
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
      ;; Row 0: Two-Stage Deterministic AI Natural Language Screener Bar
      (egaf-market-ui-render-ai-screener-bar app st vw)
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
        (when (and (stringp pct-bkt) (not (string-empty-p pct-bkt)))
          (let ((blbl (or (cdr (assoc pct-bkt
                                      '(("zt"   . "涨停")
                                        ("u5p"  . "涨停~+5%")
                                        ("u1_5" . "+5%~+1%")
                                        ("u0_1" . "+1%~0%")
                                        ("fl"   . "平盘")
                                        ("d0_1" . "0%~-1%")
                                        ("d1_5" . "-1%~-5%")
                                        ("d5p"  . "-5%~跌停")
                                        ("dt"   . "跌停")
                                        ("gt7"  . ">+7%")
                                        ("5_7"  . "+5~+7%")
                                        ("3_5"  . "+3~+5%")
                                        ("0_3"  . "0~+3%")
                                        ("flat" . "平盘")
                                        ("n0_3" . "-3~0%")
                                        ("n3_5" . "-5~-3%")
                                        ("n5_7" . "-7~-5%")
                                        ("lt7"  . "<-7%"))))
                          pct-bkt)))
            (egaf-box :id 'mkt-scr-bucket-chip :height 22.0 :padding '(0 9) :radius 4.0
                      :align 'center :justify 'center :cursor 'hand :flex-shrink 0.0
                      :bg (egaf-style-get st :accent-soft)
                      :border (list 1.0 (egaf-style-get st :accent-border))
                      :on-click (lambda (_e)
                                  (egaf-market-api-load-screener
                                   app '(:pct_bucket nil)))
              (egaf-text (format "分布区间: %s ×" blbl)
                         :size 10.5 :weight 'bold :align 'center
                         :color (egaf-style-get st :accent) :ellipsis nil))))
        (mapcar
         (lambda (p)
           (let ((k (car p)) (lbl (cdr p)))
             (funcall preset-fn (intern (format "mkt-scr-p-%s" k))
                      lbl (and (string-empty-p (or bcode ""))
                               (string-empty-p (or bname ""))
                               (equal preset k))
                      (lambda (_e)
                        (egaf-market-api-load-screener
                         app (list :preset k :board_code nil :board_name nil :pct_bucket nil))))))
         (append
          '(("all_cn"                . "全部A股")
            ("cn_inflow"             . "主力净流入")
            ("cn_gainers"            . "强势领涨榜")
            ("cn_active"             . "高成交活跃")
            ("cn_value"              . "低估高ROE")
            ("pat_bottom_breakout"   . "底部放量突破")
            ("pat_platform_breakout" . "长期平台突破")
            ("pat_ma_convergence"    . "均线多头粘合")
            ("pat_pullback_support"  . "上升缩量回踩")
            ("cn_kcb"                . "科创板")
            ("cn_cyb"                . "创业板")
            ("hk_hot"                . "港股核心")
            ("us_hot"                . "美股/中概")
            ("etf_core"              . "核心ETF")
            ("cbond"                 . "可转债双低"))
          (mapcar (lambda (e) (cons (car e) (plist-get (cdr e) :label)))
                  egaf-market--custom-screeners))))
      ;; Row 2: Multi-Factor Quantitative Filter Bar (wraps cleanly by factor group)
      (egaf-hstack :width 'fill :min-height 31.0 :padding '(4 10)
                   :gap 11.0 :row-gap 4.0 :wrap t :align 'center
                   :bg (egaf-style-get st :bg)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-market-ui--control-group
         "市值"
         (mapcar (lambda (x)
                   (funcall chip-fn (intern (format "mkt-f-mc-%s" (car x))) (cdr x)
                            (equal mcap (car x))
                            (lambda (_e) (egaf-market-api-load-screener app (list :mcap (car x))))))
                 '(("all" . "不限") ("mid" . "100-500亿") ("large" . ">500亿") ("mega" . ">1000亿")))
         :st st :label-size 10.0 :label-gap 8.0 :item-gap 2.5)
        (egaf-market-ui--meta-sep st 10.0)
        (egaf-market-ui--control-group
         "市盈"
         (mapcar (lambda (x)
                   (funcall chip-fn (intern (format "mkt-f-pe-%s" (car x))) (cdr x)
                            (equal pe (car x))
                            (lambda (_e) (egaf-market-api-load-screener app (list :pe (car x))))))
                 '(("all" . "不限") ("low" . "0-20") ("mid" . "20-45")))
         :st st :label-size 10.0 :label-gap 8.0 :item-gap 2.5)
        (egaf-market-ui--meta-sep st 10.0)
        (egaf-market-ui--control-group
         "涨跌"
         (mapcar (lambda (x)
                   (funcall chip-fn (intern (format "mkt-f-chg-%s" (car x))) (cdr x)
                            (equal chg (car x))
                            (lambda (_e) (egaf-market-api-load-screener app (list :chg (car x))))))
                 '(("all" . "全部") ("strong" . ">3%强势") ("up" . "红盘") ("down" . "回调")))
         :st st :label-size 10.0 :label-gap 8.0 :item-gap 2.5)
        (egaf-market-ui--meta-sep st 10.0)
        (egaf-market-ui--control-group
         "换手"
         (mapcar (lambda (x)
                   (funcall chip-fn (intern (format "mkt-f-turn-%s" (car x))) (cdr x)
                            (equal turn (car x))
                            (lambda (_e) (egaf-market-api-load-screener app (list :turn (car x))))))
                 '(("all" . "不限") ("active" . ">3%") ("hot" . ">8%")))
         :st st :label-size 10.0 :label-gap 8.0 :item-gap 2.5)
        (egaf-spacer)
        (when (and (string-prefix-p "pat_" preset)
                   (string-empty-p (or bcode ""))
                   (string-empty-p (or bname "")))
          (let ((scan-n (or (plist-get data :scanned_count) 0)))
            (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
              (when (> scan-n 0)
                (egaf-text (format "本地仓已扫 %d 只" scan-n)
                           :size 10.0 :font nfont
                           :color (egaf-style-get st :text-secondary)))
              (when (consp rows)
                (egaf-market-ui--chip
                 "✦ AI 复核买点"
                 :id 'mkt-scr-pat-ai :st st :filled-idle t
                 :height 21.0 :pad-x 7.5 :radius 4.0 :font-size 10.0
                 :tooltip "调用 AI 结合盘口与基本面复核前排形态突破买点与真假突破风险"
                 :on-click
                 (lambda (_e)
                   (let ((top-syms (delq nil (mapcar (lambda (r) (plist-get r :symbol))
                                                     (seq-take rows 3)))))
                     (if (>= (length top-syms) 2)
                         (egaf-market-api-ai-analyze
                          app :scope "pk" :symbols top-syms :days 120
                          :force t :open-panel t)
                       (when (car top-syms)
                         (egaf-market-api-select-symbol app (car top-syms))
                         (egaf-market-ui-open-ai app "stock" t t)))))))
              (when (consp rows)
                (egaf-market-ui--chip
                 "⚡ 突破预警推送"
                 :id 'mkt-scr-pat-push :st st :filled-idle t
                 :height 21.0 :pad-x 7.5 :radius 4.0 :font-size 10.0
                 :tooltip "一键为前 5 只高分形态标的布设突破颈线预警并推送策略清单"
                 :on-click (lambda (_e)
                             (egaf-market-api-push-pattern-alerts app 5)))))))
        (let* ((sync-run (egaf-get app :data-sync-running nil))
               (sync-prog (egaf-get app :data-sync-progress))
               (sync-pct (and sync-run sync-prog
                              (min 100 (max 0 (or (plist-get sync-prog :pct) 0)))))
               (sync-st (egaf-get app :data-sync-status))
               (needs-s (plist-get sync-st :needs_sync))
               (last-d (or (plist-get sync-st :last_sync_date) ""))
               (short-d (if (>= (length last-d) 10) (substring last-d 5 10) ""))
               (btn-lbl (cond ((numberp sync-pct) (format "↓同步中 %d%%" sync-pct))
                              (sync-run "↓数据同步中")
                              (needs-s "↓盘后待补齐")
                              ((not (string-empty-p short-d))
                               (format "✓盘后数据 %s" short-d))
                              (t "盘后数据中心"))))
          (egaf-market-ui--chip
           btn-lbl
           :id 'mkt-scr-download-btn :st st :filled-idle t
           :active sync-run :gold needs-s
           :height 21.0 :pad-x 7.5 :radius 4.0 :font-size 10.0
           :tooltip "打开盘后数据下载与维护中心 (快捷键 b)"
           :on-click (lambda (_e) (egaf-market-ui-open-data-download app))))
        (unless (equal preset "cbond")
          (egaf-market-ui--chip
           "列管理" :id 'mkt-scr-cols-btn :st st :filled-idle t
           :height 21.0 :pad-x 7.5 :radius 4.0 :font-size 10.0
           :tooltip "勾选并拖拽调整选股表通达信详细字段左右排列顺序"
           :on-click (lambda (ev) (egaf-market-ui--open-screener-columns-menu app ev))))
        (when (>= vw 520.0)
          (egaf-market-ui--chip
           "联动看图" :id 'mkt-scr-preview-btn :st st :filled-idle t
           :active (egaf-get app :screener-preview nil)
           :height 21.0 :pad-x 7.5 :radius 4.0 :font-size 10.0
           :tooltip "展开当前选中标的的联动分时 / K 线预览面板（宽屏停靠右侧，分屏/窄窗自动停靠下方）"
           :on-click (lambda (_e)
                       (let ((nxt (not (egaf-untracked (egaf-get app :screener-preview nil)))))
                         (setq egaf-market-screener-preview nxt)
                         (egaf-set app :screener-preview nxt)
                         (egaf-market-api-save-settings-async app)
                         (when nxt
                           (egaf-market-api-refresh-screener-preview app))))))
        (egaf-text (if loading "筛选中…" (format "共 %d 只标的 · 回车看K线" total))
                   :size 10.0 :font nfont :color (egaf-style-get st :text-muted) :flex-shrink 0.0))
      ;; Row 3: High-Density Sortable Screener Table (+ Linked K-Line Preview on Right or Bottom)
      (let* ((eff-rows (let ((custom (cdr (assoc preset egaf-market--custom-screeners))))
                         (if (and custom (functionp (plist-get custom :predicate)))
                             (cl-remove-if-not (plist-get custom :predicate) rows)
                           rows)))
             (q-title (cond ((and (stringp bname) (not (string-empty-p bname)))
                             (format "板块:%s" bname))
                            ((and (stringp pct-bkt) (not (string-empty-p pct-bkt)))
                             (format "区间:%s"
                                     (or (cdr (assoc pct-bkt
                                                     '(("zt"   . "涨停")
                                                       ("u5p"  . "涨停~+5%")
                                                       ("u1_5" . "+5%~+1%")
                                                       ("u0_1" . "+1%~0%")
                                                       ("fl"   . "平盘")
                                                       ("d0_1" . "0%~-1%")
                                                       ("d1_5" . "-1%~-5%")
                                                       ("d5p"  . "-5%~跌停")
                                                       ("dt"   . "跌停")
                                                       ("flat" . "平盘"))))
                                         pct-bkt)))
                            ((equal preset "all_cn") "全部A股")
                            (t (format "选股:%s" preset))))
             (render-preview-pane
              (lambda (side-p)
                (let* ((psym (or (egaf-get app :scr-selected-sym)
                                 (plist-get (car eff-rows) :symbol)
                                 (egaf-get app :selected-symbol)))
                       (pper (or (egaf-get app :scr-preview-period) "1D"))
                       (pkline (let ((kl (egaf-get app :scr-preview-kline)))
                                 (and (consp kl)
                                      (equal (plist-get kl :symbol) psym)
                                      (or (null (plist-get kl :period))
                                          (equal (plist-get kl :period) pper))
                                      kl)))
                       (prow (or (cl-find-if (lambda (r) (equal (plist-get r :symbol) psym)) eff-rows)
                                 (and psym
                                      (cl-find-if (lambda (r) (equal (plist-get r :symbol) psym))
                                                  (append (egaf-get app :watchlist)
                                                          (egaf-get app :benchmarks))))
                                 (plist-get pkline :quote)))
                       (pbars (plist-get pkline :bars))
                       (eff-prev-c (cond ((equal pper "5d")
                                          (plist-get pkline :prev_close))
                                         ((equal pper "1d")
                                          (or (plist-get pkline :prev_close)
                                              (plist-get prow :prev_close)))
                                         (t (or (plist-get pkline :prev_close)
                                                (plist-get prow :prev_close)))))
                       (up-col (egaf-market-ui--up-color app st))
                       (dn-col (egaf-market-ui--down-color app st))
                       (ppct (plist-get prow :change_pct)))
                  (egaf-vstack :key (if side-p 'scr-preview-pane 'scr-preview-bottom)
                               :id 'mkt-scr-preview-pane
                               :width (if side-p prev-w 'fill)
                               :height (if side-p 'fill 212.0)
                               :flex-shrink 0.0
                               :bg (egaf-style-get st :surface)
                               :border-left (when side-p (list 1.0 (egaf-style-get st :border)))
                               :border-top (unless side-p (list 1.0 (egaf-style-get st :border)))
                    (egaf-hstack :width 'fill :height 30.0 :padding '(0 10) :gap 6.0 :align 'center :justify 'between
                                 :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                      (egaf-hstack :gap 6.0 :align 'center :flex 1.0 :overflow 'hidden
                        (egaf-text (or (plist-get prow :name) (egaf-market-ui--short-code psym) "联动看图")
                                   :size 12.0 :weight 'bold :color (egaf-style-get st :text) :ellipsis t)
                        (when (numberp (plist-get prow :last))
                          (egaf-text (egaf-market-ui--fmt-price (plist-get prow :last) (plist-get prow :decimals))
                                     :size 11.5 :font nfont :weight 'bold
                                     :color (egaf-market-ui--delta-color app st ppct) :flex-shrink 0.0))
                        (when (numberp ppct)
                          (egaf-text (egaf-market-ui--fmt-pct ppct)
                                     :size 11.0 :font nfont :weight 'bold
                                     :color (egaf-market-ui--delta-color app st ppct) :flex-shrink 0.0)))
                      (egaf-hstack :gap 4.0 :align 'center :flex-shrink 0.0
                        (unless side-p
                          (mapcar
                           (lambda (pair)
                             (let ((pk (car pair))
                                   (plbl (cdr pair)))
                               (egaf-market-ui--chip
                                plbl :id (intern (format "mkt-scr-prev-p-%s" pk))
                                :st st :active (equal pper pk)
                                :height 20.0 :pad-x 6.5 :font-size 9.8
                                :on-click (lambda (_e)
                                            (egaf-set app :scr-preview-period pk)
                                            (egaf-market-api-refresh-screener-preview app psym pk)))))
                           '(("1d" . "分时") ("5d" . "5日") ("1D" . "日K") ("1W" . "周K") ("1M" . "月K"))))
                        (egaf-market-ui--chip
                         "看盘 ›" :id 'mkt-scr-prev-open :st st :filled-idle t
                         :height 21.0 :pad-x 7.0 :font-size 10.0
                         :on-click (lambda (_e)
                                     (when psym
                                       (egaf-market-ui-open-in-terminal-with-queue
                                        app psym q-title eff-rows))))))
                    (when side-p
                      (egaf-hstack :width 'fill :height 27.0 :padding '(0 8) :gap 3.0 :align 'center
                                   :bg (egaf-style-get st :bg-subtle)
                                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                        (mapcar
                         (lambda (pair)
                           (let ((pk (car pair))
                                 (plbl (cdr pair)))
                             (egaf-market-ui--chip
                              plbl :id (intern (format "mkt-scr-prev-p-%s" pk))
                              :st st :active (equal pper pk)
                              :height 20.0 :pad-x 7.5 :font-size 10.0
                              :on-click (lambda (_e)
                                          (egaf-set app :scr-preview-period pk)
                                          (egaf-market-api-refresh-screener-preview app psym pk)))))
                         '(("1d" . "分时") ("5d" . "5日") ("1D" . "日K") ("1W" . "周K") ("1M" . "月K")))))
                    (egaf-box :width 'fill :flex 1.0 :padding '(4 4 2 4)
                      (if (consp pbars)
                          (egaf-market-kline-chart
                           :key (format "scr-prev-kl-%s-%s" (or psym "") pper)
                           :id 'mkt-scr-preview-chart
                           :bars pbars
                           :symbol psym
                           :period pper
                           :mode (or (plist-get pkline :mode)
                                     (if (member pper '("1d" "5d")) "intraday" "candle"))
                           :prev-close eff-prev-c
                           :main-ind 'ma :sub-ind 'vol
                           :compact t :chart-w (- (if side-p prev-w (float vw)) 10.0)
                           :up-color up-col :down-color dn-col
                           :decimals (plist-get prow :decimals)
                           :flex 1.0)
                        (egaf-box :id 'mkt-scr-preview-empty :width 'fill :height 'fill :align 'center :justify 'center
                          (egaf-text (if psym
                                         (if (member pper '("1d" "5d")) "正在加载联动分时走势…" "正在加载联动 K 线…")
                                       "点击列表标的预览走势")
                                     :size 11.0 :color (egaf-style-get st :text-muted)))))
                    (when side-p
                      (egaf-hstack :width 'fill :height 24.0 :padding '(0 10) :justify 'between :align 'center
                                   :bg (egaf-style-get st :bg-subtle)
                                   :border-top (list 1.0 (egaf-style-get st :border-subtle))
                        (egaf-text (format "5日 %s"
                                           (if (numberp (plist-get prow :chg_5d))
                                               (egaf-market-ui--fmt-pct (plist-get prow :chg_5d))
                                             "—"))
                                   :size 10.0 :font nfont :color (egaf-style-get st :text-secondary))
                        (egaf-text (format "20日 %s"
                                           (if (numberp (plist-get prow :chg_20d))
                                               (egaf-market-ui--fmt-pct (plist-get prow :chg_20d))
                                             "—"))
                                   :size 10.0 :font nfont :color (egaf-style-get st :text-secondary))
                        (egaf-text (format "回撤 %s"
                                           (if (numberp (plist-get prow :dd_52w_pct))
                                               (format "%.1f%%" (plist-get prow :dd_52w_pct))
                                             "—"))
                                   :size 10.0 :font nfont :color (egaf-style-get st :text-secondary)))))))))
        (egaf-vstack :key 'scr-body-wrap :width 'fill :height 'fill :flex 1.0
          (egaf-hstack :key 'scr-body-row :width 'fill :flex 1.0
            (egaf-ui-data-table
             :key (format "scr-dt-%s-%s-%s" preset (or bcode bname "") (or pct-bkt ""))
             :id 'mkt-screener-table :scroll-id 'mkt-screener-scroll
             :flex 1.0 :row-height 31.0 :row-id :symbol :bind :scr-selected-sym
             :rows eff-rows
             :empty-title (if loading "正在拉取实时排行数据…" "暂无符合当前筛选条件的标的")
             :empty-subtitle (if loading "正在同步多市场实时报价与估值因子" "可尝试放宽市值、PE、涨跌幅或换手率条件")
             :on-scroll (lambda (&rest _)
                          (egaf-market-ui-note-table-scroll app))
             :on-select (lambda (row _id _idx)
                          (egaf-market-ui-commit-shift-preview app)
                          (when (fboundp 'egaf-market-ui-close-hover-preview-card)
                            (egaf-market-ui-close-hover-preview-card app t))
                          (let ((sym (plist-get row :symbol)))
                            (egaf-set app :scr-selected-sym sym)
                            (when (egaf-untracked (egaf-get app :screener-preview nil))
                              (egaf-market-api-refresh-screener-preview app sym))))
             :on-row-hover
             (lambda (row _id ridx entered-p &optional ev)
               (egaf-market-ui-handle-item-hover
                app (plist-get row :symbol) entered-p ev
                (list :allow-unshifted t
                      :trailing-guard-w 50.0
                      :anchor-id (intern (format "mkt-screener-table-row-%d" ridx))
                      :placement 'top-start
                      :row row
                      :on-select-fn
                      (lambda (s)
                        (egaf-market-ui-open-in-terminal-with-queue
                         app s q-title eff-rows)))))
             :on-activate (lambda (row _id _idx)
                            (egaf-market-ui-commit-shift-preview app)
                            (when (fboundp 'egaf-market-ui-close-hover-preview-card)
                              (egaf-market-ui-close-hover-preview-card app t))
                            (egaf-market-ui-open-in-terminal-with-queue
                             app (plist-get row :symbol) q-title eff-rows))
             :on-context-menu
             (lambda (ev row _id _idx)
               (egaf-market-ui-cancel-hover-select)
               (when (fboundp 'egaf-market-ui-close-hover-preview-card)
                 (egaf-market-ui-close-hover-preview-card app t))
               (let ((sym (plist-get row :symbol))
                     (nm (or (plist-get row :name) "")))
                 (egaf-ui-popup-menu
                  app ev
                  `((,(format "✦ AI 深度诊股 %s" nm)
                     ,(lambda (_e)
                        (egaf-market-api-select-symbol app sym)
                        (egaf-market-ui-open-ai app "stock" t t)))
                    (,(format "查看 %s 实时 K 线与 F5 盘口" nm)
                     ,(lambda (_e)
                        (egaf-market-ui-open-in-terminal-with-queue
                         app sym q-title eff-rows))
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
             (cond
              ((and (string-prefix-p "pat_" preset)
                    (or (null bcode) (string-empty-p bcode))
                    (or (null bname) (string-empty-p bname)))
               (egaf-market-ui--build-pattern-screener-columns app st table-vw))
              ((and (equal preset "cbond")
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
                         (egaf-icon (if in-wl 'star-filled 'plus) :size 12.0
                                    :color (if in-wl (if (egaf-style-get s :dark) "#fbbf24" "#d97706")
                                             (egaf-style-get s :text-muted)))))))))
              (t
               (egaf-market-ui--build-screener-columns app st table-vw eff-rows))))
            (when prev-side-p
              (funcall render-preview-pane t)))
          (when prev-bottom-p
            (funcall render-preview-pane nil)))))))

;;;; Workspace 3 (`f9'): Institutional Single-Stock F9 & 2-4 Stock Side-by-Side PK

(egaf-defcomponent egaf-market-pk-chart (&key series (height 196.0) key)
  "Render 2-to-4 stock normalized `%` cumulative return comparison GPU chart."
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (bg (egaf-style-get st :bg))
         (palette (list (egaf-style-get st :accent)
                        (egaf-color-legible "#f59e0b" bg 3.6)
                        (egaf-color-legible "#10b981" bg 3.6)
                        (egaf-color-legible "#ec4899" bg 3.6)))
         (hv-sig (egaf-use-signal :hv nil))
         (hv (egaf-sig-get hv-sig)))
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
                   (egaf-text (format "━ %s %s"
                                      (or (plist-get s :name) "")
                                      (egaf-market-ui--fmt-pct ret))
                              :size 10.5 :font nfont :weight 'bold :color col))))
      (egaf-vector
       :key 'pk-ret-vec :width 'fill :flex 1.0 :view-box 'pixel
       :cursor 'crosshair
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
                  (push (list :polyline :points poly :stroke col :line-width 1.75) cmds))))
             (when (and hv (>= fn 2))
               (let* ((frac (min 1.0 (max 0.0 (/ (- (car hv) pad-l) (max 1.0 pw)))))
                      (hx (+ pad-l (* pw frac)))
                      (hidx (min (1- fn) (max 0 (round (* frac (1- fn))))))
                      (hday (or (plist-get (nth hidx first-pts) :day) ""))
                      (tlines (list (list hday (egaf-style-get st :text) 'bold))))
                 (cl-loop
                  for s in series for idx from 0
                  for col = (nth (mod idx 4) palette)
                  for pts-raw = (plist-get s :points)
                  for sn = (length pts-raw)
                  when (>= sn 2) do
                  (let* ((si (min (1- sn) (max 0 (round (* frac (1- sn))))))
                         (sv (plist-get (nth si pts-raw) :pct)))
                    (when (numberp sv)
                      (push (list :circle :cx hx :cy (funcall val-y sv) :r 3.2 :fill col) cmds)
                      (setq tlines
                            (append tlines
                                    (list (list (format "━ %s %s"
                                                        (or (plist-get s :name) "")
                                                        (egaf-market-ui--fmt-pct sv))
                                                col 'bold)))))))
                 (dolist (c (egaf-market-ui--hover-tooltip-cmds
                             st hx (cdr hv) w h tlines hx pad-t (+ pad-t ph)))
                   (push c cmds)))))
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
          (egaf-market-ui--control-group
           "对比组合"
           (append
            (mapcar
             (lambda (s)
               (let* ((rmeta (cl-find s rows :test #'equal :key (lambda (r) (plist-get r :symbol))))
                      (lbl (format "%s ×" (or (plist-get rmeta :name)
                                              (egaf-market-ui--short-code s)))))
                 (egaf-market-ui--chip
                  lbl :id (intern (format "mkt-pk-rm-%s" s))
                  :st st :active t :height 22.0 :pad-x 8.5 :font-size 10.5
                  :tooltip "点击从对比组合移除"
                  :on-click (lambda (_e)
                              (if (<= (length psyms) 1)
                                  (egaf-ui-notify app "至少保留 1 只对比标的"
                                               :variant 'warning :placement 'top-center)
                                (egaf-market-api-load-pk app (remove s psyms) pdays))))))
             psyms)
            (when (< (length psyms) 4)
              (list
               (egaf-market-ui--chip
                "+ 添加股票…" :id 'mkt-pk-add :st st
                :height 22.0 :pad-x 8.5 :font-size 10.5
                :on-click
                (lambda (_e)
                  (egaf-ui-prompt
                   app
                   :title "添加多股横向对比标的"
                   :placeholder "输入股票代码、拼音或名称 (如 600519 / 00700 / NVDA / 比亚迪)…"
                   :choices '("600519" "00700" "NVDA" "002594" "510300")
                   :confirm-label "加入对比"
                   :on-submit
                   (lambda (ns)
                     (unless (string-empty-p (string-trim ns))
                       (egaf-market-api-load-pk
                        app (append psyms (list (string-trim ns))) pdays))))))))
            (when peers
              (list
               (egaf-market-ui--chip
                "填入同业前4" :id 'mkt-pk-fill-peers :st st
                :height 22.0 :pad-x 8.5 :font-size 10.5
                :on-click
                (lambda (_e)
                  (let ((ps (seq-take
                             (delq nil (mapcar (lambda (p)
                                                 (and (not (plist-get p :is_avg))
                                                      (not (string-empty-p (or (plist-get p :symbol) "")))
                                                      (plist-get p :symbol)))
                                               peers))
                             4)))
                    (when ps (egaf-market-api-load-pk app ps pdays))))))))
           :st st :label-size 10.5 :label-gap 9.0 :item-gap 5.0 :wrap t)
          (egaf-market-ui--control-group
           "区间"
           (mapcar
            (lambda (hp)
              (egaf-market-ui--chip
               (cdr hp) :id (intern (format "mkt-pk-d-%d" (car hp)))
               :st st :active (= pdays (car hp))
               :height 21.0 :pad-x 7.5 :font-size 10.0
               :on-click (lambda (_e) (egaf-market-api-load-pk app psyms (car hp)))))
            '((60 . "近3月") (120 . "近6月") (250 . "近1年") (500 . "近2年")))
           :st st :label-size 10.0 :label-gap 8.0 :item-gap 3.0))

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
  "Render 5 orthogonal, zero-duplication F9 domains and multi-stock PK."
  (let* ((sym (or (egaf-get app :selected-symbol) "sh601899"))
         (f9-mode (egaf-get app :f9-mode 'single))
         (raw-sub (egaf-get app :f9-sub 'profile))
         (f9-sub (if (memq raw-sub '(profile finance news ann reports))
                     raw-sub
                   'profile))
         (raw-f9 (egaf-get app :f9-data))
         (f9 (and (consp raw-f9)
                  (or (null (plist-get raw-f9 :symbol))
                      (equal (plist-get raw-f9 :symbol) sym))
                  raw-f9))
         (raw-br (egaf-get app :stock-brief))
         (br (or (and (consp raw-br) (equal (plist-get raw-br :symbol) sym) raw-br)
                 f9))
         (live-f5 (egaf-get app :live-f5))
         (f5 (or (and (consp live-f5) (equal (plist-get live-f5 :symbol) sym) live-f5)
                 (plist-get f9 :f5)))
         (loading (egaf-get app :f9-loading nil))
         (nfont (egaf-market-ui--num-font st))
         (ov (plist-get f9 :overview))
         (q (or (plist-get f9 :quote) (plist-get (egaf-get app :kline) :quote)))
         (fins (plist-get f9 :financials))
         (segs (plist-get f9 :segments))
         (shs (plist-get f9 :shareholders))
         (hcnt (plist-get f9 :holder_count))
         (ffdays (plist-get f9 :capital_flow_days))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (in-wl (egaf-market-ui--in-watchlist-p app sym)))
    (egaf-vstack :key 'f9-view :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :bg)
      ;; Top Company Identity, Mode Switcher & Quick Switch Header
      (egaf-hstack :id 'mkt-f9-header
                   :width 'fill :min-height 46.0 :padding '(7 14)
                   :gap 10.0 :row-gap 6.0 :wrap t :align 'center
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-ui-segmented
         '((single "单股")
           (pk     "对比"))
         :bind :f9-mode
         :on-change (lambda (nxt)
                      (egaf-set app :f9-mode nxt)
                      (when (and (eq nxt 'pk) (null (egaf-untracked (egaf-get app :pk-data))))
                        (egaf-market-api-load-pk app)))
         :id 'mkt-f9-mode-tabs :height 26.0
         :item-width 58.0)
        (egaf-hstack :gap 8.0 :row-gap 4.0 :wrap t :align 'center
          (egaf-text (or (plist-get ov :name) (plist-get q :name) sym)
                     :size 15.0 :weight 'bold :color (egaf-style-get st :text) :ellipsis nil)
          (egaf-text (egaf-market-ui--short-code sym)
                     :size 11.5 :font nfont :color (egaf-style-get st :text-muted) :ellipsis nil)
          (when (and (plist-get ov :industry) (not (string-empty-p (plist-get ov :industry))))
            (list
             (egaf-market-ui--meta-sep st 11.5)
             (egaf-market-ui--meta-label (plist-get ov :industry)
                                         :id 'mkt-f9-ind-badge :variant 'accent
                                         :size 11.0 :weight 'medium :style st))))
        (when (and (eq f9-mode 'single) (>= vw 920.0) (plist-get ov :org_name))
          (egaf-text (plist-get ov :org_name) :size 11.0
                     :color (egaf-style-get st :text-muted) :ellipsis t))
        (egaf-spacer)
        (egaf-hstack :gap 6.0 :row-gap 4.0 :wrap t :align 'center
          (egaf-market-ui--chip
           (if (eq f9-mode 'pk) "AI 横向裁决" "AI 财报诊股")
           :id 'mkt-f9-ai :st st
           :active (egaf-get app :ai-streaming nil)
           :dot (egaf-get app :ai-streaming nil)
           :height 25.0 :pad-x 9.0 :radius 4.5 :font-size 10.5
           :tooltip (if (eq f9-mode 'pk)
                        "基于当前 12 维真实对比矩阵生成多股风格定位与横向胜出裁决"
                      "结合 F9 财务增速、历史三年估值分位与实时盘口筹码生成深度诊股")
           :on-click (lambda (_e)
                       (egaf-market-ui-open-ai
                        app (if (eq f9-mode 'pk) "pk" "stock") t t)))
          (egaf-market-ui--chip
           "投研档案"
           :id 'mkt-f9-dossier :st st
           :height 25.0 :pad-x 9.0 :radius 4.5 :font-size 10.5
           :tooltip "一键生成包含 K线/F5/F9/估值/公告/持仓 的结构化 Org 档案"
           :on-click (lambda (_e)
                       (when (fboundp 'egaf-market-export-dossier)
                         (funcall 'egaf-market-export-dossier sym))))
          (egaf-market-ui--chip
           (if in-wl "★ 已自选" "+ 加自选")
           :id 'mkt-f9-star :st st :active in-wl :gold t
           :height 25.0 :pad-x 9.5 :radius 4.5 :font-size 10.5
           :on-click (lambda (_e) (egaf-market-ui-toggle-watchlist app sym)))
          (egaf-ui-button "‹ 返回看盘"
                       :id 'mkt-f9-back :variant 'secondary :size 'xs
                       :on-click (lambda (_e) (egaf-set app :tab 'terminal)))))
      ;; Orthogonal 5-Domain Single-Stock Navigation Bar (Zero Duplication!)
      (when (eq f9-mode 'single)
        (egaf-hstack :id 'mkt-f9-subbar
                     :width 'fill :min-height 33.0 :padding '(4 14)
                     :gap 6.0 :row-gap 4.0 :wrap t :align 'center
                     :bg (egaf-style-get st :bg-subtle)
                     :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
          (mapcar
           (lambda (it)
             (let ((sk (car it))
                   (slbl (cdr it)))
               (egaf-market-ui--chip
                slbl
                :id (intern (format "mkt-f9-sub-%s" sk))
                :st st :active (eq f9-sub sk)
                :height 23.0 :pad-x 10.5 :radius 4.0 :font-size 10.6
                :on-click
                (lambda (_e)
                  (egaf-set app :f9-sub sk)
                  (egaf-market-api-load-f9 app sym)
                  (when (eq sk 'profile)
                    (egaf-market-api-load-stock-brief app sym))))))
           '((profile . "公司资料")
             (finance . "财务估值")
             (news    . "个股资讯")
             (ann     . "公司公告")
             (reports . "券商研报")))
          (egaf-spacer)
          (when (>= vw 900.0)
            (egaf-text
             (pcase f9-sub
               ('finance "核心估值矩阵 · 三年 PE/PB 分位带 · 多期财务明细 · 同业估值 PK")
               ('news    "单股财经资讯与深度报道 · 点击卡片原生浮层阅读全文")
               ('ann     "交易所权威披露公告 · 五类筛选与 PDF 原文直达")
               ('reports "卖方机构评级覆盖、盈利一致预期与研报正文精读")
               (_        "工商简介 · 所属板块一二三级/地域/概念/指数 · 主营构成 · 十大流通股东与北向 ETF"))
             :size 10.0 :color (egaf-style-get st :text-muted) :ellipsis t))))
      ;; Switch between Single-Stock F9 Body & Multi-Stock Side-by-Side PK Body
      (if (eq f9-mode 'pk)
          (egaf-market-ui--render-f9-pk-body app st vw)
        (if (and loading (null f9))
            (egaf-box :width 'fill :flex 1.0 :align 'center :justify 'center
              (egaf-text (format "正在拉取 %s F9 深度资料、财务报表与研报公告数据…" sym)
                         :size 12.5 :color (egaf-style-get st :text-muted)))
          (egaf-scroll :key 'f9-scroll :id 'mkt-f9-scroll :scroll-id 'mkt-f9-scroll
                       :width 'fill :flex 1.0 :padding '(10 14)
            (pcase f9-sub
              ;; Domain 1: `公司资料' — Dual Top-Aligned Waterfall Columns (Zero Blank Void!)
              ('profile
               (let* ((f9-north (or (plist-get f9 :northbound) (plist-get br :northbound)))
                      (f9-funds (or (plist-get f9 :fund_holders) (plist-get br :fund_holders)))
                      (has-bds (or (consp (plist-get br :industry_boards))
                                   (consp (plist-get br :region_boards))
                                   (consp (plist-get br :concept_boards))
                                   (consp (plist-get br :index_boards))
                                   (consp (plist-get br :boards))
                                   (and (stringp (plist-get f5 :industry))
                                        (not (string-empty-p (plist-get f5 :industry))))))
                      (survey-card
                       (egaf-vstack :id 'mkt-f9-profile-card :width 'fill :padding '(10 12) :gap 7.0 :radius 4.0
                                    :bg (egaf-style-get st :surface)
                                    :border (list 1.0 (egaf-style-get st :border))
                         (egaf-hstack :width 'fill :justify 'between :align 'center :wrap t :gap 8.0
                           (egaf-text (or (plist-get ov :org_name) (plist-get ov :name) sym)
                                      :size 12.5 :weight 'bold :color (egaf-style-get st :text))
                           (egaf-text (format "市场 %s · 上市 %s · 员工 %s人"
                                              (or (plist-get ov :market) "—")
                                              (if (string-empty-p (or (plist-get ov :list_date) "")) "—" (plist-get ov :list_date))
                                              (if (plist-get ov :employees) (number-to-string (plist-get ov :employees)) "—"))
                                      :size 10.0 :color (egaf-style-get st :text-muted)))
                         (egaf-hstack :width 'fill :gap 18.0 :row-gap 5.0 :wrap t :align 'center
                           (mapcar
                            (lambda (kv)
                              (egaf-hstack :gap 6.0 :align 'center
                                (egaf-text (car kv) :size 10.0 :color (egaf-style-get st :text-muted) :ellipsis nil)
                                (egaf-text (cdr kv) :size 10.5 :weight 'medium :color (egaf-style-get st :text) :ellipsis nil)))
                            `(("行业"   . ,(let ((s (or (plist-get ov :industry) ""))) (if (string-empty-p s) "—" s)))
                              ("地区"   . ,(let ((s (or (plist-get ov :region) ""))) (if (string-empty-p s) "—" s)))
                              ("董事长" . ,(let ((s (or (plist-get ov :chairman) ""))) (if (string-empty-p s) "—" s)))
                              ("总经理" . ,(let ((s (or (plist-get ov :president) ""))) (if (string-empty-p s) "—" s)))
                              ,@(when (not (string-empty-p (or (plist-get ov :website) "")))
                                  `(("官网" . ,(plist-get ov :website)))))))
                         (egaf-text (if (string-empty-p (or (plist-get ov :profile) ""))
                                        "暂无公司主营业务简介披露。"
                                      (plist-get ov :profile))
                                    :size 10.8 :max-lines 6 :color (egaf-style-get st :text-secondary) :wrap t)))
                      (boards-card
                       (cond
                        (has-bds
                         (egaf-vstack :id 'mkt-f9-boards-card :width 'fill :padding '(10 12) :gap 8.0 :radius 4.0
                                      :bg (egaf-style-get st :surface)
                                      :border (list 1.0 (egaf-style-get st :border))
                           (egaf-market-ui-render-board-hierarchy
                            app st br f5 (cond ((>= vw 1180.0) 4)
                                               ((>= vw 760.0) 3)
                                               (t 2)))))
                        ((or loading (egaf-get app :brief-loading nil))
                         (egaf-vstack :id 'mkt-f9-boards-card :width 'fill :padding '(10 12) :gap 6.0 :radius 4.0
                                      :bg (egaf-style-get st :surface)
                                      :border (list 1.0 (egaf-style-get st :border))
                           (egaf-text "所属板块" :size 11.5 :weight 'bold :color (egaf-style-get st :text))
                           (egaf-text "正在同步所属行业、地域、概念与核心指数…"
                                      :size 10.2 :color (egaf-style-get st :text-muted))))))
                      (pair-row-p (and (>= vw 920.0) segs shs))
                      (segments-card
                       (when segs
                         (egaf-vstack :width 'fill :height (when pair-row-p 'fill)
                                      :padding '(10 12) :gap 6.5 :radius 4.0
                                      :bg (egaf-style-get st :surface)
                                      :border (list 1.0 (egaf-style-get st :border))
                           (egaf-text (if (equal (plist-get (car segs) :kind) "重仓")
                                          "ETF 前十大重仓成分股与净值占比"
                                        "主营业务收入与毛利率构成")
                                      :size 12.0 :weight 'bold :color (egaf-style-get st :text))
                           (mapcar
                            (lambda (sg)
                              (let ((rp (float (or (plist-get sg :ratio_pct) 0.0)))
                                    (rev (plist-get sg :revenue_yi))
                                    (gm (plist-get sg :gross_margin)))
                                (egaf-vstack :width 'fill :gap 2.5
                                  (egaf-hstack :width 'fill :justify 'between :gap 8.0
                                    (egaf-text (format "[%s] %s" (or (plist-get sg :kind) "业务") (or (plist-get sg :name) ""))
                                               :size 10.8 :color (egaf-style-get st :text) :flex 1.0 :ellipsis t)
                                    (egaf-text (if (numberp rev)
                                                   (format "%.1f亿 (%.1f%%)%s"
                                                           rev rp
                                                           (if (numberp gm) (format " · 毛利 %.1f%%" gm) ""))
                                                 (format "占比 %.2f%%" rp))
                                               :size 10.2 :font nfont :color (egaf-style-get st :text-secondary) :flex-shrink 0.0))
                                  (egaf-hstack :width 'fill :height 4.5 :radius 2.0 :overflow 'hidden
                                               :bg (egaf-style-get st :track)
                                    (egaf-box :flex (max 0.02 (/ rp 100.0)) :height 'fill :bg (egaf-style-get st :accent))
                                    (egaf-box :flex (max 0.01 (- 1.0 (/ rp 100.0))) :height 'fill)))))
                            (seq-take segs 8)))))
                      (holders-card
                       (when shs
                         (let ((sh-tracks (if (>= vw 1180.0)
                                              '(22.0 (:minmax 110.0 (:fr 1.6)) (:minmax 60.0 (:fr 0.72))
                                                (:minmax 66.0 (:fr 0.82)) (:minmax 54.0 (:fr 0.70))
                                                (:minmax 66.0 (:fr 0.82)))
                                            '(22.0 (:minmax 100.0 (:fr 1.6)) (:minmax 54.0 (:fr 0.72))
                                              (:minmax 66.0 (:fr 0.85))))))
                           (egaf-vstack :width 'fill :height (when pair-row-p 'fill)
                                        :padding '(10 12) :gap 5.0 :radius 4.0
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
                             (egaf-vstack :width 'fill :gap 0.0
                               (egaf-grid :cols sh-tracks :gap 6.0 :width 'fill :height 22.0
                                          :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                                 (append
                                  (list (egaf-text "#" :size 10.0 :color (egaf-style-get st :text-muted) :valign 'middle)
                                        (egaf-text "股东名称" :size 10.0 :color (egaf-style-get st :text-muted) :valign 'middle))
                                  (when (>= vw 1180.0)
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
                                    (egaf-grid :cols sh-tracks :gap 6.0 :width 'fill :height 23.5
                                               :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
                                      (append
                                       (list
                                        (egaf-text (format "%d." (or (plist-get s :rank) 0))
                                                   :size 10.2 :font nfont :color (egaf-style-get st :text-muted) :valign 'middle)
                                        (egaf-text (or (plist-get s :name) "") :size 10.8
                                                   :color (egaf-style-get st :text) :valign 'middle :ellipsis t))
                                       (when (>= vw 1180.0)
                                         (list
                                          (egaf-text (let ((tp (or (plist-get s :type) "")))
                                                       (if (string-empty-p tp) "流通股" tp))
                                                     :size 9.8 :align 'right :color (egaf-style-get st :text-muted)
                                                     :valign 'middle :ellipsis t)
                                          (egaf-text (if (plist-get s :shares_wan)
                                                         (format "%.1f" (plist-get s :shares_wan))
                                                       "—")
                                                     :size 10.2 :font nfont :align 'right
                                                     :color (egaf-style-get st :text-secondary) :valign 'middle)))
                                       (list
                                        (egaf-text (if (plist-get s :ratio_pct) (format "%.2f%%" (plist-get s :ratio_pct)) "—")
                                                   :align 'right :size 10.2 :font nfont :weight 'bold
                                                   :color (egaf-style-get st :text) :valign 'middle)
                                        (egaf-text chg-s
                                                   :align 'right :size 10.2 :font nfont :color chg-col
                                                   :valign 'middle :ellipsis t))))))
                                (seq-take shs 10)))))))
                      (inst-card
                       (when (or f9-north (consp f9-funds))
                         (let* ((fd-cols (cond ((>= vw 1120.0) 4)
                                               ((>= vw 620.0) 2)
                                               (t 1)))
                                (fd-items (seq-take f9-funds 8))
                                (fd-rows
                                 (let ((rest fd-items)
                                       (acc nil))
                                   (while rest
                                     (let* ((chunk (seq-take rest fd-cols))
                                            (cn (length chunk)))
                                       (setq rest (nthcdr fd-cols rest))
                                       (push
                                        (egaf-grid :cols (make-list cn '(:fr 1)) :gap 6.0 :width 'fill
                                          (mapcar
                                           (lambda (fd)
                                             (let* ((fsym (or (plist-get fd :symbol) ""))
                                                    (fnm (or (plist-get fd :name) ""))
                                                    (fpct (plist-get fd :change_pct))
                                                    (nav-r (plist-get fd :nav_ratio_pct))
                                                    (tradable (not (string-empty-p fsym))))
                                               (egaf-hstack :key (format "f9-fd-%s" (or (plist-get fd :code) fnm))
                                                            :height 25.0 :padding '(0 8) :gap 5.0 :radius 3.5
                                                            :justify 'between :align 'center
                                                            :cursor (when tradable 'hand)
                                                            :bg (egaf-style-get st :bg-subtle)
                                                            :border (list 1.0 (egaf-style-get st :border-subtle))
                                                            :hover (when tradable (list :bg (egaf-style-get st :surface-hover)))
                                                            :on-click (when tradable
                                                                        (lambda (_e)
                                                                          (egaf-set app :tab 'terminal)
                                                                          (egaf-market-api-select-symbol app fsym)))
                                                 (egaf-text fnm :size 10.0 :color (egaf-style-get st :text) :flex 1.0 :ellipsis t)
                                                 (when (numberp nav-r)
                                                   (egaf-text (format "%.2f%%" nav-r)
                                                              :size 9.5 :font nfont :color (egaf-style-get st :text-muted)))
                                                 (when (numberp fpct)
                                                   (egaf-text (egaf-market-ui--fmt-pct fpct)
                                                              :size 9.8 :font nfont :weight 'bold
                                                              :color (egaf-market-ui--delta-color app st fpct))))))
                                           chunk))
                                        acc)))
                                   (nreverse acc))))
                           (egaf-vstack :width 'fill :padding '(10 12) :gap 6.5 :radius 4.0
                                        :bg (egaf-style-get st :surface)
                                        :border (list 1.0 (egaf-style-get st :border))
                             (egaf-hstack :width 'fill :justify 'between :align 'center :wrap t :gap 6.0
                               (egaf-text "沪深港通北向持股与重仓场内 ETF / 基金"
                                          :size 12.0 :weight 'bold :color (egaf-style-get st :text))
                               (when f9-north
                                 (egaf-text (format "%s %s · 变化 %s"
                                                    (or (plist-get f9-north :channel) "北向")
                                                    (if (plist-get f9-north :ratio_pct)
                                                        (format "%.2f%%" (plist-get f9-north :ratio_pct))
                                                      "—")
                                                    (or (plist-get f9-north :change_text) "—"))
                                            :size 10.2 :font nfont :weight 'medium
                                            :color (egaf-style-get st :accent) :ellipsis t)))
                             (when fd-rows
                               (egaf-vstack :width 'fill :gap 5.0 fd-rows))))))
                      (mid-row
                       (cond
                        (pair-row-p
                         (egaf-grid :cols '((:fr 1.0) (:fr 1.06)) :gap 10.0 :width 'fill
                           segments-card holders-card))
                        ((or segments-card holders-card)
                         (egaf-vstack :width 'fill :gap 10.0
                           (delq nil (list segments-card holders-card)))))))
                 ;; Symmetric 4-tier flush rows -> zero bottom-left / bottom-right empty notch voids!
                 (egaf-vstack :width 'fill :gap 10.0
                   (delq nil (list survey-card mid-row boards-card inst-card)))))

              ;; Domain 2: `财务估值' — 8-Metric Strip + Equal-Height GPU Charts + 12-Col Table + Peer PK
              ('finance
               (let* ((fund (plist-get br :fundamentals))
                      (ps-v (or (plist-get f5 :ps_ttm) (plist-get fund :ps_ttm)))
                      (div-v (or (plist-get f5 :div_yield) (plist-get fund :div_yield)))
                      (has-vband (consp (plist-get (plist-get f9 :valuation_band) :series)))
                      (charts
                       (delq nil
                             (list
                              (when has-vband
                                (egaf-market-f9-val-band-chart
                                 :key 'f9-val-band :band (plist-get f9 :valuation_band)
                                 :height 172.0))
                              (when fins
                                (egaf-market-f9-bar-chart
                                 :key 'f9-rev-chart :title "营业总收入 & 同比趋势 (亿)"
                                 :items fins :val-key :revenue_yi :yoy-key :rev_yoy
                                 :height 172.0
                                 :bar-color (egaf-style-get st :accent)
                                 :line-color (egaf-color-legible "#eab308" (egaf-style-get st :bg) 3.8)
                                 :up-color up-col :down-color dn-col))
                              (when fins
                                (egaf-market-f9-bar-chart
                                 :key 'f9-np-chart :title "归母净利润 & 同比趋势 (亿)"
                                 :items fins :val-key :profit_yi :yoy-key :profit_yoy
                                 :height 172.0
                                 :bar-color up-col
                                 :line-color (egaf-color-legible "#38bdf8" (egaf-style-get st :bg) 3.8)
                                 :up-color up-col :down-color dn-col))
                              (when (and (not has-vband) ffdays)
                                (egaf-market-f9-bar-chart
                                 :key 'f9-ff-chart :title "近 15 日主力净流入 (万元)"
                                 :items (reverse ffdays) :val-key :main_wan :signed-p t
                                 :height 172.0
                                 :bar-color up-col :up-color up-col :down-color dn-col))))))
                 (egaf-vstack :width 'fill :gap 10.0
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
                       ("市销率PS" . ,(if (numberp ps-v) (format "%.2f" ps-v) "—"))
                       ("股息(TTM)" . ,(if (numberp div-v) (format "%.2f%%" div-v) "—"))
                       ("加权ROE"  . ,(if (plist-get ov :roe) (format "%.2f%%" (plist-get ov :roe)) "—"))
                       ("资产负债" . ,(if (plist-get ov :debt_ratio) (format "%.2f%%" (plist-get ov :debt_ratio)) "—")))))
                   ;; 2. Equal-Height 172dp GPU Valuation Band & Revenue/Profit Growth Row
                   (when charts
                     (egaf-grid
                      :cols (if (< vw 860.0)
                                '((:fr 1))
                              (make-list (max 1 (length charts)) '(:fr 1)))
                      :gap 10.0 :width 'fill
                      charts))
                   ;; 3. Full-Width 12-Column Multi-Period Financial Report Table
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
                           (egaf-text (cond ((equal (plist-get ov :market) "US") "单位: 亿美元 / 每股美元")
                                            ((equal (plist-get ov :market) "HK") "单位: 亿港元 / 每股港元")
                                            (t "单位: 亿元 / 每股元"))
                                      :size 10.0 :color (egaf-style-get st :text-muted)))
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
                   ;; 4. Full-Width Industry Peer Valuation & Profitability PK Table (`同业对比 PK')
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
                          peers)))))))

              ;; Domain 3: `个股资讯'
              ('news
               (egaf-vstack :id 'mkt-f9-news-card :width 'fill :padding '(12 14) :radius 4.0
                            :bg (egaf-style-get st :surface)
                            :border (list 1.0 (egaf-style-get st :border))
                 (egaf-market-ui-render-stock-news-panel app st sym (>= vw 860.0))))

              ;; Domain 4: `公司公告'
              ('ann
               (egaf-vstack :id 'mkt-f9-ann-card :width 'fill :padding '(12 14) :radius 4.0
                            :bg (egaf-style-get st :surface)
                            :border (list 1.0 (egaf-style-get st :border))
                 (egaf-market-ui-render-stock-ann-panel app st sym (>= vw 900.0))))

              ;; Domain 5: `券商研报'
              ('reports
               (egaf-vstack :id 'mkt-f9-reports-card :width 'fill :padding '(12 14) :radius 4.0
                            :bg (egaf-style-get st :surface)
                            :border (list 1.0 (egaf-style-get st :border))
                 (egaf-market-ui-render-stock-reports-panel app st sym (>= vw 860.0)))))))))))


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
         '((industry "行业")
           (concept  "概念"))
         :bind :boards-sub
         :on-change (lambda (nxt)
                      (egaf-set app :boards-sub nxt)
                      (egaf-market-api-load-boards app (symbol-name nxt)))
         :id 'mkt-boards-tabs :height 26.0 :item-width 58.0)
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
        :flex 1.0 :row-height 30.0 :row-id :code :bind :board-selected-code
        :rows sectors
        :empty-title "正在同步行业与概念板块数据…"
        :empty-subtitle "点击任意板块色块或列表行可穿透查看成分股"
        :on-scroll (lambda (&rest _)
                     (egaf-market-ui-note-table-scroll app))
        :on-row-hover
        (lambda (row _id ridx entered-p &optional ev)
          (let ((lsym (plist-get row :leader_symbol)))
            (when (and (stringp lsym) (not (string-empty-p lsym)))
              (egaf-market-ui-handle-item-hover
               app lsym entered-p ev
               (list :allow-unshifted 'preview-only
                     :anchor-id (intern (format "mkt-sectors-table-row-%d" ridx))
                     :placement 'left-start
                     :row (list :symbol lsym
                                :name (or (plist-get row :leader) lsym)
                                :industry (plist-get row :name)
                                :change_pct (plist-get row :leader_change_pct)))))))
        :on-activate (lambda (row _id _idx) (funcall drill-fn row))
        :columns
        `((:key :name :title "板块名称 (回车看成分股)" :width (:minmax 96.0 (:fr 1.25)) :weight medium)
          (:key :change_pct :sort-key pct :title "涨跌幅" :width (:minmax 68.0 (:fr 0.84)) :align right :mono t :weight bold
           :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
           :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
          (:key :amount_yi :sort-key amt :title "成交/涨跌" :width (:minmax 74.0 (:fr 0.90)) :align right :mono t :hide-below 980
           :format ,(lambda (v r)
                      (cond
                       ((and (numberp v) (> v 0)) (format "%.1f亿" v))
                       ((or (plist-get r :up_count) (plist-get r :down_count))
                        (format "↑%d/↓%d" (or (plist-get r :up_count) 0) (or (plist-get r :down_count) 0)))
                       (t "—"))))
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
         (last-pt (car (last series)))
         (hv-sig (egaf-use-signal :hv nil))
         (hv (egaf-sig-get hv-sig)))
    (egaf-vstack :key (or key 'macro-yield-chart) :width 'fill :height height
                 :padding '(8 12) :gap 4.0 :radius 4.0
                 :bg (egaf-style-get st :surface)
                 :border (list 1.0 (egaf-style-get st :border))
      (egaf-hstack :width 'fill :justify 'between :align 'center :gap 8.0 :wrap t
        (egaf-text "中美国债 10 年期基准收益率走势对比 (%)" :size 11.5 :weight 'bold
                   :color (egaf-style-get st :text))
        (egaf-hstack :gap 12.0 :align 'center
          (egaf-text (format "━ 中国10Y %.3f%%" (or (plist-get last-pt :cn10y) 0.0))
                     :size 10.5 :font nfont :weight 'bold :color cn-col)
          (egaf-text (format "━ 美国10Y %.2f%%" (or (plist-get last-pt :us10y) 0.0))
                     :size 10.5 :font nfont :weight 'bold :color us-col)))
      (egaf-vector
       :key 'macro-yield-vec :width 'fill :flex 1.0 :view-box 'pixel
       :cursor 'crosshair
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
                 (push (list :polyline :points (nreverse us-pts) :stroke us-col :line-width 1.7) cmds))
               (when hv
                 (let* ((frac (min 1.0 (max 0.0 (/ (- (car hv) pad-l) (max 1.0 pw)))))
                        (idx (min (1- n) (max 0 (round (* frac (1- n))))))
                        (pt (nth idx series))
                        (hx (+ pad-l (* pw (/ (float idx) (float (1- n))))))
                        (cv (plist-get pt :cn10y))
                        (uv (plist-get pt :us10y))
                        (sp (plist-get pt :spread_bp)))
                   (when (numberp cv) (push (list :circle :cx hx :cy (funcall val-y cv) :r 3.2 :fill cn-col) cmds))
                   (when (numberp uv) (push (list :circle :cx hx :cy (funcall val-y uv) :r 3.2 :fill us-col) cmds))
                   (dolist (c (egaf-market-ui--hover-tooltip-cmds
                               st hx (cdr hv) w h
                               (delq nil
                                     (list (list (or (plist-get pt :date) (plist-get pt :day) "") (egaf-style-get st :text) 'bold)
                                           (when (numberp cv) (list (format "中国10Y: %.4f%%" cv) cn-col 'bold))
                                           (when (numberp uv) (list (format "美国10Y: %.3f%%" uv) us-col 'bold))
                                           (when (numberp sp) (list (format "中美利差: %+d bp" sp) muted 'normal))))
                               hx pad-t (+ pad-t ph)))
                     (push c cmds))))))
           (nreverse cmds)))))))

(defun egaf-market-ui--render-review-tab (app st vw)
  "Render `复盘/数据' workspace across 7 institutional sub-views."
  (let* ((sub (egaf-get app :review-sub 'telegraph))
         (only-imp (egaf-get app :review-only-imp nil))
         (loading (egaf-get app :review-loading nil))
         (raw-data (egaf-get app :review-data))
         (data (and (consp raw-data)
                    (or (null (plist-get raw-data :kind))
                        (equal (plist-get raw-data :kind) (symbol-name sub)))
                    raw-data))
         (nfont (egaf-market-ui--num-font st))
         (up-col (egaf-market-ui--up-color app st))
         (dn-col (egaf-market-ui--down-color app st))
         (jump-sym
          (lambda (sym &optional qrows qlabel)
            (when (and (stringp sym) (not (string-empty-p sym)))
              (if (consp qrows)
                  (egaf-market-ui-open-in-terminal-with-queue app sym qlabel qrows)
                (egaf-set app :tab 'terminal)
                (egaf-market-api-select-symbol app sym))))))
    (egaf-vstack :key 'review-view :width 'fill :height 'fill :flex 1.0
                 :bg (egaf-style-get st :bg)
      ;; Sub-Navigation Bar (wrap-safe at all widths 400..1480px)
      (egaf-hstack :width 'fill :min-height 34.0 :padding '(4 12)
                   :gap 10.0 :row-gap 5.0 :wrap t :align 'center :justify 'between
                   :bg (egaf-style-get st :surface)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-ui-segmented
         '((telegraph "电报")
           (hotlist   "人气榜")
           (radar     "精灵")
           (limitup   "涨停")
           (lhb       "龙虎榜")
           (margin    "两融")
           (capital   "大宗")
           (calendar  "业绩")
           (macro     "宏观"))
         :bind :review-sub
         :on-change (lambda (nxt)
                      (egaf-set app :review-sub nxt)
                      (egaf-market-api-load-review
                       app (symbol-name nxt)
                       (and (eq nxt 'hotlist)
                            (egaf-untracked (egaf-get app :hotlist-market "cn")))
                       (and (eq nxt 'hotlist)
                            (egaf-untracked (egaf-get app :hotlist-rank-type "hot")))))
         :id 'mkt-review-tabs :height 26.0 :item-width (if (< vw 740.0) nil 50.0))
        (egaf-hstack :gap 6.0 :row-gap 4.0 :wrap t :align 'center
          (when (eq sub 'telegraph)
            (egaf-ui-input
             :bind :review-tele-query :id 'mkt-rev-tele-query
             :width (if (< vw 560.0) 110.0 162.0)
             :height 26.0 :radius 4.5 :font-size 11.0 :padding '(0 9)
             :placeholder "搜关键词/标的…"))
          (when (eq sub 'telegraph)
            (egaf-market-ui--chip
             "只看重要" :id 'mkt-rev-only-imp :st st
             :active only-imp :dot t
             :dot-color (egaf-style-get st :warning)
             :height 24.0 :pad-x 8.5 :radius 4.5 :font-size 10.5
             :on-click (lambda (_e) (egaf-update app :review-only-imp #'not))))
          (when (and (not (eq sub 'telegraph)) (stringp (plist-get data :date))
                     (not (string-empty-p (plist-get data :date))))
            (egaf-market-ui--meta-label (format "交易日 %s" (plist-get data :date))
                                        :variant 'muted :size 10.5 :font nfont :style st))
          (egaf-market-ui--chip
           "AI 主线复盘"
           :id 'mkt-rev-ai :st st
           :active (and (egaf-get app :ai-streaming nil)
                        (equal (egaf-get app :ai-scope) "review"))
           :height 24.0 :pad-x 8.5 :radius 4.5 :font-size 10.5
           :tooltip "汇总当日两市 11 档涨跌广度、连板梯队与 7x24 电报生成 AI 主线复盘"
           :on-click (lambda (_e) (egaf-market-ui-open-ai app "review" t t)))
          (egaf-market-ui--chip
           "盘后日报"
           :id 'mkt-rev-daily-org :st st
           :height 24.0 :pad-x 8.5 :radius 4.5 :font-size 10.5
           :tooltip "一键汇总广度、板块、实盘盈亏与预警历史为结构化 Org 盘后日报"
           :on-click (lambda (_e)
                       (when (fboundp 'egaf-market-daily-review)
                         (funcall 'egaf-market-daily-review))))
          (egaf-market-ui--chip
           (if loading "刷新中…" "刷新")
           :id 'mkt-rev-refresh :st st
           :height 24.0 :pad-x 8.5 :radius 4.5 :font-size 10.5
           :on-click (lambda (_e)
                       (egaf-market-api-load-review
                        app (symbol-name sub)
                        (and (eq sub 'hotlist)
                             (egaf-untracked (egaf-get app :hotlist-market "cn")))
                        (and (eq sub 'hotlist)
                             (egaf-untracked (egaf-get app :hotlist-rank-type "hot")))
                        t)))))
      ;; Body per Sub-View
      (pcase sub
        ('hotlist
         (let* ((hmkt (or (egaf-get app :hotlist-market) "cn"))
                (hrank (or (egaf-get app :hotlist-rank-type) "hot"))
                (hrows (or (plist-get data :rows) (egaf-get app :hotlist-rows)))
                (zt-n (or (plist-get data :limit_up_count) 0))
                (soar-n (or (plist-get data :soar_count) 0))
                (top-sec (or (plist-get data :top_sector) ""))
                (mkt-lbl (or (cdr (assoc hmkt '(("cn" . "A股") ("hk" . "港股") ("us" . "美股")))) "A股"))
                (rank-lbl (if (equal hrank "soar") "飙升榜" "人气总榜")))
           (egaf-vstack :key 'rev-hotlist :width 'fill :height 'fill :flex 1.0
             (egaf-hstack :width 'fill :min-height 34.0 :padding '(5 12)
                          :gap 10.0 :row-gap 5.0 :wrap t :align 'center :justify 'between
                          :bg (egaf-style-get st :bg-subtle)
                          :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
               (egaf-hstack :gap 10.0 :row-gap 4.0 :wrap t :align 'center
                 (egaf-market-ui--control-group
                  "人气市场"
                  (cl-loop
                   for pair in '(("cn" . "A股热榜")
                                 ("hk" . "港股热榜")
                                 ("us" . "美股热榜"))
                   collect
                   (let ((mk (car pair))
                         (mlbl (cdr pair)))
                     (egaf-market-ui--chip
                      mlbl :id (intern (format "mkt-hotlist-mkt-%s" mk))
                      :st st :active (equal hmkt mk)
                      :height 22.0 :pad-x 8.5 :radius 4.0 :font-size 10.5
                      :on-click (lambda (_e)
                                  (egaf-set app :hotlist-market mk)
                                  (egaf-market-api-load-review app "hotlist" mk hrank)))))
                  :st st :label-size 10.0 :label-gap 8.0 :item-gap 3.0)
                 (egaf-market-ui--meta-sep st 11.0)
                 (egaf-market-ui--control-group
                  "榜单维度"
                  (cl-loop
                   for pair in '(("hot"  . "人气总榜")
                                 ("soar" . "飙升榜"))
                   collect
                   (let ((rk (car pair))
                         (rlbl (cdr pair)))
                     (egaf-market-ui--chip
                      rlbl :id (intern (format "mkt-hotlist-rank-%s" rk))
                      :st st :active (equal hrank rk)
                      :height 22.0 :pad-x 8.5 :radius 4.0 :font-size 10.5
                      :on-click (lambda (_e)
                                  (egaf-set app :hotlist-rank-type rk)
                                  (egaf-market-api-load-review app "hotlist" hmkt rk)))))
                  :st st :label-size 10.0 :label-gap 8.0 :item-gap 3.0))
               (egaf-hstack :gap 8.0 :align 'center :wrap t
                 (when (> zt-n 0)
                   (egaf-text (format "涨停 %d 家" zt-n)
                              :size 10.3 :font nfont :weight 'bold :color up-col))
                 (when (> soar-n 0)
                   (egaf-text (format "飙升 %d 家" soar-n)
                              :size 10.3 :font nfont :color (egaf-style-get st :accent)))
                 (when (not (string-empty-p top-sec))
                   (egaf-text (format "主线 %s" top-sec)
                              :size 10.3 :weight 'medium
                              :color (egaf-style-get st :text-secondary)))
                 (egaf-text (format "东财%s%s · 本地归档快照" mkt-lbl rank-lbl)
                            :size 10.2 :color (egaf-style-get st :text-muted))))
             (egaf-ui-data-table
              :key (format "hotlist-dt-%s-%s" hmkt hrank)
              :id 'mkt-hotlist-table :scroll-id 'mkt-hotlist-scroll
              :flex 1.0 :row-height 31.0 :row-id :symbol :rows hrows
              :empty-title (if loading "正在同步实时人气热榜…" "暂无人气热榜数据")
              :empty-subtitle "汇总全市场资金关注度、排名晋升与实时盘口强度"
              :on-scroll (lambda (&rest _)
                           (egaf-market-ui-note-table-scroll app))
              :on-row-hover
              (lambda (row _id ridx entered-p &optional ev)
                (egaf-market-ui-handle-item-hover
                 app (plist-get row :symbol) entered-p ev
                 (list :allow-unshifted 'preview-only
                       :trailing-guard-w 54.0
                       :anchor-id (intern (format "mkt-hotlist-table-row-%d" ridx))
                       :placement 'top-start
                       :row row
                       :on-select-fn
                       (lambda (s)
                         (funcall jump-sym s hrows
                                  (format "%s:%s" rank-lbl mkt-lbl))))))
              :on-activate (lambda (row _id _idx)
                             (funcall jump-sym (plist-get row :symbol) hrows
                                      (format "%s:%s" rank-lbl mkt-lbl)))
              :columns
              `((:key :rank :sort-key rank :title "热度" :width 52.0 :align center :mono t :weight bold
                 :format ,(lambda (v _r) (if (numberp v) (format "#%d" (round v)) "—"))
                 :color ,(lambda (v _r s)
                           (if (and (numberp v) (<= v 3))
                               up-col
                             (egaf-style-get s :text-secondary))))
                (:key :rank_change :sort-key rchg :title "升降" :width 64.0 :align right :mono t
                 :hide-below 540
                 :format ,(lambda (v _r)
                            (cond ((not (numberp v)) "—")
                                  ((> v 0) (format "↑%d" (round v)))
                                  ((< v 0) (format "↓%d" (abs (round v))))
                                  (t "持平")))
                 :color ,(lambda (v _r s)
                           (cond ((not (numberp v)) (egaf-style-get s :text-muted))
                                 ((> v 0) up-col)
                                 ((< v 0) dn-col)
                                 (t (egaf-style-get s :text-muted)))))
                (:key :code :title "代码" :width (:minmax 66.0 (:fr 0.74)) :mono t :hide-below 600
                 :color ,(lambda (_v _r s) (egaf-style-get s :text-secondary)))
                (:key :name :title "热门标的" :width (:minmax 92.0 (:fr 1.12)) :weight bold)
                (:key :last :sort-key last :title "现价" :width (:minmax 72.0 (:fr 0.86)) :align right :mono t :weight bold
                 :format ,(lambda (v r) (egaf-market-ui--fmt-price v (plist-get r :decimals)))
                 :color ,(lambda (_v r _s) (egaf-market-ui--delta-color app st (plist-get r :change_pct))))
                (:key :change_pct :sort-key pct :title "涨跌幅" :width (:minmax 72.0 (:fr 0.86)) :align right :mono t :weight bold
                 :format ,(lambda (v _r) (egaf-market-ui--fmt-pct v))
                 :color ,(lambda (v _r _s) (egaf-market-ui--delta-color app st v)))
                (:key :turnover_pct :sort-key turn :title "换手%" :width (:minmax 66.0 (:fr 0.78)) :align right :mono t :hide-below 680
                 :format ,(lambda (v _r) (if (numberp v) (format "%.2f%%" v) "—")))
                (:key :amount :sort-key amt :title "成交额" :width (:minmax 78.0 (:fr 0.92)) :align right :mono t :hide-below 620
                 :format ,(lambda (v _r)
                            (if (and (numberp v) (> v 0))
                                (egaf-market-ui--fmt-compact v)
                              "—"))
                 :color ,(lambda (_v _r s) (egaf-style-get s :text-secondary)))
                (:key :industry :title "所属板块" :width (:minmax 84.0 (:fr 0.96)) :hide-below 780
                 :color ,(lambda (_v _r s) (egaf-style-get s :text-secondary)))
                (:key :tag :title "热度驱动 / 标签" :width (:minmax 120.0 (:fr 1.45)) :hide-below 860
                 :color ,(lambda (_v _r s) (egaf-style-get s :text-muted)))
                (:key :in_watchlist :title "自选" :width 52.0 :align center
                 :render
                 ,(lambda (_v r _sel s)
                    (let* ((sym (plist-get r :symbol))
                           (in-wl (egaf-market-ui--in-watchlist-p app sym)))
                      (egaf-box :width 'fill :height 'fill :align 'center :justify 'center :cursor 'hand
                                :on-click (lambda (ev)
                                            (egaf-stop-propagation ev)
                                            (egaf-market-ui-toggle-watchlist app sym))
                        (egaf-icon (if in-wl 'star-filled 'plus) :size 12.0
                                   :color (if in-wl (if (egaf-style-get s :dark) "#fbbf24" "#d97706")
                                            (egaf-style-get s :text-muted))))))))))))
        ('radar
         (let* ((rscope (egaf-get app :radar-scope "all"))
                (rcat (egaf-get app :radar-category "all"))
                (ritems (or (plist-get data :items) (egaf-get app :radar-items)))
                (bull-n (or (plist-get data :bull_count)
                            (cl-count-if (lambda (x) (plist-get x :bull)) ritems)))
                (bear-n (or (plist-get data :bear_count)
                            (- (length ritems) bull-n)))
                (big-n (or (plist-get data :big_order_count)
                           (cl-count-if (lambda (x) (equal (plist-get x :category) "big_order"))
                                        ritems))))
           (egaf-vstack :key 'rev-radar :width 'fill :height 'fill :flex 1.0
             (egaf-hstack :width 'fill :min-height 34.0 :padding '(5 12)
                          :gap 10.0 :row-gap 5.0 :wrap t :align 'center
                          :bg (egaf-style-get st :bg-subtle)
                          :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
               (egaf-market-ui--control-group
                "监控范围"
                (cl-loop
                 for pair in '(("all"       . "全市场精灵")
                               ("watchlist" . "自选与持仓异动"))
                 collect
                 (let ((sk (car pair))
                       (slbl (cdr pair)))
                   (egaf-market-ui--chip
                    slbl :id (intern (format "mkt-rev-rscope-%s" sk))
                    :st st :active (equal rscope sk)
                    :height 22.0 :pad-x 8.5 :radius 4.0 :font-size 10.5
                    :on-click (lambda (_e)
                                (egaf-set app :radar-scope sk)
                                (egaf-market-api-load-review app "radar")))))
                :st st :label-size 10.0 :label-gap 8.0 :item-gap 3.0)
               (egaf-market-ui--meta-sep st 11.0)
               (egaf-market-ui--control-group
                "异动类型"
                (cl-loop
                 for pair in '(("all"       . "全部异动")
                               ("big_order" . "大单主买主卖")
                               ("surge"     . "急速拉升跳水")
                               ("limit"     . "封开涨跌停"))
                 collect
                 (let ((ck (car pair))
                       (clbl (cdr pair)))
                   (egaf-market-ui--chip
                    clbl :id (intern (format "mkt-rev-rcat-%s" ck))
                    :st st :active (equal rcat ck)
                    :height 22.0 :pad-x 8.5 :radius 4.0 :font-size 10.5
                    :on-click (lambda (_e)
                                (egaf-set app :radar-category ck)
                                (egaf-market-api-load-review app "radar")))))
                :st st :label-size 10.0 :label-gap 8.0 :item-gap 3.0)
               (egaf-spacer)
               (egaf-hstack :gap 10.0 :align 'center :flex-shrink 0.0
                 (egaf-text (format "多头异动 %d" bull-n)
                            :size 10.5 :font nfont :weight 'bold :color up-col)
                 (egaf-market-ui--meta-sep st 10.0)
                 (egaf-text (format "空头异动 %d" bear-n)
                            :size 10.5 :font nfont :weight 'bold :color dn-col)
                 (egaf-market-ui--meta-sep st 10.0)
                 (egaf-text (format "大单 %d 笔" big-n)
                            :size 10.5 :font nfont
                            :color (egaf-style-get st :text-secondary))))
             (egaf-ui-data-table
              :key (format "radar-dt-%s-%s" rscope rcat)
              :id 'mkt-radar-table :scroll-id 'mkt-radar-scroll
              :flex 1.0 :row-height 30.0 :row-id :id :rows ritems
              :empty-title (if loading "正在同步主力监控精灵实时异动流…" "当前筛选条件下暂无主力异动")
              :empty-subtitle "盘中实时捕获大笔主买/主卖、火箭发射、快速反弹与封开涨跌停；回车直达 K 线"
              :on-activate (lambda (row _id _idx)
                             (funcall jump-sym (plist-get row :symbol) ritems "异动精灵"))
              :columns
              `((:key :time :title "异动时间" :width (:minmax 78.0 (:fr 0.80)) :mono t)
                (:key :code :title "代码" :width (:minmax 68.0 (:fr 0.72)) :mono t :hide-below 540)
                (:key :name :title "异动标的" :width (:minmax 92.0 (:fr 1.10)) :weight bold)
                (:key :tag :title "精灵信号" :width (:minmax 88.0 (:fr 0.95)) :weight bold
                 :color ,(lambda (_v r _s) (if (plist-get r :bull) up-col dn-col)))
                (:key :detail :title "单笔手数 / 成交价 / 幅度明细" :width (:minmax 140.0 (:fr 1.65)) :align right :mono t :weight bold
                 :color ,(lambda (_v r _s) (if (plist-get r :bull) up-col dn-col)))
                (:key :in_watchlist :title "自选" :width 56.0 :align center
                 :render
                 ,(lambda (_v r _sel s)
                    (let* ((sym (plist-get r :symbol))
                           (in-wl (egaf-market-ui--in-watchlist-p app sym)))
                      (egaf-box :width 'fill :height 'fill :align 'center :justify 'center :cursor 'hand
                                :on-click (lambda (ev)
                                            (egaf-stop-propagation ev)
                                            (egaf-market-ui-toggle-watchlist app sym))
                        (egaf-icon (if in-wl 'star-filled 'plus) :size 12.0
                                   :color (if in-wl (if (egaf-style-get s :dark) "#fbbf24" "#d97706")
                                            (egaf-style-get s :text-muted))))))))))))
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
              :empty-title (if loading "正在同步涨停与连板数据…" "当前交易日暂无涨停池数据")
              :empty-subtitle (if loading "正在拉取涨停封单与连板晋级梯队" "盘中及收盘后自动更新当日涨停明细")
              :on-scroll (lambda (&rest _)
                           (egaf-market-ui-note-table-scroll app))
              :on-row-hover
              (lambda (row _id ridx entered-p &optional ev)
                (egaf-market-ui-handle-item-hover
                 app (plist-get row :symbol) entered-p ev
                 (list :allow-unshifted 'preview-only
                       :anchor-id (intern (format "mkt-limitup-table-row-%d" ridx))
                       :placement 'top-start
                       :row row
                       :on-select-fn
                       (lambda (s) (funcall jump-sym s rows "涨停连板池")))))
              :on-activate (lambda (row _id _idx)
                             (funcall jump-sym (plist-get row :symbol) rows "涨停连板池"))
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
            :empty-title (if loading "正在同步龙虎榜数据…" "当前交易日暂无龙虎榜数据")
            :empty-subtitle (if loading "正在拉取机构与营业部净买明细" "通常于交易日收盘后 16:30 起披露")
            :on-scroll (lambda (&rest _)
                         (egaf-market-ui-note-table-scroll app))
            :on-row-hover
            (lambda (row _id ridx entered-p &optional ev)
              (egaf-market-ui-handle-item-hover
               app (plist-get row :symbol) entered-p ev
               (list :allow-unshifted 'preview-only
                     :anchor-id (intern (format "mkt-lhb-table-row-%d" ridx))
                     :placement 'top-start
                     :row row
                     :on-select-fn
                     (lambda (s) (funcall jump-sym s rows "龙虎榜")))))
            :on-activate (lambda (row _id _idx)
                           (funcall jump-sym (plist-get row :symbol) rows "龙虎榜"))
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
              :empty-title (if loading "正在同步两融资金数据…" "暂无两融统计数据")
              :empty-subtitle "点击右上角刷新可重试拉取两市融资融券余额"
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
               :empty-title (if loading "正在同步大宗交易明细…" "暂无大宗交易数据")
               :empty-subtitle "通常于交易日盘后披露大宗折溢价成交"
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
               :empty-title (if loading "正在同步股东增减持公告…" "暂无股东变动记录")
               :empty-subtitle "点击右上角刷新可重试拉取最新产业资本动向"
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
            :empty-title (if loading "正在同步业绩预告日历…" "暂无最新业绩预告")
            :empty-subtitle "财报季自动汇总预增、扭亏与变动原因"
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
              :empty-title (if loading "正在同步全球宏观与汇率行情…" "暂无宏观行情数据")
              :empty-subtitle "包含离岸人民币、黄金原油、外盘指数与中美国债收益率"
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
                (tquery (downcase (string-trim (or (egaf-get app :review-tele-query "") ""))))
                (imp-items (if only-imp
                               (cl-remove-if-not (lambda (it) (plist-get it :important)) all-items)
                             all-items))
                (items (if (string-empty-p tquery)
                           imp-items
                         (cl-remove-if-not
                          (lambda (it)
                            (let ((hay (downcase
                                        (concat (or (plist-get it :title) "") " "
                                                (or (plist-get it :body) "") " "
                                                (or (plist-get it :source) "") " "
                                                (mapconcat (lambda (e)
                                                             (format "%s %s"
                                                                     (or (plist-get e :name) "")
                                                                     (or (plist-get e :symbol) "")))
                                                           (plist-get it :related_entities) " ")))))
                              (string-match-p (regexp-quote tquery) hay)))
                          imp-items))))
           (egaf-scroll :key 'mkt-telegraph-scroll :id 'mkt-telegraph-scroll
                        :scroll-id 'mkt-telegraph-scroll
                        :scroll-wrap (egaf-get app :scroll-wrap nil)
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
                         (rents (or (plist-get it :related_entities)
                                    (mapcar (lambda (rs)
                                              (list :symbol rs :name (egaf-market-ui--short-code rs)))
                                            (or (plist-get it :related_symbols)
                                                (and (stringp (plist-get it :symbol))
                                                     (not (string-empty-p (plist-get it :symbol)))
                                                     (list (plist-get it :symbol))))))))
                    (egaf-vstack :key (format "tele-%d" idx)
                                 :width 'fill :padding '(9 12) :gap 5.0 :radius 4.0
                                 :bg (egaf-style-get st :surface)
                                 :border (list 1.0 (if imp
                                                       (egaf-color-alpha up-col 0.42)
                                                     (egaf-style-get st :border)))
                      (egaf-hstack :width 'fill :gap 8.0 :wrap t :align 'center
                        (egaf-text tm :size 10.5 :font nfont :weight 'bold
                                   :color (if imp up-col (egaf-style-get st :text-muted))
                                   :ellipsis nil)
                        (egaf-text src :size 10.0 :color (egaf-style-get st :text-muted))
                        (when (not (string-empty-p tit))
                          (egaf-text tit :size 12.0 :weight 'bold
                                     :color (if imp up-col (egaf-style-get st :text))
                                     :wrap t))
                        (egaf-spacer)
                        (when rents
                          (egaf-hstack :gap 4.0 :wrap t :align 'center
                            (mapcar
                             (lambda (ent)
                               (let ((rs (plist-get ent :symbol))
                                     (rnm (or (plist-get ent :name)
                                              (egaf-market-ui--short-code (plist-get ent :symbol)))))
                                 (egaf-market-ui--chip
                                  (format "↗ %s" rnm)
                                  :st st :filled-idle t :height 19.0 :pad-x 6.5 :font-size 9.5
                                  :tooltip (format "直达 %s (%s) 看盘 K 线" rnm rs)
                                  :on-click (lambda (_e) (funcall jump-sym rs)))))
                             rents))))
                      (when (and (not (string-empty-p bdy)) (not (equal bdy tit)))
                        (egaf-text bdy :size 11.5 :max-lines 4 :wrap t
                                   :color (egaf-style-get st :text-secondary)))))))))))))))


(provide 'egaf-market-ui-research)
;;; egaf-market-ui-research.el ends here
