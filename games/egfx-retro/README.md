# egfx-retro

Hardware-accelerated cross-platform Libretro retro game console inside GNU Emacs 29.1+, built on `egfx`.

## Features

- **Any Libretro Core**: Loads standard `.dylib` / `.so` / `.dll` Libretro cores (NES, SNES, GB/GBC, GBA, Genesis, PS1, etc.) at runtime via `dlopen` / `LoadLibrary` with automatic core discovery.
- **1-Click Core & Homebrew Installer**: `M-x egfx-retro-install-core` and `M-x egfx-retro-install-game` fetch official Libretro Buildbot cores (`mGBA`, `Snes9x`, `FCEUmm`, `TIC-80`, `WASM-4`, `2048`) and curated open-source GBA games (*Celeste Classic*, *Apotris*).
- **Zero-ROM Built-in Demo**: Run `M-x egfx-retro-demo` to play the built-in 60 FPS brick breaker immediately with synthesized audio and save/load states.
- **Crisp Pixel Presentation**: Uses `egfx`'s Metal / Direct3D 11 / Vulkan pixel blitter with `:fit` (`contain` / `integer` / `fill`) and `:pixel-filter` (`nearest` / `linear`).
- **Low-Latency Input & Audio**: Canonical cross-platform physical keyboard mapping (`EGFX_KEY_*`), automatic focus-out stuck-key clearing, `ESC` instant escape to Emacs + `?` `transient` menu, and lock-free OS-native PCM audio (AudioQueue / WinMM / PulseAudio).
- **Zero Idle CPU**: Automatically pauses simulation and clears audio when hidden or paused.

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

;; Install & play curated open-source GBA games (Celeste Classic / Apotris):
M-x egfx-retro-install-game

;; Real Libretro core + ROM:
M-x egfx-retro-open
```

Default controls are arrow-key-first (Arrows = D-Pad, `Z`/`X` = B/A, `A`/`S` = L/R, `Enter` = Start, `Shift` = Select) and customizable live via `K`. Press `ESC` to return keyboard focus to Emacs and `?` for the controls overlay.
