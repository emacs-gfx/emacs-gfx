;;; egfx-game.el --- L1 game common layer, centered popups, IoC keys & 2D engine -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors

;; Author: ETAF contributors
;; Version: 0.1.1
;; Package-Requires: ((emacs "29.1") (egfx "0.2.13") (egfx-wgpu "0.1.19") (egfx-audio "0.1.3"))
;; Keywords: games, multimedia, gpu
;; URL: https://github.com/emacs-gfx/egfx-games

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Shared L1 game foundation for GNU Emacs 29.1+, built cleanly atop `egfx'
;; (with optional lazy `egfx-wgpu' and `egfx-audio' loaded only when running
;; 2D GPU games).
;;
;; Provides:
;;   - Bilingual localization helpers (`egfx-game-t', `egfx-game-format-duration')
;;   - Unified IoC game session shell (`egfx-game-shell-register-session',
;;     `egfx-game-shell-boss-key', `egfx-game-playtime-hook', shared HUD buttons
;;     and single-layer focus handoff)
;;   - Centered floating child-frame controls popup (`egfx-game-guide-show')
;;     and injectable hub return callback (`egfx-game-hub-function')
;;   - Inversion-of-control schema-registered keybinding store & centered
;;     interactive rebinding modal (`egfx-game-keys-register', `egfx-game-keys-customize')
;;   - Fixed-timestep 60 Hz 2D GPU game framework (input, Sprite Atlas, Tiled
;;     `.tmj' tilemaps, 5x7 pixel bitmap text, camera, AABB/tile collision,
;;     zero-GC fixed particle pools, saves, hot-reload)
;;   - Built-in 3-world Kenney CC0 pixel platformer (`egfx-game-starlight-play')
;;   - Built-in 60 FPS GPU neon bullet-heaven roguelite (`egfx-game-neon-play')
;;
;; Public API
;;
;; Load this package with (require 'egfx-game) after adding `egfx' and this
;; repository to `load-path'.
;;
;; --- Configuration & Errors ---
;;
;; Error: egfx-game-error
;; Root error signaled when an `egfx-game' operation fails.
;;
;; Variable: egfx-game-language
;; Display language for the EGFX game ecosystem (`auto', `en', `zh-cn').
;;
;; Variable: egfx-game-guide-auto-open
;; When non-nil, show the centered controls popup on launching a game.
;;
;; Variable: egfx-game-hub-function
;; Optional zero-arg function invoked to return to an upper-layer game hub.
;;
;; Variable: egfx-game-keys-file
;; JSON file persisting user-customized game keybindings across sessions.
;;
;; Hook: egfx-game-keys-change-hook
;; Hook run with `(PROFILE)' whenever keybindings for PROFILE are updated.
;;
;; Option: egfx-game-gamepad-confirm-style
;; UI menu confirm/back style (`auto', `nintendo', or `xbox'; default `auto').
;;
;; Hook: egfx-game-playtime-hook
;; Hook run with `(GAME-ID ELAPSED-SECONDS)' when a game session finishes or flushes playtime.
;;
;; Variable: egfx-game-mode-map
;; Keymap for `egfx-game-mode' when Emacs holds focus.
;;
;; --- Bilingual Localization (i18n) ---
;;
;; Function: egfx-game-current-language ()
;; Return active display language symbol (`zh-cn' or `en').
;;;###autoload (autoload 'egfx-game-current-language "egfx-game" nil nil)
;;
;; Function: egfx-game-zh-p ()
;; Return non-nil when active display language is Simplified Chinese.
;;;###autoload (autoload 'egfx-game-zh-p "egfx-game" nil nil)
;;
;; Function: egfx-game-t (en-or-plist &optional zh)
;; Resolve localized text from EN-OR-PLIST and optional ZH string.
;;;###autoload (autoload 'egfx-game-t "egfx-game" nil nil)
;;
;; Function: egfx-game-format-duration (seconds)
;; Format integer or float SECONDS as a concise localized duration string.
;;;###autoload (autoload 'egfx-game-format-duration "egfx-game" nil nil)
;;
;; --- Unified Game Session Shell, Playtime & Boss Key ---
;;
;; Function: egfx-game-shell-register-session (&key buffer game-id title pause-fn resume-fn mute-fn focus-fn)
;; Register a live game session and playtime tracker for BUFFER.
;;;###autoload (autoload 'egfx-game-shell-register-session "egfx-game" nil nil)
;;
;; Function: egfx-game-shell-set-paused (buffer paused-p)
;; Update pause state of registered session in BUFFER, excluding paused time.
;;;###autoload (autoload 'egfx-game-shell-set-paused "egfx-game" nil nil)
;;
;; Function: egfx-game-shell-flush-playtime (&optional buffer)
;; Flush active accumulated playtime for BUFFER and emit `egfx-game-playtime-hook'.
;;;###autoload (autoload 'egfx-game-shell-flush-playtime "egfx-game" nil nil)
;;
;; Function: egfx-game-shell-unregister-session (&optional buffer)
;; Flush playtime and remove registered game session for BUFFER.
;;;###autoload (autoload 'egfx-game-shell-unregister-session "egfx-game" nil nil)
;;
;; Function: egfx-game-shell-active-sessions ()
;; Prune dead buffers and return detached list of live session plists.
;;;###autoload (autoload 'egfx-game-shell-active-sessions "egfx-game" nil nil)
;;
;; Function: egfx-game-shell-boss-key (&optional hide-buffers)
;; Pause and mute every active registered game session across all engines.
;;;###autoload (autoload 'egfx-game-shell-boss-key "egfx-game" nil t)
;;
;; Function: egfx-game-shell-hl-button (label action &optional help-echo face)
;; Build clickable `header-line' button LABEL running ACTION with HELP-ECHO and FACE.
;;;###autoload (autoload 'egfx-game-shell-hl-button "egfx-game" nil nil)
;;
;; Function: egfx-game-shell-focus-indicator (focused-p &optional focus-fn)
;; Return bilingual clickable focus status badge for `header-line'.
;;;###autoload (autoload 'egfx-game-shell-focus-indicator "egfx-game" nil nil)
;;
;; Function: egfx-game-shell-grab-focus (canvas &optional buffer)
;; Hand OS raw keyboard focus to live CANVAS with one bounded post-modal retry.
;;;###autoload (autoload 'egfx-game-shell-grab-focus "egfx-game" nil nil)
;;
;; Function: egfx-game-shell-quit (&optional exit-all)
;; Cleanly close and kill the current game buffer (and return to hub or Emacs).
;;;###autoload (autoload 'egfx-game-shell-quit "egfx-game" nil t)
;;
;; Function: egfx-game-shell-handle-gamepad (buffer ev &optional guide-fn instant-select)
;; Route ESC and gamepad menu/hub triggers and modal navigation for BUFFER.
;;;###autoload (autoload 'egfx-game-shell-handle-gamepad "egfx-game" nil nil)
;;
;; Function: egfx-game-gamepad-nintendo-p (&optional pad-id)
;; Return non-nil when UI menus should use Nintendo East/A-confirm convention.
;;;###autoload (autoload 'egfx-game-gamepad-nintendo-p "egfx-game" nil nil)
;;
;; Function: egfx-game-gamepad-ui-role (button &optional pad-id)
;; Map canonical gamepad BUTTON to UI role (`confirm', `back', or BUTTON).
;;;###autoload (autoload 'egfx-game-gamepad-ui-role "egfx-game" nil nil)
;;
;; --- Centered Controls Popup & Hub Callback ---
;;
;; Function: egfx-game-guide-show (spec &optional toggle)
;; Display or toggle a centered floating controls & gameplay popup for SPEC.
;;;###autoload (autoload 'egfx-game-guide-show "egfx-game" nil nil)
;;
;; Function: egfx-game-guide-hide ()
;; Close the centered `*egfx-controls*' floating popup cleanly.
;;;###autoload (autoload 'egfx-game-guide-hide "egfx-game" nil t)
;;
;; Function: egfx-game-guide-visible-p ()
;; Return non-nil when the centered `*egfx-controls*' popup is currently open.
;;;###autoload (autoload 'egfx-game-guide-visible-p "egfx-game" nil nil)
;;
;; Function: egfx-game-guide-handle-gamepad (ev)
;; Handle gamepad navigation and confirmation inside `*egfx-controls*'.
;;;###autoload (autoload 'egfx-game-guide-handle-gamepad "egfx-game" nil nil)
;;
;; Function: egfx-game-open-hub ()
;; Close active game popups and invoke `egfx-game-hub-function' when set.
;;;###autoload (autoload 'egfx-game-open-hub "egfx-game" nil t)
;;
;; --- Schema-Registered Keybindings & Centered Rebind Modal ---
;;
;; Function: egfx-game-keys-register (profile &key title actions)
;; Register customizable keybinding schema PROFILE with TITLE and ACTIONS.
;;;###autoload (autoload 'egfx-game-keys-register "egfx-game" nil nil)
;;
;; Function: egfx-game-keys-profiles ()
;; Return ordered list of registered keybinding profile symbols.
;;;###autoload (autoload 'egfx-game-keys-profiles "egfx-game" nil nil)
;;
;; Function: egfx-game-keys-get (profile)
;; Return effective `((ACTION . KEY-SYM) ...)' bindings alist for PROFILE.
;;;###autoload (autoload 'egfx-game-keys-get "egfx-game" nil nil)
;;
;; Function: egfx-game-keys-set (profile action key-sym)
;; Bind ACTION in PROFILE to KEY-SYM, persist to disk, and notify live games.
;;;###autoload (autoload 'egfx-game-keys-set "egfx-game" nil nil)
;;
;; Function: egfx-game-keys-reset (profile)
;; Reset PROFILE to registered defaults and notify live games.
;;;###autoload (autoload 'egfx-game-keys-reset "egfx-game" nil nil)
;;
;; Function: egfx-game-keys-hid-code (key-sym)
;; Return canonical USB HID code for KEY-SYM, or nil if unknown.
;;;###autoload (autoload 'egfx-game-keys-hid-code "egfx-game" nil nil)
;;
;; Function: egfx-game-keys-key-label (key-sym)
;; Return crisp human-readable display string for KEY-SYM.
;;;###autoload (autoload 'egfx-game-keys-key-label "egfx-game" nil nil)
;;
;; Function: egfx-game-keys-action-label (profile action)
;; Return formatted keycap string for ACTION in PROFILE.
;;;###autoload (autoload 'egfx-game-keys-action-label "egfx-game" nil nil)
;;
;; Function: egfx-game-keys-customize (&optional profile title)
;; Open centered keybinding modal for registered PROFILE.
;;;###autoload (autoload 'egfx-game-keys-customize "egfx-game" nil t)
;;
;; --- Action Input ---
;;
;; Function: egfx-game-input-make (&optional bindings)
;; Create a fresh `egfx-game-input' instance with optional custom BINDINGS.
;;;###autoload (autoload 'egfx-game-input-make "egfx-game" nil nil)
;;
;; Function: egfx-game-input-reset (inp)
;; Clear all currently held keys, gamepad buttons, and axes in INP.
;;;###autoload (autoload 'egfx-game-input-reset "egfx-game" nil nil)
;;
;; Function: egfx-game-input-feed-event (inp ev)
;; Feed a native `egfx' / `egfx-wgpu' event plist EV into INP.
;;;###autoload (autoload 'egfx-game-input-feed-event "egfx-game" nil nil)
;;
;; Function: egfx-game-input-step (inp)
;; Advance INP by one fixed simulation tick, latching pressed/released edges.
;;;###autoload (autoload 'egfx-game-input-step "egfx-game" nil nil)
;;
;; Function: egfx-game-action-held-p (inp action)
;; Return non-nil if ACTION is held down during the current tick in INP.
;;;###autoload (autoload 'egfx-game-action-held-p "egfx-game" nil nil)
;;
;; Function: egfx-game-action-pressed-p (inp action)
;; Return non-nil if ACTION transitioned from up to down on this tick in INP.
;;;###autoload (autoload 'egfx-game-action-pressed-p "egfx-game" nil nil)
;;
;; Function: egfx-game-action-released-p (inp action)
;; Return non-nil if ACTION transitioned from down to up on this tick in INP.
;;;###autoload (autoload 'egfx-game-action-released-p "egfx-game" nil nil)
;;
;; Function: egfx-game-axis (inp neg-action pos-action)
;; Return analog or digital axis value in -1.0..+1.0 from INP.
;;;###autoload (autoload 'egfx-game-axis "egfx-game" nil nil)
;;
;; --- Assets, Tilemaps & Saves ---
;;
;; Function: egfx-game-atlas-load (canvas png-path tile-w tile-h &optional filter margin spacing)
;; Load sprite-sheet PNG-PATH onto CANVAS GPU as a TILE-W x TILE-H grid atlas.
;;;###autoload (autoload 'egfx-game-atlas-load "egfx-game" nil nil)
;;
;; Function: egfx-game-atlas-uv (atlas index &optional flip-x flip-y)
;; Return normalized UV list `(u0 v0 u1 v1)' for 0-based tile INDEX in ATLAS.
;;;###autoload (autoload 'egfx-game-atlas-uv "egfx-game" nil nil)
;;
;; Function: egfx-game-anim-frame (frames fps elapsed &rest args)
;; Return the active frame element from sequence FRAMES at FPS and ELAPSED sec.
;;;###autoload (autoload 'egfx-game-anim-frame "egfx-game" nil nil)
;;
;; Function: egfx-game-tilemap-load (tmj-path &optional solid-layer-name)
;; Parse Tiled JSON `.tmj' map at TMJ-PATH into an `egfx-game-tilemap'.
;;;###autoload (autoload 'egfx-game-tilemap-load "egfx-game" nil nil)
;;
;; Function: egfx-game-tilemap-gid-at (tmap tx ty &optional layer-data)
;; Return raw tile GID at integer cell (TX, TY) in TMAP, or 0 if out of bounds.
;;;###autoload (autoload 'egfx-game-tilemap-gid-at "egfx-game" nil nil)
;;
;; Function: egfx-game-tilemap-solid-p (tmap tx ty)
;; Return non-nil if integer cell (TX, TY) in TMAP is solid.
;;;###autoload (autoload 'egfx-game-tilemap-solid-p "egfx-game" nil nil)
;;
;; Function: egfx-game-save-data (game-id data &optional slot)
;; Persist plist or alist DATA as JSON for GAME-ID in SLOT (default 1).
;;;###autoload (autoload 'egfx-game-save-data "egfx-game" nil nil)
;;
;; Function: egfx-game-load-data (game-id &optional slot)
;; Load persisted JSON save data for GAME-ID from SLOT (default 1), or nil.
;;;###autoload (autoload 'egfx-game-load-data "egfx-game" nil nil)
;;
;; --- Camera, Collision & Particles ---
;;
;; Function: egfx-game-camera-make (view-w view-h &optional world-w world-h)
;; Create a 2D camera for viewport VIEW-W x VIEW-H and optional WORLD-W x WORLD-H.
;;;###autoload (autoload 'egfx-game-camera-make "egfx-game" nil nil)
;;
;; Function: egfx-game-camera-shake (cam trauma)
;; Add TRAUMA (0.0..1.0) screen-shake impulse to CAM.
;;;###autoload (autoload 'egfx-game-camera-shake "egfx-game" nil nil)
;;
;; Function: egfx-game-camera-follow (cam target-x target-y dt &optional smooth)
;; Smoothly center CAM on (TARGET-X, TARGET-Y) over step DT with SMOOTH factor.
;;;###autoload (autoload 'egfx-game-camera-follow "egfx-game" nil nil)
;;
;; Function: egfx-game-aabb-overlap-p (ax ay aw ah bx by bw bh)
;; Return non-nil if axis-aligned boxes A and B overlap.
;;;###autoload (autoload 'egfx-game-aabb-overlap-p "egfx-game" nil nil)
;;
;; Function: egfx-game-circle-aabb-overlap-p (cx cy r bx by bw bh)
;; Return non-nil if circle (CX, CY, R) overlaps box (BX, BY, BW, BH).
;;;###autoload (autoload 'egfx-game-circle-aabb-overlap-p "egfx-game" nil nil)
;;
;; Function: egfx-game-move-and-collide (tmap x y w h vx vy dt)
;; Move box (X, Y, W, H) by velocity (VX, VY) over DT against solid TMAP.
;;;###autoload (autoload 'egfx-game-move-and-collide "egfx-game" nil nil)
;;
;; Function: egfx-game-particles-make (&key (capacity 128) (items nil))
;; Create a fixed-capacity zero-allocation 2D particle pool.
;;;###autoload (autoload 'egfx-game-particles-make "egfx-game" nil nil)
;;
;; Function: egfx-game-particles-burst (pool x y &key (count 10) (speed 65.0) (life 0.45) (size 3.0) (color '(1.0 0.85 0.3)) (gravity 180.0))
;; Emit COUNT radial burst particles at (X, Y) inside fixed POOL.
;;;###autoload (autoload 'egfx-game-particles-burst "egfx-game" nil nil)
;;
;; Function: egfx-game-particles-update (pool dt)
;; Advance all particles in POOL by DT seconds in-place, pruning expired ones.
;;;###autoload (autoload 'egfx-game-particles-update "egfx-game" nil nil)
;;
;; --- Sprite Batch & Pixel Text Drawing ---
;;
;; Function: egfx-game-batch-begin (batch &optional clear-r clear-g clear-b)
;; Reset BATCH for a new frame with optional CLEAR-R, CLEAR-G, CLEAR-B.
;;;###autoload (autoload 'egfx-game-batch-begin "egfx-game" nil nil)
;;
;; Function: egfx-game-draw-sprite (batch tex-id x y w h u0 v0 u1 v1 &optional r g b a rot)
;; Append one textured/tinted quad into BATCH.
;;;###autoload (autoload 'egfx-game-draw-sprite "egfx-game" nil nil)
;;
;; Function: egfx-game-draw-rect (batch x y w h r g b &optional a rot)
;; Append a solid colored rectangle (using built-in white texture 0) into BATCH.
;;;###autoload (autoload 'egfx-game-draw-rect "egfx-game" nil nil)
;;
;; Function: egfx-game-draw-text (batch text x y &key (scale 1.0) (r 1.0) (g 1.0) (b 1.0) (a 1.0) (align 'left) (shadow nil))
;; Draw crisp 5x7 pixel bitmap TEXT at (X, Y) into zero-GC sprite BATCH.
;;;###autoload (autoload 'egfx-game-draw-text "egfx-game" nil nil)
;;
;; Function: egfx-game-draw-tile (batch atlas index x y &optional w h flip-x flip-y r g b a)
;; Append tile INDEX from ATLAS at (X, Y) into BATCH.
;;;###autoload (autoload 'egfx-game-draw-tile "egfx-game" nil nil)
;;
;; Function: egfx-game-draw-tilemap (batch tmap atlas &optional cam layer-name)
;; Draw visible cells of TMAP using ATLAS into BATCH.
;;;###autoload (autoload 'egfx-game-draw-tilemap "egfx-game" nil nil)
;;
;; Function: egfx-game-draw-particles (batch pool)
;; Draw all live particles in POOL into BATCH.
;;;###autoload (autoload 'egfx-game-draw-particles "egfx-game" nil nil)
;;
;; Function: egfx-game-flush-frame (canvas batch cam)
;; Pack BATCH and camera CAM into a flat float vector and submit to CANVAS.
;;;###autoload (autoload 'egfx-game-flush-frame "egfx-game" nil nil)
;;
;; --- Game Host, Scenes, Live Hot-Reload & Built-in Showcases ---
;;
;; Function: egfx-game-mode ()
;; Major mode hosting an `egfx-game' 60 FPS GPU game.
;;;###autoload (autoload 'egfx-game-mode "egfx-game" nil t)
;;
;; Function: egfx-game-start (&key id title (virtual-w 320) (virtual-h 180) (fps 60) (postfx 'none) (bindings nil) initial-scene (start-loop t) (goal nil) (on-restart nil))
;; Launch a new `egfx-game' buffer and return its `egfx-game-app' instance.
;;;###autoload (autoload 'egfx-game-start "egfx-game" nil nil)
;;
;; Function: egfx-game-current-scene (app)
;; Return top scene plist on APP's scene stack, or nil.
;;;###autoload (autoload 'egfx-game-current-scene "egfx-game" nil nil)
;;
;; Function: egfx-game-push-scene (app scene)
;; Push SCENE plist onto APP's scene stack and invoke its `:on-enter'.
;;;###autoload (autoload 'egfx-game-push-scene "egfx-game" nil nil)
;;
;; Function: egfx-game-pop-scene (app)
;; Pop top scene from APP's stack, invoking its `:on-exit'.
;;;###autoload (autoload 'egfx-game-pop-scene "egfx-game" nil nil)
;;
;; Function: egfx-game-replace-scene (app scene)
;; Replace top scene of APP with SCENE.
;;;###autoload (autoload 'egfx-game-replace-scene "egfx-game" nil nil)
;;
;; Function: egfx-game-watch-file (app path callback)
;; Register hot-reload CALLBACK when file at PATH is saved in Emacs for APP.
;;;###autoload (autoload 'egfx-game-watch-file "egfx-game" nil nil)
;;
;; Function: egfx-game-step-once (app &optional dt)
;; Execute one deterministic simulation step (default `fixed-dt') and render on APP.
;;;###autoload (autoload 'egfx-game-step-once "egfx-game" nil nil)
;;
;; Function: egfx-game-toggle-pause (&optional state)
;; Toggle pause in the current `egfx-game' buffer, or set explicit STATE.
;;;###autoload (autoload 'egfx-game-toggle-pause "egfx-game" nil t)
;;
;; Function: egfx-game-toggle-mute ()
;; Toggle audio mute in the current `egfx-game' buffer.
;;;###autoload (autoload 'egfx-game-toggle-mute "egfx-game" nil t)
;;
;; Function: egfx-game-cycle-postfx ()
;; Cycle GPU Post-FX (`none' -> `crt' -> `bloom' -> `vignette') in current game.
;;;###autoload (autoload 'egfx-game-cycle-postfx "egfx-game" nil t)
;;
;; Function: egfx-new-game (name directory)
;; Scaffold a new runnable `egfx-game' project named NAME inside DIRECTORY.
;;;###autoload (autoload 'egfx-new-game "egfx-game" nil t)
;;
;; Function: egfx-game-starlight-play (&optional start-loop)
;; Launch built-in Starlight Meadow (3-world CC0 Kenney pixel platformer).
;;;###autoload (autoload 'egfx-game-starlight-play "egfx-game" nil t)
;;
;; Function: egfx-game-starlight-live-tune ()
;; Open Starlight Meadow's `tuning.el' in a side window for live hot-reload tuning.
;;;###autoload (autoload 'egfx-game-starlight-live-tune "egfx-game" nil t)
;;
;; Function: egfx-game-neon-play (&optional start-loop)
;; Launch built-in Neon Survivors (60 FPS GPU top-down bullet-heaven roguelite).
;;;###autoload (autoload 'egfx-game-neon-play "egfx-game" nil t)
;;
;; Function: egfx-game-neon-live-tune ()
;; Open Neon Survivors' `tuning.el' in a side window for live hot-reload tuning.
;;;###autoload (autoload 'egfx-game-neon-live-tune "egfx-game" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-game")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-game.el" dir))
                                (file-exists-p (expand-file-name "egfx-game.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx)
(require 'egfx-game-i18n)
(require 'egfx-game-shell)
(require 'egfx-game-guide)
(require 'egfx-game-keys)
(require 'egfx-game-input)
(require 'egfx-game-assets)
(require 'egfx-game-world)
(require 'egfx-game-draw)
(require 'egfx-game-host)
(require 'egfx-game-scaffold)
(require 'egfx-game-starlight)
(require 'egfx-game-neon)

(provide 'egfx-game)
;;; egfx-game.el ends here
