# Adding Games to EGFX ARCADE

This guide covers everything needed to build, integrate, and publish a game in **EGFX ARCADE** (`egfx-arcade`) across the four layers of the `emacs-gfx` game ecosystem (`egfx-game`, `egfx-retro`, native C/Rust providers over `egfx_abi.h` v3, and WebGL2/HTML5 web games).

## 1. Choose the Right Layer

Pick the layer that matches your runtime, language, and asset model:

| Layer | Package / Entry | Language | Rendering & Audio | Best For |
| --- | --- | --- | --- | --- |
| **L1 Pure-Elisp 2D GPU** | `egfx-game` | Emacs Lisp | `egfx-wgpu` 16K instanced 2D sprite batch + `egfx-audio` (WAV, OGG/Vorbis, synth) | Original 60 FPS 2D action, platformers, roguelites, puzzle games with Emacs live-coding hot-reload |
| **L2 Libretro Catalog** | `egfx-retro` | Any Libretro core + ROM/bundle | `egfx` Metal/D3D11/Vulkan pixel blitter (CRT/LCD shaders) + `egfx-audio` | Legal free/open-source GBA, GBC, SNES, NES, PICO-8, TIC-80, WASM-4, Quake, ScummVM, or ROM-less cores |
| **L2 Native C / Rust Host** | `egfx_abi.h` v3 | C11 / Rust (`cdylib`) | Pixel upload (`host->upload_pixels`) or direct GPU swapchain (`egfx-wgpu-core`) + `egfx-audio` | Porting mature C/Rust 2D/3D engines (DOOM, Bevy ECS, custom renderers) |
| **L3 WebGL2 / HTML5 Runner** | `egfx-arcade-webgame` | HTML5 / JS / WebGL2 / WASM | Chromeless `egfx-browser` OS WebView + built-in COOP/COEP localhost server | Curated ad-free online WebGL/HTML5 titles and offline Godot/Unity/PICO-8/itch.io web exports |

---

### Path A: L1 Pure-Elisp 2D GPU Game (`egfx-game`)

Scaffold a complete, zero-warning project directly from Emacs:

```elisp
M-x egfx-new-game RET star-hopper RET ~/games/ RET
```

This creates:

- `star-hopper.el` — `M-x star-hopper-play` entry point using `egfx-game-start`, fixed 60 Hz `:on-update`, zero-GC batched `:on-draw`, and automatic `with-eval-after-load 'egfx-arcade` registration.
- `assets/tuning.el` — live-editable gameplay parameters watched via `egfx-game-watch-file`.
- `tests/star-hopper-tests.el` — headless ERT smoke test running under `egfx-default-backend` `'mock` via `egfx-game-step-once`.
- `Makefile` — `compile`, `test`, `check`, and `clean` batch targets.
- `README.md` — quick-start and test instructions.

Key L1 performance and ergonomics rules:

- **Zero per-frame allocations in 60 Hz loops**: Precompute flat UV tables via `egfx-game-atlas-load` and reuse fixed-capacity structures (`egfx-game-particles-make` for particles, pre-allocated vectors for entity pools, and `egfx-game-batch` for rendering). Never allocate fresh cons lists or float vectors per frame.
- **Built-in pixel typography**: Draw crisp HUD labels, wave banners, and upgrade prompts directly inside the GPU sprite batch with `egfx-game-draw-text` (built-in 5×7 pixel bitmap font with `:scale`, `:align`, and `:shadow`).
- **Audio**: Load PCM WAV (`egfx-audio-load-wav`), OGG/Vorbis (`egfx-audio-load-ogg` or auto-detecting `egfx-audio-load-file`), or procedural synth clips (`egfx-audio-make-tone`). Always guard audio calls when `egfx-audio` is unavailable or muted.
- **Live-coding tuning**: Store tunable constants in an `assets/tuning.el` plist and bind `egfx-game-watch-file` so saving with `C-x C-s` updates the live 60 FPS game without losing state.

---

### Path B: L2 Libretro Curated Title (`egfx-retro`)

Add legal free/open-source titles to `egfx-retro-game-catalog` in `games/egfx-retro/lisp/egfx-retro-install.el` (and register cover slug, accent palette, and bilingual genre in `egfx-arcade--retro-presentation` in `games/egfx-arcade/lisp/egfx-arcade-manifest.el`).

`egfx-retro-install-game` supports three distribution shapes out of the box:

