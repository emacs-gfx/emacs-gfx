;;; tuning.el --- Live-editable gameplay parameters for egfx-game-neon -*- lexical-binding: t; -*-
;;
;; Edit any value below and press C-x C-s (save-buffer) while
;; `M-x egfx-game-neon-play' is running: weapon stats, movement, magnet
;; radius, synthwave BGM, and GPU Post-FX take effect immediately at 60 FPS!

(:player-speed  108.0   ;; Player 8-way glide speed (px/s)
 :dash-speed    295.0   ;; Dash burst speed during invulnerability window (px/s)
 :fire-rate       3.2   ;; Base auto-fire shots per second (upgrades stack on top)
 :spread-count      1   ;; Base simultaneous plasma bolts per volley (1..7)
 :bullet-speed  245.0   ;; Plasma bolt travel speed (px/s)
 :magnet-radius  52.0   ;; XP gem magnetic pull radius (px)
 :postfx        bloom   ;; `bloom', `crt', `vignette', or `none'
 :bgm-enabled       t)  ;; Non-nil enables procedural 8-step synthwave bassline
