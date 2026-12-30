;;; egaf-market-ui-options.el --- Multi-market Options T-Matrix, IV Smile, OI Wall & Payoff workstation -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal UI module for `egaf-market': Multi-market Options T-Matrix, IV Smile, OI Wall & Payoff workstation.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egaf-market-api)
(require 'egaf-market-ui-core)
(require 'egaf-market-ui-ai)
(require 'egaf-market-chart)

;;;; Component 3: Options IV Smile & Squarified Sector Treemap

(egaf-defcomponent egaf-market-iv-smile-chart (&key rows atm-strike selected-strike
                                                    up-color down-color (height 136.0) key)
  "Render Call & Put Implied Volatility Smile curves across strikes."
  (ignore atm-strike)
  (let* ((st (egaf-use-style))
         (nfont (egaf-market-ui--num-font st))
         (call-col up-color)
         (put-col down-color)
         (hv-sig (egaf-use-signal :hv nil))
         (hv (egaf-sig-get hv-sig)))
    (egaf-vstack
     :key (or key 'iv-smile) :id 'mkt-iv-smile-chart :width 'fill :flex 1.0 :height height :padding '(6 12 8 12) :gap 4.0
     :bg (egaf-style-get st :bg)
     (egaf-hstack :width 'fill :height 16.0 :gap 10.0 :justify 'between :align 'center :dom-ignore t
       (egaf-text "隐含波动率微笑曲线 (IV Smile)" :size 11.0 :weight 'bold
                  :color (egaf-style-get st :text-secondary) :ellipsis t)
       (egaf-hstack :gap 12.0 :align 'center :flex-shrink 0.0
         (egaf-text "━ Call IV" :size 10.5 :color call-col :ellipsis nil)
         (egaf-text "━ Put IV" :size 10.5 :color put-col :ellipsis nil)))
     (egaf-vector
      :key 'iv-smile-vec :width 'fill :flex 1.0 :view-box 'pixel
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
                (push (list :polyline :points (nreverse p-pts) :stroke put-col :line-width 1.6) cmds))
              (when hv
                (let* ((frac (min 1.0 (max 0.0 (/ (- (car hv) pad-l) (max 1.0 pw)))))
                       (idx (min (1- n) (max 0 (round (* frac (1- n))))))
                       (r (nth idx rows))
                       (hx (funcall idx-x idx))
                       (k (plist-get r :strike))
                       (civ (plist-get r :C_iv))
                       (piv (plist-get r :P_iv)))
                  (when (and (numberp civ) (> civ 0.1) (< civ 250.0))
                    (push (list :circle :cx hx :cy (funcall iv-y civ) :r 3.2 :fill call-col) cmds))
                  (when (and (numberp piv) (> piv 0.1) (< piv 250.0))
                    (push (list :circle :cx hx :cy (funcall iv-y piv) :r 3.2 :fill put-col) cmds))
                  (dolist (c (egaf-market-ui--hover-tooltip-cmds
                              st hx (cdr hv) w h
                              (list (list (format "行权价 %g" (or k 0)) (egaf-style-get st :text) 'bold)
                                    (list (format "Call IV: %s" (if (numberp civ) (format "%.2f%%" civ) "—")) call-col 'bold)
                                    (list (format "Put  IV: %s" (if (numberp piv) (format "%.2f%%" piv) "—")) put-col 'bold))
                              hx pad-t (+ pad-t ph)))
                    (push c cmds))))))
          (nreverse cmds)))))))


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
         (nfont (egaf-market-ui--num-font st))
         (hv-sig (egaf-use-signal :hv nil))
         (hv (egaf-sig-get hv-sig)))
    (egaf-vstack
     :key (or key 'opt-oi-wall) :id 'mkt-opt-oi-chart :width 'fill :flex 1.0 :height height :padding '(6 12 8 12) :gap 4.0
     :bg (egaf-style-get st :bg)
     (egaf-hstack :width 'fill :height 16.0 :gap 10.0 :justify 'between :align 'center :dom-ignore t
       (egaf-text "各行权价持仓墙分布与最大痛点 (Call/Put OI Wall & Max Pain)"
                  :size 11.0 :weight 'bold :color (egaf-style-get st :text-secondary) :ellipsis t)
       (egaf-hstack :gap 10.0 :align 'center :flex-shrink 0.0
         (when (numberp max-pain)
           (egaf-text (format "◆ 最大痛点 %g" max-pain)
                      :size 10.5 :font nfont :weight 'bold
                      :color (egaf-style-get st :warning)))
         (egaf-text "■ 认购持仓" :size 10.0 :color up-color)
         (egaf-text "■ 认沽持仓" :size 10.0 :color down-color)))
     (egaf-vector
      :key 'opt-oi-vec :width 'fill :flex 1.0 :view-box 'pixel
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
                       cmds)))
              (when hv
                (let* ((idx (min (1- n) (max 0 (floor (/ (- (car hv) pad-l) (max 1.0 step))))))
                       (r (nth idx rows))
                       (hx (+ pad-l (* idx step) (* 0.5 step)))
                       (coi (or (plist-get r :C_oi) 0))
                       (poi (or (plist-get r :P_oi) 0)))
                  (dolist (c (egaf-market-ui--hover-tooltip-cmds
                              st hx (cdr hv) w h
                              (list (list (format "行权价 %g" (or (plist-get r :strike) 0)) (egaf-style-get st :text) 'bold)
                                    (list (format "认购持仓: %s" (egaf-market-ui--fmt-compact coi)) up-color 'bold)
                                    (list (format "认沽持仓: %s" (egaf-market-ui--fmt-compact poi)) down-color 'bold))
                              hx pad-t (+ pad-t ph)))
                    (push c cmds))))))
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
         (nsamp 72)
         (hv-sig (egaf-use-signal :hv nil))
         (hv (egaf-sig-get hv-sig)))
    (egaf-vector
     :key (or key 'opt-payoff-vec) :id 'mkt-opt-payoff-vec
     :width 'fill :height height :flex 1.0 :view-box 'pixel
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
                       cmds)))
             (when hv
               (let* ((frac (min 1.0 (max 0.0 (/ (- (car hv) pad-l) (max 1.0 pw)))))
                      (idx (min nsamp (max 0 (round (* frac nsamp)))))
                      (sp (aref spots idx))
                      (ep (aref exp-vals idx))
                      (mp (aref mid-vals idx))
                      (hx (funcall px-x sp)))
                 (push (list :circle :cx hx :cy (funcall pnl-y ep) :r 3.5 :fill (egaf-style-get st :accent)) cmds)
                 (push (list :circle :cx hx :cy (funcall pnl-y mp) :r 3.0 :fill mid-col) cmds)
                 (dolist (c (egaf-market-ui--hover-tooltip-cmds
                             st hx (cdr hv) w h
                             (list (list (format "标的价格 %s" (egaf-market-ui--fmt-price sp)) (egaf-style-get st :text) 'bold)
                                   (list (format "到期损益: %s" (egaf-market-ui--fmt-money ep t 0))
                                         (if (>= ep 0.0) up-color down-color) 'bold)
                                   (list (format "中期损益: %s" (egaf-market-ui--fmt-money mp t 0))
                                         mid-col 'normal))
                             hx pad-t (+ pad-t ph)))
                   (push c cmds))))))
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
        (egaf-hstack :gap 5.0 :align 'center :flex-shrink 0.0
          (egaf-market-ui--chip
           "AI 期权策略" :id 'mkt-opt-ai-btn :st st
           :active (and (egaf-market-ui-ai-visible-p app vw)
                        (equal (egaf-get app :ai-scope) "options"))
           :height 22.0 :pad-x 8.0 :radius 4.0 :font-size 10.0
           :tooltip "对比平值隐波 IV 与标的 HV20、Max Pain 与 Greeks，推荐最优期权策略组合"
           :on-click (lambda (_e)
                       (egaf-market-api-ai-analyze
                        app :scope "options" :open-panel t)))
          (egaf-market-ui--chip
           "搜期权标的…" :id 'mkt-opt-custom :st st
           :height 22.0 :pad-x 8.0 :radius 4.0 :font-size 10.0
           :tooltip "输入任意美股/ETF或国内期权代码 (如 MSFT / AMD / BABA / COIN / GLD / 159915 / mo)"
           :on-click
           (lambda (_e)
             (egaf-ui-prompt
              app
              :title "切换期权链标的"
              :placeholder "输入期权标的代码 (如 510050 / 510300 / 159915 / MSFT / NVDA / GLD / mo)…"
              :choices '("510050" "510300" "159915" "588000" "NVDA" "AAPL" "TSLA")
              :confirm-label "加载期权链"
              :on-submit
              (lambda (u)
                (unless (string-empty-p (string-trim u))
                  (egaf-market-api-load-options app (string-trim u) nil))))))))

      ;; Row 2: Complete Expiration Dates (zero truncation!) + Chain Telemetry
      (egaf-hstack :width 'fill :min-height 29.0 :padding '(4 10)
                   :gap 8.0 :row-gap 4.0 :wrap t :align 'center
                   :bg (egaf-style-get st :bg)
                   :border-bottom (list 1.0 (egaf-style-get st :border-subtle))
        (egaf-market-ui--control-group
         "到期"
         (mapcar
          (lambda (ex)
            (let ((act (equal ex cur-exp)))
              (egaf-market-ui--chip
               (format "%s" ex)
               :key (format "exp-%s" ex) :id (intern (format "mkt-exp-%s" ex))
               :st st :active act :font nfont
               :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 10.0
               :on-click (lambda (_e) (egaf-market-api-load-options app cur-u ex)))))
          expiries)
         :st st :label-size 10.0 :label-gap 8.0 :item-gap 3.0 :wrap t)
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
                   :gap 10.0 :row-gap 4.0 :wrap t :align 'center :justify 'between
                   :bg (egaf-style-get st :bg)
                   :border-bottom (list 1.0 (egaf-style-get st :border))
        (egaf-hstack :gap 10.0 :row-gap 3.0 :wrap t :align 'center
          (egaf-market-ui--control-group
           "视图"
           (mapcar
            (lambda (cm)
              (egaf-market-ui--chip
               (cdr cm) :id (intern (format "mkt-opt-cm-%s" (car cm)))
               :st st :active (eq col-mode (car cm))
               :height 20.0 :pad-x 7.5 :radius 3.5 :font-size 10.0
               :on-click (lambda (_e) (egaf-set app :opt-col-mode (car cm)))))
            '((standard . "标准全景 (报价/买卖/量仓)")
              (greeks   . "全希腊字母 (Δ/Γ/Θ/Vega)")
              (value    . "价值与杠杆 (内在/时间/溢价/杠杆)")))
           :st st :label-size 10.0 :label-gap 8.0 :item-gap 2.5 :wrap t)
          (egaf-box :width 1.0 :height 14.0 :bg (egaf-style-get st :border-subtle))
          (egaf-market-ui--control-group
           "档位"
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
              (all    . ,(format "全部(%d)" n-all))))
           :st st :label-size 10.0 :label-gap 8.0 :item-gap 2.5))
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
       :empty-title (if loading "正在同步期权 T 型报价链…" "当前到期日暂无可用合约")
       :empty-subtitle (if loading "正在计算隐含波动率曲面与希腊字母" "可切换其他到期日或上方标的品种")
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
              `(:key :strike :title ,(if (< vw 540.0) "行权价" "CALL ◂ 行权价 ▸ PUT")
                :width ,(if (< vw 540.0) 92.0 144.0) :align center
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
              (:key :C_bid :title "购·买/卖" :width (:minmax 108.0 (:fr 1.24)) :align right :mono t :hide-below 1260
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
              (:key :P_bid :title "沽·买/卖" :width (:minmax 108.0 (:fr 1.24)) :align right :mono t :hide-below 1260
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
           '((smile    "波动率")
             (oi       "持仓墙")
             (strategy "策略")
             (kline    "K线"))
           :bind :opt-dock-sub
           :on-change (lambda (nxt)
                        (egaf-set app :opt-dock-sub nxt)
                        (when (eq nxt 'kline)
                          (egaf-market-api-load-option-kline app sel-row sel-side))
                        (when (and (eq nxt 'strategy)
                                   (null (egaf-untracked (egaf-get app :opt-legs))))
                          (egaf-market-ui-opt-apply-preset app 'bull-call)))
           :id 'mkt-opt-dock-tabs :height 22.0 :font-size 10.5
           :item-width (if (< vw 560.0) nil 58.0))
          (cond
           ((eq dock-sub 'strategy)
            (let ((cur-pr (egaf-get app :opt-strategy-preset 'bull-call)))
              (egaf-hstack :gap 3.0 :row-gap 3.0 :wrap t :align 'center
                (mapcar
                 (lambda (sp)
                   (egaf-market-ui--chip
                    (cdr sp) :id (intern (format "mkt-opt-sp-%s" (car sp)))
                    :st st :active (eq cur-pr (car sp))
                    :height 20.0 :pad-x 6.5 :radius 3.5 :font-size 9.5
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
                   (egaf-hstack :width 'fill :gap 8.0 :wrap t :align 'center
                     (mapcar
                      (lambda (lg)
                        (let ((ls (plist-get lg :side))
                              (ld (plist-get lg :dir))
                              (lk (plist-get lg :strike)))
                          (egaf-market-ui--meta-label
                           (format "%s%s %g"
                                   (if (eq ld 'short) "-" "+")
                                   (cond ((eq ls 'stock) "现货")
                                         ((eq ls 'put) "沽")
                                         (t "购"))
                                   (or lk 0))
                           :variant (if (eq ld 'short) 'warning 'accent)
                           :size 10.5 :font nfont :weight 'bold :style st)))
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


(provide 'egaf-market-ui-options)
;;; egaf-market-ui-options.el ends here
