;;; egfx-arcade.el --- Unified GPU cover-wall game hub for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (egfx "0.1.0"))
;; Keywords: games, multimedia, gpu
;; URL: https://github.com/emacs-gfx/egfx-arcade

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Unified GPU-rendered cover-wall game hub and launcher aggregating all four
;; content springs of the `emacs-gfx' game ecosystem:
;;   - `egfx-retro' (Libretro consoles + TIC-80 / WASM-4 fantasy consoles)
;;   - `egfx-webgame' (WebGL2 / WebGPU / WASM / Godot-Web / PICO-8 Web)
;;   - Native 3D hosts (`egfx-doom', `egfx-bevy', `egfx-wgpu')
;;   - Emacs-native live-coding games (`egfx-platformer' + `egfx-game')
;;
;; Provides category filtering, search, favorites, playtime tracking, 1-click
;; open-source game installation, full keyboard/mouse/gamepad navigation, and
;; a global Boss Key (`M-x egfx-arcade-boss-key').
;;
;; Public API
;;
;; Load this package with (require 'egfx-arcade) after adding `egfx' and this
;; repository to `load-path'.
;;
;; --- Configuration & Library Store ---
;;
;; Variable: egfx-arcade-data-file
;; JSON file storing `egfx-arcade' favorites, recents, and playtime metrics.
;;
;; Variable: egfx-arcade-mode-map
;; Keymap for `egfx-arcade-mode' cover-wall launcher.
;;
;; Function: egfx-arcade-register-game (manifest)
;; Register a custom game MANIFEST plist into `egfx-arcade'.
;;;###autoload (autoload 'egfx-arcade-register-game "egfx-arcade" nil nil)
;;
;; Function: egfx-arcade-catalog ()
;; Return the complete unified list of game manifests across all engines.
;;;###autoload (autoload 'egfx-arcade-catalog "egfx-arcade" nil nil)
;;
;; Function: egfx-arcade-find-game (id-or-title)
;; Find unified game manifest matching ID-OR-TITLE, or nil.
;;;###autoload (autoload 'egfx-arcade-find-game "egfx-arcade" nil nil)
;;
;; Function: egfx-arcade-game-stats (game-id)
;; Return detached stats plist for GAME-ID (`:favorite', `:plays', `:last-played', `:seconds').
;;;###autoload (autoload 'egfx-arcade-game-stats "egfx-arcade" nil nil)
;;
;; Function: egfx-arcade-toggle-favorite (game-id)
;; Toggle favorite status of GAME-ID and persist to disk.
;;;###autoload (autoload 'egfx-arcade-toggle-favorite "egfx-arcade" nil nil)
;;
;; Function: egfx-arcade-record-launch (game-id &optional elapsed-seconds)
;; Record a launch (and optional ELAPSED-SECONDS) for GAME-ID.
;;;###autoload (autoload 'egfx-arcade-record-launch "egfx-arcade" nil nil)
;;
;; --- Launcher UI & Global Boss Key ---
;;
;; Function: egfx-arcade-mode ()
;; Major mode hosting the `egfx-arcade' GPU cover-wall game launcher.
;;;###autoload (autoload 'egfx-arcade-mode "egfx-arcade" nil t)
;;
;; Function: egfx-arcade ()
;; Open the unified `egfx-arcade' GPU cover-wall game hub.
;;;###autoload (autoload 'egfx-arcade "egfx-arcade" nil t)
;;
;; Function: egfx-arcade-set-filter (filter)
;; Set active category FILTER (`all', `installed', `favorites', `game', `retro', `webgame', `3d').
;;;###autoload (autoload 'egfx-arcade-set-filter "egfx-arcade" nil t)
;;
;; Function: egfx-arcade-search (query)
;; Filter `egfx-arcade' cover-wall by substring QUERY (empty clears search).
;;;###autoload (autoload 'egfx-arcade-search "egfx-arcade" nil t)
;;
;; Function: egfx-arcade-move (delta)
;; Move selected poster cursor by DELTA cards.
;;;###autoload (autoload 'egfx-arcade-move "egfx-arcade" nil nil)
;;
;; Function: egfx-arcade-launch-selected ()
;; Launch (installing first if needed) the currently selected game poster.
;;;###autoload (autoload 'egfx-arcade-launch-selected "egfx-arcade" nil t)
;;
;; Function: egfx-arcade-favorite-selected ()
;; Toggle favorite star on the currently selected game poster.
;;;###autoload (autoload 'egfx-arcade-favorite-selected "egfx-arcade" nil t)
;;
;; Function: egfx-arcade-boss-key ()
;; Globally mute all audio, pause all active games, and switch back to code.
;;;###autoload (autoload 'egfx-arcade-boss-key "egfx-arcade" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-arcade")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-arcade.el" dir))
                                (file-exists-p (expand-file-name "egfx-arcade.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx)
(require 'egfx-arcade-store)
(require 'egfx-arcade-manifest)
(require 'egfx-arcade-ui)

(provide 'egfx-arcade)
;;; egfx-arcade.el ends here
