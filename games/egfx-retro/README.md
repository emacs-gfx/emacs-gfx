# egfx-retro

Hardware-accelerated cross-platform Libretro retro game console inside GNU Emacs 29.1+, built on `egfx`.

## Features

- **Any Libretro Core**: Loads standard `.dylib` / `.so` / `.dll` Libretro cores (NES, SNES, GB/GBC, GBA, Genesis, PS1, etc.) at runtime via `dlopen` / `LoadLibrary` with automatic core discovery.
- **Zero-ROM Built-in Demo**: Run `M-x egfx-retro-demo` to play the built-in HD 960×600 60 FPS anti-aliased arcade brick breaker immediately with synthesized audio and save/load states.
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
(add-to-list 'load-path "/path/to/emacs-gfx/apps/egfx-retro")
(require 'egfx-retro)

;; Zero-ROM built-in demo:
M-x egfx-retro-demo

;; Real Libretro core + ROM:
M-x egfx-retro-open
```

Click inside the game viewport to play (Arrows/WASD move, Z/X/C/V = B/A/Y/X, Enter = Start, Tab/RShift = Select). Press `ESC` to return keyboard focus to Emacs and press `?` for the full control menu.
