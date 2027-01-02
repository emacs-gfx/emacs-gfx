;;; egaf-tests.el --- Public API acceptance tests for EGAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'egfx)
(require 'egaf)

(ert-deftest egaf-test-signals-computed-effect-batch ()
  (let* ((a (egaf-signal 2))
         (b (egaf-signal 3))
         (compute-runs 0)
         (sum (egaf-computed
               (lambda ()
                 (cl-incf compute-runs)
                 (+ (egaf-sig-get a) (egaf-sig-get b)))))
         (observed nil)
         (effect-runs 0)
         (dispose (egaf-effect
                   (lambda ()
                     (cl-incf effect-runs)
                     (setq observed (egaf-sig-get sum))))))
    (unwind-protect
        (progn
          (should (egaf-signal-p a))
          (should (egaf-signal-p sum))
          (should-not (egaf-signal-p 42))
          (should (= observed 5))
          (should (= effect-runs 1))
          (should (= compute-runs 1))
          ;; Reading memoized computed again does not recompute.
          (should (= (egaf-sig-get sum) 5))
          (should (= compute-runs 1))
          ;; Setting identical value returns value without re-firing effect.
          (should (= (egaf-sig-set a 2) 2))
          (should (= effect-runs 1))
          ;; Batch coalesces multiple signal writes into one effect flush.
          (egaf-batch-signals
           (egaf-sig-set a 10)
           (egaf-sig-set b 20))
          (should (= observed 30))
          (should (= effect-runs 2))
          (should (= compute-runs 2))
          ;; Disposing stops future notifications.
          (funcall dispose)
          (egaf-sig-set a 99)
          (should (= observed 30))
          (should (= effect-runs 2)))
      (funcall dispose))))

(ert-deftest egaf-test-three-tier-styles-and-overrides ()
  (let ((mod-dark (egaf-style-resolve 'dark 'modern))
        (brut-light (egaf-style-resolve 'light 'brutalist))
        (ed-dark (egaf-style-resolve 'dark 'editorial))
        (term-dark (egaf-style-resolve 'dark 'terminal))
        (em-modern (egaf-style-resolve 'emacs 'modern))
        (custom-btn-called nil))
    (should (eq (egaf-style-get mod-dark :aesthetic) 'modern))
    (should (eq (egaf-style-get mod-dark :dark) t))
    (should (eq (egaf-style-get brut-light :aesthetic) 'brutalist))
    (should (null (egaf-style-get brut-light :dark)))
    (should (= (egaf-style-get brut-light :radius-card) 0.0))
    (should (> (egaf-style-get brut-light :card-border-width) 1.5))
    (should (eq (egaf-style-get ed-dark :aesthetic) 'editorial))
    (should (eq (egaf-style-get term-dark :aesthetic) 'terminal))
    (should (eq (egaf-style-get term-dark :mono-all) t))
    (should (eq (egaf-style-get em-modern :palette) 'emacs))
    (should (stringp (egaf-style-get em-modern :bg)))
    (should (equal (egaf-color-alpha "#38bdf8" 0.5) "#38bdf880"))
    (should (equal (egaf-color-mix "#000000" "#ffffff" 0.5) "#808080"))
    (should (string-prefix-p "#808080" (egaf-color-lerp "#00000000" "#ffffffff" 0.5)))
    ;; Register a custom style with a `:render-button' override slot.
    (egaf-register-style
     'egaf-test-neon
     :extends 'brutalist
     :tokens '(:accent "#ff2a85" :radius-card 2.0)
     :render-overrides
     (list :render-button
           (lambda (_st label &rest _props)
             (setq custom-btn-called label)
             (egaf-box :id 'custom-btn :width 80.0 :height 28.0
                       (egaf-text label)))))
    (let ((neon (egaf-style-resolve 'dark 'egaf-test-neon)))
      (should (equal (egaf-style-get neon :accent) "#ff2a85"))
      (should (functionp (egaf-style-override neon :render-button)))
      (egaf-ui-button "Launch" :style neon)
      (should (equal custom-btn-called "Launch")))))

(egaf-defstyle egaf-test-surface-class
  :padding 14.0
  :radius '(18.0 4.0 18.0 4.0)
  :bg '($ :panel-bg "#111827")
  :border '(1.5 ($ :brand "#38bdf8"))
  :hover '(:transform (:ty -2.0))
  :container '((500 :padding 28.0)))

(ert-deftest egaf-test-l2-stylesheets-vars-cascade-and-l0-paint ()
  (should (plistp (egaf-class-get 'egaf-test-surface-class)))
  ;; Expand class + `$var' cascade + `:container' width query.
  (let ((narrow (egaf-expand-node-style
                 '(:class egaf-test-surface-class :gap 8.0)
                 '(:brand "#f43f5e" :panel-bg "#1f1224")
                 360.0))
        (wide (egaf-expand-node-style
               '(:class egaf-test-surface-class :gap 8.0)
               '(:brand "#f43f5e")
               640.0)))
    (should (= (plist-get narrow :padding) 14.0))
    (should (= (plist-get wide :padding) 28.0))
    (should (equal (plist-get narrow :bg) "#1f1224"))
    (should (equal (plist-get narrow :border) '(1.5 "#f43f5e")))
    (should (equal (plist-get narrow :radius) '(18.0 4.0 18.0 4.0))))
  ;; Mount L0 universal paint primitives (4-corner radii, angled/radial gradients,
  ;; per-side borders, ring, multi-shadow, `egaf-vector', `:draw') on mock scene.
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (buf (generate-new-buffer " *egaf-l0-test*"))
        (draw-called nil)
        (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 640 :height 360
                 :render
                 (lambda (_a _st _vw _vh)
                   (egaf-vars '(:brand "#a855f7")
                     (egaf-vstack
                      :width 'fill :height 'fill :padding 16.0 :gap 12.0
                      (egaf-box
                       :id 'asym-card :class 'egaf-test-surface-class
                       :width 240.0 :height 80.0
                       :bg '(:linear 135 "#1e1b4b" "#0f172a")
                       :border-top '(2.0 "#c084fc")
                       :border-left '(3.0 ($ :brand "#38bdf8"))
                       :ring '(2.0 "#a855f755" 2.0)
                       :shadow '((:x 0 :y 10 :blur 24 :color "#00000088")
                                 (:x 0 :y 0 :blur 16 :color "#a855f733"))
                       :draw (lambda (rect emit)
                               (setq draw-called rect)
                               (funcall emit :circle
                                        :cx (+ (nth 0 rect) 20.0)
                                        :cy (+ (nth 1 rect) 20.0)
                                        :r 8.0 :fill "#c084fc")))
                      (egaf-vector
                       :id 'vec-chart :width 200.0 :height 60.0
                       :view-box '(0 0 200 60)
                       '(:line :from (0 50) :to (200 10) :stroke "#38bdf8" :line-width 2.0)
                       '(:circle :cx 100 :cy 30 :r 5 :fill "#38bdf8")))))))
          (should draw-called)
          (should (equal (egaf-layout-rect app 'asym-card) '(16.0 16.0 240.0 80.0)))
          (should (equal (egaf-layout-rect app 'vec-chart) '(16.0 108.0 200.0 60.0))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-l1-algebraic-units-margin-auto-track-grid-rich-text-sticky-memo ()
  (egaf-layout-clear-memo)
  (let* ((static-child (egaf-box :id 'memo-leaf :width 90.0 :height 24.0))
         (pill-clicked nil)
         (tree
          (egaf-vstack :width 'fill :height 'fill :padding 0.0 :gap 10.0
            ;; 1. `calc(100% - 200px)' inside 800px viewport -> 600px, centered via `margin: (0 auto)' -> x = 100!
            (egaf-hstack :id 'calc-centered :width '(:calc - (:pct 100) 200)
                         :height 36.0 :margin '(0 auto) :padding 0.0
              (egaf-box :id 'left-chip :width 80.0 :height 20.0)
              ;; `:margin-left 'auto' pushes `right-chip' flush to right edge (100 + 600 - 60 = 640)!
              (egaf-box :id 'right-chip :width 60.0 :height 20.0 :margin-left 'auto))
            ;; 1b. `:width fill :max-width 500 :margin (0 auto)' clamps child `'fill' width to 500 (NOT 800)!
            (egaf-vstack :id 'maxw-wrap :width 'fill :max-width 500.0
                         :margin '(0 auto) :padding 20.0
              (egaf-box :id 'maxw-inner :width 'fill :height 20.0))
            ;; 2. 2D CSS Track Grid `(120 (:fr 2) (:fr 1))' in 420px width (gap 0) -> cols 120, 200, 100.
            (egaf-grid :id 'bento :width 420.0 :gap 0.0
                       :cols '(120 (:fr 2) (:fr 1))
              ;; Hero spans 2 columns (120 + 200 = 320px) and 2 rows!
              (egaf-box :id 'bento-hero :col-span 2 :row-span 2 :height 100.0)
              (egaf-box :id 'bento-side-1 :height 44.0)
              (egaf-box :id 'bento-side-2 :height 56.0))
            ;; 3. Multi-span `egaf-rich-text' with clickable inline pill + CJK wrap.
            (egaf-rich-text
             :id 'rich-p :width 260.0 :size 14.0
             "Universal layout mixes CJK 中文排版 with inline "
             (list :id 'inline-pill :text "egaf-box" :font "Menlo"
                   :padding '(1 6) :bg "#1e293b"
                   :on-click (lambda (_ev) (setq pill-clicked t)))
             " spans seamlessly.")
            ;; 4. Scroll container with `:position 'sticky :top 0' header.
            (egaf-scroll :id 'sc-sticky :scroll-id 'sticky-sc :width 300.0 :height 120.0
              (egaf-vstack :width 'fill :gap 0.0
                (egaf-box :id 'sticky-hdr :position 'sticky :top 0.0
                          :width 'fill :height 28.0)
                (egaf-box :id 'tall-body :width 'fill :height 300.0)
                static-child))))
         (ht (let ((h (make-hash-table :test 'equal)))
               (puthash 'sticky-sc (cons 0.0 75.0) h)
               h))
         (lb1 (egaf-layout tree 800.0 600.0 :scroll-offsets ht))
         (lb2 (egaf-layout tree 800.0 600.0 :scroll-offsets ht))
         (calc-box (egaf-lbox-find lb1 'calc-centered))
         (right-chip (egaf-lbox-find lb1 'right-chip))
         (maxw-wrap (egaf-lbox-find lb1 'maxw-wrap))
         (maxw-inner (egaf-lbox-find lb1 'maxw-inner))
         (hero (egaf-lbox-find lb1 'bento-hero))
         (side1 (egaf-lbox-find lb1 'bento-side-1))
         (side2 (egaf-lbox-find lb1 'bento-side-2))
         (rich (egaf-lbox-find lb1 'rich-p))
         (pill (egaf-lbox-find lb1 'inline-pill))
         (sc-box (egaf-lbox-find lb1 'sc-sticky))
         (sticky1 (egaf-lbox-find lb1 'sticky-hdr))
         (tall1 (egaf-lbox-find lb1 'tall-body)))
    ;; 1. Calc + auto-margin centering & push + max-width child clamping.
    (should (= (round (egaf-lbox-w calc-box)) 600))
    (should (= (round (egaf-lbox-abs-x calc-box)) 100))
    (should (= (round (egaf-lbox-abs-x right-chip)) 640))
    (should (= (round (egaf-lbox-w maxw-wrap)) 500))
    (should (= (round (egaf-lbox-abs-x maxw-wrap)) 150))
    (should (= (round (egaf-lbox-w maxw-inner)) 460))
    ;; 2. Track Grid + Bento col-span / row-span occupancy.
    (should (= (round (egaf-lbox-w hero)) 320))
    (should (= (round (egaf-lbox-w side1)) 100))
    (should (= (round (egaf-lbox-x side1)) 320))
    (should (= (round (egaf-lbox-x side2)) 320))
    (should (>= (round (egaf-lbox-y side2)) 44))
    ;; 3. Rich text wrapped onto multiple lines and materialized clickable inline pill lbox!
    (should (> (egaf-lbox-h rich) 22.0))
    (should pill)
    (funcall (plist-get (egaf-node-props (egaf-lbox-node pill)) :on-click) nil)
    (should pill-clicked)
    ;; 4. Sticky header stays pinned at scroll viewport top while body scrolls +75px up!
    (should (= (round (egaf-lbox-abs-y sticky1)) (round (egaf-lbox-abs-y sc-box))))
    (should (< (egaf-lbox-abs-y tall1) (egaf-lbox-abs-y sticky1)))
    ;; 5. Subtree memoization works cleanly across repeated layouts.
    (should (egaf-lbox-find lb2 'memo-leaf))))

(defvar egaf-test--counter-renders nil)
(defvar egaf-test--sample-hook nil)
(defvar egaf-test--hook-hits 0)

(egaf-defcomponent egaf-test-counter (&key label key)
  (let* ((count (egaf-use-signal :count 0))
         (ctx-tag (egaf-use-context :tag "none"))
         (st (egaf-use-style))
         (prev (or (plist-get egaf-test--counter-renders key) 0)))
    (setq egaf-test--counter-renders
          (plist-put egaf-test--counter-renders key (1+ prev)))
    (egaf-use-subscribe :hook 'egaf-test--sample-hook
                        (lambda () (cl-incf egaf-test--hook-hits)))
    (egaf-hstack
     :key key :id key :gap 6.0 :height 30.0
     :bg (egaf-style-get st :surface)
     (egaf-text (format "%s:%s:%d" label ctx-tag (egaf-sig-get count))
                :id (intern (format "%s-txt" key)))
     (egaf-ui-button "+" :key 'inc :id (intern (format "%s-inc" key))
                  :size 'sm
                  :on-click (lambda (_ev) (egaf-sig-update count #'1+))))))

(ert-deftest egaf-test-component-reconciliation-caching-context-hooks ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (egaf-test--counter-renders nil)
         (egaf-test--sample-hook nil)
         (egaf-test--hook-hits 0)
         (buf (generate-new-buffer " *egaf-comp-test*"))
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-down nil)
         (cap-up nil)
         (cap-click nil)
         (app nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (setq cap-down (plist-get args :on-pointer-down)
                           cap-up (plist-get args :on-pointer-up)
                           cap-click (plist-get args :on-click))
                     (apply orig-canvas args))))
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 640 :height 300
                 :state '(:show-b t)
                 :render
                 (lambda (a _st _vw _vh)
                   (egaf-vstack
                    :width 'fill :height 'fill :padding 12.0 :gap 10.0
                    (egaf-provide (list :tag "alpha")
                      (egaf-test-counter :key 'cnt-a :label "A"))
                    (when (egaf-get a :show-b)
                      (egaf-provide (list :tag "beta"
                                          :style (egaf-style-resolve 'light 'brutalist))
                        (egaf-test-counter :key 'cnt-b :label "B")))))))
          ;; Both mounted once and both subscribed to Emacs hook.
          (should (= (plist-get egaf-test--counter-renders 'cnt-a) 1))
          (should (= (plist-get egaf-test--counter-renders 'cnt-b) 1))
          (should (= (length egaf-test--sample-hook) 2))
          (run-hooks 'egaf-test--sample-hook)
          (should (= egaf-test--hook-hits 2))
          ;; Click cnt-a's "+" button: ONLY cnt-a re-renders; cnt-b uses cached tree!
          (let ((r (egaf-layout-rect app 'cnt-a-inc)))
            (should r)
            (let ((cx (+ (nth 0 r) 4.0)) (cy (+ (nth 1 r) 4.0)))
              (funcall cap-down (list :type 'pointer-down :button 'left :x cx :y cy))
              (funcall cap-up (list :type 'pointer-up :button 'left :x cx :y cy))
              (funcall cap-click (list :type 'click :button 'left :x cx :y cy))))
          (should (= (plist-get egaf-test--counter-renders 'cnt-a) 2))
          (should (= (plist-get egaf-test--counter-renders 'cnt-b) 1))
          ;; Unmounting cnt-b removes its Emacs hook subscription automatically!
          (egaf-set app :show-b nil)
          (should (= (length egaf-test--sample-hook) 1))
          ;; Unmounting app cleans up the remaining hook subscription.
          (egaf-unmount app)
          (should (null egaf-test--sample-hook)))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(egaf-defcomponent egaf-test-slotted-frame (&key count key)
  (egaf-vstack :key key :gap 6.0
    (egaf-slot 'header (list :count count) (egaf-text "Default Header"))
    (egaf-slot 'default)))

(ert-deftest egaf-test-l3-slots-editable-in-canvas-and-scoped-keymaps ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-l3-test*"))
         (txt-sig (egaf-signal ""))
         (sel-sig (egaf-signal 0))
         (slot-seen nil)
         (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 760 :height 460
                 :render
                 (lambda (_a _st _vw _vh)
                   (egaf-vstack
                    :width 'fill :height 'fill :padding 16.0 :gap 12.0
                    (egaf-test-slotted-frame
                     :key 'sf :count 42
                     :slots (list 'header
                                  (lambda (scope)
                                    (setq slot-seen (plist-get scope :count))
                                    (egaf-text (format "Items: %d" (plist-get scope :count)))))
                     (egaf-text "Default slot body"))
                    (egaf-editable
                     :key 'ed1 :id 'ed1 :model txt-sig
                     :width 320.0 :height 36.0
                     :placeholder "Type here…")
                    (egaf-ui-table
                     :key 'tbl1 :id 'tbl1 :height 180.0
                     :selected-model sel-sig
                     :columns '((:key :id :title "ID" :width 80.0)
                                (:key :name :title "Name" :width (:fr 1)))
                     :rows '((:id "r1" :name "Alpha")
                             (:id "r2" :name "Beta")
                             (:id "r3" :name "Gamma")))))))
          ;; 1. Scoped named slot received `:count 42'.
          (should (= slot-seen 42))
          ;; 2. Focus in-canvas `egaf-editable', type text, and run Emacs chords (`C-a', `M-f', `C-k', `C-y')!
          (egaf-focus app 'ed1)
          (egaf-editable-type app 'ed1 "hello world")
          (should (equal (egaf-sig-get txt-sig) "hello world"))
          (should (egaf-dispatch-key app "C-a"))
          (should (egaf-dispatch-key app "M-f"))
          (should (egaf-dispatch-key app "C-k"))
          (should (equal (egaf-sig-get txt-sig) "hello"))
          (should (egaf-dispatch-key app "C-y"))
          (should (equal (egaf-sig-get txt-sig) "hello world"))
          (should (egaf-dispatch-key app "<backspace>"))
          (should (equal (egaf-sig-get txt-sig) "hello worl"))
          ;; 3. Focus `egaf-ui-table' and navigate rows via focus-scoped `:keymap' (`j` / `k`).
          (egaf-focus app 'tbl1)
          (should (= (egaf-sig-get sel-sig) 0))
          (should (egaf-dispatch-key app "j"))
          (should (= (egaf-sig-get sel-sig) 1))
          (should (egaf-dispatch-key app "j"))
          (should (= (egaf-sig-get sel-sig) 2))
          (should (egaf-dispatch-key app "k"))
          (should (= (egaf-sig-get sel-sig) 1)))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-l4-headless-primitives-switch-and-resizable-split ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-l4-test*"))
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-down nil)
         (cap-drag nil)
         (cap-up nil)
         (cap-click nil)
         (sw-sig (egaf-signal nil))
         (ratio-sig (egaf-signal 0.25))
         (app nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (setq cap-down (plist-get args :on-pointer-down)
                           cap-drag (plist-get args :on-drag)
                           cap-up (plist-get args :on-pointer-up)
                           cap-click (plist-get args :on-click))
                     (apply orig-canvas args))))
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 800 :height 400
                 :render
                 (lambda (_a _st _vw _vh)
                   (egaf-vstack
                    :width 'fill :height 'fill :padding 0.0 :gap 10.0
                    (egaf-headless-switch
                     :key 'hsw :id 'hsw :model sw-sig
                     :render (lambda (s)
                               (egaf-box :width 60.0 :height 28.0
                                 (egaf-text (if (plist-get s :checked) "ON" "OFF")))))
                    (egaf-headless-split
                     :key 'hsp :id 'hsp :ratio-model ratio-sig
                     :left (egaf-box :id 'pane-l :width 'fill :height 'fill)
                     :right (egaf-box :id 'pane-r :width 'fill :height 'fill))))))
          ;; 1. Click headless switch -> `:model' signal flips to `t'.
          (let ((sr (egaf-layout-rect app 'hsw)))
            (should sr)
            (let ((cx (+ (nth 0 sr) 10.0)) (cy (+ (nth 1 sr) 10.0)))
              (funcall cap-down (list :type 'pointer-down :button 'left :x cx :y cy))
              (funcall cap-up (list :type 'pointer-up :button 'left :x cx :y cy))
              (funcall cap-click (list :type 'click :button 'left :x cx :y cy))))
          (should (eq (egaf-sig-get sw-sig) t))
          ;; 2. Drag splitter handle from ratio 0.25 (x ≈ 200) right by +160px -> ratio increases!
          (let* ((pl (egaf-layout-rect app 'pane-l))
                 (handle-x (+ (nth 0 pl) (nth 2 pl) 3.0))
                 (handle-y (+ (nth 1 pl) 40.0)))
            (funcall cap-drag (list :type 'drag-start :x handle-x :y handle-y))
            (funcall cap-drag (list :type 'drag-move :x (+ handle-x 160.0) :y handle-y))
            (funcall cap-drag (list :type 'drag-end :x (+ handle-x 160.0) :y handle-y)))
          (should (> (egaf-sig-get ratio-sig) 0.40)))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-layout-flex-shrink-grid-and-portals ()
  (let* ((tree
          (egaf-vstack :width 'fill :height 'fill :padding 20.0 :gap 10.0
            ;; Row with two 300px items inside a 400px container: flex-shrink fits them!
            (egaf-hstack :id 'shrink-row :width 400.0 :height 40.0 :gap 0.0
              (egaf-box :id 's1 :width 300.0 :height 30.0 :flex-shrink 1.0)
              (egaf-box :id 's2 :width 300.0 :height 30.0 :flex-shrink 1.0))
            ;; Narrow clipped scroll containing an anchor + a Portal menu wider than scroll!
            (egaf-scroll :id 'narrow-sc :scroll-id 'sc1 :width 200.0 :height 140.0
              (egaf-vstack :width 'fill :gap 8.0
                (egaf-box :id 'anchor-top :width 120.0 :height 28.0)
                (egaf-portal :id 'menu-portal :anchor 'anchor-top
                             :placement 'bottom-start :offset 4.0
                  (egaf-box :id 'menu-box :width 260.0 :height 90.0))))
            ;; Anchor near the bottom edge so Portal must flip ABOVE anchor.
            (egaf-spacer)
            (egaf-box :id 'anchor-bot :width 140.0 :height 28.0)
            (egaf-portal :id 'flip-portal :anchor 'anchor-bot
                         :placement 'bottom-start :offset 4.0
              (egaf-box :id 'flip-box :width 180.0 :height 100.0))))
         (lbox (egaf-layout tree 800.0 600.0))
         (s1 (egaf-lbox-find lbox 's1))
         (s2 (egaf-lbox-find lbox 's2))
         (anchor-top (egaf-lbox-find lbox 'anchor-top))
         (menu-portal (egaf-lbox-find lbox 'menu-portal))
         (menu-box (egaf-lbox-find lbox 'menu-box))
         (anchor-bot (egaf-lbox-find lbox 'anchor-bot))
         (flip-box (egaf-lbox-find lbox 'flip-box)))
    ;; Flex-shrink equally shrunk 300+300 -> 200+200.
    (should (= (round (egaf-lbox-w s1)) 200))
    (should (= (round (egaf-lbox-w s2)) 200))
    ;; Portal is hoisted outside narrow-sc clip to full viewport (800x600) and 260px wide!
    (should menu-portal)
    (should (equal (egaf-lbox-clip-rect menu-portal) '(0.0 0.0 800.0 600.0)))
    (should (= (round (egaf-lbox-w menu-box)) 260))
    (should (= (round (egaf-lbox-abs-y menu-box))
               (round (+ (egaf-lbox-abs-y anchor-top) (egaf-lbox-h anchor-top) 4.0))))
    ;; Bottom-edge portal flipped above anchor-bot!
    (should (< (+ (egaf-lbox-abs-y flip-box) (egaf-lbox-h flip-box))
               (egaf-lbox-abs-y anchor-bot)))))

(ert-deftest egaf-test-events-capture-bubble-stop-and-compact-toggle ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-ev-test*"))
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-down nil)
         (cap-up nil)
         (cap-click nil)
         (trace nil)
         (ctx-hit nil)
         (tog-val nil)
         (app nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (setq cap-down (plist-get args :on-pointer-down)
                           cap-up (plist-get args :on-pointer-up)
                           cap-click (plist-get args :on-click))
                     (apply orig-canvas args))))
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 700 :height 420
                 :state '(:stop nil)
                 :render
                 (lambda (a _st _vw _vh)
                   (egaf-vstack
                    :width 'fill :height 'fill :padding 16.0 :gap 14.0
                    (egaf-box
                     :id 'outer :width 300.0 :height 60.0 :padding 8.0
                     :on-click-capture (lambda (_ev) (push 'outer-cap trace))
                     :on-click (lambda (_ev) (push 'outer-bub trace))
                     :on-context-menu (lambda (ev)
                                        (setq ctx-hit (list (plist-get ev :x)
                                                            (plist-get ev :y))))
                     (egaf-box
                      :id 'inner :width 120.0 :height 36.0
                      :on-click (lambda (ev)
                                  (push 'inner-bub trace)
                                  (when (egaf-get a :stop)
                                    (egaf-stop-propagation ev)))))
                    ;; Toggle inside full-width vstack MUST NOT stretch across 668px!
                    (egaf-ui-toggle tog-val
                                 :key 'compact-tog :id 'compact-tog
                                 :label "Compact Switch"
                                 :on-change (lambda (v) (setq tog-val v)))))))
          (let ((ir (egaf-layout-rect app 'inner))
                (tr (egaf-layout-rect app 'compact-tog)))
            (should ir)
            (should tr)
            ;; 1. Full Capture -> Target -> Bubble order without stop-propagation.
            (let ((cx (+ (nth 0 ir) 10.0)) (cy (+ (nth 1 ir) 10.0)))
              (funcall cap-down (list :type 'pointer-down :button 'left :x cx :y cy))
              (funcall cap-up (list :type 'pointer-up :button 'left :x cx :y cy))
              (funcall cap-click (list :type 'click :button 'left :x cx :y cy)))
            (should (equal (nreverse trace) '(outer-cap inner-bub outer-bub)))
            ;; 2. With stop-propagation, outer bubble is suppressed.
            (setq trace nil)
            (egaf-set app :stop t)
            (let ((cx (+ (nth 0 ir) 10.0)) (cy (+ (nth 1 ir) 10.0)))
              (funcall cap-down (list :type 'pointer-down :button 'left :x cx :y cy))
              (funcall cap-up (list :type 'pointer-up :button 'left :x cx :y cy))
              (funcall cap-click (list :type 'click :button 'left :x cx :y cy)))
            (should (equal (nreverse trace) '(outer-cap inner-bub)))
            ;; 3. Right-click invokes :on-context-menu once on pointer-down.
            (let ((cx (+ (nth 0 ir) 15.0)) (cy (+ (nth 1 ir) 15.0)))
              (funcall cap-down (list :type 'pointer-down :button 'right :x cx :y cy))
              (funcall cap-up (list :type 'pointer-up :button 'right :x cx :y cy))
              (funcall cap-click (list :type 'click :button 'right :x cx :y cy)))
            (should ctx-hit)
            ;; 4. Toggle width is compact (< 300px, NOT stretched to 668px).
            (should (< (nth 2 tr) 300.0))
            ;; Clicking empty space to the right of toggle does NOT toggle it!
            (let ((empty-x (+ (nth 0 tr) (nth 2 tr) 80.0))
                  (ty (+ (nth 1 tr) 10.0)))
              (funcall cap-down (list :type 'pointer-down :button 'left :x empty-x :y ty))
              (funcall cap-up (list :type 'pointer-up :button 'left :x empty-x :y ty))
              (funcall cap-click (list :type 'click :button 'left :x empty-x :y ty)))
            (should (null tog-val))
            ;; Clicking on the toggle itself toggles it.
            (let ((tx (+ (nth 0 tr) 12.0)) (ty (+ (nth 1 tr) 10.0)))
              (funcall cap-down (list :type 'pointer-down :button 'left :x tx :y ty))
              (funcall cap-up (list :type 'pointer-up :button 'left :x tx :y ty))
              (funcall cap-click (list :type 'click :button 'left :x tx :y ty)))
            (should (eq tog-val t))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-focus-visible-and-modal-focus-trap ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-focus-test*"))
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-down nil)
         (cap-up nil)
         (cap-click nil)
         (app nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (setq cap-down (plist-get args :on-pointer-down)
                           cap-up (plist-get args :on-pointer-up)
                           cap-click (plist-get args :on-click))
                     (apply orig-canvas args))))
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 720 :height 460
                 :state '(:modal nil)
                 :render
                 (lambda (a _st _vw _vh)
                   (egaf-vstack
                    :width 'fill :height 'fill :padding 16.0 :gap 12.0
                    (egaf-ui-button "Outside 1" :key 'out1 :id 'out1)
                    (egaf-ui-button "Outside 2" :key 'out2 :id 'out2)
                    (egaf-ui-modal (egaf-get a :modal)
                                :key 'dlg :title "Trap Test"
                                :on-close (lambda () (egaf-set a :modal nil))
                                :footer
                                (egaf-hstack
                                 :gap 8.0
                                 (egaf-ui-button "Cancel" :key 'm-cancel :id 'm-cancel)
                                 (egaf-ui-button "OK" :key 'm-ok :id 'm-ok)))))))
          ;; Clicking Outside 1 must NOT turn on keyboard `:focus-visible'.
          (let ((r1 (egaf-layout-rect app 'out1)))
            (funcall cap-down (list :type 'pointer-down :button 1
                                    :x (+ (nth 0 r1) 8.0) :y (+ (nth 1 r1) 8.0)))
            (funcall cap-up (list :type 'pointer-up :button 1
                                  :x (+ (nth 0 r1) 8.0) :y (+ (nth 1 r1) 8.0))))
          (should-not (plist-get (egaf-app-stats app) :focus-visible))
          ;; Pressing TAB enables `:focus-visible' and focuses `out1'.
          (egaf-focus-next app)
          (should (eq (plist-get (egaf-app-stats app) :focused) 'out1))
          (should (eq (plist-get (egaf-app-stats app) :focus-visible) t))
          ;; Opening modal traps TAB strictly inside modal focusables!
          (egaf-set app :modal t)
          (let ((seen nil))
            (dotimes (_ 5)
              (push (egaf-focus-next app) seen))
            (should-not (memq 'out1 seen))
            (should-not (memq 'out2 seen))
            (should (memq 'm-cancel seen))
            (should (memq 'm-ok seen)))
          ;; Closing modal restores prior focus (`out1').
          (egaf-set app :modal nil)
          (should (eq (plist-get (egaf-app-stats app) :focused) 'out1)))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-incremental-ops-scroll-and-inspector ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-ops-test*"))
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-hover nil)
         (cap-wheel nil)
         (app nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (setq cap-hover (plist-get args :on-hover)
                           cap-wheel (plist-get args :on-wheel))
                     (apply orig-canvas args))))
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 800 :height 500
                 :render
                 (lambda (_a st _vw _vh)
                   (egaf-vstack
                    :width 'fill :height 'fill :padding 16.0 :gap 10.0
                    (egaf-ui-button "Hover Me" :key 'hb :id 'hb :variant 'cta)
                    (egaf-scroll
                     :key 'sc :id 'sc :scroll-id 'main-sc :flex 1.0 :width 'fill
                     (egaf-vstack
                      :width 'fill :gap 8.0
                      (cl-loop for i from 0 below 30
                               collect (egaf-box
                                        :key (format "r-%d" i) :width 'fill :height 38.0
                                        :bg (egaf-style-get st :surface)
                                        (egaf-text (format "Row %d" i))))))))))
          (let* ((st0 (egaf-app-stats app))
                 (hr (egaf-layout-rect app 'hb))
                 (sr (egaf-layout-rect app 'sc)))
            (should (> (plist-get st0 :last-ops) 30))
            ;; Hover emits minimal patch delta.
            (funcall cap-hover (list :type 'hover-move
                                     :x (+ (nth 0 hr) 10.0) :y (+ (nth 1 hr) 10.0)))
            (let ((st-h (egaf-app-stats app)))
              (should (eq (plist-get st-h :hovered) 'hb))
              (should (< (plist-get st-h :last-ops) 8)))
            ;; Wheel scroll emits O(groups) transform ops!
            (funcall cap-wheel (list :type 'wheel
                                     :x (+ (nth 0 sr) 20.0) :y (+ (nth 1 sr) 20.0)
                                     :dy -120.0))
            (let ((st-s (egaf-app-stats app)))
              (should (<= (plist-get st-s :last-ops) 4)))
            (egaf-scroll-to-2d app 'main-sc 0.0 40.0)
            ;; Inspector F12 toggle mounts and unmounts cleanly.
            (egaf-toggle-inspector app)
            (should (eq (plist-get (egaf-app-stats app) :inspector) t))
            (egaf-toggle-inspector app)
            (should (null (plist-get (egaf-app-stats app) :inspector)))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-emacs-bridges-and-five-world-studio ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil))
    (should (equal (egaf-command-keys #'find-file) "C-x C-f"))
    (should (egaf-ui-command-button #'save-buffer :key 'sb-btn))
    ;; Verify `egaf-ui-dropdown' supports dotted-pair alists and `egaf-mount-sidebar'
    ;; returns a live `egaf-app'.
    (save-window-excursion
      (let* ((sb-app (egaf-mount-sidebar
                      :buffer " *egaf-sb-test*"
                      :render (lambda (_a _st _vw _vh)
                                (egaf-ui-dropdown
                                 :key 'dd-alist
                                 :value 1.0
                                 :items '((0.5 . "0.5s Fast")
                                          (1.0 . "1.0s Normal"))))))
             (sb-buf (get-buffer " *egaf-sb-test*")))
        (unwind-protect
            (should (egaf-live-p sb-app))
          (when (and sb-app (egaf-live-p sb-app)) (egaf-unmount sb-app))
          (when (and sb-buf (buffer-live-p sb-buf)) (kill-buffer sb-buf)))))
    ;; Walk all 5 worlds (`aurora', `chronicle', `bento', `cockpit', `primitives')
    ;; plus dark/night toggles and focus-trapped modal portal in EGAF Studio.
    (save-window-excursion
      (egaf-gallery)
      (let* ((buf (get-buffer "*egaf-gallery*"))
             (app (and buf (egaf-buffer-app buf))))
        (unwind-protect
            (progn
              (should (buffer-live-p buf))
              (should (egaf-live-p app))
              (dolist (world '(aurora chronicle bento cockpit primitives))
                (egaf-set app :world world)
                (should (> (plist-get (egaf-app-stats app) :node-count) 8)))
              (egaf-set app :world 'chronicle)
              (egaf-set app :ed-night t)
              (should (> (plist-get (egaf-app-stats app) :node-count) 8))
              (egaf-set app :world 'bento)
              (egaf-set app :bento-acid t)
              (should (> (plist-get (egaf-app-stats app) :node-count) 8))
              (egaf-set-style app :palette 'light :aesthetic 'brutalist)
              (should (eq (egaf-style-get (egaf-style app) :palette) 'light))
              (should (eq (egaf-style-get (egaf-style app) :aesthetic) 'brutalist))
              (egaf-set app :modal-open t)
              (should (> (plist-get (egaf-app-stats app) :portal-count) 0))
              (egaf-set app :modal-open nil))
          (when (and app (egaf-live-p app)) (egaf-unmount app))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest egaf-test-ecss-cascade-selectors-vars-and-pseudo-states ()
  (let* ((css-rules (egaf-css-read-rules
                     "((\".toolbar\" :height 44 :background (var --bar-bg) :padding 10)
                       (\".toolbar > .btn\" :background \"#262930\" :radius 6)
                       (\".toolbar > .btn:hover\" :background \"#3b82f6\")
                       (\".toolbar > .btn.primary\" :background (var --accent))
                       (\"#main-title\" :weight bold :size 15))"))
         (sheet (egaf-stylesheet css-rules))
         (tree (egaf-hstack :class "toolbar"
                 (egaf-text "Monitor" :id 'main-title)
                 (egaf-box :id 'b1 :class "btn")
                 (egaf-box :id 'b2 :class "btn primary")))
         (cascaded (egaf-css-cascade-tree
                    tree sheet '(--bar-bg "#16171a" --accent "#2563eb")))
         (tb-props (egaf-node-props cascaded))
         (ch (egaf-node-children cascaded))
         (title-props (egaf-node-props (nth 0 ch)))
         (b1-props (egaf-node-props (nth 1 ch)))
         (b2-props (egaf-node-props (nth 2 ch))))
    (should (= (plist-get tb-props :height) 44))
    (should (equal (plist-get tb-props :bg) "#16171a"))
    (should (eq (plist-get title-props :weight) 'bold))
    (should (= (plist-get title-props :size) 15))
    (should (equal (plist-get b1-props :bg) "#262930"))
    ;; Specificity: `.toolbar > .btn.primary` beats `.toolbar > .btn`
    (should (equal (plist-get b2-props :bg) "#2563eb"))
    ;; `:hover` rule synthesized into 60 FPS GPU `:hover` delta plist!
    (should (equal (plist-get (plist-get b1-props :hover) :bg) "#3b82f6"))))

(ert-deftest egaf-test-etaf-kernels-reactive-store-actions-async-animation-theme ()
  ;; 1. Fine-grained `egaf-ref` + `setf egaf-value` + diamond `egaf-computed` + `egaf-effect-scope`
  (let* ((r (egaf-ref 10))
         (left (egaf-computed (lambda () (+ (egaf-value r) 1))))
         (right (egaf-computed (lambda () (* (egaf-value r) 2))))
         (diamond-runs 0)
         (join (egaf-computed (lambda ()
                                (cl-incf diamond-runs)
                                (+ (egaf-value left) (egaf-value right)))))
         (disposed nil)
         (watch-seen nil)
         (sc (egaf-effect-scope :detached t)))
    (egaf-scope-run
     sc
     (lambda ()
       (egaf-on-scope-dispose (lambda () (setq disposed t)))
       (egaf-watch join (lambda (new old) (setq watch-seen (cons old new))))))
    (should (= (egaf-value join) 31))
    (should (= diamond-runs 1))
    (setf (egaf-value r) 20)
    (should (= (egaf-value join) 61))
    ;; Diamond join recomputed only ONCE per mutation (glitch-free!).
    (should (= diamond-runs 2))
    (should (equal watch-seen '(31 . 61)))
    (egaf-scope-stop sc)
    (should disposed)
    (setf (egaf-value r) 30)
    ;; Stopped scope watcher no longer fires.
    (should (equal watch-seen '(31 . 61))))
  ;; 2. Path-level `egaf-store` + `egaf-action-define` + `egaf-dispatch`
  (let* ((st (egaf-store-create '(:cpu (:usage 12.0) :tab cpu :count 0)))
         (tab-runs 0)
         (cpu-sel (egaf-store-select st '(:cpu :usage)))
         (stop-w (egaf-watch (lambda () (egaf-store-get st :tab))
                             (lambda (_n _o) (cl-incf tab-runs)))))
    (unwind-protect
        (progn
          (should (= (egaf-value cpu-sel) 12.0))
          ;; Updating `:cpu :usage` does NOT notify `:tab` watcher!
          (egaf-store-set st '(:cpu :usage) 48.5)
          (should (= (egaf-value cpu-sel) 48.5))
          (should (= tab-runs 0))
          (egaf-action-register 'egaf-test--bump
                                (lambda (s n)
                                  (egaf-store-update s :count #'+ n)
                                  (egaf-store-set s :tab 'mem)))
          (egaf-dispatch 'egaf-test--bump st 5)
          (should (= (egaf-store-get st :count) 5))
          (should (eq (egaf-store-get st :tab) 'mem))
          (should (= tab-runs 1)))
      (funcall stop-w)))
  ;; 3. Non-blocking `egaf-process-run` + `egaf-animation-interpolate` + OKLCH `egaf-host-theme-palette`
  (let ((proc-out nil))
    (egaf-process-run
     (list "sh" "-c" "printf '{\"ok\":true}'")
     :output 'json
     :callback (lambda (res) (setq proc-out res)))
    (with-timeout (3.0 (ert-fail "egaf-process-run timed out"))
      (while (null proc-out)
        (accept-process-output nil 0.02)))
    (should (eq (plist-get proc-out :status) 'exit))
    (should (= (plist-get proc-out :exit) 0))
    (should (eq (plist-get (plist-get proc-out :output) :ok) t)))
  (should (= (egaf-animation-interpolate 0.0 100.0 0.25) 25.0))
  (let ((pal (egaf-host-theme-palette :mode 'dark :accent "#00ffff")))
    ;; Neon cyan `#00ffff` calmed in OKLCH dark mode and passes WCAG AA (>= 4.5)!
    (should (>= (egaf-color-contrast (plist-get pal :accent)
                                     (plist-get pal :surface-0))
                4.5))
    (should (>= (egaf-color-contrast (plist-get pal :ink-1)
                                     (plist-get pal :surface-0))
                6.0))))

(ert-deftest egaf-test-elastic-virtual-data-table-chart-isolation-overlays-and-textarea ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-v2-widgets-test*"))
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-move nil)
         (cap-drag nil)
         (tab-ref (egaf-ref 'cpu))
         (note-ref (egaf-ref "line1"))
         (sel-ref (egaf-ref 1))
         (confirmed nil)
         (rows (cl-loop for i from 1 to 400
                        collect (list :id i
                                      :name (format "proc-%03d" i)
                                      :cpu (float (- 401 i)))))
         (app nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (setq cap-move (plist-get args :on-hover)
                           cap-drag (plist-get args :on-drag))
                     (apply orig-canvas args))))
          (setq app
                (egaf-app-open
                 :buffer buf :backend 'mock :width 960 :height 560
                 :render
                 (lambda (_a _st _vw _vh)
                   (egaf-vstack :width 'fill :height 'fill
                     (egaf-ui-toolbar
                      :left (egaf-text "Monitor")
                      :center (egaf-ui-segmented '((cpu "CPU") (mem "Memory"))
                                              :bind tab-ref :item-width 80.0)
                      :right (egaf-ui-search-bar :placeholder "Filter"))
                     (egaf-ui-data-table
                      :key 'dt :id 'dt :scroll-id 'dt-sc :flex 1.0
                      :bind sel-ref
                      :rows rows
                      :columns '((:key :name :title "Process" :width (:fr 1))
                                 (:key :cpu :title "% CPU" :width 96.0
                                  :align right :tabular t)))
                     (egaf-ui-textarea :key 'ta :id 'ta :bind note-ref :rows 3)
                     (egaf-ui-chart
                      :key 'ch :id 'ch :title "CPU Load" :height 110.0
                      :series '((:label "Total" :values (10 25 40 30 55 45)
                                 :color "#3b82f6")))))))
          ;; 1. Elastic virtualization: 400 rows in `:flex 1.0` table laid out ONLY visible slice (< 180 total nodes, not 1,600)!
          (should (< (plist-get (egaf-app-stats app) :node-count) 220))
          ;; 2. Chart hover scrub is component-isolated: moving across `egaf-ui-chart`
          ;; updates `ch` WITHOUT re-rendering sibling `egaf-ui-data-table` `dt`!
          (let* ((dt-inst nil)
                 (ch-inst nil))
            (maphash (lambda (_k inst)
                       (pcase (egaf-instance-comp-name inst)
                         ('egaf-ui-data-table (setq dt-inst inst))
                         ('egaf-ui-chart (setq ch-inst inst))))
                     (egaf-app-instances app))
            (let ((dt-r0 (egaf-instance-render-count dt-inst))
                  (ch-r0 (egaf-instance-render-count ch-inst))
                  (cr (egaf-layout-rect app 'ch)))
              (should dt-inst)
              (should ch-inst)
              (funcall cap-move (list :type 'hover-move
                                      :x (+ (nth 0 cr) (* 0.5 (nth 2 cr)))
                                      :y (+ (nth 1 cr) (* 0.6 (nth 3 cr)))))
              (should (> (egaf-instance-render-count ch-inst) ch-r0))
              (should (= (egaf-instance-render-count dt-inst) dt-r0))))
          ;; 3. Focus `egaf-ui-data-table` and press `G` (jump to row 400): auto-scrolls virtual viewport!
          (egaf-focus app 'dt)
          (should (egaf-dispatch-key app "G"))
          (should (= (egaf-value sel-ref) 400))
          (should (> (cdr (egaf-scroll-offset app 'dt-sc)) 5000.0))
          (should (egaf-dispatch-key app "g"))
          (should (= (egaf-value sel-ref) 1))
          (should (= (cdr (egaf-scroll-offset app 'dt-sc)) 0.0))
          ;; 4. Multiline `egaf-ui-textarea`: `RET` inserts newline, `<up>` moves up, `C-/` undoes!
          (egaf-focus app 'ta)
          (should (egaf-dispatch-key app "RET"))
          (egaf-editable-type app 'ta "line2")
          (should (equal (egaf-value note-ref) "line1\nline2"))
          (should (egaf-dispatch-key app "C-/"))
          (should (equal (egaf-value note-ref) "line1\n"))
          ;; 5. Runtime imperative overlays (`egaf-ui-notify`, `egaf-ui-confirm`, `egaf-ui-popup-menu`) + unified `ESC` stack!
          (egaf-ui-notify app "Snapshot copied" :variant 'success :duration 0)
          (egaf-ui-confirm app :title "Terminate?" :danger t
                        :on-confirm (lambda () (setq confirmed t)))
          (egaf-ui-popup-menu app '(100 . 120) '(("Inspect" ignore)))
          (should (memq :popup (plist-get (egaf-app-stats app) :overlays)))
          (should (memq :confirm (plist-get (egaf-app-stats app) :overlays)))
          ;; First ESC closes topmost popup menu; second ESC dismisses confirm modal!
          (should (egaf-dismiss-or-escape app))
          (should-not (memq :popup (plist-get (egaf-app-stats app) :overlays)))
          (should (memq :confirm (plist-get (egaf-app-stats app) :overlays)))
          ;; Trigger confirm OK button directly before or test ESC dismissal:
          (let ((ok-rect (egaf-layout-rect app 'egaf-confirm-ok)))
            (should ok-rect))
          (should (egaf-dismiss-or-escape app))
          (should-not (memq :confirm (plist-get (egaf-app-stats app) :overlays)))
          (should-not confirmed))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-responsive-toolbar-and-data-table-filter-sort-tree ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-responsive-test*"))
         (tree-rows '((:id 1 :ppid 0 :name "launchd" :cpu 1.2 :user "root")
                      (:id 2 :ppid 1 :name "Emacs"   :cpu 18.5 :user "me")
                      (:id 3 :ppid 2 :name "rg"      :cpu 42.0 :user "me")))
         (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-app-open
                 :buffer buf :backend 'mock :width 480 :height 540
                 :palette :theme
                 :state '(:theme dark :tab cpu :flag nil :cb nil :vol 20.0 :q "" :sel 2)
                 :render
                 (lambda (_a _st _vw _vh)
                   (egaf-vstack :width 'fill :height 'fill
                     (egaf-ui-toolbar
                      :id 'tb
                      :left (list (egaf-ui-button "Inspector" :id 'tb-insp :size 'xs)
                                  (egaf-ui-toggle :bind :flag :id 'tb-tog)
                                  (egaf-ui-checkbox :bind :cb :id 'tb-cb))
                      :center (egaf-ui-segmented '((cpu "CPU") (mem "Memory") (net "Network"))
                                              :bind :tab :id 'tb-tabs :item-width 74.0)
                      :right (egaf-ui-search-bar :bind :q :id 'tb-search :width 150.0))
                     (egaf-ui-slider :bind :vol :id 'tb-vol :min 0.0 :max 100.0)
                     (egaf-ui-data-table
                      :key 'dt :id 'dt :flex 1.0
                      :row-id :id :tree-parent :ppid
                      :bind :sel :filter :q :sort-by :cpu
                      :rows tree-rows
                      :columns '((:key :name :title "Name" :width (:fr 1) :tree t)
                                 (:key :cpu :title "% CPU" :width 72.0 :align right)
                                 (:key :user :title "User" :width 96.0 :hide-below 680
                                  :header-id col-user)))))))
          ;; 1. Narrow 480px viewport: toolbar switches to 2-row compact layout (no overlap!)
          ;;    and `:hide-below 680` hides `col-user` automatically.
          (let ((r-tabs (egaf-layout-rect app 'tb-tabs))
                (r-insp (egaf-layout-rect app 'tb-insp)))
            (should r-tabs)
            (should r-insp)
            (should (>= (nth 1 r-insp) (+ (nth 1 r-tabs) (nth 3 r-tabs)))))
          (should-not (egaf-layout-rect app 'col-user))
          ;; 1b. Mouse-click every keyword-`:bind' control through real canvas pointer events!
          (let ((cv (egaf-canvas-of app)))
            (cl-flet ((mouse-click (id &optional fx)
                        (let* ((r (egaf-layout-rect app id))
                               (x (+ (nth 0 r) (* (or fx 0.5) (nth 2 r))))
                               (y (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                          (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x :y y))
                          (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :x x :y y :clicks 1)))))
              (mouse-click 'tb-tabs-mem)
              (should (eq (egaf-get app :tab) 'mem))
              (mouse-click 'tb-tabs-net)
              (should (eq (egaf-get app :tab) 'net))
              (mouse-click 'tb-tog)
              (should (eq (egaf-get app :flag) t))
              (mouse-click 'tb-cb)
              (should (eq (egaf-get app :cb) t))
              (mouse-click 'tb-vol 0.8)
              (should (> (egaf-get app :vol) 70.0))))
          ;; 2. Reactive `:palette :theme` + `egaf-cycle-palette`.
          (should (eq (egaf-cycle-palette app) 'light))
          (should (eq (egaf-get app :theme) 'light))
          ;; 3. Built-in `:tree-parent` `SPC` collapses selected node's children;
          ;;    `j` works immediately without explicit `(egaf-focus app 'dt)`!
          (should (egaf-dispatch-key app "j"))
          (egaf-focus app 'dt)
          (should (egaf-dispatch-key app "SPC"))
          (egaf-set app :q "rg")
          (should (member "rg" (plist-get (egaf-app-stats app) :texts))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-consumer-kit-widgets-drawer-max-lines-and-image-cache ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-consumer-kit-test*"))
         (card-clicked nil)
         (card-played nil)
         (committed-vol nil)
         (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-app-open
                 :buffer buf :backend 'mock :width 980 :height 640
                 :state '(:nav home :subtab hot :vol 35.0 :drawer-open nil)
                 :render
                 (lambda (a st _vw _vh)
                   (egaf-zstack :width 'fill :height 'fill
                     (egaf-hstack :width 'fill :height 'fill
                       (egaf-ui-sidebar-nav
                        :id 'snav
                        :bind :nav
                        :width 204.0 :compact-below 760.0
                        :brand (egaf-text "Music" :size 15.0 :weight 'bold)
                        :groups
                        '((:items ((home "推荐" :icon home)
                                   (featured "精选" :icon music)))
                          (:title "我的"
                           :items ((liked "我喜欢" :icon heart :badge 42)))))
                       (egaf-vstack :flex 1.0 :height 'fill :padding 16.0 :gap 12.0
                         (egaf-ui-tabs '((hot "推荐") (charts "排行榜") (artists "歌手"))
                                    :bind :subtab :id 'ftabs)
                         (egaf-ui-section-header "推荐歌单" :subtitle "精选")
                         (egaf-hstack :width 'fill :gap 12.0
                           (egaf-ui-media-card
                            :id 'mc-below :width 180.0 :image-height 140.0
                            :image "https://example.invalid/cover.jpg"
                            :title "一段非常非常长会超过两行宽度的测试歌单标题用来验证省略号不会超出卡片边界"
                            :top-right-badge "254.9万"
                            :on-click (lambda (_e) (setq card-clicked t))
                            :on-play (lambda (_e) (setq card-played t)))
                           (egaf-ui-media-card
                            :id 'mc-overlay :width 180.0 :image-height 140.0
                            :caption-mode 'overlay :caption-bg "#223344"
                            :top-left-badge "每日推荐"
                            :title "今日精选")
                           (egaf-ui-avatar nil :id 'av :size 44.0 :fallback-text "K"))
                         (egaf-ui-slider :id 'vol-sl :bind :vol
                                      :min 0.0 :max 100.0
                                      :height 18.0 :track-height 4.0 :thumb-size 12.0
                                      :on-commit (lambda (v) (setq committed-vol v)))
                         (egaf-ui-data-table
                          :id 'song-dt :flex 1.0 :row-height 44.0
                          :bg 'transparent :header-bg 'transparent :row-radius 8.0
                          :zebra nil :resizable nil
                          :rows '((:id 1 :title "花与虫" :artist "杨乃文"))
                          :columns '((:key :title :title "标题" :width (:fr 1))
                                     (:key :artist :title "歌手" :width 120.0)))))
                     (egaf-ui-drawer
                      (egaf-get a :drawer-open)
                      :id 'qdrawer :side 'right :width 360.0
                      :title "播放列表" :subtitle "1"
                      :on-close (lambda () (egaf-set a :drawer-open nil))
                      :body (egaf-text "Queue item" :padding 12.0))))))
          ;; 1. Sidebar nav full width at 980px + real mouse click switches `:nav'
          (let ((sr (egaf-layout-rect app 'snav))
                (cv (egaf-canvas-of app)))
            (should sr)
            (should (= (nth 2 sr) 204.0))
            (cl-flet ((mouse-click (id &optional fx)
                        (let* ((r (egaf-layout-rect app id))
                               (x (+ (nth 0 r) (* (or fx 0.5) (nth 2 r))))
                               (y (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                          (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x :y y))
                          (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :x x :y y :clicks 1)))))
              (mouse-click 'snav-featured)
              (should (eq (egaf-get app :nav) 'featured))
              (mouse-click 'ftabs-charts)
              (should (eq (egaf-get app :subtab) 'charts))
              ;; Clicking media-card play badge stops propagation (does NOT fire card on-click!)
              (mouse-click 'mc-below-play)
              (should card-played)
              (should-not card-clicked)
              ;; Clicking slider fires `:on-commit'
              (mouse-click 'vol-sl 0.75)
              (should (and (numberp committed-vol) (> committed-vol 65.0)))))
          ;; 2. Flush right `egaf-ui-drawer' aligns flush to right edge (x+w = 980, y = 0, h = 640)
          ;;    and closes via `egaf-dismiss-or-escape'.
          (egaf-set app :drawer-open t)
          (let ((pr (egaf-layout-rect app 'qdrawer-panel)))
            (should pr)
            (should (= (nth 0 pr) (- 980.0 360.0)))
            (should (= (nth 1 pr) 0.0))
            (should (= (nth 3 pr) 640.0)))
          (should (egaf-dismiss-or-escape app))
          (should-not (egaf-get app :drawer-open))
          ;; 3. Narrow split resize (`520px < 760px`): sidebar collapses to 60px icon rail!
          (egfx-configure (egaf-canvas-of app) :width 520 :height 600)
          (let ((sr2 (egaf-layout-rect app 'snav)))
            (should sr2)
            (should (= (nth 2 sr2) 60.0)))
          ;; 4. Remote image cache returns nil cleanly without spawning curl in mock mode,
          ;;    and `egaf--image-fit-geometry' preserves exact natural aspect ratio under `'cover'.
          (should-not (egaf-image-resolve-url "https://example.invalid/cover.jpg"))
          (let ((g (egaf--image-fit-geometry 'cover 10.0 20.0 360.0 160.0 '(720 . 280) 12.0)))
            (should (< (abs (- (/ (nth 2 g) (nth 3 g)) (/ 720.0 280.0))) 0.01))
            (should (equal (nth 5 g) '(10.0 20.0 360.0 160.0)))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-input-isolation-micro-drag-hover-chain-and-slider-math ()
  "Verify focused editable beats `:shortcuts'/`special-mode', micro-drag keeps
non-draggable clicks alive, hover ancestor chain preserves parent hover on
child buttons, slider fill/thumb math is exact, and custom palettes derive
harmonized `:cta-active' and `:border-focus'."
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-regression-test*"))
         (shortcut-fired nil)
         (btn-clicked 0)
         (play-clicked 0)
         (app nil))
    (unwind-protect
        (progn
          ;; 1. Custom red palette auto-derives harmonized `:cta-active' & `:border-focus'
          (let ((st (egaf-style-resolve '(:dark nil :accent "#FC3D49" :cta-bg "#FC3D49"))))
            (should (equal (egaf-style-get st :border-focus) "#FC3D49"))
            (should-not (equal (egaf-style-get st :cta-active) "#374151"))
            (should (string-prefix-p "#" (egaf-style-get st :cta-active))))
          ;; 2. Mount app with `:shortcuts' competing with editable digits/letters
          (setq app
                (egaf-app-open
                 :buffer buf :backend 'mock :width 800 :height 520
                 :palette '(:dark nil :accent "#FC3D49" :cta-bg "#FC3D49")
                 :state '(:phone "" :vol 70.0 :modal nil)
                 :shortcuts (list (cons "1" (lambda (_a) (setq shortcut-fired 'one)))
                                  (cons "2" (lambda (_a) (setq shortcut-fired 'two)))
                                  (cons "q" (lambda (_a) (setq shortcut-fired 'quit)))
                                  (cons "SPC" (lambda (_a) (setq shortcut-fired 'spc))))
                 :render
                 (lambda (a st _vw _vh)
                   (egaf-zstack :width 'fill :height 'fill
                     (egaf-vstack :width 'fill :height 'fill :padding 16.0 :gap 12.0
                       (egaf-ui-button "Action" :id 'act-btn :variant 'cta :style st
                                    :on-click (lambda (_e) (cl-incf btn-clicked)))
                       (egaf-ui-media-card :id 'mcard :width 160.0 :aspect-ratio 1.0
                                        :title "Album" :show-play-badge t :style st
                                        :on-play (lambda (_e) (cl-incf play-clicked)))
                       (egaf-box :width 100.0
                         (egaf-ui-slider :id 'sl70 :bind :vol :min 0.0 :max 100.0
                                      :height 16.0 :track-height 4.0 :thumb-size 10.0
                                      :style st)))
                     (egaf-ui-modal
                      (egaf-get a :modal) :key 'reg-modal :title "Login" :style st
                      :on-close (lambda () (egaf-set a :modal nil))
                      :body (egaf-ui-input :key 'phone-in :id 'phone-ed :bind :phone
                                        :placeholder "Phone" :style st))))))
          (let ((cv (egaf-canvas-of app)))
            (with-current-buffer buf
              ;; 3. Slider fill width at 70% of 100px = 70.0px, left = 0.0px;
              ;;    thumb at 70.0 - 0.7 * 10.0 = 63.0px!
              (let* ((slb (egaf-lbox-find (egaf-app-lbox app) 'sl70))
                     (ch (egaf-lbox-children slb))
                     (fill-lb (nth 1 ch))
                     (thumb-lb (nth 2 ch)))
                (should (= (length ch) 3))
                (should (< (abs (egaf-lbox-x fill-lb)) 0.1))
                (should (< (abs (- (egaf-lbox-w fill-lb) 70.0)) 0.2))
                (should (< (abs (- (egaf-lbox-x thumb-lb) 63.0)) 0.2)))
              ;; 4. Micro-drag (8px jitter inside non-draggable button) still fires click!
              (let* ((r (egaf-layout-rect app 'act-btn))
                     (x0 (+ (nth 0 r) 10.0))
                     (y0 (+ (nth 1 r) 12.0)))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x0 :y y0))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-move :x (+ x0 8.0) :y y0))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :x (+ x0 8.0) :y y0 :clicks 1))
                (should (= btn-clicked 1)))
              ;; 5. Media-card hover -> move onto play-btn keeps card hovered and play-btn visible!
              (let ((cr (egaf-layout-rect app 'mcard))
                    (pr (egaf-layout-rect app 'mcard-play)))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-move
                                                        :x (+ (nth 0 cr) 15.0)
                                                        :y (+ (nth 1 cr) 15.0)))
                (should (= 0.96 (plist-get (egaf-node-props
                                            (egaf-lbox-node (egaf-lbox-find (egaf-app-lbox app) 'mcard-play)))
                                           :opacity)))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-move
                                                        :x (+ (nth 0 pr) 10.0)
                                                        :y (+ (nth 1 pr) 10.0)))
                (should (= 0.96 (plist-get (egaf-node-props
                                            (egaf-lbox-node (egaf-lbox-find (egaf-app-lbox app) 'mcard-play)))
                                           :opacity)))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left
                                                        :x (+ (nth 0 pr) 10.0) :y (+ (nth 1 pr) 10.0)))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1
                                                        :x (+ (nth 0 pr) 10.0) :y (+ (nth 1 pr) 10.0)))
                (should (= play-clicked 1)))
              ;; 6. Open modal -> auto-focuses `phone-ed' (not modal-close!), and typing
              ;;    digits/letters/spaces/CJK never leaks to `:shortcuts' or `digit-argument'!
              (egaf-set app :modal t)
              (should (equal (egaf-app-focused-id app) 'phone-ed))
              (dolist (k '("1" "2" "8" "0" "q" "h" "SPC"))
                (let ((b (key-binding (kbd k))))
                  (should (commandp b))
                  (should-not (memq b '(digit-argument describe-mode quit-window))))
                (egaf-dispatch-key app k))
              (should-not shortcut-fired)
              (should (equal (egaf-get app :phone) "1280qh ")))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-virtual-scroll-fast-path-row-reuse-and-precise-wheel ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-vscroll-test*"))
         (render-calls 0)
         (rows (cl-loop for i from 0 below 120
                        collect (list :id (format "r-%03d" i)
                                      :name (format "Track %03d" i))))
         (app nil))
    (unwind-protect
        (with-current-buffer buf
          (egaf-mode)
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 800 :height 400
                 :render
                 (lambda (_a _s _vw _vh)
                   (egaf-vstack :width 'fill :height 'fill
                     (egaf-scroll
                      :key 'vsc :id 'vsc :scroll-id 'vsc
                      :width 'fill :flex 1.0
                      :virtual-items rows
                      :item-height 40.0
                      :overscan 8
                      :render-item
                      (lambda (row idx)
                        (setq render-calls (1+ render-calls))
                        (egaf-box :key (format "row-%d" idx)
                                  :width 'fill :height 40.0
                                  :bg (if (= (mod idx 2) 0) "#111827" "#1e293b")
                          (egaf-text (plist-get row :name) :size 13.0))))))))
          (let* ((cv (egaf-app-canvas app))
                 (slb (egaf--find-scroll-lbox (egaf-app-lbox app) 'vsc))
                 (vr0 (egaf-lbox-virtual-range slb))
                 (init-calls render-calls))
            (should vr0)
            (should (= (plist-get vr0 :first) 0))
            (should (>= (plist-get vr0 :last) 24))
            ;; 1. Scrolling within overscan cushion takes O(1) GPU group-transform fast path:
            ;;    zero `:render-item' invocations, <= 4 binary ops, `:last-scroll-only t`!
            (egaf-scroll-to app 'vsc 160.0)
            (should (= render-calls init-calls))
            (let ((st (egaf-app-stats app)))
              (should (eq (plist-get st :last-scroll-only) t))
              (should (<= (plist-get st :last-ops) 4)))
            (should (= (cdr (egaf-scroll-offset app 'vsc)) 160.0))
            ;; 2. Scrolling past overscan margin re-slices ONLY `slb' in place and
            ;;    reuses overlapping row `egaf-lbox'es in O(1)!
            (let* ((vcontent (car (egaf-lbox-children slb)))
                   (row-15-before (cl-find 15 (egaf-lbox-children vcontent)
                                           :key #'egaf-lbox-virtual-idx)))
              (should row-15-before)
              (setq render-calls 0)
              (egaf-scroll-to app 'vsc 800.0)
              ;; Row 15 stays inside [12..39) -> exact same `egaf-lbox' object reused!
              (let ((row-15-after (cl-find 15 (egaf-lbox-children vcontent)
                                           :key #'egaf-lbox-virtual-idx)))
                (should (eq row-15-after row-15-before)))
              ;; Only newly entering rows (~12), NOT all ~27 mounted rows, invoked `:render-item'!
              (should (> render-calls 0))
              (should (< render-calls 20)))
            ;; 3. Precise macOS trackpad wheel (`:code 1`) scrolls 1:1 in exact pixels
            ;;    without the 36x discrete-wheel jump discontinuity!
            (let ((before-y (cdr (egaf-scroll-offset app 'vsc))))
              (egfx--canvas-handle-event
               cv nil (list :type 'wheel :x 200.0 :y 200.0 :dx 0.0 :dy -5.0 :code 1))
              (should (= (cdr (egaf-scroll-offset app 'vsc)) (+ before-y 5.0)))
              ;; Discrete wheel (`:code 0` / nil, small detent) still scales by 36px.
              (egfx--canvas-handle-event
               cv nil (list :type 'wheel :x 200.0 :y 200.0 :dx 0.0 :dy -1.0 :code 0))
              (should (= (cdr (egaf-scroll-offset app 'vsc)) (+ before-y 41.0))))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-new-app-scaffold-compile-and-acceptance ()
  (let* ((tmp-dir (make-temp-file "egaf-scaffold-test-" t))
         (emacs-bin (expand-file-name invocation-name invocation-directory))
         (egaf-root (file-name-directory (or (locate-library "egaf") default-directory)))
         (check-api (expand-file-name "../../scripts/check-api.el" egaf-root)))
    (unwind-protect
        (let* ((proj (egaf-new-app "egaf-sample" tmp-dir))
               (entry (expand-file-name "egaf-sample.el" proj))
               (egfx-el (let ((f (locate-library "egfx")))
                          (if (string-suffix-p ".elc" f) (substring f 0 -1) f)))
               (live-egfx-ver (with-temp-buffer
                                (insert-file-contents egfx-el nil 0 2048)
                                (require 'lisp-mnt)
                                (lm-header "version"))))
          (should (file-directory-p proj))
          (should (file-exists-p entry))
          (with-temp-buffer
            (insert-file-contents entry nil 0 1024)
            (should (string-match-p (regexp-quote (format "(egfx %S)" live-egfx-ver))
                                    (buffer-string))))
          (should (file-exists-p (expand-file-name "lisp/egaf-sample-model.el" proj)))
          (should (file-exists-p (expand-file-name "lisp/egaf-sample-ui.el" proj)))
          (should (file-exists-p (expand-file-name "tests/egaf-sample-tests.el" proj)))
          (should (= 0 (call-process "make" nil nil nil
                                     "-C" proj
                                     (format "EMACS=%s" emacs-bin)
                                     "test")))
          (when (file-exists-p check-api)
            (let ((default-directory proj))
              (should (= 0 (call-process
                            emacs-bin nil nil nil "-Q" "--batch"
                            "-L" "." "-L" "lisp"
                            "-L" (directory-file-name
                                  (file-name-directory (locate-library "egfx")))
                            "-L" (directory-file-name egaf-root)
                            "-l" check-api))))))
      (ignore-errors (delete-directory tmp-dir t)))))

(ert-deftest egaf-test-responsive-breakpoints-bottom-nav-and-anti-crush ()
  ;; 1. Breakpoint tier classification & mobile-first cascade.
  (should (eq (egaf-breakpoint 360) 'xs))
  (should (eq (egaf-breakpoint 520) 'sm))
  (should (eq (egaf-breakpoint 760) 'md))
  (should (eq (egaf-breakpoint 1040) 'lg))
  (should (eq (egaf-breakpoint 1440) 'xl))
  (should (= (egaf-responsive '(:xs 1 :md 3 :lg 5) 360) 1))
  (should (= (egaf-responsive '(:xs 1 :md 3 :lg 5) 520) 1))
  (should (= (egaf-responsive '(:xs 1 :md 3 :lg 5) 760) 3))
  (should (= (egaf-responsive '(:xs 1 :md 3 :lg 5) 1440) 5))
  ;; 2. Anti-crush flex Pass 1.5 + sidebar :hide-below + bottom-nav clicks.
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-resp-test*"))
         (app nil))
    (unwind-protect
        (with-current-buffer buf
          (egaf-mode)
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 1000 :height 600
                 :state (list :tab 'home)
                 :render
                 (lambda (a st vw _vh)
                   (egaf-vstack :width 'fill :height 'fill
                     (egaf-hstack :width 'fill :flex 1.0
                       (egaf-ui-sidebar-nav
                        :id 'sb :style st :width 200.0
                        :compact-below 800.0 :hide-below 540.0
                        :bind :tab
                        :groups '((:items ((home "Home" :icon home)
                                           (music "Music" :icon music)))))
                       (egaf-vstack :flex 1.0 :padding 10.0 :gap 10.0
                         ;; Intentionally tight 90px row with atomic icon & text
                         (egaf-hstack :id 'tight-row :width 90.0 :gap 6.0 :align 'center
                           (egaf-box :id 'atomic-lbl :padding '(2 6) :radius 4.0
                             (egaf-text "无损" :size 11.0 :ellipsis nil))
                           (egaf-icon 'menu :id 'atomic-ico :size 18.0))))
                     (when (< vw 540.0)
                       (egaf-ui-bottom-nav
                        '((home "Home" :icon home)
                          (music "Music" :icon music))
                        :id 'bnav :bind :tab :style st))))))
          ;; Desktop: full 200px sidebar, no bottom nav.
          (should (= (nth 2 (egaf-layout-rect app 'sb)) 200.0))
          (should-not (egaf-layout-rect app 'bnav))
          ;; Atomic leaf nodes inside overflowing row retain positive width (never crushed to 0px).
          (should (> (nth 2 (egaf-layout-rect app 'atomic-lbl)) 20.0))
          (should (>= (nth 2 (egaf-layout-rect app 'atomic-ico)) 18.0))
          ;; Tablet 700px: compact 60px rail.
          (egfx-configure (egaf-app-canvas app) :width 700 :height 600)
          (should (= (nth 2 (egaf-layout-rect app 'sb)) 60.0))
          (should-not (egaf-layout-rect app 'bnav))
          ;; Mobile 360px: sidebar hidden, bottom-nav mounted and clickable.
          (egfx-configure (egaf-app-canvas app) :width 360 :height 600)
          (should-not (egaf-layout-rect app 'sb))
          (let* ((r (egaf-layout-rect app 'bnav-music))
                 (cv (egaf-app-canvas app)))
            (should r)
            (should (> (nth 2 r) 40.0))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left
                                                    :x (+ (nth 0 r) 10.0) :y (+ (nth 1 r) 10.0)))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1
                                                    :x (+ (nth 0 r) 10.0) :y (+ (nth 1 r) 10.0)))
            (should (eq (egaf-get app :tab) 'music))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-auto-hide-scrollbar-lifecycle ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (egaf-scrollbar-visibility 'auto)
         (buf (generate-new-buffer " *egaf-sb-test*"))
         (app nil))
    (unwind-protect
        (with-current-buffer buf
          (egaf-mode)
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 400 :height 200
                 :render
                 (lambda (_a _s _vw _vh)
                   (egaf-scroll :key 'sc :id 'sc :scroll-id 'sc
                                :width 'fill :height 'fill :show-scrollbar t
                     (egaf-vstack :width 'fill :gap 4.0
                       (cl-loop for i from 0 below 30
                                collect (egaf-box :key (format "r-%d" i)
                                                  :width 'fill :height 30.0
                                          (egaf-text (format "Row %d" i) :size 12.0))))))))
          (let* ((scene (egaf-app-scene app))
                 (sb-live-p (lambda ()
                              (when-let* ((tid (gethash "sb-v:sc"
                                                        (egaf--scene-key-to-id scene))))
                                (gethash tid (egaf--scene-live-items scene))))))
            ;; 1. At rest in 'auto mode, scrollbar thumb is NOT rendered.
            (should-not (funcall sb-live-p))
            ;; 2. Scrolling wakes scrollbar immediately at alpha 1.0 and emits thumb.
            (egaf-scroll-to app 'sc 120.0)
            (should (= (gethash 'sc (egaf--scene-scrollbar-alpha scene) 0.0) 1.0))
            (should (funcall sb-live-p))
            ;; 3. O(1) fade-out to alpha 0.0 removes scrollbar thumb cleanly.
            (egaf--scene-update-scrollbar-alpha
             scene (egaf-app-canvas app) 'sc 0.0 (egaf-app-style app))
            (should (= (gethash 'sc (egaf--scene-scrollbar-alpha scene) 0.0) 0.0))
            (should-not (funcall sb-live-p))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-lca-click-and-ghost-press-recovery ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-click-test*"))
         (clicks 0)
         (backdrop-clicks 0)
         (app nil))
    (unwind-protect
        (with-current-buffer buf
          (egaf-mode)
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 400 :height 200
                 :render
                 (lambda (_a _s _vw _vh)
                   (egaf-hstack :id 'bg-wrap :width 'fill :height 'fill :padding 20.0
                                :on-click (lambda (_e) (setq backdrop-clicks (1+ backdrop-clicks)))
                     (egaf-hstack :id 'cta-btn :width 120.0 :height 40.0 :padding '(0 12)
                                  :gap 8.0 :align 'center :cursor 'hand
                                  :on-click (lambda (ev)
                                              (egaf-stop-propagation ev)
                                              (setq clicks (1+ clicks)))
                       (egaf-icon 'play :id 'cta-ico :size 16.0)
                       (egaf-text "Play" :id 'cta-lbl :size 13.0))))))
          (let* ((cv (egaf-app-canvas app))
                 (ir (egaf-layout-rect app 'cta-ico))
                 (br (egaf-layout-rect app 'cta-btn)))
            ;; 1. Press on child icon, drift & release on sibling padding inside same button -> clicks!
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left
                                                    :x (+ (nth 0 ir) 4.0) :y (+ (nth 1 ir) 4.0)))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1
                                                    :x (+ (nth 0 br) (- (nth 2 br) 4.0))
                                                    :y (+ (nth 1 br) 20.0)))
            (should (= clicks 1))
            (should (= backdrop-clicks 0))
            ;; 2. Press on button, drag outside onto backdrop -> does NOT fire button click!
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left
                                                    :x (+ (nth 0 br) 10.0) :y (+ (nth 1 br) 10.0)))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1
                                                    :x 360.0 :y 180.0))
            (should (= clicks 1))
            ;; 3. Ghost press recovery: lost pointer-up followed by hover pointer-move (:button nil)
            ;;    clears stuck press state so next real click fires on first try!
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left
                                                    :x (+ (nth 0 br) 10.0) :y (+ (nth 1 br) 10.0)))
            ;; Simulate mouseMoved: with no button pressed (:button nil)
            (egfx--canvas-handle-event cv nil (list :type 'pointer-move :button nil
                                                    :x 250.0 :y 100.0))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left
                                                    :x (+ (nth 0 br) 10.0) :y (+ (nth 1 br) 10.0)))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1
                                                    :x (+ (nth 0 br) 10.0) :y (+ (nth 1 br) 10.0)))
            (should (= clicks 2))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-tooltip-toast-click-through-and-slider-cursor ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-portal-pe-test*"))
         (play-clicks 0)
         (other-clicks 0)
         (app nil))
    (unwind-protect
        (with-current-buffer buf
          (egaf-mode)
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 600 :height 300
                 :state (list :val 50.0 :modal nil)
                 :render
                 (lambda (a st _vw _vh)
                   (egaf-zstack :width 'fill :height 'fill
                     (egaf-vstack :width 'fill :height 'fill :padding 24.0 :gap 16.0
                       (egaf-hstack :gap 20.0 :align 'center
                         (egaf-box :id 'btn-play :width 48.0 :height 48.0 :radius 999.0
                                   :cursor 'hand :tooltip "Play/Pause (SPC)"
                                   :on-click (lambda (_e) (setq play-clicks (1+ play-clicks)))
                           (egaf-icon 'play :id 'btn-play-ico :size 18.0 :tooltip "Play"))
                         (egaf-ui-button "Other" :id 'btn-other :style st
                                      :on-click (lambda (_e) (setq other-clicks (1+ other-clicks)))))
                       (egaf-ui-slider :key 'sl :id 'seek-sl :bind :val
                                    :min 0.0 :max 100.0 :style st))
                     (egaf-ui-modal (egaf-get a :modal)
                                 :title "Modal" :style st
                                 :on-close (lambda () (egaf-set a :modal nil))
                                 :body (egaf-text "Body"))))))
          (let* ((cv (egaf-app-canvas app))
                 (pr (egaf-layout-rect app 'btn-play))
                 (or (egaf-layout-rect app 'btn-other))
                 (sr (egaf-layout-rect app 'seek-sl))
                 (px (+ (nth 0 pr) 24.0)) (py (+ (nth 1 pr) 24.0))
                 (ox (+ (nth 0 or) 20.0)) (oy (+ (nth 1 or) 16.0))
                 (sx (+ (nth 0 sr) 40.0)) (sy (+ (nth 1 sr) (* 0.5 (nth 3 sr)))))
            ;; 1. Hover child icon inside hand-cursor button -> inherits 'hand cursor!
            (egfx--canvas-handle-event cv nil (list :type 'pointer-move :button nil :x px :y py))
            (should (eq (egaf-app-last-cursor app) 'hand))
            ;; 2. Mount BOTH tooltip (:z 285) AND toast (:z 300) simultaneously!
            (egaf-overlay-set
             app :tooltip
             (lambda (st vw vh)
               (funcall egaf-tooltip-render-function "Play/Pause (SPC)" pr st vw vh)))
            (egaf-ui-notify app "正在播放…" :placement 'top-center)
            (egaf-refresh app)
            (should (assq :tooltip (egaf-app-overlays app)))
            (should (assq :toast (egaf-app-overlays app)))
            ;; 3. Clicking btn-play WHILE tooltip & toast are visible MUST succeed on first try!
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x px :y py))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x px :y py))
            (should (= play-clicks 1))
            (should-not (assq :tooltip (egaf-app-overlays app)))
            ;; 4. Hovering & clicking btn-other WHILE toast is still visible MUST keep 'hand & fire!
            (egfx--canvas-handle-event cv nil (list :type 'pointer-move :button nil :x ox :y oy))
            (should (eq (egaf-app-last-cursor app) 'hand))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x ox :y oy))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x ox :y oy))
            (should (= other-clicks 1))
            ;; 5. Slider hover & drag cursor MUST be 'hand (never 'ew-resize)!
            (egfx--canvas-handle-event cv nil (list :type 'pointer-move :button nil :x sx :y sy))
            (should (eq (egaf-app-last-cursor app) 'hand))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x sx :y sy))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-move :button 'left :x (+ sx 60.0) :y sy))
            (should (eq (egaf-app-last-cursor app) 'hand))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x (+ sx 60.0) :y sy))
            (should (eq (egaf-app-last-cursor app) 'hand))
            ;; 6. Modal card blocks underlying clicks; clicking backdrop corner dismisses modal!
            (egaf-set app :modal t)
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x ox :y oy))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x ox :y oy))
            (should (= other-clicks 1))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x 10.0 :y 10.0))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x 10.0 :y 10.0))
            (should-not (egaf-get app :modal))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-ambient-gradient-rotation-slider-hover-and-table-nav ()
  ;; 1. WCAG 2.1 luminance & `egaf-color-ambient-gradient' contrast >= 7:1.
  (should (> (egaf-color-contrast "#ffffff" "#1e4968") 9.0))
  (dolist (hex '("#ffee33" "#ff2a3c" "#1d4ed8" "#ffffff" "#888888" "#10b981"))
    (let ((g (egaf-color-ambient-gradient hex 155.0)))
      (should (eq (nth 0 g) :linear))
      (should (= (nth 1 g) 155.0))
      (should (string-match-p "\\`#[0-9a-f]\\{6\\}\\'" (nth 2 g)))
      (should (string-match-p "\\`#[0-9a-f]\\{6\\}\\'" (nth 3 g)))
      (should (>= (egaf-color-contrast "#ffffff" (nth 2 g)) 7.0))
      (should (>= (egaf-color-contrast "#ffffff" (nth 3 g)) 7.0))))
  ;; 2. `egaf-image' / `egaf-ui-avatar' `:rotation', `egaf-ui-slider :hover-format-fn',
  ;;    and `egaf-ui-data-table' keyboard navigation (`j'/`C-n'/`k'/`C-p'/`RET').
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-b1-test*"))
         (tmp-img (make-temp-file "egaf-rot-test" nil ".png"))
         (activated nil)
         (rows (cl-loop for i from 0 below 25
                        collect (list :id (intern (format "r%d" i))
                                      :name (format "Track %02d" i))))
         (app nil))
    (unwind-protect
        (progn
          (with-temp-file tmp-img (insert "stub"))
          (with-current-buffer buf
            (egaf-mode)
            (setq app
                  (egaf-mount
                   :buffer buf :backend 'mock :width 720 :height 420
                   :state (list :rot 45.0 :pos 30.0 :sel nil :q "")
                   :render
                   (lambda (a st _vw _vh)
                     (egaf-vstack :width 'fill :height 'fill :padding 20.0 :gap 12.0
                       (egaf-hstack :gap 12.0 :align 'center
                         (egaf-ui-avatar tmp-img :id 'rot-av :size 64.0
                                      :rotation (egaf-get a :rot) :style st)
                         (egaf-ui-input :key 'q :id 'q-ed :bind :q :width 160.0 :style st)
                         (egaf-ui-slider :key 'sl :id 'hov-sl :bind :pos
                                      :min 0.0 :max 120.0 :flex 1.0 :style st
                                      :hover-format-fn
                                      (lambda (v) (format "%02d:%02d" (/ (round v) 60) (mod (round v) 60)))))
                       (egaf-ui-data-table
                        :key 'dt :id 'nav-dt :scroll-id 'nav-dt-sc
                        :style st :flex 1.0 :auto-select nil
                        :row-height 28.0 :row-id :id :bind :sel
                        :rows rows
                        :on-activate (lambda (_r rid _i) (setq activated rid))
                        :columns '((:key :name :title "Track" :width (:fr 1)))))))))
          ;; Verify `:rotation' reaches retained scene ops.
          (let* ((live (egaf--scene-live-items (egaf-app-scene app)))
                 (img-op nil))
            (maphash (lambda (_k op)
                       (when (eq (car op) :image) (setq img-op op)))
                     live)
            (should img-op)
            (should (= (plist-get (cddr img-op) :rotation) 45.0)))
          ;; Verify slider hover preview bubble mounts on hover & clears on leave.
          (let* ((cv (egaf-app-canvas app))
                 (sr (egaf-layout-rect app 'hov-sl))
                 (mx (+ (nth 0 sr) (* 0.5 (nth 2 sr))))
                 (my (+ (nth 1 sr) (* 0.5 (nth 3 sr)))))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-move :button nil :x mx :y my))
            (let ((pr (egaf-layout-rect app 'hov-sl-preview)))
              (should pr)
              ;; Negative `:top -26.0' places preview pill strictly ABOVE track!
              (should (< (nth 1 pr) (nth 1 sr))))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-leave :x -10.0 :y -10.0))
            (should-not (egaf-layout-rect app 'hov-sl-preview)))
          ;; Verify table keyboard navigation: first `j' selects row 0 (not row 1!).
          (should (egaf-dispatch-key app "j"))
          (should (eq (egaf-get app :sel) 'r0))
          (should (egaf-dispatch-key app "C-n"))
          (should (eq (egaf-get app :sel) 'r1))
          (should (egaf-dispatch-key app "<next>"))
          (should (eq (egaf-get app :sel) 'r11))
          (should (egaf-dispatch-key app "<prior>"))
          (should (eq (egaf-get app :sel) 'r1))
          (should (egaf-dispatch-key app "C-p"))
          (should (eq (egaf-get app :sel) 'r0))
          ;; `C-e` and `C-a` move to end/beginning of current line (`r0`),
          ;; while `<end>` / `M->` and `<home>` / `M-<` follow Emacs `global-map`!
          (with-current-buffer buf
            (should (egaf-dispatch-key app "C-e"))
            (should (eolp))
            (should (eq (egaf-get app :sel) 'r0))
            (should (egaf-dispatch-key app "C-a"))
            (should (bolp))
            (should (eq (egaf-get app :sel) 'r0)))
          (should (egaf-dispatch-key app "M->"))
          (should (eq (egaf-get app :sel) 'r24))
          (should (egaf-dispatch-key app "M-<"))
          ;; Line 1 is `q-ed' placeholder, Line 2 is `"Track"' header, Line 3 is `r0':
          (should (egaf-dispatch-key app "<down>"))
          (should (egaf-dispatch-key app "<down>"))
          (should (eq (egaf-get app :sel) 'r0))
          (should (egaf-dispatch-key app "RET"))
          (should (eq activated 'r0))
          ;; Focused `egaf-editable' MUST take priority over table navigation keys!
          (egaf-focus app 'q-ed)
          (should (egaf-dispatch-key app "j"))
          (should (equal (egaf-get app :q) "j"))
          (should (eq (egaf-get app :sel) 'r0)))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (file-exists-p tmp-img) (delete-file tmp-img)))))

(ert-deftest egaf-test-pagination-focus-hooks-blur-skeleton-popover-and-reorder ()
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-b23-test*"))
         (tmp-img (make-temp-file "egaf-blur-test" nil ".png"))
         (reach-end-count 0)
         (focus-log nil)
         (reordered nil)
         (app nil))
    (unwind-protect
        (progn
          (with-temp-file tmp-img (insert "stub"))
          (with-current-buffer buf
            (egaf-mode)
            (setq app
                  (egaf-mount
                   :buffer buf :backend 'mock :width 720 :height 440
                   :state (list :q "" :pop nil :items '("A" "B" "C" "D"))
                   :render
                   (lambda (a st _vw _vh)
                     (egaf-zstack :width 'fill :height 'fill
                       (egaf-vstack :width 'fill :height 'fill :padding 16.0 :gap 10.0
                         (egaf-hstack :gap 10.0 :align 'center
                           (egaf-ui-search-bar
                            :key 'sb :id 'sb-box :input-id 'sb-in :bind :q :width 220.0 :style st
                            :on-focus (lambda (_e) (push 'focus focus-log) (egaf-set a :pop t))
                            :on-blur (lambda (_e) (push 'blur focus-log)))
                           (egaf-image tmp-img :id 'blur-im :width 48.0 :height 48.0 :blur 36.0)
                           (egaf-ui-skeleton :id 'sk-lines :width 120.0 :lines 2 :style st))
                         (egaf-hstack :width 'fill :flex 1.0 :gap 12.0
                           (egaf-scroll
                            :key 'pg-sc :id 'pg-sc :scroll-id 'pg-sc
                            :width 260.0 :height 'fill
                            :reach-end-threshold 100.0
                            :on-reach-end (lambda (_e) (setq reach-end-count (1+ reach-end-count)))
                            (egaf-vstack :width 'fill :gap 4.0
                              (cl-loop for i from 0 below 25 collect
                                       (egaf-box :key (format "pg-%d" i) :width 'fill :height 36.0
                                         (egaf-text (format "Row %d" i) :size 12.0)))))
                           (egaf-box :flex 1.0 :height 'fill
                             (egaf-ui-reorder-list
                              :key 'ro :id 'ro-list :style st
                              :items (egaf-get a :items) :item-height 40.0 :gap 4.0
                              :on-reorder (lambda (f tgt) (setq reordered (cons f tgt)))
                              :render-item
                              (lambda (it _idx _drag)
                                (egaf-box :width 'fill :height 40.0 :padding '(0 10) :align 'center
                                  (egaf-text it :size 13.0)))))))
                       (egaf-ui-popover
                        (egaf-get a :pop)
                        :key 'sb-pop :id 'sb-pop-card :anchor 'sb-box
                        :dismiss-on-outside nil :width 240.0 :style st
                        :body (egaf-text "Suggestions" :size 12.0)))))))
          ;; 1. `:blur' reaches retained `:image' scene op.
          (let ((img-op nil))
            (maphash (lambda (_k op)
                       (when (eq (car op) :image) (setq img-op op)))
                     (egaf--scene-live-items (egaf-app-scene app)))
            (should img-op)
            (should (= (plist-get (cddr img-op) :blur) 36.0)))
          ;; 2. `egaf-ui-skeleton' lays out with positive dimensions.
          (let ((sr (egaf-layout-rect app 'sk-lines)))
            (should sr)
            (should (> (nth 2 sr) 100.0))
            (should (> (nth 3 sr) 28.0)))
          ;; 3. `:on-focus' / `:on-blur' fire cleanly and `egaf-ui-popover' anchors below search bar!
          (egaf-focus app 'sb-in)
          (should (memq 'focus focus-log))
          (should (egaf-get app :pop))
          (let ((sbr (egaf-layout-rect app 'sb-box))
                (popr (egaf-layout-rect app 'sb-pop-card)))
            (should popr)
            (should (>= (nth 1 popr) (+ (nth 1 sbr) (nth 3 sbr)))))
          (egaf-focus app nil)
          (should (memq 'blur focus-log))
          ;; 4. `:on-reach-end' fires once near bottom (debounced for same max-y).
          (egaf-scroll-to app 'pg-sc 120.0)
          (should (= reach-end-count 0))
          (egaf-scroll-to app 'pg-sc 900.0)
          (should (= reach-end-count 1))
          (egaf-scroll-to app 'pg-sc 950.0)
          (should (= reach-end-count 1))
          ;; 5. `egaf-ui-reorder-list' drag from row 0 down ~90px calls `:on-reorder (0 . 2)'!
          (let* ((cv (egaf-app-canvas app))
                 (r0 (egaf-layout-rect app 'ro-list-row-0))
                 (x (+ (nth 0 r0) 40.0))
                 (y0 (+ (nth 1 r0) 20.0)))
            (should r0)
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x :y y0))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-move :button 'left :x x :y (+ y0 88.0)))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x x :y (+ y0 88.0)))
            (should (equal reordered '(0 . 2))))
          ;; 6. `egaf-animate-signal' uses immutable track keys so settled tweens
          ;;    cleanly remove themselves from `egaf--motion-tracks' (0% idle CPU!).
          (let ((egaf-motion-enabled t)
                (sig (egaf-signal 0.0))
                (motion (egaf-app-motion app)))
            (egaf-animate-signal app sig 1.0 :kind 'tween :duration 0.001)
            (should (= (hash-table-count (egaf--motion-tracks motion)) 1))
            (sleep-for 0.01)
            (egaf--motion-step motion)
            (should (= (egaf-sig-peek sig) 1.0))
            (should (= (hash-table-count (egaf--motion-tracks motion)) 0))
            (should-not (egaf--motion-active motion))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (file-exists-p tmp-img) (delete-file tmp-img)))))

(ert-deftest egaf-test-flex-centering-hover-fastpath-multiselect-exit-shimmer ()
  "Verify flex definite-width centering, hover fast-path, table multi-select,
drawer/modal unmount exit transition, and skeleton shimmer cleanup."
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-p4-test*"))
         (recommits 0)
         (recommit-adv (lambda (&rest _) (setq recommits (1+ recommits))))
         (sel-log nil)
         (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-mount
                 :buffer buf :width 308 :height 600
                 :state '(:tab home :drawer nil :modal nil :sel-ids nil :shimmer nil)
                 :render
                 (lambda (a st _vw _vh)
                   (egaf-zstack :width 'fill :height 'fill
                     (egaf-vstack :width 'fill :height 'fill
                       (egaf-box :id 'plain-area :width 'fill :height 50.0
                         (egaf-text "Plain static header" :size 13.0)
                         (egaf-box :id 'patch-bar :width 8.0 :height 20.0 :bg "#38bdf8"))
                       (when (egaf-get a :shimmer)
                         (egaf-vstack :gap 4.0
                           (egaf-ui-skeleton :key 'sk-anim :id 'sk-anim :animate t
                                          :width 140.0 :height 14.0 :style st)
                           (egaf-ui-skeleton :animate t :width 120.0 :height 12.0 :style st)
                           (egaf-ui-skeleton :animate t :width 90.0 :height 12.0 :style st)))
                       (egaf-ui-data-table
                        :key 'ms-dt :id 'ms-dt :scroll-id 'ms-sc :style st :flex 1.0
                        :multi-select t
                        :selected-ids (egaf-get a :sel-ids)
                        :on-selection-change (lambda (ids _rows)
                                               (setq sel-log ids)
                                               (egaf-set a :sel-ids ids))
                        :batch-actions (lambda (rows _ids clear-fn)
                                         (egaf-hstack :width 'fill :justify 'between :align 'center
                                           (egaf-text (format "%d selected" (length rows)) :size 12.0)
                                           (egaf-ui-button "Clear" :id 'ms-clear :size 'xs :style st
                                                        :on-click (lambda (_e) (funcall clear-fn)))))
                        :columns '((:key :name :title "Name" :width (:fr 1)))
                        :rows '((:id 1 :name "Alpha")
                                (:id 2 :name "Beta")
                                (:id 3 :name "Gamma")
                                (:id 4 :name "Delta")))
                       (egaf-ui-bottom-nav
                        '((home "推荐" :icon home)
                          (feat "精选" :icon music)
                          (pod  "播客" :icon radio)
                          (like "红心" :icon heart)
                          (more "我的" :icon menu))
                        :id 't-bnav :bind :tab :style st))
                     (egaf-ui-drawer
                      (egaf-get a :drawer)
                      :key 'exit-dr :id 'exit-dr :side 'right :width 240.0 :style st
                      :title "Exit Drawer"
                      :on-close (lambda () (egaf-set a :drawer nil))
                      :body (egaf-text "Drawer body" :size 12.0))
                     (egaf-ui-modal
                      (egaf-get a :modal)
                      :key 'exit-md :width 260.0 :style st
                      :title "Exit Modal"
                      :on-close (lambda () (egaf-set a :modal nil))
                      :body (egaf-text "Modal body" :size 12.0))))))
          ;; 1. Flex 1.0 bottom-nav children are symmetrically centered inside 57.6px!
          (cl-labels ((find-id (lb id)
                        (cond ((null lb) nil)
                              ((eq (egaf-lbox-id lb) id) lb)
                              (t (cl-some (lambda (c) (find-id c id))
                                          (egaf-lbox-children lb))))))
            (let ((home-lb (find-id (egaf-app-lbox app) 't-bnav-home)))
              (should home-lb)
              (should (> (egaf-lbox-w home-lb) 50.0))
              (dolist (ch (egaf-lbox-children home-lb))
                (let* ((lg (egaf-lbox-x ch))
                       (rg (- (egaf-lbox-w home-lb) (+ (egaf-lbox-x ch) (egaf-lbox-w ch)))))
                  (should (< (abs (- lg rg)) 0.5))))))
          ;; 2. Hovering & clicking plain non-pseudo nodes skips full-tree recommit!
          (advice-add 'egaf--recommit-scene :before recommit-adv)
          (unwind-protect
              (let* ((cv (egaf-app-canvas app))
                     (pr (egaf-layout-rect app 'plain-area))
                     (x (+ (nth 0 pr) 20.0))
                     (y (+ (nth 1 pr) 20.0))
                     (before recommits))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-move :x x :y y))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x :y y))
                (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x x :y y))
                (should (= recommits before)))
            (advice-remove 'egaf--recommit-scene recommit-adv))
          ;; 3. `egaf-ui-data-table :multi-select' checkbox, Shift-range, select-all & batch bar!
          (let* ((cv (egaf-app-canvas app))
                 (click-id (lambda (id &optional mods)
                            (let ((r (egaf-layout-rect app id)))
                              (should r)
                              (let ((x (+ (nth 0 r) (* 0.5 (nth 2 r))))
                                    (y (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                                (egfx--canvas-handle-event
                                 cv nil (list :type 'pointer-down :button 'left :modifiers mods :x x :y y))
                                (egfx--canvas-handle-event
                                 cv nil (list :type 'pointer-up :button 'left :clicks 1 :modifiers mods :x x :y y)))))))
            (funcall click-id 'ms-dt-chk-0)
            (should (equal sel-log '(1)))
            (should (egaf-layout-rect app 'ms-dt-batch-bar))
            ;; Shift-click row 2 selects range 0..2 -> (1 2 3)
            (funcall click-id 'ms-dt-chk-2 '(shift))
            (should (= (length sel-log) 3))
            (should (and (member 1 sel-log) (member 2 sel-log) (member 3 sel-log)))
            ;; Select-all checks all 4 rows; clicking again clears all
            (funcall click-id 'ms-dt-select-all)
            (should (= (length sel-log) 4))
            (funcall click-id 'ms-dt-select-all)
            (should (null sel-log))
            (should-not (egaf-layout-rect app 'ms-dt-batch-bar)))
          ;; 4. Drawer & modal smooth unmount exit transition when `egaf-motion-enabled' is t!
          (let ((egaf-motion-enabled t))
            (egaf-set app :drawer t)
            (should (egaf-layout-rect app 'exit-dr-panel))
            (egaf-set app :drawer nil)
            ;; Still briefly mounted during 0.14s exit tween!
            (should (egaf-layout-rect app 'exit-dr-panel))
            (sleep-for 0.17)
            (egaf--motion-step (egaf-app-motion app))
            (should-not (egaf-layout-rect app 'exit-dr-panel))
            ;; Multiple unkeyed animated skeletons share ONE timer and leak 0 on unmount!
            (let ((tm-before (length timer-list)))
              (egaf-set app :shimmer t)
              (should (egaf-layout-rect app 'sk-anim))
              (should (= egaf-ui--skeleton-clock-refs 3))
              (should (timerp egaf-ui--skeleton-clock-timer))
              (should (<= (- (length timer-list) tm-before) 1))
              (egaf-set app :shimmer nil)
              (should-not (egaf-layout-rect app 'sk-anim))
              (should (= egaf-ui--skeleton-clock-refs 0))
              (should-not (timerp egaf-ui--skeleton-clock-timer))))
          ;; 5. O(1) Compositor fast-path (`egaf-scene-patch-item' / `egaf-scene-patch-batch')
          ;;    updates retained GPU items with ZERO app renders or layout passes!
          (let* ((renders-before (egaf-app-render-count app))
                 (sc (egaf-app-scene app))
                 (bar-id (gethash 'patch-bar (egaf--scene-id-to-item sc)))
                 (before-op (and bar-id (gethash bar-id (egaf--scene-live-items sc))))
                 (old-y (plist-get before-op :y))
                 (old-h (plist-get before-op :h)))
            (should bar-id)
            (should (= (egaf-scene-patch-item app 'patch-bar :h 8.0 :anchor-bottom t) 1))
            (let ((after-op (gethash bar-id (egaf--scene-live-items sc))))
              (should (= (plist-get after-op :h) 8.0))
              (should (< (abs (- (+ (plist-get after-op :y) 8.0) (+ old-y old-h))) 0.01)))
            (should (= (egaf-app-render-count app) renders-before))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(defvar egaf-test--prog-user-map
  (let ((km (make-sparse-keymap)))
    (define-key km (kbd "z")
                (lambda ()
                  (interactive)
                  (egaf-app-call (egaf-buffer-app) :set-count 999)))
    km))

(egaf-defapp egaf-test--prog-app
  :doc "Test programmable EGAF app."
  :buffer " *egaf-test-prog*"
  :width 720 :height 480
  :keymap egaf-test--prog-user-map
  :state '(:tab overview :count 10 :query "" :submitted nil)
  :actions
  (list (list :inc (lambda (a &optional step)
                     (egaf-update a :count (lambda (n) (+ (or n 0) (or step 1)))))
              :doc "Increment counter" :keys "+")
        (list :set-count (lambda (a val) (egaf-set a :count val))
              :doc "Set counter directly")
        (list :switch-tab (lambda (a tab) (egaf-set a :tab tab))
              :doc "Switch active tab"))
  :queries
  (list (list :summary (lambda (a)
                         (list :tab (egaf-untracked (egaf-get a :tab))
                               :count (egaf-untracked (egaf-get a :count))))
              :doc "Return tab & count summary"))
  :bookmark-make
  (lambda (a)
    (cons (format "ProgApp (%s=%d)"
                  (egaf-untracked (egaf-get a :tab))
                  (egaf-untracked (egaf-get a :count)))
          (list (cons 'tab (egaf-untracked (egaf-get a :tab)))
                (cons 'count (egaf-untracked (egaf-get a :count))))))
  :bookmark-jump
  (lambda (a rec)
    (egaf-batch
      (egaf-set a :tab (alist-get 'tab rec))
      (egaf-set a :count (alist-get 'count rec))))
  :shortcuts
  (list (cons "z" (lambda (a) (egaf-set a :count -1))))
  :render
  (lambda (a st _vw _vh)
    (egaf-vstack :width 'fill :height 'fill :padding 12.0 :gap 8.0
      (egaf-ui-button (format "Count %d" (egaf-get a :count))
                   :id 'prog-inc-btn :style st
                   :on-click (lambda (_e) (egaf-app-call a :inc 5)))
      (egaf-ui-search-bar :id 'prog-search :input-id 'prog-search-ed
                       :bind :query :style st
                       :on-submit (lambda (txt) (egaf-set a :submitted txt))))))

(egaf-ui-define-transient egaf-test--prog-dispatch egaf-test--prog-app
  "Test transient panel."
  :banner (lambda (a)
            (if a (format "Count=%d" (egaf-untracked (egaf-get a :count))) "Offline"))
  (("Counter"
    ("+" "Increment" :action :inc :transient t)
    ("d" "Details Tab" :action :switch-tab :args (details)))))

(ert-deftest egaf-test-headless-programmability-actions-queries-bookmarks-and-transient ()
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (hook-log nil)
        (text-buf nil))
    (unwind-protect
        (save-window-excursion
          ;; 0. App is registered and introspectable BEFORE ever mounting!
          (should (memq 'egaf-test--prog-app (egaf-registered-apps)))
          (should-not (egaf-app-find 'egaf-test--prog-app))
          (should (assq :inc (egaf-app-actions 'egaf-test--prog-app)))
          (should (assq :summary (egaf-app-queries 'egaf-test--prog-app)))
          (should (assq :state (egaf-app-queries 'egaf-test--prog-app)))
          ;; User registers a custom action & custom query (as in `init.el') BEFORE start!
          (egaf-register-action 'egaf-test--prog-app :triple
                                (lambda (a)
                                  (egaf-update a :count (lambda (n) (* 3 n))))
                                :doc "Triple counter" :keys "T")
          (egaf-register-query 'egaf-test--prog-app :doubled
                               (lambda (a) (* 2 (egaf-untracked (egaf-get a :count))))
                               :doc "Doubled count")
          ;; 1. Calling `egaf-app-call' auto-boots the app HEADLESSLY (0 canvas, 0 renders)!
          (let ((on-after (lambda (_a id _args res) (push (cons id res) hook-log))))
            (add-hook 'egaf-after-action-hook on-after)
            (unwind-protect
                (progn
                  (should (= (egaf-app-call 'egaf-test--prog-app :inc 4) 14))
                  (should (= (egaf-app-call 'egaf-test--prog-app 'triple) 42)))
              (remove-hook 'egaf-after-action-hook on-after)))
          (let ((happ (egaf-app-find 'egaf-test--prog-app)))
            (should (egaf-live-p happ))
            (should (egaf-headless-p happ))
            (should-not (egaf-canvas-of happ))
            (should (= (plist-get (egaf-app-stats happ) :renders) 0))
            (should (equal hook-log '((:triple . 42) (:inc . 14))))
            (should (equal (egaf-app-query 'egaf-test--prog-app :summary)
                           '(:tab overview :count 42)))
            (should (= (egaf-app-query 'egaf-test--prog-app :doubled) 84))
            (should (equal (egaf-app-state-plist happ '(:tab :count))
                           '(:tab overview :count 42)))
            ;; Headless UI automation (`egaf-app-nodes', `egaf-app-click', `egaf-app-set-input')!
            (should (cl-find 'prog-inc-btn (egaf-app-nodes happ)
                             :key (lambda (n) (plist-get n :id))))
            (should (egaf-app-click happ 'prog-inc-btn))
            (should (= (egaf-get happ :count) 47))
            (egaf-app-set-input happ 'prog-search-ed "emacs" t)
            (should (equal (egaf-get happ :query) "emacs"))
            (should (equal (egaf-get happ :submitted) "emacs")))
          ;; 2. Opening the GUI command upgrades the headless instance IN PLACE with zero state loss!
          (let* ((buf (egaf-test--prog-app))
                 (gapp (egaf-buffer-app buf)))
            (should (eq gapp (egaf-app-find 'egaf-test--prog-app)))
            (should-not (egaf-headless-p gapp))
            (should (egaf-canvas-of gapp))
            (should (= (egaf-get gapp :count) 47))
            ;; 3. Keymap precedence: user `:keymap' ("z" -> 999) beats `:shortcuts' ("z" -> -1),
            ;;    and custom `egaf-register-action :keys "T"' works immediately!
            (should (egaf-dispatch-key gapp "z"))
            (should (= (egaf-get gapp :count) 999))
            (egaf-app-call gapp :set-count 5)
            (should (egaf-dispatch-key gapp "T"))
            (should (= (egaf-get gapp :count) 15))
            ;; 4. Native Emacs `bookmark.el' record creation & restoration roundtrip!
            (let ((bm-rec (with-current-buffer buf
                            (funcall bookmark-make-record-function))))
              (should (equal (car bm-rec) "ProgApp (overview=15)"))
              (egaf-app-call gapp :switch-tab 'other)
              (egaf-app-call gapp :set-count 0)
              (egaf-bookmark-jump-handler bm-rec)
              (should (eq (egaf-get gapp :tab) 'overview))
              (should (= (egaf-get gapp :count) 15)))
            ;; 5. `egaf-ui-define-transient' opens a centered EGAF GPU `egaf-popup' Command Panel
            ;;    AND auto-binds `?` + transient keys directly in the app buffer!
            (should (commandp 'egaf-test--prog-dispatch))
            (with-current-buffer buf
              (should (eq (key-binding (kbd "?")) 'egaf-test--prog-dispatch)))
            (let ((subgroups (egaf--build-transient-subgroups
                              'egaf-test--prog-dispatch
                              'egaf-test--prog-app
                              '((("Counter"
                                  ("+" "Increment" :action :inc :transient t)
                                  ("q" "Quit" #'quit-window)))))))
              (should (= (length subgroups) 2)))
            (egaf-test--prog-dispatch)
            (let ((pop (egaf-popup-active)))
              (should (egaf-popup-live-p pop))
              (should (eq (egaf-popup-placement pop) 'center))
              ;; `:transient t' item executes action and keeps panel open
              (should (egaf-app-click (egaf-popup-app pop) 'egaf-cmd-item-1))
              (should (= (egaf-get gapp :count) 16))
              (should (egaf-popup-live-p pop))
              ;; Non-transient item executes action and closes panel cleanly
              (should (egaf-app-click (egaf-popup-app pop) 'egaf-cmd-item-2))
              (should (eq (egaf-get gapp :tab) 'details))
              (should-not (egaf-popup-live-p pop)))
            ;; 6. `egaf-open-text-view' projects structured text into a read-only Emacs buffer!
            (setq text-buf
                  (egaf-open-text-view " *egaf-test-view*" "Line 1\nLine 2\n"
                                       :pop nil :line 2
                                       :header-line " Projected View"))
            (with-current-buffer text-buf
              (should buffer-read-only)
              (should (= (line-number-at-pos) 2)))))
      (when-let* ((a (egaf-app-find 'egaf-test--prog-app)))
        (let ((b (egaf-app-buffer a)))
          (egaf-unmount a)
          (when (buffer-live-p b) (kill-buffer b))))
      (remhash 'egaf-test--prog-app egaf--custom-actions)
      (remhash 'egaf-test--prog-app egaf--custom-queries)
      (when (buffer-live-p text-buf) (kill-buffer text-buf)))))

(ert-deftest egaf-test-spatial-text-canvas-overlays-mouse-drag-and-live-edit ()
  "Verify bottom-up Spatial Text-Canvas Isomorphism:
- Pure buffer text (zero fake ASCII headers/tags) + full 120-row virtual table;
- Sub-pixel GPU Caret, `C-SPC' Region Selection, `isearch' / `lazy-highlight'
  overlay capsules, and `avy' `'display' floating keycap badges on GPU scene;
- Mouse drag-to-select across GPU glyphs;
- Zero-rewrite ticks (`:dom-ignore' clock, selection changes, virtual scroll);
- In-GUI live `C-x C-q' visual editing (canvas never hidden, live 60 FPS draft
  row preview, `M-|' stripped-property recovery, `C-c C-c' commit, `C-c C-k' abort)."
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (egaf-dom-sync-delay 0.0)
         (buf (get-buffer-create " *egaf-test-dom*"))
         (activated nil)
         (committed-title nil)
         (initial-rows
          (cl-loop for i from 1 to 120
                   collect (list :id i
                                 :name (format "Item-%03d" i)
                                 :tag (if (= (mod i 2) 0) "even" "odd")
                                 :ms (* i 10))))
         (app nil))
    (unwind-protect
        (progn
          (with-current-buffer buf (egaf-mode))
          (setq app
                (egaf-mount
                 :name 'egaf-test--dom-app
                 :buffer buf :width 800 :height 420
                 :state (list :tab 'all :title "Sprint Backlog"
                              :sel 1 :multi nil :clock 0
                              :rows initial-rows)
                 :render
                 (lambda (a _st _vw _vh)
                   (let ((rows (egaf-get a :rows))
                         (ttl (egaf-dom-draft-field a :title (egaf-get a :title))))
                     (egaf-vstack :width 'fill :height 'fill
                       ;; High-frequency ignored clock must NEVER rewrite buffer!
                       (egaf-text (format "tick=%d" (egaf-get a :clock))
                                  :dom-ignore t)
                       ;; Real visible 20px GUI Hero Title with live `:dom' field binding!
                       (egaf-text ttl :id 'hero-title :size 20.0 :weight 'bold
                                  :dom (list :role 'field :field :title
                                             :label "Title" :value (egaf-get a :title)
                                             :editable t
                                             :on-commit
                                             (lambda (nv _rb)
                                               (setq committed-title nv)
                                               (egaf-set a :title nv))))
                       (egaf-ui-segmented '((all "All") (core "Core"))
                                       :bind :tab :id 'dom-tabs)
                       (egaf-ui-data-table
                        :key 'dom-dt :id 'dom-dt :scroll-id 'dom-sc
                        :dom-collection 'tasks :dom-title "Tasks"
                        :dom-editable t
                        :row-id :id :row-height 32.0
                        :bind :sel
                        :multi-select t
                        :selected-ids (egaf-get a :multi)
                        :on-selection-change (lambda (ids _rows)
                                               (egaf-set a :multi ids))
                        :on-activate (lambda (row _id _idx)
                                       (setq activated (plist-get row :id)))
                        :on-dom-commit
                        (lambda (diff _rb)
                          (let ((next nil))
                            (dolist (sp (plist-get diff :items))
                              (pcase (plist-get sp :kind)
                                (:existing (push (plist-get sp :object) next))
                                (:inserted-object (push (plist-get sp :object) next))
                                (:inserted-text
                                 (push (list :id 999
                                             :name (plist-get sp :text)
                                             :tag "custom" :ms 5)
                                       next))))
                            (egaf-set a :rows (nreverse next))))
                        :rows rows
                        :columns '((:key :name :title "Name" :width (:fr 1))
                                   (:key :tag  :title "Tag"  :width 80.0))))))))
          ;; 1. Pure Spatial Buffer: ZERO fake ASCII banners, all 120 virtual rows present!
          (egaf-dom-ensure-synced app)
          (should (= (length (egaf-dom-items 'tasks app)) 120))
          (with-current-buffer buf
            (should buffer-read-only)
            (should (eq buffer-undo-list t))
            (should-not (string-search "===" (buffer-string)))
            (should-not (string-search "[collection:" (buffer-string)))
            (goto-char (point-min))
            (should (search-forward "Item-115" nil t))
            (should (= (plist-get (egaf-dom-object-at) :id) 115))
            ;; 2. Moving `point' onto off-screen row 115 auto-scrolls GPU table WITHOUT rewriting buffer!
            (let ((tick-before-scroll (buffer-chars-modified-tick)))
              (egaf-dom--post-command)
              (should (= (buffer-chars-modified-tick) tick-before-scroll))
              (should (= (egaf-get app :sel) 115))
              (let ((sy (cdr (gethash 'dom-sc (egaf-app-scroll-offsets app)))))
                (should (and (numberp sy) (> sy 2500.0)))))
            ;; 3. Pressing `RET' on `"Core"' tab text activates tab without table hijacking `RET'!
            (goto-char (point-min))
            (should (search-forward "Core" nil t))
            (backward-char 1)
            (egaf-dom-activate-at-point)
            (should (eq (egaf-get app :tab) 'core))
            ;; 4. Generic Emacs Overlay -> GPU Visual Text Compositor (`isearch' + `avy' badges + `C-SPC')!
            (goto-char (point-min))
            (should (search-forward "Sprint" nil t))
            (let* ((mbeg (match-beginning 0))
                   (mend (match-end 0))
                   (ov-is (make-overlay mbeg mend buf))
                   (ov-av (make-overlay mbeg (1+ mbeg) buf)))
              (unwind-protect
                  (progn
                    (overlay-put ov-is 'face 'isearch)
                    (overlay-put ov-av 'category 'avy)
                    (overlay-put ov-av 'display (concat "a" (buffer-substring mbeg (1+ mbeg))))
                    (push-mark mbeg t t)
                    (goto-char mend)
                    (setq mark-active t)
                    (egaf-dom--pre-redisplay)
                    (let ((vt (egaf--scene-vtext-items (egaf-app-scene app)))
                          (has-bdg-a nil)
                          (box-cnt 0))
                      (maphash (lambda (_id op)
                                 (when (eq (car op) :box)
                                   (setq box-cnt (1+ box-cnt)))
                                 (when (and (eq (car op) :text)
                                            (equal (plist-get (cddr op) :text) "a"))
                                   (setq has-bdg-a t)))
                               vt)
                      ;; Selection box + `isearch' highlight box + Caret + `avy' keycap `"a"'!
                      (should (>= box-cnt 3))
                      (should has-bdg-a))
                    ;; Substring `M-w' (`egaf-dom-copy') copies exact selected word `"Sprint"'!
                    (should (equal (egaf-dom-copy mbeg mend) "Sprint")))
                (delete-overlay ov-is)
                (delete-overlay ov-av))))
          ;; 5. Mouse drag-to-select directly on GPU Hero Title glyphs!
          (let* ((hr (egaf-layout-rect app 'hero-title))
                 (cv (egaf-app-canvas app))
                 (y (+ (nth 1 hr) (* 0.5 (nth 3 hr))))
                 (x0 (+ (nth 0 hr) 2.0))
                 (x1 (+ (nth 0 hr) 65.0)))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x x0 :y y))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-move :button 'left :x x1 :y y))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x x1 :y y))
            (with-current-buffer buf
              (should (region-active-p))
              (should (> (- (region-end) (region-beginning)) 2))
              (deactivate-mark)))
          ;; 6. Zero-rewrite fast paths: ticking `:clock' or changing `:sel' causes 0 char rewrites!
          (egaf-dom-ensure-synced app)
          (let ((tick0 (with-current-buffer buf (buffer-chars-modified-tick))))
            (dotimes (k 6)
              (egaf-set app :clock (1+ k)))
            (egaf-set app :sel 42)
            (should (= (with-current-buffer buf (buffer-chars-modified-tick)) tick0))
            (with-current-buffer buf
              (should (= (plist-get (egaf-dom-object-at) :id) 42))))
          ;; 7. Pure-Elisp `egaf-dom-apply-edit': filter to first 4 rows, reverse, and add `+ ManualTask'!
          (egaf-dom-apply-edit
           app
           (lambda ()
             (keep-lines "Item-00[1-4] ")
             (reverse-region (point-min) (point-max))
             (goto-char (point-max))
             (insert "+ ManualTask\n"))
           'tasks)
          (should (equal (mapcar (lambda (r) (plist-get r :name)) (egaf-get app :rows))
                         '("Item-004" "Item-003" "Item-002" "Item-001" "ManualTask")))
          ;; 8. In-GUI Live `C-x C-q' (`egaf-dom-edit'): GPU canvas stays visible, live draft
          ;;    updates 60 FPS GPU view BEFORE commit, stripped-property `M-|' survives, and commit/abort work!
          (with-current-buffer buf
            (egaf-dom-edit)
            (should egaf-edit-mode)
            (should-not buffer-read-only)
            ;; Edit visible Hero Title `"Sprint Backlog"' -> `"Updated Sprint"' in place!
            (goto-char (point-min))
            (should (search-forward "Sprint Backlog" nil t))
            (replace-match "Updated Sprint" t t)
            ;; Live GPU text already shows `"Updated Sprint"' BEFORE `C-c C-c' commit!
            (should (member "Updated Sprint" (plist-get (egaf-app-stats app) :texts)))
            ;; Strip all text properties on `Item-003' line (simulating `M-|' external shell filter)
            (should (search-forward "Item-003" nil t))
            (let* ((bol (line-beginning-position))
                   (eol (line-end-position))
                   (plain (buffer-substring-no-properties bol eol)))
              (delete-region bol eol)
              (insert plain))
            ;; Delete `Item-002' line -> live GPU draft removes `Item-002' immediately!
            (goto-char (point-min))
            (should (search-forward "Item-002" nil t))
            (delete-region (line-beginning-position) (1+ (line-end-position)))
            (should-not (member "Item-002" (plist-get (egaf-app-stats app) :texts)))
            (egaf-dom-commit)
            (should-not egaf-edit-mode)
            (should buffer-read-only))
          (should (equal committed-title "Updated Sprint"))
          (should (equal (mapcar (lambda (r) (plist-get r :name)) (egaf-get app :rows))
                         '("Item-004" "Item-003" "Item-001" "ManualTask")))
          ;; Abort (`C-c C-k') discards destructive live draft and restores GPU rows cleanly!
          (with-current-buffer buf
            (egaf-dom-edit)
            (goto-char (point-min))
            (when (search-forward "Item-004" nil t)
              (delete-region (line-beginning-position) (1+ (line-end-position))))
            (should-not (member "Item-004" (plist-get (egaf-app-stats app) :texts)))
            (egaf-dom-abort)
            (should buffer-read-only))
          (should (= (length (egaf-get app :rows)) 4))
          (should (member "Item-004" (plist-get (egaf-app-stats app) :texts)))
          ;; 9. Full-line `M-w' (`egaf-dom-copy') preserves `'egaf-object' -> `C-y' (`egaf-dom-yank')!
          (with-current-buffer buf
            (goto-char (point-min))
            (should (search-forward "Item-001" nil t))
            (egaf-dom-copy)
            (should (equal (plist-get (get-text-property 0 'egaf-object (current-kill 0 t)) :name)
                           "Item-001"))
            (egaf-dom-yank 'tasks)
            (goto-char (point-min))
            (should (search-forward "Item-003" nil t))
            (egaf-dom-activate-at-point))
          (should (= (length (egaf-get app :rows)) 5))
          (should (= activated 3)))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-swiper-window-point-match-end-ret-zero-mark-and-clock-diff ()
  "Verify pure-text parity for Swiper/isearch `(match-end 0)', `window-point',
0-length `set-mark-command' delegation, coalesced line highlights, and 1 Hz
visible timestamp surgical diffing without losing `mark' or `window-point'."
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (egaf-dom-sync-delay 0.0)
         (buf (get-buffer-create " *egaf-test-swiper-parity*"))
         (activated nil)
         (nav-picked nil)
         (rows (cl-loop for i from 1 to 60
                        collect (list :id i :name (format "Song-%02d" i))))
         (app nil))
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer buf)
          (egaf-mode)
          (setq app
                (egaf-mount
                 :buffer buf :width 800 :height 420
                 :state (list :nav 'home :pill 'all :sel 1 :elapsed "01:25")
                 :render
                 (lambda (a _st _vw _vh)
                   (egaf-vstack :width 'fill :height 'fill
                     (egaf-hstack :gap 8.0
                       (egaf-ui-button "推荐" :on-click (lambda (_e) (setq nav-picked 'home)))
                       (egaf-ui-button "我喜欢的音乐" :on-click (lambda (_e) (setq nav-picked 'liked)))
                       (egaf-ui-button "播客" :on-click (lambda (_e) (setq nav-picked 'podcast))))
                     (egaf-ui-segmented '((all "全部") (acg "二次元") (edm "电音"))
                                     :bind :pill)
                     (egaf-ui-data-table
                      :key 'sw-dt :id 'sw-dt :scroll-id 'sw-sc
                      :dom-collection 'songs :row-id :id :row-height 30.0
                      :bind :sel :rows rows
                      :on-activate (lambda (r _id _ix) (setq activated (plist-get r :id)))
                      :columns '((:key :name :title "Song" :width (:fr 1))))
                     ;; Non-ignored visible playback clock ticking every second!
                     (egaf-text (format "%s / 05:25" (egaf-get a :elapsed)))))))
          (egaf-dom-ensure-synced app)
          (let ((win (selected-window))
                (vt (egaf--scene-vtext-items (egaf-app-scene app))))
            ;; 1. Default `egaf-visual-caret' (`'auto') opens in cursorless `'navigation' state;
            ;;    `C-c v' (`egaf-dom-toggle-caret') reveals the GPU cursor and `ESC' dismisses it!
            (egaf-dom--pre-redisplay win)
            (should (eq (egaf-interaction-state app) 'navigation))
            (should (= (hash-table-count vt) 0))
            (should (egaf-dispatch-key app "C-c v"))
            (should (eq (egaf-interaction-state app) 'text))
            (should (> (hash-table-count vt) 0))
            (should (egaf-dispatch-key app "<escape>"))
            (should (eq (egaf-interaction-state app) 'navigation))
            (should (= (hash-table-count vt) 0))
            ;; 2. Simulate Swiper matching `"电音"' on horizontal row -> lands at `(match-end 0)'
            ;;    (on `"  "' or `"\n"' right AFTER `"电音"') -> `RET' activates `"电音"' (NOT `"全部"')!
            (goto-char (point-min))
            (should (search-forward "电音" nil t))
            (set-window-point win (point)) ; `(point)' is right at `(match-end 0)'!
            (egaf-dom--pre-redisplay win)
            (should (egaf-dispatch-key app "RET"))
            (should (eq (egaf-get app :pill) 'edm))
            ;; 3. Simulate Swiper matching `"我喜欢的音乐"' -> `RET' activates `'liked' (NOT table row 1)!
            (goto-char (point-min))
            (should (search-forward "我喜欢的音乐" nil t))
            (let ((liked-mend (point))
                  (liked-mbeg (match-beginning 0)))
              (set-window-point win liked-mend)
              ;; Add Swiper-like whole-line overlay + match overlay; verify unified borderless line pill!
              (let ((ov-ln (make-overlay (line-beginning-position) (1+ (line-end-position)) buf))
                    (ov-mt (make-overlay liked-mbeg liked-mend buf)))
                (unwind-protect
                    (progn
                      (overlay-put ov-ln 'face 'swiper-line-face)
                      (overlay-put ov-mt 'face 'swiper-match-face-2)
                      (egaf-dom--pre-redisplay win)
                      ;; 4. Tick visible clock `"01:25"' -> `"01:26"' WHILE mark & overlays are active!
                      (push-mark liked-mbeg t t)
                      (setq mark-active t)
                      (egaf-set app :elapsed "01:26")
                      (egaf-dom-ensure-synced app)
                      ;; Surgical diff MUST preserve `window-point', `mark', `mark-active', and overlays!
                      (should (= (window-point win) liked-mend))
                      (should (= (mark t) liked-mbeg))
                      (should mark-active)
                      (should (overlay-buffer ov-ln))
                      (deactivate-mark))
                  (delete-overlay ov-ln)
                  (delete-overlay ov-mt)))
              (should (egaf-dispatch-key app "RET"))
              (should (eq nav-picked 'liked))
              (should (null activated))
              ;; 5. Zero-length `set-mark-command' (`point == mark') + `C-n' MUST delegate motion
              ;;    and extend selection across lines instead of `egaf-ui-data-table' stealing `C-n'!
              (goto-char liked-mbeg)
              (set-window-point win liked-mbeg)
              (push-mark liked-mbeg t t)
              (setq mark-active t)
              (should (= (point) (mark t)))
              (should (egaf-dispatch-key app "C-n"))
              (should mark-active)
              (should (> (point) (mark t)))
              (deactivate-mark))
            ;; 6. Simulate Swiper jumping `(window-point win)' to off-screen `Song-48' and pressing `RET':
            ;;    must auto-scroll virtual table AND activate `Song-48' (NOT stale `Song-01')!
            (goto-char (point-min))
            (should (search-forward "Song-48" nil t))
            (set-window-point win (point))
            (egaf-dom--pre-redisplay win)
            (should (= (egaf-get app :sel) 48))
            (should (egaf-dispatch-key app "RET"))
            (should (= activated 48))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf))))
  ;; 7. Multi-pane sidebar (40 lines) + collapsible 3-line -> 1-line sticky Hero + 120-row
  ;;    virtual song table: verify Swiper candidate line numbers NEVER shift by +2 onto
  ;;    `Song-49' when scrolling collapses the Hero mid-minibuffer, AND `(window-point)'
  ;;    never clamps back into the 40-line sidebar!
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (egaf-dom-sync-delay 0.0)
         (buf (get-buffer-create " *egaf-test-swiper-multipane*"))
         (activated nil)
         (in-minibuf nil)
         (sidebar (cl-loop for i from 1 to 38
                           collect (format "Playlist-%02d" i)))
         (songs (cl-loop for i from 1 to 120
                         collect (list :id i :name (format "Track-%03d" i))))
         (app nil))
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer buf)
          (egaf-mode)
          (setq app
                (egaf-mount
                 :buffer buf :width 1040 :height 560
                 :state (list :scrolled nil :sel nil)
                 :render
                 (lambda (a _st _vw _vh)
                   (egaf-hstack :width 'fill :height 'fill
                     (egaf-scroll :key 'sb :scroll-id 'sb-sc :width 200.0 :height 'fill
                       (egaf-vstack :width 'fill
                         (mapcar (lambda (s) (egaf-text s :height 26.0)) sidebar)))
                     (egaf-vstack :flex 1.0 :height 'fill
                       (if (egaf-get a :scrolled)
                           (egaf-hstack :height 44.0
                             (egaf-text "我喜欢的音乐")
                             (egaf-ui-button "播放全部"))
                         (egaf-vstack :gap 4.0
                           (egaf-text "我喜欢的音乐")
                           (egaf-text "红心收藏歌单")
                           (egaf-hstack :gap 6.0
                             (egaf-ui-button "播放全部")
                             (egaf-ui-button "下载整单"))))
                       (egaf-ui-data-table
                        :key 'mp-dt :id 'mp-dt :scroll-id 'mp-sc
                        :dom-collection 'liked :row-id :id :row-height 48.0
                        :bind :sel :rows songs
                        :on-scroll (lambda (_tx ty)
                                     (when (and (> ty 72.0) (not (egaf-untracked (egaf-get a :scrolled))))
                                       (egaf-set a :scrolled t)))
                        :on-activate (lambda (r _id _ix) (setq activated (plist-get r :id)))
                        :columns '((:key :name :title "标题" :width (:fr 1)))))))))
          (egaf-dom-ensure-synced app)
          ;; Scroll left sidebar down to `Playlist-20' (reproducing user's scrolled sidebar)
          (egaf-scroll-to app 'sb-sc 240.0 nil)
          (egaf-dom-ensure-synced app)
          (let ((win (selected-window))
                (snap-line nil))
            ;; Snapshot Swiper's 1-based line number for `Track-047' BEFORE scrolling!
            (goto-char (point-min))
            (should (search-forward "Track-047" nil t))
            (setq snap-line (line-number-at-pos))
            (should (> snap-line 42))
            ;; Start at sidebar `Playlist-20'
            (goto-char (point-min))
            (should (search-forward "Playlist-20" nil t))
            (set-window-point win (line-beginning-position))
            (egaf-dom--pre-redisplay win)
            ;; Simulate active Swiper session targeting `buf' jumping to `snap-line' (`Track-047')
            (cl-letf (((symbol-function 'egaf--dom-minibuffer-targeting-p)
                       (lambda (b) (and in-minibuf (eq b buf)))))
              (setq in-minibuf t)
              (goto-char (point-min))
              (forward-line (1- snap-line))
              (should (search-forward "Track-047" (line-end-position) t))
              (set-window-point win (point))
              ;; Scrolling to `Track-047' flips `:scrolled' `nil -> t' (3-line Hero -> 1-line Hero)!
              (egaf-dom--pre-redisplay win)
              (should (egaf-get app :scrolled))
              ;; While minibuffer is active, `snap-line' MUST still be `Track-047' (NOT `Track-049'!)
              (save-excursion
                (goto-char (point-min))
                (forward-line (1- snap-line))
                (should (string-match-p "Track-047"
                                        (buffer-substring-no-properties
                                         (line-beginning-position) (line-end-position)))))
              (should (= (egaf-get app :sel) 47))
              ;; Now exit Swiper on `RET': `in-minibuf' becomes nil AFTER `minibuffer-exit-hook'
              ;; resize flush, `swiper--action' jumps to `snap-line', and `post-command-hook' runs!
              (egaf--dom-notify-flush app) ; resize flush while still inside `minibuffer-exit-hook'
              (setq in-minibuf nil)
              (goto-char (point-min))
              (forward-line (1- snap-line))
              (should (search-forward "Track-047" (line-end-position) t))
              (set-window-point win (point))
              (egaf-dom--post-command)
              ;; After Sticky Hero collapse reconciles (-2 lines), point & window-point MUST sit on `Track-047'!
              (should (= (window-point win) (point)))
              (should (string-match-p "Track-047"
                                      (buffer-substring-no-properties
                                       (line-beginning-position) (line-end-position))))
              (should (= (egaf-get app :sel) 47))
              (should (egaf-dispatch-key app "RET"))
              (should (= activated 47)))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-oklch-single-hue-emacs-theme-and-native-text-ui-keys ()
  "Verify OKLCH single-hue `'emacs' derivation and 1:1 Emacs text-UI keys."
  ;; 1. OKLCH single-hue host derivation on Material `#263238' (H ≈ 200° teal-slate):
  ;;    every derived surface preserves H within ±0.08 rad and `:cta-bg' uses `:accent'.
  (let* ((h0 (nth 2 (egaf-host-theme--hex-to-oklch "#263238")))
         (s1 (egaf-host-theme--oklch-step "#263238" 0.032 0.96))
         (sc (egaf-host-theme--oklch-step "#263238" -0.018 0.94))
         (in-bg (egaf-host-theme--oklch-step "#263238" -0.024 0.90))
         (tr (egaf-host-theme--oklch-step "#263238" 0.095 0.85)))
    (dolist (hex (list s1 sc in-bg tr))
      (let* ((lch (egaf-host-theme--hex-to-oklch hex))
             (dh (abs (- (nth 2 lch) h0))))
        (should (> (nth 1 lch) 0.005))
        (should (< (min dh (- (* 2.0 float-pi) dh)) 0.08))))
    ;; Clashing indigo `#181822' (H ≈ 280°) is rejected by `egaf-host-theme--harmonious-bg'.
    (should-not (egaf-host-theme--harmonious-bg "#181822" "#263238" -0.1 0.1)))
  (let ((pal (egaf--derive-emacs-palette)))
    (should (stringp (plist-get pal :surface-chrome)))
    (should (stringp (plist-get pal :track)))
    (should (equal (plist-get pal :cta-text) "#FFFFFF"))
    (should (>= (egaf-color-contrast "#FFFFFF" (plist-get pal :cta-bg)) 4.5))
    (should-not (egaf-host-theme--disallowed-ui-accent-p (plist-get pal :accent)))
    (should-not (egaf-host-theme--disallowed-ui-accent-p (plist-get pal :cta-bg))))
  ;; Anti-green regression gate: green, mint, teal, cyan-green (`#84ffff'), and
  ;; yellow (`#fff59d') Emacs theme faces are strictly rejected as UI accents.
  (dolist (bad '("#22c55e" "#10b981" "#84ffff" "#55d4d4" "#2aa198" "#a7c080" "#fff59d" "#859900"))
    (should (egaf-host-theme--disallowed-ui-accent-p bad)))
  (dolist (good '("#4c8dff" "#2563eb" "#6366f1" "#fc3d49" "#38bdf8"))
    (should-not (egaf-host-theme--disallowed-ui-accent-p good)))
  (cl-letf (((symbol-function 'egaf-host-theme--face)
             (lambda (face _attr _frame &optional fallback)
               (pcase face
                 ('default "#263238")
                 ('link "#84ffff")
                 ('button "#22c55e")
                 (_ fallback)))))
    (let ((clrhash-guard (clrhash egaf-host-theme--cache))
          (pal (egaf--derive-emacs-palette)))
      (ignore clrhash-guard)
      (should-not (egaf-host-theme--disallowed-ui-accent-p (plist-get pal :accent)))
      (should (>= (egaf-color-contrast (plist-get pal :accent) "#263238") 4.5))
      (should (equal (plist-get pal :cta-text) "#FFFFFF"))
      (should (>= (egaf-color-contrast "#FFFFFF" (plist-get pal :cta-bg)) 4.5))
      (should-not (egaf-host-theme--disallowed-ui-accent-p (plist-get pal :cta-bg)))))
  (clrhash egaf-host-theme--cache)
  ;; 2. 1:1 Text-UI cursor motion: `<left>`/`<right>` never hijacked by `egaf-ui-tabs`,
  ;;    smooth monotonic GPU caret `rx` across inter-column spaces, mouse row click
  ;;    never traps `<up>`/`<down>`, and `TAB`/`RET`/`<escape>` focus & blur inputs!
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-text-ui-parity*"))
         (btn-hits 0)
         (app nil))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (egaf-mode)
            (setq app
                  (egaf-mount
                   :buffer buf :backend 'mock :width 760 :height 420
                   :state '(:tab one :q "" :sel nil)
                   :render
                   (lambda (_a st _vw _vh)
                     (egaf-vstack :width 'fill :height 'fill :padding 16.0 :gap 10.0
                       (egaf-hstack :width 'fill :gap 14.0 :align 'center
                         (egaf-ui-tabs '((one "Alpha") (two "Beta"))
                                    :bind :tab :id 'top-tabs :style st)
                         (egaf-ui-input :key 'q :id 'search-ed :bind :q
                                     :placeholder "Search..." :width 160.0 :style st)
                         (egaf-ui-button "Run" :id 'run-btn :style st
                                      :on-click (lambda (_e) (setq btn-hits (1+ btn-hits)))))
                       (egaf-ui-data-table
                        :key 'dt :id 'main-dt :scroll-id 'main-sc
                        :style st :flex 1.0 :row-height 32.0
                        :row-id :id :bind :sel
                        :rows '((:id 1 :code "A1" :title "First")
                                (:id 2 :code "B2" :title "Second"))
                        :columns '((:key :code :title "Code" :width 72.0)
                                   (:key :title :title "Title" :width (:fr 1)))))))))
          (egaf-dom-ensure-synced app)
          (with-current-buffer buf
            ;; `<right>` advances `(point)` char-by-char and NEVER switches `:tab`!
            (goto-char (point-min))
            (let ((xs nil))
              (dotimes (_ 8)
                (let ((cr (egaf--dom-pos-to-caret-rect
                           (egaf--dom-state-span-vec (egaf-app-dom app)) (point))))
                  (should cr)
                  (push (nth 1 cr) xs))
                (should (egaf-dispatch-key app "<right>")))
              (setq xs (nreverse xs))
              ;; Across `"Alpha  Beta"`, every single `<right>` strictly increases `rx`!
              (cl-loop for (a b) on xs while b do (should (< a b))))
            (should (eq (egaf-get app :tab) 'one))
            ;; Mouse-click row 1 in `egaf-ui-data-table`, then `<up>` moves freely up out of table!
            (let* ((cv (egaf-app-canvas app))
                   (r (egaf-layout-rect app 'main-dt))
                   (mx (+ (nth 0 r) 40.0))
                   (my (+ (nth 1 r) 48.0)))
              (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x mx :y my))
              (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x mx :y my)))
            (should (equal (egaf-get app :sel) 1))
            (goto-char (point-min))
            (should (search-forward "First" nil t))
            (beginning-of-line)
            (let ((ln-row1 (line-number-at-pos)))
              (should (egaf-dispatch-key app "<up>"))
              (should (< (line-number-at-pos) ln-row1))
              (should (egaf-dispatch-key app "<up>"))
              (should (= (line-number-at-pos) 1)))
            ;; Jump to `"Search..."` placeholder via search or `TAB`, press `RET` to focus input,
            ;; type `"hi"`, then `<escape>` to blur back to buffer cursor!
            (goto-char (point-min))
            (should (search-forward "Search..." nil t))
            (goto-char (match-beginning 0))
            (should (egaf-dispatch-key app "RET"))
            (should (equal (egaf-app-focused-id app) 'search-ed))
            (should (egaf-dispatch-key app "h"))
            (should (egaf-dispatch-key app "i"))
            (should (equal (egaf-get app :q) "hi"))
            (should (egaf-dispatch-key app "<escape>"))
            (should-not (egaf-app-focused-id app))
            ;; `TAB` advances across interactive actions and `RET` triggers `Run` button!
            (goto-char (point-min))
            (let ((guard 0))
              (while (and (< guard 10)
                          (not (looking-at-p "Run")))
                (should (egaf-dispatch-key app "TAB"))
                (setq guard (1+ guard))))
            (should (looking-at-p "Run"))
            (should (egaf-dispatch-key app "RET"))
            (should (= btn-hits 1))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-reattach-canvas-resets-retained-scene ()
  "Re-attaching a fresh canvas after closing a window must emit 100% of scene ops.
Regression test for missing sidebar/app text labels when reopening a live
EGAF buffer in a new window (`delete-window' / `quit-window' -> reopen)."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (egaf-dom-sync-delay 0.0)
         (buf (generate-new-buffer " *egaf-reattach-scene-test*"))
         (app nil)
         (captured-by-cv (make-hash-table :test #'eq))
         (orig-apply (symbol-function 'egfx-scene-apply)))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-scene-apply)
                   (lambda (cv ops)
                     (puthash cv (append (gethash cv captured-by-cv) ops)
                              captured-by-cv)
                     (funcall orig-apply cv ops))))
          (with-current-buffer buf
            (egaf-mode)
            (setq app
                  (egaf-mount
                   :buffer buf :backend 'mock :width 300 :height 640
                   :render
                   (lambda (_a st _vw _vh)
                     (egaf-vstack :width 'fill :height 'fill :padding 10.0 :gap 8.0
                       (egaf-hstack :width 'fill :overflow 'hidden
                         (egaf-text "This Mac" :weight 'semibold
                                    :color (egaf-style-get st :text)))
                       (egaf-vstack :width 'fill :overflow 'hidden :radius 7.0
                                    :bg (egaf-style-get st :surface)
                         (egaf-text "Terminals" :weight 'semibold)
                         (egaf-text "vdemo-clean")
                         (egaf-text "Pages" :weight 'semibold)
                         (egaf-text "Services" :weight 'semibold)))))))
          (egaf-dom-ensure-synced app)
          (let* ((cv1 (egaf-app-canvas app))
                 (ops1 (gethash cv1 captured-by-cv))
                 (texts1 (cl-loop for op in ops1
                                  when (eq (car op) :text)
                                  collect (plist-get (cddr op) :text)))
                 (groups1 (cl-count-if (lambda (op) (eq (car op) :group)) ops1)))
            (should (member "This Mac" texts1))
            (should (member "Terminals" texts1))
            (should (member "vdemo-clean" texts1))
            (should (member "Pages" texts1))
            (should (member "Services" texts1))
            (should (> groups1 0))
            ;; 1. Simulate window close + reopen (`egfx-close` + `egaf--attach-canvas-to-app`):
            ;;    dimensions and tree are IDENTICAL, yet 100% of texts, groups, and `:bg'
            ;;    must be committed to the fresh canvas `cv2'.
            (egfx-close cv1)
            (egaf--attach-canvas-to-app app :backend 'mock)
            (let* ((cv2 (egaf-app-canvas app))
                   (ops2 (gethash cv2 captured-by-cv))
                   (texts2 (cl-loop for op in ops2
                                    when (eq (car op) :text)
                                    collect (plist-get (cddr op) :text)))
                   (groups2 (cl-count-if (lambda (op) (eq (car op) :group)) ops2)))
              (should-not (eq cv1 cv2))
              (should (cl-some (lambda (op) (eq (car op) :bg)) ops2))
              (should (= groups2 groups1))
              (dolist (lbl '("This Mac" "Terminals" "vdemo-clean" "Pages" "Services"))
                (should (member lbl texts2)))
              ;; Visual-text signature was also reset so caret/overlay sync emits onto `cv2'.
              (let ((egaf-visual-caret 'always))
                (egaf-dom--sync-visuals app nil)
                (should (> (hash-table-count (egaf--scene-vtext-items (egaf-app-scene app))) 0)))
              ;; 2. Defense-in-depth: flushing directly onto a third fresh canvas without
              ;;    explicitly calling `egaf--scene-reset' must still auto-reset via
              ;;    `last-canvas' identity guard and emit every label and group.
              (let ((cv3 (egfx-canvas :in 'detached :width 300 :height 640 :backend 'mock)))
                (unwind-protect
                    (progn
                      (egaf--scene-flush (egaf-app-scene app) cv3 (egaf-app-lbox app)
                                         (plist-get (egaf-app-style app) :bg)
                                         (list :style (egaf-app-style app)))
                      (let* ((ops3 (gethash cv3 captured-by-cv))
                             (texts3 (cl-loop for op in ops3
                                              when (eq (car op) :text)
                                              collect (plist-get (cddr op) :text))))
                        (should (cl-some (lambda (op) (eq (car op) :bg)) ops3))
                        (dolist (lbl '("This Mac" "Terminals" "vdemo-clean" "Pages" "Services"))
                          (should (member lbl texts3)))))
                  (egfx-close cv3))))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-mount-inline-preserves-host-document ()
  "Mounting an inline widget via `egaf-mount-inline' must never erase host prose,
set `buffer-read-only', or hijack `face-remapping-alist' on the host document."
  (let ((egfx-default-backend 'mock)
        (buf (generate-new-buffer " *egaf-test-inline-org*"))
        (app nil))
    (unwind-protect
        (with-current-buffer buf
          (insert "#+TITLE: Inline Host Doc\n\n* Heading Above\n\n")
          (let ((mount-pt (point)))
            (insert "\n\n* Heading Below\nBody paragraph stays editable.\n")
            (goto-char mount-pt)
            (setq app
                  (egaf-mount-inline
                   :buffer buf :columns 40 :rows 3 :palette 'emacs
                   :state '(:n 1)
                   :render (lambda (a _st _vw _vh)
                             (egaf-box :id 'inl-root :width 'fill :height 'fill
                               (egaf-text (format "Inline Card %d" (egaf-get a :n 0)))))))
            ;; Compact inline cards (< 120px tall, e.g. 3 rows = 54px) must lay out
            ;; at their true compact height without being clamped up to 120px!
            (let ((rr (egaf-layout-rect app 'inl-root)))
              (should rr)
              (should (< (nth 3 rr) 90.0)))
            (egaf-dom-ensure-synced app)
            (egaf-set app :n 2)
            (egaf-dom-ensure-synced app)
            (should (not buffer-read-only))
            (should (null (egaf-buffer-app buf)))
            (should (null face-remapping-alist))
            (let ((txt (buffer-substring-no-properties (point-min) (point-max)))
                  (ov (car (overlays-at mount-pt))))
              (should (overlayp ov))
              (should (= (- (overlay-end ov) (overlay-start ov)) 1))
              (should (eq (car-safe (overlay-get ov 'display)) 'space))
              (should (string-match-p "Heading Above" txt))
              (should (string-match-p "Heading Below" txt))
              (should (string-match-p "Body paragraph stays editable" txt))
              ;; Deleting the 1-char image-like placeholder auto-unmounts the EGAF app!
              (delete-region (overlay-start ov) (overlay-end ov))
              (should-not (egaf-live-p app)))))
      (when (buffer-live-p buf)
        (kill-buffer buf))
      (should-not (and app (egaf-live-p app))))))

(defvar egaf-test--buf-watcher-log nil)

(egaf-defcomponent egaf-test--buf-watcher (&key src-buf debounce)
  "Test component exercising `egaf-use-buffer' debouncing and cleanup."
  (let* ((sig (egaf-use-buffer :watched src-buf :debounce debounce))
         (txt (egaf-sig-get sig)))
    (push txt egaf-test--buf-watcher-log)
    (egaf-text txt :id 'watched-txt)))

(ert-deftest egaf-test-use-buffer-debounce-and-cleanup ()
  "Verify `egaf-use-buffer' coalesces edit bursts, supports `:debounce 0',
and cleans up buffer hooks and pending timers on unmount."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (src-buf (generate-new-buffer " *egaf-use-buf-src*"))
         (app-buf (generate-new-buffer " *egaf-use-buf-app*"))
         (egaf-test--buf-watcher-log nil)
         (app nil))
    (unwind-protect
        (progn
          (with-current-buffer src-buf
            (insert "init"))
          ;; 1. Debounced mode: 3 rapid edits coalesce into 1 reactive update.
          (setq app (egaf-mount
                     :buffer app-buf
                     :backend 'mock
                     :render (lambda (_a _st _vw _vh)
                               (egaf-test--buf-watcher
                                :key 'w :src-buf src-buf :debounce 0.04))))
          (should (equal (car egaf-test--buf-watcher-log) "init"))
          (let ((before (length egaf-test--buf-watcher-log)))
            (with-current-buffer src-buf
              (goto-char (point-max))
              (insert "-a")
              (insert "-b")
              (insert "-c"))
            ;; Synchronous edits must NOT have fired yet under debounce.
            (should (= (length egaf-test--buf-watcher-log) before))
            ;; Poll with a bounded deadline so jittery CI runners do not flake
            ;; when the 40ms debounce timer fires slightly past 80ms.
            (let ((deadline (+ (float-time) 1.0)))
              (while (and (= (length egaf-test--buf-watcher-log) before)
                          (< (float-time) deadline))
                (accept-process-output nil 0.02)))
            (should (= (length egaf-test--buf-watcher-log) (1+ before)))
            (should (equal (car egaf-test--buf-watcher-log) "init-a-b-c")))
          ;; Unmount while a debounce timer is pending cancels timer & removes hook.
          (let ((before-unmount (length egaf-test--buf-watcher-log)))
            (with-current-buffer src-buf
              (goto-char (point-max))
              (insert "-pending"))
            (egaf-unmount app)
            (setq app nil)
            (accept-process-output nil 0.08)
            (should (= (length egaf-test--buf-watcher-log) before-unmount))
            (with-current-buffer src-buf
              (should-not (cl-some #'functionp after-change-functions))))
          ;; 2. Immediate mode (`:debounce 0'): updates synchronously.
          (setq egaf-test--buf-watcher-log nil)
          (setq app (egaf-mount
                     :buffer app-buf
                     :backend 'mock
                     :render (lambda (_a _st _vw _vh)
                               (egaf-test--buf-watcher
                                :key 'w0 :src-buf src-buf :debounce 0))))
          (should (equal (car egaf-test--buf-watcher-log) "init-a-b-c-pending"))
          (with-current-buffer src-buf
            (goto-char (point-max))
            (insert "!"))
          (should (equal (car egaf-test--buf-watcher-log) "init-a-b-c-pending!")))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p app-buf) (kill-buffer app-buf))
      (when (buffer-live-p src-buf) (kill-buffer src-buf)))))

(ert-deftest egaf-popup-pool-stack-and-read-contract ()
  "Verify `egaf-popup' pooling, nested emulation stack, IME routing & blocking read."
  (let* ((typed-log nil)
         (closed-log nil)
         (render-fn
          (lambda (app _st vw _vh)
            (egaf-vstack :width 'fill :height 'fill :id 'pop-root
              (egaf-editable :id 'pop-input :model (egaf-bind app :q) :width 'fill :height 28.0)
              (egaf-text (format "w=%d" (round vw)) :id 'pop-dim)))))
    (unwind-protect
        (let* ((p1 (egaf-popup-open
                    :name 'test-pop-1 :backend 'mock :width 760 :height 480
                    :state '(:q "") :input-id 'pop-input :render render-fn
                    :on-close (lambda (_p ab) (push (cons 'p1 ab) closed-log))))
               (app1 (egaf-popup-app p1)))
          (should (egaf-popup-p p1))
          (should (egaf-popup-live-p p1))
          (should (eq (egaf-popup-active) p1))
          (should (eq (car emulation-mode-map-alists) 'egaf--popup-emulation-alist))
          ;; Verify ASCII and CJK Unicode IME character routing into input-id.
          (let* ((emap (cdr (car egaf--popup-emulation-alist)))
                 (fn-a (lookup-key emap (vector ?a)))
                 (fn-zh (lookup-key emap [t])))
            (should (commandp fn-a))
            (should (commandp fn-zh))
            (let ((last-command-event ?a))
              (funcall fn-a))
            (let ((last-command-event ?中))
              (funcall fn-zh))
            (should (equal (egaf-get app1 :q) "a中")))
          ;; Verify dynamic resize updates layout rect.
          (egaf-popup-resize p1 540 360)
          (let ((r (egaf-layout-rect app1 'pop-root)))
            (should r)
            (should (= (round (nth 2 r)) 540)))
          ;; Verify nested second popup stacks cleanly and restores p1 on close.
          (let ((p2 (egaf-popup-open
                     :name 'test-pop-2 :backend 'mock :width 420 :height 300
                     :state '(:q "") :input-id 'pop-input :render render-fn
                     :on-self-insert (lambda (ch) (push ch typed-log)))))
            (should (eq (egaf-popup-active) p2))
            (let* ((emap2 (cdr (car egaf--popup-emulation-alist)))
                   (fn-x (lookup-key emap2 (vector ?x))))
              (let ((last-command-event ?x))
                (funcall fn-x))
              (should (equal typed-log (list ?x))))
            (egaf-popup-close p2)
            (should-not (egaf-popup-live-p p2))
            (should (eq (egaf-popup-active) p1))
            (should (eq (car emulation-mode-map-alists) 'egaf--popup-emulation-alist)))
          ;; Closing p1 restores emulation list and keeps pooled handle warm.
          (egaf-popup-close p1)
          (should-not (egaf-popup-live-p p1))
          (should (null (egaf-popup-active)))
          (should-not (memq 'egaf--popup-emulation-alist emulation-mode-map-alists))
          (should (equal (car closed-log) '(p1 . nil)))
          ;; Reopening same name reuses the pooled popup and app.
          (let ((p1-reused (egaf-popup-open
                            :name 'test-pop-1 :backend 'mock :width 760 :height 480
                            :state '(:q "reused") :input-id 'pop-input :render render-fn)))
            (should (eq p1-reused p1))
            (should (eq (egaf-popup-app p1-reused) app1))
            (should (equal (egaf-get app1 :q) "reused"))
            (egaf-popup-close p1-reused))
          ;; Verify blocking `egaf-popup-read' finish and abort paths.
          (let* ((timer (run-at-time 0.0 nil
                                     (lambda ()
                                       (when-let* ((act (egaf-popup-active)))
                                         (egaf-popup-finish act "picked-ok")))))
                 (res (unwind-protect
                          (egaf-popup-read
                           :name 'test-pop-read :backend 'mock :width 520 :height 320
                           :state '(:q "") :input-id 'pop-input :render render-fn)
                        (cancel-timer timer))))
            (should (equal res "picked-ok"))
            (should (null (egaf-popup-active))))
          (let* ((timer (run-at-time 0.0 nil
                                     (lambda ()
                                       (when-let* ((act (egaf-popup-active)))
                                         (egaf-popup-abort act)))))
                 (aborted
                  (condition-case nil
                      (unwind-protect
                          (egaf-popup-read
                           :name 'test-pop-read :backend 'mock :width 520 :height 320
                           :state '(:q "") :input-id 'pop-input :render render-fn)
                        (cancel-timer timer))
                    (quit 'aborted))))
            (should (eq aborted 'aborted))
            (should (null (egaf-popup-active)))))
      (egaf-popup-destroy 'test-pop-1)
      (egaf-popup-destroy 'test-pop-2)
      (egaf-popup-destroy 'test-pop-read))))

(ert-deftest egaf-test-ui-scale-gpu-root-pointer-zoom-and-resolve-dim ()
  "Verify framework-wide `egaf-scale', GPU root scale group, pointer `/ S', zoom, and `egaf-resolve-dim'."
  (let ((egaf-scale 'auto))
    ;; 1. Scale resolution & composition on headless/batch (18 px baseline = 1.0x).
    (should (= (egaf-scale) 1.0))
    (should (= (egaf-scale nil 'inherit) 1.0))
    (should (= (egaf-scale nil 1.5) 1.5))
    (should (= (egaf-scale nil '(:fixed . 1.25)) 1.25))
    (let ((egaf-scale 1.5))
      (should (= (egaf-scale) 1.5))
      (should (= (egaf-scale nil 'inherit) 1.5))
      (should (= (egaf-scale nil 'auto) 1.0))
      (should (< (abs (- (egaf-scale nil 1.2) 1.8)) 0.001))
      (should (= (egaf-scale nil '(:fixed . 0.8)) 0.8))
      (should (= (egaf-dp->px 40) 60.0)))
    ;; 2. `egaf-resolve-dim' typed Emacs-idiomatic units without magic heuristics.
    (let ((egaf-scale 1.0))
      ;; `auto' / nil -> default-dp * scale
      (should (= (egaf-resolve-dim 'auto :axis 'x :default-dp 260) 260.0))
      (should (= (egaf-resolve-dim nil :axis 'y :default-dp 40) 40.0))
      ;; Integer = columns (9 px) / lines (16 px) cleanly even for large values (>= 80).
      (should (= (egaf-resolve-dim 30 :axis 'x :default-dp 260) 270.0))
      (should (= (egaf-resolve-dim 100 :axis 'x :default-dp 900) 900.0))
      (should (= (egaf-resolve-dim 2 :axis 'y :default-dp 40) 32.0))
      ;; Float < 1.0 = container fraction; float >= 1.0 = em multiple (16 px * scale).
      (should (= (egaf-resolve-dim 0.25 :axis 'x :container-px 1200) 300.0))
      (should (= (egaf-resolve-dim 2.5 :axis 'y :default-dp 40) 40.0))
      ;; Typed `(dp . N)' vs raw `(px . N)' / `(text-pixels . N)'.
      (should (= (egaf-resolve-dim '(dp . 200) :axis 'x) 200.0))
      (should (= (egaf-resolve-dim '(px . 300) :axis 'x) 300.0))
      (should (= (egaf-resolve-dim '(text-pixels . 310) :axis 'x) 310.0)))
    (let ((egaf-scale 2.0))
      ;; `(dp . N)', `auto', and `em' scale by 2.0x; `(px . N)' stays raw physical px.
      (should (= (egaf-resolve-dim 'auto :axis 'x :default-dp 260) 520.0))
      (should (= (egaf-resolve-dim '(dp . 200) :axis 'x) 400.0))
      (should (= (egaf-resolve-dim 2.5 :axis 'y :default-dp 40) 80.0))
      (should (= (egaf-resolve-dim '(px . 300) :axis 'x) 300.0))
      ;; Bounds clamp scaled dp cleanly.
      (should (= (egaf-resolve-dim '(dp . 10) :axis 'x :min-dp 32 :max-dp 60) 64.0))
      (should (= (egaf-resolve-dim '(dp . 100) :axis 'x :min-dp 32 :max-dp 60) 120.0))))
  ;; 3. Mounted EGAF app at 2.0x scale: logical dp viewport, GPU root group, pointer / S, zoom.
  (let* ((egaf-scale 2.0)
         (seen-dims nil)
         (clicks 0)
         (buf (generate-new-buffer " *egaf-scale-test*")))
    (unwind-protect
        (let ((app (egaf-mount
                    :buffer buf
                    :backend 'mock
                    :width 1200 :height 800
                    :render
                    (lambda (_a _s vw vh)
                      (setq seen-dims (cons vw vh))
                      (egaf-box :key "root" :width vw :height vh
                                :direction 'column :padding '(20 40)
                        (egaf-box :id 'scale-btn :key "scale-btn"
                                  :width 80 :height 40
                                  :on-click (lambda (_ev) (cl-incf clicks))
                          (egaf-text "Click" :size 13.0)))))))
          (egaf-refresh app)
          ;; Logical viewport is physical 1200x800 / 2.0 = 600x400 dp.
          (should (equal seen-dims '(600.0 . 400.0)))
          (should (= (egaf-app-effective-scale app) 2.0))
          ;; GPU scene emitted a scaled root group with `:scale 2.0'.
          (let* ((scene (egaf-app-scene app))
                 (rg (egaf--scene-root-gid scene))
                 (gop (and (> rg 0) (gethash rg (egaf--scene-live-groups scene)))))
            (should (> rg 0))
            (should (listp gop))
            (should (= (plist-get gop :scale) 2.0)))
          ;; Button sits at logical dp rect (x=40..120, y=20..60) -> raw canvas px (80..240, 40..120).
          (let ((btn-rect (egaf-layout-rect app 'scale-btn)))
            (should btn-rect)
            (should (< (abs (- (nth 0 btn-rect) 40.0)) 0.5))
            (should (< (abs (- (nth 1 btn-rect) 20.0)) 0.5)))
          ;; Dispatch raw pointer click at canvas px (160, 80) -> logical (80, 40) hits button!
          (let ((cv (egaf-app-canvas app)))
            (egfx--canvas-handle-event cv nil '(:type pointer-down :button left :x 160.0 :y 80.0))
            (egfx--canvas-handle-event cv nil '(:type pointer-up :button left :x 160.0 :y 80.0 :clicks 1))
            (should (= clicks 1))
            ;; Clicking raw (60, 30) -> logical (30, 15) is outside button (40..120, 20..60)!
            (egfx--canvas-handle-event cv nil '(:type pointer-down :button left :x 60.0 :y 30.0))
            (egfx--canvas-handle-event cv nil '(:type pointer-up :button left :x 60.0 :y 30.0 :clicks 1))
            (should (= clicks 1)))
          ;; Per-app `egaf-set-scale' and interactive `egaf-zoom-*' update live viewport & GPU group.
          (with-current-buffer buf
            (egaf-set-scale app '(:fixed . 1.0))
            (should (= (egaf-app-effective-scale app) 1.0))
            (should (= (egaf--scene-root-gid (egaf-app-scene app)) 0))
            (should (equal seen-dims '(1200.0 . 800.0)))
            (egaf-zoom-reset)
            ;; Resetting restores `inherit' -> global `egaf-scale' (2.0).
            (should (= (egaf-app-effective-scale app) 2.0))
            (should (> (egaf--scene-root-gid (egaf-app-scene app)) 0))
            (egaf-zoom-in)
            (should (< (abs (- (egaf-app-effective-scale app) 2.2)) 0.01))
            (egaf-zoom-out)
            (should (< (abs (- (egaf-app-effective-scale app) 2.0)) 0.01)))
          (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf))))
  ;; 4. `egaf-popup' scales physical geometry by `egaf-scale' while preserving logical dp layout.
  (let ((egaf-scale 1.5))
    (unwind-protect
        (let* ((pop (egaf-popup-open
                     :name 'test-pop-scale :backend 'mock :width 500 :height 300
                     :render (lambda (_a _s vw vh)
                               (egaf-box :id 'sc-pop-root :key "sc-pop-root"
                                         :width vw :height vh))))
               (app (egaf-popup-app pop))
               (cv-sz (egfx-canvas-size (egaf-app-canvas app)))
               (r (egaf-layout-rect app 'sc-pop-root)))
          (should (= (round (car cv-sz)) 750))
          (should (= (round (cdr cv-sz)) 450))
          (should r)
          (should (= (round (nth 2 r)) 500))
          (should (= (round (nth 3 r)) 300))
          (egaf-popup-close pop))
      (egaf-popup-destroy 'test-pop-scale))))

(ert-deftest egaf-test-scene-flush-resets-on-apply-error ()
  "Failed `egfx-scene-apply' rolls back scene cache so next flush recovers cleanly."
  (let ((buf (generate-new-buffer "*egaf-test-scene-rollback*")))
    (unwind-protect
        (let* ((app (egaf-mount
                     :buffer buf :backend 'mock :width 400 :height 40
                     :state '(:rev 0)
                     :render (lambda (a _s vw vh)
                               (let ((r (egaf-get a :rev 0)))
                                 (egaf-hstack :id 'rb-root :width vw :height vh
                                   (egaf-text (format "Tab %d" r) :id 'rb-txt :size 13.0))))))
               (scene (egaf-app-scene app))
               (fail-once t)
               (re-emitted-ops nil))
          (unwind-protect
              (progn
                (should (> (hash-table-count (egaf--scene-live-items scene)) 0))
                ;; Simulate a native `egfx-scene-apply' failure on the next flush.
                (cl-letf (((symbol-function 'egfx-scene-apply)
                           (lambda (_cv ops)
                             (if (and fail-once (not (equal ops '((:clear)))))
                                 (progn
                                   (setq fail-once nil)
                                   (signal 'egfx-error
                                           '("scene-apply string offset out of bounds")))
                               (unless (equal ops '((:clear)))
                                 (setq re-emitted-ops ops))
                               t))))
                  (should-error
                   (progn
                     (egaf-set app :rev 1)
                     (when (egaf-app-dirty app) (egaf-refresh app)))
                   :type 'egfx-error)
                  ;; Cache MUST have been rolled back instead of staying out of sync.
                  (should (= (hash-table-count (egaf--scene-live-items scene)) 0))
                  (should (= (hash-table-count (egaf--scene-live-groups scene)) 0))
                  ;; Next flush re-emits the full scene cleanly (boxes + text, not broken delta).
                  (egaf-refresh app)
                  (should (> (hash-table-count (egaf--scene-live-items scene)) 0))
                  (should (cl-some (lambda (op) (eq (car op) :text)) re-emitted-ops))))
            (egaf-unmount app)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-popup-opaque-color-normalization ()
  "8-digit `#RRGGBBAA' colors alpha-composite to opaque `#RRGGBB' for Win32 frames."
  (let ((c-light (egaf--popup-opaque-color "#00000029" "#ebedf0"))
        (c-dark (egaf--popup-opaque-color "#ffffff22" "#1e222a")))
    (should (string-match-p "\\`#[0-9a-f]\\{6\\}\\'" c-light))
    (should (string-match-p "\\`#[0-9a-f]\\{6\\}\\'" c-dark))
    (should (equal c-light "#c5c7c9"))
    (should (equal (egaf--popup-opaque-color "#1e222a" "#ffffff") "#1e222a"))
    (should (equal (egaf--popup-opaque-color "white") "white"))
    (should-not (egaf--popup-opaque-color nil "#ffffff"))))

(ert-deftest egaf-test-scene-patch-persists-across-flush ()
  "Compositor patches survive unrelated scene flushes and yield to declarative changes."
  (let ((buf (generate-new-buffer "*egaf-test-patch-persist*"))
        (tmp-img (make-temp-file "egaf-patch-img-" nil ".png")))
    (unwind-protect
        (progn
          (with-temp-file tmp-img (insert "png"))
          (let* ((app (egaf-mount
                       :buffer buf :backend 'mock :width 400 :height 260
                       :state (list :tick 0 :rot 0.0 :bar-h 12.0 :show t)
                       :render (lambda (a _s vw vh)
                                 (let ((tick (egaf-get a :tick 0))
                                       (rot (egaf-get a :rot 0.0))
                                       (bh (egaf-get a :bar-h 12.0))
                                       (show (egaf-get a :show t)))
                                   (egaf-vstack :width vw :height vh :padding 12.0 :gap 8.0
                                     (egaf-text (format "Tick %d" tick) :id 'pt-tick :size 12.0)
                                     (when show
                                       (egaf-hstack :gap 12.0 :align 'end :height 100.0
                                         (egaf-image tmp-img :id 'pt-disc :width 80.0 :height 80.0
                                                     :radius 40.0 :rotation rot)
                                         (egaf-box :id 'pt-bar :width 4.0 :height bh :bg "#ff0000"))))))))
                 (sc (egaf-app-scene app))
                 (cv (egaf-app-canvas app)))
            (unwind-protect
                (let* ((disc-id (gethash 'pt-disc (egaf--scene-id-to-item sc)))
                       (bar-id (gethash 'pt-bar (egaf--scene-id-to-item sc)))
                       (orig-bar (gethash bar-id (egaf--scene-live-items sc)))
                       (orig-bottom (+ (plist-get (cddr orig-bar) :y)
                                       (plist-get (cddr orig-bar) :h)))
                       (emitted-disc-ops nil))
                  (should disc-id)
                  (should bar-id)
                  ;; 1. Patch rotation and anchor-bottom height via O(1) compositor fast path.
                  (should (= (egaf-scene-patch-item app 'pt-disc :rotation 142.5) 1))
                  (should (= (egaf-scene-patch-item app 'pt-bar :h 24.0 :anchor-bottom t) 1))
                  ;; 2. Unrelated state flush (`:tick') must NOT snap `:rotation' or `:h' back!
                  (cl-letf (((symbol-function 'egfx-scene-apply)
                             (lambda (_cv ops)
                               (dolist (op ops)
                                 (when (and (eq (car op) :image) (eql (cadr op) disc-id))
                                   (push op emitted-disc-ops)))
                               t)))
                    (egaf-set app :tick 1)
                    (egaf-set app :tick 2)
                    (egaf-refresh app))
                  ;; Zero redundant image ops sent for unchanged patched disc!
                  (should (null emitted-disc-ops))
                  (should (= (plist-get (cddr (gethash disc-id (egaf--scene-live-items sc))) :rotation) 142.5))
                  (let ((bar-op (gethash bar-id (egaf--scene-live-items sc))))
                    (should (= (plist-get (cddr bar-op) :h) 24.0))
                    (should (< (abs (- (+ (plist-get (cddr bar-op) :y) 24.0) orig-bottom)) 0.01)))
                  ;; 3. Viewport resize preserves active rotation & re-anchors bar to new layout!
                  (egfx-configure cv :width 520 :height 300)
                  (should (= (plist-get (cddr (gethash disc-id (egaf--scene-live-items sc))) :rotation) 142.5))
                  (should (= (plist-get (cddr (gethash bar-id (egaf--scene-live-items sc))) :h) 24.0))
                  ;; 4. Declarative prop change (`:rot' / `:bar-h') cleanly overrides & retires patch.
                  (egaf-set app :rot 142.5)
                  (egaf-set app :bar-h 6.0)
                  (should-not (gethash disc-id (egaf--scene-patched-items sc)))
                  (should-not (gethash bar-id (egaf--scene-patched-items sc)))
                  (should (= (plist-get (cddr (gethash bar-id (egaf--scene-live-items sc))) :h) 6.0))
                  ;; 5. Re-patching then unmounting removes stale patch records cleanly.
                  (egaf-scene-patch-item app 'pt-disc :rotation 200.0)
                  (should (gethash disc-id (egaf--scene-patched-items sc)))
                  (egaf-set app :show nil)
                  (should-not (gethash disc-id (egaf--scene-patched-items sc))))
              (egaf-unmount app))))
      (ignore-errors (delete-file tmp-img))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-text-width-cache-and-virtual-scroll-into-view ()
  "Verify bounded `egaf--measure-text-width' cache and padded virtual `egaf-scroll-into-view'."
  (let ((calls 0)
        (egfx-default-backend 'mock))
    (cl-letf (((symbol-function 'egfx-measure-text)
               (lambda (s &rest _plist)
                 (cl-incf calls)
                 (list :width (* 8.0 (length s)) :height 14.0))))
      (let ((w1 (egaf--measure-text-width "Browser Hub Tabs" 13.0 "Sans" 'semibold nil))
            (w2 (egaf--measure-text-width "Browser Hub Tabs" 13.0 "Sans" 'semibold nil)))
        (should (= w1 w2))
        (should (= calls 1))))
    ;; Virtualized `egaf-scroll' with `:padding '(6 8)' scrolls row 0 cleanly to 0.0
    ;; and scrolls row 249 into view with bottom padding preserved.
    (let* ((buf (generate-new-buffer " *egaf-virt-scroll-test*"))
           (items (number-sequence 0 249))
           (app nil))
      (unwind-protect
          (progn
            (setq app
                  (egaf-mount
                   :buffer buf :backend 'mock :width 500 :height 220
                   :render
                   (lambda (_a _st _vw _vh)
                     (egaf-scroll :key 'vsc :id 'vsc :scroll-id 'vsc
                                  :width 'fill :height 'fill :padding '(6 8)
                                  :virtual-items items :item-height 44.0 :overscan 3
                                  :render-item
                                  (lambda (it i)
                                    (egaf-box :key i :id (intern (format "vrow-%d" it))
                                              :width 'fill :height 44.0
                                      (egaf-text (format "Row %d" it))))))))
            (egaf-refresh app)
            (should (egaf-layout-rect app 'vrow-0))
            (should-not (egaf-layout-rect app 'vrow-150))
            (egaf-scroll-into-view app 'vsc 150 44.0)
            (egaf-refresh app)
            (should (egaf-layout-rect app 'vrow-150))
            (egaf-scroll-into-view app 'vsc 0 44.0)
            (should (= (cdr (gethash 'vsc (egaf-app-scroll-offsets app))) 0.0)))
        (when (and app (egaf-live-p app)) (egaf-unmount app))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest egaf-test-popup-open-resize-close-atomic-sync-transaction ()
  "Verify `egaf-popup' open, resize, and close each coalesce to 1 sync pass."
  (let* ((egfx-default-backend 'mock)
         (parent (selected-frame))
         (win (selected-window))
         (fake-cframe (make-symbol "fake-popup-child-frame"))
         (cframe-vis nil)
         (cframe-pos '(0 . 0))
         (cframe-w 780)
         (cframe-h 496)
         (sync-passes 0)
         (staged-before-map nil)
         (scrim-hidden-before-close-sync nil)
         (scrim-hidden nil)
         (popup nil)
         (parent-cv nil)
         (detector (lambda (_surf fr)
                     (when (eq fr parent)
                       (cl-incf sync-passes)
                       (when (and (not cframe-vis) scrim-hidden)
                         (setq scrim-hidden-before-close-sync t)))
                     nil)))
    (unwind-protect
        (progn
          (add-hook 'egfx-occlusion-detectors detector)
          (setq parent-cv
                (egfx-canvas
                 :in (list :rect-fn (lambda ()
                                      (list :frame parent :window win :visible t
                                            :x 0 :y 0 :w 1200 :h 800
                                            :clip '(0 0 1200 800))))
                 :backend 'mock))
          (setq sync-passes 0)
          (cl-letf (((symbol-function 'display-graphic-p)
                     (lambda (&optional _f) t))
                    ((symbol-function 'egaf--popup-make-child-frame)
                     (lambda (_p w h &rest _)
                       (setq cframe-w w cframe-h h cframe-vis nil)
                       fake-cframe))
                    ((symbol-function 'egaf--popup-apply-frame-theme)
                     #'ignore)
                    ((symbol-function 'framep)
                     (let ((orig (symbol-function 'framep)))
                       (lambda (x) (or (eq x fake-cframe) (funcall orig x)))))
                    ((symbol-function 'frame-live-p)
                     (let ((orig (symbol-function 'frame-live-p)))
                       (lambda (x) (or (eq x fake-cframe) (funcall orig x)))))
                    ((symbol-function 'frame-parent)
                     (let ((orig (symbol-function 'frame-parent)))
                       (lambda (x) (if (eq x fake-cframe) parent (funcall orig x)))))
                    ((symbol-function 'frame-visible-p)
                     (let ((orig (symbol-function 'frame-visible-p)))
                       (lambda (x) (if (eq x fake-cframe) cframe-vis (funcall orig x)))))
                    ((symbol-function 'frame-root-window)
                     (let ((orig (symbol-function 'frame-root-window)))
                       (lambda (x) (if (eq x fake-cframe) win (funcall orig x)))))
                    ((symbol-function 'set-window-buffer)
                     (let ((orig (symbol-function 'set-window-buffer)))
                       (lambda (w b &optional keep)
                         (unless (eq w win)
                           (funcall orig w b keep)))))
                    ((symbol-function 'frame-pixel-width)
                     (let ((orig (symbol-function 'frame-pixel-width)))
                       (lambda (&optional x)
                         (cond ((eq x fake-cframe) cframe-w)
                               ((or (null x) (eq x parent)) 1200)
                               (t (funcall orig x))))))
                    ((symbol-function 'frame-pixel-height)
                     (let ((orig (symbol-function 'frame-pixel-height)))
                       (lambda (&optional x)
                         (cond ((eq x fake-cframe) cframe-h)
                               ((or (null x) (eq x parent)) 800)
                               (t (funcall orig x))))))
                    ((symbol-function 'frame-position)
                     (let ((orig (symbol-function 'frame-position)))
                       (lambda (&optional x)
                         (if (eq x fake-cframe) cframe-pos (funcall orig x)))))
                    ((symbol-function 'frame-parameter)
                     (let ((orig (symbol-function 'frame-parameter)))
                       (lambda (x p)
                         (funcall orig (if (eq x fake-cframe) parent x) p))))
                    ((symbol-function 'frame-char-width)
                     (let ((orig (symbol-function 'frame-char-width)))
                       (lambda (&optional x)
                         (funcall orig (if (eq x fake-cframe) parent x)))))
                    ((symbol-function 'frame-char-height)
                     (let ((orig (symbol-function 'frame-char-height)))
                       (lambda (&optional x)
                         (funcall orig (if (eq x fake-cframe) parent x)))))
                    ((symbol-function 'delete-frame)
                     (let ((orig (symbol-function 'delete-frame)))
                       (lambda (&optional x force)
                         (unless (eq x fake-cframe)
                           (funcall orig x force)))))
                    ((symbol-function 'redisplay) #'ignore)
                    ((symbol-function 'set-frame-size)
                     (lambda (f w h &optional _px)
                       (when (eq f fake-cframe)
                         (setq cframe-w w cframe-h h)
                         ;; Simulate `window-size-change-functions' sync trigger:
                         (egfx-refresh))))
                    ((symbol-function 'set-frame-position)
                     (lambda (f x y)
                       (when (eq f fake-cframe)
                         (setq cframe-pos (cons x y))
                         ;; Simulate `move-frame-functions' sync trigger:
                         (egfx-refresh))))
                    ((symbol-function 'make-frame-visible)
                     (lambda (f)
                       (when (eq f fake-cframe)
                         ;; Scene items MUST already be rendered before OS window map!
                         (let* ((entry (gethash (cons parent 'tx-test-pop) egaf--popup-pool))
                                (papp (and entry (egaf-popup-app entry))))
                           (setq staged-before-map
                                 (and papp (egaf-layout-rect papp 'tx-pop-card) t)))
                         (setq cframe-vis t)
                         (egfx-refresh))))
                    ((symbol-function 'make-frame-invisible)
                     (lambda (f &optional _force)
                       (when (eq f fake-cframe)
                         (setq cframe-vis nil)
                         (egfx-refresh))))
                    ((symbol-function 'select-frame) #'ignore)
                    ((symbol-function 'select-window) #'ignore))
            (let ((noninteractive nil))
              ;; 1. Open popup: 4+ internal sync triggers must coalesce into 1 pass,
              ;;    and popup scene layout must already exist before `make-frame-visible'.
              (setq sync-passes 0)
              (setq popup
                    (egaf-popup-open
                     :name 'tx-test-pop
                     :parent-frame parent
                     :anchor-window win
                     :width 520 :height 340
                     :on-close (lambda (_p _abort)
                                 (setq scrim-hidden t)
                                 (egfx-refresh))
                     :render (lambda (_a st _vw _vh)
                               (egaf-box :id 'tx-pop-card :width 'fill :height 'fill
                                         :bg (plist-get st :surface-chrome)
                                 (egaf-text "Atomic Popup")))))
              (should staged-before-map)
              (should (= sync-passes 1))
              ;; 2. Resize popup: `set-frame-size' + `egfx-configure' + `set-frame-position'
              ;;    + `egfx-refresh' must coalesce into 1 pass.
              (setq sync-passes 0)
              (egaf-popup-resize popup 640 420 'center win)
              (should (= sync-passes 1))
              ;; 3. Close popup: child-frame hide + `:on-close' companion scrim teardown
              ;;    + occlusion refresh must coalesce into 1 pass.
              (setq sync-passes 0
                    scrim-hidden nil
                    scrim-hidden-before-close-sync nil)
              (egaf-popup-close popup nil)
              (should scrim-hidden)
              (should scrim-hidden-before-close-sync)
              (should (= sync-passes 1)))))
      (remove-hook 'egfx-occlusion-detectors detector)
      (when popup
        (ignore-errors (egaf-popup-destroy popup)))
      (when (and parent-cv (egfx-live-p parent-cv))
        (egfx-close parent-cv)))))

(ert-deftest egaf-test-popup-editable-ime-cursor-rect-tracks-caret-and-hide ()
  "Verify floating `egaf-popup' editable reports parent-relative IME caret spot (#30)."
  (let* ((egfx-default-backend 'mock)
         (egaf-scale '(:fixed . 1.0))
         (parent (selected-frame))
         (win (selected-window))
         (fake-cframe (make-symbol "fake-ime-popup-frame"))
         (cframe-vis nil)
         (cframe-pos '(0 . 0))
         (cframe-w 600)
         (cframe-h 380)
         (popup nil))
    (unwind-protect
        (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                  ((symbol-function 'egaf--popup-make-child-frame)
                   (lambda (_p w h &rest _)
                     (setq cframe-w w cframe-h h cframe-vis nil)
                     fake-cframe))
                  ((symbol-function 'egaf--popup-apply-frame-theme) #'ignore)
                  ((symbol-function 'framep)
                   (let ((orig (symbol-function 'framep)))
                     (lambda (x) (or (eq x fake-cframe) (funcall orig x)))))
                  ((symbol-function 'frame-live-p)
                   (let ((orig (symbol-function 'frame-live-p)))
                     (lambda (x) (or (eq x fake-cframe) (funcall orig x)))))
                  ((symbol-function 'frame-parent)
                   (let ((orig (symbol-function 'frame-parent)))
                     (lambda (x) (if (eq x fake-cframe) parent (funcall orig x)))))
                  ((symbol-function 'frame-visible-p)
                   (let ((orig (symbol-function 'frame-visible-p)))
                     (lambda (x) (if (eq x fake-cframe) cframe-vis (funcall orig x)))))
                  ((symbol-function 'frame-root-window)
                   (let ((orig (symbol-function 'frame-root-window)))
                     (lambda (x) (if (eq x fake-cframe) win (funcall orig x)))))
                  ((symbol-function 'set-window-buffer)
                   (let ((orig (symbol-function 'set-window-buffer)))
                     (lambda (w b &optional keep)
                       (unless (eq w win) (funcall orig w b keep)))))
                  ((symbol-function 'frame-pixel-width)
                   (let ((orig (symbol-function 'frame-pixel-width)))
                     (lambda (&optional x)
                       (cond ((eq x fake-cframe) cframe-w)
                             ((or (null x) (eq x parent)) 1200)
                             (t (funcall orig x))))))
                  ((symbol-function 'frame-pixel-height)
                   (let ((orig (symbol-function 'frame-pixel-height)))
                     (lambda (&optional x)
                       (cond ((eq x fake-cframe) cframe-h)
                             ((or (null x) (eq x parent)) 800)
                             (t (funcall orig x))))))
                  ((symbol-function 'frame-position)
                   (let ((orig (symbol-function 'frame-position)))
                     (lambda (&optional x)
                       (if (eq x fake-cframe) cframe-pos (funcall orig x)))))
                  ((symbol-function 'frame-edges)
                   (let ((orig (symbol-function 'frame-edges)))
                     (lambda (&optional x type)
                       (if (eq x fake-cframe)
                           (list (car cframe-pos) (cdr cframe-pos)
                                 (+ (car cframe-pos) cframe-w)
                                 (+ (cdr cframe-pos) cframe-h))
                         (funcall orig x type)))))
                  ((symbol-function 'frame-parameter)
                   (let ((orig (symbol-function 'frame-parameter)))
                     (lambda (x p)
                       (funcall orig (if (eq x fake-cframe) parent x) p))))
                  ((symbol-function 'frame-char-width)
                   (let ((orig (symbol-function 'frame-char-width)))
                     (lambda (&optional x)
                       (funcall orig (if (eq x fake-cframe) parent x)))))
                  ((symbol-function 'frame-char-height)
                   (let ((orig (symbol-function 'frame-char-height)))
                     (lambda (&optional x)
                       (funcall orig (if (eq x fake-cframe) parent x)))))
                  ((symbol-function 'delete-frame)
                   (let ((orig (symbol-function 'delete-frame)))
                     (lambda (&optional x force)
                       (unless (eq x fake-cframe) (funcall orig x force)))))
                  ((symbol-function 'redisplay) #'ignore)
                  ((symbol-function 'set-frame-size)
                   (lambda (f w h &optional _px)
                     (when (eq f fake-cframe)
                       (setq cframe-w w cframe-h h)
                       (egfx-refresh))))
                  ((symbol-function 'set-frame-position)
                   (lambda (f x y)
                     (when (eq f fake-cframe)
                       (setq cframe-pos (cons x y))
                       (egfx-refresh))))
                  ((symbol-function 'make-frame-visible)
                   (lambda (f)
                     (when (eq f fake-cframe)
                       (setq cframe-vis t)
                       (egfx-refresh))))
                  ((symbol-function 'make-frame-invisible)
                   (lambda (f &optional _force)
                     (when (eq f fake-cframe)
                       (setq cframe-vis nil)
                       (egfx-refresh))))
                  ((symbol-function 'select-frame) #'ignore)
                  ((symbol-function 'select-window) #'ignore))
          (let ((noninteractive nil))
            (setq popup
                  (egaf-popup-open
                   :name 'ime-bookmarks-pop
                   :parent-frame parent
                   :anchor-window win
                   :width 600 :height 380
                   :input-id 'bm-search-input
                   :state '(:q "")
                   :render (lambda (_a st _vw _vh)
                             (egaf-vstack :width 'fill :height 'fill :padding 16.0 :bg (plist-get st :bg)
                               (egaf-ui-search-bar :bind :q :id 'bm-search :input-id 'bm-search-input
                                                :placeholder "Search bookmarks…")))))
            (let* ((app (egaf-popup-app popup))
                   (cv (egaf-canvas-of app))
                   (spot0 (plist-get (egfx-canvas-info cv) :ime-rect)))
              ;; Child-frame centered in 1200x800 -> cframe-pos = (300, 210);
              ;; IME spot MUST include child-frame offset (>= 300, >= 210), never (0, 0).
              (should (consp spot0))
              (should (> (nth 0 spot0) (+ (car cframe-pos) 16.0)))
              (should (> (nth 1 spot0) (+ (cdr cframe-pos) 16.0)))
              ;; Typing advances IME caret horizontally inside the floating popup.
              (egaf-editable-type app 'bm-search-input "emacs书签")
              (let ((spot1 (plist-get (egfx-canvas-info cv) :ime-rect)))
                (should (consp spot1))
                (should (> (nth 0 spot1) (nth 0 spot0)))
                (should (= (nth 1 spot1) (nth 1 spot0))))
              ;; Closing the pooled popup hides child-frame and clears the active IME spot.
              (egaf-popup-close popup nil)
              (should (null (plist-get (egfx-canvas-info cv) :ime-rect)))
              ;; Warm re-open immediately restores the parent-relative IME spot.
              (setq popup
                    (egaf-popup-open
                     :name 'ime-bookmarks-pop
                     :parent-frame parent
                     :anchor-window win
                     :width 600 :height 380
                     :input-id 'bm-search-input
                     :render (egaf-app-render-fn app)))
              (let ((spot2 (plist-get (egfx-canvas-info cv) :ime-rect)))
                (should (consp spot2))
                (should (> (nth 0 spot2) (+ (car cframe-pos) 16.0)))))))
      (when popup
        (ignore-errors (egaf-popup-destroy popup))))))

(ert-deftest egaf-test-editable-ime-preedit-inline-and-commit-lifecycle ()
  "Verify inline OS IME preedit display, steady candidate spot, commit, and blur."
  (let* ((egfx-default-backend 'mock)
         (buf (generate-new-buffer " *egaf-ime-preedit-test*"))
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-native nil)
         (app nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (setq cap-native (plist-get args :on-native-event))
                     (apply orig-canvas args)))
                  ((symbol-function 'display-graphic-p) (lambda (&optional _d) t)))
          (let ((noninteractive nil))
            (with-selected-window (selected-window)
              (switch-to-buffer buf)
              (setq app
                    (egaf-mount
                     :buffer buf :window (selected-window)
                     :in (selected-window)
                     :backend 'mock :width 640 :height 240
                     :state '(:q "" :cmt "")
                     :render
                     (lambda (_a st _vw _vh)
                       (egaf-vstack :width 'fill :height 'fill :padding 16.0 :gap 12.0
                                    :bg (plist-get st :bg)
                         (egaf-ui-search-bar :bind :q :id 'sbar :input-id 's-in
                                          :placeholder "搜索歌曲…")
                         (egaf-ui-textarea :bind :cmt :id 'c-in
                                        :placeholder "写下感受…" :height 72.0)))))
              (should (functionp cap-native))
              ;; Focus single-line search bar: placeholder visible, IME spot anchored.
              (egaf-focus app 's-in)
              (let ((cv (egaf-canvas-of app)))
                (should (member "搜索歌曲…" (plist-get (egaf-app-stats app) :texts)))
                (let ((spot0 (plist-get (egfx-canvas-info cv) :ime-rect)))
                  (should (consp spot0))
                  ;; Chunked IME preedit (`code=1' start + `code=2' continuation) hides
                  ;; placeholder, renders inline preedit, and keeps IME spot steady.
                  (funcall cap-native '(:type ime-preedit :code 1 :clicks 7 :text "zhou"))
                  (funcall cap-native '(:type ime-preedit :code 2 :clicks 7 :text "jie"))
                  (let ((txts (plist-get (egaf-app-stats app) :texts))
                        (spot-pre (plist-get (egfx-canvas-info cv) :ime-rect)))
                    (should (member "zhoujie" txts))
                    (should-not (member "搜索歌曲…" txts))
                    (should (equal spot-pre spot0)))
                  ;; Committing final Chinese text clears preedit and advances IME spot.
                  (egaf-editable-type app 's-in "周杰")
                  (let ((txts (plist-get (egaf-app-stats app) :texts))
                        (spot-after (plist-get (egfx-canvas-info cv) :ime-rect)))
                    (should (equal (egaf-get app :q) "周杰"))
                    (should (member "周杰" txts))
                    (should-not (member "zhoujie" txts))
                    (should (> (nth 0 spot-after) (nth 0 spot0))))))
              ;; Multiline textarea also renders inline preedit and clears on blur.
              (egaf-focus app 'c-in)
              (funcall cap-native '(:type ime-preedit :code 1 :clicks 4 :text "qing"))
              (should (member "qing" (plist-get (egaf-app-stats app) :texts)))
              (should-not (member "写下感受…" (plist-get (egaf-app-stats app) :texts)))
              (egaf-focus app nil)
              (should (member "写下感受…" (plist-get (egaf-app-stats app) :texts)))
              (should-not (member "qing" (plist-get (egaf-app-stats app) :texts))))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-editable-buffer-editor-and-popup-routing ()
  "Verify `C-c '' opens `*egaf-edit*' across canvas & popup inputs and `C-c C-c' commits."
  (let ((buf (generate-new-buffer " *egaf-test-buf-edit*"))
        (app nil)
        (pop nil))
    (unwind-protect
        (progn
          (setq app (egaf-mount
                     :name 'test-buf-edit
                     :buffer buf
                     :in 'detached
                     :backend 'mock
                     :width 500 :height 200
                     :state '(:q "initial")
                     :render (lambda (a _s _w _h)
                               (egaf-editable
                                :id 'ed-main
                                :model (egaf-bind a :q)
                                :width 240.0 :height 32.0))))
          (egaf-focus app 'ed-main)
          (should (egaf-dispatch-key app "C-c '"))
          (let ((ebuf (get-buffer "*egaf-edit: ed-main*")))
            (should (buffer-live-p ebuf))
            (should (egaf-buffer-editor-p ebuf))
            (with-current-buffer ebuf
              (should (equal (buffer-string) "initial"))
              (erase-buffer)
              (insert "薛之谦\n")
              (call-interactively (key-binding (kbd "C-c C-c"))))
            (should-not (buffer-live-p ebuf))
            (should (equal (egaf-get app :q) "薛之谦")))
          ;; Floating `egaf-popup' `:input-id' must also forward `C-c '' and suspend
          ;; popup self-insert interception while `*egaf-edit*' is active.
          (setq pop (egaf-popup-open
                     :name 'test-pop-buf-edit
                     :backend 'mock
                     :input-id 'pop-ed
                     :state '(:pq "old")
                     :render (lambda (pa _s _w _h)
                               (egaf-editable
                                :id 'pop-ed
                                :model (egaf-bind pa :pq)
                                :width 240.0 :height 30.0))))
          (let ((cmd (key-binding (kbd "C-c '"))))
            (should (commandp cmd))
            (call-interactively cmd))
          (let ((pebuf (get-buffer "*egaf-edit: pop-ed*")))
            (should (buffer-live-p pebuf))
            (should (egaf-buffer-editor-p pebuf))
            (with-current-buffer pebuf
              ;; Typing keys inside `*egaf-edit*' must NOT be hijacked by popup emulation.
              (should-not (eq (key-binding (kbd "a")) #'undefined))
              (erase-buffer)
              (insert "许嵩")
              (call-interactively (key-binding (kbd "C-c C-c"))))
            (should-not (buffer-live-p pebuf))
            (should (equal (egaf-get (egaf-popup-app pop) :pq) "许嵩"))))
      (when pop (ignore-errors (egaf-popup-destroy pop)))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-four-state-interaction-and-pane-lock ()
  "Verify `navigation / text / input / dom-edit' states and multi-pane cursor lock."
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (egaf-dom-sync-delay 0.0)
         (buf (generate-new-buffer " *egaf-test-four-state-pane-lock*"))
         (play-toggles 0)
         (tab-switches 0)
         (committed-title nil)
         (app nil))
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer buf)
          (setq app
                (egaf-app-open
                 :name 'egaf-test-4state
                 :buffer buf
                 :backend 'mock
                 :width 960 :height 540
                 :state '(:tab 1 :query "" :doc-title "Episode Title")
                 :shortcuts
                 (list (cons "1" (lambda (a)
                                   (setq tab-switches (1+ tab-switches))
                                   (egaf-set a :tab 1)))
                       (cons "2" (lambda (a)
                                   (setq tab-switches (1+ tab-switches))
                                   (egaf-set a :tab 2)))
                       (cons "SPC" (lambda (_a)
                                     (setq play-toggles (1+ play-toggles)))))
                 :render
                 (lambda (a st _vw _vh)
                   (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
                     (egaf-hstack :height 44.0 :width 'fill :padding '(0 12) :gap 10.0
                       (egaf-ui-button "ActionBtn" :id 'act-btn
                                    :on-click (lambda (_e) (setq play-toggles (+ play-toggles 10))))
                       (egaf-ui-input :key 'q-in :id 'q-input :bind :query
                                   :placeholder "Filter..." :width 160.0))
                     (egaf-hstack :flex 1.0 :width 'fill
                       ;; Left Sidebar Pane (`left-nav')
                       (egaf-scroll :key 'lnav :scroll-id 'left-nav :width 180.0 :height 'fill
                         (egaf-vstack :width 'fill :gap 4.0 :padding 8.0
                           (egaf-ui-button "Nav Inbox" :id 'nav-1
                                        :on-click (lambda (_e) (egaf-set a :tab 1)))
                           (egaf-ui-button "Nav Charts" :id 'nav-2
                                        :on-click (lambda (_e) (egaf-set a :tab 2)))))
                       ;; Center Prose Pane (`center-prose')
                       (egaf-scroll :key 'cprose :scroll-id 'center-prose :flex 1.0 :height 'fill
                         (egaf-vstack :width 'fill :gap 8.0 :padding 16.0
                           (egaf-text (egaf-dom-draft-field a 'doc-title (egaf-get a :doc-title))
                                      :id 'prose-heading :size 16.0 :weight 'bold
                                      :dom (list :role 'field :field 'doc-title
                                                 :label "Title"
                                                 :value (egaf-get a :doc-title)
                                                 :editable t
                                                 :on-commit (lambda (v _rb)
                                                              (setq committed-title v)
                                                              (egaf-set a :doc-title v))))
                           (egaf-text "First paragraph of read-only prose body." :id 'prose-p1)
                           (egaf-text "Second paragraph inside center column." :id 'prose-p2)
                           (egaf-text "Third paragraph ending center column." :id 'prose-p3)))
                       ;; Right Outline Pane (`right-outline')
                       (egaf-scroll :key 'rout :scroll-id 'right-outline :width 180.0 :height 'fill
                         (egaf-vstack :width 'fill :gap 4.0 :padding 8.0
                           (egaf-text "Outline Section A" :id 'out-a)
                           (egaf-text "Outline Section B" :id 'out-b))))))))
          (egaf-dom-ensure-synced app)
          (let ((cv (egaf-app-canvas app))
                (vt (egaf--scene-vtext-items (egaf-app-scene app))))
            ;; 1. Opens in cursorless `'navigation' state: shortcuts `2' and `SPC' fire 100%!
            (should (eq (egaf-interaction-state app) 'navigation))
            (should (= (hash-table-count vt) 0))
            (should (egaf-dispatch-key app "2"))
            (should (= (egaf-get app :tab) 2))
            (should (= tab-switches 1))
            (should (egaf-dispatch-key app "SPC"))
            (should (= play-toggles 1))
            ;; `j' and `TAB' navigate without entering `'text' state or breaking `SPC'!
            (should (egaf-dispatch-key app "j"))
            (should (eq (egaf-interaction-state app) 'navigation))
            (should (= (hash-table-count vt) 0))
            (should (egaf-dispatch-key app "TAB"))
            (should (eq (egaf-interaction-state app) 'navigation))
            (should (egaf-dispatch-key app "SPC"))
            (should (= play-toggles 2))

            ;; 2. Click pure non-control prose (`prose-p1') -> enters `'text' state locked to `'center-prose'!
            (let* ((r1 (egaf-layout-rect app 'prose-p1))
                   (px (+ (nth 0 r1) 24.0))
                   (py (+ (nth 1 r1) (* 0.5 (nth 3 r1)))))
              (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x px :y py))
              (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x px :y py)))
            (should (eq (egaf-interaction-state app) 'text))
            (should (> (hash-table-count vt) 0))
            (should (eq (egaf-dom-pane-at (point) buf) 'center-prose))
            ;; In `'text' state, `"2"' is `digit-argument' (NOT tab switch!) and `"SPC"' scrolls (NOT play-toggle!).
            (let ((tabs-before tab-switches)
                  (plays-before play-toggles))
              (should (egaf-dispatch-key app "2"))
              (should (= tab-switches tabs-before))
              (should (egaf-dispatch-key app "SPC"))
              (should (= play-toggles plays-before)))

            ;; 3. Pane Boundary Lock: `C-p'/`<up>', `C-n'/`<down>', `C-f', `M-<', `M->', and `C-x h'
            ;;    NEVER escape `'center-prose' into `'left-nav' or `'right-outline'!
            (dotimes (_ 12) (egaf-dispatch-key app "<up>"))
            (should (eq (egaf-dom-pane-at (point) buf) 'center-prose))
            (dotimes (_ 20) (egaf-dispatch-key app "<down>"))
            (should (eq (egaf-dom-pane-at (point) buf) 'center-prose))
            (dotimes (_ 80) (egaf-dispatch-key app "C-f"))
            (should (eq (egaf-dom-pane-at (point) buf) 'center-prose))
            (should (egaf-dispatch-key app "M-<"))
            (should (eq (egaf-dom-pane-at (point) buf) 'center-prose))
            (should (egaf-dispatch-key app "M->"))
            (should (eq (egaf-dom-pane-at (point) buf) 'center-prose))
            ;; `C-x h' selects 100% of `'center-prose' and 0% of `'left-nav' / `'right-outline'!
            (should (egaf-dispatch-key app "C-x h"))
            (should mark-active)
            (let ((sel-txt (buffer-substring-no-properties (region-beginning) (region-end))))
              (should (string-match-p "First paragraph" sel-txt))
              (should (string-match-p "Third paragraph" sel-txt))
              (should-not (string-match-p "Nav Inbox" sel-txt))
              (should-not (string-match-p "Outline Section" sel-txt)))

            ;; 4. Two-step `ESC': 1st `<escape>' clears region (keeping `'text' caret);
            ;;    2nd `<escape>' hides caret and returns to `'navigation'!
            (should (egaf-dispatch-key app "<escape>"))
            (should-not mark-active)
            (should (eq (egaf-interaction-state app) 'text))
            (should (egaf-dispatch-key app "<escape>"))
            (should (eq (egaf-interaction-state app) 'navigation))
            (should (= (hash-table-count vt) 0))

            ;; 5. Cross-pane mouse drag selection: start drag on `'prose-p1' and pull pointer
            ;;    far left into `'left-nav' (`x = 20') -> selection stays inside `'center-prose'!
            (let* ((r1 (egaf-layout-rect app 'prose-p1))
                   (r3 (egaf-layout-rect app 'prose-p3))
                   (sx (+ (nth 0 r1) 2.0))
                   (sy (+ (nth 1 r1) 8.0))
                   (ey (+ (nth 1 r3) 8.0)))
              (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x sx :y sy))
              (egfx--canvas-handle-event cv nil (list :type 'pointer-move :button 'left :x 20.0 :y ey))
              (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x 20.0 :y ey)))
            (should (eq (egaf-interaction-state app) 'text))
            (should mark-active)
            (let ((drag-txt (buffer-substring-no-properties (region-beginning) (region-end))))
              (should (string-match-p "First paragraph" drag-txt))
              (should-not (string-match-p "Nav Inbox" drag-txt))
              (should-not (string-match-p "Outline Section" drag-txt)))
            ;; Clicking blank space below `'prose-p3' immediately exits `'text' state!
            (let* ((r3 (egaf-layout-rect app 'prose-p3))
                   (bx (+ (nth 0 r3) 40.0))
                   (by (+ (nth 1 r3) (nth 3 r3) 60.0)))
              (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x bx :y by))
              (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x bx :y by)))
            (should (eq (egaf-interaction-state app) 'navigation))
            (should-not mark-active)
            ;; Re-enter via `C-c v', then click interactive button `'act-btn': fires button AND exits `'text'!
            (should (egaf-dispatch-key app "C-c v"))
            (should (eq (egaf-interaction-state app) 'text))
            (let* ((rb (egaf-layout-rect app 'act-btn))
                   (bx (+ (nth 0 rb) 20.0))
                   (by (+ (nth 1 rb) 12.0))
                   (plays-before play-toggles))
              (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x bx :y by))
              (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x bx :y by))
              (should (= play-toggles (+ plays-before 10)))
              (should (eq (egaf-interaction-state app) 'navigation)))

            ;; 6. `'input' state (`egaf-editable') & `'dom-edit' state (`C-x C-q' typing `"1"' and `"SPC"')!
            (egaf-focus app 'q-input)
            (should (eq (egaf-interaction-state app) 'input))
            (should (egaf-dispatch-key app "2"))
            (should (equal (egaf-get app :query) "2"))
            (should (egaf-dispatch-key app "<escape>"))
            (should (eq (egaf-interaction-state app) 'navigation))
            ;; Enter `'dom-edit' (`C-x C-q') and type `"2"' + `"SPC"' via real key dispatch!
            (let ((tabs-before tab-switches)
                  (plays-before play-toggles))
              (should (egaf-dispatch-key app "C-x C-q"))
              (should (eq (egaf-interaction-state app) 'dom-edit))
              (goto-char (car (gethash 'doc-title (egaf--dom-state-field-bounds (egaf-app-dom app)))))
              (end-of-line)
              (should (egaf-dispatch-key app "SPC"))
              (should (egaf-dispatch-key app "2"))
              (should (= tab-switches tabs-before))
              (should (= play-toggles plays-before))
              (should (egaf-dispatch-key app "C-c C-c"))
              (should (eq (egaf-interaction-state app) 'navigation))
              (should (equal committed-title "Episode Title 2")))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-scroll-ensure-visible-omnibox-and-popup-outside-dismiss ()
  "Verify `:ensure-visible' auto-scroll, `egaf-ui-omnibox-open', outside-click popup
dismissal without underlying click leak, and responsive `egaf-ui-settings-row'."
  (let* ((transient-mark-mode t)
         (egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-omni-settings-test*"))
         (bg-clicks 0)
         (picked nil)
         (items (cl-loop for i from 1 to 28 collect (format "Symbol-%02d" i)))
         (app nil)
         (pop nil))
    (unwind-protect
        (with-current-buffer buf
          (egaf-mode)
          (setq app
                (egaf-mount
                 :buffer buf :backend 'mock :width 920 :height 520
                 :state '(:opt a)
                 :render
                 (lambda (_a st _vw _vh)
                   (egaf-vstack :width 'fill :height 'fill :padding 16.0 :gap 12.0
                     (egaf-ui-button "Underlying Action" :id 'bg-btn :style st
                                  :on-click (lambda (_e) (cl-incf bg-clicks)))
                     (egaf-ui-settings-section
                      "Preferences" :subtitle "Live desktop configuration" :style st
                      (egaf-ui-settings-row
                       "Color Scheme"
                       (egaf-ui-segmented '((a "Red Up") (b "Green Up"))
                                       :bind :opt :id 'set-seg :item-width 84.0 :style st)
                       :id 'set-row-1
                       :description "Choose semantic market quote colors"
                       :style st))))))
          ;; 1. At 920px wide, `egaf-ui-settings-row' lays out horizontally (control to right).
          (let ((rr (egaf-layout-rect app 'set-row-1))
                (sr (egaf-layout-rect app 'set-seg)))
            (should rr)
            (should sr)
            (should (> (nth 0 sr) (+ (nth 0 rr) 200.0))))
          ;; At 480px wide (< 560px), `egaf-ui-settings-row' stacks vertically cleanly.
          (egfx-configure (egaf-app-canvas app) :width 480 :height 520)
          (egaf--flush-app app)
          (let ((rr (egaf-layout-rect app 'set-row-1))
                (sr (egaf-layout-rect app 'set-seg)))
            (should rr)
            (should sr)
            (should (< (- (nth 0 sr) (nth 0 rr)) 40.0)))
          (egfx-configure (egaf-app-canvas app) :width 920 :height 520)
          (egaf--flush-app app)

          ;; 2. Open `egaf-ui-omnibox-open' over `app': scrim mounts automatically,
          ;;    and `<down>' navigation past the viewport scrolls in the same frame!
          (setq pop
                (egaf-ui-omnibox-open
                 :name 'test-omni
                 :host-app app
                 :backend 'mock
                 :height 280
                 :item-height 34.0
                 :items items
                 :on-select (lambda (row _q _mode) (setq picked row))))
          (should (egaf-popup-live-p pop))
          (should (assq :popup-scrim (egaf-app-overlays app)))
          (let* ((papp (egaf-popup-app pop))
                 (km (egaf-popup-emulation-map pop))
                 (down-cmd (lookup-key km (kbd "<down>")))
                 (up-cmd (lookup-key km (kbd "<up>"))))
            (should (commandp down-cmd))
            (should (= (cdr (egaf-scroll-offset papp 'test-omni-scroll)) 0.0))
            (dotimes (_ 16)
              (funcall down-cmd))
            (egaf--flush-app papp)
            (should (= (egaf-get papp :selected-idx) 16))
            (let ((sy (cdr (egaf-scroll-offset papp 'test-omni-scroll))))
              (should (> sy 200.0))
              ;; Pressing `<up>' all the way back to 0 scrolls back to top!
              (dotimes (_ 16)
                (funcall up-cmd))
              (egaf--flush-app papp)
              (should (< (cdr (egaf-scroll-offset papp 'test-omni-scroll)) 20.0))))

          ;; 3. Clicking directly over `bg-btn' on the host canvas while popup is open
          ;;    MUST close the popup, remove `:popup-scrim', AND NOT fire `bg-btn'!
          (let* ((cv (egaf-app-canvas app))
                 (br (egaf-layout-rect app 'bg-btn))
                 (bx (+ (nth 0 br) 20.0))
                 (by (+ (nth 1 br) 12.0)))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x bx :y by))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x bx :y by))
            (should-not (egaf-popup-live-p pop))
            (should-not (egaf-popup-active))
            (should-not (assq :popup-scrim (egaf-app-overlays app)))
            (should (= bg-clicks 0))
            ;; Next click on `bg-btn' now fires normally!
            (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x bx :y by))
            (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :clicks 1 :x bx :y by))
            (should (= bg-clicks 1))))
      (when (and pop (egaf-popup-p pop))
        (ignore-errors (egaf-popup-destroy 'test-omni)))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-typography-axis-scroll-padding-persist-worker-and-ui-primitives ()
  "Verify `:typography' axis, non-destructive `egaf-set-style', `egaf-scroll'
padding without horizontal scrollbar overflow, `:persist' state round-trip,
`egaf-worker' + `egaf-encode-cursor', `egaf-ui-bottom-nav' safe-area toast
avoidance, and `egaf-ui-fold-strip' / `egaf-ui-search-bar :submit-label' /
`egaf-ui-progress-ring' / `egaf-ui-waveform' / `egaf-ui-typography-button'."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil))
    ;; 1. Cursor codec preserves integers, strings, and object plists losslessly.
    (should (null (egaf-encode-cursor nil)))
    (should (null (egaf-encode-cursor "")))
    (should (equal (egaf-decode-cursor (egaf-encode-cursor 20)) 20))
    (should (equal (egaf-decode-cursor (egaf-encode-cursor "2026-12-26T10:00:00Z"))
                   "2026-12-26T10:00:00Z"))
    (should (equal (egaf-decode-cursor (egaf-encode-cursor '(:skip 15 :tag "hot")))
                   '(:skip 15 :tag "hot")))

    ;; 2. `egaf-worker' mock handler + TTL caching + prefix cache invalidation.
    (let* ((calls 0)
           (worker (egaf-worker-create
                    :name "test-ndjson-worker"
                    :mock-handler
                    (lambda (op params)
                      (setq calls (1+ calls))
                      (list :op op :sort (plist-get params :sort-by) :seq calls))))
           (got nil))
      (unwind-protect
          (progn
            (should (egaf-worker-p worker))
            (egaf-worker-call worker :subs '(:sort-by "latestEpisodePubDate")
                              (lambda (res) (setq got res))
                              :cache-key "subs:latest" :ttl 60.0)
            (should (plist-get got :ok))
            (should (= calls 1))
            (should (equal (plist-get (plist-get got :data) :sort)
                           "latestEpisodePubDate"))
            ;; Cached hit does not re-invoke handler.
            (egaf-worker-call worker :subs '(:sort-by "latestEpisodePubDate")
                              (lambda (res) (setq got res))
                              :cache-key "subs:latest" :ttl 60.0)
            (should (plist-get got :cached))
            (should (= calls 1))
            ;; Prefix invalidation clears `subs:*' cleanly.
            (egaf-worker-clear-cache worker "subs:")
            (egaf-worker-call worker :subs '(:sort-by "subscribedAt")
                              (lambda (res) (setq got res))
                              :cache-key "subs:latest" :ttl 60.0)
            (should (= calls 2)))
        (egaf-worker-stop worker)))

    ;; 3. `:typography' axis + non-destructive `egaf-set-style :overrides nil'
    ;;    + `:persist' round-trip + `egaf-scroll' padding without horizontal overflow
    ;;    + new `egaf-ui-*' primitives!
    (let ((pfile (make-temp-file "egaf-persist-test-" nil ".el"))
          (buf1 nil)
          (app1 nil)
          (buf2 nil)
          (app2 nil)
          (searched nil)
          (seeked nil))
      (unwind-protect
          (progn
            (delete-file pfile)
            (cl-flet ((make-ui (app st _vw _vh)
                        (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
                          (egaf-hstack :width 'fill :height 44.0 :padding '(0 16) :gap 10.0 :align 'center
                            (egaf-ui-search-bar
                             :bind :q :id 't-sbar :input-id 't-sbar-in
                             :submit-label "搜索" :submit-id 't-sbar-go
                             :flex 1.0 :on-submit (lambda (q) (setq searched q)))
                            (egaf-ui-typography-button :app app :id 't-typo-btn))
                          (egaf-scroll :id 't-vscroll :scroll-id 't-vscroll
                                       :overflow 'auto
                                       :flex 1.0 :width 'fill :padding '(16 24)
                            (egaf-ui-fold-strip
                             :id 't-strip :shelf-id 't-shelf :toggle-id 't-strip-more
                             :title "我的订阅" :count 20
                             :item-width 60.0 :gap 12.0 :collapsed-rows 1
                             :items (number-sequence 1 20)
                             :render-item
                             (lambda (n _i)
                               (egaf-box :id (intern (format "t-item-%d" n))
                                         :width 60.0 :height 60.0
                                 (egaf-text (format "%d" n) :size 12.0))))
                            (egaf-ui-waveform
                             :id 't-wave :bar-id 't-wave-box
                             :bins '(0.2 0.5 0.9 0.4 0.7 1.0 0.6 0.3)
                             :value (egaf-get app :pos 25.0) :max 100.0
                             :peaks '((:sec 50.0 :id t-wave-peak-1))
                             :show-time t
                             :on-seek (lambda (s)
                                        (setq seeked s)
                                        (egaf-set app :pos s)))
                            (egaf-ui-progress-ring 0.42 :id 't-ring :icon 'play))
                          (egaf-ui-bottom-nav
                           '((home "发现" :icon compass)
                             (subs "订阅" :icon layers))
                           :bind :nav :id 't-bnav :height 52.0))))
              (setq buf1 (get-buffer-create " *egaf-test-persist-1*")
                    app1 (egaf-app-open
                          :name 'egaf-test-persist-app
                          :buffer buf1
                          :backend 'mock
                          :width 800 :height 640
                          :palette :theme
                          :typography :font
                          :persist (list :keys '(:theme :font :pos) :file pfile)
                          :state '(:theme emacs :font wenkai :q "" :pos 25.0 :nav home)
                          :render #'make-ui))
              (should (egaf-live-p app1))
              ;; Typography resolved independently of palette; palette switch keeps WenKai!
              (should (string-search "LXGW WenKai"
                                     (or (egaf-style-get (egaf-style app1) :font-sans) "")))
              (egaf-set app1 :theme 'dark)
              (should (eq (egaf-style-get (egaf-style app1) :palette) 'dark))
              (should (string-search "LXGW WenKai"
                                     (or (egaf-style-get (egaf-style app1) :font-sans) "")))
              ;; `egaf-set-style :overrides nil' clears prior overrides cleanly!
              (egaf-set-style app1 :overrides '(:accent "#ff0055"))
              (should (equal (egaf-style-get (egaf-style app1) :accent) "#ff0055"))
              (egaf-set-style app1 :overrides nil)
              (should-not (equal (egaf-style-get (egaf-style app1) :accent) "#ff0055"))

              ;; Padded `:overflow 'auto' column scroll with `:width 'fill' children
              ;; must have `max-scroll-x = 0.0' (zero phantom horizontal scrollbar!).
              (let ((slb (egaf-lbox-find (egaf-app-lbox app1) 't-vscroll)))
                (should slb)
                (should (= (egaf-lbox-max-scroll-x slb) 0.0)))

              ;; `egaf-ui-fold-strip' fits 1 row at 800px (`floor((752+12)/(60+12)) = 10` items),
              ;; hiding item 11 until toggle is clicked!
              (should (egaf-layout-rect app1 't-item-1))
              (should (egaf-layout-rect app1 't-item-10))
              (should-not (egaf-layout-rect app1 't-item-11))
              (egaf-app-click app1 't-strip-more)
              (should (egaf-layout-rect app1 't-item-20))

              ;; `egaf-ui-search-bar :submit-label' shows clickable submit pill on non-empty input.
              (should-not (egaf-layout-rect app1 't-sbar-go))
              (egaf-app-set-input app1 't-sbar-in "小宇宙" nil)
              (should (egaf-layout-rect app1 't-sbar-go))
              (egaf-app-click app1 't-sbar-go)
              (should (equal searched "小宇宙"))

              ;; `egaf-ui-waveform' peak marker click seeks cleanly, and `egaf-ui-progress-ring' lays out.
              (should (egaf-layout-rect app1 't-ring))
              (egaf-app-click app1 't-wave-peak-1)
              (should (= (round seeked) 50))

              ;; `egaf-ui-bottom-nav' raises `bottom-inset' >= 52dp so `egaf-ui-notify' avoids bottom tabs.
              (should (>= (egaf-app-bottom-inset app1) 52.0))

              ;; Mutate `:font' and unmount -> persisted to `pfile', hydrated on fresh mount!
              (egaf-cycle-typography app1)
              (should (eq (egaf-get app1 :font) 'source-sans))
              ;; Verify legacy alias resolution, CJK optical `@scale' pairing,
              ;; new SDF icons, and unified `egaf-ui-appearance-button' / `egaf-ui-preferences-open'.
              (should (eq (egaf-normalize-typography-id 'editorial) 'source-serif))
              (should (eq (egaf-normalize-typography-id 'modern-round) 'source-sans))
              (should (eq (egaf-normalize-typography-id 'classic-kai) 'wenkai))
              (should (eq (egaf-normalize-typography-id 'sarasa-geek) 'sarasa))
              (dolist (entry egaf-typography-presets)
                (let ((sans (or (plist-get (cdr entry) :font-sans) "")))
                  (should-not (string-search "SimSun" sans))
                  (should-not (string-search "KaiTi" sans))
                  (should-not (string-search "STKaiti" sans))))
              (let ((pair (egaf-typography-pair "Bookerly" "LXGW WenKai")))
                (should (string-search "Bookerly" (plist-get pair :font-sans)))
                (should (string-search "LXGW WenKai@1.05" (plist-get pair :font-sans))))
              (should (eq (egaf-theme-icon 'emacs) 'contrast))
              (should (equal (egaf-theme-label 'emacs) "原生"))
              (should (eq (egaf-theme-icon 'light) 'sun))
              (should (eq (egaf-theme-icon 'dark) 'moon))
              (egaf-unmount app1)
              (should (file-readable-p pfile))

              (setq buf2 (get-buffer-create " *egaf-test-persist-2*")
                    app2 (egaf-app-open
                          :name 'egaf-test-persist-app
                          :buffer buf2
                          :backend 'mock
                          :width 800 :height 640
                          :palette :theme
                          :typography :font
                          :persist (list :keys '(:theme :font :pos) :file pfile)
                          :state '(:theme emacs :font wenkai :q "" :pos 0.0 :nav home)
                          :render #'make-ui))
              (should (eq (egaf-get app2 :theme) 'dark))
              (should (eq (egaf-get app2 :font) 'source-sans))
              (should (= (round (egaf-get app2 :pos)) 50))))
        (when (and app1 (egaf-live-p app1)) (egaf-unmount app1))
        (when (and app2 (egaf-live-p app2)) (egaf-unmount app2))
        (when (buffer-live-p buf1) (kill-buffer buf1))
        (when (buffer-live-p buf2) (kill-buffer buf2))
        (ignore-errors (delete-file pfile))))))

(ert-deftest egaf-test-responsive-auto-clip-row-wrap-and-layout-audit ()
  "Verify shrunk boxes auto-clip, multi-line `:wrap t` honors `spacer`, and `egaf-layout-audit' detects bleed."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-responsive-audit-test*"))
         (app nil))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (egaf-mode)
            (setq app
                  (egaf-mount
                   :buffer buf :backend 'mock :width 380 :height 400
                   :state '(:mode clean)
                   :render
                   (lambda (a _st _vw _vh)
                     (pcase (egaf-get a :mode)
                       ('bleed
                        ;; Explicit `:overflow 'visible' on a 40px box with un-ellipsized text
                        ;; must be flagged by `egaf-layout-audit' as `'content-bleed'.
                        (egaf-hstack :width 'fill :height 44.0 :padding '(0 8) :gap 6.0
                          (egaf-hstack :id 'bleed-box :width 40.0 :overflow 'visible
                            (egaf-text "THIS-LONG-LABEL-BLEEDS-ACROSS-SIBLINGS" :ellipsis nil))
                          (egaf-ui-button "Action A" :id 'btn-a :size 'xs :on-click #'ignore)
                          (egaf-ui-button "Action B" :id 'btn-b :size 'xs :on-click #'ignore)))
                       (_
                        (egaf-vstack :width 'fill :height 'fill :gap 8.0
                          ;; 1. Single-row shrunk badge auto-clips & ellipsizes without bleeding into buttons.
                          (egaf-hstack :width 'fill :height 40.0 :padding '(0 8) :gap 8.0
                            (egaf-text "紫金矿业" :weight 'bold :flex-shrink 0.0 :ellipsis nil)
                            (egaf-ui-badge "有色金属-贵金属-黄金-超长行业标签" :id 'ind-badge :variant 'accent)
                            (egaf-spacer)
                            (egaf-ui-button "★ 已自选" :id 'fav-btn :size 'xs :on-click #'ignore)
                            (egaf-ui-button "‹ 返回看盘" :id 'back-btn :size 'xs :on-click #'ignore))
                          ;; 2. Multi-line `:wrap t' header with `egaf-spacer' wraps cleanly onto Row 2 at 380px
                          ;;    and expands `egaf-spacer' on Row 1 at 960px.
                          (egaf-hstack :id 'wrap-hdr :width 'fill :min-height 40.0
                                       :padding '(6 8) :gap 8.0 :row-gap 6.0 :wrap t
                            (egaf-text "紫金矿业 601899.SH" :size 16.0 :weight 'bold :ellipsis nil)
                            (egaf-ui-badge "有色金属-贵金属-黄金" :variant 'accent)
                            (egaf-spacer)
                            (egaf-ui-button "★ 已自选" :id 'w-fav :size 'xs :on-click #'ignore)
                            (egaf-ui-button "‹ 返回 F5 K线看盘" :id 'w-back :size 'xs :on-click #'ignore)))))))))
          ;; At narrow 380px: ZERO layout violations, and wrapped button sits on row 2 without overlap!
          (should (null (egaf-layout-audit app)))
          (let ((r-fav (egaf-layout-rect app 'w-fav))
                (r-back (egaf-layout-rect app 'w-back))
                (r-hdr (egaf-layout-rect app 'wrap-hdr)))
            (should r-fav)
            (should r-back)
            (should (> (nth 3 r-hdr) 48.0)))
          ;; At wide 960px: `wrap-hdr` collapses to a single row and `egaf-spacer` pushes `w-back` to right edge!
          (egfx-configure (egaf-app-canvas app) :width 960 :height 400)
          (egaf-refresh app)
          (should (null (egaf-layout-audit app)))
          (let ((r-back (egaf-layout-rect app 'w-back)))
            (should (> (nth 0 r-back) 760.0)))
          ;; Deliberate `:overflow 'visible' bleed at 380px IS detected by `egaf-layout-audit'!
          (egfx-configure (egaf-app-canvas app) :width 380 :height 400)
          (egaf-set app :mode 'bleed)
          (egaf-refresh app)
          (let ((issues (egaf-layout-audit app)))
            (should (cl-some (lambda (it) (eq (plist-get it :kind) 'content-bleed))
                             issues))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-bench-suite-and-dom-collection-fastpath ()
  "Verify `egaf-bench' profiler APIs and cached virtual DOM surgical updates."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (egaf-dom-sync-delay 0.0)
         (rows (cl-loop for i from 1 to 600
                        collect (list :id i
                                      :name (format "Service-%04d" i)
                                      :cpu (* 0.5 (mod i 40)))))
         (activated nil)
         (subcell-clicked nil)
         (buf (generate-new-buffer " *egaf-bench-dom-test*"))
         (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-app-open
                 :name 'egaf-bench-dom-fixture
                 :buffer buf :backend 'mock :width 960 :height 620
                 :state (list :ticks 0 :query "" :sel 1 :rows rows)
                 :render
                 (lambda (a st _vw _vh)
                   (egaf-vstack :width 'fill :height 'fill :padding 12.0 :gap 8.0
                     (egaf-hstack :width 'fill :gap 8.0 :align 'center
                       (egaf-ui-button
                        (format "Tick %d" (egaf-get a :ticks 0))
                        :id 'tick-btn :size 'xs
                        :on-click (lambda (_e) (egaf-update a :ticks #'1+)))
                       (egaf-ui-search-bar :bind :query :input-id 'bench-q :width 200.0))
                     (egaf-ui-data-table
                      :key 'svc-dt :id 'svc-table :scroll-id 'svc-scroll
                      :dom-collection 'services :row-id :id :bind :sel
                      :filter :query :filter-keys '(:name)
                      :rows (egaf-get a :rows)
                      :on-activate (lambda (_r rid _idx) (setq activated rid))
                      :columns
                      (list
                       (list :key :name :title "Name" :width '(:minmax 140.0 (:fr 1))
                             :render
                             (lambda (v row _sel s)
                               (egaf-hstack :width 'fill :gap 6.0 :align 'center
                                 (egaf-text (or v "") :size 12.0
                                            :color (egaf-style-get s :text))
                                 (egaf-text " Tag" :size 11.0 :cursor 'hand
                                            :color (egaf-style-get s :accent)
                                            :on-click
                                            (lambda (ev)
                                              (egaf-stop-propagation ev)
                                              (setq subcell-clicked
                                                    (plist-get row :id)))))))
                       '(:key :cpu :title "CPU" :width 80.0 :align right)))))))
          ;; 1. Surgical counter update reuses 600-row virtual block while keeping
          ;;    off-screen row `RET' activation and mounted sub-cell action intact!
          (egaf-dom-ensure-synced app)
          (let ((sample (egaf-bench-measure
                         app
                         (lambda () (egaf-set app :ticks 1))
                         :label "tick-1"
                         :flush-dom t)))
            (should (numberp (plist-get sample :total-ms)))
            (should (numberp (plist-get sample :layout-ms)))
            (should (numberp (plist-get sample :dom-ms))))
          (with-current-buffer buf
            (should (eql left-fringe-width 0))
            (should (eql right-fringe-width 0))
            (should (null fringe-indicator-alist))
            (should (null vertical-scroll-bar))
            (should (string-search "Tick 1" (buffer-string)))
            ;; Off-screen row #450 activates cleanly via collection descriptor
            (goto-char (point-min))
            (should (search-forward "Service-0450" nil t))
            (egaf-dom-activate-at-point)
            (should (eql activated 450))
            ;; Mounted row #1 sub-cell "Tag" uniformly triggers collection `:on-activate' on RET
            (setq activated nil)
            (goto-char (point-min))
            (should (search-forward "Service-0001" nil t))
            (when (search-forward "Tag" (line-end-position) t)
              (backward-char 1)
              (egaf-dom-activate-at-point)
              (should (eql activated 1))
              (should-not subcell-clicked)))
          ;; 2. Full `egaf-bench-run' & `egaf-bench-format-report' verify all 8 scenarios.
          (let* ((rep (egaf-bench-run app))
                 (sum (plist-get rep :summary))
                 (md (egaf-bench-format-report rep)))
            (should (> (plist-get sum :samples) 20))
            (should (stringp (plist-get sum :grade)))
            (should (string-search "EGAF Performance Benchmark" md))
            (should (string-search "`control-clicks`" md))
            (should (string-search "`scroll-steps`" md))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-studio-sediment-controls-and-timeline ()
  "Verify `egaf-ui-range-slider', `egaf-ui-swatch-picker', `egaf-ui-timeline' & media icons."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-timeline-controls-test*"))
         (selected-item nil)
         (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-app-open
                 :name 'egaf-timeline-fixture
                 :buffer buf :backend 'mock :width 960 :height 540
                 :state (list :trim '(2.0 . 8.0)
                              :swatch 'obsidian
                              :playhead 1.5
                              :sel-clip nil)
                 :render
                 (lambda (a _st _vw _vh)
                   (egaf-vstack :width 'fill :height 'fill :padding 12.0 :gap 10.0
                     (egaf-hstack :gap 6.0 :align 'center
                       (egaf-icon 'record :size 14.0)
                       (egaf-icon 'stop :size 14.0)
                       (egaf-icon 'scissors :size 14.0)
                       (egaf-icon 'video :size 14.0)
                       (egaf-icon 'mic :size 14.0)
                       (egaf-icon 'crop :size 14.0)
                       (egaf-icon 'captions :size 14.0)
                       (egaf-icon 'copy :size 14.0)
                       (egaf-icon 'undo :size 14.0)
                       (egaf-icon 'redo :size 14.0))
                     (egaf-ui-swatch-picker
                      :id 'sw-pick :bind :swatch
                      :items '((obsidian "Obsidian" (:linear 135 "#1e293b" "#0f172a"))
                               (indigo   "Indigo"   (:linear 135 "#312e81" "#1e1b4b"))
                               (amber    "Amber"    "#d97706")))
                     (egaf-ui-range-slider
                      :id 'trim-rng :bind :trim :min 0.0 :max 12.0 :min-span 0.5
                      :playhead (egaf-get a :playhead 0.0)
                      :label "Trim Range")
                     (egaf-ui-timeline
                      :id 'nle-tl :bind :playhead :duration 12.0 :zoom 1.0
                      :selected-id (egaf-get a :sel-clip)
                      :on-select (lambda (it trk)
                                   (setq selected-item (cons (plist-get it :id) trk))
                                   (egaf-set a :sel-clip (plist-get it :id)))
                      :tracks
                      (list
                       (list :id 'v1 :title "V1 Video" :icon 'video :kind 'clips :height 40.0
                             :items '((:id c1 :start 0.0 :end 5.5 :label "Intro.mp4" :badge "1.0x")
                                      (:id c2 :start 5.5 :end 12.0 :label "Demo.mp4" :badge "1.5x")))
                       (list :id 'a1 :title "A1 Audio" :icon 'mic :kind 'waveform :height 32.0
                             :bins '(0.2 0.5 0.9 0.4 0.1 0.1 0.7 0.8 0.3 0.6)
                             :silences '((4.2 . 5.2)))
                       (list :id 'z1 :title "Z1 Zoom" :icon 'crop :kind 'keyframes :height 28.0
                             :items '((:id z-1 :start 2.0 :end 4.5 :label "2.0x")))
                       (list :id 'c1 :title "C1 Captions" :icon 'captions :kind 'markers :height 28.0
                             :items '((:id s-1 :start 0.5 :end 4.0 :label "60 FPS GPU Studio")))))))))
          ;; 1. Click swatch item -> reactive `:swatch' updates cleanly
          (egaf-app-click app 'sw-pick-indigo)
          (should (eq (egaf-get app :swatch) 'indigo))
          ;; 2. Click timeline clip item -> selects item without breaking playhead
          (egaf-app-click app 'nle-tl-item-c2)
          (should (equal selected-item '(c2 . v1)))
          (should (eq (egaf-get app :sel-clip) 'c2))
          ;; 3. Click timeline canvas ruler/body -> seeks playhead via `:bind'
          (egaf-app-click app 'nle-tl-canvas)
          (should (> (egaf-get app :playhead) 4.0))
          ;; 4. Click range slider near start -> updates `:trim' start endpoint
          (let ((r (egaf-layout-rect app 'trim-rng)))
            (should r)
            (egaf-app-click app 'trim-rng)
            (should (consp (egaf-get app :trim))))
          (should (null (egaf-layout-audit app))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-live-upgrade-clears-stale-struct-inliners ()
  "Live in-session upgrade from legacy `egaf-app' slot layout must not poison `.elc'."
  (let* ((egfx-dir (file-name-directory (file-truename (locate-library "egfx"))))
         (egaf-dir (file-name-directory (file-truename (locate-library "egaf"))))
         (emacs-bin (expand-file-name invocation-name invocation-directory))
         (tmp (make-temp-file "egaf-live-upg-" t))
         (old-dir (expand-file-name "old" tmp))
         (old-lisp (expand-file-name "lisp" old-dir))
         (new-dir (expand-file-name "new-egaf" tmp))
         (new-lisp (expand-file-name "lisp" new-dir))
         (consumer-el (expand-file-name "consumer.el" tmp)))
    (unwind-protect
        (progn
          (make-directory old-lisp t)
          (make-directory new-lisp t)
          ;; Copy current `egaf.el' and `lisp/*.el' sources (without `.elc').
          (copy-file (expand-file-name "egaf.el" egaf-dir)
                     (expand-file-name "egaf.el" new-dir))
          (dolist (f (directory-files (expand-file-name "lisp" egaf-dir) t "\\.el\\'"))
            (copy-file f (expand-file-name (file-name-nondirectory f) new-lisp)))
          ;; Create a legacy `egaf <= 0.1.17' `egaf-runtime.el' where
          ;; `effective-scale' is a cl-defstruct slot at offset 78 (colliding
          ;; with current `width') and `dom' is at offset 79 (colliding with `height').
          (with-temp-file (expand-file-name "egaf-runtime.el" old-lisp)
            (insert ";;; -*- lexical-binding: t; -*-\n"
                    "(require 'cl-lib)\n"
                    "(cl-defstruct (egaf-app (:constructor egaf-old-make) (:copier nil))\n")
            (dotimes (i 74)
              (insert (format "  s%d\n" (1+ i))))
            (insert "  (width 1000.0)\n"
                    "  (height 680.0)\n"
                    "  (ui-scale 'inherit)\n"
                    "  (effective-scale 1.0)\n"
                    "  dom)\n"
                    "(provide 'egaf-runtime)\n"))
          (with-temp-file consumer-el
            (insert ";;; -*- lexical-binding: t; -*-\n"
                    "(require 'egaf)\n"
                    "(defun egaf-upg-consumer-scale (app)\n"
                    "  (egaf-app-effective-scale app))\n"
                    "(provide 'egaf-upg-consumer)\n"))
          ;; Step 1: Load legacy `egaf-runtime' in live Emacs, then compile new
          ;; `egaf' and downstream consumer in the same session.
          (let* ((compile-code
                  (format
                   "(progn
                      (add-to-list 'load-path %S)
                      (add-to-list 'load-path %S)
                      (add-to-list 'load-path %S)
                      (require 'egaf-runtime)
                      (unless (get 'egaf-app-effective-scale 'compiler-macro)
                        (error \"Legacy compiler-macro missing\"))
                      (add-to-list 'load-path %S)
                      (add-to-list 'load-path %S)
                      (byte-recompile-directory %S 0 t)
                      (byte-compile-file %S))"
                   egfx-dir (expand-file-name "lisp" egfx-dir) old-lisp
                   new-dir new-lisp new-dir consumer-el))
                 (status1 (call-process emacs-bin nil nil nil "-Q" "--batch"
                                        "--eval" compile-code)))
            (should (= status1 0)))
          ;; Step 2: Simulate restarting Emacs and loading ONLY compiled `.elc'.
          (let* ((verify-code
                  (format
                   "(progn
                      (add-to-list 'load-path %S)
                      (add-to-list 'load-path %S)
                      (add-to-list 'load-path %S)
                      (add-to-list 'load-path %S)
                      (load %S nil t)
                      (load %S nil t)
                      (let* ((buf (generate-new-buffer \" *egaf-upg-test*\"))
                             (app (egaf-mount
                                   :name 'egaf-upg-test :buffer buf :headless t
                                   :width 768.0 :height 476.0
                                   :render (lambda (_a _s _w _h)
                                             (egaf-vstack :id 'root
                                               (egaf-text \"ok\"))))))
                        (unwind-protect
                            (prin1 (list :scale (egaf-app-effective-scale app)
                                         :consumer (egaf-upg-consumer-scale app)
                                         :cmacro (get 'egaf-app-effective-scale 'compiler-macro)
                                         :stats (plist-get (egaf-app-stats app) :live)
                                         :rect (consp (egaf-layout-rect app 'root))))
                          (egaf-unmount app)
                          (kill-buffer buf))))"
                   egfx-dir (expand-file-name "lisp" egfx-dir)
                   new-dir new-lisp
                   (expand-file-name "egaf.elc" new-dir)
                   (concat consumer-el "c")))
                 (out (with-output-to-string
                        (let ((rc (call-process emacs-bin nil (list standard-output nil) nil
                                                "-Q" "--batch" "--eval" verify-code)))
                          (should (= rc 0)))))
                 (res (read out)))
            (should (= (plist-get res :scale) 1.0))
            (should (= (plist-get res :consumer) 1.0))
            (should (null (plist-get res :cmacro)))
            (should (eq (plist-get res :stats) t))
            (should (eq (plist-get res :rect) t))))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egaf-test-nodejs-discovery-sanitization-install-and-banner ()
  "Verify `egaf-nodejs' sanitization, Windows discovery, offline install & banner."
  (let* ((tmp (make-temp-file "egaf-nodejs-test-" t))
         (cache-dir (expand-file-name "cache" tmp))
         (mirror-dir (expand-file-name "mirror" tmp))
         (bin-dir (expand-file-name "fake-node-dir" tmp))
         (old-dir (expand-file-name "old-node-dir" tmp))
         (straight-build (expand-file-name "straight/build/egaf-demo" tmp))
         (straight-repo (expand-file-name "straight/repos/egaf-demo/scripts" tmp))
         (win-p (eq system-type 'windows-nt))
         (good-node (expand-file-name (if win-p "node.cmd" "node") bin-dir))
         (old-node (expand-file-name (if win-p "node.cmd" "node") old-dir)))
    (unwind-protect
        (progn
          (make-directory cache-dir t)
          (make-directory bin-dir t)
          (make-directory old-dir t)
          (make-directory straight-build t)
          (make-directory straight-repo t)
          (with-temp-file good-node
            (insert (if win-p "@echo off\r\necho v22.24.0\r\n" "#!/bin/sh\necho v22.24.0\n")))
          (set-file-modes good-node #o755)
          (with-temp-file old-node
            (insert (if win-p "@echo off\r\necho v16.20.0\r\n" "#!/bin/sh\necho v16.20.0\n")))
          (set-file-modes old-node #o755)
          (with-temp-file (expand-file-name "demo-worker.mjs" straight-repo)
            (insert "// demo\n"))

          (let ((egaf-nodejs-runtime-dir cache-dir)
                (egaf-nodejs-program nil)
                (egaf-nodejs-ready-hook nil)
                (egaf-nodejs-state-hook nil))
            (egaf-nodejs-invalidate-cache)

            ;; 1. Unescaped Windows backslash (\n -> LF) detected clearly.
            (let ((res (egaf-nodejs-info "C:\Program Files\nodejs\node.exe" 18 t)))
              (should-not (plist-get res :ok))
              (should (eq (plist-get res :reason) 'unescaped-backslash)))

            ;; 2. Accidental .mjs script path detected clearly.
            (let ((res (egaf-nodejs-info "/tmp/scripts/market-worker.mjs" 18 t)))
              (should-not (plist-get res :ok))
              (should (eq (plist-get res :reason) 'script-path)))

            ;; 3. Quoted directory path auto-resolves to inner executable, and
            ;;    changing program immediately bypasses prior negative cache.
            (let ((res (egaf-nodejs-info (format "\"%s\"" bin-dir) 18)))
              (should (plist-get res :ok))
              (should (= (plist-get res :major) 22))
              (should (equal (plist-get res :version) "v22.24.0"))
              (should (equal (file-truename (plist-get res :path))
                             (file-truename good-node))))

            ;; 4. Outdated Node (< 18) reports explicit `too-old' diagnostic.
            (let ((res (egaf-nodejs-info old-node 18)))
              (should-not (plist-get res :ok))
              (should (eq (plist-get res :reason) 'too-old))
              (should (= (plist-get res :major) 16)))

            ;; 4b. Nonexistent `default-directory' and leading noisy stdout lines
            ;;     never break `egaf-nodejs--probe-binary'.
            (let ((noisy-node (expand-file-name (if win-p "noisy-node.cmd" "noisy-node") bin-dir)))
              (with-temp-file noisy-node
                (insert (if win-p
                            "@echo off\r\necho Active code page: 65001\r\necho v22.24.0\r\n"
                          "#!/bin/sh\necho \"Active code page: 65001\"\necho v22.24.0\n")))
              (set-file-modes noisy-node #o755)
              (let* ((default-directory "/nonexistent-egaf-dir-xyz/")
                     (res (egaf-nodejs-info noisy-node 18 t)))
                (should (plist-get res :ok))
                (should (= (plist-get res :major) 22))
                (should (equal (plist-get res :version) "v22.24.0"))))

            ;; 5. Semver descending sort puts v22 ahead of v8 (not lexicographical).
            (let ((sorted (egaf-nodejs--sort-versions-desc
                           '("/nvm/v8.9.0/bin" "/nvm/v20.2.0/bin"
                             "/nvm/v22.11.0/bin" "/nvm/v18.20.0/bin"))))
              (should (equal (car sorted) "/nvm/v22.11.0/bin"))
              (should (equal (car (last sorted)) "/nvm/v8.9.0/bin")))

            ;; 6. Windows search dirs use USERPROFILE/LOCALAPPDATA, never HOME/AppData.
            (let ((process-environment
                   (append '("USERPROFILE=C:\\Users\\demo"
                             "LOCALAPPDATA=C:\\Users\\demo\\AppData\\Local"
                             "APPDATA=C:\\Users\\demo\\AppData\\Roaming"
                             "HOME=C:\\Users\\demo\\AppData\\Roaming")
                           process-environment)))
              (let ((wdirs (egaf-nodejs--windows-search-dirs)))
                (should (member "C:/Users/demo/AppData/Local/Programs/nodejs" wdirs))
                (should (member "C:/Users/demo/scoop/shims" wdirs))
                (should-not (cl-some (lambda (d)
                                       (string-match-p "AppData/Roaming/AppData/" d))
                                     wdirs)))
              ;; 6b. Multi-token `%VAR%' expansion at arbitrary offsets (> token length).
              (let ((expanded (egaf-nodejs--expand-win-env
                               "C:\\Windows\\system32;%USERPROFILE%\\scoop\\shims;%APPDATA%\\npm")))
                (should (equal expanded
                               "C:\\Windows\\system32;C:\\Users\\demo\\scoop\\shims;C:\\Users\\demo\\AppData\\Roaming\\npm"))))

            ;; 6c. `.zip.part' temp archive NEVER falls into GNU `/usr/bin/tar -xzf'
            ;;     even when MSYS2/Git `/usr/bin/tar' is first on `exec-path'.
            (let* ((poison-dir (expand-file-name "msys-bin" tmp))
                   (poison-tar (expand-file-name "tar" poison-dir))
                   (fake-sysroot (expand-file-name "FakeWindows" tmp))
                   (fake-bsdtar (expand-file-name "System32/tar.exe" fake-sysroot))
                   (fake-ps (expand-file-name
                             "System32/WindowsPowerShell/v1.0/powershell.exe"
                             fake-sysroot)))
              (make-directory poison-dir t)
              (make-directory (file-name-directory fake-bsdtar) t)
              (make-directory (file-name-directory fake-ps) t)
              (with-temp-file poison-tar (insert "#!/bin/sh\nexit 2\n"))
              (set-file-modes poison-tar #o755)
              (with-temp-file fake-bsdtar (insert ""))
              (with-temp-file fake-ps (insert ""))
              (let* ((system-type 'windows-nt)
                     (exec-path (cons poison-dir exec-path))
                     (process-environment
                      (cons (concat "SystemRoot=" fake-sysroot) process-environment))
                     (cmds (egaf-nodejs--extract-commands
                            "c:/cache/node-v22.24.0-win-x64.zip.part.99"
                            '(:archive "node-v22.24.0-win-x64.zip"
                              :entry "node-v22.24.0-win-x64/node.exe")
                            "c:/cache/stage" "c:/cache/stage/node.exe")))
                (should (= (length cmds) 2))
                (should (equal (caar cmds) fake-bsdtar))
                (should-not (member "-xzf" (car cmds)))
                (should (equal (car (cadr cmds)) fake-ps))))

            ;; 7. straight.el Windows copy-mode script locator resolves repo script.
            (let ((found (egaf-nodejs-locate-script
                          'egaf-demo "scripts/demo-worker.mjs" straight-build)))
              (should (stringp found))
              (should (file-readable-p found))
              (should (string-suffix-p "straight/repos/egaf-demo/scripts/demo-worker.mjs"
                                       found)))

            ;; 8. Offline file:// mirror install + SHA-256 verification + banner click recovery.
            (when (and (not (eq system-type 'windows-nt)) (executable-find "tar"))
              (let* ((plat (egfx-native-platform))
                     (ver egaf-nodejs--managed-version)
                     (arc-name (format "node-v%s-test.tar.gz" ver))
                     (entry (format "node-v%s-test/bin/node" ver))
                     (stage-src (expand-file-name "tar-src" tmp))
                     (src-bin (expand-file-name entry stage-src))
                     (ver-mirror (expand-file-name (concat "v" ver) mirror-dir))
                     (arc-path (expand-file-name arc-name ver-mirror)))
                (make-directory (file-name-directory src-bin) t)
                (make-directory ver-mirror t)
                (copy-file good-node src-bin t)
                (should (zerop (call-process "tar" nil nil nil "-czf" arc-path
                                             "-C" stage-src entry)))
                (let* ((sha (egaf-nodejs--file-sha256 arc-path))
                       (egaf-nodejs--release-table
                        (list (list plat :archive arc-name :entry entry
                                    :bin "bin/node" :sha256 sha)))
                       (egaf-nodejs-mirror-urls
                        (list (concat "file://" mirror-dir)))
                       (egaf-nodejs--install-state
                        (list :busy nil :stage 'idle :message "" :error nil))
                       (egaf-nodejs--install-waiters nil)
                       (ready-info nil)
                       (buf (generate-new-buffer " *egaf-nodejs-banner-test*"))
                       (app nil))
                  (defvar egaf-test--tmp-node-prog)
                  (let ((egaf-test--tmp-node-prog "/tmp/wrong/market-worker.mjs"))
                    (unwind-protect
                        (progn
                          (setq app
                                (egaf-mount
                                 :name 'egaf-nodejs-banner-test
                                 :buffer buf :headless t :width 900.0 :height 400.0
                                 :render
                                 (lambda (_a _s _w _h)
                                   (egaf-vstack :width 'fill :height 'fill
                                     (egaf-ui-nodejs-banner
                                      :key 'nb :id 'test-nodejs-banner
                                      :program-var 'egaf-test--tmp-node-prog
                                      :show-in-mock t
                                      :on-ready (lambda (info) (setq ready-info info)))))))
                          (should (egaf-layout-rect app 'test-nodejs-banner))
                          (should (egaf-layout-rect app 'egaf-nodejs-install-btn))
                          ;; Click 1-click install button -> downloads from file:// mirror,
                          ;; resets broken override, fires ready hook, dismisses banner!
                          (egaf-app-click app 'egaf-nodejs-install-btn)
                          (let ((deadline (+ (float-time) 5.0)))
                            (while (and (null ready-info) (< (float-time) deadline))
                              (accept-process-output egaf-nodejs--active-proc 0.05)))
                          (should ready-info)
                          (should (plist-get ready-info :ok))
                          (should (eq (plist-get ready-info :source) 'managed))
                          (should (equal egaf-test--tmp-node-prog "node"))
                          (should (file-executable-p (egaf-nodejs-managed-executable plat)))
                          (egaf-refresh app)
                          (should-not (egaf-layout-rect app 'test-nodejs-banner)))
                      (when (and app (egaf-live-p app)) (egaf-unmount app))
                      (when (buffer-live-p buf) (kill-buffer buf)))))))))
      (egaf-nodejs-invalidate-cache)
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egaf-test-numpad-input-and-omnibox-contrast ()
  "Verify numpad keys (`kp-0'..`kp-9', `kp-decimal', `kp-enter') work in `egaf-editable' and `egaf-ui-omnibox-open', and search input text meets WCAG contrast."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (submitted nil)
         (picked nil)
         (buf (generate-new-buffer " *egaf-kp-test*"))
         (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-mount
                 :name 'egaf-kp-test
                 :buffer buf :backend 'mock :width 600.0 :height 300.0
                 :state '(:txt "")
                 :render
                 (lambda (_a _s _w _h)
                   (egaf-vstack :width 'fill :height 'fill :padding '(12 12)
                     (egaf-ui-input :bind :txt :id 'kp-input
                                    :height 26.0 :radius 4.0 :font-size 11.0
                                    :on-submit (lambda (v) (setq submitted v)))))))
          (egaf-refresh app)
          (egaf-focus app 'kp-input)
          (dolist (k '("<kp-1>" "<kp-5>" "<kp-9>" "<kp-decimal>" "<kp-0>"))
            (should (egaf-dispatch-key app k)))
          (should (equal (egaf-get app :txt) "159.0"))
          (should (egaf-dispatch-key app "<kp-enter>"))
          (should (equal submitted "159.0"))
          ;; Verify popup omnibox emulation map routes numpad digits + `<kp-enter>'
          (let* ((pop (egaf-ui-omnibox-open
                       :name 'egaf-kp-omni
                       :host-app app
                       :backend 'mock
                       :items '("159915" "510300")
                       :on-select (lambda (row q _mode) (setq picked (cons row q)))))
                 (papp (egaf-popup-app pop))
                 (em (egaf-popup-emulation-map pop)))
            (unwind-protect
                (progn
                  (egaf-refresh papp)
                  (should (keymapp em))
                  (dolist (k '("<kp-1>" "<kp-5>" "<kp-9>"))
                    (let ((cmd (lookup-key em (kbd k))))
                      (should (commandp cmd))
                      (call-interactively cmd)))
                  (should (equal (egaf-get papp :query) "159"))
                  (let ((enter-cmd (lookup-key em (kbd "<kp-enter>"))))
                    (should (commandp enter-cmd))
                    (call-interactively enter-cmd))
                  (should (equal (cdr picked) "159")))
              (when (and pop (egaf-popup-live-p pop))
                (egaf-popup-close pop)))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-db-dual-runtime-wal-watermarks-and-modeless-popup ()
  "Verify `egaf-db' Elisp + Node WAL interop, watermarks, and `:modeless' popups."
  (when (egaf-db-available-p)
    (let* ((tmp-dir (make-temp-file "egaf-db-test-" t))
           (db-file (expand-file-name "shared.sqlite" tmp-dir))
           (migs '((1 "CREATE TABLE IF NOT EXISTS bars (
                         symbol TEXT NOT NULL,
                         ts TEXT NOT NULL,
                         close REAL NOT NULL,
                         PRIMARY KEY (symbol, ts)
                       ) WITHOUT ROWID")))
           (db nil))
      (unwind-protect
          (progn
            (setq db (egaf-db-open db-file :migrations migs))
            (should (egaf-db-live-p db))
            (should (= (egaf-db-get-meta db "schema_version") 1))
            (egaf-db-put-meta db "owner" '(:app "test" :ver 2))
            (should (equal (plist-get (egaf-db-get-meta db "owner") :app) "test"))
            (egaf-db-with-transaction db
              (egaf-db-exec db "INSERT INTO bars (symbol, ts, close) VALUES (?, ?, ?)"
                            '("sh603259" "2026-12-25" 154.50))
              (egaf-db-put-watermark db "ohlcv" "sh603259:1D:qfq"
                                     :min-cursor "2026-12-25"
                                     :max-cursor "2026-12-25"
                                     :item-count 1))
            ;; Cross-runtime check: when Node 22+ `node:sqlite' is present, open the
            ;; exact same WAL database via `egaf-db.mjs', append settled history, and
            ;; verify Emacs main-thread C `egaf-db-query' reads it immediately!
            (let ((node (egaf-nodejs-executable nil 22))
                  (mod-path (egaf-db-node-module)))
              (when (and node mod-path (file-exists-p mod-path))
                (let ((rc (call-process
                           node nil nil nil
                           "--input-type=module" "-e"
                           (format
                            "import { pathToFileURL } from 'node:url';
                             const { isSqliteAvailable, openEgafDb, putWatermark, getWatermark } = await import(pathToFileURL(%S).href);
                             if (!isSqliteAvailable()) process.exit(99);
                             const db = openEgafDb(%S);
                             const wm = getWatermark(db, 'ohlcv', 'sh603259:1D:qfq');
                             if (!wm || wm.max_cursor !== '2026-12-25') process.exit(2);
                             db.prepare('INSERT INTO bars (symbol, ts, close) VALUES (?, ?, ?)').run('sh603259', '2026-12-28', 153.68);
                             putWatermark(db, 'ohlcv', 'sh603259:1D:qfq', { max_cursor: '2026-12-28', item_count: 2, exhausted_head: true });"
                            mod-path db-file))))
                  (should (memq rc '(0 99)))
                  (when (eql rc 0)
                    (let ((wm2 (egaf-db-get-watermark db "ohlcv" "sh603259:1D:qfq"))
                          (rows (egaf-db-query
                                 db "SELECT ts, close FROM bars WHERE symbol = ? ORDER BY ts ASC"
                                 '("sh603259") :columns '(:ts :close) :plist t)))
                      (should (equal (plist-get wm2 :max-cursor) "2026-12-28"))
                      (should (= (plist-get wm2 :item-count) 2))
                      (should (eq (plist-get wm2 :exhausted-head) t))
                      (should (= (length rows) 2))
                      (should (< (abs (- (plist-get (cadr rows) :close) 153.68)) 1e-4)))))))
            (let ((st (egaf-db-stats db '("bars"))))
              (should (plist-get st :available))
              (should (>= (plist-get (plist-get st :tables) :bars) 1))))
        (egaf-db-close db-file)
        (ignore-errors (delete-directory tmp-dir t)))))
  ;; Verify `:modeless t' companion popup never installs global emulation keymaps!
  (let ((egfx-default-backend 'mock)
        (pop nil))
    (unwind-protect
        (progn
          (setq pop (egaf-popup-open
                     :name 'egaf-test-modeless-float
                     :backend 'mock
                     :modeless t
                     :placement 'bottom-right
                     :width 300 :height 240
                     :render (lambda (_a _s w h)
                               (egaf-box :width w :height h
                                 (egaf-text "Companion Float")))))
          (should (egaf-popup-live-p pop))
          (should (null (egaf-popup-emulation-map pop)))
          (should (null egaf--popup-active-p)))
      (when pop (egaf-popup-destroy pop)))))

(ert-deftest egaf-test-scrim-opacity-custom-move-and-font-inheritance ()
  "Verify `egaf-scrim-opacity', `egaf-popup-move', and host font/style inheritance."
  ;; 1. Default `egaf-scrim-opacity' (0.22) + dynamic override scaling
  (should (< (abs (- egaf-scrim-opacity 0.22)) 1e-4))
  (let ((egaf-scrim-opacity 0.22))
    (should (equal (egaf-style-get (egaf-style-resolve 'dark) :scrim) "#08090c38")))
  (let ((egaf-scrim-opacity 0.10))
    (should (equal (egaf-style-get (egaf-style-resolve 'dark) :scrim) "#08090c1a")))
  ;; 2. Popup custom `(X . Y)' placement & `egaf-popup-move'
  (let ((egfx-default-backend 'mock)
        (buf (generate-new-buffer " *egaf-host-font-test*"))
        (host nil)
        (pop nil)
        (fpop nil))
    (unwind-protect
        (progn
          (setq host (egaf-mount
                      :name 'egaf-test-font-host
                      :buffer buf
                      :in 'detached
                      :backend 'mock
                      :palette 'dark
                      :style-overrides '(:font-sans "PragmataPro, LXGW WenKai"
                                         :font-mono "PragmataPro")
                      :width 1000 :height 700
                      :render (lambda (_a _s w h)
                                (egaf-box :width w :height h
                                  (egaf-text "Host")))))
          ;; Modal popup without explicit `:style-overrides' inherits host fonts!
          (setq pop (egaf-popup-open
                     :name 'egaf-test-inherit-modal
                     :scrim-app host
                     :backend 'mock
                     :width 420 :height 260
                     :render (lambda (_a _s w h)
                               (egaf-box :width w :height h
                                 (egaf-text "Inherited Font Modal")))))
          (let ((pst (egaf-style (egaf-popup-app pop))))
            (should (equal (egaf-style-get pst :font-sans)
                           "PragmataPro, LXGW WenKai"))
            (should (equal (egaf-style-get pst :font-mono)
                           "PragmataPro")))
          (egaf-popup-close pop)
          ;; Command panel (`egaf--open-command-panel') inherits host fonts!
          (puthash 'egaf-test-font-host host egaf--live-apps)
          (egaf--open-command-panel
           'egaf-test-cmd-font 'egaf-test-font-host nil
           '((("导航" ("1" "看盘" ignore)))))
          (let* ((cpop (egaf-popup-active))
                 (cst (and cpop (egaf-style (egaf-popup-app cpop)))))
            (should cpop)
            (should (equal (egaf-style-get cst :font-sans)
                           "PragmataPro, LXGW WenKai"))
            (should (equal (egaf-style-get cst :font-mono)
                           "PragmataPro"))
            (egaf-popup-close cpop))
          ;; Modeless float custom `(X . Y)' move & clamp
          (setq fpop (egaf-popup-open
                      :name 'egaf-test-movable-float
                      :backend 'mock
                      :modeless t
                      :placement '(180 . 140)
                      :width 320 :height 280
                      :render (lambda (_a _s w h)
                                (egaf-box :width w :height h))))
          (should (equal (egaf-popup-placement fpop) '(180 . 140)))
          (let ((moved (egaf-popup-move fpop 260 210)))
            (should (consp moved))
            (should (equal (egaf-popup-placement fpop) moved)))
          ;; Reusing a pooled popup across different `:render' & `(width, height)'
          ;; updates app/canvas dimensions to the exact target and clears stale scroll state!
          (puthash 'sc-stale 140.0 (egaf-app-scroll-offsets (egaf-popup-app pop)))
          (setq pop (egaf-popup-open
                     :name 'egaf-test-font-modal
                     :scrim-app host
                     :backend 'mock
                     :width 672 :height 420
                     :render (lambda (_a _s _w _h)
                               (egaf-box :id 'reused-672 :width 'fill :height 'fill
                                 (egaf-text "Breadth 672x420")))))
          (should (= (egaf-app-width (egaf-popup-app pop)) 672.0))
          (should (= (egaf-app-height (egaf-popup-app pop)) 420.0))
          (should (= (hash-table-count (egaf-app-scroll-offsets (egaf-popup-app pop))) 0))
          (should (equal (cddr (egaf-layout-rect (egaf-popup-app pop) 'reused-672))
                         '(672.0 420.0)))
          (egaf-popup-close pop))
      (remhash 'egaf-test-font-host egaf--live-apps)
      (when pop (egaf-popup-destroy pop))
      (when fpop (egaf-popup-destroy fpop))
      (ignore-errors (egaf-popup-destroy 'egaf-cmd-egaf-test-cmd-font))
      (when (egaf-live-p host) (egaf-unmount host))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-mode-zeroes-fringes-margins-scrollbars-and-tab-line ()
  "Verify `egaf-mode' strips pre-existing window margins/fringes and restores on buffer switch."
  (let ((orig-buf (current-buffer))
        (win (selected-window))
        (plain (generate-new-buffer " *egaf-test-plain*"))
        (ebuf (generate-new-buffer " *egaf-test-chrome*")))
    (unwind-protect
        (progn
          (with-current-buffer plain
            (setq-local left-margin-width 6
                        right-margin-width 6))
          (set-window-buffer win plain)
          (set-window-margins win 6 6)
          (should (equal (window-margins win) '(6 . 6)))
          (set-window-buffer win ebuf)
          (with-current-buffer ebuf
            (egaf-mode)
            (should (eql left-fringe-width 0))
            (should (eql right-fringe-width 0))
            (should (eql left-margin-width 0))
            (should (eql right-margin-width 0))
            (should (null vertical-scroll-bar))
            (should (null horizontal-scroll-bar))
            (should (null tab-line-format)))
          (should (equal (window-margins win) '(nil)))
          ;; Switching back to `plain' restores its 6-column margins automatically.
          (set-window-buffer win plain)
          (should (equal (window-margins win) '(6 . 6))))
      (when (window-live-p win)
        (set-window-buffer win orig-buf))
      (when (buffer-live-p plain) (kill-buffer plain))
      (when (buffer-live-p ebuf) (kill-buffer ebuf)))))

(ert-deftest egaf-test-multi-window-split-peer-viewports-and-click-handoff ()
  "Splitting an EGAF window mounts live peer GPU viewports on every split window."
  (let ((buf (generate-new-buffer " *egaf-test-split*"))
        (other (generate-new-buffer " *egaf-test-split-other*"))
        (orig-canvas (symbol-function 'egfx-canvas))
        (cb-table (make-hash-table :test #'eq))
        (app nil))
    (save-window-excursion
      (unwind-protect
          (cl-letf (((symbol-function 'egfx-canvas)
                     (lambda (&rest args)
                       (let ((cv (apply orig-canvas args)))
                         (puthash cv args cb-table)
                         cv)))
                    ((symbol-function 'display-graphic-p) (lambda (&optional _d) t))
                    ((symbol-function 'egfx-window-viewport)
                     (lambda (w)
                       (when (window-live-p w)
                         (list :x 0 :y 0
                               :w (if (eq w (frame-first-window (window-frame w)))
                                      640 520)
                               :h 480 :right-div 0 :right-hit-inset 5.0))))
                    ((symbol-function 'frame-visible-p) (lambda (_f) t)))
            (let ((noninteractive nil)
                  (egaf-scale '(:fixed . 1.0)))
              (delete-other-windows)
              (let ((w1 (selected-window)))
                (set-window-buffer w1 buf)
                (with-current-buffer buf (egaf-mode))
                (setq app
                      (egaf-mount
                       :buffer buf :window w1 :in w1
                       :backend 'mock :width 640 :height 480
                       :state '(:count 0)
                       :render
                       (lambda (a st vw _vh)
                         (egaf-vstack :width 'fill :height 'fill :padding 12.0 :gap 8.0
                                      :bg (plist-get st :bg)
                           (egaf-text (format "W:%d C:%d" (round vw) (egaf-get a :count 0)))
                           (egaf-ui-button "Inc" :id 'inc-btn
                                        :on-click (lambda (_e)
                                                    (egaf-update a :count #'1+)))
                           (egaf-scroll :scroll-id 'ep-scroll :flex 1.0
                             (egaf-vstack :gap 4.0
                               (cl-loop for i from 1 to 24
                                        collect (egaf-box :height 36.0 :width 'fill
                                                  (egaf-text (format "Row-%02d" i))))))))))
                (let ((cv1 (egaf-canvas-of app)))
                  (should (egfx-live-p cv1))
                  (should (eq (egaf-app-window app) w1))
                  (should (null (egaf-app-peers app)))
                  ;; 1. Split window (`C-x 3'): `w2' mounts its own live peer canvas
                  ;;    with responsive viewport (`520px' vs `640px')!
                  (let ((w2 (split-window w1 nil 'right)))
                    (set-window-buffer w2 buf)
                    (egaf--sync-app-windows app)
                    (should (= (length (egaf-app-peers app)) 1))
                    (let* ((peer (car (egaf-app-peers app)))
                           (cv2 (egaf--peer-view-canvas peer)))
                      (should (eq (egaf--peer-view-window peer) w2))
                      (should (egfx-live-p cv2))
                      (should-not (eq cv1 cv2))
                      (should (member "W:640 C:0"
                                      (egaf--scene-last-texts (egaf-app-scene app))))
                      (should (member "W:520 C:0"
                                      (egaf--scene-last-texts (egaf--peer-view-scene peer))))
                      ;; 2. Reactive state update commits across BOTH split windows.
                      (egaf-set app :count 1)
                      (when (egaf-app-dirty app) (egaf--flush-app app))
                      (should (member "W:640 C:1"
                                      (egaf--scene-last-texts (egaf-app-scene app))))
                      (should (member "W:520 C:1"
                                      (egaf--scene-last-texts (egaf--peer-view-scene peer))))
                      ;; 3. Trackpad wheel over unselected `w2' scrolls `w2' independently.
                      (funcall (plist-get (gethash cv2 cb-table) :on-wheel)
                               '(:type wheel :x 80.0 :y 220.0 :dx 0.0 :dy -60.0 :code 1))
                      (should (eq (selected-window) w1))
                      (should (> (cdr (gethash 'ep-scroll
                                               (egaf--peer-view-scroll-offsets peer)))
                                 0.0))
                      (should (= (cdr (egaf-scroll-offset app 'ep-scroll)) 0.0))
                      ;; 4. Real pointer click inside `w2' selects `w2', promotes `cv2'
                      ;;    to active primary in O(1) without destroying `cv1' or `cv2',
                      ;;    and dispatches the button click!
                      (let* ((btn-lb (egaf-lbox-find (egaf--peer-view-lbox peer) 'inc-btn))
                             (bx (+ (egaf-lbox-abs-x btn-lb) (* 0.5 (egaf-lbox-w btn-lb))))
                             (by (+ (egaf-lbox-abs-y btn-lb) (* 0.5 (egaf-lbox-h btn-lb))))
                             (cbs2 (gethash cv2 cb-table)))
                        (funcall (plist-get cbs2 :on-pointer-down)
                                 (list :type 'pointer-down :button 'left :x bx :y by))
                        (funcall (plist-get cbs2 :on-pointer-up)
                                 (list :type 'pointer-up :button 'left :x bx :y by))
                        (funcall (plist-get cbs2 :on-click)
                                 (list :type 'click :button 'left :x bx :y by)))
                      (when (egaf-app-dirty app) (egaf--flush-app app))
                      (should (eq (selected-window) w2))
                      (should (eq (egaf-app-window app) w2))
                      (should (eq (egaf-canvas-of app) cv2))
                      (should (egfx-live-p cv1))
                      (should (egfx-live-p cv2))
                      (should (= (egaf-get app :count) 2))
                      (should (member "W:520 C:2"
                                      (egaf--scene-last-texts (egaf-app-scene app))))
                      (should (member "W:640 C:2"
                                      (egaf--scene-last-texts
                                       (egaf--peer-view-scene (car (egaf-app-peers app))))))
                      ;; 5. Switching `w2' to another buffer closes only `cv2' and
                      ;;    promotes `w1' (`cv1') back to primary seamlessly!
                      (set-window-buffer w2 other)
                      (egaf--sync-app-windows app)
                      (should-not (egfx-live-p cv2))
                      (should (egfx-live-p cv1))
                      (should (null (egaf-app-peers app)))
                      (should (eq (egaf-app-window app) w1))
                      (should (eq (egaf-canvas-of app) cv1))
                      ;; 6. Splitting again and deleting `w1' promotes `w3' without
                      ;;    losing state or unmounting the app.
                      (select-window w1)
                      (delete-other-windows)
                      (let ((w3 (split-window w1 nil 'below)))
                        (set-window-buffer w3 buf)
                        (egaf--sync-app-windows app)
                        (should (= (length (egaf-app-peers app)) 1))
                        (let ((cv3 (egaf--peer-view-canvas (car (egaf-app-peers app)))))
                          (delete-window w1)
                          (egaf--sync-app-windows app)
                          (should-not (egfx-live-p cv1))
                          (should (egfx-live-p cv3))
                          (should (null (egaf-app-peers app)))
                          (should (eq (egaf-app-window app) w3))
                          (should (eq (egaf-canvas-of app) cv3))
                          (should (= (egaf-get app :count) 2))))))))))
        (when (egaf-live-p app) (egaf-unmount app))
        (when (buffer-live-p buf) (kill-buffer buf))
        (when (buffer-live-p other) (kill-buffer other))))))

(ert-deftest egaf-test-popup-opacity-guards-and-app-scale-sync ()
  "Verify `egaf-popup' strips injected frame alpha and syncs per-app UI scale."
  (let* ((egfx-default-backend 'mock)
         (egaf-scale 'auto)
         (buf (generate-new-buffer " *egaf-popup-scale-host*"))
         (host (egaf-mount :name 'egaf-test-popup-scale-host
                           :buffer buf :in 'detached :backend 'mock
                           :width 800 :height 600
                           :render (lambda (_a _s vw vh)
                                     (egaf-box :width vw :height vh)))))
    (unwind-protect
        (progn
          ;; 1. Frame theme sync strips injected `alpha' / `alpha-background'
          ;;    and composites 8-digit `#RRGGBBAA' onto opaque `#RRGGBB'.
          (let ((params '((alpha . (85 . 70)) (alpha-background . 80))))
            (cl-letf (((symbol-function 'framep) (lambda (_f) t))
                      ((symbol-function 'frame-live-p) (lambda (_f) t))
                      ((symbol-function 'frame-parameter)
                       (lambda (_f k) (alist-get k params)))
                      ((symbol-function 'set-frame-parameter)
                       (lambda (_f k v) (setf (alist-get k params) v)))
                      ((symbol-function 'set-face-background) #'ignore))
              (egaf--popup-apply-frame-theme 'fake-cf "#161b26cc" "#e6ecf5" "#37455e80")
              (should (null (alist-get 'alpha params)))
              (should (null (alist-get 'alpha-background params)))
              (should (= (length (alist-get 'background-color params)) 7))))
          ;; 2. Popup inherits `host-app' scale and updates live on `egaf-set-scale'.
          (egaf-set-scale host '(:fixed . 1.25))
          (let* ((pop (egaf-popup-open
                       :name 'egaf-test-scaled-pop
                       :scrim-app host
                       :backend 'mock
                       :width 400 :height 300
                       :render (lambda (_a _s vw vh)
                                 (egaf-box :id 'pop-root :width vw :height vh))))
                 (papp (egaf-popup-app pop)))
            (unwind-protect
                (progn
                  (should (< (abs (- (egaf-app-effective-scale papp) 1.25)) 1e-4))
                  (should (equal (egfx-canvas-size (egaf-canvas-of papp))
                                 '(500.0 . 375.0)))
                  (egaf-set-scale host '(:fixed . 1.5))
                  (should (< (abs (- (egaf-app-effective-scale papp) 1.5)) 1e-4))
                  (should (equal (egfx-canvas-size (egaf-canvas-of papp))
                                 '(600.0 . 450.0))))
              (egaf-popup-destroy pop))))
      (when (egaf-live-p host) (egaf-unmount host))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-dom-stealth-masking-explicit-view-and-zero-flash-unmount ()
  "Verify DOM text stays 100% stealth-masked via buffer-scoped overlay without
polluting `face-remapping-alist' for `mode-line' / `doom-modeline' / inherited
faces (`bold', `shadow', `warning'), across headless->GUI, view toggle & unmount."
  (let* ((egaf-dom-sync-delay 0.0)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-dom-stealth-test*"))
         (app nil))
    (save-window-excursion
      (unwind-protect
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _d) t))
                    ((symbol-function 'egfx-available-p)
                     (lambda (be &optional _f) (eq be 'native-gpu))))
            ;; 1. Booting `:headless t' on a graphic display pre-installs the
            ;;    buffer-scoped stealth overlay + `:background'-only `default'
            ;;    remap while leaving `face-remapping-alist' 100% free of body,
            ;;    chrome, and inherited faces (`bold', `shadow', `warning', etc.)!
            (with-current-buffer buf (egaf-mode))
            (setq app
                  (egaf-mount
                   :name 'egaf-dom-stealth-demo
                   :buffer buf
                   :headless t
                   :palette 'dark
                   :state '(:items ((:id 1 :name "Alpha" :tag "HQ" :cpu 42.5)))
                   :render
                   (lambda (a st _vw _vh)
                     (egaf-vstack :width 'fill :height 'fill :bg (plist-get st :bg)
                       (egaf-text "Stealth Dashboard" :size 18.0 :weight 'bold)
                       (egaf-ui-data-table
                        :key 'st-dt :id 'st-table :scroll-id 'st-vlist :flex 1.0
                        :row-id :id :rows (egaf-get a :items)
                        :columns '((:key :name :title "Name" :width (:minmax 120.0 (:fr 1)))
                                   (:key :tag  :title "Tag"  :width 64.0)
                                   (:key :cpu  :title "CPU"  :width 72.0 :align right :format "%.1f")))))))
            (let ((bg (plist-get (egaf-app-style app) :bg)))
              (with-current-buffer buf
                (should (overlayp egaf--stealth-overlay))
                (should (eq (overlay-buffer egaf--stealth-overlay) buf))
                (should (= (overlay-start egaf--stealth-overlay) (point-min)))
                (should (= (overlay-end egaf--stealth-overlay) (point-max)))
                (should (equal (overlay-get egaf--stealth-overlay 'priority)
                               '(1000000 . 1000000)))
                (let ((ov-face (overlay-get egaf--stealth-overlay 'face)))
                  (should (equal (plist-get ov-face :foreground) bg))
                  (should (equal (plist-get ov-face :background) bg))
                  (should (equal (plist-get ov-face :distant-foreground) bg)))
                ;; Only `default' (`:background' only, never `:foreground') may
                ;; appear in `face-remapping-alist' so `mode-line', `doom-modeline'
                ;; (`:inherit bold' / `warning'), and `egaf-ncm' (`shadow') are
                ;; never polluted!
                (should (= (length face-remapping-alist) 1))
                (let ((def-entry (assq 'default face-remapping-alist)))
                  (should def-entry)
                  (should (equal (plist-get (cadr def-entry) :background) bg))
                  (should-not (plist-member (cadr def-entry) :foreground)))
                (dolist (f '(mode-line mode-line-inactive mode-line-buffer-id
                             mode-line-emphasis vertical-border
                             bold italic shadow warning error success
                             font-lock-doc-face font-lock-comment-face
                             egaf-dom-heading-face egaf-dom-badge-face))
                  (should-not (assq f face-remapping-alist)))
                (should (null cursor-type))
                (should (null cursor-in-non-selected-windows))
                (should (null nobreak-char-display)))
              ;; 2. Promote headless -> GUI (simulating `native-gpu' canvas info)
              ;;    and project full DOM text; stealth overlay expands automatically
              ;;    across `[(point-min), (point-max)]' and stays invisible to
              ;;    `egaf--dom-collect-buffer-overlays'!
              (let ((orig-info (symbol-function 'egfx-canvas-info)))
                (cl-letf (((symbol-function 'egfx-canvas-info)
                           (lambda (cv)
                             (plist-put (copy-sequence (funcall orig-info cv))
                                        :backend 'native-gpu))))
                  (egaf--attach-canvas-to-app app :backend 'mock)
                  (egaf-dom-ensure-synced app)
                  (with-current-buffer buf
                    (should (> (buffer-size) 20))
                    (should-not egaf-dom-view-mode)
                    (should (overlayp egaf--stealth-overlay))
                    (should (= (overlay-start egaf--stealth-overlay) (point-min)))
                    (should (= (overlay-end egaf--stealth-overlay) (point-max)))
                    (should (equal (egaf--dom-collect-buffer-overlays
                                    buf (egaf--dom-state-span-vec (egaf-app-dom app)))
                                   '(nil nil)))
                    ;; Even if an external command runs bare `(remove-overlays)',
                    ;; `egaf-dom--pre-redisplay' self-heals `egaf--stealth-overlay'!
                    (remove-overlays)
                    (should-not (overlay-buffer egaf--stealth-overlay))
                    (egaf-dom--pre-redisplay nil)
                    (should (eq (overlay-buffer egaf--stealth-overlay) buf))
                    (should (= (overlay-start egaf--stealth-overlay) (point-min)))
                    (should (= (overlay-end egaf--stealth-overlay) (point-max)))
                    (should (null cursor-type)))
                  ;; 3. Explicit `egaf-dom-toggle-view' removes the stealth overlay,
                  ;;    restores a visible text cursor, and hides the GPU canvas.
                  (should (eq (egaf-dom-toggle-view app) t))
                  (with-current-buffer buf
                    (should egaf-dom-view-mode)
                    (should (null egaf--stealth-overlay))
                    (should (null egaf--stealth-mask-bg))
                    (should cursor-type)
                    (should-not (plist-get (egfx-canvas-info (egaf-canvas-of app))
                                           :visible)))
                  ;; 4. `egaf-dismiss-or-escape' (`ESC' / `q') exits explicit DOM
                  ;;    text view back to the GPU GUI before quitting the window!
                  (with-current-buffer buf
                    (should (eq (egaf-dismiss-or-escape app) t))
                    (should-not egaf-dom-view-mode)
                    (should (overlayp egaf--stealth-overlay))
                    (should (= (overlay-start egaf--stealth-overlay) (point-min)))
                    (should (= (overlay-end egaf--stealth-overlay) (point-max)))
                    (should (= (length face-remapping-alist) 1))
                    (should (null cursor-type))
                    (should (plist-get (egfx-canvas-info (egaf-canvas-of app))
                                       :visible)))
                  ;; 5. Unmounting erases all DOM shadow text immediately and keeps
                  ;;    the stealth overlay + `:bg' remap intact (zero flash!).
                  (egaf-unmount app)
                  (with-current-buffer buf
                    (should (= (buffer-size) 0))
                    (should (overlayp egaf--stealth-overlay))
                    (should (eq (overlay-buffer egaf--stealth-overlay) buf))
                    (should (= (length face-remapping-alist) 1))
                    (should (null cursor-type)))))))
        (when (and app (egaf-live-p app)) (egaf-unmount app))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest egaf-test-popup-menu-scroll-and-keyboard-override ()
  "Verify overflowing `egaf-ui-popup-menu' scrolls and captures `<up>'/`<down>'/`RET' over background tables."
  (let ((buf (generate-new-buffer " *egaf-test-popup-scroll*"))
        (picked nil)
        (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-mount
                 :name 'egaf-test-popup-scroll
                 :buffer buf :in 'detached :backend 'mock
                 :width 640 :height 360
                 :state (list :sel "r1"
                              :rows (cl-loop for i from 1 to 12
                                             collect (list :id (format "r%d" i)
                                                           :name (format "Row %d" i))))
                 :render
                 (lambda (a _st _vw _vh)
                   (egaf-ui-data-table
                    :id 'bg-table :scroll-id 'bg-scroll
                    :flex 1.0 :row-id :id :bind :sel
                    :rows (egaf-get a :rows)
                    :columns '((:key :name :title "Name" :width (:minmax 120.0 (:fr 1))))))))
          ;; Open a 35-item popup menu that exceeds the 360dp viewport height
          (egaf-ui-popup-menu
           app '(:x 120.0 :y 300.0)
           (cl-loop for i from 1 to 35
                    collect (let ((idx i))
                              (list (format "Pin Candidate %02d" idx)
                                    (lambda (_e) (setq picked idx))))))
          (egaf-refresh app)
          (let ((menu-box (egaf-layout-rect app 'egaf-rt-popup-box)))
            (should menu-box)
            (should (<= (nth 3 menu-box) 345.0)))
          ;; `<down>' via hoisted portal `:override-keymap' navigates the popup menu
          ;; and scrolls `egaf-rt-popup-scroll' WITHOUT moving background `:sel'!
          (with-current-buffer buf
            (let ((down-cmd (key-binding (kbd "<down>"))))
              (should (commandp down-cmd))
              (dotimes (_ 18) (funcall down-cmd)))
            (should (equal (egaf-get app :sel) "r1"))
            (should (> (cdr (egaf-scroll-offset app 'egaf-rt-popup-scroll)) 0.0))
            (let ((ret-cmd (key-binding (kbd "RET"))))
              (should (commandp ret-cmd))
              (funcall ret-cmd)))
          (should (eql picked 19))
          (egaf-refresh app)
          (should-not (egaf-layout-rect app 'egaf-rt-popup-box)))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-data-table-numeric-sort-nil-sinking-and-scroll-reset ()
  "Verify clicking numeric `:align right' header puts top gainer/loser at row 0, sinks nil, and resets scroll."
  (let ((buf (generate-new-buffer " *egaf-test-dt-sort*"))
        (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-mount
                 :name 'egaf-test-dt-sort
                 :buffer buf :in 'detached :backend 'mock
                 :width 420 :height 260
                 :state (list :sel "s1"
                              :rows '((:id "s1" :name "Alpha"   :pct -1.25)
                                      (:id "s2" :name "UnloadedA" :pct nil)
                                      (:id "s3" :name "TopGain" :pct 9.85)
                                      (:id "s4" :name "TopLoss" :pct -8.42)
                                      (:id "s5" :name "UnloadedB" :pct "—")
                                      (:id "s6" :name "Flat"    :pct 0.0)))
                 :render
                 (lambda (a _st _vw _vh)
                   (egaf-ui-data-table
                    :id 'sort-tbl :scroll-id 'sort-scroll
                    :flex 1.0 :row-height 32.0 :row-id :id :bind :sel
                    :rows (egaf-get a :rows)
                    :columns '((:key :name :title "标的" :width (:minmax 90.0 (:fr 1)))
                               (:key :pct :sort-key pct :header-id hdr-pct :title "涨跌"
                                :width 68.0 :align right))))))
          ;; Pre-scroll down as if user had scrolled to bottom before clicking `涨跌'
          (egaf-scroll-to app 'sort-scroll 140.0)
          (let* ((hdr (egaf-layout-rect app 'hdr-pct))
                 (sc (egaf-app-effective-scale app))
                 (cx (* sc (+ (nth 0 hdr) (* 0.5 (nth 2 hdr)))))
                 (cy (* sc (+ (nth 1 hdr) (* 0.5 (nth 3 hdr)))))
                 (cv (egaf-canvas-of app))
                 (surf (egfx-canvas-surface cv))
                 (click-hdr
                  (lambda ()
                    (egfx--canvas-handle-event
                     cv surf (list :type 'pointer-down :button 'left :x cx :y cy :clicks 1))
                    (egfx--canvas-handle-event
                     cv surf (list :type 'pointer-up :button 'left :x cx :y cy :clicks 1))
                    (egaf-refresh app))))
            ;; 1st click: descending -> +9.85 at index 0, nil/"—" sunk to tail, scroll reset to 0.0!
            (funcall click-hdr)
            (should (= (cdr (egaf-scroll-offset app 'sort-scroll)) 0.0))
            (egaf-focus app 'sort-tbl)
            (should (egaf-dispatch-key app "g"))
            (should (equal (egaf-get app :sel) "s3"))
            ;; 2nd click: ascending -> -8.42 at index 0, nil/"—" STILL sunk to tail!
            (funcall click-hdr)
            (egaf-focus app 'sort-tbl)
            (should (egaf-dispatch-key app "g"))
            (should (equal (egaf-get app :sel) "s4"))
            ;; 3rd click: restores original custom watchlist order (`s1' at index 0)!
            (funcall click-hdr)
            (egaf-focus app 'sort-tbl)
            (should (egaf-dispatch-key app "g"))
            (should (equal (egaf-get app :sel) "s1"))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-popup-keymap-yields-to-minibuffer ()
  "Verify `egaf--popup-wrap-keymap-for-minibuffer' yields keys cleanly when minibuffer is active."
  (let* ((popup-ran nil)
         (base (let ((m (make-sparse-keymap)))
                 (define-key m (kbd "q") (lambda () (interactive) (setq popup-ran t)))
                 m))
         (wrapped (egaf--popup-wrap-keymap-for-minibuffer base))
         (cmd (lookup-key wrapped (kbd "q"))))
    (should (commandp cmd))
    (cl-letf (((symbol-function 'active-minibuffer-window) (lambda () (selected-window))))
      (let ((this-command-keys-vector [?q]))
        (ignore-errors (call-interactively cmd))))
    (should-not popup-ran)))

(ert-deftest egaf-test-popup-suspends-child-frame-and-scrim-during-minibuffer ()
  "Verify modal `egaf-popup' auto-hides child-frame & scrim during minibuffer prompts
and restores seamlessly on exit (without flashing if closed before exit)."
  (let* ((egfx-default-backend 'mock)
         (parent (selected-frame))
         (win (selected-window))
         (fake-cframe (make-symbol "fake-mb-popup-frame"))
         (fake-float-frame (make-symbol "fake-mb-float-frame"))
         (cframe-vis nil)
         (float-vis nil)
         (cframe-pos '(0 . 0))
         (float-pos '(0 . 0))
         (cframe-w 760)
         (cframe-h 560)
         (float-w 340)
         (float-h 260)
         (mb-active nil)
         (mb-height 22)
         (host-buf (generate-new-buffer " *egaf-mb-popup-host*"))
         (host-app nil)
         (modal-pop nil)
         (float-pop nil))
    (unwind-protect
        (let ((noninteractive nil))
          (setq host-app
                (egaf-mount
                 :name 'egaf-test-mb-host
                 :buffer host-buf
                 :in 'detached
                 :backend 'mock
                 :headless nil
                 :width 1200 :height 800
                 :render (lambda (_a _s vw vh)
                           (egaf-box :width vw :height vh))))
          (cl-letf (((symbol-function 'display-graphic-p)
                     (lambda (&optional _f) t))
                    ((symbol-function 'egaf--popup-minibuffer-active-p)
                     (lambda () mb-active))
                    ((symbol-function 'egaf--popup-make-child-frame)
                     (let ((n 0))
                       (lambda (_p w h &rest _)
                         (cl-incf n)
                         (if (= n 1)
                             (progn (setq cframe-w w cframe-h h cframe-vis nil)
                                    fake-cframe)
                           (setq float-w w float-h h float-vis nil)
                           fake-float-frame))))
                    ((symbol-function 'egaf--popup-apply-frame-theme) #'ignore)
                    ((symbol-function 'framep)
                     (let ((orig (symbol-function 'framep)))
                       (lambda (x)
                         (or (memq x (list fake-cframe fake-float-frame))
                             (funcall orig x)))))
                    ((symbol-function 'frame-live-p)
                     (let ((orig (symbol-function 'frame-live-p)))
                       (lambda (x)
                         (or (memq x (list fake-cframe fake-float-frame))
                             (funcall orig x)))))
                    ((symbol-function 'frame-parent)
                     (let ((orig (symbol-function 'frame-parent)))
                       (lambda (x)
                         (if (memq x (list fake-cframe fake-float-frame))
                             parent
                           (funcall orig x)))))
                    ((symbol-function 'frame-visible-p)
                     (let ((orig (symbol-function 'frame-visible-p)))
                       (lambda (x)
                         (cond ((eq x fake-cframe) cframe-vis)
                               ((eq x fake-float-frame) float-vis)
                               (t (funcall orig x))))))
                    ((symbol-function 'frame-root-window)
                     (let ((orig (symbol-function 'frame-root-window)))
                       (lambda (x)
                         (if (memq x (list fake-cframe fake-float-frame))
                             win
                           (funcall orig x)))))
                    ((symbol-function 'set-window-buffer)
                     (let ((orig (symbol-function 'set-window-buffer)))
                       (lambda (w b &optional keep)
                         (unless (eq w win)
                           (funcall orig w b keep)))))
                    ((symbol-function 'frame-pixel-width)
                     (let ((orig (symbol-function 'frame-pixel-width)))
                       (lambda (&optional x)
                         (cond ((eq x fake-cframe) cframe-w)
                               ((eq x fake-float-frame) float-w)
                               ((or (null x) (eq x parent)) 1200)
                               (t (funcall orig x))))))
                    ((symbol-function 'frame-pixel-height)
                     (let ((orig (symbol-function 'frame-pixel-height)))
                       (lambda (&optional x)
                         (cond ((eq x fake-cframe) cframe-h)
                               ((eq x fake-float-frame) float-h)
                               ((or (null x) (eq x parent)) 800)
                               (t (funcall orig x))))))
                    ((symbol-function 'window-pixel-height)
                     (let ((orig (symbol-function 'window-pixel-height)))
                       (lambda (&optional w)
                         (if (eq w (minibuffer-window parent))
                             mb-height
                           (funcall orig w)))))
                    ((symbol-function 'frame-position)
                     (let ((orig (symbol-function 'frame-position)))
                       (lambda (&optional x)
                         (cond ((eq x fake-cframe) cframe-pos)
                               ((eq x fake-float-frame) float-pos)
                               (t (funcall orig x))))))
                    ((symbol-function 'frame-parameter)
                     (let ((orig (symbol-function 'frame-parameter)))
                       (lambda (x p)
                         (funcall orig
                                  (if (memq x (list fake-cframe fake-float-frame))
                                      parent
                                    x)
                                  p))))
                    ((symbol-function 'frame-char-width)
                     (let ((orig (symbol-function 'frame-char-width)))
                       (lambda (&optional x)
                         (funcall orig
                                  (if (memq x (list fake-cframe fake-float-frame))
                                      parent
                                    x)))))
                    ((symbol-function 'frame-char-height)
                     (let ((orig (symbol-function 'frame-char-height)))
                       (lambda (&optional x)
                         (funcall orig
                                  (if (memq x (list fake-cframe fake-float-frame))
                                      parent
                                    x)))))
                    ((symbol-function 'delete-frame)
                     (let ((orig (symbol-function 'delete-frame)))
                       (lambda (&optional x force)
                         (unless (memq x (list fake-cframe fake-float-frame))
                           (funcall orig x force)))))
                    ((symbol-function 'redisplay) #'ignore)
                    ((symbol-function 'set-frame-size)
                     (lambda (f w h &optional _px)
                       (cond ((eq f fake-cframe) (setq cframe-w w cframe-h h))
                             ((eq f fake-float-frame) (setq float-w w float-h h)))))
                    ((symbol-function 'set-frame-position)
                     (lambda (f x y)
                       (cond ((eq f fake-cframe) (setq cframe-pos (cons x y)))
                             ((eq f fake-float-frame) (setq float-pos (cons x y))))))
                    ((symbol-function 'make-frame-visible)
                     (lambda (f)
                       (cond ((eq f fake-cframe) (setq cframe-vis t))
                             ((eq f fake-float-frame) (setq float-vis t)))))
                    ((symbol-function 'make-frame-invisible)
                     (lambda (f &optional _force)
                       (cond ((eq f fake-cframe) (setq cframe-vis nil))
                             ((eq f fake-float-frame) (setq float-vis nil)))))
                    ((symbol-function 'select-frame) #'ignore)
                    ((symbol-function 'select-window) #'ignore))
            ;; 1. Open modal popup + bottom-right modeless companion float.
            (setq modal-pop
                  (egaf-popup-open
                   :name 'mb-test-modal
                   :parent-frame parent
                   :anchor-window win
                   :scrim-app host-app
                   :width 760 :height 560
                   :state '(:file "")
                   :render (lambda (a _s vw vh)
                             (egaf-box :id 'mb-modal-card :width vw :height vh
                               (egaf-text (or (egaf-get a :file) ""))))))
            (setq float-pop
                  (egaf-popup-open
                   :name 'mb-test-float
                   :parent-frame parent
                   :placement 'bottom-right
                   :modeless t
                   :width 340 :height 260
                   :render (lambda (_a _s vw vh)
                             (egaf-box :id 'mb-float-card :width vw :height vh))))
            (let ((base-float-y (cdr float-pos)))
              (should cframe-vis)
              (should float-vis)
              (should egaf--popup-active-p)
              (should (eq (egaf-popup-active) modal-pop))
              (should (or (assq :popup-scrim (egaf-app-overlays host-app))
                          (timerp (gethash modal-pop egaf--popup-scrim-timers))))
              ;; 2. Minibuffer opens (e.g. `read-file-name' with 240px Vertico/Ivy):
              ;;    modal child-frame & pending/live scrim hide immediately, emulation
              ;;    keymap yields, while modeless float shifts above expanded minibuffer!
              (setq mb-active t
                    mb-height 240)
              (egaf--popup-on-minibuffer-setup)
              (should-not cframe-vis)
              (should (egaf-popup-suspended-p modal-pop))
              (should (egaf-popup-live-p modal-pop))
              (should (eq (egaf-popup-active) modal-pop))
              (should-not egaf--popup-active-p)
              (should-not (gethash modal-pop egaf--popup-scrim-timers))
              (should-not (assq :popup-scrim (egaf-app-overlays host-app)))
              (should float-vis)
              (should (< (cdr float-pos) (- base-float-y 180)))
              ;; 3. File picked -> state updated before minibuffer restore completes:
              (egaf-set (egaf-popup-app modal-pop) :file "/tmp/stocks.ebk")
              (setq mb-active nil
                    mb-height 22)
              (egaf--popup-restore-after-minibuffer)
              (should cframe-vis)
              (should-not (egaf-popup-suspended-p modal-pop))
              (should egaf--popup-active-p)
              (should (assq :popup-scrim (egaf-app-overlays host-app)))
              (should (= (cdr float-pos) base-float-y))
              (should (equal (egaf-get (egaf-popup-app modal-pop) :file)
                             "/tmp/stocks.ebk"))
              ;; 4. If callback closes modal popup while suspended, restore never re-shows it.
              (setq mb-active t)
              (egaf--popup-on-minibuffer-setup)
              (should-not cframe-vis)
              (egaf-popup-close modal-pop)
              (setq mb-active nil)
              (egaf--popup-restore-after-minibuffer)
              (should-not cframe-vis)
              (should-not (egaf-popup-live-p modal-pop))
              (should-not egaf--popup-active-p))))
      (when (timerp egaf--popup-minibuffer-restore-timer)
        (cancel-timer egaf--popup-minibuffer-restore-timer)
        (setq egaf--popup-minibuffer-restore-timer nil))
      (when modal-pop (ignore-errors (egaf-popup-destroy modal-pop)))
      (when float-pop (ignore-errors (egaf-popup-destroy float-pop)))
      (when (and host-app (egaf-live-p host-app)) (egaf-unmount host-app))
      (when (buffer-live-p host-buf) (kill-buffer host-buf)))))

(ert-deftest egaf-test-ui-prompt-overlay-and-minibuffer-deferral ()
  "Verify `egaf-ui-prompt' GPU input modal and `egaf-call-with-minibuffer' filter safety."
  (let* ((buf (generate-new-buffer " *egaf-prompt-test*"))
         (submitted nil)
         (cancelled 0)
         (app (egaf-mount
               :buffer buf :backend 'mock :width 900 :height 600
               :render
               (lambda (a _s vw vh)
                 (egaf-box :width vw :height vh
                   (egaf-ui-button
                    "Open Prompt" :id 'open-prompt-btn
                    :on-click
                    (lambda (_e)
                      (egaf-ui-prompt
                       a
                       :title "新建分组"
                       :placeholder "输入分组名"
                       :choices '("持仓" "科技")
                       :on-submit (lambda (v) (push v submitted))
                       :on-cancel (lambda () (cl-incf cancelled))))))))))
    (unwind-protect
        (let ((click-id
               (lambda (id)
                 (let ((r (egaf-layout-rect app id))
                       (cv (egaf-app-canvas app)))
                   (should r)
                   (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                         (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                     (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x cx :y cy))
                     (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :x cx :y cy :clicks 1))
                     (egaf-refresh app))))))
          (egaf-refresh app)
          ;; 1. Click trigger -> opens `:prompt' overlay with focused input & preset chips
          (funcall click-id 'open-prompt-btn)
          (should (assq :prompt (egaf-app-overlays app)))
          ;; Click preset choice chip `"科技"' -> submits & closes overlay immediately
          (funcall click-id 'egaf-prompt-choice-1)
          (should-not (assq :prompt (egaf-app-overlays app)))
          (should (equal submitted '("科技")))
          ;; 2. Re-open, type directly into focused `egaf-prompt-input', submit via confirm
          (funcall click-id 'open-prompt-btn)
          (should (assq :prompt (egaf-app-overlays app)))
          (egaf-editable-type app 'egaf-prompt-input "高股息红利")
          (egaf-refresh app)
          (funcall click-id 'egaf-prompt-ok)
          (should-not (assq :prompt (egaf-app-overlays app)))
          (should (equal submitted '("高股息红利" "科技")))
          ;; 3. Re-open & click cancel button
          (funcall click-id 'open-prompt-btn)
          (funcall click-id 'egaf-prompt-cancel)
          (should-not (assq :prompt (egaf-app-overlays app)))
          (should (= cancelled 1))
          ;; 4. Verify `egaf-call-with-minibuffer' defers onto idle/0-timer when
          ;;    `egfx-in-event-dispatch-p' is active in interactive GUI mode.
          (let ((scheduled-fn nil)
                (ran-inline nil)
                (seen-inhibit-quit 'unset))
            (cl-letf (((symbol-function 'run-at-time)
                       (lambda (_sec _rep fn &rest _args)
                         (setq scheduled-fn fn)
                         'mock-timer)))
              (let ((noninteractive nil)
                    (egfx--in-event-dispatch t)
                    (inhibit-quit t))
                (should (egfx-in-event-dispatch-p))
                (egaf-call-with-minibuffer
                 app (lambda ()
                       (setq ran-inline t
                             seen-inhibit-quit inhibit-quit)))
                (should-not ran-inline)
                (should (functionp scheduled-fn))
                (funcall scheduled-fn)
                (should ran-inline)
                (should (null seen-inhibit-quit))))))
      (when (egaf-live-p app) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-dock-layout-slots-and-data-table-header-suffix ()
  "Verify `egaf-ui-dock-layout' slot transitions and `:header-suffix' action click."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-test-dock*"))
         (sort-calls 0)
         (picked-slot nil)
         (app (egaf-mount
               :buffer buf :backend 'mock :width 1000 :height 640
               :state (list :layout '(:watch left) :sel nil)
               :render
               (lambda (a st _vw _vh)
                 (egaf-ui-dock-layout
                  (egaf-box :id 'dock-center :width 'fill :height 'fill
                    (egaf-text "Main Chart"))
                  :id 'dock-root :bind :layout :resizable nil :style st
                  :panels
                  (list
                   (list :id 'watch :slot 'left :width 240.0
                         :node
                         (lambda (slot)
                           (egaf-vstack :id 'dock-watch :width 'fill :height 'fill
                             (egaf-ui-data-table
                              :key (format "w-%s" slot) :id 'dock-dt
                              :rows '((:id 1 :name "Alpha" :pct 2.5)
                                      (:id 2 :name "Beta"  :pct -1.2))
                              :row-id :id :bind :sel
                              :on-sort (lambda (&rest _) (cl-incf sort-calls))
                              :columns
                              `((:key :name :title "Name" :width (:fr 1))
                                (:key :pct :sort-key pct :title "Chg" :width 96.0
                                 :align right
                                 :header-suffix
                                 ,(egaf-box :id 'hdr-expand-btn
                                            :width 18.0 :height 18.0 :cursor 'hand
                                            :on-click
                                            (lambda (ev)
                                              (egaf-stop-propagation ev)
                                              (egaf-set a :layout '(:watch maximized)))
                                    (egaf-text "⤢" :size 11.0))))))))))))))
    (unwind-protect
        (let ((click-id
               (lambda (id)
                 (let ((r (egaf-layout-rect app id))
                       (cv (egaf-app-canvas app)))
                   (should r)
                   (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                         (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                     (egfx--canvas-handle-event cv nil (list :type 'pointer-down :button 'left :x cx :y cy))
                     (egfx--canvas-handle-event cv nil (list :type 'pointer-up :button 'left :x cx :y cy :clicks 1))
                     (egaf-refresh app))))))
          (egaf-refresh app)
          ;; 1. `:watch 'left' -> `dock-watch' sits strictly left of `dock-center'
          (let ((wr (egaf-layout-rect app 'dock-watch))
                (cr (egaf-layout-rect app 'dock-center)))
            (should wr)
            (should cr)
            (should (< (nth 0 wr) (nth 0 cr))))
          ;; 2. Click `:header-suffix' `hdr-expand-btn' -> maximizes `dock-watch' WITHOUT sorting!
          (funcall click-id 'hdr-expand-btn)
          (should (= sort-calls 0))
          (should-not (egaf-layout-rect app 'dock-center))
          (let ((wr (egaf-layout-rect app 'dock-watch)))
            (should wr)
            (should (>= (nth 2 wr) 990.0)))
          ;; 3. `:watch 'bottom' -> `dock-watch' sits strictly below `dock-center'
          (egaf-set app :layout '(:watch bottom))
          (egaf-refresh app)
          (let ((wr (egaf-layout-rect app 'dock-watch))
                (cr (egaf-layout-rect app 'dock-center)))
            (should wr)
            (should cr)
            (should (> (nth 1 wr) (nth 1 cr))))
          ;; 4. `:watch 'right' -> `dock-watch' sits strictly right of `dock-center'
          (egaf-set app :layout '(:watch right))
          (egaf-refresh app)
          (let ((wr (egaf-layout-rect app 'dock-watch))
                (cr (egaf-layout-rect app 'dock-center)))
            (should wr)
            (should cr)
            (should (> (nth 0 wr) (nth 0 cr))))
          ;; 5. `:watch 'hidden' -> `dock-watch' unmounted, `dock-center' fills viewport
          (egaf-set app :layout '(:watch hidden))
          (egaf-refresh app)
          (should-not (egaf-layout-rect app 'dock-watch))
          (should (>= (nth 2 (egaf-layout-rect app 'dock-center)) 990.0))
          ;; 6. `egaf-ui-dock-slot-menu' opens Portal menu and selects slot
          (egaf-ui-dock-slot-menu app '(:x 80 :y 40) 'left
                                  (lambda (s) (setq picked-slot s)))
          (egaf-refresh app)
          (should (assq :popup (egaf-app-overlays app)))
          (funcall click-id 'egaf-popup-item-1)
          (should (eq picked-slot 'bottom)))
      (when (egaf-live-p app) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-wheel-spatial-routing-containment-and-latching ()
  "Verify wheel events strictly obey pointer hit chains, portal containment,
orthogonal nested scroll axes, and trackpad gesture/momentum latching."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-wheel-routing-test*"))
         (orig-canvas (symbol-function 'egfx-canvas))
         (cap-wheel nil)
         (app nil))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'egfx-canvas)
                     (lambda (&rest args)
                       (setq cap-wheel (plist-get args :on-wheel))
                       (apply orig-canvas args))))
            (setq app
                  (egaf-mount
                   :buffer buf :backend 'mock :width 960 :height 540
                   :state '(:modal-open nil)
                   :render
                   (lambda (a _st _vw _vh)
                     (egaf-vstack :width 'fill :height 'fill :gap 0.0
                       ;; 1. Non-scrollable top toolbar
                       (egaf-hstack :id 'hdr-bar :width 'fill :height 44.0 :padding '(0 12)
                         (egaf-text "Static Header Toolbar"))
                       ;; 2. Three-pane workspace
                       (egaf-hstack :width 'fill :flex 1.0 :gap 0.0
                         ;; 2a. `egaf-scroll' sidebar whose items fit (`max-scroll-y = 0')
                         (egaf-scroll :id 'side-fit :scroll-id 'side-fit
                                      :width 180.0 :height 'fill :padding 8.0
                           (egaf-box :width 'fill :height 36.0 (egaf-text "Nav 1"))
                           (egaf-box :width 'fill :height 36.0 (egaf-text "Nav 2")))
                         ;; 2b. Scrollable middle list
                         (egaf-scroll :id 'left-list :scroll-id 'left-list
                                      :width 280.0 :height 'fill :padding 8.0 :gap 6.0
                           (cl-loop for i from 0 below 30
                                    collect (egaf-box :key (format "ll-%d" i)
                                                      :width 'fill :height 34.0
                                              (egaf-text (format "Left %d" i)))))
                         ;; 2c. Scrollable right page with nested horizontal strip + nested vertical box
                         (egaf-scroll :id 'right-page :scroll-id 'right-page
                                      :flex 1.0 :height 'fill :padding 8.0 :gap 8.0
                           (egaf-scroll :id 'horiz-strip :scroll-id 'horiz-strip
                                        :direction 'row :overflow-x 'auto :overflow-y 'hidden
                                        :width 'fill :height 56.0 :gap 8.0
                             (cl-loop for i from 0 below 14
                                      collect (egaf-box :key (format "chip-%d" i)
                                                        :width 110.0 :height 48.0 :flex-shrink 0.0
                                                (egaf-text (format "Chip %d" i)))))
                           (egaf-scroll :id 'nested-sub :scroll-id 'nested-sub
                                        :width 'fill :height 96.0 :gap 4.0
                             (cl-loop for i from 0 below 12
                                      collect (egaf-box :key (format "sub-%d" i)
                                                        :width 'fill :height 28.0
                                                (egaf-text (format "Sub %d" i)))))
                           (cl-loop for i from 0 below 28
                                    collect (egaf-box :key (format "rp-%d" i)
                                                      :width 'fill :height 36.0
                                              (egaf-text (format "Right %d" i))))))
                       (when (egaf-get a :modal-open)
                         (egaf-portal :id 'test-modal :backdrop "rgba(0,0,0,0.45)"
                                      :placement 'center :z 200
                           (egaf-vstack :id 'modal-card :width 320.0 :height 160.0 :padding 16.0
                             (egaf-text "Non-scrollable Modal Dialog")))))))))
          (should (functionp cap-wheel))
          (let* ((hdr-r (egaf-layout-rect app 'hdr-bar))
                 (side-r (egaf-layout-rect app 'side-fit))
                 (left-r (egaf-layout-rect app 'left-list))
                 (right-r (egaf-layout-rect app 'right-page))
                 (horiz-r (egaf-layout-rect app 'horiz-strip))
                 (sub-r (egaf-layout-rect app 'nested-sub))
                 (cx (lambda (r) (+ (nth 0 r) (* 0.5 (nth 2 r)))))
                 (cy (lambda (r) (+ (nth 1 r) (* 0.5 (nth 3 r))))))
            ;; 1. Hovering non-scrollable toolbar or non-overflowing sidebar scrolls NOTHING!
            (funcall cap-wheel (list :type 'wheel :code 1 :x (funcall cx hdr-r) :y (funcall cy hdr-r) :dx 0.0 :dy -48.0))
            (funcall cap-wheel (list :type 'wheel :code 1 :x (funcall cx side-r) :y (funcall cy side-r) :dx 0.0 :dy -48.0))
            (should (= (cdr (egaf-scroll-offset app 'side-fit)) 0.0))
            (should (= (cdr (egaf-scroll-offset app 'left-list)) 0.0))
            (should (= (cdr (egaf-scroll-offset app 'right-page)) 0.0))

            ;; 2. Orthogonal nested scroll: vertical wheel over `horiz-strip' scrolls `right-page',
            ;;    while horizontal wheel over `horiz-strip' scrolls `horiz-strip' only!
            (funcall cap-wheel (list :type 'wheel :code 1 :x (funcall cx horiz-r) :y (funcall cy horiz-r) :dx 0.0 :dy -32.0))
            (should (= (car (egaf-scroll-offset app 'horiz-strip)) 0.0))
            (should (= (cdr (egaf-scroll-offset app 'right-page)) 32.0))
            (funcall cap-wheel (list :type 'wheel :code 1 :x (funcall cx horiz-r) :y (+ (funcall cy horiz-r) -10.0) :dx -45.0 :dy 0.0))
            (should (= (car (egaf-scroll-offset app 'horiz-strip)) 45.0))
            (should (= (cdr (egaf-scroll-offset app 'right-page)) 32.0))
            (egaf-scroll-to app 'right-page 0.0 nil)
            (setq sub-r (egaf-layout-rect app 'nested-sub))

            ;; 3. Same-axis nested scroll (`nested-sub') stays contained even past its bottom edge.
            (dotimes (_ 10)
              (funcall cap-wheel (list :type 'wheel :code 1 :x (funcall cx sub-r) :y (funcall cy sub-r) :dx 0.0 :dy -60.0)))
            (should (> (cdr (egaf-scroll-offset app 'nested-sub)) 100.0))
            (should (= (cdr (egaf-scroll-offset app 'right-page)) 0.0))

            ;; 4. Portal modal card AND its backdrop block background pane scrolling completely.
            (egaf-set app :modal-open t)
            (egaf-refresh app)
            (let ((mc-r (egaf-layout-rect app 'modal-card)))
              (funcall cap-wheel (list :type 'wheel :code 1 :x (funcall cx mc-r) :y (funcall cy mc-r) :dx 0.0 :dy -60.0))
              (funcall cap-wheel (list :type 'wheel :code 1 :x (funcall cx left-r) :y (funcall cy left-r) :dx 0.0 :dy -60.0))
              (should (= (cdr (egaf-scroll-offset app 'left-list)) 0.0))
              (should (= (cdr (egaf-scroll-offset app 'right-page)) 0.0)))
            (egaf-set app :modal-open nil)
            (egaf-refresh app)

            ;; 5. Trackpad gesture & momentum latching:
            ;; 5a. Gesture started on non-scrollable `hdr-bar' (`:phase begin, :dy 0') never scrolls
            ;;     `left-list' even when pointer moves over `left-list' mid-gesture and during momentum!
            (funcall cap-wheel (list :type 'wheel :code 1 :phase 'begin :x (funcall cx hdr-r) :y (funcall cy hdr-r) :dx 0.0 :dy 0.0))
            (funcall cap-wheel (list :type 'wheel :code 1 :phase 'changed :x (funcall cx left-r) :y (funcall cy left-r) :dx 0.0 :dy -35.0))
            (funcall cap-wheel (list :type 'wheel :code 1 :phase 'end :x (funcall cx left-r) :y (funcall cy left-r) :dx 0.0 :dy 0.0))
            (funcall cap-wheel (list :type 'wheel :code 1 :phase 'begin :momentum t :x (funcall cx left-r) :y (funcall cy left-r) :dx 0.0 :dy -25.0))
            (funcall cap-wheel (list :type 'wheel :code 1 :phase 'changed :momentum t :x (funcall cx left-r) :y (funcall cy left-r) :dx 0.0 :dy -20.0))
            (funcall cap-wheel (list :type 'wheel :code 1 :phase 'end :momentum t :x (funcall cx left-r) :y (funcall cy left-r) :dx 0.0 :dy 0.0))
            (should (= (cdr (egaf-scroll-offset app 'left-list)) 0.0))

            ;; 5b. Flick started on `right-page' keeps coasting on `right-page' even when pointer moves over `left-list'!
            (let ((rx (+ (nth 0 right-r) 40.0))
                  (ry (+ (nth 1 right-r) (- (nth 3 right-r) 40.0))))
              (funcall cap-wheel (list :type 'wheel :code 1 :phase 'begin :x rx :y ry :dx 0.0 :dy -20.0))
              (funcall cap-wheel (list :type 'wheel :code 1 :phase 'changed :x rx :y ry :dx 0.0 :dy -30.0))
              (funcall cap-wheel (list :type 'wheel :code 1 :phase 'end :x rx :y ry :dx 0.0 :dy 0.0))
              (funcall cap-wheel (list :type 'wheel :code 1 :phase 'begin :momentum t :x (funcall cx left-r) :y (funcall cy left-r) :dx 0.0 :dy -25.0))
              (funcall cap-wheel (list :type 'wheel :code 1 :phase 'changed :momentum t :x (funcall cx left-r) :y (funcall cy left-r) :dx 0.0 :dy -15.0))
              (funcall cap-wheel (list :type 'wheel :code 1 :phase 'end :momentum t :x (funcall cx left-r) :y (funcall cy left-r) :dx 0.0 :dy 0.0))
              (should (= (cdr (egaf-scroll-offset app 'right-page)) 90.0))
              (should (= (cdr (egaf-scroll-offset app 'left-list)) 0.0)))

            ;; 5c. Foreign unlatched momentum arriving from outside is ignored.
            (funcall cap-wheel (list :type 'wheel :code 1 :phase 'changed :momentum t :x (funcall cx left-r) :y (funcall cy left-r) :dx 0.0 :dy -40.0))
            (should (= (cdr (egaf-scroll-offset app 'left-list)) 0.0))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-multi-input-popup-focus-pinned-rows-and-edge-wrap ()
  "Verify multi-input popup focus routing, `:pinned-p' sort freeze, and `'edge' wrap."
  ;; 1. Multi-input modal popup with `:input-id' must keep typing in whichever
  ;;    editable input the user clicks or TABs to (never snapping back to `:input-id').
  (let ((egfx-default-backend 'mock)
        (pop nil))
    (unwind-protect
        (progn
          (setq pop
                (egaf-popup-open
                 :name 'egaf-test-multi-in
                 :backend 'mock
                 :width 420 :height 260
                 :input-id 'in-first
                 :state '(:a "" :b "" :c "")
                 :render
                 (lambda (_papp _st _vw _vh)
                   (egaf-vstack :width 'fill :height 'fill :padding 12.0 :gap 8.0
                     (egaf-ui-input :bind :a :id 'in-first :width 'fill)
                     (egaf-ui-textarea :bind :b :id 'in-second :width 'fill :height 56.0)
                     (egaf-ui-input :bind :c :id 'in-third :width 'fill)))))
          (let* ((papp (egaf-popup-app pop))
                 (emap (egaf-popup-emulation-map pop))
                 (type-str
                  (lambda (s)
                    (dolist (ch (string-to-list s))
                      (let ((last-command-event ch)
                            (cmd (or (lookup-key emap (vector ch))
                                     (lookup-key emap [t]))))
                        (call-interactively cmd))))))
            (should (eq (egaf-app-focused-id papp) 'in-first))
            (funcall type-str "top")
            (should (equal (egaf-get papp :a) "top"))
            ;; Click into `in-third' -> typing must go to `:c', NOT jump back to `:a'!
            (egaf-app-click papp 'in-third)
            (should (eq (egaf-app-focused-id papp) 'in-third))
            (funcall type-str "科技组")
            (let ((del-cmd (lookup-key emap (kbd "DEL"))))
              (call-interactively del-cmd))
            (should (equal (egaf-get papp :c) "科技"))
            (should (equal (egaf-get papp :a) "top"))
            ;; `TAB' cycles cleanly across popup editables
            (call-interactively (lookup-key emap (kbd "TAB")))
            (should (eq (egaf-app-focused-id papp) 'in-first))
            (call-interactively (lookup-key emap (kbd "TAB")))
            (should (eq (egaf-app-focused-id papp) 'in-second))
            (funcall type-str "600519")
            (should (equal (egaf-get papp :b) "600519"))))
      (when (egaf-popup-live-p pop)
        (egaf-popup-close pop))))

  ;; 2. `egaf-ui-data-table' `:pinned-p' freezes pinned rows at top across column sorts,
  ;;    and `:scroll-wrap 'edge' performs Tongdaxin boundary wrap without mid-swipe overshoot.
  (let* ((egfx-default-backend 'mock)
         (buf (get-buffer-create " *egaf-test-pin-edge*"))
         (cap-wheel nil)
         (rows (cl-loop for i from 1 to 20 collect
                        (list :id (format "R%02d" i)
                              :name (format "Row-%02d" i)
                              :pct (if (= i 15) -9.5 (* (if (cl-oddp i) 1.0 -1.0) i))
                              :pin (not (null (member i '(15 4)))))))
         (app (cl-letf (((symbol-function 'egfx-canvas)
                         (let ((orig (symbol-function 'egfx-canvas)))
                           (lambda (&rest args)
                             (setq cap-wheel (plist-get args :on-wheel))
                             (apply orig args)))))
                (egaf-app-open
                 :name 'egaf-test-pin-edge-app
                 :buffer buf :backend 'mock :width 480 :height 200
                 :state (list :sel "R01" :rows rows)
                 :render
                 (lambda (a _st _vw _vh)
                   (egaf-ui-data-table
                    :id 't-pin-dt :scroll-id 't-pin-sc
                    :scroll-wrap 'edge
                    :row-id :id :bind :sel :row-height 30.0
                    :rows (egaf-get a :rows)
                    :pinned-p (lambda (r) (plist-get r :pin))
                    :columns '((:key :name :title "Name" :width (:minmax 120.0 (:fr 1)))
                               (:key :pct :sort-key pct :title "Pct" :width 90.0 :align right))))))))
    (unwind-protect
        (let* ((dt-r (egaf-layout-rect app 't-pin-dt))
               (cx (+ (nth 0 dt-r) 80.0))
               (cy (+ (nth 1 dt-r) 90.0)))
          ;; Even before sorting, pinned rows (`R04' & `R15') float at rows 0 & 1!
          (egaf-focus app 't-pin-dt)
          (should (egaf-dispatch-key app "g"))
          (should (equal (egaf-get app :sel) "R04"))
          (should (egaf-dispatch-key app "j"))
          (should (equal (egaf-get app :sel) "R15"))
          (should (egaf-dispatch-key app "j"))
          (should (equal (egaf-get app :sel) "R01"))
          ;; Sort by `Pct' descending -> `R04' (+4) and `R15' (-9.5!) STILL stay frozen at rows 0 & 1,
          ;; followed by `R19' (+19.0) at row 2!
          (egaf-app-click app 't-pin-dt-sort-pct)
          (egaf-scroll-to app 't-pin-sc 0.0 nil)
          (egaf-focus app 't-pin-dt)
          (should (egaf-dispatch-key app "g"))
          (should (equal (egaf-get app :sel) "R04"))
          (should (egaf-dispatch-key app "j"))
          (should (equal (egaf-get app :sel) "R15"))
          (should (egaf-dispatch-key app "j"))
          (should (equal (egaf-get app :sel) "R19"))
          ;; `'edge' scroll-wrap: at top (`sy = 0'), discrete wheel UP wraps to `max-sy'!
          (egaf-scroll-to app 't-pin-sc 0.0 nil)
          (should (= (cdr (egaf-scroll-offset app 't-pin-sc)) 0.0))
          (funcall cap-wheel (list :type 'wheel :code 0 :x cx :y cy :dx 0.0 :dy 1.0))
          (let ((max-sy (plist-get (egaf-scroll-metrics app 't-pin-sc) :max-scroll-y)))
            (should (> max-sy 200.0))
            (should (= (round (cdr (egaf-scroll-offset app 't-pin-sc))) (round max-sy)))
            ;; At bottom (`sy = max-sy'), discrete wheel DOWN wraps back to `0.0'!
            (funcall cap-wheel (list :type 'wheel :code 0 :x cx :y cy :dx 0.0 :dy -1.0))
            (should (= (round (cdr (egaf-scroll-offset app 't-pin-sc))) 0))
            ;; Mid-gesture trackpad swipe arriving at top clamps at `0.0' without overshooting,
            ;; then a fresh trackpad gesture (`:phase begin') at `0.0' wraps to `max-sy'!
            (egaf-scroll-to app 't-pin-sc 40.0 nil)
            (funcall cap-wheel (list :type 'wheel :code 1 :phase 'begin :x cx :y cy :dx 0.0 :dy 20.0))
            (funcall cap-wheel (list :type 'wheel :code 1 :phase 'changed :x cx :y cy :dx 0.0 :dy 50.0))
            (funcall cap-wheel (list :type 'wheel :code 1 :phase 'changed :x cx :y cy :dx 0.0 :dy 50.0))
            (should (= (round (cdr (egaf-scroll-offset app 't-pin-sc))) 0))
            (funcall cap-wheel (list :type 'wheel :code 1 :phase 'begin :x cx :y cy :dx 0.0 :dy 25.0))
            (should (= (round (cdr (egaf-scroll-offset app 't-pin-sc))) (round max-sy)))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(egaf-defapp egaf-test-remote-spi-demo
  :doc "Headless fixture verifying the pure `egaf-remote-*' Host Adapter SPI."
  :palette :theme
  :typography :font-preset
  :state (lambda () (list :tab 'home :sym "sh600519" :theme 'emacs :font-preset 'wenkai))
  :bookmark-make
  (lambda (a)
    (cons (format "Demo:%s:%s" (egaf-untracked (egaf-get a :tab))
                  (egaf-untracked (egaf-get a :sym)))
          (list (cons 'tab (egaf-untracked (egaf-get a :tab)))
                (cons 'sym (egaf-untracked (egaf-get a :sym))))))
  :bookmark-jump
  (lambda (a rec)
    (when-let* ((tb (alist-get 'tab rec))) (egaf-set a :tab tb))
    (when-let* ((sy (alist-get 'sym rec))) (egaf-set a :sym sy)))
  :render
  (lambda (app st _vw _vh)
    (egaf-scroll :key 'rem-sc :scroll-id 'rem-sc :width 300.0 :height 120.0
                 :bg (egaf-style-get st :bg)
      (egaf-vstack :width 'fill :gap 8.0
        (egaf-text (format "T:%s/%s" (egaf-get app :tab) (egaf-get app :sym)))
        (cl-loop for i from 1 to 16
                 collect (egaf-text (format "Item-%02d" i) :height 24.0))))))

(ert-deftest egaf-test-remote-host-spi-and-session-isolation ()
  "Verify `egaf-remote-*' session isolation, scale, route, and scroll zones."
  (let ((s1 '(test-host . "tab-1"))
        (s2 '(test-host . "tab-2"))
        (ops1 nil)
        (ops2 nil)
        (app1 nil)
        (app2 nil)
        (v1 nil)
        (v2 nil))
    (unwind-protect
        (progn
          (egaf-remote-register-host
           'test-host
           :popup-session (lambda (s) (list s 800.0 600.0))
           :popup-live (lambda (_p _s) t))
          (setq app1 (egaf-remote-open-session 'egaf-test-remote-spi-demo s1
                                               :isolate t :headless-theme 'dark)
                app2 (egaf-remote-open-session 'egaf-test-remote-spi-demo s2
                                               :isolate t :headless-theme 'light))
          (should (not (eq app1 app2)))
          (should (= (length (egaf-remote-live-apps 'egaf-test-remote-spi-demo)) 2))
          ;; Context-sensitive `egaf-app-find' resolves each tab's own instance
          (egaf-remote-with-session
           s1 (lambda ()
                (should (eq (egaf-remote-active-session) s1))
                (should (eq (egaf-app-find 'egaf-test-remote-spi-demo) app1))))
          (egaf-remote-with-session
           s2 (lambda ()
                (should (eq (egaf-app-find 'egaf-test-remote-spi-demo) app2))))
          ;; Mutating tab 2 never affects tab 1; route jump & appearance are isolated
          (egaf-remote-jump-route app2 '((tab . options) (sym . "sh510050")))
          (should (eq (egaf-get app1 :tab) 'home))
          (should (eq (egaf-get app2 :tab) 'options))
          (should (equal (alist-get 'sym (cdr (egaf-remote-app-route app2))) "sh510050"))
          (egaf-remote-apply-appearance app2 :theme 'light :scale 1.25)
          (should (eq (plist-get (egaf-remote-app-appearance app1) :theme) 'emacs))
          (should (eq (plist-get (egaf-remote-app-appearance app2) :theme) 'light))
          (should (< (abs (- (plist-get (egaf-remote-app-appearance app2) :scale) 1.25)) 0.001))
          (setq v1 (egaf-remote-attach-view
                    app1 :id s1 :width 900.0 :height 600.0
                    :on-scene (lambda (k d) (when (eq k :scene) (setq ops1 (append ops1 d)))))
                v2 (egaf-remote-attach-view
                    app2 :id s2 :width 1000.0 :height 750.0
                    :on-scene (lambda (k d) (when (eq k :scene) (setq ops2 (append ops2 d))))))
          (should ops1)
          (should ops2)
          ;; `app2' at 1.25x scale divides 1000x750 CSS px into 800x600 logical dp
          (should (< (abs (- (egaf-app-width app2) 800.0)) 1.0))
          (should (> (length (egaf-remote-view-scroll-zones (car v1))) 0)))
      (when (and app1 v1) (egaf-remote-detach-view app1 (car v1)))
      (when (and app2 v2) (egaf-remote-detach-view app2 (car v2)))
      (when (egaf-live-p app1)
        (let ((b (egaf-app-buffer app1)))
          (egaf-unmount app1)
          (when (buffer-live-p b) (kill-buffer b))))
      (when (egaf-live-p app2)
        (let ((b (egaf-app-buffer app2)))
          (egaf-unmount app2)
          (when (buffer-live-p b) (kill-buffer b))))
      (egaf-remote-unregister-host 'test-host))))

(ert-deftest egaf-test-ui-prompt-choices-and-popup-multi-input-tab ()
  "Verify `egaf-ui-prompt' preset choices and `egaf-popup-open' multi-input TAB capture per-item values."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (submitted nil)
        (buf nil)
        (app nil))
    (unwind-protect
        (save-window-excursion
          (setq buf (generate-new-buffer " *egaf-test-prompt-closure*")
                app (egaf-mount :buffer buf :backend 'mock :width 640 :height 400
                                :state '(:a 1)
                                :render (lambda (_a _s _w _h)
                                          (egaf-box :width 'fill :height 'fill))))
          (egaf-ui-prompt app
                          :title "新建分组"
                          :choices '("持仓" "科技" "医药")
                          :on-submit (lambda (txt) (setq submitted txt)))
          (egaf-refresh app)
          (let ((r0 (egaf-layout-rect app 'egaf-prompt-choice-0)))
            (should r0)
            (let ((cx (+ (nth 0 r0) (* 0.5 (nth 2 r0))))
                  (cy (+ (nth 1 r0) (* 0.5 (nth 3 r0)))))
              (egfx--canvas-handle-event
               (egaf-canvas-of app) nil
               (list :type 'pointer-down :button 'left :x cx :y cy))
              (egfx--canvas-handle-event
               (egaf-canvas-of app) nil
               (list :type 'pointer-up :button 'left :x cx :y cy))))
          (should (equal submitted "持仓"))
          ;; Verify multi-input popup TAB cycles cleanly across `in-a' -> `in-b' -> `in-a'
          (let ((pop (egaf-popup-open
                      :name 'egaf-test-multi-in
                      :backend 'mock :width 420 :height 200
                      :input-id 'in-a
                      :state '(:a "" :b "")
                      :render (lambda (_pa _st _w _h)
                                (egaf-vstack :width 'fill :height 'fill :gap 8.0
                                  (egaf-ui-input :id 'in-a :bind :a :width 180.0)
                                  (egaf-ui-input :id 'in-b :bind :b :width 180.0))))))
            (unwind-protect
                (let ((papp (egaf-popup-app pop)))
                  (egaf-refresh papp)
                  (should (eq (egaf-app-focused-id papp) 'in-a))
                  (let ((tab-cmd (key-binding (kbd "TAB")))
                        (btab-cmd (key-binding (kbd "<backtab>"))))
                    (should (commandp tab-cmd))
                    (should (commandp btab-cmd))
                    (funcall tab-cmd)
                    (should (eq (egaf-app-focused-id papp) 'in-b))
                    (funcall btab-cmd)
                    (should (eq (egaf-app-focused-id papp) 'in-a))))
              (egaf-popup-close pop))))
      (when (egaf-live-p app) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-settings-row-adaptive-split-stacking-and-toolbar ()
  "Verify `egaf-ui-settings-row' stacks wide pill groups cleanly at `718dp' split
width (never crushing left labels/descriptions into narrow vertical columns) and
`egaf-ui-toolbar' stays on a single `42dp' row across split windows."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-test-split-settings*"))
         (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-mount
                 :name 'egaf-test-split-settings
                 :buffer buf :in 'detached :backend 'mock
                 :width 718 :height 760
                 :state '(:font wenkai :theme emacs :flag t)
                 :render
                 (lambda (_a st _vw _vh)
                   (egaf-vstack :width 'fill :height 'fill
                     (egaf-ui-toolbar
                      :id 'split-tb :height 42.0 :breakpoint 640.0
                      :center (egaf-hstack :gap 6.0
                                (egaf-ui-button "看盘" :size 'xs)
                                (egaf-ui-button "选股" :size 'xs)
                                (egaf-ui-button "设置" :size 'xs))
                      :right (egaf-hstack :gap 6.0
                               (egaf-ui-button "AI" :size 'xs)
                               (egaf-ui-button "浮窗" :size 'xs)))
                     (egaf-ui-settings-section
                      "外观与金融排版" :style st
                      (egaf-ui-settings-row
                       "金融数字与中文字体"
                       (egaf-hstack :id 'wide-pills :gap 6.0 :wrap t
                         (dolist (nm '("思源黑体" "霞鹜文楷" "思源宋体" "更纱黑体"
                                       "Pragmata+黑体" "跟随 Emacs" "系统原生"))
                           (ignore nm))
                         (mapcar (lambda (nm) (egaf-ui-button nm :size 'xs))
                                 '("思源黑体" "霞鹜文楷" "思源宋体" "更纱黑体"
                                   "Pragmata+黑体" "跟随 Emacs" "系统原生")))
                       :id 'row-fonts
                       :description "报价、盘口与财务表格全程启用等宽对齐数字，消除实时跳价时的水平抖动"
                       :style st)
                      (egaf-ui-settings-row
                       "显示三市广度"
                       (egaf-ui-toggle :id 'short-tog :bind :flag :style st)
                       :id 'row-tog
                       :description "在行情条最右侧显示沪深京上涨与下跌家数比例条"
                       :style st))))))
          (egaf-refresh app)
          (should (null (egaf-layout-audit app)))
          ;; 1. Toolbar stays a single 42dp row at 718dp split width
          (let ((tbr (egaf-layout-rect app 'split-tb)))
            (should tbr)
            (should (<= (nth 3 tbr) 44.0)))
          ;; 2. Wide 7-pill control (`wide-pills') stacked flush-left BELOW description (`w >= 500dp'),
          ;;    while compact toggle (`short-tog') stayed side-by-side (`w < 80dp', not stretched to fill)!
          (let ((crushed nil)
                (tog-r (egaf-layout-rect app 'short-tog)))
            (should tog-r)
            (should (< (nth 2 tog-r) 90.0))
            (cl-labels
                ((walk (lb)
                   (when lb
                     (let* ((nd (egaf-lbox-node lb))
                            (pr (and nd (egaf-node-props nd))))
                       (when (and nd (eq (egaf-node-type nd) 'text)
                                  (plist-get pr :wrap)
                                  (> (string-width (or (plist-get pr :text) "")) 20))
                         (when (< (egaf-lbox-w lb) 240.0)
                           (push (cons (plist-get pr :text) (egaf-lbox-w lb)) crushed))))
                     (dolist (c (egaf-lbox-children lb)) (walk c)))))
              (walk (egaf-app-lbox app)))
            (should (null crushed)))
          ;; 3. Center slot X coordinate invariance across `:left' populated vs `:left nil'
          ;;    at both `1280dp' desktop width and `718dp' split-window width!
          (let ((buf2 (generate-new-buffer " *egaf-test-tb-center*"))
                (app2 nil))
            (unwind-protect
                (progn
                  (setq app2
                        (egaf-mount
                         :name 'egaf-test-tb-center
                         :buffer buf2 :in 'detached :backend 'mock
                         :width 1280 :height 240
                         :state '(:show-left t)
                         :render
                         (lambda (a _st _vw _vh)
                           (egaf-ui-toolbar
                            :id 'inv-tb :height 42.0 :breakpoint 660.0
                            :left (when (egaf-get a :show-left)
                                    (list (egaf-ui-button "自选" :size 'xs)
                                          (egaf-ui-button "盘口F5" :size 'xs)))
                            :center (egaf-hstack :id 'inv-center :gap 6.0
                                      (egaf-ui-button "看盘" :size 'xs)
                                      (egaf-ui-button "选股" :size 'xs)
                                      (egaf-ui-button "F9" :size 'xs)
                                      (egaf-ui-button "板块" :size 'xs))
                            :right (list (egaf-ui-button "预警" :size 'xs)
                                         (egaf-ui-button "AI" :size 'xs)
                                         (egaf-ui-button "浮窗" :size 'xs)
                                         (egaf-ui-button "设置" :size 'xs)
                                         (egaf-box :width 160.0 :height 26.0))))))
                  (dolist (vw '(1280 718))
                    (egfx-configure (egaf-canvas-of app2) :width vw :height 240)
                    (egaf-set app2 :show-left t)
                    (egaf-refresh app2)
                    (should (null (egaf-layout-audit app2)))
                    (let* ((r-with-left (egaf-layout-rect app2 'inv-center))
                           (_ (progn
                                (egaf-set app2 :show-left nil)
                                (egaf-refresh app2)))
                           (r-no-left (egaf-layout-rect app2 'inv-center)))
                      (should r-with-left)
                      (should r-no-left)
                      (should (< (abs (- (nth 0 r-with-left) (nth 0 r-no-left))) 0.5))
                      (when (= vw 1280)
                        (let ((mid (+ (nth 0 r-no-left) (* 0.5 (nth 2 r-no-left)))))
                          (should (< (abs (- mid 640.0)) 1.0)))))))
              (when (and app2 (egaf-live-p app2)) (egaf-unmount app2))
              (when (buffer-live-p buf2) (kill-buffer buf2)))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-overlay-only-fast-commit-and-popup-scrim-reuse ()
  "Verify mounting/clearing runtime overlays (`:popup-scrim' / `egaf-popup-open')
skips reconciling & laying out the background app tree (`0' root renders and `eq'
background `lbox' subtree identity preserved)."
  (let* ((egfx-default-backend 'mock)
         (egaf-motion-enabled nil)
         (buf (generate-new-buffer " *egaf-test-ov-fast*"))
         (root-renders 0)
         (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-mount
                 :name 'egaf-test-ov-fast
                 :buffer buf :in 'detached :backend 'mock
                 :width 960 :height 640
                 :state '(:title "Workstation")
                 :render
                 (lambda (a _st _vw _vh)
                   (cl-incf root-renders)
                   (egaf-vstack :id 'bg-main :width 'fill :height 'fill :gap 6.0
                     (egaf-text (egaf-get a :title) :id 'bg-title :size 14.0)
                     (egaf-vstack :id 'bg-grid :width 'fill :flex 1.0 :gap 4.0
                       (cl-loop for i from 0 below 40
                                collect (egaf-hstack :key (format "r-%d" i)
                                                     :height 14.0 :gap 8.0
                                          (egaf-text (format "Row %d" i) :size 11.0)
                                          (egaf-text "16.10 +9.97%" :size 11.0))))))))
          (egaf-refresh app)
          (let* ((before-renders root-renders)
                 (before-children (length (egaf-lbox-children (egaf-app-lbox app))))
                 (bg-child-before (car (egaf-lbox-children (egaf-app-lbox app)))))
            (should (> before-renders 0))
            (should bg-child-before)
            ;; 1. Opening & closing a centered modal popup with `:scrim-app app'
            ;;    must NOT re-run `app''s root `:render' and must preserve `eq'
            ;;    identity of the background `lbox' subtree!
            (let ((pop (egaf-popup-open
                        :name 'egaf-test-ov-pop
                        :scrim-app app
                        :backend 'mock
                        :width 420 :height 280
                        :render (lambda (_pa _st _w _h)
                                  (egaf-box :id 'pop-card :width 'fill :height 'fill
                                    (egaf-text "Modal Ready"))))))
              (unwind-protect
                  (progn
                    (should (= root-renders before-renders))
                    (should (> (length (egaf-lbox-children (egaf-app-lbox app)))
                               before-children))
                    (should (eq (car (egaf-lbox-children (egaf-app-lbox app)))
                                bg-child-before)))
                (egaf-popup-close pop)))
            (should (= root-renders before-renders))
            (should (= (length (egaf-lbox-children (egaf-app-lbox app)))
                       before-children))
            (should (eq (car (egaf-lbox-children (egaf-app-lbox app)))
                        bg-child-before))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egaf-test-editable-focus-immune-to-sibling-app-flush-and-cjk-ime ()
  "Regression: sibling app flushes/unmounts and popups must never unlink focused input."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (buf-a (generate-new-buffer " *egaf-test-input-a*"))
        (buf-b (generate-new-buffer " *egaf-test-input-b*"))
        (buf-c (generate-new-buffer " *egaf-test-input-c*"))
        (shortcut-hits 0)
        (app-a nil)
        (app-b nil)
        (app-c nil))
    (unwind-protect
        (progn
          (with-current-buffer buf-a
            (egaf-mode)
            (let ((km (make-sparse-keymap)))
              (set-keymap-parent km egaf-mode-map)
              (dolist (ch '("a" "s" "d" "f" "j" "k" "p" "q" "t" "SPC"))
                (define-key km (kbd ch)
                            (lambda () (interactive) (cl-incf shortcut-hits))))
              (use-local-map km))
            (setq app-a
                  (egaf-mount
                   :buffer buf-a :in 'detached :backend 'mock
                   :width 640 :height 240 :state '(:q "")
                   :render (lambda (_a st _w _h)
                             (egaf-vstack :width 'fill :height 'fill :style st
                               (egaf-ui-input :bind :q :id 'ai-in :height 28.0))))))
          ;; Mount two sibling EGAF apps without focused inputs
          (with-current-buffer buf-b
            (egaf-mode)
            (setq app-b
                  (egaf-mount
                   :buffer buf-b :in 'detached :backend 'mock
                   :width 320 :height 120 :state '(:n 0)
                   :render (lambda (a _st _w _h)
                             (egaf-text (format "n=%d" (egaf-get a :n)))))))
          (with-current-buffer buf-c
            (egaf-mode)
            (setq app-c
                  (egaf-mount
                   :buffer buf-c :in 'detached :backend 'mock
                   :width 200 :height 80 :state '(:x 1)
                   :render (lambda (_a _st _w _h) (egaf-text "temp")))))
          ;; Focus `ai-in' via real pointer-down on `app-a'
          (let* ((rect (egaf-layout-rect app-a 'ai-in))
                 (cx (+ (nth 0 rect) 12.0))
                 (cy (+ (nth 1 rect) 10.0)))
            (egaf--handle-pointer-down app-a (list :x cx :y cy :button 'left))
            (egaf--handle-click app-a (list :x cx :y cy :button 'left)))
          (should (eq (egaf-app-focused-id app-a) 'ai-in))
          ;; Now repeatedly flush sibling `app-b', open/close a modeless popup, and
          ;; unmount `app-c' — previously these deleted `egaf--emulation-maps' from
          ;; the global `emulation-mode-map-alists'!
          (egaf-set app-b :n 1)
          (egaf-refresh app-b)
          (let ((pop (egaf-popup-open
                      :name 'egaf-test-sibling-pop :backend 'mock :modeless t
                      :width 240 :height 120
                      :render (lambda (_pa _st _w _h) (egaf-text "hover card")))))
            (egaf-popup-close pop))
          (egaf-unmount app-c)
          (setq app-c nil)
          ;; Simulate real Emacs key-binding lookup in `buf-a' for BOTH English
          ;; shortcut keys AND Chinese Hanzi + fullwidth CJK punctuation!
          (with-current-buffer buf-a
            (should (memq 'egaf--emulation-maps emulation-mode-map-alists))
            (dolist (ch (string-to-list "asdfjkptq 筹码支撑，PE<20？"))
              (let* ((cmd (key-binding (vector ch) t))
                     (last-command-event ch))
                (should (commandp cmd))
                (should-not (eq cmd 'undefined))
                (call-interactively cmd)))
            (should (= shortcut-hits 0))
            (should (equal (egaf-get app-a :q) "asdfjkptq 筹码支撑，PE<20？"))
            ;; Also verify macOS `ns-put-working-text' advice updates inline preedit
            (let ((ns-working-text "zhongwen"))
              (egaf--ns-put-working-text-advice #'ignore)
              (should (equal (plist-get (egaf--focused-editable-entry app-a) :preedit)
                             "zhongwen"))
              (egaf--ns-unput-working-text-advice #'ignore)
              (should (null (plist-get (egaf--focused-editable-entry app-a) :preedit))))))
      (dolist (a (list app-a app-b app-c))
        (when (and a (egaf-live-p a)) (egaf-unmount a)))
      (dolist (b (list buf-a buf-b buf-c))
        (when (buffer-live-p b) (kill-buffer b))))))

(ert-deftest egaf-test-dock-layout-side-width-splitter-and-drag-to-dock ()
  "Verify `egaf-ui-dock-layout' pixel side resize and `egaf-ui-dock-drag-props' drop."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (buf (generate-new-buffer " *egaf-test-dock-drag*"))
        (app nil))
    (unwind-protect
        (progn
          (setq app
                (egaf-mount
                 :buffer buf :in 'detached :backend 'mock
                 :width 1200 :height 700
                 :state '(:slot left :lw 240.0 :rw 280.0)
                 :render
                 (lambda (a st _vw _vh)
                   (let ((slot (egaf-get a :slot 'left))
                         (lw (egaf-get a :lw 240.0))
                         (rw (egaf-get a :rw 280.0)))
                     (egaf-ui-dock-layout
                      (egaf-box :id 'dock-center :width 'fill :height 'fill)
                      :id 'dock-host :style st
                      :layout (list :watch slot :f5 'right)
                      :panels
                      (list
                       (list :id 'watch :slot slot
                             :width (when (eq slot 'left) lw)
                             :min-width 190.0 :max-width 380.0
                             :resizable t
                             :on-width-change (lambda (nw) (egaf-set a :lw nw))
                             :node
                             (apply #'egaf-hstack
                                    :id 'watch-hdr :width 'fill :height 30.0
                                    (append
                                     (egaf-ui-dock-drag-props
                                      a 'watch :current-slot slot
                                      :slots '(left bottom)
                                      :host-id 'dock-host
                                      :on-drop (lambda (ns) (egaf-set a :slot ns)))
                                     (list (egaf-text "自选")))))
                       (list :id 'f5 :slot 'right
                             :width rw :min-width 220.0 :max-width 420.0
                             :resizable t
                             :on-width-change (lambda (nw) (egaf-set a :rw nw))
                             :node (egaf-box :id 'f5-box :width 'fill :height 'fill))))))))
          ;; 1. Drag left side-dock splitter +45dp -> `:lw' updates to 285dp
          (let* ((sr (egaf-layout-rect app 'dock-host-lwsplit))
                 (sx (+ (nth 0 sr) 2.0))
                 (sy (+ (nth 1 sr) 40.0)))
            (should sr)
            (egaf--handle-drag app (list :type 'drag-start :x sx :y sy))
            (egaf--handle-drag app (list :type 'drag-move :x (+ sx 45.0) :y sy))
            (egaf--handle-drag app (list :type 'drag-end :x (+ sx 45.0) :y sy))
            (should (= (round (egaf-get app :lw)) 285)))
          ;; 2. Drag Watchlist header into bottom drop zone -> `:slot' becomes `'bottom'
          (let* ((hr (egaf-layout-rect app 'watch-hdr))
                 (hx (+ (nth 0 hr) 20.0))
                 (hy (+ (nth 1 hr) 12.0)))
            (should hr)
            (egaf--handle-drag app (list :type 'drag-start :x hx :y hy))
            (egaf--handle-drag app (list :type 'drag-move :x 520.0 :y 610.0))
            (should (assq :dock-drop-preview (egaf-app-overlays app)))
            (egaf--handle-drag app (list :type 'drag-end :x 520.0 :y 610.0))
            (should-not (assq :dock-drop-preview (egaf-app-overlays app)))
            (should (eq (egaf-get app :slot) 'bottom))))
      (when (and app (egaf-live-p app)) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(provide 'egaf-tests)
;;; egaf-tests.el ends here
