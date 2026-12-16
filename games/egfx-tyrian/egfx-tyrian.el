;;; egfx-tyrian.el --- Hardware-accelerated native OpenTyrian shoot-'em-up for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Emacs GFX contributors

;; Author: Emacs GFX contributors
;; Version: 0.1.1
;; Package-Requires: ((emacs "29.1") (egfx "0.2.11") (egfx-game "0.1.0"))
;; Keywords: games, multimedia, gpu
;; URL: https://github.com/emacs-gfx/egfx-games

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Native hardware-accelerated OpenTyrian vertical scrolling shoot-'em-up host
;; inside GNU Emacs 29.1+.  Embeds pure-C GPLv2 OpenTyrian (v2.1.20260913)
;; behind `egfx''s C ABI v3 with zero external SDL2 dependency, Metal / D3D11 /
;; Vulkan crisp VGA pixel presentation, authentic AdLib OPL2 FM music & digital
;; SFX via shared `egfx-audio', customizable keyboard + mouse + Gamepad input,
;; and 1-click freeware Tyrian 2.1 data installation.
;;
;; Public API
;;
;; Load this package with (require 'egfx-tyrian) after adding this repository
;; and `egfx' to `load-path'.
;;
;; --- Configuration & Errors ---
;;
;; Error: egfx-tyrian-error
;; Root error signaled when an `egfx-tyrian' operation fails.
;;
;; Variable: egfx-tyrian-data-directory
;; Directory storing Tyrian 2.1 game data files (`tyrian1.lvl', `music.mus', ...).
;;
;; Variable: egfx-tyrian-saves-directory
;; Directory storing OpenTyrian configuration and saved campaigns.
;;
;; Variable: egfx-tyrian-data-url
;; Official freeware Tyrian 2.1 data archive URL.
;;
;; Variable: egfx-tyrian-default-fit
;; Default GPU aspect-fit policy for `egfx-tyrian' surfaces.
;;
;; Variable: egfx-tyrian-default-filter
;; Default pixel sampling filter for `egfx-tyrian' surfaces.
;;
;; Variable: egfx-tyrian-default-volume
;; Default audio volume (0.0 to 1.0) for `egfx-tyrian'.
;;
;; Variable: egfx-tyrian-mode-map
;; Keymap for `egfx-tyrian-mode' when Emacs holds keyboard focus.
;;
;; --- Data Installer, Entry Points & Controls ---
;;
;; Function: egfx-tyrian-data-ready-p (&optional dir)
;; Return non-nil when DIR (or `egfx-tyrian-data-directory') has Tyrian 2.1 data.
;;;###autoload (autoload 'egfx-tyrian-data-ready-p "egfx-tyrian" nil nil)
;;
;; Function: egfx-tyrian-install-data (&optional force)
;; Download and install freeware Tyrian 2.1 data into `egfx-tyrian-data-directory'.
;;;###autoload (autoload 'egfx-tyrian-install-data "egfx-tyrian" nil t)
;;
;; Function: egfx-tyrian-mode ()
;; Major mode hosting native OpenTyrian vertical shoot-'em-up over `egfx'.
;;;###autoload (autoload 'egfx-tyrian-mode "egfx-tyrian" nil t)
;;
;; Function: egfx-tyrian-play (&optional data-dir)
;; Launch native OpenTyrian inside an Emacs buffer.
;;;###autoload (autoload 'egfx-tyrian-play "egfx-tyrian" nil t)
;;
;; Function: egfx-tyrian-pause (&optional state)
;; Toggle pause in the active `egfx-tyrian' buffer, or set explicit STATE.
;;;###autoload (autoload 'egfx-tyrian-pause "egfx-tyrian" nil t)
;;
;; Function: egfx-tyrian-in-game-menu ()
;; Toggle OpenTyrian's own in-game menu (sends Escape into OpenTyrian).
;;;###autoload (autoload 'egfx-tyrian-in-game-menu "egfx-tyrian" nil t)
;;
;; Function: egfx-tyrian-toggle-mute ()
;; Toggle audio mute in the current `egfx-tyrian' buffer.
;;;###autoload (autoload 'egfx-tyrian-toggle-mute "egfx-tyrian" nil t)
;;
;; Function: egfx-tyrian-cycle-fit ()
;; Cycle aspect-fit mode (`contain' -> `integer' -> `fill').
;;;###autoload (autoload 'egfx-tyrian-cycle-fit "egfx-tyrian" nil t)
;;
;; Function: egfx-tyrian-cycle-filter ()
;; Toggle pixel sampling filter (`nearest' <-> `linear').
;;;###autoload (autoload 'egfx-tyrian-cycle-filter "egfx-tyrian" nil t)
;;
;; Function: egfx-tyrian-snapshot (&optional file)
;; Capture current rendered OpenTyrian frame as an Emacs image or write TIFF.
;;;###autoload (autoload 'egfx-tyrian-snapshot "egfx-tyrian" nil t)
;;
;; Function: egfx-tyrian-doctor ()
;; Return and display a diagnostic report for `egfx-tyrian'.
;;;###autoload (autoload 'egfx-tyrian-doctor "egfx-tyrian" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-tyrian")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-tyrian.el" dir))
                                (file-exists-p (expand-file-name "egfx-tyrian.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx)
(require 'egfx-tyrian-backend)
(require 'egfx-tyrian-data)
(require 'egfx-tyrian-app)

(provide 'egfx-tyrian)
;;; egfx-tyrian.el ends here