1. **Single ROM file or zip member** (e.g., GBA / GBC / NES / SNES):
   ```elisp
   (:id "my-gba-game"
    :title "My GBA Game"
    :core "mgba"
    :filename "My-GBA-Game.gba"
    :zip-member "My-GBA-Game.gba" ;; omit if URL points directly to the ROM
    :url "https://example.org/releases/my-gba-game.zip"
    :license "MIT"
    :summary (:en "Concise English summary" :zh "简洁中文简介")
    :goal (:en "Gameplay objective." :zh "核心玩法目标。")
    :controls-note (:en "Arrows Move   Z Jump   X Action   Enter Start"
                    :zh "↑↓←→ 移动   Z 跳跃   X 动作   Enter 开始"))
   ```
2. **Multi-file `.zip` / `.tar.gz` archive** (e.g., NXEngine, TyrQuake, Retro8, ScummVM):
   - Set `:extract-dir "<slug>"` and `:entry-file "relative/entry.ext"`.
   - Optionally supply `:core-options '(("key" . "value"))`, `:post-install-file '("rel/path" . "contents")`, or `:post-install-fn #'my-post-install-hook`.
3. **ROM-less core** (e.g., `mrboom`, `2048`):
   - Set `:romless t` alongside `:core "<core-id>"`.

Ensure the referenced `:core` exists in `egfx-retro-core-catalog` (12 official Buildbot cores are built in: `mgba`, `snes9x`, `fceumm`, `tic80`, `wasm4`, `2048`, `nxengine`, `tyrquake`, `retro8`, `scummvm`, `gambatte`, `mrboom`).

---

### Path C: L2 Native C / Rust Engine (`egfx_abi.h` v3)

Compile an isolated Emacs dynamic module strictly against `packages/egfx/native/include/egfx_abi.h` and `<emacs-module.h>` with **zero linking against `egfx-core`**:

1. **Choose a rendering path**:
   - **Pixel upload**: Worker thread renders RGBA8 frames and pushes via `host->upload_pixels`; `vtable->render` returns `false`. Reuses `egfx`'s Metal/D3D11/Vulkan blitter and `egfx-snapshot` with zero platform GPU code.
   - **Direct GPU swapchain**: Adopt `host->get_raw_handle` (e.g., Rust `wgpu` via `egfx-wgpu-core`) and implement `render` (returning `true`), `needs_redraw`, and `grab_rgba`.
2. **Load & register with unified L0 helper**:
   ```elisp
   (egfx-load-native-module
    'my-engine
    :root-dir my-engine--root
    :check-fn (lambda () (fboundp 'my-engine--native-register-egfx))
    :register-fn #'my-engine--native-register-egfx)
   ```
3. **Follow native provider contracts**:
   - Always supply at least one pointer callback (e.g., `:on-click #'ignore`) alongside `:key-mode 'raw` so click-to-focus works on macOS and Windows.
   - Never hold a per-surface mutex across `host->request_redraw` or `host->emit_event`.
   - Join all worker threads inside `destroy` before freeing state.
   - Handle canonical USB HID keycodes (`egfx-hid-code` / `egfx-hid-key-name`), route `ESC` and gamepad menu triggers through `egfx-game-shell-handle-gamepad` so bare `ESC` pauses gameplay and opens the centered pause/exit modal, and bind `q` / `Q` to `egfx-game-shell-quit`.
   - Reuse shared `packages/egfx-audio/native/include/egfx_audio.h` (plus `egfx-audio-mute-hook`) instead of vendoring large third-party audio headers.
   - Anchor nested build output paths in `.gitignore` with leading `**/` (e.g., `**/native/target/`).

---

### Path D: L3 WebGL2 / HTML5 Game (`egfx-arcade-webgame`)

- **Local offline bundle (zero code required)**: Unzip any HTML5, Godot 4 Web, Unity WebGL, or PICO-8 export containing `index.html` into `~/.emacs.d/egfx-webgame/games/<slug>/` (customizable via `egfx-arcade-webgame-directory`). `EGFX ARCADE` discovers it automatically and serves it over the shared fixed-port local HTTP/1.1 server (`egfx-arcade-webgame-server-port`, default `47890`) under `/games/<slug>/` with COOP/COEP headers (`SharedArrayBuffer` ready), HTTP `Range` support, `.gz`/`.br` precompressed asset handling, and permanent `localStorage`/`IndexedDB` persistence across Emacs restarts.
- **Curated online WebGL2/HTML5 catalog**: Add an ad-free, fast-loading title to `egfx-arcade-webgame-catalog` in `games/egfx-arcade/lisp/egfx-arcade-webgame.el` (and accent colors to `egfx-arcade--webgame-palettes` in `games/egfx-arcade/lisp/egfx-arcade-manifest.el`):
  ```elisp
  (:id "my-webgame"
   :title "My WebGame"
   :engine webgl ;; or html5
   :genre (:en "Arcade" :zh "街机")
   :url "https://example.org/play/"
   :summary (:en "One-line English summary" :zh "一行中文简介")
   :goal (:en "What the player does." :zh "玩家目标与操作说明。")
   :controls (("↑ ↓ ← →" . (:en "Move" :zh "移动"))
              ("Space"   . (:en "Action" :zh "动作"))
              ("ESC"     . (:en "Return to Emacs" :zh "返回 Emacs"))))
  ```

