# egfx-arcade (`EGFX ARCADE`)

Unified GPU cover-wall game launcher and curated WebGL2/HTML5 runner for the `emacs-gfx` game ecosystem (`emacs-gfx/egfx-games`).

## Features

- **Unified Bilingual GPU Interface**: Full-window hardware-accelerated 16:9 cover gallery with an integrated 62 px GPU top navigation bar (`EGFX ARCADE` brand mark, segmented category filters with live counts, interactive search box with clear button, and Keys / Hide actions) and a persistent bottom inspector dock. Adapts automatically to `egfx-game-language` (`'auto`, `'en`, `'zh-cn`).
- **Curated 26-Title Library**:
  - **L1 `egfx-game` (2)**: *Starlight Meadow*, *Neon Survivors*
  - **L2 `egfx-doom` (2)**: *Freedoom: Phase 1*, *Freedoom: Phase 2*
  - **L2 `egfx-tyrian` (1)**: *OpenTyrian* (native C 4-episode shmup with OPL2 FM synth)
  - **L2 `egfx-bevy` (1)**: *Prism Orbit 3D*
  - **L2 `egfx-retro` (9)**: *Celeste Classic*, *Apotris*, *Cave Story*, *LibreQuake*, *Celeste Classic 2*, *Beneath a Steel Sky*, *Tobu Tobu Girl Deluxe*, *uCity*, *Mr. Boom*
  - **L3 WebGL2 / HTML5 (11)**: *Slow Roads*, *Townscaper* (official web demo), *PolyTrack*, *Sandspiel* (1-click offline), *Spelunky Classic HD* (1-click offline), *shapez* (official web demo), *TETR.IO*, *Lichess*, *A Dark Room* (1-click offline), *HexGL* (1-click offline), *2048* (1-click offline) — plus auto-discovered offline local bundles (`egfx-arcade-webgame-directory`) and user-registered games (`egfx-arcade-register-game`).
- **Fixed-Port Local WebGame HTTP Server & 1-Click Offline Installer**: Hosts web and offline HTML5/Godot 4/Unity/PICO-8/WASM bundles over optional `egfx-browser` using a shared pure-Elisp HTTP/1.1 server bound to `egfx-arcade-webgame-server-port` (default `47890`, automatic fallback up to `47905`) with deterministic `/games/<slug>/...` routes so `localStorage` and `IndexedDB` saves persist across Emacs restarts. Includes `M-x egfx-arcade-webgame-install` for 1-click offline installation and ad/CDN sanitization of open-source HTML5/WASM titles, COOP/COEP/CORP headers (`SharedArrayBuffer` ready), HTTP byte `Range` requests (`206` / `416`), precompressed `.gz`/`.br` serving with inner MIME detection, 256 KiB non-blocking chunked streaming, and strict path-traversal rejection.
- **Real Playtime Tracking & Decoupled Boss Key**: Accumulates pause-excluded playtime (`:seconds`) automatically via `egfx-game-playtime-hook` alongside favorites and play counts in `~/.emacs.d/egfx-arcade/library.json`. Pressing `B` (`egfx-arcade-boss-key`) delegates to `egfx-game-shell-boss-key` to pause and mute every active game across all engines and return to code.
- **Keyboard, Mouse & Gamepad Navigation**: Navigate with Arrow keys or `h/j/k/l`, click cards or top-bar controls, scroll with mouse wheel, or use a native Gamepad D-Pad / left stick + `A` button; press `K` to customize keybindings, `?` for controls, `f` to star favorites, and `/` to search.

## Quick Start

```elisp
(require 'egfx-arcade)
M-x egfx-arcade
```

See [Adding Games to EGFX ARCADE](../../docs/adding-games.md) to register custom games and prepare 960×540 cover art.
