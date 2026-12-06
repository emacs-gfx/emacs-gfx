;;; egfx-game-draw.el --- Fast 2D GPU sprite batch & pixel text builder -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Accumulates 2D sprites, rectangles, tiles, crisp 5x7/8x8 pixel bitmap text,
;; HUD bars, and particles into a flat float vector and flushes them in one
;; zero-copy `egfx-wgpu-sprite-frame' call per frame (16,384 instanced
;; quads/frame at 60 FPS).

;;; Code:

(require 'cl-lib)
(require 'egfx-game-assets)
(require 'egfx-game-world)

(declare-function egfx-wgpu-sprite-frame "egfx-wgpu" (canvas vec &optional sprite-count))

(defconst egfx-game--batch-init-cap 1024
  "Initial sprite capacity of a reusable flat float batch vector.")

(cl-defstruct (egfx-game-batch (:constructor egfx-game-batch-make))
  "Zero-allocation reusable per-frame 2D draw list builder."
  (clear-r 0.08) (clear-g 0.12) (clear-b 0.22)
  (buf (make-vector (+ 8 (* egfx-game--batch-init-cap 14)) 0.0))
  (capacity egfx-game--batch-init-cap)
  (count 0))

(defun egfx-game--batch-ensure-cap (batch need)
  "Ensure reusable float vector in BATCH holds at least NEED sprites."
  (let ((cap (egfx-game-batch-capacity batch)))
    (when (> need cap)
      (let* ((new-cap (max need (* cap 2)))
             (old (egfx-game-batch-buf batch))
             (vec (make-vector (+ 8 (* new-cap 14)) 0.0))
             (copy-len (+ 8 (* (egfx-game-batch-count batch) 14))))
        (dotimes (i copy-len)
          (aset vec i (aref old i)))
        (setf (egfx-game-batch-buf batch) vec
              (egfx-game-batch-capacity batch) new-cap)))))

(defun egfx-game-batch-begin (batch &optional clear-r clear-g clear-b)
  "Reset BATCH for a new frame with optional CLEAR-R, CLEAR-G, CLEAR-B."
  (when clear-r (setf (egfx-game-batch-clear-r batch) (float clear-r)))
  (when clear-g (setf (egfx-game-batch-clear-g batch) (float clear-g)))
  (when clear-b (setf (egfx-game-batch-clear-b batch) (float clear-b)))
  (setf (egfx-game-batch-count batch) 0)
  batch)

(defun egfx-game-draw-sprite (batch tex-id x y w h u0 v0 u1 v1 &optional r g b a rot)
  "Append one textured/tinted quad into BATCH without intermediate conses."
  (let* ((n (egfx-game-batch-count batch))
         (next (1+ n)))
    (when (> next (egfx-game-batch-capacity batch))
      (egfx-game--batch-ensure-cap batch next))
    (let ((vec (egfx-game-batch-buf batch))
          (off (+ 8 (* n 14))))
      (aset vec off        (float tex-id))
      (aset vec (+ off 1)  (float x))
      (aset vec (+ off 2)  (float y))
      (aset vec (+ off 3)  (float w))
      (aset vec (+ off 4)  (float h))
      (aset vec (+ off 5)  (float u0))
      (aset vec (+ off 6)  (float v0))
      (aset vec (+ off 7)  (float u1))
      (aset vec (+ off 8)  (float v1))
      (aset vec (+ off 9)  (if r (float r) 1.0))
      (aset vec (+ off 10) (if g (float g) 1.0))
      (aset vec (+ off 11) (if b (float b) 1.0))
      (aset vec (+ off 12) (if a (float a) 1.0))
      (aset vec (+ off 13) (if rot (float rot) 0.0)))
    (setf (egfx-game-batch-count batch) next)))

(defun egfx-game-draw-rect (batch x y w h r g b &optional a rot)
  "Append a solid colored rectangle (using built-in white texture 0) into BATCH."
  (egfx-game-draw-sprite batch 0 x y w h 0.0 0.0 1.0 1.0 r g b (or a 1.0) (or rot 0.0)))

;; ---------------------------------------------------------------------------
;; Built-in 5x7 Pixel Bitmap Font (ASCII 32..95 + `×' + `·')
;; ---------------------------------------------------------------------------

