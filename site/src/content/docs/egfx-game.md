---
title: Building Games with egfx-game
description: Create 60 FPS hardware-accelerated 2D games in Emacs Lisp with egfx-new-game, Sprite Atlases, Tiled maps, 5x7 pixel text, zero-GC particles, egfx-game-shell, egfx-game-i18n, GPU Post-FX, and live-coding hot-reload.
---

`egfx-game` is the L1 game framework and shared session/localization foundation sitting atop `egfx`, `egfx-wgpu` 2.0, and `egfx-audio`. It handles the fixed 60 Hz simulation loop, keyboard/gamepad edge-triggered input, scene stack, PNG Sprite Atlas slicing, Tiled `.tmj` tilemap collisions, built-in 5×7 pixel bitmap text (`egfx-game-draw-text`), smooth camera with screen shake, zero-GC fixed-capacity particle pools, JSON save slots, GPU Post-FX, Emacs save-hook hot-reload, unified session/playtime/Boss Key shell (`egfx-game-shell`), and EN/ZH localization (`egfx-game-i18n`).

## 1. Scaffold a Runnable Project

Generate a complete game directory with `M-x egfx-new-game`:

```elisp
M-x egfx-new-game RET star-hopper RET ~/games/ RET
```

This creates:

- `star-hopper.el` — runnable `M-x star-hopper-play` entry point using `egfx-game-start`, fixed-timestep `:on-update`, batched `:on-draw`, and automatic `with-eval-after-load 'egfx-arcade` registration via `egfx-arcade-register-game`.
- `assets/tuning.el` — live-coding gameplay constants watched via `egfx-game-watch-file`.
- `tests/star-hopper-tests.el` — headless ERT smoke test running under `egfx-default-backend` `'mock` via `egfx-game-step-once`.
- `Makefile` and `README.md` — batch `compile`, `test`, `check`, and `clean` targets plus quick-start instructions.

Load `star-hopper.el` and run `M-x star-hopper-play` to launch a live 60 FPS GPU window immediately.

## 2. Scene Lifecycle, Fixed Timestep & Pixel Text

A scene is a plain plist with `:on-enter`, `:on-update`, `:on-draw`, and `:on-exit` callbacks managed by a push/pop stack (`egfx-game-push-scene`, `egfx-game-pop-scene`, `egfx-game-replace-scene`):

```elisp
(require 'egfx-game)

(defun my-game-make-scene ()
  (let ((x 140.0) (y 80.0))
    (list
     :on-enter (lambda (_app)
                 (egfx-audio-start))
     :on-update (lambda (app dt)
                  (let* ((inp (egfx-game-app-input app))
                         (dx (egfx-game-axis inp 'left 'right))
                         (dy (egfx-game-axis inp 'up 'down)))
                    (setq x (+ x (* dx 120.0 dt))
                          y (+ y (* dy 120.0 dt)))
                    (when (egfx-game-action-pressed-p inp 'jump)
                      (egfx-game-camera-shake (egfx-game-app-camera app) 0.4))))
     :on-draw (lambda (_app batch)
                (egfx-game-batch-begin batch 0.08 0.10 0.16)
                (egfx-game-draw-rect batch x y 16.0 16.0 0.35 0.85 1.0 1.0)
                (egfx-game-draw-text batch "SCORE 0100" 8.0 8.0
                                     :scale 1.0 :r 0.96 :g 0.98 :b 1.0 :shadow t)))))

(egfx-game-start
 :id "custom/my-game"
 :title '(:en "My GPU Game" :zh "我的 GPU 游戏")
 :virtual-w 320 :virtual-h 180
 :postfx 'crt
 :initial-scene (my-game-make-scene))
```

`egfx-game-draw-text` renders a built-in 5×7 pixel bitmap font directly inside the zero-GC sprite batch with `:scale`, `:r/:g/:b/:a`, `:align` (`'left`/`'center`/`'right`), and `:shadow`.

## 3. Sprite Atlases, Tiled `.tmj` Maps & Collision

Load PNG sprite sheets directly onto the GPU (`nearest` for crisp pixel art, `linear` for smooth HD art) and pair them with Tiled JSON `.tmj` maps:

```elisp
(let* ((atlas (egfx-game-atlas-load cv "/path/to/tiles.png" 18 18 'nearest))
       (tmap  (egfx-game-tilemap-load "/path/to/level1.tmj" "Solid"))
       (res   (egfx-game-move-and-collide tmap px py 12.0 16.0 vx vy dt)))
  ;; `res' returns (:x X :y Y :vx VX :vy VY :grounded BOOL :ceiling BOOL :wall BOOL)
  (egfx-game-draw-tilemap batch tmap atlas cam "Solid")
  (egfx-game-draw-tile batch atlas 0 (plist-get res :x) (plist-get res :y)))
