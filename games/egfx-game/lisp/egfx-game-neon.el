;;; egfx-game-neon.el --- Built-in Neon Survivors 60 FPS GPU bullet-heaven roguelite -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Built-in 60 FPS pure-Elisp GPU top-down bullet-heaven roguelite
;; ("Neon Survivors") hosted on `egfx-game'.  Renders a pulsing synthwave
;; cyber-arena at 320x180 virtual resolution using a single instanced GPU
;; quad batch (`egfx-wgpu' + Bloom/CRT/Vignette Post-FX), crisp 5x7 pixel
;; HUD banners, zero-GC fixed-capacity entity and particle pools, procedural
;; synthwave SFX/BGM via optional `egfx-audio', and live-coding hot-reload
;; from `assets/neon/tuning.el'.

;;; Code:

(require 'cl-lib)
(require 'egfx)
(require 'egfx-game-i18n)
(require 'egfx-game-keys)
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

;; ---------------------------------------------------------------------------
;; Constants & Zero-Allocation Pool Geometry
;; ---------------------------------------------------------------------------

(defvar egfx-game-neon--root
  (let* ((f (or (bound-and-true-p byte-compile-current-file)
                load-file-name
                buffer-file-name
                (locate-library "egfx-game")))
         (d (and f (file-name-directory f))))
    (if (and d (string= (file-name-nondirectory (directory-file-name d)) "lisp"))
        (file-name-directory (directory-file-name d))
      d))
  "Package root directory for `egfx-game' containing `assets/neon/'.")

(defconst egfx-game-neon--arena-w 640.0 "Logical arena width in pixels.")
(defconst egfx-game-neon--arena-h 360.0 "Logical arena height in pixels.")
(defconst egfx-game-neon--wall-pad 12.0 "Inset of glowing arena perimeter rails.")
(defconst egfx-game-neon--player-r 5.5 "Player collision radius.")
(defconst egfx-game-neon--blade-r 24.0 "Orbiting blade distance from player center.")
(defconst egfx-game-neon--max-blades 6 "Maximum orbiting plasma shields.")
(defconst egfx-game-neon--wave-duration 22.0 "Seconds per regular escalation wave.")

(defconst egfx-game-neon--proj-cap 96 "Fixed projectile pool capacity.")
(defconst egfx-game-neon--proj-stride 8
  "Floats/values per projectile slot: x y vx vy life dmg color-kind active.")

(defconst egfx-game-neon--enemy-cap 64 "Fixed enemy pool capacity.")
(defconst egfx-game-neon--enemy-stride 12
  "Slots per enemy: x y vx vy hp max-hp rad kind flash active ai blade-cd.")

(defconst egfx-game-neon--gem-cap 96 "Fixed XP gem pool capacity.")
(defconst egfx-game-neon--gem-stride 6
  "Slots per XP gem: x y value magnet-p active phase.")

(defconst egfx-game-neon--trail-cap 6 "Fixed dash afterimage ring capacity.")
(defconst egfx-game-neon--trail-stride 4
  "Slots per dash afterimage: x y rot alpha.")

(defconst egfx-game-neon--default-tuning
  '(:player-speed 108.0
    :dash-speed 295.0
    :fire-rate 3.2
    :spread-count 1
    :bullet-speed 245.0
    :magnet-radius 52.0
    :postfx bloom
    :bgm-enabled t)
  "Fallback gameplay tuning plist when `assets/neon/tuning.el' is unavailable.")

;; Pre-allocated RGB lists for zero-cons particle bursts.
(defconst egfx-game-neon--col-cyan    '(0.18 0.96 1.00))
(defconst egfx-game-neon--col-magenta '(1.00 0.24 0.78))
(defconst egfx-game-neon--col-amber   '(1.00 0.72 0.16))
(defconst egfx-game-neon--col-crimson '(1.00 0.22 0.34))
(defconst egfx-game-neon--col-violet  '(0.74 0.38 1.00))
(defconst egfx-game-neon--col-emerald '(0.20 1.00 0.56))
(defconst egfx-game-neon--col-gold    '(1.00 0.90 0.30))
(defconst egfx-game-neon--col-white   '(0.96 0.98 1.00))

;; 8-step dark synthwave bassline & offbeat arp pitch ratios (C minor).
(defconst egfx-game-neon--bgm-bass-ratios
  [1.0 1.0 1.1892 1.0 1.4983 1.3348 1.1892 0.8909]
  "8-step synthwave bassline pitch ratios relative to C2.")

(defconst egfx-game-neon--bgm-arp-ratios
  [1.0 1.4983 1.7818 1.4983 1.1892 1.4983 2.0 1.7818]
  "8-step synthwave arp accent pitch ratios relative to C4.")

;; Pre-resolved canonical USB HID scancodes for zero-allocation key polling.
(defconst egfx-game-neon--hid-1      (or (egfx-hid-code '\1) 30))
(defconst egfx-game-neon--hid-2      (or (egfx-hid-code '\2) 31))
(defconst egfx-game-neon--hid-3      (or (egfx-hid-code '\3) 32))
(defconst egfx-game-neon--hid-w      (or (egfx-hid-code 'w) 26))
(defconst egfx-game-neon--hid-a      (or (egfx-hid-code 'a) 4))
(defconst egfx-game-neon--hid-s      (or (egfx-hid-code 's) 22))
(defconst egfx-game-neon--hid-d      (or (egfx-hid-code 'd) 7))
(defconst egfx-game-neon--hid-r      (or (egfx-hid-code 'r) 21))
(defconst egfx-game-neon--hid-z      (or (egfx-hid-code 'z) 29))
(defconst egfx-game-neon--hid-x      (or (egfx-hid-code 'x) 27))
(defconst egfx-game-neon--hid-c      (or (egfx-hid-code 'c) 6))
(defconst egfx-game-neon--hid-space  (or (egfx-hid-code 'space) 44))
(defconst egfx-game-neon--hid-lshift (or (egfx-hid-code 'lshift) 225))
(defconst egfx-game-neon--hid-rshift (or (egfx-hid-code 'rshift) 229))

(defconst egfx-game-neon--wave-banners
  ["WAVE 1 - SURVIVE THE GRID"
   "WAVE 2 - AMBER DASHERS"
   "WAVE 3 - CRIMSON TANKS"
   "WAVE 4 - VIOLET ORBITERS"
   "WAVE 5 - APEX OVERLORD!"]
  "Static wave subtitle strings for Waves 1..5.")

;; ---------------------------------------------------------------------------
;; Assets & Live Tuning
;; ---------------------------------------------------------------------------

(defun egfx-game-neon--asset (rel)
  "Return absolute path to REL inside `egfx-game/assets/neon/'."
  (let ((root (or (let ((lib (locate-library "egfx-game")))
                    (and lib (file-name-directory lib)))
                  egfx-game-neon--root)))
    (expand-file-name rel (expand-file-name "assets/neon" root))))

(defun egfx-game-neon--read-tuning (&optional path)
  "Read live-editable gameplay plist from PATH (default `assets/neon/tuning.el')."
  (let ((file (or path (egfx-game-neon--asset "tuning.el"))))
    (if (and file (file-readable-p file))
        (condition-case nil
            (with-temp-buffer
              (insert-file-contents file)
              (goto-char (point-min))
              (let ((form (read (current-buffer))))
                (if (listp form) form egfx-game-neon--default-tuning)))
          (error egfx-game-neon--default-tuning))
      egfx-game-neon--default-tuning)))

;; ---------------------------------------------------------------------------
;; Mutable World State (Pre-Allocated Pools)
;; ---------------------------------------------------------------------------

(cl-defstruct (egfx-game-neon--state (:constructor egfx-game-neon--state-make))
  "Zero-GC runtime state and fixed-capacity entity pools for Neon Survivors."
  tuning
  particles
  ;; Cached tuning values (updated only on hot-reload).
  (tune-player-speed 108.0)
  (tune-dash-speed 295.0)
  (tune-fire-rate 3.2)
  (tune-spread-count 1)
  (tune-bullet-speed 245.0)
  (tune-magnet-radius 52.0)
  (tune-bgm-enabled t)
  ;; Pre-allocated flat pools.
  projs
  (proj-live 0)
  enemies
  (enemy-live 0)
  gems
  (gem-live 0)
  trails
  (trail-cursor 0)
  (trail-timer 0.0)
  ;; Player state.
  (px 320.0) (py 180.0)
  (vx 0.0) (vy 0.0)
  (aim-angle 0.0)
  (face-dx 1.0) (face-dy 0.0)
  (hp 5) (max-hp 5)
  (invuln 0.0)
  (hurt-flash 0.0)
  (dash-timer 0.0)
  (dash-cd 0.0)
  (dash-dx 1.0) (dash-dy 0.0)
  ;; Weapons & progression.
  (fire-cd 0.14)
  (bonus-fire-rate 0)
  (bonus-spread 0)
  (blade-count 0)
  (blade-speed-bonus 0.0)
  (blade-angle 0.0)
  (level 1)
  (xp 0)
  (xp-next 5)
  (score 0)
  (kills 0)
  (wave 1)
  (wave-timer 0.0)
  (spawn-cd 0.14)
  (boss-spawned nil)
  (boss-slot -1)
  (endless-p nil)
  (run-time 0.0)
  ;; Phase & banners.
  (phase 'play)
  (phase-timer 0.0)
  (banner-timer 2.6)
  (banner-sub "WAVE 1 - SURVIVE THE GRID")
  (upgrade-timer 0.0)
  (toast-text nil)
  (toast-timer 0.0)
  ;; Previous-tick raw HID edge bitmask.
  (key-mask 0)
  ;; Procedural synthwave audio clips & sequencer.
  (sfx-shoot nil)
  (sfx-pop nil)
  (sfx-gem nil)
  (sfx-levelup nil)
  (sfx-dash nil)
  (sfx-hurt nil)
  (sfx-win nil)
  (bgm-bass nil)
  (bgm-arp nil)
  (bgm-step 0)
  (bgm-timer 0.12)
  (beat-pulse 0.0)
  ;; Cached HUD strings (re-formatted only when values change).
  (hud-lv-val -1)    (hud-lv-str "LV 1")
  (hud-wave-val -1)  (hud-wave-str "W1")
  (hud-sec-val -1)   (hud-sec-str "00:00")
  (hud-score-val -1) (hud-score-str "00000"))

(defun egfx-game-neon--apply-tuning (app tuning)
  "Apply hot-reloaded TUNING plist to running Neon Survivors APP."
  (let* ((st (egfx-game-app-user-data app))
         (tmap (or tuning egfx-game-neon--default-tuning))
         (pspd (float (max 20.0 (or (plist-get tmap :player-speed) 108.0))))
         (dspd (float (max 60.0 (or (plist-get tmap :dash-speed) 295.0))))
         (fr   (float (max 0.4  (or (plist-get tmap :fire-rate) 3.2))))
         (spr  (max 1 (min 7 (truncate (or (plist-get tmap :spread-count) 1)))))
         (bspd (float (max 60.0 (or (plist-get tmap :bullet-speed) 245.0))))
         (mrad (float (max 12.0 (or (plist-get tmap :magnet-radius) 52.0))))
         (bgm  (if (plist-member tmap :bgm-enabled)
                   (and (plist-get tmap :bgm-enabled) t)
                 t))
         (fx   (plist-get tmap :postfx)))
    (setf (egfx-game-neon--state-tuning st) tmap
          (egfx-game-neon--state-tune-player-speed st) pspd
          (egfx-game-neon--state-tune-dash-speed st) dspd
          (egfx-game-neon--state-tune-fire-rate st) fr
          (egfx-game-neon--state-tune-spread-count st) spr
          (egfx-game-neon--state-tune-bullet-speed st) bspd
          (egfx-game-neon--state-tune-magnet-radius st) mrad
          (egfx-game-neon--state-tune-bgm-enabled st) bgm)
    (when (memq fx '(none crt bloom vignette))
      (setf (egfx-game-app-postfx app) fx)
      (when (and (egfx-game-app-canvas app)
                 (egfx-live-p (egfx-game-app-canvas app))
                 (fboundp 'egfx-wgpu-set-postfx))
        (ignore-errors (egfx-wgpu-set-postfx (egfx-game-app-canvas app) fx 0.65)))
      (when (buffer-live-p (egfx-game-app-buffer app))
        (with-current-buffer (egfx-game-app-buffer app)
          (force-mode-line-update))))))

(defun egfx-game-neon--reset-run (app)
  "Reset all Neon Survivors gameplay state in APP in-place without reallocating."
  (let* ((st (egfx-game-app-user-data app))
         (cam (egfx-game-app-camera app))
         (pool (egfx-game-neon--state-particles st)))
    (fillarray (egfx-game-neon--state-projs st) nil)
    (fillarray (egfx-game-neon--state-enemies st) nil)
    (fillarray (egfx-game-neon--state-gems st) nil)
    (fillarray (egfx-game-neon--state-trails st) 0.0)
    (setf (egfx-game-particles-count pool) 0
          (egfx-game-particles-cursor pool) 0)
    (setf (egfx-game-neon--state-proj-live st) 0
          (egfx-game-neon--state-enemy-live st) 0
          (egfx-game-neon--state-gem-live st) 0
          (egfx-game-neon--state-trail-cursor st) 0
          (egfx-game-neon--state-trail-timer st) 0.0
          (egfx-game-neon--state-px st) (* 0.5 egfx-game-neon--arena-w)
          (egfx-game-neon--state-py st) (* 0.5 egfx-game-neon--arena-h)
          (egfx-game-neon--state-vx st) 0.0
          (egfx-game-neon--state-vy st) 0.0
          (egfx-game-neon--state-aim-angle st) 0.0
          (egfx-game-neon--state-face-dx st) 1.0
          (egfx-game-neon--state-face-dy st) 0.0
          (egfx-game-neon--state-hp st) 5
          (egfx-game-neon--state-max-hp st) 5
          (egfx-game-neon--state-invuln st) 0.0
          (egfx-game-neon--state-hurt-flash st) 0.0
          (egfx-game-neon--state-dash-timer st) 0.0
          (egfx-game-neon--state-dash-cd st) 0.0
          (egfx-game-neon--state-dash-dx st) 1.0
          (egfx-game-neon--state-dash-dy st) 0.0
          (egfx-game-neon--state-fire-cd st) 0.14
          (egfx-game-neon--state-bonus-fire-rate st) 0
          (egfx-game-neon--state-bonus-spread st) 0
          (egfx-game-neon--state-blade-count st) 0
          (egfx-game-neon--state-blade-speed-bonus st) 0.0
          (egfx-game-neon--state-blade-angle st) 0.0
          (egfx-game-neon--state-level st) 1
          (egfx-game-neon--state-xp st) 0
          (egfx-game-neon--state-xp-next st) 5
          (egfx-game-neon--state-score st) 0
          (egfx-game-neon--state-kills st) 0
          (egfx-game-neon--state-wave st) 1
          (egfx-game-neon--state-wave-timer st) 0.0
          (egfx-game-neon--state-spawn-cd st) 0.14
          (egfx-game-neon--state-boss-spawned st) nil
          (egfx-game-neon--state-boss-slot st) -1
          (egfx-game-neon--state-endless-p st) nil
          (egfx-game-neon--state-run-time st) 0.0
          (egfx-game-neon--state-phase st) 'play
          (egfx-game-neon--state-phase-timer st) 0.0
          (egfx-game-neon--state-banner-timer st) 2.6
          (egfx-game-neon--state-banner-sub st) (aref egfx-game-neon--wave-banners 0)
          (egfx-game-neon--state-upgrade-timer st) 0.0
          (egfx-game-neon--state-toast-text st) nil
          (egfx-game-neon--state-toast-timer st) 0.0
          (egfx-game-neon--state-bgm-step st) 0
          (egfx-game-neon--state-bgm-timer st) 0.12
          (egfx-game-neon--state-beat-pulse st) 0.0
          (egfx-game-neon--state-hud-lv-val st) -1
          (egfx-game-neon--state-hud-wave-val st) -1
          (egfx-game-neon--state-hud-sec-val st) -1
          (egfx-game-neon--state-hud-score-val st) -1)
    (setf (egfx-game-camera-world-w cam) egfx-game-neon--arena-w
          (egfx-game-camera-world-h cam) egfx-game-neon--arena-h
          (egfx-game-camera-x cam) (- (* 0.5 egfx-game-neon--arena-w) 160.0)
          (egfx-game-camera-y cam) (- (* 0.5 egfx-game-neon--arena-h) 90.0)
          (egfx-game-camera-shake-trauma cam) 0.0
          (egfx-game-camera-shake-ox cam) 0.0
          (egfx-game-camera-shake-oy cam) 0.0)))

;; ---------------------------------------------------------------------------
;; Procedural Synthwave Audio
;; ---------------------------------------------------------------------------

(defun egfx-game-neon--play-sfx (app clip &optional volume rate)
  "Trigger synthesized sound CLIP safely when APP is unmuted and audio is live."
  (when (and clip
             (not (egfx-game-app-muted app))
             (fboundp 'egfx-audio-live-p)
             (egfx-audio-live-p))
    (ignore-errors
      (egfx-audio-play clip :volume (or volume 0.45) :rate (or rate 1.0)))))

(defun egfx-game-neon--step-bgm (app st dt)
  "Advance 8-step synthwave bassline pulse and visual beat glow."
  (let ((pulse (max 0.0 (- (egfx-game-neon--state-beat-pulse st) (* dt 4.2)))))
    (setf (egfx-game-neon--state-beat-pulse st) pulse))
  (let ((timer (- (egfx-game-neon--state-bgm-timer st) dt)))
    (if (> timer 0.0)
        (setf (egfx-game-neon--state-bgm-timer st) timer)
      (let ((step (egfx-game-neon--state-bgm-step st)))
        (setf (egfx-game-neon--state-bgm-timer st) 0.18
              (egfx-game-neon--state-bgm-step st) (mod (1+ step) 8)
              (egfx-game-neon--state-beat-pulse st) 1.0)
        (when (and (egfx-game-neon--state-tune-bgm-enabled st)
                   (not (egfx-game-app-muted app))
                   (not (egfx-game-app-paused app))
                   (fboundp 'egfx-audio-live-p)
                   (egfx-audio-live-p))
          (when-let* ((bass (egfx-game-neon--state-bgm-bass st)))
            (ignore-errors
              (egfx-audio-play bass
                               :volume 0.14
                               :rate (aref egfx-game-neon--bgm-bass-ratios step))))
          (when (and (= (mod step 2) 1)
                     (egfx-game-neon--state-bgm-arp st))
            (ignore-errors
              (egfx-audio-play (egfx-game-neon--state-bgm-arp st)
                               :volume 0.08
                               :rate (aref egfx-game-neon--bgm-arp-ratios step)))))))))

;; ---------------------------------------------------------------------------
;; Zero-Allocation Pool Spawners
;; ---------------------------------------------------------------------------

(defun egfx-game-neon--spawn-proj (st x y vx vy life dmg color-kind)
  "Insert one projectile into pre-allocated pool in ST; returns slot or nil."
  (let ((pv (egfx-game-neon--state-projs st))
        (stride egfx-game-neon--proj-stride)
        (cap egfx-game-neon--proj-cap)
        (i 0)
        (found nil))
    (while (and (< i cap) (not found))
      (let ((off (* i stride)))
        (unless (aref pv (+ off 7))
          (aset pv off        (float x))
          (aset pv (+ off 1)  (float y))
          (aset pv (+ off 2)  (float vx))
          (aset pv (+ off 3)  (float vy))
          (aset pv (+ off 4)  (float life))
          (aset pv (+ off 5)  (float dmg))
          (aset pv (+ off 6)  color-kind)
          (aset pv (+ off 7)  t)
          (cl-incf (egfx-game-neon--state-proj-live st))
          (setq found i)))
      (setq i (1+ i)))
    found))

(defun egfx-game-neon--spawn-enemy (st x y kind)
  "Insert one enemy of KIND at (X, Y) into pre-allocated pool in ST."
  (let ((ev (egfx-game-neon--state-enemies st))
        (stride egfx-game-neon--enemy-stride)
        (cap egfx-game-neon--enemy-cap)
        (wave (egfx-game-neon--state-wave st))
        (endless-scale (if (egfx-game-neon--state-endless-p st)
                           (+ 1.0 (* 0.18 (max 0 (- (egfx-game-neon--state-wave st) 5))))
                         1.0))
        (i 0)
        (found nil))
    (while (and (< i cap) (not found))
      (let ((off (* i stride)))
        (unless (aref ev (+ off 9))
          (let ((hp (pcase kind
                      ('chaser  (* 2.0 endless-scale))
                      ('dasher  (* 3.0 endless-scale))
                      ('tank    (* (+ 8.0 (* 0.5 (max 0 (- wave 3)))) endless-scale))
                      ('orbiter (* 4.0 endless-scale))
                      ('boss    (* 42.0 endless-scale))
                      (_        2.0)))
                (rad (pcase kind
                       ('tank    8.5)
                       ('orbiter 6.0)
                       ('boss    13.0)
                       (_        5.5)))
                (ai (pcase kind
                      ('dasher  (+ 1.2 (/ (float (random 100)) 100.0)))
                      ('orbiter (if (= (random 2) 0) 1.0 -1.0))
                      ('boss    2.4)
                      (_        0.0))))
            (aset ev off        (float x))
            (aset ev (+ off 1)  (float y))
            (aset ev (+ off 2)  0.0)
            (aset ev (+ off 3)  0.0)
            (aset ev (+ off 4)  (float hp))
            (aset ev (+ off 5)  (float hp))
            (aset ev (+ off 6)  rad)
            (aset ev (+ off 7)  kind)
            (aset ev (+ off 8)  0.0)
            (aset ev (+ off 9)  t)
            (aset ev (+ off 10) ai)
            (aset ev (+ off 11) 0.0)
            (cl-incf (egfx-game-neon--state-enemy-live st))
            (when (eq kind 'boss)
              (setf (egfx-game-neon--state-boss-slot st) i))
            (setq found i))))
      (setq i (1+ i)))
    found))

(defun egfx-game-neon--spawn-gem (st x y value)
  "Insert one XP gem of VALUE at (X, Y) into pre-allocated pool in ST."
  (let ((gv (egfx-game-neon--state-gems st))
        (stride egfx-game-neon--gem-stride)
        (cap egfx-game-neon--gem-cap)
        (i 0)
        (found nil))
    (while (and (< i cap) (not found))
      (let ((off (* i stride)))
        (unless (aref gv (+ off 4))
          (aset gv off       (float x))
          (aset gv (+ off 1) (float y))
          (aset gv (+ off 2) value)
          (aset gv (+ off 3) nil)
          (aset gv (+ off 4) t)
          (aset gv (+ off 5) (/ (float (random 628)) 100.0))
          (cl-incf (egfx-game-neon--state-gem-live st))
          (setq found i)))
      (setq i (1+ i)))
    found))

(defun egfx-game-neon--push-trail (st x y rot alpha)
  "Write one dash afterimage into the fixed 6-slot ring buffer in ST."
  (let* ((tv (egfx-game-neon--state-trails st))
         (cur (egfx-game-neon--state-trail-cursor st))
         (off (* cur egfx-game-neon--trail-stride)))
    (aset tv off       (float x))
    (aset tv (+ off 1) (float y))
    (aset tv (+ off 2) (float rot))
    (aset tv (+ off 3) (float alpha))
    (setf (egfx-game-neon--state-trail-cursor st)
          (mod (1+ cur) egfx-game-neon--trail-cap))))

(defun egfx-game-neon--spawn-around-player (st kind)
  "Spawn an enemy of KIND near the arena/viewport perimeter around the player."
  (let* ((ang (/ (float (random 6283)) 1000.0))
         (dist (+ 128.0 (float (random 44))))
         (min-x (+ egfx-game-neon--wall-pad 10.0))
         (max-x (- egfx-game-neon--arena-w egfx-game-neon--wall-pad 10.0))
         (min-y (+ egfx-game-neon--wall-pad 10.0))
         (max-y (- egfx-game-neon--arena-h egfx-game-neon--wall-pad 10.0))
         (sx (max min-x (min max-x (+ (egfx-game-neon--state-px st) (* (cos ang) dist)))))
         (sy (max min-y (min max-y (+ (egfx-game-neon--state-py st) (* (sin ang) dist))))))
    ;; If clamping pushed spawn too close to player, mirror across arena center.
    (let ((dx (- sx (egfx-game-neon--state-px st)))
          (dy (- sy (egfx-game-neon--state-py st))))
      (when (< (+ (* dx dx) (* dy dy)) 3600.0)
        (setq sx (if (< (egfx-game-neon--state-px st) (* 0.5 egfx-game-neon--arena-w))
                     (+ (egfx-game-neon--state-px st) 130.0)
                   (- (egfx-game-neon--state-px st) 130.0))
              sy (if (< (egfx-game-neon--state-py st) (* 0.5 egfx-game-neon--arena-h))
                     (+ (egfx-game-neon--state-py st) 85.0)
                   (- (egfx-game-neon--state-py st) 85.0)))))
    (egfx-game-neon--spawn-enemy st sx sy kind)))

;; ---------------------------------------------------------------------------
;; Combat, Upgrades & Wave Flow
;; ---------------------------------------------------------------------------

(defun egfx-game-neon--enemy-color-list (kind)
  "Return static pre-allocated RGB list for enemy KIND."
  (pcase kind
    ('dasher  egfx-game-neon--col-amber)
    ('tank    egfx-game-neon--col-crimson)
    ('orbiter egfx-game-neon--col-violet)
    ('boss    egfx-game-neon--col-gold)
    (_        egfx-game-neon--col-magenta)))

(defun egfx-game-neon--kill-enemy (app st slot)
  "Destroy enemy in SLOT of ST on APP, awarding score, particles, and XP gem."
  (let* ((ev (egfx-game-neon--state-enemies st))
         (off (* slot egfx-game-neon--enemy-stride))
         (ex (aref ev off))
         (ey (aref ev (+ off 1)))
         (kind (aref ev (+ off 7)))
         (pool (egfx-game-neon--state-particles st))
         (pts (pcase kind
                ('tank 120)
                ('dasher 70)
                ('orbiter 90)
                ('boss 1000)
                (_ 40)))
         (xp-val (pcase kind
                   ('tank 3)
                   ('orbiter 2)
                   ('dasher 2)
                   ('boss 6)
                   (_ 1))))
    (aset ev (+ off 9) nil)
    (setf (egfx-game-neon--state-enemy-live st)
          (max 0 (1- (egfx-game-neon--state-enemy-live st))))
    (cl-incf (egfx-game-neon--state-score st) pts)
    (cl-incf (egfx-game-neon--state-kills st))
    (egfx-game-particles-burst
     pool ex ey
     :count (if (eq kind 'boss) 36 12)
     :speed (if (eq kind 'boss) 125.0 78.0)
     :life (if (eq kind 'boss) 0.75 0.36)
     :size (if (eq kind 'boss) 4.0 2.8)
     :color (egfx-game-neon--enemy-color-list kind)
     :gravity 0.0)
    (egfx-game-camera-shake (egfx-game-app-camera app)
                            (if (eq kind 'boss) 0.85 0.16))
    (if (eq kind 'boss)
        (progn
          (setf (egfx-game-neon--state-boss-slot st) -1)
          (dotimes (k 5)
            (let ((a (* k 1.2566)))
              (egfx-game-neon--spawn-gem st (+ ex (* (cos a) 14.0)) (+ ey (* (sin a) 14.0)) 3)))
          (egfx-game-neon--play-sfx app (egfx-game-neon--state-sfx-win st) 0.58 1.0)
          (unless (egfx-game-neon--state-endless-p st)
            (setf (egfx-game-neon--state-phase st) 'victory
                  (egfx-game-neon--state-phase-timer st) 0.0)
            (ignore-errors
              (egfx-game-save-data
               "game/neon-survivors"
               (list :best-score (egfx-game-neon--state-score st)
                     :best-wave (egfx-game-neon--state-wave st)
                     :best-level (egfx-game-neon--state-level st))
               1))))
      (egfx-game-neon--spawn-gem st ex ey xp-val)
      (egfx-game-neon--play-sfx app (egfx-game-neon--state-sfx-pop st) 0.38
                                (+ 0.88 (/ (float (random 26)) 100.0))))))

(defun egfx-game-neon--damage-enemy (app st slot dmg kx ky)
  "Apply DMG and knockback (KX, KY) to enemy in SLOT of ST on APP."
  (let* ((ev (egfx-game-neon--state-enemies st))
         (off (* slot egfx-game-neon--enemy-stride)))
    (when (aref ev (+ off 9))
      (let* ((kind (aref ev (+ off 7)))
             (nhp (- (aref ev (+ off 4)) dmg))
             (kmult (pcase kind ('boss 0.10) ('tank 0.25) (_ 1.0))))
        (aset ev (+ off 4) nhp)
        (aset ev (+ off 8) 0.10)
        (aset ev (+ off 2) (+ (aref ev (+ off 2)) (* kx kmult)))
        (aset ev (+ off 3) (+ (aref ev (+ off 3)) (* ky kmult)))
        (if (<= nhp 0.0)
            (egfx-game-neon--kill-enemy app st slot)
          (egfx-game-particles-burst
           (egfx-game-neon--state-particles st)
           (aref ev off) (aref ev (+ off 1))
           :count 4 :speed 48.0 :life 0.18 :size 2.0
           :color egfx-game-neon--col-white :gravity 0.0))))))

(defun egfx-game-neon--hurt-player (app st)
  "Apply contact damage to player in ST on APP with i-frames and shockwave."
  (when (and (<= (egfx-game-neon--state-invuln st) 0.0)
             (<= (egfx-game-neon--state-dash-timer st) 0.0))
    (let ((left (max 0 (1- (egfx-game-neon--state-hp st))))
          (px (egfx-game-neon--state-px st))
          (py (egfx-game-neon--state-py st)))
      (setf (egfx-game-neon--state-hp st) left
            (egfx-game-neon--state-invuln st) 1.15
            (egfx-game-neon--state-hurt-flash st) 0.26)
      (egfx-game-camera-shake (egfx-game-app-camera app) 0.72)
      (egfx-game-neon--play-sfx app (egfx-game-neon--state-sfx-hurt st) 0.55 1.0)
      (egfx-game-particles-burst
       (egfx-game-neon--state-particles st) px py
       :count 16 :speed 95.0 :life 0.42 :size 3.0
       :color egfx-game-neon--col-crimson :gravity 0.0)
      ;; Push immediate crowding enemies outward so recovery feels fair.
      (let ((ev (egfx-game-neon--state-enemies st))
            (stride egfx-game-neon--enemy-stride)
            (i 0))
        (while (< i egfx-game-neon--enemy-cap)
          (let ((off (* i stride)))
            (when (aref ev (+ off 9))
              (let* ((dx (- (aref ev off) px))
                     (dy (- (aref ev (+ off 1)) py))
                     (d2 (+ (* dx dx) (* dy dy))))
                (when (and (> d2 0.01) (< d2 1600.0))
                  (let ((inv (/ 95.0 (sqrt d2))))
                    (aset ev (+ off 2) (* dx inv))
                    (aset ev (+ off 3) (* dy inv)))))))
          (setq i (1+ i))))
      (when (<= left 0)
        (setf (egfx-game-neon--state-phase st) 'gameover
              (egfx-game-neon--state-phase-timer st) 0.0)
        (ignore-errors
          (egfx-game-save-data
           "game/neon-survivors"
           (list :best-score (egfx-game-neon--state-score st)
                 :best-wave (egfx-game-neon--state-wave st)
                 :best-level (egfx-game-neon--state-level st))
           1))))))

(defun egfx-game-neon--trigger-levelup (app st)
  "Advance player level in ST and enter interactive upgrade selection phase."
  (cl-decf (egfx-game-neon--state-xp st) (egfx-game-neon--state-xp-next st))
  (cl-incf (egfx-game-neon--state-level st))
  (setf (egfx-game-neon--state-xp-next st)
        (+ 5 (* (1- (egfx-game-neon--state-level st)) 4))
        (egfx-game-neon--state-phase st) 'levelup
        (egfx-game-neon--state-upgrade-timer st) 8.0)
  (egfx-game-particles-burst
   (egfx-game-neon--state-particles st)
   (egfx-game-neon--state-px st) (egfx-game-neon--state-py st)
   :count 22 :speed 105.0 :life 0.55 :size 3.2
   :color egfx-game-neon--col-gold :gravity 0.0)
  (when-let* ((clip (egfx-game-neon--state-sfx-levelup st)))
    (egfx-game-neon--play-sfx app clip 0.36 1.0)
    (egfx-game-neon--play-sfx app clip 0.32 1.2599)
    (egfx-game-neon--play-sfx app clip 0.30 1.4983)))

(defun egfx-game-neon--apply-upgrade (app st choice)
  "Apply level-up upgrade CHOICE (1=Rapid Fire, 2=Multi-Shot, 3=Orbit Blade)."
  (pcase choice
    (1
     (cl-incf (egfx-game-neon--state-bonus-fire-rate st))
     (setf (egfx-game-neon--state-toast-text st) "RAPID FIRE UP!"))
    (2
     (cl-incf (egfx-game-neon--state-bonus-spread st))
     (setf (egfx-game-neon--state-toast-text st) "MULTI-SHOT +1!"))
    (_
     (if (< (egfx-game-neon--state-blade-count st) egfx-game-neon--max-blades)
         (progn
           (cl-incf (egfx-game-neon--state-blade-count st))
           (setf (egfx-game-neon--state-toast-text st) "ORBIT BLADE +1!"))
       (setf (egfx-game-neon--state-blade-speed-bonus st)
             (+ (egfx-game-neon--state-blade-speed-bonus st) 1.0)
             (egfx-game-neon--state-hp st)
             (min (egfx-game-neon--state-max-hp st)
                  (1+ (egfx-game-neon--state-hp st)))
             (egfx-game-neon--state-toast-text st) "BLADE OVERDRIVE +1 HP!"))))
  (setf (egfx-game-neon--state-toast-timer st) 1.6
        (egfx-game-neon--state-phase st) 'play
        (egfx-game-neon--state-invuln st) (max (egfx-game-neon--state-invuln st) 0.55))
  (egfx-game-neon--play-sfx app (egfx-game-neon--state-sfx-gem st) 0.45 1.33)
  (egfx-game-particles-burst
   (egfx-game-neon--state-particles st)
   (egfx-game-neon--state-px st) (egfx-game-neon--state-py st)
   :count 14 :speed 82.0 :life 0.35 :size 2.5
   :color egfx-game-neon--col-cyan :gravity 0.0))

(defun egfx-game-neon--auto-fire (app st dt)
  "Auto-fire neon plasma bolts toward the nearest live enemy in ST."
  (let ((cd (- (egfx-game-neon--state-fire-cd st) dt)))
    (if (> cd 0.0)
        (setf (egfx-game-neon--state-fire-cd st) cd)
      (when (> (egfx-game-neon--state-enemy-live st) 0)
        (let* ((px (egfx-game-neon--state-px st))
               (py (egfx-game-neon--state-py st))
               (ev (egfx-game-neon--state-enemies st))
               (stride egfx-game-neon--enemy-stride)
               (best-d2 1.0e12)
               (best-dx 1.0)
               (best-dy 0.0)
               (found nil)
               (i 0))
          (while (< i egfx-game-neon--enemy-cap)
            (let ((off (* i stride)))
              (when (aref ev (+ off 9))
                (let* ((dx (- (aref ev off) px))
                       (dy (- (aref ev (+ off 1)) py))
                       (d2 (+ (* dx dx) (* dy dy))))
                  (when (< d2 best-d2)
                    (setq best-d2 d2 best-dx dx best-dy dy found t)))))
            (setq i (1+ i)))
          (when found
            (let* ((base-ang (atan best-dy best-dx))
                   (rate (+ (egfx-game-neon--state-tune-fire-rate st)
                            (* (egfx-game-neon--state-bonus-fire-rate st) 1.15)))
                   (spread (min 7 (+ (egfx-game-neon--state-tune-spread-count st)
                                     (egfx-game-neon--state-bonus-spread st))))
                   (bspd (egfx-game-neon--state-tune-bullet-speed st))
                   (step-ang 0.14)
                   (start-ang (- base-ang (* 0.5 step-ang (float (1- spread)))))
                   (ckind (cond ((>= spread 3) 2)
                                ((> (egfx-game-neon--state-bonus-fire-rate st) 0) 1)
                                (t 0)))
                   (k 0))
              (setf (egfx-game-neon--state-aim-angle st) base-ang
                    (egfx-game-neon--state-fire-cd st) (/ 1.0 (max 0.4 rate)))
              (while (< k spread)
                (let ((ang (+ start-ang (* (float k) step-ang))))
                  (egfx-game-neon--spawn-proj
                   st
                   (+ px (* (cos ang) 6.0))
                   (+ py (* (sin ang) 6.0))
                   (* (cos ang) bspd)
                   (* (sin ang) bspd)
                   1.35 1.0 ckind))
                (setq k (1+ k)))
              (egfx-game-neon--play-sfx
               app (egfx-game-neon--state-sfx-shoot st) 0.24
               (+ 0.94 (/ (float (random 14)) 100.0))))))))))

(defun egfx-game-neon--step-waves (app st dt)
  "Advance wave timer and spawn escalating enemy compositions in ST."
  (cl-incf (egfx-game-neon--state-wave-timer st) dt)
  (let ((wave (egfx-game-neon--state-wave st)))
    ;; Advance waves 1..4 on timer, or endless waves 6+ every wave-duration.
    (when (and (or (< wave 5) (egfx-game-neon--state-endless-p st))
               (>= (egfx-game-neon--state-wave-timer st) egfx-game-neon--wave-duration))
      (let ((next-w (1+ wave)))
        (setf (egfx-game-neon--state-wave st) next-w
              (egfx-game-neon--state-wave-timer st) 0.0
              (egfx-game-neon--state-banner-timer st) 2.2
              (egfx-game-neon--state-banner-sub st)
              (if (<= next-w (length egfx-game-neon--wave-banners))
                  (aref egfx-game-neon--wave-banners (1- next-w))
                (format "ENDLESS WAVE %d" next-w)))
        (egfx-game-neon--play-sfx app (egfx-game-neon--state-sfx-win st) 0.34 1.12)
        (setq wave next-w)))
    ;; Spawn Wave 5 Boss once upon entering Wave 5.
    (when (and (= wave 5) (not (egfx-game-neon--state-boss-spawned st)))
      (setf (egfx-game-neon--state-boss-spawned st) t)
      (egfx-game-neon--spawn-around-player st 'boss)
      (egfx-game-camera-shake (egfx-game-app-camera app) 0.55))
    ;; Regular wave spawning cadence.
    (let ((scd (- (egfx-game-neon--state-spawn-cd st) dt)))
      (if (> scd 0.0)
          (setf (egfx-game-neon--state-spawn-cd st) scd)
        (let* ((interval (max 0.34 (- 0.96 (* (float (1- wave)) 0.11))))
               (burst (if (and (= (egfx-game-neon--state-kills st) 0)
                               (= (egfx-game-neon--state-enemy-live st) 0))
                          3
                        (if (>= wave 4) 2 1))))
          (setf (egfx-game-neon--state-spawn-cd st) interval)
          (dotimes (_ burst)
            (when (< (egfx-game-neon--state-enemy-live st) (- egfx-game-neon--enemy-cap 2))
              (let* ((roll (random 100))
                     (kind (cond
                            ((= wave 1) 'chaser)
                            ((= wave 2) (if (< roll 65) 'chaser 'dasher))
                            ((= wave 3) (cond ((< roll 45) 'chaser)
                                              ((< roll 78) 'dasher)
                                              (t 'tank)))
                            (t (cond ((< roll 34) 'chaser)
                                     ((< roll 58) 'dasher)
                                     ((< roll 78) 'orbiter)
                                     (t 'tank))))))
                (egfx-game-neon--spawn-around-player st kind)))))))))

;; ---------------------------------------------------------------------------
;; Raw HID Bitmask Polling (Zero Allocation)
;; ---------------------------------------------------------------------------

(defun egfx-game-neon--hid-down-p (inp code)
  "Return non-nil when physical HID CODE is held or pulsed in INP."
  (or (gethash code (egfx-game-input-hid-down inp))
      (gethash code (egfx-game-input-hid-pulse inp))))

(defun egfx-game-neon--poll-key-mask (inp)
  "Build compact integer bitmask of current raw HID and gamepad keys in INP."
  (let ((m 0)
        (gps (egfx-game-input-gp-down inp)))
    (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-1) (setq m (logior m 1)))
    (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-2) (setq m (logior m 2)))
    (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-3) (setq m (logior m 4)))
    (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-z) (setq m (logior m 8)))
    (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-x) (setq m (logior m 16)))
    (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-space) (setq m (logior m 32)))
    (when (or (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-lshift)
              (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-rshift))
      (setq m (logior m 64)))
    (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-r) (setq m (logior m 128)))
    (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-c) (setq m (logior m 256)))
    ;; Gamepad modal / upgrade controls (West/L1=1, North=2, East/R1=3, Confirm/Start=retry/continue)
    (when (or (gethash 2 gps) (gethash 4 gps)) (setq m (logior m 512)))
    (when (gethash 3 gps)                      (setq m (logior m 1024)))
    (when (or (gethash 1 gps) (gethash 5 gps)) (setq m (logior m 2048)))
    (when (or (gethash (if (egfx-game-gamepad-nintendo-p) 1 0) gps)
              (gethash 9 gps))
      (setq m (logior m 4096)))
    m))

;; ---------------------------------------------------------------------------
;; Scene Lifecycle: Enter / Exit / Update
;; ---------------------------------------------------------------------------

(defun egfx-game-neon--on-enter (app)
  "Initialize fixed pools, synthwave audio clips, and `tuning.el' watch on APP."
  (let* ((tuning (egfx-game-neon--read-tuning))
         (st (egfx-game-neon--state-make
              :tuning tuning
              :particles (egfx-game-particles-make :capacity 192)
              :projs (make-vector (* egfx-game-neon--proj-cap egfx-game-neon--proj-stride) nil)
              :enemies (make-vector (* egfx-game-neon--enemy-cap egfx-game-neon--enemy-stride) nil)
              :gems (make-vector (* egfx-game-neon--gem-cap egfx-game-neon--gem-stride) nil)
              :trails (make-vector (* egfx-game-neon--trail-cap egfx-game-neon--trail-stride) 0.0))))
    (when (and (fboundp 'egfx-audio-live-p) (egfx-audio-live-p))
      (setf (egfx-game-neon--state-sfx-shoot st)
            (ignore-errors (egfx-audio-make-tone :wave 'square :freq 760.0 :duration 0.045 :volume 0.24))
            (egfx-game-neon--state-sfx-pop st)
            (ignore-errors (egfx-audio-make-tone :wave 'saw :freq 185.0 :duration 0.075 :volume 0.36))
            (egfx-game-neon--state-sfx-gem st)
            (ignore-errors (egfx-audio-make-tone :wave 'triangle :freq 1046.5 :duration 0.070 :volume 0.32))
            (egfx-game-neon--state-sfx-levelup st)
            (ignore-errors (egfx-audio-make-tone :wave 'triangle :freq 523.25 :duration 0.24 :volume 0.42))
            (egfx-game-neon--state-sfx-dash st)
            (ignore-errors (egfx-audio-make-tone :wave 'saw :freq 320.0 :duration 0.090 :volume 0.30))
            (egfx-game-neon--state-sfx-hurt st)
            (ignore-errors (egfx-audio-make-tone :wave 'saw :freq 110.0 :duration 0.18 :volume 0.48))
            (egfx-game-neon--state-sfx-win st)
            (ignore-errors (egfx-audio-make-tone :wave 'triangle :freq 659.25 :duration 0.28 :volume 0.48))
            (egfx-game-neon--state-bgm-bass st)
            (ignore-errors (egfx-audio-make-tone :wave 'saw :freq 65.41 :duration 0.15 :volume 0.14))
            (egfx-game-neon--state-bgm-arp st)
            (ignore-errors (egfx-audio-make-tone :wave 'triangle :freq 261.63 :duration 0.11 :volume 0.09))))
    (setf (egfx-game-app-user-data app) st)
    (egfx-game-neon--reset-run app)
    (egfx-game-neon--apply-tuning app tuning)
    (egfx-game-watch-file
     app (egfx-game-neon--asset "tuning.el")
     (lambda (a path)
       (egfx-game-neon--apply-tuning a (egfx-game-neon--read-tuning path))))))

(defun egfx-game-neon--on-exit (app)
  "Stop audio voices and unload procedural clips created by Neon Survivors."
  (when-let* ((st (egfx-game-app-user-data app)))
    (when (fboundp 'egfx-audio-stop-bgm)
      (ignore-errors (egfx-audio-stop-bgm)))
    (when (fboundp 'egfx-audio-stop-all)
      (ignore-errors (egfx-audio-stop-all)))
    (when (and (fboundp 'egfx-audio-unload) (fboundp 'egfx-audio-live-p) (egfx-audio-live-p))
      (dolist (clip (list (egfx-game-neon--state-sfx-shoot st)
                          (egfx-game-neon--state-sfx-pop st)
                          (egfx-game-neon--state-sfx-gem st)
                          (egfx-game-neon--state-sfx-levelup st)
                          (egfx-game-neon--state-sfx-dash st)
                          (egfx-game-neon--state-sfx-hurt st)
                          (egfx-game-neon--state-sfx-win st)
                          (egfx-game-neon--state-bgm-bass st)
                          (egfx-game-neon--state-bgm-arp st)))
        (when (integerp clip)
          (ignore-errors (egfx-audio-unload clip)))))))

(defun egfx-game-neon--update-play (app st inp cam dt pressed-mask)
  "Advance active arena combat simulation for Neon Survivors with zero allocs."
  (cl-incf (egfx-game-neon--state-run-time st) dt)
  (egfx-game-neon--step-bgm app st dt)
  ;; Decay timers & dash trails.
  (when (> (egfx-game-neon--state-invuln st) 0.0)
    (setf (egfx-game-neon--state-invuln st)
          (max 0.0 (- (egfx-game-neon--state-invuln st) dt))))
  (when (> (egfx-game-neon--state-hurt-flash st) 0.0)
    (setf (egfx-game-neon--state-hurt-flash st)
          (max 0.0 (- (egfx-game-neon--state-hurt-flash st) dt))))
  (when (> (egfx-game-neon--state-dash-cd st) 0.0)
    (setf (egfx-game-neon--state-dash-cd st)
          (max 0.0 (- (egfx-game-neon--state-dash-cd st) dt))))
  (let ((tv (egfx-game-neon--state-trails st))
        (tstride egfx-game-neon--trail-stride)
        (ti 0))
    (while (< ti egfx-game-neon--trail-cap)
      (let* ((off (* ti tstride))
             (a (aref tv (+ off 3))))
        (when (> a 0.0)
          (aset tv (+ off 3) (max 0.0 (- a (* dt 3.4))))))
      (setq ti (1+ ti))))
  ;; 8-direction movement input (Arrows + WASD + Gamepad Left Stick).
  (let ((mx (egfx-game-axis inp 'left 'right))
        (my (egfx-game-axis inp 'up 'down)))
    (when (= mx 0.0)
      (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-d) (setq mx (+ mx 1.0)))
      (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-a) (setq mx (- mx 1.0))))
    (when (= my 0.0)
      (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-s) (setq my (+ my 1.0)))
      (when (egfx-game-neon--hid-down-p inp egfx-game-neon--hid-w) (setq my (- my 1.0))))
    (let ((len2 (+ (* mx mx) (* my my))))
      (when (> len2 1.0)
        (let ((inv (/ 1.0 (sqrt len2))))
          (setq mx (* mx inv) my (* my inv))))
      (when (> len2 0.04)
        (let ((inv (/ 1.0 (sqrt len2))))
          (setf (egfx-game-neon--state-face-dx st) (* mx inv)
                (egfx-game-neon--state-face-dy st) (* my inv)
                (egfx-game-neon--state-aim-angle st) (atan my mx)))))
    ;; Dash trigger (Shift / Space / Gamepad).
    (when (and (<= (egfx-game-neon--state-dash-cd st) 0.0)
               (<= (egfx-game-neon--state-dash-timer st) 0.0)
               (or (egfx-game-action-pressed-p inp 'dash)
                   (/= (logand pressed-mask 96) 0)))
      (setf (egfx-game-neon--state-dash-timer st) 0.15
            (egfx-game-neon--state-dash-cd st) 0.85
            (egfx-game-neon--state-invuln st) (max (egfx-game-neon--state-invuln st) 0.24)
            (egfx-game-neon--state-dash-dx st) (egfx-game-neon--state-face-dx st)
            (egfx-game-neon--state-dash-dy st) (egfx-game-neon--state-face-dy st)
            (egfx-game-neon--state-trail-timer st) 0.0)
      (egfx-game-neon--play-sfx app (egfx-game-neon--state-sfx-dash st) 0.40 1.0)
      (egfx-game-particles-burst
       (egfx-game-neon--state-particles st)
       (egfx-game-neon--state-px st) (egfx-game-neon--state-py st)
       :count 10 :speed 74.0 :life 0.26 :size 2.6
       :color egfx-game-neon--col-cyan :gravity 0.0))
    ;; Integrate player velocity & clamp inside neon perimeter walls.
    (let* ((dashing (> (egfx-game-neon--state-dash-timer st) 0.0))
           (vx (if dashing
                   (* (egfx-game-neon--state-dash-dx st)
                      (egfx-game-neon--state-tune-dash-speed st))
                 (* mx (egfx-game-neon--state-tune-player-speed st))))
           (vy (if dashing
                   (* (egfx-game-neon--state-dash-dy st)
                      (egfx-game-neon--state-tune-dash-speed st))
                 (* my (egfx-game-neon--state-tune-player-speed st))))
           (pad (+ egfx-game-neon--wall-pad egfx-game-neon--player-r))
           (nx (max pad (min (- egfx-game-neon--arena-w pad)
                             (+ (egfx-game-neon--state-px st) (* vx dt)))))
           (ny (max pad (min (- egfx-game-neon--arena-h pad)
                             (+ (egfx-game-neon--state-py st) (* vy dt))))))
      (setf (egfx-game-neon--state-px st) nx
            (egfx-game-neon--state-py st) ny
            (egfx-game-neon--state-vx st) vx
            (egfx-game-neon--state-vy st) vy)
      (when dashing
        (setf (egfx-game-neon--state-dash-timer st)
              (max 0.0 (- (egfx-game-neon--state-dash-timer st) dt)))
        (let ((tt (- (egfx-game-neon--state-trail-timer st) dt)))
          (if (> tt 0.0)
              (setf (egfx-game-neon--state-trail-timer st) tt)
            (setf (egfx-game-neon--state-trail-timer st) 0.025)
            (egfx-game-neon--push-trail
             st nx ny (egfx-game-neon--state-aim-angle st) 0.72))))))
  ;; Waves & auto-fire weapon.
  (egfx-game-neon--step-waves app st dt)
  (egfx-game-neon--auto-fire app st dt)
  ;; Update projectiles & check enemy hits.
  (let* ((pv (egfx-game-neon--state-projs st))
         (pstride egfx-game-neon--proj-stride)
         (ev (egfx-game-neon--state-enemies st))
         (estride egfx-game-neon--enemy-stride)
         (pad egfx-game-neon--wall-pad)
         (max-x (- egfx-game-neon--arena-w pad))
         (max-y (- egfx-game-neon--arena-h pad))
         (i 0))
    (while (< i egfx-game-neon--proj-cap)
      (let ((off (* i pstride)))
        (when (aref pv (+ off 7))
          (let* ((nx (+ (aref pv off) (* (aref pv (+ off 2)) dt)))
                 (ny (+ (aref pv (+ off 1)) (* (aref pv (+ off 3)) dt)))
                 (nl (- (aref pv (+ off 4)) dt)))
            (if (or (<= nl 0.0) (< nx pad) (> nx max-x) (< ny pad) (> ny max-y))
                (progn
                  (aset pv (+ off 7) nil)
                  (setf (egfx-game-neon--state-proj-live st)
                        (max 0 (1- (egfx-game-neon--state-proj-live st)))))
              (aset pv off nx)
              (aset pv (+ off 1) ny)
              (aset pv (+ off 4) nl)
              ;; Projectile vs active enemies.
              (when (> (egfx-game-neon--state-enemy-live st) 0)
                (let ((j 0)
                      (hit nil))
                  (while (and (< j egfx-game-neon--enemy-cap) (not hit))
                    (let ((eoff (* j estride)))
                      (when (aref ev (+ eoff 9))
                        (let* ((dx (- nx (aref ev eoff)))
                               (dy (- ny (aref ev (+ eoff 1))))
                               (rr (+ 3.2 (aref ev (+ eoff 6)))))
                          (when (<= (+ (* dx dx) (* dy dy)) (* rr rr))
                            (setq hit t)
                            (aset pv (+ off 7) nil)
                            (setf (egfx-game-neon--state-proj-live st)
                                  (max 0 (1- (egfx-game-neon--state-proj-live st))))
                            (let* ((pvx (aref pv (+ off 2)))
                                   (pvy (aref pv (+ off 3)))
                                   (pmag (max 1.0 (sqrt (+ (* pvx pvx) (* pvy pvy))))))
                              (egfx-game-neon--damage-enemy
                               app st j (aref pv (+ off 5))
                               (* (/ pvx pmag) 68.0)
                               (* (/ pvy pmag) 68.0)))))))
                    (setq j (1+ j)))))))))
      (setq i (1+ i))))
  ;; Update orbiting plasma blades & blade-enemy hits.
  (let ((bcount (egfx-game-neon--state-blade-count st)))
    (when (> bcount 0)
      (let* ((bang (+ (egfx-game-neon--state-blade-angle st)
                      (* dt (+ 3.6 (egfx-game-neon--state-blade-speed-bonus st)))))
             (px (egfx-game-neon--state-px st))
             (py (egfx-game-neon--state-py st))
             (ev (egfx-game-neon--state-enemies st))
             (estride egfx-game-neon--enemy-stride)
             (step (/ (* 2.0 float-pi) (float bcount)))
             (k 0))
        (setf (egfx-game-neon--state-blade-angle st) (mod bang (* 2.0 float-pi)))
        (when (> (egfx-game-neon--state-enemy-live st) 0)
          (while (< k bcount)
            (let* ((a (+ bang (* (float k) step)))
                   (bx (+ px (* (cos a) egfx-game-neon--blade-r)))
                   (by (+ py (* (sin a) egfx-game-neon--blade-r)))
                   (j 0))
              (while (< j egfx-game-neon--enemy-cap)
                (let ((eoff (* j estride)))
                  (when (and (aref ev (+ eoff 9))
                             (<= (aref ev (+ eoff 11)) 0.0))
                    (let* ((ex (aref ev eoff))
                           (ey (aref ev (+ eoff 1)))
                           (dx (- ex bx))
                           (dy (- ey by))
                           (rr (+ 6.5 (aref ev (+ eoff 6)))))
                      (when (<= (+ (* dx dx) (* dy dy)) (* rr rr))
                        (aset ev (+ eoff 11) 0.22)
                        (let* ((pdx (- ex px))
                               (pdy (- ey py))
                               (pmag (max 1.0 (sqrt (+ (* pdx pdx) (* pdy pdy))))))
                          (egfx-game-neon--damage-enemy
                           app st j 1.5
                           (* (/ pdx pmag) 82.0)
                           (* (/ pdy pmag) 82.0)))))))
                (setq j (1+ j))))
            (setq k (1+ k)))))))
  ;; Update enemies: AI movement, soft separation, and player contact damage.
  (let* ((ev (egfx-game-neon--state-enemies st))
         (estride egfx-game-neon--enemy-stride)
         (px (egfx-game-neon--state-px st))
         (py (egfx-game-neon--state-py st))
         (wave (egfx-game-neon--state-wave st))
         (pad egfx-game-neon--wall-pad)
         (blend (min 1.0 (* dt 6.5)))
         (i 0))
    (while (< i egfx-game-neon--enemy-cap)
      (let ((off (* i estride)))
        (when (aref ev (+ off 9))
          (let* ((ex (aref ev off))
                 (ey (aref ev (+ off 1)))
                 (evx (aref ev (+ off 2)))
                 (evy (aref ev (+ off 3)))
                 (rad (aref ev (+ off 6)))
                 (kind (aref ev (+ off 7)))
                 (fl (max 0.0 (- (aref ev (+ off 8)) dt)))
                 (ai (aref ev (+ off 10)))
                 (bcd (max 0.0 (- (aref ev (+ off 11)) dt)))
                 (dx (- px ex))
                 (dy (- py ey))
                 (dist (max 0.01 (sqrt (+ (* dx dx) (* dy dy)))))
                 (nx (/ dx dist))
                 (ny (/ dy dist))
                 (tvx 0.0)
                 (tvy 0.0))
            (aset ev (+ off 8) fl)
            (aset ev (+ off 11) bcd)
            (pcase kind
              ('chaser
               (let ((spd (min 76.0 (+ 45.0 (* (float wave) 3.5)))))
                 (setq tvx (* nx spd) tvy (* ny spd))))
              ('dasher
               (let ((nai (- ai dt)))
                 (cond
                  ((<= nai 0.0)
                   (aset ev (+ off 10) 2.2)
                   (setq tvx (* nx 36.0) tvy (* ny 36.0)))
                  ((<= nai 0.45)
                   ;; Lock surge direction on entry into dash window.
                   (when (> ai 0.45)
                     (setq evx (* nx 152.0) evy (* ny 152.0)))
                   (aset ev (+ off 10) nai)
                   (setq tvx evx tvy evy))
                  ((<= nai 0.85)
                   ;; Telegraph charge pause.
                   (aset ev (+ off 10) nai)
                   (setq tvx (* nx 8.0) tvy (* ny 8.0)))
                  (t
                   (aset ev (+ off 10) nai)
                   (setq tvx (* nx 36.0) tvy (* ny 36.0))))))
              ('tank
               (let ((spd (min 42.0 (+ 25.0 (* (float wave) 1.5)))))
                 (setq tvx (* nx spd) tvy (* ny spd))))
              ('orbiter
               (let* ((dir (if (>= ai 0.0) 1.0 -1.0))
                      (tx (* (- ny) dir))
                      (ty (* nx dir))
                      (radial (if (> dist 62.0) 0.55 (if (< dist 34.0) -0.35 0.15)))
                      (spd 58.0))
                 (setq tvx (* (+ (* nx radial) (* tx 0.85)) spd)
                       tvy (* (+ (* ny radial) (* ty 0.85)) spd))))
              ('boss
               (let ((nai (- ai dt)))
                 (cond
                  ((<= nai 0.0)
                   (aset ev (+ off 10) 3.4)
                   (setq tvx (* nx 42.0) tvy (* ny 42.0)))
                  ((<= nai 0.55)
                   (when (> ai 0.55)
                     (setq evx (* nx 128.0) evy (* ny 128.0)))
                   (aset ev (+ off 10) nai)
                   (setq tvx evx tvy evy))
                  (t
                   (aset ev (+ off 10) nai)
                   (setq tvx (* nx 42.0) tvy (* ny 42.0)))))))
            (setq evx (+ evx (* (- tvx evx) blend))
                  evy (+ evy (* (- tvy evy) blend)))
            (let ((nex (max (+ pad rad) (min (- egfx-game-neon--arena-w pad rad) (+ ex (* evx dt)))))
                  (ney (max (+ pad rad) (min (- egfx-game-neon--arena-h pad rad) (+ ey (* evy dt))))))
              (aset ev off nex)
              (aset ev (+ off 1) ney)
              (aset ev (+ off 2) evx)
              (aset ev (+ off 3) evy)
              ;; Player contact check.
              (when (eq (egfx-game-neon--state-phase st) 'play)
                (let ((cdx (- px nex))
                      (cdy (- py ney))
                      (hit-r (+ egfx-game-neon--player-r rad -1.0)))
                  (when (<= (+ (* cdx cdx) (* cdy cdy)) (* hit-r hit-r))
                    (egfx-game-neon--hurt-player app st))))))))
      (setq i (1+ i)))
    ;; Soft enemy-enemy separation so swarms read crisply as a horde.
    (let ((a 0))
      (while (< a egfx-game-neon--enemy-cap)
        (let ((aoff (* a estride)))
          (when (aref ev (+ aoff 9))
            (let ((ax (aref ev aoff))
                  (ay (aref ev (+ aoff 1)))
                  (ar (aref ev (+ aoff 6)))
                  (b (1+ a)))
              (while (< b egfx-game-neon--enemy-cap)
                (let ((boff (* b estride)))
                  (when (aref ev (+ boff 9))
                    (let* ((dx (- ax (aref ev boff)))
                           (dy (- ay (aref ev (+ boff 1))))
                           (min-d (+ ar (aref ev (+ boff 6))))
                           (d2 (+ (* dx dx) (* dy dy))))
                      (when (and (> d2 0.01) (< d2 (* min-d min-d)))
                        (let* ((d (sqrt d2))
                               (push (* 0.35 (- min-d d)))
                               (ux (* (/ dx d) push))
                               (uy (* (/ dy d) push)))
                          (setq ax (+ ax ux) ay (+ ay uy))
                          (aset ev aoff ax)
                          (aset ev (+ aoff 1) ay)
                          (aset ev boff (- (aref ev boff) ux))
                          (aset ev (+ boff 1) (- (aref ev (+ boff 1)) uy)))))))
                (setq b (1+ b))))))
        (setq a (1+ a)))))
  ;; Update XP gems (magnet pull + pickup + level-up check).
  (when (and (eq (egfx-game-neon--state-phase st) 'play)
             (> (egfx-game-neon--state-gem-live st) 0))
    (let* ((gv (egfx-game-neon--state-gems st))
           (gstride egfx-game-neon--gem-stride)
           (px (egfx-game-neon--state-px st))
           (py (egfx-game-neon--state-py st))
           (mrad (egfx-game-neon--state-tune-magnet-radius st))
           (mrad2 (* mrad mrad))
           (i 0))
      (while (< i egfx-game-neon--gem-cap)
        (let ((off (* i gstride)))
          (when (aref gv (+ off 4))
            (let* ((gx (aref gv off))
                   (gy (aref gv (+ off 1)))
                   (dx (- px gx))
                   (dy (- py gy))
                   (d2 (+ (* dx dx) (* dy dy))))
              (when (and (not (aref gv (+ off 3))) (<= d2 mrad2))
                (aset gv (+ off 3) t))
              (when (aref gv (+ off 3))
                (let* ((d (max 0.01 (sqrt d2)))
                       (pull (* 215.0 dt)))
                  (setq gx (+ gx (* (/ dx d) pull))
                        gy (+ gy (* (/ dy d) pull))
                        dx (- px gx)
                        dy (- py gy)
                        d2 (+ (* dx dx) (* dy dy)))
                  (aset gv off gx)
                  (aset gv (+ off 1) gy)))
              (when (<= d2 110.0)
                (let ((val (aref gv (+ off 2))))
                  (aset gv (+ off 4) nil)
                  (setf (egfx-game-neon--state-gem-live st)
                        (max 0 (1- (egfx-game-neon--state-gem-live st))))
                  (cl-incf (egfx-game-neon--state-xp st) val)
                  (cl-incf (egfx-game-neon--state-score st) (* val 15))
                  (egfx-game-neon--play-sfx
                   app (egfx-game-neon--state-sfx-gem st) 0.28
                   (+ 0.95 (* 0.06 (min 8 (egfx-game-neon--state-xp st)))))
                  (egfx-game-particles-burst
                   (egfx-game-neon--state-particles st) gx gy
                   :count 5 :speed 42.0 :life 0.22 :size 2.0
                   :color egfx-game-neon--col-emerald :gravity 0.0))))))
        (setq i (1+ i)))
      (when (and (eq (egfx-game-neon--state-phase st) 'play)
                 (>= (egfx-game-neon--state-xp st)
                     (egfx-game-neon--state-xp-next st)))
        (egfx-game-neon--trigger-levelup app st))))
  ;; Smooth camera follow on arena.
  (egfx-game-camera-follow cam
                           (egfx-game-neon--state-px st)
                           (egfx-game-neon--state-py st)
                           dt 8.5))

(defun egfx-game-neon--on-update (app dt)
  "Advance Neon Survivors phase, arena combat, upgrades, and camera."
  (let* ((st (egfx-game-app-user-data app))
         (inp (egfx-game-app-input app))
         (cam (egfx-game-app-camera app))
         (mask (egfx-game-neon--poll-key-mask inp))
         (pressed-mask (logand mask (lognot (egfx-game-neon--state-key-mask st))))
         (phase (egfx-game-neon--state-phase st)))
    (setf (egfx-game-neon--state-key-mask st) mask)
    (when (> dt 0.0)
      (egfx-game-particles-update (egfx-game-neon--state-particles st) dt)
      (when (> (egfx-game-neon--state-banner-timer st) 0.0)
        (setf (egfx-game-neon--state-banner-timer st)
              (max 0.0 (- (egfx-game-neon--state-banner-timer st) dt))))
      (when (> (egfx-game-neon--state-toast-timer st) 0.0)
        (setf (egfx-game-neon--state-toast-timer st)
              (max 0.0 (- (egfx-game-neon--state-toast-timer st) dt)))))
    ;; R quick restart works in every phase.
    (if (/= (logand pressed-mask 128) 0)
        (egfx-game-neon--reset-run app)
      (pcase phase
        ('levelup
         (let ((choice (cond
                        ((/= (logand pressed-mask 521) 0) 1)   ; 1, Z, or GP West/L1
                        ((/= (logand pressed-mask 1042) 0) 2)  ; 2, X, or GP North
                        ((/= (logand pressed-mask 2084) 0) 3)  ; 3, Space, or GP East/R1
                        (t nil))))
           (if choice
               (egfx-game-neon--apply-upgrade app st choice)
             (when (> dt 0.0)
               (let ((ut (- (egfx-game-neon--state-upgrade-timer st) dt)))
                 (setf (egfx-game-neon--state-upgrade-timer st) ut)
                 (when (<= ut 0.0)
                   (egfx-game-neon--apply-upgrade app st 1)))))))
        ('gameover
         (when (> dt 0.0)
           (cl-incf (egfx-game-neon--state-phase-timer st) dt))
         (when (/= (logand pressed-mask 4128) 0) ; Space or GP South/Start retries
           (egfx-game-neon--reset-run app)))
        ('victory
         (when (> dt 0.0)
           (cl-incf (egfx-game-neon--state-phase-timer st) dt)
           (when (= (mod (egfx-game-app-ticks app) 16) 0)
             (let ((cx (egfx-game-camera-x cam))
                   (cy (egfx-game-camera-y cam))
                   (cidx (random 3)))
               (egfx-game-particles-burst
                (egfx-game-neon--state-particles st)
                (+ cx 48.0 (float (random 224)))
                (+ cy 34.0 (float (random 96)))
                :count 14 :speed 82.0 :life 0.65 :size 3.0
                :color (cond ((= cidx 0) egfx-game-neon--col-cyan)
                             ((= cidx 1) egfx-game-neon--col-magenta)
                             (t egfx-game-neon--col-gold))
                :gravity 0.0))))
         ;; Space, C, or GP South/Start enters Endless Mode (Wave 6+).
         (when (/= (logand pressed-mask 4384) 0)
           (setf (egfx-game-neon--state-endless-p st) t
                 (egfx-game-neon--state-phase st) 'play
                 (egfx-game-neon--state-wave st) 6
                 (egfx-game-neon--state-wave-timer st) 0.0
                 (egfx-game-neon--state-banner-timer st) 2.2
                 (egfx-game-neon--state-banner-sub st) "ENDLESS MODE - WAVE 6"
                 (egfx-game-neon--state-hp st)
                 (min (egfx-game-neon--state-max-hp st)
                      (1+ (egfx-game-neon--state-hp st))))))
        (_
         (when (> dt 0.0)
           (egfx-game-neon--update-play app st inp cam dt pressed-mask)))))))

;; ---------------------------------------------------------------------------
;; Zero-Allocation Synthwave Rendering
;; ---------------------------------------------------------------------------

(defun egfx-game-neon--refresh-hud-strings (st)
  "Update cached HUD strings in ST only when numeric values actually change."
  (let ((lv (egfx-game-neon--state-level st))
        (wv (egfx-game-neon--state-wave st))
        (sec (truncate (egfx-game-neon--state-run-time st)))
        (sc (egfx-game-neon--state-score st)))
    (unless (= lv (egfx-game-neon--state-hud-lv-val st))
      (setf (egfx-game-neon--state-hud-lv-val st) lv
            (egfx-game-neon--state-hud-lv-str st) (format "LV %d" lv)))
    (unless (= wv (egfx-game-neon--state-hud-wave-val st))
      (setf (egfx-game-neon--state-hud-wave-val st) wv
            (egfx-game-neon--state-hud-wave-str st) (format "W%d" wv)))
    (unless (= sec (egfx-game-neon--state-hud-sec-val st))
      (setf (egfx-game-neon--state-hud-sec-val st) sec
            (egfx-game-neon--state-hud-sec-str st)
            (format "%02d:%02d" (/ sec 60) (mod sec 60))))
    (unless (= sc (egfx-game-neon--state-hud-score-val st))
      (setf (egfx-game-neon--state-hud-score-val st) sc
            (egfx-game-neon--state-hud-score-str st) (format "%05d" sc)))))

(defun egfx-game-neon--draw-arena (batch st cx cy el)
  "Render pulsing synthwave floor grid and glowing neon boundary walls."
  (let* ((pad egfx-game-neon--wall-pad)
         (aw egfx-game-neon--arena-w)
         (ah egfx-game-neon--arena-h)
         (x0 (max pad cx))
         (x1 (min (- aw pad) (+ cx 320.0)))
         (y0 (max pad cy))
         (y1 (min (- ah pad) (+ cy 180.0)))
         (pulse (egfx-game-neon--state-beat-pulse st))
         (grid-a (+ 0.24 (* 0.16 pulse) (* 0.05 (sin (* el 2.2)))))
         (gx (* (float (ceiling (/ x0 32.0))) 32.0))
         (gy (* (float (ceiling (/ y0 32.0))) 32.0)))
    ;; Vertical synthwave grid lines.
    (while (<= gx x1)
      (egfx-game-draw-rect batch gx y0 1.0 (- y1 y0) 0.28 0.12 0.56 grid-a)
      (setq gx (+ gx 32.0)))
    ;; Horizontal synthwave grid lines.
    (while (<= gy y1)
      (egfx-game-draw-rect batch x0 gy (- x1 x0) 1.0 0.28 0.12 0.56 grid-a)
      (setq gy (+ gy 32.0)))
    ;; Glowing neon cross-nodes every 64px.
    (let ((nx (* (float (ceiling (/ x0 64.0))) 64.0))
          (node-a (+ 0.32 (* 0.40 pulse))))
      (while (<= nx x1)
        (let ((ny (* (float (ceiling (/ y0 64.0))) 64.0)))
          (while (<= ny y1)
            (egfx-game-draw-rect batch (- nx 1.0) (- ny 1.0) 3.0 3.0 0.20 0.86 1.0 (* 0.25 node-a))
            (egfx-game-draw-rect batch nx ny 1.2 1.2 0.52 0.94 1.0 node-a)
            (setq ny (+ ny 64.0))))
        (setq nx (+ nx 64.0))))
    ;; Double-layered glowing arena perimeter rails.
    (let ((rail-a (+ 0.72 (* 0.24 pulse))))
      ;; Top rail
      (egfx-game-draw-rect batch (- pad 2.0) (- pad 2.5) (+ (- aw (* 2.0 pad)) 4.0) 5.0 1.0 0.18 0.72 (* 0.28 rail-a))
      (egfx-game-draw-rect batch pad (- pad 0.8) (- aw (* 2.0 pad)) 1.6 1.0 0.42 0.88 rail-a)
      ;; Bottom rail
      (egfx-game-draw-rect batch (- pad 2.0) (- ah pad 2.5) (+ (- aw (* 2.0 pad)) 4.0) 5.0 1.0 0.18 0.72 (* 0.28 rail-a))
      (egfx-game-draw-rect batch pad (- ah pad 0.8) (- aw (* 2.0 pad)) 1.6 1.0 0.42 0.88 rail-a)
      ;; Left rail
      (egfx-game-draw-rect batch (- pad 2.5) pad 5.0 (- ah (* 2.0 pad)) 0.18 0.90 1.0 (* 0.28 rail-a))
      (egfx-game-draw-rect batch (- pad 0.8) pad 1.6 (- ah (* 2.0 pad)) 0.45 0.96 1.0 rail-a)
      ;; Right rail
      (egfx-game-draw-rect batch (- aw pad 2.5) pad 5.0 (- ah (* 2.0 pad)) 0.18 0.90 1.0 (* 0.28 rail-a))
      (egfx-game-draw-rect batch (- aw pad 0.8) pad 1.6 (- ah (* 2.0 pad)) 0.45 0.96 1.0 rail-a))))

(defun egfx-game-neon--draw-gems (batch st el)
  "Render all active emerald XP gems in ST into BATCH."
  (when (> (egfx-game-neon--state-gem-live st) 0)
    (let ((gv (egfx-game-neon--state-gems st))
          (stride egfx-game-neon--gem-stride)
          (i 0))
      (while (< i egfx-game-neon--gem-cap)
        (let ((off (* i stride)))
          (when (aref gv (+ off 4))
            (let* ((gx (aref gv off))
                   (gy (aref gv (+ off 1)))
                   (val (aref gv (+ off 2)))
                   (ph (aref gv (+ off 5)))
                   (bob (* 1.1 (sin (+ (* el 5.0) ph))))
                   (rot (+ 0.7854 (* 0.35 (sin (+ (* el 3.2) ph)))))
                   (sz (if (>= val 3) 4.4 3.4))
                   (gsz (+ sz 3.2))
                   (hi (>= val 3)))
              (egfx-game-draw-rect batch (- gx (* 0.5 gsz)) (- (+ gy bob) (* 0.5 gsz))
                                   gsz gsz (if hi 0.85 0.18) 1.0 (if hi 0.32 0.56) 0.28 rot)
              (egfx-game-draw-rect batch (- gx (* 0.5 sz)) (- (+ gy bob) (* 0.5 sz))
                                   sz sz (if hi 0.95 0.22) 1.0 (if hi 0.38 0.60) 0.96 rot)
              (egfx-game-draw-rect batch (- gx 0.8) (- (+ gy bob) 0.8)
                                   1.6 1.6 0.95 1.0 0.96 0.92 rot))))
        (setq i (1+ i))))))

(defun egfx-game-neon--draw-enemies (batch st el)
  "Render all active neon enemy archetypes in ST into BATCH."
  (when (> (egfx-game-neon--state-enemy-live st) 0)
    (let ((ev (egfx-game-neon--state-enemies st))
          (stride egfx-game-neon--enemy-stride)
          (i 0))
      (while (< i egfx-game-neon--enemy-cap)
        (let ((off (* i stride)))
          (when (aref ev (+ off 9))
            (let* ((ex (aref ev off))
                   (ey (aref ev (+ off 1)))
                   (evx (aref ev (+ off 2)))
                   (evy (aref ev (+ off 3)))
                   (hp (aref ev (+ off 4)))
                   (mhp (max 1.0 (aref ev (+ off 5))))
                   (rad (aref ev (+ off 6)))
                   (kind (aref ev (+ off 7)))
                   (flash (> (aref ev (+ off 8)) 0.0))
                   (ai (aref ev (+ off 10)))
                   (diam (* rad 2.0)))
              (pcase kind
                ('chaser
                 (let ((rot (+ (* el 3.2) (float i))))
                   (egfx-game-draw-rect batch (- ex (+ rad 2.2)) (- ey (+ rad 2.2))
                                        (+ diam 4.4) (+ diam 4.4) 1.0 0.18 0.72 0.26 rot)
                   (egfx-game-draw-rect batch (- ex rad) (- ey rad) diam diam
                                        1.0 (if flash 0.98 0.24) (if flash 1.0 0.78) 0.96 rot)
                   (egfx-game-draw-rect batch (- ex 2.1) (- ey 2.1) 4.2 4.2
                                        1.0 0.82 0.96 0.95 (- rot))))
                ('dasher
                 (let* ((ang (if (> (+ (* evx evx) (* evy evy)) 4.0) (atan evy evx) 0.0))
                        (charging (and (> ai 0.45) (<= ai 0.85)))
                        (flick (and charging (= (mod (floor (* el 24.0)) 2) 0))))
                   (egfx-game-draw-rect batch (- ex 7.5) (- ey 4.5) 15.0 9.0
                                        1.0 0.65 0.12 0.28 ang)
                   (egfx-game-draw-rect batch (- ex 6.0) (- ey 3.0) 12.0 6.0
                                        1.0 (if (or flash flick) 0.98 0.72)
                                        (if (or flash flick) 0.96 0.18) 0.98 ang)
                   (egfx-game-draw-rect batch (- ex 2.2) (- ey 1.4) 4.4 2.8
                                        1.0 0.96 0.80 0.95 ang)))
                ('tank
                 (let ((rot (* el 1.1)))
                   (egfx-game-draw-rect batch (- ex (+ rad 2.5)) (- ey (+ rad 2.5))
                                        (+ diam 5.0) (+ diam 5.0) 1.0 0.16 0.26 0.26 0.0)
                   (egfx-game-draw-rect batch (- ex rad) (- ey rad) diam diam
                                        (if flash 1.0 0.78) (if flash 0.96 0.14)
                                        (if flash 0.98 0.26) 0.96 0.0)
                   (egfx-game-draw-rect batch (- ex 5.5) (- ey 5.5) 11.0 11.0
                                        1.0 (if flash 0.98 0.30) (if flash 1.0 0.38) 0.96 rot)
                   (egfx-game-draw-rect batch (- ex 2.5) (- ey 2.5) 5.0 5.0
                                        1.0 0.86 0.86 0.95 (- rot))
                   (when (< hp mhp)
                     (let ((ratio (max 0.0 (min 1.0 (/ hp mhp)))))
                       (egfx-game-draw-rect batch (- ex 8.0) (- ey (+ rad 5.0)) 16.0 2.0 0.12 0.06 0.14 0.85)
                       (egfx-game-draw-rect batch (- ex 8.0) (- ey (+ rad 5.0)) (* 16.0 ratio) 2.0 1.0 0.28 0.38 0.95)))))
                ('orbiter
                 (let ((r1 (* el 2.6))
                       (r2 (* (- el) 2.6)))
                   (egfx-game-draw-rect batch (- ex (+ rad 2.4)) (- ey (+ rad 2.4))
                                        (+ diam 4.8) (+ diam 4.8) 0.68 0.32 1.0 0.28 r1)
                   (egfx-game-draw-rect batch (- ex rad) (- ey rad) diam diam
                                        (if flash 1.0 0.68) (if flash 0.96 0.32) 1.0 0.94 r1)
                   (egfx-game-draw-rect batch (- ex 4.2) (- ey 4.2) 8.4 8.4
                                        0.86 (if flash 0.98 0.56) 1.0 0.94 r2)
                   (egfx-game-draw-rect batch (- ex 1.8) (- ey 1.8) 3.6 3.6
                                        0.96 0.92 1.0 0.96 0.0)))
                ('boss
                 (let ((r1 (* el 1.4))
                       (r2 (+ 0.7854 (* (- el) 1.8))))
                   (egfx-game-draw-rect batch (- ex (+ rad 5.0)) (- ey (+ rad 5.0))
                                        (+ diam 10.0) (+ diam 10.0) 1.0 0.20 0.32 0.26 r1)
                   (egfx-game-draw-rect batch (- ex rad) (- ey rad) diam diam
                                        (if flash 1.0 0.92) (if flash 0.98 0.16)
                                        (if flash 0.98 0.32) 0.96 r1)
                   (egfx-game-draw-rect batch (- ex (* rad 0.82)) (- ey (* rad 0.82))
                                        (* diam 0.82) (* diam 0.82)
                                        1.0 (if flash 0.98 0.78) (if flash 0.98 0.22) 0.94 r2)
                   (egfx-game-draw-rect batch (- ex 4.5) (- ey 4.5) 9.0 9.0
                                        1.0 0.96 0.88 0.98 (- r1))))))))
        (setq i (1+ i))))))

(defun egfx-game-neon--draw-player-and-blades (batch st el)
  "Render dash trails, player cyber-ship, and orbiting plasma blades."
  ;; Dash afterimage trail.
  (let ((tv (egfx-game-neon--state-trails st))
        (tstride egfx-game-neon--trail-stride)
        (ti 0))
    (while (< ti egfx-game-neon--trail-cap)
      (let* ((off (* ti tstride))
             (a (aref tv (+ off 3))))
        (when (> a 0.02)
          (let ((tx (aref tv off))
                (ty (aref tv (+ off 1)))
                (rot (aref tv (+ off 2))))
            (egfx-game-draw-rect batch (- tx 5.0) (- ty 5.0) 10.0 10.0
                                 0.18 0.94 1.0 (* a 0.65) (+ rot 0.7854)))))
      (setq ti (1+ ti))))
  ;; Player ship.
  (let* ((px (egfx-game-neon--state-px st))
         (py (egfx-game-neon--state-py st))
         (ang (egfx-game-neon--state-aim-angle st))
         (dashing (> (egfx-game-neon--state-dash-timer st) 0.0))
         (hurting (> (egfx-game-neon--state-hurt-flash st) 0.0))
         (blink (and (> (egfx-game-neon--state-invuln st) 0.0)
                     (not dashing)
                     (= (mod (floor (* el 18.0)) 2) 0))))
    ;; Dash cooldown micro-bar under ship.
    (when (> (egfx-game-neon--state-dash-cd st) 0.0)
      (let ((ready (max 0.0 (min 1.0 (- 1.0 (/ (egfx-game-neon--state-dash-cd st) 0.85))))))
        (egfx-game-draw-rect batch (- px 6.0) (+ py 9.0) 12.0 1.6 0.12 0.16 0.28 0.72)
        (egfx-game-draw-rect batch (- px 6.0) (+ py 9.0) (* 12.0 ready) 1.6 0.22 0.94 1.0 0.88)))
    (unless blink
      ;; Soft neon aura.
      (egfx-game-draw-rect batch (- px 9.0) (- py 9.0) 18.0 18.0
                           (if hurting 1.0 0.16)
                           (if hurting 0.24 0.92)
                           (if hurting 0.34 1.0)
                           (if dashing 0.42 0.24)
                           (+ ang 0.7854))
      ;; Outer cyber-diamond hull.
      (egfx-game-draw-rect batch (- px 5.5) (- py 5.5) 11.0 11.0
                           (if hurting 1.0 (if dashing 0.86 0.18))
                           (if hurting 0.36 0.96)
                           (if hurting 0.42 1.0)
                           0.98
                           (+ ang 0.7854))
      ;; Directional plasma nose pointer.
      (egfx-game-draw-rect batch (- (+ px (* (cos ang) 5.5)) 2.2)
                           (- (+ py (* (sin ang) 5.5)) 1.6)
                           4.4 3.2 0.95 1.0 1.0 0.96 ang)
      ;; Radiant inner core.
      (egfx-game-draw-rect batch (- px 2.3) (- py 2.3) 4.6 4.6
                           0.96 0.99 1.0 0.98 (- el)))
    ;; Orbiting plasma shield blades.
    (let ((bcount (egfx-game-neon--state-blade-count st)))
      (when (> bcount 0)
        (let ((bang (egfx-game-neon--state-blade-angle st))
              (step (/ (* 2.0 float-pi) (float bcount)))
              (k 0))
          (while (< k bcount)
            (let* ((a (+ bang (* (float k) step)))
                   (bx (+ px (* (cos a) egfx-game-neon--blade-r)))
                   (by (+ py (* (sin a) egfx-game-neon--blade-r)))
                   (spin (+ a (* el 6.0))))
              (egfx-game-draw-rect batch (- bx 5.2) (- by 5.2) 10.4 10.4 0.22 0.94 1.0 0.28 spin)
              (egfx-game-draw-rect batch (- bx 3.8) (- by 1.6) 7.6 3.2 1.0 0.90 0.34 0.96 spin)
              (egfx-game-draw-rect batch (- bx 1.6) (- by 3.8) 3.2 7.6 0.30 0.98 1.0 0.96 spin)
              (egfx-game-draw-rect batch (- bx 1.4) (- by 1.4) 2.8 2.8 1.0 1.0 1.0 0.98 spin))
            (setq k (1+ k))))))))

(defun egfx-game-neon--draw-projs (batch st)
  "Render all active glowing plasma bolts in ST into BATCH."
  (when (> (egfx-game-neon--state-proj-live st) 0)
    (let ((pv (egfx-game-neon--state-projs st))
          (stride egfx-game-neon--proj-stride)
          (i 0))
      (while (< i egfx-game-neon--proj-cap)
        (let ((off (* i stride)))
          (when (aref pv (+ off 7))
            (let* ((x (aref pv off))
                   (y (aref pv (+ off 1)))
                   (vx (aref pv (+ off 2)))
                   (vy (aref pv (+ off 3)))
                   (ck (aref pv (+ off 6)))
                   (ang (atan vy vx))
                   (r (cond ((= ck 1) 1.0) ((= ck 2) 1.0) (t 0.18)))
                   (g (cond ((= ck 1) 0.28) ((= ck 2) 0.88) (t 0.96)))
                   (b (cond ((= ck 1) 0.88) ((= ck 2) 0.28) (t 1.0))))
              (egfx-game-draw-rect batch (- x 5.0) (- y 2.4) 10.0 4.8 r g b 0.34 ang)
              (egfx-game-draw-rect batch (- x 3.6) (- y 1.2) 7.2 2.4 r g b 0.98 ang)
              (egfx-game-draw-rect batch (- x 2.0) (- y 0.7) 4.0 1.4 0.98 1.0 1.0 0.96 ang))))
        (setq i (1+ i))))))

(defun egfx-game-neon--draw-vignette (batch cx cy)
  "Draw subtle dark edge vignette bands framing the 320x180 viewport."
  (egfx-game-draw-rect batch cx cy 320.0 10.0 0.01 0.01 0.04 0.24)
  (egfx-game-draw-rect batch cx (+ cy 170.0) 320.0 10.0 0.01 0.01 0.04 0.24)
  (egfx-game-draw-rect batch cx (+ cy 10.0) 10.0 160.0 0.01 0.01 0.04 0.20)
  (egfx-game-draw-rect batch (+ cx 310.0) (+ cy 10.0) 10.0 160.0 0.01 0.01 0.04 0.20))

(defun egfx-game-neon--draw-hud (batch st cx cy)
  "Render pixel HUD top bar, boss bar, bottom XP bar, and phase overlays."
  (egfx-game-neon--refresh-hud-strings st)
  ;; Top HUD translucent glass bar + neon cyan trim.
  (egfx-game-draw-rect batch (+ cx 4.0) (+ cy 4.0) 312.0 16.0 0.04 0.04 0.12 0.76)
  (egfx-game-draw-rect batch (+ cx 4.0) (+ cy 19.0) 312.0 1.0 0.20 0.88 1.0 0.65)
  ;; Heart / HP pips.
  (let ((hp (egfx-game-neon--state-hp st))
        (mhp (egfx-game-neon--state-max-hp st))
        (hi 0))
    (while (< hi mhp)
      (let ((hx (+ cx 11.0 (* (float hi) 8.5)))
            (hy (+ cy 9.5)))
        (if (< hi hp)
            (progn
              (egfx-game-draw-rect batch (- hx 0.8) (- hy 0.8) 6.6 6.6 1.0 0.20 0.48 0.30 0.7854)
              (egfx-game-draw-rect batch hx hy 5.0 5.0 1.0 0.28 0.56 0.96 0.7854))
          (egfx-game-draw-rect batch hx hy 5.0 5.0 0.22 0.20 0.32 0.65 0.7854)))
      (setq hi (1+ hi))))
  ;; Top HUD text: LV, WAVE, TIME, SCORE.
  (egfx-game-draw-text batch (egfx-game-neon--state-hud-lv-str st)
                       (+ cx 60.0) (+ cy 8.5)
                       :scale 1.0 :r 0.28 :g 0.96 :b 1.0 :shadow t)
  (egfx-game-draw-text batch (egfx-game-neon--state-hud-wave-str st)
                       (+ cx 112.0) (+ cy 8.5)
                       :scale 1.0 :r 1.0 :g 0.42 :b 0.86 :shadow t)
  (egfx-game-draw-text batch (egfx-game-neon--state-hud-sec-str st)
                       (+ cx 168.0) (+ cy 8.5)
                       :scale 1.0 :r 0.90 :g 0.96 :b 1.0 :align 'center :shadow t)
  (egfx-game-draw-text batch (egfx-game-neon--state-hud-score-str st)
                       (+ cx 310.0) (+ cy 8.5)
                       :scale 1.0 :r 1.0 :g 0.90 :b 0.38 :align 'right :shadow t)
  ;; Boss HP bar when Wave 5 Overlord is active.
  (let ((bslot (egfx-game-neon--state-boss-slot st)))
    (when (>= bslot 0)
      (let* ((ev (egfx-game-neon--state-enemies st))
             (boff (* bslot egfx-game-neon--enemy-stride)))
        (when (aref ev (+ boff 9))
          (let ((ratio (max 0.0 (min 1.0 (/ (aref ev (+ boff 4))
                                            (max 1.0 (aref ev (+ boff 5))))))))
            (egfx-game-draw-rect batch (+ cx 76.0) (+ cy 23.0) 168.0 11.0 0.08 0.03 0.10 0.82)
            (egfx-game-draw-rect batch (+ cx 78.0) (+ cy 30.0) 164.0 3.0 0.20 0.08 0.16 0.90)
            (egfx-game-draw-rect batch (+ cx 78.0) (+ cy 30.0) (* 164.0 ratio) 3.0 1.0 0.26 0.38 0.98)
            (egfx-game-draw-text batch "OVERLORD" (+ cx 160.0) (+ cy 23.5)
                                 :scale 0.75 :r 1.0 :g 0.86 :b 0.36 :align 'center :shadow t))))))
  ;; Bottom XP progress bar.
  (let* ((xp (float (egfx-game-neon--state-xp st)))
         (xpn (float (max 1 (egfx-game-neon--state-xp-next st))))
         (ratio (max 0.0 (min 1.0 (/ xp xpn)))))
    (egfx-game-draw-rect batch (+ cx 8.0) (+ cy 170.0) 304.0 6.0 0.05 0.06 0.14 0.84)
    (egfx-game-draw-rect batch (+ cx 9.0) (+ cy 171.0) (* 302.0 ratio) 4.0 0.20 0.98 0.62 0.94)
    (when (> ratio 0.02)
      (egfx-game-draw-rect batch (+ cx 9.0) (+ cy 171.0) (* 302.0 ratio) 1.2 0.80 1.0 0.90 0.90)))
  ;; Brief upgrade toast notification.
  (when (and (egfx-game-neon--state-toast-text st)
             (> (egfx-game-neon--state-toast-timer st) 0.0))
    (let ((alpha (min 1.0 (* (egfx-game-neon--state-toast-timer st) 1.5))))
      (egfx-game-draw-text batch (egfx-game-neon--state-toast-text st)
                           (+ cx 160.0) (+ cy 156.0)
                           :scale 1.0 :r 0.36 :g 0.98 :b 1.0 :a alpha
                           :align 'center :shadow t)))
  ;; Opening / Wave transition banner.
  (let ((phase (egfx-game-neon--state-phase st))
        (bt (egfx-game-neon--state-banner-timer st)))
    (when (and (eq phase 'play) (> bt 0.0))
      (let ((alpha (min 1.0 (* bt 1.5))))
        (egfx-game-draw-rect batch (+ cx 46.0) (+ cy 36.0) 228.0 34.0 0.05 0.04 0.14 (* 0.80 alpha))
        (egfx-game-draw-rect batch (+ cx 46.0) (+ cy 36.0) 228.0 2.0 0.20 0.94 1.0 (* 0.92 alpha))
        (egfx-game-draw-text batch "NEON SURVIVORS"
                             (+ cx 160.0) (+ cy 43.0)
                             :scale 1.25 :r 0.34 :g 0.96 :b 1.0 :a alpha
                             :align 'center :shadow t)
        (egfx-game-draw-text batch (egfx-game-neon--state-banner-sub st)
                             (+ cx 160.0) (+ cy 57.0)
                             :scale 1.0 :r 1.0 :g 0.44 :b 0.86 :a alpha
                             :align 'center :shadow t)))
    ;; Phase modals: Level-Up, Game Over, Victory.
    (pcase phase
      ('levelup
       (let ((ut-ratio (max 0.0 (min 1.0 (/ (egfx-game-neon--state-upgrade-timer st) 8.0)))))
         (egfx-game-draw-rect batch (+ cx 38.0) (+ cy 36.0) 244.0 104.0 0.04 0.04 0.13 0.92)
         (egfx-game-draw-rect batch (+ cx 38.0) (+ cy 36.0) 244.0 2.0 1.0 0.86 0.28 0.98)
         (egfx-game-draw-text batch "LEVEL UP!"
                              (+ cx 160.0) (+ cy 44.0)
                              :scale 1.4 :r 1.0 :g 0.90 :b 0.32
                              :align 'center :shadow t)
         (egfx-game-draw-rect batch (+ cx 48.0) (+ cy 62.0) 224.0 16.0 0.08 0.10 0.22 0.86)
         (egfx-game-draw-text batch "[1] RAPID FIRE   +FIRE RATE"
                              (+ cx 56.0) (+ cy 66.5)
                              :scale 1.0 :r 0.26 :g 0.96 :b 1.0 :shadow t)
         (egfx-game-draw-rect batch (+ cx 48.0) (+ cy 82.0) 224.0 16.0 0.12 0.06 0.20 0.86)
         (egfx-game-draw-text batch "[2] MULTI-SHOT   +1 BOLT"
                              (+ cx 56.0) (+ cy 86.5)
                              :scale 1.0 :r 1.0 :g 0.42 :b 0.88 :shadow t)
         (egfx-game-draw-rect batch (+ cx 48.0) (+ cy 102.0) 224.0 16.0 0.06 0.14 0.18 0.86)
         (egfx-game-draw-text batch "[3] ORBIT BLADE  +1 SHIELD"
                              (+ cx 56.0) (+ cy 106.5)
                              :scale 1.0 :r 0.28 :g 1.0 :b 0.62 :shadow t)
         (egfx-game-draw-text batch "1/2/3  OR  GP L1/X/R1"
                              (+ cx 160.0) (+ cy 124.0)
                              :scale 0.85 :r 0.78 :g 0.88 :b 1.0
                              :align 'center :shadow t)
         (egfx-game-draw-rect batch (+ cx 48.0) (+ cy 135.0) (* 224.0 ut-ratio) 2.0 1.0 0.86 0.30 0.85)))
      ('gameover
       (egfx-game-draw-rect batch (+ cx 36.0) (+ cy 48.0) 248.0 78.0 0.10 0.03 0.09 0.92)
       (egfx-game-draw-rect batch (+ cx 36.0) (+ cy 48.0) 248.0 2.0 1.0 0.26 0.42 0.96)
       (egfx-game-draw-text batch "GAME OVER - PRESS R"
                            (+ cx 160.0) (+ cy 58.0)
                            :scale 1.25 :r 1.0 :g 0.36 :b 0.48
                            :align 'center :shadow t)
       (egfx-game-draw-text batch (egfx-game-neon--state-hud-score-str st)
                            (+ cx 160.0) (+ cy 80.0)
                            :scale 1.2 :r 1.0 :g 0.90 :b 0.38
                            :align 'center :shadow t)
       (egfx-game-draw-text batch "PRESS R OR SPACE TO RETRY"
                            (+ cx 160.0) (+ cy 104.0)
                            :scale 1.0 :r 0.64 :g 0.90 :b 1.0
                            :align 'center :shadow t))
      ('victory
       (egfx-game-draw-rect batch (+ cx 36.0) (+ cy 46.0) 248.0 82.0 0.05 0.05 0.16 0.92)
       (egfx-game-draw-rect batch (+ cx 36.0) (+ cy 46.0) 248.0 2.0 1.0 0.88 0.28 0.98)
       (egfx-game-draw-text batch "VICTORY!"
                            (+ cx 160.0) (+ cy 55.0)
                            :scale 1.8 :r 1.0 :g 0.90 :b 0.30
                            :align 'center :shadow t)
       (egfx-game-draw-text batch (egfx-game-neon--state-hud-score-str st)
                            (+ cx 160.0) (+ cy 84.0)
                            :scale 1.2 :r 0.96 :g 0.98 :b 1.0
                            :align 'center :shadow t)
       (egfx-game-draw-text batch "R REPLAY · SPACE ENDLESS"
                            (+ cx 160.0) (+ cy 106.0)
                            :scale 1.0 :r 0.32 :g 0.98 :b 0.72
                            :align 'center :shadow t)))))

(defun egfx-game-neon--on-draw (app batch)
  "Render entire Neon Survivors frame into zero-GC sprite BATCH."
  (let* ((st (egfx-game-app-user-data app))
         (cam (egfx-game-app-camera app))
         (el (egfx-game-app-elapsed app))
         (cx (egfx-game-camera-x cam))
         (cy (egfx-game-camera-y cam)))
    (egfx-game-batch-begin batch 0.025 0.018 0.070)
    (egfx-game-neon--draw-arena batch st cx cy el)
    (egfx-game-neon--draw-gems batch st el)
    (egfx-game-neon--draw-enemies batch st el)
    (egfx-game-neon--draw-player-and-blades batch st el)
    (egfx-game-neon--draw-projs batch st)
    (egfx-game-draw-particles batch (egfx-game-neon--state-particles st))
    (egfx-game-neon--draw-vignette batch cx cy)
    (egfx-game-neon--draw-hud batch st cx cy)))

;; ---------------------------------------------------------------------------
;; Bindings & Public Entry Points
;; ---------------------------------------------------------------------------

(defun egfx-game-neon--bindings ()
  "Build 8-way + dash bindings merging `'game' profile, WASD, and gamepad."
  (let* ((km (egfx-game-keys-get 'game))
         (g (lambda (act) (cdr (assq act km)))))
    (list (cons 'left  (delq nil (list (funcall g 'left) 'a 'gp-left)))
          (cons 'right (delq nil (list (funcall g 'right) 'd 'gp-right)))
          (cons 'up    (delq nil (list (funcall g 'up) 'w 'gp-up)))
          (cons 'down  (delq nil (list (funcall g 'down) 's 'gp-down)))
          (cons 'dash  (delq nil (list (funcall g 'dash) 'rshift 'space 'gp-east 'gp-r1 'gp-south)))
          (cons 'fire  (delq nil (list (funcall g 'fire) 'gp-west 'gp-r2)))
          (cons 'pause (delq nil (list (funcall g 'pause) 'return 'gp-start))))))

(defun egfx-game-neon-play (&optional start-loop)
  "Launch Neon Survivors (60 FPS GPU top-down bullet-heaven roguelite).
When called interactively, starts the 60 FPS GPU loop automatically.
Optional START-LOOP overrides loop startup (defaults to t interactively;
pass nil in headless tests to drive via `egfx-game-step-once')."
  (interactive (list t))
  (let* ((loop-p (if (called-interactively-p 'any) t (if (null start-loop) nil t)))
         (tuning (egfx-game-neon--read-tuning))
         (fx (let ((raw (plist-get tuning :postfx)))
               (if (memq raw '(none crt bloom vignette)) raw 'bloom))))
    (egfx-game-start
     :id "game/neon-survivors"
     :title '(:en "Neon Survivors" :zh "霓虹幸存者")
     :virtual-w 320
     :virtual-h 180
     :fps 60
     :postfx fx
     :bindings (egfx-game-neon--bindings)
     :start-loop loop-p
     :goal '(:en "Top-down neon bullet-heaven roguelite: glide with WASD/Arrows, dash with Shift/Space, auto-fire plasma bolts, collect emerald XP gems, choose 1/2/3 upgrades, and defeat the Wave 5 Apex Overlord!"
             :zh "俯视角霓虹弹幕肉鸽：WASD/方向键八向移动，Shift/空格无敌冲刺，自动齐射等离子弹，收集翡翠经验升级三选一（1/2/3），击败第 5 波 Boss 霓虹霸主！")
     :on-restart #'egfx-game-neon--reset-run
     :initial-scene
     (list :name 'play
           :on-enter #'egfx-game-neon--on-enter
           :on-exit #'egfx-game-neon--on-exit
           :on-update #'egfx-game-neon--on-update
           :on-draw #'egfx-game-neon--on-draw))))

(defun egfx-game-neon-live-tune ()
  "Open Neon Survivors' `tuning.el' in a side window for live hot-reload tuning."
  (interactive)
  (find-file-other-window (egfx-game-neon--asset "tuning.el")))

(provide 'egfx-game-neon)
;;; egfx-game-neon.el ends here
