;;; egfx-game-input.el --- Unified frame-edge keyboard & gamepad action input -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Maps canonical USB HID physical keys (`EGFX_KEY_*') and native Gamepad
;; buttons/axes (`EGFX_GP_BTN_*') to semantic game actions (`left', `right',
;; `up', `down', `jump', `fire', `dash', `pause') with deterministic per-tick
;; `held', `pressed', and `released' edge queries.

;;; Code:

(require 'cl-lib)
(require 'egfx)
(require 'egfx-game-keys)

(egfx-game-keys-register
 'game
 :title "2D 动作"
 :actions '((left     "向左移动"   left)
            (right    "向右移动"   right)
            (up       "向上"       up)
            (down     "向下"       down)
            (jump     "跳跃"       space)
            (jump-alt "跳跃（备选）" up)
            (fire     "互动 / 攻击" z)
            (dash     "冲刺"       lshift)
            (pause    "暂停"       p)))

(defconst egfx-game--gp-buttons
  '((gp-south . 0) (gp-east . 1) (gp-west . 2) (gp-north . 3)
    (gp-l1 . 4) (gp-r1 . 5) (gp-l2 . 6) (gp-r2 . 7)
    (gp-select . 8) (gp-start . 9) (gp-l3 . 10) (gp-r3 . 11)
    (gp-up . 12) (gp-down . 13) (gp-left . 14) (gp-right . 15))
  "Canonical Standard Gamepad button codes matching `egfx_abi.h'.")

(defconst egfx-game--gp-button-names
  '((south . 0) (east . 1) (west . 2) (north . 3)
    (l1 . 4) (r1 . 5) (l2 . 6) (r2 . 7)
    (select . 8) (start . 9) (l3 . 10) (r3 . 11)
    (dpad-up . 12) (dpad-down . 13) (dpad-left . 14) (dpad-right . 15)
    (home . 16))
  "Canonical L0 `egfx' gamepad button symbols mapped to integer codes.")

(defconst egfx-game--gp-axis-names
  '((left-x . 0) (left-y . 1) (right-x . 2) (right-y . 3)
    (l2 . 4) (r2 . 5))
  "Canonical L0 `egfx' gamepad axis symbols mapped to integer codes.")

(defcustom egfx-game-default-bindings
  '((left  . (left gp-left))
    (right . (right gp-right))
    (up    . (up gp-up))
    (down  . (down gp-down))
    (jump  . (space up z gp-south))
    (fire  . (z x gp-west gp-r2))
    (dash  . (lshift rshift gp-east gp-r1))
    (pause . (p return gp-start)))
  "Default arrow-key-first alist mapping actions to HID/gamepad symbols."
  :type '(alist :key-type symbol :value-type (repeat symbol))
  :group 'egfx-game)

(defun egfx-game--effective-bindings ()
  "Build live action bindings from `egfx-game-keys' `'game' profile + gamepad."
  (let* ((km (egfx-game-keys-get 'game))
         (g (lambda (act) (cdr (assq act km)))))
    (list (cons 'left  (delq nil (list (funcall g 'left) 'gp-left)))
          (cons 'right (delq nil (list (funcall g 'right) 'gp-right)))
          (cons 'up    (delq nil (list (funcall g 'up) 'gp-up)))
          (cons 'down  (delq nil (list (funcall g 'down) 'gp-down)))
          (cons 'jump  (delq nil (list (funcall g 'jump) (funcall g 'jump-alt) 'gp-south)))
          (cons 'fire  (delq nil (list (funcall g 'fire) 'gp-west 'gp-r2)))
          (cons 'dash  (delq nil (list (funcall g 'dash) 'gp-east 'gp-r1)))
          (cons 'pause (delq nil (list (funcall g 'pause) 'return 'gp-start))))))

