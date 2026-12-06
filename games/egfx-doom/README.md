# egfx-doom

Hardware-accelerated native 3D DOOM / Freedoom first-person shooter host inside GNU Emacs 29.1+.

## Highlights

- **Zero external libraries**: Wraps open-source `doomgeneric` behind `egfx_abi.h` v3, presenting `640×400` RGBA8 frames through `egfx`'s Metal / Direct3D 11 / Vulkan blitter.
- **Pure-C MUS/FM Background Music + DMX Digital SFX**: Synthesizes DOOM `MUS` soundtracks through a built-in zero-dependency 16-voice 2-operator OPL2-style FM synthesizer (with General MIDI instrument mapping and channel-15 percussion) mixed alongside 16 stereo-panned WAD DMX digital SFX channels into shared `packages/egfx-audio` with global Boss Key mute support.
- **1-Click Freedoom Phase 1 & Phase 2 + `-file` PWAD Mods**: `M-x egfx-doom-install-freedoom` downloads official BSD-3-Clause `freedoom1.wad` (36 levels) and `freedoom2.wad` (32 Doom II-compatible levels). Load custom community `.wad` mods over any IWAD via `M-x egfx-doom-play-pwad` (or `(egfx-doom-play iwad pwads)`).
- **OS Pointer Lock + Gamepad + Customizable Keys**: 360-degree relative FPS mouse turning (`EGFX_POINTER_LOCK`), arrow-key-first customizable keybindings (`K` via `egfx-game-keys`), left-click fire, native Gamepad (`GameController` / `XInput` / Linux evdev), and `egfx-game-shell` playtime/Boss Key integration.

## Quick Start

```elisp
(require 'egfx-doom)
(egfx-doom-install-freedoom) ;; installs freedoom1.wad & freedoom2.wad once
(egfx-doom-play)             ;; pick IWAD and play
;; Or launch with custom PWAD mod(s) (-file):
;; M-x egfx-doom-play-pwad
```

## Controls

- Click surface (or press `Enter`) to capture mouse & keys (`ESC` always releases Pointer Lock and returns focus to Emacs)
- `` ` `` (backquote) or the `header-line` `Menu` button opens Doom's in-game menu
- Arrows move & turn, `,`/`.` strafe, `Mouse` turn & left-click fire, `Space` open doors/use, `Ctrl` fire, `Shift` run, `1`–`7` weapons, `Tab` automap
- Press `K` to rebind any action live, `?` to toggle the controls guide, `l` to toggle Pointer Lock, `m` to mute, and `p` to pause
