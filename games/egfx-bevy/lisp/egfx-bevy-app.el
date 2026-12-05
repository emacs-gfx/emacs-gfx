;;; egfx-bevy-app.el --- Interactive Bevy ECS 3D host buffer & live ECS inspector -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hosts a zero-copy 60 FPS Bevy ECS (`World` + `Schedule`) 3D scene mounted
;; directly on `egfx` via `egfx-wgpu-core`, with interactive 3D orbit camera,
;; live Emacs-to-Bevy entity spawning (`egfx-bevy-spawn-cube`), and a live
;; side-window ECS inspector (`egfx-bevy-inspect`).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)

(define-error 'egfx-bevy-error "EGFX Bevy error")

(defvar egfx-bevy--root
  (let* ((f (or load-file-name buffer-file-name (locate-library "egfx-bevy")))
         (d (and f (file-name-directory f))))
    (if (and d (string= (file-name-nondirectory (directory-file-name d)) "lisp"))
        (file-name-directory (directory-file-name d))
      d)))

(defvar egfx-bevy--module-loaded nil)
(defvar egfx-bevy--module-last-error nil)
(defvar egfx-bevy--egfx-registered nil)

(declare-function egfx-bevy--native-available-p "egfx-bevy-native")
(declare-function egfx-bevy--native-register-egfx "egfx-bevy-native" (host-ptr))

(defun egfx-bevy--module-path ()
  "Return expected path to `egfx-bevy-native' shared library."
  (let ((ext (pcase system-type ('darwin "dylib") ('windows-nt "dll") (_ "so"))))
    (and egfx-bevy--root
         (expand-file-name (format "native/egfx-bevy-native.%s" ext) egfx-bevy--root))))

(defun egfx-bevy--load-module ()
  "Load `egfx-bevy-native' and register its `egfx-bevy' provider with `egfx'."
  (cond
   ((and egfx-bevy--module-loaded (featurep 'egfx-bevy-native))
    (unless egfx-bevy--egfx-registered
      (when (egfx-register-native-module #'egfx-bevy--native-register-egfx)
        (setq egfx-bevy--egfx-registered t)))
    (or (egfx-bevy--module-path) t))
   ((not (and (boundp 'module-file-suffix) module-file-suffix))
    (setq egfx-bevy--module-last-error "Emacs built without dynamic module support")
    nil)
   (t
    (let ((p (egfx-bevy--module-path)))
      (if (and p (file-exists-p p))
          (condition-case err
              (progn
                (module-load p)
                (setq egfx-bevy--module-loaded t
                      egfx-bevy--module-last-error nil)
                (when (egfx-register-native-module #'egfx-bevy--native-register-egfx)
                  (setq egfx-bevy--egfx-registered t))
                p)
            (error
             (setq egfx-bevy--module-last-error (error-message-string err))
             nil))
        (setq egfx-bevy--module-last-error
              (format "Native module not built yet (run `make -C games/egfx-bevy native'): %s" p))
        nil)))))

(defvar-local egfx-bevy--canvas nil)
(defvar-local egfx-bevy--fps 0.0)
(defvar-local egfx-bevy--entities 0)
(defvar-local egfx-bevy--paused nil)

(defun egfx-bevy--ensure-buffer ()
  "Ensure current buffer is a live `egfx-bevy' 3D session."
  (unless (and (derived-mode-p 'egfx-bevy-mode)
               egfx-bevy--canvas
               (egfx-live-p egfx-bevy--canvas))
    (user-error "Current buffer is not a live `egfx-bevy' session")))

(defun egfx-bevy--call (method &rest args)
  "Invoke METHOD with ARGS on the current buffer's `egfx-bevy' canvas."
  (egfx-bevy--ensure-buffer)
  (if (eq (plist-get (egfx-canvas-info egfx-bevy--canvas) :backend) 'mock)
      (pcase method
        ('spawn-box 42)
        ('inspect-world "#0 arena_floor    pos=(+0.00,-1.15,+0.00) size=8.40 rgb=(0.14,0.19,0.28)\n#1 bevy_core      pos=(+0.00,+0.35,+0.00) size=1.36 rgb=(0.22,0.76,0.98)\n")
        ('stats "adapter=Mock\nfps=60.0\nframes=1\nentities=8\npaused=0\nwidth=800\nheight=600\n")
        (_ t))
    (apply #'egfx-native-call egfx-bevy--canvas method args)))

(defun egfx-bevy--hl-btn (label help fn &optional face)
  "Build clickable header-line button LABEL running FN with tooltip HELP.
Optional FACE overrides default styling."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let ((win (posn-window (event-start ev))))
                    (when (window-live-p win)
                      (with-selected-window win (funcall fn))))))
    (propertize label 'face (or face 'default) 'mouse-face 'highlight
                'help-echo help 'local-map map)))

(defun egfx-bevy--render-header-line ()
  "Render clean Bevy 3D ECS HUD in `header-line'."
  (let ((sep (propertize "  │  " 'face 'shadow))
        (fps-str (if egfx-bevy--paused "Paused" (format "%.0f fps" egfx-bevy--fps))))
    (concat
     "  "
     (propertize "Bevy 0.15 ECS · 3D" 'face '(:weight bold :foreground "#a78bfa"))
     "  "
     (propertize (format "%d entities · %s" egfx-bevy--entities fps-str)
                 'face (if egfx-bevy--paused 'warning 'shadow))
     sep
     (egfx-bevy--hl-btn (if egfx-bevy--paused "Resume" "Pause")
                        "Toggle simulation pause (p)" #'egfx-bevy-pause
                        (if egfx-bevy--paused 'warning 'default))
     "  "
     (egfx-bevy--hl-btn "+Spawn Cube" "Spawn dynamic bouncing 3D cube in Bevy World (s)"
                        #'egfx-bevy-spawn-cube 'success)
     "  "
     (egfx-bevy--hl-btn "ECS Inspector" "Open live Bevy ECS entity inspector (i)"
                        #'egfx-bevy-inspect 'default)
     "  "
     (egfx-bevy--hl-btn "Reset" "Reset Bevy World (r)" #'egfx-bevy-reset 'default)
     sep
     (propertize "Drag orbit · Wheel zoom" 'face 'shadow))))

(defun egfx-bevy--cleanup-buffer ()
  "Close live Bevy 3D GPU canvas when buffer is killed."
  (when (and egfx-bevy--canvas (egfx-live-p egfx-bevy--canvas))
    (ignore-errors (egfx-close egfx-bevy--canvas)))
  (setq egfx-bevy--canvas nil))

(defvar-keymap egfx-bevy-mode-map
  :doc "Keymap for `egfx-bevy-mode'."
  "p" #'egfx-bevy-pause
  "SPC" #'egfx-bevy-pause
  "s" #'egfx-bevy-spawn-cube
  "i" #'egfx-bevy-inspect
  "r" #'egfx-bevy-reset
  "q" #'quit-window
  "Q" #'kill-current-buffer)

(define-derived-mode egfx-bevy-mode special-mode "Bevy3D"
  "Major mode hosting a live zero-copy Bevy ECS 3D scene over `egfx'."
  :group 'games
  (setq-local buffer-read-only t
              cursor-type nil
              truncate-lines t
              show-trailing-whitespace nil
              header-line-format '(:eval (egfx-bevy--render-header-line)))
  (add-hook 'kill-buffer-hook #'egfx-bevy--cleanup-buffer nil t))

(defun egfx-bevy-demo ()
  "Launch the zero-copy Bevy 0.15 ECS 3D host prototype in Emacs."
  (interactive)
  (let* ((use-mock (eq egfx-default-backend 'mock))
         (backend (if use-mock 'mock 'native-gpu)))
    (unless use-mock
      (unless (egfx-bevy--load-module)
        (signal 'egfx-bevy-error
                (list (or egfx-bevy--module-last-error "egfx-bevy native module unavailable"))))
      (unless egfx-bevy--egfx-registered
        (signal 'egfx-bevy-error '("Failed to register `egfx-bevy' provider with `egfx'"))))
    (let* ((buf (get-buffer-create "*egfx-bevy: 3D ECS*"))
           (win (progn (pop-to-buffer-same-window buf) (selected-window))))
      (with-current-buffer buf
        (when (and egfx-bevy--canvas (egfx-live-p egfx-bevy--canvas))
          (egfx-close egfx-bevy--canvas))
        (egfx-bevy-mode)
        (setq egfx-bevy--paused nil
              egfx-bevy--entities 8
              egfx-bevy--canvas
              (egfx-canvas
               :in win
               :backend backend
               :fallback (if use-mock '(mock) '(ascii))
               :background "#090e1b"
               :pacing 'vsync
               :fps 60
               :on-drag #'ignore
               :on-wheel #'ignore
               :native-renderer 'egfx-bevy
               :multi-window 'active-only
               :on-native-event
               (lambda (ev)
                 (when (and (buffer-live-p buf) (eq (plist-get ev :type) 'stats))
                   (with-current-buffer buf
                     (setq egfx-bevy--fps (float (or (plist-get ev :fps) 0.0))
                           egfx-bevy--entities (or (plist-get ev :entities) egfx-bevy--entities)
                           egfx-bevy--paused (and (plist-get ev :paused) t))
                     (force-mode-line-update))))))
        (force-mode-line-update))
      buf)))

(defun egfx-bevy-pause (&optional state)
  "Toggle Bevy ECS simulation pause, or set explicit STATE."
  (interactive)
  (egfx-bevy--ensure-buffer)
  (let ((want (if (null state) (not egfx-bevy--paused) (and state t))))
    (egfx-bevy--call 'set-paused want)
    (setq egfx-bevy--paused want)
    (force-mode-line-update)
    want))

(defun egfx-bevy-spawn-cube (&optional x y z)
  "Spawn a dynamic bouncing 3D cube entity at (X, Y, Z) in the live Bevy World."
  (interactive)
  (let* ((rx (float (or x (- (/ (float (random 300)) 100.0) 1.5))))
         (ry (float (or y 3.0)))
         (rz (float (or z (- (/ (float (random 300)) 100.0) 1.5))))
         (palette '((0.25 0.85 0.98) (0.98 0.52 0.25) (0.35 0.92 0.62) (0.98 0.82 0.28) (0.82 0.45 0.98)))
         (col (nth (random (length palette)) palette))
         (id (egfx-bevy--call 'spawn-box rx ry rz 0.28 (nth 0 col) (nth 1 col) (nth 2 col))))
    (setq egfx-bevy--entities (1+ egfx-bevy--entities))
    (force-mode-line-update)
    id))

(defun egfx-bevy-inspect ()
  "Open a side-window buffer listing live Bevy ECS entities and transforms."
  (interactive)
  (let* ((dump (egfx-bevy--call 'inspect-world))
         (ibuf (get-buffer-create "*egfx-bevy ECS Inspector*")))
    (with-current-buffer ibuf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "Live Bevy 0.15 ECS World Entities\n")
        (insert "=================================\n")
        (insert (or dump "")))
      (special-mode)
      (goto-char (point-min)))
    (display-buffer ibuf)
    ibuf))

(defun egfx-bevy-reset ()
  "Reset the live Bevy 3D World back to its initial entities."
  (interactive)
  (egfx-bevy--call 'reset-world)
  (setq egfx-bevy--entities 8)
  (force-mode-line-update)
  t)

(provide 'egfx-bevy-app)
;;; egfx-bevy-app.el ends here
