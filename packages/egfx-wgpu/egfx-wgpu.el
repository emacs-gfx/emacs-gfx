;;; egfx-wgpu.el --- Zero-copy Rust wgpu direct-GPU & WGSL bridge for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.1.19
;; Package-Requires: ((emacs "29.1") (egfx "0.2.13"))
;; Keywords: multimedia, graphics, gpu, tools
;; URL: https://github.com/emacs-gfx/egfx-wgpu

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Zero-copy Rust `wgpu' direct-GPU surface and live WGSL shader bridge for
;; GNU Emacs 29.1+, built on `egfx' ABI v3.
;;
;; Adopts `egfx''s native OS graphics handle directly (`CAMetalLayer' on macOS,
;; `HWND' on Windows, X11/Wayland surface on Linux) so Rust `wgpu' presents
;; 3D / WGSL frames directly to the native swapchain (`render() => true`) with
;; zero CPU pixel copies, hardware VSync (`CADisplayLink`), full `egfx' window
;; clipping & occlusion hole-punching, GPU offscreen `egfx-snapshot' readback,
;; interactive 3D orbit camera input, and live WGSL hot-reloading inside Emacs.
;;
;; Public API
;;
;; Load this package with (require 'egfx-wgpu) after adding this repository
;; and `egfx' to `load-path'.  Only the interfaces listed below are supported
;; for use by other packages.  All unlisted symbols and implementation features
;; are internal, including names without a double hyphen.  Do not require files
;; below lisp/ from consumers.  This Commentary is the authoritative export list.
;;
;; --- Configuration & Errors ---
;;
;; Error: egfx-wgpu-error
;; Root error signaled when an `egfx-wgpu' operation fails.
;;
;; Variable: egfx-wgpu-default-preset
;; Default built-in WGSL GPU scene (`crystal', `nebula', or `terrain').
;;
;; Variable: egfx-wgpu-default-fps
;; Default target VSync frame rate for `egfx-wgpu' canvases.
;;
;; --- Direct-GPU Library API ---
;;
;; Function: egfx-wgpu-available-p (&optional frame)
;; Return non-nil when zero-copy Rust `wgpu' GPU rendering is usable on FRAME.
;;;###autoload (autoload 'egfx-wgpu-available-p "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-adapter-info ()
;; Return a plist describing the active `wgpu' GPU adapter, or nil if unavailable.
;;;###autoload (autoload 'egfx-wgpu-adapter-info "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-canvas (&key (in 'point) (columns 80) (rows 28) (width nil) (height nil) (margins '(0 0 0 0)) (x 0) (y 0) (background "#06080f") (corner-radius 0) (opacity 1.0) (transparent nil) (z-index 0) (pacing 'vsync) (fps nil) (preset nil) (shader nil) (key-mode 'emacs) (occlusion nil) (multi-window 'active-only) (on-key nil) (on-event nil) (backend nil))
;; Create and mount a zero-copy `egfx-canvas' driven directly by Rust `wgpu'.
;;;###autoload (autoload 'egfx-wgpu-canvas "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-set-shader (canvas wgsl-source)
;; Hot-compile and activate WGSL-SOURCE on live `egfx-wgpu' CANVAS.
;;;###autoload (autoload 'egfx-wgpu-set-shader "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-get-shader (canvas)
;; Return the currently active WGSL source string on live CANVAS, or nil.
;;;###autoload (autoload 'egfx-wgpu-get-shader "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-set-preset (canvas preset)
;; Switch live `egfx-wgpu' CANVAS to built-in WGSL PRESET (`crystal', `nebula', `terrain').
;;;###autoload (autoload 'egfx-wgpu-set-preset "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-set-params (canvas &key p0 p1 p2 p3 (paused nil paused-p) speed)
;; Update runtime parameters, pause state, or speed on live `egfx-wgpu' CANVAS.
;;;###autoload (autoload 'egfx-wgpu-set-params "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-reset-camera (canvas)
;; Reset the interactive 3D orbit camera on live `egfx-wgpu' CANVAS.
;;;###autoload (autoload 'egfx-wgpu-reset-camera "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-stats (canvas)
;; Return a status plist (adapter, backend, fps, frames, resolution) for CANVAS.
;;;###autoload (autoload 'egfx-wgpu-stats "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-load-texture (canvas png-path &optional filter)
;; Load PNG-PATH directly onto the GPU of CANVAS and return texture plist.
;;;###autoload (autoload 'egfx-wgpu-load-texture "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-upload-texture (canvas rgba-bytes width height &optional filter)
;; Upload raw RGBA-BYTES (WIDTH x HEIGHT x 4) to GPU of CANVAS.
;;;###autoload (autoload 'egfx-wgpu-upload-texture "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-destroy-texture (canvas tex-id)
;; Free GPU texture TEX-ID allocated on CANVAS.
;;;###autoload (autoload 'egfx-wgpu-destroy-texture "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-sprite-frame (canvas frame-vector &optional sprite-count)
;; Submit a hardware-instanced 2D sprite batch FRAME-VECTOR to CANVAS.
;;;###autoload (autoload 'egfx-wgpu-sprite-frame "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-set-mesh (canvas vertices indices)
;; Upload a 3D lit triangle mesh (VERTICES and INDICES float vectors) to CANVAS.
;;;###autoload (autoload 'egfx-wgpu-set-mesh "egfx-wgpu" nil nil)
;;
;; Function: egfx-wgpu-set-postfx (canvas mode &optional strength)
;; Set GPU Post-FX filter MODE (`none', `crt', `bloom', `vignette') on CANVAS.
;;;###autoload (autoload 'egfx-wgpu-set-postfx "egfx-wgpu" nil nil)
;;
;; --- Interactive Viewer, Live Shader Editor & Diagnostics ---
;;
;; Function: egfx-wgpu-mode ()
;; Major mode hosting a live zero-copy Rust `wgpu' GPU surface.
;;;###autoload (autoload 'egfx-wgpu-mode "egfx-wgpu" nil t)
;;
;; Function: egfx-wgpu-demo (&optional preset)
;; Launch an interactive zero-copy Rust `wgpu' 3D/WGSL viewer for PRESET.
;;;###autoload (autoload 'egfx-wgpu-demo "egfx-wgpu" nil t)
;;
;; Function: egfx-wgpu-pause (&optional state)
;; Toggle shader animation pause in the current viewer, or set explicit STATE.
;;;###autoload (autoload 'egfx-wgpu-pause "egfx-wgpu" nil t)
;;
;; Function: egfx-wgpu-cycle-preset ()
;; Cycle through built-in `egfx-wgpu' WGSL scenes (`crystal' -> `nebula' -> `terrain').
;;;###autoload (autoload 'egfx-wgpu-cycle-preset "egfx-wgpu" nil t)
;;
;; Function: egfx-wgpu-snapshot (&optional file)
;; Capture the current `wgpu' GPU frame via offscreen GPU readback.
;;;###autoload (autoload 'egfx-wgpu-snapshot "egfx-wgpu" nil t)
;;
;; Function: egfx-wgpu-live-shader ()
;; Open a split WGSL editor buffer linked to the active `egfx-wgpu' viewer.
;;;###autoload (autoload 'egfx-wgpu-live-shader "egfx-wgpu" nil t)
;;
;; Function: egfx-wgpu-doctor ()
;; Display an interactive diagnostic report for `egfx-wgpu'.
;;;###autoload (autoload 'egfx-wgpu-doctor "egfx-wgpu" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-wgpu")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-wgpu.el" dir))
                                (file-exists-p (expand-file-name "egfx-wgpu.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx)
(require 'egfx-wgpu-backend)
(require 'egfx-wgpu-api)
(require 'egfx-wgpu-viewer)

(provide 'egfx-wgpu)
;;; egfx-wgpu.el ends here
