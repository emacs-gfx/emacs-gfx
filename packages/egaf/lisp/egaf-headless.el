;;; egaf-headless.el --- L4a Zero-style headless UI behavior primitives -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Zero-style behavioral primitives for EGAF (modeled on Radix UI & Headless
;; Vue).  Each component encapsulates state machines, `:model' two-way signal
;; binding, keyboard accessibility, focus trapping, pointer-capture drag, or
;; Portal anchor positioning with ZERO hardcoded colors, borders, or corners.
;;
;; Consumers supply 100% of the visual tree via `:render (lambda (state) ...)'
;; or `:slots' / children, enabling arbitrary custom design systems.

;;; Code:

(require 'cl-lib)
(require 'egaf-signal)
(require 'egaf-node)
(require 'egaf-component)
(require 'egaf-runtime)

(defun egaf--headless-read-bool (model checked)
  "Read boolean state from reactive signal MODEL or value CHECKED."
  (if (and model (egaf-signal-p model))
      (and (egaf-sig-get model) t)
    (and checked t)))

(defun egaf--headless-write-val (model on-change next)
  "Write NEXT into optional signal MODEL and invoke optional ON-CHANGE."
  (when (and model (egaf-signal-p model))
    (egaf-sig-set model next))
  (when (functionp on-change)
    (funcall on-change next))
  next)

;;;; 1. Headless Button

(egaf-defcomponent egaf-headless-button (&key disabled (focusable t)
                                              on-click render key id)
  "Zero-style interactive button tracking hover and press state.
Invokes RENDER (or `:default' slot) with `(:hovered :active :disabled)'."
  (let* ((hov-sig (egaf-use-signal :hov nil))
         (act-sig (egaf-use-signal :act nil))
         (is-dis (or disabled (egaf-use-context :disabled nil)))
         (trigger (lambda (&optional ev)
                    (unless is-dis
                      (when (functionp on-click)
                        (funcall on-click ev)))))
         (scope (list :hovered (and (not is-dis) (egaf-sig-get hov-sig))
                      :active (and (not is-dis) (egaf-sig-get act-sig))
                      :disabled is-dis
                      :trigger trigger))
         (view (if (functionp render)
                   (funcall render scope)
                 (egaf-slot :default scope))))
    (egaf-box
     :key (or key id 'hl-btn) :id id
     :no-stretch t
     :disabled is-dis
     :cursor (if is-dis 'default 'hand)
     :focusable (and focusable (not is-dis))
     :on-hover (unless is-dis
                 (lambda (ev)
                   (egaf-sig-set hov-sig (eq (plist-get ev :type) 'hover-enter))
                   (when (eq (plist-get ev :type) 'hover-leave)
                     (egaf-sig-set act-sig nil))))
     :on-pointer-down (unless is-dis (lambda (_ev) (egaf-sig-set act-sig t)))
     :on-pointer-up (unless is-dis (lambda (_ev) (egaf-sig-set act-sig nil)))
     :on-click (unless is-dis (lambda (ev) (funcall trigger ev)))
     view)))

;;;; 2. Headless Switch / Toggle

(egaf-defcomponent egaf-headless-switch (&key model checked on-change
                                              disabled (focusable t)
                                              render key id)
  "Zero-style boolean switch state machine with `:model' signal support.
Invokes RENDER (or `:default' slot) with `(:checked :hovered :toggle)'."
  (let* ((hov-sig (egaf-use-signal :hov nil))
         (act-sig (egaf-use-signal :act nil))
         (is-dis (or disabled (egaf-use-context :disabled nil)))
         (val (egaf--headless-read-bool model checked))
         (toggle (lambda (&optional _ev)
                   (unless is-dis
                     (egaf--headless-write-val model on-change (not val)))))
         (scope (list :checked val
                      :hovered (and (not is-dis) (egaf-sig-get hov-sig))
                      :active (and (not is-dis) (egaf-sig-get act-sig))
                      :disabled is-dis
                      :toggle toggle))
         (view (if (functionp render)
                   (funcall render scope)
                 (egaf-slot :default scope))))
    (egaf-box
     :key (or key id 'hl-switch) :id id
     :no-stretch t
     :disabled is-dis
     :checked val
     :cursor (if is-dis 'default 'hand)
     :focusable (and focusable (not is-dis))
     :on-hover (unless is-dis
                 (lambda (ev)
                   (egaf-sig-set hov-sig (eq (plist-get ev :type) 'hover-enter))
                   (when (eq (plist-get ev :type) 'hover-leave)
                     (egaf-sig-set act-sig nil))))
     :on-pointer-down (unless is-dis (lambda (_ev) (egaf-sig-set act-sig t)))
     :on-pointer-up (unless is-dis (lambda (_ev) (egaf-sig-set act-sig nil)))
     :on-click (unless is-dis (lambda (ev) (funcall toggle ev)))
     view)))

;;;; 3. Headless Popover (Anchor + Unclipped Portal + Dismiss)

(egaf-defcomponent egaf-headless-popover (&key open-model (placement 'bottom-start)
                                               (offset 6.0) (flip t) (z 140)
                                               trigger content key id)
  "Zero-style anchored Portal popover state machine.
TRIGGER and CONTENT (or `:trigger' / `:default' slots) receive
`(:open :toggle :close :anchor-id)'."
  (let* ((local-sig (egaf-use-signal :open nil))
         (sig (if (and open-model (egaf-signal-p open-model)) open-model local-sig))
         (open (and (egaf-sig-get sig) t))
         (anchor-id (or id (intern (format "hl-pop-%s" (or key "a")))))
         (toggle (lambda (&rest _) (egaf-sig-update sig #'not)))
         (close (lambda (&rest _) (egaf-sig-set sig nil)))
         (scope (list :open open :toggle toggle :close close :anchor-id anchor-id))
         (trig-view (if (functionp trigger)
                        (funcall trigger scope)
                      (or trigger (egaf-slot :trigger scope))))
         (body-view (when open
                      (if (functionp content)
                          (funcall content scope)
                        (or content (egaf-slot :default scope))))))
    (egaf-box
     :key (or key id 'hl-popover) :no-stretch t
     (egaf-box :id anchor-id :no-stretch t :cursor 'hand :focusable t
               :on-click (lambda (_ev) (funcall toggle))
               trig-view)
     (when (and open body-view)
       (egaf-portal
        :key (format "%s-portal" anchor-id)
        :anchor anchor-id :placement placement :offset offset :flip flip :z z
        :on-dismiss (lambda (_ev) (funcall close))
        body-view)))))

;;;; 4. Headless Select (Single-Value Dropdown Behavior)

(egaf-defcomponent egaf-headless-select (&key items model value on-change
                                              (placement 'bottom-start)
                                              render-trigger render-menu
                                              render-option key id)
  "Zero-style select dropdown over ITEMS `((VAL LABEL &rest META) ...)'.
Exposes complete visual control via RENDER-TRIGGER, RENDER-MENU, and
RENDER-OPTION."
  (let* ((open-sig (egaf-use-signal :open nil))
         (open (egaf-sig-get open-sig))
         (cur-val (if (and model (egaf-signal-p model))
                      (egaf-sig-get model)
                    value))
         (cur-item (cl-find cur-val items :key #'car :test #'equal))
         (anchor-id (or id (intern (format "hl-sel-%s" (or key "s")))))
         (close (lambda (&rest _) (egaf-sig-set open-sig nil)))
         (choose (lambda (v)
                   (egaf-sig-set open-sig nil)
                   (egaf--headless-write-val model on-change v)))
         (t-scope (list :open open :value cur-val :item cur-item
                        :toggle (lambda () (egaf-sig-update open-sig #'not))
                        :close close))
         (opt-nodes
          (when (and open (functionp render-option))
            (mapcar (lambda (it)
                      (let* ((iv (if (consp it) (car it) it))
                             (il (cond ((not (consp it)) (format "%s" it))
                                       ((consp (cdr it)) (cadr it))
                                       (t (cdr it)))))
                        (funcall render-option
                                 (list :item it
                                       :value iv
                                       :label il
                                       :selected (equal iv cur-val)
                                       :select (lambda () (funcall choose iv))))))
                    items))))
    (egaf-box
     :key (or key id 'hl-select) :no-stretch t
     (egaf-box :id anchor-id :no-stretch t :cursor 'hand :focusable t
               :on-click (lambda (_ev) (egaf-sig-update open-sig #'not))
               (if (functionp render-trigger)
                   (funcall render-trigger t-scope)
                 (egaf-slot :trigger t-scope)))
     (when open
       (egaf-portal
        :key (format "%s-menu" anchor-id)
        :anchor anchor-id :placement placement :offset 6.0 :flip t :z 150
        :on-dismiss (lambda (_ev) (funcall close))
        (if (functionp render-menu)
            (funcall render-menu (append t-scope (list :options opt-nodes :choose choose)))
          (apply #'egaf-vstack opt-nodes)))))))

;;;; 5. Headless Dialog (Focus-Trapped Modal Portal + ESC Close)

(egaf-defcomponent egaf-headless-dialog (&key open model on-close
                                              (backdrop "#050810a8") (z 220)
                                              render key id)
  "Zero-style Focus-Trapped modal dialog with `ESC' keymap dismissal."
  (let* ((is-open (if (and model (egaf-signal-p model))
                      (and (egaf-sig-get model) t)
                    (and open t)))
         (close-fn (lambda (&rest _)
                     (when (and model (egaf-signal-p model))
                       (egaf-sig-set model nil))
                     (when (functionp on-close)
                       (funcall on-close)))))
    (when is-open
      (let ((km (make-sparse-keymap)))
        (define-key km (kbd "<escape>")
                    (lambda () (interactive) (funcall close-fn)))
        (egaf-portal
         :key (or key id 'hl-dialog) :id id
         :placement 'center :z z
         :backdrop backdrop
         :focus-trap t
         :on-dismiss (lambda (_ev) (funcall close-fn))
         (egaf-box :keymap km
                   (if (functionp render)
                       (funcall render (list :close close-fn))
                     (egaf-slot :default (list :close close-fn)))))))))

;;;; 6. Headless Tabs (Arrow-Key Accessible Tab Controller)

(egaf-defcomponent egaf-headless-tabs (&key tabs model value on-change
                                            render key id)
  "Zero-style tab controller over TABS `(ID ...)' with Left/Right keymap."
  (let* ((local-sig (egaf-use-signal :tab (car tabs)))
         (cur (cond ((and model (egaf-signal-p model)) (egaf-sig-get model))
                    (value value)
                    (t (egaf-sig-get local-sig))))
         (select-tab (lambda (tid)
                       (unless (or model value) (egaf-sig-set local-sig tid))
                       (egaf--headless-write-val model on-change tid)))
         (step (lambda (delta)
                 (when tabs
                   (let* ((n (length tabs))
                          (idx (or (cl-position cur tabs :test #'equal) 0))
                          (nxt (nth (mod (+ idx delta) n) tabs)))
                     (funcall select-tab nxt)))))
         (km (unless (bound-and-true-p egaf-dom-enabled)
               (let ((m (make-sparse-keymap)))
                 (define-key m (kbd "<left>")  (lambda () (interactive) (funcall step -1)))
                 (define-key m (kbd "<right>") (lambda () (interactive) (funcall step 1)))
                 m)))
         (scope (list :active cur :select select-tab :step step)))
    (egaf-box
     :key (or key id 'hl-tabs) :id id :keymap km
     (if (functionp render)
         (funcall render scope)
       (egaf-slot :default scope)))))

;;;; 7. Headless Resizable Split Pane (Live Mouse Drag + OS Resize Cursor)

(egaf-defcomponent egaf-headless-split (&key left right
                                             (initial-ratio 0.28)
                                             ratio-model
                                             (min-ratio 0.14)
                                             (max-ratio 0.86)
                                             (orientation 'horizontal)
                                             (handle-size 6.0)
                                             (flex 1.0)
                                             (width 'fill)
                                             (height 'fill)
                                             render-handle
                                             key id)
  "Zero-style live-draggable resizable split container."
  (let* ((app (egaf-use-app))
         (local-r (egaf-use-signal :ratio (float initial-ratio)))
         (r-sig (if (and ratio-model (egaf-signal-p ratio-model)) ratio-model local-r))
         (start-r (egaf-use-signal :start-r (float initial-ratio)))
         (hov-sig (egaf-use-signal :hov nil))
         (ratio (max min-ratio (min max-ratio (float (egaf-sig-get r-sig)))))
         (horiz (eq orientation 'horizontal))
         (split-id (or id (intern (format "hl-split-%s" (or key "main")))))
         (f1 (max 0.05 ratio))
         (f2 (max 0.05 (- 1.0 ratio)))
         (on-drag
          (lambda (ev)
            (let ((phase (plist-get ev :phase)))
              (when (eq phase 'start)
                (egaf-sig-set start-r (egaf-sig-peek r-sig)))
              (when (and app (memq phase '(move end)))
                (let* ((rect (egaf-layout-rect app split-id))
                       (span (max 80.0 (float (or (and rect (nth (if horiz 2 3) rect))
                                                  (if horiz 900.0 600.0)))))
                       (delta (float (or (plist-get ev (if horiz :dx :dy)) 0.0)))
                       (next (max min-ratio
                                  (min max-ratio
                                       (+ (egaf-sig-peek start-r) (/ delta span))))))
                  (egaf-sig-set r-sig next))))))
         (handle-node
          (egaf-box
           :key 'handle
           :width (if horiz handle-size 'fill)
           :height (if horiz 'fill handle-size)
           :align 'center :justify 'center
           :cursor (if horiz 'ew-resize 'ns-resize)
           :on-hover (lambda (ev)
                       (egaf-sig-set hov-sig (eq (plist-get ev :type) 'hover-enter)))
           :on-drag on-drag
           (if (functionp render-handle)
               (funcall render-handle (list :hovered (egaf-sig-get hov-sig)
                                            :orientation orientation
                                            :ratio ratio))
             (egaf-box :width (if horiz 2.0 32.0)
                       :height (if horiz 32.0 2.0)
                       :radius 2.0
                       :bg (if (egaf-sig-get hov-sig) "#38bdf8" "#47556966"))))))
    (egaf-box
     :key (or key id 'hl-split) :id split-id
     :direction (if horiz 'row 'column)
     :flex flex :width width :height height
     (egaf-box :key 'pane-a
               :direction (if (egaf-node-p left) 'z 'column)
               :flex (if right f1 1.0)
               :width (if horiz nil 'fill) :height (if horiz 'fill nil)
               :clip t
               left)
     (when right handle-node)
     (when right
       (egaf-box :key 'pane-b
                 :direction (if (egaf-node-p right) 'z 'column)
                 :flex f2
                 :width (if horiz nil 'fill) :height (if horiz 'fill nil)
                 :clip t
                 right)))))

(provide 'egaf-headless)
;;; egaf-headless.el ends here
