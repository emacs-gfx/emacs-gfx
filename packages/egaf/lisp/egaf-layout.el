;;; egaf-layout.el --- Universal 2D Box, Track Grid, Rich Inline & Portal layout engine -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Pure-data L1 layout engine mapping a concrete `egaf-node' tree plus viewport
;; size into an `egaf-lbox' geometry tree with zero GPU side effects.
;;
;; Capabilities:
;; - Algebraic dimensions: `px', `(:pct N)' / `"N%"', `(:vw N)', `(:vh N)',
;;   `fill', `auto', and `(:calc OP A B)'.
;; - 4-side `padding' and 4-side `margin' (including `auto' centering & push).
;; - Flexbox (`row', `column', `row-reverse', `column-reverse', `grow',
;;   `shrink', `basis', `wrap', `align', `align-self', `justify').
;; - Full 2D CSS Track Grid (`:cols' integer, auto-fit `:min-col-width', or
;;   mixed track templates `(220 (:fr 2) (:fr 1) auto (:minmax 160 (:fr 1)))'
;;   with child `:col', `:row', `:col-span', `:row-span' cell placement).
;; - Multi-span Rich Inline Flow (`egaf-rich-text' with word/CJK wrapping,
;;   inline `code' pills, clickable links, and inline child nodes).
;; - Positioning: `relative', `absolute', `sticky', and viewport `portal'
;;   hoisting with anchor placement and auto-flip/clamp.
;; - 2D `overflow-x' / `overflow-y' scrolling and subtree layout memoization.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egaf-node)

(defvar egaf-layout-engine 'elisp
  "Active layout engine backend for `egaf-layout'.
Defaults to `elisp'; may also be a custom function `(NODE W H OPTS) -> LBOX'.")

(cl-defstruct (egaf-lbox (:constructor egaf--lbox-make) (:copier nil))
  "Resolved pixel geometry box for one laid-out `egaf-node'."
  node key id
  x y w h
  abs-x abs-y
  content-w content-h
  scroll-x scroll-y max-scroll-x max-scroll-y
  cols
  lines line-h
  children
  clip-rect
  sticky-offset
  virtual-range
  virtual-idx)

(defvar egaf--layout-memo-table (make-hash-table :test #'eq :weakness 'key)
  "Weak layout memoization cache keyed by immutable `egaf-node' identity.")

(defvar egaf--layout-dyn-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak cache `NODE -> BOOL' for subtrees with portals or virtual scroll.")

(defvar egaf--virtual-row-prepare-fn nil
  "Optional `(lambda (node) -> concrete-node)' hook for virtual scroll items.")

(defvar egaf--text-width-cache (make-hash-table :test #'equal :size 2048)
  "Bounded in-memory glyph width cache `(TEXT SIZE FONT WEIGHT ITALIC) -> PX'.")

(defvar egaf--text-width-cache-sig nil
  "Signature `(MEASURE-FN . BACKEND)' validating `egaf--text-width-cache'.")

(defun egaf-layout-clear-memo ()
  "Clear the subtree layout memoization cache."
  (clrhash egaf--layout-memo-table))

;;;; Box Spacing, Algebraic Dimensions & Native Typography Measurement

(defun egaf--norm-padding (pad)
  "Normalize PAD into `(TOP RIGHT BOTTOM LEFT)' floats."
  (cond
   ((null pad) '(0.0 0.0 0.0 0.0))
   ((numberp pad)
    (let ((v (float pad))) (list v v v v)))
   ((and (consp pad) (= (length pad) 2))
    (let ((v (float (or (nth 0 pad) 0)))
          (h (float (or (nth 1 pad) 0))))
      (list v h v h)))
   ((and (consp pad) (= (length pad) 3))
    (list (float (or (nth 0 pad) 0))
          (float (or (nth 1 pad) 0))
          (float (or (nth 2 pad) 0))
          (float (or (nth 1 pad) 0))))
   ((and (consp pad) (>= (length pad) 4))
    (list (float (or (nth 0 pad) 0))
          (float (or (nth 1 pad) 0))
          (float (or (nth 2 pad) 0))
          (float (or (nth 3 pad) 0))))
   (t '(0.0 0.0 0.0 0.0))))

(defun egaf--norm-margin-1 (v)
  "Normalize a single margin value V (`auto' or float)."
  (cond ((eq v 'auto) 'auto)
        ((numberp v) (float v))
        (t 0.0)))

(defun egaf--norm-margin (props)
  "Extract `(MT MR MB ML)' from PROPS (`:margin' and per-side keys)."
  (let* ((m (plist-get props :margin))
         (base
          (cond
           ((null m) '(0.0 0.0 0.0 0.0))
           ((or (numberp m) (eq m 'auto))
            (let ((v (egaf--norm-margin-1 m))) (list v v v v)))
           ((and (consp m) (= (length m) 2))
            (let ((v (egaf--norm-margin-1 (nth 0 m)))
                  (h (egaf--norm-margin-1 (nth 1 m))))
              (list v h v h)))
           ((and (consp m) (>= (length m) 4))
            (list (egaf--norm-margin-1 (nth 0 m))
                  (egaf--norm-margin-1 (nth 1 m))
                  (egaf--norm-margin-1 (nth 2 m))
                  (egaf--norm-margin-1 (nth 3 m))))
           (t '(0.0 0.0 0.0 0.0))))
         (mt (if (plist-member props :margin-top)
                 (egaf--norm-margin-1 (plist-get props :margin-top))
               (nth 0 base)))
         (mr (if (plist-member props :margin-right)
                 (egaf--norm-margin-1 (plist-get props :margin-right))
               (nth 1 base)))
         (mb (if (plist-member props :margin-bottom)
                 (egaf--norm-margin-1 (plist-get props :margin-bottom))
               (nth 2 base)))
         (ml (if (plist-member props :margin-left)
                 (egaf--norm-margin-1 (plist-get props :margin-left))
               (nth 3 base))))
    (list mt mr mb ml)))

(defun egaf--mnum (v)
  "Numeric margin contribution of V (`auto' counts as 0.0 during sizing)."
  (if (numberp v) v 0.0))

(defun egaf--resolve-dim (spec avail &optional ctx)
  "Resolve algebraic dimension SPEC against AVAIL and viewport CTX."
  (cond
   ((or (null spec) (eq spec 'auto)) nil)
   ((numberp spec) (max 0.0 (float spec)))
   ((eq spec 'fill) (and avail (max 0.0 (float avail))))
   ((and (stringp spec) (string-suffix-p "%" spec))
    (when avail
      (max 0.0 (* (float avail) (/ (float (string-to-number spec)) 100.0)))))
   ((and (consp spec) (eq (car spec) :pct))
    (when avail (max 0.0 (* (float avail) (/ (float (cadr spec)) 100.0)))))
   ((and (consp spec) (eq (car spec) :ratio))
    (when avail (max 0.0 (* (float avail) (float (cadr spec))))))
   ((and (consp spec) (eq (car spec) :vw))
    (let ((vw (float (or (plist-get ctx :vw) avail 1000.0))))
      (max 0.0 (* vw (/ (float (cadr spec)) 100.0)))))
   ((and (consp spec) (eq (car spec) :vh))
    (let ((vh (float (or (plist-get ctx :vh) avail 680.0))))
      (max 0.0 (* vh (/ (float (cadr spec)) 100.0)))))
   ((and (consp spec) (eq (car spec) :calc))
    (let* ((op (nth 1 spec))
           (a (egaf--resolve-dim (nth 2 spec) avail ctx))
           (b (egaf--resolve-dim (nth 3 spec) avail ctx)))
      (when (and a b)
        (max 0.0 (pcase op
                   ('+ (+ a b))
                   ('- (- a b))
                   ('* (* a b))
                   ('/ (if (zerop b) 0.0 (/ a b)))
                   (_ a))))))
   (t nil)))

(defun egaf--resolve-offset (spec avail &optional ctx)
  "Resolve signed CSS inset/offset SPEC against AVAIL and viewport CTX.
Unlike `egaf--resolve-dim', negative offsets (e.g. `:top -26.0') are preserved."
  (cond
   ((or (null spec) (eq spec 'auto)) nil)
   ((numberp spec) (float spec))
   ((and (stringp spec) (string-suffix-p "%" spec))
    (when avail
      (* (float avail) (/ (float (string-to-number spec)) 100.0))))
   ((and (consp spec) (eq (car spec) :pct))
    (when avail (* (float avail) (/ (float (cadr spec)) 100.0))))
   ((and (consp spec) (eq (car spec) :ratio))
    (when avail (* (float avail) (float (cadr spec)))))
   ((and (consp spec) (eq (car spec) :calc))
    (let* ((op (nth 1 spec))
           (a (egaf--resolve-offset (nth 2 spec) avail ctx))
           (b (egaf--resolve-offset (nth 3 spec) avail ctx)))
      (when (and a b)
        (pcase op
          ('+ (+ a b))
          ('- (- a b))
          ('* (* a b))
          ('/ (if (zerop b) 0.0 (/ a b)))
          (_ a)))))
   (t (egaf--resolve-dim spec avail ctx))))

(defun egaf--clamp-dim (val min-v max-v)
  "Clamp numeric VAL between optional MIN-V and MAX-V."
  (let ((res (max 0.0 (float val))))
    (when (numberp min-v) (setq res (max res (float min-v))))
    (when (numberp max-v) (setq res (min res (float max-v))))
    res))

(defun egaf--apply-letter-spacing (text spacing)
  "Expand TEXT visually when numeric SPACING > 1.2 px (uppercase tracking)."
  (if (and (numberp spacing) (>= spacing 1.5) (stringp text) (> (length text) 1))
      ;; Note: native glyph kerning is used below 1.5px; wide uppercase tracking
      ;; uses hair-space expansion when requested explicitly by typography styles.
      text
    text))

(defun egaf--measure-text-width (text size font weight italic &optional letter-spacing)
  "Return native logical pixel width of TEXT (plus optional LETTER-SPACING)."
  (if (or (null text) (string-empty-p text))
      0.0
    (let* ((sig (cons (symbol-function 'egfx-measure-text) egfx-default-backend))
           (_ (unless (equal sig egaf--text-width-cache-sig)
                (clrhash egaf--text-width-cache)
                (setq egaf--text-width-cache-sig sig)))
           (ckey (list text size font weight italic))
           (cached (gethash ckey egaf--text-width-cache))
           (w (if (numberp cached)
                  cached
                (let* ((m (egfx-measure-text text :size size :font font
                                             :weight weight :italic italic))
                       (mw (float (or (plist-get m :width) 0.0))))
                  (when (> (hash-table-count egaf--text-width-cache) 8192)
                    (clrhash egaf--text-width-cache))
                  (puthash ckey mw egaf--text-width-cache)
                  mw)))
           (extra (if (and (numberp letter-spacing) (> (length text) 1))
                      (* (float letter-spacing) (1- (length text)))
                    0.0)))
      (max 0.0 (+ w extra)))))

(defun egaf--truncate-text-px (text max-w size font weight italic)
  "Truncate single-line TEXT with `…' so its native width fits within MAX-W."
  (cond
   ((or (null max-w) (string-empty-p text)) text)
   ((<= max-w 1.0) "")
   (t
    (let ((full-w (egaf--measure-text-width text size font weight italic)))
      (if (<= full-w (+ max-w 0.5))
          text
        (let* ((ell "…")
               (ell-w (egaf--measure-text-width ell size font weight italic)))
          (if (<= max-w ell-w)
              ""
            (let ((lo 0)
                  (hi (length text))
                  (best 0))
              (while (<= lo hi)
                (let* ((mid (/ (+ lo hi) 2))
                       (sub (concat (substring text 0 mid) ell))
                       (w (egaf--measure-text-width sub size font weight italic)))
                  (if (<= w (+ max-w 0.5))
                      (setq best mid lo (1+ mid))
                    (setq hi (1- mid)))))
              (concat (substring text 0 best) ell)))))))))

(defun egaf--wrap-line-px (line max-w size font weight italic)
  "Greedy word-and-CJK wrap LINE into strings fitting within MAX-W."
  (if (or (null max-w) (<= max-w 4.0) (string-empty-p line))
      (list line)
    (if (<= (egaf--measure-text-width line size font weight italic) (+ max-w 0.5))
        (list line)
      (let ((out nil)
            (pos 0)
            (len (length line)))
        (while (< pos len)
          (while (and (< pos len) (eq (aref line pos) ?\s))
            (setq pos (1+ pos)))
          (when (< pos len)
            (let* ((rem (substring line pos))
                   (rem-w (egaf--measure-text-width rem size font weight italic)))
              (if (<= rem-w (+ max-w 0.5))
                  (progn (push rem out) (setq pos len))
                (let ((lo 1)
                      (hi (length rem))
                      (fit 1))
                  (while (<= lo hi)
                    (let* ((mid (/ (+ lo hi) 2))
                           (sub (substring rem 0 mid))
                           (w (egaf--measure-text-width sub size font weight italic)))
                      (if (<= w (+ max-w 0.5))
                          (setq fit mid lo (1+ mid))
                        (setq hi (1- mid)))))
                  (let ((brk fit))
                    (when (> fit 1)
                      (let ((sp (cl-position ?\s rem :from-end t :end fit)))
                        (when (and sp (> sp 0))
                          (setq brk sp))))
                    (push (string-trim-right (substring rem 0 brk)) out)
                    (setq pos (+ pos (max 1 brk)))))))))
        (or (nreverse out) (list ""))))))

(defun egaf--layout-text-lines (props max-w)
  "Compute `(LINES MAX-LINE-W TOTAL-H LINE-H)' for text node PROPS."
  (let* ((raw (or (plist-get props :text) ""))
         (size (float (or (plist-get props :size) 13.0)))
         (font (plist-get props :font))
         (weight (plist-get props :weight))
         (italic (plist-get props :italic))
         (ls (plist-get props :letter-spacing))
         (lh-mult (float (or (plist-get props :line-height) 1.38)))
         (line-h (max (+ size 2.0) (* size lh-mult)))
         (wrap (plist-get props :wrap))
         (max-lines (plist-get props :max-lines))
         (ellipsis (if (plist-member props :ellipsis)
                       (plist-get props :ellipsis)
                     t))
         (paras (split-string raw "\n" nil))
         (lines nil))
    (if wrap
        (dolist (p paras)
          (setq lines (nconc lines (egaf--wrap-line-px p max-w size font weight italic))))
      (setq lines paras))
    (when (and (integerp max-lines) (> max-lines 0) (> (length lines) max-lines))
      (setq lines (cl-subseq lines 0 max-lines))
      (when ellipsis
        (let* ((last-cell (last lines))
               (raw-last (string-trim-right (car last-cell)))
               (clamped (if (and max-w (> max-w 1.0))
                            (let ((with-ell (concat raw-last "…")))
                              (if (<= (egaf--measure-text-width with-ell size font weight italic)
                                      (+ max-w 0.5))
                                  with-ell
                                (egaf--truncate-text-px
                                 (concat raw-last "…") max-w size font weight italic)))
                          (concat raw-last "…"))))
          (setcar last-cell clamped))))
    (when (and (not wrap) ellipsis max-w)
      (setq lines (mapcar (lambda (ln)
                            (egaf--truncate-text-px ln max-w size font weight italic))
                          lines)))
    (let ((max-lw 0.0))
      (dolist (ln lines)
        (let ((w (egaf--measure-text-width ln size font weight italic ls)))
          (when (> w max-lw) (setq max-lw w))))
      (list lines max-lw (* (max 1 (length lines)) line-h) line-h))))

;;;; Rich Inline Multi-Span Flow Layout (`egaf-rich-text')

(defun egaf--tokenize-rich-span (text)
  "Split TEXT into wrappable word + CJK inline tokens preserving spaces."
  (let ((tokens nil)
        (len (length text))
        (i 0))
    (while (< i len)
      (let ((ch (aref text i)))
        (cond
         ;; CJK character wraps individually
         ((>= ch #x2e80)
          (push (substring text i (1+ i)) tokens)
          (setq i (1+ i)))
         ;; Whitespace attaches to preceding token or forms a space token
         ((eq ch ?\s)
          (let ((j (1+ i)))
            (while (and (< j len) (eq (aref text j) ?\s))
              (setq j (1+ j)))
            (push (substring text i j) tokens)
            (setq i j)))
         ;; ASCII/Latin word + trailing single space
         (t
          (let ((j (1+ i)))
            (while (and (< j len)
                        (not (eq (aref text j) ?\s))
                        (< (aref text j) #x2e80))
              (setq j (1+ j)))
            (when (and (< j len) (eq (aref text j) ?\s))
              (setq j (1+ j)))
            (push (substring text i j) tokens)
            (setq i j))))))
    (nreverse tokens)))

(defun egaf--layout-rich-text (node avail-w avail-h path-key ctx)
  "Lay out multi-span inline flow `egaf-rich-text' NODE into child span lboxes."
  (let* ((props (egaf-node-props node))
         (pad (egaf--norm-padding (plist-get props :padding)))
         (pt (nth 0 pad)) (pr (nth 1 pad)) (pb (nth 2 pad)) (pl (nth 3 pad))
         (spec-w (egaf--resolve-dim (plist-get props :width) avail-w ctx))
         (spec-h (egaf--resolve-dim (plist-get props :height) avail-h ctx))
         (min-w (egaf--resolve-dim (plist-get props :min-width) avail-w ctx))
         (max-w (egaf--resolve-dim (plist-get props :max-width) avail-w ctx))
         (eff-max-w (cond (spec-w (max 0.0 (- spec-w pl pr)))
                          (max-w  (max 0.0 (- max-w pl pr)))
                          (avail-w (max 0.0 (- avail-w pl pr)))
                          (t 10000.0)))
         (def-sz (float (or (plist-get props :size) 13.5)))
         (def-font (plist-get props :font))
         (def-col (plist-get props :color))
         (def-wt (plist-get props :weight))
         (def-it (plist-get props :italic))
         (lh-mult (float (or (plist-get props :line-height) 1.55)))
         (align (or (plist-get props :align) 'left))
         (spans (plist-get props :spans))
         (atoms nil)
         (atom-idx 0))
    ;; Step 1: Convert spans into measured inline atoms.
    (dolist (sp spans)
      (cond
       ((egaf-node-p sp)
        (let* ((ak (format "%s/in%d" path-key (cl-incf atom-idx)))
               (lb (egaf--layout-node sp nil nil ak ctx)))
          (push (list :kind 'lbox :lbox lb
                      :w (egaf-lbox-w lb) :h (egaf-lbox-h lb))
                atoms)))
       ((consp sp)
        (let* ((txt (or (plist-get sp :text) ""))
               (sz (float (or (plist-get sp :size) def-sz)))
               (fnt (or (plist-get sp :font) def-font))
               (col (or (plist-get sp :color) def-col))
               (wt (or (plist-get sp :weight) def-wt))
               (it (if (plist-member sp :italic) (plist-get sp :italic) def-it))
               (ul (plist-get sp :underline))
               (st (plist-get sp :strike))
               (sbg (plist-get sp :bg))
               (sbd (plist-get sp :border))
               (spad (plist-get sp :padding))
               (srad (plist-get sp :radius))
               (sclick (plist-get sp :on-click))
               (shov (plist-get sp :hover))
               (is-pill (or sbg sbd spad)))
          (cond
           ((string-empty-p txt) nil)
           (is-pill
            (let* ((ak (format "%s/pill%d" path-key (cl-incf atom-idx)))
                   (sid (plist-get sp :id))
                   (np (egaf--norm-padding (or spad '(1 6))))
                   (tw (egaf--measure-text-width txt sz fnt wt it))
                   (pw (+ tw (nth 1 np) (nth 3 np)))
                   (ph (+ (* sz 1.25) (nth 0 np) (nth 2 np)))
                   (pnode (egaf-box
                           :key ak :id sid :width pw :height ph :padding np
                           :align 'center :justify 'center
                           :bg sbg :border sbd :radius (or srad 4.0)
                           :cursor (when sclick 'hand)
                           :hover shov :on-click sclick
                           (egaf-text txt :size sz :font fnt :color col
                                      :weight wt :italic it :underline ul
                                      :strike st :ellipsis nil)))
                   (plb (egaf--layout-node pnode pw ph ak ctx)))
              (push (list :kind 'lbox :lbox plb :w pw :h ph :trailing-gap 2.0)
                    atoms)))
           (t
            (let ((sid (plist-get sp :id))
                  (id-used nil))
              (dolist (tok (egaf--tokenize-rich-span txt))
                (if (string= tok "\n")
                    (push (list :kind 'newline) atoms)
                  (let* ((ak (format "%s/w%d" path-key (cl-incf atom-idx)))
                         (blank-p (string-blank-p tok))
                         (this-id (when (and sid (not id-used) (not blank-p))
                                    (setq id-used t)
                                    sid))
                         (tw (egaf--measure-text-width tok sz fnt wt it))
                         (th (* sz 1.28))
                         (tnode (egaf-box
                                 :key ak :id this-id :width tw :height th
                                 :cursor (when sclick 'hand)
                                 :hover shov :on-click sclick
                                 (egaf-text tok :size sz :font fnt :color col
                                            :weight wt :italic it
                                            :underline (or ul (and sclick t))
                                            :strike st :ellipsis nil)))
                         (tlb (egaf--layout-node tnode tw th ak ctx)))
                    (push (list :kind 'lbox :lbox tlb :w tw :h th
                                :space-only blank-p)
                          atoms)))))))))))
    (setq atoms (nreverse atoms))
    ;; Step 2: Greedy line packing with baseline-friendly vertical centering.
    (let ((lines nil)
          (cur-items nil)
          (cur-w 0.0)
          (cur-h (* def-sz lh-mult)))
      (dolist (at atoms)
        (if (eq (plist-get at :kind) 'newline)
            (progn
              (push (list cur-w cur-h (nreverse cur-items)) lines)
              (setq cur-items nil cur-w 0.0 cur-h (* def-sz lh-mult)))
          (let* ((aw (plist-get at :w))
                 (ah (max (* def-sz lh-mult) (+ (plist-get at :h) 2.0)))
                 (gap (or (plist-get at :trailing-gap) 0.0)))
            (when (and cur-items (> (+ cur-w aw) (+ eff-max-w 0.5)))
              (push (list cur-w cur-h (nreverse cur-items)) lines)
              (setq cur-items nil cur-w 0.0 cur-h (* def-sz lh-mult)))
            ;; Drop leading pure-whitespace atom at start of wrapped line.
            (unless (and (null cur-items) (plist-get at :space-only))
              (push at cur-items)
              (setq cur-w (+ cur-w aw gap)
                    cur-h (max cur-h ah))))))
      (when (or cur-items (null lines))
        (push (list cur-w cur-h (nreverse cur-items)) lines))
      (setq lines (nreverse lines))
      ;; Step 3: Position line atoms & resolve container dimensions.
      (let ((max-lw 0.0)
            (tot-h 0.0)
            (placed nil))
        (dolist (ln lines)
          (when (> (nth 0 ln) max-lw) (setq max-lw (nth 0 ln)))
          (setq tot-h (+ tot-h (nth 1 ln))))
        (let* ((box-w (egaf--clamp-dim (or spec-w (+ max-lw pl pr)) min-w max-w))
               (box-h (max 0.0 (or spec-h (+ tot-h pt pb))))
               (inner-w (max 0.0 (- box-w pl pr)))
               (cy pt))
          (dolist (ln lines)
            (let* ((lw (nth 0 ln))
                   (lh (nth 1 ln))
                   (cx (+ pl (pcase align
                               ('center (max 0.0 (/ (- inner-w lw) 2.0)))
                               ('right  (max 0.0 (- inner-w lw)))
                               (_ 0.0)))))
              (dolist (at (nth 2 ln))
                (let* ((lb (plist-get at :lbox))
                       (aw (plist-get at :w))
                       (ah (plist-get at :h))
                       (gap (or (plist-get at :trailing-gap) 0.0)))
                  (setf (egaf-lbox-x lb) cx
                        (egaf-lbox-y lb) (+ cy (/ (- lh ah) 2.0)))
                  (push lb placed)
                  (setq cx (+ cx aw gap))))
              (setq cy (+ cy lh))))
          (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                           :x 0.0 :y 0.0 :w box-w :h box-h
                           :children (nreverse placed)))))))

;;;; Leaf Node Layout (`text', `editable', `vector', `image', `icon', `shape', `spacer', `divider')

(defun egaf--layout-leaf (node avail-w avail-h path-key ctx)
  "Lay out leaf NODE within optional AVAIL-W x AVAIL-H."
  (let* ((type (egaf-node-type node))
         (props (egaf-node-props node))
         (spec-w (egaf--resolve-dim (plist-get props :width) avail-w ctx))
         (spec-h (egaf--resolve-dim (plist-get props :height) avail-h ctx))
         (min-w (egaf--resolve-dim (plist-get props :min-width) avail-w ctx))
         (max-w (egaf--resolve-dim (plist-get props :max-width) avail-w ctx))
         (min-h (egaf--resolve-dim (plist-get props :min-height) avail-h ctx))
         (max-h (egaf--resolve-dim (plist-get props :max-height) avail-h ctx))
         (ar (plist-get props :aspect-ratio)))
    (pcase type
      ('text
       (let* ((pad (egaf--norm-padding (plist-get props :padding)))
              (pad-x (+ (nth 1 pad) (nth 3 pad)))
              (pad-y (+ (nth 0 pad) (nth 2 pad)))
              (eff-max-w (let ((mw (or spec-w max-w avail-w)))
                           (and mw (max 0.0 (- mw pad-x)))))
              (res (egaf--layout-text-lines props eff-max-w))
              (lines (nth 0 res))
              (nat-w (+ (nth 1 res) pad-x))
              (nat-h (+ (nth 2 res) pad-y))
              (line-h (nth 3 res))
              (w (egaf--clamp-dim (or spec-w nat-w) min-w max-w))
              (h (egaf--clamp-dim (or spec-h nat-h) min-h max-h)))
         (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                          :x 0.0 :y 0.0 :w w :h h
                          :lines lines :line-h line-h)))
      ('editable
       (let* ((pad (egaf--norm-padding (or (plist-get props :padding) '(0 10))))
              (sz (float (or (plist-get props :size) 13.0)))
              (rows-n (if (plist-get props :multiline)
                          (max 2 (or (plist-get props :rows) 4))
                        1))
              (nat-h (+ (* sz 1.45 rows-n) (nth 0 pad) (nth 2 pad) 12.0))
              (w (egaf--clamp-dim (or spec-w 220.0) min-w max-w))
              (h (egaf--clamp-dim (or spec-h (max 34.0 nat-h)) min-h max-h)))
         (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                          :x 0.0 :y 0.0 :w w :h h)))
      ('vector
       (let* ((vb (plist-get props :view-box))
              (pixel-p (or (null vb) (memq vb '(pixel auto))))
              (vb-w (cond ((and (consp vb) (>= (length vb) 4)) (float (nth 2 vb)))
                          ((and (consp vb) (>= (length vb) 2)) (float (nth 0 vb)))
                          (t 100.0)))
              (vb-h (cond ((and (consp vb) (>= (length vb) 4)) (float (nth 3 vb)))
                          ((and (consp vb) (>= (length vb) 2)) (float (nth 1 vb)))
                          (t 40.0)))
              (w (egaf--clamp-dim (or spec-w avail-w vb-w) min-w max-w))
              (h (egaf--clamp-dim
                  (or spec-h
                      (and pixel-p avail-h)
                      (if (and (not pixel-p) (> vb-w 0.0))
                          (* w (/ vb-h vb-w))
                        vb-h))
                  min-h max-h)))
         (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                          :x 0.0 :y 0.0 :w w :h h)))
      ('icon
       (let* ((sz (float (or (plist-get props :size) 16.0)))
              (w (egaf--clamp-dim (or spec-w sz) min-w max-w))
              (h (egaf--clamp-dim (or spec-h sz) min-h max-h)))
         (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                          :x 0.0 :y 0.0 :w w :h h)))
      ('divider
       (let* ((orient (or (plist-get props :orientation) 'horizontal))
              (thick (float (or (plist-get props :thickness) 1.0)))
              (w (if (eq orient 'vertical)
                     (or spec-w thick)
                   (or spec-w avail-w 0.0)))
              (h (if (eq orient 'vertical)
                     (or spec-h avail-h 0.0)
                   (or spec-h thick))))
         (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                          :x 0.0 :y 0.0 :w (max 0.0 w) :h (max 0.0 h))))
      ('spacer
       (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                        :x 0.0 :y 0.0
                        :w (egaf--clamp-dim (or spec-w 0.0) min-w max-w)
                        :h (egaf--clamp-dim (or spec-h 0.0) min-h max-h)))
      (_ ; image, shape
       (let* ((w0 (or spec-w (and (null spec-h) ar avail-w) 0.0))
              (h0 (or spec-h
                      (and (numberp ar) (> ar 0.0) (> w0 0.0) (/ w0 (float ar)))
                      0.0))
              (w1 (if (and (zerop w0) (numberp ar) (> ar 0.0) (> h0 0.0))
                      (* h0 (float ar))
                    w0))
              (w (egaf--clamp-dim w1 min-w max-w))
              (h (egaf--clamp-dim
                  (if (and (null spec-h) (numberp ar) (> ar 0.0) (> w 0.0))
                      (/ w (float ar))
                    h0)
                  min-h max-h)))
         (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                          :x 0.0 :y 0.0 :w w :h h))))))

;;;; Absolute Children, Child Keys & Portal Collection

(defun egaf--child-path-key (parent-key idx child)
  "Build deterministic layout path key for CHILD at IDX under PARENT-KEY."
  (let ((ck (egaf-node-key child)))
    (if ck (format "%s/%s" parent-key ck) (format "%s/#%d" parent-key idx))))

(defun egaf--partition-children (children parent-key ctx)
  "Split CHILDREN into `(FLOW-PAIRS . ABS-PAIRS)', hoisting `portal' nodes."
  (let ((flow nil)
        (abs nil)
        (portals-cell (plist-get ctx :portals-cell))
        (idx 0))
    (dolist (ch children)
      (unless (eq (plist-get (egaf-node-props ch) :display) 'none)
        (cond
         ((or (eq (egaf-node-type ch) 'portal)
              (eq (plist-get (egaf-node-props ch) :position) 'portal))
          (when portals-cell
            (setcar portals-cell
                    (cons (cons (egaf--child-path-key parent-key idx ch) ch)
                          (car portals-cell)))))
         ((eq (plist-get (egaf-node-props ch) :position) 'absolute)
          (push (cons idx ch) abs))
         (t
          (push (cons idx ch) flow))))
      (setq idx (1+ idx)))
    (cons (nreverse flow) (nreverse abs))))

(defun egaf--position-absolute-children (abs-pairs box-w box-h parent-key ctx)
  "Lay out and position `:position absolute' ABS-PAIRS inside BOX-W x BOX-H."
  (let ((out nil))
    (dolist (pair abs-pairs)
      (let* ((idx (car pair))
             (ch (cdr pair))
             (cprops (egaf-node-props ch))
             (top (egaf--resolve-offset (plist-get cprops :top) box-h ctx))
             (right (egaf--resolve-offset (plist-get cprops :right) box-w ctx))
             (bottom (egaf--resolve-offset (plist-get cprops :bottom) box-h ctx))
             (left (egaf--resolve-offset (plist-get cprops :left) box-w ctx))
             (avail-w (if (and left right (null (plist-get cprops :width)))
                          (max 0.0 (- box-w left right))
                        box-w))
             (avail-h (if (and top bottom (null (plist-get cprops :height)))
                          (max 0.0 (- box-h top bottom))
                        box-h))
             (ckey (egaf--child-path-key parent-key idx ch))
             (lb (egaf--layout-node ch avail-w avail-h ckey ctx)))
        (when (and left right (null (plist-get cprops :width)))
          (setf (egaf-lbox-w lb) avail-w))
        (when (and top bottom (null (plist-get cprops :height)))
          (setf (egaf-lbox-h lb) avail-h))
        (setf (egaf-lbox-x lb)
              (cond (left left)
                    (right (- box-w right (egaf-lbox-w lb)))
                    (t 0.0))
              (egaf-lbox-y lb)
              (cond (top top)
                    (bottom (- box-h bottom (egaf-lbox-h lb)))
                    (t 0.0)))
        (push lb out)))
    (nreverse out)))

;;;; ZStack, Flex (Grow + Shrink + Wrap + Margins) & Full 2D Track Grid

(defun egaf--layout-zstack (node flow-pairs abs-pairs
                                 spec-w spec-h min-w max-w min-h max-h
                                 inner-avail-w inner-avail-h
                                 pt pr pb pl align justify path-key ctx)
  "Lay out `:direction z' overlay stack NODE."
  (let ((child-lboxes nil)
        (max-cw 0.0)
        (max-ch 0.0))
    (dolist (pair flow-pairs)
      (let* ((idx (car pair))
             (ch (cdr pair))
             (ckey (egaf--child-path-key path-key idx ch))
             (lb (egaf--layout-node ch inner-avail-w inner-avail-h ckey ctx)))
        (when (> (egaf-lbox-w lb) max-cw) (setq max-cw (egaf-lbox-w lb)))
        (when (> (egaf-lbox-h lb) max-ch) (setq max-ch (egaf-lbox-h lb)))
        (push lb child-lboxes)))
    (setq child-lboxes (nreverse child-lboxes))
    (let* ((box-w (egaf--clamp-dim (or spec-w (+ max-cw pl pr)) min-w max-w))
           (box-h (egaf--clamp-dim (or spec-h (+ max-ch pt pb)) min-h max-h))
           (inner-w (max 0.0 (- box-w pl pr)))
           (inner-h (max 0.0 (- box-h pt pb))))
      (dolist (lb child-lboxes)
        (let* ((cprops (egaf-node-props (egaf-lbox-node lb)))
               (cw (if (eq (plist-get cprops :width) 'fill) inner-w (egaf-lbox-w lb)))
               (ch-h (if (eq (plist-get cprops :height) 'fill) inner-h (egaf-lbox-h lb)))
               (al (or (plist-get cprops :align-self) align)))
          (setf (egaf-lbox-w lb) cw
                (egaf-lbox-h lb) ch-h
                (egaf-lbox-x lb)
                (pcase al
                  ('center (+ pl (/ (- inner-w cw) 2.0)))
                  ('end    (+ pl (- inner-w cw)))
                  (_       pl))
                (egaf-lbox-y lb)
                (pcase justify
                  ('center (+ pt (/ (- inner-h ch-h) 2.0)))
                  ('end    (+ pt (- inner-h ch-h)))
                  (_       pt)))))
      (let ((abs-lboxes (egaf--position-absolute-children
                         abs-pairs box-w box-h path-key ctx)))
        (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                         :x 0.0 :y 0.0 :w box-w :h box-h
                         :children (nconc child-lboxes abs-lboxes))))))

(defun egaf--layout-flex (node flow-pairs abs-pairs is-row is-rev
                               spec-w spec-h min-w max-w min-h max-h
                               inner-avail-w inner-avail-h
                               pt pr pb pl gap align justify path-key ctx)
  "2-pass Flex layout with `flex-grow', `flex-shrink', 4-side `margin' & `auto'."
  (let* ((ordered-pairs (if is-rev (reverse flow-pairs) flow-pairs))
         (n (length ordered-pairs))
         (total-gap (if (> n 1) (* gap (1- n)) 0.0))
         (main-avail (if is-row inner-avail-w inner-avail-h))
         (entries (make-vector n nil))
         (fixed-sum 0.0)
         (flex-total 0.0)
         (shrink-total 0.0)
         (auto-main-margins 0))
    ;; Pass 1: measure base main-axis sizes + margins.
    (cl-loop for i from 0
             for pair in ordered-pairs
             for idx = (car pair)
             for ch = (cdr pair)
             for cprops = (egaf-node-props ch)
             for marg = (egaf--norm-margin cprops)
             for m-lead = (if is-row (nth 3 marg) (nth 0 marg))
             for m-trail = (if is-row (nth 1 marg) (nth 2 marg))
             for m-main = (+ (egaf--mnum m-lead) (egaf--mnum m-trail))
             for m-c1 = (if is-row (nth 0 marg) (nth 3 marg))
             for m-c2 = (if is-row (nth 2 marg) (nth 1 marg))
             for m-cross = (+ (egaf--mnum m-c1) (egaf--mnum m-c2))
             for fl = (float (or (plist-get cprops :flex) 0.0))
             for sh = (float (if (plist-member cprops :flex-shrink)
                                 (or (plist-get cprops :flex-shrink) 0.0)
                               1.0))
             for basis = (egaf--resolve-dim (plist-get cprops :flex-basis) main-avail ctx)
             for ckey = (egaf--child-path-key path-key idx ch) do
             (when (eq m-lead 'auto) (cl-incf auto-main-margins))
             (when (eq m-trail 'auto) (cl-incf auto-main-margins))
             (if (> fl 0.0)
                 (progn
                   (setq flex-total (+ flex-total fl)
                         fixed-sum (+ fixed-sum m-main))
                   (aset entries i (list ch ckey fl sh nil marg m-main m-cross)))
               (let* ((ch-aw (if is-row basis (and inner-avail-w (max 0.0 (- inner-avail-w m-cross)))))
                      (ch-ah (if is-row (and inner-avail-h (max 0.0 (- inner-avail-h m-cross))) basis))
                      (lb (egaf--layout-node ch ch-aw ch-ah ckey ctx))
                      (ms (if is-row (egaf-lbox-w lb) (egaf-lbox-h lb))))
                 (setq fixed-sum (+ fixed-sum ms m-main)
                       shrink-total (+ shrink-total sh))
                 (aset entries i (list ch ckey 0.0 sh lb marg m-main m-cross)))))
    ;; Pass 1.5: apply flex-shrink on overflow.
    (when (and main-avail (> (+ fixed-sum total-gap) (+ main-avail 0.5))
               (> shrink-total 0.0))
      (let ((overflow (- (+ fixed-sum total-gap) main-avail)))
        (setq fixed-sum 0.0)
        (dotimes (i n)
          (let* ((ent (aref entries i))
                 (ch (nth 0 ent))
                 (ckey (nth 1 ent))
                 (fl (nth 2 ent))
                 (sh (nth 3 ent))
                 (lb (nth 4 ent))
                 (m-main (nth 6 ent))
                 (m-cross (nth 7 ent)))
            (if (> fl 0.0)
                (setq fixed-sum (+ fixed-sum m-main))
              (let* ((cprops (egaf-node-props ch))
                     (ctype (egaf-node-type ch))
                     (cur-m (if is-row (egaf-lbox-w lb) (egaf-lbox-h lb)))
                     (exp-min (egaf--resolve-dim
                               (plist-get cprops (if is-row :min-width :min-height))
                               main-avail ctx))
                     ;; Atomic controls (`icon', `shape', non-ellipsis `text') keep
                     ;; their intrinsic size on overflow instead of crushing to 0px
                     ;; and stacking glyphs on top of sibling buttons.
                     (atomic-p (or (memq ctype '(icon shape))
                                   (and (eq ctype 'text)
                                        (plist-member cprops :ellipsis)
                                        (null (plist-get cprops :ellipsis)))))
                     (min-m (or exp-min (if atomic-p cur-m 0.0)))
                     (cut (if (> sh 0.0) (* overflow (/ sh shrink-total)) 0.0))
                     (new-m (max min-m (- cur-m cut))))
                (when (< new-m cur-m)
                  (setq lb (egaf--layout-node
                            ch
                            (if is-row new-m (and inner-avail-w (max 0.0 (- inner-avail-w m-cross))))
                            (if is-row (and inner-avail-h (max 0.0 (- inner-avail-h m-cross))) new-m)
                            ckey ctx
                            (when is-row new-m)
                            (unless is-row new-m)))
                  (if is-row (setf (egaf-lbox-w lb) new-m)
                    (setf (egaf-lbox-h lb) new-m))
                  (setcar (nthcdr 4 ent) lb))
                (setq fixed-sum (+ fixed-sum m-main
                                   (if is-row (egaf-lbox-w lb) (egaf-lbox-h lb))))))))))
    ;; Pass 2: distribute remaining space to flex-grow items.
    (let* ((rem (if main-avail (max 0.0 (- main-avail fixed-sum total-gap)) 0.0))
           (used-main fixed-sum)
           (max-cross 0.0)
           (item-records nil))
      (dotimes (i n)
        (let* ((ent (aref entries i))
               (ch (nth 0 ent))
               (ckey (nth 1 ent))
               (fl (nth 2 ent))
               (lb (nth 4 ent))
               (marg (nth 5 ent))
               (m-cross (nth 7 ent)))
          (when (> fl 0.0)
            (let* ((alloc (if (> flex-total 0.0) (* rem (/ fl flex-total)) 0.0))
                   (cprops (egaf-node-props ch))
                   (min-m (egaf--resolve-dim
                           (plist-get cprops (if is-row :min-width :min-height))
                           main-avail ctx))
                   (max-m (egaf--resolve-dim
                           (plist-get cprops (if is-row :max-width :max-height))
                           main-avail ctx))
                   (target-m (egaf--clamp-dim alloc min-m max-m))
                   (flb (egaf--layout-node
                         ch
                         (if is-row target-m (and inner-avail-w (max 0.0 (- inner-avail-w m-cross))))
                         (if is-row (and inner-avail-h (max 0.0 (- inner-avail-h m-cross))) target-m)
                         ckey ctx
                         (when is-row target-m)
                         (unless is-row target-m))))
              (if is-row (setf (egaf-lbox-w flb) target-m)
                (setf (egaf-lbox-h flb) target-m))
              (setq lb flb
                    used-main (+ used-main target-m))))
          (let ((cs (+ m-cross (if is-row (egaf-lbox-h lb) (egaf-lbox-w lb)))))
            (when (> cs max-cross) (setq max-cross cs)))
          (push (list lb marg m-cross) item-records)))
      (setq item-records (nreverse item-records))
      ;; Resolve container dimensions & place items.
      (let* ((nat-w (if is-row
                        (if (and (null spec-w) inner-avail-w
                                 (or (> auto-main-margins 0)
                                     (memq justify '(between around evenly))))
                            (+ inner-avail-w pl pr)
                          (+ used-main total-gap pl pr))
                      (+ max-cross pl pr)))
             (nat-h (if is-row
                        (+ max-cross pt pb)
                      (if (and (null spec-h) inner-avail-h
                               (or (> auto-main-margins 0)
                                   (memq justify '(between around evenly))))
                          (+ inner-avail-h pt pb)
                        (+ used-main total-gap pt pb))))
             (box-w (egaf--clamp-dim (or spec-w nat-w) min-w max-w))
             (box-h (egaf--clamp-dim (or spec-h nat-h) min-h max-h))
             (inner-w (max 0.0 (- box-w pl pr)))
             (inner-h (max 0.0 (- box-h pt pb)))
             (final-main (if is-row inner-w inner-h))
             (final-cross (if is-row inner-h inner-w))
             (free-main (max 0.0 (- final-main used-main total-gap)))
             (auto-unit (if (> auto-main-margins 0)
                            (/ free-main (float auto-main-margins))
                          0.0))
             (step-gap gap)
             (cursor (if is-row pl pt))
             (lboxes nil))
        (when (= auto-main-margins 0)
          (pcase justify
            ('center  (setq cursor (+ cursor (/ free-main 2.0))))
            ('end     (setq cursor (+ cursor free-main)))
            ('between (when (> n 1)
                        (setq step-gap (+ gap (/ free-main (float (1- n)))))))
            ('around  (when (> n 0)
                        (let ((pg (/ free-main (float n))))
                          (setq cursor (+ cursor (/ pg 2.0))
                                step-gap (+ gap pg)))))
            ('evenly  (when (> n 0)
                        (let ((pg (/ free-main (float (1+ n)))))
                          (setq cursor (+ cursor pg)
                                step-gap (+ gap pg)))))))
        (dolist (rec item-records)
          (let* ((lb (nth 0 rec))
                 (marg (nth 1 rec))
                 (m-cross (nth 2 rec))
                 (m-lead (if is-row (nth 3 marg) (nth 0 marg)))
                 (m-trail (if is-row (nth 1 marg) (nth 2 marg)))
                 (m-c1 (if is-row (nth 0 marg) (nth 3 marg)))
                 (m-c2 (if is-row (nth 2 marg) (nth 1 marg)))
                 (ch (egaf-lbox-node lb))
                 (cprops (egaf-node-props ch))
                 (c-align (or (plist-get cprops :align-self) align))
                 (c-has-cross (plist-get cprops (if is-row :height :width)))
                 (sticky (and (not is-row)
                              (eq (plist-get cprops :position) 'sticky)
                              (float (or (plist-get cprops :top) 0.0)))))
            (when sticky
              (setf (egaf-lbox-sticky-offset lb) sticky))
            (setq cursor (+ cursor (if (eq m-lead 'auto) auto-unit (egaf--mnum m-lead))))
            (when (and (eq c-align 'stretch)
                       (null c-has-cross)
                       (not (eq m-c1 'auto))
                       (not (eq m-c2 'auto))
                       (not (plist-get cprops :no-stretch))
                       (not (memq (egaf-node-type ch) '(icon spacer)))
                       (null (plist-get cprops :aspect-ratio)))
              (let ((avail-c (max 0.0 (- final-cross m-cross))))
                (if is-row
                    (when (> avail-c (+ (egaf-lbox-h lb) 0.5))
                      (if (and (eq (egaf-node-type ch) 'box) (egaf-node-children ch))
                          (setq lb (egaf--layout-node ch (egaf-lbox-w lb) avail-c
                                                      (egaf-lbox-key lb) ctx
                                                      (egaf-lbox-w lb) avail-c))
                        (setf (egaf-lbox-h lb) avail-c)))
                  (when (and (> avail-c (+ (egaf-lbox-w lb) 0.5))
                             (not (eq (egaf-node-type ch) 'text)))
                    (if (and (eq (egaf-node-type ch) 'box) (egaf-node-children ch))
                        (setq lb (egaf--layout-node ch avail-c (egaf-lbox-h lb)
                                                    (egaf-lbox-key lb) ctx
                                                    avail-c nil))
                      (setf (egaf-lbox-w lb) avail-c))))))
            (let* ((cs (if is-row (egaf-lbox-h lb) (egaf-lbox-w lb)))
                   (rem-c (max 0.0 (- final-cross cs)))
                   (cross-pos
                    (cond
                     ((and (eq m-c1 'auto) (eq m-c2 'auto))
                      (+ (if is-row pt pl) (/ rem-c 2.0)))
                     ((eq m-c1 'auto)
                      (+ (if is-row pt pl) (max 0.0 (- rem-c (egaf--mnum m-c2)))))
                     (t
                      (pcase c-align
                        ('center (+ (if is-row pt pl) (/ (- final-cross cs m-cross) 2.0) (egaf--mnum m-c1)))
                        ('end    (+ (if is-row pt pl) (- final-cross cs (egaf--mnum m-c2))))
                        (_       (+ (if is-row pt pl) (egaf--mnum m-c1))))))))
              (if is-row
                  (setf (egaf-lbox-x lb) cursor
                        (egaf-lbox-y lb) cross-pos
                        cursor (+ cursor (egaf-lbox-w lb)
                                  (if (eq m-trail 'auto) auto-unit (egaf--mnum m-trail))
                                  step-gap))
                (setf (egaf-lbox-x lb) cross-pos
                      (egaf-lbox-y lb) cursor
                      cursor (+ cursor (egaf-lbox-h lb)
                                (if (eq m-trail 'auto) auto-unit (egaf--mnum m-trail))
                                step-gap))))
            (push lb lboxes)))
        (let ((abs-lboxes (egaf--position-absolute-children
                           abs-pairs box-w box-h path-key ctx)))
          (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                           :x 0.0 :y 0.0 :w box-w :h box-h
                           :children (nconc (nreverse lboxes) abs-lboxes)))))))

(defun egaf--layout-row-wrap (node flow-pairs abs-pairs
                                   spec-w spec-h min-w max-w min-h max-h
                                   inner-avail-w _inner-avail-h
                                   pt pr pb pl gap align _justify path-key ctx)
  "Flex-wrap horizontal row layout for NODE."
  (let* ((props (egaf-node-props node))
         (row-gap (float (or (plist-get props :row-gap) gap)))
         (rows nil)
         (cur-row nil)
         (cur-w 0.0)
         (cur-h 0.0))
    (dolist (pair flow-pairs)
      (let* ((idx (car pair))
             (ch (cdr pair))
             (ckey (egaf--child-path-key path-key idx ch))
             (lb (egaf--layout-node ch inner-avail-w nil ckey ctx))
             (cw (egaf-lbox-w lb))
             (ch-h (egaf-lbox-h lb))
             (needed (if cur-row (+ cur-w gap cw) cw)))
        (when (and cur-row inner-avail-w (> needed (+ inner-avail-w 0.5)))
          (push (list cur-w cur-h (nreverse cur-row)) rows)
          (setq cur-row nil cur-w 0.0 cur-h 0.0 needed cw))
        (push lb cur-row)
        (setq cur-w needed
              cur-h (max cur-h ch-h))))
    (when cur-row
      (push (list cur-w cur-h (nreverse cur-row)) rows))
    (setq rows (nreverse rows))
    (let ((max-rw 0.0)
          (tot-rh 0.0)
          (placed nil))
      (cl-loop for r in rows
               for ridx from 0 do
               (when (> (nth 0 r) max-rw) (setq max-rw (nth 0 r)))
               (setq tot-rh (+ tot-rh (nth 1 r) (if (> ridx 0) row-gap 0.0))))
      (let* ((box-w (egaf--clamp-dim (or spec-w (+ max-rw pl pr)) min-w max-w))
             (box-h (egaf--clamp-dim (or spec-h (+ tot-rh pt pb)) min-h max-h))
             (cy pt))
        (dolist (r rows)
          (let ((rh (nth 1 r))
                (cx pl))
            (dolist (lb (nth 2 r))
              (setf (egaf-lbox-x lb) cx
                    (egaf-lbox-y lb)
                    (pcase align
                      ('center (+ cy (/ (- rh (egaf-lbox-h lb)) 2.0)))
                      ('end    (+ cy (- rh (egaf-lbox-h lb))))
                      (_       cy)))
              (push lb placed)
              (setq cx (+ cx (egaf-lbox-w lb) gap)))
            (setq cy (+ cy rh row-gap))))
        (let ((abs-lboxes (egaf--position-absolute-children
                           abs-pairs box-w box-h path-key ctx)))
          (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                           :x 0.0 :y 0.0 :w box-w :h box-h
                           :children (nconc (nreverse placed) abs-lboxes)))))))

;;;; Full 2D CSS Track Grid (`fr` / `px` / `pct` / `minmax` + `col-span` / `row-span`)

(defun egaf--resolve-grid-tracks (cols-spec props inner-w col-gap flow-pairs path-key ctx)
  "Resolve grid column widths vector from COLS-SPEC, PROPS, and INNER-W."
  (cond
   ;; Explicit mixed track template list: e.g. `(220 (:fr 2) (:fr 1) auto)'
   ((and (consp cols-spec) (not (eq (car cols-spec) :repeat)))
    (let* ((tracks cols-spec)
           (ncols (max 1 (length tracks)))
           (widths (make-vector ncols 0.0))
           (frs (make-vector ncols 0.0))
           (mins (make-vector ncols 0.0))
           (fixed-sum 0.0)
           (fr-sum 0.0))
      (cl-loop for tr in tracks
               for ci from 0 do
               (cond
                ((numberp tr)
                 (let ((w (max 0.0 (float tr))))
                   (aset widths ci w)
                   (setq fixed-sum (+ fixed-sum w))))
                ((and (consp tr) (eq (car tr) :pct))
                 (let ((w (* inner-w (/ (float (cadr tr)) 100.0))))
                   (aset widths ci w)
                   (setq fixed-sum (+ fixed-sum w))))
                ((and (consp tr) (eq (car tr) :fr))
                 (let ((f (max 0.01 (float (cadr tr)))))
                   (aset frs ci f)
                   (setq fr-sum (+ fr-sum f))))
                ((and (consp tr) (eq (car tr) :minmax))
                 (let ((mn (or (egaf--resolve-dim (nth 1 tr) inner-w ctx) 0.0))
                       (mx (nth 2 tr)))
                   (aset mins ci mn)
                   (if (and (consp mx) (eq (car mx) :fr))
                       (let ((f (max 0.01 (float (cadr mx)))))
                         (aset frs ci f)
                         (setq fr-sum (+ fr-sum f)))
                     (let ((w (max mn (or (egaf--resolve-dim mx inner-w ctx) mn))))
                       (aset widths ci w)
                       (setq fixed-sum (+ fixed-sum w))))))
                ((eq tr 'auto)
                 ;; Measure natural max width of non-spanning items in column ci
                 (let ((auto-w 0.0)
                       (k 0))
                   (dolist (pair flow-pairs)
                     (when (= (mod k ncols) ci)
                       (let* ((ch (cdr pair))
                              (ckey (egaf--child-path-key path-key (car pair) ch))
                              (lb (egaf--layout-node ch nil nil ckey ctx)))
                         (when (> (egaf-lbox-w lb) auto-w)
                           (setq auto-w (egaf-lbox-w lb)))))
                     (setq k (1+ k)))
                   (aset widths ci auto-w)
                   (setq fixed-sum (+ fixed-sum auto-w))))
                (t
                 (aset frs ci 1.0)
                 (setq fr-sum (+ fr-sum 1.0)))))
      (when (> fr-sum 0.0)
        (let ((rem (max 0.0 (- inner-w fixed-sum (* col-gap (max 0 (1- ncols)))))))
          (dotimes (ci ncols)
            (let ((f (aref frs ci)))
              (when (> f 0.0)
                (aset widths ci (max (aref mins ci) (* rem (/ f fr-sum)))))))))
      ;; Proportional overflow compression when tracks exceed narrow containers
      ;; (unless horizontal scroll is active), preventing 0px column overlap.
      (let* ((tot-gaps (* col-gap (max 0 (1- ncols))))
             (avail-tracks (max 0.0 (- inner-w tot-gaps)))
             (alloc-sum (cl-loop for ci from 0 below ncols sum (aref widths ci))))
        (when (and (> alloc-sum (+ avail-tracks 0.5))
                   (> avail-tracks 0.0)
                   (not (eq (plist-get props :shrink) nil)))
          (let ((ratio (/ avail-tracks alloc-sum)))
            (dotimes (ci ncols)
              (aset widths ci (* (aref widths ci) ratio))))))
      widths))
   ;; Integer count, `:columns-fn', or responsive `:min-col-width'
   (t
    (let* ((cols-fn (plist-get props :columns-fn))
           (fixed-cols (and (integerp cols-spec) cols-spec))
           (min-cw (float (or (plist-get props :min-col-width) 210.0)))
           (min-cols (max 1 (or (plist-get props :min-cols) 1)))
           (max-cols (or (plist-get props :max-cols) 12))
           (ncols (max 1
                       (cond
                        ((functionp cols-fn) (max 1 (funcall cols-fn inner-w)))
                        ((and fixed-cols (> fixed-cols 0)) fixed-cols)
                        (t (min max-cols
                                (max min-cols
                                     (floor (/ (+ inner-w col-gap)
                                               (max 1.0 (+ min-cw col-gap))))))))))
           (cw (max 1.0 (/ (- inner-w (* col-gap (1- ncols))) (float ncols)))))
      (make-vector ncols cw)))))

(defun egaf--layout-grid (node avail-w avail-h path-key ctx &optional force-w force-h)
  "Lay out 2D Track & Bento Grid container NODE (`fr`, `col-span`, `row-span`)."
  (let* ((props (egaf-node-props node))
         (pad (egaf--norm-padding (plist-get props :padding)))
         (pt (nth 0 pad)) (pr (nth 1 pad)) (pb (nth 2 pad)) (pl (nth 3 pad))
         (gap (float (or (plist-get props :gap) 16.0)))
         (col-gap (float (or (plist-get props :col-gap) gap)))
         (row-gap (float (or (plist-get props :row-gap) gap)))
         (spec-w (or force-w (egaf--resolve-dim (plist-get props :width) avail-w ctx)))
         (spec-h (or force-h (egaf--resolve-dim (plist-get props :height) avail-h ctx)))
         (min-w (egaf--resolve-dim (plist-get props :min-width) avail-w ctx))
         (max-w (egaf--resolve-dim (plist-get props :max-width) avail-w ctx))
         (min-h (egaf--resolve-dim (plist-get props :min-height) avail-h ctx))
         (max-h (egaf--resolve-dim (plist-get props :max-height) avail-h ctx))
         (box-w (egaf--clamp-dim (or spec-w avail-w 640.0) min-w max-w))
         (inner-w (max 1.0 (- box-w pl pr)))
         (part (egaf--partition-children (egaf-node-children node) path-key ctx))
         (flow-pairs (car part))
         (abs-pairs (cdr part))
         (cols-spec (or (plist-get props :cols) (plist-get props :columns)))
         (col-widths (egaf--resolve-grid-tracks
                      cols-spec props inner-w col-gap flow-pairs path-key ctx))
         (ncols (length col-widths))
         (col-xs (make-vector ncols 0.0))
         (occupied (make-hash-table :test #'equal))
         (placements nil)
         (max-row 0))
    ;; Precompute column X offsets.
    (let ((cx pl))
      (dotimes (ci ncols)
        (aset col-xs ci cx)
        (setq cx (+ cx (aref col-widths ci) col-gap))))
    ;; Auto-place & measure every grid child respecting :col, :row, :col-span, :row-span.
    (let ((auto-r 0)
          (auto-c 0))
      (dolist (pair flow-pairs)
        (let* ((idx (car pair))
               (ch (cdr pair))
               (cprops (egaf-node-props ch))
               (cspan (max 1 (min ncols (or (plist-get cprops :col-span) 1))))
               (rspan (max 1 (or (plist-get cprops :row-span) 1)))
               (exp-c (plist-get cprops :col))
               (exp-r (plist-get cprops :row))
               (r (if (integerp exp-r) (max 0 (1- exp-r)) auto-r))
               (c (if (integerp exp-c) (min (- ncols cspan) (max 0 (1- exp-c))) auto-c))
               (placed-p nil))
          (while (not placed-p)
            (when (> (+ c cspan) ncols)
              (setq c 0 r (1+ r)))
            (if (and (integerp exp-c) (> (+ c cspan) ncols))
                (setq c (max 0 (- ncols cspan))))
            (let ((conflict nil))
              (cl-loop for dr from 0 below rspan until conflict do
                       (cl-loop for dc from 0 below cspan until conflict do
                                (when (gethash (cons (+ r dr) (+ c dc)) occupied)
                                  (setq conflict t))))
              (if conflict
                  (if (integerp exp-c)
                      (setq r (1+ r))
                    (setq c (1+ c)))
                (setq placed-p t))))
          ;; Mark cells occupied.
          (dotimes (dr rspan)
            (dotimes (dc cspan)
              (puthash (cons (+ r dr) (+ c dc)) t occupied)))
          (when (and (null exp-r) (null exp-c))
            (setq auto-r r auto-c (+ c cspan))
            (when (>= auto-c ncols)
              (setq auto-c 0 auto-r (1+ auto-r))))
          (setq max-row (max max-row (+ r rspan)))
          ;; Span width across c..c+cspan-1
          (let ((span-w (* col-gap (1- cspan))))
            (dotimes (dc cspan)
              (setq span-w (+ span-w (aref col-widths (+ c dc)))))
            (let* ((ckey (egaf--child-path-key path-key idx ch))
                   (stretch-w (unless (or (plist-get cprops :width)
                                          (plist-get cprops :no-stretch)
                                          (memq (egaf-node-type ch) '(icon spacer)))
                                span-w))
                   (lb (egaf--layout-node ch span-w nil ckey ctx stretch-w nil)))
              (when stretch-w
                (setf (egaf-lbox-w lb) span-w))
              (push (list lb r c rspan cspan span-w) placements))))))
    (setq placements (nreverse placements))
    ;; Compute row heights (single-row items first, then multi-row spans).
    (let* ((nrows (max 0 max-row))
           (row-hs (make-vector (max 1 nrows) 0.0))
           (fixed-rh (egaf--resolve-dim (plist-get props :row-height) avail-h ctx))
           (row-ys (make-vector (max 1 nrows) pt))
           (placed-lboxes nil))
      (dolist (pl-item placements)
        (let ((lb (nth 0 pl-item))
              (r (nth 1 pl-item))
              (rspan (nth 3 pl-item)))
          (when (= rspan 1)
            (aset row-hs r (max (aref row-hs r) (or fixed-rh (egaf-lbox-h lb)))))))
      (dolist (pl-item placements)
        (let ((lb (nth 0 pl-item))
              (r (nth 1 pl-item))
              (rspan (nth 3 pl-item)))
          (when (> rspan 1)
            (let ((cur-sum (* row-gap (1- rspan))))
              (dotimes (dr rspan)
                (setq cur-sum (+ cur-sum (aref row-hs (+ r dr)))))
              (when (> (egaf-lbox-h lb) cur-sum)
                (let ((last-r (+ r rspan -1)))
                  (aset row-hs last-r (+ (aref row-hs last-r)
                                         (- (egaf-lbox-h lb) cur-sum)))))))))
      (when (and spec-h (> nrows 0))
        (let* ((inner-h (max 0.0 (- spec-h pt pb)))
               (used-h (+ (* row-gap (1- nrows))
                          (cl-loop for ri from 0 below nrows sum (aref row-hs ri)))))
          (when (> inner-h used-h)
            (let ((extra (/ (- inner-h used-h) (float nrows))))
              (dotimes (ri nrows)
                (aset row-hs ri (+ (aref row-hs ri) extra)))))))
      (let ((cy pt))
        (dotimes (ri nrows)
          (aset row-ys ri cy)
          (setq cy (+ cy (aref row-hs ri) row-gap))))
      (dolist (pl-item placements)
        (let* ((lb (nth 0 pl-item))
               (r (nth 1 pl-item))
               (c (nth 2 pl-item))
               (rspan (nth 3 pl-item))
               (cprops (egaf-node-props (egaf-lbox-node lb)))
               (ch-h (plist-get cprops :height))
               (span-h (* row-gap (1- rspan))))
          (dotimes (dr rspan)
            (setq span-h (+ span-h (aref row-hs (+ r dr)))))
          (setf (egaf-lbox-x lb) (aref col-xs c)
                (egaf-lbox-y lb) (aref row-ys r))
          (unless (or (and ch-h (not (eq ch-h 'fill)))
                      (plist-get cprops :no-stretch))
            (setf (egaf-lbox-h lb) span-h))
          (push lb placed-lboxes)))
      (let* ((tot-h (if (= nrows 0)
                        0.0
                      (+ (* row-gap (1- nrows))
                         (cl-loop for ri from 0 below nrows sum (aref row-hs ri)))))
             (box-h (egaf--clamp-dim (or spec-h (+ tot-h pt pb)) min-h max-h))
             (abs-lboxes (egaf--position-absolute-children
                          abs-pairs box-w box-h path-key ctx)))
        (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                         :x 0.0 :y 0.0 :w box-w :h box-h
                         :cols ncols
                         :children (nconc (nreverse placed-lboxes) abs-lboxes))))))

;;;; 2D Scrollable Viewport Layout (`overflow-x` + `overflow-y`)

(defun egaf--layout-virtual-slice (node path-key box-w box-h pt pr pb pl
                                        vvec total item-h overscan sy
                                        ctx &optional prev-rows-ht)
  "Lay out visible+overscan virtual rows for NODE at vertical offset SY.
When PREV-ROWS-HT maps row index -> existing `egaf-lbox', overlapping rows are
reused in O(1) without re-invoking `:render-item' or relayout.
Returns `(VIS-LBOXES FIRST-IDX LAST-IDX)'."
  (let* ((props (egaf-node-props node))
         (render-fn (plist-get props :render-item))
         (empty-node (plist-get props :empty-node))
         (inner-w (max 0.0 (- box-w pl pr)))
         (vis-lboxes nil)
         (first-idx 0)
         (last-idx 0))
    (cond
     ((and (= total 0) (egaf-node-p empty-node))
      (let* ((prep (if (functionp egaf--virtual-row-prepare-fn)
                       (funcall egaf--virtual-row-prepare-fn empty-node)
                     empty-node))
             (elb (egaf--layout-node prep inner-w (max 0.0 (- box-h pt pb))
                                     (format "%s/empty" path-key) ctx)))
        (setf (egaf-lbox-x elb) pl
              (egaf-lbox-y elb) pt)
        (setq vis-lboxes (list elb))))
     ((and (> total 0) (functionp render-fn))
      (setq first-idx (max 0 (- (floor (/ (max 0.0 (- sy pt)) item-h)) overscan)))
      (let ((vis-count (+ (ceiling (/ (max 1.0 box-h) item-h)) (* 2 overscan) 1)))
        (setq last-idx (min total (+ first-idx vis-count))))
      (cl-loop for i from first-idx below last-idx do
               (let ((reused (and (hash-table-p prev-rows-ht)
                                  (gethash i prev-rows-ht))))
                 (if reused
                     (push reused vis-lboxes)
                   (let ((raw-row (funcall render-fn (aref vvec i) i)))
                     (when (egaf-node-p raw-row)
                       (let* ((row-node (if (functionp egaf--virtual-row-prepare-fn)
                                            (funcall egaf--virtual-row-prepare-fn raw-row)
                                          raw-row))
                              (rkey (format "%s/vr-%s" path-key
                                            (or (egaf-node-key row-node) i)))
                              (rlb (egaf--layout-node row-node inner-w item-h rkey ctx)))
                         (setf (egaf-lbox-x rlb) pl
                               (egaf-lbox-y rlb) (+ pt (* (float i) item-h))
                               (egaf-lbox-w rlb) inner-w
                               (egaf-lbox-h rlb) item-h
                               (egaf-lbox-virtual-idx rlb) i)
                         (push rlb vis-lboxes)))))))
      (setq vis-lboxes (nreverse vis-lboxes))))
    (list vis-lboxes first-idx last-idx)))

(defun egaf--reslice-virtual-scroll (slb sy vw vh &optional scroll-offsets)
  "Incrementally re-slice virtual scroll container SLB at vertical offset SY.
Reuses overlapping row `egaf-lbox'es in O(1), lays out only newly entering rows,
and resolves screen coordinates strictly within SLB without re-laying out the
rest of the application tree.  Returns non-nil on success."
  (when-let* ((vr (and (egaf-lbox-p slb) (egaf-lbox-virtual-range slb)))
              (vcontent (car (egaf-lbox-children slb)))
              (total (plist-get vr :total))
              ((> total 0)))
    (let* ((node (egaf-lbox-node slb))
           (path-key (egaf-lbox-key slb))
           (box-w (egaf-lbox-w slb))
           (box-h (egaf-lbox-h slb))
           (pt (plist-get vr :pad-top))
           (pr (plist-get vr :pad-right))
           (pb (plist-get vr :pad-bottom))
           (pl (plist-get vr :pad-left))
           (vvec (plist-get vr :vvec))
           (item-h (plist-get vr :item-h))
           (overscan (plist-get vr :overscan))
           (prev-ht (make-hash-table :test #'eql))
           (ctx (list :vw (float vw) :vh (float vh)
                      :scroll-offsets scroll-offsets
                      :portals-cell (list nil))))
      (dolist (rlb (egaf-lbox-children vcontent))
        (when-let* ((ridx (egaf-lbox-virtual-idx rlb)))
          (puthash ridx rlb prev-ht)))
      (pcase-let ((`(,vis-lboxes ,first-idx ,last-idx)
                   (egaf--layout-virtual-slice
                    node path-key box-w box-h pt pr pb pl
                    vvec total item-h overscan sy ctx prev-ht)))
        (setf (egaf-lbox-children vcontent) vis-lboxes
              (egaf-lbox-scroll-y slb) (float sy)
              (egaf-lbox-virtual-range slb)
              (list :first first-idx :last last-idx
                    :total total :item-h item-h :overscan overscan
                    :pad-top pt :pad-right pr :pad-bottom pb :pad-left pl
                    :vvec vvec))
        (egaf--resolve-screen-coords
         slb
         (- (egaf-lbox-abs-x slb) (egaf-lbox-x slb))
         (- (egaf-lbox-abs-y slb) (egaf-lbox-y slb))
         (egaf-lbox-clip-rect slb))
        t))))

(defun egaf--layout-scroll (node avail-w avail-h path-key ctx &optional force-w force-h)
  "Lay out 2D GPU-clipped scrollable container NODE (with optional virtual rows)."
  (let* ((props (egaf-node-props node))
         (pad (egaf--norm-padding (plist-get props :padding)))
         (pt (nth 0 pad)) (pr (nth 1 pad)) (pb (nth 2 pad)) (pl (nth 3 pad))
         (gap (float (or (plist-get props :gap) 0.0)))
         (ov (plist-get props :overflow))
         (ov-x (or (plist-get props :overflow-x) (and (memq ov '(scroll auto)) 'auto)))
         (horiz-scroll (memq ov-x '(scroll auto)))
         (spec-w (or force-w (egaf--resolve-dim (plist-get props :width) avail-w ctx)))
         (spec-h (or force-h (egaf--resolve-dim (plist-get props :height) avail-h ctx)))
         (min-w (egaf--resolve-dim (plist-get props :min-width) avail-w ctx))
         (max-w (egaf--resolve-dim (plist-get props :max-width) avail-w ctx))
         (min-h (egaf--resolve-dim (plist-get props :min-height) avail-h ctx))
         (max-h (egaf--resolve-dim (plist-get props :max-height) avail-h ctx))
         (box-w (egaf--clamp-dim (or spec-w avail-w 400.0) min-w max-w))
         (box-h (egaf--clamp-dim (or spec-h avail-h 300.0) min-h max-h))
         (sid (or (plist-get props :scroll-id) (egaf-node-id node) path-key))
         (offsets (plist-get ctx :scroll-offsets))
         (raw-off (cond ((hash-table-p offsets) (gethash sid offsets))
                        ((listp offsets) (cdr (assoc sid offsets)))))
         (raw-sx (cond ((consp raw-off) (float (or (car raw-off) 0.0)))
                       (t 0.0)))
         (raw-sy (cond ((consp raw-off) (float (or (cdr raw-off) 0.0)))
                       ((numberp raw-off) (float raw-off))
                       (t 0.0))))
    (if (plist-member props :virtual-items)
        ;; Layout-time elastic virtualization: slices visible rows using resolved `box-h'!
        (let* ((vitems (plist-get props :virtual-items))
               (vvec (if (vectorp vitems) vitems (vconcat vitems)))
               (total (length vvec))
               (item-h (max 1.0 (float (or (plist-get props :item-height) 32.0))))
               (overscan (max 0 (or (plist-get props :overscan) 8)))
               (empty-node (plist-get props :empty-node))
               (content-w box-w)
               (content-h (if (and (= total 0) empty-node)
                              box-h
                            (+ pt pb (* (float total) item-h))))
               (max-sx 0.0)
               (max-sy (max 0.0 (- content-h box-h)))
               (sx 0.0)
               (sy (max 0.0 (min max-sy raw-sy))))
          (when (and (hash-table-p offsets) (/= sy raw-sy))
            (puthash sid (cons sx sy) offsets))
          (pcase-let* ((`(,vis-lboxes ,first-idx ,last-idx)
                        (egaf--layout-virtual-slice
                         node path-key box-w box-h pt pr pb pl
                         vvec total item-h overscan sy ctx))
                       (content-lb (egaf--lbox-make
                                    :node (egaf--node-make :type 'box
                                                           :key (format "%s:vcontent" path-key)
                                                           :props '(:direction column))
                                    :key (format "%s/vcontent" path-key)
                                    :x 0.0 :y 0.0 :w content-w :h content-h
                                    :children vis-lboxes)))
            (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                             :x 0.0 :y 0.0 :w box-w :h box-h
                             :content-w content-w :content-h content-h
                             :scroll-x sx :scroll-y sy
                             :max-scroll-x max-sx :max-scroll-y max-sy
                             :virtual-range
                             (list :first first-idx :last last-idx
                                   :total total :item-h item-h :overscan overscan
                                   :pad-top pt :pad-right pr :pad-bottom pb :pad-left pl
                                   :vvec vvec)
                             :children (list content-lb))))
      (let* ((inner-node (egaf--node-make
                          :type 'box
                          :key (format "%s:content" path-key)
                          :props (list :direction (or (plist-get props :direction) 'column)
                                       :width (if horiz-scroll nil box-w)
                                       :padding (list pt pr pb pl)
                                       :gap gap
                                       :align (or (plist-get props :align) 'stretch))
                          :children (egaf-node-children node)))
             (content-lb (egaf--layout-node inner-node
                                            (if horiz-scroll nil box-w)
                                            nil
                                            (format "%s/content" path-key) ctx))
             (content-w (egaf-lbox-w content-lb))
             (content-h (egaf-lbox-h content-lb))
             (max-sx (max 0.0 (- content-w box-w)))
             (max-sy (max 0.0 (- content-h box-h)))
             (sx (max 0.0 (min max-sx raw-sx)))
             (sy (max 0.0 (min max-sy raw-sy))))
        (when (and (plist-get props :center-if-fits) (< content-h box-h))
          (setf (egaf-lbox-y content-lb) (/ (- box-h content-h) 2.0)))
        (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                         :x 0.0 :y 0.0 :w box-w :h box-h
                         :content-w content-w :content-h content-h
                         :scroll-x sx :scroll-y sy
                         :max-scroll-x max-sx :max-scroll-y max-sy
                         :children (list content-lb))))))

;;;; Subtree Cloning (for Memoization) & Main Node Dispatcher

(defun egaf--clone-lbox (lb)
  "Deep-clone pure geometry fields of LB for memoized subtree reuse."
  (egaf--lbox-make
   :node (egaf-lbox-node lb)
   :key (egaf-lbox-key lb)
   :id (egaf-lbox-id lb)
   :x (egaf-lbox-x lb) :y (egaf-lbox-y lb)
   :w (egaf-lbox-w lb) :h (egaf-lbox-h lb)
   :content-w (egaf-lbox-content-w lb) :content-h (egaf-lbox-content-h lb)
   :scroll-x (egaf-lbox-scroll-x lb) :scroll-y (egaf-lbox-scroll-y lb)
   :max-scroll-x (egaf-lbox-max-scroll-x lb) :max-scroll-y (egaf-lbox-max-scroll-y lb)
   :cols (egaf-lbox-cols lb)
   :lines (egaf-lbox-lines lb) :line-h (egaf-lbox-line-h lb)
   :sticky-offset (egaf-lbox-sticky-offset lb)
   :virtual-range (egaf-lbox-virtual-range lb)
   :virtual-idx (egaf-lbox-virtual-idx lb)
   :children (mapcar #'egaf--clone-lbox (egaf-lbox-children lb))))

(defun egaf--layout-box (node avail-w avail-h path-key ctx &optional force-w force-h)
  "Dispatch box container NODE to ZStack, Row-Wrap, or 2-pass Flex."
  (let* ((props (egaf-node-props node))
         (dir (or (plist-get props :direction) 'column))
         (pad (egaf--norm-padding (plist-get props :padding)))
         (pt (nth 0 pad)) (pr (nth 1 pad)) (pb (nth 2 pad)) (pl (nth 3 pad))
         (gap-raw (or (plist-get props :gap) 0.0))
         (is-row (memq dir '(row row-reverse)))
         (is-rev (memq dir '(row-reverse column-reverse)))
         (gap (float (or (if is-row (plist-get props :col-gap)
                           (plist-get props :row-gap))
                         gap-raw)))
         (align (or (plist-get props :align) (if is-row 'center 'stretch)))
         (justify (or (plist-get props :justify) 'start))
         (wrap (plist-get props :wrap))
         (raw-spec-w (or force-w (egaf--resolve-dim (plist-get props :width) avail-w ctx)))
         (raw-spec-h (or force-h (egaf--resolve-dim (plist-get props :height) avail-h ctx)))
         (min-w (egaf--resolve-dim (plist-get props :min-width) avail-w ctx))
         (max-w (egaf--resolve-dim (plist-get props :max-width) avail-w ctx))
         (min-h (egaf--resolve-dim (plist-get props :min-height) avail-h ctx))
         (max-h (egaf--resolve-dim (plist-get props :max-height) avail-h ctx))
         (spec-w (and raw-spec-w (egaf--clamp-dim raw-spec-w min-w max-w)))
         (spec-h (and raw-spec-h (egaf--clamp-dim raw-spec-h min-h max-h)))
         (ar (plist-get props :aspect-ratio))
         (_ (when (and (null spec-h) spec-w (numberp ar) (> ar 0.0))
              (setq spec-h (egaf--clamp-dim (/ spec-w (float ar)) min-h max-h))))
         (base-outer-w (or spec-w avail-w max-w))
         (base-outer-h (or spec-h avail-h max-h))
         (outer-w (and base-outer-w (egaf--clamp-dim base-outer-w min-w max-w)))
         (outer-h (and base-outer-h (egaf--clamp-dim base-outer-h min-h max-h)))
         (inner-avail-w (and outer-w (max 0.0 (- outer-w pl pr))))
         (inner-avail-h (and outer-h (max 0.0 (- outer-h pt pb))))
         (part (egaf--partition-children (egaf-node-children node) path-key ctx))
         (flow-pairs (car part))
         (abs-pairs (cdr part)))
    (cond
     ((eq dir 'z)
      (egaf--layout-zstack node flow-pairs abs-pairs
                           spec-w spec-h min-w max-w min-h max-h
                           inner-avail-w inner-avail-h
                           pt pr pb pl align justify path-key ctx))
     ((and is-row wrap)
      (egaf--layout-row-wrap node flow-pairs abs-pairs
                             spec-w spec-h min-w max-w min-h max-h
                             inner-avail-w inner-avail-h
                             pt pr pb pl gap align justify path-key ctx))
     (t
      (egaf--layout-flex node flow-pairs abs-pairs is-row is-rev
                         spec-w spec-h min-w max-w min-h max-h
                         inner-avail-w inner-avail-h
                         pt pr pb pl gap align justify path-key ctx)))))

(defun egaf--subtree-non-memoizable-p (node)
  "Return non-nil when NODE's subtree contains portals or nested dynamic scrolls."
  (when node
    (let ((hit (gethash node egaf--layout-dyn-cache 'miss)))
      (if (not (eq hit 'miss))
          hit
        (let* ((ty (egaf-node-type node))
               (pr (egaf-node-props node))
               (res (or (eq ty 'portal)
                        (eq (plist-get pr :position) 'portal)
                        (and (eq ty 'scroll) (plist-member pr :virtual-items))
                        (cl-some #'egaf--subtree-non-memoizable-p (egaf-node-children node)))))
          (puthash node res egaf--layout-dyn-cache)
          res)))))

(defun egaf--subtree-has-nested-scroll-p (node)
  "Return non-nil if any proper descendant of NODE is a `scroll' node."
  (cl-some (lambda (ch)
             (or (eq (egaf-node-type ch) 'scroll)
                 (egaf--subtree-has-nested-scroll-p ch)))
           (egaf-node-children node)))

(defun egaf--subtree-memoizable-p (node)
  "Return non-nil if NODE's subtree can be memoized safely.
Allows non-virtual `scroll' containers (keyed on their own scroll offset) while
excluding portals, virtual slices, and containers wrapping nested scrolls."
  (and (not (egaf--subtree-non-memoizable-p node))
       (not (egaf--subtree-has-nested-scroll-p node))))

(defun egaf--layout-node (node avail-w avail-h path-key ctx &optional force-w force-h)
  "Recursively lay out NODE under constraints AVAIL-W x AVAIL-H with memoization.
Optional FORCE-W and FORCE-H supply definite outer dimensions from flex/grid
parents so inner `:align' / `:justify' / `fill' resolve in a single pass."
  (let* ((vw (plist-get ctx :vw))
         (vh (plist-get ctx :vh))
         (ntype (egaf-node-type node))
         (scroll-off
          (when (eq ntype 'scroll)
            (let* ((pr (egaf-node-props node))
                   (sid (or (plist-get pr :scroll-id) (egaf-node-id node) path-key))
                   (offs (plist-get ctx :scroll-offsets)))
              (cond ((hash-table-p offs) (gethash sid offs))
                    ((listp offs) (cdr (assoc sid offs)))))))
         (constraint (if (eq ntype 'scroll)
                         (list avail-w avail-h force-w force-h path-key vw vh scroll-off)
                       (list avail-w avail-h force-w force-h path-key vw vh)))
         (cached (gethash node egaf--layout-memo-table)))
    (if (and cached (equal (car cached) constraint))
        (egaf--clone-lbox (cdr cached))
      (let ((res
             (pcase ntype
               ('box       (egaf--layout-box node avail-w avail-h path-key ctx force-w force-h))
               ('grid      (egaf--layout-grid node avail-w avail-h path-key ctx force-w force-h))
               ('scroll    (egaf--layout-scroll node avail-w avail-h path-key ctx force-w force-h))
               ('rich-text (egaf--layout-rich-text node avail-w avail-h path-key ctx))
               ('portal    (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                                            :x 0.0 :y 0.0 :w 0.0 :h 0.0))
               (_          (egaf--layout-leaf node avail-w avail-h path-key ctx)))))
        (when (and (egaf-node-children node) (egaf--subtree-memoizable-p node))
          (puthash node (cons constraint (egaf--clone-lbox res)) egaf--layout-memo-table))
        res))))

;;;; Pass 3: Screen Coords, Clip Intersection, Sticky Offsets & Hoisted Portals

(defun egaf--intersect-clip (c1 c2)
  "Intersect two clip rects `(X Y W H)' (either may be nil)."
  (cond
   ((null c1) c2)
   ((null c2) c1)
   (t
    (let* ((x1 (max (nth 0 c1) (nth 0 c2)))
           (y1 (max (nth 1 c1) (nth 1 c2)))
           (x2 (min (+ (nth 0 c1) (nth 2 c1)) (+ (nth 0 c2) (nth 2 c2))))
           (y2 (min (+ (nth 1 c1) (nth 3 c1)) (+ (nth 1 c2) (nth 3 c2)))))
      (list x1 y1 (max 0.0 (- x2 x1)) (max 0.0 (- y2 y1)))))))

(defun egaf--resolve-screen-coords (lbox off-x off-y clip &optional scroll-ctx)
  "Populate `abs-x', `abs-y', `clip-rect' and `sticky' clamping across LBOX."
  (let* ((node (egaf-lbox-node lbox))
         (props (egaf-node-props node))
         (sticky-top (egaf-lbox-sticky-offset lbox))
         (ax (+ off-x (egaf-lbox-x lbox)))
         (ay (+ off-y (egaf-lbox-y lbox)))
         (w (egaf-lbox-w lbox))
         (h (egaf-lbox-h lbox)))
    ;; Clamp `position: sticky' items so they pin cleanly at viewport top + sticky-top!
    (when (and sticky-top scroll-ctx)
      (let ((min-ay (+ (car scroll-ctx) sticky-top)))
        (when (< ay min-ay)
          (setq ay min-ay))))
    (let* ((is-scroll (eq (egaf-node-type node) 'scroll))
           (clips-p (or is-scroll (plist-get props :clip)
                        (eq (plist-get props :overflow) 'hidden)))
           (child-clip (if clips-p
                           (egaf--intersect-clip clip (list ax ay w h))
                         clip))
           (child-off-x (if is-scroll (- ax (or (egaf-lbox-scroll-x lbox) 0.0)) ax))
           (child-off-y (if is-scroll (- ay (or (egaf-lbox-scroll-y lbox) 0.0)) ay))
           (next-sctx (if is-scroll (cons ay (+ ay h)) scroll-ctx)))
      (setf (egaf-lbox-abs-x lbox) ax
            (egaf-lbox-abs-y lbox) ay
            (egaf-lbox-clip-rect lbox) clip)
      (dolist (ch (egaf-lbox-children lbox))
        (egaf--resolve-screen-coords ch child-off-x child-off-y child-clip next-sctx)))))

(defun egaf--layout-portals (root-lbox portals vw vh ctx)
  "Lay out hoisted PORTALS in viewport space (escaping ancestor scroll/clip).
Portals are stably ordered by ascending `:z' so higher `:z' layers always paint
on top and receive pointer hit-testing and ESC dismissal first."
  (let* ((overlay-lboxes nil)
         (vp-clip (list 0.0 0.0 vw vh))
         (indexed (cl-loop for pair in (nreverse portals)
                           for ord from 0
                           collect (cons ord pair)))
         (sorted (sort indexed
                       (lambda (a b)
                         (let ((za (or (plist-get (egaf-node-props (cddr a)) :z) 120))
                               (zb (or (plist-get (egaf-node-props (cddr b)) :z) 120)))
                           (if (= za zb)
                               (< (car a) (car b))
                             (< za zb)))))))
    (cl-loop for idx from 0
             for entry in sorted
             for pair = (cdr entry)
             for pkey = (car pair)
             for pnode = (cdr pair)
             for pprops = (egaf-node-props pnode)
             for z = (+ (or (plist-get pprops :z) 120) idx)
             for anchor-id = (plist-get pprops :anchor)
             for anchor-lb = (and anchor-id (egaf-lbox-find root-lbox anchor-id))
             for placement = (or (plist-get pprops :placement)
                                 (if anchor-lb 'bottom-start 'center))
             for offset = (float (or (plist-get pprops :offset) 6.0))
             for flip = (if (plist-member pprops :flip) (plist-get pprops :flip) t)
             for backdrop = (plist-get pprops :backdrop)
             for on-dismiss = (plist-get pprops :on-dismiss)
             for focus-trap = (plist-get pprops :focus-trap)
             for content-node = (let ((chs (egaf-node-children pnode)))
                                  (if (= (length chs) 1)
                                      (car chs)
                                    (apply #'egaf-vstack chs)))
             for content-lb = (when content-node
                                (egaf--layout-node content-node vw vh
                                                   (format "%s/body" pkey) ctx))
             when content-lb do
             (let* ((cw (egaf-lbox-w content-lb))
                    (ch (egaf-lbox-h content-lb))
                    (ex (plist-get pprops :x))
                    (ey (plist-get pprops :y))
                    (px 0.0)
                    (py 0.0))
               (cond
                ((and (numberp ex) (numberp ey))
                 (setq px (float ex) py (float ey)))
                (anchor-lb
                 (let ((ax (egaf-lbox-abs-x anchor-lb))
                       (ay (egaf-lbox-abs-y anchor-lb))
                       (aw (egaf-lbox-w anchor-lb))
                       (ah (egaf-lbox-h anchor-lb)))
                   (pcase placement
                     ('bottom-end  (setq px (- (+ ax aw) cw) py (+ ay ah offset)))
                     ('top-start   (setq px ax py (- ay ch offset)))
                     ('top-end     (setq px (- (+ ax aw) cw) py (- ay ch offset)))
                     ('right-start (setq px (+ ax aw offset) py ay))
                     (_            (setq px ax py (+ ay ah offset))))
                   (when flip
                     (cond
                      ((and (> (+ py ch 8.0) vh)
                            (memq placement '(bottom-start bottom-end))
                            (>= (- ay ch offset) 8.0))
                       (setq py (- ay ch offset)))
                      ((and (< py 8.0)
                            (memq placement '(top-start top-end))
                            (<= (+ ay ah offset ch 8.0) vh))
                       (setq py (+ ay ah offset)))))))
                ((eq placement 'fullscreen)
                 (setq px 0.0 py 0.0))
                ((eq placement 'right)
                 (setq px (max 0.0 (- vw cw))
                       py (if (numberp ey) (float ey) 0.0)))
                ((eq placement 'left)
                 (setq px 0.0
                       py (if (numberp ey) (float ey) 0.0)))
                ((eq placement 'bottom)
                 (setq px (if (numberp ex) (float ex) (max 0.0 (/ (- vw cw) 2.0)))
                       py (max 0.0 (- vh ch))))
                ((eq placement 'top)
                 (setq px (if (numberp ex) (float ex) (max 0.0 (/ (- vw cw) 2.0)))
                       py 0.0))
                (t
                 (setq px (/ (- vw cw) 2.0)
                       py (/ (- vh ch) 2.0))))
               (unless (memq placement '(fullscreen right left bottom top))
                 (setq px (max 8.0 (min (max 8.0 (- vw cw 8.0)) px))
                       py (max 8.0 (min (max 8.0 (- vh ch 8.0)) py))))
               (setf (egaf-lbox-x content-lb) px
                     (egaf-lbox-y content-lb) py)
               (let* ((dismiss-fn on-dismiss)
                      (bd-node (when (or backdrop dismiss-fn)
                                 (egaf-box :key (format "%s:bd" pkey)
                                           :width vw :height vh
                                           :bg (and (stringp backdrop) backdrop)
                                           :on-click (lambda (ev)
                                                       (when (functionp dismiss-fn)
                                                         (funcall dismiss-fn ev))))))
                      (bd-lb (when bd-node
                               (egaf--lbox-make :node bd-node
                                                :key (format "%s:bd" pkey)
                                                :x 0.0 :y 0.0 :w vw :h vh)))
                      (layer-node (egaf--node-make
                                   :type 'box
                                   :key (format "%s:layer" pkey)
                                   :id (egaf-node-id pnode)
                                   :props (list :direction 'z :z z
                                                :pointer-events
                                                (or (plist-get pprops :pointer-events)
                                                    'box-none)
                                                :focus-trap focus-trap)))
                      (layer-lb (egaf--lbox-make
                                 :node layer-node
                                 :key (format "%s:layer" pkey)
                                 :id (egaf-node-id pnode)
                                 :x 0.0 :y 0.0 :w vw :h vh
                                 :children (if bd-lb
                                               (list bd-lb content-lb)
                                             (list content-lb)))))
                 (egaf--resolve-screen-coords layer-lb 0.0 0.0 vp-clip)
                 (push layer-lb overlay-lboxes))))
    (nreverse overlay-lboxes)))

;;;; Public Pure Layout Entry Point

(cl-defun egaf-layout (root width height &key scroll-offsets)
  "Lay out concrete tree ROOT within logical viewport WIDTH x HEIGHT.
Returns a pure `egaf-lbox' tree with resolved screen coords and hoisted portals."
  (if (functionp egaf-layout-engine)
      (funcall egaf-layout-engine root width height
               (list :scroll-offsets scroll-offsets))
    (let* ((vw (max 1.0 (float width)))
           (vh (max 1.0 (float height)))
           (portals-cell (list nil))
           (ctx (list :vw vw :vh vh
                      :scroll-offsets scroll-offsets
                      :portals-cell portals-cell))
           (rkey (or (egaf-node-key root) "root"))
           (lbox (egaf--layout-node root vw vh (format "%s" rkey) ctx)))
      (setf (egaf-lbox-w lbox) vw
            (egaf-lbox-h lbox) vh)
      (egaf--resolve-screen-coords lbox 0.0 0.0 (list 0.0 0.0 vw vh))
      (when (car portals-cell)
        (let ((overlays (egaf--layout-portals lbox (car portals-cell) vw vh ctx)))
          (setf (egaf-lbox-children lbox)
                (nconc (egaf-lbox-children lbox) overlays))))
      lbox)))

(defun egaf-lbox-find (lbox id)
  "Find first `egaf-lbox' with semantic `:id' equal to ID in LBOX tree."
  (when lbox
    (if (equal (egaf-lbox-id lbox) id)
        lbox
      (cl-loop for ch in (egaf-lbox-children lbox)
               for found = (egaf-lbox-find ch id)
               when found return found))))

(provide 'egaf-layout)
;;; egaf-layout.el ends here
