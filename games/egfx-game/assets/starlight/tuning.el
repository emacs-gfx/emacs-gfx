;;; tuning.el --- Live-editable gameplay parameters for egfx-game-starlight -*- lexical-binding: t; -*-
;;
;; Edit any value below and press C-x C-s (save-buffer) while
;; `M-x egfx-game-starlight-play' is running: changes take effect immediately
;; at 60 FPS without restarting the level or resetting your hero!

(:gravity      540.0   ;; Downward acceleration (px/s^2)
 :move-speed   115.0   ;; Horizontal run speed (px/s)
 :jump-speed  -228.0   ;; Upward jump impulse (px/s)
 :coyote-time    0.10  ;; Ledge-grace jump window (sec)
 :sky-theme    day     ;; `day', `sunset', `forest', or `snow'
 :postfx       none)   ;; `none', `crt', `bloom', or `vignette'
