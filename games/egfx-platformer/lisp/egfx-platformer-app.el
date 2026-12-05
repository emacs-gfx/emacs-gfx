;;; egfx-platformer-app.el --- CC0 Kenney Pixel Platformer showcase for egfx-game -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; High-polish 60 FPS GPU platformer built atop `egfx-game', `egfx-wgpu' 2.0
;; (hardware-instanced Sprite Batch + PNG GPU textures + Post-FX), and
;; `egfx-audio', powered by official CC0 1.0 Kenney Pixel Platformer art,
;; Tiled `.tmj' level loading, and live-coding file-save hot-reload.

;;; Code:

(require 'cl-lib)
(require 'egfx)
(require 'egfx-wgpu)
(require 'egfx-audio)
(require 'egfx-game)

(defgroup egfx-platformer nil
  "CC0 2D Pixel Platformer showcase built on `egfx-game'."
  :group 'games
  :prefix "egfx-platformer-")

(defvar egfx-platformer--root
  (let* ((f (or load-file-name buffer-file-name (locate-library "egfx-platformer")))
         (d (and f (file-name-directory f))))
    (if (and d (string= (file-name-nondirectory (directory-file-name d)) "lisp"))
        (file-name-directory (directory-file-name d))
      d))
  "Package root directory for `egfx-platformer'.")

(defun egfx-platformer--asset (rel)
  "Return absolute path to REL inside `egfx-platformer/assets/'."
  (expand-file-name rel (expand-file-name "assets" egfx-platformer--root)))

(defun egfx-platformer--read-tuning ()
  "Read live-editable gameplay plist from `assets/tuning.el'."
  (let ((path (egfx-platformer--asset "tuning.el")))
    (if (file-readable-p path)
        (with-temp-buffer
          (insert-file-contents path)
          (goto-char (point-min))
          (read (current-buffer)))
      '(:gravity 540.0 :move-speed 115.0 :jump-speed -228.0
        :coyote-time 0.10 :sky-theme day :postfx none))))

(cl-defstruct (egfx-platformer--state (:constructor egfx-platformer--state-make))
  "Mutable gameplay world state for `egfx-platformer'."
  atlas-tiles atlas-chars atlas-bg
  tilemap tuning particles
  (px 36.0) (py 126.0) (vx 0.0) (vy 0.0)
  (pw 14.0) (ph 18.0)
  (facing-left nil)
  (grounded nil)
  (coyote 0.0)
  (hearts 3)
  (coins 0)
  (score 0)
  (won nil)
  (invuln 0.0)
  (spawn-x 36.0) (spawn-y 126.0)
  (items nil)
  (enemies nil)
  (goal-rect nil)
  (sfx-jump nil) (sfx-coin nil) (sfx-gem nil) (sfx-stomp nil) (sfx-win nil))

(defun egfx-platformer--populate-from-map (st tmap)
  "Populate spawns, collectibles, enemies, and goal in ST from TMAP."
  (let ((items nil)
        (enemies nil)
        (goal nil))
    (dolist (obj (egfx-game-tilemap-objects tmap))
      (let ((ty (plist-get obj :type))
            (x (plist-get obj :x))
            (y (plist-get obj :y)))
        (cond
         ((equal ty "spawn")
          (setf (egfx-platformer--state-spawn-x st) x
                (egfx-platformer--state-spawn-y st) y
                (egfx-platformer--state-px st) x
                (egfx-platformer--state-py st) y))
         ((or (equal ty "coin") (equal ty "gem"))
          (push (list :kind (intern ty) :x x :y y :taken nil) items))
         ((equal ty "walker")
          (push (list :kind 'walker :x x :y y :home-x x :vx 34.0 :alive t) enemies))
         ((equal ty "flyer")
          (push (list :kind 'flyer :x x :y y :home-y y :vx 26.0 :alive t) enemies))
         ((equal ty "goal")
          (setq goal (list x y (plist-get obj :w) (plist-get obj :h)))))))
    (setf (egfx-platformer--state-items st) (nreverse items)
          (egfx-platformer--state-enemies st) (nreverse enemies)
          (egfx-platformer--state-goal-rect st) goal)))

(defun egfx-platformer--play-sfx (clip)
  "Trigger synthesized sound CLIP safely when audio mixer is live."
  (when (and clip (egfx-audio-live-p))
    (ignore-errors (egfx-audio-play clip :volume 0.55))))

(defun egfx-platformer--apply-tuning (app tuning)
  "Apply hot-reloaded TUNING plist to running APP."
  (let ((st (egfx-game-app-user-data app)))
    (setf (egfx-platformer--state-tuning st) tuning)
    (when-let* ((fx (plist-get tuning :postfx)))
      (when (memq fx '(none crt bloom vignette))
        (setf (egfx-game-app-postfx app) fx)
        (ignore-errors (egfx-wgpu-set-postfx (egfx-game-app-canvas app) fx 0.65))))))

(defun egfx-platformer--on-enter (app)
  "Load GPU CC0 Kenney atlases, Tiled map, SFX, and hot-reload watches for APP."
  (let* ((cv (egfx-game-app-canvas app))
         (tiles (egfx-game-atlas-load cv (egfx-platformer--asset "kenney/tilemap_packed.png") 18 18 'nearest))
         (chars (egfx-game-atlas-load cv (egfx-platformer--asset "kenney/tilemap-characters_packed.png") 24 24 'nearest))
         (bgs   (egfx-game-atlas-load cv (egfx-platformer--asset "kenney/tilemap-backgrounds_packed.png") 24 24 'nearest))
         (tmap  (egfx-game-tilemap-load (egfx-platformer--asset "level1.tmj") "solid"))
         (tuning (egfx-platformer--read-tuning))
         (st (egfx-platformer--state-make
              :atlas-tiles tiles
              :atlas-chars chars
              :atlas-bg bgs
              :tilemap tmap
              :tuning tuning
              :particles (egfx-game-particles-make))))
    (egfx-platformer--populate-from-map st tmap)
    (when (egfx-audio-live-p)
      (setf (egfx-platformer--state-sfx-jump st)
            (ignore-errors (egfx-audio-make-tone :wave 'square :freq 440.0 :duration 0.08 :volume 0.4))
            (egfx-platformer--state-sfx-coin st)
            (ignore-errors (egfx-audio-make-tone :wave 'triangle :freq 880.0 :duration 0.09 :volume 0.5))
            (egfx-platformer--state-sfx-gem st)
            (ignore-errors (egfx-audio-make-tone :wave 'sine :freq 1175.0 :duration 0.16 :volume 0.55))
            (egfx-platformer--state-sfx-stomp st)
            (ignore-errors (egfx-audio-make-tone :wave 'saw :freq 180.0 :duration 0.10 :volume 0.5))
            (egfx-platformer--state-sfx-win st)
            (ignore-errors (egfx-audio-make-tone :wave 'triangle :freq 660.0 :duration 0.25 :volume 0.6))))
    (setf (egfx-game-app-user-data app) st)
    (setf (egfx-game-camera-world-w (egfx-game-app-camera app))
          (float (* (egfx-game-tilemap-width tmap) (egfx-game-tilemap-tile-w tmap)))
          (egfx-game-camera-world-h (egfx-game-app-camera app))
          (float (* (egfx-game-tilemap-height tmap) (egfx-game-tilemap-tile-h tmap))))
    (egfx-platformer--apply-tuning app tuning)
    ;; Live-coding file-save watches (zero-restart tuning + level reload!)
    (egfx-game-watch-file
     app (egfx-platformer--asset "tuning.el")
     (lambda (a _path)
       (egfx-platformer--apply-tuning a (egfx-platformer--read-tuning))))
    (egfx-game-watch-file
     app (egfx-platformer--asset "level1.tmj")
     (lambda (a path)
       (let ((cur (egfx-game-app-user-data a))
             (nm (egfx-game-tilemap-load path "solid")))
         (setf (egfx-platformer--state-tilemap cur) nm))))))

(defun egfx-platformer--on-update (app dt)
  "Advance hero physics, enemies, items, particles, and camera on APP over DT."
  (let* ((st (egfx-game-app-user-data app))
         (inp (egfx-game-app-input app))
         (cam (egfx-game-app-camera app))
         (tmap (egfx-platformer--state-tilemap st))
         (tune (egfx-platformer--state-tuning st))
         (grav (float (or (plist-get tune :gravity) 540.0)))
         (spd  (float (or (plist-get tune :move-speed) 115.0)))
         (jmp  (float (or (plist-get tune :jump-speed) -228.0)))
         (coy  (float (or (plist-get tune :coyote-time) 0.10)))
         (axis-x (egfx-game-axis inp 'left 'right))
         (pool (egfx-platformer--state-particles st)))
    (when (> (egfx-platformer--state-invuln st) 0.0)
      (setf (egfx-platformer--state-invuln st)
            (max 0.0 (- (egfx-platformer--state-invuln st) dt))))
    ;; Horizontal movement
    (setf (egfx-platformer--state-vx st) (* axis-x spd))
    (when (< axis-x -0.1) (setf (egfx-platformer--state-facing-left st) t))
    (when (> axis-x  0.1) (setf (egfx-platformer--state-facing-left st) nil))
    ;; Coyote timer + Jump
    (if (egfx-platformer--state-grounded st)
        (setf (egfx-platformer--state-coyote st) coy)
      (setf (egfx-platformer--state-coyote st)
            (max 0.0 (- (egfx-platformer--state-coyote st) dt))))
    (when (and (egfx-game-action-pressed-p inp 'jump)
               (> (egfx-platformer--state-coyote st) 0.0))
      (setf (egfx-platformer--state-vy st) jmp
            (egfx-platformer--state-grounded st) nil
            (egfx-platformer--state-coyote st) 0.0)
      (egfx-platformer--play-sfx (egfx-platformer--state-sfx-jump st))
      (egfx-game-particles-burst
       pool (+ (egfx-platformer--state-px st) 7.0)
       (+ (egfx-platformer--state-py st) 18.0)
       :count 6 :speed 36.0 :life 0.28 :size 2.5 :color '(0.95 0.96 0.98) :gravity 90.0))
    ;; Gravity + Tilemap collision
    (setf (egfx-platformer--state-vy st)
          (min 320.0 (+ (egfx-platformer--state-vy st) (* grav dt))))
    (let* ((was-ground (egfx-platformer--state-grounded st))
           (res (egfx-game-move-and-collide
                 tmap
                 (egfx-platformer--state-px st)
                 (egfx-platformer--state-py st)
                 (egfx-platformer--state-pw st)
                 (egfx-platformer--state-ph st)
                 (egfx-platformer--state-vx st)
                 (egfx-platformer--state-vy st)
                 dt)))
      (setf (egfx-platformer--state-px st) (plist-get res :x)
            (egfx-platformer--state-py st) (plist-get res :y)
            (egfx-platformer--state-vx st) (plist-get res :vx)
            (egfx-platformer--state-vy st) (plist-get res :vy)
            (egfx-platformer--state-grounded st) (plist-get res :grounded))
      (when (and (not was-ground) (plist-get res :grounded))
        (egfx-game-particles-burst
         pool (+ (egfx-platformer--state-px st) 7.0)
         (+ (egfx-platformer--state-py st) 18.0)
         :count 5 :speed 28.0 :life 0.22 :size 2.2 :color '(0.76 0.62 0.45) :gravity 110.0)))
    ;; Respawn on pit fall
    (when (> (egfx-platformer--state-py st) 240.0)
      (setf (egfx-platformer--state-px st) (egfx-platformer--state-spawn-x st)
            (egfx-platformer--state-py st) (egfx-platformer--state-spawn-y st)
            (egfx-platformer--state-vx st) 0.0
            (egfx-platformer--state-vy st) 0.0)
      (egfx-game-camera-shake cam 0.5))
    ;; Collectibles
    (let ((px (egfx-platformer--state-px st))
          (py (egfx-platformer--state-py st))
          (pw (egfx-platformer--state-pw st))
          (ph (egfx-platformer--state-ph st)))
      (dolist (it (egfx-platformer--state-items st))
        (unless (plist-get it :taken)
          (let ((ix (plist-get it :x))
                (iy (plist-get it :y)))
            (when (egfx-game-aabb-overlap-p px py pw ph ix iy 14.0 14.0)
              (plist-put it :taken t)
              (if (eq (plist-get it :kind) 'gem)
                  (progn
                    (cl-incf (egfx-platformer--state-score st) 100)
                    (egfx-platformer--play-sfx (egfx-platformer--state-sfx-gem st))
                    (egfx-game-particles-burst pool (+ ix 7) (+ iy 7)
                                               :count 14 :speed 75.0 :life 0.45 :size 3.0
                                               :color '(0.28 0.78 1.0) :gravity 100.0))
                (cl-incf (egfx-platformer--state-coins st))
                (cl-incf (egfx-platformer--state-score st) 25)
                (egfx-platformer--play-sfx (egfx-platformer--state-sfx-coin st))
                (egfx-game-particles-burst pool (+ ix 7) (+ iy 7)
                                           :count 8 :speed 55.0 :life 0.35 :size 2.5
                                           :color '(1.0 0.85 0.25) :gravity 120.0))))))
      ;; Enemies patrol & stomp
      (dolist (en (egfx-platformer--state-enemies st))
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
              (if (> (egfx-platformer--state-vy st) 20.0)
                  (progn
                    (plist-put en :alive nil)
                    (setf (egfx-platformer--state-vy st) (* jmp 0.75))
                    (cl-incf (egfx-platformer--state-score st) 50)
                    (egfx-platformer--play-sfx (egfx-platformer--state-sfx-stomp st))
                    (egfx-game-camera-shake cam 0.45)
                    (egfx-game-particles-burst pool (+ ex 9) (+ ey 8)
                                               :count 12 :speed 70.0 :life 0.4 :size 3.0
                                               :color '(1.0 0.45 0.25) :gravity 160.0))
                (when (<= (egfx-platformer--state-invuln st) 0.0)
                  (setf (egfx-platformer--state-invuln st) 1.2
                        (egfx-platformer--state-hearts st)
                        (max 1 (1- (egfx-platformer--state-hearts st)))
                        (egfx-platformer--state-vy st) -120.0)
                  (egfx-game-camera-shake cam 0.65)))))))
      ;; Goal flag victory celebration
      (when-let* ((gr (and (not (egfx-platformer--state-won st))
                           (egfx-platformer--state-goal-rect st))))
        (when (egfx-game-aabb-overlap-p px py pw ph (nth 0 gr) (nth 1 gr) (nth 2 gr) (nth 3 gr))
          (setf (egfx-platformer--state-won st) t)
          (cl-incf (egfx-platformer--state-score st) 250)
          (egfx-platformer--play-sfx (egfx-platformer--state-sfx-win st))
          (egfx-game-particles-burst pool (+ (nth 0 gr) 9) (+ (nth 1 gr) 6)
                                     :count 28 :speed 95.0 :life 0.8 :size 3.2
                                     :color '(0.35 0.95 0.60) :gravity 120.0)
          (ignore-errors
            (egfx-game-save-data "egfx-platformer"
                                 (list :best-score (egfx-platformer--state-score st)
                                       :coins (egfx-platformer--state-coins st))
                                 1)))))
    (egfx-game-particles-update pool dt)
    (egfx-game-camera-follow cam
                             (+ (egfx-platformer--state-px st) 7.0)
                             (+ (egfx-platformer--state-py st) 6.0)
                             dt 7.5)))

(defun egfx-platformer--draw-hud-number (batch tiles num x y)
  "Draw non-negative integer NUM using Kenney pixel digits (tiles 160..169)."
  (let ((s (format "%d" (max 0 num)))
        (cx (float x)))
    (dotimes (i (length s))
      (let ((d (- (aref s i) ?0)))
        (when (<= 0 d 9)
          (egfx-game-draw-tile batch tiles (+ 160 d) cx y 11.0 11.0)
          (setq cx (+ cx 10.0)))))))

(defun egfx-platformer--on-draw (app batch)
  "Render parallax sky, Tiled terrain, CC0 sprites, particles, and pixel HUD."
  (let* ((st (egfx-game-app-user-data app))
         (cam (egfx-game-app-camera app))
         (el (egfx-game-app-elapsed app))
         (tiles (egfx-platformer--state-atlas-tiles st))
         (chars (egfx-platformer--state-atlas-chars st))
         (bgs   (egfx-platformer--state-atlas-bg st))
         (tmap  (egfx-platformer--state-tilemap st))
         (theme (or (plist-get (egfx-platformer--state-tuning st) :sky-theme) 'day))
         (bg-cols (pcase theme ('sunset '(4 5)) ('forest '(6 7)) (_ '(0 1 2 3))))
         (sky-rgb (pcase theme
                    ('sunset '(0.98 0.78 0.45))
                    ('forest '(0.46 0.92 0.64))
                    (_       '(0.85 0.96 0.98))))
         (cx (egfx-game-camera-x cam))
         (cy (egfx-game-camera-y cam)))
    (egfx-game-batch-begin batch (nth 0 sky-rgb) (nth 1 sky-rgb) (nth 2 sky-rgb))
    ;; 1. Parallax tiled sky, clouds & rolling hills (24x24 -> scaled 48x48)
    (let* ((par-x (* cx 0.35))
           (base-col (floor (/ par-x 48.0)))
           (ncols (length bg-cols)))
      (cl-loop for i from -1 to 9 do
               (let* ((wx (+ (* (+ base-col i) 48.0) (* cx 0.65)))
                      (tc (nth (mod (+ base-col i 1000) ncols) bg-cols)))
                 (egfx-game-draw-tile batch bgs (+ tc 0)  wx (+ cy 22.0)  48.0 48.0)
                 (egfx-game-draw-tile batch bgs (+ tc 8)  wx (+ cy 70.0)  48.0 48.0)
                 (egfx-game-draw-tile batch bgs (+ tc 16) wx (+ cy 118.0) 48.0 48.0)
                 (egfx-game-draw-tile batch bgs (+ tc 16) wx (+ cy 166.0) 48.0 48.0))))
    ;; 2. Tiled `.tmj' decor + solid terrain layers
    (egfx-game-draw-tilemap batch tmap tiles cam "decor")
    (egfx-game-draw-tilemap batch tmap tiles cam "solid")
    ;; 3. Animated coins & sparkling gems
    (let ((coin-tile (egfx-game-anim-frame '(151 152) 5.0 el)))
      (dolist (it (egfx-platformer--state-items st))
        (unless (plist-get it :taken)
          (let ((bob (* 2.5 (sin (+ (* el 4.2) (* (plist-get it :x) 0.05))))))
            (if (eq (plist-get it :kind) 'gem)
                (egfx-game-draw-tile batch tiles 67 (plist-get it :x) (+ (plist-get it :y) bob) 16.0 16.0)
              (egfx-game-draw-tile batch tiles coin-tile (plist-get it :x) (+ (plist-get it :y) bob) 16.0 16.0))))))
    ;; 4. Patrolling robots & flapping winged flyers
    (dolist (en (egfx-platformer--state-enemies st))
      (when (plist-get en :alive)
        (let* ((flip (> (plist-get en :vx) 0.0))
               (frame (if (eq (plist-get en :kind) 'flyer)
                          (egfx-game-anim-frame '(24 25 26 25) 9.0 el)
                        (egfx-game-anim-frame '(15 16 17) 7.0 el))))
          (egfx-game-draw-tile batch chars frame
                               (- (plist-get en :x) 3.0)
                               (- (plist-get en :y) 6.0)
                               24.0 24.0 flip nil))))
    ;; 5. Cute animated Kenney hero
    (let* ((moving (> (abs (egfx-platformer--state-vx st)) 5.0))
           (hero-tile (if (or moving (not (egfx-platformer--state-grounded st)))
                          (egfx-game-anim-frame '(0 1) 9.0 el)
                        0))
           (blink (and (> (egfx-platformer--state-invuln st) 0.0)
                       (= (mod (floor (* el 16.0)) 2) 0))))
      (unless blink
        (egfx-game-draw-tile batch chars hero-tile
                             (- (egfx-platformer--state-px st) 5.0)
                             (- (egfx-platformer--state-py st) 6.0)
                             24.0 24.0
                             (not (egfx-platformer--state-facing-left st))
                             nil)))
    ;; 6. GPU Particle bursts
    (egfx-game-draw-particles batch (egfx-platformer--state-particles st))
    ;; 7. Screen-space crisp Kenney Pixel HUD (Hearts + Coin counter + Score)
    (let ((hx (+ cx 8.0))
          (hy (+ cy 8.0)))
      (dotimes (i 3)
        (egfx-game-draw-tile batch tiles
                             (if (< i (egfx-platformer--state-hearts st)) 44 46)
                             (+ hx (* i 15.0)) hy 14.0 14.0))
      (egfx-game-draw-tile batch tiles 151 (+ hx 56.0) hy 14.0 14.0)
      (egfx-game-draw-tile batch tiles 158 (+ hx 70.0) (+ hy 2.0) 10.0 10.0)
      (egfx-platformer--draw-hud-number batch tiles (egfx-platformer--state-coins st) (+ hx 81.0) (+ hy 2.0))
      (egfx-platformer--draw-hud-number batch tiles (egfx-platformer--state-score st) (+ cx 268.0) (+ hy 2.0)))))

(defun egfx-platformer-play (&optional start-loop)
  "Launch the CC0 Kenney Pixel Platformer showcase game in Emacs.
When called interactively, starts the 60 FPS GPU loop automatically.
Optional START-LOOP overrides loop startup (defaults to t)."
  (interactive (list t))
  (let ((loop-p (if (called-interactively-p 'any) t (if (null start-loop) nil t))))
    (egfx-game-start
     :id "egfx-platformer"
     :title "Pixel Platformer (CC0)"
     :virtual-w 320
     :virtual-h 180
     :fps 60
     :start-loop loop-p
     :initial-scene
     (list :name 'play
           :on-enter #'egfx-platformer--on-enter
           :on-update #'egfx-platformer--on-update
           :on-draw #'egfx-platformer--on-draw))))

(defun egfx-platformer-live-tune ()
  "Open `assets/tuning.el' in a side window for zero-restart live tuning."
  (interactive)
  (find-file-other-window (egfx-platformer--asset "tuning.el")))

(provide 'egfx-platformer-app)
;;; egfx-platformer-app.el ends here
