;;; egfx-game-world.el --- 2D Camera, AABB/Tile Collision & Particle Emitter -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Core 2D gameplay physics & presentation primitives for `egfx-game':
;; smooth follow camera with world bounds and trauma screen shake, AABB and
;; circle overlap checks, axis-separated tilemap collision resolution, and
;; a zero-allocation fixed-capacity 2D particle pool.

;;; Code:

(require 'cl-lib)
(require 'egfx-game-assets)

;; ---------------------------------------------------------------------------
;; 2D Camera with Smooth Follow & Screen Shake
;; ---------------------------------------------------------------------------

(cl-defstruct (egfx-game-camera (:constructor egfx-game-camera--create))
  "2D virtual camera with bounds clamping and trauma screen shake."
  (x 0.0) (y 0.0)
  (zoom 1.0)
  (view-w 320.0) (view-h 180.0)
  (world-w nil) (world-h nil)
  (shake-trauma 0.0)
  (shake-ox 0.0) (shake-oy 0.0))

(defun egfx-game-camera-make (view-w view-h &optional world-w world-h)
  "Create a 2D camera for viewport VIEW-W x VIEW-H and optional WORLD-W x WORLD-H."
  (egfx-game-camera--create
   :view-w (float view-w) :view-h (float view-h)
   :world-w (and world-w (float world-w))
   :world-h (and world-h (float world-h))))

(defun egfx-game-camera-shake (cam trauma)
  "Add TRAUMA (0.0..1.0) screen-shake impulse to CAM."
  (setf (egfx-game-camera-shake-trauma cam)
        (min 1.0 (+ (egfx-game-camera-shake-trauma cam) (float trauma)))))

(defun egfx-game-camera-follow (cam target-x target-y dt &optional smooth)
  "Smoothly center CAM on (TARGET-X, TARGET-Y) over step DT with SMOOTH factor."
  (let* ((vw (/ (egfx-game-camera-view-w cam) (max 0.1 (egfx-game-camera-zoom cam))))
         (vh (/ (egfx-game-camera-view-h cam) (max 0.1 (egfx-game-camera-zoom cam))))
         (want-x (- target-x (* 0.5 vw)))
         (want-y (- target-y (* 0.5 vh)))
         (k (min 1.0 (* (float (or smooth 8.0)) (float dt))))
         (nx (+ (egfx-game-camera-x cam) (* (- want-x (egfx-game-camera-x cam)) k)))
         (ny (+ (egfx-game-camera-y cam) (* (- want-y (egfx-game-camera-y cam)) k)))
         (ww (egfx-game-camera-world-w cam))
         (wh (egfx-game-camera-world-h cam)))
    (when ww
      (setq nx (max 0.0 (min nx (max 0.0 (- ww vw))))))
    (when wh
      (setq ny (max 0.0 (min ny (max 0.0 (- wh vh))))))
    (setf (egfx-game-camera-x cam) nx
          (egfx-game-camera-y cam) ny)
    ;; Decay trauma screen shake
    (let ((tr (max 0.0 (- (egfx-game-camera-shake-trauma cam) (* 2.4 dt)))))
      (setf (egfx-game-camera-shake-trauma cam) tr)
      (if (> tr 0.01)
          (let ((amp (* tr tr 7.0)))
            (setf (egfx-game-camera-shake-ox cam) (* amp (- (/ (float (random 2001)) 1000.0) 1.0))
                  (egfx-game-camera-shake-oy cam) (* amp (- (/ (float (random 2001)) 1000.0) 1.0))))
        (setf (egfx-game-camera-shake-ox cam) 0.0
              (egfx-game-camera-shake-oy cam) 0.0)))
    cam))

;; ---------------------------------------------------------------------------
;; Collision Helpers (AABB, Circle, Axis-Separated Tilemap Sweep)
;; ---------------------------------------------------------------------------

(defun egfx-game-aabb-overlap-p (ax ay aw ah bx by bw bh)
  "Return non-nil if axis-aligned boxes A and B overlap."
  (and (< ax (+ bx bw))
       (> (+ ax aw) bx)
       (< ay (+ by bh))
       (> (+ ay ah) by)))

(defun egfx-game-circle-aabb-overlap-p (cx cy r bx by bw bh)
  "Return non-nil if circle (CX, CY, R) overlaps box (BX, BY, BW, BH)."
  (let* ((px (max bx (min cx (+ bx bw))))
         (py (max by (min cy (+ by bh))))
         (dx (- cx px))
         (dy (- cy py)))
    (<= (+ (* dx dx) (* dy dy)) (* r r))))

(defun egfx-game--box-hits-tilemap-p (tmap x y w h)
  "Return non-nil if box (X, Y, W, H) intersects any solid tile in TMAP."
  (let* ((tw (float (egfx-game-tilemap-tile-w tmap)))
         (th (float (egfx-game-tilemap-tile-h tmap)))
         (tx0 (floor (/ x tw)))
         (tx1 (floor (/ (- (+ x w) 0.01) tw)))
         (ty0 (floor (/ y th)))
         (ty1 (floor (/ (- (+ y h) 0.01) th)))
         (hit nil))
    (cl-loop for ty from ty0 to ty1 until hit do
             (cl-loop for tx from tx0 to tx1 until hit do
                      (when (egfx-game-tilemap-solid-p tmap tx ty)
                        (setq hit t))))
    hit))

(defun egfx-game-move-and-collide (tmap x y w h vx vy dt)
  "Move box (X, Y, W, H) by velocity (VX, VY) over DT against solid TMAP.
Returns plist with `:x', `:y', `:vx', `:vy', `:grounded', `:ceiling', `:wall'."
  (let* ((tw (float (egfx-game-tilemap-tile-w tmap)))
         (th (float (egfx-game-tilemap-tile-h tmap)))
         (nx (+ (float x) (* (float vx) dt)))
         (ny (float y))
         (nvx (float vx))
         (nvy (float vy))
         (wall nil)
         (grounded nil)
         (ceiling nil))
    ;; Resolve X axis
    (when (egfx-game--box-hits-tilemap-p tmap nx ny w h)
      (setq wall t)
      (if (> nvx 0.0)
          (let ((tx (floor (/ (- (+ nx w) 0.01) tw))))
            (setq nx (- (* tx tw) w)))
        (let ((tx (floor (/ nx tw))))
          (setq nx (* (1+ tx) tw))))
      (setq nvx 0.0))
    ;; Resolve Y axis
    (setq ny (+ ny (* nvy dt)))
    (when (egfx-game--box-hits-tilemap-p tmap nx ny w h)
      (if (> nvy 0.0)
          (let ((ty (floor (/ (- (+ ny h) 0.01) th))))
            (setq ny (- (* ty th) h)
                  grounded t))
        (let ((ty (floor (/ ny th))))
          (setq ny (* (1+ ty) th)
                ceiling t)))
      (setq nvy 0.0))
    (list :x nx :y ny :vx nvx :vy nvy
          :grounded grounded :ceiling ceiling :wall wall)))

