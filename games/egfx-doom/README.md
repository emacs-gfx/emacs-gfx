# egfx-doom

Hardware-accelerated native 3D DOOM / Freedoom first-person shooter host inside GNU Emacs 29.1+.

## Highlights

- **Zero external libraries**: wraps open-source `doomgeneric` behind `egfx_abi.h` v3, presenting `640x400` RGBA8 frames through `egfx`'s Metal / Direct3D 11 / Vulkan blitter.
- **OS Pointer Lock + Gamepad**: 360-degree relative FPS mouse turning (`EGFX_POINTER_LOCK`), modern WASD + Space/E + Left-Click Fire + 1-7 Weapons, and native Gamepad (`GameController` / `XInput` / Linux evdev).
- **Real WAD DMX Digital SFX**: mixes 16 stereo panned channels directly into shared `packages/egfx-audio` with global Boss Key mute support.
- **1-Click Open-Source Freedoom**: `M-x egfx-doom-install-freedoom` downloads official BSD-3-Clause `freedoom1.wad` & `freedoom2.wad`.

## Quick Start

```elisp
(require 'egfx-doom)
(egfx-doom-install-freedoom) ;; once
(egfx-doom-play)
```

Controls in game:
- Click surface to capture mouse & keys (`ESC` always releases Pointer Lock and returns focus to Emacs)
- `` ` `` (backquote) or header button `Game Menu` opens Doom's in-game menu
- `W/A/S/D` move & strafe, `Mouse` turn & left-click fire, `Space` / `E` open doors, `Shift` run, `1`–`7` weapons, `Tab` automap
