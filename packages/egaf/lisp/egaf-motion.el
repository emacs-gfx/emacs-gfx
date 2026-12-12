;;; egaf-motion.el --- Demand-driven 60 FPS spring & easing animator for EGAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Zero-idle-CPU 60 FPS animation scheduler for EGAF.  Drives damped spring
;; physics and cubic/expo easing transitions through `egfx-on-frame', shutting
;; down automatically once all tracks settle.

;;; Code:

(require 'cl-lib)
(require 'egfx)
(require 'egaf-style)

(cl-defstruct (egaf--anim (:constructor egaf--anim-make) (:copier nil))
  key kind value target velocity stiffness damping
  start-val start-time duration ease on-update on-done)

(cl-defstruct (egaf--motion (:constructor egaf--motion-make) (:copier nil))
  canvas
  (tracks (make-hash-table :test #'equal))
  (active nil)
  (last-time 0.0)
  on-tick)

(defun egaf--ease-eval (ease u)
  "Evaluate easing curve EASE at normalized time U in 0..1."
  (let ((x (max 0.0 (min 1.0 (float u)))))
    (pcase ease
      ('linear x)
      ('ease-in (* x x x))
      ('ease-in-out
       (if (< x 0.5)
           (* 4.0 x x x)
         (- 1.0 (/ (expt (+ (* -2.0 x) 2.0) 3.0) 2.0))))
      ('ease-out-expo
       (if (>= x 1.0) 1.0 (- 1.0 (expt 2.0 (* -10.0 x)))))
      (_ (- 1.0 (expt (- 1.0 x) 3.0))))))

(defun egaf--motion-step (motion)
  "Advance all active animation tracks in MOTION by one frame."
  (let* ((now (float-time))
         (prev (egaf--motion-last-time motion))
         (dt (if (> prev 0.0) (min 0.05 (max 0.001 (- now prev))) (/ 1.0 60.0)))
         (tracks (egaf--motion-tracks motion))
         (done-keys nil)
         (updated nil))
    (setf (egaf--motion-last-time motion) now)
    (maphash
     (lambda (k tr)
       (setq updated t)
       (if (eq (egaf--anim-kind tr) 'spring)
           (let* ((x (egaf--anim-value tr))
                  (target (egaf--anim-target tr))
                  (v (egaf--anim-velocity tr))
                  (stiff (egaf--anim-stiffness tr))
                  (damp (egaf--anim-damping tr))
                  (h (* 0.5 dt)))
             (dotimes (_ 2)
               (let ((acc (- (* stiff (- target x)) (* damp v))))
                 (setq v (+ v (* acc h))
                       x (+ x (* v h)))))
             (if (and (< (abs (- target x)) 0.25)
                      (< (abs v) 0.5))
                 (progn
                   (setf (egaf--anim-value tr) target
                         (egaf--anim-velocity tr) 0.0)
                   (when (functionp (egaf--anim-on-update tr))
                     (funcall (egaf--anim-on-update tr) target))
                   (push (cons k tr) done-keys))
               (setf (egaf--anim-value tr) x
                     (egaf--anim-velocity tr) v)
               (when (functionp (egaf--anim-on-update tr))
                 (funcall (egaf--anim-on-update tr) x))))
         (let* ((dur (max 0.001 (egaf--anim-duration tr)))
                (u (min 1.0 (/ (- now (egaf--anim-start-time tr)) dur)))
                (e (egaf--ease-eval (egaf--anim-ease tr) u))
                (val (+ (egaf--anim-start-val tr)
                        (* (- (egaf--anim-target tr)
                              (egaf--anim-start-val tr))
                           e))))
           (setf (egaf--anim-value tr) val)
           (when (functionp (egaf--anim-on-update tr))
             (funcall (egaf--anim-on-update tr) val))
           (when (>= u 1.0)
             (push (cons k tr) done-keys)))))
     tracks)
    (dolist (pair done-keys)
      (remhash (car pair) tracks)
      (when (functionp (egaf--anim-on-done (cdr pair)))
        (funcall (egaf--anim-on-done (cdr pair))
                 (egaf--anim-value (cdr pair)))))
    (when (and updated (functionp (egaf--motion-on-tick motion)))
      (funcall (egaf--motion-on-tick motion)))
    (when (zerop (hash-table-count tracks))
      (egaf--motion-stop motion))))

(defun egaf--motion-ensure-running (motion)
  "Start 60 FPS frame callback for MOTION if not already active."
  (when (and (not (egaf--motion-active motion))
             (> (hash-table-count (egaf--motion-tracks motion)) 0))
    (let ((cv (egaf--motion-canvas motion)))
      (when (and cv (egfx-live-p cv))
        (setf (egaf--motion-active motion) t
              (egaf--motion-last-time motion) (float-time))
        (egfx-on-frame cv (lambda (&rest _) (egaf--motion-step motion)) 60)))))

(defun egaf--motion-stop (motion)
  "Stop MOTION's frame callback immediately (0% idle CPU)."
  (when motion
    (setf (egaf--motion-active motion) nil)
    (let ((cv (egaf--motion-canvas motion)))
      (when (and cv (egfx-live-p cv))
        (egfx-on-frame cv nil)))))

(defun egaf--motion-clear (motion)
  "Cancel all active animation tracks in MOTION and stop its frame loop."
  (when motion
    (clrhash (egaf--motion-tracks motion))
    (egaf--motion-stop motion)))

(cl-defun egaf--motion-spring (motion key from to &key
                                      (stiffness 260.0) (damping 28.0)
                                      on-update on-done)
  "Animate KEY in MOTION from FROM to TO using a damped spring."
  (let ((target (float to)))
    (if (not egaf-motion-enabled)
        (progn
          (remhash key (egaf--motion-tracks motion))
          (when (functionp on-update) (funcall on-update target))
          (when (functionp on-done) (funcall on-done target))
          (when (functionp (egaf--motion-on-tick motion))
            (funcall (egaf--motion-on-tick motion)))
          target)
      (let* ((tracks (egaf--motion-tracks motion))
             (ex (gethash key tracks))
             (cur (if ex (egaf--anim-value ex) (float from)))
             (vel (if ex (egaf--anim-velocity ex) 0.0)))
        (puthash key
                 (egaf--anim-make
                  :key key :kind 'spring
                  :value cur :target target :velocity vel
                  :stiffness (float stiffness) :damping (float damping)
                  :on-update on-update :on-done on-done)
                 tracks)
        (egaf--motion-ensure-running motion)
        cur))))

(cl-defun egaf--motion-tween (motion key from to &key
                                     (duration 0.18) (ease 'ease-out)
                                     on-update on-done)
  "Animate KEY in MOTION from FROM to TO over DURATION seconds using EASE."
  (let ((target (float to)))
    (if (or (not egaf-motion-enabled) (<= (float duration) 0.0))
        (progn
          (remhash key (egaf--motion-tracks motion))
          (when (functionp on-update) (funcall on-update target))
          (when (functionp on-done) (funcall on-done target))
          (when (functionp (egaf--motion-on-tick motion))
            (funcall (egaf--motion-on-tick motion)))
          target)
      (let* ((tracks (egaf--motion-tracks motion))
             (ex (gethash key tracks))
             (cur (if ex (egaf--anim-value ex) (float from))))
        (puthash key
                 (egaf--anim-make
                  :key key :kind 'tween
                  :value cur :start-val cur :target target
                  :start-time (float-time) :duration (float duration)
                  :ease ease
                  :on-update on-update :on-done on-done)
                 tracks)
        (egaf--motion-ensure-running motion)
        cur))))

(provide 'egaf-motion)
;;; egaf-motion.el ends here
