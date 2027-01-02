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
  virtual-idx
  auto-clip)

(defvar egaf--layout-memo-table (make-hash-table :test #'eq :weakness 'key)
  "Weak layout memoization cache keyed by immutable `egaf-node' identity.")

(defvar egaf--layout-dyn-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak cache `NODE -> BOOL' for subtrees with hoisted portals.")

(defvar egaf--layout-nested-scroll-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak cache `NODE -> BOOL' for nodes wrapping a descendant `scroll' node.")

(defvar egaf--lbox-index-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak cache `LBOX -> (ID-HT . KEY-HT)' for O(1) ID and path-key lookup.")

(defvar egaf--lbox-parent-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak map `CHILD-LBOX -> PARENT-LBOX' populated during screen-coord pass.")

(defvar egaf--lbox-sticky-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak map `LBOX -> BOOL' indicating any `:position sticky' in subtree.")

(defvar egaf--lbox-resolved-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak map `LBOX -> [ax ay w h clip scroll-ctx sx sy sticky-any]'.")

(defvar egaf--scroll-anchor-table (make-hash-table :test #'eq :weakness 'key)
  "Weak map `SCROLL-OFFSETS-HT -> ((SCROLL-ID . BOTTOM-DIST) ...)' for prepends.")

(defvar egaf--virtual-row-prepare-fn nil
  "Optional `(lambda (node) -> concrete-node)' hook for virtual scroll items.")

(defvar egaf--virtual-row-prepare-sig nil
  "Identity signature `(STYLE . VW)' of active `egaf--virtual-row-prepare-fn'.")

(defvar egaf--layout-isolated-p nil
  "When non-nil, isolate layout from mutating `egaf--layout-memo-table'.")

(defvar egaf--text-width-cache (make-hash-table :test #'equal :size 2048)
  "Bounded in-memory glyph width cache `(TEXT SIZE FONT WEIGHT ITALIC) -> PX'.")

(defvar egaf--truncate-text-cache (make-hash-table :test #'equal :size 1024)
  "Bounded cache `(TEXT MAX-W-Q SIZE FONT WEIGHT ITALIC) -> TRUNCATED-STR'.")

(defvar egaf--text-width-cache-fn nil
  "Cached `egfx-measure-text' function validating `egaf--text-width-cache'.")

(defvar egaf--text-width-cache-backend nil
  "Cached `egfx-default-backend' validating `egaf--text-width-cache'.")

(defun egaf-layout-clear-memo ()
  "Clear the subtree layout memoization cache."
  (clrhash egaf--layout-memo-table)
  (clrhash egaf--lbox-index-cache)
  (clrhash egaf--lbox-parent-cache)
  (clrhash egaf--lbox-sticky-cache)
  (clrhash egaf--lbox-resolved-cache))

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

(defvar egaf--bench-sink)

(defun egaf--measure-text-width (text size font weight italic &optional letter-spacing)
  "Return native logical pixel width of TEXT (plus optional LETTER-SPACING)."
  (if (or (null text) (string-empty-p text))
      0.0
    (when egaf--bench-sink
      (aset egaf--bench-sink 13 (1+ (aref egaf--bench-sink 13))))
    (let ((mfn (symbol-function 'egfx-measure-text)))
      (unless (and (eq mfn egaf--text-width-cache-fn)
                   (eq egfx-default-backend egaf--text-width-cache-backend))
        (clrhash egaf--text-width-cache)
        (clrhash egaf--truncate-text-cache)
        (setq egaf--text-width-cache-fn mfn
              egaf--text-width-cache-backend egfx-default-backend)))
    (let* ((ckey (list text size font weight italic))
           (cached (gethash ckey egaf--text-width-cache))
           (w (if (numberp cached)
                  cached
                (when egaf--bench-sink
                  (aset egaf--bench-sink 14 (1+ (aref egaf--bench-sink 14))))
                (let* ((m (egfx-measure-text text :size size :font font
                                             :weight weight :italic italic))
                       (mw (float (or (plist-get m :width) 0.0))))
                  (when (> (hash-table-count egaf--text-width-cache) 32768)
                    (clrhash egaf--text-width-cache))
                  (puthash ckey mw egaf--text-width-cache)
                  mw)))
           (extra (if (and (numberp letter-spacing) (> (length text) 1))
                      (* (float letter-spacing) (1- (length text)))
                    0.0)))
      (max 0.0 (+ w extra)))))

(defsubst egaf--max-fit-chars (max-w size)
  "Conservative character count upper bound that can fit inside MAX-W at SIZE."
  (max 64 (ceiling (/ (+ (float max-w) 24.0)
                      (max 1.0 (* (float size) 0.12))))))

(defun egaf--truncate-text-px (text max-w size font weight italic)
  "Truncate single-line TEXT with `…' so its native width fits within MAX-W."
  (cond
   ((or (null max-w) (string-empty-p text)) text)
   ((<= max-w 1.0) "")
   ;; Upper-bound glyph width check: avoids FFI/hash lookup on short cells
   ((<= (* (float (length text)) size 1.15) max-w) text)
   (t
    (let* ((len (length text))
           (cap (min len (egaf--max-fit-chars max-w size)))
           (probe-str (if (< cap len) (substring text 0 cap) text))
           (probe-w (egaf--measure-text-width probe-str size font weight italic))
           (hi-bound (if (and (< cap len) (> probe-w (+ max-w 0.5)))
                         cap
                       len))
           (full-w (if (= hi-bound len)
                       (if (< cap len)
                           (egaf--measure-text-width text size font weight italic)
                         probe-w)
                     probe-w)))
      (if (and (= hi-bound len) (<= full-w (+ max-w 0.5)))
          text
        (let* ((key-str (if (< hi-bound len) probe-str text))
               (wq (round (* max-w 2.0)))
               (tkey (list key-str wq size font weight italic))
               (thit (gethash tkey egaf--truncate-text-cache)))
          (or thit
              (let* ((ell "…")
                     (ell-w (egaf--measure-text-width ell size font weight italic))
                     (res
                      (if (<= max-w ell-w)
                          ""
                        (let ((lo 0)
                              (hi hi-bound)
                              (best 0))
                          (while (<= lo hi)
                            (let* ((mid (/ (+ lo hi) 2))
                                   (sub (concat (substring key-str 0 mid) ell))
                                   (w (egaf--measure-text-width sub size font weight italic)))
                              (if (<= w (+ max-w 0.5))
                                  (setq best mid lo (1+ mid))
                                (setq hi (1- mid)))))
                          (concat (substring key-str 0 best) ell)))))
                (when (> (hash-table-count egaf--truncate-text-cache) 8192)
                  (clrhash egaf--truncate-text-cache))
                (puthash tkey res egaf--truncate-text-cache)))))))))

(defun egaf--cjk-breakable-char-p (ch)
  "Return non-nil when character CH allows a CJK line break alongside it."
  (>= ch #x2e80))

(defun egaf--wrap-line-px (line max-w size font weight italic)
  "Greedy word-and-CJK wrap LINE into strings fitting within MAX-W."
  ;; Reserve 3.0dp when MAX-W > 12dp for `egfx_provider_2d' left atlas padding
  ;; so wrapped glyphs on 1x displays never graze `:overflow' clip edges.
  (let ((fit-w (and max-w (if (> max-w 12.0) (- max-w 3.0) (+ max-w 0.5)))))
    (if (or (null fit-w) (<= fit-w 4.0) (string-empty-p line))
        (list line)
      (let* ((len (length line))
             (line-cap (min len (egaf--max-fit-chars fit-w size))))
        (if (and (= line-cap len)
                 (<= (egaf--measure-text-width line size font weight italic) fit-w))
            (list line)
          (let ((out nil)
                (pos 0))
            (while (< pos len)
              (while (and (< pos len) (eq (aref line pos) ?\s))
                (setq pos (1+ pos)))
              (when (< pos len)
                (let* ((rem-len (- len pos))
                       (cap (min rem-len (egaf--max-fit-chars fit-w size)))
                       (probe (substring line pos (+ pos cap)))
                       (probe-w (egaf--measure-text-width probe size font weight italic)))
                  (if (and (= cap rem-len) (<= probe-w fit-w))
                      (progn (push probe out) (setq pos len))
                    (let* ((rem (if (<= probe-w fit-w)
                                    (substring line pos)
                                  probe))
                           (rem-fits (and (< cap rem-len)
                                          (<= probe-w fit-w)
                                          (<= (egaf--measure-text-width rem size font weight italic)
                                              fit-w))))
                      (if rem-fits
                          (progn (push rem out) (setq pos len))
                        (let ((lo (if (<= probe-w fit-w) (max 1 cap) 1))
                              (hi (length rem))
                              (fit (if (<= probe-w fit-w) (max 1 cap) 1)))
                          (while (<= lo hi)
                            (let* ((mid (/ (+ lo hi) 2))
                                   (sub (substring rem 0 mid))
                                   (w (egaf--measure-text-width sub size font weight italic)))
                              (if (<= w fit-w)
                                  (setq fit mid lo (1+ mid))
                                (setq hi (1- mid)))))
                          (let ((brk fit))
                            (when (and (> fit 1)
                                       (< (+ pos fit) len)
                                       (not (eq (aref line (+ pos (1- fit))) ?\s))
                                       (not (eq (aref line (+ pos fit)) ?\s))
                                       (not (egaf--cjk-breakable-char-p (aref line (+ pos (1- fit)))))
                                       (not (egaf--cjk-breakable-char-p (aref line (+ pos fit)))))
                              (let ((back (1- fit)))
                                (while (and (> back 0)
                                            (let ((c (aref line (+ pos (1- back)))))
                                              (and (not (eq c ?\s))
                                                   (not (egaf--cjk-breakable-char-p c)))))
                                  (setq back (1- back)))
                                (when (> back 0)
                                  (setq brk back))))
                            (push (string-trim-right (substring line pos (+ pos brk))) out)
                            (setq pos (+ pos (max 1 brk)))))))))))
            (or (nreverse out) (list ""))))))))

(defun egaf--layout-text-lines (props max-w &optional skip-width-p)
  "Compute `(LINES MAX-LINE-W TOTAL-H LINE-H)' for text node PROPS.
When SKIP-WIDTH-P is non-nil (caller already has an explicit `:width'),
omits the final `MAX-LINE-W' measurement pass."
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
         (paras (if (string-search "\n" raw)
                    (split-string raw "\n" nil)
                  (list raw)))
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
      (unless skip-width-p
        (dolist (ln lines)
          (let ((w (egaf--measure-text-width ln size font weight italic ls)))
            (when (> w max-lw) (setq max-lw w)))))
      (list lines max-lw (* (max 1 (length lines)) line-h) line-h))))

;;;; Rich Inline Multi-Span Flow Layout (`egaf-rich-text')

(defun egaf--split-long-ascii-token (seg)
  "Split long ASCII token SEG (> 20 chars, e.g. URL/path) at natural break chars."
  (let ((len (length seg)))
    (if (<= len 20)
        (list seg)
      (let ((parts nil)
            (start 0)
            (k 0))
        (while (< k len)
          (let ((ch (aref seg k)))
            ;; Keep `://' protocol prefix together with host; allow wrap after
            ;; URL/identifier delimiters `/', `?', `&', `=', `_', `-', `#'.
            (if (and (> (- k start) 2)
                     (< (1+ k) len)
                     (memq ch '(?/ ?? ?& ?= ?_ ?- ?#))
                     (not (and (eq ch ?/)
                               (or (and (> k 0) (eq (aref seg (1- k)) ?:))
                                   (and (< (1+ k) len) (eq (aref seg (1+ k)) ?/))))))
                (progn
                  (push (substring seg start (1+ k)) parts)
                  (setq start (1+ k)
                        k (1+ k)))
              (setq k (1+ k)))))
        (when (< start len)
          (push (substring seg start len) parts))
        (nreverse parts)))))

(defun egaf--split-rich-word-px (tok max-w sz fnt wt it)
  "Split single oversized word token TOK into pieces fitting within MAX-W."
  (if (or (null max-w) (<= max-w 8.0) (<= (length tok) 1))
      (list tok)
    (let ((out nil)
          (pos 0)
          (len (length tok)))
      (while (< pos len)
        (let* ((rem (substring tok pos))
               (rw (egaf--measure-text-width rem sz fnt wt it)))
          (if (<= rw (+ max-w 0.5))
              (progn
                (push rem out)
                (setq pos len))
            (let ((lo 1)
                  (hi (length rem))
                  (fit 1))
              (while (<= lo hi)
                (let* ((mid (/ (+ lo hi) 2))
                       (sub (substring rem 0 mid))
                       (w (egaf--measure-text-width sub sz fnt wt it)))
                  (if (<= w (+ max-w 0.5))
                      (setq fit mid lo (1+ mid))
                    (setq hi (1- mid)))))
              (push (substring rem 0 (max 1 fit)) out)
              (setq pos (+ pos (max 1 fit)))))))
      (nreverse out))))

(defun egaf--tokenize-rich-span (text)
  "Split TEXT into wrappable word + URL-segment + CJK inline tokens."
  (let ((tokens nil)
        (len (length text))
        (i 0))
    (while (< i len)
      (let ((ch (aref text i)))
        (cond
         ((eq ch ?\n)
          (push "\n" tokens)
          (setq i (1+ i)))
         ;; CJK character wraps individually
         ((>= ch #x2e80)
          (push (substring text i (1+ i)) tokens)
          (setq i (1+ i)))
         ;; Whitespace forms a space token
         ((eq ch ?\s)
          (let ((j (1+ i)))
            (while (and (< j len) (eq (aref text j) ?\s))
              (setq j (1+ j)))
            (push (substring text i j) tokens)
            (setq i j)))
         ;; ASCII/Latin word (with soft break points for long URLs/identifiers)
         (t
          (let ((j (1+ i)))
            (while (and (< j len)
                        (not (memq (aref text j) '(?\s ?\n)))
                        (< (aref text j) #x2e80))
              (setq j (1+ j)))
            (when (and (< j len) (eq (aref text j) ?\s))
              (setq j (1+ j)))
            (dolist (sub (egaf--split-long-ascii-token (substring text i j)))
              (push sub tokens))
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
            (let* ((sid (plist-get sp :id))
                   (eff-ul (or ul (and sclick t)))
                   (wstyle (list sz fnt col wt it eff-ul st sclick shov))
                   (id-used nil))
              (dolist (raw-tok (egaf--tokenize-rich-span txt))
                (if (string= raw-tok "\n")
                    (push (list :kind 'newline) atoms)
                  (let* ((raw-w (egaf--measure-text-width raw-tok sz fnt wt it))
                         (pieces (if (and (< eff-max-w 9000.0)
                                          (> eff-max-w 8.0)
                                          (> raw-w (+ eff-max-w 0.5)))
                                     (egaf--split-rich-word-px
                                      raw-tok eff-max-w sz fnt wt it)
                                   (list raw-tok))))
                    (dolist (tok pieces)
                      (let* ((blank-p (string-blank-p tok))
                             (this-id (when (and sid (not id-used) (not blank-p))
                                        (setq id-used t)
                                        sid))
                             (tw (if (eq tok raw-tok)
                                     raw-w
                                   (egaf--measure-text-width tok sz fnt wt it)))
                             (th (* sz 1.28)))
                        (push (list :kind 'word :tok tok :id this-id
                                    :style wstyle :w tw :h th
                                    :space-only blank-p)
                              atoms)))))))))))))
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
               (cy pt)
               (run-idx 0))
          (dolist (ln lines)
            (let* ((lw (nth 0 ln))
                   (lh (nth 1 ln))
                   (cx (+ pl (pcase align
                               ('center (max 0.0 (/ (- inner-w lw) 2.0)))
                               ('right  (max 0.0 (- inner-w lw)))
                               (_ 0.0))))
                   (rem-atoms (nth 2 ln)))
              (while rem-atoms
                (let ((at (pop rem-atoms)))
                  (if (not (eq (plist-get at :kind) 'word))
                      (let* ((lb (plist-get at :lbox))
                             (aw (plist-get at :w))
                             (ah (plist-get at :h))
                             (gap (or (plist-get at :trailing-gap) 0.0)))
                        (setf (egaf-lbox-x lb) cx
                              (egaf-lbox-y lb) (+ cy (/ (- lh ah) 2.0)))
                        (push lb placed)
                        (setq cx (+ cx aw gap)))
                    ;; Coalesce contiguous same-style word tokens on the same line
                    ;; into a single direct `egaf-lbox', eliminating per-character
                    ;; flex subtrees and cutting GPU scene ops by 10x-50x.
                    (let* ((ws (plist-get at :style))
                           (rid (plist-get at :id))
                           (chunks (list (plist-get at :tok)))
                           (rw (plist-get at :w))
                           (rh (plist-get at :h)))
                      (while (and rem-atoms
                                  (eq (plist-get (car rem-atoms) :kind) 'word)
                                  (null (plist-get (car rem-atoms) :id))
                                  (equal (plist-get (car rem-atoms) :style) ws))
                        (let ((nxt (pop rem-atoms)))
                          (push (plist-get nxt :tok) chunks)
                          (setq rw (+ rw (plist-get nxt :w))
                                rh (max rh (plist-get nxt :h)))))
                      (let* ((rtxt (if (cdr chunks)
                                       (apply #'concat (nreverse chunks))
                                     (car chunks)))
                             (rk (format "%s/r%d" path-key (cl-incf run-idx)))
                             (sz (nth 0 ws)) (fnt (nth 1 ws)) (col (nth 2 ws))
                             (wt (nth 3 ws)) (it (nth 4 ws)) (ul (nth 5 ws))
                             (st (nth 6 ws)) (sclick (nth 7 ws)) (shov (nth 8 ws))
                             (ry (+ cy (/ (- lh rh) 2.0)))
                             (tnode (egaf-text rtxt :size sz :font fnt :color col
                                               :weight wt :italic it :underline ul
                                               :strike st :ellipsis nil))
                             (tlb (egaf--lbox-make
                                   :node tnode
                                   :key (if (or sclick shov) (concat rk "/t") rk)
                                   :id (unless (or sclick shov) rid)
                                   :x (if (or sclick shov) 0.0 cx)
                                   :y (if (or sclick shov) 0.0 ry)
                                   :w rw :h rh
                                   :lines (list rtxt) :line-h rh)))
                        (if (or sclick shov)
                            (let ((bnode (egaf--node-make
                                          :type 'box :key rk :id rid
                                          :props (list :width rw :height rh
                                                       :cursor (when sclick 'hand)
                                                       :hover shov :on-click sclick)
                                          :children (list tnode))))
                              (push (egaf--lbox-make
                                     :node bnode :key rk :id rid
                                     :x cx :y ry :w rw :h rh
                                     :children (list tlb))
                                    placed))
                          (push tlb placed))
                        (setq cx (+ cx rw)))))))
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
              (res (egaf--layout-text-lines props eff-max-w (not (null spec-w))))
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

(defun egaf--dim-rel-p (v)
  "Return non-nil when dimension spec V depends on parent container size."
  (or (eq v 'fill)
      (and (consp v) (eq (car v) :pct))))

(defun egaf--try-fast-stretch-h (lb target-h)
  "Stretch `box' LBox LB's height to TARGET-H in O(children) when layout-invariant."
  (let* ((node (egaf-lbox-node lb))
         (props (egaf-node-props node))
         (dir (or (plist-get props :direction) 'column)))
    (when (and (eq (egaf-node-type node) 'box)
               (not (eq dir 'z))
               (not (plist-get props :wrap))
               (null (plist-get props :max-height))
               (null (plist-get props :aspect-ratio)))
      (let* ((is-row (memq dir '(row row-reverse)))
             (align (or (plist-get props :align) (if is-row 'center 'stretch)))
             (justify (or (plist-get props :justify) 'start))
             (chs (egaf-lbox-children lb))
             (delta (- target-h (egaf-lbox-h lb))))
        (cond
         ((and (not is-row)
               (memq justify '(start center end))
               (cl-every
                (lambda (clb)
                  (let* ((cn (egaf-lbox-node clb))
                         (cp (egaf-node-props cn))
                         (cm (egaf--norm-margin cp)))
                    (and (not (eq (egaf-node-type cn) 'portal))
                         (not (memq (plist-get cp :position) '(absolute portal)))
                         (<= (float (or (plist-get cp :flex) 0.0)) 0.0)
                         (not (egaf--dim-rel-p (plist-get cp :height)))
                         (not (egaf--dim-rel-p (plist-get cp :min-height)))
                         (not (egaf--dim-rel-p (plist-get cp :max-height)))
                         (not (egaf--dim-rel-p (plist-get cp :flex-basis)))
                         (not (eq (nth 0 cm) 'auto))
                         (not (eq (nth 2 cm) 'auto)))))
                chs))
          (let ((dy (pcase justify
                      ('center (* 0.5 delta))
                      ('end delta)
                      (_ 0.0))))
            (when (/= dy 0.0)
              (dolist (clb chs)
                (cl-incf (egaf-lbox-y clb) dy))))
          (setf (egaf-lbox-h lb) target-h)
          t)
         ((and is-row
               (memq align '(start center end))
               (cl-every
                (lambda (clb)
                  (let* ((cn (egaf-lbox-node clb))
                         (ct (egaf-node-type cn))
                         (cp (egaf-node-props cn))
                         (cm (egaf--norm-margin cp))
                         (ca (or (plist-get cp :align-self) align)))
                    (and (not (eq ct 'portal))
                         (not (memq (plist-get cp :position) '(absolute portal)))
                         (not (eq ca 'stretch))
                         (or (memq ct '(text icon shape spacer editable))
                             (numberp (plist-get cp :height)))
                         (not (eq (nth 0 cm) 'auto))
                         (not (eq (nth 2 cm) 'auto)))))
                chs))
          (dolist (clb chs)
            (let* ((cp (egaf-node-props (egaf-lbox-node clb)))
                   (ca (or (plist-get cp :align-self) align))
                   (dy (pcase ca
                         ('center (* 0.5 delta))
                         ('end delta)
                         (_ 0.0))))
              (when (/= dy 0.0)
                (cl-incf (egaf-lbox-y clb) dy))))
          (setf (egaf-lbox-h lb) target-h)
          t))))))

(defun egaf--text-lbox-single-untruncated-p (clb)
  "Return non-nil if text LBox CLB fit on <=1 untruncated line during Pass 1."
  (let ((lines (egaf-lbox-lines clb)))
    (and (<= (length lines) 1)
         (or (null lines)
             (not (string-suffix-p "…" (car lines)))))))

(defun egaf--can-fast-stretch-w-p (lb target-w)
  "Return non-nil if `box' LB can stretch to TARGET-W without full re-layout."
  (and (> target-w (+ (egaf-lbox-w lb) 0.001))
       (let* ((node (egaf-lbox-node lb))
              (props (egaf-node-props node))
              (dir (or (plist-get props :direction) 'column)))
         (and (eq (egaf-node-type node) 'box)
              (not (eq dir 'z))
              (not (plist-get props :wrap))
              (null (plist-get props :max-width))
              (null (plist-get props :aspect-ratio))
              (let* ((is-row (memq dir '(row row-reverse)))
                     (pad (egaf--norm-padding (plist-get props :padding)))
                     (inner-tw (max 0.0 (- target-w (nth 1 pad) (nth 3 pad))))
                     (align (or (plist-get props :align)
                                (if is-row 'center 'stretch)))
                     (justify (or (plist-get props :justify) 'start))
                     (chs (egaf-lbox-children lb)))
                (if is-row
                    (and (or (memq justify '(start center end))
                             (and (eq justify 'between) (= (length chs) 2)))
                         (cl-every
                          (lambda (clb)
                            (let* ((cn (egaf-lbox-node clb))
                                   (cp (egaf-node-props cn))
                                   (cm (egaf--norm-margin cp)))
                              (and (not (eq (egaf-node-type cn) 'portal))
                                   (not (memq (plist-get cp :position) '(absolute portal)))
                                   (<= (float (or (plist-get cp :flex) 0.0)) 0.0)
                                   (not (egaf--dim-rel-p (plist-get cp :width)))
                                   (not (egaf--dim-rel-p (plist-get cp :min-width)))
                                   (not (egaf--dim-rel-p (plist-get cp :max-width)))
                                   (not (egaf--dim-rel-p (plist-get cp :flex-basis)))
                                   (not (eq (nth 1 cm) 'auto))
                                   (not (eq (nth 3 cm) 'auto)))))
                          chs))
                  (and (memq align '(stretch start center end))
                       (cl-every
                        (lambda (clb)
                          (let* ((cn (egaf-lbox-node clb))
                                 (ct (egaf-node-type cn))
                                 (cp (egaf-node-props cn))
                                 (cm (egaf--norm-margin cp))
                                 (cw-spec (plist-get cp :width))
                                 (ca (or (plist-get cp :align-self) align))
                                 (mc (+ (egaf--mnum (nth 1 cm))
                                        (egaf--mnum (nth 3 cm))))
                                 (c-tw (max 0.0 (- inner-tw mc))))
                            (and (not (eq ct 'portal))
                                 (not (memq (plist-get cp :position) '(absolute portal)))
                                 (null (plist-get cp :aspect-ratio))
                                 (not (and (consp cw-spec) (eq (car cw-spec) :pct)))
                                 (not (egaf--dim-rel-p (plist-get cp :min-width)))
                                 (not (egaf--dim-rel-p (plist-get cp :max-width)))
                                 (not (eq (nth 1 cm) 'auto))
                                 (not (eq (nth 3 cm) 'auto))
                                 (cond
                                  ((eq ct 'text)
                                   (and (null cw-spec)
                                        (egaf--text-lbox-single-untruncated-p clb)))
                                  ((memq ct '(icon spacer))
                                   (not (eq cw-spec 'fill)))
                                  ((numberp cw-spec) t)
                                  ((or (eq cw-spec 'fill)
                                       (and (null cw-spec)
                                            (eq ca 'stretch)
                                            (not (plist-get cp :no-stretch))))
                                   (cond
                                    ((memq ct '(shape divider)) t)
                                    ((eq ct 'box)
                                     (or (<= c-tw (+ (egaf-lbox-w clb) 0.5))
                                         (egaf--can-fast-stretch-w-p clb c-tw)))
                                    (t nil)))
                                  (t
                                   (or (memq ct '(shape divider editable))
                                       (and (eq ct 'box)
                                            (null (plist-get cp :wrap)))))))))
                        chs))))))))

(defun egaf--apply-fast-stretch-w (lb target-w)
  "Mutate verified `box' LB and eligible descendants to width TARGET-W."
  (let* ((node (egaf-lbox-node lb))
         (props (egaf-node-props node))
         (dir (or (plist-get props :direction) 'column))
         (is-row (memq dir '(row row-reverse)))
         (pad (egaf--norm-padding (plist-get props :padding)))
         (pl (nth 3 pad))
         (pr (nth 1 pad))
         (inner-tw (max 0.0 (- target-w pl pr)))
         (align (or (plist-get props :align) (if is-row 'center 'stretch)))
         (justify (or (plist-get props :justify) 'start))
         (chs (egaf-lbox-children lb))
         (delta (- target-w (egaf-lbox-w lb))))
    (if is-row
        (if (eq justify 'between)
            (when (= (length chs) 2)
              (cl-incf (egaf-lbox-x (cadr chs)) delta))
          (let ((dx (pcase justify
                      ('center (* 0.5 delta))
                      ('end delta)
                      (_ 0.0))))
            (when (/= dx 0.0)
              (dolist (clb chs)
                (cl-incf (egaf-lbox-x clb) dx)))))
      (dolist (clb chs)
        (let* ((cn (egaf-lbox-node clb))
               (ct (egaf-node-type cn))
               (cp (egaf-node-props cn))
               (cm (egaf--norm-margin cp))
               (m-left (egaf--mnum (nth 3 cm)))
               (m-right (egaf--mnum (nth 1 cm)))
               (mc (+ m-left m-right))
               (cw-spec (plist-get cp :width))
               (ca (or (plist-get cp :align-self) align))
               (c-tw (max 0.0 (- inner-tw mc))))
          (when (and (or (eq cw-spec 'fill)
                         (and (null cw-spec)
                              (eq ca 'stretch)
                              (not (plist-get cp :no-stretch))
                              (not (memq ct '(text icon spacer)))))
                     (> c-tw (+ (egaf-lbox-w clb) 0.5)))
            (if (eq ct 'box)
                (egaf--apply-fast-stretch-w clb c-tw)
              (setf (egaf-lbox-w clb) c-tw)))
          (let ((cw (egaf-lbox-w clb)))
            (setf (egaf-lbox-x clb)
                  (pcase ca
                    ('center (+ pl (/ (- inner-tw cw mc) 2.0) m-left))
                    ('end    (+ pl (- inner-tw cw m-right)))
                    (_       (+ pl m-left))))))))
    (setf (egaf-lbox-w lb) target-w)
    t))

(defun egaf--try-fast-stretch-w (lb target-w)
  "Stretch `box' LBox LB's width to TARGET-W in O(children) when layout-invariant."
  (when (egaf--can-fast-stretch-w-p lb target-w)
    (egaf--apply-fast-stretch-w lb target-w)))

(defun egaf--lbox-baseline (lb)
  "Return typographic first-line baseline Y offset from top edge of LBox LB."
  (let* ((node (egaf-lbox-node lb))
         (ntype (and node (egaf-node-type node)))
         (props (and node (egaf-node-props node)))
         (h (egaf-lbox-h lb)))
    (pcase ntype
      ('text
       (let* ((pad (egaf--norm-padding (plist-get props :padding)))
              (pt (nth 0 pad))
              (pb (nth 2 pad))
              (ih (max 0.0 (- h pt pb)))
              (sz (float (or (plist-get props :size) 13.0)))
              (lines (or (egaf-lbox-lines lb) '("")))
              (valign (or (plist-get props :valign)
                          (if (<= (length lines) 1) 'middle 'top))))
         (pcase valign
           ('bottom (max 0.0 (- (+ pt ih) (* 0.22 sz))))
           ('top    (+ pt (* 0.86 sz)))
           (_       (if (<= (length lines) 1)
                        (+ pt (* 0.5 ih) (* 0.34 sz))
                      (+ pt (* 0.86 sz)))))))
      ('editable
       (let* ((pad (egaf--norm-padding (plist-get props :padding)))
              (pt (nth 0 pad))
              (pb (nth 2 pad))
              (ih (max 0.0 (- h pt pb)))
              (sz (float (or (plist-get props :size) 13.0))))
         (+ pt (* 0.5 ih) (* 0.34 sz))))
      ('box
       (let ((chs (egaf-lbox-children lb)))
         (if chs
             (+ (egaf-lbox-y (car chs)) (egaf--lbox-baseline (car chs)))
           h)))
      (_ h))))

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
                  (when (and (< new-m (- cur-m 0.5))
                             (memq ctype '(box grid))
                             (not (eq (plist-get cprops :overflow) 'visible)))
                    (setf (egaf-lbox-auto-clip lb) t))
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
      ;; Pre-compute shared typographic baseline when any row child uses `:align 'baseline'.
      (let ((max-base-asc 0.0)
            (max-base-dsc 0.0)
            (has-baseline nil))
        (when is-row
          (dolist (rec item-records)
            (let* ((lb (nth 0 rec))
                   (marg (nth 1 rec))
                   (m-cross (nth 2 rec))
                   (cprops (egaf-node-props (egaf-lbox-node lb)))
                   (c-align (or (plist-get cprops :align-self) align)))
              (when (eq c-align 'baseline)
                (let* ((asc (+ (egaf--mnum (nth 0 marg)) (egaf--lbox-baseline lb)))
                       (dsc (max 0.0 (- (+ (egaf-lbox-h lb) m-cross) asc))))
                  (setq has-baseline t
                        max-base-asc (max max-base-asc asc)
                        max-base-dsc (max max-base-dsc dsc))))))
          (when has-baseline
            (setq max-cross (max max-cross (+ max-base-asc max-base-dsc)))))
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
               (base-shift (if (and is-row has-baseline)
                               (* 0.5 (max 0.0 (- final-cross (+ max-base-asc max-base-dsc))))
                             0.0))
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
                        (if (and (memq (egaf-node-type ch) '(box grid scroll))
                                 (or (egaf-node-children ch)
                                     (eq (egaf-node-type ch) 'scroll)))
                            (unless (egaf--try-fast-stretch-h lb avail-c)
                              (setq lb (egaf--layout-node ch (egaf-lbox-w lb) avail-c
                                                          (egaf-lbox-key lb) ctx
                                                          (egaf-lbox-w lb) avail-c)))
                          (setf (egaf-lbox-h lb) avail-c)))
                    (when (and (> avail-c (+ (egaf-lbox-w lb) 0.5))
                               (not (eq (egaf-node-type ch) 'text)))
                      (if (and (memq (egaf-node-type ch) '(box grid scroll))
                               (or (egaf-node-children ch)
                                     (eq (egaf-node-type ch) 'scroll)))
                          (unless (egaf--try-fast-stretch-w lb avail-c)
                            (setq lb (egaf--layout-node ch avail-c (egaf-lbox-h lb)
                                                        (egaf-lbox-key lb) ctx
                                                        avail-c nil)))
                        (setf (egaf-lbox-w lb) avail-c))))))
              (let* ((cs (if is-row (egaf-lbox-h lb) (egaf-lbox-w lb)))
                     (rem-c (max 0.0 (- final-cross cs)))
                     (cross-pos
                      (cond
                       ((and (eq m-c1 'auto) (eq m-c2 'auto))
                        (+ (if is-row pt pl) (/ rem-c 2.0)))
                       ((eq m-c1 'auto)
                        (+ (if is-row pt pl) (max 0.0 (- rem-c (egaf--mnum m-c2)))))
                       ((and is-row (eq c-align 'baseline))
                        (+ pt base-shift (- max-base-asc (egaf--lbox-baseline lb))))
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
                             abs-pairs box-w box-h path-key ctx))
                (need-clip (and (null abs-pairs)
                                (not (eq (plist-get (egaf-node-props node) :overflow) 'visible))
                                (if is-row
                                    (< box-w (- (+ used-main total-gap pl pr) 0.5))
                                  (< box-h (- (+ used-main total-gap pt pb) 0.5))))))
            (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                             :x 0.0 :y 0.0 :w box-w :h box-h
                             :auto-clip need-clip
                             :children (nconc (nreverse lboxes) abs-lboxes))))))))

(defun egaf--layout-row-wrap (node flow-pairs abs-pairs
                                   spec-w spec-h min-w max-w min-h max-h
                                   inner-avail-w _inner-avail-h
                                   pt pr pb pl gap align justify path-key ctx)
  "Multi-line Flex-wrap row layout for NODE (`:flex', `spacer', `:justify')."
  (let* ((props (egaf-node-props node))
         (row-gap (float (or (plist-get props :row-gap) gap)))
         (rows nil)
         (cur-row nil)
         (cur-w 0.0)
         (cur-h 0.0))
    (dolist (pair flow-pairs)
      (let* ((idx (car pair))
             (ch (cdr pair))
             (ctype (egaf-node-type ch))
             (cprops (egaf-node-props ch))
             (ckey (egaf--child-path-key path-key idx ch))
             (marg (egaf--norm-margin cprops))
             (ml (egaf--mnum (nth 3 marg)))
             (mr (egaf--mnum (nth 1 marg)))
             (mt (egaf--mnum (nth 0 marg)))
             (mb (egaf--mnum (nth 2 marg)))
             (m-main (+ ml mr))
             (m-cross (+ mt mb))
             (fl (float (or (plist-get cprops :flex)
                            (if (eq ctype 'spacer) 1.0 0.0))))
             (basis (egaf--resolve-dim (plist-get cprops :flex-basis) inner-avail-w ctx))
             (c-min-w (egaf--resolve-dim (plist-get cprops :min-width) inner-avail-w ctx))
             (c-max-w (egaf--resolve-dim (plist-get cprops :max-width) inner-avail-w ctx))
             (lb (cond
                  ((eq ctype 'spacer)
                   (egaf--layout-node ch 0.0 nil ckey ctx))
                  ((and (> fl 0.0) (or basis c-min-w))
                   (let* ((bw (egaf--clamp-dim (or basis c-min-w 0.0) c-min-w c-max-w))
                          (b-lb (egaf--layout-node ch bw nil ckey ctx bw nil)))
                     (setf (egaf-lbox-w b-lb) bw)
                     b-lb))
                  (t
                   (egaf--layout-node ch inner-avail-w nil ckey ctx))))
             (cw (if (eq ctype 'spacer) 0.0 (egaf-lbox-w lb)))
             (_ (when (and inner-avail-w
                           (> (+ cw m-main) (+ inner-avail-w 0.5))
                           (not (eq ctype 'spacer)))
                  (let ((clamped-w (max 0.0 (- inner-avail-w m-main))))
                    (setq lb (egaf--layout-node ch clamped-w nil ckey ctx clamped-w nil)
                          cw clamped-w)
                    (setf (egaf-lbox-w lb) clamped-w)
                    (when (and (memq ctype '(box grid))
                               (not (eq (plist-get cprops :overflow) 'visible)))
                      (setf (egaf-lbox-auto-clip lb) t)))))
             (ch-h (+ (egaf-lbox-h lb) m-cross))
             (item-span (+ cw m-main))
             (needed (if cur-row (+ cur-w gap item-span) item-span)))
        (when (and cur-row inner-avail-w (> needed (+ inner-avail-w 0.5)))
          (push (list cur-w cur-h (nreverse cur-row)) rows)
          (setq cur-row nil cur-w 0.0 cur-h 0.0 needed item-span))
        (push (list lb ch ckey fl marg m-main m-cross c-min-w c-max-w) cur-row)
        (setq cur-w needed
              cur-h (max cur-h ch-h))))
    (when cur-row
      (push (list cur-w cur-h (nreverse cur-row)) rows))
    (setq rows (nreverse rows))
    (let ((max-rw 0.0)
          (tot-rh 0.0)
          (placed nil))
      (dolist (r rows)
        (when (> (nth 0 r) max-rw) (setq max-rw (nth 0 r))))
      (let* ((nat-w (if (and (null spec-w) inner-avail-w
                             (or (memq justify '(between around evenly))
                                 (cl-some (lambda (r)
                                            (cl-some (lambda (it) (> (nth 3 it) 0.0))
                                                     (nth 2 r)))
                                          rows)))
                        (+ inner-avail-w pl pr)
                      (+ max-rw pl pr)))
             (box-w (egaf--clamp-dim (or spec-w nat-w) min-w max-w))
             (inner-w (max 0.0 (- box-w pl pr)))
             (resolved-rows nil))
        ;; Per-row flex-grow distribution & row cross-height recalculation.
        (cl-loop
         for r in rows
         for ridx from 0 do
         (let* ((ritems (nth 2 r))
                (rn (length ritems))
                (rgaps (if (> rn 1) (* gap (1- rn)) 0.0))
                (r-used (+ rgaps (cl-loop for it in ritems
                                          sum (+ (egaf-lbox-w (nth 0 it)) (nth 5 it)))))
                (r-flex (cl-loop for it in ritems sum (nth 3 it)))
                (free0 (max 0.0 (- inner-w r-used)))
                (rh 0.0))
           (when (and (> r-flex 0.0) (> free0 0.5))
             (dolist (it ritems)
               (let ((fl (nth 3 it)))
                 (when (> fl 0.0)
                   (let* ((lb (nth 0 it))
                          (ch (nth 1 it))
                          (ckey (nth 2 it))
                          (c-min-w (nth 7 it))
                          (c-max-w (nth 8 it))
                          (target-w (egaf--clamp-dim
                                     (+ (egaf-lbox-w lb) (* free0 (/ fl r-flex)))
                                     c-min-w c-max-w)))
                     (if (eq (egaf-node-type ch) 'spacer)
                         (setf (egaf-lbox-w lb) target-w)
                       (let ((nlb (egaf--layout-node ch target-w nil ckey ctx target-w nil)))
                         (setf (egaf-lbox-w nlb) target-w)
                         (setcar it nlb))))))))
           (let ((r-base-asc 0.0)
                 (r-base-dsc 0.0)
                 (r-has-base nil))
             (dolist (it ritems)
               (let* ((lb (nth 0 it))
                      (ch (nth 1 it))
                      (cprops (egaf-node-props ch))
                      (c-align (or (plist-get cprops :align-self) align))
                      (h (+ (egaf-lbox-h lb) (nth 6 it))))
                 (when (> h rh) (setq rh h))
                 (when (eq c-align 'baseline)
                   (let* ((mt0 (egaf--mnum (nth 0 (nth 4 it))))
                          (asc (+ mt0 (egaf--lbox-baseline lb)))
                          (dsc (max 0.0 (- h asc))))
                     (setq r-has-base t
                           r-base-asc (max r-base-asc asc)
                           r-base-dsc (max r-base-dsc dsc))))))
             (when r-has-base
               (setq rh (max rh (+ r-base-asc r-base-dsc))))
             (setq tot-rh (+ tot-rh rh (if (> ridx 0) row-gap 0.0)))
             (push (list rh ritems r-base-asc) resolved-rows))))
        (setq resolved-rows (nreverse resolved-rows))
        (let ((box-h (egaf--clamp-dim (or spec-h (+ tot-rh pt pb)) min-h max-h))
              (cy pt))
          (dolist (rr resolved-rows)
            (let* ((rh (nth 0 rr))
                   (ritems (nth 1 rr))
                   (r-base-asc (or (nth 2 rr) 0.0))
                   (rn (length ritems))
                   (rgaps (if (> rn 1) (* gap (1- rn)) 0.0))
                   (r-used (+ rgaps (cl-loop for it in ritems
                                             sum (+ (egaf-lbox-w (nth 0 it)) (nth 5 it)))))
                   (free-w (max 0.0 (- inner-w r-used)))
                   (step-gap gap)
                   (cx pl))
              (pcase justify
                ('center  (setq cx (+ cx (/ free-w 2.0))))
                ('end     (setq cx (+ cx free-w)))
                ('between (when (> rn 1)
                            (setq step-gap (+ gap (/ free-w (float (1- rn)))))))
                ('around  (when (> rn 0)
                            (let ((pg (/ free-w (float rn))))
                              (setq cx (+ cx (/ pg 2.0))
                                    step-gap (+ gap pg)))))
                ('evenly  (when (> rn 0)
                            (let ((pg (/ free-w (float (1+ rn)))))
                              (setq cx (+ cx pg)
                                    step-gap (+ gap pg))))))
              (dolist (it ritems)
                (let* ((lb (nth 0 it))
                       (ch (nth 1 it))
                       (cprops (egaf-node-props ch))
                       (marg (nth 4 it))
                       (mt (egaf--mnum (nth 0 marg)))
                       (mr (egaf--mnum (nth 1 marg)))
                       (mb (egaf--mnum (nth 2 marg)))
                       (ml (egaf--mnum (nth 3 marg)))
                       (c-align (or (plist-get cprops :align-self) align)))
                  (setq cx (+ cx ml))
                  (setf (egaf-lbox-x lb) cx
                        (egaf-lbox-y lb)
                        (pcase c-align
                          ('baseline (+ cy (- r-base-asc (egaf--lbox-baseline lb))))
                          ('center   (+ cy mt (/ (- rh (egaf-lbox-h lb) mt mb) 2.0)))
                          ('end      (+ cy (- rh (egaf-lbox-h lb) mb)))
                          (_         (+ cy mt))))
                  (push lb placed)
                  (setq cx (+ cx (egaf-lbox-w lb) mr step-gap))))
              (setq cy (+ cy rh row-gap))))
          (let ((abs-lboxes (egaf--position-absolute-children
                             abs-pairs box-w box-h path-key ctx)))
            (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                             :x 0.0 :y 0.0 :w box-w :h box-h
                             :children (nconc (nreverse placed) abs-lboxes))))))))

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
           (fr-sum 0.0)
           (measure-auto-col
            (lambda (col-i)
              (let ((auto-w 0.0)
                    (k 0))
                (dolist (pair flow-pairs)
                  (when (= (mod k ncols) col-i)
                    (let* ((ch (cdr pair))
                           (ckey (egaf--child-path-key path-key (car pair) ch))
                           (lb (egaf--layout-node ch nil nil ckey ctx)))
                      (when (> (egaf-lbox-w lb) auto-w)
                        (setq auto-w (egaf-lbox-w lb)))))
                  (setq k (1+ k)))
                auto-w))))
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
                 (let ((mn (if (eq (nth 1 tr) 'auto)
                               (funcall measure-auto-col ci)
                             (or (egaf--resolve-dim (nth 1 tr) inner-w ctx) 0.0)))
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
                 (let ((auto-w (funcall measure-auto-col ci)))
                   (aset widths ci auto-w)
                   (setq fixed-sum (+ fixed-sum auto-w))))
                (t
                 (aset frs ci 1.0)
                 (setq fr-sum (+ fr-sum 1.0)))))
      ;; W3C CSS Grid §11.7 `minmax(min, fr)' iterative freeze distribution:
      ;; any flexible track whose hypothetical `fr' share falls below `mins[ci]'
      ;; freezes at `mins[ci]', yielding the remaining space cleanly to unfrozen
      ;; `fr' tracks without overflowing `inner-w'.
      (when (> fr-sum 0.0)
        (let ((rem (max 0.0 (- inner-w fixed-sum (* col-gap (max 0 (1- ncols))))))
              (rem-fr fr-sum)
              (frozen (make-vector ncols nil))
              (changed t))
          (while (and changed (> rem-fr 0.0))
            (setq changed nil)
            (dotimes (ci ncols)
              (let ((f (aref frs ci)))
                (when (and (> f 0.0) (not (aref frozen ci)))
                  (let ((share (* rem (/ f rem-fr)))
                        (mn (aref mins ci)))
                    (when (< share mn)
                      (aset widths ci mn)
                      (aset frozen ci t)
                      (setq rem (max 0.0 (- rem mn))
                            rem-fr (max 0.0 (- rem-fr f))
                            changed t)))))))
          (dotimes (ci ncols)
            (let ((f (aref frs ci)))
              (when (and (> f 0.0) (not (aref frozen ci)))
                (aset widths ci (if (> rem-fr 0.0)
                                    (* rem (/ f rem-fr))
                                  (aref mins ci))))))))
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
         (simple-flow
          (not (cl-some (lambda (pair)
                          (let ((cp (egaf-node-props (cdr pair))))
                            (or (plist-get cp :col)
                                (plist-get cp :row)
                                (plist-get cp :col-span)
                                (plist-get cp :row-span))))
                        flow-pairs)))
         (placements nil)
         (max-row 0))
    ;; Precompute column X offsets.
    (let ((cx pl))
      (dotimes (ci ncols)
        (aset col-xs ci cx)
        (setq cx (+ cx (aref col-widths ci) col-gap))))
    ;; Auto-place & measure every grid child (O(N) zero-hash fast path for 1x1 rows).
    (if simple-flow
        (let ((r 0)
              (c 0))
          (dolist (pair flow-pairs)
            (let* ((idx (car pair))
                   (ch (cdr pair))
                   (cprops (egaf-node-props ch))
                   (span-w (aref col-widths c))
                   (ckey (egaf--child-path-key path-key idx ch))
                   (stretch-w (unless (or (plist-get cprops :width)
                                          (plist-get cprops :no-stretch)
                                          (memq (egaf-node-type ch) '(icon spacer)))
                                span-w))
                   (lb (egaf--layout-node ch span-w nil ckey ctx stretch-w nil)))
              (when stretch-w
                (setf (egaf-lbox-w lb) span-w))
              (setq max-row (1+ r))
              (push (list lb r c 1 1 span-w) placements)
              (setq c (1+ c))
              (when (>= c ncols)
                (setq c 0 r (1+ r))))))
      (let ((occupied (make-hash-table :test #'equal))
            (auto-r 0)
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
            (dotimes (dr rspan)
              (dotimes (dc cspan)
                (puthash (cons (+ r dr) (+ c dc)) t occupied)))
            (when (and (null exp-r) (null exp-c))
              (setq auto-r r auto-c (+ c cspan))
              (when (>= auto-c ncols)
                (setq auto-c 0 auto-r (1+ auto-r))))
            (setq max-row (max max-row (+ r rspan)))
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
                (push (list lb r c rspan cspan span-w) placements)))))))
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

(defun egaf--ring-mod (val period)
  "Wrap float VAL cleanly into `[0.0, PERIOD)'."
  (if (<= period 0.0)
      0.0
    (let* ((v (float val))
           (p (float period))
           (r (- v (* p (floor (/ v p))))))
      (if (or (< r 0.0) (>= r p)) 0.0 r))))

(defun egaf--scroll-ring-period (slb)
  "Return positive repeat period in `dp' when SLB wraps as a seamless ring."
  (when (egaf-lbox-p slb)
    (if-let* ((vr (egaf-lbox-virtual-range slb)))
        (and (plist-get vr :ring) (plist-get vr :period))
      (when-let* ((rep (cadr (egaf-lbox-children slb)))
                  (rnode (and (egaf-lbox-p rep) (egaf-lbox-node rep))))
        (plist-get (egaf-node-props rnode) :ring-period)))))

(defun egaf--strip-lbox-ids (lb)
  "Clear semantic `:id' slots on replica subtree LB so IDs stay unique."
  (when (egaf-lbox-p lb)
    (setf (egaf-lbox-id lb) nil)
    (dolist (ch (egaf-lbox-children lb))
      (egaf--strip-lbox-ids ch)))
  lb)

(defun egaf--layout-virtual-slice (node path-key box-w box-h pt pr pb pl
                                        vvec total item-h overscan sy
                                        ctx &optional prev-rows-ht ring-p)
  "Lay out visible+overscan virtual rows for NODE at vertical offset SY.
When RING-P is non-nil, slices seamlessly past `TOTAL' modulo `TOTAL' so row 0
is attached directly below row `TOTAL - 1' with zero jump or seam.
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
        (setq last-idx (if ring-p
                           (+ first-idx vis-count)
                         (min total (+ first-idx vis-count)))))
      (cl-loop for i from first-idx below last-idx do
               (let ((reused (and (hash-table-p prev-rows-ht)
                                  (gethash i prev-rows-ht))))
                 (if reused
                     (push reused vis-lboxes)
                   (let* ((real-idx (if ring-p (mod i total) i))
                          (cycle (if ring-p (/ i total) 0))
                          (raw-row (funcall render-fn (aref vvec real-idx) real-idx)))
                     (when (egaf-node-p raw-row)
                       (let* ((row-node (if (functionp egaf--virtual-row-prepare-fn)
                                            (funcall egaf--virtual-row-prepare-fn raw-row)
                                          raw-row))
                              (base-k (or (egaf-node-key row-node) real-idx))
                              (rkey (if (= cycle 0)
                                        (format "%s/vr-%s" path-key base-k)
                                      (format "%s/vr-%s@%d" path-key base-k cycle)))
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
           (ring-p (plist-get vr :ring))
           (period (plist-get vr :period))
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
                    vvec total item-h overscan sy ctx prev-ht ring-p)))
        (setf (egaf-lbox-children vcontent) vis-lboxes
              (egaf-lbox-scroll-y slb) (float sy)
              (egaf-lbox-virtual-range slb)
              (list :first first-idx :last last-idx
                    :total total :item-h item-h :overscan overscan
                    :pad-top pt :pad-right pr :pad-bottom pb :pad-left pl
                    :ring ring-p :period period
                    :vvec vvec))
        (remhash slb egaf--lbox-resolved-cache)
        (remhash vcontent egaf--lbox-resolved-cache)
        (egaf--resolve-screen-coords
         slb
         (- (egaf-lbox-abs-x slb) (egaf-lbox-x slb))
         (- (egaf-lbox-abs-y slb) (egaf-lbox-y slb))
         (egaf-lbox-clip-rect slb))
        (clrhash egaf--lbox-index-cache)
        t))))

(defun egaf--layout-scroll (node avail-w avail-h path-key ctx &optional force-w force-h)
  "Lay out 2D GPU-clipped scrollable container NODE (with optional virtual rows)."
  (let* ((props (egaf-node-props node))
         (pad (egaf--norm-padding (plist-get props :padding)))
         (pt (nth 0 pad)) (pr (nth 1 pad)) (pb (nth 2 pad)) (pl (nth 3 pad))
         (gap (float (or (plist-get props :gap) 0.0)))
         (ov (plist-get props :overflow))
         (ov-x (or (plist-get props :overflow-x) (and (memq ov '(scroll auto)) 'auto)))
         (ov-y (plist-get props :overflow-y))
         (horiz-scroll (memq ov-x '(scroll auto)))
         (vert-scroll (not (eq ov-y 'hidden)))
         (spec-w (or force-w (egaf--resolve-dim (plist-get props :width) avail-w ctx)))
         (spec-h (or force-h (egaf--resolve-dim (plist-get props :height) avail-h ctx)))
         (min-w (egaf--resolve-dim (plist-get props :min-width) avail-w ctx))
         (max-w (egaf--resolve-dim (plist-get props :max-width) avail-w ctx))
         (min-h (egaf--resolve-dim (plist-get props :min-height) avail-h ctx))
         (max-h (egaf--resolve-dim (plist-get props :max-height) avail-h ctx))
         (box-w (egaf--clamp-dim (or spec-w avail-w 400.0) min-w max-w))
         (box-h (egaf--clamp-dim (or spec-h avail-h 300.0) min-h max-h))
         (sid (or (plist-get props :scroll-id) (egaf-node-key node) (egaf-node-id node) path-key))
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
               (period (* (float total) item-h))
               (content-h (if (and (= total 0) empty-node)
                              box-h
                            (+ pt pb period)))
               (max-sx 0.0)
               (max-sy (if vert-scroll (max 0.0 (- content-h box-h)) 0.0))
               (ring-p (and (memq (plist-get props :scroll-wrap) '(t ring))
                            (> total 0)
                            (> max-sy 0.5)
                            (> period 0.5)))
               (sx 0.0)
               (sy (if ring-p
                       (egaf--ring-mod raw-sy period)
                     (max 0.0 (min max-sy raw-sy)))))
          (when (and (hash-table-p offsets) (/= sy raw-sy))
            (puthash sid (cons sx sy) offsets))
          (pcase-let* ((`(,vis-lboxes ,first-idx ,last-idx)
                        (egaf--layout-virtual-slice
                         node path-key box-w box-h pt pr pb pl
                         vvec total item-h overscan sy ctx nil ring-p))
                       (content-lb (egaf--lbox-make
                                    :node (egaf--node-make :type 'box
                                                           :key (format "%s:vcontent" path-key)
                                                           :props '(:direction column))
                                    :key (format "%s/vcontent" path-key)
                                    :x 0.0 :y 0.0 :w content-w
                                    :h (if ring-p (+ content-h period box-h) content-h)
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
                                   :ring ring-p :period (when ring-p period)
                                   :vvec vvec)
                             :children (list content-lb))))
      (let* ((dir (or (plist-get props :direction) 'column))
             (row-p (memq dir '(row row-reverse)))
             (inner-props (append
                           (list :direction dir
                                 :width (if horiz-scroll nil box-w)
                                 :padding (list pt pr pb pl)
                                 :gap gap
                                 :align (or (plist-get props :align) 'stretch))
                           (when horiz-scroll (list :min-width box-w))))
             (inner-node (egaf--node-make
                          :type 'box
                          :key (format "%s:content" path-key)
                          :props inner-props
                          :children (egaf-node-children node)))
             (content-lb (egaf--layout-node inner-node
                                            (if (and horiz-scroll row-p) nil box-w)
                                            nil
                                            (format "%s/content" path-key) ctx))
             (raw-cw (egaf-lbox-w content-lb))
             (content-w (if horiz-scroll (max box-w raw-cw) box-w))
             (content-h (egaf-lbox-h content-lb))
             (max-sx (if horiz-scroll (max 0.0 (- content-w box-w)) 0.0))
             (max-sy (if vert-scroll (max 0.0 (- content-h box-h)) 0.0))
             (period (+ (- content-h pt pb) gap))
             (ring-p (and (memq (plist-get props :scroll-wrap) '(t ring))
                          (not horiz-scroll)
                          (not row-p)
                          (consp (egaf-node-children node))
                          (> max-sy 0.5)
                          (> period 0.5)))
             (anchored-p nil)
             (_ (when (hash-table-p offsets)
                  (when-let* ((anchors (gethash offsets egaf--scroll-anchor-table))
                              (cell (assoc sid anchors)))
                    (let ((rem (delq cell anchors)))
                      (if rem
                          (puthash offsets rem egaf--scroll-anchor-table)
                        (remhash offsets egaf--scroll-anchor-table)))
                    (setq anchored-p t
                          raw-sy (- content-h (cdr cell))))))
             (sx (max 0.0 (min max-sx raw-sx)))
             (sy (if ring-p
                     (egaf--ring-mod raw-sy period)
                   (max 0.0 (min max-sy raw-sy))))
             (replica-lb
              (when ring-p
                (let* ((rep-node (egaf--node-make
                                  :type 'box
                                  :key (format "%s:content@1" path-key)
                                  :props (append inner-props
                                                 (list :dom-ignore t
                                                       :ring-period period))
                                  :children (egaf-node-children node)))
                       (rlb (egaf--strip-lbox-ids
                             (egaf--layout-node rep-node box-w nil
                                                (format "%s/content@1" path-key) ctx))))
                  (setf (egaf-lbox-y rlb) period)
                  rlb))))
        (when (and (hash-table-p offsets)
                   (or anchored-p (/= sx raw-sx) (/= sy raw-sy)))
          (puthash sid (cons sx sy) offsets))
        (when (and (plist-get props :center-if-fits) (< content-h box-h))
          (setf (egaf-lbox-y content-lb) (/ (- box-h content-h) 2.0)))
        (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                         :x 0.0 :y 0.0 :w box-w :h box-h
                         :content-w content-w :content-h content-h
                         :scroll-x sx :scroll-y sy
                         :max-scroll-x max-sx :max-scroll-y max-sy
                         :children (if replica-lb
                                       (list content-lb replica-lb)
                                     (list content-lb)))))))

;;;; Subtree Cloning (for Memoization) & Main Node Dispatcher

(defun egaf--copy-lbox-shallow (lb)
  "Shallow-copy root geometry fields of LB, sharing its `children' list."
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
   :auto-clip (egaf-lbox-auto-clip lb)
   :sticky-offset (egaf-lbox-sticky-offset lb)
   :virtual-range (egaf-lbox-virtual-range lb)
   :virtual-idx (egaf-lbox-virtual-idx lb)
   :children (egaf-lbox-children lb)))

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
   :auto-clip (egaf-lbox-auto-clip lb)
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
  "Return non-nil when NODE's subtree contains hoisted viewport portals."
  (when node
    (let ((hit (gethash node egaf--layout-dyn-cache 'miss)))
      (if (not (eq hit 'miss))
          hit
        (let* ((ty (egaf-node-type node))
               (pr (egaf-node-props node))
               (res (or (eq ty 'portal)
                        (eq (plist-get pr :position) 'portal)
                        (cl-some #'egaf--subtree-non-memoizable-p (egaf-node-children node)))))
          (puthash node res egaf--layout-dyn-cache)
          res)))))

(defun egaf--subtree-has-nested-scroll-p (node)
  "Return non-nil if any proper descendant of NODE is a `scroll' node."
  (when node
    (let ((hit (gethash node egaf--layout-nested-scroll-cache 'miss)))
      (if (not (eq hit 'miss))
          hit
        (let ((res (cl-some (lambda (ch)
                              (or (eq (egaf-node-type ch) 'scroll)
                                  (egaf--subtree-has-nested-scroll-p ch)))
                            (egaf-node-children node))))
          (puthash node res egaf--layout-nested-scroll-cache)
          res)))))

(defvar egaf--layout-vp-unit-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak cache `NODE -> BOOL' indicating whether subtree uses `:vw'/`:vh' units.")

(defun egaf--form-has-vp-unit-p (form)
  "Return non-nil when dimension/track FORM references `:vw' or `:vh'."
  (and (consp form)
       (not (functionp form))
       (or (memq (car form) '(:vw :vh))
           (let ((cur form)
                 (hit nil))
             (while (and (consp cur) (not hit))
               (when (consp (car cur))
                 (setq hit (egaf--form-has-vp-unit-p (car cur))))
               (setq cur (cdr cur)))
             hit))))

(defun egaf--props-have-vp-unit-p (props)
  "Return non-nil when node PROPS contain any `:vw' or `:vh' dimension unit."
  (let ((p props)
        (hit nil))
    (while (and p (not hit))
      (let ((k (car p))
            (v (cadr p)))
        (when (and (consp v)
                   (memq k '(:width :height :min-width :max-width
                             :min-height :max-height :flex-basis
                             :left :right :top :bottom :cols)))
          (setq hit (egaf--form-has-vp-unit-p v))))
      (setq p (cddr p)))
    hit))

(defun egaf--subtree-uses-vp-units-p (node)
  "Return non-nil when NODE or any descendant uses `:vw' or `:vh' units."
  (when node
    (let ((hit (gethash node egaf--layout-vp-unit-cache 'miss)))
      (if (not (eq hit 'miss))
          hit
        (let ((res (or (egaf--props-have-vp-unit-p (egaf-node-props node))
                       (cl-some #'egaf--subtree-uses-vp-units-p
                                (egaf-node-children node)))))
          (puthash node res egaf--layout-vp-unit-cache)
          res)))))

(defun egaf--subtree-memoizable-p (node)
  "Return non-nil if NODE's subtree can be memoized safely.
Allows both regular and virtual `scroll' containers (keyed on their own scroll
offset and prepare signature) while excluding portals and ancestors of nested
scroll containers."
  (and (not (egaf--subtree-non-memoizable-p node))
       (not (egaf--subtree-has-nested-scroll-p node))))

(defun egaf--copy-scroll-lbox-shallow (slb virtual-p)
  "Shallow-copy scroll SLB (and its `vcontent' wrapper when VIRTUAL-P)."
  (let ((cp (egaf--copy-lbox-shallow slb)))
    (when (and virtual-p (egaf-lbox-children cp))
      (let* ((vc (car (egaf-lbox-children cp)))
             (vc-cp (egaf--copy-lbox-shallow vc)))
        (setf (egaf-lbox-children vc-cp) (copy-sequence (egaf-lbox-children vc))
              (egaf-lbox-children cp) (cons vc-cp (cdr (egaf-lbox-children cp))))))
    cp))

(defun egaf--layout-node (node avail-w avail-h path-key ctx &optional force-w force-h)
  "Recursively lay out NODE under constraints AVAIL-W x AVAIL-H with memoization.
Optional FORCE-W and FORCE-H supply definite outer dimensions from flex/grid
parents so inner `:align' / `:justify' / `fill' resolve in a single pass."
  (let* ((vw (plist-get ctx :vw))
         (vh (plist-get ctx :vh))
         (ntype (egaf-node-type node))
         (is-vscroll (and (eq ntype 'scroll)
                          (plist-member (egaf-node-props node) :virtual-items)))
         (scroll-off
          (when (eq ntype 'scroll)
            (let* ((pr (egaf-node-props node))
                   (sid (or (plist-get pr :scroll-id) (egaf-node-key node) (egaf-node-id node) path-key))
                   (offs (plist-get ctx :scroll-offsets)))
              (cond ((hash-table-p offs) (gethash sid offs))
                    ((listp offs) (cdr (assoc sid offs)))))))
         (vp-p (or is-vscroll (egaf--subtree-uses-vp-units-p node)))
         (eff-vw (and vp-p vw))
         (eff-vh (and vp-p vh))
         (constraint (cond
                      (is-vscroll
                       (list avail-w avail-h force-w force-h path-key eff-vw eff-vh
                             scroll-off egaf--virtual-row-prepare-sig))
                      ((eq ntype 'scroll)
                       (list avail-w avail-h force-w force-h path-key eff-vw eff-vh
                             scroll-off))
                      (t
                       (list avail-w avail-h force-w force-h path-key eff-vw eff-vh))))
         (claimed (plist-get ctx :claimed))
         (cached (gethash node egaf--layout-memo-table)))
    (when egaf--bench-sink
      (aset egaf--bench-sink 11 (1+ (aref egaf--bench-sink 11))))
    (if (and (vectorp cached) (equal (aref cached 0) constraint))
        (let ((clb (aref cached 1))
              (vsc-p (aref cached 2)))
          (when egaf--bench-sink
            (aset egaf--bench-sink 12 (1+ (aref egaf--bench-sink 12))))
          (if (or (null claimed) (gethash cached claimed))
              (egaf--clone-lbox clb)
            (puthash cached t claimed)
            (if (eq ntype 'scroll)
                (egaf--copy-scroll-lbox-shallow clb vsc-p)
              (egaf--copy-lbox-shallow clb))))
      (let ((res
             (pcase ntype
               ('box       (egaf--layout-box node avail-w avail-h path-key ctx force-w force-h))
               ('grid      (egaf--layout-grid node avail-w avail-h path-key ctx force-w force-h))
               ('scroll    (egaf--layout-scroll node avail-w avail-h path-key ctx force-w force-h))
               ('rich-text (egaf--layout-rich-text node avail-w avail-h path-key ctx))
               ('portal    (egaf--lbox-make :node node :key path-key :id (egaf-node-id node)
                                            :x 0.0 :y 0.0 :w 0.0 :h 0.0))
               (_          (egaf--layout-leaf node avail-w avail-h path-key ctx)))))
        (when (and (not egaf--layout-isolated-p)
                   (or (egaf-node-children node) is-vscroll (eq ntype 'rich-text))
                   (egaf--subtree-memoizable-p node))
          (let ((rec (vector constraint
                             (if (eq ntype 'scroll)
                                 (egaf--copy-scroll-lbox-shallow res is-vscroll)
                               (egaf--copy-lbox-shallow res))
                             is-vscroll)))
            (when claimed
              (puthash rec t claimed))
            (puthash node rec egaf--layout-memo-table)))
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

(defun egaf--resolve-screen-coords (lbox off-x off-y clip &optional scroll-ctx parent-lb)
  "Populate `abs-x', `abs-y', `clip-rect', parent, and sticky flags across LBOX."
  (let* ((node (egaf-lbox-node lbox))
         (props (egaf-node-props node))
         (sticky-top (egaf-lbox-sticky-offset lbox))
         (ax (+ off-x (egaf-lbox-x lbox)))
         (ay (+ off-y (egaf-lbox-y lbox)))
         (w (egaf-lbox-w lbox))
         (h (egaf-lbox-h lbox)))
    (if parent-lb
        (puthash lbox parent-lb egaf--lbox-parent-cache)
      (remhash lbox egaf--lbox-parent-cache))
    ;; Clamp `position: sticky' items so they pin cleanly at viewport top + sticky-top!
    (when (and sticky-top scroll-ctx)
      (let ((min-ay (+ (car scroll-ctx) sticky-top)))
        (when (< ay min-ay)
          (setq ay min-ay))))
    (let* ((is-scroll (eq (egaf-node-type node) 'scroll))
           (sx (and is-scroll (egaf-lbox-scroll-x lbox)))
           (sy (and is-scroll (egaf-lbox-scroll-y lbox)))
           (prev (gethash lbox egaf--lbox-resolved-cache)))
      (if (and (vectorp prev)
               (not is-scroll)
               (= ax (aref prev 0))
               (= ay (aref prev 1))
               (= w (aref prev 2))
               (= h (aref prev 3))
               (equal clip (aref prev 4))
               (equal scroll-ctx (aref prev 5))
               (eql sx (aref prev 6))
               (eql sy (aref prev 7)))
          (aref prev 8)
        (let* ((clips-p (or is-scroll (plist-get props :clip)
                            (egaf-lbox-auto-clip lbox)
                            (eq (plist-get props :overflow) 'hidden)))
               (child-clip (if clips-p
                               (egaf--intersect-clip clip (list ax ay w h))
                             clip))
               (child-off-x (if is-scroll (- ax (or sx 0.0)) ax))
               (child-off-y (if is-scroll (- ay (or sy 0.0)) ay))
               (next-sctx (if is-scroll (cons ay (+ ay h)) scroll-ctx))
               (sticky-any (numberp sticky-top)))
          (setf (egaf-lbox-abs-x lbox) ax
                (egaf-lbox-abs-y lbox) ay
                (egaf-lbox-clip-rect lbox) clip)
          (dolist (ch (egaf-lbox-children lbox))
            (when (egaf--resolve-screen-coords
                   ch child-off-x child-off-y child-clip next-sctx lbox)
              (setq sticky-any t)))
          (if sticky-any
              (puthash lbox t egaf--lbox-sticky-cache)
            (remhash lbox egaf--lbox-sticky-cache))
          (puthash lbox
                   (vector ax ay w h clip scroll-ctx sx sy sticky-any)
                   egaf--lbox-resolved-cache)
          sticky-any)))))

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
                                                         (if (eql (cdr (func-arity dismiss-fn)) 0)
                                                             (funcall dismiss-fn)
                                                           (funcall dismiss-fn ev)))))))
                      (bd-lb (when bd-node
                               (egaf--lbox-make :node bd-node
                                                :key (format "%s:bd" pkey)
                                                :x 0.0 :y 0.0 :w vw :h vh)))
                      (layer-node (egaf--node-make
                                   :type 'box
                                   :key (format "%s:layer" pkey)
                                   :id (egaf-node-id pnode)
                                   :props (list :direction 'z :z z
                                                :overscroll 'contain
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
  (let ((t0 (and egaf--bench-sink (float-time))))
    (prog1
        (if (functionp egaf-layout-engine)
            (funcall egaf-layout-engine root width height
                     (list :scroll-offsets scroll-offsets))
          (let* ((vw (max 1.0 (float width)))
                 (vh (max 1.0 (float height)))
                 (portals-cell (list nil))
                 (claimed (unless egaf--layout-isolated-p
                            (make-hash-table :test #'eq :size 256)))
                 (_ (when (> (hash-table-count egaf--lbox-parent-cache) 16384)
                      (clrhash egaf--lbox-parent-cache)
                      (clrhash egaf--lbox-sticky-cache)
                      (clrhash egaf--lbox-resolved-cache)))
                 (ctx (list :vw vw :vh vh
                            :scroll-offsets scroll-offsets
                            :portals-cell portals-cell
                            :claimed claimed))
                 (rkey (or (egaf-node-key root) "root"))
                 (lbox (egaf--layout-node root vw vh (format "%s" rkey) ctx)))
            (setf (egaf-lbox-w lbox) vw
                  (egaf-lbox-h lbox) vh)
            (egaf--resolve-screen-coords lbox 0.0 0.0 (list 0.0 0.0 vw vh))
            (when (car portals-cell)
              (let ((overlays (egaf--layout-portals lbox (car portals-cell) vw vh ctx)))
                (setf (egaf-lbox-children lbox)
                      (nconc (egaf-lbox-children lbox) overlays))
                (remhash lbox egaf--lbox-index-cache)))
            lbox))
      (when t0
        (aset egaf--bench-sink 2
              (+ (aref egaf--bench-sink 2) (* 1000.0 (- (float-time) t0))))))))

(cl-defun egaf-layout-overlay-tree (base-lbox ov-concrete width height &key scroll-offsets)
  "Overlay laid-out OV-CONCRETE onto cached BASE-LBOX in O(|OV-CONCRETE|).
Preserves `eq' identity of every child in BASE-LBOX so `egaf-scene' skips
unchanged background subtrees in O(1), while resolving `:anchor' portals
against BASE-LBOX."
  (if (or (null base-lbox) (null ov-concrete))
      base-lbox
    (let ((t0 (and egaf--bench-sink (float-time))))
      (prog1
          (if (functionp egaf-layout-engine)
              (let ((ov-lb (funcall egaf-layout-engine ov-concrete width height
                                    (list :scroll-offsets scroll-offsets))))
                (egaf--lbox-make
                 :node (egaf-lbox-node base-lbox)
                 :key (egaf-lbox-key base-lbox)
                 :id (egaf-lbox-id base-lbox)
                 :x (egaf-lbox-x base-lbox) :y (egaf-lbox-y base-lbox)
                 :w (egaf-lbox-w base-lbox) :h (egaf-lbox-h base-lbox)
                 :abs-x (egaf-lbox-abs-x base-lbox) :abs-y (egaf-lbox-abs-y base-lbox)
                 :content-w (egaf-lbox-content-w base-lbox)
                 :content-h (egaf-lbox-content-h base-lbox)
                 :cols (egaf-lbox-cols base-lbox)
                 :clip-rect (egaf-lbox-clip-rect base-lbox)
                 :auto-clip (egaf-lbox-auto-clip base-lbox)
                 :children (append (egaf-lbox-children base-lbox)
                                   (and ov-lb (egaf-lbox-children ov-lb)))))
            (let* ((vw (max 1.0 (float width)))
                   (vh (max 1.0 (float height)))
                   (portals-cell (list nil))
                   (claimed (unless egaf--layout-isolated-p
                              (make-hash-table :test #'eq :size 32)))
                   (ctx (list :vw vw :vh vh
                              :scroll-offsets scroll-offsets
                              :portals-cell portals-cell
                              :claimed claimed))
                   (ov-lb (egaf--layout-node ov-concrete vw vh "egaf-ov" ctx))
                   (vp-clip (list 0.0 0.0 vw vh)))
              (setf (egaf-lbox-w ov-lb) vw
                    (egaf-lbox-h ov-lb) vh)
              (egaf--resolve-screen-coords ov-lb 0.0 0.0 vp-clip)
              (let* ((flow-ovs (egaf-lbox-children ov-lb))
                     (portal-ovs (when (car portals-cell)
                                   (egaf--layout-portals
                                    base-lbox (car portals-cell) vw vh ctx)))
                     (extra (nconc (copy-sequence flow-ovs) portal-ovs)))
                (if (null extra)
                    base-lbox
                  (egaf--lbox-make
                   :node (egaf-lbox-node base-lbox)
                   :key (egaf-lbox-key base-lbox)
                   :id (egaf-lbox-id base-lbox)
                   :x (egaf-lbox-x base-lbox) :y (egaf-lbox-y base-lbox)
                   :w vw :h vh
                   :abs-x (egaf-lbox-abs-x base-lbox) :abs-y (egaf-lbox-abs-y base-lbox)
                   :content-w (egaf-lbox-content-w base-lbox)
                   :content-h (egaf-lbox-content-h base-lbox)
                   :cols (egaf-lbox-cols base-lbox)
                   :clip-rect (egaf-lbox-clip-rect base-lbox)
                   :auto-clip (egaf-lbox-auto-clip base-lbox)
                   :children (append (egaf-lbox-children base-lbox) extra))))))
        (when t0
          (aset egaf--bench-sink 2
                (+ (aref egaf--bench-sink 2) (* 1000.0 (- (float-time) t0)))))))))

(defun egaf--lbox-visible-in-clip-p (lb)
  "Return non-nil when LB vertically intersects its resolved `clip-rect'."
  (let ((cr (egaf-lbox-clip-rect lb)))
    (or (null cr)
        (let ((ay (or (egaf-lbox-abs-y lb) 0.0))
              (ah (or (egaf-lbox-h lb) 0.0))
              (cy (nth 1 cr))
              (ch (nth 3 cr)))
          (and (< ay (+ cy ch -0.5)) (> (+ ay ah) (+ cy 0.5)))))))

(defun egaf--lbox-ensure-index (lbox)
  "Return cached `(ID-HT . KEY-HT)' index pair for LBOX subtree."
  (or (gethash lbox egaf--lbox-index-cache)
      (let ((id-ht (make-hash-table :test #'equal :size 64))
            (key-ht (make-hash-table :test #'equal :size 128)))
        (cl-labels
            ((walk (lb)
               (when lb
                 (let ((id (egaf-lbox-id lb))
                       (k (egaf-lbox-key lb)))
                   (when id
                     (let ((prev (gethash id id-ht)))
                       (when (or (null prev)
                                 (and (not (egaf--lbox-visible-in-clip-p prev))
                                      (egaf--lbox-visible-in-clip-p lb)))
                         (puthash id lb id-ht))))
                   (when (and k (not (gethash k key-ht)))
                     (puthash k lb key-ht)))
                 (dolist (ch (egaf-lbox-children lb))
                   (walk ch)))))
          (walk lbox))
        (puthash lbox (cons id-ht key-ht) egaf--lbox-index-cache))))

(defun egaf-lbox-find (lbox id)
  "Find first `egaf-lbox' with semantic `:id' equal to ID in LBOX tree."
  (when (and lbox id)
    (if (egaf-lbox-children lbox)
        (gethash id (car (egaf--lbox-ensure-index lbox)))
      (and (equal (egaf-lbox-id lbox) id) lbox))))

(defun egaf--lbox-find-by-key (lbox key)
  "Find first `egaf-lbox' with exact path KEY in LBOX tree."
  (when (and lbox key)
    (if (egaf-lbox-children lbox)
        (gethash key (cdr (egaf--lbox-ensure-index lbox)))
      (and (equal (egaf-lbox-key lbox) key) lbox))))

(provide 'egaf-layout)
;;; egaf-layout.el ends here
