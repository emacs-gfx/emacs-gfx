;;; egfx-input.el --- Internal zero-polling OS pipe wakeup and event dispatch -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Delivers native pointer, scroll wheel, trackpad pinch, and physical key
;; events into Emacs Lisp with < 1 ms latency via Emacs 28+ `make-pipe-process'
;; + `open_channel' (zero idle CPU and zero polling timers), with automatic
;; timer fallback only when `open_channel' is unavailable.

;;; Code:

(require 'cl-lib)
(require 'egfx-core)

(declare-function egfx--native-set-event-channel "egfx-core" (pipe-process))
(declare-function egfx--native-surface-poll-events "egfx-core" (handle))

(defvar egfx--event-pipe-process nil
  "Pipe process registered via `open_channel' for <1ms native event wakeup.")

(defvar egfx--event-timer nil
  "Fallback polling timer used only when OS pipe wakeup is unavailable.")

(defconst egfx--builtin-input-types
  '(pointer-move pointer-down pointer-up pointer-leave wheel pinch
                 key-down key-up focus-in focus-out
                 gamepad-connected gamepad-disconnected
                 gamepad-button-down gamepad-button-up gamepad-axis)
  "Built-in OS input event types normalized from C.")

(defconst egfx--hid-key-names
  '((4 . a) (5 . b) (6 . c) (7 . d) (8 . e) (9 . f) (10 . g) (11 . h)
    (12 . i) (13 . j) (14 . k) (15 . l) (16 . m) (17 . n) (18 . o) (19 . p)
    (20 . q) (21 . r) (22 . s) (23 . t) (24 . u) (25 . v) (26 . w) (27 . x)
    (28 . y) (29 . z)
    (30 . \1) (31 . \2) (32 . \3) (33 . \4) (34 . \5)
    (35 . \6) (36 . \7) (37 . \8) (38 . \9) (39 . \0)
    (40 . return) (41 . escape) (42 . backspace) (43 . tab) (44 . space)
    (45 . minus) (46 . equal) (47 . lbracket) (48 . rbracket) (49 . backslash)
    (51 . semicolon) (52 . apostrophe) (53 . grave)
    (54 . comma) (55 . period) (56 . slash)
    (58 . f1) (59 . f2) (60 . f3) (61 . f4) (62 . f5) (63 . f6)
    (64 . f7) (65 . f8) (66 . f9) (67 . f10) (68 . f11) (69 . f12)
    (73 . insert) (74 . home) (75 . pageup) (76 . delete)
    (77 . end) (78 . pagedown)
    (79 . right) (80 . left) (81 . down) (82 . up)
    (224 . lctrl) (225 . lshift) (226 . lalt) (227 . lsuper)
    (228 . rctrl) (229 . rshift) (230 . ralt) (231 . rsuper))
  "Mapping from canonical USB HID Usage Page 0x07 scancodes to key symbols.")

