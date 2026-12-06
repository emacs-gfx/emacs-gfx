# egfx-retro

Hardware-accelerated cross-platform Libretro retro game console inside GNU Emacs 29.1+, built on `egfx`, `egfx-audio`, and `egfx-game`.

## Features

- **Any Libretro Core + 12 Curated 1-Click Cores**: Loads standard `.dylib` / `.so` / `.dll` Libretro cores at runtime via `dlopen` / `LoadLibrary` with automatic discovery. `M-x egfx-retro-install-core` fetches 12 official Libretro Buildbot cores out of the box: `mgba`, `snes9x`, `fceumm`, `tic80`, `wasm4`, `2048`, `nxengine`, `tyrquake`, `retro8`, `scummvm`, `gambatte`, and `mrboom`.
- **9 Curated Free/Open-Source Games (Multi-File & ROM-less Installer)**: `M-x egfx-retro-install-game` installs and launches *Celeste Classic* (`mgba`), *Apotris* (`mgba`), *Cave Story* (`nxengine`), *LibreQuake* (`tyrquake`), *Celeste Classic 2* (`retro8`), *Beneath a Steel Sky* CD (`scummvm`), *Tobu Tobu Girl Deluxe* (`gambatte`), *uCity* (`gambatte`), and *Mr. Boom* (`mrboom`, ROM-less), handling single ROMs, multi-file `.zip`/`.tar.gz` archives, post-install hooks, and ROM-less cores automatically.
- **Zero-ROM Built-in Demo**: Run `M-x egfx-retro-demo` to play the built-in HD 960×600 60 FPS Retro Brick Breaker immediately with synthesized audio and save/load states.
- **Crisp Pixel Presentation & CRT/LCD Shaders**: Uses `egfx`'s Metal / Direct3D 11 / Vulkan pixel blitter with `:fit` (`contain` / `integer` / `fill`), `:pixel-filter` (`nearest` / `linear`), and live CRT/LCD shaders (`V` / `M-x egfx-retro-cycle-shader`).
- **Core Options v2, Keyboard Callback & 30s Dirty SRAM Auto-Save**: Configure live Libretro core options via `M-x egfx-retro-set-option` (`O`), forward full physical keyboard events (`RETRO_ENVIRONMENT_SET_KEYBOARD_CALLBACK`), and automatically flush dirty SRAM atomically every ~30 seconds (plus on close).
- **Visual Save-Slot Picker, Rewind & 4-Port Gamepad**: Press `S` (`M-x egfx-retro-save-slots`) to open a side-window save-slot picker showing slots 0–9 with companion `.tiff` frame thumbnails, `s`/`l` for quick save/load, `u` for in-memory C ring-buffer rewind, and 4-port native Gamepad + pointer input.
- **Emacs-First Ergonomics & Zero Idle CPU**: Automatically pauses simulation and silences audio when hidden or paused, registers with `egfx-game-shell` for playtime tracking and Boss Key support, and provides bilingual UI (`egfx-game-language`).

## Build & Verify

```sh
make native
make check
```

## Quick Start

```elisp
(add-to-list 'load-path "/path/to/emacs-gfx/packages/egfx")
(add-to-list 'load-path "/path/to/emacs-gfx/games/egfx-game")
(add-to-list 'load-path "/path/to/emacs-gfx/games/egfx-retro")
(require 'egfx-retro)

;; Install & play any of the 9 curated free/open-source games:
M-x egfx-retro-install-game

;; Or open any installed Libretro core + ROM:
M-x egfx-retro-open
```

## Default Controls

Default controls are arrow-key-first and live-customizable via `K` (`egfx-game-keys`):

- **In-game**: Arrows = D-Pad, `Z`/`X` = B/A, `C`/`V` = X/Y, `Q`/`E` = L/R shoulders, `Enter` = Start, `Tab` = Select.
- **Emacs mode**: `ESC` returns keyboard focus to Emacs, `Enter` refocuses the game, `?` toggles the controls guide, `M` opens the `transient` menu, `s`/`l` quick save/load, `S` visual `.tiff` save-slot picker, `u` rewind, `V` cycle shader (`none`/`crt`/`lcd`), `O` set core option, `K` customize keys.