(cl-defstruct (egfx-game-input (:constructor egfx-game-input--create))
  "Per-game frame-edge input state."
  (bindings (copy-tree egfx-game-default-bindings))
  (hid-down (make-hash-table :test #'eql))
  (hid-pulse (make-hash-table :test #'eql))
  (gp-down  (make-hash-table :test #'eql))
  (axes     (vector 0.0 0.0 0.0 0.0 0.0 0.0))
  (curr     (make-hash-table :test #'eq))
  (prev     (make-hash-table :test #'eq)))

(defun egfx-game-input-make (&optional bindings)
  "Create a fresh `egfx-game-input' instance with optional custom BINDINGS."
  (egfx-game-input--create
   :bindings (copy-tree (or bindings (egfx-game--effective-bindings)))))

(defun egfx-game-input-reset (inp)
  "Clear all currently held keys, gamepad buttons, and axes in INP."
  (clrhash (egfx-game-input-hid-down inp))
  (clrhash (egfx-game-input-hid-pulse inp))
  (clrhash (egfx-game-input-gp-down inp))
  (fillarray (egfx-game-input-axes inp) 0.0)
  (clrhash (egfx-game-input-curr inp))
  (clrhash (egfx-game-input-prev inp))
  inp)

(defun egfx-game--input-pulse-key (inp key-sym &optional duration)
  "Briefly hold physical KEY-SYM in INP for DURATION seconds (default 0.16).
Provides zero-friction immediate movement when Emacs holds keyboard focus and
auto-clears as soon as real raw OS key-up arrives or DURATION elapses."
  (when-let* ((code (egfx-hid-code key-sym)))
    (puthash code (+ (float-time) (float (or duration 0.16)))
             (egfx-game-input-hid-pulse inp))))

(defun egfx-game-input-feed-event (inp ev)
  "Feed a native `egfx' / `egfx-wgpu' event plist EV into INP."
  (pcase (plist-get ev :type)
    ('key
     (let ((code (or (plist-get ev :code)
                     (and (plist-get ev :key-sym)
                          (egfx-hid-code (plist-get ev :key-sym)))))
           (down (plist-get ev :down)))
       (when (integerp code)
         (remhash code (egfx-game-input-hid-pulse inp))
         (if down
             (puthash code t (egfx-game-input-hid-down inp))
           (remhash code (egfx-game-input-hid-down inp))))))
    ('key-down
     (let ((code (or (plist-get ev :scancode)
                     (plist-get ev :code)
                     (and (plist-get ev :key-sym)
                          (egfx-hid-code (plist-get ev :key-sym))))))
       (when (integerp code)
         (remhash code (egfx-game-input-hid-pulse inp))
         (puthash code t (egfx-game-input-hid-down inp)))))
    ('key-up
     (let ((code (or (plist-get ev :scancode)
                     (plist-get ev :code)
                     (and (plist-get ev :key-sym)
                          (egfx-hid-code (plist-get ev :key-sym))))))
       (when (integerp code)
         (remhash code (egfx-game-input-hid-pulse inp))
         (remhash code (egfx-game-input-hid-down inp)))))
    ('gamepad-button
     (let ((code (or (plist-get ev :code)
                     (cdr (assq (plist-get ev :button) egfx-game--gp-button-names))))
           (down (plist-get ev :down)))
       (when (integerp code)
         (if down
             (puthash code t (egfx-game-input-gp-down inp))
           (remhash code (egfx-game-input-gp-down inp))))))
    ('gamepad-button-down
     (let ((code (or (plist-get ev :code)
                     (cdr (assq (plist-get ev :button) egfx-game--gp-button-names)))))
       (when (integerp code)
         (puthash code t (egfx-game-input-gp-down inp)))))
    ('gamepad-button-up
     (let ((code (or (plist-get ev :code)
                     (cdr (assq (plist-get ev :button) egfx-game--gp-button-names)))))
       (when (integerp code)
         (remhash code (egfx-game-input-gp-down inp)))))
    ('gamepad-axis
     (let ((code (or (plist-get ev :code)
                     (cdr (assq (plist-get ev :axis) egfx-game--gp-axis-names))))
           (val (float (or (plist-get ev :value) 0.0))))
       (when (and (integerp code) (<= 0 code 5))
         (aset (egfx-game-input-axes inp) code (if (< (abs val) 0.18) 0.0 val)))))
    ((or 'focus-out 'focus-lost)
     (egfx-game-input-reset inp))))

(defun egfx-game-input-step (inp)
  "Advance INP by one fixed simulation tick, latching pressed/released edges."
  (let ((prev (egfx-game-input-prev inp))
        (curr (egfx-game-input-curr inp))
        (hids (egfx-game-input-hid-down inp))
        (pulses (egfx-game-input-hid-pulse inp))
        (gps  (egfx-game-input-gp-down inp))
        (axes (egfx-game-input-axes inp))
        (now nil))
    (when (> (hash-table-count pulses) 0)
      (setq now (float-time))
      (let ((expired nil))
        (maphash (lambda (code deadline)
                   (when (<= deadline now)
                     (push code expired)))
                 pulses)
        (dolist (code expired)
          (remhash code pulses))))
    (clrhash prev)
    (maphash (lambda (k v) (when v (puthash k t prev))) curr)
    (clrhash curr)
    (dolist (entry (egfx-game-input-bindings inp))
      (let* ((act (car entry))
             (keys (cdr entry))
             (active nil))
        (dolist (k keys)
          (unless active
            (let ((hc (egfx-hid-code k)))
              (cond
               (hc
                (when (or (gethash hc hids) (gethash hc pulses))
                  (setq active t)))
               ((assq k egfx-game--gp-buttons)
                (when (gethash (cdr (assq k egfx-game--gp-buttons)) gps)
                  (setq active t)))))))
        ;; Analog stick digital fallback for cardinal directions
        (unless active
          (pcase act
            ('left  (when (< (aref axes 0) -0.35) (setq active t)))
            ('right (when (> (aref axes 0)  0.35) (setq active t)))
            ('up    (when (< (aref axes 1) -0.35) (setq active t)))
            ('down  (when (> (aref axes 1)  0.35) (setq active t)))))
        (when active
          (puthash act t curr)))))
  inp)

(defun egfx-game-action-held-p (inp action)
  "Return non-nil if ACTION is held down during the current tick in INP."
  (and (gethash action (egfx-game-input-curr inp)) t))

(defun egfx-game-action-pressed-p (inp action)
  "Return non-nil if ACTION transitioned from up to down on this tick in INP."
  (and (gethash action (egfx-game-input-curr inp))
       (not (gethash action (egfx-game-input-prev inp)))
       t))

(defun egfx-game-action-released-p (inp action)
  "Return non-nil if ACTION transitioned from down to up on this tick in INP."
  (and (not (gethash action (egfx-game-input-curr inp)))
       (gethash action (egfx-game-input-prev inp))
       t))

(defun egfx-game-axis (inp neg-action pos-action)
  "Return analog or digital axis value in -1.0..+1.0 from INP."
  (let* ((axes (egfx-game-input-axes inp))
         (analog (cond
                  ((and (eq neg-action 'left) (eq pos-action 'right)) (aref axes 0))
                  ((and (eq neg-action 'up)   (eq pos-action 'down))  (aref axes 1))
                  (t 0.0)))
         (dig (+ (if (egfx-game-action-held-p inp pos-action) 1.0 0.0)
                 (if (egfx-game-action-held-p inp neg-action) -1.0 0.0))))
    (if (> (abs analog) 0.2) analog dig)))

(provide 'egfx-game-input)
;;; egfx-game-input.el ends here