(defconst egfx--hid-name-to-code
  (let ((ht (make-hash-table :test #'eq :size (length egfx--hid-key-names))))
    (dolist (pair egfx--hid-key-names)
      (puthash (cdr pair) (car pair) ht))
    ht)
  "Reverse lookup table mapping canonical USB HID key symbols to integer codes.")

(defun egfx-hid-key-name (code)
  "Return canonical USB HID key symbol for integer CODE, or nil if unknown."
  (cdr (assq code egfx--hid-key-names)))

(defun egfx-hid-code (key-sym)
  "Return canonical USB HID Usage Page 0x07 scancode for KEY-SYM, or nil.
KEY-SYM is a canonical key symbol such as `a', `\\1', `minus', `up', or
`lshift'.  A 1-character string is also accepted and normalized to a symbol."
  (let ((sym (cond
              ((symbolp key-sym) key-sym)
              ((and (stringp key-sym) (= (length key-sym) 1))
               (intern (downcase key-sym)))
              (t nil))))
    (and sym (gethash sym egfx--hid-name-to-code))))

(defun egfx--decode-modifiers (mask)
  "Decode C modifier bitmask MASK into a list of modifier symbols."
  (let ((mods nil))
    (when (/= (logand mask 1) 0) (push 'shift mods))
    (when (/= (logand mask 2) 0) (push 'control mods))
    (when (/= (logand mask 4) 0) (push 'meta mods))
    (when (/= (logand mask 8) 0) (push 'super mods))
    (nreverse mods)))

(defun egfx--decode-phase (code)
  "Decode C event phase integer CODE into a symbol."
  (pcase code
    (1 'begin)
    (2 'changed)
    (3 'end)
    (_ nil)))

(defun egfx--normalize-event (raw)
  "Normalize a raw event plist RAW returned by `egfx--native-surface-poll-events'."
  (let ((type (plist-get raw :type)))
    (if (not (memq type egfx--builtin-input-types))
        raw
      (let* ((mods (egfx--decode-modifiers (or (plist-get raw :modifiers) 0)))
             (phase (egfx--decode-phase (or (plist-get raw :phase) 0)))
             (code (or (plist-get raw :code) 0))
             (ev (list :type type
                       :x (plist-get raw :x)
                       :y (plist-get raw :y)
                       :modifiers mods)))
        (pcase type
          ('pointer-move
           (append ev (list :dx (float (or (plist-get raw :dx) 0.0))
                            :dy (float (or (plist-get raw :dy) 0.0))
                            :button (pcase code (1 'left) (2 'middle) (3 'right) (_ nil))
                            :clicks (plist-get raw :clicks))))
          ((or 'pointer-down 'pointer-up)
           (append ev (list :button (pcase code (1 'left) (2 'middle) (3 'right) (_ nil))
                            :clicks (plist-get raw :clicks))))
          ('pointer-leave ev)
          ('wheel
           (append ev (list :dx (plist-get raw :dx)
                            :dy (plist-get raw :dy)
                            :phase phase)))
          ('pinch
           (append ev (list :scale (plist-get raw :dx)
                            :delta (plist-get raw :dy)
                            :phase phase)))
          ((or 'key-down 'key-up)
           (append ev (list :scancode code
                            :key-sym (egfx-hid-key-name code)
                            :key (plist-get raw :key)
                            :repeat (and (> (or (plist-get raw :clicks) 0) 0) t))))
          ((or 'focus-in 'focus-out) ev)
          ('gamepad-connected
           (list :type type
                 :pad (or (plist-get raw :clicks) 0)
                 :name (or (plist-get raw :key) "Gamepad")))
          ('gamepad-disconnected
           (list :type type
                 :pad (or (plist-get raw :clicks) 0)))
          ((or 'gamepad-button-down 'gamepad-button-up)
           (list :type type
                 :pad (or (plist-get raw :clicks) 0)
                 :code code
                 :button (egfx--decode-gamepad-button code)
                 :value (float (or (plist-get raw :x)
                                   (if (eq type 'gamepad-button-down) 1.0 0.0)))))
          ('gamepad-axis
           (list :type type
                 :pad (or (plist-get raw :clicks) 0)
                 :code code
                 :axis (egfx--decode-gamepad-axis code)
                 :value (float (or (plist-get raw :x) 0.0))))
          (_ ev))))))

(defun egfx--surface-listens-events-p (surface)
  "Return non-nil when live native SURFACE may receive OS events."
  (and (egfx-surface-live-p surface)
       (egfx--native-backend-p (egfx-surface-backend surface))
       (egfx-surface-native-handle surface)
       (or (not (eq (or (egfx-surface-pointer-mode surface) 'pass-through)
                    'pass-through))
           (eq (egfx-surface-keyboard-mode surface) 'raw)
           (and (functionp (egfx-surface-on-event surface))
                (or (eq (egfx-surface-backend surface) 'native-container)
                    (not (memq (egfx-surface-provider surface) '(egfx-2d pixels))))))))

(defun egfx--any-interactive-surface-p ()
  "Return non-nil when at least one live native surface expects events."
  (cl-some #'egfx--surface-listens-events-p egfx--surfaces))

(defun egfx--poll-all-events ()
  "Drain queued native events across all live surfaces."
  (if (not (egfx--any-interactive-surface-p))
      (egfx--input-update-timer)
    (dolist (s (copy-sequence egfx--surfaces))
      (when (and (egfx--surface-listens-events-p s)
                 (fboundp 'egfx--native-surface-poll-events))
        (let ((batches 0)
              (more t))
          (while (and more (< batches 16) (egfx--surface-listens-events-p s))
            (setq batches (1+ batches))
            (let* ((handle (egfx-surface-native-handle s))
                   (raw-events (and handle
                                    (ignore-errors
                                      (egfx--native-surface-poll-events handle))))
                   (count (length raw-events))
                   (cb (egfx-surface-on-event s)))
              (dolist (raw raw-events)
                (when (egfx-surface-live-p s)
                  (let ((ev (egfx--normalize-event raw)))
                    (when (functionp cb)
                      (condition-case err
                          (funcall cb s ev)
                        (error
                         (when (functionp (egfx-surface-on-error s))
                           (ignore-errors (funcall (egfx-surface-on-error s) s err)))))))))
              (setq more (>= count 64)))))))))

(defun egfx--event-pipe-filter (_proc _chunk)
  "Wake immediately when C writes a byte to the `open_channel' pipe."
  (egfx--poll-all-events))

(defun egfx--stop-event-pipe ()
  "Detach and delete the OS event pipe process if active."
  (when (fboundp 'egfx--native-set-event-channel)
    (ignore-errors (egfx--native-set-event-channel nil)))
  (when egfx--event-pipe-process
    (when (process-live-p egfx--event-pipe-process)
      (ignore-errors (delete-process egfx--event-pipe-process)))
    (setq egfx--event-pipe-process nil)))

(defun egfx--ensure-event-pipe ()
  "Ensure the zero-polling `open_channel' event pipe is active."
  (cond
   ((and egfx--event-pipe-process (process-live-p egfx--event-pipe-process))
    t)
   ((and (not noninteractive)
         (fboundp 'make-pipe-process)
         (fboundp 'egfx--native-set-event-channel))
    (egfx--stop-event-pipe)
    (let ((proc (ignore-errors
                  (make-pipe-process
                   :name "egfx-events"
                   :noquery t
                   :coding 'binary
                   :filter #'egfx--event-pipe-filter
                   :sentinel #'ignore))))
      (if (and proc (ignore-errors (egfx--native-set-event-channel proc)))
          (progn
            (setq egfx--event-pipe-process proc)
            t)
        (when (and proc (process-live-p proc))
          (ignore-errors (delete-process proc)))
        nil)))
   (t nil)))

(defun egfx--input-update-timer ()
  "Ensure the optimal event delivery channel (OS pipe or fallback timer) is active."
  (if (egfx--any-interactive-surface-p)
      (if (egfx--ensure-event-pipe)
          (when egfx--event-timer
            (cancel-timer egfx--event-timer)
            (setq egfx--event-timer nil))
        (unless egfx--event-timer
          (setq egfx--event-timer
                (run-at-time egfx--event-poll-interval
                             (max 0.008 egfx--event-poll-interval)
                             #'egfx--poll-all-events))))
    (egfx--stop-event-pipe)
    (when egfx--event-timer
      (cancel-timer egfx--event-timer)
      (setq egfx--event-timer nil))))

(provide 'egfx-input)
;;; egfx-input.el ends here
