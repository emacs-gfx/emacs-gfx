;;; egfx-wgpu-viewer.el --- Interactive wgpu 3D/WGSL viewer, live shader editor & doctor -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Interactive showcase and live WGSL shader studio built atop `egfx-wgpu-api'.
;; Provides `egfx-wgpu-mode', `egfx-wgpu-demo', `egfx-wgpu-live-shader'
;; (split-pane live WGSL hot-reload via `C-c C-c'), and `egfx-wgpu-doctor'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-wgpu-backend)
(require 'egfx-wgpu-api)

(defvar-local egfx-wgpu--canvas nil "Live `egfx-wgpu' canvas in this viewer buffer.")
(defvar-local egfx-wgpu--preset 'crystal "Active built-in preset or `custom'.")
(defvar-local egfx-wgpu--paused nil "Non-nil when shader time is paused.")
(defvar-local egfx-wgpu--fps 0.0 "Latest measured GPU presentation FPS.")
(defvar-local egfx-wgpu--phys-w 0 "Latest physical framebuffer width.")
(defvar-local egfx-wgpu--phys-h 0 "Latest physical framebuffer height.")
(defvar-local egfx-wgpu--adapter "" "Active GPU adapter short name.")
(defvar-local egfx-wgpu--target-buffer nil "Viewer buffer linked to a live WGSL editor.")

(defun egfx-wgpu--ensure-viewer ()
  "Signal a `user-error' unless current buffer holds a live `egfx-wgpu' viewer."
  (unless (and (derived-mode-p 'egfx-wgpu-mode)
               egfx-wgpu--canvas
               (egfx-live-p egfx-wgpu--canvas))
    (user-error "Current buffer is not a live egfx-wgpu viewer")))

(defun egfx-wgpu--hl-button (label help fn &optional face)
  "Construct a clickable `header-line' button LABEL invoking FN."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let ((win (posn-window (event-start ev))))
                    (when (window-live-p win)
                      (with-selected-window win
                        (funcall fn))))))
    (propertize label
                'face (or face 'default)
                'mouse-face 'highlight
                'help-echo help
                'local-map map)))

(defun egfx-wgpu--render-header-line ()
  "Build clean modern `header-line' HUD for `egfx-wgpu-mode'."
  (let* ((sep (propertize "  │  " 'face 'shadow))
         (res (if (and (> egfx-wgpu--phys-w 0) (> egfx-wgpu--phys-h 0))
                  (format "%d×%d" egfx-wgpu--phys-w egfx-wgpu--phys-h)
                ""))
         (fps (if egfx-wgpu--paused "Paused" (format "%.0f fps" egfx-wgpu--fps)))
         (meta (string-join (cl-remove-if #'string-empty-p
                                          (list egfx-wgpu--adapter res fps))
                            " · ")))
    (concat
     "  "
     (propertize (format "wgpu · %s" (capitalize (symbol-name egfx-wgpu--preset))) 'face 'bold)
     "  "
     (propertize meta 'face (if egfx-wgpu--paused 'warning 'shadow))
     sep
     (egfx-wgpu--hl-button
      (if egfx-wgpu--paused "Resume" "Pause")
      "Toggle shader animation (p)" #'egfx-wgpu-pause
      (if egfx-wgpu--paused 'warning 'default))
     "  "
     (egfx-wgpu--hl-button "Scene" "Cycle preset (1/2/3 or c)" #'egfx-wgpu-cycle-preset)
     "  "
     (egfx-wgpu--hl-button "Edit WGSL" "Open live WGSL hot-reload editor (e)" #'egfx-wgpu-live-shader)
     "  "
     (egfx-wgpu--hl-button
      "Reset Cam" "Reset 3D orbit camera (r)"
      (lambda ()
        (egfx-wgpu--ensure-viewer)
        (egfx-wgpu-reset-camera egfx-wgpu--canvas)))
     sep
     (propertize "Drag orbit · Wheel zoom" 'face 'shadow))))

(defun egfx-wgpu--handle-event (buf ev)
  "Handle native `wgpu' stats events for viewer BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when (eq (plist-get ev :type) 'stats)
        (setq egfx-wgpu--fps (float (or (plist-get ev :fps) 0.0))
              egfx-wgpu--paused (and (plist-get ev :paused) t)
              egfx-wgpu--phys-w (or (plist-get ev :width) egfx-wgpu--phys-w)
              egfx-wgpu--phys-h (or (plist-get ev :height) egfx-wgpu--phys-h))
        (force-mode-line-update)))))

(defun egfx-wgpu--cleanup-buffer ()
  "Close the live `egfx-wgpu' canvas cleanly when viewer buffer is killed."
  (when (and egfx-wgpu--canvas (egfx-live-p egfx-wgpu--canvas))
    (ignore-errors (egfx-close egfx-wgpu--canvas)))
  (setq egfx-wgpu--canvas nil))

(defvar-keymap egfx-wgpu-mode-map
  :doc "Keymap for `egfx-wgpu-mode'."
  "p" #'egfx-wgpu-pause
  "SPC" #'egfx-wgpu-pause
  "c" #'egfx-wgpu-cycle-preset
  "1" (lambda () (interactive) (egfx-wgpu--switch-preset 'crystal))
  "2" (lambda () (interactive) (egfx-wgpu--switch-preset 'nebula))
  "3" (lambda () (interactive) (egfx-wgpu--switch-preset 'terrain))
  "4" (lambda () (interactive) (egfx-wgpu--switch-preset 'mesh3d))
  "r" (lambda () (interactive) (egfx-wgpu--ensure-viewer) (egfx-wgpu-reset-camera egfx-wgpu--canvas))
  "e" #'egfx-wgpu-live-shader
  "s" #'egfx-wgpu-snapshot
  "g" (lambda () (interactive) (when egfx-wgpu--canvas (egfx-refresh egfx-wgpu--canvas)))
  "q" #'quit-window
  "Q" #'kill-current-buffer)

(define-derived-mode egfx-wgpu-mode special-mode "WGPU"
  "Major mode hosting a live zero-copy Rust `wgpu' GPU surface.
Drag to orbit the 3D camera, scroll to zoom, press `1'/`2'/`3' to switch
WGSL presets, or press `e' to live-edit WGSL shaders with `C-c C-c'."
  :group 'egfx-wgpu
  (setq-local buffer-read-only t
              cursor-type nil
              truncate-lines t
              show-trailing-whitespace nil
              header-line-format '(:eval (egfx-wgpu--render-header-line)))
  (add-hook 'kill-buffer-hook #'egfx-wgpu--cleanup-buffer nil t))

(defun egfx-wgpu--switch-preset (preset)
  "Switch the active viewer buffer to PRESET."
  (egfx-wgpu--ensure-viewer)
  (egfx-wgpu-set-preset egfx-wgpu--canvas preset)
  (setq egfx-wgpu--preset preset)
  (force-mode-line-update)
  preset)

(defun egfx-wgpu-pause (&optional state)
  "Toggle shader animation pause in the current viewer, or set explicit STATE."
  (interactive)
  (egfx-wgpu--ensure-viewer)
  (let ((want (if (null state) (not egfx-wgpu--paused) (and state t))))
    (egfx-wgpu-set-params egfx-wgpu--canvas :paused want)
    (setq egfx-wgpu--paused want)
    (force-mode-line-update)
    want))

(defun egfx-wgpu-cycle-preset ()
  "Cycle through built-in `egfx-wgpu' showcase scenes.
Cycles `crystal' -> `nebula' -> `terrain' -> `mesh3d'."
  (interactive)
  (egfx-wgpu--ensure-viewer)
  (let* ((ring '(crystal nebula terrain mesh3d))
         (idx (or (cl-position egfx-wgpu--preset ring) -1))
         (next (nth (mod (1+ idx) (length ring)) ring)))
    (egfx-wgpu--switch-preset next)))

(defun egfx-wgpu-snapshot (&optional file)
  "Capture the current `wgpu' GPU frame via offscreen GPU readback.
When FILE is given (or with prefix arg), write a TIFF image to FILE;
otherwise return an Emacs image descriptor."
  (interactive (list (when current-prefix-arg
                       (read-file-name "Save GPU snapshot TIFF: " nil nil nil
                                       "egfx-wgpu-snapshot.tiff"))))
  (egfx-wgpu--ensure-viewer)
  (if (and (stringp file) (not (string-empty-p file)))
      (let ((tiff (egfx-snapshot egfx-wgpu--canvas :format 'tiff)))
        (unless tiff
          (signal 'egfx-wgpu-error '("GPU snapshot readback unavailable")))
        (let ((coding-system-for-write 'no-conversion))
          (with-temp-file file
            (set-buffer-multibyte nil)
            (insert tiff)))
        (message "egfx-wgpu: wrote GPU snapshot -> %s" file)
        file)
    (egfx-snapshot egfx-wgpu--canvas :format 'image)))

(defun egfx-wgpu-live-shader ()
  "Open a split WGSL editor buffer linked to the active `egfx-wgpu' viewer.
Press `C-c C-c' in the editor to hot-compile the shader on the live GPU."
  (interactive)
  (egfx-wgpu--ensure-viewer)
  (let* ((viewer-buf (current-buffer))
         (src (or (egfx-wgpu-get-shader egfx-wgpu--canvas)
                  "@fragment\nfn fs_main(in: VsOut) -> @location(0) vec4<f32> {\n    return vec4<f32>(in.uv, 0.5 + 0.5 * sin(u.time), 1.0);\n}\n"))
         (ed-buf (get-buffer-create (format "*egfx-wgpu WGSL: %s*" (buffer-name viewer-buf)))))
    (with-current-buffer ed-buf
      (erase-buffer)
      (insert src)
      (goto-char (point-min))
      (prog-mode)
      (setq-local egfx-wgpu--target-buffer viewer-buf
                  header-line-format
                  (propertize "  Live WGSL Editor  │  Press C-c C-c to hot-reload GPU shader"
                              'face 'mode-line-emphasis))
      (local-set-key
       (kbd "C-c C-c")
       (lambda ()
         (interactive)
         (let ((vbuf egfx-wgpu--target-buffer)
               (code (buffer-substring-no-properties (point-min) (point-max))))
           (unless (and (buffer-live-p vbuf)
                        (with-current-buffer vbuf
                          (and egfx-wgpu--canvas (egfx-live-p egfx-wgpu--canvas))))
             (user-error "Linked egfx-wgpu viewer is no longer live"))
           (condition-case err
               (with-current-buffer vbuf
                 (egfx-wgpu-set-shader egfx-wgpu--canvas code)
                 (setq egfx-wgpu--preset 'custom)
                 (force-mode-line-update)
                 (message "egfx-wgpu: shader hot-reloaded on GPU"))
             (error
              (message "egfx-wgpu compile error: %s" (error-message-string err))))))))
    (display-buffer-in-side-window ed-buf '((side . right) (window-width . 0.44)))
    (select-window (get-buffer-window ed-buf))
    ed-buf))

(defun egfx-wgpu-demo (&optional preset)
  "Launch an interactive zero-copy Rust `wgpu' 3D/WGSL viewer for PRESET."
  (interactive
   (list (when current-prefix-arg
           (intern (completing-read "WGSL preset: "
                                    (mapcar #'symbol-name egfx-wgpu--presets)
                                    nil t)))))
  (let* ((eff-preset (or preset egfx-wgpu-default-preset 'crystal))
         (buf (get-buffer-create (generate-new-buffer-name
                                  (format "*egfx-wgpu: %s*" eff-preset))))
         (win (progn
                (pop-to-buffer-same-window buf)
                (selected-window))))
    (with-current-buffer buf
      (egfx-wgpu-mode)
      (setq egfx-wgpu--preset eff-preset
            egfx-wgpu--paused nil
            egfx-wgpu--fps 0.0)
      (let ((cv (condition-case err
                    (egfx-wgpu-canvas
                     :in win
                     :preset eff-preset
                     :pacing 'vsync
                     :fps egfx-wgpu-default-fps
                     :on-event (lambda (ev) (egfx-wgpu--handle-event buf ev)))
                  (error
                   (kill-buffer buf)
                   (signal (car err) (cdr err))))))
        (setq egfx-wgpu--canvas cv)
        (when-let* ((info (egfx-wgpu-adapter-info)))
          (setq egfx-wgpu--adapter (or (plist-get info :name) "")))
        (force-mode-line-update)))
    buf))

(defun egfx-wgpu-doctor ()
  "Display an interactive diagnostic report for `egfx-wgpu'."
  (interactive)
  (let* ((egfx-caps (egfx-capabilities))
         (mod-path (egfx-wgpu--load-module))
         (adapter (egfx-wgpu-adapter-info))
         (report
          (list :egfx-gpu (plist-get egfx-caps :gpu)
                :egfx-gpu-api (plist-get egfx-caps :gpu-api)
                :native-module (and mod-path t)
                :native-module-path (and (stringp mod-path) mod-path)
                :native-module-error (and (not mod-path) egfx-wgpu--module-last-error)
                :provider-registered (and egfx-wgpu--egfx-registered t)
                :adapter adapter
                :presets egfx-wgpu--presets))
         (lines
          (list
           "egfx-wgpu Diagnostic Report"
           "==========================="
           (format "egfx GPU backend:     %s%s"
                   (if (plist-get report :egfx-gpu) "ready" "unavailable")
                   (if-let* ((api (plist-get report :egfx-gpu-api)))
                       (format " (%s)" api) ""))
           (format "Native module:        %s"
                   (cond
                    ((plist-get report :native-module-path)
                     (plist-get report :native-module-path))
                    ((plist-get report :native-module) "loaded")
                    ((plist-get report :native-module-error)
                     (format "unavailable (%s)" (plist-get report :native-module-error)))
                    (t "unavailable")))
           (format "egfx ABI registered:  %s"
                   (if (plist-get report :provider-registered) "yes" "no"))
           (format "wgpu adapter:         %s"
                   (if adapter
                       (format "%s (%s, %s)"
                               (or (plist-get adapter :name) "unknown")
                               (or (plist-get adapter :backend) "?")
                               (or (plist-get adapter :device-type) "?"))
                     "unavailable"))
           (format "Built-in presets:     %S" egfx-wgpu--presets))))
    (when (called-interactively-p 'any)
      (if noninteractive
          (princ (concat (mapconcat #'identity lines "\n") "\n"))
        (with-current-buffer (get-buffer-create "*egfx-wgpu-doctor*")
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (mapconcat #'identity lines "\n") "\n"))
          (special-mode)
          (goto-char (point-min))
          (display-buffer (current-buffer)))))
    report))

(provide 'egfx-wgpu-viewer)
;;; egfx-wgpu-viewer.el ends here
