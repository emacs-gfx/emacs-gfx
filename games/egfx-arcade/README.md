# egfx-arcade

Unified GPU cover-wall game launcher and hub for the `emacs-gfx` game ecosystem.

## Features

- **Unified Manifest Contract**: aggregates `egfx-retro` (GBA/SNES/NES/TIC-80/WASM-4), `egfx-webgame` (WebGL2/WASM/PICO-8/Godot-Web), `egfx-doom`, `egfx-bevy`, `egfx-wgpu`, `egfx-platformer`, and user-registered `egfx-game` titles.
- **GPU Poster Grid**: rendered on `egfx`'s hardware 2D surface with category pills, search (`/`), favorites (`f`), play count tracking, and 1-click open-source installation.
- **Full Gamepad + Keyboard + Mouse Navigation**: navigate posters with Arrow keys, `h/j/k/l`, mouse click/wheel, or a native Gamepad D-Pad + South button.
- **Global Boss Key (`M-x egfx-arcade-boss-key` or `B`)**: mutes all audio and pauses every live game across every engine, switching back to your code buffer in one keypress.
