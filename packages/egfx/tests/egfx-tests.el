;;; egfx-tests.el --- Public-API acceptance tests for egfx -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Tests exclusively through `egfx''s public pure-Elisp API.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'egfx)

(defun egfx-test--solid-rgba (w h r g b &optional a)
  "Build a W x H unibyte RGBA8 pixel string filled with (R G B A)."
  (let* ((n (* w h))
         (buf (make-string (* n 4) 0))
         (av (or a 255)))
    (dotimes (i n)
      (let ((o (* i 4)))
        (aset buf o r)
        (aset buf (+ o 1) g)
        (aset buf (+ o 2) b)
        (aset buf (+ o 3) av)))
    buf))

(ert-deftest egfx-test-capabilities-and-availability ()
  (should (egfx-available-p 'mock))
  (should (egfx-available-p 'remote))
  (should (egfx-available-p 'ascii))
  (should (egfx-available-p 'halfblock))
  (should-not (egfx-available-p 'nonexistent-backend))
  (let ((caps (egfx-capabilities)))
    (should (plist-member caps :platform))
    (should (plist-member caps :display))
    (should (plist-member caps :gpu))
    (should (memq 'mock (plist-get caps :backends)))
    (should (memq 'remote (plist-get caps :backends)))
    (should (memq 'ascii (plist-get caps :backends)))
    (should (numberp (plist-get caps :scale-factor)))
    (should (> (plist-get caps :scale-factor) 0.0))))

(ert-deftest egfx-test-lifecycle-and-with-canvas ()
  (let ((captured nil))
    (egfx-with-canvas (cv :in 'detached :backend 'mock :background "#112233"
                          :opacity 0.9 :corner-radius 10 :z-index 2)
      (setq captured cv)
      (should (egfx-live-p cv))
      (let ((info (egfx-canvas-info cv)))
        (should (eq (plist-get info :live) t))
        (should (eq (plist-get info :backend) 'mock))
        (should (equal (plist-get info :background) "#112233"))
        (should (= (plist-get info :opacity) 0.9))
        (should (= (plist-get info :corner-radius) 10.0))
        (should (= (plist-get info :z-index) 2))))
    (should-not (egfx-live-p captured))
    ;; Idempotent close
    (should (egfx-close captured))))

(ert-deftest egfx-test-auto-pointer-and-emacs-keyboard ()
  (egfx-with-canvas (cv :in 'detached :backend 'mock)
    ;; Static canvas passes pointer through and keeps keyboard in Emacs.
    (let ((info (egfx-canvas-info cv)))
      (should (eq (plist-get info :pointer) 'pass-through))
      (should (eq (plist-get info :keyboard) 'emacs)))
    ;; Adding an item with :hover-style auto-upgrades pointer to hover.
    (egfx-add cv 'n1 :box :at '(10 10) :size '(80 40)
              :hover-style '(:fill "#223344"))
    (should (eq (plist-get (egfx-canvas-info cv) :pointer) 'hover))
    (should (eq (plist-get (egfx-canvas-info cv) :keyboard) 'emacs))
    ;; Adding :draggable auto-upgrades pointer to capture, keyboard STILL Emacs!
    (egfx-update cv 'n1 :draggable t)
    (should (eq (plist-get (egfx-canvas-info cv) :pointer) 'capture))
    (should (eq (plist-get (egfx-canvas-info cv) :keyboard) 'emacs))
    ;; Explicit :key-mode 'raw switches keyboard for real-time games.
    (egfx-configure cv :key-mode 'raw)
    (should (eq (plist-get (egfx-canvas-info cv) :keyboard) 'raw))
    ;; Validation rejects bad values.
    (should-error (egfx-configure cv :opacity 2.0))
    (should-error (egfx-configure cv :corner-radius -1))))

(ert-deftest egfx-test-mount-targets-refresh-and-kill-buffer-cleanup ()
  (let ((resized nil)
        (rect (list :x 20 :y 30 :w 320 :h 180 :visible t)))
    (egfx-with-canvas (cv :in (list :rect-fn (lambda () rect))
                          :backend 'mock
                          :on-resize (lambda (_c w h) (setq resized (cons w h))))
      (should (equal (egfx-canvas-size cv) '(320.0 . 180.0)))
      (should (equal resized '(320.0 . 180.0)))
      (setq rect (list :x 20 :y 30 :w 480 :h 260 :visible t))
      (egfx-refresh cv)
      (should (equal (egfx-canvas-size cv) '(480.0 . 260.0)))
      (should (equal resized '(480.0 . 260.0)))))
  ;; Inline `:in 'point' canvas closes automatically when buffer is killed.
  (let ((buf (generate-new-buffer " *egfx-inline-test*"))
        (cv nil))
    (with-current-buffer buf
      (setq cv (egfx-canvas :in 'point :columns 20 :rows 5 :backend 'mock))
      (should (egfx-live-p cv))
      (egfx-on-frame cv (lambda (_c _e _dt) nil) 30)
      (should (eq (plist-get (egfx-canvas-info cv) :animating) t)))
    (kill-buffer buf)
    (should-not (egfx-live-p cv))
    (should-not (plist-get (egfx-canvas-info cv) :animating)))
  ;; Atomic single-char pixel box (`:in 'point' & `:in overlay'): zero multi-line
  ;; space pollution, outside-only typing, live `egfx-configure' box resize,
  ;; clean programmatic removal, and instant auto-close on `Backspace' delete!
  (let ((buf (generate-new-buffer " *egfx-atomic-box-test*")))
    (unwind-protect
        (with-current-buffer buf
          (insert "Before\n")
          (let* ((pt (point))
                 (_ (insert "\nAfter\n"))
                 (base-str (buffer-string)))
            (goto-char pt)
            (let ((cv1 (egfx-canvas :in 'point :width 420 :height 180 :backend 'mock)))
              ;; Only 1 placeholder char inserted, covered by atomic `(space :width (420) :height (180))'
              (should (= (buffer-size) (1+ (length base-str))))
              (let ((ov (car (overlays-at pt))))
                (should (overlayp ov))
                (should (= (overlay-start ov) pt))
                (should (= (overlay-end ov) (1+ pt)))
                (should (equal (overlay-get ov 'display)
                               '(space :width (420) :height (180))))
                ;; Typing at `pt' (`front-advance = t') lands BEFORE the overlay, never inside/behind it
                (goto-char pt)
                (insert "L")
                (should (= (overlay-start ov) (1+ pt)))
                (should (= (overlay-end ov) (+ pt 2)))
                ;; Typing at `(overlay-end ov)' (`rear-advance = nil') lands AFTER the overlay
                (goto-char (overlay-end ov))
                (insert "R")
                (should (= (- (overlay-end ov) (overlay-start ov)) 1))
                ;; Dynamic `egfx-configure' updates the atomic pixel display box in lockstep
                (egfx-configure cv1 :width 500 :height 240)
                (should (equal (overlay-get ov 'display)
                               '(space :width (500) :height (240))))
                ;; Programmatic `egfx-close' removes the 1 placeholder char cleanly
                (delete-region (+ pt 2) (+ pt 3))
                (delete-region pt (1+ pt))
                (egfx-close cv1)
                (should (equal (buffer-string) base-str))))
            ;; Deleting the 1 placeholder char in the buffer evaporates the overlay
            ;; and synchronously auto-closes the canvas!
            (goto-char pt)
            (let ((cv2 (egfx-canvas :in 'point :width 300 :height 120 :backend 'mock)))
              (should (egfx-live-p cv2))
              (delete-region pt (1+ pt))
              (should-not (egfx-live-p cv2))
              (should (equal (buffer-string) base-str)))
            ;; Caller-provided `:in overlay' folds an existing block into a pixel box
            ;; and unfolds it back to plain text on `egfx-close' without deleting text!
            (goto-char pt)
            (insert "#+BEGIN_CARD\ndata\n#+END_CARD")
            (let* ((end-blk (point))
                   (uov (make-overlay pt end-blk buf t nil))
                   (cv3 (egfx-canvas :in uov :width 360 :height 140 :backend 'mock)))
              (should (equal (overlay-get uov 'display)
                             '(space :width (360) :height (140))))
              (egfx-close cv3)
              (should (null (overlay-get uov 'display)))
              (should (string-match-p "#\\+BEGIN_CARD\ndata\n#\\+END_CARD"
                                      (buffer-string)))
              (delete-overlay uov))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egfx-test-retained-items-connectors-and-batch ()
  (egfx-with-canvas (cv :in 'detached :backend 'mock :width 640 :height 400)
    (let ((before (plist-get (egfx-canvas-info cv) :frames)))
      ;; Batch coalesces multiple adds + connector into a single submit!
      (egfx-batch cv
        (egfx-add cv 'a :box :at '(20 40) :size '(140 60) :radius 8
                  :fill "#1e293b" :text "Parser" :draggable t)
        (egfx-add cv 'b :box :at '(280 120) :size '(140 60) :radius 8
                  :fill "#1e293b" :text "Layout" :draggable t)
        (egfx-connect cv 'e1 'a 'b :stroke "#38bdf8" :curve t :arrow t))
      (should (= (- (plist-get (egfx-canvas-info cv) :frames) before) 1))
      (should (= (plist-get (egfx-canvas-info cv) :item-count) 3))
      (let ((a-spec (egfx-get cv 'a)))
        (should (eq (plist-get a-spec :type) 'box))
        (should (= (plist-get a-spec :x) 20.0))
        (should (= (plist-get a-spec :w) 140.0)))
      ;; Update with :at shorthand moves item cleanly.
      (egfx-update cv 'a :at '(60 80))
      (should (= (plist-get (egfx-get cv 'a) :x) 60.0))
      (should (= (plist-get (egfx-get cv 'a) :y) 80.0))
      ;; Removing and clearing update item count.
      (egfx-remove cv 'e1)
      (should-not (egfx-get cv 'e1))
      (should (= (plist-get (egfx-canvas-info cv) :item-count) 2))
      (egfx-clear cv)
      (should (= (plist-get (egfx-canvas-info cv) :item-count) 0)))))

(ert-deftest egfx-test-camera-hit-test-and-logical-focus ()
  (let ((focus-log nil))
    (egfx-with-canvas (cv :in 'detached :backend 'mock :width 400 :height 300
                          :pan t :zoom t
                          :on-focus-change (lambda (ev)
                                             (push (plist-get ev :id) focus-log)))
      (egfx-batch cv
        (egfx-add cv 'back :box :at '(10 10) :size '(120 80) :z 1 :data 'b)
        (egfx-add cv 'front :box :at '(40 20) :size '(100 60) :z 5 :data 'f)
        (egfx-add cv 'dot :circle :at '(250 180) :radius 25 :z 2 :data 'd))
      ;; Overlap hit-test returns topmost first.
      (should (equal (egfx-hit-test cv 50 40) '(front back)))
      (should (equal (egfx-hit-test cv 250 180) '(dot)))
      (should (null (egfx-hit-test cv 390 290)))
      ;; Camera zoom & pan shift screen-to-world hit-testing.
      (egfx-camera cv :x 10 :y 10 :zoom 2.0)
      ;; World (50, 40) now appears at screen ((50-10)*2, (40-10)*2) = (80, 60).
      (should (equal (egfx-hit-test cv 80 60) '(front back)))
      ;; :center-on centers viewport on `dot' (250, 180) at zoom 1.0 -> cam (50, 30).
      (let ((cam (egfx-camera cv :zoom 1.0 :center-on 'dot)))
        (should (= (plist-get cam :x) 50.0))
        (should (= (plist-get cam :y) 30.0)))
      ;; Emacs logical focus cycles top-to-bottom, left-to-right.
      (should (null (egfx-focused cv)))
      (should (eq (egfx-focus-next cv) 'back))
      (should (eq (egfx-focused cv) 'back))
      (should (eq (egfx-focus-next cv) 'front))
      (should (eq (egfx-focus-next cv) 'dot))
      (should (eq (egfx-focus-next cv t) 'front))
      (should (equal (nreverse focus-log) '(back front dot front))))))

(ert-deftest egfx-test-animate-and-on-frame-lifecycle ()
  (let ((done-id nil))
    (egfx-with-canvas (cv :in 'detached :backend 'mock :width 300 :height 200)
      (egfx-add cv 'card :box :at '(10 20) :size '(100 50) :fill "#ff0000")
      ;; Shorthand :text / :image string args and scalar vs pair :size normalization.
      (egfx-add cv 'lbl :text "你好" :at '(10 20) :size 16 :color "#ffffff")
      (should (equal (plist-get (egfx-get cv 'lbl) :text) "你好"))
      (should (= (plist-get (egfx-get cv 'lbl) :size) 16))
      (egfx-add cv 'pic :image "/tmp/demo.png" :at '(0 0) :size '(120 80))
      (should (equal (plist-get (egfx-get cv 'pic) :file) "/tmp/demo.png"))
      (should (= (plist-get (egfx-get cv 'pic) :w) 120.0))
      ;; Zero-duration animation applies immediately and invokes :on-done.
      (egfx-animate cv 'card :at '(90 80) :fill "#00ff00" :duration 0
                    :on-done (lambda (_c id) (setq done-id id)))
      (should (eq done-id 'card))
      (should (= (plist-get (egfx-get cv 'card) :x) 90.0))
      (should (= (plist-get (egfx-get cv 'card) :y) 80.0))
      ;; Target-plist shorthand works identically to flat keyword arguments.
      (egfx-animate cv 'card '(:x 140 :y 60) :duration 0)
      (should (= (plist-get (egfx-get cv 'card) :x) 140.0))
      (should (= (plist-get (egfx-get cv 'card) :y) 60.0))
      ;; Timed animation starts loop and stops automatically when cancelled/cleared.
      (egfx-animate cv 'card :x 200 :duration 0.2 :easing 'spring)
      (should (eq (plist-get (egfx-canvas-info cv) :animating) t))
      (egfx-clear cv)
      (should-not (plist-get (egfx-canvas-info cv) :animating))
      ;; egfx-on-frame starts loop and returns to idle when cleared with nil.
      (egfx-on-frame cv (lambda (_c _e _dt) nil) 30)
      (should (eq (plist-get (egfx-canvas-info cv) :animating) t))
      (egfx-on-frame cv nil)
      (should-not (plist-get (egfx-canvas-info cv) :animating)))))

(ert-deftest egfx-test-draw-primitives-gradients-images-and-clip ()
  ;; Software fallback rasterizer checks exact pixel colors for primitives.
  (egfx-with-canvas (cv :in 'detached :backend 'ascii :width 40 :height 40)
    (egfx-draw cv
               '((:clear "#000000")
                 (:box :at (2 2) :size (16 16) :radius 4 :fill "#ff0000")
                 (:circle :at (30 10) :r 6 :fill "#00ff00")
                 (:triangle :p0 (4 36) :p1 (18 36) :p2 (11 22) :fill "#0000ff")
                 (:polygon :points ((22 22) (36 22) (36 36) (22 36))
                           :fill "#ffff00"
                           :gradient (:linear (22 22 36 22) :to "#00ffff"))
                 (:image :at (16 16) :size (8 8) :radius 2 :file "/tmp/nonexistent.png")
                 (:text :at (4 4) :text "HI" :size 8 :color "#ffffff")))
    (let ((rgba (egfx-snapshot cv :width 40 :height 40 :format 'rgba8)))
      (should (= (length rgba) (* 40 40 4)))
      ;; Inside red box at (10, 10)
      (let ((o (* (+ (* 10 40) 10) 4)))
        (should (> (aref rgba o) 200))
        (should (< (aref rgba (+ o 1)) 30)))
      ;; Inside green circle at (30, 10)
      (let ((o (* (+ (* 10 40) 30) 4)))
        (should (> (aref rgba (+ o 1)) 200))
        (should (< (aref rgba o) 30)))
      ;; Inside blue triangle at (11, 32)
      (let ((o (* (+ (* 32 40) 11) 4)))
        (should (> (aref rgba (+ o 2)) 200)))))
  ;; Unknown command signals error.
  (egfx-with-canvas (cv :in 'detached :backend 'mock)
    (should-error (egfx-draw cv '((:unknown-shape :x 1))))))

(ert-deftest egfx-test-pixels-and-snapshots ()
  (egfx-with-canvas (cv :in 'detached :backend 'halfblock :width 4 :height 4)
    (let* ((px (egfx-test--solid-rgba 4 4 250 120 40 255))
           (grid (egfx-present-pixels cv px 4 4 :format 'rgba8)))
      (should (stringp grid))
      (should (string-match-p "▀" grid))
      (let ((snap (egfx-snapshot cv :width 4 :height 4 :format 'rgba8)))
        (should (= (length snap) (* 4 4 4)))
        (should (= (aref snap 0) 250))
        (should (= (aref snap 1) 120))
        (should (= (aref snap 2) 40))))
    ;; Direct-file presentation also works on fallback backends.
    (let ((tmp (make-temp-file "egfx-px-" nil ".rgba")))
      (unwind-protect
          (progn
            (let ((coding-system-for-write 'no-conversion))
              (write-region (egfx-test--solid-rgba 4 4 30 90 210 255) nil tmp nil 'silent))
            (egfx-present-pixels cv nil 4 4 :format 'rgba8 :file tmp)
            (let ((snap (egfx-snapshot cv :width 4 :height 4 :format 'rgba8)))
              (should (= (length snap) (* 4 4 4)))
              (should (= (aref snap 0) 30))
              (should (= (aref snap 1) 90))
              (should (= (aref snap 2) 210))))
        (when (file-exists-p tmp) (delete-file tmp)))))
  ;; Kitty protocol fallback emits valid escape chunks + U+10EEEE grid.
  (let ((process-environment (cons "KITTY_WINDOW_ID=1" process-environment)))
    (egfx-with-canvas (cv :in 'detached :backend 'kitty :width 2 :height 2)
      (let* ((px (egfx-test--solid-rgba 2 2 10 200 50 255))
             (res (egfx-present-pixels cv px 2 2 :format 'rgba8)))
        (should (consp res))
        (should (string-match-p "\e_Ga=T,f=24" (car res)))
        (should (string-match-p (char-to-string #x10EEEE) (cdr res)))))))

(ert-deftest egfx-test-occlusion-detectors-and-holes ()
  (let* ((egfx-occlusion-detectors
          (list (lambda (_surf _frame)
                  '(:holes ((120 110 80 60))))))
         (rect '(:x 100 :y 100 :w 300 :h 200 :visible t)))
    (egfx-with-canvas (cv :in (list :rect-fn (lambda () rect))
                          :backend 'mock
                          :occlusion 'mask)
      (egfx-refresh cv)
      (let ((holes (plist-get (egfx-canvas-info cv) :holes)))
        (should (= (length holes) 1))
        (should (equal (car holes) '(20 10 80 60)))))))

(ert-deftest egfx-test-register-native-module ()
  (let ((caps (egfx-capabilities)))
    (if (plist-get caps :native-module-loaded)
        (let ((got nil))
          (should (egfx-register-native-module
                   (lambda (h) (setq got h) (user-ptrp h))))
          (should (user-ptrp got)))
      ;; Even without module on disk, non-function raises error.
      (should-error (egfx-register-native-module 123)))))

(ert-deftest egfx-test-multi-window-policies ()
  (egfx-with-canvas (cv :in 'detached :backend 'mock :multi-window 'active-only)
    (should (egfx-configure cv :multi-window 'mirror))
    (should (egfx-configure cv :multi-window 'hide-others))
    (should-error (egfx-configure cv :multi-window 'invalid-policy))))

(ert-deftest egfx-test-retained-scene-delta-and-metrics ()
  ;; Native/fallback text measurement returns positive logical metrics.
  (let ((m1 (egfx-measure-text "Hello World" :size 14 :font "sans"))
        (m2 (egfx-measure-text "你好世界 ETAF" :size 14 :font "sans" :weight 'bold)))
    (should (> (plist-get m1 :width) 20.0))
    (should (> (plist-get m1 :height) 10.0))
    (should (> (plist-get m2 :width) 20.0)))
  ;; Retained delta scene upsert/group/remove updates stats incrementally.
  (egfx-with-canvas (cv :in 'detached :backend 'mock :width 640 :height 480)
    (egfx-scene-apply
     cv '((:clear)
          (:bg "#0f172a")
          (:group 10 :parent 0 :z 0 :visible t :tx 0 :ty 20 :scale 1.0 :opacity 1.0)
          (:shadow 100 :group 10 :z 0 :order 1 :at (20 20) :size (200 80) :radius 12 :blur 14 :color "#00000055")
          (:box 101 :group 10 :z 0 :order 2 :at (20 20) :size (200 80) :radius 12 :fill "#1e293b")
          (:text 102 :group 10 :z 0 :order 3 :at (36 44) :text "Card 🎵" :size 14 :weight bold :color "#f8fafc")))
    (let ((st (egfx-scene-stats cv)))
      (should (= (plist-get st :items) 3))
      (should (= (plist-get st :groups) 1))
      (should (= (plist-get st :gen) 1)))
    ;; Incremental single-item update and removal.
    (egfx-scene-apply
     cv '((:box 101 :group 10 :z 0 :order 2 :at (20 20) :size (200 80) :radius 12 :fill "#334155")
          (:remove 100)))
    (let ((st (egfx-scene-stats cv)))
      (should (= (plist-get st :items) 2))
      (should (= (plist-get st :gen) 2)))
    (egfx-set-cursor cv 'hand)))

(ert-deftest egfx-test-native-call-and-container-capability ()
  (let ((caps (egfx-capabilities)))
    (should (plist-member caps :native-container)))
  (let ((called nil))
    (egfx-with-canvas (cv :in 'detached :backend 'mock
                          :native-renderer 'custom-test
                          :on-native-event (lambda (ev) (push ev called)))
      (should (eq (egfx-native-call cv 'ping "hello" 42) t))
      (should (egfx-configure cv :on-native-event nil)))
    ;; Calling on a closed canvas raises an error.
    (let ((closed nil))
      (egfx-with-canvas (cv :in 'detached :backend 'mock)
        (setq closed cv))
      (should-error (egfx-native-call closed 'ping)))))

(ert-deftest egfx-test-repeated-hit-test-and-z-reorder ()
  ;; Repeated hit-tests must never corrupt cached painter order, and updating :z
  ;; must immediately reorder hit-test results.
  (egfx-with-canvas (cv :in 'detached :backend 'mock :width 300 :height 200)
    (egfx-batch cv
      (egfx-add cv 'low :box :at '(10 10) :size '(100 100) :z 1 :data 'l)
      (egfx-add cv 'mid :box :at '(10 10) :size '(100 100) :z 2 :data 'm)
      (egfx-add cv 'top :box :at '(10 10) :size '(100 100) :z 3 :data 't))
    (dotimes (_ 3)
      (should (equal (egfx-hit-test cv 50 50) '(top mid low))))
    (egfx-update cv 'low :z 10)
    (should (equal (egfx-hit-test cv 50 50) '(low top mid)))
    (egfx-remove cv 'top)
    (should (equal (egfx-hit-test cv 50 50) '(low mid)))))

(ert-deftest egfx-test-batch-deferred-pointer-sync ()
  ;; Large batch adding mixed static and interactive items coalesces into 1 frame
  ;; and upgrades pointer mode once on batch exit.
  (egfx-with-canvas (cv :in 'detached :backend 'mock :width 400 :height 300)
    (should (eq (plist-get (egfx-canvas-info cv) :pointer) 'pass-through))
    (let ((before (plist-get (egfx-canvas-info cv) :frames)))
      (egfx-batch cv
        (dotimes (i 120)
          (egfx-add cv (intern (format "n-%d" i)) :box
                    :at (list (* (% i 12) 20) (* (/ i 12) 20))
                    :size '(16 16) :fill "#334155"))
        (egfx-add cv 'drag-node :circle :cx 200 :cy 150 :r 18 :draggable t))
      (should (= (- (plist-get (egfx-canvas-info cv) :frames) before) 1))
      (should (eq (plist-get (egfx-canvas-info cv) :pointer) 'capture))
      (should (equal (egfx-hit-test cv 200 150) '(drag-node))))))

(ert-deftest egfx-test-concave-polygon-triangulation-and-winding ()
  ;; Concave L-shape must fill both arms and leave the concave cutout unfilled,
  ;; regardless of CW or CCW vertex order.
  (let ((l-cw '((4 4) (36 4) (36 14) (14 14) (14 36) (4 36)))
        (l-ccw (reverse '((4 4) (36 4) (36 14) (14 14) (14 36) (4 36)))))
    (dolist (pts (list l-cw l-ccw))
      (egfx-with-canvas (cv :in 'detached :backend 'ascii :width 40 :height 40)
        (egfx-draw cv (list '(:clear "#000000")
                            (list :polygon :points pts :fill "#ff0000")))
        (let ((rgba (egfx-snapshot cv :width 40 :height 40 :format 'rgba8)))
          ;; Top horizontal arm (28, 9) -> red
          (should (> (aref rgba (* (+ (* 9 40) 28) 4)) 200))
          ;; Left vertical arm (9, 28) -> red
          (should (> (aref rgba (* (+ (* 28 40) 9) 4)) 200))
          ;; Concave cutout (28, 28) -> black background
          (should (< (aref rgba (* (+ (* 28 40) 28) 4)) 30)))))))

(ert-deftest egfx-test-styled-text-arcs-and-region-anchor ()
  ;; Styled text, UTF-8/emoji, and :end / negative :sweep arcs work across
  ;; both declarative draw and retained scene protocols.
  (egfx-with-canvas (cv :in 'detached :backend 'mock :width 400 :height 300)
    (should (egfx-draw cv
                       '((:clear "#0f172a")
                         (:arc :cx 80 :cy 80 :r 40 :inner-r 20 :start 90 :end 270 :fill "#38bdf8")
                         (:pie :cx 200 :cy 80 :r 40 :start 180 :sweep -90 :fill "#f43f5e")
                         (:text :at (20 180) :text "Hello 中文 🚀" :size 16
                                :weight bold :italic t :underline t :color "#f8fafc"))))
    (should (egfx-scene-apply
             cv '((:clear)
                  (:arc 1 :cx 80 :cy 80 :r 40 :inner-r 20 :start 90 :end 270 :fill "#38bdf8")
                  (:pie 2 :cx 200 :cy 80 :r 40 :start 180 :sweep -90 :fill "#f43f5e")
                  (:text 3 :at (20 180) :text "Hello 中文 🚀" :size 16
                         :weight bold :italic t :color "#f8fafc"))))
    (should (= (plist-get (egfx-scene-stats cv) :items) 3)))
  ;; Capabilities & doctor report native module diagnostics cleanly.
  (let ((caps (egfx-doctor)))
    (should (plist-member caps :native-module-error)))
  ;; Region anchor creates, refreshes, installs minibuffer resize hooks, and cleans up.
  (let ((buf (generate-new-buffer " *egfx-region-test*"))
        (setup-before (length minibuffer-setup-hook))
        (exit-before (length minibuffer-exit-hook)))
    (unwind-protect
        (with-current-buffer buf
          (insert "0123456789\nabcdefghij\n")
          (egfx-with-canvas (cv :in (list buf 1 11) :backend 'mock)
            (should (egfx-live-p cv))
            (should (egfx-refresh cv))
            (should (> (length minibuffer-setup-hook) setup-before))
            (should (> (length minibuffer-exit-hook) exit-before))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))
    (should (= (length minibuffer-setup-hook) setup-before))
    (should (= (length minibuffer-exit-hook) exit-before))))

(ert-deftest egfx-test-raw-key-capture-and-pixel-present-modes ()
  ;; :key-mode 'raw automatically enables pointer capture for click-to-focus,
  ;; and :fit / :pixel-filter validate, expose via egfx-canvas-info, and update live.
  (egfx-with-canvas (cv :in 'detached :backend 'mock :width 320 :height 240
                        :key-mode 'raw :pacing 'vsync :fps 120
                        :fit 'contain :pixel-filter 'nearest)
    (let ((info (egfx-canvas-info cv)))
      (should (eq (plist-get info :keyboard) 'raw))
      (should (eq (plist-get info :pointer) 'capture))
      (should (eq (plist-get info :pacing) 'vsync))
      (should (= (plist-get info :fps) 120.0))
      (should (eq (plist-get info :fit) 'contain))
      (should (eq (plist-get info :pixel-filter) 'nearest)))
    (egfx-configure cv :pacing 'on-demand :fps 60 :fit 'integer :pixel-filter 'linear :key-mode 'emacs)
    (let ((info (egfx-canvas-info cv)))
      (should (eq (plist-get info :keyboard) 'emacs))
      (should (eq (plist-get info :pointer) 'pass-through))
      (should (eq (plist-get info :pacing) 'on-demand))
      (should (= (plist-get info :fps) 60.0))
      (should (eq (plist-get info :fit) 'integer))
      (should (eq (plist-get info :pixel-filter) 'linear)))
    (should-error (egfx-configure cv :pacing 'bogus) :type 'user-error)
    (should-error (egfx-configure cv :fps 0) :type 'user-error)
    (should-error (egfx-configure cv :fit 'stretch) :type 'user-error)
    (should-error (egfx-configure cv :pixel-filter 'cubic) :type 'user-error))
  (should-error (egfx-canvas :in 'detached :backend 'mock :fit 'invalid)
                :type 'user-error)
  (should-error (egfx-canvas :in 'detached :backend 'mock :pixel-filter 'invalid)
                :type 'user-error))

(ert-deftest egfx-test-pointer-lock-and-gamepad-api ()
  ;; :pointer-lock switches native pointer routing to `lock', and toggles cleanly
  ;; via egfx-configure; capabilities expose :pointer-lock and :gamepad; and
  ;; egfx-gamepads returns a well-formed list.
  (let ((caps (egfx-capabilities)))
    (should (plist-member caps :pointer-lock))
    (should (plist-member caps :gamepad)))
  (should (listp (egfx-gamepads)))
  (let ((gp-events nil)
        (hover-events nil))
    (egfx-with-canvas (cv :in 'detached :backend 'mock :width 320 :height 240
                          :key-mode 'raw :pointer-lock t
                          :on-hover (lambda (ev) (push ev hover-events))
                          :on-gamepad (lambda (ev) (push ev gp-events)))
      (let ((info (egfx-canvas-info cv)))
        (should (eq (plist-get info :pointer) 'lock))
        (should (eq (plist-get info :keyboard) 'raw)))
      (egfx-configure cv :pointer-lock nil)
      (should (eq (plist-get (egfx-canvas-info cv) :pointer) 'capture))
      (egfx-configure cv :key-mode 'emacs :on-hover nil)
      (should (eq (plist-get (egfx-canvas-info cv) :pointer) 'pass-through))
      (egfx-configure cv :pointer-lock t)
      (should (eq (plist-get (egfx-canvas-info cv) :pointer) 'lock)))))

(ert-deftest egfx-test-native-install-catalog-and-urls ()
  ;; Prebuilt native module catalog, platform detection, cache dir, and release URLs.
  (should (assq 'egfx egfx-native-release-catalog))
  (should (assq 'egfx-audio egfx-native-release-catalog))
  (should (assq 'egfx-wgpu egfx-native-release-catalog))
  (should (assq 'egfx-retro egfx-native-release-catalog))
  (should (assq 'egfx-doom egfx-native-release-catalog))
  (should (assq 'egfx-tyrian egfx-native-release-catalog))
  (should (assq 'egfx-bevy egfx-native-release-catalog))
  (should (equal (egfx-native-platform 'darwin "aarch64-apple-darwin23") "darwin-arm64"))
  (should (equal (egfx-native-platform 'darwin "x86_64-apple-darwin23") "darwin-x86_64"))
  (should (equal (egfx-native-platform 'windows-nt "x86_64-w64-mingw32") "windows-x86_64"))
  (should (equal (egfx-native-platform 'gnu/linux "x86_64-pc-linux-gnu") "linux-x86_64"))
  (should (string-suffix-p "emacs-gfx/native" (egfx-native-cache-dir)))
  (should (equal (egfx-native-module-url 'egfx "darwin-arm64")
                 "https://github.com/emacs-gfx/egfx/releases/download/native-v3/egfx-core-v3-darwin-arm64.dylib"))
  (should (equal (egfx-native-module-url 'egfx-doom "windows-x86_64")
                 "https://github.com/emacs-gfx/egfx-games/releases/download/native-v1/egfx-doom-native-v1-windows-x86_64.dll"))
  (should (equal (egfx-native-module-url 'egfx-wgpu "linux-x86_64")
                 "https://github.com/emacs-gfx/egfx-wgpu/releases/download/native-v2/egfx-wgpu-native-v2-linux-x86_64.so"))
  (should-error (egfx-native-module-url 'nonexistent-module) :type 'user-error))

(ert-deftest egfx-test-grab-focus-safe-on-mock ()
  ;; egfx-grab-focus is a generic OS focus primitive safe on mock canvases.
  (egfx-with-canvas (cv :in 'detached :backend 'mock :key-mode 'raw)
    (should-not (egfx-grab-focus cv))
    (should-not (egfx-grab-focus cv t))))

(ert-deftest egfx-test-hid-keymap-round-trip ()
  ;; Canonical USB HID keycode <-> symbol round-trip across letters, digits,
  ;; whitespace/editing, all 11 punctuation keys, F-keys, nav, and modifiers.
  (let ((pairs
         '((4 . a) (5 . b) (6 . c) (7 . d) (8 . e) (9 . f) (10 . g) (11 . h)
           (12 . i) (13 . j) (14 . k) (15 . l) (16 . m) (17 . n) (18 . o)
           (19 . p) (20 . q) (21 . r) (22 . s) (23 . t) (24 . u) (25 . v)
           (26 . w) (27 . x) (28 . y) (29 . z)
           (30 . \1) (31 . \2) (32 . \3) (33 . \4) (34 . \5)
           (35 . \6) (36 . \7) (37 . \8) (38 . \9) (39 . \0)
           (40 . return) (41 . escape) (42 . backspace) (43 . tab) (44 . space)
           (45 . minus) (46 . equal) (47 . lbracket) (48 . rbracket) (49 . backslash)
           (51 . semicolon) (52 . apostrophe) (53 . grave)
           (54 . comma) (55 . period) (56 . slash)
           (58 . f1) (59 . f2) (60 . f3) (61 . f4) (62 . f5) (63 . f6)
           (64 . f7) (65 . f8) (66 . f9) (67 . f10) (68 . f11) (69 . f12)
           (73 . insert) (74 . home) (75 . pageup) (76 . delete)
           (77 . end) (78 . pagedown)
           (79 . right) (80 . left) (81 . down) (82 . up)
           (224 . lctrl) (225 . lshift) (226 . lalt) (227 . lsuper)
           (228 . rctrl) (229 . rshift) (230 . ralt) (231 . rsuper))))
    (dolist (pair pairs)
      (should (eq (egfx-hid-key-name (car pair)) (cdr pair)))
      (should (eql (egfx-hid-code (cdr pair)) (car pair))))
    ;; 1-char string convenience and unknown inputs
    (should (eql (egfx-hid-code "a") 4))
    (should (eql (egfx-hid-code "1") 30))
    (should (eql (egfx-hid-code "0") 39))
    (should-not (egfx-hid-code 'unknown-key))
    (should-not (egfx-hid-code 1))
    (should-not (egfx-hid-key-name 9999))))

(ert-deftest egfx-test-native-find-module-cache-and-loader ()
  ;; Unified native module discovery finds cached binaries under XDG_CACHE_HOME
  ;; for all catalog packages (including egfx-wgpu v2!) and respects precedence.
  (let* ((tmp-xdg (make-temp-file "egfx-xdg-" t))
         (empty-root (make-temp-file "egfx-empty-root-" t))
         (local-root (make-temp-file "egfx-local-root-" t))
         (explicit (make-temp-file "egfx-explicit-" nil ".bin"))
         (ext (pcase system-type ('darwin "dylib") ('windows-nt "dll") (_ "so")))
         (process-environment
          (cons (concat "XDG_CACHE_HOME=" tmp-xdg) process-environment))
         (cases
          '((egfx         "3" "egfx-core")
            (egfx-wgpu    "2" "egfx-wgpu-native")
            (egfx-audio   "1" "egfx-audio-native")
            (egfx-browser "2" "egfx-browser-webview")
            (egfx-retro   "1" "egfx-retro-native")
            (egfx-doom    "1" "egfx-doom-native")
            (egfx-tyrian  "1" "egfx-tyrian-native")
            (egfx-bevy    "1" "egfx-bevy-native"))))
    (unwind-protect
        (progn
          (dolist (c cases)
            (pcase-let* ((`(,pkg ,ver ,mod) c)
                         (dir (expand-file-name
                               (format "emacs-gfx/native/%s/%s" pkg ver) tmp-xdg))
                         (path (expand-file-name (format "%s.%s" mod ext) dir)))
              (make-directory dir t)
              (write-region "stub" nil path nil 'silent)
              (should (equal (egfx-native-find-module pkg nil empty-root) path))
              (should (equal (egfx-native-find-module (symbol-name pkg) nil empty-root) path))))
          ;; Precedence: explicit-file > <root-dir>/native/<mod>.<ext> > cache
          (let* ((local-dir (expand-file-name "native" local-root))
                 (local-bin (expand-file-name (format "egfx-wgpu-native.%s" ext) local-dir)))
            (make-directory local-dir t)
            (write-region "local" nil local-bin nil 'silent)
            (should (equal (egfx-native-find-module 'egfx-wgpu explicit local-root) explicit))
            (should (equal (egfx-native-find-module 'egfx-wgpu nil local-root) local-bin)))
          ;; Loader respects :check-fn when already loaded and reports errors when missing
          (let ((egfx-native-release-catalog
                 (cons '(egfx-test-probe :module "egfx-probe-mod" :version "1" :repo "emacs-gfx/test")
                       egfx-native-release-catalog)))
            (let ((miss (egfx-load-native-module 'egfx-test-probe :root-dir empty-root)))
              (should-not (plist-get miss :ok))
              (should (stringp (plist-get miss :error))))
            (let ((hit (egfx-load-native-module 'egfx-test-probe
                                                :root-dir empty-root
                                                :check-fn (lambda () t))))
              (should (eq (plist-get hit :ok) t))
              (should (plist-get hit :path))
              (should-not (plist-get hit :error)))))
      (ignore-errors (delete-file explicit))
      (ignore-errors (delete-directory tmp-xdg t))
      (ignore-errors (delete-directory empty-root t))
      (ignore-errors (delete-directory local-root t)))))

(ert-deftest egfx-test-install-native-sha256-and-mirrors ()
  ;; Multi-mirror fallback from bundled native/manifest.json, SHA-256 verification
  ;; (success + mismatch deletes file and signals egfx-error), and install-all.
  (let* ((tmp-xdg (make-temp-file "egfx-inst-xdg-" t))
         (tmp-pkg (make-temp-file "egfx-inst-pkg-" t))
         (payload (expand-file-name "fake-module.bin" tmp-pkg))
         (missing (expand-file-name "does-not-exist.bin" tmp-pkg))
         (plat (egfx-native-platform))
         (ext (pcase system-type ('darwin "dylib") ('windows-nt "dll") (_ "so")))
         (process-environment
          (cons (concat "XDG_CACHE_HOME=" tmp-xdg) process-environment))
         (load-path (cons tmp-pkg load-path))
         (egfx-native-release-catalog
          '((egfx-test-ok   :module "egfx-test-ok-native"   :version "1" :repo "emacs-gfx/test")
            (egfx-test-fail :module "egfx-test-fail-native" :version "1" :repo "emacs-gfx/test"))))
    (unwind-protect
        (let ((good-sha nil)
              (bad-sha (make-string 64 ?0)))
          (let ((coding-system-for-write 'no-conversion))
            (write-region "fake-binary-payload-for-sha256-check" nil payload nil 'silent))
          (setq good-sha
                (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (insert-file-contents-literally payload)
                  (secure-hash 'sha256 (current-buffer))))
          ;; Fake package + bundled native/manifest.json with dead mirror #1 + valid mirror #2
          (let* ((to-file-uri (lambda (p)
                                (if (string-prefix-p "/" p)
                                    (concat "file://" p)
                                  (concat "file:///" p))))
                 (missing-uri (funcall to-file-uri missing))
                 (payload-uri (funcall to-file-uri payload)))
            (write-region "(provide 'egfx-test-ok)\n" nil
                          (expand-file-name "egfx-test-ok.el" tmp-pkg) nil 'silent)
            (make-directory (expand-file-name "native" tmp-pkg) t)
            (write-region
             (format (concat "{\"schema\":1,\"package\":\"egfx-test-ok\","
                             "\"modules\":[{\"name\":\"egfx-test-ok-native\",\"version\":\"1\","
                             "\"platforms\":{\"%s\":{\"urls\":[\"%s\",\"%s\"],"
                             "\"sha256\":\"%s\"}}}]}")
                     plat missing-uri payload-uri good-sha)
             nil (expand-file-name "native/manifest.json" tmp-pkg) nil 'silent)
            (cl-letf (((symbol-function 'egfx-native-module-url)
                       (lambda (pkg &optional _plat)
                         (if (eq (if (stringp pkg) (intern pkg) pkg) 'egfx-test-ok)
                             payload-uri
                           missing-uri))))
              ;; Matching SHA-256 succeeds after falling back from mirror #1 to mirror #2
              (let ((dest (egfx-install-native 'egfx-test-ok t)))
                (should (file-exists-p dest))
                (should (string-suffix-p
                         (format "egfx-test-ok/1/egfx-test-ok-native.%s" ext) dest))
                ;; Mismatched SHA-256 signals egfx-error with URL context, cleans staging
                ;; file, and preserves any previously valid installed binary.
                (let ((err (should-error (egfx-install-native 'egfx-test-ok t bad-sha)
                                         :type 'egfx-error)))
                  (should (string-match-p "SHA-256 mismatch" (error-message-string err)))
                  (should (string-match-p "from file://" (error-message-string err))))
                (should (file-exists-p dest))
                (should-not (file-exists-p (concat dest ".part")))
                ;; When no prior binary exists, a SHA-256 mismatch leaves dest absent.
                (delete-file dest)
                (should-error (egfx-install-native 'egfx-test-ok t bad-sha)
                              :type 'egfx-error)
                (should-not (file-exists-p dest))
                (should-not (file-exists-p (concat dest ".part"))))
              ;; Locked-target overwrite (Windows loaded DLL): direct rename fails with
              ;; permission error, fallback renames old target aside and swaps new file in.
              (let* ((dest (egfx-install-native 'egfx-test-ok t))
                     (stale (concat dest ".old.999-1"))
                     (real-rename (symbol-function 'rename-file))
                     (blocked-once nil)
                     (moved-aside nil))
                (write-region "stale" nil stale nil 'silent)
                (should (file-exists-p stale))
                (cl-letf (((symbol-function 'rename-file)
                           (lambda (from to &optional ok-if-already-exists)
                             (cond
                              ((and (not blocked-once)
                                    (equal to dest)
                                    (file-exists-p dest)
                                    (string-suffix-p ".part" from))
                               (setq blocked-once t)
                               (signal 'file-error (list "Renaming" "Permission denied" from to)))
                              ((and (equal from dest)
                                    (string-search ".old." to))
                               (setq moved-aside to)
                               (funcall real-rename from to ok-if-already-exists))
                              (t
                               (funcall real-rename from to ok-if-already-exists))))))
                  (let ((new-dest (egfx-install-native 'egfx-test-ok t)))
                    (should (equal new-dest dest))
                    (should blocked-once)
                    (should moved-aside)
                    (should (file-exists-p dest))
                    (should-not (file-exists-p stale))
                    (should-not (file-exists-p (concat dest ".part"))))))
              ;; egfx-install-all-native installs ok package and records failure without aborting
              (let ((summary (egfx-install-all-native t)))
                (should (assq 'egfx-test-ok (plist-get summary :installed)))
                (should (file-exists-p (cdr (assq 'egfx-test-ok (plist-get summary :installed)))))
                (should (assq 'egfx-test-fail (plist-get summary :failed)))))))
      (ignore-errors (delete-directory tmp-xdg t))
      (ignore-errors (delete-directory tmp-pkg t)))))

(ert-deftest egfx-test-with-sync-inhibited-and-reentry ()
  ;; Coalescing multiple sync triggers into 1 pass on outermost exit, nesting,
  ;; unwind-protect recovery on error, bounded 1 follow-up pass on re-entry,
  ;; and window-buffer-change-functions hook lifecycle.
  (let ((sync-count 0)
        (rect (list :x 0 :y 0 :w 120 :h 80 :visible t)))
    (egfx-with-canvas (cv :in (list :rect-fn (lambda () rect)) :backend 'mock)
      (should (egfx-live-p cv))
      ;; Sync hooks use window-buffer-change-functions, not buffer-list-update-hook.
      (should (memq 'egfx--hook-sync-all window-buffer-change-functions))
      (should-not (memq 'egfx--hook-sync-all buffer-list-update-hook))
      (let ((egfx-occlusion-detectors
             (list (lambda (_surf _frame)
                     (cl-incf sync-count)
                     nil))))
        ;; 1. Multiple triggers inside body coalesce into 1 sync on exit.
        (setq sync-count 0)
        (should (equal 'ok
                       (egfx-with-sync-inhibited
                         (egfx-refresh)
                         (egfx-refresh)
                         (egfx-refresh)
                         (should (= sync-count 0))
                         'ok)))
        (should (= sync-count 1))

        ;; 2. Nested inhibition defers flush until outermost form exits.
        (setq sync-count 0)
        (egfx-with-sync-inhibited
          (egfx-with-sync-inhibited
            (egfx-refresh)
            (egfx-refresh)
            (should (= sync-count 0)))
          (should (= sync-count 0))
          (egfx-refresh)
          (should (= sync-count 0)))
        (should (= sync-count 1))

        ;; 3. Clean body with zero triggers performs zero syncs on exit.
        (setq sync-count 0)
        (should (= 42 (egfx-with-sync-inhibited (+ 40 2))))
        (should (= sync-count 0))

        ;; 4. Non-local error exit flushes coalesced sync and restores depth.
        (setq sync-count 0)
        (should-error
         (egfx-with-sync-inhibited
           (egfx-refresh)
           (egfx-refresh)
           (should (= sync-count 0))
           (error "simulated failure")))
        (should (= sync-count 1))
        (egfx-refresh)
        (should (= sync-count 2)))

      ;; 5. Re-entrant refresh inside an active sync runs 1 bounded follow-up pass.
      (setq sync-count 0)
      (let ((egfx-occlusion-detectors
             (list (lambda (_surf _frame)
                     (cl-incf sync-count)
                     ;; Re-trigger on every pass; must stop after 1 follow-up (total 2).
                     (egfx-refresh)
                     nil))))
        (egfx-refresh)
        (should (= sync-count 2))))
    ;; Hooks are cleanly removed once the last attached canvas closes.
    (should-not (memq 'egfx--hook-sync-all window-buffer-change-functions))))

(ert-deftest egfx-test-grab-focus-native-container ()
  ;; `egfx-grab-focus' accepts `native-container' canvases for both grab and
  ;; release, and `minibuffer-setup-hook' releases OS focus back to Emacs.
  (let ((fake-handle (list 'fake-native-container))
        (rect (list :x 0 :y 0 :w 200 :h 120 :visible t))
        (focus-calls nil))
    (cl-letf (((symbol-function 'egfx-available-p)
               (lambda (backend &optional _frame)
                 (memq backend '(native-container mock))))
              ((symbol-function 'egfx--native-surface-create)
               (lambda (&rest _args) fake-handle))
              ((symbol-function 'egfx--native-surface-configure)
               (lambda (&rest _args) t))
              ((symbol-function 'egfx--native-surface-destroy)
               (lambda (&rest _args) t))
              ((symbol-function 'egfx--native-surface-poll-events)
               (lambda (&rest _args) nil))
              ((symbol-function 'egfx--native-surface-frame-count)
               (lambda (&rest _args) 0))
              ((symbol-function 'egfx--native-surface-call)
               (lambda (&rest _args) t))
              ((symbol-function 'egfx--native-surface-set-focus)
               (lambda (handle focused)
                 (push (cons handle focused) focus-calls)
                 t)))
      (egfx-with-canvas (cv :in (list :rect-fn (lambda () rect))
                            :backend 'native-container)
        (should (eq (plist-get (egfx-canvas-info cv) :backend)
                    'native-container))
        (should (eq (egfx-grab-focus cv) t))
        (should (equal (car focus-calls) (cons fake-handle t)))
        (should (eq (egfx-grab-focus cv t) t))
        (should (equal (car focus-calls) (cons fake-handle nil)))
        ;; Entering minibuffer releases focus without stealing Emacs focus.
        (setq focus-calls nil)
        (with-temp-buffer
          (run-hooks 'minibuffer-setup-hook))
        (should (equal focus-calls (list (cons fake-handle nil)))))
      ;; Non-native backends do not dispatch native focus calls.
      (setq focus-calls nil)
      (egfx-with-canvas (mcv :in 'detached :backend 'mock)
        (should-not (egfx-grab-focus mcv))
        (should-not (egfx-grab-focus mcv t))
        (should-not focus-calls)))))

(ert-deftest egfx-test-package-manager-lifecycle ()
  (let* ((tmp (make-temp-file "egfx-pkgmgr-" t))
         (archive-dir (expand-file-name "archive" tmp))
         (elpa-dir (expand-file-name "elpa" tmp))
         (cache-dir (expand-file-name "cache" tmp))
         (nat-dir (expand-file-name "native-mirror" tmp))
         (plat (egfx-native-platform))
         (ext (cond ((string-prefix-p "darwin-" plat) ".dylib")
                    ((string-prefix-p "windows-" plat) ".dll")
                    (t ".so")))
         (nat-bin (expand-file-name (format "egfx-audio-native-v1-%s%s" plat ext) nat-dir))
         (nat-payload "FAKE-EGFX-AUDIO-NATIVE-BINARY-V1")
         (package-user-dir elpa-dir)
         (package-archives nil)
         (package-alist nil)
         (package-archive-contents nil)
         (package-selected-packages nil)
         (package-check-signature nil)
         (package--initialized nil)
         (load-path (copy-sequence load-path))
         (egfx-install-archive-url archive-dir)
         (egfx-install-auto-native nil)
         (egfx-install-native-url nat-dir)
         (process-environment (cons (concat "XDG_CACHE_HOME=" cache-dir)
                                    process-environment)))
    (unwind-protect
        (progn
          (make-directory archive-dir t)
          (make-directory elpa-dir t)
          (make-directory nat-dir t)
          ;; Create minimal local ELPA packages for `egfx' (0.1.0) and `egfx-audio' (0.1.0 & 0.2.0)
          (with-temp-file (expand-file-name "egfx-0.1.0.el" archive-dir)
            (insert ";;; egfx.el --- Stub egfx -*- lexical-binding: t; -*-\n"
                    ";; Version: 0.1.0\n"
                    ";; Package-Requires: ((emacs \"29.1\"))\n"
                    "(provide 'egfx)\n;;; egfx.el ends here\n"))
          (with-temp-file (expand-file-name "egfx-audio-0.1.0.el" archive-dir)
            (insert ";;; egfx-audio.el --- Stub audio -*- lexical-binding: t; -*-\n"
                    ";; Version: 0.1.0\n"
                    ";; Package-Requires: ((emacs \"29.1\") (egfx \"0.1.0\"))\n"
                    "(provide 'egfx-audio)\n;;; egfx-audio.el ends here\n"))
          (with-temp-file (expand-file-name "archive-contents" archive-dir)
            (insert "(1\n"
                    " (egfx . [(0 1 0) ((emacs (29 1))) \"Stub egfx\" single nil])\n"
                    " (egfx-audio . [(0 1 0) ((emacs (29 1)) (egfx (0 1 0))) \"Stub audio\" single nil])\n"
                    ")\n"))
          (with-temp-file (expand-file-name "manifest.json" archive-dir)
            (insert (json-encode
                     `((schema . 1)
                       (packages . [((name . "egfx")
                                     (version . "0.1.0")
                                     (updated . "2026-12-07T08:00:00Z")
                                     (commit . "111111111111aaaa"))
                                    ((name . "egfx-audio")
                                     (version . "0.1.0")
                                     (updated . "2026-12-08T12:15:00Z")
                                     (commit . "ae18166abcdef012"))])))))
          ;; Create a fake local native binary in mirror dir
          (let ((coding-system-for-write 'binary))
            (with-temp-file nat-bin
              (set-buffer-multibyte nil)
              (insert nat-payload)))

          ;; 1. `egfx-install-ensure' installs missing target + dependencies and caches manifest
          (let ((res (egfx-install-ensure '(egfx-audio))))
            (should (equal (plist-get res :installed) '(egfx-audio)))
            (should (null (plist-get res :already)))
            (should (package-installed-p 'egfx))
            (should (package-installed-p 'egfx-audio))
            (should (file-exists-p (expand-file-name "archives/egfx/manifest.json" elpa-dir)))
            (let ((st (egfx-install-status 'egfx-audio)))
              (should (equal (plist-get st :updated) "2026-12-08T12:15:00Z"))
              (should (equal (plist-get st :commit) "ae18166abcdef012"))))

          ;; 2. Second `egfx-install-ensure' performs ZERO archive refresh when already installed
          (let ((refreshed nil))
            (cl-letf (((symbol-function 'package-refresh-contents)
                       (lambda (&rest _args) (setq refreshed t))))
              (let ((res2 (egfx-install-ensure 'egfx-audio)))
                (should-not refreshed)
                (should (null (plist-get res2 :installed)))
                (should (equal (plist-get res2 :already) '(egfx-audio))))))

          ;; 3. `egfx-install-native-url' mirror override downloads into cache
          (let* ((want-sha (with-temp-buffer
                             (set-buffer-multibyte nil)
                             (insert nat-payload)
                             (secure-hash 'sha256 (current-buffer))))
                 (dest (egfx-install-native 'egfx-audio t want-sha)))
            (should (file-exists-p dest))
            (should (eq (plist-get (egfx-install-status 'egfx-audio) :native) 'ready)))

          ;; 4. `egfx-install-update' upgrades 0.1.0 -> 0.2.0 cleanly
          (with-temp-file (expand-file-name "egfx-audio-0.2.0.el" archive-dir)
            (insert ";;; egfx-audio.el --- Stub audio v2 -*- lexical-binding: t; -*-\n"
                    ";; Version: 0.2.0\n"
                    ";; Package-Requires: ((emacs \"29.1\") (egfx \"0.1.0\"))\n"
                    "(provide 'egfx-audio)\n;;; egfx-audio.el ends here\n"))
          (with-temp-file (expand-file-name "archive-contents" archive-dir)
            (insert "(1\n"
                    " (egfx . [(0 1 0) ((emacs (29 1))) \"Stub egfx\" single nil])\n"
                    " (egfx-audio . [(0 2 0) ((emacs (29 1)) (egfx (0 1 0))) \"Stub audio v2\" single nil])\n"
                    ")\n"))
          (let ((ures (egfx-install-update 'egfx-audio)))
            (should (equal (plist-get ures :updated) '(egfx-audio)))
            (should (equal (plist-get (egfx-install-status 'egfx-audio) :installed) "0.2.0")))

          ;; 4b. Outdated native cache detection + selective SHA-256 refresh via `egfx-install-update'
          (let* ((audio-lib (locate-library "egfx-audio"))
                 (audio-dir (and audio-lib (file-name-directory audio-lib)))
                 (nat-payload-v2 "FAKE-EGFX-AUDIO-NATIVE-BINARY-V2")
                 (sha-v2 (with-temp-buffer
                           (set-buffer-multibyte nil)
                           (insert nat-payload-v2)
                           (secure-hash 'sha256 (current-buffer)))))
            (should (and audio-dir (file-in-directory-p audio-dir elpa-dir)))
            (make-directory (expand-file-name "native" audio-dir) t)
            (with-temp-file (expand-file-name "native/manifest.json" audio-dir)
              (insert (json-encode
                       `((modules . [((name . "egfx-audio-native")
                                      (platforms . ((,(intern plat) . ((sha256 . ,sha-v2))))))])))))
            ;; Cached V1 binary now mismatches V2 manifest -> reported as `outdated'
            (let ((st-out (egfx-install-status 'egfx-audio)))
              (should (eq (plist-get st-out :native) 'outdated))
              (should (equal (plist-get st-out :runtime) "Update · native: n")))
            ;; Publish V2 binary into local mirror and auto-refresh via `egfx-install-update'
            (let ((coding-system-for-write 'binary))
              (with-temp-file nat-bin
                (set-buffer-multibyte nil)
                (insert nat-payload-v2)))
            (let ((egfx-install-auto-native t))
              (let ((nat-res (egfx-install-update 'egfx-audio)))
                (should (null (plist-get nat-res :updated)))
                (should (assq 'egfx-audio (plist-get nat-res :native-installed)))
                (should (eq (plist-get (egfx-install-status 'egfx-audio) :native) 'ready)))
              ;; Second update sees matching SHA-256 and skips redundant native download
              (let ((nat-res2 (egfx-install-update 'egfx-audio)))
                (should (null (plist-get nat-res2 :updated)))
                (should (null (plist-get nat-res2 :native-installed))))
              ;; Simulate macOS ad-hoc `codesign --force' mutating on-disk bytes after verify
              (let* ((system-type 'darwin)
                     (darwin-plat (egfx-native-platform))
                     (darwin-bin (expand-file-name
                                  (format "egfx-audio-native-v1-%s.dylib" darwin-plat)
                                  nat-dir))
                     (orig-call (symbol-function 'call-process)))
                (let ((coding-system-for-write 'binary))
                  (with-temp-file darwin-bin
                    (set-buffer-multibyte nil)
                    (insert nat-payload-v2)))
                (unless (equal plat darwin-plat)
                  (with-temp-file (expand-file-name "native/manifest.json" audio-dir)
                    (insert (json-encode
                             `((modules . [((name . "egfx-audio-native")
                                            (platforms . ((,(intern plat) . ((sha256 . ,sha-v2)))
                                                          (,(intern darwin-plat) . ((sha256 . ,sha-v2))))))]))))))
                (cl-letf (((symbol-function 'executable-find)
                           (lambda (cmd &rest _)
                             (if (equal cmd "codesign") "/usr/bin/codesign" nil)))
                          ((symbol-function 'call-process)
                           (lambda (prog &rest args)
                             (if (equal prog "codesign")
                                 (cond
                                  ((member "-v" args) 1)
                                  ((member "--force" args)
                                   (let ((target (car (last args)))
                                         (coding-system-for-write 'binary))
                                     (with-temp-file target
                                       (set-buffer-multibyte nil)
                                       (insert nat-payload-v2 "SIGNED")))
                                   0)
                                  (t 0))
                               (apply orig-call prog args)))))
                  (let ((signed-dest (egfx-install-native 'egfx-audio t sha-v2)))
                    (should (file-exists-p (concat signed-dest ".sha256")))
                    (should (eq (plist-get (egfx-install-status 'egfx-audio) :native) 'ready))
                    (let ((nat-res3 (egfx-install-update 'egfx-audio)))
                      (should (null (plist-get nat-res3 :native-installed)))))))))

          ;; 5. `egfx-install-manage' takes full frame (single window) & renders `*EGFX Packages*' with Updated column
          (let ((mbuf (egfx-install-manage)))
            (should (buffer-live-p mbuf))
            (should (eq (current-buffer) mbuf))
            (should (= (length (window-list)) 1))
            (with-current-buffer mbuf
              (should (string-match-p "egfx-browser" (buffer-string)))
              (should (string-match-p "0\\.2\\.0" (buffer-string)))
              (should (string-match-p "2026-12-08 [0-9][0-9]:[0-9][0-9]" (buffer-string)))
              (should (cl-find "Updated" (append tabulated-list-format nil)
                               :key #'car :test #'equal))
              (save-excursion
                (goto-char (point-min))
                (should (re-search-forward "2026-12-08 [0-9][0-9]:[0-9][0-9]" nil t))
                (let ((tip (get-text-property (match-beginning 0) 'help-echo)))
                  (should (stringp tip))
                  (should (string-match-p "Commit: ae18166abcde" tip))))
              (should (eq (car-safe mode-line-format) :eval))
              (should (string-match-p "EGFX Packages" (eval (cadr mode-line-format)))))
            (kill-buffer mbuf))

          ;; 5b. Interactive `egfx-install' passes pure string list to `completing-read' (Ivy-safe)
          (let ((seen-coll nil)
                (current-prefix-arg t))
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt coll &rest _rest)
                         (setq seen-coll coll)
                         (cl-find-if (lambda (s) (string-prefix-p "egfx-audio" s)) coll))))
              (should (eq (call-interactively #'egfx-install) 'egfx-audio))
              (should (listp seen-coll))
              (should (cl-every #'stringp seen-coll))))

          ;; 5c. `egfx-install-remove' refuses removing a dependency still required
          (should-error (egfx-install-remove 'egfx t) :type 'user-error)

          ;; 5d. `egfx-install-update' signals user-error on uninstalled target
          (should-error (egfx-install-update 'egfx-doom) :type 'user-error)

          ;; 6. `egfx-install-remove' cleanly deletes installed package
          (should (eq (egfx-install-remove 'egfx-audio t) t))
          (should-not (package-installed-p 'egfx-audio))
          (should (package-installed-p 'egfx)))
      (when (get-buffer "*EGFX Packages*")
        (kill-buffer "*EGFX Packages*"))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-test-child-frame-occlusion-uses-parent-relative-position ()
  ;; Windows `frame-edges' returns display-absolute coordinates (offset by the
  ;; parent frame's screen origin and titlebar height), while `frame-position'
  ;; is parent-inner-relative across all platforms.  Ensure child-frame holes
  ;; always use parent-inner-relative origin plus outer width/height.
  (let ((parent 'fake-parent-frame)
        (child 'fake-child-frame))
    (cl-letf (((symbol-function 'framep) (lambda (f) (memq f (list parent child))))
              ((symbol-function 'frame-live-p) (lambda (f) (memq f (list parent child))))
              ((symbol-function 'frame-list) (lambda () (list parent child)))
              ((symbol-function 'frame-parent) (lambda (f) (when (eq f child) parent)))
              ((symbol-function 'frame-visible-p) (lambda (f) (when (eq f child) t)))
              ((symbol-function 'frame-position)
               (lambda (f) (if (eq f child) '(1822 . 58) '(100 . 60))))
              ((symbol-function 'frame-edges)
               (lambda (f _type)
                 (if (eq f child)
                     ;; Display-absolute coords shifted by parent (100, 100)
                     '(1922 158 2648 310)
                   '(100 100 2660 1576))))
              ((symbol-function 'frame-pixel-width) (lambda (_f) 726))
              ((symbol-function 'frame-pixel-height) (lambda (_f) 152)))
      (let ((res (egfx--detect-child-frame-occlusion nil parent)))
        (should (equal res '(:holes ((1822.0 58.0 726.0 152.0)))))))))

(ert-deftest egfx-test-scene-four-corner-radii-packing ()
  ;; Independent 4-corner radii `(tl tr br bl)' pack into `shape[5..8]' with
  ;; sentinel `shape[9] = -1.0', while uniform 4-tuples normalize to scalar `r'.
  (let ((fvec (make-vector 64 0.0)))
    (egfx--scene-write-shape-row
     fvec 0 :box '(:x 10 :y 20 :w 120 :h 60 :radius (18 4 12 0) :fill "#38bdf8"))
    (should (= (aref fvec 0) 2.0))
    (should (= (aref fvec 5) 18.0))
    (should (= (aref fvec 6) 4.0))
    (should (= (aref fvec 7) 12.0))
    (should (= (aref fvec 8) 0.0))
    (should (= (aref fvec 9) -1.0))
    (egfx--scene-write-shape-row
     fvec 32 :box '(:x 0 :y 0 :w 80 :h 40 :radius (14 14 14 14) :fill "#ffffff"))
    (should (= (aref fvec 32) 2.0))
    (should (= (aref fvec 37) 0.0))
    (should (= (aref fvec 41) 14.0)))
  (egfx-with-canvas (cv :in 'detached :backend 'mock :width 320 :height 200)
    (should (egfx-scene-apply
             cv '((:clear)
                  (:box 1 :x 10 :y 10 :w 100 :h 50 :radius (16 4 16 4)
                        :fill "#1e293b" :stroke "#38bdf8" :line-width 1.5))))))

(ert-deftest egfx-test-tooltip-suppression-over-native-surface-and-holes ()
  ;; Emacs tooltips must work on header-line chrome and visible child-frame
  ;; overlays (occlusion holes), but cancel immediately over active native
  ;; surfaces or when the pointer leaves visible Emacs frames.
  (let* ((parent 'fake-parent-frame)
         (child 'fake-toast-frame)
         (child-vis t)
         (surf (egfx--surface-make
                :id 9999
                :live-p t
                :visible t
                :backend 'native-container
                :pointer-mode 'pass-through
                :last-geometry (list :frame parent :visible t
                                     :x 2.0 :y 48.0 :w 1436.0 :h 765.0
                                     :clip '(2.0 48.0 1436.0 765.0))
                :occlusion-holes '((1058.0 10.0 360.0 110.0))))
         (egfx--surfaces (list surf)))
    (cl-letf (((symbol-function 'framep) (lambda (f) (memq f (list parent child))))
              ((symbol-function 'frame-live-p) (lambda (f) (memq f (list parent child))))
              ((symbol-function 'frame-list) (lambda () (list parent child)))
              ((symbol-function 'frame-parent) (lambda (f) (when (eq f child) parent)))
              ((symbol-function 'frame-visible-p)
               (lambda (f) (if (eq f child) child-vis (eq f parent))))
              ((symbol-function 'frame-position)
               (lambda (f) (if (eq f child) '(1060 . 58) '(0 . 0))))
              ((symbol-function 'frame-pixel-width)
               (lambda (f) (if (eq f child) 360 1440)))
              ((symbol-function 'frame-pixel-height)
               (lambda (f) (if (eq f child) 110 847))))
      ;; Header-line chrome: allowed
      (should-not (egfx--pointer-over-surface-or-outside-p (cons parent '(200 . 24))))
      ;; Visible child-frame overlay (via child coords or parent hole coords): allowed
      (should-not (egfx--pointer-over-surface-or-outside-p (cons child '(80 . 40))))
      (should-not (egfx--pointer-over-surface-or-outside-p (cons parent '(1140 . 98))))
      ;; Native surface body outside hole: suppressed
      (should (egfx--pointer-over-surface-or-outside-p (cons parent '(600 . 300))))
      ;; Child-frame relative coords falling outside child onto WebView body: suppressed
      (should (egfx--pointer-over-surface-or-outside-p (cons child '(-200 . 200))))
      ;; Child-frame relative coords falling outside child onto parent header-line: allowed
      (should-not (egfx--pointer-over-surface-or-outside-p (cons child '(-100 . -34))))
      ;; Outside parent frame or hidden child frame: suppressed
      (should (egfx--pointer-over-surface-or-outside-p (cons parent '(1500 . 300))))
      (setq child-vis nil)
      (should (egfx--pointer-over-surface-or-outside-p (cons child '(80 . 40))))
      ;; `tooltip-functions' guard cancels pending message over native surface
      (let ((tooltip-help-message "Keep browsing without restoring previous session")
            (cleared nil))
        (let ((show-help-function (lambda (msg) (when (null msg) (setq cleared t)))))
          (cl-letf (((symbol-function 'egfx--pointer-over-surface-or-outside-p)
                     (lambda (&optional _) t)))
            (should (eq (egfx--tooltip-suppress-hook nil) t))
            (should (null tooltip-help-message))
            (should cleared))))
      ;; Standard `tooltip-show-help' path invokes `tooltip-hide' only once (no duplicate `x-hide-tip')
      (let ((tooltip-help-message "Hover tip")
            (tooltip-timeout-id nil)
            (show-help-function #'tooltip-show-help)
            (show-calls 0)
            (hide-calls 0))
        (cl-letf (((symbol-function 'tooltip-show-help)
                   (lambda (msg) (when (null msg) (setq show-calls (1+ show-calls)))))
                  ((symbol-function 'tooltip-hide)
                   (lambda (&rest _) (setq hide-calls (1+ hide-calls))))
                  ((symbol-function 'display-graphic-p) (lambda (&optional _) t)))
          (egfx--dismiss-emacs-tooltip t)
          (should (= show-calls 1))
          (should (= hide-calls 0))))
      ;; Non-mode `tooltip-show-help-non-mode' skips clearing echo area when no help was active
      (let ((tooltip-help-message nil)
            (tooltip-timeout-id nil)
            (show-help-function #'tooltip-show-help-non-mode)
            (non-mode-calls 0))
        (cl-letf (((symbol-function 'tooltip-show-help-non-mode)
                   (lambda (&rest _) (setq non-mode-calls (1+ non-mode-calls))))
                  ((symbol-function 'display-graphic-p) (lambda (&optional _) nil)))
          (egfx--dismiss-emacs-tooltip t)
          (should (= non-mode-calls 0)))))))

(ert-deftest egfx-test-wayland-native-gpu-requires-subsurface-cap ()
  ;; Wayland native-gpu availability requires `:subsurface' in platform info so
  ;; stale native binaries never create unqueued Wayland subsurfaces.
  (let ((caps (egfx-capabilities)))
    (should (plist-member caps :subsurface)))
  (let ((noninteractive nil)
        (subsurf nil))
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
              ((symbol-function 'egfx--load-module) (lambda () t))
              ((symbol-function 'egfx--native-gpu-available-p) (lambda () t))
              ((symbol-function 'egfx--native-platform-info)
               (lambda () (list :platform 'linux :display 'wayland
                                :gpu-api 'vulkan :subsurface subsurf))))
      (should-not (egfx-available-p 'native-gpu))
      (setq subsurf t)
      (should (egfx-available-p 'native-gpu)))))

(ert-deftest egfx-test-manage-async-manifest-sync ()
  ;; `*EGFX Packages*' must detect missing/stale `manifest.json' without
  ;; blocking open, fetch asynchronously over HTTP, repaint in place while
  ;; preserving cursor position, deduplicate concurrent requests, and reject
  ;; stale async completions after a newer sync refresh.
  (let* ((tmp (make-temp-file "egfx-async-manifest-" t))
         (elpa-dir (expand-file-name "elpa" tmp))
         (archives-dir (expand-file-name "archives/egfx" elpa-dir))
         (ac-file (expand-file-name "archive-contents" archives-dir))
         (cache-file (expand-file-name "manifest.json" archives-dir))
         (payload (json-encode
                   '((schema . 1)
                     (packages . [((name . "egfx")
                                   (version . "0.1.7")
                                   (updated . "2026-12-10T09:30:00Z")
                                   (commit . "aaaa111122223333"))
                                  ((name . "egfx-browser")
                                   (version . "0.6.8")
                                   (updated . "2026-12-11T07:15:00Z")
                                   (commit . "2fb26a3fd6859999"))]))))
         (req-count 0)
         (srv nil)
         (mbuf nil))
    (unwind-protect
        (progn
          (make-directory archives-dir t)
          ;; Seed only `archive-contents' (exact state after plain `package-refresh-contents')
          (with-temp-file ac-file
            (insert "(1\n"
                    " (egfx . [(0 1 7) ((emacs (29 1))) \"Stub egfx\" single nil])\n"
                    " (egfx-browser . [(0 6 8) ((emacs (29 1)) (egfx (0 1 7))) \"Stub browser\" single nil])\n"
                    ")\n"))
          (setq srv
                (make-network-process
                 :name "egfx-test-manifest-http"
                 :server t
                 :host 'local
                 :service 0
                 :noquery t
                 :coding 'binary
                 :filter
                 (lambda (proc chunk)
                   (let ((acc (concat (or (process-get proc :req) "") chunk)))
                     (process-put proc :req acc)
                     (when (string-match-p "\r\n\r\n" acc)
                       (setq req-count (1+ req-count))
                       (let* ((body (encode-coding-string payload 'utf-8-unix))
                              (resp (format
                                     (concat "HTTP/1.1 200 OK\r\n"
                                             "Content-Type: application/json\r\n"
                                             "Content-Length: %d\r\n"
                                             "Connection: close\r\n\r\n%s")
                                     (string-bytes body) body)))
                         (process-send-string proc resp)
                         (delete-process proc)))))))
          (let* ((port (process-contact srv :service))
                 (url (format "http://127.0.0.1:%d/" port))
                 (package-user-dir elpa-dir)
                 (package-archives nil)
                 (package-alist nil)
                 (package-archive-contents nil)
                 (package-selected-packages nil)
                 (package-check-signature nil)
                 (package--initialized nil)
                 (egfx-install-archive-url url)
                 (egfx-install--manifest-cache nil)
                 (egfx-install--manifest-source nil)
                 (egfx-install--manifest-mtime nil)
                 (egfx-install--manifest-sync-in-flight nil)
                 (egfx-install--manifest-sync-gen 0))
            ;; 1. Missing `manifest.json' triggers needs-sync and initially shows `—'
            (setq mbuf (egfx-install-manage))
            (should (egfx-install--manifest-needs-sync-p))
            (with-current-buffer mbuf
              (should-not (string-match-p "2026-12-11" (buffer-string)))
              ;; Move point onto `egfx-browser' row before async refresh arrives
              (goto-char (point-min))
              (while (and (not (eobp)) (not (eq (tabulated-list-get-id) 'egfx-browser)))
                (forward-line 1))
              (should (eq (tabulated-list-get-id) 'egfx-browser)))

            ;; 2. Async sync populates cache and repaints `*EGFX Packages*' preserving point
            (should (egfx-install--manage-maybe-sync-manifest mbuf))
            ;; Second immediate call while in-flight is deduplicated
            (should-not (egfx-install--sync-manifest-async url))
            (let ((deadline (+ (float-time) 5.0)))
              (while (and egfx-install--manifest-sync-in-flight
                          (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should-not egfx-install--manifest-sync-in-flight)
            (should (= req-count 1))
            (should (file-exists-p cache-file))
            (with-current-buffer mbuf
              (should (eq (tabulated-list-get-id) 'egfx-browser))
              (should (string-match-p "2026-12-11 [0-9][0-9]:[0-9][0-9]" (buffer-string))))

            ;; 3. Fresh matching cache no longer needs sync
            (should-not (egfx-install--manifest-needs-sync-p))

            ;; 4. Newer `archive-contents' marks manifest stale
            (let ((future (time-add (current-time) 120)))
              (set-file-times ac-file future))
            (should (egfx-install--manifest-needs-sync-p))

            ;; 5. Version mismatch marks manifest stale even when manifest mtime is newer
            (let ((newer (time-add (current-time) 240)))
              (set-file-times cache-file newer))
            (should-not (egfx-install--manifest-needs-sync-p))
            (with-temp-file cache-file
              (insert (json-encode
                       '((schema . 1)
                         (packages . [((name . "egfx")
                                       (version . "0.1.7")
                                       (updated . "2026-12-10T09:30:00Z"))
                                      ((name . "egfx-browser")
                                       (version . "0.6.7")
                                       (updated . "2026-12-09T01:00:00Z"))])))))
            (set-file-times cache-file (time-add (current-time) 300))
            (should (egfx-install--manifest-needs-sync-p))

            ;; 6. Stale generation guard: newer sync gen prevents older async overwrite
            (let ((cb-val :unset))
              (should (egfx-install--sync-manifest-async
                       url (lambda (val) (setq cb-val val))))
              (setq egfx-install--manifest-sync-gen
                    (1+ egfx-install--manifest-sync-gen))
              (let ((deadline (+ (float-time) 5.0)))
                (while (and (eq cb-val :unset) (< (float-time) deadline))
                  (accept-process-output nil 0.05)))
              (should (null cb-val))
              (should (equal (plist-get (egfx-install--manifest-package 'egfx-browser)
                                        :version)
                             "0.6.7")))))
      (when (and srv (process-live-p srv))
        (ignore-errors (delete-process srv)))
      (when (buffer-live-p mbuf)
        (kill-buffer mbuf))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-test-catalog-groups-and-topological-dep-order ()
  ;; Catalog displays top-level Applications first, Game Engines second, and
  ;; Frameworks last, while `egfx-install--dep-order' still upgrades
  ;; dependencies strictly before dependents.
  (let ((groups (mapcar (lambda (e) (cons (car e) (plist-get (cdr e) :group)))
                        egfx-package-catalog)))
    (should (eq (cdr (assq 'egfx-browser groups)) 'application))
    (should (eq (cdr (assq 'egfx-arcade groups)) 'application))
    (should (eq (cdr (assq 'egfx-retro groups)) 'engine))
    (should (eq (cdr (assq 'egfx-doom groups)) 'engine))
    (should (eq (cdr (assq 'egfx-tyrian groups)) 'engine))
    (should (eq (cdr (assq 'egfx-bevy groups)) 'engine))
    (should (eq (cdr (assq 'egfx-game groups)) 'framework))
    (should (eq (cdr (assq 'egfx groups)) 'framework))
    ;; User-entry-first ordering puts Applications before Engines and Frameworks
    (should (equal (mapcar #'car (cl-subseq egfx-package-catalog 0 2))
                   '(egfx-browser egfx-arcade))))
  ;; Interactive completion choices include every catalog target in group order
  (let ((choices (egfx-install--target-choices)))
    (should (= (length choices) (length egfx-package-catalog)))
    (should (eq (cdr (car choices)) 'egfx-browser))
    (should (string-match-p "(Application)\\'" (car (car choices))))
    (should (cl-some (lambda (c) (string-match-p "(Game Engine)\\'" (car c))) choices))
    (should (cl-some (lambda (c) (string-match-p "(Framework)\\'" (car c))) choices)))
  ;; Topological dependency order always places every dependency before its consumer
  (let ((ordered (egfx-install--dep-order (mapcar #'car egfx-package-catalog))))
    (should (= (length ordered) (length egfx-package-catalog)))
    (dolist (entry egfx-package-catalog)
      (let* ((pkg (car entry))
             (pkg-pos (cl-position pkg ordered)))
        (should pkg-pos)
        (dolist (dep (plist-get (cdr entry) :deps))
          (let ((dep-pos (cl-position dep ordered)))
            (should dep-pos)
            (should (< dep-pos pkg-pos))))))))

(ert-deftest egfx-test-image-rotation-and-dominant-color ()
  ;; Image scene ops pack 11 floats with radians rotation in slot 10, and
  ;; `egfx-image-dominant-color' returns nil safely on mock/unreadable inputs.
  (egfx-with-canvas (cv :in 'detached :backend 'mock :width 320 :height 200)
    (should (egfx-scene-apply
             cv '((:clear)
                  (:image 10 :x 20 :y 30 :w 120 :h 120 :radius 60
                          :rotation 90.0 :opacity 1.0 :file "/tmp/cover.png"))))
    (should-not (egfx-image-dominant-color cv "/tmp/nonexistent-egfx-cover.png")))
  ;; Verify exact binary float layout (11 floats, radians in slot 10) for native-gpu.
  (egfx-with-canvas (cv :in 'detached :backend 'mock :width 320 :height 200)
    (let* ((captured-fbuf nil)
           (surf (egfx-canvas-surface cv))
           (orig-be (egfx-surface-backend surf)))
      (unwind-protect
          (cl-letf (((symbol-function 'egfx--surface-call)
                     (lambda (_s method _obuf fbuf _sbin)
                       (when (eq method 'scene-apply)
                         (setq captured-fbuf fbuf))
                       t)))
            (setf (egfx-surface-backend surf) 'native-gpu)
            (egfx-scene-apply
             cv '((:image 42 :x 10 :y 20 :w 100 :h 100 :radius 50
                          :rotation 180.0 :blur 32.0 :opacity 0.9 :file "/tmp/disc.png")))
            (should (vectorp captured-fbuf))
            (should (= (length captured-fbuf) 12))
            (should (< (abs (- (aref captured-fbuf 10) float-pi)) 0.001))
            (should (= (aref captured-fbuf 11) 32.0)))
        (setf (egfx-surface-backend surf) orig-be)))))

(ert-deftest egfx-test-on-demand-auto-native-first-run ()
  ;; When a user installs via `package-install' and launches a GUI app before
  ;; running `egfx-install-native', `egfx-install--maybe-auto-native' triggers
  ;; `egfx-install-native' at most once per package per session (and never in
  ;; batch or `'mock' mode).
  (let ((calls nil)
        (egfx-install--auto-native-attempted (make-hash-table :test #'eq))
        (egfx-install--auto-native-busy nil))
    (cl-letf (((symbol-function 'egfx-install-native)
               (lambda (pkg &rest _)
                 (push pkg calls)
                 "/tmp/fake-module.dylib"))
              ((symbol-function 'display-graphic-p) (lambda (&optional _f) t)))
      ;; Batch mode (`noninteractive' = t) never auto-downloads.
      (should-not (egfx-install--maybe-auto-native 'egfx))
      (should (null calls))
      ;; Interactive GUI mode downloads once and deduplicates repeat calls.
      (let ((noninteractive nil)
            (egfx-default-backend 'auto)
            (egfx-install-auto-native t))
        (should (equal (egfx-install--maybe-auto-native 'egfx) "/tmp/fake-module.dylib"))
        (should (equal calls '(egfx)))
        (should-not (egfx-install--maybe-auto-native 'egfx))
        (should (equal calls '(egfx)))))))

(ert-deftest egfx-test-auto-native-refreshes-outdated-cache-on-load ()
  ;; When a user upgrades Elisp via `straight.el' or built-in `package-upgrade'
  ;; without running `egfx-install-update', `egfx-load-native-module' detects
  ;; the cached binary's SHA-256 mismatch against the new `native/manifest.json'
  ;; and refreshes it before `module-load' (while preserving offline fallback,
  ;; opt-out via `egfx-install-auto-native', and local source builds).
  (let* ((tmp-pkg (make-temp-file "egfx-stale-pkg-" t))
         (tmp-xdg (make-temp-file "egfx-stale-xdg-" t))
         (tmp-src (make-temp-file "egfx-stale-src-" t))
         (plat (egfx-native-platform))
         (ext (egfx--module-extension))
         (new-bytes "NEW_NATIVE_BINARY_V2_PAYLOAD")
         (new-bin (expand-file-name (format "egfx-fake-auto-v2-%s.%s" plat ext) tmp-src))
         (new-sha nil)
         (cached-bin (expand-file-name
                      (format "emacs-gfx/native/egfx-fake-auto/2/egfx-fake-auto.%s" ext)
                      tmp-xdg))
         (load-path (cons tmp-pkg load-path))
         (process-environment (cons (concat "XDG_CACHE_HOME=" tmp-xdg) process-environment))
         (egfx-native-release-catalog
          '((egfx-fake-auto :module "egfx-fake-auto" :version "2" :repo "emacs-gfx/test")))
         (egfx-install-native-url nil))
    (unwind-protect
        (progn
          (write-region "(provide 'egfx-fake-auto)\n" nil
                        (expand-file-name "egfx-fake-auto.el" tmp-pkg) nil 'silent)
          (write-region new-bytes nil new-bin nil 'silent)
          (setq new-sha (egfx--file-sha256 new-bin))
          (make-directory (expand-file-name "native" tmp-pkg) t)
          (write-region
           (json-encode
            `((schema . 1)
              (package . "egfx-fake-auto")
              (modules . [((name . "egfx-fake-auto")
                           (version . "2")
                           (platforms . ((,(intern plat) . ((sha256 . ,new-sha)
                                                            (urls . [,(concat "file://" new-bin)]))))))])))
           nil (expand-file-name "native/manifest.json" tmp-pkg) nil 'silent)
          (make-directory (file-name-directory cached-bin) t)
          (write-region "STALE_OLD_BINARY" nil cached-bin nil 'silent)
          (should (egfx--native-module-outdated-p 'egfx-fake-auto cached-bin))

          ;; 1. Opt-out (`egfx-install-auto-native' = nil) keeps cached binary with 0 downloads.
          (let ((loaded-content nil)
                (egfx--native-module-states (make-hash-table :test #'eq))
                (egfx-install--auto-native-attempted (make-hash-table :test #'eq))
                (egfx-install--auto-native-busy nil)
                (noninteractive nil)
                (egfx-default-backend 'auto)
                (egfx-install-auto-native nil))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                      ((symbol-function 'module-load)
                       (lambda (f)
                         (with-temp-buffer
                           (insert-file-contents-literally f)
                           (setq loaded-content (buffer-string))))))
              (let ((res (egfx-load-native-module 'egfx-fake-auto)))
                (should (plist-get res :ok))
                (should (equal loaded-content "STALE_OLD_BINARY")))))

          ;; 2. Offline / download error gracefully falls back to existing cached binary.
          (let ((loaded-content nil)
                (egfx--native-module-states (make-hash-table :test #'eq))
                (egfx-install--auto-native-attempted (make-hash-table :test #'eq))
                (egfx-install--auto-native-busy nil)
                (noninteractive nil)
                (egfx-default-backend 'auto)
                (egfx-install-auto-native t))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                      ((symbol-function 'egfx-install-native)
                       (lambda (&rest _) (error "offline")))
                      ((symbol-function 'module-load)
                       (lambda (f)
                         (with-temp-buffer
                           (insert-file-contents-literally f)
                           (setq loaded-content (buffer-string))))))
              (let ((res (egfx-load-native-module 'egfx-fake-auto)))
                (should (plist-get res :ok))
                (should (equal (plist-get res :path) cached-bin))
                (should (equal loaded-content "STALE_OLD_BINARY")))))

          ;; 3. Interactive GUI load with `egfx-install-auto-native' = t refreshes stale cache
          ;;    BEFORE `module-load' so the fresh binary is loaded in the same session.
          (let ((loaded-content nil)
                (egfx--native-module-states (make-hash-table :test #'eq))
                (egfx-install--auto-native-attempted (make-hash-table :test #'eq))
                (egfx-install--auto-native-busy nil)
                (noninteractive nil)
                (egfx-default-backend 'auto)
                (egfx-install-auto-native t))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                      ((symbol-function 'egfx--download-to-file)
                       (lambda (_url dest)
                         (copy-file new-bin dest t)
                         dest))
                      ((symbol-function 'module-load)
                       (lambda (f)
                         (with-temp-buffer
                           (insert-file-contents-literally f)
                           (setq loaded-content (buffer-string))))))
              (let ((res (egfx-load-native-module 'egfx-fake-auto)))
                (should (plist-get res :ok))
                (should (equal (plist-get res :path) cached-bin))
                (should (equal loaded-content new-bytes))
                (should-not (egfx--native-module-outdated-p 'egfx-fake-auto cached-bin)))))

          ;; 4. Up-to-date cache triggers zero downloads and does not mark attempted.
          (let ((dl-calls 0)
                (egfx--native-module-states (make-hash-table :test #'eq))
                (egfx-install--auto-native-attempted (make-hash-table :test #'eq))
                (egfx-install--auto-native-busy nil)
                (noninteractive nil)
                (egfx-default-backend 'auto)
                (egfx-install-auto-native t))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                      ((symbol-function 'egfx-install-native)
                       (lambda (&rest _) (cl-incf dl-calls) cached-bin))
                      ((symbol-function 'module-load) (lambda (_f) t)))
              (let ((res (egfx-load-native-module 'egfx-fake-auto)))
                (should (plist-get res :ok))
                (should (= dl-calls 0))
                (should-not (gethash 'egfx-fake-auto egfx-install--auto-native-attempted)))))

          ;; 5. Local source-built binary outside cache dir is never flagged or overwritten.
          (let ((local-bin (expand-file-name (format "native/egfx-fake-auto.%s" ext) tmp-pkg))
                (dl-calls 0)
                (loaded-path nil)
                (egfx--native-module-states (make-hash-table :test #'eq))
                (egfx-install--auto-native-attempted (make-hash-table :test #'eq))
                (egfx-install--auto-native-busy nil)
                (noninteractive nil)
                (egfx-default-backend 'auto)
                (egfx-install-auto-native t))
            (write-region "LOCAL_DEV_BUILD" nil local-bin nil 'silent)
            (should-not (egfx--native-module-outdated-p 'egfx-fake-auto local-bin))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                      ((symbol-function 'egfx-install-native)
                       (lambda (&rest _) (cl-incf dl-calls) cached-bin))
                      ((symbol-function 'module-load) (lambda (f) (setq loaded-path f))))
              (let ((res (egfx-load-native-module 'egfx-fake-auto)))
                (should (plist-get res :ok))
                (should (equal loaded-path local-bin))
                (should (= dl-calls 0))))))
      (ignore-errors (delete-directory tmp-pkg t))
      (ignore-errors (delete-directory tmp-xdg t))
      (ignore-errors (delete-directory tmp-src t)))))

(ert-deftest egfx-test-straight-copy-mode-manifest-discovery ()
  ;; Under Windows `straight.el' copy mode (no symlinks), `straight/build/<pkg>/'
  ;; contains copied `.el' files without `native/manifest.json'.  Verify both
  ;; standalone repo (`straight/repos/<pkg>/') and monorepo
  ;; (`straight/repos/emacs-gfx/apps/<pkg>/') layouts resolve `manifest.json'
  ;; and detect outdated cached binaries.
  (let* ((tmp-root (make-temp-file "egfx-straight-copy-" t))
         (tmp-xdg (make-temp-file "egfx-straight-xdg-" t))
         (plat (egfx-native-platform))
         (ext (egfx--module-extension))
         (b1 (expand-file-name "straight/build/egfx-fake-copy" tmp-root))
         (r1 (expand-file-name "straight/repos/egfx-fake-copy" tmp-root))
         (b2 (expand-file-name "straight/build/egfx-fake-mono" tmp-root))
         (r2 (expand-file-name "straight/repos/emacs-gfx/apps/egfx-fake-mono" tmp-root))
         (sha1 "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc")
         (sha2 "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd")
         (load-path (append (list b1 b2) load-path))
         (process-environment (cons (concat "XDG_CACHE_HOME=" tmp-xdg) process-environment))
         (egfx-native-release-catalog
          '((egfx-fake-copy :module "egfx-fake-copy" :version "2" :repo "emacs-gfx/test")
            (egfx-fake-mono :module "egfx-fake-mono" :version "2" :repo "emacs-gfx/test"))))
    (unwind-protect
        (progn
          (make-directory b1 t)
          (make-directory (expand-file-name "native" r1) t)
          (write-region "(provide 'egfx-fake-copy)\n" nil
                        (expand-file-name "egfx-fake-copy.el" b1) nil 'silent)
          (write-region
           (json-encode
            `((schema . 1)
              (package . "egfx-fake-copy")
              (modules . [((name . "egfx-fake-copy")
                           (version . "2")
                           (platforms . ((,(intern plat) . ((sha256 . ,sha1))))))])))
           nil (expand-file-name "native/manifest.json" r1) nil 'silent)

          (make-directory b2 t)
          (make-directory (expand-file-name "native" r2) t)
          (write-region "(provide 'egfx-fake-mono)\n" nil
                        (expand-file-name "egfx-fake-mono.el" b2) nil 'silent)
          (write-region
           (json-encode
            `((schema . 1)
              (package . "egfx-fake-mono")
              (modules . [((name . "egfx-fake-mono")
                           (version . "2")
                           (platforms . ((,(intern plat) . ((sha256 . ,sha2))))))])))
           nil (expand-file-name "native/manifest.json" r2) nil 'silent)

          (should (equal (cdr (assoc "sha256" (egfx--manifest-entry 'egfx-fake-copy plat))) sha1))
          (should (equal (cdr (assoc "sha256" (egfx--manifest-entry 'egfx-fake-mono plat))) sha2))

          ;; Stale cached binary is now properly detected under straight.el copy mode.
          (let ((c1 (expand-file-name
                     (format "emacs-gfx/native/egfx-fake-copy/2/egfx-fake-copy.%s" ext)
                     tmp-xdg)))
            (make-directory (file-name-directory c1) t)
            (write-region "OLD" nil c1 nil 'silent)
            (should (egfx--native-module-outdated-p 'egfx-fake-copy c1))))
      (ignore-errors (delete-directory tmp-root t))
      (ignore-errors (delete-directory tmp-xdg t)))))

(ert-deftest egfx-test-native-deps-and-cross-package-manifest ()
  ;; `egfx-browser' declares `:native-deps (egfx-mesh egfx-browser-host)', so
  ;; `egfx-install' syncs both `egfx-meshd' and `egfx-browser-host' alongside
  ;; `egfx-browser-webview' AND verifies their SHA-256 via
  ;; `egfx-browser/native/manifest.json' even without `egfx-mesh' installed.
  (let ((targets (egfx-install--native-targets '(egfx-browser))))
    (should (memq 'egfx targets))
    (should (memq 'egfx-browser targets))
    (should (memq 'egfx-mesh targets))
    (should (memq 'egfx-browser-host targets)))
  (let ((host-spec (cdr (assq 'egfx-browser-host egfx-native-release-catalog))))
    (should (eq (plist-get host-spec :kind) 'binary))
    (should (eq (plist-get host-spec :root-package) 'egfx-browser))
    (should (equal (plist-get host-spec :module) "egfx-browser-host")))
  (let* ((tmp-pkg (make-temp-file "egfx-cross-man-" t))
         (tmp-xdg (make-temp-file "egfx-cross-xdg-" t))
         (plat (egfx-native-platform))
         (want-sha "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
         (want-host-sha "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
         (load-path (list tmp-pkg))
         (process-environment (cons (concat "XDG_CACHE_HOME=" tmp-xdg) process-environment))
         (egfx-package-catalog
          '((egfx-fake-app :group application :native t
                           :native-deps (egfx-fake-kern egfx-fake-host)
                           :deps nil :summary "Fake app")
            (egfx-fake-kern :group framework :native t :deps nil :summary "Fake kernel")))
         (egfx-native-release-catalog
          '((egfx-fake-app  :module "egfx-fake-app-mod" :version "2" :repo "emacs-gfx/test")
            (egfx-fake-kern :module "egfx-fake-meshd" :kind binary :version "1" :repo "emacs-gfx/test")
            (egfx-fake-host :module "egfx-fake-host" :kind binary :version "2"
                            :repo "emacs-gfx/test" :root-package egfx-fake-app))))
    (unwind-protect
        (progn
          (write-region "(provide 'egfx-fake-app)\n" nil
                        (expand-file-name "egfx-fake-app.el" tmp-pkg) nil 'silent)
          (make-directory (expand-file-name "native" tmp-pkg) t)
          (write-region
           (json-encode
            `((schema . 1)
              (package . "egfx-fake-app")
              (modules . [((name . "egfx-fake-app-mod")
                           (version . "2")
                           (platforms . ((,(intern plat) . ((sha256 . "1111111111111111111111111111111111111111111111111111111111111111"))))))
                          ((name . "egfx-fake-meshd")
                           (version . "1")
                           (platforms . ((,(intern plat) . ((sha256 . ,want-sha)
                                                            (urls . ["https://example.invalid/egfx-fake-meshd"]))))))
                          ((name . "egfx-fake-host")
                           (version . "2")
                           (platforms . ((,(intern plat) . ((sha256 . ,want-host-sha)
                                                            (urls . ["https://example.invalid/egfx-fake-host"]))))))])))
           nil (expand-file-name "native/manifest.json" tmp-pkg) nil 'silent)
          ;; Cross-package manifest resolution works for both `:native-deps'.
          (let ((entry (egfx--manifest-entry 'egfx-fake-kern plat))
                (host-entry (egfx--manifest-entry 'egfx-fake-host plat)))
            (should (equal (cdr (assoc "sha256" entry)) want-sha))
            (should (equal (cdr (assoc "urls" entry))
                           '("https://example.invalid/egfx-fake-meshd")))
            (should (equal (cdr (assoc "sha256" host-entry)) want-host-sha)))
          ;; `:root-package' delegates local lookup and falls back to per-package cache.
          (let* ((ext (if (eq system-type 'windows-nt) ".exe" ""))
                 (cached-host (expand-file-name
                               (format "emacs-gfx/native/egfx-fake-host/2/egfx-fake-host%s" ext)
                               tmp-xdg))
                 (local-host (expand-file-name (format "native/egfx-fake-host%s" ext) tmp-pkg)))
            (make-directory (file-name-directory cached-host) t)
            (write-region "cached" nil cached-host nil 'silent)
            (should (equal (egfx-native-find-module 'egfx-fake-host) cached-host))
            (write-region "local" nil local-host nil 'silent)
            (should (equal (egfx-native-find-module 'egfx-fake-host) local-host))))
      (ignore-errors (delete-directory tmp-pkg t))
      (ignore-errors (delete-directory tmp-xdg t)))))

(ert-deftest egfx-test-to-utf8-str-and-scene-apply-string-table ()
  "UTF-8 string normalization prevents `scene-apply string offset out of bounds'.
Covers Windows `w32' CP936/GBK font family names, raw eight-bit runs promoted
into multibyte strings, extended non-Unicode Emacs chars, lone surrogates,
`egfx-scene-apply', `egfx--2d-pack-submit-meta', and `egfx-measure-text'."
  (let* ((ascii-u (string-as-unibyte "Consolas"))
         (valid-m "Consolas, 微软雅黑, 🚀 标签页")
         (utf8-u (encode-coding-string "标签页" 'utf-8-unix))
         (gbk-u (encode-coding-string "微软雅黑" 'gbk))
         (mixed-m (concat "Consolas, " gbk-u ", 霞鹜文楷"))
         (raw-bad (decode-coding-string (unibyte-string #xff #xfe) 'utf-8-unix))
         (ext-m (concat "ab" (string #x110000) "cd"))
         (surr-m (concat "ab" (string #xd800) "cd")))
    ;; Fast path is zero-copy for pure ASCII unibyte and valid Unicode multibyte.
    (should (eq (egfx--to-utf8-str ascii-u) ascii-u))
    (should (eq (egfx--to-utf8-str valid-m) valid-m))
    (should (equal (egfx--to-utf8-str utf8-u) "标签页"))
    ;; Simulate Chinese Windows (`w32-ansi-code-page = 936') even under UTF-8 locale.
    (dlet ((w32-ansi-code-page 936)
           (locale-coding-system 'utf-8)
           (default-file-name-coding-system 'utf-8))
      (should (equal (egfx--to-utf8-str gbk-u) "微软雅黑"))
      (should (equal (egfx--to-utf8-str mixed-m) "Consolas, 微软雅黑, 霞鹜文楷"))
      ;; Preserve caller match-data across slow-path decoding/sanitization.
      (should (string-match "foo\\(bar\\)" "foobar"))
      (should-not (string-match-p egfx--non-utf8-char-re (egfx--to-utf8-str raw-bad)))
      (should-not (string-match-p egfx--non-utf8-char-re (egfx--to-utf8-str ext-m)))
      (should-not (string-match-p egfx--non-utf8-char-re (egfx--to-utf8-str surr-m)))
      (should (equal (match-string 1 "foobar") "bar")))
    ;; Without a matching locale codepage, GBK/raw bytes still sanitize cleanly
    ;; so `(string-bytes out)' equals exact UTF-8 byte length (zero FFI mismatch).
    ;; Use 0 (not nil) because `w32-ansi-code-page' is a C `DEFVAR_INT' on Windows.
    (dlet ((w32-ansi-code-page 0)
           (locale-coding-system 'utf-8)
           (default-file-name-coding-system 'utf-8))
      (dolist (s (list gbk-u mixed-m raw-bad ext-m surr-m))
        (let ((norm (egfx--to-utf8-str s)))
          (should-not (string-match-p egfx--non-utf8-char-re norm))
          (should (= (string-bytes norm)
                     (length (encode-coding-string norm 'utf-8-unix)))))))
    ;; End-to-end `egfx-scene-apply' native-gpu binary packer string-table bounds check.
    (let* ((cv (egfx-canvas :in 'detached :backend 'mock :width 400 :height 40))
           (surf (egfx-canvas-surface cv))
           (captured nil))
      (unwind-protect
          (progn
            (setf (egfx-surface-backend surf) 'native-gpu)
            (cl-letf (((symbol-function 'egfx--surface-call)
                       (lambda (_s method obuf _fbuf sbin)
                         (setq captured (list method obuf sbin))
                         t)))
              (dlet ((w32-ansi-code-page 936)
                     (locale-coding-system 'utf-8))
                (should
                 (egfx-scene-apply
                  cv
                  (list (list :text 1 :x 8 :y 10 :size 13 :color "#ffffff"
                              :font mixed-m :text (concat "Tab " ext-m " " surr-m))
                        (list :text 2 :x 80 :y 10 :size 13 :color "#ffffff"
                              :font gbk-u :text raw-bad)
                        (list :image 3 :x 0 :y 0 :w 16 :h 16
                              :file (concat "/tmp/" gbk-u "/icon.png")))))))
            (should (eq (nth 0 captured) 'scene-apply))
            (let* ((obuf (nth 1 captured))
                   (sbin (nth 2 captured))
                   (sbin-utf8-len (length (encode-coding-string sbin 'utf-8-unix)))
                   (read-u32 (lambda (buf pos)
                               (logior (aref buf pos)
                                       (ash (aref buf (+ pos 1)) 8)
                                       (ash (aref buf (+ pos 2)) 16)
                                       (ash (aref buf (+ pos 3)) 24)))))
              (should-not (string-match-p egfx--non-utf8-char-re sbin))
              (should (= (string-bytes sbin) sbin-utf8-len))
              ;; Verify every op's string offsets stay strictly within `sbin-utf8-len'.
              ;; Op 1 (text, 49 bytes), Op 2 (text, 49 bytes), Op 3 (image, 29 bytes).
              (dolist (base '(0 49))
                (let ((to (funcall read-u32 obuf (+ base 33)))
                      (tl (funcall read-u32 obuf (+ base 37)))
                      (fo (funcall read-u32 obuf (+ base 41)))
                      (fl (funcall read-u32 obuf (+ base 45))))
                  (should (<= (+ to tl) sbin-utf8-len))
                  (should (<= (+ fo fl) sbin-utf8-len))))
              (let ((po (funcall read-u32 obuf (+ 98 21)))
                    (pl (funcall read-u32 obuf (+ 98 25))))
                (should (<= (+ po pl) sbin-utf8-len))
                (should (= (+ po pl) sbin-utf8-len)))))
        (setf (egfx-surface-backend surf) 'mock)
        (egfx-close cv)))
    ;; `egfx--2d-pack-submit-meta' and `egfx-measure-text' sanitize strings too.
    (dlet ((w32-ansi-code-page 936))
      (let* ((meta (egfx--2d-pack-submit-meta
                    (list (list 0 0 16 16 0 1 0 0 0 0 (concat "/tmp/" gbk-u ".png")))
                    (list (list 0 0 13 0 1 1 1 1 0 0 0 0 ext-m mixed-m 0))))
             (sbin (nth 2 meta))
             (seen-measure nil))
        (should-not (string-match-p egfx--non-utf8-char-re sbin))
        (should (= (string-bytes sbin) (length (encode-coding-string sbin 'utf-8-unix))))
        (cl-letf (((symbol-function 'egfx--load-module) (lambda () t))
                  ((symbol-function 'egfx--native-measure-text)
                   (lambda (str _sz fam _flags)
                     (setq seen-measure (cons str fam))
                     [42.0 16.0 12.0 4.0])))
          (let ((egfx--measure-cache (make-hash-table :test 'equal))
                (egfx--measure-cache-prev (make-hash-table :test 'equal)))
            (egfx-measure-text (concat "Hi " raw-bad) :size 13 :font mixed-m)
            (should (consp seen-measure))
            (should-not (string-match-p egfx--non-utf8-char-re (car seen-measure)))
            (should (equal (cdr seen-measure) "Consolas, 微软雅黑, 霞鹜文楷"))))))))

(ert-deftest egfx-test-custom-anchor-sync-focus-and-delete-frame ()
  "Verify custom-rect pre-redisplay sync, delete-frame recovery, and focus hook."
  (let* ((hbuf (generate-new-buffer " *egfx-hidden-custom-test*"))
         (want-vis t)
         (rect-calls 0)
         (win (selected-window))
         (fr (window-frame win))
         (cv nil))
    (unwind-protect
        (progn
          (setq cv (egfx-canvas
                    :in (list :buffer hbuf
                              :rect-fn
                              (lambda ()
                                (setq rect-calls (1+ rect-calls))
                                (when want-vis
                                  (list :visible t :frame fr :window win
                                        :x 0.0 :y 0.0 :w 600.0 :h 40.0
                                        :clip '(0.0 0.0 600.0 40.0)))))
                    :backend 'mock))
          (let ((surf (egfx-canvas-surface cv)))
            ;; 1. Focus hook registered while attached surface exists.
            (when (boundp 'after-focus-change-function)
              (should (advice-function-member-p #'egfx--hook-focus-change
                                                after-focus-change-function)))
            ;; 2. Simulate minimize -> hide -> pre-redisplay on selected-window restores custom anchor.
            (setq want-vis nil)
            (egfx--sync-pass nil)
            (should-not (egfx-surface-last-geometry surf))
            (setq want-vis t
                  rect-calls 0)
            (egfx--sync-pass win)
            (should (> rect-calls 0))
            (should (eq (plist-get (egfx-surface-last-geometry surf) :frame) fr))
            ;; 3. Deleting a frame invalidates configure-key/geometry on surviving custom anchors
            ;;    so Windows re-creates/re-parents destroyed child HWNDs cleanly.
            (setf (egfx-surface-last-configure-key surf) '(fake-cfg-key))
            (egfx--hook-delete-frame fr)
            (should (egfx-surface-live-p surf))
            (should-not (egfx-surface-last-configure-key surf))
            (should-not (egfx-surface-last-geometry surf))))
      (when (and cv (egfx-live-p cv))
        (egfx-close cv))
      (when (buffer-live-p hbuf)
        (kill-buffer hbuf)))
    ;; Focus hook cleanly removed once no attached surfaces remain.
    (when (and (null egfx--surfaces) (boundp 'after-focus-change-function))
      (should-not (advice-function-member-p #'egfx--hook-focus-change
                                            after-focus-change-function)))))

(ert-deftest egfx-test-on-gamepad-enables-native-gamepad-flag-on-emacs-key-mode ()
  ;; Passing `:on-gamepad' on an `:key-mode 'emacs' canvas (like `*egfx-arcade*')
  ;; must enable `gamepad-enabled' on the underlying surface and forward it as
  ;; the 34th argument to `egfx--native-surface-configure', and toggling it via
  ;; `egfx-configure' must update the cached configure state.
  (let ((fake-handle (list 'fake-gp-surface))
        (configured-args nil))
    (cl-letf (((symbol-function 'egfx-available-p)
               (lambda (backend &optional _frame)
                 (memq backend '(native-gpu mock))))
              ((symbol-function 'egfx--native-surface-create)
               (lambda (&rest _args) fake-handle))
              ((symbol-function 'egfx--native-surface-configure)
               (lambda (&rest args)
                 (setq configured-args args)
                 t))
              ((symbol-function 'egfx--native-surface-destroy)
               (lambda (&rest _args) t))
              ((symbol-function 'egfx--native-surface-poll-events)
               (lambda (&rest _args) nil))
              ((symbol-function 'egfx--native-surface-frame-count)
               (lambda (&rest _args) 0))
              ((symbol-function 'egfx--native-surface-invalidate)
               (lambda (&rest _args) t))
              ((symbol-function 'egfx--frame-geometry)
               (lambda (_f) (list 1 "test" 0.0 0.0 800.0 600.0 nil)))
              ((symbol-function 'egfx--anchor-resolve)
               (lambda (&rest _args) (list :frame (selected-frame) :visible t
                                           :x 0.0 :y 0.0 :w 800.0 :h 600.0 :scale 2.0
                                           :clip '(0.0 0.0 800.0 600.0) :right-hit-inset 0.0))))
      (let ((cv (egfx-canvas :in '(:rect-fn (lambda () '(0 0 800 600)))
                             :backend 'native-gpu
                             :key-mode 'emacs
                             :on-gamepad #'ignore)))
        (unwind-protect
            (let ((surf (egfx-canvas-surface cv)))
              (should (egfx-surface-gamepad-enabled surf))
              (egfx--sync-one surf)
              (should (= (length configured-args) 34))
              (should (eq (nth 33 configured-args) t))
              (egfx-configure cv :on-gamepad nil)
              (should-not (egfx-surface-gamepad-enabled surf))
              (egfx--sync-one surf)
              (should (= (length configured-args) 34))
              (should (eq (nth 33 configured-args) nil)))
          (egfx-close cv))))))

(ert-deftest egfx-test-w32-minimized-iconic-frame-preserves-gpu-availability ()
  "On Windows (`w32'), minimizing all frames (`icon') must never drop GPU readiness."
  (let ((noninteractive nil)
        (system-type 'windows-nt)
        (egfx--w32-gpu-verified nil)
        (egfx--w32-container-verified nil)
        (vis-state t)
        (probe-val t)
        (f (selected-frame)))
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
              ((symbol-function 'window-system) (lambda (&optional _) 'w32))
              ((symbol-function 'frame-visible-p) (lambda (&optional _) vis-state))
              ((symbol-function 'egfx--load-module) (lambda () t))
              ((symbol-function 'egfx--native-gpu-available-p) (lambda () probe-val))
              ((symbol-function 'egfx--native-container-available-p) (lambda () probe-val))
              ((symbol-function 'egfx--native-platform-info)
               (lambda () '(:platform windows-nt :display w32 :gpu-api d3d11))))
      ;; Initial visible probe succeeds and records process-wide Win32 verification.
      (should (egfx-available-p 'native-gpu f))
      (should (egfx-available-p 'native-container f))
      ;; Simulate pre-0.2.14 `egfx-core.dll' returning nil when all HWNDs are iconic (`0x0').
      (setq vis-state 'icon
            probe-val nil)
      (should (egfx-available-p 'native-gpu f))
      (should (egfx-available-p 'native-container f))
      ;; When a frame is visible (`t'), explicit nil from native probe is still respected.
      (setq vis-state t
            probe-val nil)
      (should-not (egfx-available-p 'native-gpu f))
      (should-not (egfx-available-p 'native-container f)))))

(ert-deftest egfx-test-install-refreshes-package-quickstart ()
  "Package mutations refresh `package-quickstart' when enabled or present on disk."
  (let* ((tmp-qs (make-temp-file "egfx-qs-test-"))
         (refreshes 0))
    (unwind-protect
        (cl-letf (((symbol-function 'package-quickstart-refresh)
                   (lambda () (cl-incf refreshes))))
          (let ((package-quickstart nil)
                (package-quickstart-file (concat tmp-qs "-nonexistent")))
            (egfx-install--maybe-refresh-quickstart)
            (should (= refreshes 0)))
          (let ((package-quickstart nil)
                (package-quickstart-file tmp-qs))
            (egfx-install--maybe-refresh-quickstart)
            (should (= refreshes 1)))
          (let ((package-quickstart t)
                (package-quickstart-file (concat tmp-qs "-nonexistent")))
            (egfx-install--maybe-refresh-quickstart)
            (should (= refreshes 2))))
      (ignore-errors (delete-file tmp-qs)))))

(ert-deftest egfx-test-canvas-attach-failure-rolls-back-surface ()
  "An error or quit inside `egfx--attach' must not leak an orphan surface."
  (let* ((buf (generate-new-buffer " *egfx-attach-rollback-test*"))
         (before-surfs (length egfx--surfaces))
         (before-cvs (length egfx--canvases)))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx--attach)
                   (lambda (_surf _anchor)
                     (error "Simulated attach failure"))))
          (should-error
           (egfx-canvas :in (list :buffer buf :rect-fn (lambda () nil))
                        :backend 'mock
                        :width 200 :height 100)
           :type 'error)
          (should (= (length egfx--surfaces) before-surfs))
          (should (= (length egfx--canvases) before-cvs)))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest egfx-test-pgtk-child-frame-geometry-uses-parent-origin ()
  "On PGTK, child-frame geometry reports parent-relative inner offset and parent size."
  (let ((parent 'fake-pgtk-parent)
        (child 'fake-pgtk-child))
    (cl-letf (((symbol-function 'window-system) (lambda (_f) 'pgtk))
              ((symbol-function 'frame-parent)
               (lambda (f) (if (eq f child) parent nil)))
              ((symbol-function 'frame-position)
               (lambda (f) (if (eq f child) '(240 . 110) '(0 . 0))))
              ((symbol-function 'frame-edges)
               (lambda (f type)
                 (cond
                  ((and (eq f child) (eq type 'outer-edges)) '(240 110 1020 606))
                  ((and (eq f child) (eq type 'inner-edges)) '(242 112 1018 604))
                  (t '(0 0 1440 900)))))
              ((symbol-function 'frame-parameter)
               (lambda (f param)
                 (cond
                  ((and (eq f parent) (eq param 'title)) "Emacs Main")
                  ((and (eq f parent) (eq param 'window-id)) "42")
                  (t nil))))
              ((symbol-function 'frame-pixel-width)
               (lambda (f) (if (eq f parent) 1440 780)))
              ((symbol-function 'frame-pixel-height)
               (lambda (f) (if (eq f parent) 900 496))))
      (let ((fg (egfx--frame-geometry child)))
        (should (equal (nth 0 fg) "42"))
        (should (equal (nth 1 fg) "Emacs Main"))
        ;; 240 + (242 - 240) = 242, 110 + (112 - 110) = 112
        (should (= (nth 2 fg) 242.0))
        (should (= (nth 3 fg) 112.0))
        ;; Top-level parent size is forwarded for GtkWindow lookup.
        (should (= (nth 4 fg) 1440.0))
        (should (= (nth 5 fg) 900.0))
        (should (eq (nth 6 fg) t))))))

(ert-deftest egfx-test-configure-reanchor-detaches-from-killed-buffer ()
  "Re-anchoring via `(egfx-configure cv :in ...)' detaches CV from buffer kill."
  (let* ((buf (generate-new-buffer " *egfx-reanchor-test*"))
         (cv nil))
    (unwind-protect
        (progn
          (setq cv (egfx-canvas
                    :in (list :buffer buf
                              :rect-fn (lambda ()
                                         (list :frame (selected-frame)
                                               :x 0 :y 0 :w 320 :h 200
                                               :visible t)))
                    :backend 'mock
                    :width 320 :height 200))
          (should (egfx-live-p cv))
          (egfx-with-sync-inhibited
            (egfx-configure cv :in (list :rect-fn #'ignore) :visible nil)
            (kill-buffer buf))
          ;; CV survives `kill-buffer' because `:in' detached it from `buf'
          ;; while queuing its batched hide cleanly.
          (should (egfx-live-p cv))
          (should-not (plist-get (egfx-canvas-info cv) :visible)))
      (when (and cv (egfx-live-p cv))
        (egfx-close cv))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

;; ---------------------------------------------------------------------------
;; System-Level Mechanical Gates: Single-Source Shader Drift & GPU Pixel Invariants
;; ---------------------------------------------------------------------------

(ert-deftest egfx-test-shader-sources-zero-drift ()
  "Verify GLSL 450, Metal MSL, and D3D11 HLSL shaders stay 100% synchronized."
  (let* ((lib (or (locate-library "egfx") load-file-name default-directory))
         (pkg-root (file-name-directory (directory-file-name
                                         (if (string-suffix-p "/tests/" (file-name-directory lib))
                                             (file-name-directory lib)
                                           lib))))
         (script (expand-file-name "native/shaders/compile-spv.py"
                                   (if (file-exists-p (expand-file-name "native/shaders/compile-spv.py" pkg-root))
                                       pkg-root
                                     (expand-file-name ".." pkg-root))))
         (py (cl-find-if
              (lambda (cand)
                (and cand
                     (not (string-match-p "[/\\]WindowsApps[/\\]" cand))
                     (ignore-errors (eql 0 (call-process cand nil nil nil "-c" "import sys")))))
              (list (executable-find "python3") (executable-find "python")))))
    (skip-unless (and py (file-exists-p script)))
    (with-temp-buffer
      (let ((code (call-process py nil t nil script "--check")))
        (unless (eql code 0)
          (ert-fail (format "Shader drift check failed (exit %S): %s"
                            code (buffer-string))))))))

(defun egfx-test--px-rgb (rgba stride-w x y)
  "Return `(R G B A)' at integer physical pixel (X, Y) in RGBA buffer."
  (let ((off (* (+ (* y stride-w) x) 4)))
    (list (aref rgba off)
          (aref rgba (+ off 1))
          (aref rgba (+ off 2))
          (aref rgba (+ off 3)))))

(defun egfx-test--rgb-near-p (px r g b &optional tol)
  "Return non-nil when pixel PX `(R G B ...)' matches (R G B) within TOL."
  (let ((d (or tol 2)))
    (and (<= (abs (- (nth 0 px) r)) d)
         (<= (abs (- (nth 1 px) g)) d)
         (<= (abs (- (nth 2 px) b)) d))))

(defun egfx-test--pack-2ftm-frame (rows cols dirty-rows)
  "Pack a minimal `2FTM' binary frame of ROWS x COLS with DIRTY-ROWS.
Each entry in DIRTY-ROWS is `(ROW-IDX . CELLS)', where each cell is
`(CH FG BG WIDTH FLAGS)'."
  (let ((chunks nil))
    (cl-labels ((u16 (v) (unibyte-string (logand v #xFF) (logand (ash v -8) #xFF)))
                (u32 (v) (unibyte-string (logand v #xFF)
                                         (logand (ash v -8) #xFF)
                                         (logand (ash v -16) #xFF)
                                         (logand (ash v -24) #xFF))))
      ;; Header: magic "2FTM" (0x4D544632), rows, cols, cur_r=0, cur_c=0, flags=0 (hide cursor), pad=0, sb=0, dirty_n
      (push (u32 #x4D544632) chunks)
      (push (u16 rows) chunks)
      (push (u16 cols) chunks)
      (push (u16 (max 0 (1- rows))) chunks)
      (push (u16 (max 0 (1- cols))) chunks)
      (push (unibyte-string 0 0) chunks)
      (push (u16 0) chunks)
      (push (u16 (length dirty-rows)) chunks)
      (dolist (dr dirty-rows)
        (let ((r-idx (car dr))
              (cells (cdr dr)))
          (push (u16 r-idx) chunks)
          (push (u16 (length cells)) chunks)
          (dolist (c cells)
            (let* ((ch (nth 0 c))
                   (fg (or (nth 1 c) 0))
                   (bg (or (nth 2 c) 0))
                   (w  (or (nth 3 c) 1))
                   (fl (or (nth 4 c) 0))
                   (bm (logior (logand bg #x01FFFFFF)
                               (ash (logand w 3) 25)
                               (ash (logand fl #x1F) 27))))
              (push (u32 ch) chunks)
              (push (u32 fg) chunks)
              (push (u32 bm) chunks)
              (push (u32 0) chunks)))))
      (base64-encode-string (apply #'concat (nreverse chunks)) t))))

(ert-deftest egfx-test-gpu-2d-crisp-rect-watertight-and-rrect-aa ()
  "Verify adjacent sharp `kind=1' rects have zero seams under fractional scale while `kind=2' rrects keep SDF AA."
  (egfx--load-module)
  (skip-unless (fboundp 'egfx--native-offscreen-create))
  (let ((handle (funcall 'egfx--native-offscreen-create "egfx-2d")))
    (skip-unless handle)
    (let* ((cv (egfx-canvas :in 'detached :backend 'mock :width 300 :height 120))
           (surf (egfx-canvas-surface cv)))
      (unwind-protect
          (progn
            (setf (egfx-surface-backend surf) 'native-gpu
                  (egfx-surface-native-handle surf) handle)
            ;; White background so any sub-pixel seam leaks bright RGB > 71.
            ;; Group 1 applies a fractional UI scale `1.37' to adjacent fractional-width boxes.
            (egfx-scene-apply
             cv
             '((:clear)
               (:bg "#FFFFFF")
               (:group 1 :tx 10.3 :ty 8.7 :scale 1.37 :opacity 1.0)
               (:box 10 :group 1 :x 0.0  :y 0.0 :w 13.3 :h 24.0 :fill "#464759")
               (:box 11 :group 1 :x 13.3 :y 0.0 :w 17.4 :h 24.0 :fill "#464759")
               (:box 12 :group 1 :x 30.7 :y 0.0 :w 15.6 :h 24.0 :fill "#464759")
               (:box 13 :group 1 :x 46.3 :y 0.0 :w 19.7 :h 24.0 :fill "#464759")
               ;; Rounded card next to it must retain smooth SDF anti-aliasing.
               (:box 20 :x 190.0 :y 10.0 :w 80.0 :h 60.0 :radius 16.0 :fill "#464759")))
            (let* ((pw 600)
                   (ph 240)
                   (rgba (egfx--native-surface-grab-rgba handle pw ph)))
              (should (and (stringp rgba) (= (length rgba) (* pw ph 4))))
              ;; 1. Compute exact snapped physical bounds of the 4-tile bar
              ;;    (`d2_grab_rgba' uses `scale = 1.0' when unmounted):
              ;;    world_x0 = 10.3 -> 10, world_x1 = 10.3 + 66.0 * 1.37 = 100.72 -> 101
              ;;    world_y0 = 8.7  -> 9,  world_y1 = 8.7  + 24.0 * 1.37 = 41.58  -> 42
              (let ((x0 (round 10.3))
                    (x1 (round (+ 10.3 (* 66.0 1.37))))
                    (y0 (round 8.7))
                    (mid-y 25))
                ;; Topmost physical row `y0' must be 100% solid slate (zero 1px top feathering),
                ;; and the row just above `y0 - 1' must be pure white.
                (should (egfx-test--rgb-near-p (egfx-test--px-rgb rgba pw (+ x0 10) (1- y0)) 255 255 255 1))
                (should (egfx-test--rgb-near-p (egfx-test--px-rgb rgba pw (+ x0 10) y0) 70 71 89 1))
                ;; Every single physical pixel across all 3 internal tile seams must be solid RGB(70,71,89).
                (cl-loop for px from x0 below x1 do
                         (let ((c (egfx-test--px-rgb rgba pw px mid-y)))
                           (unless (egfx-test--rgb-near-p c 70 71 89 1)
                             (ert-fail (format "Seam detected in crisp rect bar at phys x=%d: got RGB=%S, expected (70 71 89)"
                                               px c))))))
              ;; 2. Verify rounded rect (`kind=2') corner arc still produces intermediate AA pixels.
              (let ((aa-found nil))
                (cl-loop for py from 10 to 26 do
                         (cl-loop for px from 190 to 206 do
                                  (let ((r (car (egfx-test--px-rgb rgba pw px py))))
                                    (when (and (> r 80) (< r 245))
                                      (setq aa-found t)))))
                (should aa-found))))
        (setf (egfx-surface-backend surf) 'mock
              (egfx-surface-native-handle surf) nil)
        (egfx--native-surface-destroy handle)
        (egfx-close cv)))))

(ert-deftest egfx-test-gpu-term-powerline-and-cell-bg-watertight-across-dpi ()
  "Verify zero cell-bg seams, edge-to-edge Powerline pills/arrows, box joins & ligatures across 1.0x..2.0x DPI."
  (egfx--load-module)
  (skip-unless (fboundp 'egfx--native-offscreen-create))
  (let ((handle (funcall 'egfx--native-offscreen-create "egfx-term")))
    (skip-unless handle)
    (unwind-protect
        (let* ((slate #x01464759) ; RGB(70, 71, 89)
               (blue  #x012563EB) ; RGB(37, 99, 235)
               (white #x01FFFFFF)
               ;; Row 0: [](fg=slate,bg=0) + "CLAUDE"(6 cells, bg=slate) + [](fg=slate,bg=blue)
               ;;        + "    "(4 cells, bg=blue) + [](fg=blue,bg=0)
               (row0 (append
                      (list (list #xE0B6 slate 0 1 0))
                      (mapcar (lambda (ch) (list ch white slate 1 0)) (string-to-list "      "))
                      (list (list #xE0B0 slate blue 1 0))
                      (mapcar (lambda (ch) (list ch white blue 1 0)) (string-to-list "    "))
                      (list (list #xE0B4 blue 0 1 0))))
               ;; Row 1: Box-drawing `╭───╮', double-box `╔═══╗', quadrants `▙▛', sextant `🬀', ligatures `-> !=='
               (row1 (mapcar (lambda (ch) (list ch slate 0 1 0))
                             (list #x256D #x2500 #x2500 #x2500 #x256E #x20
                                   #x2554 #x2550 #x2550 #x2550 #x2557 #x20
                                   #x2599 #x259B #x1FB00 #x20
                                   ?- ?> #x20 ?! ?= ?=)))
               (large-b64 (egfx-test--pack-2ftm-frame
                           8 80
                           (cl-loop for r from 0 below 6
                                    collect (cons r (make-list 80 (list #x20 slate 0 1 0))))))
               (b64 (egfx-test--pack-2ftm-frame 4 28 (list (cons 0 row0) (cons 1 row1)))))
          ;; Verify >4096-byte unibyte payloads (`EGFX_VAL_BYTES' path, both base64 and raw binary) succeed.
          (should (> (length large-b64) 4096))
          (should (car (egfx--native-surface-call handle "apply-frame" large-b64)))
          (should (car (egfx--native-surface-call handle "apply-frame" (base64-decode-string large-b64))))
          ;; White terminal background acts as high-contrast seam detector.
          (should (car (egfx--native-surface-call
                        handle "configure" "monospace" 13.5 "#FFFFFF" "#1F2328" "#2563EB" nil "box")))
          (dolist (sc '(1.0 1.25 1.5 2.0))
            (should (car (egfx--native-surface-call handle "set-scale" sc)))
            (let* ((m-res (egfx--native-surface-call handle "metrics"))
                   (m (cdr m-res))
                   (cw-px (round (* (aref m 2) sc)))
                   (ch-px (round (* (aref m 3) sc)))
                   (px0 (round (* (aref m 5) sc)))
                   (py0 (round (* (aref m 6) sc)))
                   (pw (+ (* px0 2) (* cw-px 28)))
                   (ph (+ (* py0 2) (* ch-px 4))))
              (should (car m-res))
              (should (car (egfx--native-surface-call handle "apply-frame" b64)))
              (let ((rgba (egfx--native-surface-grab-rgba handle pw ph)))
                (should (and (stringp rgba) (= (length rgba) (* pw ph 4))))
                ;; Invariant 1: Top row `py0' and middle row of cells 1..6 (contiguous slate bg)
                ;; must have ZERO vertical seams and ZERO 1px top feathering.
                (let ((x-bar-start (+ px0 cw-px))
                      (x-bar-end   (+ px0 (* cw-px 7)))
                      (y-mid       (+ py0 (/ ch-px 2))))
                  (should (egfx-test--rgb-near-p
                           (egfx-test--px-rgb rgba pw (+ x-bar-start 2) (1- py0)) 255 255 255 1))
                  (cl-loop for x from x-bar-start below x-bar-end do
                           (let ((c-top (egfx-test--px-rgb rgba pw x py0))
                                 (c-mid (egfx-test--px-rgb rgba pw x y-mid)))
                             (unless (and (egfx-test--rgb-near-p c-top 70 71 89 1)
                                          (egfx-test--rgb-near-p c-mid 70 71 89 1))
                               (ert-fail (format "Scale %.2f cell-bg seam at phys x=%d: top=%S mid=%S"
                                                 sc x c-top c-mid)))))
                  ;; Invariant 2: Left curved pill `' (col 0) right edge `x-bar-start - 1'
                  ;; must meet col 1 cleanly at `y-mid' with solid slate RGB(70,71,89).
                  (should (egfx-test--rgb-near-p
                           (egfx-test--px-rgb rgba pw (1- x-bar-start) y-mid) 70 71 89 2))
                  ;; Invariant 3: Solid right triangle `' (col 7, fg=slate, bg=blue):
                  ;; - Leftmost column `x-bar-end' must join col 6 seamlessly in solid slate;
                  ;; - No pixel anywhere inside col 7 may bleed the white terminal background!
                  (let ((x-tri0 x-bar-end)
                        (x-tri1 (+ x-bar-end cw-px)))
                    (should (egfx-test--rgb-near-p
                             (egfx-test--px-rgb rgba pw x-tri0 y-mid) 70 71 89 2))
                    (cl-loop for y from py0 below (+ py0 ch-px) do
                             (cl-loop for x from x-tri0 below x-tri1 do
                                      (let ((c (egfx-test--px-rgb rgba pw x y)))
                                        ;; Every pixel in `' is convex combination of slate(70,71,89) and blue(37,99,235):
                                        ;; red channel can NEVER exceed 72 (white bleed would push R > 90).
                                        (when (> (nth 0 c) 74)
                                          (ert-fail (format "Scale %.2f white bleed inside Powerline  at (%d,%d): %S"
                                                            sc x y c)))))))
                  ;; Invariant 4: Right curved pill `' (col 12) leftmost column joins col 11 in solid blue.
                  (let ((x-pill-r (+ px0 (* cw-px 12))))
                    (should (egfx-test--rgb-near-p
                             (egfx-test--px-rgb rgba pw x-pill-r y-mid) 37 99 235 2))))
                ;; Invariant 5: Row 1 `───' (cols 1..3) has continuous ink across cell boundaries,
                ;; and ligature run `->' (cols 16..17) renders visible ink.
                (let ((r1-y0 (+ py0 ch-px))
                      (r1-y1 (+ py0 (* ch-px 2)))
                      (seam-x (+ px0 (* cw-px 2)))
                      (lig-x0 (+ px0 (* cw-px 16)))
                      (lig-x1 (+ px0 (* cw-px 18)))
                      (box-hit nil)
                      (lig-hit nil))
                  (cl-loop for y from r1-y0 below r1-y1 do
                           (when (egfx-test--rgb-near-p (egfx-test--px-rgb rgba pw (1- seam-x) y) 70 71 89 2)
                             (when (egfx-test--rgb-near-p (egfx-test--px-rgb rgba pw seam-x y) 70 71 89 2)
                               (setq box-hit t))))
                  (should box-hit)
                  (cl-loop for y from r1-y0 below r1-y1 do
                           (cl-loop for x from lig-x0 below lig-x1 do
                                    (when (< (nth 0 (egfx-test--px-rgb rgba pw x y)) 200)
                                      (setq lig-hit t))))
                  (should lig-hit))))))
      (egfx--native-surface-destroy handle))))

(ert-deftest egfx-test-host-fsm-c-conformance-selftest ()
  "Verify C `egfx_host_fsm' invariants and 4-platform target resolution."
  (egfx--load-module)
  (skip-unless (fboundp 'egfx--native-host-fsm-selftest))
  (let ((res (egfx--native-host-fsm-selftest)))
    (unless (eq res t)
      (ert-fail (format "egfx_host_fsm_selftest failed: %S" res)))
    (should (eq res t))))

(ert-deftest egfx-test-frame-geometry-platform-agnostic-child-resolution ()
  "Resolve child-frame targets purely from window-id capabilities."
  (let ((parent 'fake-top-frame)
        (child 'fake-child-frame)
        (p-wid nil) (p-owid nil)
        (c-wid nil) (c-owid nil))
    (cl-letf (((symbol-function 'window-system)
               (lambda (&rest _args)
                 (error "egfx--frame-geometry must never consult `window-system'")))
              ((symbol-function 'frame-parent)
               (lambda (f) (if (eq f child) parent nil)))
              ((symbol-function 'frame-position)
               (lambda (f) (if (eq f child) '(240 . 110) '(0 . 0))))
              ((symbol-function 'frame-edges)
               (lambda (f type)
                 (cond
                  ((and (eq f child) (eq type 'outer-edges)) '(240 110 1020 606))
                  ((and (eq f child) (eq type 'inner-edges)) '(242 112 1018 604))
                  (t '(100 50 1540 950)))))
              ((symbol-function 'frame-parameter)
               (lambda (f param)
                 (cond
                  ((and (eq f parent) (eq param 'title)) "Emacs Main")
                  ((and (eq f child) (eq param 'title)) "Child Popup")
                  ((and (eq f parent) (eq param 'window-id)) p-wid)
                  ((and (eq f parent) (eq param 'outer-window-id)) p-owid)
                  ((and (eq f child) (eq param 'window-id)) c-wid)
                  ((and (eq f child) (eq param 'outer-window-id)) c-owid)
                  (t nil))))
              ((symbol-function 'frame-pixel-width)
               (lambda (f) (if (eq f parent) 1440 780)))
              ((symbol-function 'frame-pixel-height)
               (lambda (f) (if (eq f parent) 900 496))))
      ;; 1. 64-bit PGTK (both Wayland and PGTK-on-X11): heap widget pointer + no child outer-window-id.
      (setq p-wid "94265710001200" p-owid "94265709000100"
            c-wid "94265712384512" c-owid nil)
      (let* ((fg (egfx--frame-geometry child))
             (tv (nth 7 fg)))
        (should (equal (nth 0 fg) "94265710001200"))
        (should (= (nth 2 fg) 242.0))
        (should (= (nth 3 fg) 112.0))
        (should (= (nth 4 fg) 1440.0))
        (should (= (nth 5 fg) 900.0))
        (should (eq (nth 6 fg) t))
        (should (vectorp tv))
        (should (eq (aref tv 0) t))
        (should (= (aref tv 1) 242.0))
        (should (= (aref tv 2) 112.0)))
      ;; 2. 32-bit PGTK: parent exposes outer-window-id while embedded child lacks outer-window-id.
      (setq p-wid "1200" p-owid "1100"
            c-wid "1300" c-owid nil)
      (should (eq (aref (nth 7 (egfx--frame-geometry child)) 0) t))
      ;; 3. Classic X11: child owns distinct 32-bit XID + outer-window-id; target-vec still retains rel offset.
      (setq p-wid "37748743" p-owid "37748739"
            c-wid "37748912" c-owid "37748910")
      (let* ((fg (egfx--frame-geometry child))
             (tv (nth 7 fg)))
        (should (equal (nth 0 fg) "37748912"))
        (should (equal (nth 1 fg) "Child Popup"))
        (should (= (nth 4 fg) 780.0))
        (should (= (nth 5 fg) 496.0))
        (should (eq (aref tv 0) nil))
        (should (= (aref tv 1) 242.0))
        (should (= (aref tv 2) 112.0))
        (should (equal (aref tv 3) "37748743"))
        (should (= (aref tv 5) 1440.0)))
      ;; 4. macOS Cocoa / Windows Win32: distinct 32-bit child window-id.
      (setq p-wid "1" p-owid nil
            c-wid "2" c-owid nil)
      (let* ((fg (egfx--frame-geometry child))
             (tv (nth 7 fg)))
        (should (equal (nth 0 fg) "2"))
        (should (= (nth 4 fg) 780.0))
        (should (= (nth 5 fg) 496.0))
        (should (eq (aref tv 0) nil)))))
  ;; Mechanical L1 gate: `egfx-anchor.el' and `egfx-sync.el' must stay 100% free
  ;; of `window-system' and `system-type' platform branches.
  (let ((pkg-root (file-name-directory (locate-library "egfx"))))
    (dolist (rel '("lisp/egfx-anchor.el" "lisp/egfx-sync.el"))
      (let ((path (expand-file-name rel pkg-root)))
        (when (file-readable-p path)
          (with-temp-buffer
            (insert-file-contents path)
            (goto-char (point-min))
            (while (re-search-forward ";.*$" nil t)
              (replace-match ""))
            (goto-char (point-min))
            (should-not (re-search-forward "\\_<\\(window-system\\|system-type\\)\\_>" nil t))))))))

(ert-deftest egfx-test-hide-preserves-geometry-and-configure-rollback ()
  "Hiding a native surface preserves last (W, H) and rolls back cache on failure."
  (let ((fake-handle (list 'fake-hide-surface))
        (cfg-ok t)
        (last-args nil))
    (cl-letf (((symbol-function 'egfx-available-p)
               (lambda (backend &optional _frame)
                 (memq backend '(native-gpu mock))))
              ((symbol-function 'egfx--native-surface-create)
               (lambda (&rest _args) fake-handle))
              ((symbol-function 'egfx--native-surface-configure)
               (lambda (&rest args)
                 (setq last-args args)
                 cfg-ok))
              ((symbol-function 'egfx--native-surface-destroy)
               (lambda (&rest _args) t))
              ((symbol-function 'egfx--native-surface-poll-events)
               (lambda (&rest _args) nil))
              ((symbol-function 'egfx--native-surface-frame-count)
               (lambda (&rest _args) 0))
              ((symbol-function 'egfx--native-surface-invalidate)
               (lambda (&rest _args) t))
              ((symbol-function 'egfx--anchor-resolve)
               (lambda (&rest _args)
                 (list :frame (selected-frame) :visible t
                       :x 12.0 :y 36.0 :w 960.0 :h 640.0 :scale 2.0
                       :clip '(12.0 36.0 960.0 640.0)))))
      (let ((cv (egfx-canvas :in '(:rect-fn (lambda () '(12 36 960 640)))
                             :backend 'native-gpu)))
        (unwind-protect
            (let ((surf (egfx-canvas-surface cv)))
              (egfx--sync-one surf)
              (should (= (length last-args) 35))
              (should (vectorp (nth 34 last-args)))
              ;; Simulate failed hide configure: cache key must NOT become `hidden'.
              (setq cfg-ok nil)
              (egfx--apply-native-hidden surf)
              (should-not (eq (egfx-surface-last-configure-key surf) 'hidden))
              ;; Succeeding hide forwards non-zero last (W=960, H=640) and marks `hidden'.
              (setq cfg-ok t)
              (egfx--apply-native-hidden surf)
              (should (eq (egfx-surface-last-configure-key surf) 'hidden))
              (should (= (nth 10 last-args) 960.0))
              (should (= (nth 11 last-args) 640.0))
              (should (null (nth 16 last-args))))
          (egfx-close cv))))))

(ert-deftest egfx-test-gpu-2d-hide-resize-remap-nonblack-pixels ()
  "Verify offscreen GPU `egfx-2d' stays non-black across hide and resize."
  (egfx--load-module)
  (skip-unless (fboundp 'egfx--native-offscreen-create))
  (let ((handle (funcall 'egfx--native-offscreen-create "egfx-2d")))
    (skip-unless handle)
    (let* ((cv (egfx-canvas :in 'detached :width 320 :height 160 :backend 'mock))
           (surf (egfx-canvas-surface cv)))
      (unwind-protect
          (progn
            (setf (egfx-surface-backend surf) 'native-gpu
                  (egfx-surface-native-handle surf) handle)
            ;; 1. Initial modal scene (320x160): dark card + accent CTA bar at (24, 36).
            (egfx-scene-apply
             cv
             '((:clear)
               (:bg "#161821")
               (:box 1 :x 24.0 :y 36.0 :w 240.0 :h 80.0 :fill "#2563EB")))
            (let ((rgba1 (egfx--native-surface-grab-rgba handle 320 160)))
              (should (and (stringp rgba1) (= (length rgba1) (* 320 160 4))))
              ;; Background at (8, 8) is non-black RGB(22, 24, 33); box at (60, 60) is RGB(37, 99, 235).
              (should (egfx-test--rgb-near-p (egfx-test--px-rgb rgba1 320 8 8) 22 24 33 1))
              (should (egfx-test--rgb-near-p (egfx-test--px-rgb rgba1 320 60 60) 37 99 235 1)))
            ;; 2. Exercise L0 hide transition (`visible = nil') preserving last non-zero (320, 160).
            (should (egfx--native-surface-configure
                     handle nil "" 0.0 0.0 320.0 160.0 nil
                     24.0 36.0 320.0 160.0
                     24.0 36.0 320.0 160.0
                     nil nil 1.0 0.0 0 2 0 1 60.0
                     0.086 0.094 0.129 1.0
                     nil 0 0 0.0 nil
                     [nil 24.0 36.0 nil "" 320.0 160.0]))
            ;; 3. Stage expanded modal scene while hidden, then grab resized 420x200 frame on remap:
            ;;    must never collapse to `(0, 0)' or render an all-black surface.
            (egfx-scene-apply
             cv
             '((:clear)
               (:bg "#161821")
               (:box 1 :x 24.0 :y 36.0 :w 376.0 :h 148.0 :fill "#10B981")))
            (let ((rgba2 (egfx--native-surface-grab-rgba handle 420 200)))
              (should (and (stringp rgba2) (= (length rgba2) (* 420 200 4))))
              ;; Top-left margin (8, 8) stays card bg RGB(22, 24, 33) (not collapsed to origin (0,0)),
              ;; and newly expanded region (380, 175) renders emerald RGB(16, 185, 129) (non-black!).
              (should (egfx-test--rgb-near-p (egfx-test--px-rgb rgba2 420 8 8) 22 24 33 1))
              (should (egfx-test--rgb-near-p (egfx-test--px-rgb rgba2 420 380 175) 16 185 129 1))))
        (setf (egfx-surface-backend surf) 'mock
              (egfx-surface-native-handle surf) nil)
        (egfx--native-surface-destroy handle)
        (egfx-close cv)))))

(ert-deftest egfx-test-ime-cursor-rect-translation-and-visibility-gating ()
  "Verify `egfx-set-ime-cursor-rect' translates custom/child-frame offsets and clears when hidden."
  (let ((rect (list :x 40 :y 60 :w 300 :h 120 :visible t)))
    (egfx-with-canvas (cv :in (list :rect-fn (lambda () rect))
                          :backend 'mock)
      (should (null (plist-get (egfx-canvas-info cv) :ime-rect)))
      ;; Setting canvas-local `(15, 22, 2, 18)' shifts by custom mount `(40, 60)'.
      (egfx-set-ime-cursor-rect cv 15 22 2 18)
      (should (equal (plist-get (egfx-canvas-info cv) :ime-rect)
                     '(55.0 82.0 2.0 18.0)))
      ;; Moving the mount rect automatically updates the resolved parent IME spot.
      (setq rect (list :x 100 :y 140 :w 300 :h 120 :visible t))
      (egfx-refresh cv)
      (should (equal (plist-get (egfx-canvas-info cv) :ime-rect)
                     '(115.0 162.0 2.0 18.0)))
      ;; Hiding the mount clears the active IME spot, and remapping restores it.
      (setq rect (list :x 100 :y 140 :w 300 :h 120 :visible nil))
      (egfx-refresh cv)
      (should (null (plist-get (egfx-canvas-info cv) :ime-rect)))
      (setq rect (list :x 100 :y 140 :w 300 :h 120 :visible t))
      (egfx-refresh cv)
      (should (equal (plist-get (egfx-canvas-info cv) :ime-rect)
                     '(115.0 162.0 2.0 18.0)))
      ;; Explicit nil clears the IME spot while canvas stays visible.
      (egfx-set-ime-cursor-rect cv nil)
      (should (null (plist-get (egfx-canvas-info cv) :ime-rect))))))

(defvar w32-ansi-code-page)

(ert-deftest egfx-test-to-utf8-str-w32-cp936-and-mixed-concat-invariants ()
  "Verify `egfx--to-utf8-str' guarantees exact UTF-8 byte lengths across CP936/raw/surrogate strings."
  (let* ((w32-ansi-code-page 936)
         (cp936-font (encode-coding-string "宋体" 'cp936))
         (mixed-font (concat "13px " (string-as-multibyte cp936-font) ", sans-serif"))
         (surrogate (string #xd800 ?A #xdfff))
         (bad-raw (unibyte-string #xff #xfe ?X))
         (s1 (egfx--to-utf8-str "JetBrains Mono"))
         (s2 (egfx--to-utf8-str cp936-font))
         (s3 (egfx--to-utf8-str mixed-font))
         (s4 (egfx--to-utf8-str surrogate))
         (s5 (egfx--to-utf8-str bad-raw))
         (combined (concat s1 s2 s3 s4 s5)))
    (should (equal s2 "宋体"))
    (should (equal s3 "13px 宋体, sans-serif"))
    (dolist (s (list s1 s2 s3 s4 s5 combined))
      (should (= (string-bytes s)
                 (length (encode-coding-string s 'utf-8)))))
    (should (= (string-bytes combined)
               (+ (string-bytes s1) (string-bytes s2) (string-bytes s3)
                  (string-bytes s4) (string-bytes s5))))))

(ert-deftest egfx-test-native-candidate-urls-domestic-mirror-priority-and-isolation ()
  "Verify `egfx--native-candidate-urls' domestic priority and hermetic isolation."
  (let* ((tmp-gh (make-temp-file "egfx-git-gh-" t))
         (tmp-fj (make-temp-file "egfx-git-fj-" t))
         (egfx-native-release-catalog
          '((egfx-fake-mir :module "egfx-fake-mir" :version "1" :repo "emacs-gfx/egfx-fake-mir")))
         (egfx-install-native-url nil)
         (egfx-install-native-mirror-url "https://vhkd.top/egfx/native/"))
    (unwind-protect
        (progn
          (dolist (pair (list (cons tmp-gh "https://github.com/emacs-gfx/egfx-fake-mir.git")
                              (cons tmp-fj "https://forgejo.vhkd.top/emacs-gfx/egfx-fake-mir.git")))
            (let ((dir (car pair))
                  (url (cdr pair)))
              (write-region "(provide 'egfx-fake-mir)\n" nil
                            (expand-file-name "egfx-fake-mir.el" dir) nil 'silent)
              (make-directory (expand-file-name ".git" dir) t)
              (write-region (format "[remote \"origin\"]\n\turl = %s\n" url)
                            nil (expand-file-name ".git/config" dir) nil 'silent)))
          ;; 1. Default GitHub archive + GitHub git checkout -> GitHub first, vhkd.top fallback.
          (let ((load-path (cons tmp-gh load-path))
                (package-archives '(("egfx" . "https://emacs-gfx.github.io/packages/")))
                (egfx-install-archive-url "https://emacs-gfx.github.io/packages/"))
            (should (equal (egfx--native-candidate-urls 'egfx-fake-mir "darwin-arm64")
                           '("https://github.com/emacs-gfx/egfx-fake-mir/releases/download/native-v1/egfx-fake-mir-v1-darwin-arm64.dylib"
                             "https://vhkd.top/egfx/native/egfx-fake-mir-v1-darwin-arm64.dylib"))))
          ;; 2. Domestic archive on vhkd.top -> vhkd.top mirror first, GitHub fallback.
          (let ((load-path (cons tmp-gh load-path))
                (package-archives '(("egfx" . "https://vhkd.top/egfx/packages/")))
                (egfx-install-archive-url "https://emacs-gfx.github.io/packages/"))
            (should (equal (egfx--native-candidate-urls 'egfx-fake-mir "darwin-arm64")
                           '("https://vhkd.top/egfx/native/egfx-fake-mir-v1-darwin-arm64.dylib"
                             "https://github.com/emacs-gfx/egfx-fake-mir/releases/download/native-v1/egfx-fake-mir-v1-darwin-arm64.dylib"))))
          ;; 3. Forgejo git checkout (`origin' = forgejo.vhkd.top) even with default archive -> vhkd.top mirror first.
          (let ((load-path (cons tmp-fj load-path))
                (package-archives '(("egfx" . "https://emacs-gfx.github.io/packages/")))
                (egfx-install-archive-url "https://emacs-gfx.github.io/packages/"))
            (should (equal (egfx--native-candidate-urls 'egfx-fake-mir "linux-x86_64")
                           '("https://vhkd.top/egfx/native/egfx-fake-mir-v1-linux-x86_64.so"
                             "https://github.com/emacs-gfx/egfx-fake-mir/releases/download/native-v1/egfx-fake-mir-v1-linux-x86_64.so"))))
          ;; 4. Hermetic `file://' test fixtures inject zero HTTP mirror URLs.
          (cl-letf (((symbol-function 'egfx-native-module-url)
                     (lambda (_pkg &optional _plat) "file:///tmp/fallback.dylib")))
            (should (equal (egfx--native-candidate-urls
                            'egfx-fake-mir "darwin-arm64"
                            '(("urls" . ("file:///tmp/primary.dylib"))))
                           '("file:///tmp/primary.dylib" "file:///tmp/fallback.dylib")))))
      (ignore-errors (delete-directory tmp-gh t))
      (ignore-errors (delete-directory tmp-fj t)))))

(ert-deftest egfx-test-window-viewport-full-bleed-and-split-invariants ()
  "Verify `egfx-window-viewport' bleeds outer GUI borders while preserving bars and split dividers."
  (let ((win (selected-window))
        (side-left t)
        (side-right t)
        (side-top t)
        (side-bottom nil)
        (i-edges '(58 12 1357 801))
        (p-edges '(12 12 1425 829))
        (ibw 12)
        (fnw 1440)
        (fnh 847)
        (ml-h 16)
        (bdiv 0)
        (rdiv 0)
        (parent-fr nil)
        (preserve-ib nil))
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
              ((symbol-function 'frame-parent) (lambda (_f) parent-fr))
              ((symbol-function 'frame-parameter)
               (lambda (_f k)
                 (and (eq k 'egfx-preserve-internal-border) preserve-ib)))
              ((symbol-function 'window-inside-pixel-edges) (lambda (_w) i-edges))
              ((symbol-function 'window-pixel-edges) (lambda (_w) p-edges))
              ((symbol-function 'frame-internal-border-width) (lambda (_f) ibw))
              ((symbol-function 'frame-native-width) (lambda (_f) fnw))
              ((symbol-function 'frame-native-height) (lambda (_f) fnh))
              ((symbol-function 'frame-char-width) (lambda (_f) 7))
              ((symbol-function 'frame-char-height) (lambda (_f) 16))
              ((symbol-function 'window-mode-line-height) (lambda (_w) ml-h))
              ((symbol-function 'window-bottom-divider-width) (lambda (_w) bdiv))
              ((symbol-function 'window-right-divider-width) (lambda (_w) rdiv))
              ((symbol-function 'window-at-side-p)
               (lambda (_w side)
                 (pcase side
                   ('left side-left)
                   ('right side-right)
                   ('top side-top)
                   ('bottom side-bottom)))))
      (let ((vp (egfx-window-viewport win)))
        (should (equal (list (plist-get vp :x) (plist-get vp :y)
                             (plist-get vp :w) (plist-get vp :h))
                       '(0 0 1440 813)))
        (should (= (plist-get vp :right-div) 0))
        (should (= (plist-get vp :right-hit-inset) 0.0)))
      (setq i-edges '(58 36 1357 813))
      (should (= (plist-get (egfx-window-viewport win) :y) 36))
      (setq p-edges '(12 30 1425 829)
            i-edges '(58 30 1357 813))
      (should (= (plist-get (egfx-window-viewport win) :y) 30))
      (setq p-edges '(12 12 717 829)
            i-edges '(20 12 694 813)
            side-right nil)
      (let ((vp (egfx-window-viewport win)))
        (should (= (plist-get vp :x) 0))
        (should (= (plist-get vp :y) 0))
        (should (= (plist-get vp :w) 717))
        (should (>= (plist-get vp :right-div) 1)))
      (setq p-edges '(717 12 1425 829)
            i-edges '(725 12 1402 813)
            side-left nil
            side-right t)
      (let ((vp (egfx-window-viewport win)))
        (should (equal (list (plist-get vp :x) (plist-get vp :y)
                             (plist-get vp :w) (plist-get vp :h))
                       '(717 0 723 813))))
      (setq p-edges '(1 1 479 319)
            i-edges '(9 1 456 303)
            ibw 1 fnw 480 fnh 320
            side-left t side-right t
            preserve-ib t)
      (let ((vp (egfx-window-viewport win)))
        (should (equal (list (plist-get vp :x) (plist-get vp :y)
                             (plist-get vp :w) (plist-get vp :h))
                       '(1 1 478 302)))))))

(ert-deftest egfx-test-echo-area-dismissal-and-multi-surface-window-isolation ()
  ;; 1. Native pipe user actions (`pointer-down', `wheel', drag `pointer-move',
  ;;    `key-down') clear stale echo-area messages before callbacks run, while
  ;;    preserving hover-only moves, callback-emitted messages, and `isearch'.
  (let* ((echo-msg "Stale echo")
         (queued nil)
         (surf (egfx--surface-make
                :id 9998
                :live-p t
                :visible t
                :backend 'native-gpu
                :native-handle 'fake-handle
                :pointer-mode 'capture
                :keyboard-mode 'emacs
                :on-event (lambda (_s ev)
                            (when (eq (plist-get ev :type) 'pointer-up)
                              (message "Fresh click message")))))
         (egfx--surfaces (list surf))
         (noninteractive nil)
         (isearch-mode nil))
    (cl-letf (((symbol-function 'current-message) (lambda () echo-msg))
              ((symbol-function 'active-minibuffer-window) (lambda () nil))
              ((symbol-function 'message)
               (lambda (fmt &rest args)
                 (setq echo-msg (and fmt (apply #'format fmt args)))))
              ((symbol-function 'egfx--native-surface-poll-events)
               (lambda (_h)
                 (prog1 queued (setq queued nil)))))
      ;; Pure hover (`code = 0' -> `:button nil') must NOT wipe echo message.
      (setq queued '((:type pointer-move :x 40.0 :y 40.0 :code 0)))
      (egfx--poll-all-events)
      (should (equal echo-msg "Stale echo"))
      ;; Click (`pointer-down' + `pointer-up'): clears `"Stale echo"' on down,
      ;; and preserves `"Fresh click message"' emitted during `pointer-up'.
      (setq queued '((:type pointer-down :x 40.0 :y 40.0 :code 1 :clicks 1)
                     (:type pointer-up   :x 40.0 :y 40.0 :code 1 :clicks 1)))
      (egfx--poll-all-events)
      (should (equal echo-msg "Fresh click message"))
      ;; Wheel scroll clears `"Fresh click message"' unless `isearch-mode' is on.
      (setq isearch-mode t
            queued '((:type wheel :x 40.0 :y 40.0 :dx 0.0 :dy -24.0 :code 1)))
      (egfx--poll-all-events)
      (should (equal echo-msg "Fresh click message"))
      (setq isearch-mode nil
            queued '((:type wheel :x 40.0 :y 40.0 :dx 0.0 :dy -24.0 :code 1)))
      (egfx--poll-all-events)
      (should-not echo-msg)
      ;; Active drag (`pointer-move' with `:code 1') and `key-down' clear echo.
      (setq echo-msg "Drag echo"
            queued '((:type pointer-move :x 50.0 :y 50.0 :code 1)))
      (egfx--poll-all-events)
      (should-not echo-msg)
      (setq echo-msg "Key echo"
            queued '((:type key-down :code 13 :key "j")))
      (egfx--poll-all-events)
      (should-not echo-msg)))
  ;; 2. Two window-anchored surfaces for the same buffer never hijack each
  ;;    other's live window when one window switches buffers.
  (let ((buf (generate-new-buffer " *egfx-split-iso*"))
        (other (generate-new-buffer " *egfx-split-other*")))
    (save-window-excursion
      (unwind-protect
          (progn
            (delete-other-windows)
            (let* ((w1 (selected-window))
                   (_ (set-window-buffer w1 buf))
                   (w2 (split-window w1 nil 'right)))
              (set-window-buffer w2 buf)
              (egfx-with-canvas (cv1 :in w1 :backend 'mock)
                (egfx-with-canvas (cv2 :in w2 :backend 'mock)
                  (let ((s1 (egfx-canvas-surface cv1))
                        (s2 (egfx-canvas-surface cv2)))
                    (should (eq (plist-get (egfx--anchor-resolve
                                            (egfx-surface-anchor s1) s1)
                                           :window)
                                w1))
                    (should (eq (plist-get (egfx--anchor-resolve
                                            (egfx-surface-anchor s2) s2)
                                           :window)
                                w2))
                    ;; Switch `w1' away from `buf': `s1' hides rather than
                    ;; colliding onto `w2' (already owned by live `s2').
                    (set-window-buffer w1 other)
                    (should-not (egfx--anchor-resolve
                                 (egfx-surface-anchor s1) s1))
                    (should (eq (plist-get (egfx--anchor-resolve
                                            (egfx-surface-anchor s2) s2)
                                           :window)
                                w2)))))))
        (when (buffer-live-p buf) (kill-buffer buf))
        (when (buffer-live-p other) (kill-buffer other))))))

(ert-deftest egfx-test-win32-linux-pointer-move-drag-and-coalescing ()
  "Verify Win32/Linux pointer-move button coalescing, delta accumulation, and drag lifecycle."
  ;; 1. Batch coalescing must NOT merge hover (`code=0') into drag (`code=1')
  ;;    and must accumulate `:dx'/`:dy' across consecutive drag moves.
  (let ((batch (egfx--coalesce-event-batch
                '((:type pointer-move :x 10.0 :y 20.0 :dx 2.0 :dy 1.0 :code 0)
                  (:type pointer-move :x 14.0 :y 22.0 :dx 4.0 :dy 2.0 :code 0)
                  (:type pointer-move :x 25.0 :y 22.0 :dx 11.0 :dy 0.0 :code 1)
                  (:type pointer-move :x 40.0 :y 25.0 :dx 15.0 :dy 3.0 :code 1)))))
    (should (= (length batch) 2))
    (should (null (plist-get (nth 0 batch) :button)))
    (should (= (plist-get (nth 0 batch) :dx) 6.0))
    (should (= (plist-get (nth 0 batch) :dy) 3.0))
    (should (eq (plist-get (nth 1 batch) :button) 'left))
    (should (= (plist-get (nth 1 batch) :dx) 26.0))
    (should (= (plist-get (nth 1 batch) :dy) 3.0)))
  ;; 2. On Win32 (`w32') and Linux (`x'), drag gestures complete cleanly both
  ;;    with `:button left' (updated DLL) and `:button nil' (prebuilt DLL), and
  ;;    `focus-out' (`WM_CAPTURECHANGED') resets interrupted drags.
  (let ((phases nil))
    (egfx-with-canvas (cv :in 'detached :backend 'mock :width 300 :height 200
                          :on-drag (lambda (ev)
                                     (push (list (plist-get ev :type)
                                                 (round (plist-get ev :x)))
                                           phases)))
      (egfx-add cv 'bar :box :at '(10 10) :size '(200 32))
      (let ((surf (egfx-canvas-surface cv)))
        (dolist (ws '(w32 x))
          (dolist (move-btn '(left nil))
            (setq phases nil)
            (let ((window-system ws))
              (egfx--canvas-handle-event
               cv surf '(:type pointer-down :button left :x 30.0 :y 20.0 :clicks 1))
              (egfx--canvas-handle-event
               cv surf (list :type 'pointer-move :button move-btn :x 60.0 :y 20.0 :dx 30.0 :dy 0.0))
              (egfx--canvas-handle-event
               cv surf (list :type 'pointer-move :button move-btn :x 95.0 :y 20.0 :dx 35.0 :dy 0.0))
              (egfx--canvas-handle-event
               cv surf '(:type pointer-up :button left :x 95.0 :y 20.0 :clicks 1)))
            (should (equal (nreverse phases)
                           '((drag-start 30) (drag-move 60) (drag-move 95) (drag-end 95))))))
        ;; Interrupted capture (`focus-out') clears press state immediately.
        (let ((window-system 'w32))
          (egfx--canvas-handle-event
           cv surf '(:type pointer-down :button left :x 30.0 :y 20.0 :clicks 1))
          (should (eq (egfx-canvas-press-button cv) 'left))
          (egfx--canvas-handle-event cv surf '(:type focus-out))
          (should (null (egfx-canvas-press-button cv)))
          (should (null (egfx-canvas-dragging-p cv))))
        ;; On macOS (`ns'), unpressed `mouseMoved:' (`:button nil') clears stale press.
        (let ((window-system 'ns))
          (egfx--canvas-handle-event
           cv surf '(:type pointer-down :button left :x 30.0 :y 20.0 :clicks 1))
          (egfx--canvas-handle-event
           cv surf '(:type pointer-move :button nil :x 60.0 :y 20.0 :dx 30.0 :dy 0.0))
          (should (null (egfx-canvas-press-button cv))))))))

(ert-deftest egfx-test-wheel-phase-and-momentum-coalescing ()
  "Verify `wheel' normalization & batch coalescing preserve gesture/momentum boundaries."
  (let ((batch (egfx--coalesce-event-batch
                '((:type wheel :x 120.0 :y 200.0 :dx 0.0 :dy 0.0 :code 1 :phase 1 :clicks 0 :modifiers 0)
                  (:type wheel :x 122.0 :y 200.0 :dx 0.0 :dy -4.0 :code 1 :phase 2 :clicks 0 :modifiers 0)
                  (:type wheel :x 124.0 :y 200.0 :dx 0.0 :dy -6.0 :code 1 :phase 2 :clicks 0 :modifiers 0)
                  (:type wheel :x 124.0 :y 200.0 :dx 0.0 :dy 0.0 :code 1 :phase 3 :clicks 0 :modifiers 0)
                  (:type wheel :x 360.0 :y 200.0 :dx 0.0 :dy -5.0 :code 1 :phase 1 :clicks 1 :modifiers 0)
                  (:type wheel :x 362.0 :y 200.0 :dx 0.0 :dy -3.0 :code 1 :phase 2 :clicks 1 :modifiers 0)
                  (:type wheel :x 364.0 :y 200.0 :dx 0.0 :dy -2.0 :code 1 :phase 2 :clicks 1 :modifiers 0)))))
    (should (= (length batch) 5))
    (should (eq (plist-get (nth 0 batch) :phase) 'begin))
    (should-not (plist-get (nth 0 batch) :momentum))
    (should (eq (plist-get (nth 1 batch) :phase) 'changed))
    (should (= (plist-get (nth 1 batch) :dy) -10.0))
    (should-not (plist-get (nth 1 batch) :momentum))
    (should (eq (plist-get (nth 2 batch) :phase) 'end))
    (should-not (plist-get (nth 2 batch) :momentum))
    (should (eq (plist-get (nth 3 batch) :phase) 'begin))
    (should (eq (plist-get (nth 3 batch) :momentum) t))
    (should (eq (plist-get (nth 4 batch) :phase) 'changed))
    (should (eq (plist-get (nth 4 batch) :momentum) t))
    (should (= (plist-get (nth 4 batch) :dy) -5.0))))

(ert-deftest egfx-test-font-available-api ()
  "Verify cross-platform `egfx-font-available-p' contract across empty, absent, and system families."
  (should-not (egfx-font-available-p nil))
  (should-not (egfx-font-available-p ""))
  (should-not (egfx-font-available-p "   "))
  (should-not (egfx-font-available-p "__EgfxDefinitelyMissingFontFamily9999__"))
  (when (and (egfx-available-p) (fboundp 'egfx--native-font-available-p))
    (let ((candidates (pcase system-type
                        ('darwin '("Menlo" "Helvetica" "PingFang SC"))
                        ('windows-nt '("Consolas" "Segoe UI" "Microsoft YaHei"))
                        (_ '("DejaVu Sans" "Liberation Sans" "Noto Sans" "Monospace")))))
      (should (booleanp (egfx-font-available-p (car candidates)))))))

(ert-deftest egfx-test-remote-backend-and-dispatch-event ()
  "Verify `remote' backend `:on-scene' delta stream and `egfx-dispatch-event'."
  (let ((scene-log nil)
        (clicks nil)
        (resized nil)
        (keys nil))
    (egfx-with-canvas (cv :in 'detached
                          :backend 'remote
                          :width 800 :height 600
                          :on-scene (lambda (kind payload)
                                      (push (list kind payload) scene-log))
                          :on-click (lambda (ev)
                                      (push (list (plist-get ev :id)
                                                  (round (plist-get ev :x))
                                                  (round (plist-get ev :y)))
                                            clicks))
                          :on-resize (lambda (_c w h)
                                       (setq resized (cons w h)))
                          :on-key (lambda (ev)
                                    (push (plist-get ev :key) keys)))
      (should (eq (plist-get (egfx-canvas-info cv) :backend) 'remote))
      (egfx-add cv 'btn :box :at '(20 30) :size '(120 40) :on-click #'ignore)
      (egfx-scene-apply cv '((:bg "#10141c")
                             (:box 101 :x 20 :y 30 :w 120 :h 40 :fill "#2f6fe4")))
      (egfx-set-cursor cv 'hand)
      (egfx-set-ime-cursor-rect cv 40 50 2 18)
      (egfx-grab-focus cv)
      (should (= (plist-get (egfx-scene-stats cv) :items) 1))
      (egfx-dispatch-event cv '(:type resize :width 1024 :height 768))
      (should (equal resized '(1024.0 . 768.0)))
      (should (equal (egfx-canvas-size cv) '(1024.0 . 768.0)))
      (egfx-dispatch-event cv '(:type pointer-down :button left :x 50 :y 45 :clicks 1))
      (egfx-dispatch-event cv '(:type pointer-up :button left :x 50 :y 45 :clicks 1))
      (should (equal clicks '((btn 50 45))))
      (egfx-dispatch-event cv '(:type key-down :key "j"))
      (should (equal keys '("j"))))
    (let ((ordered (nreverse scene-log)))
      (should (assq :scene ordered))
      (should (equal (assq :cursor ordered) '(:cursor hand)))
      (should (equal (assq :ime-rect ordered) '(:ime-rect (40.0 50.0 2.0 18.0))))
      (should (equal (assq :focus ordered) '(:focus t)))))
  ;; Verify public `egfx-measure-text' across proportional, monospace & CJK runs.
  (let ((prop-narrow (egfx-measure-text "iiii" :size 14.0 :font "Helvetica"))
        (prop-wide (egfx-measure-text "WWWW" :size 14.0 :font "Helvetica"))
        (mono-narrow (egfx-measure-text "iiii" :size 14.0 :font "Menlo"))
        (mono-wide (egfx-measure-text "WWWW" :size 14.0 :font "Menlo"))
        (cjk (egfx-measure-text "中文" :size 14.0 :font "PingFang SC")))
    (should (< (plist-get prop-narrow :width) (plist-get prop-wide :width)))
    (should (< (abs (- (plist-get mono-narrow :width)
                       (plist-get mono-wide :width)))
               0.5))
    (should (> (plist-get cjk :width) 20.0))))

(provide 'egfx-tests)
;;; egfx-tests.el ends here
