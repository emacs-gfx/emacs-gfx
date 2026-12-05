;;; egfx-arcade-manifest.el --- Unified cross-engine game manifest & catalog -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Aggregates all four content springs of the `emacs-gfx' game ecosystem behind
;; one uniform manifest contract:
;;   1. `egfx-retro'     (Libretro consoles + TIC-80 / WASM-4 fantasy consoles)
;;   2. `egfx-webgame'   (WebGL2 / WebGPU / WASM / Godot-Web / PICO-8 Web)
;;   3. Native 3D hosts  (`egfx-doom' + `egfx-bevy' + `egfx-wgpu' 3D)
;;   4. Emacs native     (`egfx-platformer' + custom `egfx-game' registrations)

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function egfx-platformer-play "egfx-platformer" (&optional start-loop))
(declare-function egfx-doom-discover-wads "egfx-doom" ())
(declare-function egfx-doom-install-freedoom "egfx-doom" (&optional force))
(declare-function egfx-doom-play "egfx-doom" (&optional wad))
(declare-function egfx-bevy-demo "egfx-bevy" ())
(declare-function egfx-wgpu-demo "egfx-wgpu" (&optional preset))
(declare-function egfx-retro-demo "egfx-retro" ())
(declare-function egfx-retro-discover-cores "egfx-retro" ())
(declare-function egfx-retro-install-game "egfx-retro" (game-id &optional launch))
(declare-function egfx-webgame-catalog-entries "egfx-webgame" ())
(declare-function egfx-webgame-play "egfx-webgame" (&optional game))

(defgroup egfx-arcade nil
  "Unified GPU cover-wall game launcher and hub for Emacs."
  :group 'games
  :prefix "egfx-arcade-")

(defvar egfx-arcade--custom-games nil
  "User-registered game manifest plists added via `egfx-arcade-register-game'.")

