# EGFX Games (`emacs-gfx/egfx-games`)

<p>
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="https://emacs-gfx.github.io/game-ecosystem/">Manual</a> · <a href="https://emacs-gfx.github.io/packages/">ELPA Archive</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">Monorepo</a>
</p>

> **Read-only projection.** This repository mirrors `games/` from the **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)**. Please open all issues and pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**.

**EGFX Games** bundles the complete cross-platform 60 FPS native game ecosystem for stock **GNU Emacs 29.1+** built on [`egfx`](https://github.com/emacs-gfx/egfx), [`egfx-audio`](https://github.com/emacs-gfx/egfx-audio), and [`egfx-wgpu`](https://github.com/emacs-gfx/egfx-wgpu).

## Packages Included

| Layer | Package | Directory | Role |
| --- | --- | --- | --- |
| **L1 Foundation** | **`egfx-game`** | [`egfx-game/`](egfx-game) | 60 Hz 2D GPU game framework (Sprite Atlases, Tiled `.tmj` tilemaps, collisions, particles, JSON saves, hot-reload, `M-x egfx-new-game`), shared modal controls guide, arrow-first customizable keybinding manager (`K`), and built-in 3-world platformer *Starlight Meadow* |
| **L2 Runtime** | **`egfx-retro`** | [`egfx-retro/`](egfx-retro) | Native Libretro console host (`mGBA`, `Snes9x`, `FCEUmm`, `TIC-80`, `WASM-4`, `2048`) with 1-click core & open-source GBA installer (*Celeste Classic*, *Apotris*), 4-port Gamepad, TIFF save thumbnails, and rewind |
| **L2 Runtime** | **`egfx-doom`** | [`egfx-doom/`](egfx-doom) | Native C 3D DOOM / *Freedoom* FPS host with Pointer Lock mouse turning, Gamepad, 16-channel DMX digital SFX, and 1-click *Freedoom* WAD download |
| **L2 Runtime** | **`egfx-bevy`** | [`egfx-bevy/`](egfx-bevy) | Zero-copy Rust Bevy 0.15 ECS 3D host with live Emacs ECS entity inspector |
| **L3 Hub** | **`egfx-arcade`** | [`egfx-arcade/`](egfx-arcade) | **EGFX ARCADE** unified GPU cover-wall launcher with integrated 62 px GPU top bar, category filters, instant search, favorites, built-in WebGL2/WASM runner (over optional [`egfx-browser`](https://github.com/emacs-gfx/egfx-browser)), and global mute/hide |

## Installation

### Option 1: Official ELPA Package Archive (Recommended)

`package-install` resolves `egfx`, `egfx-audio`, `egfx-wgpu`, `egfx-game`, `egfx-retro`, `egfx-doom`, and `egfx-arcade` automatically (also install `egfx-browser` for WebGL titles and `egfx-bevy` for the Bevy 3D runtime):

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egfx-arcade RET
;; M-x egfx-install-native RET
;; M-x egfx-arcade RET
```

### Option 2: From Source

Add the required L0 core packages (`egfx`, `egfx-audio`, `egfx-wgpu`, plus optional `egfx-browser`) alongside this repository:

```elisp
;; Core packages (from emacs-gfx/emacs-gfx or individual repos):
(dolist (dir '("/path/to/egfx" "/path/to/egfx-audio" "/path/to/egfx-wgpu"
               "/path/to/egfx-browser"))
  (when (file-directory-p dir)
    (add-to-list 'load-path dir)))

;; Game ecosystem (this repository):
(dolist (sub '("egfx-game" "egfx-retro" "egfx-doom" "egfx-bevy" "egfx-arcade"))
  (add-to-list 'load-path (expand-file-name sub "/path/to/egfx-games")))

(require 'egfx-arcade)
;; Launch EGFX ARCADE cover wall:
;; M-x egfx-arcade
;; Or play Starlight Meadow directly:
;; M-x egfx-game-starlight-play
```

If you do not have a local C/Rust toolchain, run `M-x egfx-install-native` inside GUI Emacs to download SHA-256 verified prebuilt native modules.

## Controls, Diagnostics & Local Data

- **Arrow-first defaults**: Local engines (`egfx-game`, `egfx-retro`, `egfx-doom`) register arrow-key-first control schemas into `egfx-game-keys`. Press `K` anywhere in `EGFX ARCADE` or inside a running game to rebind keys live.
- **Emacs-safe focus**: Press `ESC` at any time to release raw game keyboard focus and return control to Emacs; press `?` to toggle the controls overlay; press `B` in `EGFX ARCADE` to mute and pause all running games.
- **Diagnostics**: Run `M-x egfx-doctor`, `M-x egfx-audio-doctor`, `M-x egfx-wgpu-doctor`, `M-x egfx-retro-doctor`, and `M-x egfx-doom-doctor` inside GUI Emacs to check backend readiness.
- **Local storage paths**:
  - Prebuilt native modules: `~/.cache/emacs-gfx/native/`
  - Keybindings & `egfx-game` saves: `~/.emacs.d/egfx-game/keybindings.json`
  - Libretro ROMs / saves / system files: `~/.emacs.d/egfx-retro/{roms,saves,system}/`
  - Freedoom WADs & saves: `~/.emacs.d/egfx-doom/{wads,saves}/`

## Documentation

- Full bilingual guide: [Game Ecosystem & EGFX ARCADE](https://emacs-gfx.github.io/game-ecosystem/) · [Building Games with `egfx-game`](https://emacs-gfx.github.io/egfx-game/)
- [中文说明](README.zh-CN.md)

## Contributing

This repository is a read-only projection. Please open issues and pull requests in **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)** following [CONTRIBUTING.md](https://github.com/emacs-gfx/emacs-gfx/blob/main/CONTRIBUTING.md).

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
