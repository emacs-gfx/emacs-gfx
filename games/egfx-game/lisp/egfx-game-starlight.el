;;; egfx-game-starlight.el --- Built-in Starlight Meadow 3-world CC0 pixel platformer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Built-in 3-world 60 FPS GPU pixel platformer ("Starlight Meadow") hosted on
;; `egfx-game', powered by official CC0 1.0 Kenney Pixel Platformer art,
;; Tiled `.tmj' levels (`assets/starlight/level{1,2,3}.tmj'), spring pads,
;; variable jump height + jump buffering + coyote time, crisp 5x7 pixel HUD
;; banners, alpine snow theme, procedural chiptune BGM, and live-coding
;; hot-reload.  Depends strictly on `egfx-game' (and optional `egfx-audio'
;; for synthesized SFX & BGM), with zero direct L0 coupling.

;;; Code:

(require 'cl-lib)
(require 'egfx)
(require 'egfx-game-i18n)
(require 'egfx-game-assets)
(require 'egfx-game-world)
(require 'egfx-game-draw)
(require 'egfx-game-input)
(require 'egfx-game-host)

(declare-function egfx-audio-live-p "egfx-audio" ())
(declare-function egfx-audio-make-tone "egfx-audio" (&rest args))
(declare-function egfx-audio-play "egfx-audio" (clip &rest args))
(declare-function egfx-audio-stop-bgm "egfx-audio" ())
(declare-function egfx-audio-stop-all "egfx-audio" ())
(declare-function egfx-audio-unload "egfx-audio" (clip-id))
(declare-function egfx-wgpu-set-postfx "egfx-wgpu" (canvas mode &optional strength))

(defvar egfx-game-starlight--root
  (let* ((f (or (bound-and-true-p byte-compile-current-file)
                load-file-name
                buffer-file-name
                (locate-library "egfx-game")))
         (d (and f (file-name-directory f))))
    (if (and d (string= (file-name-nondirectory (directory-file-name d)) "lisp"))
        (file-name-directory (directory-file-name d))
      d))
  "Package root directory for `egfx-game' containing `assets/starlight/'.")

(defconst egfx-game-starlight--worlds
  '((1 :file "level1.tmj"
       :name (:en "Sunny Meadow" :zh "阳光草甸")
       :banner "WORLD 1 - SUNNY MEADOW"
       :theme day)
    (2 :file "level2.tmj"
       :name (:en "Sunset Canyon" :zh "暮色峡谷")
       :banner "WORLD 2 - SUNSET CANYON"
       :theme sunset)
    (3 :file "level3.tmj"
       :name (:en "Starlight Snowpeak" :zh "星光雪峰")
       :banner "WORLD 3 - STARLIGHT SNOWPEAK"
       :theme snow))
  "Ordered 3-world campaign definitions for Starlight Meadow.")

;; Gentle 16-step pentatonic chiptune arpeggio ratios (relative to C4 / C3).
(defconst egfx-game-starlight--bgm-melodies
  '((day    . [1.0 1.2599 1.4983 1.6818 2.0 1.6818 1.4983 1.2599
               1.1225 1.4983 1.6818 1.8877 2.2449 1.8877 1.6818 1.4983])
    (sunset . [0.8909 1.0 1.3348 1.4983 1.7818 1.4983 1.3348 1.0
               0.8409 1.0 1.2599 1.4983 1.6818 1.4983 1.2599 1.0])
    (snow   . [1.2599 1.4983 1.8877 2.0 2.5198 2.0 1.8877 1.4983
               1.1225 1.4983 1.6818 2.0 2.2449 2.0 1.6818 1.4983])
    (forest . [1.0 1.1892 1.4983 1.7818 2.0 1.7818 1.4983 1.1892
               0.8909 1.1892 1.4983 1.6818 1.7818 1.6818 1.4983 1.1892]))
  "Per-theme 16-step chiptune melody pitch ratios relative to C4.")

(defconst egfx-game-starlight--bgm-bass
  '((day    . [1.0 1.3348 1.4983 1.1225])
    (sunset . [0.8909 0.7492 0.8409 1.0])
    (snow   . [0.7492 1.0 0.8909 1.1225])
    (forest . [1.0 0.8909 0.7492 0.8409]))
  "Per-theme 4-bar bass root pitch ratios relative to C3.")

;; Fixed alpine star coordinates for the `snow' sky (zero per-frame allocations).
(defconst egfx-game-starlight--snow-stars
  '((18.0 10.0 0.4)  (46.0 22.0 1.7)  (78.0 12.0 2.5)  (114.0 28.0 0.9)
    (148.0 14.0 3.1) (182.0 24.0 1.2) (216.0 11.0 2.8) (252.0 20.0 0.3)
    (284.0 15.0 2.1) (304.0 30.0 1.5) (64.0 38.0 2.9)  (168.0 40.0 0.7)
    (234.0 36.0 1.9) (292.0 44.0 2.4))
  "Static `(X Y PHASE)' star positions for the `snow' twilight sky.")

(defun egfx-game-starlight--asset (rel)
  "Return absolute path to REL inside `egfx-game/assets/starlight/'."
  (let ((root (or (let ((lib (locate-library "egfx-game")))
                    (and lib (file-name-directory lib)))
                  egfx-game-starlight--root)))
    (expand-file-name rel (expand-file-name "assets/starlight" root))))

(defun egfx-game-starlight--read-tuning ()
  "Read live-editable gameplay plist from `assets/starlight/tuning.el'."
  (let ((path (egfx-game-starlight--asset "tuning.el")))
    (if (file-readable-p path)
        (with-temp-buffer
          (insert-file-contents path)
          (goto-char (point-min))
          (read (current-buffer)))
      '(:gravity 540.0 :move-speed 118.0 :jump-speed -232.0
        :coyote-time 0.11 :sky-theme day :postfx none))))

(cl-defstruct (egfx-game-starlight--state (:constructor egfx-game-starlight--state-make))
  "Mutable gameplay world state for Starlight Meadow."
  atlas-tiles atlas-chars atlas-bg
  tilemap tuning particles
  (phase 'play)
  (phase-timer 0.0)
  (banner-timer 2.4)
  (level 1)
  (sky-theme 'day)
  (px 32.0) (py 126.0) (vx 0.0) (vy 0.0)
  (pw 14.0) (ph 18.0)
  (facing-left nil)
  (grounded nil)
  (coyote 0.0)
  (jump-buf 0.0)
  (hearts 3)
  (coins 0)
  (score 0)
  (invuln 0.0)
  (spawn-x 32.0) (spawn-y 126.0)
  (items nil)
  (enemies nil)
  (springs nil)
  (spikes nil)
  (goal-rect nil)
  (sfx-jump nil) (sfx-coin nil) (sfx-gem nil) (sfx-stomp nil)
  (sfx-spring nil) (sfx-hurt nil) (sfx-win nil)
  (bgm-lead nil) (bgm-bass nil)
  (bgm-step 0) (bgm-timer 0.12))

(defun egfx-game-starlight--populate-from-map (st tmap)
  "Populate spawns, items, springs, spikes, enemies, and goal in ST from TMAP."
  (let ((items nil)
        (enemies nil)
        (springs nil)
        (spikes nil)
        (goal nil))
    (dolist (obj (egfx-game-tilemap-objects tmap))
      (let ((ty (plist-get obj :type))
            (x (float (plist-get obj :x)))
            (y (float (plist-get obj :y))))
        (cond
         ((equal ty "spawn")
          (setf (egfx-game-starlight--state-spawn-x st) x
                (egfx-game-starlight--state-spawn-y st) y
                (egfx-game-starlight--state-px st) x
                (egfx-game-starlight--state-py st) y
                (egfx-game-starlight--state-vx st) 0.0
                (egfx-game-starlight--state-vy st) 0.0))
         ((or (equal ty "coin") (equal ty "gem"))
          (push (list :kind (intern ty) :x x :y y :taken nil) items))
         ((equal ty "spring")
          (push (list :x x :y y :timer 0.0) springs))
         ((equal ty "spike")
          (push (list :x x :y y) spikes))
         ((equal ty "walker")
          (push (list :kind 'walker :x x :y y :home-x x :vx 36.0 :alive t) enemies))
         ((equal ty "flyer")
          (push (list :kind 'flyer :x x :y y :home-y y :vx 28.0 :alive t) enemies))
         ((equal ty "goal")
          (setq goal (list x y (float (plist-get obj :w)) (float (plist-get obj :h))))))))
    (setf (egfx-game-starlight--state-items st) (nreverse items)
          (egfx-game-starlight--state-enemies st) (nreverse enemies)
          (egfx-game-starlight--state-springs st) (nreverse springs)
          (egfx-game-starlight--state-spikes st) (nreverse spikes)
          (egfx-game-starlight--state-goal-rect st) goal)))

(defun egfx-game-starlight--world-spec (level-num)
  "Return campaign spec plist for LEVEL-NUM (1..3)."
  (or (cdr (assq level-num egfx-game-starlight--worlds))
      (cdr (car egfx-game-starlight--worlds))))

(defun egfx-game-starlight--load-world (app level-num &optional keep-progress)
  "Load world LEVEL-NUM (1..3) into running APP.
When KEEP-PROGRESS is nil, reset score, coins, and hearts."
  (let* ((st (egfx-game-app-user-data app))
         (spec (egfx-game-starlight--world-spec level-num))
         (fname (or (plist-get spec :file) "level1.tmj"))
         (theme (or (plist-get spec :theme) 'day))
         (wname (or (egfx-game-t (plist-get spec :name))
                    (egfx-game-t "Sunny Meadow" "阳光草甸")))
         (tmap (egfx-game-tilemap-load (egfx-game-starlight--asset fname) "solid"))
         (cam (egfx-game-app-camera app)))
    (setf (egfx-game-starlight--state-level st) level-num
          (egfx-game-starlight--state-tilemap st) tmap
          (egfx-game-starlight--state-sky-theme st) theme
          (egfx-game-starlight--state-phase st) 'play
          (egfx-game-starlight--state-phase-timer st) 0.0
          (egfx-game-starlight--state-banner-timer st) 2.4
          (egfx-game-starlight--state-invuln st) 0.0
          (egfx-game-starlight--state-grounded st) nil
          (egfx-game-starlight--state-bgm-step st) 0
          (egfx-game-starlight--state-bgm-timer st) 0.16)
    (unless keep-progress
      (setf (egfx-game-starlight--state-hearts st) 3
            (egfx-game-starlight--state-coins st) 0
            (egfx-game-starlight--state-score st) 0))
    (egfx-game-starlight--populate-from-map st tmap)
    (setf (egfx-game-camera-world-w cam)
          (float (* (egfx-game-tilemap-width tmap) (egfx-game-tilemap-tile-w tmap)))
          (egfx-game-camera-world-h cam)
          (float (* (egfx-game-tilemap-height tmap) (egfx-game-tilemap-tile-h tmap)))
          (egfx-game-camera-x cam) 0.0
          (egfx-game-camera-y cam) 0.0)
    (setf (egfx-game-app-title app) (format "Starlight Meadow · %d/3 %s" level-num wname))
    (when (buffer-live-p (egfx-game-app-buffer app))
      (with-current-buffer (egfx-game-app-buffer app)
        (force-mode-line-update)))))

(defun egfx-game-starlight--play-sfx (clip)
  "Trigger synthesized sound CLIP safely when `egfx-audio' is live."
  (when (and clip (fboundp 'egfx-audio-live-p) (egfx-audio-live-p))
    (ignore-errors (egfx-audio-play clip :volume 0.52))))

(defun egfx-game-starlight--step-bgm (app st dt)
  "Advance gentle procedural chiptune BGM arpeggio in ST while APP is active."
  (when (and (not (egfx-game-app-muted app))
             (not (egfx-game-app-paused app))
             (egfx-game-starlight--state-bgm-lead st)
             (fboundp 'egfx-audio-live-p)
             (egfx-audio-live-p))
    (let ((timer (- (egfx-game-starlight--state-bgm-timer st) dt)))
      (if (> timer 0.0)
          (setf (egfx-game-starlight--state-bgm-timer st) timer)
        (let* ((theme (egfx-game-starlight--state-sky-theme st))
               (step (egfx-game-starlight--state-bgm-step st))
               (mel (or (cdr (assq theme egfx-game-starlight--bgm-melodies))
                        (cdr (car egfx-game-starlight--bgm-melodies))))
               (bas (or (cdr (assq theme egfx-game-starlight--bgm-bass))
                        (cdr (car egfx-game-starlight--bgm-bass))))
               (rate (aref mel (mod step (length mel)))))
          (setf (egfx-game-starlight--state-bgm-timer st) 0.24
                (egfx-game-starlight--state-bgm-step st) (mod (1+ step) (length mel)))
          (ignore-errors
            (egfx-audio-play (egfx-game-starlight--state-bgm-lead st)
                             :volume 0.15 :rate rate))
          (when (and (= (mod step 4) 0)
                     (egfx-game-starlight--state-bgm-bass st))
            (ignore-errors
              (egfx-audio-play (egfx-game-starlight--state-bgm-bass st)
                               :volume 0.12
                               :rate (aref bas (mod (/ step 4) (length bas)))))))))))

(defun egfx-game-starlight--apply-tuning (app tuning)
  "Apply hot-reloaded TUNING plist to running APP."
  (let ((st (egfx-game-app-user-data app)))
    (setf (egfx-game-starlight--state-tuning st) tuning)
    (when-let* ((fx (plist-get tuning :postfx)))
      (when (memq fx '(none crt bloom vignette))
        (setf (egfx-game-app-postfx app) fx)
        (when (fboundp 'egfx-wgpu-set-postfx)
          (ignore-errors (egfx-wgpu-set-postfx (egfx-game-app-canvas app) fx 0.65)))))))

(defun egfx-game-starlight--hurt-hero (app st)
  "Apply damage to hero in ST on APP with knockback and invulnerability."
  (when (<= (egfx-game-starlight--state-invuln st) 0.0)
    (let ((left (1- (egfx-game-starlight--state-hearts st))))
      (setf (egfx-game-starlight--state-hearts st) (max 0 left)
            (egfx-game-starlight--state-invuln st) 1.25
            (egfx-game-starlight--state-vy st) -140.0)
      (egfx-game-starlight--play-sfx (egfx-game-starlight--state-sfx-hurt st))
      (egfx-game-camera-shake (egfx-game-app-camera app) 0.65)
      (when (<= left 0)
        (setf (egfx-game-starlight--state-phase st) 'gameover
              (egfx-game-starlight--state-phase-timer st) 2.4)))))

(defun egfx-game-starlight--on-enter (app)
  "Load GPU CC0 Kenney atlases, World 1, SFX/BGM, and hot-reload watches for APP."
  (let* ((cv (egfx-game-app-canvas app))
         (tiles (egfx-game-atlas-load cv (egfx-game-starlight--asset "kenney/tilemap_packed.png") 18 18 'nearest))
         (chars (egfx-game-atlas-load cv (egfx-game-starlight--asset "kenney/tilemap-characters_packed.png") 24 24 'nearest))
         (bgs   (egfx-game-atlas-load cv (egfx-game-starlight--asset "kenney/tilemap-backgrounds_packed.png") 24 24 'nearest))
         (tuning (egfx-game-starlight--read-tuning))
         (st (egfx-game-starlight--state-make
              :atlas-tiles tiles
              :atlas-chars chars
              :atlas-bg bgs
              :tuning tuning
              :particles (egfx-game-particles-make))))
    (when (and (fboundp 'egfx-audio-live-p) (egfx-audio-live-p))
      (setf (egfx-game-starlight--state-sfx-jump st)
            (ignore-errors (egfx-audio-make-tone :wave 'square :freq 440.0 :duration 0.08 :volume 0.38))
            (egfx-game-starlight--state-sfx-coin st)
            (ignore-errors (egfx-audio-make-tone :wave 'triangle :freq 880.0 :duration 0.09 :volume 0.48))
            (egfx-game-starlight--state-sfx-gem st)
            (ignore-errors (egfx-audio-make-tone :wave 'sine :freq 1175.0 :duration 0.16 :volume 0.55))
            (egfx-game-starlight--state-sfx-stomp st)
            (ignore-errors (egfx-audio-make-tone :wave 'saw :freq 190.0 :duration 0.10 :volume 0.48))
            (egfx-game-starlight--state-sfx-spring st)
            (ignore-errors (egfx-audio-make-tone :wave 'triangle :freq 620.0 :duration 0.14 :volume 0.52))
            (egfx-game-starlight--state-sfx-hurt st)
            (ignore-errors (egfx-audio-make-tone :wave 'saw :freq 135.0 :duration 0.16 :volume 0.52))
            (egfx-game-starlight--state-sfx-win st)
            (ignore-errors (egfx-audio-make-tone :wave 'triangle :freq 740.0 :duration 0.28 :volume 0.6))
            (egfx-game-starlight--state-bgm-lead st)
            (ignore-errors (egfx-audio-make-tone :wave 'triangle :freq 261.63 :duration 0.22 :volume 0.16))
            (egfx-game-starlight--state-bgm-bass st)
            (ignore-errors (egfx-audio-make-tone :wave 'sine :freq 130.81 :duration 0.36 :volume 0.13))))
    (setf (egfx-game-app-user-data app) st)
    (egfx-game-starlight--load-world app 1 nil)
    (egfx-game-starlight--apply-tuning app tuning)
    (egfx-game-watch-file
     app (egfx-game-starlight--asset "tuning.el")
     (lambda (a _path)
       (egfx-game-starlight--apply-tuning a (egfx-game-starlight--read-tuning))))
    (dolist (w egfx-game-starlight--worlds)
      (let ((widx (car w))
            (wfile (plist-get (cdr w) :file)))
        (egfx-game-watch-file
         app (egfx-game-starlight--asset wfile)
         (lambda (a _path)
           (let ((cur (egfx-game-app-user-data a)))
             (when (= (egfx-game-starlight--state-level cur) widx)
               (egfx-game-starlight--load-world a widx t)))))))))

(defun egfx-game-starlight--on-exit (app)
  "Stop BGM and unload procedural clips created by Starlight Meadow on exit."
  (when-let* ((st (egfx-game-app-user-data app)))
    (when (fboundp 'egfx-audio-stop-bgm)
      (ignore-errors (egfx-audio-stop-bgm)))
    (when (fboundp 'egfx-audio-stop-all)
      (ignore-errors (egfx-audio-stop-all)))
    (when (and (fboundp 'egfx-audio-unload) (fboundp 'egfx-audio-live-p) (egfx-audio-live-p))
      (dolist (clip (list (egfx-game-starlight--state-sfx-jump st)
                          (egfx-game-starlight--state-sfx-coin st)
                          (egfx-game-starlight--state-sfx-gem st)
                          (egfx-game-starlight--state-sfx-stomp st)
                          (egfx-game-starlight--state-sfx-spring st)
                          (egfx-game-starlight--state-sfx-hurt st)
                          (egfx-game-starlight--state-sfx-win st)
                          (egfx-game-starlight--state-bgm-lead st)
                          (egfx-game-starlight--state-bgm-bass st)))
        (when (integerp clip)
          (ignore-errors (egfx-audio-unload clip)))))))

(defun egfx-game-starlight--on-update (app dt)
  "Advance Starlight Meadow physics, springs, spikes, enemies, BGM, and flow."
  (let* ((st (egfx-game-app-user-data app))
         (inp (egfx-game-app-input app))
         (cam (egfx-game-app-camera app))
         (pool (egfx-game-starlight--state-particles st))
         (phase (egfx-game-starlight--state-phase st)))
    (egfx-game-particles-update pool dt)
    (when (> (egfx-game-starlight--state-banner-timer st) 0.0)
      (setf (egfx-game-starlight--state-banner-timer st)
            (max 0.0 (- (egfx-game-starlight--state-banner-timer st) dt))))
    (when (eq phase 'play)
      (egfx-game-starlight--step-bgm app st dt))
    (cond
     ((eq phase 'level-clear)
      (setf (egfx-game-starlight--state-phase-timer st)
            (- (egfx-game-starlight--state-phase-timer st) dt))
      (when (<= (egfx-game-starlight--state-phase-timer st) 0.0)
        (let ((next (1+ (egfx-game-starlight--state-level st))))
          (if (<= next (length egfx-game-starlight--worlds))
              (egfx-game-starlight--load-world app next t)
            (setf (egfx-game-starlight--state-phase st) 'victory
                  (egfx-game-starlight--state-phase-timer st) 0.0)))))
     ((eq phase 'gameover)
      (setf (egfx-game-starlight--state-phase-timer st)
            (- (egfx-game-starlight--state-phase-timer st) dt))
      (let ((r-code (egfx-hid-code 'r)))
        (when (or (<= (egfx-game-starlight--state-phase-timer st) 0.0)
                  (egfx-game-action-pressed-p inp 'jump)
                  (and r-code (gethash r-code (egfx-game-input-hid-down inp))))
          (setf (egfx-game-starlight--state-hearts st) 3)
          (egfx-game-starlight--load-world app (egfx-game-starlight--state-level st) t))))
     ((eq phase 'victory)
      (when (< (mod (egfx-game-app-ticks app) 18) 1)
        (egfx-game-particles-burst
         pool (+ (egfx-game-camera-x cam) 60.0 (float (random 200)))
         (+ (egfx-game-camera-y cam) 40.0)
         :count 10 :speed 70.0 :life 0.8 :size 3.0
         :color (nth (random 3) '((1.0 0.85 0.25) (0.35 0.92 0.65) (0.38 0.78 1.0)))
         :gravity 95.0))
      (when (egfx-game-action-pressed-p inp 'jump)
        (egfx-game-starlight--load-world app 1 nil)))
     (t
      (let* ((tmap (egfx-game-starlight--state-tilemap st))
             (tune (egfx-game-starlight--state-tuning st))
             (grav (float (or (plist-get tune :gravity) 540.0)))
             (spd  (float (or (plist-get tune :move-speed) 118.0)))
             (jmp  (float (or (plist-get tune :jump-speed) -232.0)))
             (coy  (float (or (plist-get tune :coyote-time) 0.11)))
             (axis-x (egfx-game-axis inp 'left 'right)))
        (when (> (egfx-game-starlight--state-invuln st) 0.0)
          (setf (egfx-game-starlight--state-invuln st)
                (max 0.0 (- (egfx-game-starlight--state-invuln st) dt))))
        (let ((mult (if (egfx-game-action-held-p inp 'dash) 1.32 1.0)))
          (setf (egfx-game-starlight--state-vx st) (* axis-x spd mult)))
        (when (< axis-x -0.1) (setf (egfx-game-starlight--state-facing-left st) t))
        (when (> axis-x  0.1) (setf (egfx-game-starlight--state-facing-left st) nil))
        (if (egfx-game-starlight--state-grounded st)
            (setf (egfx-game-starlight--state-coyote st) coy)
          (setf (egfx-game-starlight--state-coyote st)
                (max 0.0 (- (egfx-game-starlight--state-coyote st) dt))))
        (if (egfx-game-action-pressed-p inp 'jump)
            (setf (egfx-game-starlight--state-jump-buf st) 0.11)
          (setf (egfx-game-starlight--state-jump-buf st)
                (max 0.0 (- (egfx-game-starlight--state-jump-buf st) dt))))
        (when (and (> (egfx-game-starlight--state-jump-buf st) 0.0)
                   (> (egfx-game-starlight--state-coyote st) 0.0))
          (setf (egfx-game-starlight--state-vy st) jmp
                (egfx-game-starlight--state-grounded st) nil
                (egfx-game-starlight--state-coyote st) 0.0
                (egfx-game-starlight--state-jump-buf st) 0.0)
          (egfx-game-starlight--play-sfx (egfx-game-starlight--state-sfx-jump st))
          (egfx-game-particles-burst
           pool (+ (egfx-game-starlight--state-px st) 7.0)
           (+ (egfx-game-starlight--state-py st) 18.0)
           :count 6 :speed 36.0 :life 0.28 :size 2.5 :color '(0.95 0.96 0.98) :gravity 90.0))
        (when (and (egfx-game-action-released-p inp 'jump)
                   (< (egfx-game-starlight--state-vy st) -70.0))
          (setf (egfx-game-starlight--state-vy st) (* (egfx-game-starlight--state-vy st) 0.52)))
        (setf (egfx-game-starlight--state-vy st)
              (min 330.0 (+ (egfx-game-starlight--state-vy st) (* grav dt))))
        (let* ((was-ground (egfx-game-starlight--state-grounded st))
               (res (egfx-game-move-and-collide
                     tmap
                     (egfx-game-starlight--state-px st)
                     (egfx-game-starlight--state-py st)
                     (egfx-game-starlight--state-pw st)
                     (egfx-game-starlight--state-ph st)
                     (egfx-game-starlight--state-vx st)
                     (egfx-game-starlight--state-vy st)
                     dt)))
          (setf (egfx-game-starlight--state-px st) (plist-get res :x)
                (egfx-game-starlight--state-py st) (plist-get res :y)
                (egfx-game-starlight--state-vx st) (plist-get res :vx)
                (egfx-game-starlight--state-vy st) (plist-get res :vy)
                (egfx-game-starlight--state-grounded st) (plist-get res :grounded))
          (when (and (not was-ground) (plist-get res :grounded))
            (egfx-game-particles-burst
             pool (+ (egfx-game-starlight--state-px st) 7.0)
             (+ (egfx-game-starlight--state-py st) 18.0)
             :count 5 :speed 28.0 :life 0.22 :size 2.2
             :color (if (eq (egfx-game-starlight--state-sky-theme st) 'snow)
                        '(0.86 0.94 1.0)
                      '(0.76 0.62 0.45))
             :gravity 110.0)))
        (when (> (egfx-game-starlight--state-py st) 236.0)
          (setf (egfx-game-starlight--state-px st) (egfx-game-starlight--state-spawn-x st)
                (egfx-game-starlight--state-py st) (egfx-game-starlight--state-spawn-y st)
                (egfx-game-starlight--state-vx st) 0.0
                (egfx-game-starlight--state-vy st) 0.0)
          (egfx-game-starlight--hurt-hero app st))
        (let ((px (egfx-game-starlight--state-px st))
              (py (egfx-game-starlight--state-py st))
              (pw (egfx-game-starlight--state-pw st))
              (ph (egfx-game-starlight--state-ph st)))
          (dolist (sp (egfx-game-starlight--state-springs st))
            (when (> (plist-get sp :timer) 0.0)
              (plist-put sp :timer (max 0.0 (- (plist-get sp :timer) dt))))
            (when (and (>= (egfx-game-starlight--state-vy st) -10.0)
                       (egfx-game-aabb-overlap-p px py pw ph
                                                 (plist-get sp :x) (+ (plist-get sp :y) 4.0) 18.0 14.0))
              (plist-put sp :timer 0.30)
              (setf (egfx-game-starlight--state-vy st) (* jmp 1.34)
                    (egfx-game-starlight--state-grounded st) nil)
              (egfx-game-starlight--play-sfx (egfx-game-starlight--state-sfx-spring st))
              (egfx-game-camera-shake cam 0.25)
              (egfx-game-particles-burst
               pool (+ (plist-get sp :x) 9.0) (+ (plist-get sp :y) 4.0)
               :count 10 :speed 65.0 :life 0.35 :size 2.6 :color '(1.0 0.42 0.32) :gravity 110.0)))
          (dolist (sk (egfx-game-starlight--state-spikes st))
            (when (egfx-game-aabb-overlap-p px py pw ph
                                            (+ (plist-get sk :x) 3.0) (+ (plist-get sk :y) 8.0) 12.0 10.0)
              (egfx-game-starlight--hurt-hero app st)))
          (dolist (it (egfx-game-starlight--state-items st))
            (unless (plist-get it :taken)
              (let ((ix (plist-get it :x))
                    (iy (plist-get it :y)))
                (when (egfx-game-aabb-overlap-p px py pw ph ix iy 14.0 14.0)
                  (plist-put it :taken t)
                  (if (eq (plist-get it :kind) 'gem)
                      (progn
                        (cl-incf (egfx-game-starlight--state-score st) 100)
                        (egfx-game-starlight--play-sfx (egfx-game-starlight--state-sfx-gem st))
                        (egfx-game-particles-burst pool (+ ix 7) (+ iy 7)
                                                   :count 14 :speed 75.0 :life 0.45 :size 3.0
                                                   :color '(0.28 0.78 1.0) :gravity 100.0))
                    (cl-incf (egfx-game-starlight--state-coins st))
                    (cl-incf (egfx-game-starlight--state-score st) 25)
                    (egfx-game-starlight--play-sfx (egfx-game-starlight--state-sfx-coin st))
                    (egfx-game-particles-burst pool (+ ix 7) (+ iy 7)
                                               :count 8 :speed 55.0 :life 0.35 :size 2.5
                                               :color '(1.0 0.85 0.25) :gravity 120.0))))))
          (dolist (en (egfx-game-starlight--state-enemies st))
            (when (plist-get en :alive)
              (let* ((ex (+ (plist-get en :x) (* (plist-get en :vx) dt)))
                     (hx (or (plist-get en :home-x) ex))
                     (ey (if (eq (plist-get en :kind) 'flyer)
                             (+ (plist-get en :home-y) (* 12.0 (sin (* (egfx-game-app-elapsed app) 3.2))))
                           (plist-get en :y))))
                (when (or (> ex (+ hx 44.0)) (< ex (- hx 44.0)))
                  (plist-put en :vx (- (plist-get en :vx))))
                (plist-put en :x ex)
                (plist-put en :y ey)
                (when (egfx-game-aabb-overlap-p px py pw ph ex ey 18.0 16.0)
                  (if (> (egfx-game-starlight--state-vy st) 20.0)
                      (progn
                        (plist-put en :alive nil)
                        (setf (egfx-game-starlight--state-vy st) (* jmp 0.78))
                        (cl-incf (egfx-game-starlight--state-score st) 50)
                        (egfx-game-starlight--play-sfx (egfx-game-starlight--state-sfx-stomp st))
                        (egfx-game-camera-shake cam 0.45)
                        (egfx-game-particles-burst pool (+ ex 9) (+ ey 8)
                                                   :count 12 :speed 70.0 :life 0.4 :size 3.0
                                                   :color '(1.0 0.45 0.25) :gravity 160.0))
                    (egfx-game-starlight--hurt-hero app st))))))
          (when-let* ((gr (egfx-game-starlight--state-goal-rect st)))
            (when (egfx-game-aabb-overlap-p px py pw ph (nth 0 gr) (nth 1 gr) (nth 2 gr) (nth 3 gr))
              (setf (egfx-game-starlight--state-phase st) 'level-clear
                    (egfx-game-starlight--state-phase-timer st) 1.6)
              (cl-incf (egfx-game-starlight--state-score st) 250)
              (egfx-game-starlight--play-sfx (egfx-game-starlight--state-sfx-win st))
              (egfx-game-particles-burst pool (+ (nth 0 gr) 9) (+ (nth 1 gr) 6)
                                         :count 28 :speed 95.0 :life 0.85 :size 3.2
                                         :color '(0.35 0.95 0.60) :gravity 115.0)
              (ignore-errors
                (egfx-game-save-data "starlight-meadow"
                                     (list :best-score (egfx-game-starlight--state-score st)
                                           :coins (egfx-game-starlight--state-coins st)
                                           :max-level (egfx-game-starlight--state-level st))
                                     1)))))
        (egfx-game-camera-follow cam
                                 (+ (egfx-game-starlight--state-px st) 7.0)
                                 (+ (egfx-game-starlight--state-py st) 6.0)
                                 dt 7.5))))))

(defun egfx-game-starlight--draw-snow-sky (batch cx cy el)
  "Render deep crisp alpine blue-indigo gradient sky and twinkling stars."
  ;; Alpine gradient bands (deep indigo zenith -> cool ice-blue mist horizon)
  (egfx-game-draw-rect batch cx (+ cy 0.0)   320.0 42.0 0.07 0.12 0.26 1.0)
  (egfx-game-draw-rect batch cx (+ cy 42.0)  320.0 46.0 0.13 0.22 0.42 1.0)
  (egfx-game-draw-rect batch cx (+ cy 88.0)  320.0 48.0 0.23 0.38 0.60 1.0)
  (egfx-game-draw-rect batch cx (+ cy 136.0) 320.0 44.0 0.46 0.62 0.78 1.0)
  ;; Twinkling alpine stars
  (dolist (s egfx-game-starlight--snow-stars)
    (let* ((sx (+ cx (mod (- (nth 0 s) (* cx 0.08)) 320.0)))
           (sy (+ cy (nth 1 s)))
           (tw (+ 0.45 (* 0.55 (sin (+ (* el 2.6) (nth 2 s)))))))
      (egfx-game-draw-rect batch sx sy 1.5 1.5 0.90 0.95 1.0 tw))))

(defun egfx-game-starlight--draw-snowflakes (batch cx cy el)
  "Render subtle falling snowflakes across the viewport with zero allocations."
  (let ((i 0))
    (while (< i 28)
      (let* ((seed (float (* (1+ i) 37)))
             (speed (+ 18.0 (mod (* i 7.3) 22.0)))
             (sway (* 9.0 (sin (+ (* el 1.6) seed))))
             (fx (+ cx (mod (+ (* i 11.7) sway (- (* cx 0.25))) 320.0)))
             (fy (+ cy (mod (+ (* i 19.3) (* el speed)) 180.0)))
             (sz (if (= (mod i 3) 0) 2.0 1.3))
             (alpha (if (= (mod i 3) 0) 0.82 0.58)))
        (egfx-game-draw-rect batch fx fy sz sz 0.95 0.98 1.0 alpha))
      (setq i (1+ i)))))

(defun egfx-game-starlight--on-draw (app batch)
  "Render parallax sky, Tiled terrain, springs, spikes, hero, and pixel HUD."
  (let* ((st (egfx-game-app-user-data app))
         (cam (egfx-game-app-camera app))
         (el (egfx-game-app-elapsed app))
         (tiles (egfx-game-starlight--state-atlas-tiles st))
         (chars (egfx-game-starlight--state-atlas-chars st))
         (bgs   (egfx-game-starlight--state-atlas-bg st))
         (tmap  (egfx-game-starlight--state-tilemap st))
         (theme (egfx-game-starlight--state-sky-theme st))
         (snow-p (eq theme 'snow))
         (bg-cols (pcase theme
                    ('sunset '(4 5))
                    ('forest '(6 7))
                    ('snow   '(0 1 2 3))
                    (_       '(0 1 2 3))))
         (sky-rgb (pcase theme
                    ('sunset '(0.98 0.78 0.54))
                    ('forest '(0.58 0.94 0.68))
                    ('snow   '(0.07 0.12 0.26))
                    (_       '(0.85 0.96 0.98))))
         (cx (egfx-game-camera-x cam))
         (cy (egfx-game-camera-y cam)))
    (egfx-game-batch-begin batch (nth 0 sky-rgb) (nth 1 sky-rgb) (nth 2 sky-rgb))
    (when snow-p
      (egfx-game-starlight--draw-snow-sky batch cx cy el))
    (let* ((par-x (* cx 0.35))
           (base-col (floor (/ par-x 48.0)))
           (ncols (length bg-cols))
           (tr (if snow-p 0.86 1.0))
           (tg (if snow-p 0.93 1.0))
           (tb (if snow-p 1.0 1.0))
           (ta (if snow-p 0.78 1.0)))
      (cl-loop for i from -1 to 9 do
               (let* ((wx (+ (* (+ base-col i) 48.0) (* cx 0.65)))
                      (tc (nth (mod (+ base-col i 1000) ncols) bg-cols)))
                 (egfx-game-draw-tile batch bgs (+ tc 0)  wx (+ cy 22.0)  48.0 48.0 nil nil tr tg tb ta)
                 (egfx-game-draw-tile batch bgs (+ tc 8)  wx (+ cy 70.0)  48.0 48.0 nil nil tr tg tb ta)
                 (egfx-game-draw-tile batch bgs (+ tc 16) wx (+ cy 118.0) 48.0 48.0 nil nil tr tg tb ta)
                 (egfx-game-draw-tile batch bgs (+ tc 16) wx (+ cy 166.0) 48.0 48.0 nil nil tr tg tb ta))))
    (egfx-game-draw-tilemap batch tmap tiles cam "decor")
    (egfx-game-draw-tilemap batch tmap tiles cam "solid")
    (when-let* ((gr (egfx-game-starlight--state-goal-rect st)))
      (let ((ftile (egfx-game-anim-frame '(111 112) 4.0 el)))
        (egfx-game-draw-tile batch tiles ftile (nth 0 gr) (nth 1 gr) 18.0 18.0)))
    (dolist (sp (egfx-game-starlight--state-springs st))
      (egfx-game-draw-tile batch tiles
                           (if (> (plist-get sp :timer) 0.0) 108 107)
                           (plist-get sp :x) (plist-get sp :y) 18.0 18.0))
    (dolist (sk (egfx-game-starlight--state-spikes st))
      (egfx-game-draw-tile batch tiles 68 (plist-get sk :x) (plist-get sk :y) 18.0 18.0))
    (let ((coin-tile (egfx-game-anim-frame '(151 152) 5.0 el)))
      (dolist (it (egfx-game-starlight--state-items st))
        (unless (plist-get it :taken)
          (let ((bob (* 2.5 (sin (+ (* el 4.2) (* (plist-get it :x) 0.05))))))
            (if (eq (plist-get it :kind) 'gem)
                (egfx-game-draw-tile batch tiles 67 (plist-get it :x) (+ (plist-get it :y) bob) 16.0 16.0)
              (egfx-game-draw-tile batch tiles coin-tile (plist-get it :x) (+ (plist-get it :y) bob) 16.0 16.0))))))
    (dolist (en (egfx-game-starlight--state-enemies st))
      (when (plist-get en :alive)
        (let* ((flip (> (plist-get en :vx) 0.0))
               (frame (if (eq (plist-get en :kind) 'flyer)
                          (egfx-game-anim-frame '(24 25 26 25) 9.0 el)
                        (egfx-game-anim-frame '(15 16 17) 7.0 el))))
          (egfx-game-draw-tile batch chars frame
                               (- (plist-get en :x) 3.0)
                               (- (plist-get en :y) 6.0)
                               24.0 24.0 flip nil))))
    (let* ((moving (> (abs (egfx-game-starlight--state-vx st)) 5.0))
           (hero-tile (if (or moving (not (egfx-game-starlight--state-grounded st)))
                          (egfx-game-anim-frame '(0 1) 9.0 el)
                        0))
           (blink (and (> (egfx-game-starlight--state-invuln st) 0.0)
                       (= (mod (floor (* el 16.0)) 2) 0))))
      (unless blink
        (egfx-game-draw-tile batch chars hero-tile
                             (- (egfx-game-starlight--state-px st) 5.0)
                             (- (egfx-game-starlight--state-py st) 6.0)
                             24.0 24.0
                             (not (egfx-game-starlight--state-facing-left st))
                             nil)))
    (egfx-game-draw-particles batch (egfx-game-starlight--state-particles st))
    (when snow-p
      (egfx-game-starlight--draw-snowflakes batch cx cy el))
    ;; Crisp 8x8 pixel text HUD
    (let ((hx (+ cx 8.0))
          (hy (+ cy 7.0)))
      (egfx-game-draw-rect batch (+ cx 4.0) (+ cy 4.0) 144.0 20.0 0.05 0.08 0.16 0.62)
      (egfx-game-draw-rect batch (+ cx 220.0) (+ cy 4.0) 96.0 20.0 0.05 0.08 0.16 0.62)
      (dotimes (i 3)
        (egfx-game-draw-tile batch tiles
                             (if (< i (egfx-game-starlight--state-hearts st)) 44 46)
                             (+ hx (* i 14.0)) hy 13.0 13.0))
      (egfx-game-draw-text batch
                           (format "W%d" (egfx-game-starlight--state-level st))
                           (+ hx 48.0) (+ cy 10.0)
                           :scale 1.0 :r 0.45 :g 0.88 :b 1.0 :shadow t)
      (egfx-game-draw-tile batch tiles 151 (+ hx 74.0) hy 13.0 13.0)
      (egfx-game-draw-text batch
                           (format "×%02d" (egfx-game-starlight--state-coins st))
                           (+ hx 90.0) (+ cy 10.0)
                           :scale 1.0 :r 1.0 :g 0.88 :b 0.32 :shadow t)
      (egfx-game-draw-tile batch tiles 67 (+ cx 225.0) hy 13.0 13.0)
      (egfx-game-draw-text batch
                           (format "%05d" (egfx-game-starlight--state-score st))
                           (+ cx 310.0) (+ cy 10.0)
                           :scale 1.0 :r 0.96 :g 0.98 :b 1.0 :align 'right :shadow t))
    ;; Title / world-intro banner (fades cleanly after opening seconds)
    (let ((phase (egfx-game-starlight--state-phase st))
          (bt (egfx-game-starlight--state-banner-timer st)))
      (when (and (eq phase 'play) (> bt 0.0))
        (let* ((alpha (min 1.0 (* bt 1.6)))
               (spec (egfx-game-starlight--world-spec (egfx-game-starlight--state-level st)))
               (sub (or (plist-get spec :banner) "WORLD 1 - SUNNY MEADOW")))
          (egfx-game-draw-rect batch (+ cx 52.0) (+ cy 34.0) 216.0 34.0 0.05 0.08 0.16 (* 0.72 alpha))
          (egfx-game-draw-rect batch (+ cx 52.0) (+ cy 34.0) 216.0 2.0 0.98 0.84 0.35 (* 0.85 alpha))
          (egfx-game-draw-text batch "STARLIGHT MEADOW"
                               (+ cx 160.0) (+ cy 41.0)
                               :scale 1.25 :r 1.0 :g 0.94 :b 0.62 :a alpha
                               :align 'center :shadow t)
          (egfx-game-draw-text batch sub
                               (+ cx 160.0) (+ cy 55.0)
                               :scale 1.0 :r 0.78 :g 0.90 :b 1.0 :a alpha
                               :align 'center :shadow t)))
      ;; Phase overlay banners
      (pcase phase
        ('level-clear
         (egfx-game-draw-rect batch (+ cx 54.0) (+ cy 56.0) 212.0 54.0 0.05 0.09 0.18 0.88)
         (egfx-game-draw-rect batch (+ cx 54.0) (+ cy 56.0) 212.0 2.0 0.35 0.95 0.62 0.95)
         (egfx-game-draw-text batch "STAGE CLEAR!"
                              (+ cx 160.0) (+ cy 66.0)
                              :scale 1.5 :r 0.38 :g 0.96 :b 0.65
                              :align 'center :shadow t)
         (egfx-game-draw-text batch (format "SCORE %d" (egfx-game-starlight--state-score st))
                              (+ cx 160.0) (+ cy 88.0)
                              :scale 1.0 :r 1.0 :g 0.90 :b 0.42
                              :align 'center :shadow t))
        ('victory
         (egfx-game-draw-rect batch (+ cx 46.0) (+ cy 48.0) 228.0 70.0 0.05 0.09 0.18 0.90)
         (egfx-game-draw-rect batch (+ cx 46.0) (+ cy 48.0) 228.0 2.0 1.0 0.86 0.30 0.95)
         (egfx-game-draw-text batch "VICTORY!"
                              (+ cx 160.0) (+ cy 58.0)
                              :scale 2.0 :r 1.0 :g 0.88 :b 0.30
                              :align 'center :shadow t)
         (egfx-game-draw-text batch (format "FINAL SCORE %d" (egfx-game-starlight--state-score st))
                              (+ cx 160.0) (+ cy 84.0)
                              :scale 1.0 :r 0.96 :g 0.98 :b 1.0
                              :align 'center :shadow t)
         (egfx-game-draw-text batch "PRESS SPACE TO REPLAY"
                              (+ cx 160.0) (+ cy 100.0)
                              :scale 1.0 :r 0.62 :g 0.84 :b 1.0
                              :align 'center :shadow t))
        ('gameover
         (egfx-game-draw-rect batch (+ cx 44.0) (+ cy 56.0) 232.0 56.0 0.10 0.05 0.09 0.90)
         (egfx-game-draw-rect batch (+ cx 44.0) (+ cy 56.0) 232.0 2.0 0.98 0.36 0.42 0.95)
         (egfx-game-draw-text batch "GAME OVER - PRESS R"
                              (+ cx 160.0) (+ cy 68.0)
                              :scale 1.25 :r 1.0 :g 0.45 :b 0.48
                              :align 'center :shadow t)
         (egfx-game-draw-text batch "OR SPACE TO RETRY"
                              (+ cx 160.0) (+ cy 90.0)
                              :scale 1.0 :r 0.86 :g 0.90 :b 0.96
                              :align 'center :shadow t))))))

(defun egfx-game-starlight-play (&optional start-loop)
  "Launch Starlight Meadow (3-world CC0 Kenney pixel platformer) in Emacs.
When called interactively, starts the 60 FPS GPU loop automatically.
Optional START-LOOP overrides loop startup (defaults to t)."
  (interactive (list t))
  (let ((loop-p (if (called-interactively-p 'any) t (if (null start-loop) nil t))))
    (egfx-game-start
     :id "starlight-meadow"
     :title (format "Starlight Meadow · 1/3 %s"
                    (egfx-game-t "Sunny Meadow" "阳光草甸"))
     :virtual-w 320
     :virtual-h 180
     :fps 60
     :start-loop loop-p
     :goal (egfx-game-t
            "3-world pixel platformer (Sunny Meadow, Sunset Canyon, Starlight Snowpeak): collect coins & gems, bounce off springs, stomp foes, and reach the goal flag."
            "三座主题世界（阳光草甸、暮色峡谷、星光雪峰）的横版像素跳跃：收集金币与宝石、借弹簧跨越地形、抵达终点红旗过关。")
     :on-restart (lambda (app)
                   (let ((st (egfx-game-app-user-data app)))
                     (setf (egfx-game-starlight--state-hearts st) 3)
                     (egfx-game-starlight--load-world app (egfx-game-starlight--state-level st) t)))
     :initial-scene
     (list :name 'play
           :on-enter #'egfx-game-starlight--on-enter
           :on-exit #'egfx-game-starlight--on-exit
           :on-update #'egfx-game-starlight--on-update
           :on-draw #'egfx-game-starlight--on-draw))))

(defun egfx-game-starlight-live-tune ()
  "Open Starlight Meadow's `tuning.el' in a side window for live tuning."
  (interactive)
  (find-file-other-window (egfx-game-starlight--asset "tuning.el")))

(provide 'egfx-game-starlight)
;;; egfx-game-starlight.el ends here
