;;; egfx-wgpu-api.el --- Public Elisp library API for direct wgpu GPU surfaces -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Reusable L1 direct-GPU library API for downstream Emacs graphics apps and
;; games built atop `egfx' + Rust `wgpu'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-wgpu-backend)

(defgroup egfx-wgpu nil
  "Zero-copy Rust wgpu direct-GPU surface and live WGSL shader bridge for Emacs."
  :group 'multimedia
  :prefix "egfx-wgpu-")

(defcustom egfx-wgpu-default-preset 'crystal
  "Default built-in WGSL GPU scene for newly created `egfx-wgpu' canvases.
Recognized symbols are `crystal', `nebula', and `terrain'."
  :type '(choice (const :tag "Crystal (3D raymarched sculpture)" crystal)
                 (const :tag "Nebula (volumetric aurora)" nebula)
                 (const :tag "Terrain (3D alpine ridge)" terrain))
  :group 'egfx-wgpu)

(defcustom egfx-wgpu-default-fps 60
  "Default target VSync frame rate for `egfx-wgpu' canvases."
  :type 'integer
  :group 'egfx-wgpu)

(defconst egfx-wgpu--presets '(crystal nebula terrain)
  "Ordered list of built-in WGSL GPU shader presets.")

(defun egfx-wgpu-available-p (&optional frame)
  "Return non-nil when zero-copy Rust `wgpu' GPU rendering is usable on FRAME."
  (let ((f (or frame (selected-frame))))
    (and (not noninteractive)
         (display-graphic-p f)
         (egfx-available-p 'native-gpu f)
         (egfx-wgpu--load-module)
         egfx-wgpu--egfx-registered
         (fboundp 'egfx-wgpu--native-available-p)
         (egfx-wgpu--native-available-p)
         t)))

(defun egfx-wgpu-adapter-info ()
  "Return a plist describing the active `wgpu' GPU adapter, or nil if unavailable."
  (when (and (egfx-wgpu--load-module)
             (fboundp 'egfx-wgpu--native-adapter-info))
    (when-let* ((raw (egfx-wgpu--native-adapter-info)))
      (egfx-wgpu--parse-kv-lines raw))))

(cl-defun egfx-wgpu-canvas
    (&key (in 'point)
          (columns 80)
          (rows 28)
          (width nil)
          (height nil)
          (margins '(0 0 0 0))
          (x 0)
          (y 0)
          (background "#06080f")
          (corner-radius 0)
          (opacity 1.0)
          (transparent nil)
          (z-index 0)
          (pacing 'vsync)
          (fps nil)
          (preset nil)
          (shader nil)
          (key-mode 'emacs)
          (occlusion nil)
          (multi-window 'active-only)
          (on-event nil)
          (backend nil))
  "Create and mount a zero-copy `egfx-canvas' driven directly by Rust `wgpu'.
IN accepts any `egfx-canvas' mount target (`point', window, overlay, frame,
or `detached').  PRESET selects a built-in WGSL scene (`crystal', `nebula',
or `terrain'); SHADER optionally compiles custom WGSL immediately on mount."
  (let* ((use-mock (or (eq backend 'mock) (eq egfx-default-backend 'mock)))
         (target-frame (cond
                        ((windowp in) (and (window-live-p in) (window-frame in)))
                        ((framep in) in)
                        (t (selected-frame))))
         (eff-backend (cond
                       (use-mock 'mock)
                       ((egfx-wgpu-available-p target-frame) 'native-gpu)
                       (t nil)))
         (eff-preset (or preset egfx-wgpu-default-preset 'crystal))
         (eff-fps (or fps egfx-wgpu-default-fps 60)))
    (unless (memq eff-preset egfx-wgpu--presets)
      (user-error "Unsupported egfx-wgpu preset: %S (valid: %S)"
                  eff-preset egfx-wgpu--presets))
    (unless eff-backend
      (signal 'egfx-wgpu-error
              (list (or egfx-wgpu--module-last-error
                        "Hardware GPU backend or egfx-wgpu-native module unavailable"))))
    (let ((cv (egfx-canvas
               :in in
               :columns columns
               :rows rows
               :width width
               :height height
               :margins margins
               :x x
               :y y
               :background background
               :corner-radius corner-radius
               :opacity opacity
               :transparent transparent
               :z-index z-index
               :pacing pacing
               :fps eff-fps
               :key-mode key-mode
               :occlusion occlusion
               :multi-window multi-window
               :backend eff-backend
               :fallback (if use-mock '(mock) '(ascii))
               :on-drag #'ignore
               :on-wheel #'ignore
               :on-native-event on-event
               :native-renderer 'egfx-wgpu
               :native-args (symbol-name eff-preset))))
      (unless (and cv (egfx-live-p cv)
                   (eq (plist-get (egfx-canvas-info cv) :backend) eff-backend))
        (when (and cv (egfx-live-p cv))
          (egfx-close cv))
        (signal 'egfx-wgpu-error '("Failed to create direct wgpu GPU canvas")))
      (when (and (stringp shader) (not (string-empty-p shader)))
        (condition-case err
            (egfx-wgpu-set-shader cv shader)
          (error
           (egfx-close cv)
           (signal (car err) (cdr err)))))
      cv)))

(defun egfx-wgpu-set-shader (canvas wgsl-source)
  "Hot-compile and activate WGSL-SOURCE on live `egfx-wgpu' CANVAS.
Signals `egfx-wgpu-error' with the GPU compiler diagnostic on invalid WGSL
while preserving the previously active shader."
  (unless (and (stringp wgsl-source) (not (string-empty-p wgsl-source)))
    (user-error "WGSL shader source must be a non-empty string"))
  (egfx-wgpu--call canvas 'set-shader wgsl-source))

(defun egfx-wgpu-get-shader (canvas)
  "Return the currently active WGSL source string on live CANVAS, or nil."
  (let ((res (egfx-wgpu--call canvas 'get-shader)))
    (and (stringp res) res)))

(defun egfx-wgpu-set-preset (canvas preset)
  "Switch live `egfx-wgpu' CANVAS to a built-in WGSL PRESET.
PRESET is one of `crystal', `nebula', or `terrain'."
  (let ((sym (if (stringp preset) (intern preset) preset)))
    (unless (memq sym egfx-wgpu--presets)
      (user-error "Unknown egfx-wgpu preset: %S (valid: %S)" sym egfx-wgpu--presets))
    (egfx-wgpu--call canvas 'set-preset (symbol-name sym))))

(cl-defun egfx-wgpu-set-params (canvas &key p0 p1 p2 p3 paused speed)
  "Update runtime parameters, pause state, or speed on live `egfx-wgpu' CANVAS."
  (when (or p0 p1 p2 p3)
    (egfx-wgpu--call canvas 'set-params
                     (and p0 (float p0))
                     (and p1 (float p1))
                     (and p2 (float p2))
                     (and p3 (float p3))))
  (when speed
    (unless (and (numberp speed) (>= speed 0.0) (<= speed 8.0))
      (user-error "Speed must be in 0.0..8.0: %S" speed))
    (egfx-wgpu--call canvas 'set-speed (float speed)))
  (when (memq paused '(t nil))
    (egfx-wgpu--call canvas 'set-paused paused))
  t)

(defun egfx-wgpu-reset-camera (canvas)
  "Reset the interactive 3D orbit camera on live `egfx-wgpu' CANVAS."
  (egfx-wgpu--call canvas 'reset-camera))

(defun egfx-wgpu-stats (canvas)
  "Return a status plist (adapter, backend, fps, frames, resolution) for CANVAS."
  (let ((raw (egfx-wgpu--call canvas 'stats)))
    (if (stringp raw)
        (egfx-wgpu--parse-kv-lines raw)
      (egfx-canvas-info canvas))))

(provide 'egfx-wgpu-api)
;;; egfx-wgpu-api.el ends here
