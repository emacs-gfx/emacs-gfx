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
  "Create a responsive 3-slot desktop toolbar (`left', `center', `right').
Uses symmetric W3C CSS Grid `(:minmax auto (:fr 1))' outer tracks so `center'
stays pinned at the exact horizontal center across views regardless of whether
`left' or `right' is empty, while yielding track space without clipping on
narrower split windows."
  (let* ((st (egaf-ui--st style))
         (vw (float (or (car (egaf-use-viewport)) 1280.0)))
         (bp (and breakpoint (float breakpoint)))
         (compact (and bp (< vw bp) (or left right))))
    (if compact
        (egaf-vstack
         :key (or key 'egaf-toolbar) :id (or id 'egaf-toolbar)
         :width 'fill :padding '(6 10) :gap 5.0
         :bg (egaf-ui--tok st :surface)
         :border-bottom (list 1.0 (egaf-ui--tok st :border))
         (when center
           (egaf-hstack :key 'tb-c :width 'fill :min-height 28.0
                        :wrap t :row-gap 4.0
                        :align 'center :justify 'center
             center))
         (egaf-hstack :key 'tb-sub :width 'fill :min-height 26.0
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
       :cols '((:minmax auto (:fr 1)) auto (:minmax auto (:fr 1)))
       :gap (if (< vw 860.0) 8.0 12.0)
       :width 'fill :height height
       :padding (if (< vw 860.0) '(0 8) padding)
       :bg (egaf-ui--tok st :surface)
       :border-bottom (list 1.0 (egaf-ui--tok st :border))
       (egaf-hstack :key 'tb-l :height height
                    :gap (if (< vw 860.0) 5.0 8.0)
                    :align 'center :justify 'start :overflow 'hidden
         left)
       (egaf-hstack :key 'tb-c :height height
                    :gap 8.0 :align 'center :justify 'center
         center)
       (egaf-hstack :key 'tb-r :height height
                    :gap (if (< vw 860.0) 5.0 8.0)
                    :align 'center :justify 'end :overflow 'hidden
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

(egaf-defcomponent egaf-ui--statusbar-left-slot (&key content)
  "Isolated left statusbar slot echoing active `:tooltip' hover hints."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (hint (when (egaf-app-p app)
                 (let ((cell (egaf--app-hover-hint-cell app)))
                   (setcar cell t)
                   (egaf-sig-get (cdr cell))))))
    (egaf-hstack :key 'stb-l :flex 1.0 :gap 10.0 :align 'center :overflow 'hidden
      (if (and (stringp hint) (not (string-empty-p hint)))
          (egaf-text hint :size 10.8 :color (egaf-ui--tok st :text-secondary) :ellipsis t)
        content))))

(cl-defun egaf-ui-statusbar (&key left right (height 26.0) (padding '(0 14))
                                  key id style)
  "Create a compact bottom desktop status bar and register bottom safe inset."
  (let ((st (egaf-ui--st style))
        (app (egaf-use-app)))
    (when (egaf-app-p app)
      (setcar (egaf--app-hover-hint-cell app) t)
      (setf (egaf-app-bottom-inset app)
            (max (float (or (egaf-app-bottom-inset app) 0.0))
                 (float height))))
    (egaf-hstack
     :key (or key 'egaf-statusbar) :id (or id 'egaf-statusbar)
     :width 'fill :height height :padding padding :gap 12.0
     :align 'center :justify 'between :overflow 'hidden
     :bg (egaf-ui--tok st :surface)
     :border-top (list 1.0 (egaf-ui--tok st :border))
     (egaf-ui--statusbar-left-slot :key 'stb-l-comp :content left)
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
            (egaf-zstack :flex r :width 'fill :clip t left)
            (egaf-divider :orientation 'horizontal :color (egaf-ui--tok st :border))
            (egaf-zstack :flex (- 1.0 r) :width 'fill :clip t right))
        (egaf-hstack :key key :id id :width 'fill :height 'fill
          (egaf-zstack :flex r :height 'fill :clip t left)
          (egaf-divider :orientation 'vertical :color (egaf-ui--tok st :border))
          (egaf-zstack :flex (- 1.0 r) :height 'fill :clip t right))))))

(egaf-defcomponent egaf-ui--dock-width-splitter
    (&key side width (min-width 180.0) (max-width 460.0) on-width-change st id)
  "Interactive pixel-exact `ew-resize' divider handle for left/right side docks."
  (let* ((start-w (egaf-use-signal :start-w (float (or width 236.0))))
         (hov-sig (egaf-use-signal :hov nil))
         (hov (egaf-sig-get hov-sig))
         (left-p (eq side 'left)))
    (egaf-box
     :id id
     :width 5.0 :height 'fill :flex-shrink 0.0
     :align 'center :justify 'center
     :cursor 'ew-resize
     :bg (if hov (egaf-ui--tok st :accent-soft) (egaf-ui--tok st :bg-subtle))
     :border-left (unless left-p (list 1.0 (egaf-ui--tok st :border)))
     :border-right (when left-p (list 1.0 (egaf-ui--tok st :border)))
     :on-hover (lambda (ev)
                 (egaf-sig-set hov-sig (eq (plist-get ev :type) 'hover-enter)))
     :on-drag (lambda (ev)
                (let ((phase (plist-get ev :phase)))
                  (when (eq phase 'start)
                    (egaf-sig-set start-w (float (or width 236.0))))
                  (when (and (memq phase '(move end))
                             (functionp on-width-change))
                    (let* ((dx (float (or (plist-get ev :dx) 0.0)))
                           (raw (if left-p
                                    (+ (egaf-sig-peek start-w) dx)
                                  (- (egaf-sig-peek start-w) dx)))
                           (clamped (float (round (max (float min-width)
                                                       (min (float max-width) raw))))))
                      (funcall on-width-change clamped)))))
     (egaf-box :width 2.0 :height 26.0 :radius 2.0
               :bg (if hov
                       (egaf-ui--tok st :accent)
                     (egaf-ui--tok st :border-strong))))))

(defvar egaf-ui--dock-drag-target-table (make-hash-table :test #'eq :weakness 'key)
  "Weak per-app active dock drop-zone target `(PANEL-ID . TARGET-SLOT)'.")

(defun egaf-ui--dock-classify-drop-slot (rel-x rel-y hw hh slots current-slot)
  "Classify pointer `(REL-X, REL-Y)' inside `HW x HH' into one of SLOTS."
  (let ((nx (/ (float rel-x) (max 1.0 (float hw))))
        (ny (/ (float rel-y) (max 1.0 (float hh)))))
    (cond
     ((and (memq 'left slots) (<= nx 0.28) (<= ny 0.72)) 'left)
     ((and (memq 'right slots) (>= nx 0.72) (<= ny 0.72)) 'right)
     ((and (memq 'bottom slots) (>= ny 0.56)) 'bottom)
     ((and (memq 'maximized slots) (<= ny 0.16) (> nx 0.30) (< nx 0.70)) 'maximized)
     ((memq current-slot slots) current-slot)
     (t (car slots)))))

(cl-defun egaf-ui-dock-drag-props (app panel-id &key current-slot
                                       (slots '(left bottom right))
                                       host-id on-drop)
  "Build `:cursor' and `:on-drag' props for dragging PANEL-ID across SLOTS."
  (list
   :cursor 'move
   :on-drag
   (lambda (ev)
     (when (and app (egaf-live-p app))
       (let* ((phase (plist-get ev :phase))
              (x (float (or (plist-get ev :x) 0.0)))
              (y (float (or (plist-get ev :y) 0.0)))
              (dx (float (or (plist-get ev :dx) 0.0)))
              (dy (float (or (plist-get ev :dy) 0.0)))
              (moved (>= (+ (* dx dx) (* dy dy)) 81.0))
              (hrect (or (and host-id (egaf-layout-rect app host-id))
                         (list 0.0 0.0
                               (float (or (egaf-app-width app) 1000.0))
                               (float (or (egaf-app-height app) 680.0)))))
              (hx (float (nth 0 hrect)))
              (hy (float (nth 1 hrect)))
              (hw (max 120.0 (float (nth 2 hrect))))
              (hh (max 120.0 (float (nth 3 hrect))))
              (cand (egaf-ui--dock-classify-drop-slot
                     (- x hx) (- y hy) hw hh slots current-slot)))
         (cond
          ((eq phase 'end)
           (let ((prev (gethash app egaf-ui--dock-drag-target-table)))
             (remhash app egaf-ui--dock-drag-target-table)
             (egaf-overlay-clear app :dock-drop-preview)
             (let ((chosen (and prev (cdr prev))))
               (when (and chosen
                          (not (eq chosen current-slot))
                          (functionp on-drop))
                 (funcall on-drop chosen)))))
          ((and (memq phase '(start move))
                (or moved (gethash app egaf-ui--dock-drag-target-table)))
           (let ((prev (cdr-safe (gethash app egaf-ui--dock-drag-target-table))))
             (unless (eq prev cand)
               (puthash app (cons panel-id cand) egaf-ui--dock-drag-target-table)
               (egaf-overlay-set
                app :dock-drop-preview
                (lambda (style _vw _vh)
                  (let* ((ac (or (plist-get style :accent) "#3b82f6"))
                         (fill (egaf-color-alpha ac (if (plist-get style :dark) 0.18 0.14)))
                         (bd (egaf-color-alpha ac 0.78))
                         (zrect (pcase cand
                                  ('left   (list (+ hx 4.0) (+ hy 4.0)
                                                 (max 160.0 (* hw 0.24)) (- hh 8.0)))
                                  ('right  (let ((zw (max 180.0 (* hw 0.24))))
                                             (list (- (+ hx hw) zw 4.0) (+ hy 4.0)
                                                   zw (- hh 8.0))))
                                  ('bottom (let ((zh (max 120.0 (* hh 0.36))))
                                             (list (+ hx 4.0) (- (+ hy hh) zh 4.0)
                                                   (- hw 8.0) zh)))
                                  (_       (list (+ hx 8.0) (+ hy 8.0)
                                                 (- hw 16.0) (- hh 16.0)))))
                         (lbl (pcase cand
                                ('left   "◧ 松手停靠至左侧边栏")
                                ('right  "◨ 松手停靠至右侧边栏")
                                ('bottom "⬓ 松手停靠至主区下方（上图下表）")
                                (_       "⤢ 松手全屏展开面板"))))
                    (egaf-portal
                     :key "egaf-dock-drop-preview"
                     :x (nth 0 zrect) :y (nth 1 zrect) :z 265
                     :pointer-events 'none
                     (egaf-box :width (nth 2 zrect) :height (nth 3 zrect)
                               :align 'center :justify 'center
                               :radius 8.0 :bg fill
                               :border (list 1.5 bd)
                       (egaf-box :padding '(6 14) :radius 6.0
                                 :bg (plist-get style :surface-elevated)
                                 :border (list 1.0 bd)
                                 :shadow 'md
                         (egaf-text lbl :size 12.0 :weight 'bold
                                    :color (plist-get style :text)))))))))))))))))

(defun egaf-ui--dock-lookup-slot (slot-map panel-id default-slot)
  "Resolve effective dock slot for PANEL-ID from plist SLOT-MAP or DEFAULT-SLOT."
  (let* ((kw (cond ((keywordp panel-id) panel-id)
                   ((symbolp panel-id) (intern (concat ":" (symbol-name panel-id))))
                   ((stringp panel-id) (intern (concat ":" panel-id)))
                   (t nil)))
         (raw (or (and (consp slot-map) (plist-get slot-map panel-id))
                  (and kw (consp slot-map) (plist-get slot-map kw))
                  default-slot
                  'left)))
    (if (stringp raw) (intern raw) raw)))

(cl-defun egaf-ui-dock-layout (center &key panels layout bind
                                      (left-ratio 0.20) (right-ratio 0.22)
                                      (bottom-ratio 0.36) (resizable t)
                                      key id style)
  "Arrange CENTER and dockable PANELS across `left', `right', `bottom', etc.
Each item in PANELS is a plist `(:id ID :slot DEFAULT-SLOT :node NODE-OR-FN
:resizable BOOL :width FIXED-DP)'.  LAYOUT (or reactive BIND) maps panel IDs to
slot symbols (`left', `right', `bottom', `maximized', `hidden')."
  (let* ((st (egaf-ui--st style))
         (eff-bind (egaf-ui--resolve-bind bind))
         (slot-map (egaf-ui--bind-read eff-bind layout))
         (base-k (format "%s" (or key id "egaf-dock")))
         (eval-panel
          (lambda (p slot)
            (let ((nd (plist-get p :node)))
              (if (functionp nd) (funcall nd slot) nd))))
         (resolved
          (delq nil
                (mapcar
                 (lambda (p)
                   (let* ((pid (plist-get p :id))
                          (slot (egaf-ui--dock-lookup-slot
                                 slot-map pid (plist-get p :slot))))
                     (unless (memq slot '(hidden nil))
                       (list :id pid :slot slot :spec p))))
                 panels)))
         (max-ent (cl-find 'maximized resolved :key (lambda (e) (plist-get e :slot)))))
    (if max-ent
        (egaf-zstack :key (intern (format "%s-max-%s" base-k (plist-get max-ent :id)))
                     :id id :width 'fill :height 'fill :flex 1.0 :clip t
          (funcall eval-panel (plist-get max-ent :spec) 'maximized))
      (let* ((eff-center (if (functionp center) (funcall center slot-map) center))
             (left-ents (cl-remove-if-not (lambda (e) (eq (plist-get e :slot) 'left)) resolved))
             (right-ents (cl-remove-if-not (lambda (e) (eq (plist-get e :slot) 'right)) resolved))
             (bot-ents (cl-remove-if-not (lambda (e) (eq (plist-get e :slot) 'bottom)) resolved))
             (pack-group
              (lambda (ents orient)
                (let ((nodes (delq nil
                                   (mapcar (lambda (e)
                                             (funcall eval-panel
                                                      (plist-get e :spec)
                                                      (plist-get e :slot)))
                                           ents))))
                  (cond
                   ((null nodes) nil)
                   ((null (cdr nodes)) (car nodes))
                   ((eq orient 'row)
                    (egaf-hstack :width 'fill :height 'fill :flex 1.0
                      (cl-loop for nd in nodes for idx from 0
                               collect (egaf-zstack :flex 1.0 :height 'fill :clip t
                                                    :border-left (when (> idx 0)
                                                                   (list 1.0 (egaf-ui--tok st :border)))
                                         nd))))
                   (t
                    (egaf-vstack :width 'fill :height 'fill :flex 1.0
                      (cl-loop for nd in nodes for idx from 0
                               collect (egaf-zstack :flex 1.0 :width 'fill :clip t
                                                    :border-top (when (> idx 0)
                                                                  (list 1.0 (egaf-ui--tok st :border)))
                                         nd))))))))
             (left-node (funcall pack-group left-ents 'column))
             (right-node (funcall pack-group right-ents 'column))
             (bot-node (funcall pack-group bot-ents 'row))
             (lr (max 0.12 (min 0.48 (float left-ratio))))
             (rr (max 0.12 (min 0.48 (float right-ratio))))
             (br (max 0.16 (min 0.65 (float bottom-ratio))))
             (left-sp (and (= (length left-ents) 1)
                           (plist-get (car left-ents) :spec)))
             (right-sp (and (= (length right-ents) 1)
                            (plist-get (car right-ents) :spec)))
             (left-on-w (and left-sp resizable
                             (or (not (plist-member left-sp :resizable))
                                 (plist-get left-sp :resizable))
                             (numberp (plist-get left-sp :width))
                             (functionp (plist-get left-sp :on-width-change))
                             (plist-get left-sp :on-width-change)))
             (right-on-w (and right-sp resizable
                              (or (not (plist-member right-sp :resizable))
                                  (plist-get right-sp :resizable))
                              (numberp (plist-get right-sp :width))
                              (functionp (plist-get right-sp :on-width-change))
                              (plist-get right-sp :on-width-change)))
             (left-fixed-w (and left-sp
                                (numberp (plist-get left-sp :width))
                                (or left-on-w
                                    (and (plist-member left-sp :resizable)
                                         (null (plist-get left-sp :resizable))))
                                (float (plist-get left-sp :width))))
             (right-fixed-w (and right-sp
                                 (numberp (plist-get right-sp :width))
                                 (or right-on-w
                                     (and (plist-member right-sp :resizable)
                                          (null (plist-get right-sp :resizable))))
                                 (float (plist-get right-sp :width))))
             (mid-stage
              (if bot-node
                  (egaf-ui-split-pane
                   eff-center bot-node
                   :key (intern (format "%s-vsplit" base-k))
                   :id (when (and id (symbolp id)) (intern (format "%s-vsplit" id)))
                   :orientation 'vertical
                   :ratio (- 1.0 br)
                   :resizable resizable
                   :style st)
                eff-center))
             (stage-with-right
              (cond
               ((null right-node) mid-stage)
               (right-fixed-w
                (egaf-hstack :key (intern (format "%s-rhbox" base-k))
                             :width 'fill :height 'fill :flex 1.0
                  (egaf-zstack :key 'dock-mid :width 'fill :height 'fill :flex 1.0 :clip t
                    mid-stage)
                  (when right-on-w
                    (egaf-ui--dock-width-splitter
                     :key (intern (format "%s-rwsplit" base-k))
                     :id (when (and id (symbolp id)) (intern (format "%s-rwsplit" id)))
                     :side 'right
                     :width right-fixed-w
                     :min-width (float (or (plist-get right-sp :min-width) 216.0))
                     :max-width (float (or (plist-get right-sp :max-width) 460.0))
                     :on-width-change right-on-w
                     :st st))
                  (egaf-zstack :key 'dock-right-fixed :width right-fixed-w :height 'fill
                               :flex-shrink 0.0 :clip t
                               :border-left (unless right-on-w
                                              (list 1.0 (egaf-ui--tok st :border)))
                    right-node)))
               (t
                (let ((eff-rr (if (and left-node (not left-fixed-w))
                                  (/ (max 0.24 (- 1.0 lr rr)) (max 0.30 (- 1.0 lr)))
                                (- 1.0 rr))))
                  (egaf-ui-split-pane
                   mid-stage right-node
                   :key (intern (format "%s-rsplit" base-k))
                   :id (when (and id (symbolp id)) (intern (format "%s-rsplit" id)))
                   :orientation 'horizontal
                   :ratio eff-rr
                   :resizable resizable
                   :style st))))))
        (cond
         ((null left-node)
          (egaf-zstack :key (intern (format "%s-root" base-k)) :id id
                       :width 'fill :height 'fill :flex 1.0 :clip t
            stage-with-right))
         (left-fixed-w
          (egaf-hstack :key (intern (format "%s-lhbox" base-k)) :id id
                       :width 'fill :height 'fill :flex 1.0
            (egaf-zstack :key 'dock-left-fixed :width left-fixed-w :height 'fill
                         :flex-shrink 0.0 :clip t
                         :border-right (unless left-on-w
                                         (list 1.0 (egaf-ui--tok st :border)))
              left-node)
            (when left-on-w
              (egaf-ui--dock-width-splitter
               :key (intern (format "%s-lwsplit" base-k))
               :id (when (and id (symbolp id)) (intern (format "%s-lwsplit" id)))
               :side 'left
               :width left-fixed-w
               :min-width (float (or (plist-get left-sp :min-width) 184.0))
               :max-width (float (or (plist-get left-sp :max-width) 420.0))
               :on-width-change left-on-w
               :st st))
            (egaf-zstack :key 'dock-rest :width 'fill :height 'fill :flex 1.0 :clip t
              stage-with-right)))
         (t
          (egaf-ui-split-pane
           left-node stage-with-right
           :key (intern (format "%s-lsplit" base-k))
           :id id
           :orientation 'horizontal
           :ratio lr
           :resizable resizable
           :style st)))))))

(cl-defun egaf-ui-dock-slot-menu (app event-or-xy current-slot on-pick
                                      &key (slots '(left bottom right maximized hidden))
                                      extra-items)
  "Open a Portal context menu on APP switching a dock panel's slot."
  (let* ((catalog '((left      . "◧ 停靠在左侧边栏")
                    (bottom    . "⬓ 停靠在主区下方 (上图下表)")
                    (right     . "◨ 停靠在右侧边栏")
                    (maximized . "⤢ 全屏展开面板")
                    (hidden    . "× 隐藏此面板")))
         (slot-items
          (delq nil
                (mapcar
                 (lambda (s)
                   (when-let* ((lbl (cdr (assq s catalog))))
                     (let ((target s)
                           (act (eq s current-slot)))
                       (list (if act (concat "✓ " lbl) (concat "   " lbl))
                             (lambda (_e)
                               (when (functionp on-pick)
                                 (funcall on-pick target)))))))
                 slots)))
         (items (if extra-items
                    (append slot-items (cons 'separator extra-items))
                  slot-items)))
    (egaf-ui-popup-menu app event-or-xy items)))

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
  "Render compact hover tooltip pill for TXT near RECT using STYLE."
  (let* ((rad (float (or (plist-get style :radius-control) 8.0)))
         (bw (float (or (plist-get style :border-width) 1.0)))
         (max-tw (min 260.0 (max 96.0 (- vw 16.0))))
         (raw-tw (+ 16.0 (float (or (plist-get (egfx-measure-text
                                                txt :size 11.0
                                                :font (plist-get style :font-sans)
                                                :weight 'medium)
                                               :width)
                                    64.0))))
         (tw (min max-tw raw-tw))
         (th 22.0)
         (tx (max 8.0 (min (- vw tw 8.0)
                           (+ (nth 0 rect) (* 0.5 (- (nth 2 rect) tw))))))
         (below-y (+ (nth 1 rect) (nth 3 rect) 5.0))
         (ty (if (> (+ below-y th 8.0) vh)
                 (max 8.0 (- (nth 1 rect) th 5.0))
               below-y)))
    (egaf-portal
     :key "egaf-rt-tooltip" :x tx :y ty :z 285 :pointer-events 'none
     (egaf-box :width tw :height th :padding '(0 8)
               :align 'center :justify 'center
               :bg (plist-get style :surface-elevated)
               :border (plist-get style :border-strong) :border-width bw
               :radius (min 5.0 rad)
               :shadow (list :blur 8.0 :dy 2.0 :color (plist-get style :shadow-md))
       (egaf-text txt :size 11.0 :weight 'medium
                  :color (plist-get style :text) :ellipsis t)))))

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
        (if (and (egaf-headless-p a) (not (egaf--app-has-views-p a)))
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
                          collect
                          (let ((eidx eidx)
                                (elbl (nth 0 eb))
                                (ecb (nth 1 eb)))
                            (egaf-ui-button
                             elbl :key (format "rt-cfm-ex-%d" eidx)
                             :id (intern (format "egaf-confirm-extra-%d" eidx))
                             :size 'sm :style style
                             :on-click (lambda (ev)
                                         (egaf-overlay-clear a :confirm)
                                         (egaf-ui--apply-cb ecb ev)))))
                 (egaf-ui-button confirm-label :key 'rt-cfm-ok :id 'egaf-confirm-ok
                                 :size 'sm :variant (if danger 'danger 'primary)
                                 :style style
                                 :on-click (lambda (ev)
                                             (egaf-overlay-clear a :confirm)
                                             (egaf-ui--apply-cb on-confirm ev))))))))
         :on-dismiss on-cancel))))
  t)

(cl-defun egaf-ui-prompt (app &key title subtitle
                              (placeholder "请输入…")
                              (initial "")
                              choices
                              (confirm-label "确定")
                              (cancel-label "取消")
                              on-submit on-cancel)
  "Open a focus-trapped in-canvas GPU text prompt modal on APP.
Eliminates OS minibuffer focus contention across macOS, Windows, and Linux.
Supports `RET' to submit, `ESC'/`C-g' to cancel, CJK IME composition, and
optional 1-click preset CHOICES (`(\"标签\" ...)' or `((VAL . \"标签\") ...)')."
  (let ((a (or app (egaf-buffer-app))))
    (when (and a (egaf-live-p a))
      (let* ((draft-ref (egaf-ref (or initial "")))
             (close-cancel
              (lambda (&optional ev)
                (egaf-overlay-clear a :prompt)
                (egaf-ui--apply-cb on-cancel ev)))
             (do-submit
              (lambda (&optional val-override)
                (let ((txt (string-trim (or val-override
                                            (egaf-untracked (egaf-value draft-ref))
                                            ""))))
                  (egaf-overlay-clear a :prompt)
                  (when (functionp on-submit)
                    (funcall on-submit txt)))))
             (km (let ((m (make-sparse-keymap)))
                   (dolist (k '("<escape>" "C-g"))
                     (define-key m (kbd k)
                                 (lambda () (interactive) (funcall close-cancel))))
                   m)))
        (egaf-overlay-set
         a :prompt
         (lambda (style vw _vh)
           (let ((bw (float (or (plist-get style :border-width) 1.0)))
                 (card-w (min 432.0 (max 256.0 (- (float vw) 32.0)))))
             (egaf-portal
              :key "egaf-rt-prompt" :placement 'center :z 255
              :backdrop (if (and (egaf-app-p a)
                                 (plist-member (egaf-app-style-overrides a) :scrim))
                            (plist-get style :scrim)
                          (egaf--resolve-scrim (plist-get style :scrim)
                                               (plist-get style :dark)))
              :focus-trap t
              :on-dismiss close-cancel
              (egaf-vstack
               :key "egaf-rt-prompt-card" :id 'egaf-prompt-card
               :width card-w :padding '(16 18) :gap 11.0
               :bg (plist-get style :surface-elevated)
               :border (plist-get style :border-strong) :border-width bw
               :radius (float (or (plist-get style :radius-xl) 10.0))
               :shadow (list :blur 24.0 :dy 8.0 :color (plist-get style :shadow-lg))
               :override-keymap km
               :on-click #'ignore
               (egaf-vstack :gap 3.0 :width 'fill
                 (egaf-text (or title "输入") :size 14.0 :weight 'bold
                            :color (plist-get style :text))
                 (when (and (stringp subtitle) (not (string-empty-p subtitle)))
                   (egaf-text subtitle :size 11.2 :wrap t
                              :color (plist-get style :text-muted))))
               (egaf-ui-input
                :bind draft-ref :id 'egaf-prompt-input :key 'egaf-prompt-input
                :width 'fill :height 32.0 :font-size 12.0
                :placeholder placeholder :style style
                :on-submit (lambda (txt) (funcall do-submit txt)))
               (when (consp choices)
                 (egaf-hstack :width 'fill :gap 5.0 :row-gap 5.0 :wrap t :align 'center
                   (cl-loop
                    for ch in choices for cidx from 0
                    collect
                    (let* ((cidx cidx)
                           (cval (format "%s" (if (consp ch) (car ch) ch)))
                           (clbl (if (consp ch) (cdr ch) (format "%s" ch))))
                      (egaf-ui-button
                       clbl :key (format "rt-prm-ch-%d" cidx)
                       :id (intern (format "egaf-prompt-choice-%d" cidx))
                       :variant 'secondary :size 'xs :style style
                       :on-click (lambda (_e)
                                   (egaf-set-value draft-ref cval)
                                   (funcall do-submit cval)))))))
               (egaf-hstack :width 'fill :justify 'end :gap 8.0 :padding '(2 0 0 0)
                 (egaf-ui-button cancel-label :key 'rt-prm-cancel :id 'egaf-prompt-cancel
                                 :variant 'ghost :size 'sm :style style
                                 :on-click close-cancel)
                 (egaf-ui-button confirm-label :key 'rt-prm-ok :id 'egaf-prompt-ok
                                 :variant 'primary :size 'sm :style style
                                 :on-click (lambda (_ev) (funcall do-submit))))))))
         :on-dismiss on-cancel)
        (ignore-errors (egaf-focus a 'egaf-prompt-input))
        (egaf-next-tick
         (lambda ()
           (when (egaf-live-p a)
             (ignore-errors (egaf-focus a 'egaf-prompt-input))))))))
  t)

(defun egaf-ui-popup-menu (app event-or-xy items)
  "Open a scrollable, keyboard-navigable Portal context menu on APP at EVENT-OR-XY."
  (let ((a (or app (egaf-buffer-app))))
    (when (and a (egaf-live-p a) items)
      (let* ((x (cond ((and (consp event-or-xy) (keywordp (car event-or-xy)))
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
                      (t 24.0)))
             (valid-indices
              (cl-loop for idx from 0
                       for it in items
                       unless (eq it 'separator)
                       collect idx))
             (sel-cell (list (car valid-indices)))
             (item-h 28.0)
             (step-sel
              (lambda (delta)
                (when (and valid-indices (egaf-live-p a))
                  (let* ((cur (car sel-cell))
                         (pos (or (cl-position cur valid-indices) 0))
                         (n (length valid-indices))
                         (npos (mod (+ pos delta n) n))
                         (next-idx (nth npos valid-indices)))
                    (setcar sel-cell next-idx)
                    (egaf--enqueue-app-commit a nil)
                    (egaf-scroll-into-view a 'egaf-rt-popup-scroll next-idx item-h)))))
             (jump-sel
              (lambda (edge)
                (when (and valid-indices (egaf-live-p a))
                  (let ((next-idx (if (eq edge 'end)
                                      (car (last valid-indices))
                                    (car valid-indices))))
                    (setcar sel-cell next-idx)
                    (egaf--enqueue-app-commit a nil)
                    (egaf-scroll-into-view a 'egaf-rt-popup-scroll next-idx item-h)))))
             (activate-sel
              (lambda ()
                (when (egaf-live-p a)
                  (let* ((cur (car sel-cell))
                         (item (and (integerp cur) (nth cur items)))
                         (cb (and (consp item) (nth 1 item))))
                    (egaf-overlay-clear a :popup)
                    (when cb
                      (egaf-ui--apply-cb cb (list :type 'key :key "RET")))))))
             (km (let ((m (make-sparse-keymap)))
                   (dolist (k '("<down>" "C-n" "j" "TAB"))
                     (define-key m (kbd k)
                                 (lambda () (interactive) (funcall step-sel 1))))
                   (dolist (k '("<up>" "C-p" "k" "<backtab>"))
                     (define-key m (kbd k)
                                 (lambda () (interactive) (funcall step-sel -1))))
                   (dolist (k '("<next>" "C-v"))
                     (define-key m (kbd k)
                                 (lambda () (interactive) (funcall step-sel 6))))
                   (dolist (k '("<prior>" "M-v"))
                     (define-key m (kbd k)
                                 (lambda () (interactive) (funcall step-sel -6))))
                   (define-key m (kbd "<home>")
                               (lambda () (interactive) (funcall jump-sel 'start)))
                   (define-key m (kbd "<end>")
                               (lambda () (interactive) (funcall jump-sel 'end)))
                   (dolist (k '("RET" "<return>" "SPC"))
                     (define-key m (kbd k)
                                 (lambda () (interactive) (funcall activate-sel))))
                   (dolist (k '("<escape>" "C-g" "q"))
                     (define-key m (kbd k)
                                 (lambda ()
                                   (interactive)
                                   (when (egaf-live-p a)
                                     (egaf-overlay-clear a :popup)))))
                   m)))
        (egaf-overlay-clear a :tooltip)
        (when-let* ((offs (egaf-app-scroll-offsets a)))
          (when (hash-table-p offs)
            (remhash 'egaf-rt-popup-scroll offs)))
        (egaf-overlay-set
         a :popup
         (lambda (style vw vh)
           (let* ((rad (float (or (plist-get style :radius-control) 8.0)))
                  (bw (float (or (plist-get style :border-width) 1.0)))
                  (mw (min 248.0 (max 168.0 (- (float vw) 16.0))))
                  (content-h (cl-loop for it in items
                                      sum (if (eq it 'separator) 9.0 item-h)))
                  (max-h (max 112.0 (- (float vh) 20.0)))
                  (box-h (min max-h (+ 10.0 content-h)))
                  (needs-scroll (> (+ 10.0 content-h) max-h))
                  (px (max 8.0 (min (- (float vw) mw 8.0) x)))
                  (py (max 8.0 (min (- (float vh) box-h 8.0) y)))
                  (active-idx (car sel-cell))
                  (rows
                   (cl-loop for idx from 0
                            for item in items
                            collect
                            (if (eq item 'separator)
                                (egaf-box :key (format "rt-sep-%d" idx)
                                          :width 'fill :padding '(4 4)
                                  (egaf-divider :color (plist-get style :border-subtle)))
                              (let* ((lbl (nth 0 item))
                                     (cb (nth 1 item))
                                     (rest (nthcdr 2 item))
                                     (ico (plist-get rest :icon))
                                     (danger (plist-get rest :danger))
                                     (sc (plist-get rest :shortcut))
                                     (is-kb (eql idx active-idx))
                                     (fg (if danger (plist-get style :danger)
                                           (plist-get style :text)))
                                     (hi-bg (if danger (plist-get style :danger-soft)
                                              (plist-get style :surface-hover))))
                                (egaf-hstack
                                 :key (format "rt-cm-%d" idx)
                                 :id (intern (format "egaf-popup-item-%d" idx))
                                 :width 'fill :height (- item-h 2.0) :padding '(0 10)
                                 :gap 8.0 :align 'center :radius (max 0.0 (- rad 2.0))
                                 :cursor 'hand
                                 :bg (when is-kb hi-bg)
                                 :hover (list :bg hi-bg)
                                 :on-click (lambda (ev)
                                             (egaf-overlay-clear a :popup)
                                             (egaf-ui--apply-cb cb ev))
                                 (when ico (egaf-icon ico :size 13.0 :color fg))
                                 (egaf-text lbl :flex 1.0 :size 12.0 :color fg :ellipsis t)
                                 (when sc
                                   (egaf-text sc :size 11.0 :font (plist-get style :font-mono)
                                              :color (plist-get style :text-subtle)
                                              :ellipsis nil))))))))
             (egaf-portal
              :key "egaf-rt-popup" :x px :y py :z 270
              :on-dismiss (lambda (_ev) (egaf-overlay-clear a :popup))
              (egaf-vstack
               :id 'egaf-rt-popup-box
               :width mw :height (when needs-scroll box-h)
               :padding (if needs-scroll 4.0 5.0)
               :gap (if needs-scroll 0.0 2.0)
               :bg (plist-get style :surface-elevated)
               :border (plist-get style :border-strong) :border-width bw :radius rad
               :shadow (list :blur 18.0 :dy 6.0 :color (plist-get style :shadow-md))
               :override-keymap km
               :on-click #'ignore
               (if needs-scroll
                   (egaf-scroll
                    :key 'egaf-rt-popup-scroll :scroll-id 'egaf-rt-popup-scroll
                    :width 'fill :flex 1.0 :show-scrollbar t
                    (egaf-vstack :width 'fill :gap 2.0 :padding '(1 2) rows))
                 rows)))))
         :on-dismiss nil))))
  t)

;;;; Standard Theme Icons, Typography Switcher, Quick Appearance & Preferences

(defconst egaf-ui--default-themes
  '((emacs "原生" :long "原生（跟随 Emacs）" :desc "自动同步 Emacs 主题色相与明暗")
    (light "浅色" :long "浅色"               :desc "清爽明亮桌面配色")
    (dark  "深色" :long "深色"               :desc "沉静深色桌面配色"))
  "Standard 3-state appearance options shared across EGAF applications.")

(defun egaf-theme-icon (theme &optional style)
  "Return state-reflective vector icon (`contrast', `sun', or `moon') for THEME."
  (pcase theme
    ('emacs 'contrast)
    ((or 'light 'daylight 'tg-day 'netease-light) 'sun)
    ((or 'dark 'cosmos 'tg-night 'netease-dark) 'moon)
    (_ (if (plist-get (or style (and (consp theme) theme)) :dark)
           'moon
         'contrast))))

(defun egaf-theme-label (theme &optional long)
  "Return natural Chinese display label for THEME (`原生', `浅色', `深色', etc.)."
  (pcase theme
    ('emacs (if long "原生（跟随 Emacs）" "原生"))
    ((or 'light 'daylight 'tg-day 'netease-light) "浅色")
    ('cosmos "深空")
    ('tg-night "暗夜")
    ((or 'dark 'netease-dark) "深色")
    (_ (if long "原生（跟随 Emacs）" "原生"))))

(defun egaf-ui--resolve-app-theme (app style &optional current)
  "Read active theme symbol on APP (preferring explicit CURRENT or state source)."
  (or current
      (and (egaf-app-p app)
           (let ((src (egaf-app-palette-source app)))
             (cond
              ((and (keywordp src) (not (memq src '(:dark :light :emacs))))
               (egaf-get app src))
              ((egaf-ref-p src)
               (egaf-value src))
              (t nil))))
      (plist-get style :palette)
      (and (egaf-app-p app) (symbolp (egaf-app-palette-spec app))
           (egaf-app-palette-spec app))
      'emacs))

(defun egaf-ui--set-app-theme (app theme &optional apply-theme on-select label)
  "Apply THEME symbol onto APP via APPLY-THEME or default palette binding."
  (when (and app (egaf-live-p app))
    (if (functionp apply-theme)
        (funcall apply-theme theme)
      (let ((src (egaf-app-palette-source app)))
        (cond
         ((and (keywordp src) (not (memq src '(:dark :light :emacs))))
          (egaf-set app src theme))
         ((egaf-ref-p src)
          (egaf-set-value src theme))
         (t
          (egaf-set-palette app theme)))))
    (when (functionp on-select)
      (funcall on-select theme (or label (egaf-theme-label theme))))))

(defun egaf-ui--resolve-app-typography (app style &optional current)
  "Read active typography spec (normalized symbol or custom plist) on APP."
  (let ((raw (or current
                 (and (egaf-app-p app)
                      (let ((src (egaf-app-typography-source app)))
                        (cond
                         ((keywordp src) (egaf-get app src))
                         ((egaf-ref-p src) (egaf-value src))
                         (t (egaf-app-typography-spec app)))))
                 (plist-get style :typography)
                 'system)))
    (if (symbolp raw)
        (egaf-normalize-typography-id raw)
      raw)))

(defun egaf-ui--set-app-typography (app spec &optional apply-typography on-select label)
  "Apply typography SPEC (symbol or custom pair plist) onto APP."
  (when (and app (egaf-live-p app))
    (if (functionp apply-typography)
        (funcall apply-typography spec)
      (let ((src (egaf-app-typography-source app)))
        (cond
         ((keywordp src) (egaf-set app src spec))
         ((egaf-ref-p src) (egaf-set-value src spec))
         (t (egaf-set-typography app spec)))))
    (when (functionp on-select)
      (let ((lbl (or label
                     (plist-get (egaf-typography-preset spec) :label)
                     "字体")))
        (funcall on-select spec lbl)))))

(defun egaf-ui--typography-entry-meta (entry)
  "Normalize preset ENTRY `(ID . PLIST)' into full typography metadata plist."
  (let* ((pid (car entry))
         (pl (cdr entry))
         (resolved (if (eq (plist-get pl :dynamic) 'emacs)
                       (egaf-typography-preset 'emacs)
                     pl))
         (sans (or (plist-get resolved :font-sans)
                   (plist-get resolved :sans))))
    (list :id pid
          :label (or (plist-get resolved :label) (plist-get pl :label) (symbol-name pid))
          :hint (or (plist-get resolved :hint) (plist-get pl :desc) "")
          :font-sans sans)))

(defun egaf-ui--render-typography-option-row (st entry cur-spec on-pick &optional id-prefix)
  "Render one live-font-preview typography row for ENTRY against CUR-SPEC."
  (let* ((meta (egaf-ui--typography-entry-meta entry))
         (pid (plist-get meta :id))
         (lbl (plist-get meta :label))
         (hint (plist-get meta :hint))
         (f-sans (plist-get meta :font-sans))
         (is-cur (and (symbolp cur-spec)
                      (eq (egaf-normalize-typography-id cur-spec) pid)))
         (acc (plist-get st :accent))
         (rad (max 4.0 (- (float (or (plist-get st :radius-control) 8.0)) 2.0))))
    (egaf-hstack
     :key (format "%s-%s" (or id-prefix "typo-row") pid)
     :id (intern (format "%s-%s" (or id-prefix "egaf-typo-opt") pid))
     :width 'fill :padding '(6 10) :gap 8.0 :align 'center :radius rad
     :cursor 'hand
     :bg (when is-cur (plist-get st :accent-soft))
     :hover (unless is-cur (list :bg (plist-get st :surface-hover)))
     :on-click (lambda (ev) (funcall on-pick pid lbl ev))
     (if is-cur
         (egaf-icon 'check :size 12.0 :color acc)
       (egaf-spacer :width 12.0 :height 12.0))
     (egaf-vstack :flex 1.0 :gap 1.5 :overflow 'hidden
       (egaf-text lbl :size 12.5 :weight (if is-cur 'bold 'medium)
                  :font f-sans
                  :color (if is-cur acc (plist-get st :text))
                  :ellipsis t)
       (unless (string-empty-p hint)
         (egaf-text hint :size 10.5 :color (plist-get st :text-muted)
                    :ellipsis t)))
     (egaf-text "Aa 永" :size 12.0 :font f-sans
                :color (if is-cur acc (plist-get st :text-secondary))
                :ellipsis nil))))

(cl-defun egaf-ui-typography-button (&key app presets current apply-typography
                                          (size 'xs) (variant 'ghost)
                                          (radius 8.0) prefix label
                                          compact on-select tooltip key id style)
  "Create a standard `[Aa 字体名]' switcher opening a live-font preview menu."
  (let* ((st (egaf-ui--st style))
         (target-app (or app (egaf-use-app) (egaf-buffer-app)))
         (entries (or presets egaf-typography-presets))
         (cur-spec (egaf-ui--resolve-app-typography target-app st current))
         (cur-pl (or (and (symbolp cur-spec) (cdr (assq cur-spec entries)))
                     (egaf-typography-preset cur-spec)))
         (cur-lbl (or label (plist-get cur-pl :label) "字体"))
         (cur-hint (or (plist-get cur-pl :hint) (plist-get cur-pl :desc) ""))
         (clean-pfx (and (stringp prefix)
                         (not (equal (string-trim prefix) "字"))
                         prefix))
         (btn-id (or id 'egaf-typography-btn))
         (tip (or tooltip
                  (if (string-empty-p cur-hint)
                      (format "排版字体：%s (F)" cur-lbl)
                    (format "排版字体：%s · %s (F)" cur-lbl cur-hint))))
         (open-menu
          (lambda (ev)
            (when (and target-app (egaf-live-p target-app))
              (let ((x (float (or (and (consp ev) (plist-get ev :x)) 24.0)))
                    (y (float (or (and (consp ev) (plist-get ev :y)) 36.0))))
                (egaf-overlay-clear target-app :tooltip)
                (egaf-overlay-set
                 target-app :popup
                 (lambda (ov-st vw vh)
                   (let* ((live-cur (egaf-ui--resolve-app-typography
                                     target-app ov-st current))
                          (rad-c (float (or (plist-get ov-st :radius-control) 8.0)))
                          (bw (float (or (plist-get ov-st :border-width) 1.0)))
                          (mw (min 262.0 (max 196.0 (- (float vw) 16.0))))
                          (est-h (+ 16.0 (* 40.0 (float (length entries)))))
                          (px (max 8.0 (min (- (float vw) mw 8.0) (- x (* 0.5 mw)))))
                          (py (max 8.0 (min (- (float vh) est-h 8.0) (+ y 12.0)))))
                     (egaf-portal
                      :key "egaf-rt-typo-popup" :x px :y py :z 270
                      :on-dismiss (lambda (_e) (egaf-overlay-clear target-app :popup))
                      (egaf-vstack
                       :width mw :padding 6.0 :gap 2.0
                       :bg (plist-get ov-st :surface-elevated)
                       :border (plist-get ov-st :border-strong) :border-width bw
                       :radius rad-c
                       :shadow (list :blur 18.0 :dy 6.0 :color (plist-get ov-st :shadow-md))
                       :on-click #'ignore
                       (mapcar
                        (lambda (entry)
                          (egaf-ui--render-typography-option-row
                           ov-st entry live-cur
                           (lambda (pid lbl _e)
                             (egaf-overlay-clear target-app :popup)
                             (egaf-ui--set-app-typography
                              target-app pid apply-typography on-select lbl))))
                        entries)))))))))))
    (if compact
        (egaf-ui-icon-button
         'typography
         :key (or key btn-id) :id btn-id
         :size 28.0 :variant variant :radius radius :style st
         :tooltip tip :on-click open-menu)
      (egaf-ui-button
       (concat (or clean-pfx "") cur-lbl)
       :key (or key btn-id) :id btn-id
       :icon 'typography
       :variant variant :size size :radius radius :style st
       :tooltip tip :on-click open-menu))))

(cl-defun egaf-ui-theme-button (&key app themes current apply-theme
                                     (size 'xs) (variant 'ghost) (radius 8.0)
                                     compact cycle on-select tooltip key id style)
  "Create a state-reflective `[◐ 原生 / ☀ 浅色 / ☾ 深色]' theme button."
  (let* ((st (egaf-ui--st style))
         (target-app (or app (egaf-use-app) (egaf-buffer-app)))
         (entries (or themes egaf-ui--default-themes))
         (cur-th (egaf-ui--resolve-app-theme target-app st current))
         (cur-row (assq cur-th entries))
         (cur-lbl (or (nth 1 cur-row) (egaf-theme-label cur-th)))
         (cur-ico (or (plist-get (nthcdr 2 cur-row) :icon)
                      (egaf-theme-icon cur-th st)))
         (btn-id (or id 'egaf-theme-btn))
         (tip (or tooltip
                  (format "外观主题：%s (t 快捷切换)" cur-lbl)))
         (on-press
          (lambda (ev)
            (when (and target-app (egaf-live-p target-app))
              (if cycle
                  (let* ((ids (mapcar #'car entries))
                         (tail (cdr (memq cur-th ids)))
                         (nxt (or (car tail) (car ids)))
                         (nlbl (or (nth 1 (assq nxt entries))
                                   (egaf-theme-label nxt))))
                    (egaf-ui--set-app-theme
                     target-app nxt apply-theme on-select nlbl))
                (let ((menu-items
                       (mapcar
                        (lambda (row)
                          (let* ((tid (nth 0 row))
                                 (tlbl (or (nth 1 row) (egaf-theme-label tid)))
                                 (rest (nthcdr 2 row))
                                 (long-lbl (or (plist-get rest :long) tlbl))
                                 (ico (or (plist-get rest :icon)
                                          (egaf-theme-icon tid st)))
                                 (act (eq tid cur-th)))
                            (list long-lbl
                                  (lambda (_e)
                                    (egaf-ui--set-app-theme
                                     target-app tid apply-theme on-select tlbl))
                                  :icon (if act 'check ico)
                                  :shortcut (when act "t"))))
                        entries)))
                  (egaf-ui-popup-menu target-app ev menu-items)))))))
    (if compact
        (egaf-ui-icon-button
         cur-ico
         :key (or key btn-id) :id btn-id
         :size 28.0 :variant variant :radius radius :style st
         :tooltip tip :on-click on-press)
      (egaf-ui-button
       cur-lbl
       :key (or key btn-id) :id btn-id
       :icon cur-ico
       :variant variant :size size :radius radius :style st
       :tooltip tip :on-click on-press))))

(cl-defun egaf-ui-appearance-button (&key app themes current-theme apply-theme
                                          presets current-typography apply-typography
                                          (label "外观") (size 'xs) (variant 'ghost)
                                          (radius 8.0) compact
                                          on-theme-select on-font-select
                                          on-open-settings
                                          (settings-label "更多偏好设置…")
                                          (settings-shortcut ",")
                                          tooltip key id style)
  "Create a unified `[Aa 外观]' control opening a Quick Appearance Popover."
  (let* ((st (egaf-ui--st style))
         (target-app (or app (egaf-use-app) (egaf-buffer-app)))
         (th-entries (or themes egaf-ui--default-themes))
         (ty-entries (or presets egaf-typography-presets))
         (cur-th (egaf-ui--resolve-app-theme target-app st current-theme))
         (cur-ty (egaf-ui--resolve-app-typography target-app st current-typography))
         (cur-th-lbl (or (nth 1 (assq cur-th th-entries))
                         (egaf-theme-label cur-th)))
         (cur-ty-lbl (or (plist-get (egaf-typography-preset cur-ty) :label) "字体"))
         (btn-id (or id 'egaf-appearance-btn))
         (tip (or tooltip
                  (format "外观与排版：%s · %s (t 切主题 / F 切字体)"
                          cur-th-lbl cur-ty-lbl)))
         (open-popover
          (lambda (ev)
            (when (and target-app (egaf-live-p target-app))
              (let ((x (float (or (and (consp ev) (plist-get ev :x)) 48.0)))
                    (y (float (or (and (consp ev) (plist-get ev :y)) 36.0))))
                (egaf-overlay-clear target-app :tooltip)
                (egaf-overlay-set
                 target-app :popup
                 (lambda (ov-st vw vh)
                   (let* ((live-th (egaf-ui--resolve-app-theme
                                    target-app ov-st nil))
                          (live-ty (egaf-ui--resolve-app-typography
                                    target-app ov-st nil))
                          (ui-pct (round (* 100.0 (egaf-app-effective-scale target-app))))
                          (rad-c (float (or (plist-get ov-st :radius-control) 8.0)))
                          (bw (float (or (plist-get ov-st :border-width) 1.0)))
                          (mw (min 286.0 (max 220.0 (- (float vw) 16.0))))
                          (est-h (+ 126.0
                                    (* 39.0 (float (length ty-entries)))
                                    (if on-open-settings 38.0 0.0)))
                          (px (max 8.0 (min (- (float vw) mw 8.0) (- x (* 0.65 mw)))))
                          (py (max 8.0 (min (- (float vh) est-h 8.0) (+ y 14.0)))))
                     (egaf-portal
                      :key "egaf-rt-appearance-pop" :x px :y py :z 270
                      :on-dismiss (lambda (_e) (egaf-overlay-clear target-app :popup))
                      (egaf-vstack
                       :id 'egaf-appearance-popover
                       :width mw :padding 8.0 :gap 6.0
                       :bg (plist-get ov-st :surface-elevated)
                       :border (plist-get ov-st :border-strong) :border-width bw
                       :radius rad-c
                       :shadow (list :blur 22.0 :dy 8.0 :color (plist-get ov-st :shadow-lg))
                       :on-click #'ignore
                       ;; 1. 3-State Theme Segmented Control
                       (egaf-hstack
                        :width 'fill :height 30.0 :padding 2.5 :gap 3.0 :align 'center
                        :radius (max 5.0 (- rad-c 1.0))
                        :bg (plist-get ov-st :bg-subtle)
                        :border (list 1.0 (plist-get ov-st :border-subtle))
                        (mapcar
                         (lambda (row)
                           (let* ((tid (nth 0 row))
                                  (tlbl (or (nth 1 row) (egaf-theme-label tid)))
                                  (rest (nthcdr 2 row))
                                  (ico (or (plist-get rest :icon)
                                           (egaf-theme-icon tid ov-st)))
                                  (act (eq tid live-th))
                                  (fg (if act
                                          (plist-get ov-st :text)
                                        (plist-get ov-st :text-secondary))))
                             (egaf-hstack
                              :key (format "ap-th-%s" tid)
                              :id (intern (format "egaf-app-theme-seg-%s" tid))
                              :flex 1.0 :height 24.0 :gap 4.5 :radius (max 4.0 (- rad-c 3.0))
                              :align 'center :justify 'center :cursor 'hand
                              :bg (when act (plist-get ov-st :surface-elevated))
                              :border (when act (list 1.0 (plist-get ov-st :border)))
                              :hover (unless act (list :bg (plist-get ov-st :surface-hover)))
                              :on-click
                              (lambda (_e)
                                (egaf-ui--set-app-theme
                                 target-app tid apply-theme on-theme-select tlbl))
                              (egaf-icon ico :size 12.0
                                         :color (if act (plist-get ov-st :accent) fg))
                              (egaf-text tlbl :size 11.5
                                         :weight (if act 'bold 'medium)
                                         :color fg :ellipsis nil))))
                         th-entries))
                       (egaf-divider :color (plist-get ov-st :border-subtle))
                       ;; 2. Live-Font-Rendered Typography List
                       (egaf-vstack :width 'fill :gap 2.0
                         (mapcar
                          (lambda (entry)
                            (egaf-ui--render-typography-option-row
                             ov-st entry live-ty
                             (lambda (pid lbl _e)
                               (egaf-ui--set-app-typography
                                target-app pid apply-typography on-font-select lbl))
                             "egaf-app-typo-opt"))
                          ty-entries))
                       (egaf-divider :color (plist-get ov-st :border-subtle))
                       ;; 3. Compact Zoom Scale Row
                       (egaf-hstack :width 'fill :padding '(2 6) :justify 'between :align 'center
                         (egaf-text "界面缩放" :size 11.5 :color (plist-get ov-st :text-muted))
                         (egaf-hstack :gap 4.0 :align 'center
                           (egaf-ui-button "−" :id 'egaf-app-zoom-out
                                           :variant 'ghost :size 'xs :width 24.0
                                           :style ov-st
                                           :on-click (lambda (_e) (egaf-zoom-out target-app)))
                           (egaf-ui-button (format "%d%%" ui-pct)
                                           :id 'egaf-app-zoom-reset
                                           :variant 'secondary :size 'xs
                                           :style ov-st
                                           :tooltip "点击重置为自动 DPI 缩放"
                                           :on-click (lambda (_e) (egaf-zoom-reset target-app)))
                           (egaf-ui-button "+" :id 'egaf-app-zoom-in
                                           :variant 'ghost :size 'xs :width 24.0
                                           :style ov-st
                                           :on-click (lambda (_e) (egaf-zoom-in target-app)))))
                       ;; 4. Optional Jump to Full Preferences View
                       (when (functionp on-open-settings)
                         (list
                          (egaf-divider :color (plist-get ov-st :border-subtle))
                          (egaf-hstack
                           :id 'egaf-app-open-settings
                           :width 'fill :padding '(6 10) :gap 8.0 :align 'center
                           :radius (max 4.0 (- rad-c 2.0)) :cursor 'hand
                           :hover (list :bg (plist-get ov-st :surface-hover))
                           :on-click (lambda (_e)
                                       (egaf-overlay-clear target-app :popup)
                                       (funcall on-open-settings))
                           (egaf-icon 'settings :size 13.0
                                      :color (plist-get ov-st :text-secondary))
                           (egaf-text settings-label :flex 1.0 :size 12.0
                                      :color (plist-get ov-st :text) :ellipsis t)
                           (when settings-shortcut
                             (egaf-text settings-shortcut :size 11.0
                                        :font (plist-get ov-st :font-mono)
                                        :color (plist-get ov-st :text-subtle)
                                        :ellipsis nil)))))))))))))))
    (if compact
        (egaf-ui-icon-button
         'typography
         :key (or key btn-id) :id btn-id
         :size 28.0 :variant variant :radius radius :style st
         :tooltip tip :on-click open-popover)
      (egaf-ui-button
       (or label "外观")
       :key (or key btn-id) :id btn-id
       :icon 'typography
       :variant variant :size size :radius radius :style st
       :tooltip tip :on-click open-popover))))

(cl-defun egaf-ui-appearance-settings-section (&key app
                                                    (title "外观与中英排版")
                                                    (subtitle "定制明暗主题、精选字体栈与中英文光学配平")
                                                    themes current-theme apply-theme
                                                    presets current-typography apply-typography
                                                    (show-combinator t)
                                                    (show-scale t)
                                                    (show-global-save t)
                                                    on-change key id style)
  "Create a framework-standard `Appearance & CJK×Latin Typography' settings card."
  (let* ((st (egaf-ui--st style))
         (target-app (or app (egaf-use-app) (egaf-buffer-app)))
         (th-entries (or themes egaf-ui--default-themes))
         (ty-entries (or presets egaf-typography-presets))
         (cur-th (egaf-ui--resolve-app-theme target-app st current-theme))
         (cur-ty (egaf-ui--resolve-app-typography target-app st current-typography))
         (ty-pl (egaf-typography-preset cur-ty))
         (cur-lat (or (plist-get ty-pl :latin)
                      (egaf-ui--tok st :typography-latin)
                      "PragmataPro"))
         (cur-cjk (or (plist-get ty-pl :cjk)
                      (egaf-ui--tok st :typography-cjk)
                      "LXGW WenKai"))
         (lat-choices (or (cl-remove-if-not
                           (lambda (e) (plist-get (cdr e) :installed))
                           (egaf-available-font-choices 'latin))
                          (egaf-available-font-choices 'latin)))
         (cjk-choices (or (cl-remove-if-not
                           (lambda (e) (plist-get (cdr e) :installed))
                           (egaf-available-font-choices 'cjk))
                          (egaf-available-font-choices 'cjk)))
         (cur-lat-lbl (or (plist-get (cdr (assoc cur-lat egaf-latin-font-catalog)) :label)
                          cur-lat))
         (cur-cjk-lbl (or (plist-get (cdr (assoc cur-cjk egaf-cjk-font-catalog)) :label)
                          cur-cjk))
         (ui-pct (if (and target-app (egaf-app-p target-app))
                     (round (* 100.0 (egaf-app-effective-scale target-app)))
                   100))
         (notify-change (lambda ()
                          (when (functionp on-change)
                            (funcall on-change)))))
    (egaf-ui-settings-section
     title
     :key (or key 'egaf-sec-appearance)
     :id (or id 'egaf-sec-appearance)
     :subtitle subtitle
     :style st
     :right
     (when (and show-global-save target-app)
       (egaf-ui-button
        "设为全局默认"
        :id 'egaf-set-save-global
        :variant 'ghost :size 'xs :icon 'check :style st
        :tooltip "将当前主题与字体保存为所有 EGAF 应用的默认外观"
        :on-click
        (lambda (_e)
          (let ((std-pal (if (memq cur-th '(emacs light dark))
                             cur-th
                           (if (plist-get st :dark) 'dark 'light))))
            (egaf-save-global-appearance :palette std-pal :typography cur-ty)
            (egaf-ui-notify target-app "已保存为 EGAF 全局默认外观"
                            :variant 'success)))))
     ;; Row 1: Theme Mode
     (egaf-ui-settings-row
      "界面外观主题"
      (egaf-hstack :gap 6.0 :align 'center :wrap t
        (mapcar
         (lambda (row)
           (let* ((tid (nth 0 row))
                  (tlbl (or (nth 1 row) (egaf-theme-label tid)))
                  (rest (nthcdr 2 row))
                  (long-lbl (or (plist-get rest :long) tlbl))
                  (ico (or (plist-get rest :icon) (egaf-theme-icon tid st)))
                  (act (eq tid cur-th)))
             (egaf-ui-button
              long-lbl
              :key (format "set-th-%s" tid)
              :id (intern (format "egaf-set-theme-%s" tid))
              :icon ico :size 'xs :radius 6.0
              :variant (if act 'secondary 'ghost)
              :active act :style st
              :on-click
              (lambda (_e)
                (egaf-ui--set-app-theme target-app tid apply-theme nil tlbl)
                (funcall notify-change)))))
         th-entries))
      :description "原生模式基于 OKLCH 自动提取当前 Emacs 背景色相与明暗层次 (快捷键 t)"
      :style st)
     ;; Row 2: Curated Typography Presets + Read-Only Live Specimen
     (egaf-ui-settings-row
      "精选排版组合"
      (egaf-vstack :gap 8.0 :align 'end
        (egaf-hstack :gap 6.0 :align 'center :justify 'end :wrap t
          (mapcar
           (lambda (entry)
             (let* ((meta (egaf-ui--typography-entry-meta entry))
                    (pid (plist-get meta :id))
                    (lbl (plist-get meta :label))
                    (hint (plist-get meta :hint))
                    (act (and (symbolp cur-ty)
                              (eq (egaf-normalize-typography-id cur-ty) pid))))
               (egaf-ui-button
                lbl
                :key (format "set-ty-%s" pid)
                :id (intern (format "egaf-set-typo-%s" pid))
                :size 'xs :radius 6.0
                :variant (if act 'secondary 'ghost)
                :active act :style st
                :tooltip hint
                :on-click
                (lambda (_e)
                  (egaf-ui--set-app-typography target-app pid apply-typography nil lbl)
                  (funcall notify-change)))))
           ty-entries))
        (egaf-hstack :padding '(5 10) :radius 6.0 :gap 8.0 :align 'center
                     :bg (egaf-ui--tok st :bg-subtle)
          (egaf-text (format "%s · The quick brown fox 跃过 12:34 的桌面时光"
                             (or (plist-get ty-pl :hint)
                                 (plist-get ty-pl :label)
                                 "排版预览"))
                     :size 12.0
                     :font (plist-get st :font-sans)
                     :color (egaf-ui--tok st :text-secondary)
                     :ellipsis t)))
      :description "内置中英字面率光学缩放补偿与等宽数字通道，切换主题不重置字体 (快捷键 F)"
      :style st)
     ;; Row 3: Custom Latin x CJK Independent Combinator
     (when show-combinator
       (egaf-ui-settings-row
        "中英文自由搭配"
        (egaf-hstack :gap 6.0 :align 'center :wrap t
          (egaf-ui-button
           (format "西文：%s" cur-lat-lbl)
           :id 'egaf-set-latin-btn
           :variant 'secondary :size 'xs :radius 6.0
           :icon-right 'chevron-down :style st
           :tooltip "单独选择英文、数字与半角符号字体"
           :on-click
           (lambda (ev)
             (when (and target-app (egaf-live-p target-app))
               (egaf-ui-popup-menu
                target-app ev
                (mapcar
                 (lambda (ent)
                   (let* ((fam (car ent))
                          (pl (cdr ent))
                          (lbl (or (plist-get pl :label) fam))
                          (hint (or (plist-get pl :hint) ""))
                          (act (equal fam cur-lat)))
                     (list (if (string-empty-p hint)
                               lbl
                             (format "%s · %s" lbl hint))
                           (lambda (_e)
                             (let ((pair (egaf-typography-pair fam cur-cjk)))
                               (egaf-ui--set-app-typography
                                target-app pair apply-typography nil
                                (plist-get pair :hint))
                               (funcall notify-change)))
                           :icon (when act 'check))))
                 lat-choices)))))
          (egaf-text "×" :size 12.0 :color (egaf-ui--tok st :text-muted))
          (egaf-ui-button
           (format "中文：%s" cur-cjk-lbl)
           :id 'egaf-set-cjk-btn
           :variant 'secondary :size 'xs :radius 6.0
           :icon-right 'chevron-down :style st
           :tooltip "单独选择汉字与中文标点字体（自动匹配字面率光学缩放）"
           :on-click
           (lambda (ev)
             (when (and target-app (egaf-live-p target-app))
               (egaf-ui-popup-menu
                target-app ev
                (mapcar
                 (lambda (ent)
                   (let* ((fam (car ent))
                          (pl (cdr ent))
                          (lbl (or (plist-get pl :label) fam))
                          (sc (or (plist-get pl :scale) 1.0))
                          (act (equal fam cur-cjk)))
                     (list (if (> (abs (- sc 1.0)) 0.009)
                               (format "%s (@%.2fx 光学配平)" lbl sc)
                             lbl)
                           (lambda (_e)
                             (let ((pair (egaf-typography-pair cur-lat fam)))
                               (egaf-ui--set-app-typography
                                target-app pair apply-typography nil
                                (plist-get pair :hint))
                               (funcall notify-change)))
                           :icon (when act 'check))))
                 cjk-choices))))))
        :description "仅列出本机已安装的精品屏幕字体，混搭时自动按汉字字面率补齐 @scale 系数"
        :style st))
     ;; Row 4: UI Scale Ratio
     (when (and show-scale target-app)
       (let* ((sc-spec (egaf-app-scale-spec target-app))
              (auto-sc-p (memq sc-spec '(nil auto inherit))))
         (egaf-ui-settings-row
          "界面矢量缩放"
          (egaf-hstack :gap 5.0 :align 'center :wrap t
            (egaf-ui-button (if auto-sc-p (format "自动 (%d%%)" ui-pct) "自动")
                            :id 'egaf-set-scale-auto
                            :size 'xs :radius 6.0 :style st
                            :variant (if auto-sc-p 'secondary 'ghost)
                            :active auto-sc-p
                            :tooltip "跟随屏幕系统 DPI 与 Emacs 基准字号自动缩放"
                            :on-click (lambda (_e)
                                        (egaf-zoom-reset target-app)
                                        (funcall notify-change)))
            (cl-loop for pct in '(90 100 115 125 150)
                     collect
                     (let ((p pct)
                           (act (and (not auto-sc-p) (= ui-pct pct))))
                       (egaf-ui-button
                        (format "%d%%" p)
                        :key (format "set-sc-%d" p)
                        :id (intern (format "egaf-set-scale-%d" p))
                        :size 'xs :radius 6.0 :style st
                        :variant (if act 'secondary 'ghost)
                        :active act
                        :on-click
                        (lambda (_e)
                          (egaf-set-scale target-app (cons :fixed (/ (float p) 100.0)))
                          (funcall notify-change)))))
            (egaf-ui-button "−" :id 'egaf-set-scale-dec
                            :variant 'ghost :size 'xs :width 26.0 :radius 6.0 :style st
                            :on-click (lambda (_e)
                                        (egaf-zoom-out target-app)
                                        (funcall notify-change)))
            (egaf-ui-button "+" :id 'egaf-set-scale-inc
                            :variant 'ghost :size 'xs :width 26.0 :radius 6.0 :style st
                            :on-click (lambda (_e)
                                        (egaf-zoom-in target-app)
                                        (funcall notify-change))))
          :description "纯矢量 1x dp 坐标系，调节缩放不模糊文字与图标 (C-x C-+ / C-x C-- / C-x C-0)"
          :style st))))))

(cl-defun egaf-ui-preferences-open (&optional app &key (title "偏好设置")
                                              subtitle themes current-theme apply-theme
                                              presets current-typography apply-typography
                                              extra-sections (width 640.0))
  "Open a standard centered Portal Preferences dialog on single-view EGAF APP."
  (interactive)
  (let ((a (or app (egaf-buffer-app))))
    (when (and a (egaf-live-p a))
      (if (assq :modal (egaf-app-overlays a))
          (egaf-overlay-clear a :modal)
        (let ((close-fn (lambda (&rest _) (egaf-overlay-clear a :modal))))
          (egaf-overlay-set
           a :modal
           (lambda (style vw vh)
             (let* ((bw (float (or (plist-get style :border-width) 1.0)))
                    (card-w (min (float width) (max 280.0 (- (float vw) 32.0))))
                    (max-body-h (max 220.0 (- (float vh) 140.0))))
               (egaf-portal
                :key "egaf-rt-prefs" :placement 'center :z 245
                :backdrop (egaf--resolve-scrim (plist-get style :scrim)
                                               (plist-get style :dark))
                :focus-trap t
                :on-dismiss close-fn
                (egaf-vstack
                 :id 'egaf-preferences-modal
                 :width card-w :padding 18.0 :gap 14.0
                 :bg (plist-get style :surface-elevated)
                 :border (plist-get style :border-strong) :border-width bw
                 :radius (float (or (plist-get style :radius-xl) 12.0))
                 :shadow (list :blur 26.0 :dy 8.0 :color (plist-get style :shadow-lg))
                 :on-click #'ignore
                 (egaf-hstack :width 'fill :justify 'between :align 'center :gap 10.0
                   (egaf-vstack :gap 2.0 :flex 1.0
                     (egaf-text title :size 15.5 :weight 'bold
                                :color (plist-get style :text))
                     (when subtitle
                       (egaf-text subtitle :size 11.5
                                  :color (plist-get style :text-muted) :wrap t)))
                   (egaf-ui-button "完成" :id 'egaf-prefs-done-btn
                                   :variant 'secondary :size 'xs :radius 6.0
                                   :style style :on-click close-fn))
                 (egaf-scroll :key 'egaf-prefs-scroll :scroll-id 'egaf-prefs-scroll
                              :width 'fill :max-height max-body-h
                              :overflow-x 'hidden :show-scrollbar t
                   (egaf-vstack :width 'fill :gap 14.0
                     (egaf-ui-appearance-settings-section
                      :app a :style style
                      :themes themes :current-theme current-theme :apply-theme apply-theme
                      :presets presets :current-typography current-typography
                      :apply-typography apply-typography)
                     (when (functionp extra-sections)
                       (funcall extra-sections a style))))))))
           :on-dismiss nil)))))
  t)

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
             (eff-hl (or headless
                         (and (egaf-live-p host-app)
                              (not (egaf-has-view-p host-app)))))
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
      ;; Auto-reprobe whenever user switches back into this buffer or frame after
      ;; installing Node.js externally (e.g. `winget` / `.msi` / `brew`) so the
      ;; banner dismisses itself on reveal without requiring a manual button click.
      (egaf-use-effect
       :nodejs-reveal-watch (list show-p busy)
       (lambda ()
         (when (and show-p (not busy) (not noninteractive) app (egaf-live-p app))
           (let* ((last-probe (list (float-time)))
                  (check-fn
                   (lambda (&rest _)
                     (when (and (egaf-live-p app)
                                (> (- (float-time) (car last-probe)) 1.0))
                       (let ((buf (egaf-app-buffer app)))
                         (when (and (buffer-live-p buf)
                                    (get-buffer-window buf 'visible))
                           (setcar last-probe (float-time))
                           (let* ((pvar (car prog-var-cell))
                                  (cur-p (or (and (symbolp pvar) (boundp pvar)
                                                  (symbol-value pvar))
                                             program))
                                  (fresh (egaf-nodejs-info cur-p min-major t)))
                             (when (plist-get fresh :ok)
                               (run-hook-with-args 'egaf-nodejs-ready-hook fresh)))))))))
             (add-hook 'window-buffer-change-functions check-fn)
             (add-hook 'window-selection-change-functions check-fn)
             (when (boundp 'after-focus-change-function)
               (add-function :after after-focus-change-function check-fn))
             (lambda ()
               (remove-hook 'window-buffer-change-functions check-fn)
               (remove-hook 'window-selection-change-functions check-fn)
               (when (boundp 'after-focus-change-function)
                 (remove-function after-focus-change-function check-fn)))))))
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
