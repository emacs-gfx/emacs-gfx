;;; egfx-bevy.el --- Prism Orbit 3D Bevy 0.15 ECS game & live Emacs ECS editor -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.1.26
;; Package-Requires: ((emacs "29.1") (egfx "0.2.22") (egfx-wgpu "0.1.26") (egfx-game "0.1.1"))
;; Keywords: games, multimedia, gpu
;; URL: https://github.com/emacs-gfx/egfx-games

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Zero-copy Bevy 0.15 ECS (`World`, `Schedule`, `Component`, `Query`) 3D
;; arcade action game (*Prism Orbit*) mounted directly on Emacs's `egfx` GPU
;; surface via `egfx-wgpu-core`'s Rust `rlib` bridge, with interactive 3D
;; orbit camera, WASD/Arrows/Gamepad controls, optional `egfx-audio` chimes,
;; live Elisp-to-Bevy entity spawning, and a clickable `*egfx-bevy-ecs*'
;; side-window ECS level editor.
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
;; Major mode hosting a live zero-copy Bevy 0.15 ECS 3D game over `egfx'.
;;;###autoload (autoload 'egfx-bevy-mode "egfx-bevy" nil t)
;;
;; Function: egfx-bevy-play (&optional start-loop)
;; Launch *Prism Orbit*, a playable 3D Bevy 0.15 ECS game in Emacs.
;;;###autoload (autoload 'egfx-bevy-play "egfx-bevy" nil t)
;;
;; Function: egfx-bevy-demo ()
;; Launch *Prism Orbit* (Bevy 0.15 ECS 3D game & live ECS editor) in Emacs.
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
;; Function: egfx-bevy-spawn-crystal (&optional x y z)
;; Spawn a collectible golden 3D prism crystal at (X, Y, Z) in the live stage.
;;;###autoload (autoload 'egfx-bevy-spawn-crystal "egfx-bevy" nil t)
;;
;; Function: egfx-bevy-spawn-hazard (&optional x z)
;; Spawn a patrolling crimson 3D sentinel hazard at (X, Z) in the live stage.
;;;###autoload (autoload 'egfx-bevy-spawn-hazard "egfx-bevy" nil t)
;;
;; Function: egfx-bevy-inspect ()
;; Open `*egfx-bevy-ecs*' live Bevy ECS entity inspector and 3D level editor.
;;;###autoload (autoload 'egfx-bevy-inspect "egfx-bevy" nil t)
;;
;; Function: egfx-bevy-reset ()
;; Reset *Prism Orbit* and its Bevy 3D World cleanly back to Stage 1.
;;;###autoload (autoload 'egfx-bevy-reset "egfx-bevy" nil t)
;;
;; Function: egfx-bevy-guide ()
;; Toggle the centered bilingual *Prism Orbit* controls & goal guide modal.
;;;###autoload (autoload 'egfx-bevy-guide "egfx-bevy" nil t)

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
