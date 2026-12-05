# egfx-arcade (`EGFX ARCADE`)

Unified GPU cover-wall game launcher and curated WebGL2/WASM runner for the `emacs-gfx` game ecosystem (`emacs-gfx/egfx-games`).

## Features

- **Unified GPU Interface**: Full-window hardware-accelerated cover gallery with an integrated 62 px GPU top navigation bar (`EGFX ARCADE` brand mark, segmented category filters with live counts, interactive search box with clear button, and Keys / Hide actions) and a persistent bottom inspector dock.
- **Curated 10-Title Library**: Launches built-in and open-source local titles (*Starlight Meadow* via `egfx-game`, *Freedoom: Phase 1* via `egfx-doom`, *Celeste Classic* & *Apotris* via `egfx-retro`) alongside WebGL/HTML5 titles (*Slow Roads*, *Townscaper*, *shapez*, *TETR.IO*, *Lichess*, *2048*) and user-registered `egfx-game` projects (`egfx-arcade-register-game`).
- **Built-In WebGL2 / WASM Runner**: Hosts web and local HTML5/Godot/PICO-8 bundles over optional `egfx-browser` with a built-in pure-Elisp COOP/COEP localhost server (`SharedArrayBuffer` ready).
- **Keyboard, Mouse & Gamepad Navigation**: Navigate with Arrow keys or `h/j/k/l`, click cards or controls, scroll with mouse wheel, or use a native Gamepad D-Pad + `A` button; press `K` to customize keybindings, `?` for controls, `f` to star favorites, `/` to search, and `B` (`egfx-arcade-boss-key`) to mute and pause all running games.

## Quick Start

```elisp
(require 'egfx-arcade)
M-x egfx-arcade
```