(defun egfx-arcade-register-game (manifest)
  "Register a custom game MANIFEST plist into `egfx-arcade'.
MANIFEST must include `:id', `:title', `:engine', and `:launch-fn'."
  (unless (and (listp manifest)
               (stringp (plist-get manifest :id))
               (stringp (plist-get manifest :title))
               (functionp (plist-get manifest :launch-fn)))
    (user-error "Invalid egfx-arcade manifest (needs :id, :title, :launch-fn)"))
  (setq egfx-arcade--custom-games
        (cons manifest
              (cl-remove (plist-get manifest :id) egfx-arcade--custom-games
                         :key (lambda (m) (plist-get m :id))
                         :test #'equal)))
  manifest)

(defun egfx-arcade--safe-require (feat)
  "Try requiring FEAT quietly; return non-nil if available."
  (or (featurep feat) (ignore-errors (require feat nil t))))

(defun egfx-arcade--engine-palette (engine)
  "Return `(PRIMARY SECONDARY BADGE)' visual styling for ENGINE symbol."
  (pcase engine
    ('doom    '("#f97316" "#431407" "DOOM · 3D FPS"))
    ('bevy    '("#a78bfa" "#2e1065" "BEVY · 3D ECS"))
    ('game    '("#34d399" "#064e3b" "EGFX-GAME · CC0"))
    ('retro   '("#fbbf24" "#451a03" "LIBRETRO"))
    ('webgame '("#38bdf8" "#0c4a6e" "WEB / WASM"))
    ('wgpu    '("#f472b6" "#500724" "WGPU · GPU"))
    (_        '("#94a3b8" "#1e293b" "GAME"))))

(defun egfx-arcade--collect-native-and-3d ()
  "Collect Emacs-native `egfx-game', `egfx-doom', `egfx-bevy', and `egfx-wgpu'."
  (let ((out nil))
    ;; CC0 Pixel Platformer (always ready out of the box!)
    (when (or (egfx-arcade--safe-require 'egfx-platformer)
              (fboundp 'egfx-platformer-play))
      (push (list :id "game/pixel-platformer"
                  :title "Pixel Platformer (CC0)"
                  :engine 'game
                  :genre "2D Platformer"
                  :accent "#34d399" :accent2 "#065f46"
                  :badge "EGFX-GAME · CC0"
                  :installed t
                  :summary "60 FPS Kenney CC0 pixel platformer with CRT Post-FX & live hot-reload"
                  :launch-fn (lambda () (require 'egfx-platformer) (egfx-platformer-play t)))
            out))
    ;; Freedoom 3D FPS
    (when (or (egfx-arcade--safe-require 'egfx-doom)
              (fboundp 'egfx-doom-play))
      (let* ((wads (and (fboundp 'egfx-doom-discover-wads) (egfx-doom-discover-wads)))
             (inst (and wads t)))
        (push (list :id "doom/freedoom1"
                    :title "Freedoom: Phase 1"
                    :engine 'doom
                    :genre "3D FPS"
                    :accent "#f97316" :accent2 "#7c2d12"
                    :badge "DOOM · 3D FPS"
                    :installed inst
                    :summary "Native 3D FPS with Pointer Lock mouse turning, Gamepad & DMX SFX"
                    :install-fn (lambda () (require 'egfx-doom) (egfx-doom-install-freedoom))
                    :launch-fn (lambda ()
                                 (require 'egfx-doom)
                                 (unless (egfx-doom-discover-wads)
                                   (egfx-doom-install-freedoom))
                                 (egfx-doom-play)))
              out)))
    ;; Bevy 0.15 ECS 3D Sandbox
    (when (or (egfx-arcade--safe-require 'egfx-bevy)
              (fboundp 'egfx-bevy-demo))
      (push (list :id "bevy/ecs-sandbox"
                  :title "Bevy 0.15 ECS 3D"
                  :engine 'bevy
                  :genre "3D Engine"
                  :accent "#a78bfa" :accent2 "#3b0764"
                  :badge "BEVY · 3D ECS"
                  :installed t
                  :summary "Zero-copy 60 FPS Bevy ECS 3D sandbox with live Emacs entity inspector"
                  :launch-fn (lambda () (require 'egfx-bevy) (egfx-bevy-demo)))
            out))
    ;; WGPU 3D Showcase
    (when (or (egfx-arcade--safe-require 'egfx-wgpu)
              (fboundp 'egfx-wgpu-demo))
      (push (list :id "wgpu/crystal"
                  :title "WGPU Crystal 3D"
                  :engine 'wgpu
                  :genre "GPU Raymarch"
                  :accent "#f472b6" :accent2 "#701a75"
                  :badge "WGPU · WGSL"
                  :installed t
                  :summary "60 FPS real-time WGSL raymarched crystal with live shader hot-reload"
                  :launch-fn (lambda () (require 'egfx-wgpu) (egfx-wgpu-demo 'crystal)))
            out))
    (nreverse out)))

(defun egfx-arcade--collect-retro ()
  "Collect built-in demo, catalog games, and local ROMs from `egfx-retro'."
  (let ((out nil))
    (when (egfx-arcade--safe-require 'egfx-retro)
      ;; Built-in HD 60 FPS zero-ROM demo
      (push (list :id "retro/brick-breaker"
                  :title "Retro Brick Breaker"
                  :engine 'retro
                  :genre "Arcade"
                  :accent "#fbbf24" :accent2 "#78350f"
                  :badge "RETRO · BUILT-IN"
                  :installed t
                  :summary "Built-in HD 960x600 60 FPS arcade demo with rewind & save states"
                  :launch-fn (lambda () (egfx-retro-demo)))
            out)
      (let* ((cores (egfx-retro-discover-cores))
             (roms-dir (and (boundp 'egfx-retro-roms-directory) egfx-retro-roms-directory)))
        (when (boundp 'egfx-retro-game-catalog)
          (dolist (g egfx-retro-game-catalog)
            (let* ((gid (plist-get g :id))
                   (cid (plist-get g :core))
                   (fname (plist-get g :filename))
                   (rom-less (plist-get g :rom-less))
                   (has-core (cl-some (lambda (p) (string-prefix-p (concat cid "_libretro")
                                                                   (file-name-nondirectory p)))
                                      cores))
                   (rom-file (and fname roms-dir (expand-file-name fname roms-dir)))
                   (has-rom (or rom-less (and rom-file (file-exists-p rom-file))))
                   (pal (pcase cid
                          ("mgba"  '("#fb7185" "#881337" "GBA · LIBRETRO"))
                          ("wasm4" '("#22d3ee" "#164e63" "WASM-4 · FANTASY"))
                          ("tic80" '("#a3e635" "#365314" "TIC-80 · FANTASY"))
                          (_       '("#fbbf24" "#78350f" "LIBRETRO")))))
              (push (list :id (concat "retro/" gid)
                          :title (plist-get g :title)
                          :engine 'retro
                          :genre (upcase cid)
                          :accent (nth 0 pal) :accent2 (nth 1 pal)
                          :badge (nth 2 pal)
                          :installed (and has-core has-rom t)
                          :summary (plist-get g :summary)
                          :install-fn (let ((id gid))
                                        (lambda () (egfx-retro-install-game id nil)))
                          :launch-fn (let ((id gid))
                                       (lambda () (egfx-retro-install-game id t))))
                    out))))))
    (nreverse out)))

(defun egfx-arcade--collect-webgames ()
  "Collect curated online & local HTML5/WASM/PICO-8 games from `egfx-webgame'."
  (let ((out nil))
    (when (egfx-arcade--safe-require 'egfx-webgame)
      (dolist (g (egfx-webgame-catalog-entries))
        (let* ((gid (plist-get g :id))
               (eng (plist-get g :engine))
               (is-local (and (plist-get g :dir) t))
               (pal (pcase eng
                      ('webgl     '("#38bdf8" "#0c4a6e" "WEBGL 3D"))
                      ('pico8     '("#f43f5e" "#881337" "PICO-8 WEB"))
                      ('wasm      '("#c084fc" "#581c87" "WASM NATIVE"))
                      ('wasm4     '("#2dd4bf" "#134e4a" "WASM-4 WEB"))
                      ('local-web '("#4ade80" "#14532d" "LOCAL BUNDLE"))
                      (_          '("#60a5fa" "#1e3a8a" "HTML5 WEB")))))
          (push (list :id (concat "web/" gid)
                      :title (plist-get g :title)
                      :engine 'webgame
                      :genre (or (plist-get g :genre) "Web")
                      :accent (nth 0 pal) :accent2 (nth 1 pal)
                      :badge (nth 2 pal)
                      :installed (or is-local t)
                      :summary (plist-get g :summary)
                      :launch-fn (let ((id gid))
                                   (lambda () (egfx-webgame-play id))))
                out))))
    (nreverse out)))

(defun egfx-arcade-catalog ()
  "Return the complete unified list of game manifests across all engines."
  (append (copy-sequence egfx-arcade--custom-games)
          (egfx-arcade--collect-native-and-3d)
          (egfx-arcade--collect-retro)
          (egfx-arcade--collect-webgames)))

(defun egfx-arcade-find-game (id-or-title)
  "Find unified game manifest matching ID-OR-TITLE, or nil."
  (cl-find-if (lambda (g)
                (or (equal (plist-get g :id) id-or-title)
                    (equal (plist-get g :title) id-or-title)))
              (egfx-arcade-catalog)))

(provide 'egfx-arcade-manifest)
;;; egfx-arcade-manifest.el ends here
