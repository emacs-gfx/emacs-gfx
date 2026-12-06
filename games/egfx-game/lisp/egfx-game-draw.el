;;; egfx-game-draw.el --- Fast 2D GPU sprite batch builder for egfx-game -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Accumulates 2D sprites, rectangles, tiles, HUD bars, and particles into a
;; flat float vector and flushes them in one zero-copy `egfx-wgpu-sprite-frame'
;; call per frame (16,384 instanced quads/frame at 60 FPS).

;;; Code:

(require 'cl-lib)
(require 'egfx-game-assets)
(require 'egfx-game-world)

(declare-function egfx-wgpu-sprite-frame "egfx-wgpu" (canvas vec &optional sprite-count))

(defconst egfx-game--batch-init-cap 256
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
  "Draw all live particles in POOL into BATCH."
  (dolist (p (egfx-game-particles-items pool))
    (let* ((frac (max 0.0 (min 1.0 (/ (egfx-game-particle-life p)
                                      (max 0.001 (egfx-game-particle-max-life p))))))
           (sz (* (egfx-game-particle-size p) (+ 0.35 (* 0.65 frac)))))
      (egfx-game-draw-rect batch
                           (- (egfx-game-particle-x p) (* 0.5 sz))
                           (- (egfx-game-particle-y p) (* 0.5 sz))
                           sz sz
                           (egfx-game-particle-r p)
                           (egfx-game-particle-g p)
                           (egfx-game-particle-b p)
                           frac))))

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