(defconst egfx-game--font-5x7
  (vector
   [0  0  0  0  0  0  0]   ; 32 ' '
   [4  4  4  4  4  0  4]   ; 33 '!'
   [10 10 10 0  0  0  0]   ; 34 '"'
   [10 10 31 10 31 10 10]  ; 35 '#'
   [4  15 20 14 5  30 4]   ; 36 '$'
   [24 25 2  4  8  19 3]   ; 37 '%'
   [12 18 20 8  21 18 13]  ; 38 '&'
   [4  4  8  0  0  0  0]   ; 39 '\''
   [2  4  8  8  8  4  2]   ; 40 '('
   [8  4  2  2  2  4  8]   ; 41 ')'
   [0  4  21 14 21 4  0]   ; 42 '*'
   [0  4  4  31 4  4  0]   ; 43 '+'
   [0  0  0  0  6  4  8]   ; 44 ','
   [0  0  0  31 0  0  0]   ; 45 '-'
   [0  0  0  0  0  6  6]   ; 46 '.'
   [0  1  2  4  8  16 0]   ; 47 '/'
   [14 17 19 21 25 17 14]  ; 48 '0'
   [4  12 4  4  4  4  14]  ; 49 '1'
   [14 17 1  2  4  8  31]  ; 50 '2'
   [31 2  4  2  1  17 14]  ; 51 '3'
   [2  6  10 18 31 2  2]   ; 52 '4'
   [31 16 30 1  1  17 14]  ; 53 '5'
   [6  8  16 30 17 17 14]  ; 54 '6'
   [31 1  2  4  8  8  8]   ; 55 '7'
   [14 17 17 14 17 17 14]  ; 56 '8'
   [14 17 17 15 1  2  12]  ; 57 '9'
   [0  6  6  0  6  6  0]   ; 58 ':'
   [0  6  6  0  6  4  8]   ; 59 ';'
   [2  4  8  16 8  4  2]   ; 60 '<'
   [0  0  31 0  31 0  0]   ; 61 '='
   [8  4  2  1  2  4  8]   ; 62 '>'
   [14 17 1  2  4  0  4]   ; 63 '?'
   [14 17 1  13 21 21 14]  ; 64 '@'
   [14 17 17 31 17 17 17]  ; 65 'A'
   [30 17 17 30 17 17 30]  ; 66 'B'
   [14 17 16 16 16 17 14]  ; 67 'C'
   [28 18 17 17 17 18 28]  ; 68 'D'
   [31 16 16 30 16 16 31]  ; 69 'E'
   [31 16 16 30 16 16 16]  ; 70 'F'
   [14 17 16 23 17 17 15]  ; 71 'G'
   [17 17 17 31 17 17 17]  ; 72 'H'
   [14 4  4  4  4  4  14]  ; 73 'I'
   [7  2  2  2  2  18 12]  ; 74 'J'
   [17 18 20 24 20 18 17]  ; 75 'K'
   [16 16 16 16 16 16 31]  ; 76 'L'
   [17 27 21 21 17 17 17]  ; 77 'M'
   [17 17 25 21 19 17 17]  ; 78 'N'
   [14 17 17 17 17 17 14]  ; 79 'O'
   [30 17 17 30 16 16 16]  ; 80 'P'
   [14 17 17 17 21 18 13]  ; 81 'Q'
   [30 17 17 30 20 18 17]  ; 82 'R'
   [15 16 16 14 1  1  30]  ; 83 'S'
   [31 4  4  4  4  4  4]   ; 84 'T'
   [17 17 17 17 17 17 14]  ; 85 'U'
   [17 17 17 17 17 10 4]   ; 86 'V'
   [17 17 17 21 21 27 17]  ; 87 'W'
   [17 17 10 4  10 17 17]  ; 88 'X'
   [17 17 10 4  4  4  4]   ; 89 'Y'
   [31 1  2  4  8  16 31]  ; 90 'Z'
   [14 8  8  8  8  8  14]  ; 91 '['
   [0  16 8  4  2  1  0]   ; 92 '\\'
   [14 2  2  2  2  2  14]  ; 93 ']'
   [4  10 17 0  0  0  0]   ; 94 '^'
   [0  0  0  0  0  0  31]) ; 95 '_'
  "Compact 5x7 pixel bitmap font covering ASCII 32..95 (bit 4 = leftmost col).")

(defconst egfx-game--font-glyph-times [0 17 10 4 10 17 0]
  "5x7 bitmap glyph for multiplication sign `×'.")

(defconst egfx-game--font-glyph-dot [0 0 0 4 0 0 0]
  "5x7 bitmap glyph for middle dot `·'.")

(defun egfx-game--font-glyph (ch)
  "Return 7-row bitmap vector for character CH, folding lowercase to uppercase."
  (let ((c (if (and (<= ?a ch) (<= ch ?z)) (- ch 32) ch)))
    (cond
     ((and (<= 32 c) (<= c 95))
      (aref egfx-game--font-5x7 (- c 32)))
     ((eq ch ?×) egfx-game--font-glyph-times)
     ((eq ch ?·) egfx-game--font-glyph-dot)
     (t nil))))

