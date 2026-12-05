;;; egfx-platformer.el --- High-polish CC0 2D pixel platformer built on egfx-game -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (egfx-game "0.1.0"))
;; Keywords: games, multimedia, gpu
;; URL: https://github.com/emacs-gfx/egfx-platformer

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; High-polish 60 FPS GPU 2D platformer showcase built atop `egfx-game',
;; `egfx-wgpu' 2.0, and `egfx-audio' using official CC0 1.0 Kenney Pixel
;; Platformer sprite atlases, Tiled `.tmj' levels, synthesized SFX, GPU
;; Post-FX (`crt' / `bloom'), and Emacs-native live-coding file-save tuning.
;;
;; Public API
;;
;; Load this package with (require 'egfx-platformer) after adding `egfx',
;; `egfx-wgpu', `egfx-audio', `egfx-game', and this repository to `load-path'.
;;
;; Function: egfx-platformer-play (&optional start-loop)
;; Launch the CC0 Kenney Pixel Platformer showcase game in Emacs.
;;;###autoload (autoload 'egfx-platformer-play "egfx-platformer" nil t)
;;
;; Function: egfx-platformer-live-tune ()
;; Open `assets/tuning.el' in a side window for zero-restart live tuning.
;;;###autoload (autoload 'egfx-platformer-live-tune "egfx-platformer" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-platformer")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-platformer.el" dir))
                                (file-exists-p (expand-file-name "egfx-platformer.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx-game)
(require 'egfx-platformer-app)

(provide 'egfx-platformer)
;;; egfx-platformer.el ends here
