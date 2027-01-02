;;; egfx-sync.el --- Internal reactive geometry sync and mount hooks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Internal geometry synchronizer keeping mounted `egfx' surfaces aligned with
;; Emacs window scrolling, resizing, buffer switching, frame deletion, and
;; floating child-frame occlusion.

;;; Code:

(require 'cl-lib)
(require 'egfx-core)
(require 'egfx-anchor)
(require 'egfx-occlusion)
(require 'egfx-input)

(declare-function egfx--native-sync-batch-begin "egfx-core" ())
(declare-function egfx--native-sync-batch-end "egfx-core" ())
(declare-function egfx--native-surface-configure "egfx-core"
                  (handle window-id title outer-x outer-y content-w content-h is-child
                          x y w h clip-x clip-y clip-w clip-h visible
                          &optional transparent opacity corner z-index
                          pointer-mode keyboard-mode pacing fps
                          bg-r bg-g bg-b bg-a holes fit-mode filter-mode
                          right-hit-inset gamepad-enabled target-vec))
(declare-function egfx--native-surface-snapshot-tiff "egfx-core" (handle width height))
(declare-function egfx--native-surface-set-focus "egfx-core" (handle &optional focused))
(declare-function egfx--native-surface-set-ime-spot "egfx-core"
                  (handle active &optional x y w h))
(declare-function egfx--native-notify-frame-focus "egfx-core" (handle &optional focused))
(declare-function egfx--native-surface-invalidate "egfx-core" (handle))
(declare-function egfx--surface-destroy "egfx-surface" (surface))

(defvar egfx--hooks-installed nil
  "Non-nil while global Emacs hooks for `egfx' sync are active.")

(defvar egfx--in-sync nil
  "Reentrancy guard during `egfx--sync'.")

(defvar egfx--sync-inhibit-depth 0
  "Current nesting depth of `egfx-with-sync-inhibited'.")

(defvar egfx--sync-dirty nil
  "Non-nil when an `egfx--sync' trigger arrived while inhibited or in-flight.")

(defvar egfx--deferred-sync-timer nil
  "Coalesced zero-delay timer syncing surfaces after minibuffer redisplay.")

(defvar egfx--post-attach-sync-timer nil
  "Coalesced short-delay timer running a follow-up sync after native attach.")

(defvar egfx--sync-batch-active nil
  "Non-nil inside `egfx--sync-pass' when lazy native batching is available.")

(defvar egfx--sync-batch-opened nil
  "Non-nil once `egfx--native-sync-batch-begin' has opened in current pass.")

(defsubst egfx--ensure-native-sync-batch ()
  "Lazily open the native `CATransaction' batch before the first configure call."
  (when (and egfx--sync-batch-active (not egfx--sync-batch-opened))
    (setq egfx--sync-batch-opened t)
    (egfx--native-sync-batch-begin)))

