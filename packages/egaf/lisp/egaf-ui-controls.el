;;; egaf-ui-controls.el --- Atomic & media UI controls for EGAF (`egaf-ui-*') -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Style-aware atomic, form, media, and disclosure UI components for EGAF
;; under the unified `egaf-ui-*' namespace:
;; - Badges, keycaps, buttons, icon buttons, segmented controls, tabs, cards,
;;   and section headers.
;; - In-canvas editable search bar (with `:submit-label' & `:debounce'), text
;;   input, and multiline textarea.
;; - Toggle, checkbox, linear progress bar, circular `egaf-ui-progress-ring',
;;   slider, and interactive peak histogram `egaf-ui-waveform'.
;; - Avatar, aspect-exact `egaf-ui-media-card', empty state, breathing
;;   `egaf-ui-skeleton', responsive N-row `egaf-ui-fold-strip', and settings
;;   cards/rows.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf-signal)
(require 'egaf-style)
(require 'egaf-node)
(require 'egaf-component)
(require 'egaf-runtime)
(require 'egaf-headless)

(defun egaf-ui--st (&optional explicit)
  "Return EXPLICIT style plist if given, else active Context style."
  (or explicit (egaf-use-style)))

(defun egaf-ui--tok (st key &optional fallback)
  "Shorthand lookup for token KEY in style plist ST."
  (let ((v (plist-get st key)))
    (if (or v (plist-member st key)) v fallback)))

(defun egaf-ui--num-font (st)
  "Return tabular-aware CJK+Latin numeric font stack from style ST."
  (or (egaf-ui--tok st :font-num) "tabular"))

(defun egaf-ui--dense (st px)
  "Scale spacing PX by active aesthetic `:density' in ST."
  (* (float px) (float (or (egaf-ui--tok st :density) 1.0))))

(defun egaf-ui--resolve-bind (bind)
  "Resolve BIND (`egaf-ref', `egaf-computed', or app state keyword) to a signal."
  (cond
   ((null bind) nil)
   ((egaf-signal-p bind) bind)
   ((keywordp bind)
    (when-let* ((app (or (egaf-use-app) (egaf-buffer-app))))
      (egaf-bind app bind)))
   (t nil)))

(defun egaf-ui--bind-read (bind fallback)
  "Read current value from reactive ref or state key BIND, else FALLBACK."
  (let ((sig (egaf-ui--resolve-bind bind)))
    (if sig
        (let ((v (egaf-sig-get sig)))
          (if (eq v 'egaf--missing) fallback v))
      fallback)))

(defun egaf-ui--bind-write (bind on-change val)
  "Write VAL into reactive ref or state key BIND and invoke ON-CHANGE."
  (let ((sig (egaf-ui--resolve-bind bind)))
    (when (and sig (egaf-ref-p sig))
      (egaf-sig-set sig val)))
  (when (functionp on-change)
    (funcall on-change val)))

(defun egaf-ui--option-parts (it)
  "Normalize option IT (`(V . L)', `(V L &optional D)', or atom) to `(V L D)'."
  (cond
   ((not (consp it)) (list it (format "%s" it) nil))
   ((consp (cdr it)) (list (car it) (cadr it) (nth 2 it)))
   (t (list (car it) (cdr it) nil))))

;;;; Badges & Keycaps

(cl-defun egaf-ui-badge (text &key (variant 'neutral) icon dot key id (size 'sm) style)
  "Create a style-aware pill badge displaying TEXT."
  (let* ((st (egaf-ui--st style))
         (override (egaf-style-override st :render-badge)))
    (if (functionp override)
        (funcall override st text :variant variant :icon icon :dot dot
                 :key key :id id :size size)
      (let* ((bg (pcase variant
                   ('accent  (egaf-ui--tok st :accent-soft))
                   ('success (egaf-ui--tok st :success-soft))
                   ('warning (egaf-ui--tok st :warning-soft))
                   ('danger  (egaf-ui--tok st :danger-soft))
                   (_        (egaf-ui--tok st :surface-2))))
             (fg (pcase variant
                   ('accent  (egaf-ui--tok st :accent))
                   ('success (egaf-ui--tok st :success))
                   ('warning (egaf-ui--tok st :warning))
                   ('danger  (egaf-ui--tok st :danger))
                   (_        (egaf-ui--tok st :text-secondary))))
             (bd (pcase variant
                   ('accent  (egaf-ui--tok st :accent-border))
                   (_        (egaf-ui--tok st :border))))
             (bw (float (or (egaf-ui--tok st :border-width) 1.0)))
             (rad (float (or (egaf-ui--tok st :radius-badge) 999.0)))
             (pad (if (eq size 'xs) '(2 6) '(3 8)))
             (fsz (if (eq size 'xs) 10.0 11.0)))
        (egaf-hstack :key key :id id :no-stretch t :padding pad :gap 5.0
                     :align 'center :overflow 'hidden
                     :bg bg :border bd :border-width bw :radius rad
          (when dot
            (egaf-shape 'circle :width 6.0 :height 6.0 :r 3.0 :fill fg))
          (when icon
            (egaf-icon icon :size 11.0 :color fg))
          (egaf-text text :size fsz :color fg :weight 'medium :ellipsis t))))))

(cl-defun egaf-ui-keycap (label &key key id (size 20.0) style)
  "Create a keyboard shortcut keycap badge displaying LABEL."
  (let* ((st (egaf-ui--st style))
         (rad (min 5.0 (float (or (egaf-ui--tok st :radius-control) 5.0))))
         (bw (float (or (egaf-ui--tok st :border-width) 1.0))))
    (egaf-box :key key :id id :min-width size :height size
              :padding '(0 5) :align 'center :justify 'center
              :bg (egaf-ui--tok st :surface-2)
              :border (egaf-ui--tok st :border-strong)
              :border-width bw :radius rad
      (egaf-text label :size 10.5
                 :font (egaf-ui--tok st :font-mono)
                 :color (egaf-ui--tok st :text-muted)
                 :align 'center :valign 'middle :ellipsis nil))))

;;;; Buttons & Icon Buttons

(cl-defun egaf-ui-button (label &key (variant 'secondary) (size 'md)
                                icon icon-right dot dot-color badge keycap
                                disabled active tooltip radius
                                width key id data on-click (focusable t) style)
  "Create a style-aware interactive button with instant press feedback.
VARIANT is `cta', `primary', `secondary', `ghost', `danger', or `accent-soft'.
SIZE is `xs', `sm', `md', or `lg'."
  (let* ((st (egaf-ui--st style))
         (is-disabled (or disabled (egaf-use-context :disabled nil)))
         (override (egaf-style-override st :render-button)))
    (if (functionp override)
        (funcall override st label :variant variant :size size
                 :icon icon :icon-right icon-right :badge badge :keycap keycap
                 :disabled is-disabled :active active :width width
                 :key key :id id :data data :on-click on-click
                 :focusable focusable)
      (let* ((h (egaf-ui--dense st (pcase size ('xs 26.0) ('sm 30.0) ('lg 40.0) (_ 34.0))))
             (pad-x (egaf-ui--dense st (pcase size ('xs 8.0) ('sm 10.0) ('lg 16.0) (_ 13.0))))
             (fsz (pcase size ('xs 11.0) ('sm 11.5) ('lg 13.5) (_ 12.5)))
             (rad (float (or radius (egaf-ui--tok st :radius-control) 7.0)))
             (bw-base (float (or (egaf-ui--tok st :border-width) 1.0)))
             (sh (and (not is-disabled) (not (eq variant 'ghost))
                      (egaf-ui--tok st :shadow-button)))
             (dark-p (egaf-ui--tok st :dark))
             (pri-bg (let ((raw (or (egaf-ui--tok st :cta-bg)
                                    (egaf-ui--tok st :accent)
                                    "#2563eb")))
                       (if (eq variant 'primary)
                           (egaf-host-theme--solid-button-bg
                            (or (egaf-ui--tok st :accent) raw) dark-p)
                         raw)))
             (bg (pcase variant
                   ('cta         pri-bg)
                   ('primary     pri-bg)
                   ('accent-soft (egaf-ui--tok st :accent-soft))
                   ('danger      (egaf-ui--tok st :danger-soft))
                   ('ghost       (if active (egaf-ui--tok st :surface-2) nil))
                   (_            (if active (egaf-ui--tok st :surface-active)
                                   (egaf-ui--tok st :surface-2)))))
             (hbg (pcase variant
                    ('cta         (egaf-ui--tok st :cta-hover))
                    ('primary     (egaf-color-mix pri-bg "#ffffff" 0.12))
                    ('accent-soft (egaf-color-alpha (egaf-ui--tok st :accent)
                                                    (if dark-p 0.22 0.16)))
                    ('danger      (egaf-color-mix (egaf-ui--tok st :danger-soft)
                                                  (egaf-ui--tok st :danger) 0.18))
                    ('ghost       (egaf-ui--tok st :surface-hover))
                    (_            (egaf-ui--tok st :surface-hover))))
             (abg (pcase variant
                    ('cta         (or (egaf-ui--tok st :cta-active)
                                      (egaf-color-mix pri-bg "#000000" 0.18)))
                    ('primary     (egaf-color-mix pri-bg "#000000" 0.18))
                    ('accent-soft (egaf-color-alpha (egaf-ui--tok st :accent)
                                                    (if dark-p 0.28 0.22)))
                    ('danger      (egaf-color-mix (egaf-ui--tok st :danger-soft)
                                                  (egaf-ui--tok st :danger) 0.30))
                    (_            (egaf-ui--tok st :surface-active))))
             (bd (pcase variant
                   ('cta         (when (> bw-base 1.2) (egaf-ui--tok st :border)))
                   ('primary     (when (> bw-base 1.2) (egaf-ui--tok st :border)))
                   ('accent-soft (egaf-ui--tok st :accent-border))
                   ('danger      (egaf-color-alpha (egaf-ui--tok st :danger) 0.50))
                   ('ghost       nil)
                   (_            (if active (egaf-ui--tok st :border-strong)
                                   (egaf-ui--tok st :border)))))
             (hbd (pcase variant
                    ((or 'cta 'primary 'ghost) bd)
                    ('accent-soft (egaf-ui--tok st :accent))
                    ('danger      (egaf-ui--tok st :danger))
                    (_            (egaf-ui--tok st :border-strong))))
             (fg (pcase variant
                   ('cta         (egaf-ui--tok st :cta-text))
                   ('primary     "#ffffff")
                   ('accent-soft (egaf-ui--tok st :accent))
                   ('danger      (egaf-ui--tok st :danger))
                   ('ghost       (if active (egaf-ui--tok st :text)
                                   (egaf-ui--tok st :text-secondary)))
                   (_            (egaf-ui--tok st :text))))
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
                      :font (egaf-ui--num-font st)
                      :color (if (memq variant '(cta primary)) fg
                               (egaf-ui--tok st :text-muted))
                      :ellipsis nil))
         (when keycap
           (egaf-ui-keycap keycap :size 18.0 :style st))
         (when icon-right
           (egaf-icon icon-right :size (if (memq size '(xs sm)) 12.5 14.0) :color fg)))))))

(cl-defun egaf-ui-icon-button (icon &key (size 30.0) (variant 'secondary)
                                    active active-color active-border
                                    color hover-bg active-bg radius
                                    tooltip key id data on-click
                                    (focusable t) style)
  "Create a compact square or circular icon button displaying ICON."
  (let* ((st (egaf-ui--st style))
         (rad (float (or radius (egaf-ui--tok st :radius-control) 7.0)))
         (bw (float (or (egaf-ui--tok st :border-width) 1.0)))
         (ghost-p (eq variant 'ghost))
         (bg (if ghost-p nil (egaf-ui--tok st :surface-2)))
         (bd (cond
              ((and active active-border) (or active-color (egaf-ui--tok st :accent-border)))
              ((and active (not ghost-p)) (or active-color (egaf-ui--tok st :accent-border)))
              (ghost-p nil)
              (t (egaf-ui--tok st :border))))
         (fg (if active
                 (or active-color (egaf-ui--tok st :accent))
               (or color (egaf-ui--tok st :text-secondary))))
         (hbg (or hover-bg (egaf-ui--tok st :surface-hover)))
         (abg (or active-bg (egaf-ui--tok st :surface-active))))
    (egaf-box :key key :id id :width size :height size :flex-shrink 0.0
              :align 'center :justify 'center
              :bg bg :border bd :border-width (if bd bw 0.0) :radius rad
              :tooltip tooltip
              :cursor 'hand :focusable focusable :data data
              :hover-style (append
                            (list :bg hbg)
                            (when bd
                              (list :border (or (and active active-color)
                                                (egaf-ui--tok st :border-strong)))))
              :active-style (list :bg abg)
              :on-click on-click
      (egaf-icon icon :size (* size 0.46) :color fg))))

(cl-defun egaf-ui-drag-handle (&key (size 13.0) color disabled tooltip key id style)
  "Render a crisp 6-dot vertical drag grip handle signifying drag-to-reorder."
  (let* ((st (egaf-ui--st style))
         (fg (or color (egaf-ui--tok st :text-muted))))
    (egaf-box :key key :id id
              :width (+ size 5.0) :height (+ size 5.0) :flex-shrink 0.0
              :align 'center :justify 'center
              :opacity (if disabled 0.25 0.78)
              :cursor (if disabled 'default 'hand)
              :tooltip tooltip
              :hover-style (unless disabled '(:opacity 1.0))
      (egaf-icon 'grip-vertical :size size :color fg))))

;;;; Segmented Control & Tabs

(defun egaf-ui-segmented (items &rest args)
  "Create a zero-layout-shift segmented tab control supporting `:bind'.
Accepts `(egaf-ui-segmented ITEMS [VALUE] &key BIND ON-CHANGE ITEM-WIDTH
HEIGHT FONT-SIZE RADIUS KEY ID STYLE)'."
  (let ((value (when (and args (not (keywordp (car args))))
                 (pop args))))
    (cl-destructuring-bind (&key bind on-change item-width
                                 (height 28.0) font-size radius key id style)
        args
      (let* ((st (egaf-ui--st style))
             (vw (car (egaf-use-viewport)))
             (h (float (or height 28.0)))
             (nitems (max 1 (length items)))
             (compact-h (<= h 23.5))
             (mid-h (<= h 26.5))
             (fsz (float (or font-size
                             (cond (compact-h 10.5)
                                   (mid-h 11.0)
                                   (t 12.0)))))
             (cfsz (max 9.5 (- fsz 1.0)))
             (trk-pad (if compact-h 1.5 2.0))
             (eff-iw (when (numberp item-width)
                       (let* ((min-iw (if compact-h 36.0 46.0))
                              (need (+ (* nitems (+ (float item-width) 2.0)) 32.0)))
                         (if (< vw need)
                             (max min-iw (/ (- vw 34.0 (* 2.0 nitems)) (float nitems)))
                           (float item-width)))))
             (eff-pad (cond (compact-h '(0 6))
                            ((or (and eff-iw (< eff-iw 62.0))
                                 (and (>= nitems 4) (< vw 480.0)))
                             '(0 7))
                            (t '(0 12))))
             (eff-bind (egaf-ui--resolve-bind bind))
             (cur-val (egaf-ui--bind-read eff-bind value))
             (dark-p (egaf-ui--tok st :dark))
             (max-rad (cond (compact-h 4.5) (mid-h 5.5) (t 7.0)))
             (rad (min max-rad
                       (float (or radius
                                  (egaf-ui--tok st :radius-control)
                                  max-rad))))
             (in-rad (max 2.0 (- rad trk-pad)))
             (bw (float (or (egaf-ui--tok st :border-width) 1.0)))
             (track-bg (if dark-p
                           (egaf-color-alpha "#000000" 0.22)
                         (egaf-color-alpha "#000000" 0.055)))
             (pill-bg (if dark-p
                          (egaf-ui--tok st :surface-2)
                        "#ffffff"))
             (pill-bd (if dark-p
                          (egaf-ui--tok st :border)
                        (egaf-color-alpha "#000000" 0.07)))
             (pill-sh (if (and (<= bw 1.2) (not dark-p))
                          '(:x 0.0 :y 0.5 :blur 1.5 :color "#00000014")
                        nil)))
        (egaf-hstack
         :key key :id id :no-stretch t :flex-shrink 0.0
         :height h :padding trk-pad :gap (if compact-h 1.5 2.0)
         :align 'center
         :bg track-bg
         :border (if dark-p
                     (list 1.0 (egaf-ui--tok st :border-subtle))
                   (when (> bw 1.2) (egaf-ui--tok st :border)))
         :border-width (if dark-p 1.0 (if (> bw 1.2) bw 0.0))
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
                                       (egaf-ui--bind-write eff-bind on-change target))))))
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
                     :min-width eff-iw
                     :height (- h (* 2.0 trk-pad))
                     :padding eff-pad
                     :gap 4.5
                     :align 'center
                     :justify (if cnt 'between 'center)
                     :radius in-rad
                     :bg (if is-active pill-bg nil)
                     :border (if is-active (list 1.0 pill-bd) nil)
                     :shadow (if is-active pill-sh nil)
                     :tooltip tip
                     :cursor 'hand
                     :focusable t
                     :hover-style (unless is-active
                                    (list :bg (egaf-color-alpha (egaf-ui--tok st :text) 0.05)))
                     :active-style (list :bg pill-bg)
                     :on-click (lambda (_ev)
                                 (egaf-ui--bind-write eff-bind on-change target))
                     (egaf-text lbl :size fsz :align 'center
                                :color (if is-active
                                           (egaf-ui--tok st :text)
                                         (egaf-ui--tok st :text-muted))
                                :weight (if is-active 'bold 'medium)
                                :ellipsis nil)
                     (when cnt
                       (egaf-text (format "%s" cnt) :size cfsz
                                  :font (egaf-ui--num-font st)
                                  :color (if is-active
                                             (egaf-ui--tok st :text-secondary)
                                           (egaf-ui--tok st :text-subtle))
                                  :ellipsis nil))))))))))

(defun egaf-ui-tabs (items &rest args)
  "Create an underline or pill horizontal tab bar supporting `:bind'.
ITEMS is a list of `(ID LABEL &optional COUNT)'.
ARGS accepts `[VALUE] &key BIND ON-CHANGE VARIANT HEIGHT ACCENT KEY ID STYLE'."
  (let ((pos-val (when (and args (not (keywordp (car args))))
                   (pop args))))
    (cl-destructuring-bind (&key (value pos-val) bind on-change (variant 'underline)
                                 (height 36.0) accent key id style)
        args
      (let* ((st (egaf-ui--st style))
             (vw (car (egaf-use-viewport)))
             (compact-tabs (< vw 480.0))
             (eff-bind (egaf-ui--resolve-bind bind))
             (cur-val (egaf-ui--bind-read eff-bind value))
             (ac (or accent (egaf-ui--tok st :accent)))
             (num-fnt (egaf-ui--num-font st))
             (pill-p (eq variant 'pill)))
        (egaf-hstack
         :key (or key id 'egaf-ui-tabs) :id id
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
                                       (egaf-ui--bind-write eff-bind on-change target))))))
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
                                        (list :bg (egaf-color-alpha (egaf-ui--tok st :text) 0.05)))
                         :on-click (lambda (_ev)
                                     (egaf-ui--bind-write eff-bind on-change target))
                         (egaf-text lbl :size 12.5
                                    :weight (if is-active 'bold 'normal)
                                    :color (if is-active ac (egaf-ui--tok st :text-secondary))
                                    :ellipsis nil)
                         (when cnt
                           (egaf-text (format "%s" cnt) :size 10.5 :font num-fnt
                                      :color (if is-active ac (egaf-ui--tok st :text-muted))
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
                                   (egaf-ui--bind-write eff-bind on-change target))
                       (egaf-hstack :gap 4.0 :align 'center
                         (egaf-text lbl :size (if is-active 15.0 14.0)
                                    :weight (if is-active 'bold 'normal)
                                    :color (if is-active (egaf-ui--tok st :text)
                                             (egaf-ui--tok st :text-secondary))
                                    :ellipsis nil)
                         (when cnt
                           (egaf-text (format "%s" cnt) :size 10.5 :font num-fnt
                                      :color (egaf-ui--tok st :text-muted) :ellipsis nil)))
                       (egaf-box :width 20.0 :height 3.0 :radius 999.0
                                 :bg (if is-active ac nil)))))))))))

;;;; Cards & Section Headers

(defun egaf-ui-card (&rest args)
  "Create an aesthetic-aware surface card from leading props and children."
  (let* ((split (egaf--split-props-and-children args))
         (props (car split))
         (children (cdr split))
         (st (egaf-ui--st (plist-get props :style)))
         (override (egaf-style-override st :render-card)))
    (if (functionp override)
        (funcall override st props children)
      (let* ((selected (plist-get props :selected))
             (pad (if (plist-member props :padding) (plist-get props :padding)
                    (egaf-ui--dense st 14.0)))
             (rad (if (plist-member props :radius) (plist-get props :radius)
                    (float (or (egaf-ui--tok st :radius-card) 10.0))))
             (bg (or (plist-get props :bg)
                     (if selected (egaf-ui--tok st :surface-2)
                       (egaf-ui--tok st :surface))))
             (bd (or (plist-get props :border)
                     (if selected (egaf-ui--tok st :border-focus)
                       (egaf-ui--tok st :border))))
             (bw (or (plist-get props :border-width)
                     (if selected
                         (float (or (egaf-ui--tok st :selected-border-width) 2.0))
                       (float (or (egaf-ui--tok st :card-border-width) 1.0)))))
             (sh (if (plist-member props :shadow) (plist-get props :shadow)
                   (egaf-ui--tok st :shadow-card)))
             (interactive (or (plist-get props :on-click)
                              (plist-get props :on-double-click)
                              (plist-get props :on-context-menu)
                              (plist-get props :focusable)))
             (hover-st (or (plist-get props :hover-style)
                           (when (and interactive (not selected))
                             (list :bg (egaf-ui--tok st :surface-hover)
                                   :border (egaf-ui--tok st :border-strong))))))
        (apply #'egaf-vstack
               (append (list :padding pad :radius rad :bg bg :border bd
                             :border-width bw :shadow sh
                             :cursor (when interactive 'hand)
                             :hover-style hover-st)
                       props
                       children))))))

(cl-defun egaf-ui-section-header (title &key subtitle on-click right key id style)
  "Create a section heading row with TITLE, optional action, and RIGHT slot."
  (let ((st (egaf-ui--st style)))
    (egaf-hstack
     :key (or key id (format "sec-%s" title)) :id id
     :width 'fill :height 30.0 :gap 10.0 :align 'center :justify 'between
     (egaf-hstack :flex 1.0 :gap 5.0 :align 'center :overflow 'hidden
                  :cursor (when (functionp on-click) 'hand)
                  :on-click on-click
       (egaf-text title :size 16.5 :weight 'bold :flex-shrink 0.0
                  :color (egaf-ui--tok st :text) :ellipsis nil)
       (when (functionp on-click)
         (egaf-icon 'chevron-right :size 13.0 :color (egaf-ui--tok st :text-secondary)))
       (when (and subtitle (not (string-empty-p subtitle)))
         (egaf-text subtitle :size 12.0 :color (egaf-ui--tok st :text-muted) :ellipsis t)))
     (when right
       (egaf-hstack :gap 6.0 :align 'center :flex-shrink 0.0 right)))))

;;;; Search Bar, Input & Textarea

(defvar egaf-ui--search-debounce-timers (make-hash-table :test #'equal)
  "Debounce timers keyed by search-bar `:id' / `:key'.")

(egaf-defcomponent egaf-ui--search-bar-bound
    (&key eff-model value placeholder keycap eff-width flex height rad bw
          submit-label eff-submit-id tooltip box-id input-id
          on-focus on-blur fire-change on-submit clear-fn st)
  "Isolated reactive search bar subscribing strictly to EFF-MODEL."
  (let* ((cur-str (if eff-model
                      (let ((v (egaf-sig-get eff-model)))
                        (if (or (null v) (eq v 'egaf--missing)) "" v))
                    (or value "")))
         (has-val (and (stringp cur-str) (not (string-empty-p (string-trim cur-str)))))
         (bg (egaf-ui--tok st :input-bg))
         (fg (egaf-color-legible (egaf-ui--tok st :text) bg 7.0))
         (ph-fg (egaf-color-legible (egaf-ui--tok st :text-muted) bg 3.6))
         (bd (if has-val (egaf-ui--tok st :border-strong) (egaf-ui--tok st :border)))
         (submit-fn (lambda (ev)
                      (egaf-stop-propagation ev)
                      (let ((q (if eff-model
                                   (let ((v (egaf-sig-peek eff-model)))
                                     (if (stringp v) v ""))
                                 cur-str)))
                        (when (functionp on-submit)
                          (funcall on-submit q))))))
    (egaf-hstack
     :id box-id :width eff-width :flex flex :min-width 72.0 :height height
     :padding '(0 5 0 9) :gap 5.0 :overflow 'hidden
     :align 'center :bg bg :border bd :border-width bw :radius rad
     :tooltip tooltip
     :hover (list :border (egaf-ui--tok st :border-strong))
     (egaf-icon 'search :size 12.5
                :color (if has-val (egaf-ui--tok st :accent)
                         (egaf-ui--tok st :text-muted)))
     (egaf-editable
      :key (format "%s-ed" (or box-id input-id "s"))
      :id (or input-id (and box-id (intern (format "%s-ed" box-id))) 'egaf-search-ed)
      :flex 1.0 :height (- height 4.0) :padding '(0 3)
      :no-focus-ring t
      :model eff-model :value cur-str
      :placeholder placeholder
      :size 12.0 :color fg
      :placeholder-color ph-fg
      :caret-color (egaf-ui--tok st :accent)
      :on-focus on-focus :on-blur on-blur
      :on-change fire-change :on-submit on-submit)
     (when (and has-val (stringp submit-label) (not (string-empty-p submit-label)))
       (egaf-box :key (format "%s-sub" (or box-id input-id "s"))
                 :id eff-submit-id
                 :height (max 20.0 (- height 6.0))
                 :padding '(0 10) :flex-shrink 0.0
                 :align 'center :justify 'center
                 :radius (min 999.0 (max 4.0 (- rad 2.0)))
                 :bg (egaf-ui--tok st :surface-2)
                 :border (egaf-ui--tok st :border-strong) :border-width 1.0
                 :cursor 'hand
                 :hover (list :bg (egaf-ui--tok st :surface-hover))
                 :on-click submit-fn
         (egaf-text submit-label :size 11.0 :weight 'semibold
                    :color (egaf-ui--tok st :text)
                    :ellipsis nil)))
     (if has-val
         (egaf-box :key (format "%s-clr" (or box-id input-id "s"))
                   :id (when (and box-id (symbolp box-id))
                         (intern (format "%s-clear" box-id)))
                   :width 18.0 :height 18.0 :flex-shrink 0.0
                   :align 'center :justify 'center
                   :bg (egaf-ui--tok st :surface-2) :radius (min 999.0 rad)
                   :cursor 'hand :hover (list :bg (egaf-ui--tok st :surface-active))
                   :on-click clear-fn
           (egaf-icon 'close :size 9.5 :color (egaf-ui--tok st :text-secondary)))
       (when keycap
         (egaf-ui-keycap keycap :size 18.0 :style st))))))

(defun egaf-ui-search-bar (&rest args)
  "Create an interactive search bar (`:bind'/`:model' or `:on-search').
Supports `:submit-label' (clickable submit pill shown when draft is non-empty,
eliminating Enter-only dead ends), `:submit-id', and optional `:debounce'."
  (let ((value (when (and args (not (keywordp (car args))))
                 (pop args))))
    (cl-destructuring-bind (&key bind model (placeholder "Filter…")
                                 (keycap "/") (width 196.0) flex (height 28.0) radius
                                 submit-label submit-id debounce
                                 tooltip key id input-id on-change on-submit
                                 on-focus on-blur on-search on-clear style)
        args
      (let* ((st (egaf-ui--st style))
             (eff-width (if flex nil width))
             (eff-model (egaf-ui--resolve-bind (or bind model)))
             (rad (float (or radius (egaf-ui--tok st :radius-control) 7.0)))
             (bw (float (or (egaf-ui--tok st :border-width) 1.0)))
             (live-edit (or eff-model on-change (null on-search)))
             (deb-key (or input-id id key 'egaf-ui-search))
             (fire-change
              (when (functionp on-change)
                (if (and (numberp debounce) (> debounce 0.0)
                         (not noninteractive)
                         (not (and (boundp 'egfx-default-backend)
                                   (eq egfx-default-backend 'mock))))
                    (lambda (txt)
                      (when-let* ((old (gethash deb-key egaf-ui--search-debounce-timers)))
                        (when (timerp old) (ignore-errors (cancel-timer old))))
                      (puthash deb-key
                               (run-at-time debounce nil
                                            (lambda ()
                                              (remhash deb-key egaf-ui--search-debounce-timers)
                                              (funcall on-change txt)))
                               egaf-ui--search-debounce-timers))
                  on-change)))
             (clear-fn (lambda (ev)
                         (egaf-stop-propagation ev)
                         (when-let* ((old (gethash deb-key egaf-ui--search-debounce-timers)))
                           (when (timerp old) (ignore-errors (cancel-timer old)))
                           (remhash deb-key egaf-ui--search-debounce-timers))
                         (when (and eff-model (egaf-ref-p eff-model))
                           (egaf-sig-set eff-model ""))
                         (when (functionp on-change) (funcall on-change ""))
                         (when (functionp on-clear) (funcall on-clear ev))))
             (eff-submit-id (or submit-id
                                (and id (symbolp id) (intern (format "%s-submit" id)))
                                'egaf-search-submit)))
        (if (and live-edit eff-model)
            (egaf-ui--search-bar-bound
             :key (or key id input-id 'egaf-ui-search-comp)
             :eff-model eff-model :value value :placeholder placeholder
             :keycap keycap :eff-width eff-width :flex flex :height height
             :rad rad :bw bw :submit-label submit-label
             :eff-submit-id eff-submit-id :tooltip tooltip
             :box-id id :input-id input-id
             :on-focus on-focus :on-blur on-blur
             :fire-change fire-change :on-submit on-submit
             :clear-fn clear-fn :st st)
          (let* ((cur-str (if eff-model
                              (let ((v (egaf-sig-get eff-model)))
                                (if (or (null v) (eq v 'egaf--missing)) "" v))
                            (or value "")))
                 (has-val (and (stringp cur-str)
                               (not (string-empty-p (string-trim cur-str)))))
                 (bg (egaf-ui--tok st :input-bg))
                 (fg (egaf-color-legible (egaf-ui--tok st :text) bg 7.0))
                 (ph-fg (egaf-color-legible (egaf-ui--tok st :text-muted) bg 3.6))
                 (bd (if has-val (egaf-ui--tok st :border-strong)
                       (egaf-ui--tok st :border)))
                 (submit-fn (lambda (ev)
                              (egaf-stop-propagation ev)
                              (when (functionp on-submit)
                                (funcall on-submit cur-str)))))
            (if live-edit
                (egaf-hstack
                 :key key :id id :width eff-width :flex flex :min-width 72.0 :height height
                 :padding '(0 5 0 9) :gap 5.0 :overflow 'hidden
                 :align 'center :bg bg :border bd :border-width bw :radius rad
                 :tooltip tooltip
                 :hover (list :border (egaf-ui--tok st :border-strong))
                 (egaf-icon 'search :size 12.5
                            :color (if has-val (egaf-ui--tok st :accent)
                                     (egaf-ui--tok st :text-muted)))
                 (egaf-editable
                  :key (format "%s-ed" (or key id "s"))
                  :id (or input-id (and id (intern (format "%s-ed" id))) 'egaf-search-ed)
                  :flex 1.0 :height (- height 4.0) :padding '(0 3)
                  :no-focus-ring t
                  :model eff-model :value cur-str
                  :placeholder placeholder
                  :size 12.0 :color fg
                  :placeholder-color ph-fg
                  :caret-color (egaf-ui--tok st :accent)
                  :on-focus on-focus :on-blur on-blur
                  :on-change fire-change :on-submit on-submit)
                 (when (and has-val (stringp submit-label) (not (string-empty-p submit-label)))
                   (egaf-box :key (format "%s-sub" (or key id "s"))
                             :id eff-submit-id
                             :height (max 20.0 (- height 6.0))
                             :padding '(0 10) :flex-shrink 0.0
                             :align 'center :justify 'center
                             :radius (min 999.0 (max 4.0 (- rad 2.0)))
                             :bg (egaf-ui--tok st :surface-2)
                             :border (egaf-ui--tok st :border-strong) :border-width 1.0
                             :cursor 'hand
                             :hover (list :bg (egaf-ui--tok st :surface-hover))
                             :on-click submit-fn
                     (egaf-text submit-label :size 11.0 :weight 'semibold
                                :color (egaf-ui--tok st :text)
                                :ellipsis nil)))
                 (if has-val
                     (egaf-box :key (format "%s-clr" (or key id "s"))
                               :id (when (and id (symbolp id)) (intern (format "%s-clear" id)))
                               :width 18.0 :height 18.0 :flex-shrink 0.0
                               :align 'center :justify 'center
                               :bg (egaf-ui--tok st :surface-2) :radius (min 999.0 rad)
                               :cursor 'hand :hover (list :bg (egaf-ui--tok st :surface-active))
                               :on-click clear-fn
                       (egaf-icon 'close :size 9.5 :color (egaf-ui--tok st :text-secondary)))
                   (when keycap
                     (egaf-ui-keycap keycap :size 18.0 :style st))))
              (egaf-hstack
               :key key :id id :width eff-width :flex flex :min-width 72.0 :height height
               :padding '(0 6 0 9) :gap 7.0 :overflow 'hidden
               :align 'center :bg bg :border bd :border-width bw :radius rad
               :tooltip tooltip
               :cursor 'text :focusable t
               :hover-style (list :bg (egaf-ui--tok st :surface-hover)
                                  :border (if has-val (egaf-ui--tok st :accent)
                                            (egaf-ui--tok st :border-strong)))
               :on-click on-search
               (egaf-icon 'search :size 12.5
                          :color (if has-val (egaf-ui--tok st :accent)
                                   (egaf-ui--tok st :text-muted)))
               (egaf-text (if has-val cur-str placeholder)
                          :flex 1.0 :size 12.0
                          :color (if has-val (egaf-ui--tok st :text)
                                   (egaf-ui--tok st :text-subtle))
                          :ellipsis t)
               (if has-val
                   (egaf-box :key (format "%s-clr" (or key id "s"))
                             :id (when id (intern (format "%s-clear" id)))
                             :width 18.0 :height 18.0 :align 'center :justify 'center
                             :bg (egaf-ui--tok st :surface-2) :radius (min 5.0 rad)
                             :cursor 'hand
                             :hover-style (list :bg (egaf-ui--tok st :surface-active))
                             :on-click clear-fn
                     (egaf-icon 'close :size 9.5 :color (egaf-ui--tok st :text-secondary)))
                 (when keycap
                   (egaf-ui-keycap keycap :size 18.0 :style st)))))))))))

(defun egaf-ui-input (&rest args)
  "Create a labeled in-canvas text input (`:bind'/`:model' or app STATE-KEY)."
  (let* ((has-pos-app (and args (not (keywordp (car args)))))
         (app (when has-pos-app (pop args)))
         (state-key (when has-pos-app (pop args))))
    (cl-destructuring-bind (&key bind model value label
                                 (placeholder "Type directly here…")
                                 (prompt "Input: ") minibuffer width height
                                 font-size radius padding flex key id
                                 on-focus on-blur on-change on-submit style)
        args
      (let* ((st (egaf-ui--st style))
             (eff-model (egaf-ui--resolve-bind (or bind model)))
             (eff-h (float (or height 34.0)))
             (eff-fsz (float (or font-size 12.5)))
             (rad (float (or radius (egaf-ui--tok st :radius-control) 7.0)))
             (eff-pad (or padding '(0 11)))
             (bw (float (or (egaf-ui--tok st :border-width) 1.0)))
             (val (cond (eff-model
                         (let ((v (egaf-sig-get eff-model)))
                           (if (or (null v) (eq v 'egaf--missing)) "" v)))
                        (value value)
                        ((and app state-key) (or (egaf-get app state-key) ""))
                        (t ""))))
        (egaf-vstack :key key :gap 6.0 :width width :flex flex
          (when label
            (egaf-text label :size 11.5 :weight 'medium
                       :color (egaf-ui--tok st :text-secondary)))
          (if minibuffer
              (let ((has-val (not (string-empty-p val))))
                (egaf-hstack
                 :id id :width (or width 'fill) :height eff-h :padding eff-pad :gap 8.0
                 :align 'center :bg (egaf-ui--tok st :input-bg)
                 :border (egaf-ui--tok st :border) :border-width bw :radius rad
                 :cursor 'text :focusable t
                 :hover-style (list :border (egaf-ui--tok st :border-strong)
                                    :bg (egaf-ui--tok st :surface))
                 :on-click (lambda (_ev) (egaf-prompt-input app state-key prompt on-submit))
                 (egaf-text (if has-val val placeholder) :flex 1.0 :size eff-fsz
                            :color (if has-val (egaf-ui--tok st :text) (egaf-ui--tok st :text-subtle))
                            :ellipsis t)
                 (egaf-ui-keycap "RET" :size 20.0 :style st)))
            (egaf-editable
             :key (or (and key (format "%s-ed" key)) id state-key "egaf-input")
             :id (or id state-key)
             :width (or width 'fill) :height eff-h :padding eff-pad
             :model eff-model :value val
             :placeholder placeholder
             :size eff-fsz
             :color (egaf-color-legible (egaf-ui--tok st :text) (egaf-ui--tok st :input-bg) 7.0)
             :placeholder-color (egaf-color-legible (egaf-ui--tok st :text-muted) (egaf-ui--tok st :input-bg) 3.6)
             :caret-color (egaf-ui--tok st :accent)
             :bg (egaf-ui--tok st :input-bg)
             :border (list bw (egaf-ui--tok st :border))
             :radius rad
             :transition '(:border 0.14 :bg 0.14)
             :hover (list :border (list bw (egaf-ui--tok st :border-strong)))
             :focus (list :border (list (max 1.5 bw) (egaf-ui--tok st :border-focus))
                          :ring (list 2.0 (egaf-color-alpha (egaf-ui--tok st :accent) 0.22)))
             :on-focus on-focus :on-blur on-blur
             :on-change (lambda (txt)
                          (when (and app state-key) (egaf-set app state-key txt))
                          (when (functionp on-change) (funcall on-change txt)))
             :on-submit on-submit)))))))

(cl-defun egaf-ui-textarea (&key bind model value label (rows 4)
                                 (placeholder "Multiline text…")
                                 width height flex font read-only
                                 key id on-change on-submit style)
  "Create a multi-line text editor (`:bind', undo & `C-c \\='' sync)."
  (let* ((st (egaf-ui--st style))
         (eff-model (egaf-ui--resolve-bind (or bind model)))
         (rad (float (or (egaf-ui--tok st :radius-control) 8.0)))
         (bw (float (or (egaf-ui--tok st :border-width) 1.0)))
         (val (cond (eff-model
                     (let ((v (egaf-sig-get eff-model)))
                       (if (or (null v) (eq v 'egaf--missing)) "" v)))
                    (t (or value "")))))
    (egaf-vstack :key key :gap 6.0 :width (or width 'fill) :flex flex
      (when label
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-text label :size 11.5 :weight 'medium
                     :color (egaf-ui--tok st :text-secondary))
          (egaf-text "C-c ' buffer" :size 10.5 :font (egaf-ui--tok st :font-mono)
                     :color (egaf-ui--tok st :text-subtle) :ellipsis nil)))
      (egaf-editable
       :key (or (and key (format "%s-ta" key)) id "egaf-textarea")
       :id (or id 'egaf-textarea)
       :multiline t :rows rows
       :width 'fill :height height :flex flex :padding '(8 11)
       :model eff-model :value val :read-only read-only
       :placeholder placeholder
       :font font
       :size 12.5 :color (egaf-ui--tok st :text)
       :placeholder-color (egaf-ui--tok st :text-subtle)
       :caret-color (egaf-ui--tok st :accent)
       :bg (egaf-ui--tok st :input-bg)
       :border (list bw (egaf-ui--tok st :border))
       :radius rad
       :hover (list :border (list bw (egaf-ui--tok st :border-strong)))
       :focus (list :border (list (max 1.5 bw) (egaf-ui--tok st :border-focus))
                    :ring (list 2.0 (egaf-color-alpha (egaf-ui--tok st :accent) 0.22)))
       :on-change on-change
       :on-submit on-submit))))

;;;; Toggle, Checkbox, Progress, Circular Progress Ring, Slider & Waveform

(defun egaf-ui-toggle (&rest args)
  "Create a compact, aesthetic-aware toggle switch supporting `:bind'."
  (let ((checked (when (and args (not (keywordp (car args))))
                   (pop args))))
    (cl-destructuring-bind (&key bind label description on-change key id style)
        args
      (let* ((st (egaf-ui--st style))
             (eff-bind (egaf-ui--resolve-bind bind))
             (cur (and (egaf-ui--bind-read eff-bind checked) t))
             (track-w 40.0)
             (track-h 22.0)
             (knob-d 16.0)
             (rad (float (or (egaf-ui--tok st :radius-toggle) 999.0)))
             (bw (float (or (egaf-ui--tok st :border-width) 1.0)))
             (track-bg (if cur (egaf-ui--tok st :accent)
                         (egaf-ui--tok st :surface-2)))
             (track-bd (if cur (egaf-ui--tok st :accent)
                         (egaf-ui--tok st :border-strong)))
             (knob-x (if cur (- track-w knob-d 3.0) 3.0)))
        (egaf-hstack
         :key key :id id :no-stretch t :padding '(4 6) :gap 10.0
         :align 'center :radius (float (or (egaf-ui--tok st :radius-control) 8.0))
         :cursor 'hand :focusable t
         :hover-style (list :bg (egaf-color-alpha (egaf-ui--tok st :text) 0.05))
         :on-click (lambda (_ev)
                     (egaf-ui--bind-write eff-bind on-change (not cur)))
         (egaf-zstack :width track-w :height track-h :radius rad
                      :bg track-bg :border track-bd :border-width bw
           (egaf-box :position 'absolute :left knob-x :top 3.0
                     :width knob-d :height knob-d :radius rad
                     :bg (if (and cur (eq (egaf-ui--tok st :aesthetic) 'brutalist))
                             (egaf-ui--tok st :accent-text)
                           "#ffffff")
                     :border (unless (plist-get st :dark)
                               (egaf-ui--tok st :border-strong))
                     :border-width (if (plist-get st :dark) 0.0 1.0)))
         (when (or label description)
           (egaf-vstack :gap 2.0
             (when label
               (egaf-text label :size 12.5 :weight 'medium
                          :color (egaf-ui--tok st :text) :ellipsis nil))
             (when description
               (egaf-text description :size 11.0
                          :color (egaf-ui--tok st :text-muted) :ellipsis nil)))))))))

(defun egaf-ui-checkbox (&rest args)
  "Create a compact, aesthetic-aware checkbox with SDF checkmark and `:bind'."
  (let ((checked (when (and args (not (keywordp (car args))))
                   (pop args))))
    (cl-destructuring-bind (&key bind label on-change key id style)
        args
      (let* ((st (egaf-ui--st style))
             (eff-bind (egaf-ui--resolve-bind bind))
             (cur (and (egaf-ui--bind-read eff-bind checked) t))
             (rad (min 5.0 (float (or (egaf-ui--tok st :radius-control) 5.0))))
             (bw (max 1.2 (float (or (egaf-ui--tok st :border-width) 1.2)))))
        (egaf-hstack
         :key key :id id :no-stretch t :padding '(4 6) :gap 8.0
         :align 'center :radius (float (or (egaf-ui--tok st :radius-control) 7.0))
         :cursor 'hand :focusable t
         :hover-style (list :bg (egaf-color-alpha (egaf-ui--tok st :text) 0.05))
         :on-click (lambda (_ev)
                     (egaf-ui--bind-write eff-bind on-change (not cur)))
         (egaf-box :width 18.0 :height 18.0 :radius rad
                   :align 'center :justify 'center
                   :bg (if cur (egaf-ui--tok st :accent) (egaf-ui--tok st :input-bg))
                   :border (if cur (egaf-ui--tok st :accent) (egaf-ui--tok st :border-strong))
                   :border-width bw
           (when cur
             (egaf-icon 'check :size 11.0 :color (egaf-ui--tok st :accent-text))))
         (when label
           (egaf-text label :size 12.5 :color (egaf-ui--tok st :text) :ellipsis nil)))))))

(cl-defun egaf-ui-progress (value &key label color (height 7.0) width
                                  show-pct key id style)
  "Create a style-aware progress bar for VALUE in 0.0..1.0."
  (let* ((st (egaf-ui--st style))
         (pct (max 0.0 (min 1.0 (float (or value 0.0)))))
         (fill-col (or color (egaf-ui--tok st :accent)))
         (rad (min 999.0 (float (or (egaf-ui--tok st :radius-toggle) 999.0))))
         (bw (float (or (egaf-ui--tok st :border-width) 1.0))))
    (egaf-vstack :key key :id id :gap 6.0 :width (or width 'fill)
      (when (or label show-pct)
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-text (or label "") :size 11.5 :weight 'medium
                     :color (egaf-ui--tok st :text-secondary))
          (when show-pct
            (egaf-text (format "%d%%" (round (* pct 100.0))) :size 11.0
                       :font (egaf-ui--num-font st)
                       :color (egaf-ui--tok st :text-muted) :ellipsis nil))))
      (egaf-zstack :width 'fill :height height :radius rad :clip t
                   :bg (egaf-ui--tok st :surface-2)
                   :border (when (> bw 1.2) (egaf-ui--tok st :border))
                   :border-width (if (> bw 1.2) 1.0 0.0)
        (when (> pct 0.005)
          (egaf-box :width (list :ratio pct) :height height :radius rad
                    :bg fill-col))))))

(cl-defun egaf-ui-progress-ring (value &key (size 34.0) (thickness 2.4)
                                       icon label color track-color
                                       bg hover-bg inner-color
                                       tooltip on-click key id
                                       (focusable t) style)
  "Create a circular annulus progress ring button for VALUE in 0.0..1.0.
Ideal for podcast/media mini-players, download indicators, and timers."
  (let* ((st (egaf-ui--st style))
         (pct (max 0.0 (min 1.0 (float (or value 0.0)))))
         (sz (float size))
         (sw (max 1.2 (float thickness)))
         (ac (or color (egaf-ui--tok st :accent)))
         (trk (or track-color (egaf-color-alpha ac 0.22)))
         (fg (or inner-color ac))
         (interactive (functionp on-click)))
    (egaf-zstack
     :key key :id id :width sz :height sz :radius 999.0 :flex-shrink 0.0
     :align 'center :justify 'center
     :bg bg
     :tooltip tooltip
     :cursor (when interactive 'hand)
     :focusable (and focusable interactive)
     :hover-style (when (and interactive (or hover-bg bg))
                    (list :bg (or hover-bg (egaf-ui--tok st :surface-hover))))
     :on-click on-click
     (egaf-vector
      :key (format "%s-ring" (or key id "pr"))
      :width sz :height sz :view-box 'pixel
      :pointer-events 'none
      :render
      (lambda (w h)
        (let* ((cx (* 0.5 w))
               (cy (* 0.5 h))
               (r (max 3.0 (- (* 0.5 (min w h)) (* 0.5 sw) 1.0)))
               (cmds (list (list :circle :cx cx :cy cy :r r
                                 :stroke trk :line-width sw))))
          (when (> pct 0.004)
            (let* ((segs (max 6 (round (* 36.0 pct))))
                   (pts nil))
              (dotimes (i (1+ segs))
                (let* ((ang (- (* 2.0 float-pi pct (/ (float i) (float segs)))
                               (* 0.5 float-pi)))
                       (px (+ cx (* r (cos ang))))
                       (py (+ cy (* r (sin ang)))))
                  (push (list px py) pts)))
              (push (list :polyline :points (nreverse pts)
                          :stroke ac :line-width sw)
                    cmds)))
          (nreverse cmds))))
     (cond
      (icon
       (egaf-icon icon :size (max 10.0 (* sz 0.38)) :color fg))
      ((and (stringp label) (not (string-empty-p label)))
       (egaf-text label :size (max 9.0 (* sz 0.28))
                  :font (egaf-ui--num-font st) :weight 'bold
                  :color fg :align 'center :ellipsis nil))))))

(egaf-defcomponent egaf-ui--slider-track (&key id h th ts rad frac lo hi step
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
                (egaf-text txt :size 10.5 :font (egaf-ui--num-font st)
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
                :border (unless (or track-color (<= th 4.5)) (egaf-ui--tok st :border))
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

(defun egaf-ui-slider (&rest args)
  "Create an interactive click-and-drag slider (`:bind') between MIN and MAX."
  (let ((pos-val (when (and args (not (keywordp (car args))))
                   (pop args))))
    (cl-destructuring-bind (&key (value pos-val) bind (min 0.0) (max 100.0) step label
                                 format-fn hover-format-fn hover-bg hover-color
                                 width flex (height 22.0)
                                 (track-height 6.0) (thumb-size 16.0)
                                 fill-color track-color thumb-color
                                 on-change on-commit dom dom-ignore key id style)
        args
      (let* ((st (egaf-ui--st style))
             (eff-bind (egaf-ui--resolve-bind bind))
             (lo (float min))
             (hi (max (+ lo 0.001) (float max)))
             (raw-v (float (or (egaf-ui--bind-read eff-bind value) lo)))
             (cur (max lo (min hi raw-v)))
             (frac (/ (- cur lo) (- hi lo)))
             (h (float height))
             (th (float track-height))
             (ts (float thumb-size))
             (rad (float (or (egaf-ui--tok st :radius-toggle) 999.0)))
             (accent (or fill-color (egaf-ui--tok st :accent)))
             (tbg (or track-color (egaf-ui--tok st :surface-2)))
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
                  (egaf-ui--bind-write eff-bind on-change clamped)
                  (when (functionp on-commit) (funcall on-commit clamped)))))
             (handle-drag
              (lambda (ev)
                (let ((clamped (funcall resolve-ev ev)))
                  (egaf-ui--bind-write eff-bind on-change clamped)
                  (when (and (eq (plist-get ev :phase) 'end)
                             (functionp on-commit))
                    (funcall on-commit clamped))))))
        (egaf-vstack :key key :gap 6.0 :width (or width 'fill) :flex flex
                     :dom dom :dom-ignore dom-ignore
          (when label
            (egaf-hstack :width 'fill :justify 'between :align 'center
              (egaf-text label :size 12.0 :weight 'medium
                         :color (egaf-ui--tok st :text-secondary))
              (egaf-text val-str :size 11.5
                         :font (egaf-ui--num-font st)
                         :color accent :ellipsis nil)))
          (if (functionp hover-format-fn)
              (egaf-ui--slider-track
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
                        :border (unless (or track-color (<= th 4.5)) (egaf-ui--tok st :border))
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

(defun egaf-ui--default-format-sec (sec)
  "Format seconds SEC as `MM:SS' or `H:MM:SS'."
  (let* ((s (max 0 (round (or sec 0.0))))
         (h (/ s 3600))
         (m (/ (mod s 3600) 60))
         (r (mod s 60)))
    (if (> h 0)
        (format "%d:%02d:%02d" h m r)
      (format "%02d:%02d" m r))))

(egaf-defcomponent egaf-ui-waveform (&key bins (value 0.0) (max 100.0) bind
                                          peaks (height 52.0) (bar-gap 2.0)
                                          (min-bar-ratio 0.14)
                                          active-color inactive-color peak-color
                                          time-color muted-time-color
                                          format-time show-time
                                          on-seek on-change
                                          key id bar-id style)
  "Interactive peak/histogram waveform scrubber with click/drag seeking.
BINS is a list or vector of normalized floats in `0.0..1.0' (when empty,
renders a calm flat scrub track).  PEAKS is an optional list of highlight
marker plists `(:sec SEC :id ID :tooltip STR)' rendered along the peak strip."
  (let* ((st (egaf-ui--st style))
         (eff-bind (egaf-ui--resolve-bind bind))
         (dur (max 1.0 (float (or max 100.0))))
         (cur (max 0.0 (min dur (float (or (egaf-ui--bind-read eff-bind value) 0.0)))))
         (frac (/ cur dur))
         (hov-sig (egaf-use-signal :hov nil))
         (hov-frac (egaf-sig-get hov-sig))
         (h (float height))
         (bvec (vconcat bins))
         (nbins (length bvec))
         (ac (or active-color (egaf-ui--tok st :accent)))
         (inac (or inactive-color (egaf-color-alpha (egaf-ui--tok st :text) 0.20)))
         (pcol (or peak-color (egaf-ui--tok st :gold) ac))
         (fmt (or format-time #'egaf-ui--default-format-sec))
         (num-fnt (egaf-ui--num-font st))
         (seek-ev
          (lambda (ev)
            (let* ((f (max 0.0 (min 1.0 (float (or (plist-get ev :fraction-x) 0.0)))))
                   (target (* f dur)))
              (egaf-ui--bind-write eff-bind on-change target)
              (when (and (functionp on-seek)
                         (or (not (plist-member ev :phase))
                             (eq (plist-get ev :phase) 'end)
                             (eq (plist-get ev :type) 'click)))
                (funcall on-seek target))))))
    (egaf-vstack :key (or key id 'egaf-ui-waveform) :width 'fill :gap 7.0
      (egaf-zstack
       :id (or bar-id id 'egaf-ui-waveform-box)
       :width 'fill :height h :cursor 'hand :focusable t
       :on-pointer-move
       (lambda (ev)
         (let ((f (plist-get ev :fraction-x)))
           (when (numberp f)
             (let ((q (/ (float (round (* (max 0.0 (min 1.0 f)) 200.0))) 200.0)))
               (unless (equal q (egaf-sig-peek hov-sig))
                 (egaf-sig-set hov-sig q))))))
       :on-hover
       (lambda (ev)
         (when (eq (plist-get ev :type) 'hover-leave)
           (when (egaf-sig-peek hov-sig)
             (egaf-sig-set hov-sig nil))))
       :on-click seek-ev
       :on-drag seek-ev
       (if (> nbins 0)
           (egaf-hstack :width 'fill :height h :gap (float bar-gap)
                        :align 'end :justify 'between :pointer-events 'none
             (cl-loop
              for idx from 0 below nbins
              for raw-amp = (float (or (aref bvec idx) 0.2))
              for amp = (max (float min-bar-ratio) (min 1.0 raw-amp))
              for bfrac = (/ (+ (float idx) 0.5) (float nbins))
              for played-p = (<= bfrac frac)
              for bh = (max 5.0 (* (- h 6.0) amp))
              collect
              (egaf-box :key (format "wfb-%d" idx)
                        :flex 1.0 :height bh :radius 999.0
                        :bg (if played-p ac inac))))
         (egaf-zstack :width 'fill :height h :align 'start :justify 'center
                      :pointer-events 'none
           (egaf-box :width 'fill :height 5.0 :radius 999.0 :bg inac)
           (when (> frac 0.003)
             (egaf-box :width (list :ratio frac) :height 5.0 :radius 999.0 :bg ac))
           (egaf-box :position 'absolute
                     :left (list :calc '- (list :ratio frac) (* frac 12.0))
                     :top (* 0.5 (- h 12.0))
                     :width 12.0 :height 12.0 :radius 999.0
                     :bg "#ffffff" :border ac :border-width 2.0)))
       (cl-loop
        for pk in peaks
        for pidx from 0
        for psec = (float (or (plist-get pk :sec) 0.0))
        for pfrac = (max 0.02 (min 0.98 (/ psec dur)))
        for pid = (or (plist-get pk :id)
                      (and (symbolp id) (intern (format "%s-peak-%d" id (1+ pidx)))))
        collect
        (let ((target-sec psec))
          (egaf-box :key (format "wfpk-%d" pidx)
                    :id pid
                    :position 'absolute
                    :left (list :calc '- (list :ratio pfrac) 5.0)
                    :top 0.0 :width 10.0 :height 10.0 :radius 999.0
                    :bg pcol
                    :border "#00000044" :border-width 1.0
                    :tooltip (or (plist-get pk :tooltip)
                                 (format "高能 %s" (funcall fmt target-sec)))
                    :cursor 'hand
                    :on-click (lambda (ev)
                                (egaf-stop-propagation ev)
                                (egaf-ui--bind-write eff-bind on-change target-sec)
                                (when (functionp on-seek)
                                  (funcall on-seek target-sec)))))))
      (when show-time
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-text (funcall fmt (if (numberp hov-frac) (* hov-frac dur) cur))
                     :size 11.5 :font num-fnt :weight 'medium
                     :color (or time-color (if hov-frac ac (egaf-ui--tok st :text-secondary)))
                     :ellipsis nil)
          (egaf-text (funcall fmt dur)
                     :size 11.5 :font num-fnt
                     :color (or muted-time-color (egaf-ui--tok st :text-muted))
                     :ellipsis nil))))))

;;;; Avatar, Media Card, Empty State, Skeleton, Responsive Fold Strip & Settings

(cl-defun egaf-ui-avatar (image &key (size 36.0) (radius 999.0)
                                rotation
                                fallback-text fallback-icon bg fg
                                ring-color (ring-width 0.0)
                                on-click tooltip key id style)
  "Create a circular or rounded-square avatar / cover disc from file or URL."
  (let* ((st (egaf-ui--st style))
         (sz (float size))
         (rad (min (* 0.5 sz) (float radius)))
         (has-img (and (stringp image) (not (string-empty-p image))))
         (fill-bg (or bg (egaf-ui--tok st :surface-2)))
         (txt-col (or fg (egaf-ui--tok st :text-secondary))))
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

(egaf-defcomponent egaf-ui-media-card (&key image title subtitle
                                            top-left-badge top-right-badge body-overlay
                                            (caption-mode 'below) caption-bg
                                            (width 'fill) image-height
                                            (aspect-ratio 1.0)
                                            (caption-height 52.0)
                                            (radius 10.0) show-play-badge
                                            always-show-play play-color
                                            fallback-icon on-click on-play
                                            key id style)
  "Create an aspect-exact cover card in `'below' or `'overlay' mode."
  (let* ((st (egaf-ui--st style))
         (hov-sig (egaf-use-signal :hov nil))
         (is-hov (egaf-sig-get hov-sig))
         (rad (float radius))
         (ih (and (numberp image-height) (float image-height)))
         (ar (unless ih (float (or aspect-ratio 1.0))))
         (ch (float caption-height))
         (pcol (or play-color (egaf-ui--tok st :accent)))
         (num-fnt (egaf-ui--num-font st))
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
        (let ((cbg (or caption-bg (egaf-ui--tok st :surface-2))))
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
                   (egaf-text top-right-badge :size 10.5 :font num-fnt :weight 'medium
                              :color "#ffffff" :ellipsis nil))))
             play-btn)
           (egaf-vstack :width 'fill :height ch :padding '(7 9) :gap 2.0
                        :justify 'center :bg cbg :overflow 'hidden
             (egaf-text (or title "") :width 'fill :size 12.0 :weight 'medium
                        :color "#ffffff" :wrap t :max-lines 2 :line-height 1.32)
             (when (and subtitle (not (string-empty-p subtitle)))
               (egaf-text subtitle :width 'fill :size 10.5
                          :color "#ffffffbb" :ellipsis t)))))
      (egaf-vstack
       :key key :id id :width width :gap 7.0
       :cursor (when (functionp on-click) 'hand)
       :on-hover on-hov
       :on-click on-click
       (egaf-zstack :width 'fill :height ih :aspect-ratio ar :radius rad :overflow 'hidden
                    :bg (egaf-ui--tok st :surface-2)
                    :border (egaf-ui--tok st :border-subtle) :border-width 0.5
         (egaf-image (or image "") :width 'fill :height (or ih 'fill)
                     :aspect-ratio ar :radius rad :fit 'cover
                     :fallback-bg (egaf-ui--tok st :surface-2)
                     :fallback-icon (or fallback-icon 'music))
         body-overlay
         (when top-right-badge
           (egaf-box :position 'absolute :right 6.0 :top 6.0 :padding '(2 7)
                     :radius 999.0 :bg "#00000066"
             (if (egaf-node-p top-right-badge)
                 top-right-badge
               (egaf-text top-right-badge :size 10.5 :font num-fnt :weight 'medium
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
                    :color (egaf-ui--tok st :text) :wrap t :max-lines 2 :line-height 1.35)
         (when (and subtitle (not (string-empty-p subtitle)))
           (egaf-text subtitle :width 'fill :size 11.0
                      :color (egaf-ui--tok st :text-muted) :ellipsis t)))))))

(cl-defun egaf-ui-empty-state (title &key subtitle icon action key style)
  "Create a centered empty-state placeholder."
  (let* ((st (egaf-ui--st style))
         (rad (float (or (egaf-ui--tok st :radius-card) 12.0)))
         (bw (float (or (egaf-ui--tok st :border-width) 1.0))))
    (egaf-vstack :key key :width 'fill :padding '(48 24) :gap 10.0
                 :align 'center :justify 'center
      (when icon
        (egaf-box :width 44.0 :height 44.0 :radius rad
                  :align 'center :justify 'center
                  :bg (egaf-ui--tok st :surface-2)
                  :border (egaf-ui--tok st :border) :border-width bw
          (egaf-icon icon :size 20.0 :color (egaf-ui--tok st :text-muted))))
      (egaf-text title :size 15.0 :weight 'bold
                 :color (egaf-ui--tok st :text) :align 'center :ellipsis nil)
      (when subtitle
        (egaf-text subtitle :size 12.0
                   :color (egaf-ui--tok st :text-muted)
                   :align 'center :wrap t :max-width 420.0))
      (when action
        (egaf-box :padding '(6 0 0 0) action)))))

(defvar egaf-ui--skeleton-clock-ref nil
  "Shared `egaf-ref' driving mounted `egaf-ui-skeleton :animate t' pulses.")

(defvar egaf-ui--skeleton-clock-refs 0
  "Number of currently mounted animated `egaf-ui-skeleton' instances.")

(defvar egaf-ui--skeleton-clock-timer nil
  "Single shared non-starving one-shot rescheduled timer for skeleton shimmer.")

(defun egaf-ui--skeleton-clock-step ()
  "Advance the shared skeleton shimmer phase once and reschedule if mounted."
  (setq egaf-ui--skeleton-clock-timer nil)
  (when (and (> egaf-ui--skeleton-clock-refs 0)
             egaf-motion-enabled
             egaf-ui--skeleton-clock-ref)
    (let ((next (+ (float (or (egaf-sig-peek egaf-ui--skeleton-clock-ref) 0.0)) 0.16)))
      (egaf-set-value egaf-ui--skeleton-clock-ref next))
    (when (> egaf-ui--skeleton-clock-refs 0)
      (setq egaf-ui--skeleton-clock-timer
            (run-at-time 0.16 nil #'egaf-ui--skeleton-clock-step)))))

(defun egaf-ui--skeleton-clock-acquire ()
  "Increment animated skeleton refcount and ensure shared shimmer clock runs."
  (unless egaf-ui--skeleton-clock-ref
    (setq egaf-ui--skeleton-clock-ref (egaf-ref 0.0)))
  (cl-incf egaf-ui--skeleton-clock-refs)
  (when (and (= egaf-ui--skeleton-clock-refs 1)
             egaf-motion-enabled
             (not (timerp egaf-ui--skeleton-clock-timer)))
    (setq egaf-ui--skeleton-clock-timer
          (run-at-time 0.16 nil #'egaf-ui--skeleton-clock-step)))
  egaf-ui--skeleton-clock-ref)

(defun egaf-ui--skeleton-clock-release ()
  "Decrement animated skeleton refcount and stop shared clock when unused."
  (setq egaf-ui--skeleton-clock-refs (max 0 (1- egaf-ui--skeleton-clock-refs)))
  (when (and (<= egaf-ui--skeleton-clock-refs 0)
             (timerp egaf-ui--skeleton-clock-timer))
    (ignore-errors (cancel-timer egaf-ui--skeleton-clock-timer))
    (setq egaf-ui--skeleton-clock-timer nil)))

(egaf-defcomponent egaf-ui--skeleton-shimmer (&key width height radius circle
                                                   lines gap id style)
  "Component-isolated breathing shimmer pulse sharing one global clock."
  (let* ((st (egaf-ui--st style))
         (clock-ref (or egaf-ui--skeleton-clock-ref
                        (setq egaf-ui--skeleton-clock-ref (egaf-ref 0.0))))
         (phase (float (or (egaf-value clock-ref) 0.0)))
         (op (+ 0.48 (* 0.52 (* 0.5 (+ 1.0 (sin (* phase 3.2)))))))
         (dark-p (egaf-ui--tok st :dark))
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
         (egaf-ui--skeleton-clock-acquire)
         #'egaf-ui--skeleton-clock-release)))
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

(cl-defun egaf-ui-skeleton (&key (width 'fill) (height 14.0) (radius 6.0)
                                 circle (lines 1) (gap 8.0) animate key id style)
  "Render a theme-aware skeleton placeholder bar, circle, or multi-line stack."
  (if (and animate egaf-motion-enabled)
      (egaf-ui--skeleton-shimmer
       :key (or key id) :id id
       :width width :height height :radius radius
       :circle circle :lines lines :gap gap :style style)
    (let* ((st (egaf-ui--st style))
           (dark-p (egaf-ui--tok st :dark))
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

;;;; Responsive N-Row Collapsible Strip / Grid (`egaf-ui-fold-strip')

(egaf-defcomponent egaf-ui-fold-strip (&key items (item-width 60.0)
                                            (gap 12.0) (row-gap 10.0)
                                            (collapsed-rows 1)
                                            container-width (outer-padding 48.0)
                                            bind expanded on-toggle
                                            title title-color count
                                            header-left header-right
                                            (expand-format "展开全部 %d 项")
                                            (collapse-label "收起")
                                            render-item
                                            key id shelf-id toggle-id style)
  "Responsive N-row collapsible strip computing exact column capacity from width.
When ITEMS exceeds `COLS * COLLAPSED-ROWS' and is not expanded, slices ITEMS to
fit cleanly in COLLAPSED-ROWS without horizontal overflow and displays a
disclosure toggle (`EXPAND-FORMAT' / `COLLAPSE-LABEL')."
  (let* ((st (egaf-ui--st style))
         (vw (car (egaf-use-viewport)))
         (avail-w (max (float item-width)
                       (float (or container-width (- vw (float outer-padding))))))
         (iw (max 16.0 (float item-width)))
         (cg (max 0.0 (float gap)))
         (rg (max 0.0 (float (or row-gap gap))))
         (cols (max 1 (floor (/ (+ avail-w cg) (+ iw cg)))))
         (cap (* cols (max 1 (round (or collapsed-rows 1)))))
         (total (length items))
         (eff-count (or count total))
         (eff-bind (egaf-ui--resolve-bind bind))
         (local-exp (egaf-use-signal :expanded (not (null expanded))))
         (is-exp (if (or eff-bind (not (null expanded)))
                     (not (null (egaf-ui--bind-read eff-bind expanded)))
                   (not (null (egaf-sig-get local-exp)))))
         (can-fold (> total cap))
         (vis-items (if (or is-exp (not can-fold))
                        items
                      (cl-subseq items 0 cap)))
         (toggle-fn (lambda (_ev)
                      (let ((next (not is-exp)))
                        (unless eff-bind
                          (egaf-sig-set local-exp next))
                        (egaf-ui--bind-write eff-bind on-toggle next))))
         (eff-toggle-id (or toggle-id
                            (and (symbolp id) (intern (format "%s-toggle" id)))
                            'egaf-fold-strip-toggle))
         (toggle-node
          (when can-fold
            (egaf-box :id eff-toggle-id
                      :height 24.0 :padding '(0 8) :radius 999.0
                      :align 'center :justify 'center :cursor 'hand
                      :hover (list :bg (egaf-ui--tok st :surface-hover))
                      :on-click toggle-fn
              (egaf-text (if is-exp
                             collapse-label
                           (format expand-format eff-count))
                         :size 11.5 :weight 'medium
                         :color (egaf-ui--tok st :text-secondary)
                         :ellipsis nil)))))
    (egaf-vstack :key (or key id 'egaf-ui-fold-strip) :id id
                 :width 'fill :gap 8.0
      (when (or title header-left header-right toggle-node)
        (egaf-hstack :width 'fill :justify 'between :align 'center :gap 10.0
          (egaf-hstack :gap 8.0 :align 'center :flex 1.0 :overflow 'hidden
            (when title
              (egaf-text (if count (format "%s (%d)" title eff-count) title)
                         :size 15.0 :weight 'bold
                         :color (or title-color (egaf-ui--tok st :text))
                         :ellipsis nil))
            header-left)
          (egaf-hstack :gap 8.0 :align 'center :flex-shrink 0.0
            header-right
            toggle-node)))
      (egaf-hstack :id shelf-id :width 'fill :gap cg :row-gap rg
                   :wrap t :align 'start
        (cl-loop for it in vis-items
                 for idx from 0
                 collect (if (functionp render-item)
                             (funcall render-item it idx)
                           (egaf-text (format "%s" it) :size 12.0)))))))

;;;; Declarative Settings Sections & Rows

(defun egaf-ui--control-layout-metrics (node)
  "Return `(MULTI-ROW-P . EST-MIN-WIDTH)' for preference control NODE."
  (cond
   ((null node) '(nil . 0.0))
   ((not (egaf-node-p node)) '(nil . 0.0))
   (t
    (let* ((ntype (egaf-node-type node))
           (props (egaf-node-props node))
           (dir (plist-get props :direction))
           (kids (delq nil (egaf-node-children node)))
           (cprops (plist-get props :comp-props))
           (ew (or (plist-get props :width)
                   (and (consp cprops) (plist-get cprops :width))))
           (pad (plist-get props :padding))
           (pad-x (cond ((numberp pad) (* 2.0 (float pad)))
                        ((and (consp pad) (= (length pad) 2))
                         (* 2.0 (float (or (nth 1 pad) 0.0))))
                        ((and (consp pad) (>= (length pad) 4))
                         (+ (float (or (nth 1 pad) 0.0))
                            (float (or (nth 3 pad) 0.0))))
                        (t 0.0))))
      (cond
       ((eq ntype 'text)
        (let* ((s (or (plist-get props :text) ""))
               (fsz (float (or (plist-get props :size) 11.5))))
          (cons nil (+ pad-x (* (string-width s) fsz 0.62)))))
       ((memq ntype '(icon shape image))
        (let ((sz (or (and (numberp ew) ew)
                      (plist-get props :size)
                      16.0)))
          (cons nil (+ pad-x (float sz)))))
       ((numberp ew)
        (cons nil (float ew)))
       ((eq ntype 'component)
        (cons nil (+ pad-x 180.0)))
       ((and (eq ntype 'box) (memq dir '(column column-reverse)))
        (let ((max-w 0.0)
              (sub-multi (> (length kids) 1)))
          (dolist (k kids)
            (let ((m (egaf-ui--control-layout-metrics k)))
              (when (car m) (setq sub-multi t))
              (setq max-w (max max-w (cdr m)))))
          (cons sub-multi (+ pad-x max-w))))
       ((consp kids)
        (let ((gap (float (or (plist-get props :gap)
                              (plist-get props :col-gap)
                              0.0)))
              (sum-w 0.0)
              (sub-multi nil))
          (dolist (k kids)
            (let ((m (egaf-ui--control-layout-metrics k)))
              (when (car m) (setq sub-multi t))
              (setq sum-w (+ sum-w (cdr m)))))
          (cons sub-multi
                (+ pad-x sum-w (* gap (max 0 (1- (length kids))))))))
       (t
        (cons nil (max 40.0 pad-x))))))))

(defun egaf-ui--normalize-stacked-control (node)
  "Normalize right-aligned control NODE to flush-left when stacked vertically."
  (if (not (and (egaf-node-p node)
                (eq (egaf-node-type node) 'box)))
      node
    (let* ((props (copy-sequence (egaf-node-props node)))
           (dir (plist-get props :direction))
           (col-p (memq dir '(column column-reverse)))
           (had-max-w (numberp (plist-get props :max-width)))
           (kids (egaf-node-children node)))
      (when had-max-w
        (setq props (plist-put props :max-width nil))
        (when (null (plist-get props :width))
          (setq props (plist-put props :width 'fill))))
      (when (and col-p (eq (plist-get props :align) 'end))
        (setq props (plist-put props :align 'start)))
      (when (and (not col-p) (eq (plist-get props :justify) 'end))
        (setq props (plist-put props :justify 'start)))
      (egaf--node-make
       :type (egaf-node-type node)
       :key (egaf-node-key node)
       :id (egaf-node-id node)
       :props props
       :children (if col-p
                     (mapcar #'egaf-ui--normalize-stacked-control kids)
                   kids)))))

(defun egaf-ui-settings-section (title &rest args)
  "Create a grouped preferences card titled TITLE with setting rows in ARGS."
  (let* ((split (egaf--split-props-and-children args))
         (props (car split))
         (rows (egaf--flatten-children (cdr split)))
         (st (egaf-ui--st (plist-get props :style)))
         (vw (float (or (car (egaf-use-viewport)) 1280.0)))
         (sub (plist-get props :subtitle))
         (right (plist-get props :right))
         (right-w (if right (cdr (egaf-ui--control-layout-metrics right)) 0.0))
         (card-w (min 880.0 (max 260.0 (- vw 32.0))))
         (stack-hdr-p (and right (or (< vw 640.0) (> right-w (* 0.48 card-w)))))
         (rad (min 8.0 (float (or (egaf-ui--tok st :radius-card) 8.0)))))
    (egaf-vstack
     :key (plist-get props :key) :id (plist-get props :id)
     :width 'fill :gap 6.0
     (if stack-hdr-p
         (egaf-vstack :width 'fill :padding '(0 2) :gap 6.0
           (egaf-vstack :width 'fill :gap 2.0
             (egaf-text title :size 13.0 :weight 'bold :color (egaf-ui--tok st :text))
             (when sub
               (egaf-text sub :size 11.0 :color (egaf-ui--tok st :text-muted) :wrap t)))
           (egaf-ui--normalize-stacked-control right))
       (egaf-hstack :width 'fill :padding '(0 2) :justify 'between :align 'end :gap 10.0
         (egaf-vstack :gap 2.0 :flex 1.0 :min-width 180.0
           (egaf-text title :size 13.0 :weight 'bold :color (egaf-ui--tok st :text))
           (when sub
             (egaf-text sub :size 11.0 :color (egaf-ui--tok st :text-muted) :wrap t)))
         right))
     (egaf-vstack
      :width 'fill :radius rad :overflow 'hidden
      :bg (egaf-ui--tok st :surface)
      :border (list 1.0 (egaf-ui--tok st :border))
      (cl-loop for r in rows
               for idx from 0
               append (if (> idx 0)
                          (list (egaf-divider :color (egaf-ui--tok st :border-subtle)) r)
                        (list r)))))))

(cl-defun egaf-ui-settings-row (label control &key description badge key id style)
  "Create an adaptive horizontal/stacked preference row with LABEL and CONTROL.
Automatically stacks CONTROL below LABEL + DESCRIPTION whenever CONTROL is a
multi-row group or its natural width would leave less than `280dp' for text,
preventing narrow vertical text columns at any split-window width."
  (let* ((st (egaf-ui--st style))
         (vw (float (or (car (egaf-use-viewport)) 1280.0)))
         (row-inner-w (min 848.0 (max 240.0 (- vw 48.0))))
         (m (egaf-ui--control-layout-metrics control))
         (multi-row-p (car m))
         (ctrl-w (cdr m))
         (stack-p (or (< vw 560.0)
                      multi-row-p
                      (> ctrl-w (max 150.0 (- row-inner-w 280.0))))))
    (if stack-p
        (egaf-vstack :key key :id id :width 'fill :padding '(11 16) :gap 8.5
          (egaf-vstack :width 'fill :gap 2.5
            (egaf-hstack :gap 7.0 :align 'center :wrap t
              (egaf-text label :size 12.5 :weight 'medium :color (egaf-ui--tok st :text))
              (when badge (egaf-ui-badge badge :size 'xs :style st)))
            (when description
              (egaf-text description :size 11.0 :color (egaf-ui--tok st :text-muted) :wrap t)))
          (egaf-ui--normalize-stacked-control control))
      (egaf-hstack :key key :id id :width 'fill :padding '(11 16) :gap 16.0
                   :align 'center :justify 'between
        (egaf-vstack :flex 1.0 :min-width 200.0 :gap 2.5
          (egaf-hstack :gap 7.0 :align 'center :wrap t
            (egaf-text label :size 12.5 :weight 'medium :color (egaf-ui--tok st :text))
            (when badge (egaf-ui-badge badge :size 'xs :style st)))
          (when description
            (egaf-text description :size 11.0 :color (egaf-ui--tok st :text-muted) :wrap t)))
        (egaf-box :flex-shrink 0.0 :align 'end :justify 'center
          control)))))

;;;; Dual-Handle Trim / Interval Range Slider (`egaf-ui-range-slider')

(egaf-defcomponent egaf-ui-range-slider (&key start end bind
                                              (min 0.0) (max 100.0)
                                              (min-span 0.0) step playhead
                                              label format-fn
                                              width flex (height 24.0)
                                              (track-height 6.0) (thumb-size 14.0)
                                              fill-color track-color thumb-color
                                              playhead-color
                                              on-change on-commit
                                              dom-ignore key id style)
  "Dual-handle range/trim slider binding `(START . END)' between MIN and MAX.
Supports dragging either endpoint handle or panning the highlighted interval,
plus an optional live PLAYHEAD marker line."
  (let* ((st (egaf-ui--st style))
         (eff-bind (egaf-ui--resolve-bind bind))
         (lo (float (or min 0.0)))
         (hi (max (+ lo 0.001) (float (or max 100.0))))
         (span-total (- hi lo))
         (min-d (max 0.0 (min span-total (float (or min-span 0.0)))))
         (bound-pair (and eff-bind (egaf-ui--bind-read eff-bind nil)))
         (raw-s (float (or (and (consp bound-pair) (car bound-pair)) start lo)))
         (raw-e (float (or (and (consp bound-pair) (cdr bound-pair)) end hi)))
         (cur-s (max lo (min (- hi min-d) (min raw-s raw-e))))
         (cur-e (max (+ cur-s min-d) (min hi (max raw-s raw-e))))
         (frac-s (/ (- cur-s lo) span-total))
         (frac-e (/ (- cur-e lo) span-total))
         (frac-w (max 0.004 (- frac-e frac-s)))
         (drag-sig (egaf-use-signal :drag nil))
         (h (float height))
         (th (float track-height))
         (ts (float thumb-size))
         (rad (float (or (egaf-ui--tok st :radius-toggle) 999.0)))
         (accent (or fill-color (egaf-ui--tok st :accent)))
         (tbg (or track-color (egaf-ui--tok st :surface-2)))
         (kbg (or thumb-color "#ffffff"))
         (pcol (or playhead-color (egaf-ui--tok st :warning) accent))
         (num-fnt (egaf-ui--num-font st))
         (fmt (or format-fn
                  (lambda (v)
                    (if (and step (integerp step))
                        (format "%d" (round v))
                      (format "%.1f" v)))))
         (snap-val
          (lambda (raw)
            (let ((snapped (if (and (numberp step) (> step 0))
                               (* (round (/ raw (float step))) (float step))
                             raw)))
              (max lo (min hi snapped)))))
         (emit-pair
          (lambda (ns ne commit-p)
            (let ((pair (cons ns ne)))
              (egaf-ui--bind-write eff-bind on-change pair)
              (when (and commit-p (functionp on-commit))
                (funcall on-commit pair)))))
         (pick-mode
          (lambda (f)
            (let ((ds (abs (- f frac-s)))
                  (de (abs (- f frac-e))))
              (cond
               ((<= ds 0.045) (list 'start cur-s cur-e f))
               ((<= de 0.045) (list 'end cur-s cur-e f))
               ((and (> f frac-s) (< f frac-e) (> (- frac-e frac-s) 0.08))
                (list 'pan cur-s cur-e f))
               ((<= ds de) (list 'start cur-s cur-e f))
               (t (list 'end cur-s cur-e f))))))
         (apply-frac
          (lambda (f mode-info commit-p)
            (let* ((mode (car mode-info))
                   (base-s (nth 1 mode-info))
                   (base-e (nth 2 mode-info))
                   (f0 (nth 3 mode-info))
                   (v (funcall snap-val (+ lo (* f span-total)))))
              (pcase mode
                ('start
                 (let ((ns (max lo (min (- base-e min-d) v))))
                   (funcall emit-pair ns base-e commit-p)))
                ('end
                 (let ((ne (min hi (max (+ base-s min-d) v))))
                   (funcall emit-pair base-s ne commit-p)))
                ('pan
                 (let* ((len (- base-e base-s))
                        (delta (* (- f f0) span-total))
                        (ns (funcall snap-val (max lo (min (- hi len) (+ base-s delta)))))
                        (ne (min hi (+ ns len))))
                   (funcall emit-pair ns ne commit-p))))))))
    (egaf-vstack :key (or key id 'egaf-ui-range-slider)
                 :width (or width 'fill) :flex flex :gap 5.0
                 :dom-ignore dom-ignore
      (when label
        (egaf-hstack :width 'fill :justify 'between :align 'center
          (egaf-text label :size 12.0 :weight 'medium
                     :color (egaf-ui--tok st :text-secondary))
          (egaf-text (format "%s .. %s" (funcall fmt cur-s) (funcall fmt cur-e))
                     :size 11.5 :font num-fnt :color accent :ellipsis nil)))
      (egaf-zstack
       :id id :width 'fill :height h :align 'start :justify 'center
       :cursor 'hand :focusable t
       :on-pointer-down
       (lambda (ev)
         (let ((f (max 0.0 (min 1.0 (float (or (plist-get ev :fraction-x) 0.0))))))
           (egaf-sig-set drag-sig (funcall pick-mode f))))
       :on-click
       (lambda (ev)
         (let* ((f (max 0.0 (min 1.0 (float (or (plist-get ev :fraction-x) 0.0)))))
                (info (or (egaf-sig-peek drag-sig) (funcall pick-mode f))))
           (unless (eq (car info) 'pan)
             (funcall apply-frac f info t))
           (egaf-sig-set drag-sig nil)))
       :on-drag
       (lambda (ev)
         (let* ((f (max 0.0 (min 1.0 (float (or (plist-get ev :fraction-x) 0.0)))))
                (phase (plist-get ev :phase))
                (info (if (or (eq phase 'start) (null (egaf-sig-peek drag-sig)))
                          (let ((m (funcall pick-mode f)))
                            (egaf-sig-set drag-sig m)
                            m)
                        (egaf-sig-peek drag-sig))))
           (funcall apply-frac f info (eq phase 'end))
           (when (eq phase 'end)
             (egaf-sig-set drag-sig nil))))
       (egaf-box :width 'fill :height th :radius rad :bg tbg
                 :pointer-events 'none)
       (egaf-box :position 'absolute
                 :left (list :ratio frac-s)
                 :top (* 0.5 (- h th))
                 :width (list :ratio frac-w)
                 :height th :radius rad
                 :bg accent :pointer-events 'none)
       (when (numberp playhead)
         (let ((pf (max 0.0 (min 1.0 (/ (- (float playhead) lo) span-total)))))
           (egaf-box :position 'absolute
                     :left (list :calc '- (list :ratio pf) 1.0)
                     :top 2.0 :width 2.0 :height (max 4.0 (- h 4.0))
                     :radius 1.0 :bg pcol :pointer-events 'none)))
       (egaf-box :position 'absolute
                 :left (list :calc '- (list :ratio frac-s) (* frac-s ts))
                 :top (max 0.0 (* 0.5 (- h ts)))
                 :width ts :height ts :radius rad
                 :bg kbg :border accent :border-width 2.0
                 :pointer-events 'none)
       (egaf-box :position 'absolute
                 :left (list :calc '- (list :ratio frac-e) (* frac-e ts))
                 :top (max 0.0 (* 0.5 (- h ts)))
                 :width ts :height ts :radius rad
                 :bg kbg :border accent :border-width 2.0
                 :pointer-events 'none)))))

;;;; Color & Gradient Swatch Preset Picker (`egaf-ui-swatch-picker')

(egaf-defcomponent egaf-ui-swatch-picker (&key items bind value
                                               (swatch-size 28.0) (gap 8.0)
                                               (radius 7.0) show-label
                                               on-change key id style)
  "Render a wrapping grid of solid or gradient preset swatches (`:bind').
Each item in ITEMS is `(ID LABEL FILL)' or `(:id ID :label L :fill F)'."
  (let* ((st (egaf-ui--st style))
         (eff-bind (egaf-ui--resolve-bind bind))
         (cur (egaf-ui--bind-read eff-bind value))
         (sz (float swatch-size))
         (rad (float radius))
         (accent (egaf-ui--tok st :accent)))
    (egaf-hstack :key (or key id 'egaf-ui-swatch-picker) :id id
                 :width 'fill :gap (float gap) :row-gap (float gap)
                 :wrap t :align 'center
      (cl-loop
       for it in items
       for idx from 0
       for pl-p = (and (consp it) (keywordp (car it)))
       for sid = (if pl-p (plist-get it :id) (car-safe it))
       for lbl = (if pl-p (or (plist-get it :label) (format "%s" sid))
                   (or (nth 1 it) (format "%s" sid)))
       for fill = (if pl-p (plist-get it :fill) (nth 2 it))
       for active-p = (equal sid cur)
       for sw-id = (when (and id (symbolp id))
                     (intern (format "%s-%s" id sid)))
       collect
       (let ((target-id sid))
         (egaf-vstack :key (format "sw-%s-%d" sid idx)
                      :gap 3.0 :align 'center :cursor 'hand
                      :tooltip lbl
                      :on-click (lambda (_ev)
                                  (egaf-ui--bind-write eff-bind on-change target-id))
           (egaf-zstack
            :id sw-id
            :width sz :height sz :radius rad
            :align 'center :justify 'center
            :bg (or fill (egaf-ui--tok st :surface-2))
            :border (if active-p accent (egaf-ui--tok st :border))
            :border-width (if active-p 2.0 1.0)
            :ring (when active-p (list 2.0 (egaf-color-alpha accent 0.28)))
            (when active-p
              (egaf-box :width 14.0 :height 14.0 :radius 999.0
                        :align 'center :justify 'center
                        :bg "#00000066"
                (egaf-icon 'check :size 9.5 :color "#ffffff"))))
           (when show-label
             (egaf-text lbl :size 10.5
                        :weight (if active-p 'bold 'normal)
                        :color (if active-p
                                   (egaf-ui--tok st :text)
                                 (egaf-ui--tok st :text-muted))
                        :ellipsis t :max-width (+ sz 18.0)))))))))

;;;; Multi-Track Non-Linear Timeline Engine (`egaf-ui-timeline')

(defun egaf-ui--timeline-ruler-step (win-span)
  "Choose clean major tick spacing in seconds for visible WIN-SPAN."
  (cond
   ((<= win-span 4.0)   0.5)
   ((<= win-span 10.0)  1.0)
   ((<= win-span 24.0)  2.0)
   ((<= win-span 60.0)  5.0)
   ((<= win-span 150.0) 10.0)
   ((<= win-span 360.0) 30.0)
   (t                   60.0)))

(egaf-defcomponent egaf-ui-timeline (&key (duration 10.0) (playhead 0.0) bind
                                          (zoom 1.0) scroll-sec
                                          in-point out-point markers
                                          snap-points (snap-tolerance 0.16)
                                          tracks selected-id
                                          (header-width 96.0) (ruler-height 22.0)
                                          (track-gap 4.0)
                                          format-time (show-hover-line t)
                                          on-seek on-select on-item-context-menu
                                          on-item-drag on-marker-click
                                          on-scroll-sec
                                          dom-ignore key id ruler-id body-id style)
  "Multi-track non-linear timeline with zoomed windowing and isolated scrub.
TRACKS is a list of track plists:
  `(:id ID :title STR :icon SYM :kind clips|waveform|keyframes|markers
    :height PX :color HEX :items (...) :bins [...] :silences ((S . E)))'
Optional IN-POINT / OUT-POINT highlight an active sub-range on the ruler,
MARKERS renders chapter pins `((:id ID :sec SEC :label L))', SNAP-POINTS
magnetically snaps dragged edges within SNAP-TOLERANCE seconds, and
ON-ITEM-DRAG `(lambda (entry track-id mode new-start new-end phase))' enables
direct mouse drag-move and left/right edge trimming on timeline bars."
  (let* ((st (egaf-ui--st style))
         (eff-bind (egaf-ui--resolve-bind bind))
         (dur (max 0.5 (float (or duration 10.0))))
         (cur (max 0.0 (min dur (float (or (egaf-ui--bind-read eff-bind playhead) 0.0)))))
         (zm (max 1.0 (min 16.0 (float (or zoom 1.0)))))
         (win-span (/ dur zm))
         (pan-sig (egaf-use-signal :pan nil))
         (drag-sig (egaf-use-signal :item-drag nil))
         (snap-sig (egaf-use-signal :snap-sec nil))
         (active-snap (egaf-sig-get snap-sig))
         (snap-tol (/ (max 0.02 (float (or snap-tolerance 0.16))) (sqrt zm)))
         (eff-scroll (or scroll-sec (egaf-sig-get pan-sig)))
         (win-start (if (and (> zm 1.001) (numberp eff-scroll))
                        (max 0.0 (min (- dur win-span) (float eff-scroll)))
                      (max 0.0 (min (- dur win-span) (- cur (* 0.5 win-span))))))
         (win-end (+ win-start win-span))
         (hov-sig (egaf-use-signal :hov nil))
         (hov-f (egaf-sig-get hov-sig))
         (hw (max 0.0 (float (or header-width 96.0))))
         (rh (max 18.0 (float (or ruler-height 22.0))))
         (tg (max 0.0 (float (or track-gap 4.0))))
         (accent (egaf-ui--tok st :accent))
         (num-fnt (egaf-ui--num-font st))
         (fmt (or format-time
                  (lambda (sec)
                    (let* ((s (max 0.0 (float (or sec 0.0))))
                           (m (floor (/ s 60.0)))
                           (rem (- s (* m 60.0))))
                      (if (< win-span 20.0)
                          (format "%02d:%04.1f" m rem)
                        (format "%02d:%02d" m (floor rem)))))))
         (sec->frac
          (lambda (sec)
            (/ (- (float sec) win-start) (max 0.001 win-span))))
         (frac->sec
          (lambda (f)
            (max 0.0 (min dur (+ win-start (* (max 0.0 (min 1.0 (float f))) win-span))))))
         (seek-ev
          (lambda (ev)
            (let* ((f (float (or (plist-get ev :fraction-x) 0.0)))
                   (target (funcall frac->sec f)))
              (egaf-ui--bind-write eff-bind on-seek target)
              (when (and eff-bind (functionp on-seek))
                (funcall on-seek target)))))
         (on-move-ev
          (when show-hover-line
            (lambda (ev)
              (let ((f (plist-get ev :fraction-x)))
                (when (numberp f)
                  (let ((q (/ (float (round (* (max 0.0 (min 1.0 f)) 250.0))) 250.0)))
                    (unless (equal q (egaf-sig-peek hov-sig))
                      (egaf-sig-set hov-sig q))))))))
         (on-leave-ev
          (when show-hover-line
            (lambda (ev)
              (when (and (eq (plist-get ev :type) 'hover-leave)
                         (egaf-sig-peek hov-sig))
                (egaf-sig-set hov-sig nil)))))
         (step (egaf-ui--timeline-ruler-step win-span))
         (first-tick (* (ceiling (/ win-start step)) step))
         (play-frac (funcall sec->frac cur))
         (play-vis-p (and (>= play-frac -0.005) (<= play-frac 1.005)))
         (total-lane-h
          (+ rh
             (cl-loop for tr in tracks
                      sum (+ tg (float (or (plist-get tr :height) 38.0)))))))
    (egaf-hstack
     :key (or key id 'egaf-ui-timeline) :id id
     :width 'fill :align 'stretch :dom-ignore dom-ignore
     :bg (egaf-ui--tok st :surface)
     :border-top (list 1.0 (egaf-ui--tok st :border))
     ;; Left fixed track headers column
     (when (> hw 0.0)
       (egaf-vstack :width hw :flex-shrink 0.0
                    :bg (egaf-ui--tok st :surface-chrome)
                    :border-right (list 1.0 (egaf-ui--tok st :border))
         (egaf-hstack :width 'fill :height rh :padding '(0 8)
                      :align 'center :justify 'between
                      :border-bottom (list 1.0 (egaf-ui--tok st :border-subtle))
           (egaf-text (funcall fmt cur)
                      :size 10.5 :font num-fnt :weight 'bold
                      :color accent :ellipsis nil))
         (cl-loop
          for tr in tracks
          for tidx from 0
          for th = (float (or (plist-get tr :height) 38.0))
          for ttitle = (or (plist-get tr :title) (format "Track %d" (1+ tidx)))
          for ticon = (plist-get tr :icon)
          for tcol = (or (plist-get tr :color) (egaf-ui--tok st :text-secondary))
          collect
          (egaf-hstack :key (format "tl-hdr-%d" tidx)
                       :width 'fill :height (+ th tg) :padding '(0 8) :gap 6.0
                       :align 'center
                       :border-bottom (list 1.0 (egaf-ui--tok st :border-subtle))
            (when ticon
              (egaf-icon ticon :size 12.0 :color tcol))
            (egaf-text ttitle :size 11.0 :weight 'medium
                       :color (egaf-ui--tok st :text-secondary)
                       :ellipsis t)))))
     ;; Right interactive time canvas (ruler + stacked lanes + playhead overlay)
     (egaf-zstack
      :id (or body-id (and (symbolp id) (intern (format "%s-canvas" id))))
      :flex 1.0 :height total-lane-h :overflow 'hidden
      :cursor 'hand
      :on-pointer-move on-move-ev
      :on-hover on-leave-ev
      :on-click seek-ev
      :on-drag seek-ev
      :on-wheel
      (when (> zm 1.001)
        (lambda (ev)
          (let* ((dx (float (or (plist-get ev :dx) 0.0)))
                 (dy (float (or (plist-get ev :dy) 0.0)))
                 (delta (if (> (abs dx) 0.01) dx dy)))
            (when (> (abs delta) 0.01)
              (let ((next-s (max 0.0 (min (- dur win-span)
                                          (+ win-start (* delta 0.015 win-span))))))
                (egaf-sig-set pan-sig next-s)
                (when (functionp on-scroll-sec)
                  (funcall on-scroll-sec next-s)))))))
      (egaf-vstack :width 'fill :height total-lane-h :gap 0.0
        ;; 1. Time Ruler (with optional In/Out range bracket & Chapter Markers)
        (egaf-zstack
         :id (or ruler-id (and (symbolp id) (intern (format "%s-ruler" id))))
         :width 'fill :height rh
         :bg (egaf-ui--tok st :surface-chrome)
         :border-bottom (list 1.0 (egaf-ui--tok st :border-subtle))
         (when (or (numberp in-point) (numberp out-point))
           (let* ((rs (max win-start (float (or in-point 0.0))))
                  (re (min win-end (float (or out-point dur)))))
             (when (> re (+ rs 0.01))
               (egaf-box :position 'absolute
                         :left (list :ratio (max 0.0 (funcall sec->frac rs)))
                         :top 0.0
                         :width (list :ratio (min 1.0 (/ (- re rs) win-span)))
                         :height rh
                         :bg (egaf-color-alpha accent 0.16)
                         :border-left (when (and (numberp in-point) (>= in-point win-start))
                                        (list 2.0 accent))
                         :border-right (when (and (numberp out-point) (<= out-point win-end))
                                         (list 2.0 accent))
                         :pointer-events 'none))))
         (cl-loop
          for tick = first-tick then (+ tick step)
          while (<= tick (+ win-end 0.0001))
          for tf = (funcall sec->frac tick)
          when (and (>= tf 0.0) (<= tf 0.985))
          collect
          (egaf-hstack :key (format "tk-%.2f" tick)
                       :position 'absolute
                       :left (list :ratio tf) :top 0.0 :height rh
                       :gap 3.0 :align 'end :padding '(0 0 3 0)
                       :pointer-events 'none
            (egaf-box :width 1.0 :height 8.0 :bg (egaf-ui--tok st :border-strong))
            (egaf-text (funcall fmt tick) :size 9.5 :font num-fnt
                       :color (egaf-ui--tok st :text-muted) :ellipsis nil)))
         (cl-loop
          for mk in markers
          for midx from 0
          for msec0 = (float (or (plist-get mk :sec) (plist-get mk :start) 0.0))
          for mf = (funcall sec->frac msec0)
          when (and (>= mf 0.0) (<= mf 0.995))
          collect
          (let* ((midx midx)
                 (mref mk)
                 (msec msec0)
                 (mf mf)
                 (right-side-p (> mf 0.70))
                 (mlbl (or (plist-get mref :label) (format "M%d" (1+ midx))))
                 (mcol (or (plist-get mref :color) (egaf-ui--tok st :warning) accent)))
            (egaf-hstack :key (format "mk-%d" midx)
                         :id (when (and (symbolp id) (plist-get mref :id))
                               (intern (format "%s-marker-%s" id (plist-get mref :id))))
                         :position 'absolute
                         :left (unless right-side-p (list :ratio mf))
                         :right (when right-side-p
                                  (list :ratio (max 0.0 (- 1.0 mf))))
                         :top 1.0 :height (- rh 3.0)
                         :padding '(0 5) :gap 2.0 :radius 3.0 :align 'center
                         :cursor 'hand
                         :bg (egaf-ui--tok st :surface-elevated)
                         :border (list 1.0 (egaf-color-alpha mcol 0.55))
                         :border-left (unless right-side-p (list 2.5 mcol))
                         :border-right (when right-side-p (list 2.5 mcol))
                         :tooltip (format "%s @ %s" mlbl (funcall fmt msec))
                         :on-click
                         (lambda (ev)
                           (egaf-stop-propagation ev)
                           (egaf-ui--bind-write eff-bind on-seek msec)
                           (when (functionp on-marker-click)
                             (funcall on-marker-click mref)))
              (egaf-text mlbl :size 9.0 :weight 'bold :color (egaf-ui--tok st :text)
                         :ellipsis t :max-width 84.0)))))
        ;; 2. Track Lanes
        (cl-loop
         for tr in tracks
         for tidx from 0
         for tid = (or (plist-get tr :id) tidx)
         for kind = (or (plist-get tr :kind) 'clips)
         for th = (float (or (plist-get tr :height) 38.0))
         for tcol = (or (plist-get tr :color) accent)
         for items = (plist-get tr :items)
         collect
         (egaf-zstack
          :key (format "tl-lane-%s-%d" tid tidx)
          :width 'fill :height (+ th tg)
          :bg (if (= (mod tidx 2) 0)
                  (egaf-ui--tok st :surface)
                (egaf-ui--tok st :bg-subtle))
          :border-bottom (list 1.0 (egaf-ui--tok st :border-subtle))
          (pcase kind
            ('waveform
             (let* ((bvec (vconcat (plist-get tr :bins)))
                    (nb (length bvec))
                    (i0 (if (> nb 0) (max 0 (floor (* (/ win-start dur) nb))) 0))
                    (i1 (if (> nb 0) (min nb (max (1+ i0) (ceiling (* (/ win-end dur) nb)))) 0))
                    (silences (plist-get tr :silences)))
               (list
                (cl-loop
                 for sil in silences
                 for sidx from 0
                 for ss = (max win-start (float (or (car-safe sil) 0.0)))
                 for se = (min win-end (float (or (cdr-safe sil) 0.0)))
                 when (> se (+ ss 0.02))
                 collect
                 (egaf-box :key (format "sil-%d" sidx)
                           :position 'absolute
                           :left (list :ratio (funcall sec->frac ss))
                           :top 2.0
                           :width (list :ratio (/ (- se ss) win-span))
                           :height th :radius 3.0
                           :bg (egaf-color-alpha (egaf-ui--tok st :danger) 0.10)
                           :pointer-events 'none))
                (when (> i1 i0)
                  (egaf-hstack :width 'fill :height (+ th tg) :padding '(4 2)
                               :gap 1.5 :align 'center :justify 'between
                               :pointer-events 'none
                    (cl-loop
                     for bi from i0 below i1
                     for amp = (max 0.10 (min 1.0 (float (or (aref bvec bi) 0.15))))
                     for bsec = (* (/ (+ (float bi) 0.5) (float nb)) dur)
                     for played-p = (<= bsec cur)
                     for bh = (max 3.0 (* (- th 6.0) amp))
                     collect
                     (egaf-box :key (format "wb-%d" bi)
                               :flex 1.0 :height bh :radius 999.0
                               :bg (if played-p
                                       (egaf-color-alpha tcol 0.85)
                                     (egaf-color-alpha (egaf-ui--tok st :text) 0.22)))))))))
            (_
             (cl-loop
              for entry in items
              for iidx from 0
              for iid = (or (plist-get entry :id) (format "%s-%d" tid iidx))
              for is0-raw = (float (or (plist-get entry :start) 0.0))
              for ie0-raw = (float (or (plist-get entry :end) (+ is0-raw 1.0)))
              for vs-raw = (max win-start is0-raw)
              for ve-raw = (min win-end ie0-raw)
              when (> ve-raw (+ vs-raw 0.01))
              collect
              (let* ((is0 is0-raw)
                     (ie0 ie0-raw)
                     (vs vs-raw)
                     (ve ve-raw)
                     (lf (max 0.0 (funcall sec->frac vs)))
                     (wf (max 0.008 (min (- 1.0 lf) (/ (- ve vs) win-span))))
                     (sel-p (and selected-id (equal iid selected-id)))
                     (muted-p (plist-get entry :muted))
                     (icol (or (plist-get entry :color) tcol))
                     (thumb (plist-get entry :thumb))
                     (lbl (or (plist-get entry :label) ""))
                     (sub (plist-get entry :sublabel))
                     (bdg (plist-get entry :badge))
                     (dom-id (or (plist-get entry :dom-id)
                                 (and (symbolp id) (symbolp iid)
                                      (intern (format "%s-item-%s" id iid)))))
                     (item-ref entry)
                     (track-ref tid))
                (egaf-zstack
                 :key (format "it-%s-%d" iid iidx)
                 :id dom-id
                 :position 'absolute
                 :left (list :ratio lf)
                 :top (* 0.5 tg)
                 :width (list :ratio wf)
                 :height th
                 :radius (if (eq kind 'keyframes) 999.0 6.0)
                 :overflow 'hidden :cursor 'hand
                 :opacity (if muted-p 0.38 1.0)
                 :bg (if sel-p
                         (egaf-color-alpha icol 0.30)
                       (egaf-color-alpha icol (if (eq kind 'clips) 0.20 0.16)))
                 :border (if sel-p icol (egaf-color-alpha icol 0.48))
                 :border-width (if sel-p 1.8 1.0)
                 :tooltip (or (plist-get entry :tooltip)
                              (format "%s (%s - %s)" lbl (funcall fmt is0) (funcall fmt ie0)))
                 :on-click
                 (lambda (ev)
                   (egaf-stop-propagation ev)
                   (when (functionp on-select)
                     (funcall on-select item-ref track-ref)))
                 :on-pointer-down
                 (when (and (functionp on-item-drag)
                            (not (plist-get entry :locked)))
                   (lambda (ev)
                     (egaf-stop-propagation ev)
                     (let* ((ifrac (float (or (plist-get ev :fraction-x) 0.5)))
                            (gx (float (or (plist-get ev :x) 0.0)))
                            (mode (cond ((<= ifrac 0.12) 'trim-start)
                                        ((>= ifrac 0.88) 'trim-end)
                                        (t 'move))))
                       (egaf-sig-set drag-sig
                                     (list mode is0 ie0 gx
                                           (max 12.0 (float (or (nth 2 (plist-get ev :rect)) 80.0)))
                                           (- ve vs))))))
                 :on-drag
                 (when (and (functionp on-item-drag)
                            (not (plist-get entry :locked)))
                   (lambda (ev)
                     (egaf-stop-propagation ev)
                     (let* ((phase (or (plist-get ev :phase) 'move))
                            (gx (float (or (plist-get ev :x) 0.0)))
                            (ifrac (float (or (plist-get ev :fraction-x) 0.5)))
                            (info (or (egaf-sig-peek drag-sig)
                                      (let ((m (list (cond ((<= ifrac 0.12) 'trim-start)
                                                           ((>= ifrac 0.88) 'trim-end)
                                                           (t 'move))
                                                     is0 ie0 gx 80.0 (- ve vs))))
                                        (egaf-sig-set drag-sig m)
                                        m)))
                            (mode (nth 0 info))
                            (s0 (nth 1 info))
                            (e0 (nth 2 info))
                            (x0 (nth 3 info))
                            (px-w (max 12.0 (float (nth 4 info))))
                            (sec-w (max 0.05 (float (nth 5 info))))
                            (dsec (* (/ (- gx x0) px-w) sec-w))
                            (min-len 0.25)
                            (ns s0)
                            (ne e0)
                            (snapped-at nil)
                            (find-snap
                             (lambda (cand)
                               (let ((best nil)
                                     (best-d snap-tol))
                                 (dolist (sp snap-points)
                                   (when (numberp sp)
                                     (let ((d (abs (- (float sp) cand))))
                                       (when (<= d best-d)
                                         (setq best-d d
                                               best (float sp))))))
                                 best))))
                       (pcase mode
                         ('trim-start
                          (setq ns (max 0.0 (min (- e0 min-len) (+ s0 dsec))))
                          (when-let* ((sp (funcall find-snap ns)))
                            (when (<= sp (- e0 min-len))
                              (setq ns sp snapped-at sp))))
                         ('trim-end
                          (setq ne (min dur (max (+ s0 min-len) (+ e0 dsec))))
                          (when-let* ((sp (funcall find-snap ne)))
                            (when (>= sp (+ s0 min-len))
                              (setq ne sp snapped-at sp))))
                         (_
                          (let ((len (- e0 s0)))
                            (setq ns (max 0.0 (min (- dur len) (+ s0 dsec)))
                                  ne (+ ns len))
                            (if-let* ((sp-s (funcall find-snap ns)))
                                (setq ns (max 0.0 (min (- dur len) sp-s))
                                      ne (+ ns len)
                                      snapped-at ns)
                              (when-let* ((sp-e (funcall find-snap ne)))
                                (setq ne (min dur (max len sp-e))
                                      ns (- ne len)
                                      snapped-at ne))))))
                       (egaf-sig-set snap-sig (unless (eq phase 'end) snapped-at))
                       (funcall on-item-drag item-ref track-ref mode ns ne phase)
                       (when (eq phase 'end)
                         (egaf-sig-set drag-sig nil)))))
                 :on-context-menu
                 (when (functionp on-item-context-menu)
                   (lambda (ev)
                     (egaf-stop-propagation ev)
                     (funcall on-item-context-menu ev item-ref track-ref)))
                 (when (and (functionp on-item-drag)
                            (not (plist-get entry :locked))
                            sel-p)
                   (list
                    (egaf-box :position 'absolute :left 1.5 :top 4.0
                              :width 2.5 :height (max 6.0 (- th 8.0)) :radius 999.0
                              :bg (egaf-color-alpha icol 0.85) :pointer-events 'none)
                    (egaf-box :position 'absolute :right 1.5 :top 4.0
                              :width 2.5 :height (max 6.0 (- th 8.0)) :radius 999.0
                              :bg (egaf-color-alpha icol 0.85) :pointer-events 'none)))
                 (when (and (stringp thumb) (not (string-empty-p thumb)))
                   (egaf-image thumb :width 'fill :height th :fit 'cover
                               :opacity 0.28 :radius 5.0 :pointer-events 'none))
                 (egaf-hstack :width 'fill :height th :padding '(0 7) :gap 5.0
                              :align 'center :justify 'between :overflow 'hidden
                              :pointer-events 'none
                   (egaf-vstack :flex 1.0 :gap 1.0 :overflow 'hidden
                     (egaf-text lbl :size 11.0 :weight (if sel-p 'bold 'medium)
                                :color (egaf-ui--tok st :text) :ellipsis t)
                     (when (and (stringp sub) (not (string-empty-p sub)))
                       (egaf-text sub :size 9.5
                                  :color (egaf-ui--tok st :text-muted) :ellipsis t)))
                   (when (and (stringp bdg) (not (string-empty-p bdg)))
                     (egaf-box :padding '(1 5) :radius 4.0
                               :bg (egaf-color-alpha icol 0.28) :flex-shrink 0.0
                       (egaf-text bdg :size 9.5 :font num-fnt :weight 'bold
                                  :color (egaf-ui--tok st :text) :ellipsis nil)))))))))))
      ;; 3. Isolated hover scrub indicator line
      (when (and show-hover-line (numberp hov-f))
        (let ((hsec (funcall frac->sec hov-f)))
          (list
           (egaf-box :position 'absolute
                     :left (list :ratio hov-f) :top 0.0
                     :width 1.0 :height total-lane-h
                     :bg (egaf-color-alpha (egaf-ui--tok st :text) 0.28)
                     :pointer-events 'none)
           (egaf-box :position 'absolute
                     :left (list :calc '- (list :ratio (min 0.90 hov-f)) 4.0)
                     :top 2.0 :padding '(1 5) :radius 4.0
                     :bg (egaf-ui--tok st :surface-elevated)
                     :border (list 1.0 (egaf-ui--tok st :border))
                     :pointer-events 'none
             (egaf-text (funcall fmt hsec) :size 9.5 :font num-fnt
                        :color (egaf-ui--tok st :text) :ellipsis nil)))))
      ;; 3b. Active Magnetic Snap Guideline
      (when (numberp active-snap)
        (let ((sf (funcall sec->frac active-snap)))
          (when (and (>= sf 0.0) (<= sf 1.0))
            (egaf-box :position 'absolute
                      :left (list :calc '- (list :ratio sf) 0.75)
                      :top 0.0 :width 1.5 :height total-lane-h
                      :bg (or (egaf-ui--tok st :warning) accent)
                      :pointer-events 'none))))
      ;; 4. Live Playhead Cursor spanning ruler + all tracks
      (when play-vis-p
        (let ((cf (max 0.0 (min 1.0 play-frac))))
          (list
           (egaf-box :position 'absolute
                     :left (list :calc '- (list :ratio cf) 1.0)
                     :top 0.0 :width 2.0 :height total-lane-h
                     :bg accent :pointer-events 'none)
           (egaf-box :position 'absolute
                     :left (list :calc '- (list :ratio cf) 5.0)
                     :top 0.0 :width 10.0 :height 10.0 :radius 3.0
                     :bg accent :pointer-events 'none)))))))))

(provide 'egaf-ui-controls)
;;; egaf-ui-controls.el ends here