(defun egfx-game--draw-glyph-rows (batch glyph gx gy sc r g b a)
  "Emit horizontally merged pixel runs for 5x7 GLYPH at (GX, GY) into BATCH."
  (let ((row 0))
    (while (< row 7)
      (let ((bits (aref glyph row)))
        (when (> bits 0)
          (let ((py (+ gy (* row sc)))
                (col 0))
            (while (< col 5)
              (if (/= (logand bits (ash 1 (- 4 col))) 0)
                  (let ((run-start col))
                    (setq col (1+ col))
                    (while (and (< col 5)
                                (/= (logand bits (ash 1 (- 4 col))) 0))
                      (setq col (1+ col)))
                    (egfx-game-draw-rect
                     batch
                     (+ gx (* run-start sc)) py
                     (* (- col run-start) sc) sc
                     r g b a))
                (setq col (1+ col)))))))
      (setq row (1+ row)))))

(defun egfx-game--draw-text-line (batch text start end x y sc r g b a align shadow)
  "Render slice TEXT[START..END) into BATCH using 5x7 bitmap font."
  (let* ((len (- end start))
         (adv (* 6.0 sc))
         (line-w (if (> len 0) (- (* len adv) sc) 0.0))
         (sx (pcase align
               ('center (- (float x) (* 0.5 line-w)))
               ('right  (- (float x) line-w))
               (_       (float x))))
         (sy (float y)))
    (when (> len 0)
      (when shadow
        (let ((i start)
              (gx (+ sx sc))
              (gy (+ sy sc))
              (sa (* (float a) 0.72)))
          (while (< i end)
            (when-let* ((glyph (egfx-game--font-glyph (aref text i))))
              (egfx-game--draw-glyph-rows batch glyph gx gy sc 0.04 0.06 0.12 sa))
            (setq gx (+ gx adv)
                  i (1+ i)))))
      (let ((i start)
            (gx sx)
            (fr (float r))
            (fg (float g))
            (fb (float b))
            (fa (float a)))
        (while (< i end)
          (when-let* ((glyph (egfx-game--font-glyph (aref text i))))
            (egfx-game--draw-glyph-rows batch glyph gx sy sc fr fg fb fa))
          (setq gx (+ gx adv)
                i (1+ i)))))
    line-w))

(cl-defun egfx-game-draw-text
    (batch text x y &key (scale 1.0) (r 1.0) (g 1.0) (b 1.0) (a 1.0)
           (align 'left) (shadow nil))
  "Draw crisp pixel bitmap TEXT at (X, Y) into zero-GC sprite BATCH.
Supports ASCII 32..95 (lowercase folded to uppercase) plus `×' and `·'.
SCALE multiplies 1px dot size (cell advance 6x8 * SCALE); ALIGN is `left',
`center', or `right'; SHADOW adds a 1px drop shadow.  Returns max line width."
  (let* ((s (if (stringp text) text (format "%s" (or text ""))))
         (n (length s))
         (sc (float (max 0.25 scale)))
         (line-step (* 8.0 sc))
         (cy (float y))
         (pos 0)
         (max-w 0.0))
    (while (<= pos n)
      (let ((nl pos))
        (while (and (< nl n) (/= (aref s nl) ?\n))
          (setq nl (1+ nl)))
        (let ((w (egfx-game--draw-text-line
                  batch s pos nl x cy sc r g b a align shadow)))
          (when (> w max-w) (setq max-w w)))
        (setq pos (1+ nl)
              cy (+ cy line-step))))
    max-w))

(defun egfx-game-draw-tile (batch atlas index x y &optional w h flip-x flip-y r g b a)
  "Append tile INDEX from ATLAS at (X, Y) into BATCH with zero UV allocations."
  (let* ((tbl (egfx-game-atlas-uv-table atlas))
         (base (* index 4))
         (dw (or w (egfx-game-atlas-tile-w atlas)))
         (dh (or h (egfx-game-atlas-tile-h atlas)))
         (tid (egfx-game-atlas-tex-id atlas)))
    (if (and tbl (>= index 0) (< (+ base 3) (length tbl)))
        (let ((u0 (aref tbl base))
              (v0 (aref tbl (+ base 1)))
              (u1 (aref tbl (+ base 2)))
              (v1 (aref tbl (+ base 3))))
          (egfx-game-draw-sprite batch tid x y dw dh
                                 (if flip-x u1 u0)
                                 (if flip-y v1 v0)
                                 (if flip-x u0 u1)
                                 (if flip-y v0 v1)
                                 r g b a 0.0))
      (let ((uv (egfx-game-atlas-uv atlas index flip-x flip-y)))
        (egfx-game-draw-sprite batch tid x y dw dh
                               (nth 0 uv) (nth 1 uv) (nth 2 uv) (nth 3 uv)
                               r g b a 0.0)))))

(defun egfx-game-draw-tilemap (batch tmap atlas &optional cam layer-name)
  "Draw visible cells of TMAP using ATLAS into BATCH.
Optional CAM culls off-screen cells; optional LAYER-NAME picks a single layer."
  (let* ((tw (float (egfx-game-tilemap-tile-w tmap)))
         (th (float (egfx-game-tilemap-tile-h tmap)))
         (mw (egfx-game-tilemap-width tmap))
         (mh (egfx-game-tilemap-height tmap))
         (tx0 (if cam (max 0 (1- (floor (/ (egfx-game-camera-x cam) tw)))) 0))
         (ty0 (if cam (max 0 (1- (floor (/ (egfx-game-camera-y cam) th)))) 0))
         (tx1 (if cam (min (1- mw) (+ tx0 2 (ceiling (/ (egfx-game-camera-view-w cam) tw)))) (1- mw)))
         (ty1 (if cam (min (1- mh) (+ ty0 2 (ceiling (/ (egfx-game-camera-view-h cam) th)))) (1- mh))))
    (dolist (layer (egfx-game-tilemap-layers tmap))
      (when (and (plist-get layer :visible)
                 (or (null layer-name) (equal (plist-get layer :name) layer-name)))
        (let ((vec (plist-get layer :data))
              (ty ty0))
          (while (<= ty ty1)
            (let ((tx tx0)
                  (row-off (* ty mw))
                  (py (* ty th)))
              (while (<= tx tx1)
                (let* ((raw (aref vec (+ tx row-off)))
                       (gid (logand raw egfx-game--tiled-gid-mask)))
                  (when (> gid 0)
                    (egfx-game-draw-tile
                     batch atlas (1- gid)
                     (* tx tw) py tw th
                     (/= (logand raw egfx-game--tiled-flip-h) 0)
                     (/= (logand raw egfx-game--tiled-flip-v) 0))))
                (setq tx (1+ tx))))
            (setq ty (1+ ty))))))))

(defun egfx-game-draw-particles (batch pool)
  "Draw all live particles in fixed-capacity POOL into BATCH with zero allocs."
  (let ((vec (egfx-game-particles-data pool))
        (cnt (egfx-game-particles-count pool))
        (stride egfx-game--particle-stride)
        (i 0))
    (while (< i cnt)
      (let* ((off (* i stride))
             (life (aref vec (+ off 4)))
             (max-life (max 0.001 (aref vec (+ off 5))))
             (frac (max 0.0 (min 1.0 (/ life max-life))))
             (sz (* (aref vec (+ off 6)) (+ 0.35 (* 0.65 frac)))))
        (egfx-game-draw-rect batch
                             (- (aref vec off) (* 0.5 sz))
                             (- (aref vec (+ off 1)) (* 0.5 sz))
                             sz sz
                             (aref vec (+ off 7))
                             (aref vec (+ off 8))
                             (aref vec (+ off 9))
                             frac))
      (setq i (1+ i)))))

(defun egfx-game-flush-frame (canvas batch cam)
  "Write camera header into BATCH's reusable vector and submit to CANVAS."
  (let ((vec (egfx-game-batch-buf batch))
        (n (egfx-game-batch-count batch)))
    (aset vec 0 (egfx-game-batch-clear-r batch))
    (aset vec 1 (egfx-game-batch-clear-g batch))
    (aset vec 2 (egfx-game-batch-clear-b batch))
    (aset vec 3 (+ (egfx-game-camera-x cam) (egfx-game-camera-shake-ox cam)))
    (aset vec 4 (+ (egfx-game-camera-y cam) (egfx-game-camera-shake-oy cam)))
    (aset vec 5 (egfx-game-camera-zoom cam))
    (aset vec 6 (egfx-game-camera-view-w cam))
    (aset vec 7 (egfx-game-camera-view-h cam))
    (unless (fboundp 'egfx-wgpu-sprite-frame)
      (require 'egfx-wgpu))
    (egfx-wgpu-sprite-frame canvas vec n)))

(provide 'egfx-game-draw)
;;; egfx-game-draw.el ends here