---

## 2. Integrate `egfx-game-shell` & `egfx-game-i18n`

All game hosts share L1 `egfx-game` primitives so playtime tracking, Boss Key mute/pause, controls modals, keybindings, and EN/ZH localization behave identically across every engine.

### Session Registration, Playtime & Boss Key (`egfx-game-shell`)

When launching a game buffer, register it with `egfx-game-shell-register-session` (`egfx-game-start` does this automatically for L1 games):

```elisp
(egfx-game-shell-register-session
 :buffer buf
 :game-id "custom/star-hopper"
 :title "Star Hopper"
 :pause-fn (lambda () (my-game-pause t))
 :resume-fn (lambda () (my-game-pause nil))
 :mute-fn (lambda (&optional state) (my-game-set-mute state))
 :focus-fn (lambda () (my-game-focus-canvas)))
```

What this gives your game automatically:

- **Pause-excluded playtime**: Call `(egfx-game-shell-set-paused buf paused-p)` whenever pause state changes. Killing the buffer automatically calls `egfx-game-shell-unregister-session`, flushing elapsed active seconds onto `egfx-game-playtime-hook` so `egfx-arcade` persists `:seconds` in `library.json`.
- **Decoupled global Boss Key**: Pressing `B` in `EGFX ARCADE` (or running `M-x egfx-game-shell-boss-key`) pauses and mutes every registered game session across all engines without requiring hub-to-engine coupling.
- **Shared clickable HUD & focus handoff**:
  - Build crisp clickable `header-line` controls with `egfx-game-shell-hl-button`.
  - Render consistent active/unfocused status badges with `egfx-game-shell-focus-indicator`.
  - Hand raw OS keyboard focus to your canvas with `egfx-game-shell-grab-focus` (handles macOS post-modal focus handoff cleanly).
  - Show centered pause/controls modals with `egfx-game-guide-show`, route `ESC` and gamepad menu chords (`Home`, `-`, `-`+`+`) via `egfx-game-shell-handle-gamepad`, close active games cleanly via `egfx-game-shell-quit` / `egfx-game-open-hub`, and register arrow-first rebindable schemas with `egfx-game-keys-register`.

### Bilingual Copy (`egfx-game-i18n`)

Never hardcode single-language UI copy. Honor `egfx-game-language` (`'auto`, `'en`, or `'zh-cn`) using `egfx-game-t`:

```elisp
;; Two-argument form for inline UI strings:
(egfx-game-t "Resume" "继续")

;; Bilingual plist form for manifest metadata and keybinding labels:
'(:en "Platformer" :zh "平台跳跃")
(egfx-game-t (plist-get manifest :genre))

;; Concise localized durations ("12m" / "12 分钟", "1h 20m" / "1 小时 20 分"):
(egfx-game-format-duration seconds)
```

---

## 3. Register in `EGFX ARCADE`

### External / User Game Packages

Use `with-eval-after-load 'egfx-arcade` so your package works standalone and appears in the cover wall automatically whenever `egfx-arcade` is loaded:

```elisp
(declare-function egfx-arcade-register-game "egfx-arcade" (manifest))

(with-eval-after-load 'egfx-arcade
  (egfx-arcade-register-game
   (list :id "game/star-hopper"
         :title "Star Hopper"
         :engine 'game                  ;; 'game, 'retro, 'doom, 'bevy, or 'webgame
         :offline t                     ;; non-nil appears under Local / 本地 filter
         :genre '(:en "2D Action" :zh "2D 动作")
         :accent "#38bdf8"              ;; primary card accent color
         :accent2 "#0c4a6e"             ;; secondary gradient tone
         :badge '(:en "Local · 2D Action" :zh "本地 · 2D 动作")
         :cover "/path/to/star-hopper-cover.png" ;; 960x540 16:9 PNG
         :installed t
         :key-profile 'game             ;; syncs live key hints with `egfx-game-keys'
         :summary '(:en "Fast 60 FPS GPU hopper with live tuning.el hot-reload"
                    :zh "支持保存即热重载的 60 FPS 原生 GPU 动作跳跃")
         :goal '(:en "Collect stars across floating islands and tune physics live."
                 :zh "在浮空岛屿间收集星辰，随时修改 tuning.el 实时调参。")
         :launch-fn (lambda () (star-hopper-play t)))))
