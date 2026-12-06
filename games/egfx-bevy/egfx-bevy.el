;;; egfx-bevy.el --- Zero-copy Bevy 0.15 ECS 3D host for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (egfx "0.1.0") (egfx-wgpu "0.1.0") (egfx-game "0.1.0"))
;; Keywords: games, multimedia, gpu
;; URL: https://github.com/emacs-gfx/egfx-games

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Zero-copy Bevy 0.15 ECS (`World`, `Schedule`, `Component`, `Query`) 3D
;; host prototype mounted directly on Emacs's `egfx` GPU surface via
;; `egfx-wgpu-core`'s Rust `rlib` bridge, with interactive 3D orbit camera,
;; live Elisp-to-Bevy dynamic entity spawning, and a side-window ECS inspector.
;;
;; Public API
;;
;; Load this package with (require 'egfx-bevy) after adding `egfx' and this
;; repository to `load-path'.
;;
;; Error: egfx-bevy-error
;; Root error signaled when an `egfx-bevy' operation fails.
;;
;; Variable: egfx-bevy-mode-map
;; Keymap for `egfx-bevy-mode'.
;;
;; Function: egfx-bevy-mode ()
;; Major mode hosting a live zero-copy Bevy ECS 3D scene over `egfx'.
;;;###autoload (autoload 'egfx-bevy-mode "egfx-bevy" nil t)
;;
;; Function: egfx-bevy-demo ()
;; Launch the zero-copy Bevy 0.15 ECS 3D host prototype in Emacs.
;;;###autoload (autoload 'egfx-bevy-demo "egfx-bevy" nil t)
;;
;; Function: egfx-bevy-pause (&optional state)
;; Toggle Bevy ECS simulation pause, or set explicit STATE.
;;;###autoload (autoload 'egfx-bevy-pause "egfx-bevy" nil t)
;;
;; Function: egfx-bevy-spawn-cube (&optional x y z)
;; Spawn a dynamic bouncing 3D cube entity at (X, Y, Z) in the live Bevy World.
;;;###autoload (autoload 'egfx-bevy-spawn-cube "egfx-bevy" nil t)
;;
;; Function: egfx-bevy-inspect ()
;; Open a side-window buffer listing live Bevy ECS entities and transforms.
;;;###autoload (autoload 'egfx-bevy-inspect "egfx-bevy" nil t)
;;
;; Function: egfx-bevy-reset ()
;; Reset the live Bevy 3D World back to its initial entities.
;;;###autoload (autoload 'egfx-bevy-reset "egfx-bevy" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-bevy")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-bevy.el" dir))
                                (file-exists-p (expand-file-name "egfx-bevy.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx)
(require 'egfx-game)
(require 'egfx-bevy-app)

(provide 'egfx-bevy)
;;; egfx-bevy.el ends here