;; ---------------------------------------------------------------------------
;; Zero-Allocation Fixed-Capacity 2D Particle Pool
;; ---------------------------------------------------------------------------

(defconst egfx-game--particle-stride 11
  "Number of floats per slot: x y vx vy life max-life size r g b gravity.")

(cl-defstruct (egfx-game-particles (:constructor egfx-game-particles--create))
  "Pre-allocated fixed-capacity 2D particle pool with zero per-frame allocations."
  (capacity 128)
  (count 0)
  (cursor 0)
  (data nil))

(defun egfx-game--particle-write (pool x y vx vy life size r g b gravity)
  "Write one particle in-place into POOL, recycling oldest slot when full."
  (let* ((cap (egfx-game-particles-capacity pool))
         (cnt (egfx-game-particles-count pool))
         (slot (if (< cnt cap)
                   (progn
                     (setf (egfx-game-particles-count pool) (1+ cnt))
                     cnt)
                 (let ((cur (mod (egfx-game-particles-cursor pool) cap)))
                   (setf (egfx-game-particles-cursor pool) (mod (1+ cur) cap))
                   cur)))
         (vec (egfx-game-particles-data pool))
         (off (* slot egfx-game--particle-stride))
         (lf (float life)))
    (aset vec off        (float x))
    (aset vec (+ off 1)  (float y))
    (aset vec (+ off 2)  (float vx))
    (aset vec (+ off 3)  (float vy))
    (aset vec (+ off 4)  lf)
    (aset vec (+ off 5)  lf)
    (aset vec (+ off 6)  (float size))
    (aset vec (+ off 7)  (float r))
    (aset vec (+ off 8)  (float g))
    (aset vec (+ off 9)  (float b))
    (aset vec (+ off 10) (float gravity))))