```

Required keys are `:id` (string), `:title` (string), `:engine` (symbol), and `:launch-fn` (zero-arg function). Optional `:install-fn` lets `EGFX ARCADE` run a 1-click installer before launch when `:installed` is `nil`.

### First-Party Monorepo Titles

- L1 / Native 3D titles: add to `egfx-arcade--collect-native-and-3d` in `games/egfx-arcade/lisp/egfx-arcade-manifest.el`.
- L2 Retro titles: add to `egfx-retro-game-catalog` in `games/egfx-retro/lisp/egfx-retro-install.el` and `egfx-arcade--retro-presentation` in `games/egfx-arcade/lisp/egfx-arcade-manifest.el`.
- L3 Web titles: add to `egfx-arcade-webgame-catalog` in `games/egfx-arcade/lisp/egfx-arcade-webgame.el` and `egfx-arcade--webgame-palettes` in `games/egfx-arcade/lisp/egfx-arcade-manifest.el`.

---

## 4. Cover Art Specification

Every title in `EGFX ARCADE` renders inside a 16:9 hardware-accelerated poster card. Follow this exact standard for all covers:

- **Dimensions & Aspect Ratio**: **`960×540` px (exact 16:9 Retina)** PNG (`sRGB`, opaque).
- **Storage Path**: `games/egfx-arcade/assets/covers/<slug>.png` (loaded automatically by `(egfx-arcade--cover-path "<slug>")`).
- **Visual Standard**:
  - **Real in-game highlight frame**: Capture actual live gameplay with clear focal subject, rich contrast, and immediate visual readability at card thumbnail size.
  - **Strictly borderless**: Full-bleed 16:9 crop with zero black pillarboxes or letterbox bars.
  - **Zero Emacs chrome**: Never include Emacs `header-line`, `mode-line`, window dividers, scrollbars, or macOS/Windows title bars.
  - **Zero overlays or clutter**: No cookie banners, ads, login dialogs, mouse cursors, or hand-drawn text watermarks over the artwork.
- **File size**: Optimize PNG compression cleanly so covers remain crisp while staying well below repository size limits (ideally 50–250 KiB).

---

## 5. Verification Checklist

Run all automated and real-GUI checks before opening a pull request against `emacs-gfx/emacs-gfx`:

1. **Zero-warning compilation, ERT suites & public API audit**:
   ```sh
   make check
   # Or target a single package while iterating:
   make -C games/egfx-arcade check
   ```
   Confirm every exported symbol is listed in the root `<pkg>.el` Commentary and that consumers never require internal `lisp/` libraries directly.

2. **Autoloads check (zero eager load)**:
   ```sh
   python3 scripts/dev-autoloads.py --root . --check
   ```

3. **Real GUI Emacs verification** (always run under your full GUI Emacs configuration, never `emacs -Q` for GUI checks):
   - Launch `M-x egfx-arcade` and verify the new card renders crisp 960×540 cover art with zero clipping or letterbox bars.
   - Switch `egfx-game-language` between `'en` and `'zh-cn` and confirm badge, summary, goal, controls preview, and `?` guide modal display cleanly in both languages.
   - Launch the game from `EGFX ARCADE`: verify immediate input response (arrow keys / WASD / mouse / gamepad), bare `ESC` (or gamepad `Home` / `-`) pausing the game and opening the centered pause/exit menu, `q` cleanly killing the game buffer and returning to the selected card in `EGFX ARCADE` (`Q` exiting straight back to Emacs), `?` toggling the controls guide, and `K` updating live keybindings (when using a registered profile).
   - Press `B` (`egfx-arcade-boss-key`) to verify audio mutes and simulation pauses immediately.
   - Close the game buffer and verify `:plays` and `:seconds` update in `~/.emacs.d/egfx-arcade/library.json`.
   - For games using `egfx-game`, verify 60 FPS stability with flat memory (no per-frame GC stalls).
