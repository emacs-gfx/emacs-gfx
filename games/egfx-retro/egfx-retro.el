;;; egfx-retro.el --- Hardware-accelerated Libretro retro game console for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.1.3
;; Package-Requires: ((emacs "29.1") (egfx "0.2.13") (egfx-game "0.1.1"))
;; Keywords: games, multimedia, gpu
;; URL: https://github.com/emacs-gfx/egfx-games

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

;; Cross-platform hardware-accelerated Libretro retro console host inside
;; GNU Emacs 29.1+.
;;
;; Runs any standard Libretro core (NES, SNES, GBA, GB/GBC, Genesis, PS1, etc.)
;; via runtime `dlopen'/`LoadLibrary', plus a built-in zero-ROM HD 960x600
;; 60 FPS arcade demo (`M-x egfx-retro-demo'), presenting crisp pixel art or
;; smooth HD frames through `egfx''s native Metal / Direct3D 11 / Vulkan
;; blitter with aspect-fit (`contain' / `integer' / `fill'), `nearest'/`linear'
;; filtering, low-latency OS-native PCM audio, canonical physical keyboard
;; input, save states, and `transient' controls.
;;
;; Public API
;;
;; Load this package with (require 'egfx-retro) after adding this repository
;; and `egfx' to `load-path'.  Only the interfaces listed below are supported
;; for use by other packages.  All unlisted symbols and implementation features
;; are internal, including names without a double hyphen.  Do not require files
;; below lisp/ from consumers.  This Commentary is the authoritative export list.
;;
;; --- Configuration & Errors ---
;;
;; Error: egfx-retro-error
;; Root error signaled when an `egfx-retro' operation fails.
;;
;; Variable: egfx-retro-cores-directory
;; Directory or list of directories searched for installed Libretro cores.
;;
;; Variable: egfx-retro-roms-directory
;; Optional default directory used when prompting for a ROM in `egfx-retro-open'.
;;
;; Variable: egfx-retro-saves-directory
;; Directory storing persistent SRAM files and save-state slots.
;;
;; Variable: egfx-retro-system-directory
;; Directory storing optional Libretro system/BIOS files.
;;
;; Variable: egfx-retro-default-fit
;; Default pixel blitter aspect-fit policy (`contain', `integer', or `fill').
;;
;; Variable: egfx-retro-default-filter
;; Default GPU texture sampling filter (`nearest' or `linear').
;;
;; Variable: egfx-retro-default-volume
;; Default audio volume for `egfx-retro' sessions (0.0 to 1.0).
;;
;; Variable: egfx-retro-auto-pause-on-blur
;; When non-nil, automatically pause emulation when the game loses raw key focus.
;;
;; Variable: egfx-retro-buildbot-base-url
;; Base URL for official Libretro nightly core builds.
;;
;; Variable: egfx-retro-core-catalog
;; Curated catalog of official Libretro cores available for 1-click install.
;;
;; Variable: egfx-retro-game-catalog
;; Curated catalog of legal free/open-source ROMs and fantasy console carts.
;;
;; --- Entry Points, Modes & Diagnostics ---
;;
;; Function: egfx-retro-mode ()
;; Major mode hosting a hardware-accelerated `egfx-retro' game surface.
;;;###autoload (autoload 'egfx-retro-mode "egfx-retro" nil t)
;;
;; Function: egfx-retro-demo ()
;; Launch the built-in HD 960x600 60 FPS Retro Brick Breaker arcade demo.
;;;###autoload (autoload 'egfx-retro-demo "egfx-retro" nil t)
;;
;; Function: egfx-retro-open (core &optional rom)
;; Launch Libretro CORE with optional ROM file in a new `egfx-retro' buffer.
;;;###autoload (autoload 'egfx-retro-open "egfx-retro" nil t)
;;
;; Function: egfx-retro-discover-cores ()
;; Return a sorted list of installed Libretro core paths found on disk.
;;;###autoload (autoload 'egfx-retro-discover-cores "egfx-retro" nil nil)
;;
;; Function: egfx-retro-core-download-url (core-id &optional sys-type sys-config)
;; Return official Libretro Buildbot zip URL for CORE-ID.
;;;###autoload (autoload 'egfx-retro-core-download-url "egfx-retro" nil nil)
;;
;; Function: egfx-retro-install-core (core-id &optional force)
;; Download and install official Libretro core CORE-ID from Libretro Buildbot.
;;;###autoload (autoload 'egfx-retro-install-core "egfx-retro" nil t)
;;
;; Function: egfx-retro-install-game (game-id &optional launch)
;; Install legal open-source game GAME-ID and its matching Libretro core.
;;;###autoload (autoload 'egfx-retro-install-game "egfx-retro" nil t)
;;
;; Function: egfx-retro-game-installed-path (game-id)
;; Return installed entry path for catalog GAME-ID, `t' for ROM-less cores, or nil.
;;;###autoload (autoload 'egfx-retro-game-installed-path "egfx-retro" nil nil)
;;
;; Function: egfx-retro-doctor ()
;; Display an interactive diagnostic report for `egfx-retro'.
;;;###autoload (autoload 'egfx-retro-doctor "egfx-retro" nil t)
;;
;; --- Session Controls & Menu ---
;;
;; Function: egfx-retro-pause (&optional state)
;; Toggle pause in the current `egfx-retro' buffer, or set explicit STATE.
;;;###autoload (autoload 'egfx-retro-pause "egfx-retro" nil t)
;;
;; Function: egfx-retro-reset ()
;; Soft-reset the active game in the current `egfx-retro' buffer.
;;;###autoload (autoload 'egfx-retro-reset "egfx-retro" nil t)
;;
;; Function: egfx-retro-select-slot (slot)
;; Select numeric save-state SLOT (`0' through `9') in the current buffer.
;;;###autoload (autoload 'egfx-retro-select-slot "egfx-retro" nil t)
;;
;; Function: egfx-retro-save-state (&optional slot)
;; Save emulator state into SLOT (defaults to current buffer's active slot).
;;;###autoload (autoload 'egfx-retro-save-state "egfx-retro" nil t)
;;
;; Function: egfx-retro-load-state (&optional slot)
;; Restore emulator state from SLOT (defaults to current buffer's active slot).
;;;###autoload (autoload 'egfx-retro-load-state "egfx-retro" nil t)
;;
;; Function: egfx-retro-state-slots ()
;; Return a list of plists describing save-state slots 0..9 for this game.
;;;###autoload (autoload 'egfx-retro-state-slots "egfx-retro" nil nil)
;;
;; Function: egfx-retro-save-slots ()
;; Open visual save-slot picker listing slots 0..9 with `.tiff' thumbnails.
;;;###autoload (autoload 'egfx-retro-save-slots "egfx-retro" nil t)
;;
;; Function: egfx-retro-rewind (&optional steps)
;; Rewind gameplay by STEPS snapshots (default 1) in the in-memory ring buffer.
;;;###autoload (autoload 'egfx-retro-rewind "egfx-retro" nil t)
;;
;; Function: egfx-retro-toggle-mute ()
;; Toggle audio mute in the current `egfx-retro' buffer.
;;;###autoload (autoload 'egfx-retro-toggle-mute "egfx-retro" nil t)
;;
;; Function: egfx-retro-set-speed (multiplier)
;; Set emulation speed MULTIPLIER (0.25 to 8.0) in the current buffer.
;;;###autoload (autoload 'egfx-retro-set-speed "egfx-retro" nil t)
;;
;; Function: egfx-retro-toggle-fast-forward ()
;; Toggle 2x fast-forward speed in the current `egfx-retro' buffer.
;;;###autoload (autoload 'egfx-retro-toggle-fast-forward "egfx-retro" nil t)
;;
;; Function: egfx-retro-cycle-fit ()
;; Cycle aspect-fit mode (`contain' -> `integer' -> `fill') on the live surface.
;;;###autoload (autoload 'egfx-retro-cycle-fit "egfx-retro" nil t)
;;
;; Function: egfx-retro-cycle-filter ()
;; Toggle pixel sampling filter (`nearest' <-> `linear') on the live surface.
;;;###autoload (autoload 'egfx-retro-cycle-filter "egfx-retro" nil t)
;;
;; Function: egfx-retro-cycle-shader ()
;; Cycle retro display shader (`none' -> `crt' -> `lcd') on the live surface.
;;;###autoload (autoload 'egfx-retro-cycle-shader "egfx-retro" nil t)
;;
;; Function: egfx-retro-set-option (key value)
;; Set Libretro core option KEY to VALUE in the current `egfx-retro' buffer.
;;;###autoload (autoload 'egfx-retro-set-option "egfx-retro" nil t)
;;
;; Function: egfx-retro-snapshot (&optional file)
;; Capture the current rendered frame as an Emacs image or write to FILE.
;;;###autoload (autoload 'egfx-retro-snapshot "egfx-retro" nil t)
;;
;; Function: egfx-retro-menu ()
;; Control menu for the active `egfx-retro' game session.
;;;###autoload (autoload 'egfx-retro-menu "egfx-retro" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-retro")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-retro.el" dir))
                                (file-exists-p (expand-file-name "egfx-retro.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx)
(require 'egfx-retro-backend)
(require 'egfx-retro-shell)
(require 'egfx-retro-app)
(require 'egfx-retro-install)

(provide 'egfx-retro)
;;; egfx-retro.el ends here
