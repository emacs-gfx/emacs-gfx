;;; egfx-hero-showcase.el --- Real interactive GPU pipeline showcase for egfx -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Runnable pure-Elisp demonstration of `egfx-canvas': renders an interactive
;; GPU architecture graph (draggable nodes with auto-routing Bezier arrows,
;; hover/focus styles, pan & zoom) paired with a live 60 FPS GPU bar spectrum
;; and Bezier sparkline panel.  Run `M-x egfx-hero-showcase'.

;;; Code:

(require 'cl-lib)
(require 'egfx)

(defun egfx-hero-showcase (&optional static)
  "Open the live interactive `egfx' GPU showcase in a side window.
When STATIC is non-nil, render the initial frame without `egfx-on-frame'."
  (interactive)
  (let* ((buf (get-buffer-create "*egfx-showcase*"))
         (win (display-buffer-in-direction
               buf '((direction . right) (window-width . 0.62))))
         (gpu (pcase system-type
                ('darwin "Metal") ('windows-nt "D3D11") (_ "Vulkan")))
         (cv (egfx-canvas :in win :background "#0f172a"
                          :pan t :zoom t)))
    (with-current-buffer buf
      (setq-local cursor-type nil mode-line-format
                  (format "  *egfx-showcase*   [egfx: %s · ABI v3]" gpu))
      (local-set-key (kbd "TAB") (lambda () (interactive) (egfx-focus-next cv)))
      (local-set-key (kbd "q") (lambda () (interactive)
                                 (egfx-close cv) (kill-buffer buf))))
    (egfx-batch cv
      (egfx-hero--add-backdrop cv gpu)
      (egfx-hero--add-pipeline cv)
      (egfx-hero--add-telemetry cv))
    (egfx-focus cv 'scene)
    (unless static (egfx-hero--animate-spectrum cv))
    cv))

(defun egfx-hero--add-pipeline (cv)
  "Add draggable architecture nodes and Bezier connectors on CV."
  (egfx-add cv 'elisp :box :at '(48 214) :size '(190 92) :radius 14
            :fill "#1e293b" :stroke "#38bdf8" :line-width 2.2
            :text "Pure Elisp API" :text-size 15.5 :text-color "#f1f5f9"
            :subtext "egfx-canvas · batch" :subtext-size 11.5
            :subtext-color "#7dd3fc" :draggable t :z 10
            :hover-style '(:fill "#26364f" :stroke "#7dd3fc")
            :focus-style '(:stroke "#f59e0b" :line-width 2.6))
  (egfx-add cv 'scene :box :at '(332 208) :size '(200 104) :radius 14
            :fill "#233148" :stroke "#38bdf8" :line-width 2.2
            :text "Retained Scene" :text-size 15.5 :text-color "#f8fafc"
            :subtext "SDF · Atlas · O(1)" :subtext-size 11.5
            :subtext-color "#94a3b8" :text-offset '(0 . 10)
            :draggable t :z 10
            :hover-style '(:fill "#2b3b55")
            :focus-style '(:stroke "#f59e0b" :line-width 2.6))
  (egfx-add cv 'scene-badge :box :at '(390 221) :size '(84 20) :radius 10
            :fill "#451a03" :stroke "#f59e0b" :line-width 1.0 :z 12
            :text "FOCUSED" :text-size 9.5 :text-color "#fcd34d")
  (dolist (spec '((metal  122 "#34d399" "#ecfdf5" "#6ee7b7"
                          "macOS Metal"   "CAMetalLayer · CoreText")
                  (d3d11  234 "#38bdf8" "#f0f9ff" "#7dd3fc"
                          "Windows D3D11" "DXGI Flip · DirectWrite")
                  (vulkan 346 "#f59e0b" "#fffbeb" "#fcd34d"
                          "Linux Vulkan"  "WSI · Wayland / X11")))
    (cl-destructuring-bind (id y stroke fg subfg title sub) spec
      (egfx-add cv id :box :at (list 622 y) :size '(198 76) :radius 12
                :fill "#1e293b" :stroke stroke :line-width 1.8
                :text title :text-size 14.5 :text-color fg
                :subtext sub :subtext-size 11.0 :subtext-color subfg
                :draggable t :z 10
                :hover-style '(:fill "#26364f")
                :focus-style '(:stroke "#f8fafc" :line-width 2.4))))
  (egfx-connect cv 'e-core   'elisp 'scene  :curve t :arrow t
                :stroke "#38bdf8" :highlight-stroke "#38bdf8" :line-width 2.4 :z 4)
  (egfx-connect cv 'e-metal  'scene 'metal  :curve t :arrow t
                :stroke "#34d399" :highlight-stroke "#34d399" :line-width 2.2 :z 4)
  (egfx-connect cv 'e-d3d11  'scene 'd3d11  :curve t :arrow t
                :stroke "#38bdf8" :highlight-stroke "#38bdf8" :line-width 2.2 :z 4)
  (egfx-connect cv 'e-vulkan 'scene 'vulkan :curve t :arrow t
                :stroke "#f59e0b" :highlight-stroke "#f59e0b" :line-width 2.2 :z 4))

(defun egfx-hero--add-backdrop (cv gpu)
  "Draw 32px blueprint grid, radial ambient glow, and status pills on CV for GPU."
  (dotimes (i 32)
    (let ((x (* i 32.0)))
      (egfx-add cv (intern (format "gx-%d" i)) :line
                :from (list x 0) :to (list x 860)
                :stroke "#1e293b" :line-width 1.0 :opacity 0.55 :z -10)))
  (dotimes (j 28)
    (let ((y (* j 32.0)))
      (egfx-add cv (intern (format "gy-%d" j)) :line
                :from (list 0 y) :to (list 980 y)
                :stroke "#1e293b" :line-width 1.0 :opacity 0.55 :z -10)))
  (egfx-add cv 'glow :circle :at '(440 340) :r 340
            :fill "#38bdf822"
            :gradient '(:radial (440 340 340) :to "#0f172a00")
            :z -5)
  (egfx-add cv 'pill-gpu :box :at '(48 34) :size '(256 32) :radius 16
            :fill "#1e293b" :stroke "#334155" :line-width 1.0 :z 5
            :text (format "native-gpu · %s · 0.0%% idle" gpu)
            :text-size 11.5 :text-color "#cbd5e1" :text-offset '(8 . 0))
  (egfx-add cv 'pill-dot :circle :at '(66 50) :r 4.5 :fill "#22c55e" :z 6)
  (egfx-add cv 'pill-zoom :box :at '(700 34) :size '(120 32) :radius 16
            :fill "#1e293b" :stroke "#334155" :line-width 1.0 :z 5
            :text "zoom 100%" :text-size 11.5 :text-color "#7dd3fc"))

(defun egfx-hero--add-telemetry (cv)
  "Add live 60 FPS GPU bar spectrum and cubic Bezier sparkline panel on CV."
  (egfx-add cv 'panel :box :at '(48 504) :size '(772 178) :radius 14
            :fill "#141e33" :stroke "#293852" :line-width 1.4 :z 5)
  (egfx-add cv 'panel-title :text :at '(72 526)
            :text "egfx-on-frame · 60 FPS SDF Vector + Native Text Metrics"
            :size 11.5 :color "#94a3b8" :z 6)
  (egfx-add cv 'panel-budget :text :at '(796 526) :align 'right
            :text "16.6 ms budget · 0.4 ms GPU"
            :size 11.5 :color "#34d399" :z 6)
  (let ((heights [34 56 72 90 78 60 44 68 86 96 76 52 38 64 84 70 48]))
    (dotimes (i (length heights))
      (let* ((h (float (aref heights i)))
             (col (cond ((>= h 92) "#34d399")
                        ((>= h 82) "#22d3ee")
                        (t "#38bdf8"))))
        (egfx-add cv (intern (format "bar-%d" i)) :box
                  :at (list (+ 76.0 (* i 24.5)) (- 662.0 h))
                  :size (list 14.5 h) :radius 4 :fill col :opacity 0.90 :z 7))))
  (egfx-add cv 'spark-1 :curve
            :p0 '(514 648) :p1 '(552 640) :p2 '(574 576) :p3 '(618 594)
            :stroke "#38bdf8" :line-width 2.8 :z 7)
  (egfx-add cv 'spark-2 :curve
            :p0 '(618 594) :p1 '(662 612) :p2 '(688 562) :p3 '(730 578)
            :stroke "#38bdf8" :line-width 2.8 :z 7)
  (egfx-add cv 'spark-3 :curve
            :p0 '(730 578) :p1 '(758 588) :p2 '(774 570) :p3 '(796 566)
            :stroke "#34d399" :line-width 2.8 :z 7)
  (egfx-add cv 'spark-pt1 :circle :at '(730 578) :r 5.0
            :fill "#0f172a" :stroke "#38bdf8" :line-width 2.4 :z 8)
  (egfx-add cv 'spark-pt2 :circle :at '(796 566) :r 5.0
            :fill "#34d399" :z 8))

(defun egfx-hero--animate-spectrum (cv)
  "Drive gentle 60 FPS spectrum animation on CV via `egfx-on-frame'."
  (let ((base [34 56 72 90 78 60 44 68 86 96 76 52 38 64 84 70 48]))
    (egfx-on-frame cv
      (lambda (elapsed _dt)
        (egfx-batch cv
          (dotimes (i (length base))
            (let* ((wave (* 12.0 (sin (+ (* elapsed 2.4) (* i 0.45)))))
                   (h (max 18.0 (min 98.0 (+ (aref base i) wave)))))
              (egfx-update cv (intern (format "bar-%d" i))
                           :y (- 662.0 h) :h h))))))))

(provide 'egfx-hero-showcase)
;;; egfx-hero-showcase.el ends here