(defun egfx--call-with-sync-inhibited (fn)
  "Run zero-arg FN coalescing `egfx--sync' and `egfx-present-sync' in one batch."
  (let* ((outermost (= egfx--sync-inhibit-depth 0))
         (egfx--sync-inhibit-depth (1+ egfx--sync-inhibit-depth))
         (egfx--sync-batch-active
          (or egfx--sync-batch-active
              (and (fboundp 'egfx--native-sync-batch-begin)
                   (fboundp 'egfx--native-sync-batch-end))))
         (egfx--sync-batch-opened (if outermost nil egfx--sync-batch-opened)))
    (unwind-protect
        (prog1
            (funcall fn)
          (when (and outermost egfx--sync-dirty)
            (setq egfx--sync-dirty nil)
            (let ((egfx--sync-inhibit-depth 0))
              (egfx--sync))))
      (when (and outermost egfx--sync-batch-opened)
        (setq egfx--sync-batch-opened nil)
        (egfx--native-sync-batch-end)))))

(defmacro egfx-with-sync-inhibited (&rest body)
  "Execute BODY while coalescing all `egfx--sync' triggers into a single pass.
Nested calls are supported.  If any sync trigger arrives while BODY runs,
a single coalesced `egfx--sync' runs once the outermost form exits."
  (declare (indent 0) (debug t))
  `(egfx--call-with-sync-inhibited (lambda () ,@body)))

(defun egfx--clear-mirror-overlays (surface)
  "Delete any secondary-window mirror overlays belonging to SURFACE."
  (when-let* ((ovs (egfx-surface-mirror-overlays surface)))
    (dolist (ov ovs)
      (when (overlayp ov)
        (delete-overlay ov)))
    (setf (egfx-surface-mirror-overlays surface) nil)))

(defun egfx--sync-mirrors (surface geom)
  "Synchronize secondary-window mirror overlays for SURFACE at GEOM."
  (let ((policy (or (egfx-surface-multi-window surface) 'mirror))
        (extras (plist-get geom :extra-windows))
        (buf (plist-get geom :buffer))
        (beg (plist-get geom :beg))
        (end (plist-get geom :end)))
    (if (or (not (eq policy 'mirror))
            (null extras)
            (not (and buf (buffer-live-p buf) (integerp beg) (integerp end))))
        (egfx--clear-mirror-overlays surface)
      (let* ((now (float-time))
             (last (or (egfx-surface-mirror-last-time surface) 0.0))
             (w (max 1 (round (or (plist-get geom :w) (egfx-surface-width surface) 64))))
             (h (max 1 (round (or (plist-get geom :h) (egfx-surface-height surface) 64))))
             (img
              (cond
               ((and (eq (egfx-surface-backend surface) 'native-gpu)
                     (egfx-surface-native-handle surface)
                     (fboundp 'egfx--native-surface-snapshot-tiff)
                     (image-type-available-p 'tiff)
                     (or (null (egfx-surface-mirror-overlays surface))
                         (>= (- now last) 0.1)))
                (when-let* ((tiff (ignore-errors
                                    (egfx--native-surface-snapshot-tiff
                                     (egfx-surface-native-handle surface) w h))))
                  (setf (egfx-surface-mirror-last-time surface) now)
                  (create-image tiff 'tiff t :scale 1.0 :ascent 'center)))
               ((egfx-surface-last-pixels surface)
                (egfx--rgba-to-image
                 (egfx-surface-last-pixels surface)
                 (or (egfx-surface-last-pixels-w surface) w)
                 (or (egfx-surface-last-pixels-h surface) h)))
               ((when-let* ((first-ov (car (egfx-surface-mirror-overlays surface))))
                  (and (overlayp first-ov) (overlay-get first-ov 'display))))
               (t nil))))
        (egfx--clear-mirror-overlays surface)
        (when img
          (let ((new-ovs nil))
            (dolist (ew extras)
              (when (window-live-p ew)
                (let ((ov (make-overlay beg end buf)))
                  (overlay-put ov 'window ew)
                  (overlay-put ov 'display img)
                  (overlay-put ov 'priority 10)
                  (push ov new-ovs))))
            (setf (egfx-surface-mirror-overlays surface) (nreverse new-ovs))))))))

(defun egfx--top-frame (frame)
  "Return top-level ancestor Emacs frame for FRAME."
  (let ((cur frame))
    (while (and (framep cur) (frame-live-p cur) (frame-parent cur))
      (setq cur (frame-parent cur)))
    cur))

(defun egfx--surface-ime-eligible-p (surface geom)
  "Return non-nil when SURFACE's `ime-rect' should drive host OS IME placement."
  (when (and (egfx-surface-p surface)
             (egfx-surface-live-p surface)
             (egfx-surface-ime-rect surface)
             geom
             (plist-get geom :visible))
    (let* ((anchor (egfx-surface-anchor surface))
           (kind (and anchor (egfx--anchor-kind anchor)))
           (frame (or (plist-get geom :frame) (selected-frame)))
           (top (egfx--top-frame frame))
           (sel-win (selected-window))
           (sel-top (egfx--top-frame (selected-frame))))
      (and (eq top sel-top)
           (pcase kind
             ('frame
              (if (frame-parent frame)
                  (eq (frame-visible-p frame) t)
                (eq (egfx--anchor-live-buffer anchor)
                    (and (window-live-p sel-win) (window-buffer sel-win)))))
             ('custom t)
             ((or 'window 'overlay 'region)
              (eq (egfx--anchor-live-buffer anchor)
                  (and (window-live-p sel-win) (window-buffer sel-win))))
             (_ nil))))))

(defun egfx--sync-surface-ime-spot (surface &optional geom fg-cached)
  "Push or clear SURFACE's parent-frame OS IME candidate spot."
  (when (egfx-surface-p surface)
    (if (and geom
             (not (egfx-surface-occluded-p surface))
             (egfx--surface-ime-eligible-p surface geom))
        (let* ((rect (egfx-surface-ime-rect surface))
               (frame (or (plist-get geom :frame) (selected-frame)))
               (fg (or fg-cached (egfx--frame-geometry frame)))
               (tvec (nth 7 fg))
               (rel-x (if (vectorp tvec) (float (aref tvec 1)) 0.0))
               (rel-y (if (vectorp tvec) (float (aref tvec 2)) 0.0))
               (sx (float (or (plist-get geom :x) 0.0)))
               (sy (float (or (plist-get geom :y) 0.0)))
               (spot (list (+ rel-x sx (float (nth 0 rect)))
                           (+ rel-y sy (float (nth 1 rect)))
                           (max 1.0 (float (nth 2 rect)))
                           (max 1.0 (float (nth 3 rect))))))
          (unless (equal spot (egfx-surface-ime-pushed-rect surface))
            (setf (egfx-surface-ime-pushed-rect surface) spot)
            (when-let* ((h (egfx-surface-native-handle surface)))
              (when (fboundp 'egfx--native-surface-set-ime-spot)
                (ignore-errors
                  (egfx--native-surface-set-ime-spot
                   h t (nth 0 spot) (nth 1 spot) (nth 2 spot) (nth 3 spot)))))))
      (when (egfx-surface-ime-pushed-rect surface)
        (setf (egfx-surface-ime-pushed-rect surface) nil)
        (when-let* ((h (egfx-surface-native-handle surface)))
          (when (fboundp 'egfx--native-surface-set-ime-spot)
            (ignore-errors
              (egfx--native-surface-set-ime-spot h nil))))))))

(defun egfx--apply-native-hidden (surface)
  "Hide SURFACE's native GPU host without destroying or zeroing its geometry."
  (egfx--sync-surface-ime-spot surface nil)
  (unless (eq (egfx-surface-last-configure-key surface) 'hidden)
    (when-let* ((h (egfx-surface-native-handle surface)))
      (when (fboundp 'egfx--native-surface-configure)
        (egfx--ensure-native-sync-batch)
        (let* ((anc (egfx-surface-anchor surface))
               (fr (and anc (eq (egfx--anchor-kind anc) 'frame)
                        (egfx--anchor-frame anc)))
               (hide-cf (and (framep fr) (frame-live-p fr)
                             (frame-parent fr)
                             (not (eq (frame-visible-p fr) t))
                             t))
               (wid (and hide-cf (or (frame-parameter fr 'window-id)
                                     (frame-parameter fr 'outer-window-id))))
               (lw (float (max 0 (or (egfx-surface-width surface) 0))))
               (lh (float (max 0 (or (egfx-surface-height surface) 0)))))
          (when (egfx--native-surface-configure
                 h wid "" 0.0 0.0 0.0 0.0 hide-cf
                 0.0 0.0 lw lh 0.0 0.0 lw lh nil)
            (setf (egfx-surface-last-configure-key surface) 'hidden)))))))

(defun egfx--sync-one (surface)
  "Synchronize one live SURFACE against its anchor and occlusion state."
  (when (and (egfx-surface-p surface) (egfx-surface-live-p surface))
    (let* ((anchor (egfx-surface-anchor surface))
           (geom (and anchor (egfx--anchor-resolve anchor surface)))
           (want-vis (and (egfx-surface-visible surface)
                          geom
                          (plist-get geom :visible)
                          t))
           (backend (egfx-surface-backend surface)))
      (if (not want-vis)
          (progn
            (setf (egfx-surface-occlusion-holes surface) nil
                  (egfx-surface-last-geometry surface) nil)
            (egfx--sync-surface-ime-spot surface nil)
            (egfx--clear-mirror-overlays surface)
            (when (egfx--native-backend-p backend)
              (egfx--leave-full-occlusion surface)
              (egfx--apply-native-hidden surface)))
        (let* ((frame (or (plist-get geom :frame) (selected-frame)))
               (x (float (or (plist-get geom :x) 0)))
               (y (float (or (plist-get geom :y) 0)))
               (w (float (max 1 (or (plist-get geom :w) (egfx-surface-width surface) 1))))
               (h (float (max 1 (or (plist-get geom :h) (egfx-surface-height surface) 1))))
               (clip (or (plist-get geom :clip) (list x y w h)))
               (scale (float (or (ignore-errors (frame-scale-factor frame)) 1.0)))
               (occ (egfx--collect-occlusion surface geom))
               (policy (or (egfx-surface-occlusion-mode surface) egfx-occlusion-strategy))
               (full-occ (or (eq occ t)
                             (and (consp occ) (eq (car occ) :holes)
                                  (memq policy '(snapshot hide)))))
               (holes (and (not full-occ)
                           (consp occ) (eq (car occ) :holes)
                           (cadr occ)))
               (prev-w (egfx-surface-width surface))
               (prev-h (egfx-surface-height surface))
               (prev-scale (egfx-surface-scale surface))
               (resized (or (not (eql prev-w w))
                            (not (eql prev-h h))
                            (not (eql prev-scale scale)))))
          (setf (egfx-surface-width surface) w
                (egfx-surface-height surface) h
                (egfx-surface-scale surface) scale
                (egfx-surface-occlusion-holes surface) holes
                (egfx-surface-last-geometry surface) geom)
          ;; Run `on-resize' BEFORE native configure so the provider's newly
          ;; relayouted scene is already staged when `egfx_host_configure'
          ;; atomically resizes and presents in one CATransaction!
          (when resized
            (when (functionp (egfx-surface-on-resize surface))
              (ignore-errors (funcall (egfx-surface-on-resize surface) surface w h scale))))
          (when (egfx--native-backend-p backend)
            (if full-occ
                (progn
                  (egfx--enter-full-occlusion surface geom)
                  (egfx--apply-native-hidden surface))
              (egfx--leave-full-occlusion surface)
              (when-let* ((handle (egfx-surface-native-handle surface)))
                (let* ((fg (egfx--frame-geometry frame))
                       (bg (egfx--parse-color-rgba
                            (egfx-surface-background surface)
                            (if (egfx-surface-transparent surface) 0.0 1.0)))
                       (cx (float (nth 0 clip)))
                       (cy (float (nth 1 clip)))
                       (cw (float (nth 2 clip)))
                       (ch (float (nth 3 clip)))
                       (trans (and (egfx-surface-transparent surface) t))
                       (opac (float (or (egfx-surface-opacity surface) 1.0)))
                       (cr (float (or (egfx-surface-corner-radius surface) 0.0)))
                       (zi (or (egfx-surface-z-index surface) 0))
                       (pm (egfx--pointer-mode-code (or (egfx-surface-pointer-mode surface) 'pass-through)))
                       (km (egfx--keyboard-mode-code (or (egfx-surface-keyboard-mode surface) 'emacs)))
                       (pac (egfx--pacing-code (or (egfx-surface-pacing surface) 'on-demand)))
                       (fps (float (or (egfx-surface-fps surface) 60.0)))
                       (fit (egfx--fit-mode-code (or (egfx-surface-fit-mode surface) 'fill)))
                       (flt (egfx--filter-mode-code (or (egfx-surface-filter-mode surface) 'linear)))
                       (rhi (float (or (plist-get geom :right-hit-inset) 0.0)))
                       (gp-on (and (egfx-surface-gamepad-enabled surface) t))
                       (tvec (nth 7 fg))
                       (cfg-arity (cdr-safe (func-arity #'egfx--native-surface-configure)))
                       (has-35 (and tvec
                                    (or (eq cfg-arity 'many)
                                        (and (integerp cfg-arity) (>= cfg-arity 35)))))
                       (has-34 (or has-35
                                   (eq cfg-arity 'many)
                                   (and (integerp cfg-arity) (>= cfg-arity 34))))
                       (has-33 (or has-34
                                   (and (integerp cfg-arity) (>= cfg-arity 33))))
                       (has-32 (or has-33
                                   (and (integerp cfg-arity) (>= cfg-arity 32))))
                       (cfg-key (list fg x y w h cx cy cw ch
                                      trans opac cr zi pm km pac fps bg holes fit flt rhi gp-on)))
                  (unless (equal cfg-key (egfx-surface-last-configure-key surface))
                    (egfx--ensure-native-sync-batch)
                    (when (cond
                           (has-35
                            (egfx--native-surface-configure
                             handle
                             (nth 0 fg) (nth 1 fg) (nth 2 fg) (nth 3 fg)
                             (nth 4 fg) (nth 5 fg) (nth 6 fg)
                             x y w h cx cy cw ch
                             t trans opac cr zi pm km pac fps
                             (nth 0 bg) (nth 1 bg) (nth 2 bg) (nth 3 bg)
                             holes fit flt rhi gp-on tvec))
                           (has-34
                            (egfx--native-surface-configure
                             handle
                             (nth 0 fg) (nth 1 fg) (nth 2 fg) (nth 3 fg)
                             (nth 4 fg) (nth 5 fg) (nth 6 fg)
                             x y w h cx cy cw ch
                             t trans opac cr zi pm km pac fps
                             (nth 0 bg) (nth 1 bg) (nth 2 bg) (nth 3 bg)
                             holes fit flt rhi gp-on))
                           (has-33
                            (egfx--native-surface-configure
                             handle
                             (nth 0 fg) (nth 1 fg) (nth 2 fg) (nth 3 fg)
                             (nth 4 fg) (nth 5 fg) (nth 6 fg)
                             x y w h cx cy cw ch
                             t trans opac cr zi pm km pac fps
                             (nth 0 bg) (nth 1 bg) (nth 2 bg) (nth 3 bg)
                             holes fit flt rhi))
                           (has-32
                            (egfx--native-surface-configure
                             handle
                             (nth 0 fg) (nth 1 fg) (nth 2 fg) (nth 3 fg)
                             (nth 4 fg) (nth 5 fg) (nth 6 fg)
                             x y w h cx cy cw ch
                             t trans opac cr zi pm km pac fps
                             (nth 0 bg) (nth 1 bg) (nth 2 bg) (nth 3 bg)
                             holes fit flt))
                           (t
                            (egfx--native-surface-configure
                             handle
                             (nth 0 fg) (nth 1 fg) (nth 2 fg) (nth 3 fg)
                             (nth 4 fg) (nth 5 fg) (nth 6 fg)
                             x y w h cx cy cw ch
                             t trans opac cr zi pm km pac fps
                             (nth 0 bg) (nth 1 bg) (nth 2 bg) (nth 3 bg)
                             holes)))
                      (setf (egfx-surface-last-configure-key surface) cfg-key)))
                  (egfx--sync-surface-ime-spot surface geom fg)))))
          (unless (egfx--native-backend-p backend)
            (if full-occ
                (egfx--sync-surface-ime-spot surface nil)
              (egfx--sync-surface-ime-spot surface geom)))
          (egfx--sync-mirrors surface geom))))))

(defun egfx--sync-pass (target)
  "Execute one synchronization pass for TARGET (surface, buffer, window, or all)."
  (let* ((own-batch (not egfx--sync-batch-active))
         (egfx--sync-batch-active
          (or egfx--sync-batch-active
              (and (fboundp 'egfx--native-sync-batch-begin)
                   (fboundp 'egfx--native-sync-batch-end))))
         (egfx--sync-batch-opened (if own-batch nil egfx--sync-batch-opened)))
    (unwind-protect
        (cond
         ((egfx-surface-p target)
          (ignore-errors (egfx--sync-one target)))
         ((bufferp target)
          (dolist (s (copy-sequence egfx--surfaces))
            (when (eq (egfx--anchor-live-buffer (egfx-surface-anchor s)) target)
              (ignore-errors (egfx--sync-one s)))))
         ((windowp target)
          (let ((buf (and (window-live-p target) (window-buffer target)))
                (tframe (and (window-live-p target) (window-frame target))))
            (dolist (s (copy-sequence egfx--surfaces))
              (let* ((a (egfx-surface-anchor s))
                     (last-g (egfx-surface-last-geometry s)))
                (when (or (eq (and a (egfx--anchor-window a)) target)
                          (and buf (eq (egfx--anchor-live-buffer a) buf))
                          ;; Custom-rect anchors backed by hidden non-window buffers
                          ;; (e.g. persistent browser chrome or modal scrims) must
                          ;; also sync during pre-redisplay on their frame or after
                          ;; being hidden (e.g. Windows minimize/restore).
                          (and a (eq (egfx--anchor-kind a) 'custom)
                               (or (null last-g)
                                   (eq (plist-get last-g :window) target)
                                   (and tframe (eq (plist-get last-g :frame) tframe)))))
                  (ignore-errors (egfx--sync-one s)))))))
         (t
          (dolist (s (copy-sequence egfx--surfaces))
            (when (egfx-surface-anchor s)
              (ignore-errors (egfx--sync-one s))))))
      (when (and own-batch egfx--sync-batch-opened)
        (setq egfx--sync-batch-opened nil)
        (egfx--native-sync-batch-end)))))

(defun egfx--sync (&optional target)
  "Synchronize mounted internal surfaces with Emacs window geometry."
  (cond
   ((or (> egfx--sync-inhibit-depth 0) egfx--in-sync)
    (setq egfx--sync-dirty t))
   (t
    (let ((egfx--in-sync t))
      (setq egfx--sync-dirty nil)
      (egfx--sync-pass target)
      (when (and egfx--sync-dirty (<= egfx--sync-inhibit-depth 0))
        (setq egfx--sync-dirty nil)
        (egfx--sync-pass nil)
        (setq egfx--sync-dirty nil)))
    ;; Drain any pointer events queued during a modal resize drag (`track-mouse').
    (when (and (not noninteractive) (egfx--any-interactive-surface-p))
      (egfx--poll-all-events))))
  t)

(defun egfx--hook-sync-all (&rest _args)
  "Hook adapter syncing all mounted surfaces plus one post-redisplay follow-up."
  (egfx--sync)
  (when (and (not noninteractive) egfx--surfaces)
    (egfx--schedule-deferred-sync)))

(defun egfx--hook-focus-change (&rest _args)
  "Synchronize mounted surfaces and notify native hosts when frame focus changes."
  (when egfx--surfaces
    (egfx--sync)
    (when (not noninteractive)
      (egfx--schedule-deferred-sync)
      (when (fboundp 'egfx--native-notify-frame-focus)
        (let ((focused-p (and (cl-some (lambda (f)
                                         (and (frame-live-p f)
                                              (ignore-errors (frame-focus-state f))))
                                       (frame-list))
                              t)))
          (dolist (s (copy-sequence egfx--surfaces))
            (when (and (egfx-surface-live-p s)
                       (egfx--native-backend-p (egfx-surface-backend s))
                       (egfx-surface-visible s)
                       (not (eq (egfx-surface-last-configure-key s) 'hidden)))
              (when-let* ((h (egfx-surface-native-handle s)))
                (ignore-errors
                  (egfx--native-notify-frame-focus h focused-p))))))))))

(defun egfx--hook-sync-scroll (win _start)
  "Hook adapter syncing surfaces shown in scrolled WIN."
  (egfx--sync win))

(defun egfx--cancel-post-attach-sync-timer ()
  "Cancel `egfx--post-attach-sync-timer' if active."
  (when (timerp egfx--post-attach-sync-timer)
    (cancel-timer egfx--post-attach-sync-timer)
    (setq egfx--post-attach-sync-timer nil)))

(defun egfx--schedule-post-attach-sync ()
  "Schedule one coalesced 16 ms post-attach fallback sync."
  (egfx--cancel-post-attach-sync-timer)
  (setq egfx--post-attach-sync-timer
        (run-at-time 0.016 nil
                     (lambda ()
                       (setq egfx--post-attach-sync-timer nil)
                       (when egfx--surfaces
                         (egfx--sync))))))

(defun egfx--schedule-deferred-sync (&rest _args)
  "Schedule one coalesced post-redisplay `egfx--sync' for minibuffer resizes."
  (when (and egfx--surfaces (not (timerp egfx--deferred-sync-timer)))
    (setq egfx--deferred-sync-timer
          (run-at-time 0 nil
                       (lambda ()
                         (setq egfx--deferred-sync-timer nil)
                         (when egfx--surfaces
                           (egfx--sync)))))))

(defun egfx--release-native-focus ()
  "Release OS keyboard focus from live native surfaces back to Emacs.
Native hosts only restore Emacs focus when the surface or one of its
descendant views currently holds OS focus, so this never steals Emacs focus."
  (when (fboundp 'egfx--native-surface-set-focus)
    (dolist (s (copy-sequence egfx--surfaces))
      (when (and (egfx-surface-live-p s)
                 (egfx--native-backend-p (egfx-surface-backend s))
                 (or (eq (egfx-surface-backend s) 'native-container)
                     (memq (egfx-surface-keyboard-mode s) '(raw ime))
                     (eq (egfx-surface-pointer-mode s) 'lock)))
        (when-let* ((h (egfx-surface-native-handle s)))
          (ignore-errors (egfx--native-surface-set-focus h nil)))))))

(defun egfx--hook-pre-redisplay (&optional win)
  "Synchronize surface geometry inside `redisplay_internal' before frame paint."
  (when egfx--surfaces
    (egfx--sync win)))

(defun egfx--hook-minibuffer-setup ()
  "Release native OS focus and track minibuffer resizes across interactive typing."
  (egfx--release-native-focus)
  (egfx--sync)
  (egfx--schedule-deferred-sync)
  (add-hook 'post-command-hook #'egfx--hook-sync-all nil t))

(defun egfx--hook-minibuffer-exit ()
  "Synchronously restore surface bounds as soon as the minibuffer collapses."
  (egfx--sync)
  (egfx--schedule-deferred-sync))

(defun egfx--close-surface-owner (surface)
  "Close SURFACE's owning canvas if registered, else destroy SURFACE directly."
  (if (functionp (egfx-surface-on-destroy surface))
      (ignore-errors (funcall (egfx-surface-on-destroy surface) surface))
    (ignore-errors (egfx--surface-destroy surface))))

(defvar egfx--killing-buffer)

(defun egfx--overlay-evaporated-p (surface)
  "Return non-nil when SURFACE was pinned to an overlay that has evaporated."
  (let* ((a (egfx-surface-anchor surface))
         (ov (and a (eq (egfx--anchor-kind a) 'overlay)
                  (egfx--anchor-overlay a))))
    (and (overlayp ov) (null (overlay-buffer ov)))))

(defun egfx--hook-after-change (&rest _args)
  "Auto-close inline overlay surfaces whose placeholder was deleted in buffer."
  (when (and egfx--surfaces
             (cl-some (lambda (s)
                        (let ((a (egfx-surface-anchor s)))
                          (and a (eq (egfx--anchor-kind a) 'overlay))))
                      egfx--surfaces))
    (dolist (s (copy-sequence egfx--surfaces))
      (when (and (egfx-surface-live-p s)
                 (egfx--overlay-evaporated-p s))
        (egfx--close-surface-owner s)))))

(defun egfx--hook-kill-buffer ()
  "Auto-close canvases anchored to the buffer being killed."
  (let ((buf (current-buffer))
        (egfx--killing-buffer t))
    (dolist (s (copy-sequence egfx--surfaces))
      (when (or (eq (egfx--anchor-live-buffer (egfx-surface-anchor s)) buf)
                (egfx--overlay-evaporated-p s))
        (egfx--close-surface-owner s)))))

(defun egfx--hook-delete-frame (frame)
  "Auto-close canvases anchored to deleted FRAME and invalidate survivors."
  (dolist (s (copy-sequence egfx--surfaces))
    (let ((a (egfx-surface-anchor s)))
      (cond
       ((and a (eq (egfx--anchor-kind a) 'frame)
             (eq (egfx--anchor-frame a) frame))
        (egfx--close-surface-owner s))
       ((eq (plist-get (egfx-surface-last-geometry s) :frame) frame)
        ;; Force native reconfiguration on remaining live frames so child HWNDs
        ;; destroyed with FRAME are cleanly reattached or recreated.
        (setf (egfx-surface-last-configure-key s) nil
              (egfx-surface-last-geometry s) nil)))))
  (when egfx--surfaces
    (egfx--schedule-deferred-sync)))

(defun egfx--update-hooks ()
  "Install global Emacs hooks while attached surfaces exist, remove when idle."
  (let ((any-attached (cl-some (lambda (s)
                                 (and (egfx-surface-live-p s)
                                      (egfx-surface-anchor s)))
                               egfx--surfaces)))
    (cond
     ((and any-attached (not egfx--hooks-installed))
      (setq egfx--hooks-installed t)
      (add-hook 'pre-redisplay-functions #'egfx--hook-pre-redisplay)
      (add-hook 'after-change-functions #'egfx--hook-after-change)
      (add-hook 'window-scroll-functions #'egfx--hook-sync-scroll)
      (add-hook 'window-configuration-change-hook #'egfx--hook-sync-all)
      (add-hook 'window-size-change-functions #'egfx--hook-sync-all)
      (add-hook 'window-buffer-change-functions #'egfx--hook-sync-all)
      (add-hook 'move-frame-functions #'egfx--hook-sync-all)
      (add-hook 'after-make-frame-functions #'egfx--hook-sync-all)
      (add-hook 'minibuffer-setup-hook #'egfx--hook-minibuffer-setup)
      (add-hook 'minibuffer-exit-hook #'egfx--hook-minibuffer-exit)
      (add-hook 'kill-buffer-hook #'egfx--hook-kill-buffer)
      (add-hook 'delete-frame-functions #'egfx--hook-delete-frame)
      (when (boundp 'after-focus-change-function)
        (add-function :after after-focus-change-function #'egfx--hook-focus-change)))
     ((not any-attached)
      (egfx--cancel-post-attach-sync-timer)
      (when (timerp egfx--deferred-sync-timer)
        (cancel-timer egfx--deferred-sync-timer)
        (setq egfx--deferred-sync-timer nil))
      (when egfx--hooks-installed
        (setq egfx--hooks-installed nil)
        (remove-hook 'pre-redisplay-functions #'egfx--hook-pre-redisplay)
        (remove-hook 'after-change-functions #'egfx--hook-after-change)
        (remove-hook 'window-scroll-functions #'egfx--hook-sync-scroll)
        (remove-hook 'window-configuration-change-hook #'egfx--hook-sync-all)
        (remove-hook 'window-size-change-functions #'egfx--hook-sync-all)
        (remove-hook 'window-buffer-change-functions #'egfx--hook-sync-all)
        (remove-hook 'move-frame-functions #'egfx--hook-sync-all)
        (remove-hook 'after-make-frame-functions #'egfx--hook-sync-all)
        (remove-hook 'minibuffer-setup-hook #'egfx--hook-minibuffer-setup)
        (remove-hook 'minibuffer-exit-hook #'egfx--hook-minibuffer-exit)
        (remove-hook 'kill-buffer-hook #'egfx--hook-kill-buffer)
        (remove-hook 'delete-frame-functions #'egfx--hook-delete-frame)
        (when (boundp 'after-focus-change-function)
          (remove-function after-focus-change-function #'egfx--hook-focus-change)))))))

(defun egfx--attach (surface anchor)
  "Attach internal live SURFACE to ANCHOR and synchronize its presentation."
  (unless (and (egfx-surface-p surface) (egfx-surface-live-p surface))
    (user-error "Cannot attach a destroyed or invalid egfx surface"))
  (unless (egfx-anchor-p anchor)
    (user-error "Expected an egfx anchor: %S" anchor))
  (setf (egfx-surface-anchor surface) anchor
        (egfx-surface-last-configure-key surface) nil)
  (egfx--update-hooks)
  (egfx--input-update-timer)
  (egfx--sync surface)
  (when (and (not noninteractive)
             (egfx--native-backend-p (egfx-surface-backend surface)))
    (egfx--schedule-post-attach-sync))
  surface)

(provide 'egfx-sync)
;;; egfx-sync.el ends here