(cl-defun egfx-game-particles-make (&key (capacity 128) (items nil))
  "Create a fixed-capacity 2D particle pool holding up to CAPACITY live particles."
  (let* ((cap (max 1 (or capacity 128)))
         (pool (egfx-game-particles--create
                :capacity cap
                :count 0
                :cursor 0
                :data (make-vector (* cap egfx-game--particle-stride) 0.0))))
    (dolist (it items)
      (when (listp it)
        (egfx-game--particle-write
         pool
         (or (plist-get it :x) 0.0)
         (or (plist-get it :y) 0.0)
         (or (plist-get it :vx) 0.0)
         (or (plist-get it :vy) 0.0)
         (or (plist-get it :life) 0.4)
         (or (plist-get it :size) 3.0)
         (or (plist-get it :r) 1.0)
         (or (plist-get it :g) 1.0)
         (or (plist-get it :b) 1.0)
         (or (plist-get it :gravity) 0.0))))
    pool))

(cl-defun egfx-game-particles-burst
    (pool x y &key (count 10) (speed 65.0) (life 0.45) (size 3.0)
          (color '(1.0 0.85 0.3)) (gravity 180.0))
  "Emit COUNT radial burst particles at (X, Y) inside fixed POOL."
  (let ((cr (float (nth 0 color)))
        (cg (float (nth 1 color)))
        (cb (float (nth 2 color)))
        (fx (float x))
        (fy (float y))
        (fspd (float speed))
        (flf (float life))
        (fsz (float size))
        (fgr (float gravity)))
    (dotimes (_ count)
      (let* ((ang (/ (float (random 6283)) 1000.0))
             (spd (* fspd (+ 0.35 (* 0.65 (/ (float (random 1000)) 1000.0)))))
             (lf (* flf (+ 0.65 (* 0.5 (/ (float (random 1000)) 1000.0))))))
        (egfx-game--particle-write
         pool fx fy (* (cos ang) spd) (* (sin ang) spd) lf fsz cr cg cb fgr)))))

(defun egfx-game-particles-update (pool dt)
  "Advance all particles in POOL by DT seconds in-place, pruning expired ones.
Performs zero cons/struct/vector allocations and returns active particle count."
  (let ((vec (egfx-game-particles-data pool))
        (cnt (egfx-game-particles-count pool))
        (fdt (float dt))
        (stride egfx-game--particle-stride)
        (i 0))
    (while (< i cnt)
      (let* ((off (* i stride))
             (nl (- (aref vec (+ off 4)) fdt)))
        (if (> nl 0.0)
            (let* ((vx (aref vec (+ off 2)))
                   (vy (+ (aref vec (+ off 3)) (* (aref vec (+ off 10)) fdt))))
              (aset vec (+ off 4) nl)
              (aset vec (+ off 3) vy)
              (aset vec off       (+ (aref vec off) (* vx fdt)))
              (aset vec (+ off 1) (+ (aref vec (+ off 1)) (* vy fdt)))
              (setq i (1+ i)))
          ;; Swap-with-last O(1) compaction with zero allocations.
          (setq cnt (1- cnt))
          (when (< i cnt)
            (let ((src (* cnt stride))
                  (k 0))
              (while (< k stride)
                (aset vec (+ off k) (aref vec (+ src k)))
                (setq k (1+ k))))))))
    (setf (egfx-game-particles-count pool) cnt)
    cnt))

(provide 'egfx-game-world)
;;; egfx-game-world.el ends here
