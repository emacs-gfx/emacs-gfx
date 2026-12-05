;;; egfx-doom-app.el --- Interactive 3D Doom FPS buffer host and HUD -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hosts native 3D DOOM / Freedoom inside an Emacs buffer via `egfx''s GPU
;; blitter with Pointer Lock FPS mouse turning, WASD + Arrow keys, native
;; Gamepad, real DMX SFX via shared `egfx-audio', and clickable HUD controls.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-doom-backend)
(require 'egfx-doom-iwad)

(defcustom egfx-doom-default-fit 'contain
  "Default GPU aspect-fit policy for `egfx-doom' surfaces."
  :type '(choice (const :tag "Contain" contain)
                 (const :tag "Integer" integer)
                 (const :tag "Fill" fill))
  :group 'egfx-doom)

(defcustom egfx-doom-default-filter 'nearest
  "Default pixel sampling filter for `egfx-doom' surfaces."
  :type '(choice (const :tag "Nearest (crisp pixels)" nearest)
                 (const :tag "Linear (smooth)" linear))
  :group 'egfx-doom)

(defcustom egfx-doom-default-volume 0.8
  "Default SFX volume (0.0 to 1.0) for `egfx-doom'."
  :type 'number
  :group 'egfx-doom)

(defcustom egfx-doom-mouse-sensitivity 3.5
  "Pointer Lock horizontal turning sensitivity multiplier for `egfx-doom'."
  :type 'number
  :group 'egfx-doom)

(defcustom egfx-doom-pointer-lock t
  "When non-nil, enable OS Pointer Lock on click for 360-degree FPS mouse turning."
  :type 'boolean
  :group 'egfx-doom)

(defvar-local egfx-doom--canvas nil)
(defvar-local egfx-doom--wad-path nil)
(defvar-local egfx-doom--title "DOOM")
(defvar-local egfx-doom--paused nil)
(defvar-local egfx-doom--muted nil)
(defvar-local egfx-doom--fit 'contain)
(defvar-local egfx-doom--filter 'nearest)
(defvar-local egfx-doom--pointer-lock t)
(defvar-local egfx-doom--fps 0.0)
(defvar-local egfx-doom--focused nil)

(defun egfx-doom--ensure-buffer ()
  "Signal `user-error' unless current buffer is a live `egfx-doom' session."
  (unless (and (derived-mode-p 'egfx-doom-mode)
               egfx-doom--canvas
               (egfx-live-p egfx-doom--canvas))
    (user-error "Current buffer is not a live `egfx-doom' session")))

(defun egfx-doom--hl-btn (label help fn &optional face)
  "Create a clickable `header-line' button LABEL running FN with tooltip HELP.
Optional FACE overrides default button styling."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let ((win (posn-window (event-start ev))))
                    (when (window-live-p win)
                      (with-selected-window win (funcall fn))))))
    (propertize label
                'face (or face 'default)
                'mouse-face 'highlight
                'help-echo help
                'local-map map)))

(defun egfx-doom--render-header-line ()
  "Render clean FPS HUD in `header-line'."
  (let ((sep (propertize "  │  " 'face 'shadow))
        (fps-str (if egfx-doom--paused "Paused" (format "%.0f fps" egfx-doom--fps)))
        (badge (propertize
                (if egfx-doom--focused
                    (if egfx-doom--pointer-lock
                        "Mouse Locked · ESC Emacs · ` Game Menu"
                      "Playing · ESC Emacs · ` Game Menu")
                  "Click to Play · WASD + Mouse / Gamepad")
                'face (if egfx-doom--focused 'success 'shadow))))
    (concat
     "  "
     (propertize (or egfx-doom--title "DOOM") 'face '(:weight bold :foreground "#f97316"))
     "  "
     (propertize (format "640×400 · %s" fps-str)
                 'face (if egfx-doom--paused 'warning 'shadow))
     sep
     (egfx-doom--hl-btn (if egfx-doom--paused "Resume" "Pause")
                        "Toggle pause (p)" #'egfx-doom-pause
                        (if egfx-doom--paused 'warning 'default))
     "  "
     (egfx-doom--hl-btn "Game Menu" "Send ESC to Doom's in-game menu (g)"
                        #'egfx-doom-in-game-menu 'default)
     "  "
     (egfx-doom--hl-btn (if egfx-doom--pointer-lock "Lock:On" "Lock:Off")
                        "Toggle Pointer Lock FPS mouse turning (l)"
                        #'egfx-doom-toggle-pointer-lock
                        (if egfx-doom--pointer-lock 'success 'shadow))
     "  "
     (egfx-doom--hl-btn (if egfx-doom--muted "Muted" "SFX")
                        "Toggle audio mute (m)" #'egfx-doom-toggle-mute
                        (if egfx-doom--muted 'warning 'default))
     "  "
     (egfx-doom--hl-btn (capitalize (symbol-name egfx-doom--fit))
                        "Cycle fit mode (f)" #'egfx-doom-cycle-fit 'default)
     "  "
     (egfx-doom--hl-btn (capitalize (symbol-name egfx-doom--filter))
                        "Toggle filter (n)" #'egfx-doom-cycle-filter 'default)
     sep
     badge)))

(defun egfx-doom--handle-event (buffer ev)
  "Handle native provider event EV for `egfx-doom' BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (pcase (plist-get ev :type)
        ('stats
         (setq egfx-doom--fps (float (or (plist-get ev :fps) 0.0))
               egfx-doom--paused (and (plist-get ev :paused) t)
               egfx-doom--muted (and (plist-get ev :muted) t))
         (force-mode-line-update))
        ((or 'focus-in 'focus-gained)
         (setq egfx-doom--focused t)
         (force-mode-line-update))
        ((or 'focus-out 'focus-lost)
         (setq egfx-doom--focused nil)
         (force-mode-line-update))))))

(defun egfx-doom--cleanup-buffer ()
  "Close live `egfx-doom' canvas cleanly when buffer is killed."
  (when (and egfx-doom--canvas (egfx-live-p egfx-doom--canvas))
    (ignore-errors (egfx-close egfx-doom--canvas)))
  (setq egfx-doom--canvas nil))

(defvar-keymap egfx-doom-mode-map
  :doc "Keymap for `egfx-doom-mode' when Emacs holds keyboard focus."
  "p" #'egfx-doom-pause
  "SPC" #'egfx-doom-pause
  "g" #'egfx-doom-in-game-menu
  "l" #'egfx-doom-toggle-pointer-lock
  "m" #'egfx-doom-toggle-mute
  "f" #'egfx-doom-cycle-fit
  "n" #'egfx-doom-cycle-filter
  "c" #'egfx-doom-snapshot
  "q" #'quit-window
  "Q" #'kill-current-buffer)

(define-derived-mode egfx-doom-mode special-mode "Doom"
  "Major mode hosting native 3D DOOM / Freedoom over `egfx'."
  :group 'egfx-doom
  (setq-local buffer-read-only t
              cursor-type nil
              truncate-lines t
              show-trailing-whitespace nil
              header-line-format '(:eval (egfx-doom--render-header-line)))
  (add-hook 'kill-buffer-hook #'egfx-doom--cleanup-buffer nil t))

(defun egfx-doom--on-global-mute (muted)
  "Apply global Boss Key MUTED state across all live `egfx-doom' buffers."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (and (derived-mode-p 'egfx-doom-mode)
                   egfx-doom--canvas
                   (egfx-live-p egfx-doom--canvas))
          (ignore-errors (egfx-doom--call egfx-doom--canvas 'set-mute (and muted t)))
          (setq egfx-doom--muted (and muted t))
          (force-mode-line-update))))))

(with-eval-after-load 'egfx-audio
  (add-hook 'egfx-audio-mute-hook #'egfx-doom--on-global-mute))

(defun egfx-doom-play (&optional wad)
  "Launch 3D DOOM / Freedoom inside an Emacs buffer.
Optional WAD specifies an IWAD file path.  When nil, uses the first WAD in
`egfx-doom-wads-directory', or offers to install open-source Freedoom Phase 1."
  (interactive)
  (let* ((wads (egfx-doom-discover-wads))
         (chosen
          (cond
           ((and (stringp wad) (not (string-empty-p wad)))
            (expand-file-name wad))
           ((eq egfx-default-backend 'mock)
            (expand-file-name "freedoom1.wad" egfx-doom-wads-directory))
           (wads
            (if (= (length wads) 1)
                (car wads)
              (let* ((alist (mapcar (lambda (p) (cons (file-name-nondirectory p) p)) wads))
                     (pick (completing-read "Select DOOM IWAD: " (mapcar #'car alist) nil t)))
                (cdr (assoc pick alist)))))
           ((and (not noninteractive)
                 (y-or-n-p "No DOOM WAD found.  Download free open-source Freedoom Phase 1 (~18 MB)? "))
            (egfx-doom-install-freedoom))
           (t
            (user-error "No WAD found in %s (run M-x egfx-doom-install-freedoom)"
                        egfx-doom-wads-directory)))))
    (unless (or (eq egfx-default-backend 'mock) (file-readable-p chosen))
      (user-error "WAD file not readable: %s" chosen))
    (let* ((title (upcase (file-name-base chosen)))
           (buf (get-buffer-create (format "*egfx-doom: %s*" title)))
           (win (progn (pop-to-buffer-same-window buf) (selected-window))))
      (with-current-buffer buf
        (when (and egfx-doom--canvas (egfx-live-p egfx-doom--canvas))
          (egfx-close egfx-doom--canvas)
          (setq egfx-doom--canvas nil))
        (egfx-doom-mode)
        (setq egfx-doom--wad-path chosen
              egfx-doom--title title
              egfx-doom--fit egfx-doom-default-fit
              egfx-doom--filter egfx-doom-default-filter
              egfx-doom--pointer-lock (and egfx-doom-pointer-lock t)
              egfx-doom--paused nil
              egfx-doom--muted nil)
        (let ((cv (condition-case err
                      (egfx-doom--mount-canvas
                       win egfx-doom--fit egfx-doom--filter egfx-doom--pointer-lock
                       (lambda (ev) (egfx-doom--handle-event buf ev)))
                    (error
                     (kill-buffer buf)
                     (signal (car err) (cdr err))))))
          (setq egfx-doom--canvas cv)
          (unless (eq (plist-get (egfx-canvas-info cv) :backend) 'mock)
            (make-directory egfx-doom-saves-directory t))
          (condition-case err
              (progn
                (egfx-doom--call cv 'set-volume (float egfx-doom-default-volume))
                (egfx-doom--call cv 'set-mouse-sens (float egfx-doom-mouse-sensitivity))
                (egfx-doom--call cv 'load chosen (expand-file-name egfx-doom-saves-directory)))
            (error
             (egfx-close cv)
             (setq egfx-doom--canvas nil)
             (kill-buffer buf)
             (signal (car err) (cdr err))))
          (force-mode-line-update)))
      buf)))

(defun egfx-doom-pause (&optional state)
  "Toggle pause in the active `egfx-doom' buffer, or set explicit STATE."
  (interactive)
  (egfx-doom--ensure-buffer)
  (let ((want (if (null state) (not egfx-doom--paused) (and state t))))
    (egfx-doom--call egfx-doom--canvas (if want 'pause 'resume))
    (setq egfx-doom--paused want)
    (force-mode-line-update)
    want))

(defun egfx-doom-in-game-menu ()
  "Toggle Doom's own in-game menu (sends `KEY_ESCAPE' into Doom)."
  (interactive)
  (egfx-doom--ensure-buffer)
  (egfx-doom--call egfx-doom--canvas 'menu-key))

(defun egfx-doom-toggle-pointer-lock ()
  "Toggle OS Pointer Lock (360-degree FPS mouse turning) on the Doom canvas."
  (interactive)
  (egfx-doom--ensure-buffer)
  (let ((next (not egfx-doom--pointer-lock)))
    (egfx-configure egfx-doom--canvas :pointer-lock next)
    (setq egfx-doom--pointer-lock next)
    (force-mode-line-update)
    next))

(defun egfx-doom-toggle-mute ()
  "Toggle SFX mute in the current `egfx-doom' buffer."
  (interactive)
  (egfx-doom--ensure-buffer)
  (let ((next (not egfx-doom--muted)))
    (egfx-doom--call egfx-doom--canvas 'set-mute next)
    (setq egfx-doom--muted next)
    (force-mode-line-update)
    next))

(defun egfx-doom-cycle-fit ()
  "Cycle aspect-fit mode (`contain' -> `integer' -> `fill')."
  (interactive)
  (egfx-doom--ensure-buffer)
  (let ((next (pcase egfx-doom--fit
                ('contain 'integer)
                ('integer 'fill)
                (_ 'contain))))
    (egfx-configure egfx-doom--canvas :fit next)
    (setq egfx-doom--fit next)
    (force-mode-line-update)
    next))

(defun egfx-doom-cycle-filter ()
  "Toggle pixel sampling filter (`nearest' <-> `linear')."
  (interactive)
  (egfx-doom--ensure-buffer)
  (let ((next (if (eq egfx-doom--filter 'nearest) 'linear 'nearest)))
    (egfx-configure egfx-doom--canvas :pixel-filter next)
    (setq egfx-doom--filter next)
    (force-mode-line-update)
    next))

(defun egfx-doom-snapshot (&optional file)
  "Capture current rendered 3D Doom frame as an Emacs image or write TIFF to FILE."
  (interactive (list (when current-prefix-arg
                       (read-file-name "Save Doom snapshot TIFF: " nil nil nil
                                       "egfx-doom.tiff"))))
  (egfx-doom--ensure-buffer)
  (if (and (stringp file) (not (string-empty-p file)))
      (let ((tiff (egfx-snapshot egfx-doom--canvas :format 'tiff)))
        (unless tiff
          (signal 'egfx-doom-error '("Snapshot unavailable on current backend")))
        (let ((coding-system-for-write 'no-conversion))
          (with-temp-file file
            (set-buffer-multibyte nil)
            (insert tiff)))
        file)
    (egfx-snapshot egfx-doom--canvas :format 'image)))

(defun egfx-doom-doctor ()
  "Return and display a diagnostic report for `egfx-doom'."
  (interactive)
  (let* ((caps (egfx-capabilities))
         (mod (egfx-doom--load-module))
         (wads (egfx-doom-discover-wads))
         (report (list :gpu (plist-get caps :gpu)
                       :pointer-lock (plist-get caps :pointer-lock)
                       :gamepad (plist-get caps :gamepad)
                       :native-module (and mod t)
                       :native-module-path (and (stringp mod) mod)
                       :provider-registered (and egfx-doom--egfx-registered t)
                       :wads-count (length wads)
                       :wads wads)))
    (when (called-interactively-p 'any)
      (message "egfx-doom: gpu=%s module=%s pointer-lock=%s gamepad=%s wads=%d"
               (plist-get report :gpu)
               (plist-get report :native-module)
               (plist-get report :pointer-lock)
               (plist-get report :gamepad)
               (length wads)))
    report))

(provide 'egfx-doom-app)
;;; egfx-doom-app.el ends here
