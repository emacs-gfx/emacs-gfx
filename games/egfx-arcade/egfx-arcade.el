;;; egfx-arcade.el --- Unified GPU cover-wall game hub & WebGL runner for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.2.2
;; Package-Requires: ((emacs "29.1") (egfx "0.2.13") (egaf "0.1.11") (egfx-game "0.1.1") (egfx-retro "0.1.3") (egfx-doom "0.1.3") (egfx-tyrian "0.1.3"))
;; Keywords: games, multimedia, gpu
;; URL: https://github.com/emacs-gfx/egfx-games

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Top-level L3 GPU cover-wall game hub and curated WebGL/HTML5 runner for
;; Emacs, aggregating visually verified games across the `emacs-gfx' ecosystem:
;;   - L1 `egfx-game' (Starlight Meadow 3-world CC0 pixel platformer)
;;   - L2 `egfx-retro' (optional: Celeste Classic & Apotris via mGBA 60 FPS)
;;   - L2 `egfx-doom' (optional: Freedoom: Phase 1 native 3D FPS)
;;   - Built-in WebGL/HTML5 runner over optional `egfx-browser' (Slow Roads,
;;     Townscaper web demo, shapez web demo, TETR.IO, Lichess, 2048 + local
;;     COOP/COEP bundles)
;;
;; Displays real 16:9 HD gameplay cover art, a persistent bottom gameplay &
;; live controls preview bar, centered child-frame controls/rebind popups,
;; category filtering, search, favorites, playtime tracking, 1-click install,
;; full keyboard/mouse/gamepad navigation, and a global Boss Key.
;;
;; Public API
;;
;; Load this package with (require 'egfx-arcade) after adding `egfx',
;; `egfx-game', and this repository to `load-path'.
;;
;; --- Configuration & Library Store ---
;;
;; Variable: egfx-arcade-data-file
;; JSON file storing `egfx-arcade' favorites, recents, and playtime metrics.
;;
;; Variable: egfx-arcade-mode-map
;; Keymap for `egfx-arcade-mode' cover-wall launcher.
;;
;; Variable: egfx-arcade-webgame-directory
;; Local directory scanned for unzipped HTML5 / Godot-Web / WASM game bundles.
;;
;; Variable: egfx-arcade-webgame-profile
;; Isolated `egfx-browser' profile name storing WebGL/HTML5 game saves.
;;
;; Variable: egfx-arcade-webgame-prefer-offline
;; When non-nil, open-source WebGL/HTML5 titles with `:archive-url' install locally.
;;
;; Variable: egfx-arcade-webgame-catalog
;; Curated boutique catalog of high-aesthetic ad-free WebGL/HTML5 games.
;;
;; Variable: egfx-arcade-webgame-mode-map
;; Keymap active inside `egfx-arcade-webgame-mode' buffers.
;;
;; Function: egfx-arcade-register-game (manifest)
;; Register a custom game MANIFEST plist into `egfx-arcade'.
;;;###autoload (autoload 'egfx-arcade-register-game "egfx-arcade" nil nil)
;;
;; Function: egfx-arcade-catalog ()
;; Return the complete curated list of game manifests across all engines.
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
;; Function: egfx-arcade-record-playtime (game-id elapsed-seconds)
;; Accumulate ELAPSED-SECONDS of playtime for GAME-ID without incrementing plays.
;;;###autoload (autoload 'egfx-arcade-record-playtime "egfx-arcade" nil nil)
;;
;; --- WebGL / HTML5 Runner ---
;;
;; Variable: egfx-arcade-webgame-server-port
;; Preferred localhost TCP port for the shared offline WebGame HTTP server.
;;
;; Function: egfx-arcade-webgame-catalog-entries ()
;; Return combined list of local bundles and curated online WebGL/HTML5 games.
;;;###autoload (autoload 'egfx-arcade-webgame-catalog-entries "egfx-arcade" nil nil)
;;
;; Function: egfx-arcade-webgame-mode (&optional arg)
;; Minor mode marking an `egfx-browser' buffer as a chromeless WebGame viewport.
;;;###autoload (autoload 'egfx-arcade-webgame-mode "egfx-arcade" nil t)
;;
;; Function: egfx-arcade-webgame-play (&optional game)
;; Play a curated or locally discovered WebGL/HTML5 GAME.
;;;###autoload (autoload 'egfx-arcade-webgame-play "egfx-arcade" nil t)
;;
;; Function: egfx-arcade-webgame-open-dir (directory &optional title entry-file)
;; Serve local HTML5 / Godot 4 / itch.io bundle DIRECTORY over localhost HTTP.
;;;###autoload (autoload 'egfx-arcade-webgame-open-dir "egfx-arcade" nil t)
;;
;; Function: egfx-arcade-webgame-installed-dir (game-id)
;; Return local bundle directory for installed GAME-ID, or nil if absent.
;;;###autoload (autoload 'egfx-arcade-webgame-installed-dir "egfx-arcade" nil nil)
;;
;; Function: egfx-arcade-webgame-install (game-id &optional launch force)
;; Download and install an offline HTML5/WASM bundle for curated GAME-ID.
;;;###autoload (autoload 'egfx-arcade-webgame-install "egfx-arcade" nil t)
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
;; Set active category FILTER (`all', `offline', `webgame', `favorites', plus compatibility aliases).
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
;;
;; Function: egfx-arcade-quit ()
;; Close all active games and `*egfx-arcade*', returning to previous buffer.
;;;###autoload (autoload 'egfx-arcade-quit "egfx-arcade" nil t)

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
(require 'egaf)
(require 'egfx-game)
(require 'egfx-arcade-store)
(require 'egfx-arcade-webgame-server)
(require 'egfx-arcade-webgame)
(require 'egfx-arcade-manifest)
(require 'egfx-arcade-ui)

(provide 'egfx-arcade)
;;; egfx-arcade.el ends here
