;;; egfx-doom.el --- Hardware-accelerated 3D DOOM / Freedoom FPS host for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.1.1
;; Package-Requires: ((emacs "29.1") (egfx "0.2.11") (egfx-game "0.1.0"))
;; Keywords: games, multimedia, gpu
;; URL: https://github.com/emacs-gfx/egfx-games

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Native hardware-accelerated 3D DOOM / Freedoom first-person shooter host
;; inside GNU Emacs 29.1+.  Wraps open-source `doomgeneric' behind `egfx''s
;; C ABI v3 with Metal / Direct3D 11 / Vulkan pixel presentation, OS Pointer
;; Lock relative mouse turning, modern WASD + classic Arrow physical key
;; controls, native Gamepad support, real WAD DMX digital SFX plus pure-C11
;; MUS/FM background music via shared `egfx-audio', PWAD (`-file') mods, and
;; 1-click free open-source Freedoom Phase 1 & 2 installation.
;;
;; Public API
;;
;; Load this package with (require 'egfx-doom) after adding this repository
;; and `egfx' to `load-path'.
;;
;; --- Configuration & Errors ---
;;
;; Error: egfx-doom-error
;; Root error signaled when an `egfx-doom' operation fails.
;;
;; Variable: egfx-doom-wads-directory
;; Directory storing DOOM / Freedoom `.wad' IWAD files.
;;
;; Variable: egfx-doom-saves-directory
;; Directory storing DOOM configuration and saved game slots.
;;
;; Variable: egfx-doom-freedoom-url
;; Official open-source Freedoom release archive URL (BSD-3-Clause).
;;
;; Variable: egfx-doom-default-fit
;; Default GPU aspect-fit policy for `egfx-doom' surfaces.
;;
;; Variable: egfx-doom-default-filter
;; Default pixel sampling filter for `egfx-doom' surfaces.
;;
;; Variable: egfx-doom-default-volume
;; Default SFX volume (0.0 to 1.0) for `egfx-doom'.
;;
;; Variable: egfx-doom-mouse-sensitivity
;; Pointer Lock horizontal turning sensitivity multiplier for `egfx-doom'.
;;
;; Variable: egfx-doom-pointer-lock
;; When non-nil, enable OS Pointer Lock on click for 360-degree FPS mouse turning.
;;
;; Variable: egfx-doom-mode-map
;; Keymap for `egfx-doom-mode' when Emacs holds keyboard focus.
;;
;; --- WAD Discovery, Entry Points & Controls ---
;;
;; Function: egfx-doom-discover-wads ()
;; Return a sorted list of `.wad' files found in `egfx-doom-wads-directory'.
;;;###autoload (autoload 'egfx-doom-discover-wads "egfx-doom" nil nil)
;;
;; Function: egfx-doom-install-freedoom (&optional force phase)
;; Download and install free open-source Freedoom IWADs (Phase 1 & 2).
;;;###autoload (autoload 'egfx-doom-install-freedoom "egfx-doom" nil t)
;;
;; Function: egfx-doom-mode ()
;; Major mode hosting native 3D DOOM / Freedoom over `egfx'.
;;;###autoload (autoload 'egfx-doom-mode "egfx-doom" nil t)
;;
;; Function: egfx-doom-play (&optional wad pwads)
;; Launch 3D DOOM / Freedoom inside an Emacs buffer with optional PWADS.
;;;###autoload (autoload 'egfx-doom-play "egfx-doom" nil t)
;;
;; Function: egfx-doom-play-pwad (pwad &optional iwad)
;; Launch 3D DOOM / Freedoom loading custom PWAD file(s) over optional IWAD.
;;;###autoload (autoload 'egfx-doom-play-pwad "egfx-doom" nil t)
;;
;; Function: egfx-doom-pause (&optional state)
;; Toggle pause in the active `egfx-doom' buffer, or set explicit STATE.
;;;###autoload (autoload 'egfx-doom-pause "egfx-doom" nil t)
;;
;; Function: egfx-doom-in-game-menu ()
;; Toggle Doom's own in-game menu (sends `KEY_ESCAPE' into Doom).
;;;###autoload (autoload 'egfx-doom-in-game-menu "egfx-doom" nil t)
;;
;; Function: egfx-doom-toggle-pointer-lock ()
;; Toggle OS Pointer Lock (360-degree FPS mouse turning) on the Doom canvas.
;;;###autoload (autoload 'egfx-doom-toggle-pointer-lock "egfx-doom" nil t)
;;
;; Function: egfx-doom-toggle-mute ()
;; Toggle SFX mute in the current `egfx-doom' buffer.
;;;###autoload (autoload 'egfx-doom-toggle-mute "egfx-doom" nil t)
;;
;; Function: egfx-doom-cycle-fit ()
;; Cycle aspect-fit mode (`contain' -> `integer' -> `fill').
;;;###autoload (autoload 'egfx-doom-cycle-fit "egfx-doom" nil t)
;;
;; Function: egfx-doom-cycle-filter ()
;; Toggle pixel sampling filter (`nearest' <-> `linear').
;;;###autoload (autoload 'egfx-doom-cycle-filter "egfx-doom" nil t)
;;
;; Function: egfx-doom-snapshot (&optional file)
;; Capture current rendered 3D Doom frame as an Emacs image or write TIFF to FILE.
;;;###autoload (autoload 'egfx-doom-snapshot "egfx-doom" nil t)
;;
;; Function: egfx-doom-doctor ()
;; Return and display a diagnostic report for `egfx-doom'.
;;;###autoload (autoload 'egfx-doom-doctor "egfx-doom" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-doom")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-doom.el" dir))
                                (file-exists-p (expand-file-name "egfx-doom.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx)
(require 'egfx-doom-backend)
(require 'egfx-doom-iwad)
(require 'egfx-doom-app)

(provide 'egfx-doom)
;;; egfx-doom.el ends here
