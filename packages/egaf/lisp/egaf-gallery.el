;;; egaf-gallery.el --- EGAF Studio: 5 diverse Web-class UI worlds & primitives lab -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Interactive showcase (`M-x egaf-gallery') proving EGAF's universal L0-L4
;; declarative architecture across five radically distinct visual & structural
;; paradigms built 100% with public user-land DSL primitives:
;;   1. `aurora'     — Spatial Glass, Radial Glows, Gradients & Vector Telemetry
;;   2. `chronicle'  — NYT / Stripe Press Editorial Broadsheet (Cardless, Rich Text)
;;   3. `bento'      — Neo-Brutalist Asymmetric Bento Poster & Headless Controls
;;   4. `cockpit'    — Dense Resizable-Split Emacs IDE & Sticky-Header Data Table
;;   5. `primitives' — L0-L4 System Sandbox (4-Corner Radii, $vars, Editable, 10K)

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf-signal)
(require 'egaf-style)
(require 'egaf-node)
(require 'egaf-component)
(require 'egaf-layout)
(require 'egaf-runtime)
(require 'egaf-headless)
(require 'egaf-ui)
(require 'egaf-emacs)

;;;; Reusable User-Land `egaf-defstyle' Stylesheets (L2 Proof!)

(egaf-defstyle egaf--gallery-aurora-glass
  :padding 20.0
  :radius '(18.0 18.0 18.0 18.0)
  :gap 10.0
  :bg '(:linear 155 "#172036ee" "#0c1222f2")
  :border-top '(1.0 "#7dd3fc55")
  :border '(1.0 "#33415555")
  :shadow '((:x 0.0 :y 16.0 :blur 36.0 :color "#00000088"))
  :transition '(:transform 0.16 :bg 0.16)
  :hover '(:transform (:ty -3.0)
           :border-top (1.0 "#7dd3fcaa")
           :shadow ((:x 0.0 :y 22.0 :blur 44.0 :color "#000000aa")
                    (:x 0.0 :y 0.0  :blur 24.0 :color "#38bdf826"))))

(egaf-defstyle egaf--gallery-bento-tile
  :padding 22.0
  :border '(2.5 "#09090b")
  :shadow '((:x 5.0 :y 5.0 :blur 0.0 :color "#09090b"))
  :transition '(:transform 0.10)
  :hover '(:transform (:tx -1.5 :ty -1.5))
  :active '(:transform (:tx 3.0 :ty 3.0)))

(egaf-defstyle egaf--gallery-var-card
  :padding 16.0
  :radius 14.0
  :gap 8.0
  :bg '($ :card-bg "#111827")
  :border '(1.5 ($ :brand "#38bdf8"))
  :shadow '((:x 0.0 :y 0.0 :blur 22.0 :color ($ :brand-glow "#38bdf833")))
  :transition '(:transform 0.15)
  :hover '(:transform (:ty -2.0)))

;;;; Shared Demo Data & Toast Helper

(defvar egaf--gallery-vlist-cache nil
  "Cached 10,000-row vector for the Virtualizer benchmark.")

(defun egaf--gallery-vlist-items ()
  "Return or build the 10,000-item vector for the Virtualizer demo."
  (or egaf--gallery-vlist-cache
      (setq egaf--gallery-vlist-cache
            (let ((v (make-vector 10000 nil))
                  (kinds ["SIGNAL" "LAYOUT" "SHADER" "PORTAL" "KEYMAP"]))
              (dotimes (i 10000)
                (aset v i
                      (list :idx (1+ i)
                            :tag (aref kinds (mod i 5))
                            :title (format "Retained GPU Node #%05d — O(1) group scroll" (1+ i))
                            :cost (format "%.2f ms" (+ 0.02 (* 0.01 (mod i 9)))))))
              v))))

(defun egaf--gallery-show-toast (app msg &optional variant)
  "Display auto-dismissing toast MSG on APP."
  (when-let* ((tm (egaf-get app :toast-timer)))
    (ignore-errors (cancel-timer tm)))
  (egaf-batch app
    (egaf-set app :toast-msg msg)
    (egaf-set app :toast-variant (or variant 'info))
    (egaf-set app :toast-visible t))
  (let ((tm (run-at-time
             2.6 nil
             (lambda ()
               (when (egaf-live-p app)
                 (egaf-set app :toast-visible nil))))))
    (puthash :toast-timer tm (egaf-app-state app))))

;;;; Stateful Isolated Components (L3 Keyed Reconciliation Proof)

(egaf-defcomponent egaf--studio-counter (&key title accent initial key)
  "Isolated keyed counter component tracking its own render count."
  (let* ((count (egaf-use-signal :count (or initial 0)))
         (renders (if egaf--current-instance
                      (1+ (egaf-instance-render-count egaf--current-instance))
                    1))
         (col (or accent "#38bdf8")))
    (egaf-box
     :key key :padding 14.0 :gap 8.0 :radius 12.0
     :bg "#101827" :border '(1.0 "#1f2d44")
     (egaf-hstack :width 'fill :justify 'between :align 'center
       (egaf-text title :size 12.0 :weight 'bold :color "#e2e8f0")
       (egaf-box :no-stretch t :padding '(2 8) :radius 999.0
                 :bg (egaf-color-alpha col 0.16)
                 :border (list 1.0 (egaf-color-alpha col 0.45))
         (egaf-text (format "renders: %d" renders)
                    :size 10.0 :font "Menlo" :color col :ellipsis nil)))
     (egaf-hstack :width 'fill :justify 'between :align 'center
       (egaf-text (format "%d" (egaf-sig-get count))
                  :size 24.0 :weight 'bold :font "Menlo" :color col)
       (egaf-hstack :gap 6.0 :align 'center
         (egaf-box :no-stretch t :width 28.0 :height 28.0 :radius 7.0
                   :align 'center :justify 'center :cursor 'hand
                   :bg "#1a253a" :border '(1.0 "#2e3f5c")
                   :hover '(:bg "#253552")
                   :active '(:transform (:scale 0.92))
                   :transition '(:transform 0.08 :bg 0.12)
                   :on-click (lambda (_ev) (egaf-sig-update count #'1-))
           (egaf-text "-" :size 14.0 :weight 'bold :color "#cbd5e1" :ellipsis nil))
         (egaf-box :no-stretch t :width 28.0 :height 28.0 :radius 7.0
                   :align 'center :justify 'center :cursor 'hand
                   :bg col
                   :hover (list :bg (egaf-color-mix col "#ffffff" 0.20))
                   :active '(:transform (:scale 0.92))
                   :transition '(:transform 0.08 :bg 0.12)
                   :on-click (lambda (_ev) (egaf-sig-update count #'1+))
           (egaf-text "+" :size 14.0 :weight 'bold :color "#060913" :ellipsis nil)))))))

;;;; World 1: AURORA — Spatial Glass, Gradients, Vector Telemetry & In-Canvas Omnibar

(defconst egaf--aurora-features
  '((:tag "L0 SHADER" :col "#38bdf8" :rad (20.0 6.0 20.0 6.0)
     :title "4-Corner SDF & Multi-Stop Gradients"
     :desc "Hardware Metal / D3D11 / Vulkan fragment shaders with independent corner radii, radial glow orbs, and per-side specular borders.")
    (:tag "L1 LAYOUT" :col "#a78bfa" :rad (6.0 20.0 6.0 20.0)
     :title "2D CSS Track Grid & Rich Inline Flow"
     :desc "Fractional tracks, col-span / row-span Bento matrices, auto margins, sticky headers, and multi-span rich-text wrapping.")
    (:tag "L2 CASCADE" :col "#34d399" :rad (20.0 6.0 20.0 6.0)
     :title "Stylesheets, $vars & 60fps Transitions"
     :desc "Reusable egaf-defstyle classes with universal :hover / :active pseudo-states and zero-idle-CPU color & transform interpolation.")
    (:tag "L3 RUNTIME" :col "#f472b6" :rad (6.0 20.0 6.0 20.0)
     :title "In-Canvas Native Caret & Emacs Keymaps"
     :desc "Type directly inside GPU inputs with live caret, drag selection, kill-ring C-k/C-y, OS IME, and focus-scoped Emacs keymaps.")
    (:tag "L4 HEADLESS" :col "#fbbf24" :rad (20.0 6.0 20.0 6.0)
     :title "Zero-Style Radix-Class State Machines"
     :desc "Headless switch, select, popover, dialog, tabs, and draggable split-pane primitives decouple behavior 100% from visual skin.")
    (:tag "EMACS NATIVE" :col "#60a5fa" :rad (6.0 20.0 6.0 20.0)
     :title "Multi-Surface Buffers, Sidebars & Org"
     :desc "Mount full-frame workspaces, docked code sidebars, or inline interactive GPU widgets at point inside Org and Markdown buffers."))
  "Feature cards filtered live by the Aurora in-canvas omnibar.")

(defun egaf--render-world-aurora (app)
  "Render World 1: Spatial Glass & Fluid Gradient Web Landing + Telemetry."
  (let* ((q (downcase (string-trim (or (egaf-get app :aurora-query "") ""))))
         (boost (egaf-get app :aurora-boost nil))
         (cards (cl-remove-if-not
                 (lambda (c)
                   (or (string-empty-p q)
                       (string-match-p
                        (regexp-quote q)
                        (downcase (concat (plist-get c :tag) " "
                                          (plist-get c :title) " "
                                          (plist-get c :desc))))))
                 egaf--aurora-features)))
    (egaf-scroll
     :key 'sc-aurora :scroll-id 'sc-aurora :flex 1.0 :width 'fill
     :bg '(:radial 0.50 0.02 0.95 "#172554" "#050811")
     (egaf-vstack
      :width 'fill :max-width 1040.0 :margin '(0 auto) :padding '(32 32 44 32) :gap 26.0
      ;; Spatial Hero Banner with Radial Glow + Specular Top Highlight
      (egaf-box
       :key 'aurora-hero :width 'fill :padding '(34 38) :gap 18.0
       :radius '(26.0 26.0 26.0 26.0)
       :bg '(:linear 135 "#0f172ae8" "#1e1b4be0")
       :border-top '(1.2 "#7dd3fc88")
       :border '(1.0 "#38bdf830")
       :shadow '((:x 0.0 :y 24.0 :blur 56.0 :color "#000000aa")
                 (:x 0.0 :y 0.0  :blur 38.0 :color "#38bdf824"))
       (egaf-hstack :width 'fill :justify 'between :align 'center
         (egaf-box :no-stretch t :direction 'row :gap 8.0 :align 'center
                   :padding '(4 12) :radius 999.0
                   :bg '(:linear 90 "#0ea5e933" "#6366f133")
                   :border '(1.0 "#38bdf866")
           (egaf-shape 'circle :width 7.0 :height 7.0 :r 3.5 :fill "#38bdf8")
           (egaf-text "UNIVERSAL 5-LAYER GRAPHICAL ENGINE"
                      :size 10.5 :weight 'bold :color "#bae6fd" :ellipsis nil))
         (egaf-text "Metal · Direct3D 11 · Vulkan"
                    :size 11.5 :font "Menlo" :color "#94a3b8" :ellipsis nil))
       (egaf-text "Design Any Visual World Inside Emacs."
                  :size 36.0 :weight 'bold :color "#f8fafc" :ellipsis nil)
       (egaf-rich-text
        :size 14.5 :line-height 1.6 :color "#cbd5e1"
        "No rigid widget skins. Compose "
        '(:text "GPU gradients" :color "#7dd3fc" :weight bold) ", "
        '(:text "4-corner SDF radii" :color "#c4b5fd" :weight bold) ", "
        '(:text "egaf-defstyle" :font "Menlo" :size 12.5 :color "#38bdf8"
          :bg "#0f172a" :border (1.0 "#1e3a5f") :padding (2 7) :radius 5.0)
        " transitions, and "
        '(:text "in-canvas editable inputs" :color "#6ee7b7" :weight bold)
        " with declarative S-expressions.")
       ;; Live In-Canvas Omnibar + Neon Gradient CTA!
       (egaf-hstack :width 'fill :gap 12.0 :padding '(6 0 0 0) :align 'center
         (egaf-hstack
          :key 'aurora-omni :flex 1.0 :height 44.0 :padding '(0 14) :gap 10.0
          :align 'center :radius 12.0
          :bg "#050914cc"
          :border '(1.2 "#334155")
          :shadow '((:x 0.0 :y 4.0 :blur 16.0 :color "#00000066"))
          (egaf-icon 'search :size 15.0 :color "#38bdf8")
          (egaf-editable
           :key 'aurora-ed :id 'aurora-omnibar
           :flex 1.0 :height 36.0 :padding '(0 4)
           :value (egaf-get app :aurora-query "")
           :placeholder "Click here & type live in-canvas to filter architecture layers (C-a, C-k, C-y)…"
           :size 13.0 :color "#f8fafc" :placeholder-color "#64748b"
           :caret-color "#38bdf8"
           :on-change (lambda (txt) (egaf-set app :aurora-query txt)))
          (when (not (string-empty-p q))
            (egaf-box :no-stretch t :padding '(3 8) :radius 6.0 :cursor 'hand
                      :bg "#1e293b" :hover '(:bg "#334155")
                      :on-click (lambda (_ev) (egaf-set app :aurora-query ""))
              (egaf-text "Clear" :size 11.0 :color "#cbd5e1" :ellipsis nil))))
         (egaf-box
          :key 'aurora-cta :no-stretch t :height 44.0 :padding '(0 20)
          :direction 'row :gap 8.0 :align 'center :justify 'center
          :radius 12.0 :cursor 'hand :focusable t
          :bg (if boost
                  '(:linear 135 "#6366f1" "#ec4899")
                '(:linear 135 "#3b82f6" "#6366f1"))
          :border-top '(1.0 "#ffffff66")
          :shadow (list (list :x 0.0 :y 8.0 :blur 24.0
                              :color (if boost "#ec489966" "#3b82f666")))
          :transition '(:transform 0.12)
          :hover '(:transform (:ty -2.0 :scale 1.02))
          :active '(:transform (:ty 1.0 :scale 0.97))
          :on-click (lambda (_ev) (egaf-set app :aurora-boost (not boost)))
          (egaf-icon 'sparkles :size 14.0 :color "#ffffff")
          (egaf-text (if boost "Overdrive Active" "Pulse Telemetry")
                     :size 13.0 :weight 'bold :color "#ffffff" :ellipsis nil))))

      ;; Asymmetric 2-Track Live GPU Vector Telemetry Row: `( (:fr 1.8) (:fr 1.0) )'
      (egaf-grid
       :key 'aurora-telemetry :cols '((:fr 1.75) (:fr 1.0)) :gap 18.0 :width 'fill
       ;; Left: `<svg viewBox>' Area Sparkline + Bezier Frame Pacing Graph
       (egaf-box
        :key 'aur-chart :class 'egaf--gallery-aurora-glass
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-vstack :gap 2.0
            (egaf-text "GPU FRAME PIPELINE TELEMETRY"
                       :size 10.5 :weight 'bold :color "#7dd3fc")
            (egaf-text "Retained SDF + Vector `<svg viewBox>' Area Curve"
                       :size 14.0 :weight 'bold :color "#f8fafc"))
          (egaf-box :no-stretch t :padding '(3 10) :radius 999.0
                    :bg "#1e293bcc" :border '(1.0 "#38bdf855")
            (egaf-text (if boost "120 Hz · 0.18 ms" "60 Hz · 0.31 ms")
                       :size 11.0 :font "Menlo" :color "#93c5fd" :ellipsis nil)))
        (egaf-vector
         :key 'aur-vec :width 'fill :height 108.0 :view-box '(300 90)
         '(:line :x1 0 :y1 22 :x2 300 :y2 22 :stroke "#1e293b" :line-width 1.0)
         '(:line :x1 0 :y1 52 :x2 300 :y2 52 :stroke "#1e293b" :line-width 1.0)
         '(:line :x1 0 :y1 82 :x2 300 :y2 82 :stroke "#1e293b" :line-width 1.0)
         (list :polyline
               :points (if boost
                           '((0 66) (35 42) (75 48) (115 20) (155 28) (195 14) (240 22) (275 10) (300 12))
                         '((0 74) (35 58) (75 62) (115 38) (155 46) (195 26) (240 34) (275 18) (300 22)))
               :stroke "#38bdf8" :line-width 2.4
               :fill-under "#38bdf824")
         '(:curve :p0 (0 80) :p1 (95 25) :p2 (195 72) :p3 (300 16)
           :stroke "#a78bfa" :line-width 2.0)
         '(:circle :cx 195 :cy 26 :r 4.2 :fill "#38bdf8" :stroke "#0f172a" :line-width 1.5)
         '(:circle :cx 275 :cy 18 :r 4.2 :fill "#a78bfa" :stroke "#0f172a" :line-width 1.5)))

       ;; Right: Dual SDF Donut Ring Gauges
       (egaf-box
        :key 'aur-gauges :class 'egaf--gallery-aurora-glass :justify 'between
        (egaf-text "SHADER & MEMO HIT RATE"
                   :size 10.5 :weight 'bold :color "#c4b5fd")
        (egaf-hstack :width 'fill :justify 'around :align 'center :padding '(6 0)
          (egaf-vstack :align 'center :gap 6.0
            (egaf-zstack :width 84.0 :height 84.0 :align 'center :justify 'center
              (egaf-vector :width 84.0 :height 84.0 :view-box '(84 84)
                '(:arc :cx 42 :cy 42 :r 36 :inner-r 27 :start 0 :sweep 360 :fill "#1e293b")
                '(:arc :cx 42 :cy 42 :r 36 :inner-r 27 :start -90 :sweep 332 :fill "#38bdf8"))
              (egaf-text "94%" :size 15.0 :weight 'bold :font "Menlo" :color "#f8fafc" :ellipsis nil))
            (egaf-text "Batch Instancing" :size 11.0 :color "#94a3b8" :ellipsis nil))
          (egaf-vstack :align 'center :gap 6.0
            (egaf-zstack :width 84.0 :height 84.0 :align 'center :justify 'center
              (egaf-vector :width 84.0 :height 84.0 :view-box '(84 84)
                '(:arc :cx 42 :cy 42 :r 36 :inner-r 27 :start 0 :sweep 360 :fill "#1e293b")
                '(:arc :cx 42 :cy 42 :r 36 :inner-r 27 :start -90 :sweep 348 :fill "#34d399"))
              (egaf-text "0%" :size 15.0 :weight 'bold :font "Menlo" :color "#6ee7b7" :ellipsis nil))
            (egaf-text "Idle CPU Load" :size 11.0 :color "#94a3b8" :ellipsis nil)))))

      ;; 3-Column Glass Feature Matrix (Filtered live by Omnibar!)
      (egaf-grid
       :key 'aurora-grid :cols 3 :gap 16.0 :width 'fill
       (mapcar
        (lambda (c)
          (let ((col (plist-get c :col)))
            (egaf-box
             :key (plist-get c :tag)
             :class 'egaf--gallery-aurora-glass
             :radius (plist-get c :rad)
             (egaf-hstack :width 'fill :justify 'between :align 'center
               (egaf-text (plist-get c :tag)
                          :size 10.0 :weight 'bold :font "Menlo" :color col)
               (egaf-shape 'circle :width 8.0 :height 8.0 :r 4.0
                           :fill (egaf-color-alpha col 0.85)))
             (egaf-text (plist-get c :title)
                        :size 15.0 :weight 'bold :color "#f8fafc" :wrap t)
             (egaf-text (plist-get c :desc)
                        :size 12.0 :line-height 1.5 :color "#94a3b8" :wrap t))))
        cards))))))

;;;; World 2: CHRONICLE — Cardless Editorial Broadsheet Magazine (NYT / Stripe Press)

(defun egaf--render-world-chronicle (app)
  "Render World 2: Zero-card Editorial Broadsheet with `egaf-rich-text' & rules."
  (let* ((night (egaf-get app :ed-night nil))
         (body-sz (float (or (egaf-get app :ed-font-size 16.0) 16.0)))
         (paper (if night "#151311" "#fbf8f1"))
         (ink (if night "#f5efe6" "#181512"))
         (ink-2 (if night "#d6cbbd" "#3b352f"))
         (muted (if night "#9c8f80" "#736b62"))
         (rule (if night "#3a332c" "#d5ccb8"))
         (heavy-rule (if night "#f5efe6" "#181512"))
         (accent (if night "#e07a5f" "#9a3412"))
         (pill-bg (if night "#26221e" "#efe9dc")))
    (egaf-scroll
     :key 'sc-chronicle :scroll-id 'sc-chronicle :flex 1.0 :width 'fill :bg paper
     (egaf-vstack
      :width 'fill :max-width 960.0 :margin '(0 auto) :padding '(34 44 56 44) :gap 0.0
      ;; Top Utility Strip (Zero rounded boxes — pure typographic craft)
      (egaf-hstack :width 'fill :justify 'between :align 'center :padding '(0 0 10 0)
        (egaf-text "VOL. IV · NO. 12 · SAN FRANCISCO & NANJING"
                   :size 10.5 :font "Menlo" :color muted :ellipsis nil)
        (egaf-hstack :gap 14.0 :align 'center
          (mapcar (lambda (sz)
                    (let ((active (= (round sz) (round body-sz)))
                          (target sz))
                      (egaf-box :no-stretch t :padding '(2 6) :cursor 'hand
                                :border-bottom (when active (list 2.0 accent))
                                :on-click (lambda (_ev) (egaf-set app :ed-font-size target))
                        (egaf-text (format "%dpx" (round sz))
                                   :size 11.0 :font "Georgia"
                                   :weight (if active 'bold 'normal)
                                   :color (if active ink muted) :ellipsis nil))))
                  '(15.0 17.0 19.0))
          (egaf-box :no-stretch t :padding '(3 10) :cursor 'hand
                    :border (list 1.0 rule)
                    :on-click (lambda (_ev) (egaf-set app :ed-night (not night)))
            (egaf-text (if night "Day Paper" "Night Ink")
                       :size 11.0 :font "Georgia" :color ink :ellipsis nil))))

      ;; Broadsheet Double-Rule Masthead
      (egaf-box :width 'fill :padding '(14 0 12 0) :align 'center
                :border-top (list 2.5 heavy-rule)
                :border-bottom (list 1.0 heavy-rule)
        (egaf-text "THE EMACS CHRONICLE"
                   :font "Georgia" :size 34.0 :weight 'bold :color ink :ellipsis nil))
      (egaf-hstack :width 'fill :justify 'between :padding '(7 0 26 0)
                   :border-bottom (list 1.0 rule)
        (egaf-text "ESSAYS ON COMPUTING, TYPOGRAPHY & GPU SYSTEMS"
                   :size 10.5 :weight 'bold :color accent :ellipsis nil)
        (egaf-text "READ TIME: 4 MIN · ZERO CARDS USED ON THIS PAGE"
                   :size 10.5 :font "Menlo" :color muted :ellipsis nil))

      ;; Asymmetric 2-Column Editorial Grid: Lead Essay (2.15fr) | Marginalia (1fr)
      (egaf-grid
       :key 'ed-columns :cols '((:fr 2.15) (:fr 1.0)) :gap 36.0
       :width 'fill :padding '(28 0 0 0)
       ;; Lead Essay Column (Zero 4-sided cards!)
       (egaf-vstack :gap 18.0 :no-stretch t
         (egaf-text "SYSTEM DESIGN CRITIQUE"
                    :size 11.0 :weight 'bold :color accent)
         (egaf-text "Why Graphical Frameworks Fail When They Confuse Widgets With Primitives"
                    :font "Georgia" :size 36.0 :weight 'bold :line-height 1.18
                    :color ink :wrap t)
         (egaf-text "A button kit with four color swaps is still an admin template.  True expressive freedom begins when every box, rule, grid track, and paragraph span obeys an open visual algebra."
                    :font "Georgia" :size 17.5 :italic t :line-height 1.48
                    :color ink-2 :wrap t)
         (egaf-box :width 72.0 :height 2.0 :bg accent)
         (egaf-rich-text
          :font "Georgia" :size body-sz :line-height 1.68 :color ink
          "On the modern Web, an editorial broadsheet and a dense financial terminal share the exact same underlying engine: the "
          (list :text "CSS Box & Grid Model" :weight 'bold :color ink)
          ". Neither relies on hardcoded card widgets. By equipping "
          (list :text "egaf-box" :font "Menlo" :size (- body-sz 2.5)
                :bg pill-bg :color accent :padding '(1 6) :radius 3.0)
          " with per-side hairline borders, fractional "
          (list :text "((:fr 2.15) (:fr 1.0))" :font "Menlo" :size (- body-sz 2.5)
                :bg pill-bg :color ink :padding '(1 6) :radius 3.0)
          " tracks, and flowing multi-span typography, any Emacs buffer can dissolve chrome completely.")

         ;; Editorial Left-Border Pull Quote (Per-side `:border-left`!)
         (egaf-box :width 'fill :padding '(6 0 6 20) :gap 6.0
                   :border-left (list 3.0 accent)
           (egaf-text "“Upper layers must never seal off lower layers.  Presets are examples written in user space, never walls around the developer.”"
                      :font "Georgia" :size (+ body-sz 2.5) :italic t
                      :line-height 1.45 :color ink :wrap t)
           (egaf-text "— EGAF Architectural Axiom No. 1"
                      :size 11.5 :font "Menlo" :color muted))

         (egaf-rich-text
          :font "Georgia" :size body-sz :line-height 1.68 :color ink
          "Notice that this entire page contains "
          (list :text "zero four-sided cards" :weight 'bold :underline t :color accent)
          ". Hierarchy emerges purely from typographic scale (36px serif display vs 11px tracked kickers), generous cotton-paper margins, and 1px ink rules. Click "
          (list :text "Switch to Pop Bento ->" :weight 'bold :color accent
                :on-click (lambda (_ev) (egaf-set app :world 'bento)))
          " to see the exact same layout engine transform into a high-saturation Neo-Brutalist poster."))

       ;; Right Marginalia Column separated by 1px left hairline rule
       (egaf-vstack :padding '(0 0 0 26) :gap 20.0 :no-stretch t
                    :border-left (list 1.0 rule)
         (egaf-text "MARGINALIA & INDEX"
                    :size 10.5 :weight 'bold :font "Menlo" :color muted)
         (mapcar
          (lambda (entry)
            (egaf-vstack :key (car entry) :width 'fill :padding '(12 0 0 0) :gap 5.0
                         :border-top (list 1.0 rule)
              (egaf-text (nth 0 entry) :size 10.5 :font "Menlo" :color accent)
              (egaf-text (nth 1 entry) :font "Georgia" :size 15.0 :weight 'bold
                         :color ink :wrap t)
              (egaf-text (nth 2 entry) :font "Georgia" :size 12.5 :line-height 1.45
                         :color muted :wrap t)))
          '(("01 / SUBSTRATE"
             "Per-Corner Radii in Metal & Vulkan"
             "Quadrant-selected SDF distance fields render asymmetric tabs & pills in one draw call.")
            ("02 / COMPOSITION"
             "Headless Behavior, Open Markup"
             " switches, popovers, and dialogs ship zero colors—your render slot owns every pixel.")
            ("03 / EMACS FUSION"
             "Live Buffers Without Leaving Lisp"
             "Every interaction runs in pure Emacs Lisp with native kill-ring and hook lifecycles.")))))))))

;;;; World 3: POP BENTO — Neo-Brutalist Asymmetric Poster & Custom Headless Controls

(egaf-defcomponent egaf--bento-poster-counter (&key key)
  "Oversized 52px Neo-Brutalist poster counter tile."
  (let ((n (egaf-use-signal :n 42)))
    (egaf-box
     :key key :class 'egaf--gallery-bento-tile
     :radius '(6.0 24.0 6.0 24.0)
     :bg "#fda4af" :justify 'between :gap 10.0
     (egaf-hstack :width 'fill :justify 'between :align 'center
       (egaf-box :no-stretch t :padding '(3 9) :bg "#09090b"
         (egaf-text "LIVE SIGNAL" :size 10.0 :weight 'bold :font "Menlo"
                    :color "#fda4af" :ellipsis nil))
       (egaf-text "KEYED ENTITY" :size 10.5 :weight 'bold :font "Menlo" :color "#09090b"))
     (egaf-text (format "%02d" (egaf-sig-get n))
                :size 52.0 :weight 'bold :font "Menlo" :color "#09090b" :ellipsis nil)
     (egaf-hstack :width 'fill :justify 'between :align 'center
       (egaf-text "Tactile Counter" :size 13.0 :weight 'bold :color "#09090b")
       (egaf-hstack :gap 8.0
         (egaf-box :no-stretch t :width 34.0 :height 34.0 :bg "#ffffff"
                   :border '(2.0 "#09090b")
                   :shadow '((:x 2.0 :y 2.0 :blur 0.0 :color "#09090b"))
                   :align 'center :justify 'center :cursor 'hand
                   :active '(:transform (:tx 2.0 :ty 2.0))
                   :transition '(:transform 0.08)
                   :on-click (lambda (_ev) (egaf-sig-update n #'1-))
           (egaf-text "-" :size 18.0 :weight 'bold :color "#09090b" :ellipsis nil))
         (egaf-box :no-stretch t :width 34.0 :height 34.0 :bg "#fde047"
                   :border '(2.0 "#09090b")
                   :shadow '((:x 2.0 :y 2.0 :blur 0.0 :color "#09090b"))
                   :align 'center :justify 'center :cursor 'hand
                   :active '(:transform (:tx 2.0 :ty 2.0))
                   :transition '(:transform 0.08)
                   :on-click (lambda (_ev) (egaf-sig-update n #'1+))
           (egaf-text "+" :size 18.0 :weight 'bold :color "#09090b" :ellipsis nil)))))))

(defun egaf--render-world-bento (app)
  "Render World 3: Neo-Brutalist Asymmetric Bento Grid & Custom Headless Switch."
  (let* ((vinyl (egaf-get app :bento-vinyl t))
         (acid (egaf-get app :bento-acid nil))
         (bars (if vinyl '(32 68 48 86 58 92 40 74) '(54 24 76 42 88 30 64 50))))
    (egaf-scroll
     :key 'sc-bento :scroll-id 'sc-bento :flex 1.0 :width 'fill
     :bg (if acid "#fef3c7" "#f4efe4")
     (egaf-vstack
      :width 'fill :max-width 1040.0 :margin '(0 auto) :padding '(30 32 46 32) :gap 20.0
      ;; Asymmetric 3-Column Bento Grid (`col-span 2` & `row-span 2`!)
      (egaf-grid
       :key 'bento-matrix :cols '((:fr 1.25) (:fr 1.0) (:fr 1.0)) :gap 20.0 :width 'fill

       ;; Tile A (:col-span 2) — Acid Yellow Poster Hero
       (egaf-box
        :key 'bento-hero :col-span 2 :class 'egaf--gallery-bento-tile
        :radius '(24.0 8.0 24.0 8.0)
        :bg "#fde047" :gap 14.0
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-box :no-stretch t :padding '(4 12) :radius 999.0
                    :bg "#09090b"
            (egaf-text "NEO-BRUTALIST BENTO · COL-SPAN 2"
                       :size 10.5 :weight 'bold :font "Menlo" :color "#fde047" :ellipsis nil))
          (egaf-box :no-stretch t :padding '(4 10) :bg "#ffffff"
                    :border '(2.0 "#09090b")
            (egaf-text "2.5PX INK + 5PX HARD SHADOW"
                       :size 10.0 :weight 'bold :font "Menlo" :color "#09090b" :ellipsis nil)))
        (egaf-text "BREAK OUT OF UNIFORM SAAS BOXES."
                   :size 31.0 :weight 'bold :color "#09090b" :wrap t)
        (egaf-text "Built with the exact same `egaf-box` & `egaf-grid` primitives: saturated color blocking, asymmetric 4-corner radii `(24 8 24 8)`, and physical press displacement."
                   :size 13.5 :line-height 1.48 :color "#18181b" :wrap t)
        (egaf-hstack :gap 12.0 :padding '(4 0 0 0) :align 'center
          (egaf-headless-button
           :key 'bento-cta
           :on-click (lambda (_ev)
                       (egaf-set app :bento-vinyl (not vinyl))
                       (egaf--gallery-show-toast app "Remixed Bento synthesizer bars!" 'success))
           :render
           (lambda (st)
             (let ((act (plist-get st :active))
                   (hov (plist-get st :hovered)))
               (egaf-box :padding '(10 20) :direction 'row :gap 8.0 :align 'center
                         :bg (if hov "#38bdf8" "#7dd3fc")
                         :border '(2.5 "#09090b")
                         :radius 999.0
                         :shadow (if act
                                     '((:x 1.0 :y 1.0 :blur 0.0 :color "#09090b"))
                                   '((:x 4.0 :y 4.0 :blur 0.0 :color "#09090b")))
                         :transform (when act '(:tx 3.0 :ty 3.0))
                 (egaf-icon 'play :size 13.0 :color "#09090b")
                 (egaf-text "REMIX SYNTH BARS" :size 12.5 :weight 'bold :color "#09090b" :ellipsis nil)))))
          (egaf-box :no-stretch t :padding '(10 16) :bg "#ffffff" :cursor 'hand
                    :border '(2.5 "#09090b") :radius 999.0
                    :on-click (lambda (_ev) (egaf-set app :world 'cockpit))
            (egaf-text "Inspect Quant Cockpit ->" :size 12.5 :weight 'bold :color "#09090b" :ellipsis nil))))

       ;; Tile B (:row-span 2) — Tall Electric Lavender Synth Visualizer
       (egaf-box
        :key 'bento-synth :row-span 2 :class 'egaf--gallery-bento-tile
        :radius '(8.0 26.0 8.0 26.0)
        :bg "#d8b4fe" :justify 'between :gap 16.0
        (egaf-vstack :gap 8.0
          (egaf-box :no-stretch t :padding '(3 10) :bg "#09090b"
            (egaf-text "ROW-SPAN 2 · VECTOR" :size 10.0 :weight 'bold :font "Menlo"
                       :color "#d8b4fe" :ellipsis nil))
          (egaf-text "pocket synth" :size 24.0 :weight 'bold :color "#09090b")
          (egaf-text "4-corner top-rounded `:rect` bars inside `egaf-vector`."
                     :size 12.5 :color "#1e1b4b" :wrap t))
        (egaf-box :width 'fill :padding 14.0 :bg "#09090b" :radius 14.0
          (egaf-vector
           :key 'synth-vec :width 'fill :height 150.0 :view-box '(176 100)
           (cl-loop for idx from 0
                    for bh in bars
                    for bx = (+ 6 (* idx 21))
                    for col in '("#fde047" "#fb7185" "#38bdf8" "#4ade80"
                                 "#f472b6" "#facc15" "#60a5fa" "#34d399")
                    collect (list :rect :x bx :y (- 96 bh) :w 15 :h bh
                                  :radius '(5.0 5.0 0.0 0.0) :fill col))))
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-text (if vinyl "BPM 128 · GROOVE A" "BPM 96 · GROOVE B")
                     :size 11.5 :weight 'bold :font "Menlo" :color "#09090b")
          (egaf-box :no-stretch t :padding '(5 10) :bg "#fde047"
                    :border '(2.0 "#09090b") :cursor 'hand
                    :on-click (lambda (_ev) (egaf-set app :bento-vinyl (not vinyl)))
            (egaf-text "FLIP" :size 11.0 :weight 'bold :font "Menlo" :color "#09090b" :ellipsis nil))))

       ;; Tile C (1x1) — Coral Pink 52px Display Counter
       (egaf--bento-poster-counter :key 'bento-cnt)

       ;; Tile D (1x1) — Custom `egaf-headless-switch` Mechanical Lever!
       (egaf-box
        :key 'bento-headless :class 'egaf--gallery-bento-tile
        :radius '(24.0 8.0 24.0 8.0)
        :bg "#ffffff" :justify 'between :gap 12.0
        (egaf-vstack :gap 6.0
          (egaf-box :no-stretch t :padding '(3 9) :bg "#bae6fd"
                    :border '(1.5 "#09090b")
            (egaf-text "HEADLESS PRIMITIVE" :size 10.0 :weight 'bold :font "Menlo"
                       :color "#09090b" :ellipsis nil))
          (egaf-text "Custom Mechanical Switch" :size 16.0 :weight 'bold :color "#09090b")
          (egaf-text "Zero `egaf-ui-toggle` code — custom markup driven by `egaf-headless-switch`."
                     :size 12.0 :color "#3f3f46" :wrap t))
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-text (if acid "WARM AMBER CANVAS" "WARM PAPER CANVAS")
                     :size 11.0 :weight 'bold :font "Menlo" :color "#09090b")
          (egaf-headless-switch
           :key 'acid-sw :checked acid
           :on-change (lambda (v) (egaf-set app :bento-acid v))
           :render
           (lambda (st)
             (let ((on (plist-get st :checked))
                   (act (plist-get st :active)))
               (egaf-box
                :width 66.0 :height 34.0 :padding 3.0 :direction 'row :align 'center
                :bg (if on "#7dd3fc" "#e4e4e7")
                :border '(2.5 "#09090b")
                :shadow (if act
                            '((:x 1.0 :y 1.0 :blur 0.0 :color "#09090b"))
                          '((:x 3.0 :y 3.0 :blur 0.0 :color "#09090b")))
                :transform (when act '(:tx 2.0 :ty 2.0))
                :transition '(:bg 0.14)
                (egaf-box :width 24.0 :height 22.0 :bg "#09090b"
                          :align 'center :justify 'center
                          :transform (list :tx (if on 32.0 0.0))
                          :transition '(:transform 0.14)
                  (egaf-text (if on "I" "O") :size 9.5 :weight 'bold :font "Menlo"
                             :color "#ffffff" :ellipsis nil)))))))))))))

;;;; World 4: COCKPIT — Resizable Split Emacs IDE & Sticky-Header Data Table

(defun egaf--render-world-cockpit (app)
  "Render World 4: Dense Quant & Emacs IDE Workbench with draggable split & table."
  (let* ((q (downcase (string-trim (or (egaf-get app :cockpit-filter "") ""))))
         (raw-bufs (egaf--visible-user-buffers 28))
         (rows (cl-loop
                for b in raw-bufs
                for bname = (buffer-name b)
                for mm = (symbol-name (with-current-buffer b major-mode))
                for sz = (with-current-buffer b (buffer-size))
                for mod = (and (buffer-file-name b) (buffer-modified-p b))
                when (or (string-empty-p q)
                         (string-match-p (regexp-quote q) (downcase (concat bname " " mm))))
                collect (list :buf b
                              :name bname
                              :mode mm
                              :size (format "%.1f KB" (/ (float sz) 1024.0))
                              :status (cond (mod "MODIFIED")
                                            ((buffer-file-name b) "FILE")
                                            (t "LIVE"))))))
    (egaf-box
     :key 'cockpit-root :flex 1.0 :width 'fill :height 'fill :bg "#070b10"
     (egaf-ui-split-pane
      ;; Left Pane: Dense Emacs Command Deck & Live Sparkline Monitor
      (egaf-vstack
       :width 'fill :height 'fill :padding 14.0 :gap 12.0 :bg "#0a1017"
       (egaf-hstack :width 'fill :justify 'between :align 'center
         (egaf-text "EMACS WORKBENCH" :size 11.0 :weight 'bold :font "Menlo" :color "#4c8dff")
         (egaf-text "DRAG BORDER ->" :size 10.0 :font "Menlo" :color "#64748b"))
       (egaf-box :width 'fill :padding 12.0 :gap 8.0 :bg "#0d1520"
                 :border '(1.0 "#1e293b") :radius 4.0
         (egaf-text "LIVE COMMAND BRIDGES" :size 10.0 :weight 'bold :font "Menlo" :color "#94a3b8")
         (egaf-vstack :width 'fill :gap 6.0
           (egaf-ui-button "Toggle GPU Workspace Sidebar" :variant 'primary :size 'sm
                           :width 'fill :icon 'sidebar
                           :on-click (lambda (_ev) (egaf-workspace-sidebar)))
           (egaf-ui-command-button #'find-file :label "Find File" :size 'sm :width 'fill :icon 'folder)
           (egaf-ui-command-button #'switch-to-buffer :label "Switch Buffer" :size 'sm :width 'fill :icon 'list)
           (egaf-ui-command-button #'describe-function :label "Describe Function" :size 'sm :width 'fill :icon 'info)))
       (egaf-box :width 'fill :padding 12.0 :gap 8.0 :bg "#0d1520"
                 :border '(1.0 "#1e293b") :radius 4.0
         (egaf-hstack :width 'fill :justify 'between
           (egaf-text "GC & SCENE DELTA" :size 10.0 :weight 'bold :font "Menlo" :color "#94a3b8")
           (egaf-text (format "%d ops" (or (plist-get (egaf-app-stats app) :last-ops) 0))
                      :size 10.5 :font "Menlo" :color "#60a5fa"))
         (egaf-vector :width 'fill :height 58.0 :view-box '(200 50)
           '(:polyline :points ((0 42) (25 36) (50 39) (75 20) (100 28) (125 16) (150 24) (175 12) (200 18))
             :stroke "#4c8dff" :line-width 1.8 :fill-under "#4c8dff22")))
       (egaf-spacer)
       (egaf-box :width 'fill :padding 10.0 :bg "#0d1524" :border '(1.0 "#1e3a5f") :radius 4.0
         (egaf-text "Tip: Drag the vertical splitter handle! Click the table and press j / k to move rows via focus-scoped Emacs :keymap."
                    :size 11.0 :line-height 1.45 :color "#bfdbfe" :wrap t)))

      ;; Right Pane: Live In-Canvas Filter + Sticky-Header Data Table (`egaf-ui-table')
      (egaf-vstack
       :width 'fill :height 'fill :padding 16.0 :gap 12.0 :bg "#070b10"
       (egaf-hstack :width 'fill :justify 'between :align 'center :gap 12.0
         (egaf-vstack :gap 2.0
           (egaf-text "LIVE EMACS BUFFER & PROCESS MATRIX"
                      :size 13.5 :weight 'bold :font "Menlo" :color "#f8fafc")
           (egaf-text (format "%d active buffers · Sticky header + scoped j/k/RET keymap"
                              (length rows))
                      :size 11.0 :font "Menlo" :color "#64748b"))
         (egaf-ui-search-bar
          (egaf-get app :cockpit-filter "")
          :key 'cockpit-q :id 'cockpit-search :width 250.0 :height 32.0
          :placeholder "Filter buffers in-canvas…"
          :on-change (lambda (txt) (egaf-set app :cockpit-filter txt))))
       (egaf-ui-table
        :key 'buf-table :id 'cockpit-table :height 470.0
        :columns '((:key :name   :title "BUFFER NAME" :width (:fr 1.8) :mono t)
                   (:key :mode   :title "MAJOR MODE"  :width (:fr 1.3) :mono t)
                   (:key :size   :title "SIZE"        :width 96.0      :align right :mono t)
                   (:key :status :title "STATE"       :width 92.0      :align right :mono t))
        :rows rows
        :on-select (lambda (row _idx)
                     (when-let* ((b (plist-get row :buf)))
                       (when (buffer-live-p b)
                         (egaf--gallery-show-toast
                          app (format "Selected buffer: %s" (buffer-name b)) 'info))))))
      :ratio 0.28 :key 'cockpit-split))))

;;;; World 5: PRIMITIVES LAB — L0-L4 Universal Sandbox & 10K Virtualizer

(defun egaf--render-world-primitives (app st)
  "Render World 5: Hands-on L0-L4 architecture & 10K virtualizer lab."
  (let* ((brand (egaf-get app :lab-brand "#38bdf8"))
         (backend (egaf-get app :lab-backend 'metal))
         (tog-a (egaf-get app :tog-motion t))
         (chk-a (egaf-get app :chk-ime t))
         (vitems (egaf--gallery-vlist-items)))
    (egaf-scroll
     :key 'sc-lab :scroll-id 'sc-lab :flex 1.0 :width 'fill :bg "#080c14"
     (egaf-vstack
      :width 'fill :max-width 1060.0 :margin '(0 auto) :padding '(26 30 44 30) :gap 20.0

      ;; 1. L3 Keyed Isolated Component Entity Proof (`renders: N')
      (egaf-vstack :width 'fill :gap 10.0
        (egaf-text "L3 Keyed Component Isolation — Mutating One Sibling Never Re-Renders Others"
                   :size 13.0 :weight 'bold :color "#f8fafc")
        (egaf-grid :key 'lab-counters :cols 3 :gap 14.0 :width 'fill
          (egaf--studio-counter :key 'cnt-1 :title "Entity Alpha" :accent "#38bdf8" :initial 3)
          (egaf--studio-counter :key 'cnt-2 :title "Entity Beta"  :accent "#34d399" :initial 10)
          (egaf--studio-counter :key 'cnt-3 :title "Entity Gamma" :accent "#f59e0b" :initial 42)))

      ;; 2. L0 `:draw' Procedural Canvas + L2 Scoped `$var` Cascade + In-Canvas Editor
      (egaf-grid
       :key 'lab-mid :cols '((:fr 1.15) (:fr 1.0)) :gap 16.0 :width 'fill
       ;; Left: Scoped `egaf-vars` Live `$brand` Cascade + Procedural `:draw` Escape Hatch
       (egaf-vars (list :brand brand
                        :brand-glow (egaf-color-alpha brand 0.24)
                        :card-bg "#0d1424")
         (egaf-box
          :key 'lab-vars-box :class 'egaf--gallery-var-card
          (egaf-hstack :width 'fill :justify 'between :align 'center
            (egaf-text "L0 `:draw` Escape Hatch & L2 Scoped `($ :brand)` Vars"
                       :size 13.0 :weight 'bold :color "#f8fafc")
            (egaf-hstack :gap 6.0
              (mapcar (lambda (c)
                        (let ((target c))
                          (egaf-box :no-stretch t :width 20.0 :height 20.0 :radius 999.0
                                    :bg c :cursor 'hand
                                    :border (when (equal c brand) '(2.0 "#ffffff"))
                                    :on-click (lambda (_ev) (egaf-set app :lab-brand target)))))
                      '("#38bdf8" "#f43f5e" "#10b981" "#f59e0b"))))
          (egaf-text "Any box can mount a procedural `:draw` GPU callback alongside `($ :var)` stylesheet tokens:"
                     :size 12.0 :color "#94a3b8" :wrap t)
          (egaf-box
           :key 'custom-draw-surface :width 'fill :height 76.0 :radius '(18.0 4.0 18.0 4.0)
           :bg "#060a12" :border (list 1.0 (egaf-color-alpha brand 0.45))
           :draw (lambda (rect emit)
                   (let ((rx (nth 0 rect)) (ry (nth 1 rect))
                         (rw (nth 2 rect)) (rh (nth 3 rect)))
                     (dotimes (i 6)
                       (let ((cx (+ rx 42.0 (* i 68.0)))
                             (cy (+ ry (* 0.5 rh))))
                         (when (< (+ cx 24.0) (+ rx rw))
                           (funcall emit (format "r%d" i) :arc
                                    :cx cx :cy cy :r 20.0 :inner-r 14.0
                                    :start (* i 35.0) :sweep 250.0
                                    :fill (if (= (mod i 2) 0) brand "#6366f1"))
                           (funcall emit (format "c%d" i) :circle
                                    :cx cx :cy cy :r 4.5 :fill "#f8fafc")))))))))

       ;; Right: In-Canvas Native Editor + Unclipped Portal Dropdown + Context Menu + Modal
       (egaf-box
        :key 'lab-controls :padding 16.0 :radius 14.0 :gap 12.0
        :bg "#0d1424" :border '(1.0 "#1e293b")
        :on-context-menu (lambda (ev)
                           (egaf-batch app
                             (egaf-set app :ctx-x (plist-get ev :x))
                             (egaf-set app :ctx-y (plist-get ev :y))
                             (egaf-set app :ctx-open t)))
        (egaf-text "In-Canvas Text Editor, Unclipped Portals & Compact Switches"
                   :size 13.0 :weight 'bold :color "#f8fafc")
        (egaf-ui-input app :workspace-title
                       :key 'lab-inp :id 'lab-title-input
                       :label "Project Title (type directly in-canvas; supports drag-select, C-a, C-k, C-y)"
                       :placeholder "Type title in GPU canvas…")
        (egaf-hstack :gap 10.0 :align 'center :wrap t
          (egaf-ui-dropdown
           :key 'backend-dd :id 'backend-dd :width 196.0
           :value backend
           :items '((metal  "Metal (macOS)"      "CAMetalLayer + CoreText")
                    (d3d11  "Direct3D 11 (Win)"  "DXGI Flip + DirectWrite")
                    (vulkan "Vulkan (Linux)"     "WSI + Pango/Cairo"))
           :on-change (lambda (v) (egaf-set app :lab-backend v)))
          (egaf-ui-button "Focus-Trap Modal (m)" :variant 'secondary :size 'sm
                          :on-click (lambda (_ev) (egaf-set app :modal-open t)))
          (egaf-text "Right-click card for Portal menu"
                     :size 11.0 :color "#64748b"))
        (egaf-hstack :gap 18.0 :align 'center
          (egaf-ui-toggle tog-a :key 'lab-tog :id 'tog-motion :label "60fps Transitions"
                          :on-change (lambda (v) (egaf-set app :tog-motion v)))
          (egaf-ui-checkbox chk-a :key 'lab-chk :label "Emacs Keymap Bubble"
                            :on-change (lambda (v) (egaf-set app :chk-ime v))))))

      ;; 3. 10,000-Row Virtualizer Benchmark
      (egaf-vstack :width 'fill :gap 8.0
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-text "L4 10,000-Row Windowed Virtualizer — O(1) GPU Group Transform Scroll"
                     :size 13.0 :weight 'bold :color "#f8fafc")
          (egaf-hstack :gap 8.0
            (egaf-ui-button "Top" :size 'sm :variant 'ghost
                            :on-click (lambda (_ev) (egaf-scroll-to app 'lab-vlist 0.0 t)))
            (egaf-ui-button "Row 5,000" :size 'sm :variant 'secondary
                            :on-click (lambda (_ev) (egaf-scroll-to app 'lab-vlist (* 4999 36.0) t)))))
        (egaf-ui-virtual-list
         app vitems :scroll-id 'lab-vlist :height 220.0 :item-height 36.0
         :style st
         :render-item
         (lambda (item _idx)
           (egaf-hstack :width 'fill :height 36.0 :padding '(0 14) :gap 12.0 :align 'center
                        :border-bottom '(1.0 "#141e30")
             (egaf-text (format "#%05d" (plist-get item :idx))
                        :width 64.0 :size 11.5 :font "Menlo" :color "#64748b" :ellipsis nil)
             (egaf-box :no-stretch t :padding '(2 7) :radius 4.0 :bg "#162238"
               (egaf-text (plist-get item :tag) :size 10.0 :font "Menlo" :color "#38bdf8" :ellipsis nil))
             (egaf-text (plist-get item :title) :flex 1.0 :size 12.0 :color "#cbd5e1")
             (egaf-text (plist-get item :cost) :size 11.5 :font "Menlo" :color "#34d399" :ellipsis nil)))))))))

;;;; Compact Top World-Switcher Chrome & Root Shell

(defconst egaf--gallery-worlds
  '((aurora     "1 · Aurora Glass"     "#38bdf8")
    (chronicle  "2 · Editorial Paper"  "#e07a5f")
    (bento      "3 · Neo-Brutalist"    "#facc15")
    (cockpit    "4 · Quant & IDE"      "#4c8dff")
    (primitives "5 · Primitives Lab"   "#a78bfa"))
  "Five structurally distinct worlds showcased in `egaf-gallery'.")

(defun egaf--gallery-render (app st _vw _vh)
  "Root render function for `M-x egaf-gallery' (EGAF Studio)."
  (let* ((world (or (egaf-get app :world)
                    (pcase (egaf-get app :section)
                      ('components 'primitives)
                      ('emacs      'cockpit)
                      ('vlist      'primitives)
                      (_           'aurora))))
         (modal-open (egaf-get app :modal-open nil))
         (ctx-open (egaf-get app :ctx-open nil))
         (toast-vis (egaf-get app :toast-visible nil))
         (toast-msg (egaf-get app :toast-msg ""))
         (toast-var (egaf-get app :toast-variant 'info))
         (light-chrome (memq world '(chronicle bento))))
    (egaf-zstack
     :key 'studio-root :width 'fill :height 'fill
     :bg (if light-chrome "#f4efe4" "#060913")
     (egaf-vstack
      :key 'studio-shell :width 'fill :height 'fill
      ;; Minimal 44px Studio World Bar (adapts cleanly so each world owns the screen!)
      (egaf-hstack
       :key 'studio-bar :width 'fill :height 44.0 :padding '(0 18)
       :align 'center :justify 'between :z 30
       :bg (if light-chrome "#ebe4d4" "#090e1a")
       :border-bottom (list 1.0 (if light-chrome "#cfc6b2" "#1a2436"))
       (egaf-hstack :gap 9.0 :align 'center
         (egaf-box :width 20.0 :height 20.0 :radius '(6.0 2.0 6.0 2.0)
                   :align 'center :justify 'center
                   :bg '(:linear 135 "#38bdf8" "#6366f1")
           (egaf-icon 'sparkles :size 11.0 :color "#ffffff"))
         (egaf-text "EGAF Studio" :size 13.5 :weight 'bold
                    :color (if light-chrome "#181512" "#f8fafc") :ellipsis nil)
         (egaf-text "Universal L0-L4 Showcase" :size 11.0
                    :color (if light-chrome "#736b62" "#64748b") :ellipsis nil))
       (egaf-hstack :gap 6.0 :align 'center
         (mapcar
          (lambda (w)
            (let* ((sym (nth 0 w))
                   (lbl (nth 1 w))
                   (acc (nth 2 w))
                   (active (eq sym world)))
              (egaf-box
               :key (format "wtab-%s" sym) :id (cons 'world sym)
               :no-stretch t :height 28.0 :padding '(0 11)
               :direction 'row :gap 6.0 :align 'center
               :radius 999.0 :cursor 'hand :focusable t
               :bg (cond (active (if light-chrome "#181512" "#172238"))
                         (t nil))
               :border (when active (list 1.0 (if light-chrome "#181512" acc)))
               :hover (unless active
                        (list :bg (if light-chrome "#ded6c4" "#111a2c")))
               :on-click (lambda (_ev) (egaf-set app :world sym))
               (egaf-shape 'circle :width 6.0 :height 6.0 :r 3.0 :fill acc)
               (egaf-text lbl :size 11.5 :weight (if active 'bold 'normal)
                          :color (cond (active "#ffffff")
                                       (light-chrome "#292524")
                                       (t "#94a3b8"))
                          :ellipsis nil))))
          egaf--gallery-worlds)
         (egaf-box
          :key 'insp-btn :no-stretch t :height 28.0 :padding '(0 10)
          :direction 'row :gap 5.0 :align 'center :radius 6.0 :cursor 'hand
          :bg (if (egaf-app-inspector-enabled app) "#0284c7"
                (if light-chrome "#ded6c4" "#131c2e"))
          :on-click (lambda (_ev) (egaf-toggle-inspector app))
          (egaf-icon 'bug :size 12.0
                     :color (if (egaf-app-inspector-enabled app) "#ffffff"
                              (if light-chrome "#181512" "#94a3b8")))
          (egaf-text "F12" :size 10.5 :font "Menlo"
                     :color (if (egaf-app-inspector-enabled app) "#ffffff"
                              (if light-chrome "#181512" "#94a3b8"))
                     :ellipsis nil))))

      ;; Active Visual World Body (owns 100% of remaining viewport!)
      (pcase world
        ('chronicle  (egaf--render-world-chronicle app))
        ('bento      (egaf--render-world-bento app))
        ('cockpit    (egaf--render-world-cockpit app))
        ('primitives (egaf--render-world-primitives app st))
        (_           (egaf--render-world-aurora app))))

     ;; Global Focus-Trapped Portal Modal
     (egaf-ui-modal
      modal-open
      :title "Focus-Trapped Portal Dialog"
      :subtitle "Press TAB inside this dialog — focus stays trapped inside until closed."
      :on-close (lambda () (egaf-set app :modal-open nil))
      :body (egaf-vstack :gap 10.0
              (egaf-text
               "Hoisted via `egaf-portal' above all clips, transforms, and scroll containers with automatic focus restoration."
               :size 12.5 :color "#cbd5e1" :wrap t)
              (egaf-hstack :gap 8.0
                (egaf-ui-badge "L0 4-Corner SDF" :variant 'accent)
                (egaf-ui-badge "L2 Transitions" :variant 'success)
                (egaf-ui-badge "L4 Headless" :variant 'warning)))
      :footer (list
               (egaf-ui-button "Cancel" :key 'm-cancel :variant 'ghost
                               :on-click (lambda (_ev) (egaf-set app :modal-open nil)))
               (egaf-ui-button "Confirm" :key 'm-ok :variant 'cta
                               :on-click (lambda (_ev)
                                           (egaf-set app :modal-open nil)
                                           (egaf--gallery-show-toast app "Portal dialog confirmed" 'success)))))

     ;; Right-Click Portal Context Menu
     (egaf-ui-context-menu
      ctx-open (egaf-get app :ctx-x 300.0) (egaf-get app :ctx-y 300.0)
      (list (list "Jump to Aurora Glass"
                  (lambda (_ev) (egaf-set app :world 'aurora)) :icon 'sparkles)
            (list "Jump to Editorial Paper"
                  (lambda (_ev) (egaf-set app :world 'chronicle)) :icon 'layers)
            (list "Jump to Neo-Brutalist Bento"
                  (lambda (_ev) (egaf-set app :world 'bento)) :icon 'grid)
            (list "Toggle F12 Inspector"
                  (lambda (_ev) (egaf-toggle-inspector app)) :icon 'bug)
            'separator
            (list "Dismiss" #'ignore :icon 'close :danger t))
      :on-close (lambda () (egaf-set app :ctx-open nil)))

     ;; Floating Toast
     (egaf-ui-toast toast-vis toast-msg :variant toast-var
                    :on-dismiss (lambda () (egaf-set app :toast-visible nil))))))

(defvar-keymap egaf--gallery-mode-map
  :doc "Keymap for `egaf--gallery-mode'."
  :parent egaf-mode-map
  "1"        (lambda () (interactive) (when-let* ((a (egaf-buffer-app))) (egaf-set a :world 'aurora)))
  "2"        (lambda () (interactive) (when-let* ((a (egaf-buffer-app))) (egaf-set a :world 'chronicle)))
  "3"        (lambda () (interactive) (when-let* ((a (egaf-buffer-app))) (egaf-set a :world 'bento)))
  "4"        (lambda () (interactive) (when-let* ((a (egaf-buffer-app))) (egaf-set a :world 'cockpit)))
  "5"        (lambda () (interactive) (when-let* ((a (egaf-buffer-app))) (egaf-set a :world 'primitives)))
  "m"        (lambda () (interactive)
               (when-let* ((a (egaf-buffer-app)))
                 (egaf-set a :modal-open (not (egaf-get a :modal-open)))))
  "<escape>" (lambda () (interactive)
               (when-let* ((a (egaf-buffer-app)))
                 (cond
                  ((egaf-get a :ctx-open)   (egaf-set a :ctx-open nil))
                  ((egaf-get a :modal-open) (egaf-set a :modal-open nil))))))

(define-derived-mode egaf--gallery-mode egaf-mode "EGAF-Studio"
  "Internal major mode hosting `egaf-gallery'."
  :interactive nil)

(defun egaf-gallery ()
  "Open EGAF Studio showcasing 5 Web-class visual worlds and L0-L4 primitives."
  (interactive)
  (egaf--gallery-vlist-items)
  (let* ((buf (get-buffer-create "*egaf-gallery*"))
         (win (progn (pop-to-buffer-same-window buf) (selected-window))))
    (with-current-buffer buf
      (egaf--gallery-mode)
      (egaf-mount
       :buffer buf :window win
       :render #'egaf--gallery-render
       :palette egaf-default-palette
       :aesthetic egaf-default-aesthetic
       :state (list :world 'aurora
                    :aurora-query ""
                    :aurora-boost nil
                    :ed-night nil
                    :ed-font-size 16.0
                    :bento-vinyl t
                    :bento-acid nil
                    :cockpit-filter ""
                    :lab-brand "#38bdf8"
                    :lab-backend 'metal
                    :workspace-title "EGAF Universal Studio"
                    :tog-motion t
                    :chk-ime t
                    :modal-open nil
                    :ctx-open nil)
       :width 1180 :height 760))
    buf))

(provide 'egaf-gallery)
;;; egaf-gallery.el ends here
