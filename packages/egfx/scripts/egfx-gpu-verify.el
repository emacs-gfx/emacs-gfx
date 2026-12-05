;;; egfx-gpu-verify.el --- Live GPU pixel regression verifier for egfx -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Live hardware GPU pixel regression verifier exercising `egfx' exclusively
;; through its public pure-Elisp API.  Validates cross-kind Z-order, mixed
;; CJK and color emoji rendering, linear gradients, concave ear-clipped
;; polygons, donut arcs, live connectors, O(1) camera group updates,
;; animations, TIFF/RGBA8 snapshots, direct pixel presentation, and rapid
;; canvas lifecycle stress cycles.

;;; Code:

(require 'cl-lib)
(require 'egfx)

(defvar egfx-gpu-verify--preview-state nil
  "Active preview state `(CANVAS BUFFER WINDOW-CONFIG)' for window captures.")

(defun egfx-gpu-verify--rgba-at (rgba w h x y)
  "Return `(R G B A)' bytes from RGBA buffer of size W x H at (X, Y)."
  (when (and (stringp rgba)
             (>= x 0) (< x w)
             (>= y 0) (< y h))
    (let ((off (* (+ (* y w) x) 4)))
      (when (<= (+ off 4) (length rgba))
        (list (aref rgba off)
              (aref rgba (+ off 1))
              (aref rgba (+ off 2))
              (aref rgba (+ off 3)))))))

(defun egfx-gpu-verify--rgb-match-p (rgba er eg eb tol)
  "Return non-nil when RGBA matches (ER EG EB) within TOL per channel."
  (and (consp rgba)
       (<= (abs (- (nth 0 rgba) er)) tol)
       (<= (abs (- (nth 1 rgba) eg)) tol)
       (<= (abs (- (nth 2 rgba) eb)) tol)))

(defun egfx-gpu-verify--solid-rgba (w h r g b a)
  "Return a W x H unibyte RGBA8 pixel string filled with (R G B A)."
  (let* ((n (* w h))
         (buf (make-string (* n 4) 0)))
    (dotimes (i n)
      (let ((o (* i 4)))
        (aset buf o r)
        (aset buf (+ o 1) g)
        (aset buf (+ o 2) b)
        (aset buf (+ o 3) a)))
    buf))