```

All sprites in the frame are packed into one reusable flat float vector and submitted to `egfx-wgpu` in a single draw call (up to 16,384 hardware-instanced quads per frame with zero per-frame allocation).

## 4. Audio, Zero-GC Particles, Saves & GPU Post-FX

- **Audio (`egfx-audio`)**: Load PCM WAV (`egfx-audio-load-wav`), **OGG/Vorbis** (`egfx-audio-load-ogg` or auto-detecting `egfx-audio-load-file`), or procedural synth tones (`egfx-audio-make-tone`) with zero external audio libraries, mixing up to 32 concurrent voices with `egfx-audio-play` / `egfx-audio-play-bgm`.
- **Zero-GC Fixed Particle Pool**: Allocate a pre-sized flat float pool with `(egfx-game-particles-make :capacity 128)`, emit bursts with `egfx-game-particles-burst`, step in-place with O(1) swap-with-last compaction via `egfx-game-particles-update` (zero cons/struct/vector allocations), and render with `egfx-game-draw-particles`.
- **Persistent Saves**: Store and load player progress as JSON with `(egfx-game-save-data "my-game" plist 1)` and `(egfx-game-load-data "my-game" 1)`.
- **Universal GPU Post-FX**: Press `x` (`M-x egfx-game-cycle-postfx`) at runtime to switch live between `none`, `crt` (scanlines + curvature), `bloom`, and `vignette`.

## 5. Shared Shell (`egfx-game-shell`) & Localization (`egfx-game-i18n`)

`egfx-game` provides shared L1 primitives consumed by `egfx-game-start` and every L2/L3 host (`egfx-retro`, `egfx-doom`, `egfx-bevy`, `egfx-arcade`):

- **Session Registry, Playtime & Boss Key (`egfx-game-shell`)**: Register live game buffers with `egfx-game-shell-register-session`, toggle pause accounting with `egfx-game-shell-set-paused`, emit pause-excluded elapsed playtime via `egfx-game-playtime-hook`, trigger a decoupled cross-engine pause+mute with `egfx-game-shell-boss-key`, build clickable `header-line` buttons with `egfx-game-shell-hl-button` and `egfx-game-shell-focus-indicator`, and perform single-layer OS focus handoff with `egfx-game-shell-grab-focus`.
- **Bilingual Localization (`egfx-game-i18n`)**: Control display language with `egfx-game-language` (`'auto`, `'en`, `'zh-cn`), resolve localized strings or `(:en "..." :zh "...")` plists via `egfx-game-t`, and format playtime with `egfx-game-format-duration`.

## 6. Live-Coding Hot-Reload & Built-in Showcase Games

Watch any tuning file, level `.tmj`, or WGSL shader with `egfx-game-watch-file`:

```elisp
(egfx-game-watch-file
 app
 "/path/to/assets/tuning.el"
 (lambda (_app file)
   (load file nil t)))
```

Edit gravity, fire rate, or map layout in a side window and press `C-x C-s`: the live 60 FPS game updates instantly without restarting or losing state.

![Live-coding hot-reload editing tuning.el beside a running 60 FPS egfx-game GPU window](/showcase/arcade-live-coding.webp)

Two complete 60 FPS GPU showcase titles ship directly inside `egfx-game` as runnable reference implementations:

1. ***Starlight Meadow*** (`M-x egfx-game-starlight-play`, live tuning via `M-x egfx-game-starlight-live-tune`) — 3-world Kenney CC0 side-scrolling pixel platformer (*Sunny Meadow*, *Sunset Canyon*, *Starlight Snowpeak*) with Tiled `.tmj` levels, spring pads, coyote time, jump buffering, 5×7 pixel HUD banners, and procedural chiptune BGM.
2. ***Neon Survivors*** (`M-x egfx-game-neon-play`, live tuning via `M-x egfx-game-neon-live-tune`) — zero-GC top-down neon bullet-heaven roguelite with 4 enemy types (chasers, dashers, crimson tanks, violet orbiters), Wave 5 Apex Overlord Boss + Endless Mode, HID `1`/`2`/`3` upgrade drafts (Rapid Fire, Multi-Shot, Orbit Blades), Bloom/CRT/Vignette Post-FX, live `assets/neon/tuning.el` hot-reload, and procedural synthwave BGM.

## 7. Register in `egfx-arcade`

Publish your game into the unified 24-title GPU cover wall so it registers automatically whenever `egfx-arcade` is loaded:

```elisp
(with-eval-after-load 'egfx-arcade
  (egfx-arcade-register-game
   (list :id "game/star-hopper"
         :title "Star Hopper"
         :engine 'game
         :offline t
         :genre '(:en "2D Action" :zh "2D 动作")
         :cover "/path/to/star-hopper-cover.png" ;; 960x540 16:9 PNG
         :installed t
         :goal '(:en "Custom 60 FPS Elisp GPU title" :zh "自制 60 FPS Elisp GPU 作品")
         :summary '(:en "Built with egfx-game and registered into EGFX ARCADE"
                    :zh "基于 egfx-game 编写并注册进 EGFX ARCADE")
         :key-profile 'game
         :launch-fn (lambda () (star-hopper-play t)))))
```

See [Adding Games to EGFX ARCADE](https://github.com/emacs-gfx/emacs-gfx/blob/main/docs/adding-games.md) for the full contributor guide and 960×540 cover art specification.
