;;; egaf-ui-overlays.el --- Shell bars, navigation, modals, drawers & overlays (`egaf-ui-*') -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Desktop/mobile shell chrome, navigation rails, Portal popovers, dropdowns,
;; context menus, confirmation dialogs, safe-area-aware toasts, drawers,
;; typography preset pickers, and centered omniboxes for EGAF (`egaf-ui-*').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf-signal)
(require 'egaf-nodejs)
(require 'egaf-style)
(require 'egaf-node)
(require 'egaf-component)
(require 'egaf-runtime)
(require 'egaf-popup)
(require 'egaf-headless)
(require 'egaf-ui-controls)

;;;; Desktop & Mobile Shell Bars (`egaf-ui-toolbar', `egaf-ui-scope-bar',
;;;; `egaf-ui-statusbar', `egaf-ui-sidebar-nav', `egaf-ui-bottom-nav', `egaf-ui-split-pane')

(cl-defun egaf-ui-toolbar (&key left center right (height 44.0) (padding '(0 14))
                                (breakpoint 760.0) key id style)
  "Create a responsive 3-slot desktop toolbar (`left', `center', `right')."
  (let* ((st (egaf-ui--st style))
         (vw (car (egaf-use-viewport)))
         (compact (and breakpoint (< vw (float breakpoint)) (or left right))))
    (if compact
        (egaf-vstack
         :key (or key 'egaf-toolbar) :id (or id 'egaf-toolbar)
         :width 'fill :padding '(6 10) :gap 6.0
         :bg (egaf-ui--tok st :surface)
         :border-bottom (list 1.0 (egaf-ui--tok st :border))
         (when center
           (egaf-hstack :key 'tb-c :width 'fill :min-height 30.0
                        :wrap t :row-gap 4.0
                        :align 'center :justify 'center
             center))
         (egaf-hstack :key 'tb-sub :width 'fill :min-height 28.0
                      :wrap t :gap 6.0 :row-gap 4.0
                      :align 'center
                      :justify (cond ((and left right) 'between)
                                     (right 'end)
                                     (t 'start))
           (when left
             (egaf-hstack :key 'tb-l :wrap t :gap 6.0 :row-gap 4.0 :align 'center left))
           (when right
             (egaf-hstack :key 'tb-r :wrap t :gap 6.0 :row-gap 4.0 :align 'center :justify 'end right))))
      (egaf-grid
       :key (or key 'egaf-toolbar) :id (or id 'egaf-toolbar)
       :cols '((:fr 1) auto (:fr 1))
       :gap 12.0
       :width 'fill :height height :padding padding
       :bg (egaf-ui--tok st :surface)
       :border-bottom (list 1.0 (egaf-ui--tok st :border))
       (egaf-hstack :key 'tb-l :width 'fill :height height
                    :gap 8.0 :align 'center :justify 'start :overflow 'hidden
         left)
       (egaf-hstack :key 'tb-c :height height
                    :gap 8.0 :align 'center :justify 'center
         center)
       (egaf-hstack :key 'tb-r :width 'fill :height height
                    :gap 8.0 :align 'center :justify 'end :overflow 'hidden
         right)))))

(cl-defun egaf-ui-scope-bar (&key left right (height 32.0) (padding '(3 14))
                                  key id style)
  "Create a secondary `32px' scope / filter / live-telemetry bar."
  (let ((st (egaf-ui--st style)))
    (egaf-hstack
     :key (or key 'egaf-scope-bar) :id (or id 'egaf-scope-bar)
     :width 'fill :min-height height :padding padding
     :wrap t :gap 10.0 :row-gap 4.0
     :align 'center :justify 'between
     :bg (egaf-ui--tok st :bg-subtle)
     :border-bottom (list 1.0 (egaf-ui--tok st :border-subtle))
     (when left
       (egaf-hstack :key 'sb-l :wrap t :gap 8.0 :row-gap 4.0 :align 'center left))
     (when right
       (egaf-hstack :key 'sb-r :wrap t :gap 10.0 :row-gap 4.0 :align 'center :flex-shrink 0.0 right)))))

(cl-defun egaf-ui-statusbar (&key left right (height 26.0) (padding '(0 14))
                                  key id style)
  "Create a compact bottom desktop status bar and register bottom safe inset."
  (let ((st (egaf-ui--st style))
        (app (egaf-use-app)))
    (when (egaf-app-p app)
      (setf (egaf-app-bottom-inset app)
            (max (float (or (egaf-app-bottom-inset app) 0.0))
                 (float height))))
    (egaf-hstack
     :key (or key 'egaf-statusbar) :id (or id 'egaf-statusbar)
     :width 'fill :height height :padding padding :gap 12.0
     :align 'center :justify 'between :overflow 'hidden
     :bg (egaf-ui--tok st :surface)
     :border-top (list 1.0 (egaf-ui--tok st :border))
     (egaf-hstack :key 'stb-l :flex 1.0 :gap 10.0 :align 'center :overflow 'hidden left)
     (egaf-hstack :key 'stb-r :gap 10.0 :align 'center :flex-shrink 0.0 right))))

(cl-defun egaf-ui-sidebar-nav (&key brand groups bind value on-change
                                    (width 204.0) (compact-below 760.0)
                                    hide-below
                                    bg border-color active-bg active-color
                                    footer (scroll-id 'egaf-sidebar-scroll)
                                    key id style)
  "Create a responsive left navigation rail supporting `:bind', icons, and thumbs."
  (let* ((need-vp (or (numberp hide-below) (numberp compact-below)))
         (vw (if need-vp (car (egaf-use-viewport)) 1000.0)))
    (unless (and (numberp hide-below) (< vw (float hide-below)))
      (let* ((st (egaf-ui--st style))
             (compact (or (eq compact-below t)
                          (and (numberp compact-below) (< vw (float compact-below)))))
             (eff-w (if compact 60.0 (float width)))
             (eff-bind (egaf-ui--resolve-bind bind))
             (cur-val (egaf-ui--bind-read eff-bind value))
             (rail-bg (or bg (egaf-ui--tok st :surface)))
             (rail-bd (or border-color (egaf-ui--tok st :border-subtle)))
             (act-bg (or active-bg (egaf-ui--tok st :accent)))
             (act-fg (or active-color "#ffffff"))
             (num-fnt (egaf-ui--num-font st))
             (hov-bg (egaf-color-alpha (egaf-ui--tok st :text) 0.055)))
        (egaf-vstack
         :key (or key id 'egaf-sidebar-nav) :id id
         :width eff-w :height 'fill :flex-shrink 0.0
         :bg rail-bg :border-right (list 1.0 rail-bd)
         :dom (list :role 'nav
                    :items
                    (cl-loop
                     for grp in groups
                     append
                     (cl-loop
                      for it in (plist-get grp :items)
                      for sym = (nth 0 it)
                      for lbl = (nth 1 it)
                      for badge = (plist-get (nthcdr 2 it) :badge)
                      collect
                      (let ((target sym))
                        (list :id sym
                              :label (if badge (format "%s (%s)" lbl badge) lbl)
                              :active (equal sym cur-val)
                              :on-activate
                              (lambda ()
                                (egaf-ui--bind-write eff-bind on-change target)))))))
         (when brand
           (egaf-box :width 'fill :padding (if compact '(14 10 10 10) '(16 16 12 18))
                     :align (if compact 'center 'start)
             brand))
         (egaf-scroll
          :key (format "%s-sc" (or key scroll-id)) :scroll-id scroll-id
          :width 'fill :flex 1.0 :padding (if compact '(4 8 12 8) '(4 12 12 12))
          (egaf-vstack :width 'fill :gap 12.0
            (cl-loop
             for gidx from 0
             for grp in groups
             for gtitle = (plist-get grp :title)
             for gright = (plist-get grp :right)
             for gitems = (plist-get grp :items)
             when gitems collect
             (egaf-vstack :key (format "navg-%d" gidx) :width 'fill :gap 2.0
               (when (and (> gidx 0) (not compact))
                 (egaf-box :width 'fill :padding '(2 6 6 6)
                   (egaf-divider :color rail-bd)))
               (when (and gtitle (not compact))
                 (egaf-hstack :width 'fill :padding '(2 8 4 8)
                              :align 'center :justify 'between
                   (egaf-text gtitle :size 11.5 :weight 'medium
                              :color (egaf-ui--tok st :text-muted) :ellipsis t)
                   gright))
               (cl-loop
                for it in gitems
                for sym = (nth 0 it)
                for lbl = (nth 1 it)
                for rest = (nthcdr 2 it)
                for ico = (plist-get rest :icon)
                for thumb = (plist-get rest :thumb)
                for badge = (plist-get rest :badge)
                for dot = (plist-get rest :dot)
                for is-act = (equal sym cur-val)
                collect
                (let ((target sym))
                  (egaf-hstack
                   :key (format "navi-%s" sym)
                   :id (if (and id (symbolp id) (symbolp sym))
                           (intern (format "%s-%s" id sym))
                         (cons 'nav sym))
                   :width 'fill
                   :height (if thumb 44.0 36.0)
                   :padding (if compact '(0 0) (if thumb '(0 8) '(0 12)))
                   :gap 10.0 :align 'center
                   :justify (if compact 'center 'start)
                   :radius 8.0 :overflow 'hidden
                   :bg (if is-act act-bg nil)
                   :tooltip (when compact lbl)
                   :cursor 'hand :focusable t
                   :hover-style (unless is-act (list :bg hov-bg))
                   :on-click (lambda (_ev)
                               (egaf-ui--bind-write eff-bind on-change target))
                   (cond
                    (thumb
                     (egaf-image thumb :width 30.0 :height 30.0 :radius 6.0
                                 :fallback-bg (egaf-ui--tok st :surface-2)
                                 :fallback-icon 'music))
                    (ico
                     (egaf-icon ico :size 16.0
                                :color (if is-act act-fg (egaf-ui--tok st :text-secondary)))))
                   (unless compact
                     (egaf-text lbl :flex 1.0 :size 13.0
                                :weight (if is-act 'medium 'normal)
                                :color (if is-act act-fg (egaf-ui--tok st :text))
                                :ellipsis t))
                   (when (and (not compact) badge)
                     (egaf-text (format "%s" badge) :size 10.5 :font num-fnt
                                :color (if is-act act-fg (egaf-ui--tok st :text-muted))
                                :ellipsis nil))
                   (when (and (not compact) dot)
                     (egaf-shape 'circle :width 6.0 :height 6.0 :r 3.0
                                 :fill (if (stringp dot) dot (egaf-ui--tok st :danger)))))))))))
         (when (and footer (not compact))
           (egaf-box :width 'fill :padding '(8 12) :border-top (list 1.0 rail-bd)
             footer)))))))

(cl-defun egaf-ui-bottom-nav (items &key bind value on-change
                                    (height 50.0) bg border-color active-color
                                    (safe-inset 0.0)
                                    key id style)
  "Create a bottom tab navigation bar and automatically raise toast safe inset."
  (let* ((st (egaf-ui--st style))
         (app (egaf-use-app))
         (eff-bind (egaf-ui--resolve-bind bind))
         (cur-val (egaf-ui--bind-read eff-bind value))
         (bar-bg (or bg (egaf-ui--tok st :surface)))
         (bar-bd (or border-color (egaf-ui--tok st :border-subtle)))
         (act-col (or active-color (egaf-ui--tok st :accent)))
         (idle-col (egaf-ui--tok st :text-muted))
         (hov-bg (egaf-color-alpha (egaf-ui--tok st :text) 0.05)))
    (when (egaf-app-p app)
      (setf (egaf-app-bottom-inset app)
            (max (float (or (egaf-app-bottom-inset app) 0.0))
                 (+ (float height) (float (or safe-inset 0.0))))))
    (egaf-hstack
     :key (or key id 'egaf-bottom-nav) :id id
     :width 'fill :height (float height) :flex-shrink 0.0
     :padding '(4 6) :gap 2.0 :align 'center :justify 'around
     :bg bar-bg :border-top (list 1.0 bar-bd)
     (cl-loop for item in items
              for sym = (nth 0 item)
              for lbl = (nth 1 item)
              for rest = (nthcdr 2 item)
              for ico = (plist-get rest :icon)
              for click-override = (plist-get rest :on-click)
              for is-act = (equal sym cur-val)
              collect
              (let ((target sym)
                    (cb click-override))
                (egaf-vstack
                 :key (format "bnav-%s" sym)
                 :id (if (and id (symbolp id))
                         (intern (format "%s-%s" id sym))
                       (cons 'bnav sym))
                 :flex 1.0 :height (- (float height) 8.0) :gap 2.0
                 :align 'center :justify 'center :radius 8.0 :cursor 'hand
                 :hover-style (list :bg hov-bg)
                 :on-click (lambda (ev)
                             (if (functionp cb)
                                 (funcall cb ev)
                               (egaf-ui--bind-write eff-bind on-change target)))
                 (when ico
                   (egaf-icon ico :size 16.0
                              :color (if is-act act-col idle-col)))
                 (egaf-text lbl :size 10.0
                            :weight (if is-act 'bold 'normal)
                            :color (if is-act act-col idle-col)
                            :ellipsis nil)))))))

(cl-defun egaf-ui-split-pane (left right &key (ratio 0.25) ratio-model
                                   (orientation 'horizontal) (resizable t)
                                   key id style)
  "Create a live-draggable two-pane split container separating LEFT and RIGHT."
  (let* ((st (egaf-ui--st style))
         (r (max 0.12 (min 0.88 (float ratio)))))
    (if resizable
        (egaf-headless-split
         :key (or key id 'split) :id id
         :left left :right right
         :initial-ratio r :ratio-model ratio-model
         :orientation orientation
         :handle-size 7.0
         :render-handle
         (lambda (scope)
           (let ((hov (plist-get scope :hovered))
                 (horiz (eq orientation 'horizontal)))
             (egaf-box :width 'fill :height 'fill :align 'center :justify 'center
                       :bg (if hov (egaf-ui--tok st :accent-soft) (egaf-ui--tok st :bg-subtle))
                       :border-left (when horiz (list 1.0 (egaf-ui--tok st :border)))
                       :border-right (when horiz (list 1.0 (egaf-ui--tok st :border)))
                       :border-top (unless horiz (list 1.0 (egaf-ui--tok st :border)))
                       :border-bottom (unless horiz (list 1.0 (egaf-ui--tok st :border)))
               (egaf-box :width (if horiz 2.0 28.0) :height (if horiz 28.0 2.0)
                         :radius 2.0
                         :bg (if hov (egaf-ui--tok st :accent) (egaf-ui--tok st :border-strong)))))))
      (if (eq orientation 'vertical)
          (egaf-vstack :key key :id id :width 'fill :height 'fill
            (egaf-box :flex r :width 'fill left)
            (egaf-divider :orientation 'horizontal :color (egaf-ui--tok st :border))
            (egaf-box :flex (- 1.0 r) :width 'fill right))
        (egaf-hstack :key key :id id :width 'fill :height 'fill
          (egaf-box :flex r :height 'fill left)
          (egaf-divider :orientation 'vertical :color (egaf-ui--tok st :border))
          (egaf-box :flex (- 1.0 r) :height 'fill right))))))

;;;; Dropdowns, Popovers, Menus & Typography Switcher

(egaf-defcomponent egaf-ui-dropdown (&key items value bind placeholder (width 220.0)
                                          on-change key id)
  "Stateful dropdown select backed by local signal and top-level `egaf-portal'."
  (let* ((st (egaf-use-style))
         (eff-bind (egaf-ui--resolve-bind bind))
         (cur-val (egaf-ui--bind-read eff-bind value))
         (open-sig (egaf-use-signal :open nil))
         (open (egaf-sig-get open-sig))
         (anchor-id (or id (intern (format "dd-anchor-%s" (or key "default")))))
         (rad (float (or (egaf-ui--tok st :radius-control) 8.0)))
         (bw (float (or (egaf-ui--tok st :border-width) 1.0)))
         (norm-items (mapcar #'egaf-ui--option-parts items))
         (cur-item (cl-find cur-val norm-items :key #'car :test #'equal))
         (cur-lbl (if cur-item (nth 1 cur-item) (or placeholder "Select…"))))
    (egaf-box :key (or key id 'dd)
      (egaf-hstack
       :id anchor-id :width width :height 34.0 :padding '(0 12) :gap 8.0
       :align 'center :justify 'between
       :bg (egaf-ui--tok st :input-bg)
       :border (if open (egaf-ui--tok st :border-focus) (egaf-ui--tok st :border))
       :border-width bw :radius rad
       :cursor 'hand :focusable t
       :hover-style (list :bg (egaf-ui--tok st :surface-hover)
                          :border (egaf-ui--tok st :border-strong))
       :on-click (lambda (_ev) (egaf-sig-update open-sig #'not))
       (egaf-text cur-lbl :flex 1.0 :size 12.5
                  :color (if cur-item (egaf-ui--tok st :text)
                           (egaf-ui--tok st :text-subtle))
                  :ellipsis t)
       (egaf-icon (if open 'chevron-up 'chevron-down)
                  :size 12.0 :color (egaf-ui--tok st :text-muted)))
      (when open
        (egaf-portal
         :key (format "%s-menu" anchor-id)
         :anchor anchor-id :placement 'bottom-start :offset 6.0 :flip t
         :z 140
         :on-dismiss (lambda (_ev) (egaf-sig-set open-sig nil))
         (egaf-vstack
          :width width :padding 5.0 :gap 2.0
          :bg (egaf-ui--tok st :surface-elevated)
          :border (egaf-ui--tok st :border-strong) :border-width bw :radius rad
          :shadow (or (egaf-ui--tok st :shadow-popover) 'md)
          :on-click #'ignore
          (mapcar
           (lambda (it)
             (let* ((val (nth 0 it))
                    (lbl (nth 1 it))
                    (desc (nth 2 it))
                    (is-sel (equal val cur-val)))
               (egaf-hstack
                :key (format "opt-%s" val)
                :width 'fill :padding '(7 10) :gap 8.0 :align 'center
                :radius (max 0.0 (- rad 2.0))
                :bg (if is-sel (egaf-ui--tok st :accent-soft) nil)
                :cursor 'hand
                :hover-style (list :bg (if is-sel (egaf-ui--tok st :accent-soft)
                                         (egaf-ui--tok st :surface-hover)))
                :on-click (lambda (_ev)
                            (egaf-sig-set open-sig nil)
                            (egaf-ui--bind-write eff-bind on-change val))
                (egaf-vstack :flex 1.0 :gap 1.0
                  (egaf-text lbl :size 12.5
                             :weight (if is-sel 'bold 'normal)
                             :color (if is-sel (egaf-ui--tok st :accent)
                                      (egaf-ui--tok st :text)))
                  (when desc
                    (egaf-text desc :size 10.5
                               :color (egaf-ui--tok st :text-muted))))
                (when is-sel
                  (egaf-icon 'check :size 12.0 :color (egaf-ui--tok st :accent))))))
           norm-items)))))))

(cl-defun egaf-ui-popover (open &key anchor (placement 'bottom-start) (offset 6.0)
                                (width 320.0) (z 155) (flip t) (dismiss-on-outside t)
                                on-dismiss body key id style)
  "Render an anchored elevated popover card via `egaf-portal' when OPEN is true."
  (when open
    (let* ((st (egaf-ui--st style))
           (vw (car (egaf-use-viewport)))
           (eff-w (min (float width) (max 220.0 (- vw 20.0))))
           (rad (float (or (egaf-ui--tok st :radius-card) 12.0)))
           (bw (float (or (egaf-ui--tok st :border-width) 1.0))))
      (egaf-portal
       :key (or key id 'egaf-popover)
       :anchor anchor :placement placement :offset (float offset) :flip flip :z z
       :pointer-events (unless dismiss-on-outside 'box-none)
       :on-dismiss (when (and dismiss-on-outside (functionp on-dismiss))
                     (lambda (_ev) (funcall on-dismiss)))
       (egaf-vstack
        :key (format "%s-card" (or key id 'pop)) :id id
        :width eff-w :padding 10.0 :gap 8.0
        :bg (egaf-ui--tok st :surface-elevated)
        :border (egaf-ui--tok st :border-strong) :border-width bw :radius rad
        :shadow (or (egaf-ui--tok st :shadow-popover) 'md)
        :on-click #'ignore
        body)))))

(cl-defun egaf-ui-context-menu (open x y items &key on-close key style)
  "Render a Portal floating context menu at viewport (X, Y) when OPEN is true."
  (when open
    (let* ((st (egaf-ui--st style))
           (rad (float (or (egaf-ui--tok st :radius-control) 8.0)))
           (bw (float (or (egaf-ui--tok st :border-width) 1.0))))
      (egaf-portal
       :key (or key 'context-menu) :x x :y y :z 160
       :on-dismiss (lambda (_ev) (when (functionp on-close) (funcall on-close)))
       (egaf-vstack
        :width 200.0 :padding 5.0 :gap 2.0
        :bg (egaf-ui--tok st :surface-elevated)
        :border (egaf-ui--tok st :border-strong) :border-width bw :radius rad
        :shadow (or (egaf-ui--tok st :shadow-popover) 'md)
        :on-click #'ignore
        (cl-loop for idx from 0
                 for item in items
                 collect
                 (if (eq item 'separator)
                     (egaf-divider :key (format "sep-%d" idx)
                                   :color (egaf-ui--tok st :border-subtle))
                   (let* ((lbl (nth 0 item))
                          (cb (nth 1 item))
                          (rest (nthcdr 2 item))
                          (ico (plist-get rest :icon))
                          (danger (plist-get rest :danger))
                          (fg (if danger (egaf-ui--tok st :danger)
                                (egaf-ui--tok st :text))))
                     (egaf-hstack
                      :key (format "cm-%d" idx) :width 'fill :padding '(7 10)
                      :gap 8.0 :align 'center :radius (max 0.0 (- rad 2.0))
                      :cursor 'hand
                      :hover-style (list :bg (if danger (egaf-ui--tok st :danger-soft)
                                               (egaf-ui--tok st :surface-hover)))
                      :on-click (lambda (ev)
                                  (when (functionp on-close) (funcall on-close))
                                  (when (functionp cb) (funcall cb ev)))
                      (when ico (egaf-icon ico :size 13.0 :color fg))
                      (egaf-text lbl :flex 1.0 :size 12.0 :color fg))))))))))

;;;; Tooltip Renderer & Imperative Overlay Components (`egaf-ui-notify',
;;;; `egaf-ui-confirm', `egaf-ui-popup-menu')

(defun egaf-ui--render-styled-tooltip (txt rect style vw vh)
  "Render styled hover tooltip pill for TXT near RECT using STYLE."
  (let* ((rad (float (or (plist-get style :radius-control) 8.0)))
         (bw (float (or (plist-get style :border-width) 1.0)))
         (tw (+ 18.0 (float (or (plist-get (egfx-measure-text
                                            txt :size 11.5
                                            :font (plist-get style :font-sans)
                                            :weight 'medium)
                                           :width)
                                80.0))))
         (th 24.0)
         (tx (max 8.0 (min (- vw tw 8.0)
                           (+ (nth 0 rect) (* 0.5 (- (nth 2 rect) tw))))))
         (below-y (+ (nth 1 rect) (nth 3 rect) 6.0))
         (ty (if (> (+ below-y th 8.0) vh)
                 (max 8.0 (- (nth 1 rect) th 6.0))
               below-y)))
    (egaf-portal
     :key "egaf-rt-tooltip" :x tx :y ty :z 285 :pointer-events 'none
     (egaf-box :width tw :height th :padding '(0 9)
               :align 'center :justify 'center
               :bg (plist-get style :surface-elevated)
               :border (plist-get style :border-strong) :border-width bw
               :radius (min 6.0 rad)
               :shadow (list :blur 10.0 :dy 3.0 :color (plist-get style :shadow-md))
       (egaf-text txt :size 11.5 :weight 'medium
                  :color (plist-get style :text) :ellipsis nil)))))

(setq egaf-tooltip-render-function #'egaf-ui--render-styled-tooltip)

(cl-defun egaf-ui-notify (app message &key (variant 'info) (duration 2.4)
                              icon (placement 'bottom-right) bottom-offset)
  "Display a non-blocking floating toast MESSAGE on APP for DURATION seconds.
Automatically raises bottom offset clear of any mounted `egaf-ui-bottom-nav'
or `egaf-ui-statusbar' when BOTTOM-OFFSET is omitted."
  (let ((a (or app (egaf-buffer-app))))
    (when (and a (egaf-live-p a) (stringp message) (not (string-empty-p message)))
      (let ((tag (or (egaf-app-name a) "egaf"))
            (eff-bottom (float (or bottom-offset
                                   (+ 18.0 (float (or (egaf-app-bottom-inset a) 0.0)))))))
        (if (egaf-headless-p a)
            (unless noninteractive
              (message "[%s] %s" tag message))
          (when (and (not noninteractive)
                     (display-graphic-p)
                     (buffer-live-p (egaf-app-buffer a))
                     (null (get-buffer-window (egaf-app-buffer a) t)))
            (message "[%s] %s" tag message))
          (egaf-overlay-set
           a :toast
           (lambda (style vw vh)
             (let* ((rad (float (or (plist-get style :radius-control) 8.0)))
                    (bw (float (or (plist-get style :border-width) 1.0)))
                    (accent (pcase variant
                              ('success (plist-get style :success))
                              ('warning (plist-get style :warning))
                              ('danger  (plist-get style :danger))
                              (_        (plist-get style :accent))))
                    (tw (min (- vw 36.0)
                             (+ 48.0
                                (float (or (plist-get (egfx-measure-text
                                                       message :size 12.0
                                                       :font (plist-get style :font-sans)
                                                       :weight 'medium)
                                                      :width)
                                           140.0)))))
                    (th 36.0)
                    (tx (pcase placement
                          ((or 'top-center 'bottom-center)
                           (max 18.0 (* 0.5 (- vw tw))))
                          (_ (max 18.0 (- vw tw 18.0)))))
                    (ty (pcase placement
                          ((or 'top-center 'top-right) 14.0)
                          (_ (max 14.0 (- vh th eff-bottom))))))
               (egaf-portal
                :key "egaf-rt-toast" :x tx :y ty :z 300
                (egaf-hstack
                 :key "egaf-rt-toast-box"
                 :padding '(8 13) :gap 8.0 :align 'center
                 :bg (plist-get style :surface-elevated)
                 :border (plist-get style :border-strong) :border-width bw
                 :radius rad
                 :shadow (list :blur 16.0 :dy 4.0 :color (plist-get style :shadow-md))
                 :cursor 'hand
                 :on-click (lambda (_ev) (egaf-overlay-clear a :toast))
                 (egaf-icon (or icon (pcase variant
                                       ('success 'check)
                                       ('warning 'warning)
                                       ('danger  'close)
                                       (_        'sparkles)))
                            :size 13.0 :color accent)
                 (egaf-text message :size 12.0 :weight 'medium
                            :color (plist-get style :text) :ellipsis nil)))))
           :duration duration)))))
  message)

(defun egaf-ui--apply-cb (fn &rest args)
  "Invoke callback FN adaptively up to its maximum declared arity."
  (when (functionp fn)
    (let* ((ar (func-arity fn))
           (max-n (cdr ar)))
      (apply fn (if (and (integerp max-n) (< max-n (length args)))
                    (seq-take args max-n)
                  args)))))

(cl-defun egaf-ui-confirm (app &key title subtitle
                               (confirm-label "Confirm")
                               (cancel-label "Cancel")
                               danger extra-buttons on-confirm on-cancel)
  "Open a focus-trapped confirmation dialog on APP via `egaf-overlay-set'."
  (let ((a (or app (egaf-buffer-app))))
    (when (and a (egaf-live-p a))
      (let ((close-cancel (lambda (&optional ev)
                            (egaf-overlay-clear a :confirm)
                            (egaf-ui--apply-cb on-cancel ev))))
        (egaf-overlay-set
         a :confirm
         (lambda (style vw _vh)
           (let ((bw (float (or (plist-get style :border-width) 1.0)))
                 (card-w (min 420.0 (max 240.0 (- vw 32.0)))))
             (egaf-portal
              :key "egaf-rt-confirm" :placement 'center :z 250
              :backdrop (if (and (egaf-app-p a)
                                 (plist-member (egaf-app-style-overrides a) :scrim))
                            (plist-get style :scrim)
                          (egaf--resolve-scrim (plist-get style :scrim)
                                               (plist-get style :dark)))
              :focus-trap t
              :on-dismiss close-cancel
              (egaf-vstack
               :key "egaf-rt-confirm-card" :width card-w :padding 20.0 :gap 14.0
               :bg (plist-get style :surface-elevated)
               :border (plist-get style :border-strong) :border-width bw
               :radius (float (or (plist-get style :radius-xl) 12.0))
               :shadow (list :blur 24.0 :dy 8.0 :color (plist-get style :shadow-lg))
               :on-click #'ignore
               (egaf-vstack :gap 4.0 :width 'fill
                 (egaf-text (or title "Confirm Action") :size 15.0 :weight 'bold
                            :color (plist-get style :text))
                 (when subtitle
                   (egaf-text subtitle :size 12.0 :wrap t
                              :color (plist-get style :text-muted))))
               (egaf-hstack :width 'fill :justify 'end :gap 8.0 :wrap t
                            :padding '(4 0 0 0)
                 (egaf-ui-button cancel-label :key 'rt-cfm-cancel :id 'egaf-confirm-cancel
                                 :size 'sm :style style :on-click close-cancel)
                 (cl-loop for eidx from 0
                          for eb in extra-buttons
                          for elbl = (nth 0 eb)
                          for ecb = (nth 1 eb)
                          collect
                          (egaf-ui-button
                           elbl :key (format "rt-cfm-ex-%d" eidx)
                           :id (intern (format "egaf-confirm-extra-%d" eidx))
                           :size 'sm :style style
                           :on-click (lambda (ev)
                                       (egaf-overlay-clear a :confirm)
                                       (egaf-ui--apply-cb ecb ev))))
                 (egaf-ui-button confirm-label :key 'rt-cfm-ok :id 'egaf-confirm-ok
                                 :size 'sm :variant (if danger 'danger 'primary)
                                 :style style
                                 :on-click (lambda (ev)
                                             (egaf-overlay-clear a :confirm)
                                             (egaf-ui--apply-cb on-confirm ev))))))))
         :on-dismiss on-cancel))))
  t)

(defun egaf-ui-popup-menu (app event-or-xy items)
  "Open a Portal context menu on APP at EVENT-OR-XY via `egaf-overlay-set'."
  (let ((a (or app (egaf-buffer-app))))
    (when (and a (egaf-live-p a) items)
      (let ((x (cond ((and (consp event-or-xy) (keywordp (car event-or-xy)))
                      (float (or (plist-get event-or-xy :x) 24.0)))
                     ((and (consp event-or-xy) (numberp (car event-or-xy)))
                      (float (car event-or-xy)))
                     (t 24.0)))
            (y (cond ((and (consp event-or-xy) (keywordp (car event-or-xy)))
                      (float (or (plist-get event-or-xy :y) 24.0)))
                     ((and (consp event-or-xy) (consp (cdr event-or-xy)))
                      (float (cadr event-or-xy)))
                     ((and (consp event-or-xy) (numberp (cdr event-or-xy)))
                      (float (cdr event-or-xy)))
                     (t 24.0))))
        (egaf-overlay-clear a :tooltip)
        (egaf-overlay-set
         a :popup
         (lambda (style vw vh)
           (let* ((rad (float (or (plist-get style :radius-control) 8.0)))
                  (bw (float (or (plist-get style :border-width) 1.0)))
                  (mw (min 240.0 (max 164.0 (- (float vw) 16.0))))
                  (est-h (+ 14.0 (* 28.0 (float (length items)))))
                  (px (max 8.0 (min (- (float vw) mw 8.0) x)))
                  (py (max 8.0 (min (- (float vh) est-h 8.0) y))))
             (egaf-portal
              :key "egaf-rt-popup" :x px :y py :z 270
              :on-dismiss (lambda (_ev) (egaf-overlay-clear a :popup))
              (egaf-vstack
               :width mw :padding 5.0 :gap 2.0
               :bg (plist-get style :surface-elevated)
               :border (plist-get style :border-strong) :border-width bw :radius rad
               :shadow (list :blur 18.0 :dy 6.0 :color (plist-get style :shadow-md))
               :on-click #'ignore
               (cl-loop for idx from 0
                        for item in items
                        collect
                        (if (eq item 'separator)
                            (egaf-divider :key (format "rt-sep-%d" idx)
                                          :color (plist-get style :border-subtle))
                          (let* ((lbl (nth 0 item))
                                 (cb (nth 1 item))
                                 (rest (nthcdr 2 item))
                                 (ico (plist-get rest :icon))
                                 (danger (plist-get rest :danger))
                                 (sc (plist-get rest :shortcut))
                                 (fg (if danger (plist-get style :danger)
                                       (plist-get style :text))))
                            (egaf-hstack
                             :key (format "rt-cm-%d" idx)
                             :id (intern (format "egaf-popup-item-%d" idx))
                             :width 'fill :padding '(6 10)
                             :gap 8.0 :align 'center :radius (max 0.0 (- rad 2.0))
                             :cursor 'hand
                             :hover (list :bg (if danger (plist-get style :danger-soft)
                                                (plist-get style :surface-hover)))
                             :on-click (lambda (ev)
                                         (egaf-overlay-clear a :popup)
                                         (egaf-ui--apply-cb cb ev))
                             (when ico (egaf-icon ico :size 13.0 :color fg))
                             (egaf-text lbl :flex 1.0 :size 12.0 :color fg :ellipsis t)
                             (when sc
                               (egaf-text sc :size 11.0 :font (plist-get style :font-mono)
                                          :color (plist-get style :text-subtle)
                                          :ellipsis nil))))))))))
         :on-dismiss nil))))
  t)

(cl-defun egaf-ui-typography-button (&key app presets (size 'xs) (variant 'ghost)
                                          (radius 999.0) (prefix "字 ")
                                          compact on-select tooltip key id style)
  "Create a drop-in typography switcher button opening a preset popup menu."
  (let* ((st (egaf-ui--st style))
         (target-app (or app (egaf-use-app) (egaf-buffer-app)))
         (entries (or presets egaf-typography-presets))
         (cur-id (or (egaf-ui--tok st :typography) 'system))
         (cur-pl (or (cdr (assq cur-id entries))
                     (egaf-typography-preset cur-id)))
         (cur-lbl (or (plist-get cur-pl :label) "字体"))
         (cur-hint (or (plist-get cur-pl :hint)
                       (plist-get cur-pl :desc)
                       ""))
         (btn-lbl (if compact
                      (string-trim (or prefix "字"))
                    (concat (or prefix "") cur-lbl))))
    (egaf-ui-button
     btn-lbl
     :key (or key id 'egaf-typography-btn)
     :id (or id 'egaf-typography-btn)
     :variant variant :size size :radius radius :style st
     :tooltip (or tooltip
                  (if (string-empty-p cur-hint)
                      (format "字体组合: %s" cur-lbl)
                    (format "字体组合: %s (%s)" cur-lbl cur-hint)))
     :on-click
     (lambda (ev)
       (when (and target-app (egaf-live-p target-app))
         (let ((menu-items
                (mapcar
                 (lambda (entry)
                   (let* ((pid (car entry))
                          (pl (cdr entry))
                          (lbl (or (plist-get pl :label) (symbol-name pid)))
                          (is-cur (eq pid cur-id)))
                     (list (format "%s%s" (if is-cur "✓ " "   ") lbl)
                           (lambda (_e)
                             (let ((src (egaf-app-typography-source target-app)))
                               (cond
                                ((keywordp src) (egaf-set target-app src pid))
                                ((egaf-ref-p src) (egaf-set-value src pid))
                                (t (egaf-set-typography target-app pid))))
                             (when (functionp on-select)
                               (funcall on-select pid lbl))))))
                 entries)))
           (egaf-ui-popup-menu target-app ev menu-items)))))))

;;;; Animated Modal, Toast, Slide-Over Drawer & Centered GPU Omnibox

(defvar egaf-ui--modal-shield-keymap
  (let ((km (make-sparse-keymap)))
    (cl-loop for ch from 32 to 126 do (define-key km (vector ch) #'ignore))
    km)
  "Keymap shielding background single-key shortcuts inside `egaf-ui-modal'.")

(egaf-defcomponent egaf-ui--modal-panel (&key open eff-w eff-pad rad bw title subtitle
                                              on-close body footer key style)
  "Animated mount & unmount transition shell for `egaf-ui-modal'."
  (let* ((app (egaf-use-app))
         (st (egaf-ui--st style))
         (mounted-sig (egaf-use-signal :mounted (not (null open))))
         (prog-sig (egaf-use-signal :prog (if open (if egaf-motion-enabled 0.0 1.0) 0.0)))
         (cache-cell (egaf-use-memo :cache nil (lambda () (list nil))))
         (gen-cell (egaf-use-memo :gen nil (lambda () (list 0))))
         (open-p (not (null open))))
    (when open-p
      (setcar cache-cell (list eff-w eff-pad rad bw title subtitle body footer)))
    (egaf-use-effect
     :modal-life (list open-p egaf-motion-enabled)
     (lambda ()
       (let ((my-gen (setcar gen-cell (1+ (car gen-cell)))))
         (if open-p
             (progn
               (egaf-sig-set mounted-sig t)
               (if (and egaf-motion-enabled app (egaf-live-p app))
                   (egaf-animate-signal app prog-sig 1.0 :kind 'tween
                                        :duration 0.15 :ease 'ease-out)
                 (egaf-sig-set prog-sig 1.0)))
           (when (egaf-sig-peek mounted-sig)
             (if (and egaf-motion-enabled app (egaf-live-p app))
                 (egaf-animate-signal
                  app prog-sig 0.0 :kind 'tween
                  :duration 0.14 :ease 'ease-in
                  :on-done (lambda (_v)
                             (when (= my-gen (car gen-cell))
                               (egaf-sig-set mounted-sig nil))))
               (egaf-sig-set prog-sig 0.0)
               (egaf-sig-set mounted-sig nil)))))
       nil))
    (let* ((show-p (if (not egaf-motion-enabled)
                       open-p
                     (or open-p (egaf-sig-get mounted-sig))))
           (snap (or (and open-p (list eff-w eff-pad rad bw title subtitle body footer))
                     (car cache-cell))))
      (when (and show-p snap)
        (let* ((p (float (or (egaf-sig-get prog-sig) (if open-p 1.0 0.0))))
               (sc (+ 0.96 (* 0.04 p)))
               (op (max 0.0 (min 1.0 p)))
               (c-w (nth 0 snap)) (c-pad (nth 1 snap))
               (c-rad (nth 2 snap)) (c-bw (nth 3 snap))
               (c-title (nth 4 snap)) (c-sub (nth 5 snap))
               (c-body (nth 6 snap)) (c-footer (nth 7 snap)))
          (egaf-portal
           :key (or key 'modal-root) :placement 'center :z 240
           :backdrop (when open-p
                       (if (and (egaf-app-p app)
                                (plist-member (egaf-app-style-overrides app) :scrim))
                           (egaf-ui--tok st :scrim)
                         (egaf--resolve-scrim (egaf-ui--tok st :scrim)
                                              (egaf-ui--tok st :dark))))
           :pointer-events (unless open-p 'none)
           :focus-trap open-p
           :on-dismiss (when open-p
                         (lambda (_ev) (when (functionp on-close) (funcall on-close))))
           (egaf-vstack :key 'modal-card :width c-w :padding c-pad :gap 12.0
                        :bg (egaf-ui--tok st :surface-elevated)
                        :border (egaf-ui--tok st :border-strong) :border-width c-bw
                        :radius c-rad
                        :shadow (egaf-ui--tok st :shadow-modal)
                        :opacity (if egaf-motion-enabled (max 0.05 op) 1.0)
                        :transform (when (and egaf-motion-enabled (< p 0.999))
                                     (list :scale sc))
                        :keymap (when open-p egaf-ui--modal-shield-keymap)
                        :on-click #'ignore
             (egaf-hstack :width 'fill :justify 'between :align 'center
               (egaf-vstack :gap 3.0 :flex 1.0
                 (when c-title
                   (egaf-text c-title :size 16.0 :weight 'bold :color (egaf-ui--tok st :text)))
                 (when c-sub
                   (egaf-text c-sub :size 12.0 :wrap t
                              :color (egaf-ui--tok st :text-muted))))
               (when on-close
                 (egaf-ui-icon-button 'close :size 28.0 :variant 'ghost
                                      :key 'modal-close :focusable nil :style st
                                      :on-click (lambda (_ev) (funcall on-close)))))
             (egaf-divider :color (egaf-ui--tok st :border-subtle))
             c-body
             (when c-footer
               (egaf-hstack :width 'fill :justify 'end :gap 8.0 :padding '(4 0 0 0)
                 c-footer)))))))))

(cl-defun egaf-ui-modal (open &key title subtitle (width 460.0) on-close
                              footer key body style)
  "Create a viewport-clamped Portal modal with Focus Trap when OPEN is true."
  (when (or open egaf-motion-enabled)
    (let* ((st (egaf-ui--st style))
           (vw (car (egaf-use-viewport)))
           (eff-w (min (float width) (max 248.0 (- vw 24.0))))
           (eff-pad (if (< vw 480.0) 14.0 20.0))
           (rad (float (or (egaf-ui--tok st :radius-xl) 14.0)))
           (bw (float (or (egaf-ui--tok st :card-border-width) 1.0))))
      (egaf-ui--modal-panel
       :key (format "%s-sh" (or key 'modal))
       :open (not (null open))
       :eff-w eff-w :eff-pad eff-pad :rad rad :bw bw
       :title title :subtitle subtitle :on-close on-close
       :body body :footer footer :style st))))

(cl-defun egaf-ui-toast (visible message &key (variant 'info) icon key
                                 on-dismiss style)
  "Create a declarative floating bottom-right toast banner when VISIBLE is true."
  (when (and visible (stringp message) (not (string-empty-p message)))
    (let* ((st (egaf-ui--st style))
           (app (egaf-use-app))
           (inset (float (or (and (egaf-app-p app) (egaf-app-bottom-inset app)) 0.0)))
           (rad (float (or (egaf-ui--tok st :radius-control) 10.0)))
           (bw (max 1.2 (float (or (egaf-ui--tok st :border-width) 1.2))))
           (accent (pcase variant
                     ('success (egaf-ui--tok st :success))
                     ('warning (egaf-ui--tok st :warning))
                     ('danger  (egaf-ui--tok st :danger))
                     (_        (egaf-ui--tok st :accent)))))
      (egaf-hstack :key (or key 'toast) :position 'absolute
                   :right 20.0 :bottom (+ 20.0 inset) :z 240
                   :padding '(10 14) :gap 10.0 :align 'center
                   :bg (egaf-ui--tok st :surface-elevated)
                   :border accent :border-width bw
                   :radius rad :shadow (or (egaf-ui--tok st :shadow-popover) 'md)
                   :cursor (when on-dismiss 'hand)
                   :on-click (when on-dismiss
                               (lambda (_ev) (funcall on-dismiss)))
        (egaf-icon (or icon (pcase variant
                              ('success 'check)
                              ('warning 'warning)
                              (_ 'sparkles)))
                   :size 14.0 :color accent)
        (egaf-text message :size 12.5 :weight 'medium
                   :color (egaf-ui--tok st :text) :ellipsis nil)))))

(egaf-defcomponent egaf-ui--drawer-panel (&key open side dw dh bd title subtitle
                                               header-right on-close body footer
                                               z key id style)
  "Animated slide-in & 0.14s slide-out panel shell for `egaf-ui-drawer'."
  (let* ((app (egaf-use-app))
         (st (egaf-ui--st style))
         (mounted-sig (egaf-use-signal :mounted (not (null open))))
         (prog-sig (egaf-use-signal :prog (if open (if egaf-motion-enabled 0.0 1.0) 0.0)))
         (cache-cell (egaf-use-memo :cache nil (lambda () (list nil))))
         (gen-cell (egaf-use-memo :gen nil (lambda () (list 0))))
         (open-p (not (null open))))
    (when open-p
      (setcar cache-cell (list side dw dh bd title subtitle header-right body footer)))
    (egaf-use-effect
     :drawer-life (list open-p egaf-motion-enabled)
     (lambda ()
       (let ((my-gen (setcar gen-cell (1+ (car gen-cell)))))
         (if open-p
             (progn
               (egaf-sig-set mounted-sig t)
               (if (and egaf-motion-enabled app (egaf-live-p app))
                   (egaf-animate-signal app prog-sig 1.0 :kind 'tween
                                        :duration 0.18 :ease 'ease-out)
                 (egaf-sig-set prog-sig 1.0)))
           (when (egaf-sig-peek mounted-sig)
             (if (and egaf-motion-enabled app (egaf-live-p app))
                 (egaf-animate-signal
                  app prog-sig 0.0 :kind 'tween
                  :duration 0.14 :ease 'ease-in
                  :on-done (lambda (_v)
                             (when (= my-gen (car gen-cell))
                               (egaf-sig-set mounted-sig nil))))
               (egaf-sig-set prog-sig 0.0)
               (egaf-sig-set mounted-sig nil)))))
       nil))
    (let* ((show-p (if (not egaf-motion-enabled)
                       open-p
                     (or open-p (egaf-sig-get mounted-sig))))
           (snap (or (and open-p (list side dw dh bd title subtitle header-right body footer))
                     (car cache-cell))))
      (when (and show-p snap)
        (let* ((c-side (nth 0 snap))
               (c-dw (min (float (nth 1 snap)) (float dw)))
               (c-dh (if (memq c-side '(right left))
                         (float dh)
                       (min (float (nth 2 snap)) (float dh))))
               (c-bd (nth 3 snap)) (c-title (nth 4 snap)) (c-sub (nth 5 snap))
               (c-hr (nth 6 snap)) (c-body (nth 7 snap)) (c-footer (nth 8 snap))
               (p (float (or (egaf-sig-get prog-sig) (if open-p 1.0 0.0))))
               (rem (- 1.0 p))
               (dx (pcase c-side ('right (* rem 56.0)) ('left (* rem -56.0)) (_ 0.0)))
               (dy (if (eq c-side 'bottom) (* rem 56.0) 0.0))
               (op (max 0.05 (min 1.0 p))))
          (egaf-portal
           :key (or key id 'egaf-drawer) :id id
           :placement c-side :z (or z 210)
           :backdrop (when open-p
                       (let ((sop (max 0.0 (min 1.0 (float (if (numberp egaf-scrim-opacity)
                                                               egaf-scrim-opacity
                                                             0.22))))))
                         (egaf-color-alpha "#000000" (* sop (max 0.0 p)))))
           :pointer-events (unless open-p 'none)
           :focus-trap open-p
           :on-dismiss (when open-p
                         (lambda (_ev) (when (functionp on-close) (funcall on-close))))
           (egaf-vstack
            :key (format "%s-panel" (or id 'drawer))
            :id (when (and id (symbolp id)) (intern (format "%s-panel" id)))
            :width c-dw :height c-dh
            :bg (egaf-ui--tok st :surface-elevated)
            :border-left (when (eq c-side 'right) c-bd)
            :border-right (when (eq c-side 'left) c-bd)
            :border-top (when (eq c-side 'bottom) c-bd)
            :shadow '(:blur 28.0 :dx -4.0 :color "#00000028")
            :opacity (if egaf-motion-enabled op 1.0)
            :transform (when (and egaf-motion-enabled (< p 0.999))
                         (list :tx dx :ty dy))
            :on-click #'ignore
            (when (or c-title c-hr on-close)
              (egaf-hstack :width 'fill :height 52.0 :padding '(0 16) :gap 10.0
                           :align 'center :justify 'between
                           :border-bottom (list 1.0 (egaf-ui--tok st :border-subtle))
                (egaf-hstack :gap 8.0 :align 'center :flex 1.0 :overflow 'hidden
                  (when c-title
                    (egaf-text c-title :size 15.0 :weight 'bold
                               :color (egaf-ui--tok st :text) :ellipsis t))
                  (when c-sub
                    (egaf-text c-sub :size 11.5 :font (egaf-ui--num-font st)
                               :color (egaf-ui--tok st :text-muted) :ellipsis nil)))
                (egaf-hstack :gap 8.0 :align 'center :flex-shrink 0.0
                  c-hr
                  (when on-close
                    (egaf-ui-icon-button 'close :size 26.0 :variant 'ghost :focusable nil :style st
                                         :id (when (and id (symbolp id))
                                               (intern (format "%s-close" id)))
                                         :on-click (lambda (_e) (funcall on-close)))))))
            (egaf-vstack :width 'fill :flex 1.0 :overflow 'hidden
              c-body)
            (when c-footer
              (egaf-box :width 'fill :padding '(10 16)
                        :border-top (list 1.0 (egaf-ui--tok st :border-subtle))
                c-footer)))))))))

(cl-defun egaf-ui-drawer (open &key (side 'right) (width 380.0) (height 380.0)
                               title subtitle header-right on-close
                               body footer (z 210) key id style)
  "Render a flush slide-over drawer overlay when OPEN is non-nil."
  (when (or open egaf-motion-enabled)
    (let* ((st (egaf-ui--st style))
           (vp (egaf-use-viewport))
           (vw (car vp))
           (vh (cdr vp))
           (horiz (memq side '(right left)))
           (dw (if horiz (min (float width) (max 240.0 (- vw 24.0))) vw))
           (dh (if horiz vh (min (float height) (max 200.0 (- vh 48.0)))))
           (bd (list 1.0 (egaf-ui--tok st :border))))
      (egaf-ui--drawer-panel
       :key (format "%s-sh" (or key id 'drawer))
       :open (not (null open))
       :side side :dw dw :dh dh :bd bd :z z
       :title title :subtitle subtitle :header-right header-right
       :on-close on-close :body body :footer footer :id id :style st))))

(cl-defun egaf-ui-omnibox-open (&key (name 'egaf-omnibox) host-app
                                     (initial-query "") items query-fn
                                     (debounce 0.08)
                                     (placeholder "Search…")
                                     (close-label "关闭")
                                     status-fn right-hint footer-hint
                                     (empty-text "No matching results")
                                     (searching-text "Searching…")
                                     (item-height 34.0)
                                     (width 652) (height 440) (top-ratio 0.13)
                                     palette aesthetic typography style-overrides
                                     render-item on-select extra-keys
                                     backend headless)
  "Open or toggle a centered GPU searchable picker (`egaf-popup') with auto-scroll."
  (let ((active (egaf-popup-active)))
    (if (and active (eq (egaf-popup-name active) name))
        (egaf-popup-close active)
      (let* ((src-win (or (and (egaf-live-p host-app)
                               (get-buffer-window (egaf-app-buffer host-app) t))
                          (selected-window)))
             (eff-pal (or palette
                          (and (egaf-live-p host-app)
                               (egaf-style-get (egaf-style host-app) :palette))
                          'emacs))
             (eff-aes (or aesthetic
                          (and (egaf-live-p host-app)
                               (egaf-style-get (egaf-style host-app) :aesthetic))
                          'modern))
             (eff-typo (or typography
                           (and (egaf-live-p host-app)
                                (egaf-style-get (egaf-style host-app) :typography))))
             (eff-ovr (or style-overrides
                          (and (egaf-live-p host-app)
                               (egaf-app-style-overrides host-app))))
             (eff-hl (or headless (and (egaf-live-p host-app) (egaf-headless-p host-app))))
             (mock-p (or (eq backend 'mock) (eq egfx-default-backend 'mock) eff-hl))
             (init-q (string-trim (or initial-query "")))
             (seed-items (if (functionp items) (funcall items) items))
             (input-sym (intern (format "%s-input" name)))
             (scroll-sym (intern (format "%s-scroll" name)))
             (timer-box (list nil))
             (seq-box (list 0))
             (popup-box (list nil))
             (run-query nil)
             (commit-pick nil))
        (setq run-query
              (lambda (raw-q)
                (let* ((papp (and (car popup-box) (egaf-popup-app (car popup-box))))
                       (q (string-trim (or raw-q "")))
                       (req-id (cl-incf (car seq-box))))
                  (when (timerp (car timer-box))
                    (cancel-timer (car timer-box))
                    (setcar timer-box nil))
                  (when (and papp (egaf-live-p papp))
                    (cond
                     ((not (functionp query-fn))
                      (egaf-batch
                        (egaf-set papp :searching nil)
                        (egaf-set papp :selected-idx 0)
                        (egaf-set papp :items
                                  (if (functionp items) (funcall items) items))))
                     ((and (string-empty-p q) seed-items)
                      (egaf-batch
                        (egaf-set papp :searching nil)
                        (egaf-set papp :selected-idx 0)
                        (egaf-set papp :items
                                  (if (functionp items) (funcall items) seed-items))))
                     (t
                      (let ((fire
                             (lambda ()
                               (setcar timer-box nil)
                               (when (egaf-live-p papp)
                                 (egaf-set papp :searching t)
                                 (funcall query-fn q
                                          (lambda (res)
                                            (when (and (= req-id (car seq-box))
                                                       (egaf-live-p papp))
                                              (egaf-batch
                                                (egaf-set papp :searching nil)
                                                (egaf-set papp :selected-idx 0)
                                                (egaf-set papp :items res)))))))))
                        (if (or mock-p (<= (or debounce 0.0) 0.0))
                            (funcall fire)
                          (egaf-set papp :searching t)
                          (setcar timer-box (run-at-time debounce nil fire))))))))))
        (setq commit-pick
              (lambda (&optional mode explicit-row)
                (let* ((pop (car popup-box))
                       (papp (and pop (egaf-popup-app pop)))
                       (q (and papp (string-trim (or (egaf-untracked (egaf-get papp :query)) ""))))
                       (cur-items (and papp (egaf-untracked (egaf-get papp :items))))
                       (idx (if papp (egaf-untracked (egaf-get papp :selected-idx 0)) 0))
                       (row (or explicit-row
                                (and cur-items
                                     (nth (min (1- (length cur-items)) (max 0 idx)) cur-items)))))
                  (when (and pop (egaf-popup-live-p pop))
                    (egaf-popup-close pop))
                  (egaf-ui--apply-cb on-select row q mode))))
        (let ((pop
               (egaf-popup-open
                :name name
                :scrim-app host-app
                :palette eff-pal
                :aesthetic eff-aes
                :typography eff-typo
                :style-overrides eff-ovr
                :placement 'top-center
                :top-ratio top-ratio
                :anchor-window src-win
                :width width
                :height height
                :backend backend
                :headless eff-hl
                :input-id input-sym
                :state (list :query init-q
                             :items seed-items
                             :selected-idx 0
                             :searching nil)
                :on-close
                (lambda (_p _abort)
                  (when (timerp (car timer-box))
                    (cancel-timer (car timer-box))
                    (setcar timer-box nil)))
                :keymap
                (lambda (papp popup)
                  (let ((km (make-sparse-keymap))
                        (step-sel
                         (lambda (delta)
                           (let* ((n (length (egaf-untracked (egaf-get papp :items))))
                                  (cur (egaf-untracked (egaf-get papp :selected-idx 0))))
                             (when (> n 0)
                               (egaf-set papp :selected-idx
                                         (min (1- n) (max 0 (+ cur delta)))))))))
                    (dolist (k '("<down>" "<kp-down>" "C-n"))
                      (define-key km (kbd k) (lambda () (interactive) (funcall step-sel 1))))
                    (dolist (k '("<up>" "<kp-up>" "C-p"))
                      (define-key km (kbd k) (lambda () (interactive) (funcall step-sel -1))))
                    (dolist (k '("<next>" "<kp-next>" "C-v"))
                      (define-key km (kbd k) (lambda () (interactive) (funcall step-sel 8))))
                    (dolist (k '("<prior>" "<kp-prior>" "M-v"))
                      (define-key km (kbd k) (lambda () (interactive) (funcall step-sel -8))))
                    (dolist (k '("<home>" "<kp-home>" "M-<"))
                      (define-key km (kbd k) (lambda () (interactive) (egaf-set papp :selected-idx 0))))
                    (dolist (k '("<end>" "<kp-end>" "M->"))
                      (define-key km (kbd k)
                                  (lambda ()
                                    (interactive)
                                    (let ((n (length (egaf-untracked (egaf-get papp :items)))))
                                      (when (> n 0) (egaf-set papp :selected-idx (1- n)))))))
                    (dolist (k '("RET" "<return>" "<kp-enter>"))
                      (define-key km (kbd k) (lambda () (interactive) (funcall commit-pick nil))))
                    (dolist (k '("<escape>" "C-g"))
                      (define-key km (kbd k) (lambda () (interactive) (egaf-popup-close popup))))
                    (dolist (pair extra-keys)
                      (let ((ks (car pair))
                            (handler (cdr pair)))
                        (when (and (stringp ks) (or (symbolp handler) (functionp handler)))
                          (define-key km (kbd ks)
                                      (lambda ()
                                        (interactive)
                                        (if (functionp handler)
                                            (let* ((q (string-trim (or (egaf-untracked (egaf-get papp :query)) "")))
                                                   (lst (egaf-untracked (egaf-get papp :items)))
                                                   (i (egaf-untracked (egaf-get papp :selected-idx 0)))
                                                   (r (and lst (nth (min (1- (length lst)) (max 0 i)) lst))))
                                              (funcall handler r q popup))
                                          (funcall commit-pick handler)))))))
                    km))
                :render
                (lambda (papp st _vw _vh)
                  (let* ((q (egaf-get papp :query ""))
                         (cur-items (egaf-get papp :items))
                         (sidx (egaf-get papp :selected-idx 0))
                         (searching (egaf-get papp :searching nil))
                         (ni (length cur-items))
                         (eff-idx (if (> ni 0) (min (1- ni) (max 0 sidx)) 0))
                         (target-row-id (and (> ni 0)
                                             (intern (format "%s-row-%d" name eff-idx))))
                         (status-str
                          (if (functionp status-fn)
                              (funcall status-fn q ni searching)
                            (cond
                             (searching searching-text)
                             ((string-empty-p (string-trim q)) (format "%d items" ni))
                             (t (format "%d matches" ni))))))
                    (egaf-vstack
                     :width 'fill :height 'fill
                     :bg (egaf-ui--tok st :surface-chrome)
                     :border (list 1.0 (egaf-ui--tok st :border-strong))
                     :radius 8.0 :overflow 'hidden
                     (egaf-hstack
                      :width 'fill :height 48.0 :padding '(0 12) :gap 8.0 :align 'center
                      :bg (egaf-ui--tok st :surface)
                      :border-bottom (list 1.0 (egaf-ui--tok st :border))
                      (egaf-ui-search-bar
                       :bind :query :id (intern (format "%s-bar" name)) :input-id input-sym
                       :flex 1.0 :height 32.0 :radius 4.0 :keycap "↵"
                       :placeholder placeholder
                       :on-change (lambda (val) (funcall run-query val))
                       :on-submit (lambda (_val) (funcall commit-pick nil)))
                      (egaf-ui-button close-label :id (intern (format "%s-close" name))
                                      :variant 'ghost :size 'xs :radius 4.0
                                      :on-click (lambda (_e)
                                                  (when (car popup-box)
                                                    (egaf-popup-close (car popup-box))))))
                     (when (or status-str right-hint)
                       (egaf-hstack
                        :width 'fill :height 24.0 :padding '(0 14) :justify 'between :align 'center
                        :bg (egaf-ui--tok st :bg-subtle)
                        :border-bottom (list 1.0 (egaf-ui--tok st :border-subtle))
                        (egaf-text (or status-str "") :size 10.5 :weight 'medium
                                   :color (if searching (egaf-ui--tok st :accent)
                                            (egaf-ui--tok st :text-muted)))
                        (when right-hint
                          (egaf-text right-hint :size 10.0
                                     :color (egaf-ui--tok st :text-muted)))))
                     (egaf-scroll
                      :key scroll-sym :scroll-id scroll-sym
                      :ensure-visible target-row-id :ensure-margin 6.0
                      :width 'fill :flex 1.0 :padding '(4 6)
                      (if (null cur-items)
                          (egaf-box :width 'fill :height 200.0 :align 'center :justify 'center
                            (egaf-text (if searching
                                           searching-text
                                         (if (functionp empty-text)
                                             (funcall empty-text q)
                                           empty-text))
                                       :size 12.0 :color (egaf-ui--tok st :text-muted)))
                        (cl-loop
                         for row in cur-items
                         for ri from 0
                         for is-sel = (= ri eff-idx)
                         for rid = (intern (format "%s-row-%d" name ri))
                         collect
                         (let ((target-row row)
                               (row-idx ri))
                           (egaf-hstack
                            :key (format "%s-r-%d" name ri)
                            :id rid
                            :width 'fill :height (float item-height) :padding '(0 10) :gap 8.0
                            :radius 4.5 :align 'center :cursor 'hand
                            :bg (when is-sel (egaf-ui--tok st :surface-elevated))
                            :border (when is-sel (list 1.0 (egaf-ui--tok st :border-strong)))
                            :hover (unless is-sel (list :bg (egaf-ui--tok st :surface-hover)))
                            :on-click (lambda (_e)
                                        (egaf-set papp :selected-idx row-idx)
                                        (funcall commit-pick nil target-row))
                            (if (functionp render-item)
                                (egaf-ui--apply-cb render-item row ri is-sel st papp commit-pick)
                              (egaf-text (format "%s" row) :size 12.5
                                         :weight (if is-sel 'bold 'medium)
                                         :color (egaf-ui--tok st :text) :ellipsis t)))))))
                     (when footer-hint
                       (egaf-hstack
                        :width 'fill :height 26.0 :padding '(0 14) :justify 'between :align 'center
                        :bg (egaf-ui--tok st :bg-subtle)
                        :border-top (list 1.0 (egaf-ui--tok st :border-subtle))
                        (egaf-text footer-hint :size 10.5
                                   :color (egaf-ui--tok st :text-muted) :ellipsis t)
                        (egaf-text "ESC 关闭" :size 10.5
                                   :font (egaf-ui--tok st :font-mono)
                                   :color (egaf-ui--tok st :text-muted) :flex-shrink 0.0)))))))))
          (setcar popup-box pop)
          (unless (string-empty-p init-q)
            (funcall run-query init-q))
          pop)))))

;;;; Zero-Config Node.js Runtime Setup Banner (`egaf-ui-nodejs-banner')

(egaf-defcomponent egaf-ui-nodejs-banner (&key program program-var (min-major 18)
                                               on-ready extra-label on-extra
                                               mock show-in-mock id style)
  "Self-contained setup banner when Node.js >= MIN-MAJOR is unavailable.
Renders nil with zero layout cost once Node.js is available (or in mock mode
unless SHOW-IN-MOCK is non-nil).  Offers 1-click managed portable Node.js 22
LTS installation, interactive local `node.exe'/`node' picker, and live re-probe;
automatically dismisses itself and calls ON-READY `(INFO)' upon recovery."
  (let* ((app (egaf-use-app))
         (st (egaf-ui--st style))
         (rev-sig (egaf-use-signal :rev 0))
         (on-ready-cell (egaf-use-memo :on-ready-cell nil (lambda () (list nil))))
         (prog-var-cell (egaf-use-memo :prog-var-cell nil (lambda () (list nil)))))
    (setcar on-ready-cell on-ready)
    (setcar prog-var-cell program-var)
    (egaf-use-subscribe
     :nodejs-state 'egaf-nodejs-state-hook
     (lambda (_state)
       (when (and app (egaf-live-p app))
         (egaf-sig-update rev-sig #'1+))))
    (egaf-use-subscribe
     :nodejs-ready 'egaf-nodejs-ready-hook
     (lambda (info)
       (when (and app (egaf-live-p app))
         (egaf-sig-update rev-sig #'1+)
         (when (functionp (car on-ready-cell))
           (funcall (car on-ready-cell) info)))))
    ;; Read reactive revision so install/ready hooks trigger targeted re-render.
    (ignore (egaf-sig-get rev-sig))
    (let* ((skip-p (and (not show-in-mock)
                        (or mock (eq egfx-default-backend 'mock))))
           (eff-prog (or (and (symbolp program-var) (boundp program-var)
                              (symbol-value program-var))
                         program))
           (info (unless skip-p (egaf-nodejs-info eff-prog min-major)))
           (istate (egaf-nodejs-install-state))
           (busy (plist-get istate :busy))
           (inst-err (and (eq (plist-get istate :stage) 'error)
                          (plist-get istate :error)))
           (show-p (and (not skip-p)
                        (or busy (not (plist-get info :ok))))))
      (when show-p
        (let* ((tone-col (if busy (egaf-ui--tok st :accent)
                           (egaf-ui--tok st :warning)))
               (msg (cond
                     (busy (or (plist-get istate :message) "正在安装内置 Node.js…"))
                     (inst-err (format "内置运行时安装失败: %s（可重试或选择本地 %s）"
                                       inst-err
                                       (if (eq system-type 'windows-nt) "node.exe" "node")))
                     (t (format "%s（%s）"
                                (or (plist-get info :detail)
                                    (format "未检测到 Node.js %d+ 运行时" min-major))
                                (or (plist-get info :install-hint)
                                    "可点击右侧一键安装内置运行时")))))
               (pick-lbl (if (eq system-type 'windows-nt) "选择 node.exe" "选择本地 node")))
          (egaf-hstack
           :id (or id 'egaf-nodejs-banner)
           :width 'fill :min-height 36.0 :padding '(6 14) :gap 10.0 :wrap t
           :align 'center :justify 'between
           :bg (egaf-color-alpha tone-col 0.12)
           :border-bottom (list 1.0 (egaf-color-alpha tone-col 0.36))
           (egaf-text msg :flex 1.0 :min-width 200.0
                      :size 11.0 :weight 'medium :color tone-col :wrap t)
           (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0
             (egaf-ui-button
              (if busy "安装中…" "一键安装内置 Node")
              :id 'egaf-nodejs-install-btn
              :variant 'primary :size 'xs :disabled busy :style st
              :on-click
              (lambda (_e)
                (egaf-nodejs-install-async
                 :program-var (car prog-var-cell)
                 :callback
                 (lambda (ok ninfo err)
                   (when (and app (egaf-live-p app))
                     (if ok
                         (egaf-ui-notify
                          app (format "内置 Node.js %s 已就绪"
                                      (or (plist-get ninfo :version) ""))
                          :variant 'success :duration 3.0 :placement 'top-center)
                       (egaf-ui-notify
                        app (format "内置 Node.js 安装失败: %s" (or err "未知错误"))
                        :variant 'danger :duration 4.5 :placement 'top-center)))))))
             (egaf-ui-button
              pick-lbl
              :id 'egaf-nodejs-select-btn
              :variant 'secondary :size 'xs :disabled busy :style st
              :on-click
              (lambda (_e)
                (let ((pvar (car prog-var-cell)))
                  (run-at-time
                   0 nil
                   (lambda ()
                     (condition-case err
                         (egaf-nodejs-select-executable pvar)
                       (error
                        (when (and app (egaf-live-p app))
                          (egaf-ui-notify
                           app (error-message-string err)
                           :variant 'warning :duration 4.0 :placement 'top-center)))))))))
             (egaf-ui-button
              "重新检测"
              :id 'egaf-nodejs-reprobe-btn
              :variant 'ghost :size 'xs :disabled busy :style st
              :on-click
              (lambda (_e)
                (let* ((pvar (car prog-var-cell))
                       (cur-p (or (and (symbolp pvar) (boundp pvar) (symbol-value pvar))
                                  program))
                       (fresh (egaf-nodejs-info cur-p min-major t)))
                  (if (plist-get fresh :ok)
                      (progn
                        (run-hook-with-args 'egaf-nodejs-ready-hook fresh)
                        (when (and app (egaf-live-p app))
                          (egaf-ui-notify
                           app (format "已检测到 Node.js %s" (plist-get fresh :version))
                           :variant 'success :duration 2.6 :placement 'top-center)))
                    (egaf-sig-update rev-sig #'1+)
                    (when (and app (egaf-live-p app))
                      (egaf-ui-notify
                       app (or (plist-get fresh :detail) "仍未检测到 Node.js 18+")
                       :variant 'warning :duration 3.5 :placement 'top-center))))))
             (when (and (stringp extra-label) (functionp on-extra))
               (egaf-ui-button
                extra-label
                :id 'egaf-nodejs-extra-btn
                :variant 'secondary :size 'xs :style st
                :on-click (lambda (_e) (funcall on-extra)))))))))))

(provide 'egaf-ui-overlays)
;;; egaf-ui-overlays.el ends here
