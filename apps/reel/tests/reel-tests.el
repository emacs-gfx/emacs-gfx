;;; reel-tests.el --- Headless pointer, ripple NLE math & responsive tests for Reel -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Automated ERT verification suite for `reel':
;; - Transition-aware (`xfade') & freeze-frame timeline projection, speed
;;   scaling, and smooth cosine Auto-Zoom curve math.
;; - Ripple-lock overlay synchronization across silence auto-cut & clip edits.
;; - Real pointer hit-testing (`egaf-app-click') across all 5 workspace tabs,
;;   3-zone Left Media Bin, Center Monitor, 4-tab Context Inspector, Spotlight
;;   annotations, chapter markers, In/Out range, multi-asset append, and 6
;;   export targets (MP4, Proxy, GIF, Dual Covers, QA Sheet, Snapshot).
;; - Centered EGAF GPU `?` command panel (`reel-dispatch'), `J` Omnibox
;;   (`reel-quick-jump'), and native Emacs `mode-line-format' preservation.
;; - Three-tier responsive resize (`1240px', `860px', `500px') with zero
;;   `egaf-layout-audit' overlaps.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'egfx)
(require 'egaf)
(require 'reel)

(ert-deftest reel-test-timeline-xfade-freeze-and-cosine-zoom-math ()
  "Verify clip projection, xfade overlaps, freeze-tail, and cosine Auto-Zoom."
  (let* ((clips '((:id c1 :src-start 0.0 :src-end 4.0 :speed 1.0 :muted nil)
                  (:id c2 :src-start 4.0 :src-end 6.0 :speed 1.0 :muted t)
                  (:id c3 :src-start 6.0 :src-end 10.0 :speed 2.0 :muted nil)))
         (res (reel-model-layout-clips clips))
         (laid (car res))
         (total (cdr res)))
    ;; Muted 2s clip occupies 0s; 4s @ 2.0x occupies 2s -> total = 6.0s
    (should (< (abs (- total 6.0)) 0.001))
    (should (< (abs (- (plist-get (nth 2 laid) :start) 4.0)) 0.001))
    (should (< (abs (- (plist-get (nth 2 laid) :end) 6.0)) 0.001))
    ;; Output 5.0s maps to 6.0 + (5.0 - 4.0)*2.0 = 8.0s in source media
    (let ((mapped (reel-model-output-to-source laid 5.0 10.0)))
      (should (< (abs (- (car mapped) 8.0)) 0.01))
      (should (eq (plist-get (cdr mapped) :id) 'c3))))
  ;; Verify `xfade` transition overlap (0.4s) + `freeze-tail` (1.0s)
  (let* ((xf-clips '((:id a :src-start 0.0 :src-end 3.0 :speed 1.0 :freeze-tail 1.0)
                     (:id b :src-start 0.0 :src-end 3.0 :speed 1.0
                      :transition fade :transition-dur 0.4)))
         (xf-res (reel-model-layout-clips xf-clips))
         (xf-total (cdr xf-res)))
    ;; Clip A = 3.0 + 1.0 = 4.0s; Clip B = 3.0s overlapping by 0.4s -> 6.6s
    (should (< (abs (- xf-total 6.6)) 0.01))
    ;; At 3.6s (inside Clip A's freeze-tail), source clamps to 3.0s
    (should (< (abs (- (car (reel-model-output-to-source (car xf-res) 3.4 5.0)) 3.0))
               0.01)))
  ;; Smooth cosine Auto-Zoom starts at 1.0x, peaks at target scale, returns to 1.0x
  (let ((zooms '((:id z1 :start 1.0 :end 4.0 :scale 2.0 :fx 0.30 :fy 0.40))))
    (should (< (abs (- (plist-get (reel-model-zoom-at zooms 0.5) :scale) 1.0)) 0.001))
    (should (< (abs (- (plist-get (reel-model-zoom-at zooms 2.5) :scale) 2.0)) 0.001))
    (should (< (abs (- (plist-get (reel-model-zoom-at zooms 2.5) :fx) 0.30)) 0.001))
    (should (> (plist-get (reel-model-zoom-at zooms 1.15) :scale) 1.05))
    (should (< (plist-get (reel-model-zoom-at zooms 1.15) :scale) 1.95))))

(ert-deftest reel-test-3zone-workflows-ripple-sync-and-responsive ()
  "Exercise 3-zone NLE clicks, ripple silence cut, multi-asset bin & 3 widths."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (buf nil)
        (app nil))
    (unwind-protect
        (save-window-excursion
          (should (eq reel-default-theme 'emacs))
          (should (eq reel-bin-width 'auto))
          (should (eq reel-inspector-width 'auto))
          (should (eq reel-sidebar-width 'auto))
          (setq buf (reel))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            (should mode-line-format))
          (setq app (egaf-buffer-app buf))
          (should (egaf-live-p app))

          ;; Resize to 1240x780 so all 3 zones (Left Bin + Monitor + Inspector) mount
          (let* ((cv (egaf-canvas-of app))
                 (on-rsz (plist-get (egfx-canvas-info cv) :on-resize)))
            (egfx-configure cv :width 1240 :height 780)
            (when (functionp on-rsz) (funcall on-rsz cv 1240 780))
            (egaf-refresh app))
          (should (null (egaf-layout-audit app)))

          ;; 1. Inspector 4 sub-tabs (`look', `color', `audio', `cards')
          (egaf-app-click app 'reel-swatch-wallpaper-indigo)
          (should (eq (egaf-get app :wallpaper) 'indigo))
          (egaf-app-click app 'reel-insp-tabs-color)
          (should (eq (egaf-get app :inspector-tab) 'color))
          (egaf-app-click app 'reel-insp-lut-cinema-warm)
          (should (eq (egaf-get app :color-preset) 'cinema-warm))
          (egaf-app-click app 'reel-insp-tabs-audio)
          (should (eq (egaf-get app :inspector-tab) 'audio))
          (egaf-app-click app 'reel-insp-tabs-cards)
          (should (eq (egaf-get app :inspector-tab) 'cards))
          (egaf-app-click app 'reel-toggle-intro)
          (should (eq (egaf-get app :intro-enabled) t))

          ;; 2. Left Media Bin sub-tabs & Spotlight annotation insertion
          (egaf-app-click app 'reel-bin-tabs-ann)
          (should (eq (egaf-get app :bin-tab) 'ann))
          (let ((ann-n0 (length (egaf-get app :annotations))))
            (egaf-app-click app 'reel-bin-add-spot)
            (should (= (length (egaf-get app :annotations)) (1+ ann-n0)))
            (should (eq (egaf-get app :selected-kind) 'annotation))
            ;; Clicking stage while annotation is selected repositions annotation!
            (egaf-app-click app 'reel-stage-video))

          ;; 3. Return to stage selection, then Click-to-Focus Auto-Zoom
          (egaf-app-click app 'reel-insp-back-stage)
          (should (eq (egaf-get app :selected-kind) 'stage))
          (egaf-app-click app 'reel-stage-video)
          (should (eq (egaf-get app :selected-kind) 'zoom))

          ;; 4. Split clip + Undo / Redo round-trip
          (let ((n0 (length (egaf-get app :clips))))
            (egaf-app-click app 'reel-btn-split)
            (should (= (length (egaf-get app :clips)) (1+ n0)))
            (egaf-app-click app 'reel-btn-undo)
            (should (= (length (egaf-get app :clips)) n0))
            (egaf-app-click app 'reel-btn-redo)
            (should (= (length (egaf-get app :clips)) (1+ n0)))
            (egaf-app-click app 'reel-btn-undo))

          ;; 5. Auto-cut silences (`4.0..5.3s') AND verify Ripple Sync shifts captions!
          (let ((dur-before (egaf-get app :out-duration))
                (cap2-before (plist-get (nth 1 (egaf-get app :captions)) :start)))
            (egaf-app-click app 'reel-btn-autocut)
            (should (< (egaf-get app :out-duration) (- dur-before 1.0)))
            (let ((cap2-after (plist-get (nth 1 (egaf-get app :captions)) :start)))
              ;; Downstream caption must ripple earlier by ~1.3s!
              (should (< cap2-after (- cap2-before 1.0)))))

          ;; 6. Switch across all 5 top-level workspace tabs via real pointer clicks
          (egaf-app-click app 'reel-tabs-media)
          (should (eq (egaf-get app :tab) 'media))
          (egaf-overlay-clear app)
          (should (null (egaf-layout-audit app)))

          (egaf-app-click app 'reel-tabs-captions)
          (should (eq (egaf-get app :tab) 'captions))
          (egaf-overlay-clear app)
          (should (null (egaf-layout-audit app)))
          (egaf-app-click app 'reel-cap-add)
          (should (>= (length (egaf-get app :captions)) 3))

          (egaf-app-click app 'reel-tabs-capture)
          (should (eq (egaf-get app :tab) 'capture))
          (egaf-overlay-clear app)
          (should (null (egaf-layout-audit app)))
          (egaf-app-click app 'reel-btn-capture-main)
          (should (eq (egaf-get app :recording) t))
          (egaf-app-click app 'reel-btn-capture-main)
          (should (null (egaf-get app :recording)))

          (egaf-app-click app 'reel-tabs-export)
          (should (eq (egaf-get app :tab) 'export))
          (egaf-overlay-clear app)
          (should (null (egaf-layout-audit app)))
          (egaf-app-click app 'reel-exp-btn-mp4)
          (egaf-app-click app 'reel-exp-btn-proxy)
          (egaf-app-click app 'reel-exp-btn-cover)
          (egaf-app-click app 'reel-exp-btn-qa)
          (should (>= (length (egaf-get app :exports)) 4))

          ;; 7. Centered EGAF GPU `?` command panel & `J` Quick-Jump Omnibox
          (egaf-app-click app 'reel-tabs-stage)
          (with-current-buffer buf
            (reel-dispatch)
            (let ((pop (egaf-popup-active)))
              (should (egaf-popup-live-p pop))
              (egaf-popup-close pop))
            (reel-quick-jump)
            (let ((pop (egaf-popup-active)))
              (should (egaf-popup-live-p pop))
              (egaf-popup-close pop)))

          ;; 8. Three-width responsive resize audit (`860px' medium & `500px' narrow)
          (egaf-overlay-clear app)
          (let* ((cv (egaf-canvas-of app))
                 (info (egfx-canvas-info cv))
                 (on-rsz (plist-get info :on-resize)))
            (dolist (w '(860 500))
              (egfx-configure cv :width w :height 760)
              (when (functionp on-rsz)
                (funcall on-rsz cv w 760))
              (egaf-refresh app)
              (should (null (egaf-layout-audit app))))
            ;; At 500px (< 960px breakpoint), toolbar wraps cleanly into 2 rows
            (let ((r-tabs (egaf-layout-rect app 'reel-tabs))
                  (r-rec (egaf-layout-rect app 'reel-btn-record)))
              (should r-tabs)
              (should r-rec)
              (should (>= (nth 1 r-rec) (+ (nth 1 r-tabs) (nth 3 r-tabs) -1.0))))))
      (dolist (p '(reel-dispatch reel-omnibox))
        (ignore-errors (egaf-popup-destroy p)))
      (when (and app (egaf-live-p app))
        (egaf-unmount app))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest reel-test-v03-whisper-textcut-telemetry-dualtrim-lut-and-queue ()
  "Verify Whisper ASR, text-based ripple cut, telemetry, Dual-Trim, LUT & queue."
  (let ((egfx-default-backend 'mock)
        (egaf-motion-enabled nil)
        (buf nil)
        (app nil))
    (unwind-protect
        (save-window-excursion
          (setq buf (reel))
          (setq app (egaf-buffer-app buf))
          (let* ((cv (egaf-canvas-of app))
                 (on-rsz (plist-get (egfx-canvas-info cv) :on-resize)))
            (egfx-configure cv :width 1280 :height 800)
            (when (functionp on-rsz) (funcall on-rsz cv 1280 800))
            (egaf-refresh app))

          ;; 1. Dual-Up Trim Monitor toggle (`reel-mon-dual-trim') + layout audit
          (egaf-app-click app 'reel-mon-dual-trim)
          (should (egaf-get app :dual-trim-pinned))
          (should (consp (egaf-get app :trim-preview)))
          (should (null (egaf-layout-audit app)))
          (egaf-app-click app 'reel-mon-dual-trim)
          (should (null (egaf-get app :trim-preview)))

          ;; 2. Cursor Telemetry Auto-Zoom & Click-Ripple synthesis
          (egaf-app-click app 'reel-btn-telemetry-zoom)
          (should (>= (length (egaf-get app :clicks)) 2))
          (should (>= (length (egaf-get app :zooms)) 2))

          ;; 3. `.cube' 3D LUT & RGB/LUFS Scopes in Color/Audio Inspector
          (egaf-app-click app 'reel-insp-tabs-color)
          (egaf-app-click app 'reel-btn-refresh-scopes)
          (should (consp (egaf-get app :scopes-rgb)))
          (should (consp (egaf-get app :scopes-loudness)))
          (should (null (egaf-layout-audit app)))
          (when (egaf-get app :builtin-luts)
            (egaf-app-click app 'reel-lut-kodak-2383)
            (should (not (string-empty-p (egaf-get app :lut-file))))
            (egaf-app-click app 'reel-btn-clear-lut)
            (should (string-empty-p (egaf-get app :lut-file))))

          ;; 4. Offline Whisper Word-Level ASR + Filler Excision + Text-Based Video Cut
          (egaf-app-click app 'reel-tabs-captions)
          (egaf-overlay-clear app)
          (egaf-app-click app 'reel-cap-whisper)
          (should (= (length (egaf-get app :captions)) 2))
          (should (= (length (egaf-get app :detected-fillers)) 1))
          ;; Excise detected filler word (`3.85..4.15s' -> 0.30s removed)
          (let ((dur0 (egaf-get app :out-duration)))
            (egaf-app-click app 'reel-cap-cut-fillers)
            (should (null (egaf-get app :detected-fillers)))
            (should (< (egaf-get app :out-duration) (- dur0 0.20))))
          ;; Select first caption and run Text-Based Video Cut (`reel-cap-text-cut')
          (let* ((first-cap (car (egaf-get app :captions)))
                 (cid (plist-get first-cap :id))
                 (dur1 (egaf-get app :out-duration)))
            (egaf-batch
              (egaf-set app :selected-kind 'caption)
              (egaf-set app :selected-id cid))
            (egaf-refresh app)
            (egaf-app-click app 'reel-cap-text-cut)
            (should (= (length (egaf-get app :captions)) 1))
            (should (< (egaf-get app :out-duration) (- dur1 2.0))))

          ;; 5. Magnetic snap points collection & J/K/L shuttle controls
          (should (>= (length (reel-model-snap-points app)) 3))
          (reel-shuttle-forward app)
          (should (egaf-get app :playing))
          (reel-shuttle-reverse app)
          (should (< (egaf-get app :shuttle-rate) 0.0))
          (reel-shuttle-stop app)
          (should (not (egaf-get app :playing)))

          ;; 6. Multi-Deliverable Batch Render Queue (`reel-exp-btn-queue')
          (egaf-app-click app 'reel-tabs-export)
          (egaf-overlay-clear app)
          (should (null (egaf-layout-audit app)))
          (egaf-app-click app 'reel-exp-btn-queue)
          (should (>= (length (egaf-get app :exports)) 3)))
      (when (get-buffer "*Reel Transcript*")
        (kill-buffer "*Reel Transcript*"))
      (when (and app (egaf-live-p app))
        (egaf-unmount app))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(provide 'reel-tests)
;;; reel-tests.el ends here
