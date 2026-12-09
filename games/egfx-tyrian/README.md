# egfx-tyrian

Hardware-accelerated native OpenTyrian vertical scrolling shoot-'em-up host inside GNU Emacs 29.1+.

## Highlights

- **Zero external libraries**: Embeds pure-C GPLv2 **OpenTyrian** (`v2.1.20260913`) behind `egfx_abi.h` v3 through a lightweight zero-SDL2 shim, presenting crisp `320×200` VGA frames via `egfx`'s Metal / Direct3D 11 / Vulkan blitter.
- **Authentic AdLib OPL2 FM Soundtrack + Digital SFX**: Runs OpenTyrian's genuine OPL2 FM synthesizer (`opl.c` + `lds_play.c`) and 8-channel digital SFX mixer directly into shared `packages/egfx-audio` with global Boss Key mute support.
- **1-Click Freeware Tyrian 2.1 Data Installer**: `M-x egfx-tyrian-install-data` downloads the official freeware `tyrian21.zip` (~4.6 MB, released as freeware by Jason Emery) and extracts all 4 episodes with lowercase filename normalization across macOS, Linux, and Windows.
- **Keyboard, Mouse & Gamepad + Customizable Keys**: Arrow-key-first customizable controls (`K` via `egfx-game-keys`), direct mouse flight & clickable menus, native Gamepad support, pause-compensated virtual clock, and instant re-attachable pause/resume across buffer close.

## Quick Start

```elisp
(require 'egfx-tyrian)
(egfx-tyrian-install-data) ;; downloads freeware Tyrian 2.1 (~4.6 MB) once
(egfx-tyrian-play)         ;; launch OpenTyrian inside Emacs
```

## Controls

- Click canvas (or press `Enter`) to capture raw keys (`ESC` always returns focus to Emacs)
- `` ` `` (backquote) or the `header-line` `Menu` button opens Tyrian's in-game menu
- Arrows (or Mouse / Gamepad) pilot ship, `Space` / Left Click fire, `Enter` switch rear fire mode, `Left Ctrl` / `Left Alt` fire left & right sidekicks
- Press `K` to rebind keys live, `?` to toggle the controls guide, `m` to mute, `p` to pause, `f` to cycle aspect fit, and `n` to toggle nearest/linear filter
