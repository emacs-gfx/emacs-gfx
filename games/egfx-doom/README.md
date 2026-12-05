# egfx-doom

Hardware-accelerated native 3D DOOM / Freedoom first-person shooter host inside GNU Emacs 29.1+.

## Highlights

- **Zero external libraries**: wraps open-source `doomgeneric` behind `egfx_abi.h` v3, presenting `640x400` RGBA8 frames through `egfx`'s Metal / Direct3D 11 / Vulkan blitter.
- **OS Pointer Lock + Gamepad + Customizable Keys**: 360-degree relative FPS mouse turning (`EGFX_POINTER_LOCK`), arrow-key-first customizable keybindings (`K` via `egfx-game-keys`), left-click fire, and native Gamepad (`GameController` / `XInput` / Linux evdev).
- **Real WAD DMX Digital SFX**: mixes 16 stereo panned channels directly into shared `packages/egfx-audio` with global mute support.
- **1-Click Open-Source Freedoom**: `M-x egfx-doom-install-freedoom` downloads official BSD-3-Clause `freedoom1.wad` & `freedoom2.wad`.

## Quick Start

```elisp
(require 'egfx-doom)
(egfx-doom-install-freedoom) ;; once
(egfx-doom-play)
```

Controls in game:
- Click surface to capture mouse & keys (`ESC` always releases Pointer Lock and returns focus to Emacs)
- `` ` `` (backquote) or header button `菜单` opens Doom's in-game menu
- Arrows move & turn, `,`/`.` strafe, `Mouse` turn & left-click fire, `Space` open doors, `Ctrl` fire, `Shift` run, `1`–`7` weapons, `Tab` automap (press `K` to rebind any action)