(defun egfx-gpu-verify--write-ppm (path rgba w h)
  "Write unibyte RGBA8 string RGBA of size W x H to PATH as binary P6 PPM."
  (let* ((header (format "P6\n%d %d\n255\n" w h))
         (hlen (length header))
         (npx (* w h))
         (out (make-string (+ hlen (* npx 3)) 0)))
    (dotimes (i hlen)
      (aset out i (aref header i)))
    (let ((src 0)
          (dst hlen))
      (dotimes (_ npx)
        (aset out dst (aref rgba src))
        (aset out (+ dst 1) (aref rgba (+ src 1)))
        (aset out (+ dst 2) (aref rgba (+ src 2)))
        (setq src (+ src 4)
              dst (+ dst 3))))
    (let ((coding-system-for-write 'no-conversion)
          (write-region-inhibit-fsync t))
      (write-region out nil path nil 'silent))))

(defun egfx-gpu-verify--wait-settle (seconds)
  "Wait SECONDS while letting Emacs redisplay and timers run."
  (let ((deadline (+ (float-time) seconds)))
    (sit-for seconds)
    (while (< (float-time) deadline)
      (let ((rem (- deadline (float-time))))
        (when (> rem 0.005)
          (sleep-for (min rem 0.05))))
      (redisplay t))))

(defun egfx-gpu-verify--populate-scene (cv)
  "Populate live canvas CV with the retained GPU regression scene."
  (egfx-batch cv
    ;; Cross-kind Z-order: red text (z=1) covered by blue box (z=5) + white text (z=10).
    (egfx-add cv 'z-under :text "UNDERNEATH"
              :at '(32 30) :size 24 :weight 'bold :color "#ff0000" :z 1)
    (egfx-add cv 'z-cover :box
              :at '(16 16) :size '(280 58) :radius 10 :fill "#1d4ed8" :z 5)
    (egfx-add cv 'z-top :text "Z-Order Covered OK"
              :at '(32 34) :size 16 :weight 'bold :color "#ffffff" :z 10)
    ;; Linear gradient card.
    (egfx-add cv 'grad-card :box
              :at '(316 16) :size '(260 58) :radius 10 :fill "#2563eb"
              :gradient '(:linear (316 16 576 16) :to "#0d9488") :z 2)
    (egfx-add cv 'grad-lbl :text "Linear Gradient Card"
              :at '(332 35) :size 15 :weight 'bold :color "#f8fafc" :z 3)
    ;; Light card with mixed Latin, CJK, and color emoji.
    (egfx-add cv 'light-card :box
              :at '(16 88) :size '(280 62) :radius 10
              :fill "#f8fafc" :stroke "#cbd5e1" :line-width 1.5 :z 2)
    (egfx-add cv 'light-text :text "Hello 中文测试 🚀🎉🔥"
              :at '(28 106) :size 18 :color "#111827" :z 3)
    ;; Dark card with mixed Latin, CJK, and color emoji.
    (egfx-add cv 'dark-card :box
              :at '(316 88) :size '(260 62) :radius 10
              :fill "#0f172a" :stroke "#334155" :line-width 1.5 :z 2)
    (egfx-add cv 'dark-text :text "Dark 夜间模式 🚀🎨✨"
              :at '(328 106) :size 18 :color "#f8fafc" :z 3)
    ;; Concave L-polygon (verifies ear clipping leaves the notch unfilled).
    (egfx-add cv 'concave-l :polygon
              :points '((24 170) (68 170) (68 246) (144 246) (144 290) (24 290))
              :fill "#10b981" :stroke "#047857" :line-width 2.0 :z 2)
    ;; Donut arc from 45 to 315 degrees with open center hole.
    (egfx-add cv 'donut-arc :arc
              :at '(230 230) :radius 52 :inner-radius 28
              :start 45 :end 315 :fill "#f59e0b" :z 2)
    ;; Two nodes joined by a live-routing connector.
    (egfx-add cv 'node-a :box
              :at '(320 200) :size '(100 44) :radius 8
              :fill "#0f766e" :text "Node A" :text-color "#f8fafc" :z 3)
    (egfx-add cv 'node-b :box
              :at '(476 200) :size '(100 44) :radius 8
              :fill "#1e40af" :text "Node B" :text-color "#f8fafc" :z 3)
    (egfx-connect cv 'edge-ab 'node-a 'node-b
                  :stroke "#475569" :line-width 2.5 :z 2)))

(defun egfx-gpu-verify-preview-open (&optional frame)
  "Mount the regression scene on FRAME for external window capture."
  (egfx-gpu-verify-preview-close)
  (let* ((fr (or frame (selected-frame)))
         (wconf (current-window-configuration fr))
         (buf (generate-new-buffer " *egfx-gpu-verify-preview*"))
         (cv nil))
    (with-selected-frame fr
      (let ((win (frame-selected-window fr)))
        (delete-other-windows win)
        (set-window-buffer win buf)
        (redisplay t)
        (setq cv (egfx-canvas :in win
                              :background "#f1f5f9"
                              :margins '(12 12 12 12)))
        (egfx-gpu-verify--populate-scene cv)
        (egfx-refresh cv)
        (egfx-gpu-verify--wait-settle 0.3)))
    (setq egfx-gpu-verify--preview-state (list cv buf wconf))
    t))

(defun egfx-gpu-verify-preview-close ()
  "Close any active preview canvas and restore previous window state."
  (when egfx-gpu-verify--preview-state
    (let ((cv (nth 0 egfx-gpu-verify--preview-state))
          (buf (nth 1 egfx-gpu-verify--preview-state))
          (wconf (nth 2 egfx-gpu-verify--preview-state)))
      (setq egfx-gpu-verify--preview-state nil)
      (when (and cv (egfx-live-p cv))
        (egfx-close cv))
      (when (window-configuration-p wconf)
        (set-window-configuration wconf))
      (when (buffer-live-p buf)
        (kill-buffer buf))))
  t)

(defun egfx-gpu-verify-run (&optional frame stress-cycles snapshot-ppm)
  "Run live GPU pixel regression checks on FRAME.
STRESS-CYCLES controls rapid canvas lifecycle repetitions (default 5).
When SNAPSHOT-PPM is a path string, export the main RGB24 PPM snapshot there.
Return plist `(:ok BOOL :gpu-api API :failed LIST :metrics PLIST)'."
  (let* ((fr (or frame (selected-frame)))
         (cycles (if (and (integerp stress-cycles) (>= stress-cycles 0))
                     stress-cycles
                   5))
         (caps (egfx-capabilities fr))
         (gpu-ok (plist-get caps :gpu))
         (gpu-api (plist-get caps :gpu-api))
         (failed nil)
         (metrics (list :module-path (plist-get caps :native-module-path)
                        :scale-factor (plist-get caps :scale-factor)))
         (wconf nil)
         (buf nil)
         (cv nil))
    (cl-flet ((record-fail (msg)
                (push msg failed))
              (record-metric (key val)
                (setq metrics (plist-put metrics key val))))
      (unless gpu-ok
        (record-fail (format "gpu-unavailable: %S"
                             (or (plist-get caps :native-module-error)
                                 (plist-get caps :backends)))))
      (unless (memq gpu-api '(metal vulkan d3d11))
        (record-fail (format "unexpected-gpu-api: %S" gpu-api)))
      (when (and gpu-ok (memq gpu-api '(metal vulkan d3d11)))
        (unwind-protect
            (with-selected-frame fr
              (setq wconf (current-window-configuration fr))
              (setq buf (generate-new-buffer " *egfx-gpu-verify*"))
              (let ((win (frame-selected-window fr)))
                (delete-other-windows win)
                (set-window-buffer win buf)
                (redisplay t)
                (setq cv (egfx-canvas :in win
                                      :background "#f1f5f9"
                                      :margins '(12 12 12 12)))
                (let ((backend (plist-get (egfx-canvas-info cv) :backend)))
                  (record-metric :backend backend)
                  (unless (eq backend 'native-gpu)
                    (record-fail (format "canvas-backend-not-gpu: %S" backend))))
                (egfx-gpu-verify--populate-scene cv)
                (egfx-refresh cv)
                (egfx-gpu-verify--wait-settle 0.3)
                ;; Ensure canvas geometry settled before logical-size snapshot.
                (let* ((sz (or (egfx-canvas-size cv)
                               (progn
                                 (redisplay t)
                                 (egfx-refresh cv)
                                 (egfx-canvas-size cv))))
                       (w (if sz (max 1 (round (car sz))) 0))
                       (h (if sz (max 1 (round (cdr sz))) 0)))
                  (record-metric :canvas-size (list w h))
                  (if (or (< w 590) (< h 310))
                      (record-fail (format "canvas-too-small: %dx%d" w h))
                    (let ((rgba (egfx-snapshot cv :width w :height h :format 'rgba8))
                          (tiff (egfx-snapshot cv :width w :height h :format 'tiff)))
                      ;; Snapshot size and TIFF validation.
                      (let ((tiff-len (if (stringp tiff) (length tiff) 0)))
                        (record-metric :tiff-bytes tiff-len)
                        (unless (and (stringp tiff) (> tiff-len 100))
                          (record-fail (format "tiff-snapshot-invalid: bytes=%d" tiff-len))))
                      (if (not (and (stringp rgba) (= (length rgba) (* w h 4))))
                          (record-fail (format "rgba-snapshot-invalid: len=%S expected=%d"
                                               (and (stringp rgba) (length rgba))
                                               (* w h 4)))
                        ;; Optional PPM export for Linux PNG generation.
                        (when (and (stringp snapshot-ppm) (> (length snapshot-ppm) 0))
                          (egfx-gpu-verify--write-ppm snapshot-ppm rgba w h))
                        ;; 1. Cross-kind Z-order inside blue covering box [26..286, 26..64].
                        (let ((red-bleed 0)
                              (blue-cover 0)
                              (z-top-white 0))
                          (cl-loop for y from 26 below 64 do
                                   (cl-loop for x from 26 below 286 do
                                            (let* ((px (egfx-gpu-verify--rgba-at rgba w h x y))
                                                   (r (nth 0 px))
                                                   (g (nth 1 px))
                                                   (b (nth 2 px)))
                                              (when (and (> r 150) (> (- r b) 40))
                                                (setq red-bleed (1+ red-bleed)))
                                              (when (and (< r 60) (< g 110) (> b 180))
                                                (setq blue-cover (1+ blue-cover)))
                                              (when (and (> r 180) (> g 180) (> b 180))
                                                (setq z-top-white (1+ z-top-white))))))
                          (record-metric :red-bleed red-bleed)
                          (record-metric :blue-cover blue-cover)
                          (record-metric :z-top-white z-top-white)
                          (unless (= red-bleed 0)
                            (record-fail (format "z-order-red-bleed=%d" red-bleed)))
                          (unless (> blue-cover 1000)
                            (record-fail (format "z-order-blue-cover=%d" blue-cover)))
                          (unless (> z-top-white 50)
                            (record-fail (format "z-order-top-text-missing=%d" z-top-white))))
                        ;; 2. Light card mixed Latin/CJK + color emoji [22..290, 94..144].
                        (let ((light-dark-ink 0)
                              (light-emoji-vivid 0))
                          (cl-loop for y from 94 below 144 do
                                   (cl-loop for x from 22 below 290 do
                                            (let* ((px (egfx-gpu-verify--rgba-at rgba w h x y))
                                                   (r (nth 0 px))
                                                   (g (nth 1 px))
                                                   (b (nth 2 px))
                                                   (spread (- (max r g b) (min r g b))))
                                              (when (and (< r 120) (< g 120) (< b 130))
                                                (setq light-dark-ink (1+ light-dark-ink)))
                                              (when (> spread 45)
                                                (setq light-emoji-vivid (1+ light-emoji-vivid))))))
                          (record-metric :light-dark-ink light-dark-ink)
                          (record-metric :light-emoji-vivid light-emoji-vivid)
                          (unless (> light-dark-ink 200)
                            (record-fail (format "light-dark-ink=%d" light-dark-ink)))
                          (when (and (eq gpu-api 'metal) (<= light-emoji-vivid 100))
                            (record-fail (format "light-emoji-vivid=%d" light-emoji-vivid))))
                        ;; 3. Dark card mixed Latin/CJK + color emoji [322..570, 94..144].
                        (let ((dark-white-ink 0)
                              (dark-emoji-vivid 0))
                          (cl-loop for y from 94 below 144 do
                                   (cl-loop for x from 322 below 570 do
                                            (let* ((px (egfx-gpu-verify--rgba-at rgba w h x y))
                                                   (r (nth 0 px))
                                                   (g (nth 1 px))
                                                   (b (nth 2 px))
                                                   (spread (- (max r g b) (min r g b))))
                                              (when (and (> r 170) (> g 170) (> b 170))
                                                (setq dark-white-ink (1+ dark-white-ink)))
                                              (when (and (> spread 45) (> (max r g b) 80))
                                                (setq dark-emoji-vivid (1+ dark-emoji-vivid))))))
                          (record-metric :dark-white-ink dark-white-ink)
                          (record-metric :dark-emoji-vivid dark-emoji-vivid)
                          (unless (> dark-white-ink 200)
                            (record-fail (format "dark-white-ink=%d" dark-white-ink))))
                        ;; 4. Concave L-polygon: arm (#10b981) and unfilled notch (#f1f5f9).
                        (let ((arm (egfx-gpu-verify--rgba-at rgba w h 46 208))
                              (notch (egfx-gpu-verify--rgba-at rgba w h 106 208)))
                          (record-metric :poly-arm arm)
                          (record-metric :poly-notch notch)
                          (unless (egfx-gpu-verify--rgb-match-p arm 16 185 129 4)
                            (record-fail (format "concave-poly-arm-mismatch=%S" arm)))
                          (unless (egfx-gpu-verify--rgb-match-p notch 241 245 249 4)
                            (record-fail (format "concave-poly-notch-mismatch=%S" notch))))
                        ;; 5. Donut arc: ring (#f59e0b) and center hole (#f1f5f9).
                        (let ((ring (egfx-gpu-verify--rgba-at rgba w h 190 230))
                              (hole (egfx-gpu-verify--rgba-at rgba w h 230 230)))
                          (record-metric :donut-ring ring)
                          (record-metric :donut-hole hole)
                          (unless (egfx-gpu-verify--rgb-match-p ring 245 158 11 4)
                            (record-fail (format "donut-ring-mismatch=%S" ring)))
                          (unless (egfx-gpu-verify--rgb-match-p hole 241 245 249 4)
                            (record-fail (format "donut-hole-mismatch=%S" hole))))))))
                ;; 6. O(1) camera group update check.
                (let ((st-before (egfx-scene-stats cv)))
                  (egfx-camera cv :x 10 :y 5 :zoom 1.1)
                  (let* ((st-after (egfx-scene-stats cv))
                         (g0 (plist-get st-before :gen))
                         (g1 (plist-get st-after :gen))
                         (i0 (plist-get st-before :items))
                         (i1 (plist-get st-after :items)))
                    (record-metric :camera-gen (list g0 g1))
                    (record-metric :camera-items (list i0 i1))
                    (unless (and (integerp g0) (integerp g1) (= g1 (1+ g0)))
                      (record-fail (format "camera-gen-delta: %S->%S" g0 g1)))
                    (unless (and (integerp i0) (> i0 0) (= i0 i1))
                      (record-fail (format "camera-items-changed: %S->%S" i0 i1)))))
                ;; 7. Animation tween completion and idle shutdown check.
                (let ((anim-done nil)
                      (t0 (float-time)))
                  (egfx-animate cv 'node-a :at '(340 302) :fill "#065f46"
                                :duration 0.15
                                :on-done (lambda (_c id) (setq anim-done id)))
                  (sit-for 0.25)
                  (while (and (or (not anim-done)
                                  (plist-get (egfx-canvas-info cv) :animating))
                              (< (- (float-time) t0) 0.75))
                    (sleep-for 0.03)
                    (redisplay t))
                  (let ((still-anim (plist-get (egfx-canvas-info cv) :animating)))
                    (record-metric :anim-done anim-done)
                    (record-metric :anim-still-running still-anim)
                    (unless (eq anim-done 'node-a)
                      (record-fail (format "anim-callback-not-fired: %S" anim-done)))
                    (when still-anim
                      (record-fail "anim-still-running"))))
                ;; Close primary canvas before mounting pixel and stress canvases.
                (egfx-close cv)
                (setq cv nil)
                ;; 8. Direct pixel provider check via separate egfx-with-canvas.
                (egfx-with-canvas (px-cv :in win
                                         :background "#000000"
                                         :margins '(12 12 12 12))
                  (egfx-refresh px-cv)
                  (let ((solid (egfx-gpu-verify--solid-rgba 64 64 220 40 180 255)))
                    (egfx-present-pixels px-cv solid 64 64 :format 'rgba8)
                    (egfx-refresh px-cv)
                    (egfx-gpu-verify--wait-settle 0.05)
                    (let* ((px-snap (egfx-snapshot px-cv :width 64 :height 64 :format 'rgba8))
                           (center (egfx-gpu-verify--rgba-at px-snap 64 64 32 32)))
                      (record-metric :pixel-center center)
                      (unless (egfx-gpu-verify--rgb-match-p center 220 40 180 3)
                        (record-fail (format "pixel-provider-mismatch=%S" center))))))
                ;; 9. Rapid create/draw/destroy stress test.
                (let ((stress-ok 0))
                  (condition-case err
                      (dotimes (i cycles)
                        (egfx-with-canvas (scv :in win
                                               :background "#0f172a"
                                               :margins '(12 12 12 12))
                          (egfx-batch scv
                            (egfx-add scv 'sbox :box
                                      :at '(12 12) :size '(180 56) :radius 8
                                      :fill "#1d4ed8")
                            (egfx-add scv 'slbl :text (format "Stress %d" (1+ i))
                                      :at '(24 28) :size 16 :color "#ffffff"))
                          (egfx-refresh scv)
                          (sleep-for 0.02))
                        (setq stress-ok (1+ stress-ok)))
                    (error
                     (record-fail (format "stress-cycle-%d-error: %s"
                                          (1+ stress-ok)
                                          (error-message-string err)))))
                  (record-metric :stress-cycles-ok stress-ok)
                  (unless (= stress-ok cycles)
                    (record-fail (format "stress-incomplete: %d/%d" stress-ok cycles))))))
          (when (and cv (egfx-live-p cv))
            (egfx-close cv))
          (when (window-configuration-p wconf)
            (set-window-configuration wconf))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))
    (list :ok (null failed)
          :gpu-api gpu-api
          :failed (nreverse failed)
          :metrics metrics)))

(provide 'egfx-gpu-verify)
;;; egfx-gpu-verify.el ends here
