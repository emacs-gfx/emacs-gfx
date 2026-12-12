;;; egaf-widgets.el --- Style-aware composable widgets & Portal components for EGAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Style-aware, override-ready composable widget kit for EGAF.
;; Every widget automatically inherits the active `Palette x Aesthetic x
;; Render-Override' style from Context (`egaf-use-style') without requiring
;; callers to thread a theme argument through every call site.
;;
;; Complex stateful controls (`egaf-dropdown') are built with
;; `egaf-defcomponent' + `egaf-portal', encapsulating their own local signals
;; and escaping ancestor scroll/clip bounds cleanly.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf-signal)
(require 'egaf-style)
(require 'egaf-node)
(require 'egaf-component)
(require 'egaf-runtime)
(require 'egaf-headless)
(declare-function egaf-dom-draft-items "egaf-dom" (app collection fallback-items))
(declare-function egaf-dom-has-action-at-point-p "egaf-dom" ())
(declare-function egaf-dom-point-on-other-action-p "egaf-dom" (collection-or-scroll-id))
(declare-function egaf-dom-should-delegate-motion-p "egaf-dom" (collection-id step cur-idx nrows))
(declare-function egaf-dom-step-line "egaf-dom" (delta))
(declare-function egaf-dom-activate-at-point "egaf-dom" ())

(defun egaf--st (&optional explicit)
  "Return EXPLICIT style plist if given, else active Context style."
  (or explicit (egaf-use-style)))

(defun egaf--tok (st key &optional fallback)
  "Shorthand lookup for token KEY in style plist ST."
  (let ((v (plist-get st key)))
    (if (or v (plist-member st key)) v fallback)))

(defun egaf--dense (st px)
  "Scale spacing PX by active aesthetic `:density' in ST."
  (* (float px) (float (or (egaf--tok st :density) 1.0))))

(defun egaf--resolve-bind (bind)
  "Resolve BIND (`egaf-ref', `egaf-computed', or app state keyword) to a signal."
  (cond
   ((null bind) nil)
   ((egaf-signal-p bind) bind)
   ((keywordp bind)
    (when-let* ((app (or (egaf-use-app) (egaf-buffer-app))))
      (egaf-bind app bind)))
   (t nil)))

(defun egaf--bind-read (bind fallback)
  "Read current value from reactive ref or state key BIND, else FALLBACK."
  (let ((sig (egaf--resolve-bind bind)))
    (if sig
        (let ((v (egaf-sig-get sig)))
          (if (eq v 'egaf--missing) fallback v))
      fallback)))

(defun egaf--bind-write (bind on-change val)
  "Write VAL into reactive ref or state key BIND and invoke ON-CHANGE."
  (let ((sig (egaf--resolve-bind bind)))
    (when (and sig (egaf-ref-p sig))
      (egaf-sig-set sig val)))
  (when (functionp on-change)
    (funcall on-change val)))

;;;; Badges & Keycaps

(cl-defun egaf-badge (text &key (variant 'neutral) icon dot key id (size 'sm) style)
  "Create a style-aware badge displaying TEXT."
  (let* ((st (egaf--st style))
         (override (egaf-style-override st :render-badge)))
    (if (functionp override)
        (funcall override st text :variant variant :icon icon :dot dot
                 :key key :id id :size size)
      (let* ((bg (pcase variant
                   ('accent  (egaf--tok st :accent-soft))
                   ('success (egaf--tok st :success-soft))
                   ('warning (egaf--tok st :warning-soft))
                   ('danger  (egaf--tok st :danger-soft))
                   (_        (egaf--tok st :surface-2))))
             (fg (pcase variant
                   ('accent  (egaf--tok st :accent))
                   ('success (egaf--tok st :success))
                   ('warning (egaf--tok st :warning))
                   ('danger  (egaf--tok st :danger))
                   (_        (egaf--tok st :text-secondary))))
             (bd (pcase variant
                   ('accent  (egaf--tok st :accent-border))
                   (_        (egaf--tok st :border))))
             (bw (float (or (egaf--tok st :border-width) 1.0)))
             (rad (float (or (egaf--tok st :radius-badge) 999.0)))
             (pad (if (eq size 'xs) '(2 6) '(3 8)))
             (fsz (if (eq size 'xs) 10.0 11.0)))
        (egaf-hstack :key key :id id :no-stretch t :padding pad :gap 5.0
                     :align 'center :bg bg :border bd :border-width bw :radius rad
          (when dot
            (egaf-shape 'circle :width 6.0 :height 6.0 :r 3.0 :fill fg))
          (when icon
            (egaf-icon icon :size 11.0 :color fg))
          (egaf-text text :size fsz :color fg :weight 'medium :ellipsis nil))))))

(cl-defun egaf-keycap (label &key key id (size 20.0) style)
  "Create a keyboard shortcut keycap badge displaying LABEL."
  (let* ((st (egaf--st style))
         (rad (min 5.0 (float (or (egaf--tok st :radius-control) 5.0))))
         (bw (float (or (egaf--tok st :border-width) 1.0))))
    (egaf-box :key key :id id :min-width size :height size
              :padding '(0 5) :align 'center :justify 'center
              :bg (egaf--tok st :surface-2)
              :border (egaf--tok st :border-strong)
              :border-width bw :radius rad
      (egaf-text label :size 10.5
                 :font (egaf--tok st :font-mono)
                 :color (egaf--tok st :text-muted)
                 :align 'center :valign 'middle :ellipsis nil))))

;;;; Buttons (with tactile pointer-down active state & style override slot)

(cl-defun egaf-button (label &key (variant 'secondary) (size 'md)
                             icon icon-right dot dot-color badge keycap
                             disabled active tooltip radius
                             width key id data on-click (focusable t) style)
  "Create a modern style-aware interactive button with instant press feedback.
VARIANT is `cta', `primary', `secondary', `ghost', `danger', or `accent-soft'.
SIZE is `xs', `sm', `md', or `lg'."
  (let* ((st (egaf--st style))
         (is-disabled (or disabled (egaf-use-context :disabled nil)))
         (override (egaf-style-override st :render-button)))
    (if (functionp override)
        (funcall override st label :variant variant :size size
                 :icon icon :icon-right icon-right :badge badge :keycap keycap
                 :disabled is-disabled :active active :width width
                 :key key :id id :data data :on-click on-click
                 :focusable focusable)
      (let* ((h (egaf--dense st (pcase size ('xs 26.0) ('sm 30.0) ('lg 40.0) (_ 34.0))))
             (pad-x (egaf--dense st (pcase size ('xs 8.0) ('sm 10.0) ('lg 16.0) (_ 13.0))))
             (fsz (pcase size ('xs 11.0) ('sm 11.5) ('lg 13.5) (_ 12.5)))
             (rad (float (or radius (egaf--tok st :radius-control) 7.0)))
             (bw-base (float (or (egaf--tok st :border-width) 1.0)))
             (sh (and (not is-disabled) (not (eq variant 'ghost))
                      (egaf--tok st :shadow-button)))
             (bg (pcase variant
                   ('cta         (egaf--tok st :cta-bg))
                   ('primary     (egaf--tok st :accent))
                   ('accent-soft (egaf--tok st :accent-soft))
                   ('danger      (egaf--tok st :danger-soft))
                   ('ghost       (if active (egaf--tok st :surface-2) nil))
                   (_            (if active (egaf--tok st :surface-active)
                                   (egaf--tok st :surface-2)))))
             (hbg (pcase variant
                    ('cta         (egaf--tok st :cta-hover))
                    ('primary     (egaf--tok st :accent-hover))
                    ('accent-soft (egaf-color-mix (egaf--tok st :accent-soft)
                                                  (egaf--tok st :accent) 0.14))
                    ('danger      (egaf-color-mix (egaf--tok st :danger-soft)
                                                  (egaf--tok st :danger) 0.18))
                    ('ghost       (egaf--tok st :surface-hover))
                    (_            (egaf--tok st :surface-hover))))
             (abg (pcase variant
                    ('cta         (or (egaf--tok st :cta-active)
                                      (egaf-color-mix (egaf--tok st :cta-bg) "#000000" 0.18)))
                    ('primary     (egaf-color-mix (egaf--tok st :accent) "#000000" 0.18))
                    ('accent-soft (egaf-color-mix (egaf--tok st :accent-soft)
                                                  (egaf--tok st :accent) 0.26))
                    ('danger      (egaf-color-mix (egaf--tok st :danger-soft)
                                                  (egaf--tok st :danger) 0.30))
                    (_            (egaf--tok st :surface-active))))
             (bd (pcase variant
                   ('cta         (when (> bw-base 1.2) (egaf--tok st :border)))
                   ('primary     (when (> bw-base 1.2) (egaf--tok st :border)))
                   ('accent-soft (egaf--tok st :accent-border))
                   ('danger      (egaf-color-alpha (egaf--tok st :danger) 0.50))
                   ('ghost       nil)
                   (_            (if active (egaf--tok st :border-strong)
                                   (egaf--tok st :border)))))
             (hbd (pcase variant
                    ((or 'cta 'primary 'ghost) bd)
                    ('accent-soft (egaf--tok st :accent))
                    ('danger      (egaf--tok st :danger))
                    (_            (egaf--tok st :border-strong))))
             (fg (pcase variant
                   ('cta         (egaf--tok st :cta-text))
                   ('primary     (egaf--tok st :accent-text))
                   ('accent-soft (egaf--tok st :accent))
                   ('danger      (egaf--tok st :danger))
                   ('ghost       (if active (egaf--tok st :text)
                                   (egaf--tok st :text-secondary)))
                   (_            (egaf--tok st :text))))
             (wt (if (memq variant '(cta primary)) 'bold 'medium)))
        (egaf-hstack
         :key key :id id :width width :height h :padding (list 0 pad-x)
         :no-stretch (null width) :flex-shrink 0.0
         :gap 6.0 :align 'center :justify 'center
         :bg bg :border bd :border-width (if bd bw-base 0.0) :radius rad
         :shadow sh
         :tooltip tooltip
         :opacity (if is-disabled 0.45 1.0)
         :cursor (if is-disabled 'default 'hand)
         :focusable (and focusable (not is-disabled))
         :data data
         :hover-style (unless is-disabled
                        (append (list :bg hbg) (when hbd (list :border hbd))))
         :active-style (unless is-disabled (list :bg abg))
         :on-click (unless is-disabled on-click)
         (when dot
           (egaf-shape 'circle :width 6.0 :height 6.0 :r 3.0
                       :fill (or dot-color (if (stringp dot) dot fg))))
         (when icon
           (egaf-icon icon :size (if (memq size '(xs sm)) 12.5 14.0) :color fg))
         (when (and label (not (string-empty-p label)))
           (egaf-text label :size fsz :color fg :weight wt :ellipsis nil))
         (when badge
           (egaf-text (format "%s" badge) :size 10.5
                      :color (if (memq variant '(cta primary)) fg
                               (egaf--tok st :text-muted))
                      :ellipsis nil))
         (when keycap
           (egaf-keycap keycap :size 18.0 :style st))
         (when icon-right
           (egaf-icon icon-right :size (if (memq size '(xs sm)) 12.5 14.0) :color fg)))))))

(cl-defun egaf-icon-button (icon &key (size 30.0) (variant 'secondary)
                                 active active-color active-border
                                 color hover-bg active-bg radius
                                 tooltip key id data on-click
                                 (focusable t) style)
  "Create a compact square icon button displaying ICON."
  (let* ((st (egaf--st style))
         (rad (float (or radius (egaf--tok st :radius-control) 7.0)))
         (bw (float (or (egaf--tok st :border-width) 1.0)))
         (ghost-p (eq variant 'ghost))
         (bg (if ghost-p nil (egaf--tok st :surface-2)))
         (bd (cond
              ((and active active-border) (or active-color (egaf--tok st :accent-border)))
              ((and active (not ghost-p)) (or active-color (egaf--tok st :accent-border)))
              (ghost-p nil)
              (t (egaf--tok st :border))))
         (fg (if active
                 (or active-color (egaf--tok st :accent))
               (or color (egaf--tok st :text-secondary))))
         (hbg (or hover-bg (egaf--tok st :surface-hover)))
         (abg (or active-bg (egaf--tok st :surface-active))))
    (egaf-box :key key :id id :width size :height size :flex-shrink 0.0
              :align 'center :justify 'center
              :bg bg :border bd :border-width (if bd bw 0.0) :radius rad
              :tooltip tooltip
              :cursor 'hand :focusable focusable :data data
              :hover-style (append
                            (list :bg hbg)
                            (when bd
                              (list :border (or (and active active-color)
                                                (egaf--tok st :border-strong)))))
              :active-style (list :bg abg)
              :on-click on-click
      (egaf-icon icon :size (* size 0.46) :color fg))))

;;;; Segmented Control

(defun egaf-segmented (items &rest args)
  "Create a calm macOS-style segmented tab control with zero layout shift.
Accepts `(egaf-segmented ITEMS [VALUE] &key BIND ON-CHANGE ITEM-WIDTH
HEIGHT KEY ID STYLE)'."
  (let ((value (when (and args (not (keywordp (car args))))
                 (pop args))))
    (cl-destructuring-bind (&key bind on-change item-width
                                 (height 28.0) key id style)
        args
      (let* ((st (egaf--st style))
             (vw (car (egaf-use-viewport)))
             (nitems (max 1 (length items)))
             (eff-iw (when (numberp item-width)
                       (let ((need (+ (* nitems (+ (float item-width) 2.0)) 32.0)))
                         (if (< vw need)
                             (max 46.0 (/ (- vw 34.0 (* 2.0 nitems)) (float nitems)))
                           (float item-width)))))
             (eff-pad (if (and eff-iw (< eff-iw 62.0)) '(0 5) '(0 11)))
             (eff-bind (egaf--resolve-bind bind))
             (cur-val (egaf--bind-read eff-bind value))
             (dark-p (egaf--tok st :dark))
             (rad (min 7.0 (float (or (egaf--tok st :radius-control) 7.0))))
             (in-rad (max 0.0 (- rad 1.5)))
             (bw (float (or (egaf--tok st :border-width) 1.0)))
             (track-bg (if dark-p
                           (egaf-color-alpha "#ffffff" 0.06)
                         (egaf-color-alpha "#000000" 0.055)))
             (pill-bg (if dark-p
                          (egaf-color-alpha "#ffffff" 0.14)
                        "#ffffff"))
             (pill-bd (if dark-p
                          (egaf-color-alpha "#ffffff" 0.10)
                        (egaf-color-alpha "#000000" 0.07)))
             (pill-sh (if (and (<= bw 1.2) (not dark-p))
                          '(:x 0.0 :y 0.5 :blur 1.5 :color "#00000014")
                        nil)))
        (egaf-hstack
         :key key :id id :no-stretch t :flex-shrink 0.0
         :height height :padding 2.0 :gap 2.0
         :align 'center
         :bg track-bg
         :border (when (> bw 1.2) (egaf--tok st :border))
         :border-width (if (> bw 1.2) bw 0.0)
         :radius rad
         :dom (list :role 'tabs
                    :items
                    (cl-loop for item in items
                             for sym = (car item)
                             for lbl = (if (consp (cdr item)) (nth 1 item) (cdr item))
                             for cnt = (and (consp (cdr item)) (nth 2 item))
                             collect
                             (let ((target sym))
                               (list :id sym
                                     :label (if cnt (format "%s (%s)" lbl cnt) lbl)
                                     :active (equal sym cur-val)
                                     :on-activate
                                     (lambda ()
                                       (egaf--bind-write eff-bind on-change target))))))
         (cl-loop for item in items
                  for sym = (car item)
                  for lbl = (if (consp (cdr item)) (nth 1 item) (cdr item))
                  for cnt = (and (consp (cdr item)) (nth 2 item))
                  for tip = (and (consp (cdr item)) (nth 3 item))
                  for is-active = (equal sym cur-val)
                  collect
                  (let ((target sym))
                    (egaf-hstack
                     :key (format "seg-%s" sym)
                     :id (if (and id (symbolp id))
                             (intern (format "%s-%s" id sym))
                           (cons 'seg sym))
                     :width eff-iw
                     :height (- height 4.0)
                     :padding eff-pad
                     :gap 5.0
                     :align 'center
                     :justify (if cnt 'between 'center)
                     :radius in-rad
                     :bg (if is-active pill-bg nil)
                     :border (if is-active pill-bd nil)
                     :border-width (if is-active 0.5 0.0)
                     :shadow (if is-active pill-sh nil)
                     :tooltip tip
                     :cursor 'hand
                     :focusable t
                     :hover-style (unless is-active
                                    (list :bg (egaf-color-alpha (egaf--tok st :text) 0.05)))
                     :active-style (list :bg pill-bg)
                     :on-click (lambda (_ev)
                                 (egaf--bind-write eff-bind on-change target))
                     (egaf-text lbl :size 12.0
                                :color (if is-active
                                           (egaf--tok st :text)
                                         (egaf--tok st :text-muted))
                                :weight (if is-active 'medium 'normal)
                                :ellipsis nil)
                     (when cnt
                       (egaf-text (format "%s" cnt) :size 11.0
                                  :font "tabular"
                                  :color (if is-active
                                             (egaf--tok st :text-secondary)
                                           (egaf--tok st :text-subtle))
                                  :ellipsis nil))))))))))

;;;; Cards

(defun egaf-card (&rest args)
  "Create an aesthetic-aware surface card from leading props and children."
  (let* ((split (egaf--split-props-and-children args))
         (props (car split))
         (children (cdr split))
         (st (egaf--st (plist-get props :style)))
         (override (egaf-style-override st :render-card)))
    (if (functionp override)
        (funcall override st props children)
      (let* ((selected (plist-get props :selected))
             (pad (if (plist-member props :padding) (plist-get props :padding)
                    (egaf--dense st 14.0)))
             (rad (if (plist-member props :radius) (plist-get props :radius)
                    (float (or (egaf--tok st :radius-card) 10.0))))
             (bg (or (plist-get props :bg)
                     (if selected (egaf--tok st :surface-2)
                       (egaf--tok st :surface))))
             (bd (or (plist-get props :border)
                     (if selected (egaf--tok st :border-focus)
                       (egaf--tok st :border))))
             (bw (or (plist-get props :border-width)
                     (if selected
                         (float (or (egaf--tok st :selected-border-width) 2.0))
                       (float (or (egaf--tok st :card-border-width) 1.0)))))
             (sh (if (plist-member props :shadow) (plist-get props :shadow)
                   (egaf--tok st :shadow-card)))
             (interactive (or (plist-get props :on-click)
                              (plist-get props :on-double-click)
                              (plist-get props :on-context-menu)
                              (plist-get props :focusable)))
             (hover-st (or (plist-get props :hover-style)
                           (when (and interactive (not selected))
                             (list :bg (egaf--tok st :surface-hover)
                                   :border (egaf--tok st :border-strong))))))
        (apply #'egaf-vstack
               (append (list :padding pad :radius rad :bg bg :border bd
                             :border-width bw :shadow sh
                             :cursor (when interactive 'hand)
                             :hover-style hover-st)
                       props
                       children))))))

;;;; Search Bar & In-Canvas Editable Input

(defun egaf-search-bar (&rest args)
  "Create an interactive search bar (`:bind'/`:model' or `:on-search')."
  (let ((value (when (and args (not (keywordp (car args))))
                 (pop args))))
    (cl-destructuring-bind (&key bind model (placeholder "Filter…")
                                 (keycap "/") (width 196.0) flex (height 28.0) radius
                                 tooltip key id input-id on-change on-submit
                                 on-focus on-blur on-search on-clear style)
        args
      (let* ((st (egaf--st style))
             (eff-width (if flex nil width))
             (eff-model (egaf--resolve-bind (or bind model)))
             (rad (float (or radius (egaf--tok st :radius-control) 7.0)))
             (bw (float (or (egaf--tok st :border-width) 1.0)))
             (cur-str (if eff-model
                          (let ((v (egaf-sig-get eff-model)))
                            (if (or (null v) (eq v 'egaf--missing)) "" v))
                        (or value "")))
             (has-val (and (stringp cur-str) (not (string-empty-p (string-trim cur-str)))))
             (live-edit (or eff-model on-change (null on-search)))
             (bg (if has-val (egaf--tok st :accent-soft) (egaf--tok st :input-bg)))
             (bd (if has-val (egaf--tok st :accent-border) (egaf--tok st :border)))
             (clear-fn (lambda (ev)
                         (egaf-stop-propagation ev)
                         (when (and eff-model (egaf-ref-p eff-model))
                           (egaf-sig-set eff-model ""))
                         (when (functionp on-change) (funcall on-change ""))
                         (when (functionp on-clear) (funcall on-clear ev)))))
        (if live-edit
            (egaf-hstack
             :key key :id id :width eff-width :flex flex :min-width 72.0 :height height
             :padding '(0 6 0 9) :gap 5.0 :overflow 'hidden
             :align 'center :bg bg :border bd :border-width bw :radius rad
             :tooltip tooltip
             :hover (list :border (egaf--tok st :border-strong))
             (egaf-icon 'search :size 12.5
                        :color (if has-val (egaf--tok st :accent)
                                 (egaf--tok st :text-muted)))
             (egaf-editable
              :key (format "%s-ed" (or key id "s"))
              :id (or input-id (and id (intern (format "%s-ed" id))) 'egaf-search-ed)
              :flex 1.0 :height (- height 4.0) :padding '(0 3)
              :no-focus-ring t
              :model eff-model :value cur-str
              :placeholder placeholder
              :size 12.0 :color (egaf--tok st :text)
              :placeholder-color (egaf--tok st :text-subtle)
              :caret-color (egaf--tok st :accent)
              :on-focus on-focus :on-blur on-blur
              :on-change on-change :on-submit on-submit)
             (if has-val
                 (egaf-box :key (format "%s-clr" (or key id "s"))
                           :width 18.0 :height 18.0 :align 'center :justify 'center
                           :bg (egaf--tok st :surface-2) :radius (min 5.0 rad)
                           :cursor 'hand :hover (list :bg (egaf--tok st :surface-active))
                           :on-click clear-fn
                   (egaf-icon 'close :size 9.5 :color (egaf--tok st :text-secondary)))
               (when keycap
                 (egaf-keycap keycap :size 18.0 :style st))))
          (egaf-hstack
           :key key :id id :width eff-width :flex flex :min-width 72.0 :height height
           :padding '(0 6 0 9) :gap 7.0 :overflow 'hidden
           :align 'center :bg bg :border bd :border-width bw :radius rad
           :tooltip tooltip
           :cursor 'text :focusable t
           :hover-style (list :bg (egaf--tok st :surface-hover)
                              :border (if has-val (egaf--tok st :accent)
                                        (egaf--tok st :border-strong)))
           :on-click on-search
           (egaf-icon 'search :size 12.5
                      :color (if has-val (egaf--tok st :accent)
                               (egaf--tok st :text-muted)))
           (egaf-text (if has-val cur-str placeholder)
                      :flex 1.0 :size 12.0
                      :color (if has-val (egaf--tok st :text)
                               (egaf--tok st :text-subtle))
                      :ellipsis t)
           (if has-val
               (egaf-box :key (format "%s-clr" (or key id "s"))
                         :id (when id (intern (format "%s-clear" id)))
                         :width 18.0 :height 18.0 :align 'center :justify 'center
                         :bg (egaf--tok st :surface-2) :radius (min 5.0 rad)
                         :cursor 'hand
                         :hover-style (list :bg (egaf--tok st :surface-active))
                         :on-click clear-fn
                 (egaf-icon 'close :size 9.5 :color (egaf--tok st :text-secondary)))
             (when keycap
               (egaf-keycap keycap :size 18.0 :style st)))))))))

(defun egaf-input (&rest args)
  "Create a labeled in-canvas text input (`:bind'/`:model' or app STATE-KEY)."
  (let* ((has-pos-app (and args (not (keywordp (car args)))))
         (app (when has-pos-app (pop args)))
         (state-key (when has-pos-app (pop args))))
    (cl-destructuring-bind (&key bind model value label
                                 (placeholder "Type directly here…")
                                 (prompt "Input: ") minibuffer width flex key id
                                 on-focus on-blur on-change on-submit style)
        args
      (let* ((st (egaf--st style))
             (eff-model (egaf--resolve-bind (or bind model)))
             (rad (float (or (egaf--tok st :radius-control) 7.0)))
             (bw (float (or (egaf--tok st :border-width) 1.0)))
             (val (cond (eff-model
                         (let ((v (egaf-sig-get eff-model)))
                           (if (or (null v) (eq v 'egaf--missing)) "" v)))
                        (value value)
                        ((and app state-key) (or (egaf-get app state-key) ""))
                        (t ""))))
        (egaf-vstack :key key :gap 6.0 :width width :flex flex
          (when label
            (egaf-text label :size 11.5 :weight 'medium
                       :color (egaf--tok st :text-secondary)))
          (if minibuffer
              (let ((has-val (not (string-empty-p val))))
                (egaf-hstack
                 :id id :width (or width 'fill) :height 34.0 :padding '(0 12) :gap 8.0
                 :align 'center :bg (egaf--tok st :input-bg)
                 :border (egaf--tok st :border) :border-width bw :radius rad
                 :cursor 'text :focusable t
                 :hover-style (list :border (egaf--tok st :border-strong)
                                    :bg (egaf--tok st :surface))
                 :on-click (lambda (_ev) (egaf-prompt-input app state-key prompt on-submit))
                 (egaf-text (if has-val val placeholder) :flex 1.0 :size 12.5
                            :color (if has-val (egaf--tok st :text) (egaf--tok st :text-subtle))
                            :ellipsis t)
                 (egaf-keycap "RET" :size 20.0 :style st)))
            (egaf-editable
             :key (or (and key (format "%s-ed" key)) id state-key "egaf-input")
             :id (or id state-key)
             :width (or width 'fill) :height 34.0 :padding '(0 11)
             :model eff-model :value val
             :placeholder placeholder
             :size 12.5 :color (egaf--tok st :text)
             :placeholder-color (egaf--tok st :text-subtle)
             :caret-color (egaf--tok st :accent)
             :bg (egaf--tok st :input-bg)
             :border (list bw (egaf--tok st :border))
             :radius rad
             :transition '(:border 0.14 :bg 0.14)
             :hover (list :border (list bw (egaf--tok st :border-strong)))
             :focus (list :border (list (max 1.5 bw) (egaf--tok st :border-focus))
                          :ring (list 2.0 (egaf-color-alpha (egaf--tok st :accent) 0.22)))
             :on-focus on-focus :on-blur on-blur
             :on-change (lambda (txt)
                          (when (and app state-key) (egaf-set app state-key txt))
                          (when (functionp on-change) (funcall on-change txt)))
             :on-submit on-submit)))))))

(cl-defun egaf-textarea (&key bind model value label (rows 4)
                              (placeholder "Multiline text…")
                              width height flex font read-only
                              key id on-change on-submit style)
  "Create a multi-line text editor (`:bind', undo & `C-c \\='' sync)."
  (let* ((st (egaf--st style))
         (eff-model (egaf--resolve-bind (or bind model)))
         (rad (float (or (egaf--tok st :radius-control) 8.0)))
         (bw (float (or (egaf--tok st :border-width) 1.0)))
         (val (cond (eff-model
                     (let ((v (egaf-sig-get eff-model)))
                       (if (or (null v) (eq v 'egaf--missing)) "" v)))
                    (t (or value "")))))
    (egaf-vstack :key key :gap 6.0 :width (or width 'fill) :flex flex
      (when label
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-text label :size 11.5 :weight 'medium
                     :color (egaf--tok st :text-secondary))
          (egaf-text "C-c ' buffer" :size 10.5 :font (egaf--tok st :font-mono)
                     :color (egaf--tok st :text-subtle) :ellipsis nil)))
      (egaf-editable
       :key (or (and key (format "%s-ta" key)) id "egaf-textarea")
       :id (or id 'egaf-textarea)
       :multiline t :rows rows
       :width 'fill :height height :flex flex :padding '(8 11)
       :model eff-model :value val :read-only read-only
       :placeholder placeholder
       :font font
       :size 12.5 :color (egaf--tok st :text)
       :placeholder-color (egaf--tok st :text-subtle)
       :caret-color (egaf--tok st :accent)
       :bg (egaf--tok st :input-bg)
       :border (list bw (egaf--tok st :border))
       :radius rad
       :hover (list :border (list bw (egaf--tok st :border-strong)))
       :focus (list :border (list (max 1.5 bw) (egaf--tok st :border-focus))
                    :ring (list 2.0 (egaf-color-alpha (egaf--tok st :accent) 0.22)))
       :on-change on-change
       :on-submit on-submit))))

;;;; Toggle, Checkbox, Progress & Slider

(defun egaf-toggle (&rest args)
  "Create a compact, aesthetic-aware toggle switch supporting `:bind'."
  (let ((checked (when (and args (not (keywordp (car args))))
                   (pop args))))
    (cl-destructuring-bind (&key bind label description on-change key id style)
        args
      (let* ((st (egaf--st style))
             (eff-bind (egaf--resolve-bind bind))
             (cur (and (egaf--bind-read eff-bind checked) t))
             (track-w 40.0)
             (track-h 22.0)
             (knob-d 16.0)
             (rad (float (or (egaf--tok st :radius-toggle) 999.0)))
             (bw (float (or (egaf--tok st :border-width) 1.0)))
             (track-bg (if cur (egaf--tok st :accent)
                         (egaf--tok st :surface-2)))
             (track-bd (if cur (egaf--tok st :accent)
                         (egaf--tok st :border-strong)))
             (knob-x (if cur (- track-w knob-d 3.0) 3.0)))
        (egaf-hstack
         :key key :id id :no-stretch t :padding '(4 6) :gap 10.0
         :align 'center :radius (float (or (egaf--tok st :radius-control) 8.0))
         :cursor 'hand :focusable t
         :hover-style (list :bg (egaf-color-alpha (egaf--tok st :text) 0.05))
         :on-click (lambda (_ev)
                     (egaf--bind-write eff-bind on-change (not cur)))
         (egaf-zstack :width track-w :height track-h :radius rad
                      :bg track-bg :border track-bd :border-width bw
           (egaf-box :position 'absolute :left knob-x :top 3.0
                     :width knob-d :height knob-d :radius rad
                     :bg (if (and cur (eq (egaf--tok st :aesthetic) 'brutalist))
                             (egaf--tok st :accent-text)
                           "#ffffff")
                     :border (unless (plist-get st :dark)
                               (egaf--tok st :border-strong))
                     :border-width (if (plist-get st :dark) 0.0 1.0)))
         (when (or label description)
           (egaf-vstack :gap 2.0
             (when label
               (egaf-text label :size 12.5 :weight 'medium
                          :color (egaf--tok st :text) :ellipsis nil))
             (when description
               (egaf-text description :size 11.0
                          :color (egaf--tok st :text-muted) :ellipsis nil)))))))))

(defun egaf-checkbox (&rest args)
  "Create a compact, aesthetic-aware checkbox with SDF checkmark and `:bind'."
  (let ((checked (when (and args (not (keywordp (car args))))
                   (pop args))))
    (cl-destructuring-bind (&key bind label on-change key id style)
        args
      (let* ((st (egaf--st style))
             (eff-bind (egaf--resolve-bind bind))
             (cur (and (egaf--bind-read eff-bind checked) t))
             (rad (min 5.0 (float (or (egaf--tok st :radius-control) 5.0))))
             (bw (max 1.2 (float (or (egaf--tok st :border-width) 1.2)))))
        (egaf-hstack
         :key key :id id :no-stretch t :padding '(4 6) :gap 8.0
         :align 'center :radius (float (or (egaf--tok st :radius-control) 7.0))
         :cursor 'hand :focusable t
         :hover-style (list :bg (egaf-color-alpha (egaf--tok st :text) 0.05))
         :on-click (lambda (_ev)
                     (egaf--bind-write eff-bind on-change (not cur)))
         (egaf-box :width 18.0 :height 18.0 :radius rad
                   :align 'center :justify 'center
                   :bg (if cur (egaf--tok st :accent) (egaf--tok st :input-bg))
                   :border (if cur (egaf--tok st :accent) (egaf--tok st :border-strong))
                   :border-width bw
           (when cur
             (egaf-icon 'check :size 11.0 :color (egaf--tok st :accent-text))))
         (when label
           (egaf-text label :size 12.5 :color (egaf--tok st :text) :ellipsis nil)))))))

(cl-defun egaf-progress (value &key label color (height 7.0) width
                               show-pct key id style)
  "Create a style-aware progress bar for VALUE in 0.0..1.0."
  (let* ((st (egaf--st style))
         (pct (max 0.0 (min 1.0 (float value))))
         (fill-col (or color (egaf--tok st :accent)))
         (rad (min 999.0 (float (or (egaf--tok st :radius-toggle) 999.0))))
         (bw (float (or (egaf--tok st :border-width) 1.0))))
    (egaf-vstack :key key :id id :gap 6.0 :width (or width 'fill)
      (when (or label show-pct)
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-text (or label "") :size 11.5 :weight 'medium
                     :color (egaf--tok st :text-secondary))
          (when show-pct
            (egaf-text (format "%d%%" (round (* pct 100.0))) :size 11.0
                       :font (egaf--tok st :font-mono)
                       :color (egaf--tok st :text-muted) :ellipsis nil))))
      (egaf-zstack :width 'fill :height height :radius rad :clip t
                   :bg (egaf--tok st :surface-2)
                   :border (when (> bw 1.2) (egaf--tok st :border))
                   :border-width (if (> bw 1.2) 1.0 0.0)
        (when (> pct 0.005)
          (egaf-box :width (list :ratio pct) :height height :radius rad
                    :bg fill-col))))))

(egaf-defcomponent egaf--slider-track (&key id h th ts rad frac lo hi step
                                            accent tbg kbg track-color thumb-color
                                            hover-format-fn hover-bg hover-color
                                            handle-click handle-drag)
  "Isolated interactive slider track with floating hover preview bubble."
  (let* ((st (egaf-use-style))
         (hov-sig (egaf-use-signal :hov nil))
         (hov (egaf-sig-get hov-sig))
         (eff-ts (if (and hov (> ts 0.0)) (+ ts 2.0) ts))
         (update-hov
          (lambda (ev)
            (let* ((f (max 0.0 (min 1.0 (float (or (plist-get ev :fraction-x) 0.0)))))
                   (rect (plist-get ev :rect))
                   (tw (max 1.0 (float (or (nth 2 rect) 120.0))))
                   (lx (max 0.0 (min tw (float (or (plist-get ev :local-x) (* f tw))))))
                   (next (list f lx tw))
                   (prev (egaf-sig-peek hov-sig)))
              (when (or (null prev)
                        (> (abs (- f (nth 0 prev))) 0.002)
                        (> (abs (- lx (nth 1 prev))) 1.0))
                (egaf-sig-set hov-sig next)))))
         (hov-pill
          (when (and hov (functionp hover-format-fn))
            (let* ((hf (nth 0 hov))
                   (lx (nth 1 hov))
                   (tw (nth 2 hov))
                   (raw (+ lo (* hf (- hi lo))))
                   (snapped (if (and (numberp step) (> step 0))
                                (* (round (/ raw (float step))) (float step))
                              raw))
                   (val (max lo (min hi snapped)))
                   (txt (format "%s" (or (funcall hover-format-fn val) "")))
                   (pw (max 44.0 (+ 14.0 (* (float (length txt)) 6.8))))
                   (pl (max 0.0 (min (max 0.0 (- tw pw)) (- lx (* 0.5 pw))))))
              (egaf-box :key 'slider-hov-pill
                        :id (when (symbolp id) (intern (format "%s-preview" id)))
                        :position 'absolute :left pl :top -26.0 :z 120
                        :width pw :height 20.0 :radius 5.0
                        :bg (or hover-bg "#111827eb")
                        :border "#ffffff28" :border-width 1.0
                        :shadow '(:blur 8.0 :dy 2.0 :color "#00000044")
                        :align 'center :justify 'center
                        :pointer-events 'none
                (egaf-text txt :size 10.5 :font (or (egaf--tok st :font-mono) "tabular")
                           :weight 'medium :color (or hover-color "#f8fafc")
                           :align 'center :ellipsis nil))))))
    (egaf-zstack :id id :width 'fill :height h :align 'start :justify 'center
                 :cursor 'hand :focusable t
                 :on-hover (lambda (ev)
                             (if (eq (plist-get ev :type) 'hover-leave)
                                 (when (egaf-sig-peek hov-sig)
                                   (egaf-sig-set hov-sig nil))
                               (funcall update-hov ev)))
                 :on-pointer-move update-hov
                 :on-click handle-click
                 :on-drag (lambda (ev)
                            (if (eq (plist-get ev :phase) 'end)
                                (when (egaf-sig-peek hov-sig)
                                  (egaf-sig-set hov-sig nil))
                              (funcall update-hov ev))
                            (funcall handle-drag ev))
      (egaf-box :width 'fill :height th :radius rad
                :bg tbg
                :border (unless (or track-color (<= th 4.5)) (egaf--tok st :border))
                :border-width (if (or track-color (<= th 4.5)) 0.0 1.0))
      (when (> frac 0.004)
        (egaf-box :width (list :ratio frac) :height th :radius rad
                  :bg accent))
      (when (> eff-ts 0.0)
        (egaf-box :position 'absolute
                  :left (list :calc '- (list :ratio frac) (* frac eff-ts))
                  :top (max 0.0 (* 0.5 (- h eff-ts)))
                  :width eff-ts :height eff-ts :radius rad
                  :bg (if (<= th 4.5) (or thumb-color accent) kbg)
                  :border (if (<= th 4.5)
                              (if (and thumb-color
                                       (string-equal-ignore-case thumb-color "#ffffff"))
                                  (egaf-color-alpha "#000000" 0.22)
                                "#ffffff")
                            accent)
                  :border-width (if (<= th 4.5) 1.0 (if (<= eff-ts 12.0) 1.5 2.0))
                  :shadow (when (<= th 4.5)
                            '(:blur 4.0 :dy 1.0 :color "#00000024"))))
      hov-pill)))

(defun egaf-slider (&rest args)
  "Create an interactive click-and-drag slider (`:bind') between MIN and MAX.
Supports `:track-height', `:thumb-size', `:fill-color', `:track-color',
`:thumb-color', `:height', `:hover-format-fn' (isolated floating value
preview pill on hover/scrub), `:on-change', and `:on-commit'."
  (let ((pos-val (when (and args (not (keywordp (car args))))
                   (pop args))))
    (cl-destructuring-bind (&key (value pos-val) bind (min 0.0) (max 100.0) step label
                                 format-fn hover-format-fn hover-bg hover-color
                                 width flex (height 22.0)
                                 (track-height 6.0) (thumb-size 16.0)
                                 fill-color track-color thumb-color
                                 on-change on-commit dom dom-ignore key id style)
        args
      (let* ((st (egaf--st style))
             (eff-bind (egaf--resolve-bind bind))
             (lo (float min))
             (hi (max (+ lo 0.001) (float max)))
             (raw-v (float (or (egaf--bind-read eff-bind value) lo)))
             (cur (max lo (min hi raw-v)))
             (frac (/ (- cur lo) (- hi lo)))
             (h (float height))
             (th (float track-height))
             (ts (float thumb-size))
             (rad (float (or (egaf--tok st :radius-toggle) 999.0)))
             (accent (or fill-color (egaf--tok st :accent)))
             (tbg (or track-color (egaf--tok st :surface-2)))
             (kbg (or thumb-color "#ffffff"))
             (val-str (if (functionp format-fn)
                          (funcall format-fn cur)
                        (if (and step (integerp step))
                            (format "%d" (round cur))
                          (format "%.0f" cur))))
             (resolve-ev
              (lambda (ev)
                (let* ((f (max 0.0 (min 1.0 (float (or (plist-get ev :fraction-x) 0.0)))))
                       (raw (+ lo (* f (- hi lo))))
                       (snapped (if (and (numberp step) (> step 0))
                                    (* (round (/ raw (float step))) (float step))
                                  raw)))
                  (max lo (min hi snapped)))))
             (handle-click
              (lambda (ev)
                (let ((clamped (funcall resolve-ev ev)))
                  (egaf--bind-write eff-bind on-change clamped)
                  (when (functionp on-commit) (funcall on-commit clamped)))))
             (handle-drag
              (lambda (ev)
                (let ((clamped (funcall resolve-ev ev)))
                  (egaf--bind-write eff-bind on-change clamped)
                  (when (and (eq (plist-get ev :phase) 'end)
                             (functionp on-commit))
                    (funcall on-commit clamped))))))
        (egaf-vstack :key key :gap 6.0 :width (or width 'fill) :flex flex
                     :dom dom :dom-ignore dom-ignore
          (when label
            (egaf-hstack :width 'fill :justify 'between :align 'center
              (egaf-text label :size 12.0 :weight 'medium
                         :color (egaf--tok st :text-secondary))
              (egaf-text val-str :size 11.5
                         :font (egaf--tok st :font-mono)
                         :color accent :ellipsis nil)))
          (if (functionp hover-format-fn)
              (egaf--slider-track
               :key (format "%s-trk" (or key id "s"))
               :id id :h h :th th :ts ts :rad rad :frac frac
               :lo lo :hi hi :step step
               :accent accent :tbg tbg :kbg kbg
               :track-color track-color :thumb-color thumb-color
               :hover-format-fn hover-format-fn
               :hover-bg hover-bg :hover-color hover-color
               :handle-click handle-click :handle-drag handle-drag)
            (egaf-zstack :id id :width 'fill :height h :align 'start :justify 'center
                         :cursor 'hand :focusable t
                         :on-click handle-click
                         :on-drag handle-drag
              (egaf-box :width 'fill :height th :radius rad
                        :bg tbg
                        :border (unless (or track-color (<= th 4.5)) (egaf--tok st :border))
                        :border-width (if (or track-color (<= th 4.5)) 0.0 1.0))
              (when (> frac 0.004)
                (egaf-box :width (list :ratio frac) :height th :radius rad
                          :bg accent))
              (when (> ts 0.0)
                (egaf-box :position 'absolute
                          :left (list :calc '- (list :ratio frac) (* frac ts))
                          :top (max 0.0 (* 0.5 (- h ts)))
                          :width ts :height ts :radius rad
                          :bg (if (<= th 4.5) (or thumb-color accent) kbg)
                          :border (if (<= th 4.5)
                                      (if (and thumb-color
                                               (string-equal-ignore-case thumb-color "#ffffff"))
                                          (egaf-color-alpha "#000000" 0.22)
                                        "#ffffff")
                                    accent)
                          :border-width (if (<= th 4.5) 1.0 (if (<= ts 12.0) 1.5 2.0))
                          :shadow (when (<= th 4.5)
                                    '(:blur 4.0 :dy 1.0 :color "#00000024")))))))))))

;;;; Stateful Portal Dropdown Component (encapsulated state + escapes scroll!)

(defun egaf--option-parts (it)
  "Normalize option IT (`(V . L)', `(V L &optional D)', or atom) to `(V L D)'."
  (cond
   ((not (consp it)) (list it (format "%s" it) nil))
   ((consp (cdr it)) (list (car it) (cadr it) (nth 2 it)))
   (t (list (car it) (cdr it) nil))))

(egaf-defcomponent egaf-dropdown (&key items value bind placeholder (width 220.0)
                                       on-change key id)
  "Stateful dropdown select backed by local signal and top-level `egaf-portal'.
ITEMS accepts `(VALUE . LABEL)' cons cells or `(VALUE LABEL &optional DESC)'."
  (let* ((st (egaf-use-style))
         (eff-bind (egaf--resolve-bind bind))
         (cur-val (egaf--bind-read eff-bind value))
         (open-sig (egaf-use-signal :open nil))
         (open (egaf-sig-get open-sig))
         (anchor-id (or id (intern (format "dd-anchor-%s" (or key "default")))))
         (rad (float (or (egaf--tok st :radius-control) 8.0)))
         (bw (float (or (egaf--tok st :border-width) 1.0)))
         (norm-items (mapcar #'egaf--option-parts items))
         (cur-item (cl-find cur-val norm-items :key #'car :test #'equal))
         (cur-lbl (if cur-item (nth 1 cur-item) (or placeholder "Select…"))))
    (egaf-box :key (or key id 'dd)
      (egaf-hstack
       :id anchor-id :width width :height 34.0 :padding '(0 12) :gap 8.0
       :align 'center :justify 'between
       :bg (egaf--tok st :input-bg)
       :border (if open (egaf--tok st :border-focus) (egaf--tok st :border))
       :border-width bw :radius rad
       :cursor 'hand :focusable t
       :hover-style (list :bg (egaf--tok st :surface-hover)
                          :border (egaf--tok st :border-strong))
       :on-click (lambda (_ev) (egaf-sig-update open-sig #'not))
       (egaf-text cur-lbl :flex 1.0 :size 12.5
                  :color (if cur-item (egaf--tok st :text)
                           (egaf--tok st :text-subtle))
                  :ellipsis t)
       (egaf-icon (if open 'chevron-up 'chevron-down)
                  :size 12.0 :color (egaf--tok st :text-muted)))
      (when open
        (egaf-portal
         :key (format "%s-menu" anchor-id)
         :anchor anchor-id :placement 'bottom-start :offset 6.0 :flip t
         :z 140
         :on-dismiss (lambda (_ev) (egaf-sig-set open-sig nil))
         (egaf-vstack
          :width width :padding 5.0 :gap 2.0
          :bg (egaf--tok st :surface-elevated)
          :border (egaf--tok st :border-strong) :border-width bw :radius rad
          :shadow (or (egaf--tok st :shadow-popover) 'md)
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
                :bg (if is-sel (egaf--tok st :accent-soft) nil)
                :cursor 'hand
                :hover-style (list :bg (if is-sel (egaf--tok st :accent-soft)
                                         (egaf--tok st :surface-hover)))
                :on-click (lambda (_ev)
                            (egaf-sig-set open-sig nil)
                            (egaf--bind-write eff-bind on-change val))
                (egaf-vstack :flex 1.0 :gap 1.0
                  (egaf-text lbl :size 12.5
                             :weight (if is-sel 'bold 'normal)
                             :color (if is-sel (egaf--tok st :accent)
                                      (egaf--tok st :text)))
                  (when desc
                    (egaf-text desc :size 10.5
                               :color (egaf--tok st :text-muted))))
                (when is-sel
                  (egaf-icon 'check :size 12.0 :color (egaf--tok st :accent))))))
           norm-items)))))))

;;;; Portal Context Menu, Modal (with Focus Trap), Toast, EmptyState, Split & VirtualList

(cl-defun egaf-context-menu (open x y items &key on-close key style)
  "Render a Portal floating context menu at viewport (X, Y) when OPEN is true.
ITEMS is a list of `(LABEL CALLBACK &key ICON DANGER)' or `separator'."
  (when open
    (let* ((st (egaf--st style))
           (rad (float (or (egaf--tok st :radius-control) 8.0)))
           (bw (float (or (egaf--tok st :border-width) 1.0))))
      (egaf-portal
       :key (or key 'context-menu) :x x :y y :z 160
       :on-dismiss (lambda (_ev) (when (functionp on-close) (funcall on-close)))
       (egaf-vstack
        :width 200.0 :padding 5.0 :gap 2.0
        :bg (egaf--tok st :surface-elevated)
        :border (egaf--tok st :border-strong) :border-width bw :radius rad
        :shadow (or (egaf--tok st :shadow-popover) 'md)
        :on-click #'ignore
        (cl-loop for idx from 0
                 for item in items
                 collect
                 (if (eq item 'separator)
                     (egaf-divider :key (format "sep-%d" idx)
                                   :color (egaf--tok st :border-subtle))
                   (let* ((lbl (nth 0 item))
                          (cb (nth 1 item))
                          (rest (nthcdr 2 item))
                          (ico (plist-get rest :icon))
                          (danger (plist-get rest :danger))
                          (fg (if danger (egaf--tok st :danger)
                                (egaf--tok st :text))))
                     (egaf-hstack
                      :key (format "cm-%d" idx) :width 'fill :padding '(7 10)
                      :gap 8.0 :align 'center :radius (max 0.0 (- rad 2.0))
                      :cursor 'hand
                      :hover-style (list :bg (if danger (egaf--tok st :danger-soft)
                                               (egaf--tok st :surface-hover)))
                      :on-click (lambda (ev)
                                  (when (functionp on-close) (funcall on-close))
                                  (when (functionp cb) (funcall cb ev)))
                      (when ico (egaf-icon ico :size 13.0 :color fg))
                      (egaf-text lbl :flex 1.0 :size 12.0 :color fg))))))))))

(defvar egaf--modal-shield-keymap
  (let ((km (make-sparse-keymap)))
    ;; Shield background single-key app shortcuts while a modal dialog is open
    ;; (focused `egaf-editable' children still outrank this via `egaf--editable-keymap').
    (cl-loop for ch from 32 to 126 do (define-key km (vector ch) #'ignore))
    km)
  "Keymap shielding background single-key shortcuts inside `egaf-modal'.")

(egaf-defcomponent egaf--modal-panel (&key open eff-w eff-pad rad bw title subtitle
                                           on-close body footer key style)
  "Animated mount & unmount transition shell for `egaf-modal'."
  (let* ((app (egaf-use-app))
         (st (egaf--st style))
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
           :backdrop (when open-p (egaf--tok st :scrim))
           :pointer-events (unless open-p 'none)
           :focus-trap open-p
           :on-dismiss (when open-p
                         (lambda (_ev) (when (functionp on-close) (funcall on-close))))
           (egaf-vstack :key 'modal-card :width c-w :padding c-pad :gap 12.0
                        :bg (egaf--tok st :surface-elevated)
                        :border (egaf--tok st :border-strong) :border-width c-bw
                        :radius c-rad
                        :shadow (egaf--tok st :shadow-modal)
                        :opacity (if egaf-motion-enabled (max 0.05 op) 1.0)
                        :transform (when (and egaf-motion-enabled (< p 0.999))
                                     (list :scale sc))
                        :keymap (when open-p egaf--modal-shield-keymap)
                        :on-click #'ignore
             (egaf-hstack :width 'fill :justify 'between :align 'center
               (egaf-vstack :gap 3.0 :flex 1.0
                 (when c-title
                   (egaf-text c-title :size 16.0 :weight 'bold :color (egaf--tok st :text)))
                 (when c-sub
                   (egaf-text c-sub :size 12.0 :wrap t
                              :color (egaf--tok st :text-muted))))
               (when on-close
                 (egaf-icon-button 'close :size 28.0 :variant 'ghost
                                   :key 'modal-close :focusable nil :style st
                                   :on-click (lambda (_ev) (funcall on-close)))))
             (egaf-divider :color (egaf--tok st :border-subtle))
             c-body
             (when c-footer
               (egaf-hstack :width 'fill :justify 'end :gap 8.0 :padding '(4 0 0 0)
                 c-footer)))))))))

(cl-defun egaf-modal (open &key title subtitle (width 460.0) on-close
                           footer key body style)
  "Create a viewport-clamped Portal modal with Focus Trap when OPEN is true.
Animates mount and 0.14s unmount exit fade/scale when `egaf-motion-enabled'."
  (when (or open egaf-motion-enabled)
    (let* ((st (egaf--st style))
           (vw (car (egaf-use-viewport)))
           (eff-w (min (float width) (max 248.0 (- vw 24.0))))
           (eff-pad (if (< vw 480.0) 14.0 20.0))
           (rad (float (or (egaf--tok st :radius-xl) 14.0)))
           (bw (float (or (egaf--tok st :card-border-width) 1.0))))
      (egaf--modal-panel
       :key (format "%s-sh" (or key 'modal))
       :open (not (null open))
       :eff-w eff-w :eff-pad eff-pad :rad rad :bw bw
       :title title :subtitle subtitle :on-close on-close
       :body body :footer footer :style st))))

(cl-defun egaf-toast (visible message &key (variant 'info) icon key
                              on-dismiss style)
  "Create a floating bottom-right toast banner when VISIBLE is non-nil."
  (when (and visible (stringp message) (not (string-empty-p message)))
    (let* ((st (egaf--st style))
           (rad (float (or (egaf--tok st :radius-control) 10.0)))
           (bw (max 1.2 (float (or (egaf--tok st :border-width) 1.2))))
           (accent (pcase variant
                     ('success (egaf--tok st :success))
                     ('warning (egaf--tok st :warning))
                     ('danger  (egaf--tok st :danger))
                     (_        (egaf--tok st :accent)))))
      (egaf-hstack :key (or key 'toast) :position 'absolute
                   :right 20.0 :bottom 20.0 :z 240
                   :padding '(10 14) :gap 10.0 :align 'center
                   :bg (egaf--tok st :surface-elevated)
                   :border accent :border-width bw
                   :radius rad :shadow (or (egaf--tok st :shadow-popover) 'md)
                   :cursor (when on-dismiss 'hand)
                   :on-click (when on-dismiss
                               (lambda (_ev) (funcall on-dismiss)))
        (egaf-icon (or icon (pcase variant
                              ('success 'check)
                              ('warning 'warning)
                              (_ 'sparkles)))
                   :size 14.0 :color accent)
        (egaf-text message :size 12.5 :weight 'medium
                   :color (egaf--tok st :text) :ellipsis nil)))))

(cl-defun egaf-empty-state (title &key subtitle icon action key style)
  "Create a centered empty-state placeholder."
  (let* ((st (egaf--st style))
         (rad (float (or (egaf--tok st :radius-card) 12.0)))
         (bw (float (or (egaf--tok st :border-width) 1.0))))
    (egaf-vstack :key key :width 'fill :padding '(48 24) :gap 10.0
                 :align 'center :justify 'center
      (when icon
        (egaf-box :width 44.0 :height 44.0 :radius rad
                  :align 'center :justify 'center
                  :bg (egaf--tok st :surface-2)
                  :border (egaf--tok st :border) :border-width bw
          (egaf-icon icon :size 20.0 :color (egaf--tok st :text-muted))))
      (egaf-text title :size 15.0 :weight 'bold
                 :color (egaf--tok st :text) :align 'center :ellipsis nil)
      (when subtitle
        (egaf-text subtitle :size 12.0
                   :color (egaf--tok st :text-muted)
                   :align 'center :wrap t :max-width 420.0))
      (when action
        (egaf-box :padding '(6 0 0 0) action)))))

(cl-defun egaf-split-pane (left right &key (ratio 0.25) ratio-model
                                (orientation 'horizontal) (resizable t)
                                key id style)
  "Create a live-draggable two-pane split container separating LEFT and RIGHT."
  (let* ((st (egaf--st style))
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
                       :bg (if hov (egaf--tok st :accent-soft) (egaf--tok st :bg-subtle))
                       :border-left (when horiz (list 1.0 (egaf--tok st :border)))
                       :border-right (when horiz (list 1.0 (egaf--tok st :border)))
                       :border-top (unless horiz (list 1.0 (egaf--tok st :border)))
                       :border-bottom (unless horiz (list 1.0 (egaf--tok st :border)))
               (egaf-box :width (if horiz 2.0 28.0) :height (if horiz 28.0 2.0)
                         :radius 2.0
                         :bg (if hov (egaf--tok st :accent) (egaf--tok st :border-strong)))))))
      (if (eq orientation 'vertical)
          (egaf-vstack :key key :id id :width 'fill :height 'fill
            (egaf-box :flex r :width 'fill left)
            (egaf-divider :orientation 'horizontal :color (egaf--tok st :border))
            (egaf-box :flex (- 1.0 r) :width 'fill right))
        (egaf-hstack :key key :id id :width 'fill :height 'fill
          (egaf-box :flex r :height 'fill left)
          (egaf-divider :orientation 'vertical :color (egaf--tok st :border))
          (egaf-box :flex (- 1.0 r) :height 'fill right))))))

(egaf-defcomponent egaf-table (&key columns rows (height 300.0)
                                    selected-model on-select
                                    (scroll-id 'egaf-tbl) key id style)
  "Sticky-header data table with track COLUMNS and focus-scoped `j'/`k' keymap.
COLUMNS is a list of `(:key K :title STR :width TRACK)'."
  (let* ((st (egaf--st style))
         (local-sel (egaf-use-signal :sel 0))
         (sel-sig (if (and selected-model (egaf-signal-p selected-model))
                      selected-model
                    local-sel))
         (nrows (length rows))
         (sel (if (> nrows 0)
                  (min (1- nrows) (max 0 (or (egaf-sig-get sel-sig) 0)))
                0))
         (tracks (mapcar (lambda (c) (or (plist-get c :width) '(:fr 1))) columns))
         (move-sel (lambda (delta)
                     (when (> nrows 0)
                       (let ((nxt (min (1- nrows) (max 0 (+ (or (egaf-sig-peek sel-sig) 0) delta)))))
                         (egaf-sig-set sel-sig nxt)))))
         (activate-sel (lambda ()
                         (when (and (> nrows 0) (functionp on-select))
                           (funcall on-select (nth sel rows) sel))))
         (km (let ((m (make-sparse-keymap)))
               (define-key m (kbd "j")      (lambda () (interactive) (funcall move-sel 1)))
               (define-key m (kbd "<down>") (lambda () (interactive) (funcall move-sel 1)))
               (define-key m (kbd "k")      (lambda () (interactive) (funcall move-sel -1)))
               (define-key m (kbd "<up>")   (lambda () (interactive) (funcall move-sel -1)))
               (define-key m (kbd "RET")    (lambda () (interactive) (funcall activate-sel)))
               m))
         (rad (float (or (egaf--tok st :radius-card) 8.0)))
         (bw (float (or (egaf--tok st :border-width) 1.0))))
    (egaf-scroll
     :key (or key id scroll-id) :id (or id 'egaf-table) :scroll-id scroll-id
     :width 'fill :height height :clip t
     :bg (egaf--tok st :surface)
     :border (list bw (egaf--tok st :border)) :radius rad
     :focusable t :keymap km
     ;; Sticky Header Row
     (egaf-grid
      :key 'hdr :position 'sticky :top 0.0 :z 25
      :cols tracks :gap 10.0 :width 'fill :padding '(9 14)
      :bg (egaf--tok st :surface-2)
      :border-bottom (list 1.0 (egaf--tok st :border-strong))
      (mapcar (lambda (col)
                (egaf-text (or (plist-get col :title) "")
                           :size 10.5 :weight 'bold
                           :align (or (plist-get col :align) 'left)
                           :color (egaf--tok st :text-muted)))
              columns))
     ;; Data Rows
     (cl-loop
      for ridx from 0
      for row in rows
      for is-sel = (= ridx sel)
      collect
      (let ((idx ridx)
            (r-item row))
        (egaf-grid
         :key (format "row-%d" ridx)
         :cols tracks :gap 10.0 :width 'fill :padding '(8 14)
         :bg (if is-sel (egaf--tok st :accent-soft)
               (if (= (mod ridx 2) 1) (egaf--tok st :bg-subtle) (egaf--tok st :surface)))
         :border-bottom (list 1.0 (egaf--tok st :border-subtle))
         :cursor 'hand
         :hover (unless is-sel (list :bg (egaf--tok st :surface-hover)))
         :on-click (lambda (_ev)
                     (egaf-sig-set sel-sig idx)
                     (when (functionp on-select) (funcall on-select r-item idx)))
         (mapcar (lambda (col)
                   (let* ((ck (plist-get col :key))
                          (val (plist-get row ck))
                          (mono (plist-get col :mono)))
                     (egaf-text (if (stringp val) val (format "%s" (or val "")))
                                :size 12.0
                                :font (when mono (egaf--tok st :font-mono))
                                :weight (if is-sel 'bold 'normal)
                                :align (or (plist-get col :align) 'left)
                                :color (if is-sel (egaf--tok st :text)
                                         (egaf--tok st :text-secondary)))))
                 columns)))))))

(cl-defun egaf-virtual-list (app items &key (item-height 36.0)
                                 height (flex 1.0) (scroll-id 'vlist)
                                 (overscan 5) empty-node render-item
                                 dom-collection dom-title dom-id dom-format-item
                                 dom-editable on-select on-activate on-dom-commit
                                 key id style)
  "Create a layout-time elastic virtual list efficiently handling 10,000+ ITEMS.
Supports `:flex 1.0' / `:height \\='fill' with zero manual height math, as well
as explicit numeric `:height'."
  (let* ((eff-app (or app (egaf-use-app)))
         (st (egaf--st style))
         (rad (float (or (egaf--tok st :radius-card) 10.0)))
         (bw (float (or (egaf--tok st :card-border-width) 1.0)))
         (col-id (or dom-collection id key scroll-id 'vlist))
         (get-id (lambda (it idx)
                   (cond ((functionp dom-id) (funcall dom-id it))
                         ((and dom-id (keywordp dom-id)) (or (plist-get it dom-id) idx))
                         ((and (listp it) (plist-get it :id)) (plist-get it :id))
                         (t idx))))
         (vis-items
          (if (and eff-app (fboundp 'egaf-dom-draft-items))
              (egaf-dom-draft-items eff-app col-id items)
            items))
         (dom-desc
          (when (or dom-collection dom-format-item dom-editable on-dom-commit)
            (list :role 'collection
                  :collection col-id
                  :title (or dom-title (format "%s" (or dom-collection id scroll-id)))
                  :items items
                  :get-id get-id
                  :format-item dom-format-item
                  :scroll-id scroll-id
                  :item-height (float item-height)
                  :editable dom-editable
                  :on-select on-select
                  :on-activate on-activate
                  :on-commit on-dom-commit)))
         (wrapped-render
          (when (functionp render-item)
            (lambda (it idx)
              (let ((node (funcall render-item it idx)))
                (when (and (egaf-node-p node)
                           (not (plist-get (egaf-node-props node) :dom-item)))
                  (setf (egaf-node-props node)
                        (plist-put (copy-sequence (egaf-node-props node))
                                   :dom-item
                                   (list :collection col-id
                                         :item-id (funcall get-id it idx)
                                         :index idx
                                         :object it
                                         :on-activate on-activate))))
                node)))))
    (egaf-scroll
     :key (or key scroll-id) :id id :scroll-id scroll-id
     :dom dom-desc
     :width 'fill
     :height (or height 'fill)
     :flex (if (numberp height) nil flex)
     :padding '(4 1) :show-scrollbar t
     :bg (egaf--tok st :surface)
     :border (egaf--tok st :border) :border-width bw :radius rad
     :virtual-items vis-items
     :item-height (float item-height)
     :overscan overscan
     :empty-node empty-node
     :render-item wrapped-render)))

;;;; Desktop Shell Primitives (`egaf-toolbar`, `egaf-scope-bar`, `egaf-statusbar`, `egaf-kv-list`)

(cl-defun egaf-toolbar (&key left center right (height 44.0) (padding '(0 14))
                             (breakpoint 760.0) key id style)
  "Create a responsive 3-slot desktop toolbar (`left', `center', `right').
At `>= BREAKPOINT' px, renders an invariant 1-row `((:fr 1) auto (:fr 1))' bar
keeping `center' dead-center with 0.0px shift.  Below BREAKPOINT (e.g. narrow
side-by-side Emacs split windows), adapts automatically into a clean 2-row
header with zero overlapping controls."
  (let* ((st (egaf--st style))
         (vw (car (egaf-use-viewport)))
         (compact (and breakpoint (< vw (float breakpoint)) (or left right))))
    (if compact
        (egaf-vstack
         :key (or key 'egaf-toolbar) :id (or id 'egaf-toolbar)
         :width 'fill :padding '(6 10) :gap 6.0
         :bg (egaf--tok st :surface)
         :border-bottom (list 1.0 (egaf--tok st :border))
         (when center
           (egaf-hstack :key 'tb-c :width 'fill :height 30.0
                        :align 'center :justify 'center
             center))
         (egaf-hstack :key 'tb-sub :width 'fill :height 28.0 :gap 6.0
                      :align 'center :justify 'between :overflow 'hidden
           (egaf-hstack :key 'tb-l :gap 6.0 :align 'center :overflow 'hidden left)
           (egaf-hstack :key 'tb-r :gap 6.0 :align 'center :justify 'end :overflow 'hidden right)))
      (egaf-grid
       :key (or key 'egaf-toolbar) :id (or id 'egaf-toolbar)
       :cols '((:fr 1) auto (:fr 1))
       :gap 12.0
       :width 'fill :height height :padding padding
       :bg (egaf--tok st :surface)
       :border-bottom (list 1.0 (egaf--tok st :border))
       (egaf-hstack :key 'tb-l :width 'fill :height height
                    :gap 8.0 :align 'center :justify 'start :overflow 'hidden
         left)
       (egaf-hstack :key 'tb-c :height height
                    :gap 8.0 :align 'center :justify 'center
         center)
       (egaf-hstack :key 'tb-r :width 'fill :height height
                    :gap 8.0 :align 'center :justify 'end :overflow 'hidden
         right)))))

(cl-defun egaf-scope-bar (&key left right (height 32.0) (padding '(0 14))
                               key id style)
  "Create a secondary `32px' scope / filter / live-telemetry bar."
  (let ((st (egaf--st style)))
    (egaf-hstack
     :key (or key 'egaf-scope-bar) :id (or id 'egaf-scope-bar)
     :width 'fill :height height :padding padding :gap 10.0
     :align 'center :justify 'between :overflow 'hidden
     :bg (egaf--tok st :bg-subtle)
     :border-bottom (list 1.0 (egaf--tok st :border-subtle))
     (egaf-hstack :key 'sb-l :gap 8.0 :align 'center :overflow 'hidden left)
     (egaf-hstack :key 'sb-r :gap 10.0 :align 'center :flex-shrink 0.0 right))))

(cl-defun egaf-statusbar (&key left right (height 26.0) (padding '(0 14))
                               key id style)
  "Create a compact bottom desktop status bar."
  (let ((st (egaf--st style)))
    (egaf-hstack
     :key (or key 'egaf-statusbar) :id (or id 'egaf-statusbar)
     :width 'fill :height height :padding padding :gap 12.0
     :align 'center :justify 'between :overflow 'hidden
     :bg (egaf--tok st :surface)
     :border-top (list 1.0 (egaf--tok st :border))
     (egaf-hstack :key 'stb-l :flex 1.0 :gap 10.0 :align 'center :overflow 'hidden left)
     (egaf-hstack :key 'stb-r :gap 10.0 :align 'center :flex-shrink 0.0 right))))

(cl-defun egaf-kv-list (pairs &key (row-height 24.0) (font-size 12.0)
                              (tabular t) mono key id style)
  "Render aligned `((LABEL VALUE &optional COLOR) ...)' key-value rows."
  (let* ((st (egaf--st style))
         (val-font (cond (mono (egaf--tok st :font-mono))
                         (tabular "tabular")
                         (t nil))))
    (egaf-vstack
     :key key :id id :width 'fill :gap 1.0
     :dom (list :role 'kv
                :pairs (cl-loop for p in pairs
                                when p collect
                                (cons (nth 0 p)
                                      (if (consp (cdr p)) (nth 1 p) (cdr p)))))
      (cl-loop for idx from 0
               for p in pairs
               when p collect
               (let ((lbl (nth 0 p))
                     (val (if (consp (cdr p)) (nth 1 p) (cdr p)))
                     (col (and (consp (cdr p)) (nth 2 p))))
                 (egaf-hstack
                  :key (format "kv-%d" idx) :width 'fill :height row-height
                  :align 'center :justify 'between :gap 10.0
                  (egaf-text (format "%s" (or lbl ""))
                             :size font-size :color (egaf--tok st :text-muted)
                             :ellipsis t)
                  (egaf-text (format "%s" (or val "—"))
                             :size font-size
                             :font val-font
                             :weight 'medium
                             :color (or col (egaf--tok st :text))
                             :align 'right :ellipsis t)))))))

;;;; Production Virtualized Sortable/Resizable/Tree Data Table (`egaf-data-table`)

(defun egaf--dt-row-get (row col-key)
  "Read COL-KEY from ROW (plist, alist, or vector)."
  (cond
   ((functionp col-key) (funcall col-key row))
   ((and (consp row) (keywordp (car row))) (plist-get row col-key))
   ((consp row) (cdr (assq col-key row)))
   (t nil)))

(defun egaf--dt-compare (a b)
  "Compare table cell values A and B (numbers numerically, strings case-folded)."
  (cond
   ((and (numberp a) (numberp b)) (< a b))
   ((numberp a) nil)
   ((numberp b) t)
   (t (string-lessp (downcase (format "%s" (or a "")))
                    (downcase (format "%s" (or b "")))))))

(defun egaf--dt-row-matches-p (row needle keys)
  "Return non-nil when ROW matches case-folded substring NEEDLE across KEYS."
  (cl-some (lambda (k)
             (when-let* ((v (egaf--dt-row-get row k)))
               (string-match-p
                needle
                (downcase (if (stringp v) v (format "%s" v))))))
           keys))

(defun egaf--dt-build-tree (rows get-id parent-key collapsed-list)
  "Arrange ROWS into a flattened depth-annotated parent-child tree."
  (let ((by-id (make-hash-table :test #'equal))
        (kids-ht (make-hash-table :test #'equal))
        (visited (make-hash-table :test #'equal))
        (roots nil)
        (out nil)
        (idx 0))
    (dolist (r rows)
      (puthash (funcall get-id r idx) r by-id)
      (setq idx (1+ idx)))
    (setq idx 0)
    (dolist (r rows)
      (let* ((rid (funcall get-id r idx))
             (pid (egaf--dt-row-get r parent-key)))
        (setq idx (1+ idx))
        (if (and pid (not (equal pid 0)) (not (equal pid rid)) (gethash pid by-id))
            (puthash pid (append (gethash pid kids-ht) (list r)) kids-ht)
          (push r roots))))
    (setq roots (nreverse roots))
    (cl-labels
        ((dfs (r depth)
           (let ((rid (funcall get-id r 0)))
             (unless (gethash rid visited)
               (puthash rid t visited)
               (let* ((kids (gethash rid kids-ht))
                      (collapsed (and collapsed-list (member rid collapsed-list) t)))
                 (push (append (list :depth depth
                                     :has-children (and kids t)
                                     :collapsed collapsed)
                               r)
                       out)
                 (when (and kids (not collapsed))
                   (dolist (k kids)
                     (dfs k (1+ depth)))))))))
      (dolist (r roots)
        (dfs r 0)))
    (nreverse out)))

(egaf-defcomponent egaf-data-table (&key columns rows
                                         (row-id :id)
                                         selected-id bind (auto-select t)
                                         multi-select selected-ids
                                         on-selection-change batch-actions
                                         (key-nav t)
                                         filter filter-keys where
                                         tree-parent
                                         sort-by (sort-asc nil)
                                         on-sort on-select on-activate
                                         on-context-menu on-toggle-expand
                                         on-scroll on-reach-end
                                         (row-height 28.0) (header-height 28.0)
                                         height (flex 1.0)
                                         bg header-bg (row-radius 0.0)
                                         (zebra t) (resizable t)
                                         empty-title empty-subtitle
                                         (scroll-id 'egaf-dt-scroll)
                                         dom-collection dom-title dom-editable
                                         dom-format-row on-dom-commit
                                         key id style)
  "Production desktop data table with elastic virtualization, responsive columns,
built-in `:filter' / `:where', built-in or controlled sorting, `:tree-parent'
hierarchy disclosure, `:multi-select' checkboxes with Shift-range and
`:batch-actions', column resize, `:bind', and keyboard navigation
\(`j'/`k'/`C-n'/`C-p'/arrows/`<prior>'/`<next>'/`<home>'/`<end>'/`g'/`G'/`RET').

Each column in COLUMNS is a plist:
  `(:key K :title STR :width PX-OR-FR :min-width PX :hide-below PX
    :align left|right|center :sortable BOOL :tabular BOOL :mono BOOL
    :weight SYM :tree BOOL :format FN :color FN :render FN)'."
  (let* ((app (egaf-use-app))
         (st (egaf--st style))
         (vw (car (egaf-use-viewport)))
         (col-id (or dom-collection id key scroll-id 'table))
         (vis-columns
          (or (cl-remove-if
               (lambda (c)
                 (let ((hb (plist-get c :hide-below)))
                   (and (numberp hb) (< vw (float hb)))))
               columns)
              (list (car columns))))
         (eff-bind (egaf--resolve-bind bind))
         (local-sel (egaf-use-signal :sel nil))
         (local-multi (egaf-use-signal :multi-ids nil))
         (multi-anchor (egaf-use-memo :multi-anchor nil (lambda () (list nil))))
         (local-sort (egaf-use-signal :sort nil))
         (collapsed-sig (egaf-use-signal :collapsed nil))
         (col-widths-sig (egaf-use-signal :col-widths nil))
         (drag-base-cell (egaf-use-memo :drag-base nil (lambda () (list 0.0))))
         (col-overrides (egaf-sig-get col-widths-sig))
         (controlled-multi (functionp on-selection-change))
         (eff-multi-ids (when multi-select
                          (if controlled-multi selected-ids
                            (egaf-sig-get local-multi))))
         (controlled-sort (functionp on-sort))
         (ls (egaf-sig-get local-sort))
         (ls-valid (and (consp ls)
                        (equal (nth 0 ls) sort-by)
                        (equal (nth 1 ls) sort-asc)))
         (eff-sort-by (cond (controlled-sort sort-by)
                            (ls-valid (nth 2 ls))
                            (t sort-by)))
         (eff-sort-asc (cond (controlled-sort sort-asc)
                             (ls-valid (nth 3 ls))
                             (t sort-asc)))
         (filter-raw (cond
                      ((or (egaf-signal-p filter) (keywordp filter))
                       (egaf--bind-read filter ""))
                      (t filter)))
         (filter-q (if (stringp filter-raw)
                       (downcase (string-trim filter-raw))
                     ""))
         (f-keys (or filter-keys
                     (delq nil (mapcar (lambda (c) (plist-get c :key)) columns))))
         (get-id (lambda (r idx)
                   (cond ((functionp row-id) (funcall row-id r))
                         ((keywordp row-id) (or (plist-get r row-id) idx))
                         (t idx))))
         (has-tree-col (cl-some (lambda (c) (plist-get c :tree)) vis-columns))
         (collapsed-ids (egaf-sig-get collapsed-sig))
         (toggle-expand-fn
          (cond
           ((functionp on-toggle-expand) on-toggle-expand)
           ((and tree-parent has-tree-col)
            (lambda (_row rid)
              (let ((cur (egaf-sig-peek collapsed-sig)))
                (egaf-sig-set collapsed-sig
                              (if (member rid cur)
                                  (remove rid cur)
                                (cons rid cur))))))
           (t nil)))
         (compute-rows-fn
          (lambda (src-rows)
            (let* ((pred (cond ((functionp filter-raw) filter-raw)
                               ((functionp where) where)
                               (t nil)))
                   (needle (and (not (string-empty-p filter-q))
                                (regexp-quote filter-q)))
                   (step1
                    (if (and (null pred) (null needle))
                        src-rows
                      (cl-remove-if-not
                       (lambda (r)
                         (and (or (null pred) (funcall pred r))
                              (or (null needle)
                                  (egaf--dt-row-matches-p r needle f-keys))))
                       src-rows)))
                   (step2
                    (if (or controlled-sort (null eff-sort-by))
                        step1
                      (let* ((col (cl-find eff-sort-by columns
                                           :key (lambda (c) (or (plist-get c :sort-key)
                                                                (plist-get c :key)))))
                             (ck (or (plist-get col :sort-value)
                                     (plist-get col :key)
                                     eff-sort-by))
                             (cp (copy-sequence step1)))
                        (sort cp (lambda (r1 r2)
                                   (let ((v1 (egaf--dt-row-get r1 ck))
                                         (v2 (egaf--dt-row-get r2 ck)))
                                     (if eff-sort-asc
                                         (egaf--dt-compare v1 v2)
                                       (egaf--dt-compare v2 v1))))))))
                   (step3
                    (if (and tree-parent has-tree-col (string-empty-p filter-q))
                        (egaf--dt-build-tree step2 get-id tree-parent collapsed-ids)
                      step2)))
              step3)))
         (base-rows
          (egaf-use-memo
           :base-rows
           (list rows where filter-raw filter-q controlled-sort
                 eff-sort-by eff-sort-asc tree-parent has-tree-col collapsed-ids)
           (lambda () (funcall compute-rows-fn rows))))
         (base-row-vec (egaf-use-memo :base-row-vec (list base-rows)
                                      (lambda () (vconcat base-rows))))
         (live-src-rows
          (if (and app (fboundp 'egaf-dom-draft-items))
              (egaf-dom-draft-items app col-id rows)
            rows))
         (row-vec
          (if (eq live-src-rows rows)
              base-row-vec
            (vconcat (funcall compute-rows-fn live-src-rows))))
         (nrows (length row-vec))
         (cur-sel-id (cond (eff-bind
                            (let ((v (egaf-sig-get eff-bind)))
                              (unless (eq v 'egaf--missing) v)))
                           ((not (null selected-id)) selected-id)
                           (t (egaf-sig-get local-sel))))
         (sel-idx (or (and cur-sel-id
                           (cl-loop for i from 0 below nrows
                                    when (equal (funcall get-id (aref row-vec i) i)
                                                cur-sel-id)
                                    return i))
                      (and auto-select (> nrows 0) 0)))
         (eff-sel-id (and sel-idx (< sel-idx nrows)
                          (funcall get-id (aref row-vec sel-idx) sel-idx)))
         (multi-ht (when (and multi-select (consp eff-multi-ids))
                     (let ((ht (make-hash-table :test #'equal)))
                       (dolist (mid eff-multi-ids) (puthash mid t ht))
                       ht)))
         (all-checked-p (and multi-select (> nrows 0) multi-ht
                             (= (cl-loop for i from 0 below nrows
                                         count (gethash (funcall get-id (aref row-vec i) i)
                                                        multi-ht))
                                nrows)))
         (commit-multi
          (lambda (next-ids)
            (unless controlled-multi
              (egaf-sig-set local-multi next-ids))
            (when (functionp on-selection-change)
              (let ((ht (make-hash-table :test #'equal))
                    (sel-rows nil))
                (dolist (mid next-ids) (puthash mid t ht))
                (dotimes (i nrows)
                  (let* ((r (aref row-vec i))
                         (rid (funcall get-id r i)))
                    (when (gethash rid ht)
                      (push r sel-rows))))
                (funcall on-selection-change next-ids (nreverse sel-rows))))))
         (toggle-all-multi
          (lambda (_ev)
            (if all-checked-p
                (funcall commit-multi nil)
              (let ((ids nil))
                (dotimes (i nrows)
                  (push (funcall get-id (aref row-vec i) i) ids))
                (funcall commit-multi (nreverse ids))))))
         (toggle-row-multi
          (lambda (rid ridx ev)
            (let* ((cur (if controlled-multi selected-ids (egaf-sig-peek local-multi)))
                   (shift-p (memq 'shift (plist-get ev :modifiers)))
                   (anc (car multi-anchor)))
              (if (and shift-p (integerp anc) (>= anc 0) (< anc nrows))
                  (let* ((lo (min anc ridx))
                         (hi (max anc ridx))
                         (next (copy-sequence cur)))
                    (cl-loop for i from lo to hi
                             for mid = (funcall get-id (aref row-vec i) i)
                             unless (member mid next)
                             do (push mid next))
                    (setcar multi-anchor ridx)
                    (funcall commit-multi (nreverse next)))
                (setcar multi-anchor ridx)
                (funcall commit-multi
                         (if (member rid cur)
                             (cl-remove rid cur :test #'equal)
                           (append cur (list rid))))))))
         (base-tracks
          (mapcar (lambda (c)
                    (let* ((ck (plist-get c :key))
                           (ov (plist-get col-overrides ck))
                           (w (or ov (plist-get c :width) '(:minmax 96.0 (:fr 1)))))
                      (if (equal w '(:fr 1))
                          (list :minmax (float (or (plist-get c :min-width) 96.0)) '(:fr 1))
                        w)))
                  vis-columns))
         (tracks (if multi-select (cons 32.0 base-tracks) base-tracks))
         (live-sel-idx
          (lambda ()
            (let ((cid (cond (eff-bind
                              (let ((v (egaf-sig-peek eff-bind)))
                                (unless (eq v 'egaf--missing) v)))
                             ((not (null selected-id)) selected-id)
                             (t (egaf-sig-peek local-sel)))))
              (or (and cid
                       (cl-loop for i from 0 below nrows
                                when (equal (funcall get-id (aref row-vec i) i) cid)
                                return i))
                  sel-idx))))
         (select-index
          (lambda (next-idx)
            (when (> nrows 0)
              (let* ((clamped (min (1- nrows) (max 0 next-idx)))
                     (r (aref row-vec clamped))
                     (rid (funcall get-id r clamped)))
                (egaf-sig-set local-sel rid)
                (egaf--bind-write eff-bind nil rid)
                (when (functionp on-select)
                  (funcall on-select r rid clamped))
                (when (and app (egaf-live-p app))
                  (egaf-scroll-into-view app scroll-id clamped row-height))))))
         (step-index
          (lambda (delta)
            (let ((cur (funcall live-sel-idx)))
              (funcall select-index
                       (cond
                        (cur (+ cur delta))
                        ((>= delta 0) 0)
                        (t (max 0 (1- nrows))))))))
         (activate-cur
          (lambda ()
            (let ((cur (funcall live-sel-idx)))
              (when (and cur (>= cur 0) (< cur nrows))
                (let* ((r (aref row-vec cur))
                       (rid (funcall get-id r cur)))
                  (if (functionp on-activate)
                      (funcall on-activate r rid cur)
                    (when (functionp on-select)
                      (funcall on-select r rid cur))))))))
         (km (when key-nav
               (let ((m (make-sparse-keymap))
                     (dom-p (bound-and-true-p egaf-dom-enabled)))
                 (dolist (k (if dom-p '("j") '("j" "<down>" "C-n")))
                   (define-key
                    m (kbd k)
                    (lambda ()
                      (interactive)
                      (if (and (fboundp 'egaf-dom-should-delegate-motion-p)
                               (egaf-dom-should-delegate-motion-p
                                col-id 1 (funcall live-sel-idx) nrows)
                               (fboundp 'egaf-dom-step-line))
                          (egaf-dom-step-line 1)
                        (funcall step-index 1)))))
                 (dolist (k (if dom-p '("k") '("k" "<up>" "C-p")))
                   (define-key
                    m (kbd k)
                    (lambda ()
                      (interactive)
                      (if (and (fboundp 'egaf-dom-should-delegate-motion-p)
                               (egaf-dom-should-delegate-motion-p
                                col-id -1 (funcall live-sel-idx) nrows)
                               (fboundp 'egaf-dom-step-line))
                          (egaf-dom-step-line -1)
                        (funcall step-index -1)))))
                 (unless dom-p
                   (dolist (k '("<next>" "C-v"))
                     (define-key m (kbd k)
                                 (lambda () (interactive) (funcall step-index 10))))
                   (dolist (k '("<prior>" "M-v"))
                     (define-key m (kbd k)
                                 (lambda () (interactive) (funcall step-index -10)))))
                 (dolist (k (if dom-p '("g") '("g" "<home>")))
                   (define-key m (kbd k)
                               (lambda ()
                                 (interactive)
                                 (if mark-active
                                     (let ((was mark-active))
                                       (beginning-of-line)
                                       (setq deactivate-mark nil mark-active was))
                                   (funcall select-index 0)))))
                 (dolist (k (if dom-p '("G") '("G" "<end>")))
                   (define-key m (kbd k)
                               (lambda ()
                                 (interactive)
                                 (if mark-active
                                     (let ((was mark-active))
                                       (end-of-line)
                                       (setq deactivate-mark nil mark-active was))
                                   (funcall select-index (max 0 (1- nrows)))))))
                 (when (functionp toggle-expand-fn)
                   (define-key m (kbd "SPC")
                               (lambda () (interactive)
                                 (let ((cur (funcall live-sel-idx)))
                                   (when (and cur (>= cur 0) (< cur nrows))
                                     (let* ((r (aref row-vec cur))
                                            (rid (funcall get-id r cur)))
                                       (funcall toggle-expand-fn r rid)))))))
                 (dolist (k '("RET" "<return>"))
                   (define-key
                    m (kbd k)
                    (lambda ()
                      (interactive)
                      (if (and (fboundp 'egaf-dom-has-action-at-point-p)
                               (egaf-dom-has-action-at-point-p)
                               (fboundp 'egaf-dom-activate-at-point))
                          (egaf-dom-activate-at-point)
                        (funcall activate-cur)))))
                 m)))
         (dark-p (egaf--tok st :dark))
         (table-bg (if (eq bg 'transparent) nil (or bg (egaf--tok st :bg))))
         (hdr-bg (if (eq header-bg 'transparent) nil (or header-bg (egaf--tok st :surface))))
         (rrad (float (or row-radius 0.0)))
         (sel-bg (if dark-p
                     (egaf-color-alpha "#ffffff" 0.075)
                   (egaf-color-alpha "#0f172a" 0.055)))
         (zebra-bg (egaf-color-alpha (egaf--tok st :text) (if dark-p 0.022 0.018)))
         (hov-bg (egaf-color-alpha (egaf--tok st :text) (if dark-p 0.05 0.036))))
    (egaf-vstack
     :key (or key id 'egaf-data-table) :id (or id 'egaf-data-table)
     :width 'fill :height (or height 'fill)
     :flex (if (numberp height) nil flex)
     :bg table-bg
     :focusable t :keymap km
     :dom (list :role 'collection
                :collection col-id
                :title (or dom-title
                           (and dom-collection (symbol-name dom-collection))
                           (and id (format "%s" id))
                           "Table")
                :items (if (bound-and-true-p egaf-edit-mode)
                           base-row-vec
                         row-vec)
                :columns columns
                :get-id get-id
                :format-item dom-format-row
                :selected-id eff-sel-id
                :selected-ids eff-multi-ids
                :scroll-id scroll-id
                :item-height (float row-height)
                :editable dom-editable
                :on-select (lambda (row rid ridx)
                             (egaf-sig-set local-sel rid)
                             (egaf--bind-write eff-bind nil rid)
                             (when (functionp on-select)
                               (funcall on-select row rid ridx)))
                :on-select-multi (when multi-select commit-multi)
                :on-activate on-activate
                :on-commit on-dom-commit)
     ;; 0. Optional Batch Actions Strip when multi-select has checked rows
     (when (and multi-select (consp eff-multi-ids) batch-actions)
       (let ((sel-rows (cl-loop for i from 0 below nrows
                                for r = (aref row-vec i)
                                when (and multi-ht (gethash (funcall get-id r i) multi-ht))
                                collect r))
             (clear-fn (lambda () (funcall commit-multi nil))))
         (egaf-box :key 'dt-batch-bar
                   :id (when (and id (symbolp id)) (intern (format "%s-batch-bar" id)))
                   :width 'fill :flex-shrink 0.0
                   :padding '(6 10)
                   :bg (or (egaf--tok st :surface-2)
                           (egaf-color-alpha (egaf--tok st :text) (if dark-p 0.07 0.045)))
                   :border-bottom (list 1.0 (egaf--tok st :border-subtle))
           (if (functionp batch-actions)
               (funcall batch-actions sel-rows eff-multi-ids clear-fn)
             batch-actions))))
     ;; 1. Fixed Sortable + Column-Resizable Table Header
     (egaf-grid
      :key 'dt-hdr :cols tracks :gap 0.0
      :width 'fill :height header-height :padding '(0 10)
      :bg hdr-bg
      :border-bottom (list 1.0 (egaf--tok st :border-subtle))
      (append
       (when multi-select
         (list
          (egaf-box
           :key 'dth-multi
           :id (when (and id (symbolp id)) (intern (format "%s-select-all" id)))
           :width 'fill :height header-height
           :align 'center :justify 'center :cursor 'hand
           :on-click toggle-all-multi
           (egaf-box :width 15.0 :height 15.0 :radius 4.0
                     :align 'center :justify 'center
                     :bg (when all-checked-p (egaf--tok st :accent))
                     :border (if all-checked-p (egaf--tok st :accent)
                               (egaf--tok st :border-strong))
                     :border-width 1.4
             (when all-checked-p
               (egaf-icon 'check :size 10.0 :color "#ffffff"))))))
       (cl-loop
        for cidx from 0
        for col in vis-columns
       for ck = (plist-get col :key)
       for sk = (or (plist-get col :sort-key) ck)
       for title = (or (plist-get col :title) "")
       for align = (or (plist-get col :align) 'left)
       for sortable = (if (plist-member col :sortable) (plist-get col :sortable) t)
       for active-sort = (and sortable eff-sort-by (equal sk eff-sort-by))
       for raw-w = (or (plist-get col-overrides ck) (plist-get col :width))
       for can-resize = (and resizable (numberp raw-w))
       for min-cw = (float (or (plist-get col :min-width) 54.0))
       collect
       (let ((this-ck ck)
             (this-sk sk)
             (this-sortable sortable)
             (this-active active-sort)
             (this-align align)
             (this-w (and (numberp raw-w) (float raw-w)))
             (this-min min-cw))
         (egaf-zstack
          :key (format "dth-%s" ck) :width 'fill :height header-height :overflow 'hidden
          (egaf-hstack
           :id (or (plist-get col :header-id)
                   (and id (symbolp id) (symbolp this-sk)
                        (intern (format "%s-sort-%s" id this-sk))))
           :width 'fill :height header-height :padding '(0 6) :gap 4.0
           :align 'center :overflow 'hidden
           :justify (pcase align ('right 'end) ('center 'center) (_ 'start))
           :cursor (if this-sortable 'hand 'default)
           :hover (when this-sortable
                    (list :bg (egaf-color-alpha (egaf--tok st :text) 0.04)))
           :on-click (when this-sortable
                       (lambda (_ev)
                         (let ((next-asc (if this-active
                                             (not eff-sort-asc)
                                           (not (eq this-align 'right)))))
                           (if controlled-sort
                               (funcall on-sort this-sk next-asc)
                             (egaf-sig-set local-sort
                                           (list sort-by sort-asc this-sk next-asc))))))
           (when (and this-active (eq align 'right))
             (egaf-text (if eff-sort-asc "▲" "▼")
                        :size 8.5 :color (egaf--tok st :accent) :ellipsis nil))
           (egaf-text title
                      :size 11.0
                      :weight (if this-active 'bold 'medium)
                      :color (if this-active
                                 (egaf--tok st :text)
                               (egaf--tok st :text-muted))
                      :align align :ellipsis t)
           (when (and this-active (not (eq align 'right)))
             (egaf-text (if eff-sort-asc "▲" "▼")
                        :size 8.5 :color (egaf--tok st :accent) :ellipsis nil)))
          ;; Column resize drag handle on right edge of numeric-width columns
          (when can-resize
            (egaf-box
             :key (format "dth-rsz-%s" this-ck)
             :position 'absolute :right 0.0 :top 4.0
             :width 6.0 :height (- header-height 8.0)
             :cursor 'ew-resize
             :border-right (list 1.0 (egaf--tok st :border-subtle))
             :hover (list :bg (egaf-color-alpha (egaf--tok st :accent) 0.35))
             :on-drag
             (lambda (ev)
               (egaf-stop-propagation ev)
               (when (eq (plist-get ev :phase) 'start)
                 (setcar drag-base-cell
                         (float (or (plist-get (egaf-sig-peek col-widths-sig) this-ck)
                                    this-w))))
               (let* ((dx (float (or (plist-get ev :dx) 0.0)))
                      (nw (max this-min (+ (car drag-base-cell) dx)))
                      (cur-pl (copy-sequence (egaf-sig-peek col-widths-sig))))
                 (egaf-sig-set col-widths-sig
                               (plist-put cur-pl this-ck nw)))))))))))
     ;; 2. Layout-Time Elastic Virtualized Table Body
     (egaf-scroll
      :key (format "%s-body" (or key scroll-id))
      :id scroll-id :scroll-id scroll-id
      :width 'fill :height 'fill :flex 1.0
      :show-scrollbar t
      :on-scroll on-scroll
      :on-reach-end on-reach-end
      :bg table-bg
      :virtual-items row-vec
      :item-height (float row-height)
      :overscan 4
      :empty-node (egaf-empty-state (or empty-title "No matching items")
                                    :subtitle empty-subtitle
                                    :icon 'search :style st)
      :render-item
      (lambda (row ridx)
        (let* ((rid (funcall get-id row ridx))
               (is-checked (and multi-select multi-ht (gethash rid multi-ht)))
               (is-sel (or is-checked (equal rid eff-sel-id)))
               (rbg (cond (is-sel sel-bg)
                          ((and zebra (= (mod ridx 2) 1)) zebra-bg)
                          (t nil))))
          (egaf-grid
           :key (format "dtr-%s" rid)
           :dom-item (list :collection col-id
                           :item-id rid
                           :index ridx
                           :object row
                           :on-activate on-activate)
           :cols tracks :gap 0.0
           :width 'fill :height row-height :padding '(0 10)
           :radius rrad
           :bg rbg
           :border-left (when (and is-sel (<= rrad 0.0))
                          (list 2.0 (egaf--tok st :accent)))
           :cursor 'hand
           :hover (unless is-sel (list :bg hov-bg))
           :on-click (lambda (ev)
                       (if multi-select
                           (funcall toggle-row-multi rid ridx ev)
                         (egaf-sig-set local-sel rid)
                         (egaf--bind-write eff-bind nil rid)
                         (when (functionp on-select)
                           (funcall on-select row rid ridx))))
           :on-double-click (when (functionp on-activate)
                              (lambda (_ev)
                                (funcall on-activate row rid ridx)))
           :on-context-menu (when (functionp on-context-menu)
                              (lambda (ev)
                                (egaf-sig-set local-sel rid)
                                (egaf--bind-write eff-bind nil rid)
                                (when (functionp on-select)
                                  (funcall on-select row rid ridx))
                                (funcall on-context-menu ev row rid ridx)))
           (append
            (when multi-select
              (list
               (egaf-box
                :key (format "dtr-chk-%s" rid)
                :id (when (and id (symbolp id)) (intern (format "%s-chk-%d" id ridx)))
                :width 'fill :height row-height
                :align 'center :justify 'center :cursor 'hand
                :on-click (lambda (ev)
                            (egaf-stop-propagation ev)
                            (funcall toggle-row-multi rid ridx ev))
                (egaf-box :width 15.0 :height 15.0 :radius 4.0
                          :align 'center :justify 'center
                          :bg (when is-checked (egaf--tok st :accent))
                          :border (if is-checked (egaf--tok st :accent)
                                    (egaf--tok st :border-strong))
                          :border-width 1.4
                  (when is-checked
                    (egaf-icon 'check :size 10.0 :color "#ffffff"))))))
            (mapcar
             (lambda (col)
              (let* ((ck (plist-get col :key))
                     (raw-v (egaf--dt-row-get row ck))
                     (render-cell (plist-get col :render))
                     (fmt-fn (plist-get col :format))
                     (col-fn (plist-get col :color))
                     (align (or (plist-get col :align) 'left))
                     (mono (plist-get col :mono))
                     (tab (if (plist-member col :tabular)
                              (plist-get col :tabular)
                            (eq align 'right)))
                     (tree (plist-get col :tree))
                     (wt (or (plist-get col :weight) (if is-sel 'medium 'normal)))
                     (fg (or (and (functionp col-fn) (funcall col-fn raw-v row st))
                             (if is-sel (egaf--tok st :text)
                               (egaf--tok st :text-secondary))))
                     (txt (cond ((functionp fmt-fn) (funcall fmt-fn raw-v row))
                                ((stringp fmt-fn) (format fmt-fn (or raw-v 0.0)))
                                ((stringp raw-v) raw-v)
                                ((null raw-v) "—")
                                (t (format "%s" raw-v))))
                     (fnt (cond (mono (egaf--tok st :font-mono))
                                (tab "tabular")
                                (t nil))))
                (cond
                 ((functionp render-cell)
                  (let ((clip-cell (if (plist-member col :clip)
                                       (plist-get col :clip)
                                     t)))
                    (egaf-box :width 'fill :height row-height
                              :align (pcase align ('center 'center) ('right 'end) (_ 'start))
                              :justify 'center
                              :overflow (when clip-cell 'hidden)
                      (funcall render-cell raw-v row is-sel st))))
                 (tree
                  (let* ((depth (max 0 (or (egaf--dt-row-get row :depth) 0)))
                         (has-ch (egaf--dt-row-get row :has-children))
                         (collapsed (egaf--dt-row-get row :collapsed))
                         (indent (+ 6.0 (* (float depth) 14.0))))
                    (egaf-hstack
                     :width 'fill :height row-height :overflow 'hidden
                     :padding (list 0 6 0 indent) :gap 4.0 :align 'center
                     (if has-ch
                         (egaf-box
                          :width 14.0 :height 18.0 :align 'center :justify 'center
                          :radius 3.0 :cursor 'hand :flex-shrink 0.0
                          :hover (list :bg (egaf-color-alpha (egaf--tok st :text) 0.08))
                          :on-click (lambda (ev)
                                      (egaf-stop-propagation ev)
                                      (when (functionp toggle-expand-fn)
                                        (funcall toggle-expand-fn row rid)))
                          (egaf-text (if collapsed "▸" "▾")
                                     :size 10.0 :color (egaf--tok st :text-muted)
                                     :ellipsis nil))
                       (when (> depth 0)
                         (egaf-spacer :width 10.0 :flex 0.0)))
                     (egaf-text txt :flex 1.0 :size 12.0 :font fnt
                                :weight wt :color fg :ellipsis t))))
                 (t
                  (egaf-text txt
                             :width 'fill :height row-height :padding '(0 6)
                             :size 12.0 :font fnt :weight wt
                             :color fg :align align :valign 'middle
                             :ellipsis t)))))
             vis-columns)))))))))

;;;; Component-Isolated Pixel-Exact Time-Series & Sparkline Chart (`egaf-chart`)

(egaf-defcomponent egaf-chart (&key title subtitle right-label
                                    series (y-max 'auto) format-y
                                    (height 118.0) flex (grid-lines 2)
                                    key id style)
  "Declarative pixel-exact GPU chart with isolated local hover scrubbing.
Hovering across `egaf-chart' updates only its own component instance without
re-rendering sibling tables or parent views.

SERIES is a list of plists:
  `(:label STR :values SEQ :color HEX :fill-alpha FLOAT)'."
  (let* ((st (egaf--st style))
         (scrub-sig (egaf-use-signal :scrub nil))
         (scrub-frac (egaf-sig-get scrub-sig))
         (fmt (or format-y (lambda (v) (format "%.0f" v))))
         (vec-series
          (mapcar (lambda (s)
                    (list :label (or (plist-get s :label) "")
                          :vec (vconcat (plist-get s :values))
                          :color (or (plist-get s :color) (egaf--tok st :accent))
                          :fill-alpha (float (or (plist-get s :fill-alpha) 0.13))))
                  series))
         (max-len (cl-loop for s in vec-series
                           maximize (length (plist-get s :vec))
                           into m finally return (or m 0)))
         (peak (let ((p 0.0))
                 (dolist (s vec-series)
                   (let ((v (plist-get s :vec)))
                     (dotimes (i (length v))
                       (let ((x (float (or (aref v i) 0.0))))
                         (when (> x p) (setq p x))))))
                 p))
         (eff-ymax (max 1.0 (if (numberp y-max)
                                (float y-max)
                              (* (max 1.0 peak) 1.15))))
         (scrub-idx (and (numberp scrub-frac) (> max-len 1)
                         (min (1- max-len)
                              (max 0 (round (* scrub-frac (1- max-len)))))))
         (header-readout
          (if scrub-idx
              (mapconcat
               (lambda (s)
                 (let* ((v (plist-get s :vec))
                        (n (length v))
                        (val (if (> n 0)
                                 (aref v (min (1- n) scrub-idx))
                               0.0))
                        (lbl (plist-get s :label)))
                   (if (string-empty-p lbl)
                       (funcall fmt val)
                     (format "%s %s" lbl (funcall fmt val)))))
               vec-series "  ·  ")
            right-label)))
    (egaf-vstack
     :key (or key id 'egaf-chart) :id (or id 'egaf-chart)
     :width 'fill :height height :flex flex
     :padding '(8 14 10 14) :gap 6.0
     :bg (egaf--tok st :bg)
     :border-top (list 1.0 (egaf--tok st :border))
     (when (or title subtitle header-readout)
       (egaf-hstack :width 'fill :height 18.0 :gap 8.0 :align 'center
                    :justify 'between :overflow 'hidden
         (egaf-hstack :flex 1.0 :gap 8.0 :align 'center :overflow 'hidden
           (when title
             (egaf-text title :size 11.5 :weight 'bold
                        :color (egaf--tok st :text-secondary) :ellipsis t))
           (when subtitle
             (egaf-text subtitle :size 11.0
                        :color (egaf--tok st :text-muted) :ellipsis t)))
         (when header-readout
           (egaf-text header-readout :size 11.0 :font "tabular" :weight 'medium
                      :color (if scrub-idx (egaf--tok st :accent)
                               (egaf--tok st :text-muted))
                      :align 'right :ellipsis nil :flex-shrink 0.0))))
     (egaf-vector
      :key (format "%s-vec" (or key id 'chart))
      :width 'fill :flex 1.0
      :view-box 'pixel
      :cursor 'crosshair
      :on-pointer-move
      (lambda (ev)
        (let ((f (plist-get ev :fraction-x)))
          (when (numberp f)
            (let ((q (/ (float (round (* f 200.0))) 200.0)))
              (unless (equal q (egaf-sig-peek scrub-sig))
                (egaf-sig-set scrub-sig q))))))
      :on-hover
      (lambda (ev)
        (when (eq (plist-get ev :type) 'hover-leave)
          (egaf-sig-set scrub-sig nil)))
      :render
      (lambda (w h)
        (let* ((cmds nil)
               (pad-t 4.0)
               (pad-b 3.0)
               (plot-h (max 8.0 (- h pad-t pad-b)))
               (grid-col (egaf--tok st :border-subtle)))
          ;; Subtle horizontal reference gridlines
          (when (> grid-lines 0)
            (dotimes (gi (1+ grid-lines))
              (let ((gy (+ pad-t (* plot-h (/ (float gi) (float grid-lines))))))
                (push (list :line :x1 0.0 :y1 gy :x2 w :y2 gy
                            :stroke grid-col :line-width 1.0)
                      cmds))))
          ;; Area fill + crisp polyline for each series
          (dolist (s vec-series)
            (let* ((v (plist-get s :vec))
                   (n (length v))
                   (col (plist-get s :color))
                   (fa (plist-get s :fill-alpha)))
              (when (>= n 2)
                (let ((pts nil))
                  (dotimes (i n)
                    (let* ((px (* w (/ (float i) (float (1- n)))))
                           (val (max 0.0 (min eff-ymax (float (or (aref v i) 0.0)))))
                           (py (+ pad-t (* plot-h (- 1.0 (/ val eff-ymax))))))
                      (push (list px py) pts)))
                  (setq pts (nreverse pts))
                  (push (append (list :polyline :points pts
                                      :stroke col :line-width 1.6)
                                (when (> fa 0.005)
                                  (list :fill-under (egaf-color-alpha col fa))))
                        cmds)
                  ;; Pixel-exact 1:1 circular marker when scrubbing!
                  (when scrub-idx
                    (let* ((si (min (1- n) scrub-idx))
                           (pt (nth si pts)))
                      (when pt
                        (push (list :circle :cx (car pt) :cy (cadr pt) :r 4.2
                                    :fill (egaf--tok st :bg)
                                    :stroke col :line-width 1.8)
                              cmds))))))))
          ;; Vertical scrub crosshair line
          (when (and scrub-idx (> max-len 1))
            (let ((sx (* w (/ (float scrub-idx) (float (1- max-len))))))
              (push (list :line :x1 sx :y1 0.0 :x2 sx :y2 h
                          :stroke (egaf-color-alpha (egaf--tok st :text) 0.28)
                          :line-width 1.0)
                    cmds)))
          (nreverse cmds)))))))

;;;; Imperative Styled Overlay Components Built on Core `egaf-overlay-set'

(defun egaf--render-styled-tooltip (txt rect style vw vh)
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

(setq egaf-tooltip-render-function #'egaf--render-styled-tooltip)

(cl-defun egaf-notify (app message &key (variant 'info) (duration 2.4)
                           icon (placement 'bottom-right) (bottom-offset 18.0))
  "Display a non-blocking floating toast MESSAGE on APP for DURATION seconds.
PLACEMENT is `bottom-right' (default), `top-center', `top-right', or
`bottom-center'.  BOTTOM-OFFSET shifts bottom toasts clear of footers."
  (let ((a (or app (egaf-buffer-app))))
    (when (and a (egaf-live-p a) (stringp message) (not (string-empty-p message)))
      (let ((tag (or (egaf-app-name a) "egaf")))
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
                          (_ (max 14.0 (- vh th (float bottom-offset)))))))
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

(cl-defun egaf-confirm (app &key title subtitle
                            (confirm-label "Confirm")
                            (cancel-label "Cancel")
                            danger extra-buttons on-confirm on-cancel)
  "Open a focus-trapped confirmation dialog on APP via `egaf-overlay-set'."
  (let ((a (or app (egaf-buffer-app))))
    (when (and a (egaf-live-p a))
      (let ((close-cancel (lambda (&optional _ev)
                            (egaf-overlay-clear a :confirm)
                            (when (functionp on-cancel) (funcall on-cancel)))))
        (egaf-overlay-set
         a :confirm
         (lambda (style vw _vh)
           (let ((rad (float (or (plist-get style :radius-control) 8.0)))
                 (bw (float (or (plist-get style :border-width) 1.0)))
                 (card-w (min 420.0 (max 240.0 (- vw 32.0)))))
             (ignore rad)
             (egaf-portal
              :key "egaf-rt-confirm" :placement 'center :z 250
              :backdrop (plist-get style :scrim)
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
                 (egaf-button cancel-label :key 'rt-cfm-cancel :id 'egaf-confirm-cancel
                              :size 'sm :style style :on-click close-cancel)
                 (cl-loop for eidx from 0
                          for eb in extra-buttons
                          for elbl = (nth 0 eb)
                          for ecb = (nth 1 eb)
                          collect
                          (egaf-button
                           elbl :key (format "rt-cfm-ex-%d" eidx)
                           :id (intern (format "egaf-confirm-extra-%d" eidx))
                           :size 'sm :style style
                           :on-click (lambda (_ev)
                                       (egaf-overlay-clear a :confirm)
                                       (when (functionp ecb) (funcall ecb)))))
                 (egaf-button confirm-label :key 'rt-cfm-ok :id 'egaf-confirm-ok
                              :size 'sm :variant (if danger 'danger 'primary)
                              :style style
                              :on-click (lambda (_ev)
                                          (egaf-overlay-clear a :confirm)
                                          (when (functionp on-confirm)
                                            (funcall on-confirm)))))))))
         :on-dismiss on-cancel))))
  t)

(defun egaf-popup-menu (app event-or-xy items)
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
         (lambda (style vw _vh)
           (let ((rad (float (or (plist-get style :radius-control) 8.0)))
                 (bw (float (or (plist-get style :border-width) 1.0)))
                 (mw (min 216.0 (max 156.0 (- (float vw) 16.0)))))
             (egaf-portal
              :key "egaf-rt-popup" :x x :y y :z 270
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
                             :key (format "rt-cm-%d" idx) :width 'fill :padding '(6 10)
                             :gap 8.0 :align 'center :radius (max 0.0 (- rad 2.0))
                             :cursor 'hand
                             :hover (list :bg (if danger (plist-get style :danger-soft)
                                                (plist-get style :surface-hover)))
                             :on-click (lambda (ev)
                                         (egaf-overlay-clear a :popup)
                                         (when (functionp cb) (funcall cb ev)))
                             (when ico (egaf-icon ico :size 13.0 :color fg))
                             (egaf-text lbl :flex 1.0 :size 12.0 :color fg :ellipsis t)
                             (when sc
                               (egaf-text sc :size 11.0 :font (plist-get style :font-mono)
                                          :color (plist-get style :text-subtle)
                                          :ellipsis nil))))))))))
         :on-dismiss nil))))
  t)

;;;; Official Consumer & Shell Components (`egaf-tabs', `egaf-section-header',
;;;; `egaf-avatar', `egaf-media-card', `egaf-sidebar-nav', `egaf-drawer')

(defun egaf-tabs (items &rest args)
  "Create an underline or pill horizontal tab bar supporting `:bind'.
ITEMS is a list of `(ID LABEL &optional COUNT)'.
ARGS accepts `[VALUE] &key BIND ON-CHANGE VARIANT HEIGHT ACCENT KEY ID STYLE'."
  (let ((pos-val (when (and args (not (keywordp (car args))))
                   (pop args))))
    (cl-destructuring-bind (&key (value pos-val) bind on-change (variant 'underline)
                                 (height 36.0) accent key id style)
        args
      (let* ((st (egaf--st style))
             (vw (car (egaf-use-viewport)))
             (compact-tabs (< vw 480.0))
             (eff-bind (egaf--resolve-bind bind))
             (cur-val (egaf--bind-read eff-bind value))
             (ac (or accent (egaf--tok st :accent)))
             (pill-p (eq variant 'pill)))
        (egaf-hstack
         :key (or key id 'egaf-tabs) :id id
         :height (float height)
         :gap (cond (pill-p 6.0) (compact-tabs 14.0) (t 22.0))
         :align 'center
         :dom (list :role 'tabs
                    :items
                    (cl-loop for item in items
                             for sym = (car item)
                             for lbl = (if (consp (cdr item)) (nth 1 item) (cdr item))
                             for cnt = (and (consp (cdr item)) (nth 2 item))
                             collect
                             (let ((target sym))
                               (list :id sym
                                     :label (if cnt (format "%s (%s)" lbl cnt) lbl)
                                     :active (equal sym cur-val)
                                     :on-activate
                                     (lambda ()
                                       (egaf--bind-write eff-bind on-change target))))))
         (cl-loop for item in items
                  for sym = (car item)
                  for lbl = (if (consp (cdr item)) (nth 1 item) (cdr item))
                  for cnt = (and (consp (cdr item)) (nth 2 item))
                  for is-active = (equal sym cur-val)
                  collect
                  (let ((target sym))
                    (if pill-p
                        (egaf-hstack
                         :key (format "tab-%s" sym)
                         :id (if (and id (symbolp id))
                                 (intern (format "%s-%s" id sym))
                               (cons 'tab sym))
                         :height (- (float height) 8.0) :padding '(0 12) :gap 5.0
                         :align 'center :radius 999.0 :flex-shrink 0.0
                         :bg (if is-active (egaf-color-alpha ac 0.14) nil)
                         :cursor 'hand :focusable t
                         :hover-style (unless is-active
                                        (list :bg (egaf-color-alpha (egaf--tok st :text) 0.05)))
                         :on-click (lambda (_ev)
                                     (egaf--bind-write eff-bind on-change target))
                         (egaf-text lbl :size 12.5
                                    :weight (if is-active 'bold 'normal)
                                    :color (if is-active ac (egaf--tok st :text-secondary))
                                    :ellipsis nil)
                         (when cnt
                           (egaf-text (format "%s" cnt) :size 10.5 :font "tabular"
                                      :color (if is-active ac (egaf--tok st :text-muted))
                                      :ellipsis nil)))
                      (egaf-vstack
                       :key (format "tab-%s" sym)
                       :id (if (and id (symbolp id))
                               (intern (format "%s-%s" id sym))
                             (cons 'tab sym))
                       :height (float height) :align 'center :justify 'between
                       :padding '(4 2 0 2) :flex-shrink 0.0
                       :cursor 'hand :focusable t
                       :on-click (lambda (_ev)
                                   (egaf--bind-write eff-bind on-change target))
                       (egaf-hstack :gap 4.0 :align 'center
                         (egaf-text lbl :size (if is-active 15.0 14.0)
                                    :weight (if is-active 'bold 'normal)
                                    :color (if is-active (egaf--tok st :text)
                                             (egaf--tok st :text-secondary))
                                    :ellipsis nil)
                         (when cnt
                           (egaf-text (format "%s" cnt) :size 10.5 :font "tabular"
                                      :color (egaf--tok st :text-muted) :ellipsis nil)))
                       (egaf-box :width 20.0 :height 3.0 :radius 999.0
                                 :bg (if is-active ac nil)))))))))))

(cl-defun egaf-section-header (title &key subtitle on-click right key id style)
  "Create a section heading row with TITLE, optional action, and RIGHT slot."
  (let ((st (egaf--st style)))
    (egaf-hstack
     :key (or key id (format "sec-%s" title)) :id id
     :width 'fill :height 30.0 :gap 10.0 :align 'center :justify 'between
     (egaf-hstack :flex 1.0 :gap 5.0 :align 'center :overflow 'hidden
                  :cursor (when (functionp on-click) 'hand)
                  :on-click on-click
       (egaf-text title :size 16.5 :weight 'bold :flex-shrink 0.0
                  :color (egaf--tok st :text) :ellipsis nil)
       (when (functionp on-click)
         (egaf-icon 'chevron-right :size 13.0 :color (egaf--tok st :text-secondary)))
       (when (and subtitle (not (string-empty-p subtitle)))
         (egaf-text subtitle :size 12.0 :color (egaf--tok st :text-muted) :ellipsis t)))
     (when right
       (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0 right)))))

(cl-defun egaf-avatar (image &key (size 36.0) (radius 999.0)
                             rotation
                             fallback-text fallback-icon bg fg
                             ring-color (ring-width 0.0)
                             on-click tooltip key id style)
  "Create a circular or rounded-square avatar / cover disc from local path or URL.
Supports optional hardware-accelerated `:rotation' in degrees."
  (let* ((st (egaf--st style))
         (sz (float size))
         (rad (min (* 0.5 sz) (float radius)))
         (has-img (and (stringp image) (not (string-empty-p image))))
         (fill-bg (or bg (egaf--tok st :surface-2)))
         (txt-col (or fg (egaf--tok st :text-secondary))))
    (egaf-zstack
     :key key :id id :width sz :height sz :radius rad :flex-shrink 0.0
     :align 'center :justify 'center
     :bg fill-bg
     :border ring-color :border-width (if ring-color (max 1.0 (float ring-width)) 0.0)
     :tooltip tooltip
     :cursor (when (functionp on-click) 'hand)
     :on-click on-click
     (if has-img
         (egaf-image image
                     :id (when id (intern (format "%s-img" id)))
                     :width sz :height sz :radius rad
                     :rotation rotation
                     :fallback-bg fill-bg :fallback-icon (or fallback-icon 'music))
       (cond
        ((and (stringp fallback-text) (not (string-empty-p fallback-text)))
         (egaf-text fallback-text :size (max 10.0 (* sz 0.36)) :weight 'bold
                    :color txt-col :align 'center :valign 'middle :ellipsis nil))
        (t
         (egaf-icon (or fallback-icon 'user) :size (max 12.0 (* sz 0.44))
                    :color txt-col)))))))

(egaf-defcomponent egaf-media-card (&key image title subtitle
                                         top-left-badge top-right-badge body-overlay
                                         (caption-mode 'below) caption-bg
                                         (width 'fill) image-height
                                         (aspect-ratio 1.0)
                                         (caption-height 52.0)
                                         (radius 10.0) show-play-badge
                                         always-show-play play-color
                                         fallback-icon on-click on-play
                                         key id style)
  "Create an aspect-exact cover card in `'below' or `'overlay' mode.
When IMAGE-HEIGHT is omitted, the cover maintains exact ASPECT-RATIO (default
`1.0' square) at any viewport width with zero stretching.  Play badge reveals
cleanly on card hover via component-isolated state unless ALWAYS-SHOW-PLAY is t."
  (let* ((st (egaf--st style))
         (hov-sig (egaf-use-signal :hov nil))
         (is-hov (egaf-sig-get hov-sig))
         (rad (float radius))
         (ih (and (numberp image-height) (float image-height)))
         (ar (unless ih (float (or aspect-ratio 1.0))))
         (ch (float caption-height))
         (pcol (or play-color (egaf--tok st :accent)))
         (show-play (or always-show-play is-hov))
         (on-hov (lambda (ev)
                   (let ((enter (eq (plist-get ev :type) 'hover-enter)))
                     (unless (eq enter (egaf-sig-peek hov-sig))
                       (egaf-sig-set hov-sig enter)))))
         (play-btn
          (when (or show-play-badge (functionp on-play))
            (egaf-box :position 'absolute :right 8.0 :bottom 8.0
                      :id (when (and id (symbolp id))
                            (intern (format "%s-play" id)))
                      :width 34.0 :height 34.0 :radius 999.0
                      :align 'center :justify 'center
                      :bg pcol
                      :opacity (if show-play 0.96 0.0)
                      :shadow (when show-play '(:blur 10.0 :dy 2.0 :color "#00000044"))
                      :cursor 'hand
                      :hover-style (when show-play
                                     (list :bg (egaf-color-mix pcol "#000000" 0.12)
                                           :opacity 1.0))
                      :active-style (when show-play
                                      (list :bg (egaf-color-mix pcol "#000000" 0.24)))
                      :on-click (lambda (ev)
                                  (egaf-stop-propagation ev)
                                  (if (functionp on-play)
                                      (funcall on-play ev)
                                    (when (functionp on-click)
                                      (funcall on-click ev))))
              (egaf-icon 'play :size 13.5 :color "#ffffff")))))
    (if (eq caption-mode 'overlay)
        ;; Tall editorial poster card with colored caption footer band
        (let ((cbg (or caption-bg (egaf--tok st :surface-2))))
          (egaf-vstack
           :key key :id id :width width :radius rad :overflow 'hidden
           :bg cbg :cursor (when (functionp on-click) 'hand)
           :on-hover on-hov
           :on-click on-click
           (egaf-zstack :width 'fill :height ih :aspect-ratio ar :overflow 'hidden
             (egaf-image (or image "") :width 'fill :height (or ih 'fill)
                         :aspect-ratio ar :radius 0.0 :fit 'cover
                         :fallback-bg cbg :fallback-icon (or fallback-icon 'music))
             (when (or top-left-badge top-right-badge)
               (egaf-box :position 'absolute :left 0.0 :top 0.0 :width 'fill :height 42.0
                         :bg '(:linear 180 "#00000066" "#00000000")))
             body-overlay
             (when top-left-badge
               (egaf-box :position 'absolute :left 8.0 :top 8.0 :padding '(2 6)
                         :radius 5.0 :bg "#00000055"
                 (if (egaf-node-p top-left-badge)
                     top-left-badge
                   (egaf-text top-left-badge :size 11.5 :weight 'bold
                              :color "#ffffff" :ellipsis nil))))
             (when top-right-badge
               (egaf-box :position 'absolute :right 8.0 :top 8.0 :padding '(2 6)
                         :radius 999.0 :bg "#00000055"
                 (if (egaf-node-p top-right-badge)
                     top-right-badge
                   (egaf-text top-right-badge :size 10.5 :font "tabular" :weight 'medium
                              :color "#ffffff" :ellipsis nil))))
             play-btn)
           (egaf-vstack :width 'fill :height ch :padding '(7 9) :gap 2.0
                        :justify 'center :bg cbg :overflow 'hidden
             (egaf-text (or title "") :width 'fill :size 12.0 :weight 'medium
                        :color "#ffffff" :wrap t :max-lines 2 :line-height 1.32)
             (when (and subtitle (not (string-empty-p subtitle)))
               (egaf-text subtitle :width 'fill :size 10.5
                          :color "#ffffffbb" :ellipsis t)))))
      ;; Classic exact-square cover card with 2-line title below
      (egaf-vstack
       :key key :id id :width width :gap 7.0
       :cursor (when (functionp on-click) 'hand)
       :on-hover on-hov
       :on-click on-click
       (egaf-zstack :width 'fill :height ih :aspect-ratio ar :radius rad :overflow 'hidden
                    :bg (egaf--tok st :surface-2)
                    :border (egaf--tok st :border-subtle) :border-width 0.5
         (egaf-image (or image "") :width 'fill :height (or ih 'fill)
                     :aspect-ratio ar :radius rad :fit 'cover
                     :fallback-bg (egaf--tok st :surface-2)
                     :fallback-icon (or fallback-icon 'music))
         body-overlay
         (when top-right-badge
           (egaf-box :position 'absolute :right 6.0 :top 6.0 :padding '(2 7)
                     :radius 999.0 :bg "#00000066"
             (if (egaf-node-p top-right-badge)
                 top-right-badge
               (egaf-text top-right-badge :size 10.5 :font "tabular" :weight 'medium
                          :color "#ffffff" :ellipsis nil))))
         (when top-left-badge
           (egaf-box :position 'absolute :left 6.0 :top 6.0 :padding '(2 6)
                     :radius 5.0 :bg "#00000066"
             (if (egaf-node-p top-left-badge)
                 top-left-badge
               (egaf-text top-left-badge :size 10.5 :weight 'bold
                          :color "#ffffff" :ellipsis nil))))
         play-btn)
       (egaf-vstack :width 'fill :gap 2.0 :overflow 'hidden
         (egaf-text (or title "") :width 'fill :size 12.5 :weight 'medium
                    :color (egaf--tok st :text) :wrap t :max-lines 2 :line-height 1.35)
         (when (and subtitle (not (string-empty-p subtitle)))
           (egaf-text subtitle :width 'fill :size 11.0
                      :color (egaf--tok st :text-muted) :ellipsis t)))))))

(cl-defun egaf-sidebar-nav (&key brand groups bind value on-change
                                 (width 204.0) (compact-below 760.0)
                                 hide-below
                                 bg border-color active-bg active-color
                                 footer (scroll-id 'egaf-sidebar-scroll)
                                 key id style)
  "Create a responsive left navigation rail supporting `:bind', icons, and thumbs.
Collapses to a 60px icon rail below COMPACT-BELOW and hides completely below
HIDE-BELOW (returning nil so a mobile `egaf-bottom-nav' can take over).
GROUPS is a list of plists:
  `(:title STR :right NODE :items ((ID LABEL &key ICON THUMB BADGE DOT) ...))'."
  (let* ((vw (car (egaf-use-viewport))))
    (unless (and (numberp hide-below) (< vw (float hide-below)))
      (let* ((st (egaf--st style))
             (compact (and (numberp compact-below) (< vw (float compact-below))))
             (eff-w (if compact 60.0 (float width)))
             (eff-bind (egaf--resolve-bind bind))
             (cur-val (egaf--bind-read eff-bind value))
             (rail-bg (or bg (egaf--tok st :surface)))
             (rail-bd (or border-color (egaf--tok st :border-subtle)))
             (act-bg (or active-bg (egaf--tok st :accent)))
             (act-fg (or active-color "#ffffff"))
             (hov-bg (egaf-color-alpha (egaf--tok st :text) 0.055)))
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
                                (egaf--bind-write eff-bind on-change target)))))))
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
                          :color (egaf--tok st :text-muted) :ellipsis t)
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
                           (egaf--bind-write eff-bind on-change target))
               (cond
                (thumb
                 (egaf-image thumb :width 30.0 :height 30.0 :radius 6.0
                             :fallback-bg (egaf--tok st :surface-2)
                             :fallback-icon 'music))
                (ico
                 (egaf-icon ico :size 16.0
                            :color (if is-act act-fg (egaf--tok st :text-secondary)))))
               (unless compact
                 (egaf-text lbl :flex 1.0 :size 13.0
                            :weight (if is-act 'medium 'normal)
                            :color (if is-act act-fg (egaf--tok st :text))
                            :ellipsis t))
               (when (and (not compact) badge)
                 (egaf-text (format "%s" badge) :size 10.5 :font "tabular"
                            :color (if is-act act-fg (egaf--tok st :text-muted))
                            :ellipsis nil))
               (when (and (not compact) dot)
                 (egaf-shape 'circle :width 6.0 :height 6.0 :r 3.0
                             :fill (if (stringp dot) dot (egaf--tok st :danger)))))))))))
      (when (and footer (not compact))
        (egaf-box :width 'fill :padding '(8 12) :border-top (list 1.0 rail-bd)
          footer)))))))

(cl-defun egaf-bottom-nav (items &key bind value on-change
                                 (height 50.0) bg border-color active-color
                                 key id style)
  "Create a mobile bottom tab navigation bar for narrow viewports.
ITEMS is a list of `(ID LABEL &key ICON BADGE ON-CLICK)'."
  (let* ((st (egaf--st style))
         (eff-bind (egaf--resolve-bind bind))
         (cur-val (egaf--bind-read eff-bind value))
         (bar-bg (or bg (egaf--tok st :surface)))
         (bar-bd (or border-color (egaf--tok st :border-subtle)))
         (act-col (or active-color (egaf--tok st :accent)))
         (idle-col (egaf--tok st :text-muted))
         (hov-bg (egaf-color-alpha (egaf--tok st :text) 0.05)))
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
                               (egaf--bind-write eff-bind on-change target)))
                 (when ico
                   (egaf-icon ico :size 16.0
                              :color (if is-act act-col idle-col)))
                 (egaf-text lbl :size 10.0
                            :weight (if is-act 'bold 'normal)
                            :color (if is-act act-col idle-col)
                            :ellipsis nil)))))))

(egaf-defcomponent egaf--drawer-panel (&key open side dw dh bd title subtitle
                                            header-right on-close body footer
                                            z key id style)
  "Animated slide-in & 0.14s slide-out panel shell for `egaf-drawer'."
  (let* ((app (egaf-use-app))
         (st (egaf--st style))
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
        (let* ((c-side (nth 0 snap)) (c-dw (nth 1 snap)) (c-dh (nth 2 snap))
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
           :backdrop (when open-p (egaf-color-alpha "#000000" (* 0.22 (max 0.0 p))))
           :pointer-events (unless open-p 'none)
           :focus-trap open-p
           :on-dismiss (when open-p
                         (lambda (_ev) (when (functionp on-close) (funcall on-close))))
           (egaf-vstack
            :key (format "%s-panel" (or id 'drawer))
            :id (when (and id (symbolp id)) (intern (format "%s-panel" id)))
            :width c-dw :height c-dh
            :bg (egaf--tok st :surface-elevated)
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
                           :border-bottom (list 1.0 (egaf--tok st :border-subtle))
                (egaf-hstack :gap 8.0 :align 'center :flex 1.0 :overflow 'hidden
                  (when c-title
                    (egaf-text c-title :size 15.0 :weight 'bold
                               :color (egaf--tok st :text) :ellipsis t))
                  (when c-sub
                    (egaf-text c-sub :size 11.5 :font "tabular"
                               :color (egaf--tok st :text-muted) :ellipsis nil)))
                (egaf-hstack :gap 8.0 :align 'center :flex-shrink 0.0
                  c-hr
                  (when on-close
                    (egaf-icon-button 'close :size 26.0 :variant 'ghost :focusable nil :style st
                                      :id (when (and id (symbolp id))
                                            (intern (format "%s-close" id)))
                                      :on-click (lambda (_e) (funcall on-close)))))))
            (egaf-vstack :width 'fill :flex 1.0 :overflow 'hidden
              c-body)
            (when c-footer
              (egaf-box :width 'fill :padding '(10 16)
                        :border-top (list 1.0 (egaf--tok st :border-subtle))
                c-footer)))))))))

(cl-defun egaf-drawer (open &key (side 'right) (width 380.0) (height 380.0)
                            title subtitle header-right on-close
                            body footer (z 210) key id style)
  "Render a flush slide-over drawer overlay when OPEN is non-nil.
SIDE is `'right', `'left', or `'bottom'.  Animates both mount and 0.14s
unmount exit transition when `egaf-motion-enabled' is non-nil."
  (when (or open egaf-motion-enabled)
    (let* ((st (egaf--st style))
           (vp (egaf-use-viewport))
           (vw (car vp))
           (vh (cdr vp))
           (horiz (memq side '(right left)))
           (dw (if horiz (min (float width) (max 240.0 (- vw 24.0))) vw))
           (dh (if horiz vh (min (float height) (max 200.0 (- vh 48.0)))))
           (bd (list 1.0 (egaf--tok st :border))))
      (egaf--drawer-panel
       :key (format "%s-sh" (or key id 'drawer))
       :open (not (null open))
       :side side :dw dw :dh dh :bd bd :z z
       :title title :subtitle subtitle :header-right header-right
       :on-close on-close :body body :footer footer :id id :style st))))

(defvar egaf--skeleton-clock-ref nil
  "Single shared `egaf-ref' driving all mounted `egaf-skeleton :animate t' pulses.")

(defvar egaf--skeleton-clock-refs 0
  "Number of currently mounted animated `egaf-skeleton' instances.")

(defvar egaf--skeleton-clock-timer nil
  "Single shared non-starving one-shot rescheduled timer for skeleton shimmer.")

(defun egaf--skeleton-clock-step ()
  "Advance the shared skeleton shimmer phase once and reschedule if mounted."
  (setq egaf--skeleton-clock-timer nil)
  (when (and (> egaf--skeleton-clock-refs 0) egaf-motion-enabled egaf--skeleton-clock-ref)
    (let ((next (+ (float (or (egaf-sig-peek egaf--skeleton-clock-ref) 0.0)) 0.16)))
      (egaf-set-value egaf--skeleton-clock-ref next))
    (when (> egaf--skeleton-clock-refs 0)
      (setq egaf--skeleton-clock-timer
            (run-at-time 0.16 nil #'egaf--skeleton-clock-step)))))

(defun egaf--skeleton-clock-acquire ()
  "Increment animated skeleton refcount and ensure shared shimmer clock runs."
  (unless egaf--skeleton-clock-ref
    (setq egaf--skeleton-clock-ref (egaf-ref 0.0)))
  (cl-incf egaf--skeleton-clock-refs)
  (when (and (= egaf--skeleton-clock-refs 1)
             egaf-motion-enabled
             (not (timerp egaf--skeleton-clock-timer)))
    (setq egaf--skeleton-clock-timer
          (run-at-time 0.16 nil #'egaf--skeleton-clock-step)))
  egaf--skeleton-clock-ref)

(defun egaf--skeleton-clock-release ()
  "Decrement animated skeleton refcount and stop shared clock when unused."
  (setq egaf--skeleton-clock-refs (max 0 (1- egaf--skeleton-clock-refs)))
  (when (and (<= egaf--skeleton-clock-refs 0)
             (timerp egaf--skeleton-clock-timer))
    (ignore-errors (cancel-timer egaf--skeleton-clock-timer))
    (setq egaf--skeleton-clock-timer nil)))

(egaf-defcomponent egaf--skeleton-shimmer (&key width height radius circle
                                                lines gap id style)
  "Component-isolated breathing shimmer pulse sharing one global clock."
  (let* ((st (egaf--st style))
         (clock-ref (or egaf--skeleton-clock-ref
                        (setq egaf--skeleton-clock-ref (egaf-ref 0.0))))
         (phase (float (or (egaf-value clock-ref) 0.0)))
         (op (+ 0.48 (* 0.52 (* 0.5 (+ 1.0 (sin (* phase 3.2)))))))
         (dark-p (egaf--tok st :dark))
         (bg1 (if dark-p (egaf-color-alpha "#ffffff" 0.09) (egaf-color-alpha "#000000" 0.085)))
         (bg2 (if dark-p (egaf-color-alpha "#ffffff" 0.04) (egaf-color-alpha "#000000" 0.035)))
         (fill (list :linear 90.0 bg1 bg2))
         (h (float height))
         (n (max 1 (round (or lines 1)))))
    (egaf-use-effect
     :shimmer (list egaf-motion-enabled)
     (lambda ()
       (if (not egaf-motion-enabled)
           nil
         (egaf--skeleton-clock-acquire)
         #'egaf--skeleton-clock-release)))
    (if (> n 1)
        (egaf-vstack :id id :width width :gap (float gap) :opacity op :dom-ignore t
          (cl-loop for i from 0 below n collect
                   (egaf-box :key (format "sk-%d" i)
                             :width (if (= i (1- n)) '(:pct 68) 'fill)
                             :height h :radius (float radius) :bg fill)))
      (egaf-box :id id :dom-ignore t
                :width (if circle h width) :height h
                :radius (if circle 999.0 (float radius))
                :flex-shrink (when (or circle (numberp width)) 0.0)
                :bg fill :opacity op))))

(cl-defun egaf-skeleton (&key (width 'fill) (height 14.0) (radius 6.0)
                              circle (lines 1) (gap 8.0) animate key id style)
  "Render a theme-aware skeleton placeholder bar, circle, or multi-line stack.
When ANIMATE is non-nil and `egaf-motion-enabled' is non-nil, pulses smoothly
via one shared non-starving clock that auto-stops when all skeletons unmount."
  (if (and animate egaf-motion-enabled)
      (egaf--skeleton-shimmer
       :key (or key id) :id id
       :width width :height height :radius radius
       :circle circle :lines lines :gap gap :style style)
    (let* ((st (egaf--st style))
           (dark-p (egaf--tok st :dark))
           (bg1 (if dark-p (egaf-color-alpha "#ffffff" 0.08) (egaf-color-alpha "#000000" 0.075)))
           (bg2 (if dark-p (egaf-color-alpha "#ffffff" 0.04) (egaf-color-alpha "#000000" 0.035)))
           (fill (list :linear 90.0 bg1 bg2))
           (h (float height))
           (n (max 1 (round (or lines 1)))))
      (if (> n 1)
          (egaf-vstack :key key :id id :width width :gap (float gap) :dom-ignore t
            (cl-loop for i from 0 below n collect
                     (egaf-box :key (format "sk-%d" i)
                               :width (if (= i (1- n)) '(:pct 68) 'fill)
                               :height h :radius (float radius) :bg fill)))
        (egaf-box :key key :id id :dom-ignore t
                  :width (if circle h width) :height h
                  :radius (if circle 999.0 (float radius))
                  :flex-shrink (when (or circle (numberp width)) 0.0)
                  :bg fill)))))

(cl-defun egaf-popover (open &key anchor (placement 'bottom-start) (offset 6.0)
                             (width 320.0) (z 155) (flip t) (dismiss-on-outside t)
                             on-dismiss body key id style)
  "Render an anchored elevated popover card via `egaf-portal' when OPEN is true.
Set `:dismiss-on-outside nil' for search autocomplete dropdowns so typing and
clicking outside pass cleanly without a blocking backdrop."
  (when open
    (let* ((st (egaf--st style))
           (vw (car (egaf-use-viewport)))
           (eff-w (min (float width) (max 220.0 (- vw 20.0))))
           (rad (float (or (egaf--tok st :radius-card) 12.0)))
           (bw (float (or (egaf--tok st :border-width) 1.0))))
      (egaf-portal
       :key (or key id 'egaf-popover)
       :anchor anchor :placement placement :offset (float offset) :flip flip :z z
       :pointer-events (unless dismiss-on-outside 'box-none)
       :on-dismiss (when (and dismiss-on-outside (functionp on-dismiss))
                     (lambda (_ev) (funcall on-dismiss)))
       (egaf-vstack
        :key (format "%s-card" (or key id 'pop)) :id id
        :width eff-w :padding 10.0 :gap 8.0
        :bg (egaf--tok st :surface-elevated)
        :border (egaf--tok st :border-strong) :border-width bw :radius rad
        :shadow (or (egaf--tok st :shadow-popover) 'md)
        :on-click #'ignore
        body)))))

(egaf-defcomponent egaf-reorder-list (&key items (item-height 48.0) (gap 2.0)
                                           render-item on-reorder
                                           dom-collection dom-title dom-id
                                           dom-format-item dom-editable
                                           dom-selected-id dom-scroll-id
                                           on-activate on-dom-commit
                                           key id style)
  "Mouse-draggable reorderable vertical list with live drop indicator.
Calls `(ON-REORDER FROM-IDX TO-IDX)' when a dragged item settles on a new slot."
  (let* ((app (egaf-use-app))
         (st (egaf--st style))
         (col-id (or dom-collection id key 'reorder-list))
         (drag-sig (egaf-use-signal :drag nil))
         (drag (egaf-sig-get drag-sig))
         (from-idx (and (consp drag) (nth 0 drag)))
         (to-idx (and (consp drag) (nth 1 drag)))
         (row-h (float (max 16.0 item-height)))
         (step-h (+ row-h (float gap)))
         (accent (egaf--tok st :accent))
         (get-id (lambda (it idx)
                   (cond ((functionp dom-id) (funcall dom-id it))
                         ((and dom-id (keywordp dom-id)) (or (plist-get it dom-id) idx))
                         ((and (listp it) (plist-get it :id)) (plist-get it :id))
                         (t idx))))
         (vis-items
          (if (and app (fboundp 'egaf-dom-draft-items))
              (egaf-dom-draft-items app col-id items)
            items))
         (n (length vis-items)))
    (egaf-vstack
     :key (or key id 'egaf-reorder-list) :id id
     :width 'fill :gap (float gap)
     :dom (list :role 'collection
                :collection col-id
                :title (or dom-title
                           (and dom-collection (symbol-name dom-collection))
                           "Reorder List")
                :items items
                :get-id get-id
                :format-item dom-format-item
                :selected-id dom-selected-id
                :scroll-id dom-scroll-id
                :item-height step-h
                :editable dom-editable
                :on-activate on-activate
                :on-commit on-dom-commit)
     (cl-loop for item in vis-items for idx from 0 collect
              (let* ((i idx)
                     (rid (funcall get-id item i))
                     (is-src (and from-idx (= i from-idx)))
                     (drop-above (and from-idx to-idx (/= from-idx to-idx)
                                      (= i to-idx) (< to-idx from-idx)))
                     (drop-below (and from-idx to-idx (/= from-idx to-idx)
                                      (= i to-idx) (> to-idx from-idx))))
                (egaf-box
                 :key (format "ro-%d" i)
                 :id (when (symbolp id) (intern (format "%s-row-%d" id i)))
                 :dom-item (list :collection col-id
                                 :item-id rid
                                 :index i
                                 :object item
                                 :on-activate on-activate)
                 :width 'fill :height row-h
                 :opacity (if is-src 0.52 1.0)
                 :border-top (when drop-above (list 2.0 accent))
                 :border-bottom (when drop-below (list 2.0 accent))
                 :cursor (if is-src 'grabbing 'hand)
                 :on-drag
                 (lambda (ev)
                   (pcase (plist-get ev :phase)
                     ('start
                      (egaf-sig-set drag-sig (list i i)))
                     ('move
                      (let* ((dy (float (or (plist-get ev :dy) 0.0)))
                             (tgt (max 0 (min (1- n) (+ i (round (/ dy step-h))))))
                             (cur (egaf-sig-peek drag-sig)))
                        (unless (and (consp cur) (= (nth 0 cur) i) (= (nth 1 cur) tgt))
                          (egaf-sig-set drag-sig (list i tgt)))))
                     ('end
                      (let* ((dy (float (or (plist-get ev :dy) 0.0)))
                             (tgt (max 0 (min (1- n) (+ i (round (/ dy step-h)))))))
                        (egaf-sig-set drag-sig nil)
                        (when (and (/= tgt i) (functionp on-reorder))
                          (funcall on-reorder i tgt))))))
                 (when (functionp render-item)
                   (funcall render-item item i is-src))))))))

(provide 'egaf-widgets)
;;; egaf-widgets.el ends here
