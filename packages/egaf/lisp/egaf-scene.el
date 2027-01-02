;;; egaf-scene.el --- Universal L0/L2 retained GPU scene compiler & transition engine -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Compiles an `egaf-lbox' geometry tree into minimal `egfx-scene-apply' binary
;; delta operations:
;; - Full CSS-equivalent Box Paint: solid/linear-gradient/radial-gradient fill,
;;   4-corner independent `:radius', 4-side independent borders (`:border-top',
;;   `:border-right', `:border-bottom', `:border-left'), outer `:ring',
;;   multi-layer `:shadow' / colored glow stacks, and center-origin GPU
;;   `:transform' (`:tx', `:ty', `:scale').
;; - 60 FPS Declarative `:transition' interpolation for colors, opacity, and
;;   transforms driven on demand via `egaf-motion' (0% idle CPU).
;; - Scalable `<svg viewBox>' GPU vector graphics (`egaf-vector'), `:draw'
;;   procedural GPU escape hatches, dual 2D scrollbars, and in-canvas native
;;   editable caret & selection rendering (`egaf-editable').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egaf-style)
(require 'egaf-node)
(require 'egaf-layout)
(require 'egaf-motion)

(declare-function egaf-image-resolve-url "egaf-async" (url &optional on-ready))

(defcustom egaf-scrollbar-visibility 'auto
  "When overlay scrollbars are displayed across EGAF scrollable views.
`auto' (default) hides scrollbars at rest, reveals them during scrolling,
and fades them out smoothly after brief inactivity.  `always' keeps them
visible whenever content overflows; `never' disables scrollbars."
  :type '(choice (const :tag "Auto-hide overlay (macOS style)" auto)
                 (const :tag "Always visible" always)
                 (const :tag "Never show" never))
  :group 'egaf)

(cl-defstruct (egaf--scene (:constructor egaf--scene-make) (:copier nil))
  "Per-app retained GPU scene & declarative transition state."
  (next-id 100)
  (next-gid 1)
  (key-to-id (make-hash-table :test #'equal))
  (key-to-gid (make-hash-table :test #'equal))
  (id-to-item (make-hash-table :test #'equal))
  (live-items (make-hash-table :test #'eql))
  (patched-items (make-hash-table :test #'eql))
  (live-groups (make-hash-table :test #'eql))
  (visited-items-scratch (make-hash-table :test #'eql))
  (visited-groups-scratch (make-hash-table :test #'eql))
  (scroll-groups (make-hash-table :test #'equal))
  (scrollbar-alpha (make-hash-table :test #'equal))
  (scrollbar-timers (make-hash-table :test #'equal))
  (tr-targets (make-hash-table :test #'equal))
  (tr-values (make-hash-table :test #'equal))
  (last-bg nil)
  (last-canvas nil)
  (flush-count 0)
  (last-op-count 0)
  (last-scroll-only nil)
  (last-texts nil)
  (text-runs nil)
  (lbox-runs (make-hash-table :test #'eq))
  (vtext-items (make-hash-table :test #'eql))
  (vec-cache (make-hash-table :test #'equal))
  (root-gid 0))

(defvar egaf--scene-runs-acc nil
  "Accumulator `(RUNS-LIST . LBOX-HT)' bound during `egaf--scene-flush'.")

(defvar egaf--scene-lbox-meta (make-hash-table :test #'eq :weakness 'key)
  "Weak map `LBOX -> [scene gid off-x off-y stack-z depth pin opac own-ids]'.")

(defvar egaf--scene-own-ids nil
  "Optional `(LIST-OF-ITEM-IDS)' cons bound during single-lbox scene emission.")

(defvar egaf--scene-shallow-walk-p nil
  "When non-nil, `egaf--scene-walk' emits LBOX itself without recursing.")

(defvar egaf--scene-subcache-map (make-hash-table :test #'eq :weakness 'key)
  "Weak map `SCENE -> (list LAST-STYLE PREV-HT NEXT-HT)' for clean subtree skip.")

(defvar egaf--scene-sub-ctx nil
  "Active `[PREV-HT NEXT-HT DIRTY-HT ITEMS-C GRPS-C IDS-C DYN-C]' during flush.")

(defun egaf--list-prefix-until (cur stop-tail)
  "Return newly prepended elements from CUR down to STOP-TAIL in forward order."
  (let ((acc nil))
    (while (and cur (not (eq cur stop-tail)))
      (push (car cur) acc)
      (setq cur (cdr cur)))
    acc))

(defsubst egaf--scene-record-id-sym (scene id-sym item-id)
  "Bind semantic ID-SYM to GPU ITEM-ID in SCENE and active subtree cache."
  (puthash id-sym item-id (egaf--scene-id-to-item scene))
  (when egaf--scene-sub-ctx
    (push (cons id-sym item-id) (car (aref egaf--scene-sub-ctx 5)))))

(defun egaf--scene-invalidate-subcache-ancestors (scene lb)
  "Invalidate cached scene subtree records for LB and its layout ancestors."
  (when-let* ((entry (and scene (gethash scene egaf--scene-subcache-map)))
              (prev-ht (nth 1 entry)))
    (let ((cur lb))
      (while cur
        (remhash cur prev-ht)
        (setq cur (gethash cur egaf--lbox-parent-cache))))))

(defun egaf--scene-record-run (lbox line-idx text gid lx ly ix iy iw ih
                                    ty lh sz font wt it align valign &optional clip)
  "Record spatial glyph run metadata for LBOX during `egaf--scene-flush'."
  (when (and egaf--scene-runs-acc
             (stringp text)
             (not (string-empty-p text)))
    (let ((run (vector lbox line-idx text gid
                       (float lx) (float ly)
                       (float ix) (float iy) (float iw) (float ih)
                       (float ty) (float lh) (float sz)
                       font wt (list it align valign clip)))
          (ht (cdr egaf--scene-runs-acc)))
      (push run (car egaf--scene-runs-acc))
      (puthash lbox (nconc (gethash lbox ht) (list run)) ht))))

(defun egaf--scene-intern-id (scene key)
  "Return stable positive integer item ID for KEY in SCENE."
  (or (gethash key (egaf--scene-key-to-id scene))
      (let ((id (egaf--scene-next-id scene)))
        (setf (egaf--scene-next-id scene) (1+ id))
        (puthash key id (egaf--scene-key-to-id scene))
        id)))

(defun egaf--scene-intern-gid (scene key)
  "Return stable positive integer group ID for KEY in SCENE."
  (or (gethash key (egaf--scene-key-to-gid scene))
      (let ((gid (egaf--scene-next-gid scene)))
        (setf (egaf--scene-next-gid scene) (1+ gid))
        (puthash key gid (egaf--scene-key-to-gid scene))
        gid)))

(defun egaf--scene-reapply-patch (scene id op)
  "Re-apply active compositor overrides onto declarative OP for item ID.
Preserves O(1) `egaf-scene-patch-item' state (such as 60 FPS rotation or EQ bar
heights) across unrelated `egaf--scene-flush' commits.  Any overridden property
whose declarative baseline changed since the patch was recorded yields to OP."
  (let ((patched (egaf--scene-patched-items scene)))
    (if (zerop (hash-table-count patched))
        op
      (let ((rec (gethash id patched)))
        (if (or (null rec) (not (eq (car op) (caar rec))))
            op
          (let* ((base-pl (nthcdr 2 (car rec)))
                 (cur-pl (nthcdr 2 op))
                 (overrides (cdr rec))
                 (anchor-b (plist-get overrides :anchor-bottom))
                 (kept nil)
                 (p overrides))
            (while p
              (let ((k (car p))
                    (v (cadr p)))
                (unless (eq k :anchor-bottom)
                  (when (equal (plist-get cur-pl k) (plist-get base-pl k))
                    (setq kept (plist-put kept k v))))
                (setq p (cddr p))))
            (when (and anchor-b (plist-member kept :h))
              (setq kept (plist-put kept :anchor-bottom t)))
            (if kept
                (progn
                  (puthash id (cons op kept) patched)
                  (egaf--scene-patch-op op kept))
              (remhash id patched)
              op)))))))

(defun egaf--scene-emit-item (scene ops-cell visited-items op)
  "Diff item OP against SCENE's live table; push onto OPS-CELL if changed."
  (let* ((id (cadr op))
         (eff-op (egaf--scene-reapply-patch scene id op))
         (live (egaf--scene-live-items scene))
         (prev (gethash id live)))
    (when egaf--scene-own-ids
      (push id (car egaf--scene-own-ids)))
    (when egaf--scene-sub-ctx
      (push id (car (aref egaf--scene-sub-ctx 3))))
    (puthash id t visited-items)
    (unless (equal prev eff-op)
      (puthash id eff-op live)
      (push eff-op (car ops-cell)))))

(defun egaf--scene-emit-group (scene ops-cell visited-groups op)
  "Diff group OP against SCENE's live table; push onto OPS-CELL if changed."
  (let* ((gid (cadr op))
         (live (egaf--scene-live-groups scene))
         (prev (gethash gid live)))
    (when egaf--scene-sub-ctx
      (push gid (car (aref egaf--scene-sub-ctx 4))))
    (puthash gid t visited-groups)
    (unless (equal prev op)
      (puthash gid op live)
      (push op (car ops-cell)))))

;;;; Universal Pseudo-State & Declarative Transition Resolution

(defun egaf--resolve-effective-props (node hovered-p active-p focused-p focus-vis-p)
  "Merge universal pseudo-states onto NODE's props in CSS specificity order."
  (let* ((props (egaf-node-props node))
         (dis-p (plist-get props :disabled))
         (sel-p (plist-get props :selected))
         (chk-p (plist-get props :checked))
         (s-sel (and sel-p (or (plist-get props :selected-style)
                               (and (consp sel-p) (keywordp (car sel-p)) sel-p))))
         (s-chk (and chk-p (or (plist-get props :checked-style)
                               (and (consp chk-p) (keywordp (car chk-p)) chk-p))))
         (s-hov (and (not dis-p) hovered-p
                     (or (plist-get props :hover) (plist-get props :hover-style))))
         (s-foc (and (not dis-p) focused-p
                     (or (plist-get props :focus) (plist-get props :focus-style))))
         (s-fvis (and (not dis-p) focus-vis-p
                      (plist-get props :focus-visible)))
         (s-act (and (not dis-p) active-p
                     (or (plist-get props :active) (plist-get props :active-style))))
         (s-dis (and dis-p (plist-get props :disabled-style))))
    (if (not (or s-sel s-chk s-hov s-foc s-fvis s-act s-dis))
        props
      (let ((out (copy-sequence props)))
        (dolist (ov (list s-sel s-chk s-hov s-foc s-fvis s-act s-dis))
          (when (and (consp ov) (keywordp (car ov)))
            (let ((p ov))
              (while p
                (setq out (plist-put out (car p) (cadr p))
                      p (cddr p))))))
        out))))

(defun egaf--transition-dur (spec prop)
  "Return transition duration in seconds for PROP under `:transition' SPEC."
  (cond
   ((null spec) nil)
   ((eq spec t) 0.16)
   ((numberp spec) (float spec))
   ((consp spec)
    (let ((v (or (plist-get spec prop) (plist-get spec :all))))
      (cond ((eq v t) 0.16)
            ((numberp v) (float v))
            (t nil))))
   (t nil)))

(defun egaf--apply-transitions (scene motion key props)
  "Interpolate visual PROPS for node KEY when `:transition' is declared."
  (let ((tr-spec (plist-get props :transition)))
    (if (or (null tr-spec) (null motion) (not egaf-motion-enabled))
        props
      (let* ((targets (egaf--scene-tr-targets scene))
             (values (egaf--scene-tr-values scene))
             (prev-tgt (gethash key targets))
             (cur-vals (gethash key values))
             (tgt-bg (and (stringp (plist-get props :bg)) (plist-get props :bg)))
             (tgt-op (float (if (plist-member props :opacity)
                                (or (plist-get props :opacity) 1.0)
                              1.0)))
             (xf (plist-get props :transform))
             (tgt-tx (float (or (plist-get xf :tx) 0.0)))
             (tgt-ty (float (or (plist-get xf :ty) 0.0)))
             (tgt-sc (float (or (plist-get xf :scale) 1.0)))
             (new-tgt (list :bg tgt-bg :opacity tgt-op
                            :tx tgt-tx :ty tgt-ty :scale tgt-sc)))
        (if (null prev-tgt)
            (progn
              (puthash key new-tgt targets)
              (puthash key (copy-sequence new-tgt) values)
              props)
          (unless (equal prev-tgt new-tgt)
            (puthash key new-tgt targets)
            ;; 1. Background color lerp transition
            (let ((dur-bg (egaf--transition-dur tr-spec :bg))
                  (from-bg (or (plist-get cur-vals :bg) (plist-get prev-tgt :bg))))
              (when (and dur-bg (> dur-bg 0.0) (stringp from-bg) (stringp tgt-bg)
                         (not (equal from-bg tgt-bg)))
                (let ((c-from from-bg) (c-to tgt-bg))
                  (egaf--motion-tween
                   motion (format "tr:%s:bg" key) 0.0 1.0 :duration dur-bg
                   :on-update (lambda (u)
                                (let ((cv (or (gethash key values) (copy-sequence new-tgt))))
                                  (puthash key (plist-put cv :bg (egaf-color-lerp c-from c-to u))
                                           values)))))))
            ;; 2. Numeric transform & opacity transitions
            (dolist ( entry '((:opacity . :opacity)
                              (:tx      . :transform)
                              (:ty      . :transform)
                              (:scale   . :transform)))
              (let* ((field (car entry))
                     (dur (or (egaf--transition-dur tr-spec field)
                              (egaf--transition-dur tr-spec (cdr entry))))
                     (from-v (float (or (plist-get cur-vals field)
                                        (plist-get prev-tgt field)
                                        (if (eq field :scale) 1.0 0.0))))
                     (to-v (float (plist-get new-tgt field))))
                (if (and dur (> dur 0.0) (> (abs (- to-v from-v)) 0.002))
                    (let ((f field))
                      (egaf--motion-tween
                       motion (format "tr:%s:%s" key f) from-v to-v :duration dur
                       :on-update (lambda (val)
                                    (let ((cv (or (gethash key values) (copy-sequence new-tgt))))
                                      (puthash key (plist-put cv f val) values)))))
                  (let ((cv (or (gethash key values) (copy-sequence new-tgt))))
                    (puthash key (plist-put cv field to-v) values))))))
          ;; Overlay live interpolated values onto a shallow copy of props.
          (let* ((live (or (gethash key values) new-tgt))
                 (l-bg (plist-get live :bg))
                 (l-op (plist-get live :opacity))
                 (l-tx (plist-get live :tx))
                 (l-ty (plist-get live :ty))
                 (l-sc (plist-get live :scale))
                 (out (copy-sequence props)))
            (when (and l-bg (stringp (plist-get props :bg)))
              (setq out (plist-put out :bg l-bg)))
            (when l-op
              (setq out (plist-put out :opacity l-op)))
            (when (or (/= l-tx 0.0) (/= l-ty 0.0) (/= l-sc 1.0))
              (setq out (plist-put out :transform
                                   (list :tx l-tx :ty l-ty :scale l-sc))))
            out))))))

;;;; CSS-Equivalent Gradients, 4-Corner Radii & Per-Side Border Helpers

(defun egaf--compile-gradient (spec lx ly w h)
  "Compile declarative gradient SPEC over `(LX LY W H)'.
Returns `(FROM-COLOR . EGFX-GRADIENT-PLIST)' or nil.
Supports `(:linear ANGLE C1 C2)', `(:radial CX CY R C1 C2)',
and legacy `(:dir v|h :from C1 :to C2)'."
  (when (and (consp spec) (> w 0.0) (> h 0.0))
    (cond
     ;; (:linear 135 "#1e293b" "#0f172a") or (:linear 135 (0.0 c1) (1.0 c2))
     ((eq (car spec) :linear)
      (let ((arg1 (nth 1 spec)))
        (if (and (consp arg1) (= (length arg1) 4) (numberp (car arg1)))
            (cons (plist-get spec :from) spec)
          (let* ((deg (float (if (numberp arg1) arg1 180.0)))
                 (rad (* (- deg 90.0) (/ float-pi 180.0)))
                 (dx (cos rad))
                 (dy (sin rad))
                 (cx (+ lx (* 0.5 w)))
                 (cy (+ ly (* 0.5 h)))
                 (half (+ (* 0.5 w (abs dx)) (* 0.5 h (abs dy))))
                 (x1 (- cx (* dx half)))
                 (y1 (- cy (* dy half)))
                 (x2 (+ cx (* dx half)))
                 (y2 (+ cy (* dy half)))
                 (stops (cddr spec))
                 (s1 (car stops))
                 (s2 (car (last stops)))
                 (c1 (if (consp s1) (cadr s1) s1))
                 (c2 (if (consp s2) (cadr s2) s2)))
            (when (and (stringp c1) (stringp c2))
              (cons c1 (list :linear (list x1 y1 x2 y2) :to c2)))))))
     ;; (:radial cx cy r c1 c2)
     ((eq (car spec) :radial)
      (let* ((rx (float (or (nth 1 spec) 0.5)))
             (ry (float (or (nth 2 spec) 0.5)))
             (rr (float (or (nth 3 spec) 0.7)))
             (c1 (nth 4 spec))
             (c2 (nth 5 spec))
             (px (if (<= (abs rx) 1.5) (+ lx (* rx w)) (+ lx rx)))
             (py (if (<= (abs ry) 1.5) (+ ly (* ry h)) (+ ly ry)))
             (pr (max 1.0 (if (<= rr 2.0) (* rr (max w h)) rr))))
        (when (and (stringp c1) (stringp c2))
          (cons c1 (list :radial (list px py pr) :to c2)))))
     ;; Legacy plist form (:dir 'v :to "#...") or (:linear (...) :to "#...")
     ((keywordp (car spec))
      (cond
       ((plist-get spec :linear) (cons (plist-get spec :from) spec))
       ((plist-get spec :radial) (cons (plist-get spec :from) spec))
       ((eq (plist-get spec :dir) 'v)
        (cons (plist-get spec :from)
              (list :linear (list lx ly lx (+ ly h)) :to (plist-get spec :to))))
       ((eq (plist-get spec :dir) 'h)
        (cons (plist-get spec :from)
              (list :linear (list lx ly (+ lx w) ly) :to (plist-get spec :to))))
       ((plist-get spec :to)
        (cons (plist-get spec :from)
              (list :linear (list lx ly (+ lx w) (+ ly h)) :to (plist-get spec :to)))))))))

(defun egaf--clamp-radius-spec (rad w h)
  "Clamp uniform float or 2/3/4-corner list RAD to half of `(min W H)'."
  (let ((lim (* 0.5 (min w h))))
    (cond
     ((numberp rad)
      (let ((r (min lim (max 0.0 (float rad)))))
        (and (> r 0.0) r)))
     ((consp rad)
      (let* ((len (length rad))
             (r4 (cond
                  ((>= len 4) (list (nth 0 rad) (nth 1 rad) (nth 2 rad) (nth 3 rad)))
                  ((= len 3)  (list (nth 0 rad) (nth 1 rad) (nth 2 rad) (nth 1 rad)))
                  ((= len 2)  (list (nth 0 rad) (nth 1 rad) (nth 0 rad) (nth 1 rad)))
                  ((= len 1)  (let ((a (car rad))) (list a a a a))))))
        (when r4
          (let ((clamped (mapcar (lambda (v)
                                   (min lim (max 0.0 (float (or v 0.0)))))
                                 r4)))
            (and (cl-some (lambda (v) (> v 0.0)) clamped) clamped)))))
     (t nil))))

(defun egaf--parse-border-spec (spec &optional default-w)
  "Parse border SPEC (`\"#hex\"' or `(WIDTH \"#hex\")') into `(WIDTH . COLOR)'."
  (cond
   ((stringp spec)
    (cons (float (or default-w 1.0)) spec))
   ((and (consp spec) (numberp (car spec)) (stringp (cadr spec)))
    (cons (float (car spec)) (cadr spec)))
   ((and (consp spec) (stringp (car spec)) (numberp (cadr spec)))
    (cons (float (cadr spec)) (car spec)))
   (t nil)))

;;;; Procedural HiDPI SDF Vector Icons & `<svg viewBox>' Vector Graphics

(defun egaf--emit-icon-primitives (scene ops-cell visited-items key-prefix
                                         gid z name x y w h color stroke-w opacity)
  "Emit crisp SDF vector icon NAME inside rect (X Y W H)."
  (let* ((cx (+ x (* w 0.5)))
         (cy (+ y (* h 0.5)))
         (u (/ (min w h) 16.0))
         (sw (max 1.1 (float (or stroke-w (* 1.6 u)))))
         (opac (float (or opacity 1.0)))
         (col (or color "#cbd5e1"))
         (local-ord 10)
         (emit
          (lambda (sub op-head &rest rest)
            (let ((id (egaf--scene-intern-id scene (format "%s:ic:%s" key-prefix sub)))
                  (ord local-ord))
              (setq local-ord (1+ local-ord))
              (egaf--scene-emit-item
               scene ops-cell visited-items
               (append (list op-head id :group gid :z z :order ord :opacity opac)
                       rest))))))
    (pcase name
      ('search
       (funcall emit 'c :circle :cx (- cx (* 1.3 u)) :cy (- cy (* 1.3 u))
                :r (* 4.4 u) :stroke col :line-width sw)
       (funcall emit 'h :line
                :x1 (+ cx (* 1.9 u)) :y1 (+ cy (* 1.9 u))
                :x2 (+ cx (* 5.4 u)) :y2 (+ cy (* 5.4 u))
                :stroke col :line-width sw))
      ('close
       (funcall emit 'a :line
                :x1 (- cx (* 4.0 u)) :y1 (- cy (* 4.0 u))
                :x2 (+ cx (* 4.0 u)) :y2 (+ cy (* 4.0 u))
                :stroke col :line-width sw)
       (funcall emit 'b :line
                :x1 (+ cx (* 4.0 u)) :y1 (- cy (* 4.0 u))
                :x2 (- cx (* 4.0 u)) :y2 (+ cy (* 4.0 u))
                :stroke col :line-width sw))
      ('check
       (funcall emit 'a :line
                :x1 (- cx (* 4.5 u)) :y1 (+ cy (* 0.3 u))
                :x2 (- cx (* 1.2 u)) :y2 (+ cy (* 3.6 u))
                :stroke col :line-width sw)
       (funcall emit 'b :line
                :x1 (- cx (* 1.2 u)) :y1 (+ cy (* 3.6 u))
                :x2 (+ cx (* 5.0 u)) :y2 (- cy (* 3.4 u))
                :stroke col :line-width sw))
      ('plus
       (funcall emit 'h :line :x1 (- cx (* 4.5 u)) :y1 cy :x2 (+ cx (* 4.5 u)) :y2 cy
                :stroke col :line-width sw)
       (funcall emit 'v :line :x1 cx :y1 (- cy (* 4.5 u)) :x2 cx :y2 (+ cy (* 4.5 u))
                :stroke col :line-width sw))
      ('minus
       (funcall emit 'h :line :x1 (- cx (* 4.5 u)) :y1 cy :x2 (+ cx (* 4.5 u)) :y2 cy
                :stroke col :line-width sw))
      ('play
       (funcall emit 't :triangle
                :p0 (list (- cx (* 3.4 u)) (- cy (* 4.8 u)))
                :p1 (list (- cx (* 3.4 u)) (+ cy (* 4.8 u)))
                :p2 (list (+ cx (* 5.0 u)) cy)
                :fill col))
      ('pause
       (funcall emit 'l :box :x (- cx (* 4.0 u)) :y (- cy (* 4.6 u))
                :w (* 2.8 u) :h (* 9.2 u) :radius (* 0.8 u) :fill col)
       (funcall emit 'r :box :x (+ cx (* 1.2 u)) :y (- cy (* 4.6 u))
                :w (* 2.8 u) :h (* 9.2 u) :radius (* 0.8 u) :fill col))
      ('chevron-right
       (funcall emit 'a :line :x1 (- cx (* 2.0 u)) :y1 (- cy (* 4.2 u))
                :x2 (+ cx (* 2.4 u)) :y2 cy :stroke col :line-width sw)
       (funcall emit 'b :line :x1 (+ cx (* 2.4 u)) :y1 cy
                :x2 (- cx (* 2.0 u)) :y2 (+ cy (* 4.2 u)) :stroke col :line-width sw))
      ('chevron-left
       (funcall emit 'a :line :x1 (+ cx (* 2.0 u)) :y1 (- cy (* 4.2 u))
                :x2 (- cx (* 2.4 u)) :y2 cy :stroke col :line-width sw)
       (funcall emit 'b :line :x1 (- cx (* 2.4 u)) :y1 cy
                :x2 (+ cx (* 2.0 u)) :y2 (+ cy (* 4.2 u)) :stroke col :line-width sw))
      ('chevron-down
       (funcall emit 'a :line :x1 (- cx (* 4.2 u)) :y1 (- cy (* 2.0 u))
                :x2 cx :y2 (+ cy (* 2.4 u)) :stroke col :line-width sw)
       (funcall emit 'b :line :x1 cx :y1 (+ cy (* 2.4 u))
                :x2 (+ cx (* 4.2 u)) :y2 (- cy (* 2.0 u)) :stroke col :line-width sw))
      ('chevron-up
       (funcall emit 'a :line :x1 (- cx (* 4.2 u)) :y1 (+ cy (* 2.0 u))
                :x2 cx :y2 (- cy (* 2.4 u)) :stroke col :line-width sw)
       (funcall emit 'b :line :x1 cx :y1 (- cy (* 2.4 u))
                :x2 (+ cx (* 4.2 u)) :y2 (+ cy (* 2.0 u)) :stroke col :line-width sw))
      ('arrow-right
       (funcall emit 's :line :x1 (- cx (* 5.0 u)) :y1 cy :x2 (+ cx (* 4.6 u)) :y2 cy
                :stroke col :line-width sw)
       (funcall emit 'a :line :x1 (+ cx (* 1.0 u)) :y1 (- cy (* 3.6 u))
                :x2 (+ cx (* 4.8 u)) :y2 cy :stroke col :line-width sw)
       (funcall emit 'b :line :x1 (+ cx (* 1.0 u)) :y1 (+ cy (* 3.6 u))
                :x2 (+ cx (* 4.8 u)) :y2 cy :stroke col :line-width sw))
      ('grid
       (let ((s (* 4.6 u)) (g (* 1.6 u)))
         (funcall emit 'a :box :x (- cx s (* 0.5 g)) :y (- cy s (* 0.5 g))
                  :w s :h s :radius (* 1.2 u) :fill col)
         (funcall emit 'b :box :x (+ cx (* 0.5 g)) :y (- cy s (* 0.5 g))
                  :w s :h s :radius (* 1.2 u) :fill col)
         (funcall emit 'c :box :x (- cx s (* 0.5 g)) :y (+ cy (* 0.5 g))
                  :w s :h s :radius (* 1.2 u) :fill col)
         (funcall emit 'd :box :x (+ cx (* 0.5 g)) :y (+ cy (* 0.5 g))
                  :w s :h s :radius (* 1.2 u) :fill col)))
      ('list
       (dotimes (i 3)
         (let ((ly (+ (- cy (* 3.8 u)) (* i (* 3.8 u)))))
           (funcall emit (format "d%d" i) :circle :cx (- cx (* 4.5 u)) :cy ly
                    :r (* 1.1 u) :fill col)
           (funcall emit (format "l%d" i) :line
                    :x1 (- cx (* 1.8 u)) :y1 ly :x2 (+ cx (* 5.2 u)) :y2 ly
                    :stroke col :line-width sw))))
      ('sliders
       (let ((ys (list (- cy (* 3.6 u)) cy (+ cy (* 3.6 u))))
             (xs (list (- cx (* 1.5 u)) (+ cx (* 2.2 u)) (- cx (* 2.6 u)))))
         (cl-loop for i from 0 below 3
                  for ly in ys for kx in xs do
                  (funcall emit (format "s%d" i) :line
                           :x1 (- cx (* 5.5 u)) :y1 ly :x2 (+ cx (* 5.5 u)) :y2 ly
                           :stroke col :line-width (* 1.3 u))
                  (funcall emit (format "k%d" i) :circle
                           :cx kx :cy ly :r (* 1.7 u) :fill col))))
      ('sparkles
       (funcall emit 'a :triangle :p0 (list cx (- cy (* 5.8 u)))
                :p1 (list (- cx (* 1.8 u)) cy) :p2 (list (+ cx (* 1.8 u)) cy) :fill col)
       (funcall emit 'b :triangle :p0 (list cx (+ cy (* 5.8 u)))
                :p1 (list (- cx (* 1.8 u)) cy) :p2 (list (+ cx (* 1.8 u)) cy) :fill col)
       (funcall emit 'c :triangle :p0 (list (- cx (* 5.8 u)) cy)
                :p1 (list cx (- cy (* 1.8 u))) :p2 (list cx (+ cy (* 1.8 u))) :fill col)
       (funcall emit 'd :triangle :p0 (list (+ cx (* 5.8 u)) cy)
                :p1 (list cx (- cy (* 1.8 u))) :p2 (list cx (+ cy (* 1.8 u))) :fill col))
      ('layers
       (funcall emit 'a :box :x (- cx (* 5.4 u)) :y (- cy (* 4.8 u))
                :w (* 10.8 u) :h (* 4.2 u) :radius (* 1.2 u) :stroke col :line-width sw)
       (funcall emit 'b :line :x1 (- cx (* 5.0 u)) :y1 (+ cy (* 1.8 u))
                :x2 (+ cx (* 5.0 u)) :y2 (+ cy (* 1.8 u)) :stroke col :line-width sw)
       (funcall emit 'c :line :x1 (- cx (* 4.0 u)) :y1 (+ cy (* 4.4 u))
                :x2 (+ cx (* 4.0 u)) :y2 (+ cy (* 4.4 u)) :stroke col :line-width sw))
      ('terminal
       (funcall emit 'f :box :x (- cx (* 6.0 u)) :y (- cy (* 4.8 u))
                :w (* 12.0 u) :h (* 9.6 u) :radius (* 1.4 u) :stroke col :line-width sw)
       (funcall emit 'p1 :line :x1 (- cx (* 3.2 u)) :y1 (- cy (* 1.8 u))
                :x2 (- cx (* 1.0 u)) :y2 (+ cy (* 0.2 u)) :stroke col :line-width sw)
       (funcall emit 'p2 :line :x1 (- cx (* 3.2 u)) :y1 (+ cy (* 2.2 u))
                :x2 (- cx (* 1.0 u)) :y2 (+ cy (* 0.2 u)) :stroke col :line-width sw)
       (funcall emit 'u :line :x1 (+ cx (* 0.6 u)) :y1 (+ cy (* 2.2 u))
                :x2 (+ cx (* 3.4 u)) :y2 (+ cy (* 2.2 u)) :stroke col :line-width sw))
      ('sidebar
       (funcall emit 'f :box :x (- cx (* 6.0 u)) :y (- cy (* 4.8 u))
                :w (* 12.0 u) :h (* 9.6 u) :radius (* 1.4 u) :stroke col :line-width sw)
       (funcall emit 'd :line :x1 (+ cx (* 1.6 u)) :y1 (- cy (* 4.8 u))
                :x2 (+ cx (* 1.6 u)) :y2 (+ cy (* 4.8 u)) :stroke col :line-width sw))
      ('code
       (funcall emit 'l1 :line :x1 (- cx (* 2.6 u)) :y1 (- cy (* 3.4 u))
                :x2 (- cx (* 5.8 u)) :y2 cy :stroke col :line-width sw)
       (funcall emit 'l2 :line :x1 (- cx (* 5.8 u)) :y1 cy
                :x2 (- cx (* 2.6 u)) :y2 (+ cy (* 3.4 u)) :stroke col :line-width sw)
       (funcall emit 'r1 :line :x1 (+ cx (* 2.6 u)) :y1 (- cy (* 3.4 u))
                :x2 (+ cx (* 5.8 u)) :y2 cy :stroke col :line-width sw)
       (funcall emit 'r2 :line :x1 (+ cx (* 5.8 u)) :y1 cy
                :x2 (+ cx (* 2.6 u)) :y2 (+ cy (* 3.4 u)) :stroke col :line-width sw))
      ('bug
       (funcall emit 'b :circle :cx cx :cy (+ cy (* 0.8 u)) :r (* 3.6 u) :stroke col :line-width sw)
       (funcall emit 'h :circle :cx cx :cy (- cy (* 3.6 u)) :r (* 1.6 u) :fill col)
       (funcall emit 'l1 :line :x1 (- cx (* 5.8 u)) :y1 (- cy (* 0.4 u))
                :x2 (- cx (* 3.4 u)) :y2 (+ cy (* 0.4 u)) :stroke col :line-width sw)
       (funcall emit 'r1 :line :x1 (+ cx (* 3.4 u)) :y1 (+ cy (* 0.4 u))
                :x2 (+ cx (* 5.8 u)) :y2 (- cy (* 0.4 u)) :stroke col :line-width sw))
      ('folder
       (funcall emit 'f :box :x (- cx (* 5.8 u)) :y (- cy (* 3.2 u))
                :w (* 11.6 u) :h (* 7.8 u) :radius (* 1.2 u) :stroke col :line-width sw)
       (funcall emit 't :line :x1 (- cx (* 5.2 u)) :y1 (- cy (* 4.8 u))
                :x2 (- cx (* 0.8 u)) :y2 (- cy (* 4.8 u)) :stroke col :line-width sw))
      ('refresh
       (funcall emit 'a :arc :cx cx :cy cy :r (* 4.8 u) :inner-r (* 3.4 u)
                :start 40.0 :sweep 275.0 :fill col)
       (funcall emit 'h :triangle
                :p0 (list (+ cx (* 4.9 u)) (- cy (* 0.8 u)))
                :p1 (list (+ cx (* 2.3 u)) (- cy (* 3.6 u)))
                :p2 (list (+ cx (* 5.9 u)) (- cy (* 4.2 u)))
                :fill col))
      ('info
       (funcall emit 'c :circle :cx cx :cy cy :r (* 5.6 u) :stroke col :line-width sw)
       (funcall emit 'd :circle :cx cx :cy (- cy (* 2.2 u)) :r (* 0.9 u) :fill col)
       (funcall emit 'l :line :x1 cx :y1 (- cy (* 0.2 u)) :x2 cx :y2 (+ cy (* 3.0 u))
                :stroke col :line-width sw))
      ('warning
       (funcall emit 't :triangle :p0 (list cx (- cy (* 5.2 u)))
                :p1 (list (- cx (* 5.6 u)) (+ cy (* 4.4 u)))
                :p2 (list (+ cx (* 5.6 u)) (+ cy (* 4.4 u)))
                :stroke col :line-width sw)
       (funcall emit 'l :line :x1 cx :y1 (- cy (* 1.6 u)) :x2 cx :y2 (+ cy (* 1.4 u))
                :stroke col :line-width sw))
      ((or 'star 'star-filled)
       (let ((pts (cl-loop
                   for k from 0 below 10
                   for ang = (- (* k (/ float-pi 5.0)) (/ float-pi 2.0))
                   for rad = (* (if (= (mod k 2) 0) 5.5 2.35) u)
                   collect (list (+ cx (* rad (cos ang)))
                                 (+ cy (* rad (sin ang)))))))
         (if (eq name 'star-filled)
             (progn
               (funcall emit 'c :circle :cx cx :cy cy :r (* 2.15 u) :fill col)
               (dotimes (j 5)
                 (let ((p-prev (nth (mod (1- (* 2 j)) 10) pts))
                       (p-tip  (nth (* 2 j) pts))
                       (p-next (nth (1+ (* 2 j)) pts)))
                   (funcall emit (format "st%d" j) :triangle
                            :p0 p-prev :p1 p-tip :p2 p-next :fill col))))
           (dotimes (j 10)
             (let ((p0 (nth j pts))
                   (p1 (nth (mod (1+ j) 10) pts)))
               (funcall emit (format "sl%d" j) :line
                        :x1 (car p0) :y1 (cadr p0)
                        :x2 (car p1) :y2 (cadr p1)
                        :stroke col :line-width (* 0.90 sw)))))))
      ('home
       (funcall emit 'r1 :line :x1 (- cx (* 5.4 u)) :y1 (- cy (* 0.4 u))
                :x2 cx :y2 (- cy (* 5.2 u)) :stroke col :line-width sw)
       (funcall emit 'r2 :line :x1 cx :y1 (- cy (* 5.2 u))
                :x2 (+ cx (* 5.4 u)) :y2 (- cy (* 0.4 u)) :stroke col :line-width sw)
       (funcall emit 'b :box :x (- cx (* 3.8 u)) :y (- cy (* 0.4 u))
                :w (* 7.6 u) :h (* 5.6 u) :radius (* 1.0 u) :stroke col :line-width sw))
      ('music
       (funcall emit 'n1 :circle :cx (- cx (* 3.0 u)) :cy (+ cy (* 3.4 u))
                :r (* 2.0 u) :fill col)
       (funcall emit 'n2 :circle :cx (+ cx (* 2.8 u)) :cy (+ cy (* 2.4 u))
                :r (* 2.0 u) :fill col)
       (funcall emit 's1 :line :x1 (- cx (* 1.2 u)) :y1 (+ cy (* 3.2 u))
                :x2 (- cx (* 1.2 u)) :y2 (- cy (* 4.2 u)) :stroke col :line-width sw)
       (funcall emit 's2 :line :x1 (+ cx (* 4.6 u)) :y1 (+ cy (* 2.2 u))
                :x2 (+ cx (* 4.6 u)) :y2 (- cy (* 5.2 u)) :stroke col :line-width sw)
       (funcall emit 'bm :line :x1 (- cx (* 1.2 u)) :y1 (- cy (* 4.2 u))
                :x2 (+ cx (* 4.6 u)) :y2 (- cy (* 5.2 u)) :stroke col :line-width (* 2.0 u)))
      ('radio
       (funcall emit 'c :circle :cx cx :cy cy :r (* 1.6 u) :fill col)
       (funcall emit 'l1 :arc :cx cx :cy cy :r (* 4.0 u) :inner-r (* 2.7 u)
                :start 135.0 :sweep 90.0 :fill col)
       (funcall emit 'r1 :arc :cx cx :cy cy :r (* 4.0 u) :inner-r (* 2.7 u)
                :start 315.0 :sweep 90.0 :fill col)
       (funcall emit 'l2 :arc :cx cx :cy cy :r (* 6.2 u) :inner-r (* 5.0 u)
                :start 140.0 :sweep 80.0 :fill col)
       (funcall emit 'r2 :arc :cx cx :cy cy :r (* 6.2 u) :inner-r (* 5.0 u)
                :start 320.0 :sweep 80.0 :fill col))
      ('infinity
       (funcall emit 'l :circle :cx (- cx (* 2.8 u)) :cy cy :r (* 2.8 u)
                :stroke col :line-width sw)
       (funcall emit 'r :circle :cx (+ cx (* 2.8 u)) :cy cy :r (* 2.8 u)
                :stroke col :line-width sw))
      ((or 'heart 'heart-filled)
       (let ((id (egaf--scene-intern-id scene (format "%s:ic:heart" key-prefix))))
         (egaf--scene-emit-item
          scene ops-cell visited-items
          (list :text id :group gid :z z :order 10
                :x cx :y cy :align 'center :valign 'middle
                :size (* 14.5 u) :color col :opacity opac
                :text (if (eq name 'heart-filled) "♥" "♡")))))
      ('clock
       (funcall emit 'c :circle :cx cx :cy cy :r (* 5.4 u) :stroke col :line-width sw)
       (funcall emit 'h :line :x1 cx :y1 cy :x2 cx :y2 (- cy (* 3.0 u))
                :stroke col :line-width sw)
       (funcall emit 'm :line :x1 cx :y1 cy :x2 (+ cx (* 2.6 u)) :y2 (+ cy (* 1.2 u))
                :stroke col :line-width sw))
      ('download
       (funcall emit 's :line :x1 cx :y1 (- cy (* 4.8 u)) :x2 cx :y2 (+ cy (* 2.2 u))
                :stroke col :line-width sw)
       (funcall emit 'l :line :x1 (- cx (* 3.0 u)) :y1 (- cy (* 0.6 u))
                :x2 cx :y2 (+ cy (* 2.4 u)) :stroke col :line-width sw)
       (funcall emit 'r :line :x1 (+ cx (* 3.0 u)) :y1 (- cy (* 0.6 u))
                :x2 cx :y2 (+ cy (* 2.4 u)) :stroke col :line-width sw)
       (funcall emit 'b :line :x1 (- cx (* 4.6 u)) :y1 (+ cy (* 4.8 u))
                :x2 (+ cx (* 4.6 u)) :y2 (+ cy (* 4.8 u)) :stroke col :line-width sw))
      ('skip-prev
       (funcall emit 'bar :box :x (- cx (* 4.8 u)) :y (- cy (* 4.4 u))
                :w (* 1.8 u) :h (* 8.8 u) :radius (* 0.6 u) :fill col)
       (funcall emit 'tri :triangle
                :p0 (list (+ cx (* 4.6 u)) (- cy (* 4.4 u)))
                :p1 (list (+ cx (* 4.6 u)) (+ cy (* 4.4 u)))
                :p2 (list (- cx (* 2.4 u)) cy)
                :fill col))
      ('skip-next
       (funcall emit 'tri :triangle
                :p0 (list (- cx (* 4.6 u)) (- cy (* 4.4 u)))
                :p1 (list (- cx (* 4.6 u)) (+ cy (* 4.4 u)))
                :p2 (list (+ cx (* 2.4 u)) cy)
                :fill col)
       (funcall emit 'bar :box :x (+ cx (* 3.0 u)) :y (- cy (* 4.4 u))
                :w (* 1.8 u) :h (* 8.8 u) :radius (* 0.6 u) :fill col))
      ((or 'repeat 'repeat-one)
       (funcall emit 't :line :x1 (- cx (* 4.4 u)) :y1 (- cy (* 2.8 u))
                :x2 (+ cx (* 4.2 u)) :y2 (- cy (* 2.8 u)) :stroke col :line-width sw)
       (funcall emit 'ta :line :x1 (+ cx (* 2.2 u)) :y1 (- cy (* 4.8 u))
                :x2 (+ cx (* 4.4 u)) :y2 (- cy (* 2.8 u)) :stroke col :line-width sw)
       (funcall emit 'b :line :x1 (+ cx (* 4.4 u)) :y1 (+ cy (* 2.8 u))
                :x2 (- cx (* 4.2 u)) :y2 (+ cy (* 2.8 u)) :stroke col :line-width sw)
       (funcall emit 'ba :line :x1 (- cx (* 2.2 u)) :y1 (+ cy (* 4.8 u))
                :x2 (- cx (* 4.4 u)) :y2 (+ cy (* 2.8 u)) :stroke col :line-width sw)
       (when (eq name 'repeat-one)
         (funcall emit 'one :circle :cx cx :cy cy :r (* 1.6 u) :fill col)))
      ('shuffle
       (funcall emit 'a :line :x1 (- cx (* 4.8 u)) :y1 (- cy (* 3.0 u))
                :x2 (+ cx (* 4.8 u)) :y2 (+ cy (* 3.0 u)) :stroke col :line-width sw)
       (funcall emit 'b :line :x1 (- cx (* 4.8 u)) :y1 (+ cy (* 3.0 u))
                :x2 (+ cx (* 4.8 u)) :y2 (- cy (* 3.0 u)) :stroke col :line-width sw)
       (funcall emit 'h1 :line :x1 (+ cx (* 2.4 u)) :y1 (- cy (* 4.4 u))
                :x2 (+ cx (* 4.8 u)) :y2 (- cy (* 3.0 u)) :stroke col :line-width sw)
       (funcall emit 'h2 :line :x1 (+ cx (* 2.4 u)) :y1 (+ cy (* 4.4 u))
                :x2 (+ cx (* 4.8 u)) :y2 (+ cy (* 3.0 u)) :stroke col :line-width sw))
      ((or 'volume 'volume-mute)
       (funcall emit 'b :box :x (- cx (* 5.4 u)) :y (- cy (* 2.2 u))
                :w (* 3.0 u) :h (* 4.4 u) :radius (* 0.6 u) :fill col)
       (funcall emit 'c :triangle
                :p0 (list (- cx (* 3.0 u)) cy)
                :p1 (list (+ cx (* 0.8 u)) (- cy (* 4.6 u)))
                :p2 (list (+ cx (* 0.8 u)) (+ cy (* 4.6 u)))
                :fill col)
       (if (eq name 'volume-mute)
           (progn
             (funcall emit 'x1 :line :x1 (+ cx (* 2.2 u)) :y1 (- cy (* 2.2 u))
                      :x2 (+ cx (* 5.6 u)) :y2 (+ cy (* 2.2 u)) :stroke col :line-width sw)
             (funcall emit 'x2 :line :x1 (+ cx (* 5.6 u)) :y1 (- cy (* 2.2 u))
                      :x2 (+ cx (* 2.2 u)) :y2 (+ cy (* 2.2 u)) :stroke col :line-width sw))
         (funcall emit 'w1 :arc :cx (+ cx (* 0.8 u)) :cy cy :r (* 4.2 u) :inner-r (* 3.0 u)
                  :start 315.0 :sweep 90.0 :fill col)))
      ('disc
       (funcall emit 'o :circle :cx cx :cy cy :r (* 5.6 u) :stroke col :line-width sw)
       (funcall emit 'i :circle :cx cx :cy cy :r (* 1.8 u) :fill col))
      ('trash
       (funcall emit 't :line :x1 (- cx (* 4.6 u)) :y1 (- cy (* 3.6 u))
                :x2 (+ cx (* 4.6 u)) :y2 (- cy (* 3.6 u)) :stroke col :line-width sw)
       (funcall emit 'b :box :x (- cx (* 3.6 u)) :y (- cy (* 3.2 u))
                :w (* 7.2 u) :h (* 8.4 u) :radius (* 1.0 u) :stroke col :line-width sw)
       (funcall emit 'l :line :x1 (- cx (* 1.2 u)) :y1 (- cy (* 1.2 u))
                :x2 (- cx (* 1.2 u)) :y2 (+ cy (* 3.2 u)) :stroke col :line-width sw)
       (funcall emit 'r :line :x1 (+ cx (* 1.2 u)) :y1 (- cy (* 1.2 u))
                :x2 (+ cx (* 1.2 u)) :y2 (+ cy (* 3.2 u)) :stroke col :line-width sw))
      ('user
       (funcall emit 'h :circle :cx cx :cy (- cy (* 2.4 u)) :r (* 2.4 u)
                :stroke col :line-width sw)
       (funcall emit 'b :arc :cx cx :cy (+ cy (* 6.2 u)) :r (* 5.4 u) :inner-r (* 4.0 u)
                :start 210.0 :sweep 120.0 :fill col))
      ('flame
       (funcall emit 'o :circle :cx cx :cy (+ cy (* 1.4 u)) :r (* 4.0 u) :fill col)
       (funcall emit 't :triangle :p0 (list cx (- cy (* 5.8 u)))
                :p1 (list (- cx (* 3.8 u)) (+ cy (* 1.6 u)))
                :p2 (list (+ cx (* 3.8 u)) (+ cy (* 1.6 u))) :fill col))
      ('more-horiz
       (funcall emit 'a :circle :cx (- cx (* 4.2 u)) :cy cy :r (* 1.3 u) :fill col)
       (funcall emit 'b :circle :cx cx :cy cy :r (* 1.3 u) :fill col)
       (funcall emit 'c :circle :cx (+ cx (* 4.2 u)) :cy cy :r (* 1.3 u) :fill col))
      ('menu
       (funcall emit 'l1 :line :x1 (- cx (* 5.2 u)) :y1 (- cy (* 3.6 u))
                :x2 (+ cx (* 5.2 u)) :y2 (- cy (* 3.6 u)) :stroke col :line-width sw)
       (funcall emit 'l2 :line :x1 (- cx (* 5.2 u)) :y1 cy
                :x2 (+ cx (* 5.2 u)) :y2 cy :stroke col :line-width sw)
       (funcall emit 'l3 :line :x1 (- cx (* 5.2 u)) :y1 (+ cy (* 3.6 u))
                :x2 (+ cx (* 5.2 u)) :y2 (+ cy (* 3.6 u)) :stroke col :line-width sw))
      ((or 'typography 'type 'font)
       ;; Crisp geometric `Aa' typography glyph on 16x16 grid.
       (funcall emit 'al :line :x1 (- cx (* 5.8 u)) :y1 (+ cy (* 4.4 u))
                :x2 (- cx (* 2.5 u)) :y2 (- cy (* 4.4 u)) :stroke col :line-width sw)
       (funcall emit 'ar :line :x1 (- cx (* 2.5 u)) :y1 (- cy (* 4.4 u))
                :x2 (+ cx (* 0.8 u)) :y2 (+ cy (* 4.4 u)) :stroke col :line-width sw)
       (funcall emit 'ab :line :x1 (- cx (* 4.6 u)) :y1 (+ cy (* 1.5 u))
                :x2 (- cx (* 0.4 u)) :y2 (+ cy (* 1.5 u)) :stroke col :line-width sw)
       (funcall emit 'ao :circle :cx (+ cx (* 3.5 u)) :cy (+ cy (* 2.1 u))
                :r (* 2.1 u) :stroke col :line-width sw)
       (funcall emit 'as :line :x1 (+ cx (* 5.6 u)) :y1 (- cy (* 0.2 u))
                :x2 (+ cx (* 5.6 u)) :y2 (+ cy (* 4.4 u)) :stroke col :line-width sw))
      ((or 'contrast 'theme-auto 'theme-native)
       ;; Half-lit contrast circle representing Native / Follow-Emacs appearance.
       (funcall emit 'o :circle :cx cx :cy cy :r (* 5.2 u) :stroke col :line-width sw)
       (funcall emit 'h :arc :cx cx :cy cy :r (* 5.0 u) :inner-r 0.0
                :start 90.0 :sweep 180.0 :fill col))
      ((or 'sun 'theme-light)
       ;; Crisp 8-ray daylight sun ring with clear ray separation at 12dp.
       (funcall emit 'c :circle :cx cx :cy cy :r (* 2.4 u)
                :stroke col :line-width (* 0.92 sw))
       (let ((r1 (* 4.2 u))
             (r2 (* 6.0 u))
             (d1 (* 2.97 u))
             (d2 (* 4.24 u)))
         (funcall emit 'r0 :line :x1 (+ cx r1) :y1 cy :x2 (+ cx r2) :y2 cy :stroke col :line-width sw)
         (funcall emit 'r1 :line :x1 (- cx r2) :y1 cy :x2 (- cx r1) :y2 cy :stroke col :line-width sw)
         (funcall emit 'r2 :line :x1 cx :y1 (+ cy r1) :x2 cx :y2 (+ cy r2) :stroke col :line-width sw)
         (funcall emit 'r3 :line :x1 cx :y1 (- cy r2) :x2 cx :y2 (- cy r1) :stroke col :line-width sw)
         (funcall emit 'r4 :line :x1 (+ cx d1) :y1 (+ cy d1) :x2 (+ cx d2) :y2 (+ cy d2) :stroke col :line-width sw)
         (funcall emit 'r5 :line :x1 (- cx d2) :y1 (- cy d2) :x2 (- cx d1) :y2 (- cy d1) :stroke col :line-width sw)
         (funcall emit 'r6 :line :x1 (+ cx d1) :y1 (- cy d1) :x2 (+ cx d2) :y2 (- cy d2) :stroke col :line-width sw)
         (funcall emit 'r7 :line :x1 (- cx d2) :y1 (+ cy d2) :x2 (- cx d1) :y2 (+ cy d1) :stroke col :line-width sw)))
      ((or 'moon 'theme-dark)
       ;; Clean crescent moon contour independent of surface background fill.
       (let ((pts '((1.6 -5.2) (-1.2 -4.7) (-3.7 -3.0) (-5.0 -0.4) (-5.0 2.4)
                    (-3.6 4.8) (-1.0 6.0) (2.0 6.0) (4.6 4.7) (5.7 3.2)
                    (3.4 3.6) (1.0 2.8) (-0.6 1.1) (-1.2 -1.3) (-0.5 -3.6)
                    (1.2 -4.9) (1.6 -5.2)))
             (idx 0))
         (while (cdr pts)
           (let ((p0 (car pts))
                 (p1 (cadr pts)))
             (funcall emit (format "m%d" idx) :line
                      :x1 (+ cx (* (car p0) u)) :y1 (+ cy (* (cadr p0) u))
                      :x2 (+ cx (* (car p1) u)) :y2 (+ cy (* (cadr p1) u))
                      :stroke col :line-width (* 0.92 sw)))
           (setq pts (cdr pts)
                 idx (1+ idx)))))
      ((or 'settings 'gear 'preferences)
       ;; Crisp 6-tooth gear wheel with distinct inner axle ring.
       (funcall emit 'ri :circle :cx cx :cy cy :r (* 3.7 u) :stroke col :line-width sw)
       (funcall emit 'ax :circle :cx cx :cy cy :r (* 1.45 u) :fill col)
       (let ((r1 (* 3.6 u))
             (r2 (* 5.6 u))
             (tw (* 1.85 u)))
         (dotimes (i 6)
           (let* ((ang (* i (/ float-pi 3.0)))
                  (ca (cos ang))
                  (sa (sin ang)))
             (funcall emit (format "gt%d" i) :line
                      :x1 (+ cx (* r1 ca)) :y1 (+ cy (* r1 sa))
                      :x2 (+ cx (* r2 ca)) :y2 (+ cy (* r2 sa))
                      :stroke col :line-width tw)))))
      ('palette
       (funcall emit 'o :arc :cx cx :cy cy :r (* 5.6 u) :inner-r (* 4.2 u)
                :start 35.0 :sweep 295.0 :fill col)
       (funcall emit 'n :circle :cx (+ cx (* 3.2 u)) :cy (+ cy (* 1.8 u)) :r (* 1.35 u) :stroke col :line-width (* 0.9 sw))
       (funcall emit 'd1 :circle :cx (- cx (* 2.3 u)) :cy (- cy (* 1.6 u)) :r (* 1.05 u) :fill col)
       (funcall emit 'd2 :circle :cx (+ cx (* 0.6 u)) :cy (- cy (* 2.6 u)) :r (* 1.05 u) :fill col)
       (funcall emit 'd3 :circle :cx (- cx (* 1.8 u)) :cy (+ cy (* 2.1 u)) :r (* 1.05 u) :fill col))
      ('comment
       (funcall emit 'b :box :x (- cx (* 5.4 u)) :y (- cy (* 4.4 u))
                :w (* 10.8 u) :h (* 7.2 u) :radius (* 2.0 u) :stroke col :line-width sw)
       (funcall emit 't :triangle
                :p0 (list (- cx (* 2.4 u)) (+ cy (* 2.4 u)))
                :p1 (list (- cx (* 3.4 u)) (+ cy (* 5.4 u)))
                :p2 (list (+ cx (* 0.4 u)) (+ cy (* 2.4 u)))
                :fill col))
      ('record
       (funcall emit 'o :circle :cx cx :cy cy :r (* 5.6 u) :stroke col :line-width sw)
       (funcall emit 'i :circle :cx cx :cy cy :r (* 2.6 u) :fill col))
      ('stop
       (funcall emit 'b :box :x (- cx (* 4.2 u)) :y (- cy (* 4.2 u))
                :w (* 8.4 u) :h (* 8.4 u) :radius (* 1.4 u) :fill col))
      ((or 'scissors 'cut)
       (funcall emit 'c1 :circle :cx (- cx (* 3.4 u)) :cy (- cy (* 3.0 u))
                :r (* 2.1 u) :stroke col :line-width sw)
       (funcall emit 'c2 :circle :cx (- cx (* 3.4 u)) :cy (+ cy (* 3.0 u))
                :r (* 2.1 u) :stroke col :line-width sw)
       (funcall emit 'b1 :line :x1 (- cx (* 1.6 u)) :y1 (- cy (* 1.6 u))
                :x2 (+ cx (* 5.4 u)) :y2 (+ cy (* 3.8 u)) :stroke col :line-width sw)
       (funcall emit 'b2 :line :x1 (- cx (* 1.6 u)) :y1 (+ cy (* 1.6 u))
                :x2 (+ cx (* 5.4 u)) :y2 (- cy (* 3.8 u)) :stroke col :line-width sw))
      ((or 'video 'camera)
       (funcall emit 'b :box :x (- cx (* 5.8 u)) :y (- cy (* 3.8 u))
                :w (* 7.8 u) :h (* 7.6 u) :radius (* 1.4 u) :stroke col :line-width sw)
       (funcall emit 'l1 :line :x1 (+ cx (* 2.2 u)) :y1 (- cy (* 1.2 u))
                :x2 (+ cx (* 5.6 u)) :y2 (- cy (* 3.4 u)) :stroke col :line-width sw)
       (funcall emit 'l2 :line :x1 (+ cx (* 5.6 u)) :y1 (- cy (* 3.4 u))
                :x2 (+ cx (* 5.6 u)) :y2 (+ cy (* 3.4 u)) :stroke col :line-width sw)
       (funcall emit 'l3 :line :x1 (+ cx (* 5.6 u)) :y1 (+ cy (* 3.4 u))
                :x2 (+ cx (* 2.2 u)) :y2 (+ cy (* 1.2 u)) :stroke col :line-width sw))
      ('mic
       (funcall emit 'c :box :x (- cx (* 2.2 u)) :y (- cy (* 5.6 u))
                :w (* 4.4 u) :h (* 6.8 u) :radius (* 2.2 u) :stroke col :line-width sw)
       (funcall emit 'a :arc :cx cx :cy (- cy (* 0.8 u)) :r (* 4.6 u) :inner-r (* 3.3 u)
                :start 0.0 :sweep 180.0 :fill col)
       (funcall emit 's :line :x1 cx :y1 (+ cy (* 3.6 u)) :x2 cx :y2 (+ cy (* 5.8 u))
                :stroke col :line-width sw))
      ((or 'crop 'maximize)
       (funcall emit 'tl1 :line :x1 (- cx (* 5.2 u)) :y1 (- cy (* 2.0 u))
                :x2 (- cx (* 5.2 u)) :y2 (- cy (* 5.2 u)) :stroke col :line-width sw)
       (funcall emit 'tl2 :line :x1 (- cx (* 5.2 u)) :y1 (- cy (* 5.2 u))
                :x2 (- cx (* 2.0 u)) :y2 (- cy (* 5.2 u)) :stroke col :line-width sw)
       (funcall emit 'tr1 :line :x1 (+ cx (* 2.0 u)) :y1 (- cy (* 5.2 u))
                :x2 (+ cx (* 5.2 u)) :y2 (- cy (* 5.2 u)) :stroke col :line-width sw)
       (funcall emit 'tr2 :line :x1 (+ cx (* 5.2 u)) :y1 (- cy (* 5.2 u))
                :x2 (+ cx (* 5.2 u)) :y2 (- cy (* 2.0 u)) :stroke col :line-width sw)
       (funcall emit 'bl1 :line :x1 (- cx (* 5.2 u)) :y1 (+ cy (* 2.0 u))
                :x2 (- cx (* 5.2 u)) :y2 (+ cy (* 5.2 u)) :stroke col :line-width sw)
       (funcall emit 'bl2 :line :x1 (- cx (* 5.2 u)) :y1 (+ cy (* 5.2 u))
                :x2 (- cx (* 2.0 u)) :y2 (+ cy (* 5.2 u)) :stroke col :line-width sw)
       (funcall emit 'br1 :line :x1 (+ cx (* 2.0 u)) :y1 (+ cy (* 5.2 u))
                :x2 (+ cx (* 5.2 u)) :y2 (+ cy (* 5.2 u)) :stroke col :line-width sw)
       (funcall emit 'br2 :line :x1 (+ cx (* 5.2 u)) :y1 (+ cy (* 5.2 u))
                :x2 (+ cx (* 5.2 u)) :y2 (+ cy (* 2.0 u)) :stroke col :line-width sw))
      ((or 'captions 'subtitles)
       (funcall emit 'b :box :x (- cx (* 5.8 u)) :y (- cy (* 4.4 u))
                :w (* 11.6 u) :h (* 8.8 u) :radius (* 1.6 u) :stroke col :line-width sw)
       (funcall emit 'l1 :line :x1 (- cx (* 3.6 u)) :y1 (+ cy (* 0.2 u))
                :x2 (+ cx (* 3.6 u)) :y2 (+ cy (* 0.2 u)) :stroke col :line-width sw)
       (funcall emit 'l2 :line :x1 (- cx (* 2.4 u)) :y1 (+ cy (* 2.4 u))
                :x2 (+ cx (* 2.4 u)) :y2 (+ cy (* 2.4 u)) :stroke col :line-width sw))
      ((or 'copy 'clipboard)
       (funcall emit 'b1 :box :x (- cx (* 4.8 u)) :y (- cy (* 4.8 u))
                :w (* 7.2 u) :h (* 7.2 u) :radius (* 1.2 u) :stroke col :line-width sw)
       (funcall emit 'b2 :box :x (- cx (* 2.0 u)) :y (- cy (* 2.0 u))
                :w (* 7.2 u) :h (* 7.2 u) :radius (* 1.2 u) :stroke col :line-width sw))
      ('undo
       (funcall emit 'a :arc :cx (+ cx (* 0.6 u)) :cy (+ cy (* 1.0 u))
                :r (* 4.6 u) :inner-r (* 3.2 u)
                :start 195.0 :sweep 215.0 :fill col)
       (funcall emit 'h :triangle
                :p0 (list (- cx (* 5.4 u)) (- cy (* 1.0 u)))
                :p1 (list (- cx (* 1.8 u)) (- cy (* 4.0 u)))
                :p2 (list (- cx (* 1.8 u)) (+ cy (* 1.2 u)))
                :fill col))
      ('redo
       (funcall emit 'a :arc :cx (- cx (* 0.6 u)) :cy (+ cy (* 1.0 u))
                :r (* 4.6 u) :inner-r (* 3.2 u)
                :start 310.0 :sweep 215.0 :fill col)
       (funcall emit 'h :triangle
                :p0 (list (+ cx (* 5.4 u)) (- cy (* 1.0 u)))
                :p1 (list (+ cx (* 1.8 u)) (- cy (* 4.0 u)))
                :p2 (list (+ cx (* 1.8 u)) (+ cy (* 1.2 u)))
                :fill col))
      ((or 'grip 'grip-vertical)
       (let ((dx (* 2.2 u))
             (ys (list (- cy (* 3.8 u)) cy (+ cy (* 3.8 u))))
             (dr (* 1.12 u)))
         (dotimes (ri 3)
           (let ((ry (nth ri ys)))
             (funcall emit (format "gl%d" ri) :circle :cx (- cx dx) :cy ry :r dr :fill col)
             (funcall emit (format "gr%d" ri) :circle :cx (+ cx dx) :cy ry :r dr :fill col)))))
      ((or 'eye 'eye-off)
       (funcall emit 'u1 :line :x1 (- cx (* 5.8 u)) :y1 cy
                :x2 (- cx (* 2.4 u)) :y2 (- cy (* 3.3 u)) :stroke col :line-width sw)
       (funcall emit 'u2 :line :x1 (- cx (* 2.4 u)) :y1 (- cy (* 3.3 u))
                :x2 (+ cx (* 2.4 u)) :y2 (- cy (* 3.3 u)) :stroke col :line-width sw)
       (funcall emit 'u3 :line :x1 (+ cx (* 2.4 u)) :y1 (- cy (* 3.3 u))
                :x2 (+ cx (* 5.8 u)) :y2 cy :stroke col :line-width sw)
       (funcall emit 'l1 :line :x1 (- cx (* 5.8 u)) :y1 cy
                :x2 (- cx (* 2.4 u)) :y2 (+ cy (* 3.3 u)) :stroke col :line-width sw)
       (funcall emit 'l2 :line :x1 (- cx (* 2.4 u)) :y1 (+ cy (* 3.3 u))
                :x2 (+ cx (* 2.4 u)) :y2 (+ cy (* 3.3 u)) :stroke col :line-width sw)
       (funcall emit 'l3 :line :x1 (+ cx (* 2.4 u)) :y1 (+ cy (* 3.3 u))
                :x2 (+ cx (* 5.8 u)) :y2 cy :stroke col :line-width sw)
       (if (eq name 'eye-off)
           (funcall emit 'sl :line :x1 (- cx (* 4.8 u)) :y1 (+ cy (* 4.8 u))
                    :x2 (+ cx (* 4.8 u)) :y2 (- cy (* 4.8 u)) :stroke col :line-width sw)
         (funcall emit 'pu :circle :cx cx :cy cy :r (* 1.75 u) :fill col)))
      ('pin-top
       (funcall emit 'bar :line :x1 (- cx (* 4.4 u)) :y1 (- cy (* 4.8 u))
                :x2 (+ cx (* 4.4 u)) :y2 (- cy (* 4.8 u)) :stroke col :line-width sw)
       (funcall emit 'st :line :x1 cx :y1 (- cy (* 2.2 u))
                :x2 cx :y2 (+ cy (* 5.2 u)) :stroke col :line-width sw)
       (funcall emit 'wl :line :x1 (- cx (* 3.3 u)) :y1 (+ cy (* 1.1 u))
                :x2 cx :y2 (- cy (* 2.3 u)) :stroke col :line-width sw)
       (funcall emit 'wr :line :x1 cx :y1 (- cy (* 2.3 u))
                :x2 (+ cx (* 3.3 u)) :y2 (+ cy (* 1.1 u)) :stroke col :line-width sw))
      ('pin
       (funcall emit 'hd :box :x (- cx (* 3.4 u)) :y (- cy (* 5.0 u))
                :w (* 6.8 u) :h (* 4.8 u) :radius (* 1.3 u) :stroke col :line-width sw)
       (funcall emit 'br :line :x1 (- cx (* 4.6 u)) :y1 (+ cy (* 0.2 u))
                :x2 (+ cx (* 4.6 u)) :y2 (+ cy (* 0.2 u)) :stroke col :line-width sw)
       (funcall emit 'nd :line :x1 cx :y1 (+ cy (* 0.4 u))
                :x2 cx :y2 (+ cy (* 5.4 u)) :stroke col :line-width sw))
      ('bell
       (funcall emit 'dm :arc :cx cx :cy (- cy (* 0.6 u))
                :r (* 4.2 u) :inner-r (* 2.9 u) :start 180.0 :sweep 180.0 :fill col)
       (funcall emit 'sl :line :x1 (- cx (* 3.55 u)) :y1 (- cy (* 0.6 u))
                :x2 (- cx (* 4.4 u)) :y2 (+ cy (* 2.8 u)) :stroke col :line-width sw)
       (funcall emit 'sr :line :x1 (+ cx (* 3.55 u)) :y1 (- cy (* 0.6 u))
                :x2 (+ cx (* 4.4 u)) :y2 (+ cy (* 2.8 u)) :stroke col :line-width sw)
       (funcall emit 'rm :line :x1 (- cx (* 5.2 u)) :y1 (+ cy (* 2.8 u))
                :x2 (+ cx (* 5.2 u)) :y2 (+ cy (* 2.8 u)) :stroke col :line-width sw)
       (funcall emit 'cl :circle :cx cx :cy (+ cy (* 4.7 u)) :r (* 1.15 u) :fill col))
      ('upload
       (funcall emit 's :line :x1 cx :y1 (+ cy (* 2.6 u)) :x2 cx :y2 (- cy (* 4.6 u))
                :stroke col :line-width sw)
       (funcall emit 'l :line :x1 (- cx (* 3.0 u)) :y1 (- cy (* 1.6 u))
                :x2 cx :y2 (- cy (* 4.6 u)) :stroke col :line-width sw)
       (funcall emit 'r :line :x1 (+ cx (* 3.0 u)) :y1 (- cy (* 1.6 u))
                :x2 cx :y2 (- cy (* 4.6 u)) :stroke col :line-width sw)
       (funcall emit 'b :line :x1 (- cx (* 4.6 u)) :y1 (+ cy (* 4.8 u))
                :x2 (+ cx (* 4.6 u)) :y2 (+ cy (* 4.8 u)) :stroke col :line-width sw))
      ('columns
       (funcall emit 'f :box :x (- cx (* 5.6 u)) :y (- cy (* 4.6 u))
                :w (* 11.2 u) :h (* 9.2 u) :radius (* 1.4 u) :stroke col :line-width sw)
       (funcall emit 'c1 :line :x1 (- cx (* 1.9 u)) :y1 (- cy (* 4.4 u))
                :x2 (- cx (* 1.9 u)) :y2 (+ cy (* 4.4 u)) :stroke col :line-width sw)
       (funcall emit 'c2 :line :x1 (+ cx (* 1.9 u)) :y1 (- cy (* 4.4 u))
                :x2 (+ cx (* 1.9 u)) :y2 (+ cy (* 4.4 u)) :stroke col :line-width sw))
      (_
       (funcall emit 'dot :circle :cx cx :cy cy :r (* 4.0 u) :fill col)))))

(defun egaf--emit-vector-commands (scene ops-cell visited-items key-prefix
                                         gid z props lx ly w h opac)
  "Emit pixel-exact or scalable `<svg viewBox>' GPU commands for `egaf-vector'."
  (let* ((vb (plist-get props :view-box))
         (pixel-p (or (null vb) (memq vb '(pixel auto))))
         (vbx (if (and (not pixel-p) (consp vb) (>= (length vb) 4)) (float (nth 0 vb)) 0.0))
         (vby (if (and (not pixel-p) (consp vb) (>= (length vb) 4)) (float (nth 1 vb)) 0.0))
         (vbw (max 1.0 (cond (pixel-p (max 1.0 w))
                             ((and (consp vb) (>= (length vb) 4)) (float (nth 2 vb)))
                             ((and (consp vb) (>= (length vb) 2)) (float (nth 0 vb)))
                             (t (max 1.0 w)))))
         (vbh (max 1.0 (cond (pixel-p (max 1.0 h))
                             ((and (consp vb) (>= (length vb) 4)) (float (nth 3 vb)))
                             ((and (consp vb) (>= (length vb) 2)) (float (nth 1 vb)))
                             (t (max 1.0 h)))))
         (sx (/ w vbw))
         (sy (/ h vbh))
         (sr (* 0.5 (+ sx sy)))
         (off-x (- lx (* vbx sx)))
         (off-y (- ly (* vby sy)))
         (mpt (lambda (pt)
                (list (+ off-x (* (float (or (car pt) 0.0)) sx))
                      (+ off-y (* (float (or (if (consp (cdr pt)) (cadr pt) (cdr pt)) 0.0)) sy)))))
         (render-fn (plist-get props :render))
         (static-cmds (plist-get props :commands))
         (raw-dyn (and (functionp render-fn) (funcall render-fn w h)))
         (geom-sig (list gid z lx ly w h opac))
         (vcache (egaf--scene-vec-cache scene))
         (prev-vec (gethash key-prefix vcache)))
    (if (and prev-vec
             (eq (nth 0 prev-vec) static-cmds)
             (eq (nth 1 prev-vec) raw-dyn)
             (equal (nth 2 prev-vec) geom-sig)
             (let ((pairs (nth 3 prev-vec)))
               (or (null pairs)
                   (gethash (caar pairs) (egaf--scene-live-items scene)))))
        (let ((id-map (egaf--scene-id-to-item scene)))
          (dolist (pair (nth 3 prev-vec))
            (puthash (car pair) t visited-items)
            (when egaf--scene-sub-ctx
              (push (car pair) (car (aref egaf--scene-sub-ctx 3))))
            (when (cdr pair)
              (puthash (cdr pair) (car pair) id-map)
              (when egaf--scene-sub-ctx
                (push (cons (cdr pair) (car pair))
                      (car (aref egaf--scene-sub-ctx 5)))))))
      (let* ((dyn-cmds (and raw-dyn (egaf--flatten-vector-cmds raw-dyn)))
             (cmds (if static-cmds (append static-cmds dyn-cmds) dyn-cmds))
             (id-pool (or (and prev-vec (vectorp (nth 4 prev-vec)) (nth 4 prev-vec))
                          (make-vector 64 0)))
             (pool-cap (length id-pool))
             (pool-idx 0)
             (ord 10)
             (emitted-pairs nil)
             (cur-cid nil)
             (cur-opac opac)
             (id-to-item (egaf--scene-id-to-item scene))
             (alloc-id
              (lambda ()
                (if cur-cid
                    (let ((nid (egaf--scene-intern-id scene (cons key-prefix cur-cid))))
                      (puthash cur-cid nid id-to-item)
                      (when egaf--scene-sub-ctx
                        (push (cons cur-cid nid) (car (aref egaf--scene-sub-ctx 5))))
                      nid)
                  (when (>= pool-idx pool-cap)
                    (let* ((add (max 64 pool-cap))
                           (grown (make-vector (+ pool-cap add) 0)))
                      (dotimes (k pool-cap)
                        (aset grown k (aref id-pool k)))
                      (setq id-pool grown
                            pool-cap (+ pool-cap add))))
                  (let ((pid (aref id-pool pool-idx)))
                    (when (zerop pid)
                      (setq pid (egaf--scene-next-id scene))
                      (setf (egaf--scene-next-id scene) (1+ pid))
                      (aset id-pool pool-idx pid))
                    (setq pool-idx (1+ pool-idx))
                    pid))))
             (commit-op
              (lambda (id op)
                (setq ord (1+ ord))
                (push (cons id cur-cid) emitted-pairs)
                (egaf--scene-emit-item scene ops-cell visited-items op)))
             (emit
              (lambda (_sub head &rest args)
                (let ((id (funcall alloc-id))
                      (o ord))
                  (funcall commit-op id
                           (append (list head id :group gid :z z :order o :opacity cur-opac)
                                   args))))))
        (dolist (cmd cmds)
          (let ((kind (car cmd))
                (pl (cdr cmd)))
            (setq cur-cid nil
                  cur-opac opac)
            (pcase kind
              (:rect
               (let ((rx 0.0) (ry 0.0) (rw 10.0) (rh 10.0)
                     (rad nil) (fill nil) (grad nil) (stroke nil) (lw 1.0)
                     (p pl))
                 (while p
                   (let ((k (car p)) (v (cadr p)))
                     (cl-case k
                       (:x          (setq rx (float (or v 0.0))))
                       (:y          (setq ry (float (or v 0.0))))
                       (:w          (setq rw (float (or v 10.0))))
                       (:h          (setq rh (float (or v 10.0))))
                       (:fill       (setq fill v))
                       (:stroke     (setq stroke v))
                       (:line-width (setq lw (float (or v 1.0))))
                       (:radius     (setq rad v))
                       (:gradient   (setq grad v))
                       (:id         (setq cur-cid v))
                       (:opacity    (setq cur-opac (* opac (float (or v 1.0)))))))
                   (setq p (cddr p)))
                 (let* ((mx-v (+ off-x (* rx sx)))
                        (my-v (+ off-y (* ry sy)))
                        (mw-v (* rw sx))
                        (mh-v (* rh sy))
                        (rr (and rad (egaf--clamp-radius-spec rad mw-v mh-v)))
                        (id (funcall alloc-id))
                        (o ord)
                        (tail nil))
                   (when stroke
                     (setq tail (list :stroke stroke :line-width lw)))
                   (when grad
                     (when-let* ((cg (egaf--compile-gradient grad mx-v my-v mw-v mh-v)))
                       (when (and (car cg) (not fill))
                         (setq fill (car cg)))
                       (setq tail (cons :gradient (cons (cdr cg) tail)))))
                   (when fill
                     (setq tail (cons :fill (cons fill tail))))
                   (when rr
                     (setq tail (cons :radius (cons rr tail))))
                   (funcall commit-op id
                            (nconc (list :box id :group gid :z z :order o :opacity cur-opac
                                         :x mx-v :y my-v :w mw-v :h mh-v)
                                   tail)))))
              (:line
               (let ((x1 nil) (y1 nil) (x2 nil) (y2 nil)
                     (fr nil) (to nil) (stroke nil) (color nil) (lw 1.5)
                     (p pl))
                 (while p
                   (let ((k (car p)) (v (cadr p)))
                     (cl-case k
                       (:x1         (setq x1 v))
                       (:y1         (setq y1 v))
                       (:x2         (setq x2 v))
                       (:y2         (setq y2 v))
                       (:stroke     (setq stroke v))
                       (:color      (setq color v))
                       (:line-width (setq lw (float (or v 1.5))))
                       (:from       (setq fr v))
                       (:to         (setq to v))
                       (:id         (setq cur-cid v))
                       (:opacity    (setq cur-opac (* opac (float (or v 1.0)))))))
                   (setq p (cddr p)))
                 (let ((id (funcall alloc-id))
                       (o ord))
                   (funcall commit-op id
                            (list :line id :group gid :z z :order o :opacity cur-opac
                                  :x1 (+ off-x (* (float (or x1 (car-safe fr) 0.0)) sx))
                                  :y1 (+ off-y (* (float (or y1 (cadr fr) 0.0)) sy))
                                  :x2 (+ off-x (* (float (or x2 (car-safe to) 0.0)) sx))
                                  :y2 (+ off-y (* (float (or y2 (cadr to) 0.0)) sy))
                                  :stroke (or stroke color "#3b82f6")
                                  :line-width lw)))))
              (:polyline
               (let ((raw-pts nil) (stroke nil) (color nil) (lw 2.0) (under nil)
                     (p pl))
                 (while p
                   (let ((k (car p)) (v (cadr p)))
                     (cl-case k
                       (:points     (setq raw-pts v))
                       (:stroke     (setq stroke v))
                       (:color      (setq color v))
                       (:line-width (setq lw (float (or v 2.0))))
                       (:fill-under (setq under v))
                       (:id         (setq cur-cid v))
                       (:opacity    (setq cur-opac (* opac (float (or v 1.0)))))))
                   (setq p (cddr p)))
                 (when (and (consp raw-pts) (consp (cdr raw-pts)))
                   (let* ((eff-stroke (or stroke color "#38bdf8"))
                          (base-y (+ ly h))
                          (p0 (car raw-pts))
                          (ax (+ off-x (* (float (or (car p0) 0.0)) sx)))
                          (ay (+ off-y (* (float (or (if (consp (cdr p0)) (cadr p0) (cdr p0)) 0.0)) sy))))
                     (setq cur-cid nil)
                     (dolist (pt (cdr raw-pts))
                       (let ((bx (+ off-x (* (float (or (car pt) 0.0)) sx)))
                             (by (+ off-y (* (float (or (if (consp (cdr pt)) (cadr pt) (cdr pt)) 0.0)) sy))))
                         (when under
                           (let ((id1 (funcall alloc-id))
                                 (o1 ord))
                             (funcall commit-op id1
                                      (list :triangle id1 :group gid :z z :order o1 :opacity cur-opac
                                            :p0 (list ax ay) :p1 (list ax base-y) :p2 (list bx base-y)
                                            :fill under)))
                           (let ((id2 (funcall alloc-id))
                                 (o2 ord))
                             (funcall commit-op id2
                                      (list :triangle id2 :group gid :z z :order o2 :opacity cur-opac
                                            :p0 (list ax ay) :p1 (list bx base-y) :p2 (list bx by)
                                            :fill under))))
                         (let ((lid (funcall alloc-id))
                               (lo ord))
                           (funcall commit-op lid
                                    (list :line lid :group gid :z z :order lo :opacity cur-opac
                                          :x1 ax :y1 ay :x2 bx :y2 by
                                          :stroke eff-stroke :line-width lw)))
                         (setq ax bx ay by)))))))
              (:text
               (let ((tx 0.0) (ty 0.0) (sz 11.0) (col "#8b92a0")
                     (txt "") (al 'left) (val 'middle) (fnt nil) (wt nil)
                     (p pl))
                 (while p
                   (let ((k (car p)) (v (cadr p)))
                     (cl-case k
                       (:x       (setq tx (float (or v 0.0))))
                       (:y       (setq ty (float (or v 0.0))))
                       (:text    (setq txt (or v "")))
                       (:size    (setq sz (float (or v 11.0))))
                       (:color   (setq col (or v "#8b92a0")))
                       (:font    (setq fnt v))
                       (:weight  (setq wt v))
                       (:align   (setq al (or v 'left)))
                       (:valign  (setq val (or v 'middle)))
                       (:id      (setq cur-cid v))
                       (:opacity (setq cur-opac (* opac (float (or v 1.0)))))))
                   (setq p (cddr p)))
                 (unless (string-empty-p txt)
                   (let ((id (funcall alloc-id))
                         (o ord)
                         (tail nil))
                     (when wt  (setq tail (list :weight wt)))
                     (when fnt (setq tail (cons :font (cons fnt tail))))
                     (funcall commit-op id
                              (nconc (list :text id :group gid :z z :order o :opacity cur-opac
                                           :x (+ off-x (* tx sx)) :y (+ off-y (* ty sy))
                                           :size sz :color col :text txt
                                           :align al :valign val)
                                     tail))))))
              (:circle
               (setq cur-cid (plist-get pl :id))
               (when (plist-member pl :opacity)
                 (setq cur-opac (* opac (float (or (plist-get pl :opacity) 1.0)))))
               (let ((id (funcall alloc-id))
                     (o ord)
                     (tail nil))
                 (when-let* ((s (plist-get pl :stroke)))
                   (setq tail (list :stroke s :line-width (float (or (plist-get pl :line-width) 1.5)))))
                 (when-let* ((f (plist-get pl :fill)))
                   (setq tail (cons :fill (cons f tail))))
                 (funcall commit-op id
                          (nconc (list :circle id :group gid :z z :order o :opacity cur-opac
                                       :cx (+ off-x (* (float (or (plist-get pl :cx) 0.0)) sx))
                                       :cy (+ off-y (* (float (or (plist-get pl :cy) 0.0)) sy))
                                       :r (* sr (float (or (plist-get pl :r) 4.0))))
                                 tail))))
              (:triangle
               (setq cur-cid (plist-get pl :id))
               (when (plist-member pl :opacity)
                 (setq cur-opac (* opac (float (or (plist-get pl :opacity) 1.0)))))
               (let ((id (funcall alloc-id))
                     (o ord)
                     (tail nil))
                 (when-let* ((s (plist-get pl :stroke)))
                   (setq tail (list :stroke s :line-width (float (or (plist-get pl :line-width) 1.5)))))
                 (when-let* ((f (plist-get pl :fill)))
                   (setq tail (cons :fill (cons f tail))))
                 (funcall commit-op id
                          (nconc (list :triangle id :group gid :z z :order o :opacity cur-opac
                                       :p0 (funcall mpt (or (plist-get pl :p0) '(0 0)))
                                       :p1 (funcall mpt (or (plist-get pl :p1) '(0 0)))
                                       :p2 (funcall mpt (or (plist-get pl :p2) '(0 0))))
                                 tail))))
              (:curve
               (setq cur-cid (plist-get pl :id))
               (when (plist-member pl :opacity)
                 (setq cur-opac (* opac (float (or (plist-get pl :opacity) 1.0)))))
               (funcall emit 0 :curve
                        :p0 (funcall mpt (or (plist-get pl :p0) '(0 0)))
                        :p1 (funcall mpt (or (plist-get pl :p1) '(0 0)))
                        :p2 (funcall mpt (or (plist-get pl :p2) '(0 0)))
                        :p3 (funcall mpt (or (plist-get pl :p3) '(0 0)))
                        :stroke (or (plist-get pl :stroke) (plist-get pl :color) "#38bdf8")
                        :line-width (float (or (plist-get pl :line-width) 2.0))))
              ((or :arc :pie)
               (setq cur-cid (plist-get pl :id))
               (when (plist-member pl :opacity)
                 (setq cur-opac (* opac (float (or (plist-get pl :opacity) 1.0)))))
               (let ((args (list :cx (+ off-x (* (float (or (plist-get pl :cx) 0.0)) sx))
                                 :cy (+ off-y (* (float (or (plist-get pl :cy) 0.0)) sy))
                                 :r (* sr (float (or (plist-get pl :r) 16.0)))
                                 :inner-r (* sr (float (or (plist-get pl :inner-r) 0.0)))
                                 :start (float (or (plist-get pl :start) 0.0))
                                 :sweep (float (or (plist-get pl :sweep) 360.0)))))
                 (when-let* ((f (plist-get pl :fill))) (setq args (append args (list :fill f))))
                 (when-let* ((s (plist-get pl :stroke)))
                   (setq args (append args (list :stroke s :line-width (float (or (plist-get pl :line-width) 1.5))))))
                 (apply emit 0 kind args)))
              (:polygon
               (setq cur-cid nil)
               (when (plist-member pl :opacity)
                 (setq cur-opac (* opac (float (or (plist-get pl :opacity) 1.0)))))
               (let ((pts (mapcar mpt (plist-get pl :points)))
                     (fill (plist-get pl :fill))
                     (stroke (plist-get pl :stroke))
                     (lw (float (or (plist-get pl :line-width) 1.5))))
                 (when (and fill (>= (length pts) 3))
                   (let ((origin (car pts)))
                     (cl-loop for p on (cdr pts) while (cdr p) do
                              (funcall emit 0 :triangle
                                       :p0 origin :p1 (car p) :p2 (cadr p) :fill fill))))
                 (when (and stroke (>= (length pts) 2))
                   (let ((closed (append pts (list (car pts)))))
                     (cl-loop for p on closed while (cdr p)
                              for a = (car p) for b = (cadr p) do
                              (funcall emit 0 :line
                                       :x1 (car a) :y1 (cadr a) :x2 (car b) :y2 (cadr b)
                                       :stroke stroke :line-width lw)))))))))
        (puthash key-prefix
                 (list static-cmds raw-dyn geom-sig (nreverse emitted-pairs) id-pool)
                 vcache)))))

;;;; In-Canvas Native Editable Text Renderer (`egaf-editable')

(defun egaf--editable-line-records (str)
  "Split STR by newline into `((LINE START-IDX END-IDX) ...)' records."
  (let ((lines (split-string str "\n" nil))
        (pos 0)
        (out nil))
    (dolist (ln lines)
      (let ((end (+ pos (length ln))))
        (push (list ln pos end) out)
        (setq pos (1+ end))))
    (nreverse out)))

(defun egaf--emit-editable (scene ops-cell visited-items texts-cell
                                  key gid z props lx ly w h opac style edit-state
                                  &optional lbox)
  "Render in-canvas editable text (single-line or `:multiline'), selection & caret."
  (let* ((multiline (plist-get props :multiline))
         (pad (egaf--norm-padding (or (plist-get props :padding)
                                      (if multiline '(8 10) '(0 10)))))
         (pt (nth 0 pad)) (pr (nth 1 pad)) (pb (nth 2 pad)) (pl (nth 3 pad))
         (ix (+ lx pl))
         (iy (+ ly pt))
         (iw (max 4.0 (- w pl pr)))
         (ih (max 4.0 (- h pt pb)))
         (sz (float (or (plist-get props :size) 13.0)))
         (font (or (plist-get props :font) (plist-get style :font-sans)))
         (wt (plist-get props :weight))
         (raw-val (or (and edit-state (plist-get edit-state :text))
                      (let ((m (or (plist-get props :model) (plist-get props :bind))))
                        (if (and m (fboundp 'egaf-signal-p) (funcall 'egaf-signal-p m))
                            (funcall 'egaf-sig-peek m)
                          (plist-get props :value)))
                      ""))
         (str (if (stringp raw-val) raw-val (format "%s" raw-val)))
         (disp (if (plist-get props :password)
                   (make-string (length str) ?•)
                 str))
         (placeholder (or (plist-get props :placeholder) ""))
         (is-focused (and edit-state (plist-get edit-state :focused)))
         (caret-pos (min (length disp) (max 0 (or (plist-get edit-state :caret) (length disp)))))
         (mark-pos (and (plist-get edit-state :mark)
                        (min (length disp) (max 0 (plist-get edit-state :mark)))))
         (preedit (or (and is-focused
                           (not (plist-get props :read-only))
                           (plist-get edit-state :preedit))
                      ""))
         (has-preedit (and (stringp preedit) (not (string-empty-p preedit))))
         (preedit-caret (if has-preedit
                            (min (length preedit)
                                 (max 0 (or (plist-get edit-state :preedit-caret)
                                            (length preedit))))
                          0))
         (clip (list ix ly iw h)))
    (if multiline
        (let* ((lh (max (+ sz 4.0) (* sz 1.48)))
               (eff-disp (if has-preedit
                             (concat (substring disp 0 caret-pos)
                                     preedit
                                     (substring disp caret-pos))
                           disp))
               (eff-caret (+ caret-pos preedit-caret))
               (recs (egaf--editable-line-records eff-disp))
               (caret-rec (or (cl-find-if (lambda (r)
                                            (and (>= eff-caret (nth 1 r))
                                                 (<= eff-caret (nth 2 r))))
                                          recs)
                              (car (last recs))))
               (caret-ln-idx (or (cl-position caret-rec recs :test #'eq) 0))
               (caret-col (- eff-caret (nth 1 caret-rec)))
               (caret-px (egaf--measure-text-width
                          (substring (nth 0 caret-rec) 0 caret-col) sz font wt nil))
               (caret-y0 (* (float caret-ln-idx) lh))
               (scroll-y (cond ((> (+ caret-y0 lh) ih) (- (+ caret-y0 lh) ih))
                               (t 0.0)))
               (scroll-x (if (> (+ caret-px 8.0) iw) (- (+ caret-px 8.0) iw) 0.0))
               (mclip (list ix iy iw ih)))
          (when (and is-focused (not has-preedit)
                     (integerp mark-pos) (/= mark-pos caret-pos))
            (let ((s0 (min mark-pos caret-pos))
                  (s1 (max mark-pos caret-pos))
                  (sel-col (or (plist-get props :selection-bg)
                               (egaf-color-alpha (or (plist-get style :accent) "#3b82f6") 0.30))))
              (cl-loop for r in recs
                       for li from 0
                       for lstr = (nth 0 r)
                       for ls = (nth 1 r)
                       for le = (nth 2 r)
                       when (and (< s0 (1+ le)) (> s1 ls)) do
                       (let* ((c0 (max 0 (- s0 ls)))
                              (c1 (min (length lstr) (- s1 ls)))
                              (x0 (- (+ ix (egaf--measure-text-width (substring lstr 0 c0) sz font wt nil))
                                     scroll-x))
                              (x1 (- (+ ix (egaf--measure-text-width (substring lstr 0 c1) sz font wt nil)
                                        (if (> s1 le) 6.0 0.0))
                                     scroll-x))
                              (ry (- (+ iy (* (float li) lh)) scroll-y))
                              (sid (egaf--scene-intern-id scene (format "%s:ed-sel:%d" key li))))
                         (egaf--scene-emit-item
                          scene ops-cell visited-items
                          (list :box sid :group gid :z z :order 8
                                :x x0 :y ry :w (max 2.0 (- x1 x0)) :h lh
                                :radius 2.0 :fill sel-col :clip mclip :opacity opac))))))
          (if (string-empty-p eff-disp)
              (unless (string-empty-p placeholder)
                (push placeholder (car texts-cell))
                (when lbox
                  (egaf--scene-record-run
                   lbox 0 placeholder gid lx ly ix iy iw ih
                   (+ iy (* lh 0.5)) lh sz font wt nil 'left 'middle mclip))
                (let* ((tid (egaf--scene-intern-id scene (format "%s:ed-ph" key)))
                       (op (list :text tid :group gid :z z :order 10
                                 :x ix :y (+ iy (* lh 0.5))
                                 :size sz
                                 :color (or (plist-get props :placeholder-color)
                                            (plist-get style :text-subtle) "#6b7280")
                                 :text placeholder :align 'left :valign 'middle
                                 :clip mclip :opacity opac)))
                  (when font (setq op (append op (list :font font))))
                  (egaf--scene-emit-item scene ops-cell visited-items op)))
            (let ((tcol (or (plist-get props :color) (plist-get style :text) "#f2f4f7")))
              (cl-loop for r in recs
                       for li from 0
                       for lstr = (nth 0 r)
                       for ry = (- (+ iy (* (+ (float li) 0.5) lh)) scroll-y)
                       when (and (not (string-empty-p lstr))
                                 (>= (+ ry lh) iy)
                                 (<= (- ry lh) (+ iy ih)))
                       do
                       (push lstr (car texts-cell))
                       (when lbox
                         (egaf--scene-record-run
                          lbox li lstr gid lx ly (- ix scroll-x) iy iw ih
                          ry lh sz font wt nil 'left 'middle mclip))
                       (let* ((tid (egaf--scene-intern-id scene (format "%s:ed-ln:%d" key li)))
                              (op (list :text tid :group gid :z z :order (+ 10 li)
                                        :x (- ix scroll-x) :y ry
                                        :size sz :color tcol :text lstr
                                        :align 'left :valign 'middle
                                        :clip mclip :opacity opac)))
                         (when font (setq op (append op (list :font font))))
                         (when wt (setq op (append op (list :weight wt))))
                         (egaf--scene-emit-item scene ops-cell visited-items op)))))
          (when has-preedit
            (let* ((lstr (nth 0 caret-rec))
                   (p0 (min (length lstr) (max 0 (- caret-pos (nth 1 caret-rec)))))
                   (p1 (min (length lstr) (+ p0 (length preedit))))
                   (x0 (- (+ ix (egaf--measure-text-width (substring lstr 0 p0) sz font wt nil))
                          scroll-x))
                   (x1 (- (+ ix (egaf--measure-text-width (substring lstr 0 p1) sz font wt nil))
                          scroll-x))
                   (cy (- (+ iy (* (+ (float caret-ln-idx) 0.5) lh)) scroll-y))
                   (ucol (egaf-color-alpha (or (plist-get props :caret-color)
                                               (plist-get style :accent) "#3b82f6")
                                           0.65))
                   (uid (egaf--scene-intern-id scene (format "%s:ed-pre-ul" key))))
              (when (> (- x1 x0) 0.5)
                (egaf--scene-emit-item
                 scene ops-cell visited-items
                 (list :box uid :group gid :z z :order 28
                       :x x0 :y (+ cy (* sz 0.60))
                       :w (- x1 x0) :h 1.2 :radius 0.6
                       :fill ucol :clip mclip :opacity opac)))))
          (when (and is-focused (not (plist-get props :read-only)))
            (let* ((cx (- (+ ix caret-px) scroll-x))
                   (cy (- (+ iy (* (+ (float caret-ln-idx) 0.5) lh)) scroll-y))
                   (ccol (or (plist-get props :caret-color)
                             (plist-get style :accent) "#3b82f6"))
                   (cid (egaf--scene-intern-id scene (format "%s:ed-caret" key))))
              (egaf--scene-emit-item
               scene ops-cell visited-items
               (list :box cid :group gid :z (1+ z) :order 30
                     :x cx :y (- cy (* sz 0.64))
                     :w 1.8 :h (* sz 1.28) :radius 1.0
                     :fill ccol :clip mclip :opacity opac)))))
      (let* ((before (substring disp 0 caret-pos))
             (eff-disp (if has-preedit
                           (concat before preedit (substring disp caret-pos))
                         disp))
             (pre-x0 (egaf--measure-text-width before sz font wt nil))
             (pre-w (if has-preedit
                        (egaf--measure-text-width preedit sz font wt nil)
                      0.0))
             (caret-px (if has-preedit
                           (egaf--measure-text-width
                            (concat before (substring preedit 0 preedit-caret))
                            sz font wt nil)
                         pre-x0))
             (scroll-x (if (> (+ caret-px 8.0) iw)
                           (- (+ caret-px 8.0) iw)
                         0.0))
             (cy (+ iy (* ih 0.5))))
        ;; 1. Selection highlight rectangle if mark != caret
        (when (and is-focused (not has-preedit)
                   (integerp mark-pos) (/= mark-pos caret-pos))
          (let* ((s0 (min mark-pos caret-pos))
                 (s1 (max mark-pos caret-pos))
                 (x0 (- (+ ix (egaf--measure-text-width (substring disp 0 s0) sz font wt nil)) scroll-x))
                 (x1 (- (+ ix (egaf--measure-text-width (substring disp 0 s1) sz font wt nil)) scroll-x))
                 (sel-col (or (plist-get props :selection-bg)
                              (egaf-color-alpha (or (plist-get style :accent) "#3b82f6") 0.30)))
                 (sid (egaf--scene-intern-id scene (format "%s:ed-sel" key))))
            (egaf--scene-emit-item
             scene ops-cell visited-items
             (list :box sid :group gid :z z :order 8
                   :x x0 :y (- cy (* sz 0.65))
                   :w (max 2.0 (- x1 x0)) :h (* sz 1.32)
                   :radius 2.0 :fill sel-col :clip clip :opacity opac))))
        ;; 2. Visible text (including active IME preedit) or placeholder
        (let ((show-str (if (string-empty-p eff-disp) placeholder eff-disp))
              (tcol (if (string-empty-p eff-disp)
                        (or (plist-get props :placeholder-color)
                            (plist-get style :text-subtle) "#6b7280")
                      (or (plist-get props :color)
                          (plist-get style :text) "#f2f4f7"))))
          (unless (string-empty-p show-str)
            (push show-str (car texts-cell))
            (when lbox
              (egaf--scene-record-run
               lbox 0 show-str gid lx ly (- ix scroll-x) iy iw ih
               cy (max (+ sz 4.0) ih) sz font wt nil 'left 'middle clip))
            (let* ((tid (egaf--scene-intern-id scene (format "%s:ed-txt" key)))
                   (op (list :text tid :group gid :z z :order 10
                             :x (- ix scroll-x) :y cy
                             :size sz :color tcol :text show-str
                             :align 'left :valign 'middle
                             :clip clip :opacity opac)))
              (when font (setq op (append op (list :font font))))
              (when wt (setq op (append op (list :weight wt))))
              (egaf--scene-emit-item scene ops-cell visited-items op))))
        ;; 2b. Subtle IME preedit underline when composing
        (when (and has-preedit (> pre-w 0.5))
          (let ((ucol (egaf-color-alpha (or (plist-get props :caret-color)
                                            (plist-get style :accent) "#3b82f6")
                                        0.65))
                (uid (egaf--scene-intern-id scene (format "%s:ed-pre-ul" key))))
            (egaf--scene-emit-item
             scene ops-cell visited-items
             (list :box uid :group gid :z z :order 11
                   :x (- (+ ix pre-x0) scroll-x)
                   :y (+ cy (* sz 0.60))
                   :w pre-w :h 1.2 :radius 0.6
                   :fill ucol :clip clip :opacity opac))))
        ;; 3. Crisp GPU Caret Bar when focused
        (when (and is-focused (not (plist-get props :read-only)))
          (let* ((cx (- (+ ix caret-px) scroll-x))
                 (ccol (or (plist-get props :caret-color)
                           (plist-get style :accent) "#3b82f6"))
                 (cid (egaf--scene-intern-id scene (format "%s:ed-caret" key))))
            (egaf--scene-emit-item
             scene ops-cell visited-items
             (list :box cid :group gid :z (1+ z) :order 12
                   :x cx :y (- cy (* sz 0.64))
                   :w 1.8 :h (* sz 1.28) :radius 1.0
                   :fill ccol :clip clip :opacity opac))))))))

;;;; Dual 2D Scrollbar & Recursive Scene Walk

(defun egaf--scene-scrollbar-alpha-for (scene show scroll-id)
  "Return effective overlay alpha (0.0..1.0) for SCROLL-ID given SHOW prop."
  (cond
   ((or (null show) (eq egaf-scrollbar-visibility 'never)) 0.0)
   ((or (eq show 'always) (eq egaf-scrollbar-visibility 'always)) 1.0)
   (t (float (or (gethash scroll-id (egaf--scene-scrollbar-alpha scene)) 0.0)))))

(defun egaf--scene-emit-scrollbar (scene ops-cell visited-items lbox parent-gid
                                         z style scroll-id sx sy)
  "Emit sleek auto-hiding overlay GPU scrollbar thumbs for LBOX."
  (let* ((props (egaf-node-props (egaf-lbox-node lbox)))
         (show (if (plist-member props :show-scrollbar)
                   (plist-get props :show-scrollbar)
                 t))
         (alpha (egaf--scene-scrollbar-alpha-for scene show scroll-id))
         (ax (egaf-lbox-abs-x lbox))
         (ay (egaf-lbox-abs-y lbox))
         (vw (egaf-lbox-w lbox))
         (vh (egaf-lbox-h lbox))
         (cw (or (egaf-lbox-content-w lbox) vw))
         (ch (or (egaf-lbox-content-h lbox) vh))
         (max-sy (or (egaf-lbox-max-scroll-y lbox) 0.0))
         (max-sx (or (egaf-lbox-max-scroll-x lbox) 0.0))
         (thumb-col (or (plist-get props :scrollbar-color)
                        (plist-get style :border-strong)
                        "#475569"))
         (opac (* 0.56 alpha))
         (rad (min 2.5 (float (or (plist-get style :radius-control) 2.5)))))
    (when (and (> alpha 0.01) (> max-sy 1.0) (> ch vh))
      (let* ((ring-p (egaf--scroll-ring-period lbox))
             (margin 4.0)
             (track-h (max 12.0 (- vh (* 2.0 margin))))
             (thumb-h (max 26.0 (* track-h (/ vh ch))))
             (travel (max 1.0 (- track-h thumb-h)))
             (ratio (if ring-p
                        (/ (egaf--ring-mod sy ring-p) ring-p)
                      (/ (max 0.0 (min max-sy sy)) max-sy)))
             (ty (+ ay margin (* travel ratio)))
             (tx (- (+ ax vw) 7.0))
             (tid (egaf--scene-intern-id scene (format "sb-v:%s" scroll-id))))
        (egaf--scene-emit-item
         scene ops-cell visited-items
         (list :box tid :group parent-gid :z z :order 1
               :x tx :y ty :w 4.5 :h thumb-h :radius rad
               :fill thumb-col :opacity opac))))
    (when (and (> alpha 0.01) (> max-sx 1.0) (> cw vw))
      (let* ((margin 4.0)
             (track-w (max 12.0 (- vw (* 2.0 margin))))
             (thumb-w (max 26.0 (* track-w (/ vw cw))))
             (travel (max 1.0 (- track-w thumb-w)))
             (ratio (/ (max 0.0 (min max-sx sx)) max-sx))
             (tx (+ ax margin (* travel ratio)))
             (ty (- (+ ay vh) 7.0))
             (tid (egaf--scene-intern-id scene (format "sb-h:%s" scroll-id))))
        (egaf--scene-emit-item
         scene ops-cell visited-items
         (list :box tid :group parent-gid :z z :order 2
               :x tx :y ty :w thumb-w :h 4.5 :radius rad
               :fill thumb-col :opacity opac))))))

(defun egaf--scene-update-scrollbar-alpha (scene canvas scroll-id alpha style)
  "Fast O(1) GPU update for SCROLL-ID's overlay scrollbar fade ALPHA (0.0..1.0)."
  (let ((a (max 0.0 (min 1.0 (float alpha)))))
    (if (<= a 0.01)
        (remhash scroll-id (egaf--scene-scrollbar-alpha scene))
      (puthash scroll-id a (egaf--scene-scrollbar-alpha scene)))
    (when-let* ((canvas (and canvas (egfx-live-p canvas) canvas))
                (info (gethash scroll-id (egaf--scene-scroll-groups scene)))
                (parent (plist-get info :parent))
                (lbox (plist-get info :lbox)))
      (let ((ops-cell (list nil))
            (visited-items (make-hash-table :test #'eql))
            (live (egaf--scene-live-items scene)))
        (if (> a 0.01)
            (egaf--scene-emit-scrollbar
             scene ops-cell visited-items lbox parent
             (plist-get info :sb-z) style scroll-id
             (or (egaf-lbox-scroll-x lbox) 0.0)
             (or (egaf-lbox-scroll-y lbox) 0.0))
          (dolist (prefix '("sb-v:" "sb-h:"))
            (when-let* ((tid (gethash (concat prefix (format "%s" scroll-id))
                                      (egaf--scene-key-to-id scene))))
              (when (gethash tid live)
                (remhash tid live)
                (push (list :remove tid) (car ops-cell))))))
        (let ((ops (nreverse (car ops-cell))))
          (when ops
            (egfx-scene-apply canvas ops)))))))

(defun egaf--lbox-has-sticky-p (lbox)
  "Return non-nil if LBOX subtree contains a `:position sticky' descendant."
  (and lbox
       (or (numberp (egaf-lbox-sticky-offset lbox))
           (gethash lbox egaf--lbox-sticky-cache))))

(defvar egaf--image-size-cache (make-hash-table :test #'equal)
  "Cache mapping local image paths to `(WIDTH . HEIGHT)' natural pixel sizes.")

(defun egaf--u16-be (s i)
  "Read big-endian unsigned 16-bit integer at index I of unibyte string S."
  (+ (ash (aref s i) 8) (aref s (1+ i))))

(defun egaf--u16-le (s i)
  "Read little-endian unsigned 16-bit integer at index I of unibyte string S."
  (+ (aref s i) (ash (aref s (1+ i)) 8)))

(defun egaf--u32-be (s i)
  "Read big-endian unsigned 32-bit integer at index I of unibyte string S."
  (+ (ash (aref s i) 24)
     (ash (aref s (+ i 1)) 16)
     (ash (aref s (+ i 2)) 8)
     (aref s (+ i 3))))

(defun egaf-image-natural-size (file)
  "Return `(WIDTH . HEIGHT)' in pixels for PNG/JPEG/GIF/WebP FILE, or nil."
  (when (and (stringp file) (not (string-empty-p file)))
    (let ((hit (gethash file egaf--image-size-cache 'miss)))
      (if (not (eq hit 'miss))
          (and (consp hit) hit)
        (let ((res
               (condition-case nil
                   (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (insert-file-contents-literally file nil 0 65536)
                     (let* ((s (buffer-string))
                            (n (length s)))
                       (cond
                        ;; PNG: 8-byte sig + IHDR (w@16, h@20)
                        ((and (>= n 24)
                              (= (aref s 0) #x89) (= (aref s 1) ?P)
                              (= (aref s 2) ?N)   (= (aref s 3) ?G))
                         (cons (egaf--u32-be s 16) (egaf--u32-be s 20)))
                        ;; GIF87a / GIF89a
                        ((and (>= n 10)
                              (= (aref s 0) ?G) (= (aref s 1) ?I) (= (aref s 2) ?F))
                         (cons (egaf--u16-le s 6) (egaf--u16-le s 8)))
                        ;; WebP RIFF....WEBP
                        ((and (>= n 30)
                              (= (aref s 0) ?R) (= (aref s 1) ?I)
                              (= (aref s 8) ?W) (= (aref s 9) ?E))
                         (let ((chunk (substring s 12 16)))
                           (cond
                            ((string= chunk "VP8X")
                             (cons (1+ (+ (aref s 24) (ash (aref s 25) 8) (ash (aref s 26) 16)))
                                   (1+ (+ (aref s 27) (ash (aref s 28) 8) (ash (aref s 29) 16)))))
                            ((string= chunk "VP8 ")
                             (cons (logand (egaf--u16-le s 26) #x3fff)
                                   (logand (egaf--u16-le s 28) #x3fff)))
                            ((string= chunk "VP8L")
                             (let ((b (+ (aref s 21) (ash (aref s 22) 8)
                                         (ash (aref s 23) 16) (ash (aref s 24) 24))))
                               (cons (1+ (logand b #x3fff))
                                     (1+ (logand (ash b -14) #x3fff))))))))
                        ;; JPEG: scan markers for SOF0..SOF3 / SOF5..SOF7 / SOF9..SOF11
                        ((and (>= n 4) (= (aref s 0) #xff) (= (aref s 1) #xd8))
                         (let ((pos 2) (found nil))
                           (while (and (null found) (< (+ pos 9) n))
                             (while (and (< pos n) (/= (aref s pos) #xff))
                               (setq pos (1+ pos)))
                             (while (and (< pos n) (= (aref s pos) #xff))
                               (setq pos (1+ pos)))
                             (when (< (+ pos 7) n)
                               (let ((m (aref s pos)))
                                 (setq pos (1+ pos))
                                 (cond
                                  ((memq m '(#xc0 #xc1 #xc2 #xc3 #xc5 #xc6 #xc7 #xc9 #xca #xcb))
                                   (setq found (cons (egaf--u16-be s (+ pos 5))
                                                     (egaf--u16-be s (+ pos 3)))))
                                  ((or (= m #xd9) (= m #xda))
                                   (setq pos n))
                                  ((and (>= m #xd0) (<= m #xd7))
                                   nil)
                                  (t
                                   (let ((len (egaf--u16-be s pos)))
                                     (if (< len 2) (setq pos n)
                                       (setq pos (+ pos len)))))))))
                           found)))))
                 (error nil))))
          (when (> (hash-table-count egaf--image-size-cache) 4096)
            (clrhash egaf--image-size-cache))
          (cond
           ((and (consp res) (> (car res) 0) (> (cdr res) 0))
            (puthash file res egaf--image-size-cache)
            res)
           ((file-readable-p file)
            (puthash file :unknown egaf--image-size-cache)
            nil)
           (t nil)))))))

(defalias 'egaf--image-natural-size #'egaf-image-natural-size)

(defun egaf--image-fit-geometry (fit lx ly w h nat-size rad)
  "Compute `(DX DY DW DH EFF-RAD CLIP)' preserving image aspect ratio per FIT.
FIT is `'cover' (default), `'contain', or `'fill'."
  (if (or (eq fit 'fill) (null nat-size) (<= w 0.0) (<= h 0.0))
      (list lx ly w h rad nil)
    (let* ((nw (float (car nat-size)))
           (nh (float (cdr nat-size)))
           (nat-ar (/ nw nh))
           (box-ar (/ w h)))
      (if (< (abs (- (/ nat-ar box-ar) 1.0)) 0.025)
          ;; Aspect ratio already matches within 2.5%: preserve full GPU rounded corners!
          (list lx ly w h rad nil)
        (if (eq fit 'contain)
            (let* ((sc (min (/ w nw) (/ h nh)))
                   (dw (* nw sc))
                   (dh (* nh sc))
                   (dx (+ lx (* 0.5 (- w dw))))
                   (dy (+ ly (* 0.5 (- h dh)))))
              (list dx dy dw dh rad nil))
          ;; `'cover': center-crop preserving exact natural aspect ratio, clipped to box!
          (let* ((sc (max (/ w nw) (/ h nh)))
                 (dw (* nw sc))
                 (dh (* nh sc))
                 (dx (+ lx (* 0.5 (- w dw))))
                 (dy (+ ly (* 0.5 (- h dh)))))
            (list dx dy dw dh 0.0 (list lx ly w h))))))))

(defun egaf--scene-replay-subtree (scene rec sub-ctx visited-items visited-groups texts-cell)
  "Replay memoized clean subtree REC into SCENE scratch tables in O(k_items)."
  (let* ((item-vec (aref rec 1))
         (n-items (length item-vec))
         (grp-list (aref rec 2))
         (id-list (aref rec 3))
         (run-list (aref rec 4))
         (txt-list (aref rec 5))
         (items-c (aref sub-ctx 3))
         (grps-c (aref sub-ctx 4))
         (ids-c (aref sub-ctx 5))
         (id-map (egaf--scene-id-to-item scene)))
    (dotimes (i n-items)
      (let ((id (aref item-vec i)))
        (puthash id t visited-items)
        (push id (car items-c))))
    (dolist (g grp-list)
      (puthash g t visited-groups)
      (push g (car grps-c)))
    (dolist (pair id-list)
      (puthash (car pair) (cdr pair) id-map)
      (push pair (car ids-c)))
    (when (and egaf--scene-runs-acc run-list)
      (let ((ht (cdr egaf--scene-runs-acc)))
        (dolist (r run-list)
          (push r (car egaf--scene-runs-acc))
          (let ((rlb (aref r 0)))
            (puthash rlb (nconc (gethash rlb ht) (list r)) ht)))))
    (dolist (tx txt-list)
      (push tx (car texts-cell)))))

(defun egaf--scene-walk (scene lbox gid off-x off-y stack-z depth
                               ops-cell visited-items visited-groups
                               texts-cell state &optional scroll-pin parent-opac)
  "Walk laid-out LBOX emitting minimal retained GPU scene ops."
  (let* ((node (egaf-lbox-node lbox))
         (type (egaf-node-type node))
         (sub-ctx (and (not egaf--scene-shallow-walk-p) egaf--scene-sub-ctx))
         (sub-cand-p (and sub-ctx
                          (egaf-lbox-children lbox)
                          (not (eq type 'scroll))))
         (sub-sig (and sub-cand-p
                       (list gid off-x off-y stack-z depth
                             (and (egaf--lbox-has-sticky-p lbox) scroll-pin)
                             (float (or parent-opac 1.0)))))
         (sub-hit (and sub-cand-p
                       (not (gethash lbox (aref sub-ctx 2)))
                       (let ((r (gethash lbox (aref sub-ctx 0))))
                         (and r (equal sub-sig (aref r 0)) r)))))
    (if sub-hit
        (progn
          (egaf--scene-replay-subtree
           scene sub-hit sub-ctx visited-items visited-groups texts-cell)
          (puthash lbox sub-hit (aref sub-ctx 1)))
      (let* ((s-items (and sub-cand-p (car (aref sub-ctx 3))))
             (s-grps  (and sub-cand-p (car (aref sub-ctx 4))))
             (s-ids   (and sub-cand-p (car (aref sub-ctx 5))))
             (s-runs  (and sub-cand-p egaf--scene-runs-acc (car egaf--scene-runs-acc)))
             (s-txts  (and sub-cand-p (car texts-cell)))
             (s-dyn   (and sub-ctx (car (aref sub-ctx 6))))
             (key (egaf-lbox-key lbox))
             (id-sym (egaf-lbox-id lbox))
             (raw-props (egaf-node-props node))
             (hovered-key (plist-get state :hovered-key))
             (hovered-keys (plist-get state :hovered-keys))
             (active-key (plist-get state :active-key))
             (focused-id (plist-get state :focused-id))
             (focus-visible (plist-get state :focus-visible))
             (motion (plist-get state :motion))
             (style (plist-get state :style))
             (edit-map (plist-get state :editable-map))
             (is-hovered (or (and hovered-keys (member key hovered-keys))
                             (and hovered-key (equal key hovered-key))))
             (is-active (and active-key (equal key active-key)))
             (is-focused-any (and focused-id
                                  (or (and id-sym (equal id-sym focused-id))
                                      (equal key focused-id))))
             (is-focus-vis (and focus-visible is-focused-any))
             (eff0 (egaf--resolve-effective-props
                    node is-hovered is-active is-focused-any is-focus-vis))
             (props (egaf--apply-transitions scene motion key eff0))
             (w (egaf-lbox-w lbox))
             (h (egaf-lbox-h lbox))
             (sticky-off (egaf-lbox-sticky-offset lbox))
             (lx (+ off-x (egaf-lbox-x lbox)))
             (ly0 (+ off-y (egaf-lbox-y lbox)))
             ;; Inside a translated scroll group (`-sy'), sticky elements counter-shift by
             ;; `(max 0 (- (+ scroll-top sy sticky-off) ly0))' and raise their z-order!
             (sticky-pinned (and sticky-off scroll-pin
                                 (> (+ (car scroll-pin) (cdr scroll-pin) sticky-off) ly0)))
             (ly (if sticky-pinned
                     (+ (car scroll-pin) (cdr scroll-pin) sticky-off)
                   ly0))
             (explicit-z (or (plist-get props :z) (and sticky-pinned 30)))
             (my-stack-z (if (numberp explicit-z) (+ stack-z (* explicit-z 100)) stack-z))
             (my-depth (if (numberp explicit-z) 0 depth))
             (z0 (+ my-stack-z (* my-depth 2)))
             (z1 (1+ z0))
             (own-opac (float (if (plist-member props :opacity)
                                  (or (plist-get props :opacity) 1.0)
                                1.0)))
             (opac (* (float (or parent-opac 1.0)) own-opac))
             (clip-self (or (plist-get props :clip)
                            (egaf-lbox-auto-clip lbox)
                            (eq (plist-get props :overflow) 'hidden)))
             ;; Optional center-origin hardware GPU `:transform' group!
             (xf (plist-get props :transform))
             (xf-tx (float (or (plist-get xf :tx) 0.0)))
             (xf-ty (float (or (plist-get xf :ty) 0.0)))
             (xf-sc (float (or (plist-get xf :scale) 1.0)))
             (has-xf (or (/= xf-tx 0.0) (/= xf-ty 0.0) (/= xf-sc 1.0)))
             (eff-gid gid)
             (own-cell (list nil)))
        (when (and sub-ctx
                   (or (gethash lbox (aref sub-ctx 2))
                       (memq type '(scroll editable))
                       (plist-get raw-props :transition)
                       (plist-get props :transition)
                       (plist-get props :draw)))
          (cl-incf (car (aref sub-ctx 6))))
    (if (<= opac 0.001)
        (puthash lbox
                 (vector scene gid off-x off-y stack-z depth
                         scroll-pin parent-opac nil)
                 egaf--scene-lbox-meta)
      (progn
        (let ((egaf--scene-own-ids own-cell))
          (when has-xf
      (let* ((xgid (egaf--scene-intern-gid scene (format "xf:%s" key)))
             (cx (+ lx (* 0.5 w)))
             (cy (+ ly (* 0.5 h)))
             (gtx (+ xf-tx (* cx (- 1.0 xf-sc))))
             (gty (+ xf-ty (* cy (- 1.0 xf-sc)))))
        (egaf--scene-emit-group
         scene ops-cell visited-groups
         (list :group xgid :parent gid :z 0 :visible t
               :tx gtx :ty gty :scale xf-sc :opacity 1.0))
        (setq eff-gid xgid)))
    ;; 1. Shadow stack (single shadow preset/plist OR multi-layer shadow list!)
    (when-let* ((sh-raw (plist-get props :shadow)))
      (let* ((sh-list
              (cond
               ((and (consp sh-raw) (consp (car sh-raw))) sh-raw)
               ((consp sh-raw) (list sh-raw))
               ((eq sh-raw 'sm) (list (list :blur 8.0 :dy 2.0 :color (plist-get style :shadow-sm))))
               ((eq sh-raw 'lg) (list (list :blur 24.0 :dy 8.0 :color (plist-get style :shadow-lg))))
               (t (list (list :blur 14.0 :dy 4.0 :color (plist-get style :shadow-md))))))
             (rad-num (let ((r (plist-get props :radius)))
                        (cond ((numberp r) (float r))
                              ((consp r) (float (or (car r) 0.0)))
                              (t 0.0)))))
        (cl-loop for sidx from 0
                 for sh-pl in sh-list do
                 (let* ((tuple-p (and (consp sh-pl) (numberp (car sh-pl))))
                        (sh-dx (float (if tuple-p (or (nth 0 sh-pl) 0.0)
                                        (or (plist-get sh-pl :x) (plist-get sh-pl :dx) 0.0))))
                        (sh-dy (float (if tuple-p (or (nth 1 sh-pl) 4.0)
                                        (or (plist-get sh-pl :y) (plist-get sh-pl :dy) 4.0))))
                        (sh-blur (float (if tuple-p (or (nth 2 sh-pl) 14.0)
                                          (or (plist-get sh-pl :blur) 14.0))))
                        (sh-spread (float (if tuple-p
                                              (if (numberp (nth 3 sh-pl)) (nth 3 sh-pl) 0.0)
                                            (or (plist-get sh-pl :spread) 0.0))))
                        (sh-col (or (if tuple-p
                                        (if (stringp (nth 3 sh-pl)) (nth 3 sh-pl) (nth 4 sh-pl))
                                      (plist-get sh-pl :color))
                                    (plist-get style :shadow-md)
                                    "#00000066"))
                        (sid (egaf--scene-intern-id scene (format "%s:sh:%d" key sidx))))
                   (if (<= sh-blur 0.05)
                       (let ((r-spec (egaf--clamp-radius-spec (plist-get props :radius)
                                                              (+ w (* 2.0 sh-spread))
                                                              (+ h (* 2.0 sh-spread)))))
                         (egaf--scene-emit-item
                          scene ops-cell visited-items
                          (append
                           (list :box sid :group eff-gid :z z0 :order 0
                                 :x (- (+ lx sh-dx) sh-spread)
                                 :y (- (+ ly sh-dy) sh-spread)
                                 :w (+ w (* 2.0 sh-spread))
                                 :h (+ h (* 2.0 sh-spread))
                                 :fill sh-col :opacity opac)
                           (when r-spec (list :radius r-spec)))))
                     (egaf--scene-emit-item
                      scene ops-cell visited-items
                      (list :shadow sid :group eff-gid :z z0 :order 0
                            :x (+ lx sh-dx) :y (+ ly sh-dy) :w w :h h
                            :radius rad-num :blur sh-blur :spread sh-spread
                            :color sh-col :opacity opac)))))))
    ;; 2. Box surface fill / linear or radial gradient / 4-corner radius / 4-side borders / ring
    (let* ((raw-bg (plist-get props :bg))
           (raw-grad (or (plist-get props :gradient)
                         (and (consp raw-bg) raw-bg)))
           (compiled-grad (and raw-grad (egaf--compile-gradient raw-grad lx ly w h)))
           (bg (cond ((stringp raw-bg) raw-bg)
                     (compiled-grad (car compiled-grad))))
           (grad (and compiled-grad (cdr compiled-grad)))
           (bd-spec (egaf--parse-border-spec
                     (or (and is-focus-vis
                              (not (plist-get raw-props :no-focus-ring))
                              (or (plist-get raw-props :focusable) (eq type 'editable))
                              (list 2.0 (or (plist-get style :border-focus) "#38bdf8")))
                         (plist-get props :border))
                     (plist-get props :border-width)))
           (border (cdr bd-spec))
           (bw (or (car bd-spec) 0.0))
           (rad-spec (egaf--clamp-radius-spec (plist-get props :radius) w h)))
      (when (and (> w 0.0) (> h 0.0) (or bg grad border))
        (let* ((bid (egaf--scene-intern-id scene (cons key :box)))
               (tail nil))
          (when grad (setq tail (list :gradient grad)))
          (when (and border (> bw 0.0))
            (setq tail (cons :stroke (cons border (cons :line-width (cons bw tail))))))
          (when bg (setq tail (cons :fill (cons bg tail))))
          (when rad-spec (setq tail (cons :radius (cons rad-spec tail))))
          (when id-sym
            (egaf--scene-record-id-sym scene id-sym bid))
          (egaf--scene-emit-item
           scene ops-cell visited-items
           (nconc (list :box bid :group eff-gid :z z0 :order 1
                        :x lx :y ly :w w :h h :opacity opac)
                  tail))))
      ;; Per-side independent borders (:border-top, :border-right, :border-bottom, :border-left)
      (when (and (> w 0.0) (> h 0.0))
        (dolist (side '((:border-top    top)
                        (:border-right  right)
                        (:border-bottom bottom)
                        (:border-left   left)))
          (when-let* ((bs (egaf--parse-border-spec (plist-get props (car side)) 1.0)))
            (let* ((sw (max 0.5 (car bs)))
                   (scol (cdr bs))
                   (sname (cadr side))
                   (sid (egaf--scene-intern-id scene (cons key sname)))
                   (bx (if (eq sname 'right) (- (+ lx w) sw) lx))
                   (by (if (eq sname 'bottom) (- (+ ly h) sw) ly))
                   (bw-s (if (memq sname '(left right)) sw w))
                   (bh-s (if (memq sname '(top bottom)) sw h)))
              (egaf--scene-emit-item
               scene ops-cell visited-items
               (list :box sid :group eff-gid :z z1 :order 4
                     :x bx :y by :w bw-s :h bh-s
                     :fill scol :opacity opac)))))
        ;; Outer focus/glow `:ring' without shifting layout geometry
        (when-let* ((rspec (egaf--parse-border-spec (plist-get props :ring) 2.0)))
          (let* ((rw (car rspec))
                 (rcol (cdr rspec))
                 (roff (float (or (plist-get props :ring-offset) 2.0)))
                 (rid (egaf--scene-intern-id scene (cons key :ring)))
                 (rr (egaf--clamp-radius-spec
                      (let ((r (plist-get props :radius)))
                        (cond ((numberp r) (+ r roff))
                              ((consp r) (mapcar (lambda (v) (+ (float v) roff)) r))))
                      (+ w (* 2.0 roff)) (+ h (* 2.0 roff)))))
            (egaf--scene-emit-item
             scene ops-cell visited-items
             (nconc (list :box rid :group eff-gid :z z1 :order 5
                          :x (- lx roff) :y (- ly roff)
                          :w (+ w (* 2.0 roff)) :h (+ h (* 2.0 roff))
                          :stroke rcol :line-width rw :opacity opac)
                    (when rr (list :radius rr))))))))
    ;; 3. Custom `:draw' procedural `<canvas>' GPU escape hatch on ANY box!
    (when-let* ((draw-fn (plist-get props :draw)))
      (when (functionp draw-fn)
        (let* ((d-ord 20)
               (pool-key (cons :draw key))
               (vcache (egaf--scene-vec-cache scene))
               (id-pool (or (gethash pool-key vcache)
                            (let ((v (make-vector 32 0)))
                              (puthash pool-key v vcache)
                              v)))
               (pool-cap (length id-pool))
               (pool-idx 0))
          (funcall draw-fn
                   (list lx ly w h)
                   (lambda (a1 &optional a2 &rest rest)
                     (let* ((direct (memq a1 '(:box :rect :rrect :shadow :circle
                                               :line :curve :bezier :triangle
                                               :arc :pie :text :image)))
                            (o d-ord)
                            (head (if direct a1 a2))
                            (args (if direct (if a2 (cons a2 rest) nil) rest))
                            (did
                             (if direct
                                 (progn
                                   (when (>= pool-idx pool-cap)
                                     (let* ((add (max 32 pool-cap))
                                            (grown (make-vector (+ pool-cap add) 0)))
                                       (dotimes (k pool-cap)
                                         (aset grown k (aref id-pool k)))
                                       (setq id-pool grown
                                             pool-cap (+ pool-cap add))
                                       (puthash pool-key grown vcache)))
                                   (let ((pid (aref id-pool pool-idx)))
                                     (when (zerop pid)
                                       (setq pid (egaf--scene-next-id scene))
                                       (setf (egaf--scene-next-id scene) (1+ pid))
                                       (aset id-pool pool-idx pid))
                                     (setq pool-idx (1+ pool-idx))
                                     pid))
                               (egaf--scene-intern-id scene (cons pool-key a1)))))
                       (setq d-ord (1+ d-ord))
                       (egaf--scene-emit-item
                        scene ops-cell visited-items
                        (nconc (list head did :group eff-gid :z z1
                                     :order o :opacity opac)
                               (copy-sequence args)))))))))
    ;; 4. Leaf rendering
    (pcase type
      ('text
       (let* ((pad (egaf--norm-padding (plist-get props :padding)))
              (pt (nth 0 pad)) (pr (nth 1 pad)) (pb (nth 2 pad)) (pl (nth 3 pad))
              (ix (+ lx pl))
              (iy (+ ly pt))
              (iw (max 0.0 (- w pl pr)))
              (ih (max 0.0 (- h pt pb)))
              (lines (or (egaf-lbox-lines lbox) '("")))
              (lh (float (or (egaf-lbox-line-h lbox) 18.0)))
              (sz (float (or (plist-get props :size) 13.0)))
              (col (or (plist-get props :color) (plist-get style :text) "#f2f4f7"))
              (font (or (plist-get props :font) (plist-get style :font-sans)))
              (wt (plist-get props :weight))
              (it (plist-get props :italic))
              (ul (plist-get props :underline))
              (st (plist-get props :strike))
              (align (or (plist-get props :align) 'left))
              (valign (or (plist-get props :valign) (if (= (length lines) 1) 'middle 'top)))
              (tx (pcase align
                    ('center (+ ix (* iw 0.5)))
                    ('right  (+ ix iw))
                    (_       ix))))
         (cl-loop for i from 0
                  for ln in lines do
                  (unless (string-empty-p ln)
                    (push ln (car texts-cell))
                    (let* ((ty (if (and (= (length lines) 1) (eq valign 'middle))
                                   (+ iy (* ih 0.5))
                                 (+ iy (* (float i) lh))))
                           (tid (egaf--scene-intern-id scene (if (= i 0) (cons key :t0) (cons key i))))
                           (tail nil))
                      (egaf--scene-record-run
                       lbox i ln eff-gid lx ly ix iy iw ih
                       ty lh sz font wt it align valign)
                      (when st   (setq tail (list :strike t)))
                      (when ul   (setq tail (cons :underline (cons t tail))))
                      (when it   (setq tail (cons :italic (cons t tail))))
                      (when wt   (setq tail (cons :weight (cons wt tail))))
                      (when font (setq tail (cons :font (cons font tail))))
                      (when (and id-sym (= i 0))
                        (egaf--scene-record-id-sym scene id-sym tid))
                      (egaf--scene-emit-item
                       scene ops-cell visited-items
                       (nconc (list :text tid :group eff-gid :z z1 :order (+ 10 i)
                                    :x tx :y ty :size sz :color col :text ln
                                    :align align :valign valign :opacity opac)
                              tail)))))))
      ('editable
       (let ((ed-st (and (hash-table-p edit-map)
                         (or (and id-sym (gethash id-sym edit-map))
                             (gethash key edit-map)))))
         (egaf--emit-editable scene ops-cell visited-items texts-cell
                              key eff-gid z1 props lx ly w h opac style ed-st
                              lbox)))
      ('vector
       (egaf--emit-vector-commands scene ops-cell visited-items key
                                   eff-gid z1 props lx ly w h opac))
      ('image
       (let* ((raw-file (plist-get props :file))
              (is-url (and (stringp raw-file)
                           (or (string-prefix-p "http://" raw-file)
                               (string-prefix-p "https://" raw-file))))
              (on-img-ready (plist-get state :on-image-ready))
              (file (if is-url
                        (and (fboundp 'egaf-image-resolve-url)
                             (egaf-image-resolve-url raw-file on-img-ready))
                      raw-file))
              (rad (let ((r (plist-get props :radius)))
                     (cond ((numberp r) (min (* 0.5 (min w h)) (max 0.0 (float r))))
                           ((consp r) (min (* 0.5 (min w h)) (max 0.0 (float (or (car r) 0.0)))))
                           (t 0.0))))
              (readable (and (stringp file) (not (string-empty-p file))
                             (let ((cache (plist-get state :file-cache)))
                               (if (hash-table-p cache)
                                   (or (gethash file cache)
                                       (when (file-readable-p file)
                                         (puthash file t cache)))
                                 (file-readable-p file))))))
         (if readable
             (let* ((iid (egaf--scene-intern-id scene (format "%s:img" key)))
                    (fit (or (plist-get props :fit) 'cover))
                    (nat (unless (eq fit 'fill) (egaf--image-natural-size file)))
                    (geom (egaf--image-fit-geometry fit lx ly w h nat rad))
                    (dx (nth 0 geom)) (dy (nth 1 geom))
                    (dw (nth 2 geom)) (dh (nth 3 geom))
                    (erad (nth 4 geom)) (eclip (nth 5 geom))
                    (rot (plist-get props :rotation))
                    (blur (plist-get props :blur))
                    (op (list :image iid :group eff-gid :z z0 :order 2
                              :x dx :y dy :w dw :h dh :radius erad
                              :opacity opac :file file)))
               (when eclip (setq op (append op (list :clip eclip))))
               (when (and (numberp rot) (/= rot 0))
                 (setq op (append op (list :rotation (float rot)))))
               (when (and (numberp blur) (> blur 0))
                 (setq op (append op (list :blur (float blur)))))
               (when id-sym
                 (egaf--scene-record-id-sym scene id-sym iid))
               (egaf--scene-emit-item scene ops-cell visited-items op)
               (when-let* ((ibd (egaf--parse-border-spec (plist-get props :border)
                                                         (plist-get props :border-width))))
                 (let ((bid (egaf--scene-intern-id scene (format "%s:img-bd" key)))
                       (ibop (float (or (plist-get props :border-opacity) 0.55))))
                   (egaf--scene-emit-item
                    scene ops-cell visited-items
                    (list :box bid :group eff-gid :z z1 :order 3
                          :x lx :y ly :w w :h h :radius rad
                          :stroke (cdr ibd) :line-width (car ibd)
                          :opacity (* opac ibop))))))
           (when sub-ctx
             (cl-incf (car (aref sub-ctx 6))))
           (let* ((fbg (or (plist-get props :fallback-bg) (plist-get style :surface-2) "#1e293b"))
                  (fgrad (plist-get props :fallback-gradient))
                  (ficon (plist-get props :fallback-icon))
                  (fid (egaf--scene-intern-id scene (format "%s:img-fb" key)))
                  (op (list :box fid :group eff-gid :z z0 :order 2
                            :x lx :y ly :w w :h h :radius rad
                            :fill fbg :opacity opac)))
             (when fgrad
               (setq op (append op (list :gradient
                                         (list :linear (list lx ly (+ lx w) (+ ly h))
                                               :to (if (stringp fgrad) fgrad
                                                     (plist-get fgrad :to)))))))
             (egaf--scene-emit-item scene ops-cell visited-items op)
             (when ficon
               (let* ((isz (max 14.0 (min 36.0 (* 0.34 (min w h)))))
                      (ix (+ lx (* 0.5 (- w isz))))
                      (iy (+ ly (* 0.5 (- h isz)))))
                 (egaf--emit-icon-primitives
                  scene ops-cell visited-items (format "%s:fbic" key)
                  eff-gid z1 ficon ix iy isz isz
                  (or (plist-get props :fallback-icon-color)
                      (plist-get style :text-muted) "#94a3b8")
                  nil (* opac 0.65))))))))
      ('icon
       (egaf--emit-icon-primitives
        scene ops-cell visited-items key eff-gid z1
        (plist-get props :name) lx ly w h
        (or (plist-get props :color) (plist-get style :text-secondary))
        (plist-get props :stroke-width)
        opac))
      ('divider
       (let ((col (or (plist-get props :color) (plist-get style :border) "#1d2738"))
             (did (egaf--scene-intern-id scene (format "%s:div" key))))
         (egaf--scene-emit-item
          scene ops-cell visited-items
          (list :box did :group eff-gid :z z1 :order 3
                :x lx :y ly :w (max 1.0 w) :h (max 1.0 h)
                :fill col :opacity opac))))
      ('shape
       (let* ((sk (plist-get props :shape-kind))
              (kw (intern (format ":%s" sk)))
              (sid (egaf--scene-intern-id scene (format "%s:shp" key)))
              (fill (plist-get props :fill))
              (stroke (plist-get props :stroke))
              (lw (float (or (plist-get props :line-width) 1.5)))
              (op (pcase kw
                    (:circle
                     (list :circle sid :group eff-gid :z z0 :order 3
                           :cx (+ lx (* w 0.5)) :cy (+ ly (* h 0.5))
                           :r (float (or (plist-get props :r) (* 0.5 (min w h))))
                           :opacity opac))
                    ((or :arc :pie)
                     (list kw sid :group eff-gid :z z0 :order 3
                           :cx (+ lx (* w 0.5)) :cy (+ ly (* h 0.5))
                           :r (float (or (plist-get props :r) (* 0.5 (min w h))))
                           :inner-r (float (or (plist-get props :inner-r) 0.0))
                           :start (float (or (plist-get props :start) 0.0))
                           :sweep (float (or (plist-get props :sweep) 360.0))
                           :opacity opac))
                    (:line
                     (list :line sid :group eff-gid :z z0 :order 3
                           :x1 (+ lx (float (or (plist-get props :x1) 0.0)))
                           :y1 (+ ly (float (or (plist-get props :y1) (* h 0.5))))
                           :x2 (+ lx (float (or (plist-get props :x2) w)))
                           :y2 (+ ly (float (or (plist-get props :y2) (* h 0.5))))
                           :line-width lw :opacity opac))
                    (_
                     (list :box sid :group eff-gid :z z0 :order 3
                           :x lx :y ly :w w :h h
                           :radius (or (egaf--clamp-radius-spec (plist-get props :radius) w h) 0.0)
                           :opacity opac)))))
         (when fill (setq op (append op (list :fill fill))))
         (when stroke (setq op (append op (list :stroke stroke :line-width lw))))
         (when id-sym
           (egaf--scene-record-id-sym scene id-sym sid))
         (egaf--scene-emit-item scene ops-cell visited-items op)))
      (_ nil)))
    (puthash lbox
             (vector scene gid off-x off-y stack-z depth
                     scroll-pin parent-opac (car own-cell))
             egaf--scene-lbox-meta)
    ;; 5. Recurse into children
    (let ((children (and (not egaf--scene-shallow-walk-p)
                         (egaf-lbox-children lbox))))
      (when children
        (cond
         ((eq type 'scroll)
          (let* ((scroll-id (or (plist-get props :scroll-id)
                                (egaf-node-key node)
                                id-sym
                                key))
                 (sgid (egaf--scene-intern-gid scene (format "scroll:%s" scroll-id)))
                 (sx (or (egaf-lbox-scroll-x lbox) 0.0))
                 (sy (or (egaf-lbox-scroll-y lbox) 0.0))
                 (clip (list lx ly w h))
                 (has-sticky (cl-some #'egaf--lbox-has-sticky-p children))
                 (gop (list :group sgid :parent eff-gid :z 0 :visible t
                            :tx (- sx) :ty (- sy) :scale 1.0 :opacity 1.0
                            :clip clip)))
            (egaf--scene-emit-group scene ops-cell visited-groups gop)
            (puthash scroll-id
                     (list :gid sgid :parent eff-gid :clip clip :lbox lbox
                           :has-sticky has-sticky :sb-z (+ my-stack-z 80)
                           :lx lx :ly ly :stack-z my-stack-z
                           :depth my-depth :opac opac)
                     (egaf--scene-scroll-groups scene))
            (dolist (ch children)
              (egaf--scene-walk scene ch sgid lx ly my-stack-z (1+ my-depth)
                                ops-cell visited-items visited-groups
                                texts-cell state (cons ly sy) opac))
            (egaf--scene-emit-scrollbar scene ops-cell visited-items lbox eff-gid
                                        (+ my-stack-z 80)
                                        style scroll-id sx sy)))
         (clip-self
          (let* ((cgid (egaf--scene-intern-gid scene (format "clip:%s" key)))
                 (gop (list :group cgid :parent eff-gid :z 0 :visible t
                            :tx 0.0 :ty 0.0 :scale 1.0 :opacity 1.0
                            :clip (list lx ly w h))))
            (egaf--scene-emit-group scene ops-cell visited-groups gop)
            (let ((is-z (eq (plist-get props :direction) 'z)))
              (cl-loop for idx from 0
                       for ch in children do
                       (egaf--scene-walk scene ch cgid lx ly
                                         (if is-z (+ z1 1 (* idx 20)) my-stack-z)
                                         (if is-z 0 (1+ my-depth))
                                         ops-cell visited-items visited-groups
                                         texts-cell state scroll-pin opac)))))
         (t
          (let ((is-z (eq (plist-get props :direction) 'z)))
            (cl-loop for idx from 0
                     for ch in children do
                     (egaf--scene-walk scene ch eff-gid lx ly
                                       (if is-z (+ z1 1 (* idx 20)) my-stack-z)
                                       (if is-z 0 (1+ my-depth))
                                       ops-cell visited-items visited-groups
                                       texts-cell state scroll-pin opac))))))))
        (when (and sub-cand-p (= (car (aref sub-ctx 6)) s-dyn))
          (puthash lbox
                   (vector sub-sig
                           (vconcat (egaf--list-prefix-until (car (aref sub-ctx 3)) s-items))
                           (egaf--list-prefix-until (car (aref sub-ctx 4)) s-grps)
                           (egaf--list-prefix-until (car (aref sub-ctx 5)) s-ids)
                           (and egaf--scene-runs-acc
                                (egaf--list-prefix-until (car egaf--scene-runs-acc) s-runs))
                           (egaf--list-prefix-until (car texts-cell) s-txts))
                   (aref sub-ctx 1))))))))

;;;; Spatial Text Geometry & Top-Level GPU Visual Text Compositor

(defun egaf--scene-run-line-x0 (run &optional full-w-override)
  "Return group-local left X coordinate of RUN's rendered text."
  (let* ((str (aref run 2))
         (ix (aref run 6))
         (iw (aref run 8))
         (sz (aref run 12))
         (font (aref run 13))
         (wt (aref run 14))
         (flags (aref run 15))
         (it (nth 0 flags))
         (align (nth 1 flags)))
    (pcase align
      ('center
       (let ((fw (or full-w-override
                     (egaf--measure-text-width str sz font wt it))))
         (+ ix (* 0.5 (- iw fw)))))
      ('right
       (let ((fw (or full-w-override
                     (egaf--measure-text-width str sz font wt it))))
         (+ ix (- iw fw))))
      (_ ix))))

(defun egaf--scene-run-y-span (run)
  "Return `(RY . RH)' vertical capsule bounds for RUN in its GPU group."
  (let* ((ty (aref run 10))
         (lh (aref run 11))
         (sz (aref run 12))
         (valign (nth 2 (aref run 15)))
         (rh (max (+ sz 4.5) (min (max (+ sz 4.5) lh) (+ sz 8.0))))
         (ry (pcase valign
               ('middle (- ty (* 0.5 rh)))
               ('bottom (- ty rh))
               (_ (- ty 1.5)))))
    (cons ry rh)))

(defun egaf--scene-run-slice-rect (run c0 c1 &optional for-caret)
  "Compute `(GID RX RY RW RH SZ CLIP)' for character range `[C0, C1)' in RUN.
When FOR-CARET is non-nil, computes single-character width at C0."
  (let* ((str (aref run 2))
         (len (length str))
         (gid (aref run 3))
         (sz (aref run 12))
         (font (aref run 13))
         (wt (aref run 14))
         (flags (aref run 15))
         (it (nth 0 flags))
         (align (nth 1 flags))
         (clip (nth 3 flags))
         (i0 (max 0 (min len c0)))
         (i1 (if for-caret
                 (min len (1+ i0))
               (max i0 (min len c1))))
         (full-w (when (memq align '(center right))
                   (egaf--measure-text-width str sz font wt it)))
         (x0 (egaf--scene-run-line-x0 run full-w))
         (dx0 (if (= i0 0)
                  0.0
                (egaf--measure-text-width (substring str 0 i0) sz font wt it)))
         (dx1 (cond
               ((= i1 i0) dx0)
               ((= i1 len)
                (or full-w (egaf--measure-text-width str sz font wt it)))
               (t (egaf--measure-text-width (substring str 0 i1) sz font wt it))))
         (yspan (egaf--scene-run-y-span run))
         (ry (car yspan))
         (rh (cdr yspan))
         (rx (+ x0 dx0))
         (rw (if for-caret
                 (if (< i0 len)
                     (max (* sz 0.52) (- dx1 dx0))
                   (max 7.0 (* sz 0.56)))
               (max 3.0 (- dx1 dx0)))))
    (list gid rx ry rw rh sz clip)))

(defun egaf--scene-run-screen-rect (run)
  "Return screen-space `(SX SY SW SH)' of RUN, or nil if clipped out of view."
  (let* ((lb (aref run 0))
         (ax (egaf-lbox-abs-x lb))
         (ay (egaf-lbox-abs-y lb)))
    (when (and (numberp ax) (numberp ay))
      (let* ((str (aref run 2))
             (lx (aref run 4))
             (ly (aref run 5))
             (sz (aref run 12))
             (font (aref run 13))
             (wt (aref run 14))
             (it (nth 0 (aref run 15)))
             (fw (egaf--measure-text-width str sz font wt it))
             (gx (egaf--scene-run-line-x0 run fw))
             (yspan (egaf--scene-run-y-span run))
             (gy (car yspan))
             (gh (cdr yspan))
             (sx (+ gx (- ax lx)))
             (sy (+ gy (- ay ly)))
             (cr (egaf-lbox-clip-rect lb)))
        (if (and cr
                 (or (<= (+ sx fw) (nth 0 cr))
                     (>= sx (+ (nth 0 cr) (nth 2 cr)))
                     (<= (+ sy gh) (nth 1 cr))
                     (>= sy (+ (nth 1 cr) (nth 3 cr)))))
            nil
          (list sx sy (max 4.0 fw) gh))))))

(defun egaf--scene-run-x-to-char (run screen-x)
  "Binary-search nearest character offset `0..LEN' in RUN for SCREEN-X."
  (let* ((lb (aref run 0))
         (str (aref run 2))
         (len (length str))
         (lx (aref run 4))
         (ax (or (egaf-lbox-abs-x lb) lx))
         (sz (aref run 12))
         (font (aref run 13))
         (wt (aref run 14))
         (it (nth 0 (aref run 15)))
         (fw (egaf--measure-text-width str sz font wt it))
         (sx0 (+ (egaf--scene-run-line-x0 run fw) (- ax lx)))
         (rel-x (- screen-x sx0)))
    (cond
     ((or (= len 0) (<= rel-x 0.0)) 0)
     ((>= rel-x fw) len)
     (t
      (let ((lo 0)
            (hi len))
        (while (> (- hi lo) 1)
          (let* ((mid (/ (+ lo hi) 2))
                 (mw (egaf--measure-text-width (substring str 0 mid) sz font wt it)))
            (if (<= mw rel-x)
                (setq lo mid)
              (setq hi mid))))
        (let ((w-lo (if (= lo 0) 0.0
                      (egaf--measure-text-width (substring str 0 lo) sz font wt it)))
              (w-hi (if (= hi len) fw
                      (egaf--measure-text-width (substring str 0 hi) sz font wt it))))
          (if (< (- rel-x w-lo) (- w-hi rel-x)) lo hi)))))))

(defun egaf--scene-xy-to-run-char (scene screen-x screen-y &optional max-dist)
  "Map `(SCREEN-X, SCREEN-Y)' to `(RUN . CHAR-OFFSET)' on visible SCENE text.
Prefers direct hit inside a text run's bounding box; falls back to the nearest
visible text run within MAX-DIST pixels (default 0.0 for strict hit)."
  (when-let* ((runs (and scene (egaf--scene-text-runs scene))))
    (let ((limit (float (or max-dist 0.0)))
          (best-run nil)
          (best-score 1e12)
          (n (length runs)))
      (dotimes (i n)
        (let* ((run (aref runs i))
               (sr (egaf--scene-run-screen-rect run)))
          (when sr
            (let* ((rx (nth 0 sr))
                   (ry (nth 1 sr))
                   (rw (nth 2 sr))
                   (rh (nth 3 sr))
                   (dx (cond ((< screen-x rx) (- rx screen-x))
                             ((> screen-x (+ rx rw)) (- screen-x (+ rx rw)))
                             (t 0.0)))
                   (dy (cond ((< screen-y ry) (- ry screen-y))
                             ((> screen-y (+ ry rh)) (- screen-y (+ ry rh)))
                             (t 0.0))))
              (if (and (= dx 0.0) (= dy 0.0))
                  ;; Exact bounding-box hit: prefer deepest/latest run (higher z/portals)
                  (setq best-run run
                        best-score -1.0)
                (when (and (> best-score 0.0)
                           (<= dy limit)
                           (<= dx (* limit 3.0)))
                  ;; Weight vertical line distance 4x stronger than horizontal distance
                  (let ((score (+ (* dy 4.0) dx)))
                    (when (< score best-score)
                      (setq best-score score
                            best-run run)))))))))
      (when best-run
        (cons best-run (egaf--scene-run-x-to-char best-run screen-x))))))

(defun egaf--scene-clear-visual-text (scene canvas)
  "Remove all retained Visual Text overlay items from SCENE and CANVAS."
  (when scene
    (let ((vt (egaf--scene-vtext-items scene))
          (ops nil))
      (when (> (hash-table-count vt) 0)
        (maphash (lambda (id _op)
                   (push (list :remove id) ops))
                 vt)
        (clrhash vt)
        (when (and ops canvas (egfx-live-p canvas))
          (egfx-scene-apply canvas ops))))))

(defun egaf--scene-sync-visual-text (scene canvas spec style vw vh)
  "Reconcile Visual Text layer SPEC onto CANVAS (`z = 89000..93000').
SPEC keys:
  `:selections' — list of `(GID X Y W H &optional CLIP)'
  `:highlights' — list of `(GID X Y W H KIND-OR-BG &optional STROKE CLIP)'
  `:badges'     — list of `(GID X Y H TEXT &optional BG FG CLIP)'
  `:caret'      — `(GID X Y W H SZ EDITING-P &optional AT-END-P MARK-P CLIP)'
  `:edit-pill'  — string HUD banner shown when `egaf-edit-mode' is active."
  (when (and scene canvas (egfx-live-p canvas))
    (let* ((vt (egaf--scene-vtext-items scene))
           (next-vt (make-hash-table :test #'eql))
           (ops nil)
           (dark-p (plist-get style :dark))
           (accent (or (plist-get style :accent) "#3b82f6"))
           ;; Neutral system selection blue & cool-slate line focus (never brand-red pink!)
           (sel-fill (if dark-p "#60a5fa3d" "#3b82f62e"))
           (line-fill (if dark-p "#ffffff14" "#0f172a0f"))
           (line-stroke (if dark-p "#ffffff26" "#0f172a20"))
           (caret-ink (if dark-p "#f8fafc" "#0f172a"))
           (z-line 88800)
           (z-sel  89000)
           (z-hl   89500)
           (z-car  91000)
           (z-bdg  92000)
           (z-hud  93000))
      (cl-labels
          ((emit (key op)
             (let* ((id (egaf--scene-intern-id scene key))
                    (full-op (cons (car op) (cons id (cdr op))))
                    (prev (gethash id vt)))
               (puthash id full-op next-vt)
               (unless (equal prev full-op)
                 (push full-op ops)))))
        ;; 1. Region Selection bands (macOS system sky-blue selection wash)
        (cl-loop for s in (plist-get spec :selections)
                 for idx from 0 do
                 (pcase-let ((`(,gid ,x ,y ,w ,h ,clip) s))
                   (let ((op (list :box :group gid :z z-sel :order idx
                                   :x (- (float x) 0.5) :y (float y)
                                   :w (+ (max 3.0 (float w)) 1.0) :h (float h)
                                   :radius 3.0
                                   :fill sel-fill)))
                     (when clip (setq op (append op (list :clip clip))))
                     (emit (format "egaf-vt:sel:%d" idx) op))))
        ;; 2. Emacs Overlay Highlights (`line' neutral slate, `active'/'lazy' warm yellow)
        (cl-loop for hl in (plist-get spec :highlights)
                 for idx from 0 do
                 (pcase-let ((`(,gid ,x ,y ,w ,h ,kind ,stroke-ov ,clip) hl))
                   (let* ((line-p (eq kind 'line))
                          (act-p (eq kind 'active))
                          (fill (cond
                                 (line-p line-fill)
                                 (act-p (if dark-p "#facc1548" "#fde047b8"))
                                 ((eq kind 'lazy) (if dark-p "#fde04726" "#fef08a85"))
                                 ((stringp kind) kind)
                                 (t (if dark-p "#ffffff18" "#0f172a12"))))
                          (stroke (or stroke-ov
                                      (cond
                                       (line-p line-stroke)
                                       (act-p (if dark-p "#fbbf2499" "#eab30888")))))
                          (z (cond (line-p z-line)
                                   (act-p (+ z-hl 80))
                                   (t z-hl)))
                          (pad-x (if line-p 6.0 1.5))
                          (rad (cond (line-p 6.0) (act-p 3.5) (t 3.0)))
                          (op (list :box :group gid :z z :order idx
                                    :x (- (float x) pad-x) :y (float y)
                                    :w (+ (max 4.0 (float w)) (* 2.0 pad-x))
                                    :h (float h)
                                    :radius rad
                                    :fill fill)))
                     (when stroke
                       (setq op (append op (list :stroke stroke :line-width 1.0))))
                     (when clip
                       (setq op (append op (list :clip clip))))
                     (emit (format "egaf-vt:hl:%d" idx) op))))
        ;; 3. GPU Visual Caret (Crisp high-contrast 2px I-beam cursor + blue mark anchor)
        (when-let* ((c (plist-get spec :caret)))
          (pcase-let ((`(,gid ,x ,y ,_w ,h ,_sz ,_editing-p ,_at-end-p ,mark-p ,clip)
                       (if (>= (length c) 9)
                           c
                         (list (nth 0 c) (nth 1 c) (nth 2 c) (nth 3 c)
                               (nth 4 c) (nth 5 c) (nth 6 c) nil nil (nth 7 c)))))
            (let ((fx (float x))
                  (fy (float y))
                  (fh (float h)))
              (let ((rim (list :box :group gid :z (1+ z-car) :order 1
                               :x (- fx 1.2) :y (- fy 0.5)
                               :w 4.4 :h (+ fh 1.0) :radius 2.0
                               :fill (if dark-p "#00000099" "#ffffffd8")))
                    (beam (list :box :group gid :z (+ z-car 2) :order 2
                                :x (- fx 0.2) :y fy
                                :w 2.0 :h fh :radius 1.0
                                :fill caret-ink)))
                (when clip
                  (setq rim (append rim (list :clip clip))
                        beam (append beam (list :clip clip))))
                (emit "egaf-vt:caret-rim" rim)
                (emit "egaf-vt:caret-beam" beam))
              (when mark-p
                (let ((pin (list :circle :group gid :z (+ z-car 3) :order 3
                                 :cx (+ fx 0.8) :cy (- fy 1.5) :r 3.0
                                 :fill "#3b82f6"
                                 :stroke (if dark-p "#0f172a" "#ffffff")
                                 :line-width 1.1)))
                  (when clip (setq pin (append pin (list :clip clip))))
                  (emit "egaf-vt:caret-mark" pin))))))
        ;; 4. Emacs Overlay Floating Keycap Badges (`avy' `[a][s][d]' jump tags, etc.)
        (cl-loop for b in (plist-get spec :badges)
                 for idx from 0 do
                 (pcase-let ((`(,gid ,x ,y ,h ,txt ,bg-ov ,fg-ov ,clip) b))
                   (when (and (stringp txt) (not (string-empty-p txt)))
                     (let* ((bsz 11.5)
                            (tw (float (or (plist-get (egfx-measure-text
                                                       txt :size bsz :weight 'bold)
                                                      :width)
                                           12.0)))
                            (bw (max 18.0 (+ tw 9.0)))
                            (bh (max 17.0 (min 21.0 (float h))))
                            (bx (max 0.0 (- (float x) 2.0)))
                            (by (+ (float y) (* 0.5 (- (float h) bh))))
                            (bg (or bg-ov "#e11d48"))
                            (fg (or fg-ov "#ffffff"))
                            (bop (list :box :group gid :z z-bdg :order (* idx 2)
                                       :x bx :y by :w bw :h bh :radius 4.5
                                       :fill bg :stroke "#ffffffcc" :line-width 1.2))
                            (top (list :text :group gid :z (1+ z-bdg) :order (1+ (* idx 2))
                                       :x (+ bx (* 0.5 bw)) :y (+ by (* 0.5 bh))
                                       :align 'center :valign 'middle
                                       :size bsz :weight 'bold :color fg :text txt)))
                       (when clip
                         (setq bop (append bop (list :clip clip))
                               top (append top (list :clip clip))))
                       (emit (format "egaf-vt:bdg-box:%d" idx) bop)
                       (emit (format "egaf-vt:bdg-txt:%d" idx) top)))))
        ;; 5. In-GUI Live `C-x C-q' Edit Mode Floating Status Pill
        (when-let* ((pill (plist-get spec :edit-pill)))
          (let* ((label (if (stringp pill)
                            pill
                          "EDIT MODE  ·  C-c C-c Commit  ·  C-c C-k Cancel"))
                 (psz 11.5)
                 (tw (float (or (plist-get (egfx-measure-text
                                            label :size psz :weight 'semibold)
                                           :width)
                                280.0)))
                 (pw (+ tw 26.0))
                 (ph 26.0)
                  (px (max 12.0 (- (float (or vw 1000.0)) pw 16.0)))
                  (py (min (max 10.0 (- (float (or vh 680.0)) ph 10.0)) 54.0))
                  (rg (or (egaf--scene-root-gid scene) 0)))
             (emit "egaf-vt:edit-pill-sh"
                   (list :shadow :group rg :z (1- z-hud) :order 0
                         :x px :y (+ py 2.0) :w pw :h ph
                         :radius 13.0 :blur 12.0 :spread 0.0 :color "#00000055"))
             (emit "egaf-vt:edit-pill-bg"
                   (list :box :group rg :z z-hud :order 1
                         :x px :y py :w pw :h ph :radius 13.0
                         :fill (if dark-p "#0f172aee" "#ffffffee")
                         :stroke accent :line-width 1.5))
             (emit "egaf-vt:edit-pill-dot"
                   (list :circle :group rg :z (1+ z-hud) :order 2
                         :cx (+ px 11.0) :cy (+ py (* 0.5 ph)) :r 3.6
                         :fill accent))
             (emit "egaf-vt:edit-pill-txt"
                   (list :text :group rg :z (1+ z-hud) :order 3
                         :x (+ px 20.0) :y (+ py (* 0.5 ph))
                         :valign 'middle :size psz :weight 'semibold
                         :color (if dark-p "#f8fafc" "#0f172a")
                         :text label)))))
      ;; Remove any previous visual-text items no longer active
      (maphash (lambda (id _op)
                 (unless (gethash id next-vt)
                   (push (list :remove id) ops)))
               vt)
      (clrhash vt)
      (maphash (lambda (id op) (puthash id op vt)) next-vt)
      (when ops
        (setq ops (nreverse ops))
        (when egaf--bench-sink
          (aset egaf--bench-sink 15 (+ (aref egaf--bench-sink 15) (length ops))))
        (let ((t-app0 (and egaf--bench-sink (float-time))))
          (condition-case err
              (egfx-scene-apply canvas ops)
            (error
             (egaf--scene-reset scene)
             (ignore-errors (egfx-scene-apply canvas '((:clear))))
             (signal (car err) (cdr err))))
          (when t-app0
            (aset egaf--bench-sink 4
                  (+ (aref egaf--bench-sink 4) (* 1000.0 (- (float-time) t-app0))))))
        (length ops)))))

;;;; Inspector Debug Overlay

(defun egaf--scene-emit-inspector (scene ops-cell visited-items state &optional root-gid)
  "Emit Live Inspector bounding box and telemetry HUD when enabled."
  (when-let* ((insp (plist-get state :inspector)))
    (let* ((lb (plist-get insp :lbox))
           (vw (float (or (plist-get insp :vw) 1000.0)))
           (vh (float (or (plist-get insp :vh) 680.0)))
           (hud (or (plist-get insp :hud) "EGAF Inspector"))
           (rg (or root-gid 0))
           (z-ov 90000))
      (when lb
        (let* ((ax (egaf-lbox-abs-x lb))
               (ay (egaf-lbox-abs-y lb))
               (w (egaf-lbox-w lb))
               (h (egaf-lbox-h lb))
               (tag (format "%s  %.0f×%.0f @ (%.0f,%.0f)"
                            (or (egaf-lbox-id lb) (egaf-node-type (egaf-lbox-node lb)))
                            w h ax ay))
               (tag-w (+ 14.0 (float (or (plist-get (egfx-measure-text tag :size 11.0) :width) 160.0))))
               (tag-x (max 6.0 (min (- vw tag-w 6.0) ax)))
               (tag-y (if (> ay 26.0) (- ay 22.0) (+ ay h 4.0))))
          (egaf--scene-emit-item
           scene ops-cell visited-items
           (list :box (egaf--scene-intern-id scene "egaf-insp:box")
                 :group rg :z z-ov :order 1
                 :x ax :y ay :w w :h h
                 :fill "#38bdf822" :stroke "#38bdf8" :line-width 1.5))
          (egaf--scene-emit-item
           scene ops-cell visited-items
           (list :box (egaf--scene-intern-id scene "egaf-insp:tag-bg")
                 :group rg :z (1+ z-ov) :order 1
                 :x tag-x :y tag-y :w tag-w :h 20.0 :radius 4.0
                 :fill "#0284c7"))
          (egaf--scene-emit-item
           scene ops-cell visited-items
           (list :text (egaf--scene-intern-id scene "egaf-insp:tag-txt")
                 :group rg :z (+ z-ov 2) :order 2
                 :x (+ tag-x 7.0) :y (+ tag-y 10.0) :valign 'middle
                 :size 11.0 :color "#ffffff" :weight 'bold :text tag))))
      (let* ((hw (+ 20.0 (float (or (plist-get (egfx-measure-text hud :size 11.0) :width) 360.0))))
             (hx (max 12.0 (- vw hw 12.0))))
        (egaf--scene-emit-item
         scene ops-cell visited-items
         (list :box (egaf--scene-intern-id scene "egaf-insp:hud-bg")
               :group rg :z (+ z-ov 3) :order 1
               :x hx :y (- vh 36.0) :w hw :h 24.0 :radius 6.0
               :fill "#0f172ae8" :stroke "#38bdf8" :line-width 1.2))
        (egaf--scene-emit-item
         scene ops-cell visited-items
         (list :text (egaf--scene-intern-id scene "egaf-insp:hud-txt")
               :group rg :z (+ z-ov 4) :order 2
               :x (+ hx 10.0) :y (- vh 24.0) :valign 'middle
               :size 11.0 :color "#e0f2fe" :text hud))))))

;;;; Public Scene Flush & O(1) Scroll Fast Path

(defun egaf--scene-reset (scene)
  "Clear GPU-retained diff caches in SCENE before attaching a fresh canvas.
Cancels pending scrollbar fade timers and clears cached live items, groups,
visual-text overlays, transition state, and background so the next flush
commits the full scene cleanly to the new `egfx-canvas'."
  (when (egaf--scene-p scene)
    (when-let* ((sb-tms (egaf--scene-scrollbar-timers scene)))
      (maphash (lambda (_k tm)
                 (when (timerp tm) (ignore-errors (cancel-timer tm))))
               sb-tms)
      (clrhash sb-tms))
    (clrhash (egaf--scene-id-to-item scene))
    (clrhash (egaf--scene-live-items scene))
    (clrhash (egaf--scene-patched-items scene))
    (clrhash (egaf--scene-live-groups scene))
    (clrhash (egaf--scene-visited-items-scratch scene))
    (clrhash (egaf--scene-visited-groups-scratch scene))
    (clrhash (egaf--scene-scroll-groups scene))
    (clrhash (egaf--scene-scrollbar-alpha scene))
    (clrhash (egaf--scene-tr-targets scene))
    (clrhash (egaf--scene-tr-values scene))
    (clrhash (egaf--scene-lbox-runs scene))
    (clrhash (egaf--scene-vtext-items scene))
    (clrhash (egaf--scene-vec-cache scene))
    (remhash scene egaf--scene-subcache-map)
    (setf (egaf--scene-last-bg scene) nil
          (egaf--scene-last-canvas scene) nil
          (egaf--scene-last-op-count scene) 0
          (egaf--scene-last-scroll-only scene) nil
          (egaf--scene-last-texts scene) nil
          (egaf--scene-text-runs scene) nil
          (egaf--scene-root-gid scene) 0)))

(defvar egaf--bench-sink)

(defun egaf--scene-flush (scene canvas lbox bg state)
  "Reconcile LBOX against SCENE and commit minimal ops to CANVAS."
  (when (and canvas (egfx-live-p canvas) lbox)
    (let ((t-walk0 (and egaf--bench-sink (float-time))))
      (unless (eq canvas (egaf--scene-last-canvas scene))
        (egaf--scene-reset scene)
        (setf (egaf--scene-last-canvas scene) canvas))
      (let ((ops-cell (list nil))
            (visited-items (egaf--scene-visited-items-scratch scene))
            (visited-groups (egaf--scene-visited-groups-scratch scene))
            (texts-cell (list nil))
            (lbox-runs-ht (egaf--scene-lbox-runs scene)))
        (clrhash visited-items)
        (clrhash visited-groups)
        (clrhash (egaf--scene-scroll-groups scene))
        (clrhash (egaf--scene-id-to-item scene))
        (clrhash lbox-runs-ht)
        (when (> (hash-table-count egaf--scene-lbox-meta) 8192)
          (clrhash egaf--scene-lbox-meta))
        (let* ((ui-sc (float (or (plist-get state :ui-scale) 1.0)))
               (insp (plist-get state :inspector))
               (sub-entry (or (gethash scene egaf--scene-subcache-map)
                              (puthash scene
                                       (list nil
                                             (make-hash-table :test #'eq :size 1024)
                                             (make-hash-table :test #'eq :size 1024))
                                       egaf--scene-subcache-map)))
               (prev-sub-ht (nth 1 sub-entry))
               (next-sub-ht (nth 2 sub-entry))
               (dirty-ht (unless insp (make-hash-table :test #'eq :size 32)))
               (root-gid (if (> (abs (- ui-sc 1.0)) 0.001)
                             (let ((rg (egaf--scene-intern-gid scene "__egaf_ui_scale_root__")))
                               (egaf--scene-emit-group
                                scene ops-cell visited-groups
                                (list :group rg :parent 0 :z 0 :visible t
                                      :tx 0.0 :ty 0.0 :scale ui-sc :opacity 1.0))
                               rg)
                           0))
               (egaf--scene-runs-acc (cons nil lbox-runs-ht)))
          (clrhash next-sub-ht)
          (when (or insp (not (eq (car sub-entry) (plist-get state :style))))
            (clrhash prev-sub-ht)
            (setcar sub-entry (plist-get state :style)))
          (when dirty-ht
            (cl-labels ((mark-lb (lb)
                          (while (and lb (not (gethash lb dirty-ht)))
                            (puthash lb t dirty-ht)
                            (setq lb (gethash lb egaf--lbox-parent-cache)))))
              (dolist (hk (plist-get state :hovered-keys))
                (mark-lb (egaf--lbox-find-by-key lbox hk)))
              (when-let* ((hk1 (plist-get state :hovered-key)))
                (mark-lb (egaf--lbox-find-by-key lbox hk1)))
              (when-let* ((ak (plist-get state :active-key)))
                (mark-lb (egaf--lbox-find-by-key lbox ak)))
              (when-let* ((fid (plist-get state :focused-id)))
                (mark-lb (or (egaf-lbox-find lbox fid)
                             (egaf--lbox-find-by-key lbox fid))))))
          (setf (egaf--scene-root-gid scene) root-gid)
          (when (and bg (not (equal bg (egaf--scene-last-bg scene))))
            (setf (egaf--scene-last-bg scene) bg)
            (push (list :bg bg) (car ops-cell)))
          (let ((egaf--scene-sub-ctx
                 (and dirty-ht
                      (vector prev-sub-ht next-sub-ht dirty-ht
                              (list nil) (list nil) (list nil) (list 0)))))
            (egaf--scene-walk scene lbox root-gid 0.0 0.0 0 0
                              ops-cell visited-items visited-groups
                              texts-cell state nil))
          (unless insp
            (setcar (cdr sub-entry) next-sub-ht)
            (setcar (cddr sub-entry) prev-sub-ht))
          (setf (egaf--scene-text-runs scene)
                (vconcat (nreverse (car egaf--scene-runs-acc))))
          (egaf--scene-emit-inspector scene ops-cell visited-items state root-gid))
        (let ((stale-items nil)
              (stale-groups nil))
          (maphash (lambda (id _op)
                     (unless (gethash id visited-items)
                       (push id stale-items)))
                   (egaf--scene-live-items scene))
          (dolist (id stale-items)
            (remhash id (egaf--scene-live-items scene))
            (remhash id (egaf--scene-patched-items scene))
            (push (list :remove id) (car ops-cell)))
          (maphash (lambda (gid _op)
                     (unless (gethash gid visited-groups)
                       (push gid stale-groups)))
                   (egaf--scene-live-groups scene))
          (dolist (gid stale-groups)
            (remhash gid (egaf--scene-live-groups scene))
            (push (list :remove-group gid) (car ops-cell)))
          (when stale-groups
            (let ((stale-vt nil))
              (maphash (lambda (id op)
                         (when (memq (plist-get (cddr op) :group) stale-groups)
                           (push id stale-vt)))
                       (egaf--scene-vtext-items scene))
              (dolist (id stale-vt)
                (remhash id (egaf--scene-vtext-items scene))
                (push (list :remove id) (car ops-cell))))))
        (let ((ops (nreverse (car ops-cell))))
          (when t-walk0
            (aset egaf--bench-sink 3
                  (+ (aref egaf--bench-sink 3) (* 1000.0 (- (float-time) t-walk0))))
            (aset egaf--bench-sink 15
                  (+ (aref egaf--bench-sink 15) (length ops))))
          (cl-incf (egaf--scene-flush-count scene))
          (setf (egaf--scene-last-op-count scene) (length ops)
                (egaf--scene-last-scroll-only scene) nil
                (egaf--scene-last-texts scene) (nreverse (car texts-cell)))
          (when ops
            (let ((t-app0 (and egaf--bench-sink (float-time))))
              (condition-case err
                  (egfx-scene-apply canvas ops)
                (error
                 ;; Roll back cached live items/groups so the next flush re-emits
                 ;; a complete scene instead of sending orphaned diffs forever.
                 (egaf--scene-reset scene)
                 (ignore-errors (egfx-scene-apply canvas '((:clear))))
                 (signal (car err) (cdr err))))
              (when t-app0
                (aset egaf--bench-sink 4
                      (+ (aref egaf--bench-sink 4) (* 1000.0 (- (float-time) t-app0)))))))
          (length ops))))))

(defun egaf--scene-patch-op (op prop-overrides)
  "Return a copy of retained GPU scene item OP with PROP-OVERRIDES applied.
Supports `:anchor-bottom t' alongside `:h' to keep the item's bottom edge fixed."
  (let* ((head (list (nth 0 op) (nth 1 op)))
         (plist (copy-sequence (nthcdr 2 op)))
         (anchor-b (plist-get prop-overrides :anchor-bottom))
         (old-h (and anchor-b (plist-get plist :h)))
         (old-y (and anchor-b (plist-get plist :y)))
         (p prop-overrides))
    (while p
      (let ((k (car p))
            (v (cadr p)))
        (unless (eq k :anchor-bottom)
          (setq plist (plist-put plist k v)))
        (setq p (cddr p))))
    (when (and anchor-b (numberp old-h) (numberp old-y))
      (let ((new-h (plist-get plist :h)))
        (when (numberp new-h)
          (setq plist (plist-put plist :y (+ old-y (- old-h new-h)))))))
    (nconc head plist)))

(defun egaf--scene-merge-patch-overrides (existing overrides)
  "Merge compositor OVERRIDES plist into EXISTING override plist."
  (let ((out (copy-sequence existing))
        (p overrides))
    (when (and (plist-member overrides :h)
               (not (plist-member overrides :anchor-bottom)))
      (setq out (plist-put out :anchor-bottom nil)))
    (while p
      (setq out (plist-put out (car p) (cadr p))
            p (cddr p)))
    out))

(defun egaf--scene-patch-batch (scene canvas patches)
  "Apply O(1) compositor PATCHES directly to retained GPU items in SCENE.
Each element of PATCHES is `(NODE-ID :PROP VAL ...)'.  Updates `live-items',
records active overrides so unrelated `egaf--scene-flush' commits do not snap
patched properties back to stale cached-tree values, and dispatches a single
`egfx-scene-apply' with zero reconcile or layout."
  (when (and scene canvas (egfx-live-p canvas) patches)
    (let ((id-map (egaf--scene-id-to-item scene))
          (live (egaf--scene-live-items scene))
          (patched (egaf--scene-patched-items scene))
          (ops nil))
      (dolist (entry patches)
        (let* ((node-id (car entry))
               (overrides (cdr entry))
               (item-id (and node-id (gethash node-id id-map)))
               (prev (and item-id (gethash item-id live))))
          (when (and prev overrides)
            (let* ((rec (gethash item-id patched))
                   (base-op (if rec (car rec) prev))
                   (merged (egaf--scene-merge-patch-overrides (cdr rec) overrides))
                   (next (egaf--scene-patch-op base-op merged)))
              (puthash item-id (cons base-op merged) patched)
              (unless (equal prev next)
                (puthash item-id next live)
                (push next ops))))))
      (when ops
        (setq ops (nreverse ops))
        (when egaf--bench-sink
          (aset egaf--bench-sink 15 (+ (aref egaf--bench-sink 15) (length ops))))
        (let ((t-app0 (and egaf--bench-sink (float-time))))
          (condition-case err
              (egfx-scene-apply canvas ops)
            (error
             (egaf--scene-reset scene)
             (ignore-errors (egfx-scene-apply canvas '((:clear))))
             (signal (car err) (cdr err))))
          (when t-app0
            (aset egaf--bench-sink 4
                  (+ (aref egaf--bench-sink 4) (* 1000.0 (- (float-time) t-app0))))))
        (length ops)))))

(defun egaf--scene-scroll-fast (scene canvas scroll-id sx sy style &optional skip-coords)
  "Apply O(1) GPU group-transform scroll update for SCROLL-ID to (SX, SY).
Returns nil when SCROLL-ID contains `position: sticky' items so caller falls
back to `egaf--scene-flush' to pin sticky headers cleanly.  When SKIP-COORDS
is non-nil, defers child screen-coord recalculation for lazy pointer sync."
  (when-let* ((canvas (and canvas (egfx-live-p canvas) canvas))
              (info (gethash scroll-id (egaf--scene-scroll-groups scene)))
              ((not (plist-get info :has-sticky)))
              (gid (plist-get info :gid))
              (parent (plist-get info :parent))
              (clip (plist-get info :clip))
              (lbox (plist-get info :lbox)))
    (let* ((ops-cell (list nil))
           (visited-items (egaf--scene-visited-items-scratch scene))
           (visited-groups (egaf--scene-visited-groups-scratch scene))
           (gop (list :group gid :parent parent :z 0 :visible t
                      :tx (- (float sx)) :ty (- (float sy))
                      :scale 1.0 :opacity 1.0 :clip clip)))
      (clrhash visited-items)
      (clrhash visited-groups)
      (setf (egaf-lbox-scroll-x lbox) (float sx)
            (egaf-lbox-scroll-y lbox) (float sy))
      (unless skip-coords
        (egaf--resolve-screen-coords
         lbox
         (- (egaf-lbox-abs-x lbox) (egaf-lbox-x lbox))
         (- (egaf-lbox-abs-y lbox) (egaf-lbox-y lbox))
         (egaf-lbox-clip-rect lbox)))
      (egaf--scene-emit-group scene ops-cell visited-groups gop)
      (egaf--scene-emit-scrollbar scene ops-cell visited-items lbox parent
                                  (plist-get info :sb-z)
                                  style scroll-id (float sx) (float sy))
      (let ((ops (nreverse (car ops-cell))))
        (when ops
          (when egaf--bench-sink
            (aset egaf--bench-sink 15 (+ (aref egaf--bench-sink 15) (length ops))))
          (cl-incf (egaf--scene-flush-count scene))
          (setf (egaf--scene-last-op-count scene) (length ops)
                (egaf--scene-last-scroll-only scene) t)
          (let ((t-app0 (and egaf--bench-sink (float-time))))
            (condition-case err
                (egfx-scene-apply canvas ops)
              (error
               (egaf--scene-reset scene)
               (ignore-errors (egfx-scene-apply canvas '((:clear))))
               (signal (car err) (cdr err))))
            (when t-app0
              (aset egaf--bench-sink 4
                    (+ (aref egaf--bench-sink 4) (* 1000.0 (- (float-time) t-app0)))))))
        t))))

(defun egaf--scene-collect-descendant-gids (live-groups root-gid)
  "Return hash table containing ROOT-GID and any descendant group in LIVE-GROUPS."
  (let ((sub (make-hash-table :test #'eql :size 8)))
    (puthash root-gid t sub)
    (maphash
     (lambda (gid gop)
       (unless (gethash gid sub)
         (let ((cur (plist-get (cddr gop) :parent))
               (hops 0))
           (while (and (integerp cur) (> cur 0) (< hops 16))
             (if (or (= cur root-gid) (gethash cur sub))
                 (progn
                   (puthash gid t sub)
                   (setq cur 0))
               (let ((pop (gethash cur live-groups)))
                 (setq cur (and pop (plist-get (cddr pop) :parent))
                       hops (1+ hops))))))))
     live-groups)
    sub))

(defun egaf--scene-flush-virtual-scroll (scene canvas scroll-id slb state)
  "Reconcile strictly virtual scroll subtree SLB in O(k) without full app walk."
  (when-let* ((canvas (and canvas (egfx-live-p canvas) canvas))
              ((not (plist-get state :inspector)))
              (info (gethash scroll-id (egaf--scene-scroll-groups scene)))
              ((not (plist-get info :has-sticky)))
              (sgid (plist-get info :gid))
              (parent-gid (plist-get info :parent))
              (clip (plist-get info :clip))
              (lx (plist-get info :lx))
              (ly (plist-get info :ly))
              (my-stack-z (plist-get info :stack-z))
              (my-depth (plist-get info :depth))
              (opac (plist-get info :opac))
              (sb-z (plist-get info :sb-z)))
    (let* ((t-walk0 (and egaf--bench-sink (float-time)))
           (sx (float (or (egaf-lbox-scroll-x slb) 0.0)))
           (sy (float (or (egaf-lbox-scroll-y slb) 0.0)))
           (style (plist-get state :style))
           (live-items (egaf--scene-live-items scene))
           (live-groups (egaf--scene-live-groups scene))
           (old-sub-gids (egaf--scene-collect-descendant-gids live-groups sgid))
           (ops-cell (list nil))
           (visited-items (egaf--scene-visited-items-scratch scene))
           (visited-groups (egaf--scene-visited-groups-scratch scene))
           (texts-cell (list nil))
           (lbox-runs-ht (egaf--scene-lbox-runs scene))
           (old-runs (egaf--scene-text-runs scene))
           (kept-runs nil)
           (gop (list :group sgid :parent parent-gid :z 0 :visible t
                      :tx (- sx) :ty (- sy) :scale 1.0 :opacity 1.0
                      :clip clip)))
      (clrhash visited-items)
      (clrhash visited-groups)
      (when (vectorp old-runs)
        (dotimes (i (length old-runs))
          (let ((r (aref old-runs i)))
            (if (gethash (aref r 3) old-sub-gids)
                (remhash (aref r 0) lbox-runs-ht)
              (push r kept-runs)))))
      (puthash scroll-id (plist-put (copy-sequence info) :lbox slb)
               (egaf--scene-scroll-groups scene))
      (egaf--scene-invalidate-subcache-ancestors scene slb)
      (dolist (ch (egaf-lbox-children slb))
        (egaf--scene-invalidate-subcache-ancestors scene ch))
      (let ((egaf--scene-runs-acc (cons nil lbox-runs-ht))
            (egaf--scene-sub-ctx nil))
        (egaf--scene-emit-group scene ops-cell visited-groups gop)
        (dolist (ch (egaf-lbox-children slb))
          (egaf--scene-walk scene ch sgid lx ly my-stack-z (1+ my-depth)
                            ops-cell visited-items visited-groups
                            texts-cell state (cons ly sy) opac))
        (egaf--scene-emit-scrollbar scene ops-cell visited-items slb parent-gid
                                    sb-z style scroll-id sx sy)
        (setf (egaf--scene-text-runs scene)
              (vconcat (nreverse kept-runs)
                       (nreverse (car egaf--scene-runs-acc)))))
      (let ((stale-items nil)
            (stale-groups nil))
        (maphash (lambda (id op)
                   (when (and (gethash (plist-get (cddr op) :group) old-sub-gids)
                              (not (gethash id visited-items)))
                     (push id stale-items)))
                 live-items)
        (dolist (id stale-items)
          (remhash id live-items)
          (remhash id (egaf--scene-patched-items scene))
          (push (list :remove id) (car ops-cell)))
        (maphash (lambda (gid _)
                   (unless (gethash gid visited-groups)
                     (push gid stale-groups)))
                 old-sub-gids)
        (dolist (gid stale-groups)
          (remhash gid live-groups)
          (push (list :remove-group gid) (car ops-cell))))
      (let ((ops (nreverse (car ops-cell))))
        (when t-walk0
          (aset egaf--bench-sink 3
                (+ (aref egaf--bench-sink 3) (* 1000.0 (- (float-time) t-walk0))))
          (aset egaf--bench-sink 15
                (+ (aref egaf--bench-sink 15) (length ops))))
        (cl-incf (egaf--scene-flush-count scene))
        (setf (egaf--scene-last-op-count scene) (length ops)
              (egaf--scene-last-scroll-only scene) nil)
        (when ops
          (let ((t-app0 (and egaf--bench-sink (float-time))))
            (condition-case err
                (egfx-scene-apply canvas ops)
              (error
               (egaf--scene-reset scene)
               (ignore-errors (egfx-scene-apply canvas '((:clear))))
               (signal (car err) (cdr err))))
            (when t-app0
              (aset egaf--bench-sink 4
                    (+ (aref egaf--bench-sink 4) (* 1000.0 (- (float-time) t-app0)))))))
        t))))

(defun egaf--scene-hover-fast-eligible-p (scene lb)
  "Return non-nil if LB's `:hover' delta can be patched without child walk."
  (when-let* ((meta (and (egaf-lbox-p lb) (gethash lb egaf--scene-lbox-meta)))
              ((eq (aref meta 0) scene))
              (node (egaf-lbox-node lb))
              (props (egaf-node-props node)))
    (and (not (eq (egaf-node-type node) 'editable))
         (null (egaf-lbox-sticky-offset lb))
         (null (plist-get props :transition))
         (null (plist-get props :transform))
         (let ((hov (or (plist-get props :hover) (plist-get props :hover-style))))
           (and (listp hov)
                (not (plist-member hov :opacity))
                (not (plist-member hov :transform))
                (not (plist-member hov :transition)))))))

(defun egaf--scene-patch-hover (scene canvas lbs state)
  "Patch `:hover' pseudo-styles for LBS in O(1) without walking full scene tree."
  (when (and scene canvas (egfx-live-p canvas) lbs
             (not (plist-get state :inspector))
             (cl-every (lambda (lb) (egaf--scene-hover-fast-eligible-p scene lb))
                       lbs))
    (let ((ops-cell (list nil))
          (visited-items (egaf--scene-visited-items-scratch scene))
          (visited-groups (egaf--scene-visited-groups-scratch scene))
          (texts-cell (list nil))
          (egaf--scene-shallow-walk-p t)
          (egaf--scene-sub-ctx nil)
          (egaf--scene-runs-acc nil))
      (clrhash visited-items)
      (clrhash visited-groups)
      (dolist (lb lbs)
        (egaf--scene-invalidate-subcache-ancestors scene lb)
        (let* ((meta (gethash lb egaf--scene-lbox-meta))
               (old-ids (aref meta 8)))
          (egaf--scene-walk scene lb
                            (aref meta 1) (aref meta 2) (aref meta 3)
                            (aref meta 4) (aref meta 5)
                            ops-cell visited-items visited-groups
                            texts-cell state
                            (aref meta 6) (aref meta 7))
          (let* ((new-meta (gethash lb egaf--scene-lbox-meta))
                 (new-ids (and new-meta (aref new-meta 8))))
            (dolist (oid old-ids)
              (unless (memql oid new-ids)
                (remhash oid (egaf--scene-live-items scene))
                (remhash oid (egaf--scene-patched-items scene))
                (push (list :remove oid) (car ops-cell)))))))
      (let ((ops (nreverse (car ops-cell))))
        (cl-incf (egaf--scene-flush-count scene))
        (setf (egaf--scene-last-op-count scene) (length ops)
              (egaf--scene-last-scroll-only scene) nil)
        (when ops
          (when egaf--bench-sink
            (aset egaf--bench-sink 15 (+ (aref egaf--bench-sink 15) (length ops))))
          (let ((t-app0 (and egaf--bench-sink (float-time))))
            (condition-case err
                (egfx-scene-apply canvas ops)
              (error
               (egaf--scene-reset scene)
               (ignore-errors (egfx-scene-apply canvas '((:clear))))
               (signal (car err) (cdr err))))
            (when t-app0
              (aset egaf--bench-sink 4
                    (+ (aref egaf--bench-sink 4) (* 1000.0 (- (float-time) t-app0)))))))
        t))))

(provide 'egaf-scene)
;;; egaf-scene.el ends here
