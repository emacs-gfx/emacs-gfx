;;; egfx-game-world.el --- 2D Camera, AABB/Tile Collision & Particle Emitter -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Core 2D gameplay physics & presentation primitives for `egfx-game':
;; smooth follow camera with world bounds and trauma screen shake, AABB and
;; circle overlap checks, axis-separated tilemap collision resolution, and
;; pooled 2D particles.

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
;; Lightweight 2D Particle Pool
;; ---------------------------------------------------------------------------

(cl-defstruct (egfx-game-particle (:constructor egfx-game-particle--create))
  "Single 2D particle."
  x y vx vy life max-life size r g b gravity)

(cl-defstruct (egfx-game-particles (:constructor egfx-game-particles-make))
  "Container for active 2D particles."
  (items nil))

(cl-defun egfx-game-particles-burst
    (pool x y &key (count 10) (speed 65.0) (life 0.45) (size 3.0)
          (color '(1.0 0.85 0.3)) (gravity 180.0))
  "Emit COUNT radial burst particles at (X, Y) inside POOL."
  (dotimes (_ count)
    (let* ((ang (* (/ (float (random 6283)) 1000.0)))
           (spd (* (float speed) (+ 0.35 (* 0.65 (/ (float (random 1000)) 1000.0)))))
           (lf (* (float life) (+ 0.65 (* 0.5 (/ (float (random 1000)) 1000.0))))))
      (push (egfx-game-particle--create
             :x (float x) :y (float y)
             :vx (* (cos ang) spd) :vy (* (sin ang) spd)
             :life lf :max-life lf
             :size (float size)
             :r (float (nth 0 color))
             :g (float (nth 1 color))
             :b (float (nth 2 color))
             :gravity (float gravity))
            (egfx-game-particles-items pool)))))

(defun egfx-game-particles-update (pool dt)
  "Advance all particles in POOL by DT seconds, pruning expired ones."
  (let ((kept nil))
    (dolist (p (egfx-game-particles-items pool))
      (let ((nl (- (egfx-game-particle-life p) dt)))
        (when (> nl 0.0)
          (setf (egfx-game-particle-life p) nl
                (egfx-game-particle-vy p) (+ (egfx-game-particle-vy p)
                                             (* (egfx-game-particle-gravity p) dt))
                (egfx-game-particle-x p) (+ (egfx-game-particle-x p)
                                            (* (egfx-game-particle-vx p) dt))
                (egfx-game-particle-y p) (+ (egfx-game-particle-y p)
                                            (* (egfx-game-particle-vy p) dt)))
          (push p kept))))
    (setf (egfx-game-particles-items pool) kept)
    (length kept)))

(provide 'egfx-game-world)
;;; egfx-game-world.el ends here
